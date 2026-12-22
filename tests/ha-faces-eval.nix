# Offline eval FIXTURE for the movable HA faces (owner gate 2026-12-21, design
# /tmp/ha-single-url.txt; registry form 2026-12-22, design
# local://faces-abstraction.md §5): the REAL hp + akos01 toplevel unit files,
# grepped. Why eval and not the VM drill: the drill substitutes a synthetic
# fleet (no sops, no tailscale module, manage.omniroute=false), so the
# chain-gating of the CONNECTOR and ADVERTISEMENT units can only be asserted
# against the hosts' own built systems - which is exactly what the owner gate
# asks: every face unit is a chain member (WantedBy=ha-<res>.target) and NOT
# boot-wanted anywhere, on the ACTIVE host (hp) and the DORMANT host (akos01)
# alike (the config is identical by construction - that IS the argument:
# dormant = the promoter never started the target, never because the unit file
# differs). The python drill (tests/service-ha.py) keeps the chain-shape
# assertions it CAN make in the synthetic fleet; this check closes the
# production-config half cheaply: `nix build .#checks.x86_64-linux.ha-faces`.
#
# §5 parameterization: the per-face assertions iterate the RENDERED haFaces
# option of each host, so a new face is auto-covered; the literal omniroute
# pins stay (they are the byte-identity gate of the singleton->registry
# cutover). Also asserted here:
#  * litellm is gone from BOTH hosts' faces (retirement 2026-12-21),
#  * akos01's funnel exists (tailscale-funnel-traefik unit + the serve edge),
#  * the ha connector's ingress names ONLY the HA hostnames (never a hostname
#    that also lives on the always-on tunnel; vaultwarden/homepage absent -
#    they are tailnet-only faces),
#  * cross-host face PARITY (§5.4 - the replica-divergence guard),
#  * the service-graph auto-edges per tailscale face (§5.5),
#  * the HA homepage board: rendered config bytes equal the DERIVED face URL
#    options (no restated hostnames), PORT + allowed-hosts + boot-want of the
#    board unit, and the MAIN board's unit/yaml unchanged by the §1c renderer
#    extraction (§5.6/§5.7).
# `flake` is INJECTED (flake.nix passes `self`): a check's eval must stay pure
# and `getFlake` of the dirty working tree is impure by definition. The
# standalone fallback only answers when invoked outside the flake (nix eval -f).
{
  pkgsArg ? null,
  flake ? builtins.getFlake (toString ../.),
}: let
  pkgs =
    if pkgsArg != null
    then pkgsArg
    else flake.inputs.nixpkgs.legacyPackages.x86_64-linux;

  lib = pkgs.lib;

  sysFor = host: flake.nixosConfigurations.${host}.config.system.build.toplevel;

  unitOf = host: unit: "${sysFor host}/etc/systemd/system/${unit}";

  conf = host: flake.nixosConfigurations.${host}.config;

  # has-attr over a defaulted option table, spelled as a call so the list
  # items below stay paren-unambiguous (the `X ? name` infix needs two nestings
  # when X is itself a (conf host) selection - the parse failures 2026-12-22).
  absent = set: name: !builtins.hasAttr name set;
  present = set: name: builtins.hasAttr name set;

  facesOf = host: (conf host).MODULES.networking.haFaces;

  tsFacesOf = host: lib.filterAttrs (_: f: f.enable && f.tailscale.enable) (facesOf host);

  # Literal infix over the unit file (POSIX ERE has no (?s); the patterns
  # needed here are all literals anyway).
  grepFile = desc: host: unit: pat: expect: let
    out = builtins.readFile (unitOf host unit);
    hit = lib.hasInfix pat out;
  in
    if hit == expect
    then true
    else builtins.trace "MISSING/UNEXPECTED [${desc}] ${host}:${unit} pattern ${pat} (expect=${builtins.toString expect})" false;

  # the rendered cloudflared config the LIVE connector runs on each replica,
  # per tunnel (the registry's read-only output option - the SAME file the
  # --config ExecStart references)
  ingressOf = host: t: (conf host).MODULES.networking.haFaceIngressFiles.${t};
  ingressHp = ingressOf "hp" "ha";
  ingressAkos = ingressOf "akos01" "ha";
  # the RENDERED BYTES (readFile forces the store path; grepping the path
  # string itself would be the tautology these four lines first shipped as)
  ingressText = builtins.readFile ingressHp;

  hosts = ["hp" "akos01"];

  # §5.1 parameterized chain membership: one triple per enabled tailscale
  # face per host (unit name = tailscale-svc-<svcName>, gate =
  # ha-<resource>.target, guard = the resource's DRBD bind).
  chainAssertions = lib.concatMap (host:
    lib.mapAttrsToList (n: f: let
      unit = "tailscale-svc-${f.tailscale.svcName}.service";
    in
      grepFile "svc ${n} chain member" host unit "WantedBy=ha-${f.resource}.target" true
      && grepFile "svc ${n} PartOf" host unit "PartOf=ha-${f.resource}.target" true
      && grepFile "svc ${n} not boot-wanted" host unit "WantedBy=multi-user.target" false
      && grepFile "svc ${n} bind condition" host unit "ConditionPathIsMountPoint=${f.conditionPath}" true)
    (tsFacesOf host))
  hosts;

  # §5.5 auto-edges: the registry must have emitted one serviceGraph edge per
  # tailscale face, on both hosts, port 443, tailnet sources.
  edgeNamesPorts = host: let
    edges = (conf host).MODULES.security.serviceGraph.allow;
    want = map (n: {
      name = "tailscale-svc-${(facesOf host).${n}.tailscale.svcName}";
      ports = [(facesOf host).${n}.tailscale.httpsPort];
    }) (lib.attrNames (tsFacesOf host));
  in
    lib.all (w: lib.any (e: e.name == w.name && e.ports == w.ports) edges) want;

  # §5.4 cross-host parity: the face SET and the per-face gate-relevant
  # values (both data hosts are replicas - the divergence Rule 2 bans).
  faceShape = host: n: let
    f = (facesOf host).${n};
  in [f.enable f.tailscale.enable f.cloudflare.enable f.resource f.tailscale.svcName];
  parity = let
    hpFaces = lib.attrNames (facesOf "hp");
    akosFaces = lib.attrNames (facesOf "akos01");
  in
    hpFaces
    == akosFaces
    && lib.all (n: faceShape "hp" n == faceShape "akos01" n) hpFaces;

  # §5.6 the HA board: rendered services.yaml bytes must equal the DERIVED
  # option values (the face URL readOnly options + the funnel helper), i.e.
  # the board restates no hostname anywhere.
  boardText = host: builtins.readFile "${sysFor host}/etc/homepage-dashboard-ha/services.yaml";
  boardHrefSources = host: let
    hf = (conf host).MODULES.networking.haFaces;
  in [
    hf.omniroute.cloudflare.url
    hf.omniroute.tailscale.url
    hf.vaultwarden.tailscale.url
    # parenthesized: a list element followed by a `(`-starting element is an
    # APPLICATION in Nix syntax without separators
    (hf.homepageHa.tailscale.url)
    ((conf host).MODULES.networking.traefik.funnel.urlOf "/omp")
  ];
  # every tail546fb occurrence in the board yaml is exactly one derived URL's
  # occurrence: count them. 4 tailscale-derived (gateway face URL twice: href
  # + tile; the funnel URL carries one too, plus the board's own face tile) -
  # derive the expectation from the SAME sources instead of a magic number.
  boardDerivedOk = host: let
    t = boardText host;
    srcs = boardHrefSources host;
    # no face URL missing...
    every = lib.all (u: lib.hasInfix u t) srcs;
    # ...and no tailnet hostname beyond them: strip every derived URL, the
    # residue must contain zero "tail546fb" (a restated hostname fails here).
    residue = lib.foldl' (acc: u: lib.replaceStrings [u] [""] acc) t srcs;
  in
    every && !lib.hasInfix "tail546fb" residue;
  # §5.3 + §5.7: the byte-identity pins. All pre-existing literal assertions
  # stay verbatim (they ARE the gate); the main board gains its render pins
  # (the §1c extraction must not have changed a byte of it).
in rec {
  # debug/exported: the full expectation list (forcing THIS via
  # `builtins.filter (x: !x) fixture.items` evaluates every element, so each
  # grepFile failure traces its name - `all` short-circuits at the first
  # false and can hide every failure after it.
  items =
    chainAssertions
    ++ [
      # ---- literal omniroute chain pins (byte-identity gate, kept verbatim) --
      (grepFile "cf-ha chain member" "hp" "cloudflared-tunnel-ha.service" "WantedBy=ha-omniroute.target" true)
      (grepFile "cf-ha chain member" "akos01" "cloudflared-tunnel-ha.service" "WantedBy=ha-omniroute.target" true)
      (grepFile "svc chain member" "hp" "tailscale-svc-omniroute.service" "WantedBy=ha-omniroute.target" true)
      (grepFile "svc chain member" "akos01" "tailscale-svc-omniroute.service" "WantedBy=ha-omniroute.target" true)

      (grepFile "cf-ha not boot-wanted" "hp" "cloudflared-tunnel-ha.service" "WantedBy=multi-user.target" false)
      (grepFile "cf-ha not boot-wanted" "akos01" "cloudflared-tunnel-ha.service" "WantedBy=multi-user.target" false)
      (grepFile "svc not boot-wanted" "hp" "tailscale-svc-omniroute.service" "WantedBy=multi-user.target" false)
      (grepFile "svc not boot-wanted" "akos01" "tailscale-svc-omniroute.service" "WantedBy=multi-user.target" false)

      (grepFile "cf-ha bind condition" "hp" "cloudflared-tunnel-ha.service" "ConditionPathIsMountPoint=/var/lib/omniroute" true)
      (grepFile "cf-ha bind condition" "akos01" "cloudflared-tunnel-ha.service" "ConditionPathIsMountPoint=/var/lib/omniroute" true)
      (grepFile "svc bind condition" "hp" "tailscale-svc-omniroute.service" "ConditionPathIsMountPoint=/var/lib/omniroute" true)
      (grepFile "svc bind condition" "akos01" "tailscale-svc-omniroute.service" "ConditionPathIsMountPoint=/var/lib/omniroute" true)

      # the cutover must not have re-ordered the connector's unit deps either
      # (byte-level pins of the singleton's ExecStart/after shape; the serve/
      # drain bodies live in the writeShellScript ExecStart/Stop FILES the unit
      # only references by store path - they are not greppable here):
      (grepFile "cf-ha exec config" "hp" "cloudflared-tunnel-ha.service" "--config=" true)
      (grepFile "cf-ha after sops" "hp" "cloudflared-tunnel-ha.service" "sops-install-secrets.service" true)

      # ---- NEW faces exist as units on BOTH hosts (registry renderers fire;
      # the parametrized chainAssertions above already cover their trio - these
      # literal pins name the SPECIFIC chains, incl. homepageHa riding the
      # OMNIROUTE volume despite its own attr name) --------------------------
      (grepFile "vault svc unit" "hp" "tailscale-svc-vaultwarden.service" "WantedBy=ha-vaultwarden.target" true)
      (grepFile "vault svc unit akos" "akos01" "tailscale-svc-vaultwarden.service" "WantedBy=ha-vaultwarden.target" true)
      (grepFile "homepage svc unit" "hp" "tailscale-svc-homepage.service" "WantedBy=ha-omniroute.target" true)
      (grepFile "homepage svc unit akos" "akos01" "tailscale-svc-homepage.service" "WantedBy=ha-omniroute.target" true)
      # systemd joins the After= list on ONE line (space-separated), so pin the
      # tail of it rather than an `After=<unit>` prefix form.
      (grepFile "homepage svc app order" "hp" "tailscale-svc-homepage.service" "After=ha-omniroute.target tailscaled.service homepage-dashboard-ha.service" true)

      # ---- litellm retirement (2026-12-21): faces gone on both hosts. Read the
      # OPTION (the traefik unit writes dynamic config to its STATE dir, not the
      # toplevel, so the unit files cannot show routers) - the routers, dns and
      # cert all key off these tables. ------------------------------
      (absent ((conf "hp").MODULES.networking.traefik.services or {}) "litellm")
      (absent ((conf "akos01").MODULES.networking.traefik.services or {}) "litellm")
      (absent ((conf "hp").MODULES.networking.traefik.funnel.routes or {}) "omniroute-alias-litellm")

      # ---- akos01 funnel present (owner scope b): the serve unit exists on
      # BOTH hosts (host-pinned twin URLs). grepFile (readFile) rather than
      # pathExists: reading FORCES the toplevel build, pathExists on an unbuilt
      # derivation path would answer false regardless. -------------
      (grepFile "akos01 funnel unit" "akos01" "tailscale-funnel-traefik.service" "funnel traefik" true)
      (grepFile "hp funnel unit" "hp" "tailscale-funnel-traefik.service" "funnel traefik" true)

      # ---- the ha tunnel carries ONLY the ha hostname (the option table - the
      # ingress rules are baked into a store yaml referenced by ExecStart, so
      # the unit file cannot grep them; the generated yml content is asserted
      # through the same option both renderers consume) -------------------
      (present ((conf "hp").services.cloudflared.tunnels.ha.ingress or {}) "omniroute.akosp.app")
      (absent ((conf "hp").services.cloudflared.tunnels.ha.ingress or {}) "akosp.app")
      (absent ((conf "hp").services.cloudflared.tunnels.ha.ingress or {}) "m.akosp.app")

      # ---- §5.2 the tailnet-ONLY faces never grow a public hostname: absent
      # from the tunnel's ingress option table AND no per-resource tunnel unit
      # exists on either host (only tunnel `ha` renders).
      (absent ((conf "hp").services.cloudflared.tunnels.ha.ingress or {}) "vaultwarden.akosp.app")
      (absent ((conf "hp").services.cloudflared.tunnels.ha.ingress or {}) "homepage.akosp.app")
      (absent ((conf "hp").services.cloudflared.tunnels or {}) "ha-vaultwarden")
      (absent ((conf "akos01").services.cloudflared.tunnels or {}) "ha-vaultwarden")
      (! builtins.hasAttr "cloudflared-tunnel-ha-vaultwarden.service" ((conf "hp").systemd.services or {}))
      (! builtins.hasAttr "cloudflared-tunnel-ha-homepageHa.service" ((conf "hp").systemd.services or {}))

      # ---- fail-closed public path policy (owner bug 2026-12-22: the HA face
      # served the whole app - /login, /home, /api - because the rule was
      # hostname-only). Assert the ACTUAL bytes the connector runs (the
      # read-only haFaceIngressFiles option IS the --config ExecStart
      # references), on BOTH replicas, byte-identical (one tunnel, one ingress):
      # the omniroute rule carries the anchored /v1 regex AND the 404 catch-all
      # comes AFTER every hostname rule - cloudflared ingress is first-match, so
      # a catch-all above the hostname rule would kill the API too. ----
      (
        if ingressText == builtins.readFile ingressAkos
        then true
        else builtins.trace "MISSING [ingress replicas differ]" false
      )
      (
        if lib.hasInfix "\"path\":\"^/v1(/|$)\"" ingressText
        then true
        else builtins.trace "MISSING [omniroute path regex]" false
      )
      (
        if lib.hasInfix "omniroute.akosp.app" (builtins.head (builtins.split "http_status:404" ingressText))
        then true
        else builtins.trace "MISSING [catch-all after hostname rule]" false
      )
      # exactly ONE 404 (the trailing catch-all; a second one could only come
      # from a renderer bug - split yields prefix/match/suffix per occurrence)
      (
        if (builtins.length (builtins.split "http_status:404" ingressText)) == 3
        then true
        else builtins.trace "MISSING [not exactly one 404 catch-all]" false
      )

      # ---- §5.4 cross-host face parity (replica-divergence guard) -----------
      parity

      # ---- §5.5 service-graph auto-edges present with the right ports -------
      (edgeNamesPorts "hp")
      (edgeNamesPorts "akos01")
      # and omniroute's edge kept its exact shape (name/ports unchanged => no
      # Suricata SG-DRIFT delta from the cutover):
      (lib.any (e: e.name == "tailscale-svc-omniroute" && e.ports == [443] && e.from == ["100.64.0.0/10" "fd7a:115c:a1e0::/48"]) ((conf "hp").MODULES.security.serviceGraph.allow))

      # ---- §5.6 the HA board renders (fixture forces the toplevel paths) and
      # every href equals a DERIVED option value; the board unit carries the
      # face hostname + its own port, and is boot-wanted (the BOARD always
      # answers; only its FACE is chain-gated).
      (boardDerivedOk "hp")
      (boardDerivedOk "akos01")
      (grepFile "ha board boot-wanted" "hp" "homepage-dashboard-ha.service" "WantedBy=multi-user.target" true)
      (grepFile "ha board port" "hp" "homepage-dashboard-ha.service" "PORT=8083" true)
      (grepFile "ha board allowed host" "hp" "homepage-dashboard-ha.service" "HOMEPAGE_ALLOWED_HOSTS=localhost,127.0.0.1,homepage.tail546fb.ts.net" true)
      (grepFile "ha board config dir" "hp" "homepage-dashboard-ha.service" "HOMEPAGE_CONFIG_DIR=/etc/homepage-dashboard-ha" true)
      (grepFile "ha board static uid" "hp" "homepage-dashboard-ha.service" "User=homepage-dashboard-ha" true)

      # ---- §5.7 MAIN-board regression: the renderBoard extraction changed no
      # byte the old renderer emitted (host-pinned tiles still host URLs, the
      # unit still the same shape, the grouping still renders).
      (grepFile "main board port" "hp" "homepage-dashboard.service" "PORT=8082" true)
      (
        let
          t = builtins.readFile "${sysFor "hp"}/etc/homepage-dashboard/services.yaml";
          # the main board's ONLY legitimate tailnet spellings are the Funnel
          # URLs (host-pinned <host>.<tailnet> - the mdbook tile; pre-existing,
          # not a face); strip every funnel baseUrl, the residue must hold no
          # tailnet name and no face hostname either direction (the two boards
          # differ by spelling exactly as designed).
          residue = lib.replaceStrings [((conf "hp").MODULES.networking.traefik.funnel.baseUrl)] [""] t;
        in
          lib.hasInfix "https://omniroute.hp" t
          && lib.hasInfix "AI & Agents" t
          && !lib.hasInfix "tail546fb" residue
          && !lib.hasInfix "omniroute.akosp.app" t
      )
    ];

  all = builtins.all (x: x) items;

  # The acceptance gate the string-greps cannot be fooled by: feed the ACTUAL
  # rendered config to cloudflared's own ingress validator (2026-12-22, the
  # path-policy fix). BUILDING this runs `cloudflared tunnel ingress
  # validate`; a malformed regex or a missing final catch-all fails the check.
  # Offline: validate parses rules locally, no tunnel contact.
  ingressValidate =
    pkgs.runCommand "ha-ingress-cloudflared-validate" {
      nativeBuildInputs = [pkgs.cloudflared];
    } ''
      cloudflared --config ${ingressHp} tunnel ingress validate
      touch "$out"
    '';

  # The traefik dynamic config file name (what services.traefik writes) is
  # traefik-config.yml; if the pin ever renames it, the readFile above fails
  # LOUDLY at build - which is the assertion working, not a bug.
  unitPaths = {
    cfHaHp = unitOf "hp" "cloudflared-tunnel-ha.service";
    cfHaAkos = unitOf "akos01" "cloudflared-tunnel-ha.service";
    svcHp = unitOf "hp" "tailscale-svc-omniroute.service";
    svcAkos = unitOf "akos01" "tailscale-svc-omniroute.service";
  };
}
