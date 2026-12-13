# ompResume: after a machine restart, put every omp session that was open back into the
# herdr-core terminal it lived in, and pick it up with what it was doing.
#
# Why this module exists at all: herdr-core's recovery is deliberately a SHELL, never the
# program - kept.rs `recover_kept()` overwrites `t.argv = shell` and the api/types.rs doc
# for `keep` says "replace lost programs with a shell in place, never re-run the original
# command" (verified against the 0.1.20 source 2026-12-08). The herdr app already keeps the
# terminal RECORDS, addresses, labels (herdr.space/herdr.tab) and cwds across a restart
# (app-created terminals carry keep=true in terminals.json, measured on legion5 the same
# day), so the layout comes back; what is lost is the agent. This module closes that gap:
#
#   snapshot  a user timer (~1/min) asks hc which live LOCAL terminals have an omp TUI in
#             the foreground and records {address, cwd, session jsonl path}. The session is
#             read off the process itself - an omp TUI keeps two fds open: the lease
#             ~/.omp/run/session-owners/<uuid>.lock and the main session file
#             <dir>/<ts>_<uuid>.jsonl (child-session files live INSIDE <ts>_<uuid>/ and do
#             not end in _<uuid>.jsonl, so the basename match is unambiguous).
#   restore   a oneshot at the user's boot reads the snapshot only when its boot_id differs
#             from the current one, starts the core (`hc server start`), and waits for
#             kept-recovery to respawn each recorded terminal as a shell; it then types
#             `omp --restore '<session>'` into exactly that terminal. Same address, same
#             labels, same space/tab in the app - the session returns to where it was.
#
# Deliberate limits:
# - Boot-scoped, not core-restart-scoped. `exit`ing omp inside a pane must NOT be undone a
#   minute later, so the same-boot_id guard means "a machine restart replays the snapshot;
#   a manual `hc server stop/start` does not".
# - Remotes are skipped: an address containing "/" lives on another machine's core; that
#   host restores its own sessions when IT restarts (enable this module there).
# - A terminal whose recovered shell is busy with anything else by the time the restore
#   reaches it (the user resumed the session by hand) is left alone.
# - `--restore` by default (omp's crash-recovery flag): it continues the interrupted turn
#   and the subagents the session had running - the "I would not have to remember what I
#   was doing" half of the ask. Set restoreArgs = "--resume" to only reopen the
#   conversation. `--continue` (latest session in that cwd) is the fallback when the
#   recorded session file is gone or was never openable as an fd.
#
# The known fleet gap applies: switch-to-configuration does not restart USER units (see
# modules/dev/agent-sandbox.nix), so a script change lands at the next boot, not
# mid-session. Restores themselves only run at boot anyway.
{
  config,
  lib,
  pkgs,
  pkgs-unstable,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types literalExpression;

  cfg = config.MODULES.services.ompResume;

  # The hc binary: the SAME derivation the system profile carries (installCore in
  # modules/services/herdr.nix), so the client protocol matches the running core. A bare
  # "hc" fallback keeps this evaluable on a host whose pin predates the package - the
  # assertions below are what refuse such a config, with the flake-update hint.
  corePkg = pkgs-unstable.herdr-core or null;
  hcBin =
    if corePkg != null
    then "${corePkg}/bin/hc"
    else "hc";
  jq = "${pkgs.jq}/bin/jq";

  # Where the snapshot lives. 0700 like the rest of the herdr state (session paths on disk
  # say which work was in flight; same doctrine as modules/services/herdr.nix's userDirs).
  stateDir = "\${XDG_STATE_HOME:-$HOME/.local/state}/herdr-omp-resume";

  snapshotScript = pkgs.writeShellScript "omp-resume-snapshot" ''
    set -u
    HC="${hcBin}"
    JQ="${jq}"
    state="${stateDir}"
    # Never START a core just to snapshot: no socket, nothing running, nothing to record.
    sock="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/herdr-core/''${HC_SESSION:-default}.sock"
    [ -S "$sock" ] || exit 0
    # A previous boot's restore is still replaying; writing now would clobber the snapshot
    # it is working from.
    [ -f "$state/pending" ] && exit 0
    lsout="$("$HC" ls --json 2>/dev/null)" || exit 0
    boot="$(cat /proc/sys/kernel/random/boot_id)"
    # A previous boot's restore is still replaying; writing now would clobber the snapshot
    # it is working from. An ancient pending marker means that restore died hard; adopt
    # the age instead of switching snapshotting off forever.
    if [ -f "$state/pending" ]; then
      age=$(( $(date +%s) - $(stat -c %Y "$state/pending") ))
      [ "$age" -ge 1800 ] || exit 0
    fi
    # Local terminals only: hc lists remote machines as "machine/t7".
    addrs="$("$JQ" -r '.terminals[] | select(.state=="live") | .address | select(contains("/") | not)' <<<"$lsout")"
    entries=""
    for a in $addrs; do
      g="$("$HC" get "$a" --json 2>/dev/null)" || continue
      # Terminals with keep=false are not recovered by the core at all (kept.rs only
      # restarts keep=true records), so replaying into them could never work.
      keep="$(printf '%s' "$g" | "$JQ" -r '.keep // false')"
      [ "$keep" = "true" ] || continue
      pid="$(printf '%s' "$g" | "$JQ" -r '.foreground.pid // empty')"
      [ -n "$pid" ] && [ -r "/proc/$pid/cmdline" ] || continue
      mapfile -d "" argv <"/proc/$pid/cmdline"
      is_omp=0
      oneoff=0
      for tok in "''${argv[@]}"; do
        case "$tok" in
        */coding-agent/dist/cli.js) is_omp=1 ;;
        __omp_worker_daemon) oneoff=1 ;;
        # Non-interactive runs (print mode, rpc hosts, goal mode) are not panes to bring back.
        -p | --print | --mode | --goal) oneoff=1 ;;
        esac
      done
      [ "$is_omp" = 1 ] && [ "$oneoff" = 0 ] || continue
      uuid=""
      sess=""
      # Two passes: the lease fd names the session uuid, and only then can the session fd
      # be matched EXACTLY (*_<uuid>.jsonl) - a loose *.jsonl match would take a
      # subagent's transcript (<main-dir>/Name.jsonl) for the main session.
      for fd in /proc/$pid/fd/*; do
        t="$(readlink "$fd" 2>/dev/null)" || continue
        case "$t" in
        */run/session-owners/*.lock) uuid="$(basename "$t" .lock)" ;;
        esac
      done
      [ -n "$uuid" ] || continue
      for fd in /proc/$pid/fd/*; do
        t="$(readlink "$fd" 2>/dev/null)" || continue
        case "$t" in
        *"_$uuid.jsonl") sess="$t" ;;
        esac
      done
      # The session file is not open right now (e.g. just after a /new): look it up by
      # the lease uuid instead.
      if [ -z "$sess" ]; then
        sess="$(ls -1t "$HOME/.omp/agent/sessions"/*/*_"$uuid".jsonl 2>/dev/null | head -n1)"
      fi
      cwd="$(printf '%s' "$g" | "$JQ" -r '.foreground.cwd // .cwd // empty')"
      e="$(printf '%s' "$g" | "$JQ" -cn --arg a "$a" --arg c "$cwd" --arg s "$sess" --arg u "$uuid" \
        '{address:$a,cwd:$c,session:$s,uuid:$u}')"
      if [ -n "$entries" ]; then
        entries="$entries,$e"
      else
        entries="$e"
      fi
    done
    mkdir -p "$state"
    "$JQ" -n --arg boot "$boot" --argjson entries "[$entries]" \
      '{boot:$boot, entries:$entries}' >"$state/snapshot.tmp.$$"
    mv -f "$state/snapshot.tmp.$$" "$state/snapshot.json"
  '';

  restoreScript = pkgs.writeShellScript "omp-resume-restore" ''
    set -u
    HC="${hcBin}"
    JQ="${jq}"
    state="${stateDir}"
    snap="$state/snapshot.json"
    [ -f "$snap" ] || exit 0
    boot="$(cat /proc/sys/kernel/random/boot_id)"
    # Same boot: nothing restarted, nothing to replay (also the guard for restartTriggers
    # re-running this unit and for a failed-start retry).
    [ "$("$JQ" -r .boot "$snap")" = "$boot" ] && exit 0
    # Only a real restore reaches here - and its sessions start with a gateway round
    # trip (omp's embedding recall, model calls). On a laptop the first thing after boot
    # is split-DNS still waiting for the tailnet: the *.hp zone only lands in dnsmasq's
    # dynamic include once tailscale reports connected (measured boot 2026-12-10: replay
    # at 08:06:46, include at 08:06:55 - the sessions' first recall died with getaddrinfo
    # ENOTFOUND, warned once, and keyword-only recall served whatever it did until the
    # name resolved). Hold the replay until a gateway name resolves, up to a minute,
    # then replay anyway -
    # tailscale may genuinely be down, and the sessions are worth starting regardless of
    # how degraded.
    for _ in $(seq 1 30); do
      getent hosts omniroute.hp >/dev/null 2>&1 && break
      sleep 2
    done
    ${lib.optionalString cfg.waitForDisplay ''
      # ...and hold until the graphical session has registered its display env with the
      # user manager. herdr-core stamps a pane's env from `systemctl --user
      # show-environment` at terminal-creation time, and niri imports WAYLAND_DISPLAY/DISPLAY
      # there only when the session starts (measured boot 2026-12-12: core + recovered panes
      # at 00:14:15-00:14:39, wayland-1 socket and env import at 00:14:19). A pane created
      # before that never carries the display vars for its whole life, and agents that read
      # the clipboard themselves - omp's image paste shells out to wl-paste/xclip, both of
      # which need them - come up clipboard-dead in every boot-restored terminal
      # (legion5 report 2026-12-12: pasting an image into omp inside herdr did nothing).
      # Bounded at two minutes: a host nobody logs into graphically replays anyway.
      for _ in $(seq 1 60); do
        systemctl --user show-environment 2>/dev/null | grep -qE '^(WAYLAND_DISPLAY|DISPLAY)=' && break
        sleep 2
      done
    ''}
    mkdir -p "$state"
    # Blocks the snapshot timer from overwriting the file we are replaying.
    touch "$state/pending"
    # Start the core explicitly rather than hoping the desktop app is open, so restore can
    # finish before the user even logs in graphically (linger keeps the user manager up).
    "$HC" server start >/dev/null 2>&1 || true
    lsout=""
    for _ in $(seq 1 30); do
      lsout="$("$HC" ls --json 2>/dev/null)" && break
      sleep 2
    done
    if [ -z "$lsout" ]; then
      echo "omp-resume: herdr-core did not come up; snapshot kept for the next boot" >&2
      rm -f "$state/pending"
      exit 1
    fi
    # kept-recovery spawns the replacement shells at core start; give it a beat.
    sleep 3
    n="$("$JQ" '.entries | length' "$snap")"
    i=0
    while [ "$i" -lt "$n" ]; do
      a="$("$JQ" -r ".entries[$i].address" "$snap")"
      s="$("$JQ" -r ".entries[$i].session" "$snap")"
      i=$((i + 1))
      fg=""
      live=""
      for _ in $(seq 1 20); do
        g="$("$HC" get "$a" --json 2>/dev/null)" || {
          sleep 2
          continue
        }
        live="$(printf '%s' "$g" | "$JQ" -r '.state // ""')"
        [ "$live" = "live" ] || {
          sleep 2
          continue
        }
        fg="$(printf '%s' "$g" | "$JQ" -r '.foreground.name // ""')"
        case "$fg" in
        zsh | bash | fish | nu | sh | dash) break ;;
        "") sleep 2 ;;
        # Something already runs here (the user got in first, or the terminal is not the
        # recovered shell we expect) - hands off.
        *)
          fg="occupied:$fg"
          break
          ;;
        esac
      done
      case "$fg" in
      zsh | bash | fish | nu | sh | dash | "")
        if [ "$live" != "live" ]; then
          echo "omp-resume: terminal $a never came back live; left it unreplayed"
          continue
        fi
        # A recorded session file that vanished (gc'd) or (defensively) a path holding an
        # apostrophe - which the paste-quoting below cannot carry - fall back to plain
        # --continue, which picks up the newest session of the terminal's cwd.
        replay=""
        case "$s" in
        *"'"*) : ;;
        *)
          if [ -n "$s" ] && [ -f "$s" ]; then
            replay="omp ${lib.escapeShellArg cfg.restoreArgs} '$s'"
          fi
          ;;
        esac
        [ -n "$replay" ] || replay="omp --continue"
        if "$HC" send "$a" "$replay" >/dev/null 2>&1; then
          echo "omp-resume: replayed $a <- $replay"
        else
          echo "omp-resume: send to $a failed" >&2
        fi
        ;;
      *)
        echo "omp-resume: $a runs ''${fg#occupied:} already; left alone"
        ;;
      esac
      sleep ${toString cfg.staggerSeconds}
    done
    mv -f "$snap" "$state/snapshot.restored"
    rm -f "$state/pending"
  '';

  # User units get no login-shell PATH and (unlike PAM sessions) no DBUS_SESSION_BUS_ADDRESS;
  # the core bootstraps its holder through systemd-run --user, so the user bus is
  # load-bearing, and hc itself needs the system profile on PATH.
  unitEnv = [
    "PATH=/run/current-system/sw/bin:/run/wrappers/bin:/nix/var/nix/profiles/default/bin:/usr/bin:/bin"
    "DBUS_SESSION_BUS_ADDRESS=unix:path=%t/bus"
  ];
in {
  options.MODULES.services.ompResume = {
    enable = mkEnableOption ''
      replaying omp sessions into their herdr-core terminals after a machine restart
      (snapshot timer + restore oneshot as systemd user units)
    '';

    users = mkOption {
      type = types.listOf types.str;
      # Derivation (herdr's own skillWanted pattern): every enabled herdr user whose APP
      # state this host lays out - app.enable is what provisions the herdr-core stack the
      # terminals live on. A host that just wants the standard setup writes one `enable`.
      default = lib.attrNames (
        lib.filterAttrs (_n: u: u.enable && u.app.enable) (config.MODULES.services.herdr.users or {})
      );
      defaultText = literalExpression ''
        every user with MODULES.services.herdr.users.<name>.app.enable
      '';
      example = literalExpression ''["akos"]'';
      description = ''
        Accounts whose herdr-core terminals get omp snapshotting and boot restore. Each
        must be an enabled MODULES.services.herdr user (that module lays out the hc state
        dirs and turns on the linger this needs) on a host with installCore.
      '';
    };

    restoreArgs = mkOption {
      type = types.str;
      default = "--restore";
      example = "--resume";
      description = ''
        The flag replayed before the session path: "--restore" (omp's crash-recovery,
        default) continues the interrupted turn and restarts the session's subagents;
        "--resume" reopens the conversation without replaying work in flight.
      '';
    };

    waitForDisplay = mkOption {
      type = types.bool;
      default = true;
      description = ''
          holding the boot restore until the user manager carries a graphical session's
        WAYLAND_DISPLAY/DISPLAY. herdr-core stamps each keep-recovered pane with the
        manager environment of its creation instant, and the display vars are imported
        only when the desktop session starts - replaying before that (the usual boot
        order: this unit runs at default.target, the WM a moment later) leaves every
        restored pane permanently without them, so agents that read the clipboard
        themselves (omp's image paste = wl-paste) come up clipboard-dead. Turn off only
        on a host whose restore runs where nobody ever starts a graphical session, and
        accept the two-minute wait there anyway if any agent needs the display env.
      '';
    };

    staggerSeconds = mkOption {
      type = types.ints.positive;
      default = 3;
      description = ''
        Pause between replays, so restoring a dozen panes does not fire every omp at the
        gateway in the same instant (the herdr TUI's startup_per_agent_delay_ms analog).
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions =
      (map (name: {
          assertion = config.users.users ? ${name};
          message = "MODULES.services.ompResume.users: no user '${name}' on this host.";
        })
        cfg.users)
      ++ (map (name: {
          assertion = (config.MODULES.services.herdr.users.${name} or {enable = false;}).enable;
          message = "MODULES.services.ompResume.users.${name}: the herdr module does not manage this user (MODULES.services.herdr.users.${name}.enable = true lays out the state dirs and linger this needs).";
        })
        cfg.users)
      ++ lib.optionals (cfg.users != []) [
        {
          assertion = config.MODULES.services.herdr.enable or false;
          message = "MODULES.services.ompResume needs MODULES.services.herdr.enable with installCore (the snapshot and restore are `hc` commands).";
        }
        {
          assertion = corePkg != null;
          message = "MODULES.services.ompResume: pkgs-unstable.herdr-core is not in this flake's nixpkgs-unstable pin. Run 'nix flake update nixpkgs-unstable'.";
        }
      ];

    systemd.tmpfiles.rules =
      map (
        name: let
          ua = config.users.users.${name};
        in "d ${ua.home}/.local/state/herdr-omp-resume 0700 ${name} ${ua.group} -"
      )
      cfg.users;

    # One pair of units + timer per user. The files land in the shared /etc/systemd/user
    # dir, which EVERY lingered user's manager reads and tries to start, so each unit is
    # ConditionUser-pinned: only the named user's manager ever execs them (root on a hub
    # must not start akos's core, and vice versa).
    systemd.user.services = builtins.listToAttrs (
      lib.concatMap (name: [
        (lib.nameValuePair "omp-resume-snapshot-${name}" {
          description = "Record which omp sessions are open in this user's herdr-core terminals";
          unitConfig.ConditionUser = name;
          serviceConfig = {
            Type = "oneshot";
            ExecStart = snapshotScript;
            Environment = unitEnv;
          };
        })
        (lib.nameValuePair "omp-resume-restore-${name}" {
          description = "Replay recorded omp sessions into their herdr-core terminals after a restart";
          wantedBy = ["default.target"];
          unitConfig.ConditionUser = name;
          serviceConfig = {
            Type = "oneshot";
            ExecStart = restoreScript;
            Environment = unitEnv;
            # Core-up wait (60 s) plus per-terminal waits and stagger; the unit exits as
            # soon as the snapshot is replayed.
            TimeoutStartSec = "15min";
          };
          # No restartTriggers: user units are not restarted on switch anyway
          # (agent-sandbox.nix's gap), and a mid-session re-run is inert via boot_id.
        })
      ])
      cfg.users
    );

    systemd.user.timers = builtins.listToAttrs (
      map (name:
        lib.nameValuePair "omp-resume-snapshot-${name}" {
          description = "Periodic omp-session snapshot for boot restore";
          wantedBy = ["timers.target"];
          unitConfig.ConditionUser = name;
          timerConfig = {
            # Past the restore oneshot's usual completion window; the pending marker covers
            # any overlap regardless.
            OnBootSec = "2min";
            OnUnitActiveSec = "1min";
            AccuracySec = "10s";
          };
        })
      cfg.users
    );
  };
}
