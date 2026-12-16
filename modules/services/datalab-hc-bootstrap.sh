#!/bin/sh
# datalab-hc bootstrap - the fleet-managed herdr-core (hc) install for the TU
# datalab cluster (source of truth: modules/services/datalab-hc-bootstrap.sh,
# read by modules/services/datalab-harness.nix and executed idempotently at every
# harness pane start; run by hand over `datalab-harness` ssh equally fine).
#
# Why it exists (owner ask 2026-12-16): omp agents run on datalab (slurm-head-4,
# outside this flake - nothing here is systemd-installed or survives by right),
# and they must be able to spawn subagents / talk to each other through hc. That
# needs a per-user herdr-core on the head. The TU constraint (module header):
# nothing on datalab may outlive the sessions, so the core carries an
# idle-watchdog: when NO hc terminal is live AND no tmux session of this user
# exists anymore (i.e. every agent/harness session is gone), the watchdog stops
# the core and retires itself. A still-connected laptop never keeps the core
# alive past its last session; the next hc call (auto-start) or the next pane
# bootstrap brings it back.
#
# Version pins pair with this flake's nixpkgs-unstable herdr-core (0.1.23 on
# 2026-12-16). Upstream ships static-pie Linux binaries; bump VER+SHA together
# with the flake pin (values from https://releases.herdr.dev/core/<VER>/manifest.json,
# linux-x86_64 entry; the SKILL sha is skills/herdr-core/SKILL.md at the tag).
set -e

VER=0.1.23
# slurm-head-4 measured x86_64 (uname -m) 2026-12-16.
TAR_URL="https://releases.herdr.dev/core/$VER/herdr-core-linux-x86_64.tar.gz"
TAR_SHA="c2779a183d8dae5183e08a3492b7fcb24e95d5da26386428365a884a9c02066d"
SKILL_URL="https://raw.githubusercontent.com/herdrdev/herdr-core/v$VER/skills/herdr-core/SKILL.md"
SKILL_SHA="677e9f2e21f13a3ecf11708fc50211373fda7e50251e7e0cb303707ac8eed70a"

BIN="$HOME/.local/bin"
REAL="$BIN/herdr-core"
LIBEX="$HOME/.local/libexec"
W="$LIBEX/datalab-hc-watch.sh"
E="$LIBEX/datalab-hc-ensure.sh"

# 1. the pinned core binary (idempotent; a stale/foreign version is replaced).
if [ ! -x "$REAL" ] || [ "$("$REAL" --version 2>/dev/null || true)" != "hc $VER" ]; then
  TMP=$(mktemp -d)
  # shellcheck disable=SC2064
  trap "rm -rf $TMP" EXIT
  if curl -fsSL "$TAR_URL" -o "$TMP/hc.tgz" \
     && echo "$TAR_SHA  $TMP/hc.tgz" | sha256sum -c - >/dev/null 2>&1 \
     && tar xzf "$TMP/hc.tgz" -C "$TMP" && [ -x "$TMP/herdr-core" ]; then
    mkdir -p "$BIN"
    # cp-over-then-mv (same ETXTBSY reason as the hc wrapper below: a running
    # core holds $REAL open; mv swaps the name, the live process keeps its inode).
    cp "$TMP/herdr-core" "$REAL.new" && chmod 0755 "$REAL.new" \
      && mv -f "$REAL.new" "$REAL" \
      && echo "datalab-hc: hc $VER installed" \
      || { rm -f "$REAL.new"; echo "datalab-hc: install FAILED" >&2; }
  else
    echo "datalab-hc: download/verify FAILED (continuing without install)" >&2
  fi
fi
[ -x "$REAL" ] || exit 0

# 2. the hc wrapper: every hc call (including a bare `hc run` that auto-starts an
#    unsupervised core) re-arms the watchdog. Real binary stays herdr-core.
# Temp+mv, never cat>: a previous install left hc as a SYMLINK into the running
# herdr-core binary, and `cat >` follows it -> ETXTBSY on the live exec image
# killed this script mid-bootstrap (measured on slurm-head-4 2026-12-16).
mkdir -p "$LIBEX"
cat > "$BIN/hc.tmp" <<'HCEOF'
#!/bin/sh
"$HOME/.local/bin/herdr-core" "$@"
rc=$?
[ "${HC_NO_ENSURE:-}" = 1 ] || sh "$HOME/.local/libexec/datalab-hc-ensure.sh" >/dev/null 2>&1 &
exit $rc
HCEOF
chmod 0755 "$BIN/hc.tmp"
mv -f "$BIN/hc.tmp" "$BIN/hc"

# 3. the watchdog: stops the core when both session kinds are gone.
mkdir -p "$LIBEX"
cat > "$W" <<'WEOF'
#!/bin/sh
# datalab-hc-watch: retire the core when no hc terminal is live AND no tmux
# session of this user exists (owner ask 2026-12-16: the core must die with the
# last agent/terminal session, never linger on the shared cluster). 3 ticks of
# grace so a pane between `hc server start` and its first `hc run` is not raced.
BIN="$HOME/.local/bin/herdr-core"
IDLE=0
while :; do
  sleep 5
  S="$(HC_NO_ENSURE=1 "$BIN" server status --json 2>/dev/null)" || S=""
  [ -n "$S" ] || exit 0
  LIVE="$(printf '%s' "$S" | sed -n 's/.*"live":[[:space:]]*\([0-9][0-9]*\).*/\1/p')"
  if [ "${LIVE:-1}" = "0" ] && ! tmux ls >/dev/null 2>&1; then
    IDLE=$((IDLE + 1))
  else
    IDLE=0
  fi
  if [ "$IDLE" -ge 3 ]; then
    HC_NO_ENSURE=1 "$BIN" server stop >/dev/null 2>&1 || true
    exit 0
  fi
done
WEOF
chmod 0755 "$W"

# 4. the re-arm helper (spawn-once). The watchdog must OUTLIVE the pane/ssh that
#    spawned it (else killing one harness drops the watcher while others live:
#    measured 2026-12-16, a setsid child died with its ssh session scope even
#    though it was still needed for the remaining sessions). Prefer the user
#    slice via systemd-run --user (datalab's manager runs without linger, so it
#    still dies at real logout - the reaper's job); plain setsid is the fallback.
cat > "$E" <<'EEOF'
#!/bin/sh
BIN="$HOME/.local/bin/herdr-core"
W="$HOME/.local/libexec/datalab-hc-watch.sh"
# only care when a core actually lives (status answers); start none here.
if ! HC_NO_ENSURE=1 "$BIN" server status --json >/dev/null 2>&1; then exit 0; fi
# pgrep brackets: never match the caller whose argv names the pattern.
if pgrep -u "$(id -u)" -f '[d]atalab-hc-watch' >/dev/null 2>&1; then exit 0; fi
if command -v systemd-run >/dev/null 2>&1 \
   && systemd-run --user --quiet --collect --unit=datalab-hc-watch \
        /bin/sh "$W" >/dev/null 2>&1; then
  exit 0
fi
setsid nohup sh "$W" >/dev/null 2>&1 &
exit 0
EEOF
chmod 0755 "$E"

# 5. the omp skill pack (upstream SKILL.md at the tag; omp scans
#    ~/.omp/agent/skills - same shape the fleet's /etc/agent-skills linkfarms).
SKD="$HOME/.omp/agent/skills/herdr-core"
mkdir -p "$SKD"
if [ ! -f "$SKD/SKILL.md" ] \
   || ! echo "$SKILL_SHA  $SKD/SKILL.md" | sha256sum -c - >/dev/null 2>&1; then
  TMP2=$(mktemp)
  if curl -fsSL "$SKILL_URL" -o "$TMP2" \
     && echo "$SKILL_SHA  $TMP2" | sha256sum -c - >/dev/null 2>&1; then
    install -m 0644 "$TMP2" "$SKD/SKILL.md"
    echo "datalab-hc: herdr-core skill installed"
  fi
  rm -f "$TMP2"
fi

# 6. core up + watchdog armed.
HC_NO_ENSURE=1 "$REAL" server start >/dev/null 2>&1 || true
sh "$E"
