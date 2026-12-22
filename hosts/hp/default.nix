{
  config,
  lib,
  ...
}: {
  imports = [./hardware-configuration.nix];

  MODULES.networking.tailscale.hostIP = "100.92.36.52";
  # hp is the fleet's TAILNET POLICY AUTHORITY (modules/networking/tailscale-policy.nix):
  # its evaluated config renders the complete Tailscale policy file (grants, tagOwners,
  # host aliases, native tests) plus the tailnet split-DNS desired state, and the ONLY
  # copy of the Cloud API writer token lives here (sops `tailscale_api_access_token`,
  # 0400 root). Applying is operator-driven: `sudo tailscale-sync check|plan|validate|apply`
  # (RUNBOOK/RUNBOOK-tailscale-policy.md). Nothing pushes on boot/activation/rebuild.
  # tag:server (2026-12-19): the servers' grouping label (hp, akos01, pi1/pi2/pi3 once
  # enrolled) - marker only; this already-enrolled node re-tags via the reviewed reconcile
  # noted at tagOwners."tag:server" below, never on rebuild.
  MODULES.networking.tailscale.tags = ["tag:management" "tag:private-ingress" "tag:dns" "tag:route" "tag:server"];
  MODULES.networking.tailscalePolicy = {
    enable = true;
    authority = "hp";
    tailnet = "tail546fb.ts.net"; # the Cloud API wants the full MagicDNS domain (bare tail546fb 404s)
    # Whitelist posture (owner call 2026-12-08): fleet.enable stays on for the
    # inventory machinery (aliases, split-DNS zones, the 8888 overreach control) but the
    # legacy "every member reaches every peer" grants+tests are OFF - what is not listed
    # below is denied by Tailscale itself, and the generated deny-tests pin it.
    fleet.enable = true;
    fleet.defaultGrants = false;
    serverMesh = {
      enable = true;
      members = ["hp" "akos01"];
      # strict (owner choice 2026-12-08): "everyone may reach baumit" collides with
      # "servers dial nothing" because grants have no except-clause - strict keeps the
      # servers' isolation provable and lists who may reach a leaf (management devices).
      strictEgress = true;
      # The complete list of server->device dials the fleet actually runs (from the
      # 2026-12-08 exposure audit's flow table - each entry has a live consumer):
      #   tcp:22     hp -> legion5 znapzend replica push (hosts/legion5 znapzend jobs)
      #   tcp/udp:22000  hp/akos01 -> legion5,phone syncthing BEP (notes vault; the phone
      #                  is a direct peer so notes arrive with legion5 off)
      #   tcp:3003   akos01 -> legion5 immich machine-learning dispatch (immich.nix's
      #                  priority-sorted machineLearning.urls)
      #   tcp:11434  hp -> legion5 ollama provider (omniroute.nix's seeded connections)
      # Anything else a server dials toward a personal device is denied AND pinned
      # denied by the generated tests.
      opsPorts = ["tcp:22" "tcp:22000" "udp:22000" "tcp:3003" "tcp:11434"];
    };
    # the tailnet's real inventory (console GET 2026-12-08: all under AkosPapp@github).
    # Roles key on device aliases - one user owns every machine, so a user/group
    # selector could not separate the leaf devices from the admin ones.
    deviceRules = [
      {
        name = "legion5";
        ips = ["100.126.232.60"];
        role = "management";
        doc = "the laptop: full admin reach (also the znapzend replica target hp -> :22/:22000).";
      }
      {
        name = "phone";
        ips = ["100.113.16.42"];
        role = "management";
        doc = "the Android phone: full admin reach incl. the lab robots via hp's subnet route (Termius + the robot apps).";
      }
      # The iPad node (100.94.88.9, key EXPIRED 2026-08-28, offline since 2026-11-07) is
      # deliberately NOT listed: unlisted = it reaches nothing and nothing reaches it.
      # Add a management rule for it if it comes back; better, `tailscale remove` it.
      {
        # The Baumit J3011 wall terminal (owner call 2026-12-08: reachable by everyone
        # else, starts nothing). No tailnet port answers a plain scan today (2026-12-08:
        # 21/22/80/443/502/8080/9100... all closed) - dports is the reachable-when-listening
        # allowlist; extend it when the device actually opens a service.
        name = "baumit-j3011";
        ips = ["100.77.76.25"];
        role = "inbound-only";
        # assigned via the API 2026-12-08 (the policy now owns tag:baumit, so the console
        # accepts it); declared here so `tailscale-sync tags` sees ok, not DRIFT.
        tags = ["tag:baumit"];
        dports = [
          "tcp:80"
          "tcp:443" # the web configuration UI, if/when enabled
          "tcp:21"
          "tcp:22" # service/firmware transfer paths (FTP/ssh) if enabled
          "tcp:502" # Modbus TCP, the industrial side, if bridged
          "tcp:8080-8090"
        ];
        icmpReach = true;
        denyTargets = [
          # the leaf must never be a foothold toward the robot net behind hp's subnet route
          "10.210.0.10:22"
          "10.210.0.50:22"
        ];
        doc = "Baumit terminal: servers provably never dial it (strict); management reaches it; the rest of the tailnet reaches it once strictEgress is relaxed or it gets its own tag - see RUNBOOK-tailscale-policy.md.";
      }
    ];
    grants = [
      # The J3011 dev box must reach hp's PUBLIC Funnel services (e.g. the omp install
      # endpoint https://hp.tail546fb.ts.net:8443/install/...). The Funnel is public, so
      # in principle it could fetch it over the open internet - but the device runs
      # tailscale-managed DNS (`tailscale set --accept-dns=true`, resolv.conf -> 100.100.100.100),
      # and MagicDNS only publishes a peer into the node's netmap when the ACL makes them
      # MUTUALLY reachable. As an inbound-only leaf with no outbound grant, `hp` is absent
      # from the Jetson's netmap, so `hp.tail546fb.ts.net` answers NXDOMAIN and does NOT
      # fall through to the public `ts.net` resolver (measured on the Jetson 2026-12-08).
      # This grant puts hp back in the netmap (MagicDNS then resolves it to 100.92.36.52,
      # and the connection rides the tailnet to tailscaled's funnel proxy) - the tight,
      # reviewable way to "let the leaf reach the Funnel by name". dst=hp (the listener
      # host), ip = the funnel/https/http ports ONLY - not general server reach.
      # A second host with the same need would move this into the module as a role option;
      # today it is one host's one value, so it stays a host grant (Rule 1/2).
      {
        src = ["tag:baumit"];
        dst = ["hp"];
        ip = ["tcp:8443" "tcp:443" "tcp:80"];
        doc = "The J3011 (tag:baumit) reaches hp's Funnel/HTTPS ports by name (public installer endpoint; needs the tailnet grant for MagicDNS to publish hp into its netmap - 2026-12-08).";
      }
      # ---- service-HA DRBD replication lanes (2026-12-20, additive-only) ----
      # Witnesses enrol pre-tagged (tag:ha-witness - pi1/pi2 live since 2026-12-19/20);
      # the tag is their durable identity, so these grants never name IPs that a
      # re-enrolment would change. Every port comes from the PORTS registry that
      # hosts/witnesses/pi.nix renders the drbd resources from (one minor per
      # resource, per the DRBD 9 replication plan). Nothing here gives a witness
      # ssh/API reach, and nothing here gives any non-witness a path to a witness.
      {
        src = ["tag:ha-witness"];
        dst = ["hp" "akos01"];
        ip = ["tcp:${toString config.PORTS.drbdVaultwarden}" "tcp:${toString config.PORTS.drbdOmniroute}"];
        doc = "DRBD replication (2026-12-20): witnesses dial the two data hosts' replication ports only (vaultwarden ${toString config.PORTS.drbdVaultwarden}, omniroute ${toString config.PORTS.drbdOmniroute}). Witness role is diskless quorum - no ssh, no service API, no other port.";
      }
      {
        src = ["hp" "akos01"];
        dst = ["tag:ha-witness"];
        ip = ["tcp:${toString config.PORTS.drbdVaultwarden}" "tcp:${toString config.PORTS.drbdOmniroute}"];
        doc = "DRBD replication (2026-12-20): the data hosts dial the witnesses' replication ports only (DRBD peers connect both directions). Deliberately NOT the server mesh ipset - a witness carries no data, so the mesh's *:* must never extend to it; this is the only server->witness path that exists.";
      }
      {
        src = ["tag:ha-witness"];
        dst = ["tag:ha-witness"];
        ip = ["tcp:${toString config.PORTS.drbdVaultwarden}" "tcp:${toString config.PORTS.drbdOmniroute}"];
        doc = "DRBD replication (2026-12-20): witness<->witness on the two replication ports (peer connections in the 5-node resource). tag-to-tag on one grant is still the replication ports ONLY - never a witness mesh on anything else.";
      }
      # The gateway's movable tailnet face (2026-12-21): every member device
      # reaches svc:omniroute on its declared 443 (the MagicDNS name
      # https://omniroute.<tailnet>/ resolves to the service's TailVIP; control
      # routes only to the host currently advertising it - which by
      # modules/networking/ha-faces.nix construction is exactly the
      # DRBD-Primary). autogroup:member = the untagged devices (legion5, phone,
      # future laptops): tagged devices are deliberately NOT widened here -
      # hp/akos01 run the gateway locally, witnesses and baumit keep zero
      # service-plane reach (the ha-witness-* pins assert exactly that absence
      # and stay green: the witness tag is not a member).
      {
        src = ["autogroup:member"];
        dst = ["svc:omniroute"];
        ip = ["tcp:443"];
        doc = "Members reach the DRBD-gated gateway service svc:omniroute:443 (the tailnet-native HA URL; the advertisement itself is chain-gated, so reach follows the volume).";
      }
      # The two faces the haFaces registry added 2026-12-22 (design
      # local://faces-abstraction.md §7): same shape as the omniroute grant
      # above - members to the svc VIP on its declared 443, reach follows the
      # chain-gated advertisement. The vault is tailnet-ONLY by owner call (no
      # CF face ever); the homepage board's face rides the omniroute volume.
      # One-time server-side half (NOT this file's job): the svc objects must
      # exist via the API create (RUNBOOK-tailscale-policy.md "Services") -
      # tailscale-sync validates svc: destinations, never creates them.
      {
        src = ["autogroup:member"];
        dst = ["svc:vaultwarden"];
        ip = ["tcp:443"];
        doc = "Members reach the DRBD-gated vault service svc:vaultwarden:443 (2026-12-22 faces registry: tailnet-only face, advertisement chain-gated on ha-vaultwarden.target).";
      }
      {
        src = ["autogroup:member"];
        dst = ["svc:homepage"];
        ip = ["tcp:443"];
        doc = "Members reach the HA board's tailnet face svc:homepage:443 (2026-12-22 faces registry: https://homepage.<tailnet>/, advertisement chain-gated on ha-omniroute.target - the board follows the gateway volume).";
      }
    ];
    checks = {
      # The owner's own ask (2026-12-08): ssh from the phone into the laptop. The
      # management role already allows it; pinned as a native test so a future console
      # edit that drops the role fails Tailscale's own validation.
      phone-ssh-legion5 = {
        doc = "The phone must always be able to ssh the laptop (owner workflow).";
        src = "phone";
        proto = "tcp";
        accept = ["legion5:22"];
      };
      legion5-ssh-hp = {
        doc = "The laptop must always be able to ssh hp (operator login path).";
        src = "legion5";
        proto = "tcp";
        accept = ["hp:22"];
      };
      # Pinned counterpart of the funnel grant above: if a console edit drops tag:baumit's
      # path to hp's installer port, validation fails (MagicDNS would hide hp again).
      baumit-funnel-hp = {
        doc = "The J3011 (tag:baumit) reaches hp:8443 (the public installer Funnel) - and by it hp stays in the Jetson's netmap so MagicDNS resolves hp.tail546fb.ts.net.";
        src = "tag:baumit";
        proto = "tcp";
        accept = ["hp:8443"];
      };
      # ---- deny pins (2026-12-17). Each mirrors a boundary the CURRENT grant set already
      # enforces (grants are additive with no deny, so every src below genuinely holds no
      # path to its deny dst - the counterpart of a named grant, never new semantics).
      # The ops back-reach grant is PORT-scoped: akos01 may dial the laptop's replication
      # ports (opsPorts) and nothing else. 51820 is the wireguard/NetBird data port hp's
      # own VPN stack uses: a server must never grow a path to a laptop-hosted tunnel.
      akos01-no-vpn-dial = {
        doc = "Servers start nothing beyond opsPorts (the 22/22000/3003/11434 replication list): akos01 must never dial the laptop's VPN data port - pins the ops back-reach grant's port scope against a widened list or a mesh-style *:* toward devices.";
        src = "akos01";
        proto = "tcp";
        deny = ["legion5:51820"];
      };
      # The robot/PLC plane (r4uai* @ 10.210.0.0/24, behind hp's lanTransit route) is
      # crossed from the tailnet ONLY by management devices (their `*` dst covers approved
      # routes - the phone's robot apps are the live consumer). The generated leaf pins
      # cover the J3011 side; this is the server-side counterpart: a compute server that
      # is ever rooted must still hold no policy path into the lab net.
      akos01-no-robot-net = {
        doc = "Robot/PLC boundary: akos01 holds no grant to hp's advertised 10.210.0.0/24 (r4uai* ssh); the robot net is reachable via tailnet from management devices only, never as a server-side pivot.";
        src = "akos01";
        proto = "tcp";
        deny = ["10.210.0.10:22" "10.210.0.50:22"];
      };
      # The iPad node (100.94.88.9, key EXPIRED 2026-08-28, offline since 2026-11-07) is
      # deliberately unlisted in deviceRules - "unlisted = it reaches nothing and nothing
      # reaches it" is doctrine stated in the block above, pinned here. A test
      # src naming an unenrolled/unknown node fails validation, so the assertion runs
      # from a concrete listed src toward the retired node's IP (raw IPs are legal test
      # destinations - the generated robot denyTargets prove it). Delete this check in
      # the SAME change that re-enrolls the iPad.
      retired-ipad-reaches-nothing = {
        doc = "The expired iPad node (100.94.88.9) stays reachable by nobody: unlisted is deny-by-default, pinned - re-enrollment must come with its own management rule, not a silent accept.";
        src = "akos01";
        proto = "tcp";
        deny = ["100.94.88.9:22" "100.94.88.9:443"];
      };
      # The funnel grant (tag:baumit -> hp tcp:80/443/8443) is documented as "not general
      # server reach"; the generated 8888 controls prove the leaf holds no dashboard, but
      # the fleet's real tailnet-facing planes are prometheus/loki (both servers) - pin
      # them, so a widened dst or a future member-default grant reddens validation.
      leaf-no-observability-plane = {
        doc = "The J3011 leaf never touches Prometheus/Loki on either server: the funnel grant is installer ports on hp only, not observability reach - and no future default-member grant may quietly give the industrial terminal scrape access.";
        src = "baumit-j3011";
        proto = "tcp";
        deny = ["hp:8009" "hp:8031" "akos01:8009" "akos01:8031"];
      };
      # PORTS.corootAlerts (8144) is the one fleet listener deliberately open on
      # tailscale0 (firewall.interfaces.tailscale0.allowedTCPPorts) - its only declared
      # caller is akos01's Coroot via the mesh grant. Pin that the leaf terminal (and
      # with it any console-widened tag grant) can neither push nor probe it.
      leaf-no-alert-webhooks = {
        doc = "The Coroot alert receiver on hp's tailscale0 (8144) is machine-to-machine (akos01 via the mesh grant); the inbound-only J3011 must never reach it.";
        src = "baumit-j3011";
        proto = "tcp";
        deny = ["hp:8144"];
      };
      # The ssh absence for the leaf alias is generated (inbound-baumit-j3011-leaf-no-outbound);
      # this pins the TAG selector the funnel grant actually keys on: whoever/whatever
      # ENROLLS CARRYING tag:baumit inherits web-installer reach only - the tag itself is
      # never a management identity (contrast tag:management's `*` dst).
      tag-baumit-is-web-only = {
        doc = "tag:baumit grants hp's installer ports and nothing else: the tag carries zero management reach (ssh), so enrollment as a Baumit leaf can never pivot into the servers.";
        src = "tag:baumit";
        proto = "tcp";
        deny = ["hp:22"];
      };
      # Permanent pin (2026-12-19): tag:server takes akos01 out of the untagged pool the
      # generated members-no-overreach-* controls draw their src from, so the generator
      # moves that legion5 control to another representative member. The live policy holds
      # the akos01-sourced twin, and apply hard-blocks ANY live test removal - pinning the
      # akos01 edge verbatim keeps the bytes (and this src's guarantee: the tagged server
      # holds no path to the laptop's loopback-bound dashboard either) while the generated
      # twin stays on top. Same key, same src, same deny, same doc as the generator emits.
      "members-no-overreach-legion5-akos01" = {
        doc = "No accidental broad grant on legion5: the dashboard port is loopback-bound; src akos01 holds no grant to it.";
        src = "akos01";
        proto = "tcp";
        deny = ["legion5:8888"];
      };
      # Positive half of the svc:omniroute grant above (2026-12-21). Native
      # tests reject autogroup as src (module comment), so the concrete pin is
      # the laptop - if the grant is ever dropped, THIS reddens validation.
      "member-svc-omniroute" = {
        doc = "The tailnet's gateway service answers on its declared port (the movable URL's ACL half; svc routing itself follows the chain-gated advertisement).";
        src = "legion5";
        proto = "tcp";
        accept = ["svc:omniroute:443"];
      };
      # The twins for the faces added 2026-12-22 (haFaces registry): a console
      # edit dropping either grant reddens these (svc: destinations are legal
      # native-test destinations - tailscale-policy.nix's preflight note, found
      # 2026-12-21 when the first svc: test went in).
      "member-svc-vaultwarden" = {
        doc = "The tailnet's vault service answers on its declared port (the tailnet-only face's ACL half).";
        src = "legion5";
        proto = "tcp";
        accept = ["svc:vaultwarden:443"];
      };
      "member-svc-homepage" = {
        doc = "The tailnet's HA-board face answers on its declared port (the board follows the gateway volume; svc routing follows the chain-gated advertisement).";
        src = "legion5";
        proto = "tcp";
        accept = ["svc:homepage:443"];
      };
      # ---- DRBD witness boundary pins (2026-12-20) ----
      # src tag:ha-witness resolves TODAY (pi1/pi2 enrolled carrying it), so the
      # validator evaluates these against the real grant set: each deny is the
      # proven absence of an allow (grants are additive; if any future grant
      # ever hands a witness one of these ports, validation REDDENS before the
      # bytes can ship). The accept pair pins the positive half.
      "ha-witness-drbd-hp" = {
        doc = "Witnesses reach hp on the DRBD ports (positive half of the replication lane).";
        src = "tag:ha-witness";
        proto = "tcp";
        accept = ["hp:${toString config.PORTS.drbdVaultwarden}" "hp:${toString config.PORTS.drbdOmniroute}"];
      };
      "ha-witness-drbd-akos01" = {
        doc = "Witnesses reach akos01 on the DRBD ports (positive half of the replication lane).";
        src = "tag:ha-witness";
        proto = "tcp";
        accept = ["akos01:${toString config.PORTS.drbdVaultwarden}" "akos01:${toString config.PORTS.drbdOmniroute}"];
      };
      "ha-witness-no-ssh" = {
        doc = "A witness is a quorum voter, never an operator shell: tag:ha-witness holds NO ssh path to either data host - enrollment compromise must not pivot into the servers.";
        src = "tag:ha-witness";
        proto = "tcp";
        deny = ["hp:22" "akos01:22"];
      };
      "ha-witness-no-service-api" = {
        doc = "Witnesses reach no service plane: neither Traefik ingress nor the apps' own ports (omniroute ${toString config.PORTS.omniroute} / vaultwarden ${toString config.PORTS.vaultwarden}) are grantable to tag:ha-witness by any replication-lane widening.";
        src = "tag:ha-witness";
        proto = "tcp";
        deny = ["hp:443" "akos01:443" "hp:${toString config.PORTS.omniroute}" "akos01:${toString config.PORTS.vaultwarden}"];
      };
      "ha-witness-no-lateral" = {
        doc = "Witnesses hold no path to personal/management devices or the leaf - the DRBD lane is hp/akos01 and nothing else.";
        src = "tag:ha-witness";
        proto = "tcp";
        deny = ["legion5:22" "phone:22" "baumit-j3011:80"];
      };
      # (The mirror assertion - hp/akos01 dial a witness on 7790/7791 ONLY - is not
      # expressible as a native test: the grammar rejects a `tag:...:port` destination
      # (preflight 2026-12-20), and concrete witness IPs churn on re-enrolment. The
      # server->witness grant's own port list is the boundary; widening it reddens the
      # pins above via the SAME future grant.)
    };
    # Declared so the device can CARRY tag:baumit once this policy is live (the Cloud API
    # refuses tags no tagOwners entry permits - verified 2026-12-08: POST -> 400
    # "invalid or not permitted"). The whitelist itself keys on the alias, which works
    # today with no tagging at all; the tag is the durable identity if the IP moves.
    tagOwners."tag:baumit" = ["autogroup:admin"];
    # tag:server + tag:ha-witness (2026-12-19): MARKER ONLY, admin-assigned (like tag:baumit) - no grant keys on them, never a full-mesh/*:* twin.
    # Pi identity: single-use pre-tagged enrollment key sealed outside Nix; manual fallback `tailscale up --advertise-tags=tag:server,tag:ha-witness`.
    # Already-enrolled hp/akos01: tags change only via the reviewed `tailscale-sync tags --apply` reconcile (a console identity change), never on rebuild.
    tagOwners."tag:server" = ["autogroup:admin"];
    tagOwners."tag:ha-witness" = ["autogroup:admin"];
    # Console sections adopted VERBATIM before the first apply (2026-12-08) - the policy
    # endpoint replaces the WHOLE file, so anything live-and-load-bearing must live here
    # or apply silently deletes it. `plan` had marked both "KEPT UNMANAGED" (a warning,
    # not a promise). The routes are exactly what hp advertises through the tuvpn server's
    # lanTransit set (the TU tunnel's return path for the tailnet); dropping the
    # approval would strand the TU prefixes on the next route re-advertisement. The
    # funnel nodeAttr is the console default that lets members run Funnel on their own
    # devices - Traefik's funnel entry point on hp rides it.
    autoApprovers.routes = {
      # tag:route ADDED 2026-12-20 next to the preserved autogroup:member: a tagged
      # hp (its declared role tag - MODULES.networking.tailscale.tags) re-advertising
      # the TU prefixes must not land in needs-approval silence (tagged devices leave
      # autogroup:member, per the module's test-pool note). Witnesses/data servers
      # carry tag:server, NOT tag:route, so the Pi fleet gains no auto-approval.
      "128.130.0.0/15" = ["autogroup:member" "tag:route"]; # TU Wien
      "193.170.72.0/21" = ["autogroup:member" "tag:route"]; # TU lab net
    };
    autoApprovers.services = {
      # The DRBD data hosts advertise the svc faces only while the promoter
      # chain runs on them (modules/networking/ha-faces.nix); without
      # auto-approval every failover would strand the tailnet URL on a
      # pending-console-approval advertisement - the whole point of the service
      # is zero-touch movement. tag:server is exactly the two data hosts' tag
      # (hosts/*/default.nix tailscale.tags; the Pi witnesses carry it too as
      # of their enrollment - they have NO chain and no gateway, so they can
      # never advertise: the capability is bounded by who can start the unit,
      # not by who may be approved). 2026-12-21; vaultwarden + homepage added
      # 2026-12-22 with the haFaces registry (one entry per svc: face -
      # WITHOUT the line, a failover's new endpoint waits for MANUAL approval).
      # The literal names match the grants + checks above (and the face defs'
      # tailscale.svcName) - keep them in step.
      "svc:omniroute" = ["tag:server"];
      "svc:vaultwarden" = ["tag:server"];
      "svc:homepage" = ["tag:server"];
    };
    nodeAttrs = [
      {
        target = ["autogroup:member"];
        attr = ["funnel"];
      }
      # Funnel safety for the tag transition (2026-12-20, owner-authorized): the
      # public OmniRoute Funnel on hp rides the attr above, and autogroup:member
      # does NOT cover a tagged device. The alias target below (the policy's OWN
      # hosts.hp = stable tailnet IP alias, official acl/validate pass 2026-12-20)
      # keeps hp permitted BEFORE/WHILE/AFTER any identity change, with zero reach
      # widening - funnel is an outbound capability attr, not a grant. Deliberately
      # NOT tag:server (that would extend funnel to the Pi witnesses) and NOT
      # tag:management (hp does not carry it as a device tag today and a tag target
      # follows whoever ever wears it; the alias names exactly one machine).
      {
        target = ["hp"];
        attr = ["funnel"];
      }
      # akos01's own Funnel face (2026-12-21, owner scope update): the belt-
      # and-braces twin https://akos01.<tailnet>:8443/omniroute/v1. Same alias
      # doctrine as the entry above - funnel is an OUTBOUND capability attr,
      # zero reach widening, and the stable tailnet-IP alias `akos01` names
      # exactly one machine (deliberately NOT tag:server: the Pi witnesses wear
      # it and must never gain Funnel; NOT autogroup:member: akos01 is tagged
      # and left that group, which is precisely why the hp twin exists).
      {
        target = ["akos01"];
        attr = ["funnel"];
      }
      # Console-only section ADOPTED verbatim (2026-12-20): this entry exists live but
      # nothing in the repo rendered it, and apply REPLACES the whole file - without
      # this line the next apply would silently delete the console's default
      # app-connector slot. Byte-for-byte the live shape.
      {
        app = {
          "tailscale.com/app-connectors" = [];
        };
        target = ["*"];
      }
    ];
    # Adoption discipline (2026-12-08): DNS console sync stays OFF until the generated
    # split-DNS map (this zone + akos01's, from the flake inventory) is diffed against
    # what the console holds by hand today and adopted (see the runbook's migration order).
    dns.manage = false;
    # hp legitimately holds the *:* management transit grant for its routed lab/TU prefixes;
    # the review flag on that shape is acknowledged here, dated, per the module's rule.
    reviewFlagsAllow = ["broad-grant-transit"];
    # Tailscale SSH stays OFF fleet-wide on purpose (2026-12-08 review): openssh on
    # tailscale0 with keys is the recovery path Tailscale-SSH would shadow/conflict with
    # (checkMode conflict -> tailscaled's own node-shell fallback would answer as root on
    # the ssh port). If it is ever enabled, it goes here with ssh + sshChecks together.
  };
  # hp runs unattended (no physical access path except tailscale): restart tailscaled
  # when it hangs offline (4 probes * 90 s), so a wedged session can't orphan it again.
  MODULES.networking.tailscale.watchdog.enable = true;
  # The fleet's TU Wien VPN gateway (modules/networking/tuvpn.nix): this box physically
  # sits in the lab, i.e. LAN-adjacent to the TU gateway, which is the one place a
  # TCP-datachannel AnyConnect session cannot collapse - legion5 running openconnect
  # itself from far away is the slow path the module header explains. On-demand: the
  # laptop's tuvpn-via-hp toggle ssh-starts tuvpn.service here, the tunnel advertises the
  # TU prefixes as tailnet subnet routes and MASQUERADEs the transit; hp's own traffic
  # never enters it (split profile, no default route). No akos uid here, so the secrets
  # mount root:root (same secretOwner pattern as the omp module below).
  MODULES.networking.tuvpn = {
    server.enable = true;
    secretOwner = "root";
    secretGroup = "root";
    # The lab's robot net 10.210.0.0/24 (r4uai00, r4uai01) rides hp's own lab routing to the
    # AirLab gateway, so advertise it to the tailnet PERMANENTLY (reconcile timer), not just
    # while the TU tunnel lives: tailnet devices without a NetBird client (the phone) reach
    # the robots through this box. Verified 2026-11-10: hp TCP-connects 10.210.0.10/.50:22
    # via its 10.50/23 legs. NetBird clients keep using NetBird's own 100.124.0.0/16 routes;
    # transit SYNs on tailscale0 may log SG-DRIFT on hp's tap like the TU transit does
    # (log-only today, same caveat as MODULES.networking.tuvpn.server.enable).
    server.lanTransit = {
      enable = true;
      prefixes = ["10.210.0.0/24"];
    };
    # 2026-11-10: hp is the tailnet's standing VPN proxy (phone/any tailnet device reaches
    # r4uai*, akos01 services and datalab without a per-device VPN app), so the tunnel
    # lives 24/7 and the TU prefixes ride advertised from boot, not just while someone
    # toggles. The module's on-demand default stays for hosts that want it; the toggle
    # still owns the CLIENT side (accept-routes here) and survives this always-on choice
    # (start on a running unit is a no-op; status reads the kernel routes, not the unit).
    server.startAtBoot = true;
  };
  # Public SSH host keys (safe to commit), keyed by the tailnet IP peers dial. Cross-checked
  # 2026-11-03: keyscan over tailscale0 == the `hp` entries in akos's known_hosts, i.e.
  # verified identity, not a blind TOFU grab. Legion5's tuvpn toggle pins these in
  # /etc/tuvpn/ssh-known-hosts, and every fleet host's herdr catalog now pins them too
  # (/etc/herdr/known-hosts) - a host-key rotation that skips this list means the tunnel
  # toggle and all hub connections fail closed with a clear error, never silently.
  # Regenerate with `ssh-keyscan 100.92.36.52` if /etc/ssh/ssh_host_* ever change.
  # This is the fleet's single-owner host-key table (modules/networking/ssh-client.nix):
  # the herdr module reads the same fact and must not depend on tuvpn.
  MODULES.networking.sshClient.hostKeys = [
    "100.92.36.52 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILHoBUmI+TbSwChT7XI8JAHTiHrELZTuSiNKrAnELMhT"
    "100.92.36.52 ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQDD0c6to6DpnSsrVvYihDzwDKarnQ5wvJkq+OrVTr6eVFGtU8N8QrDgO4+UcB990rYA19E0Kjsg7gjhutWj/2Y5zGPxW+t2rTm99jDPXfa/8iP9gUHNM8pQh7EQwV3UkIKkvJVzckBrzdUTPXwBNBAASyK2kB4yDcKl7T9XVJnLyW5911dyMIAJ8SFYbtAciFtsrsfJM2iNK0FLy7fi8c/Z9rVoAgWvu4jrG49i3vZEe7DGBQ7D+gRjGKab//FfUtOEpG8yWvMij0w36DkEarTEujWTX5GZPqN4edOkoxO93wR3Dp6UFpYxFFRPk5RhN7rZGLdF5Rm8drRfBk0hBkdQuL15RY7C+spdNDkSpHFIx3VKuB5VInj/KBdsU0CzjRx9jX5z8CX6h/7+n0SP3UeN0sE+ap3BLDtSpIL3mBmKMq2umo4CcZRfgqAHp/ivJ3IyKg7iDDdJOn+KMTR124tFNUy5n5Algh2wR0n6m33xWHbbNnIuAPbqORjtzXyPhhDE8zJioUV1bXvdBCtDiYfIJ4Dzgh7C9aVLubYXxYTbqmBoNs7sCZ2qCto/f+UxcBoK8hrd1EPYe34ACyl0P12WyrJvH9E9aQ22wqsWA6Xvc9+fBpXJyYCadQYShLXPXcx750f748JTp9++K7vKEEEMxCUh74rINBEOTYBUWP4tUw=="
  ];
  # Nightly: pull images whose pin changed (docker-images-update.nix).
  MODULES.virtualisation.docker-images-update.enable = true;
  # Weekly: prune unused images + build cache, volumes never touched (docker-gc.nix).
  MODULES.virtualisation.docker-gc.enable = true;
  # herdr (herdr.dev): binaries only, no desktop app. hp has no normal user account (the
  # akos module is opt-in and off here), so there is nothing to launch a GUI at - but the
  # hermes/datalab service accounts DO get laid out per-user state (users.* below).
  # What hp needs is hc on PATH in the non-login shell SSH gives an incoming client:
  # that makes this box an `hc machine add hp` / `herdr --remote hp` target whose agents
  # survive the SSH session. installApp stays false: the GUI needs a display server and
  # pulls the vulkan/mesa set into a headless host's closure for no benefit. The three
  # install* options default to "whatever the nixpkgs-unstable pin carries", so once the
  # pin moves past 1c89083e451e the herdr-core package this host is missing appears here
  # by itself - no second edit.
  #
  # hp is also the fleet's herdr HUB (2026-11-09): the phone (Termius over the
  # tailnet) connects to hp's sshd - the one host with a public tailnet name, the tailscale
  # watchdog and static reachability - and hp's TUI machine catalog (auto-derived by
  # modules/services/herdr.nix from every host enabling the module) shows legion5/akos01 in
  # ONE sidebar. users.root + linger: root's user manager is what keeps /run/user/0 - and
  # with it the transient units herdr's remote bootstrap uses - alive between logins; the
  # TUI server itself lives in ~/.config/herdr/herdr.sock (a tmpfs-independent path,
  # verified against v0.9.x session.rs) and hp is the single most-rebooted-to-service box of
  # the three, so root's first `herdr` attach starts it. sshKeySecret: the pinned hub key
  # (sops) makes the hub->machine hop work with NO agent and NO forwarded creds - measured
  # 2026-11-09: without forwarding, root@hp cannot auth to the fleet at all (its only key
  # is the nix-builder one, untrusted here), so the hub identity is load-bearing, and its
  # public half lives in profiles/global.nix root authorizedKeys on every host.
  MODULES.services.herdr = {
    enable = true;
    hermesIntegration = true;
    installApp = false;
    sshKeySecret = "herdr/hub_ssh_key";
    coreRegistry.user = "root";
    users.root = {
      enable = true;
      cli.enable = true;
    };
    # Legion5's agents live in akos's TUI (the laptop's MODULES.services.herdr.users.akos
    # block), not root's - so the hub dials the laptop AS AKOS. users/akos.nix carries the
    # hub's public key for exactly this hop. hp/akos01 stay root (no other account there).
    machines.legion5.user = "akos";
    # The agent's OWN terminal, 2026-11-10: the hermes account gets a herdr TUI
    # server + catalog row next to root's, so the phone (and the laptop, whose key
    # also trusts the account) reach the agent in a hub-dialed session. The
    # fleet unit keeps the legacy TUI available at boot. SSH linger below
    # separately keeps Herdr Core terminals alive across logouts.
    users.hermes = {
      enable = true;
      cli = {
        enable = true;
        service = true;
      };
    };
    # hp's OWN row (the derived catalog always excludes self): the alias
    # herdr-hp-hermes + User hermes, pinned to hp's own host keys and dialed with
    # the hub key by the root-uid Match - a different profile id from root's
    # "hp", which is the point. Flows to legion5/akos01 verbatim via
    # coreRegistry, so every host's catalog agrees.
    machines.hp-hermes = {
      hostname = config.MODULES.networking.tailscale.hostIP;
      user = "hermes";
      knownHosts = config.MODULES.networking.sshClient.hostKeys;
    };
    # The datalab terminal, 2026-11-11: the same self-dial trick for the harness
    # account (modules/services/datalab-harness.nix terminalAccess - linger-less, so
    # cli.service again). Every pane of this server IS an `ssh -t datalab` (the
    # account's login shell is the pinned ssh wrapper), so the phone gets a "datalab
    # machine" whose terminals hold the TU keepalive and die with it - herdr never
    # learns anything crossed a network. Trust set = the same three keys as hermes
    # below; phone route: datalab@hp AND datalab@datalab.hp (dns.aliases further
    # down - the phone's ssh client keys machines by hostname and cannot add hp twice).
    users.datalab = {
      enable = true;
      cli = {
        enable = true;
        service = true;
      };
    };
    machines.hp-datalab = {
      hostname = config.MODULES.networking.tailscale.hostIP;
      user = "datalab";
      knownHosts = config.MODULES.networking.sshClient.hostKeys;
    };
    # The lab robots, 2026-11-11: the phone's second route to the fleet (the herdr-native
    # one - the app talks ONLY to hp, hp dials the robots with the hub key, which is already
    # in apapp's authorized_keys on both boxes; measured: no secret key ever leaves hp's sops
    # mount). Lab IPs churn behind DHCP, but the HostKeyAlias pins (re-keyed to the herdr-*
    # alias at render) absorb that exactly like the laptop's ~/.ssh/config does. Host keys
    # are the laptop's TOFU'd pins, cross-checked against a fresh keyscan 2026-11-11 (both
    # ed25519 lines match). Off-flake hosts: hostname + user + knownHosts are the minimum.
    # Direct phone logins (Termius): users/herdr-mobile.pub lives in
    # apapp@r4uai0{0,1}:~/.ssh/authorized_keys (appended by hand 2026-11-11, same key
    # hp/akos01 trust). The robots are Ubuntu, outside this flake - THIS comment is
    # that line's registry; revocation = delete it there.
    # RECURRED 3x (2026-11-19, 2026-11-24, 2026-12-12): something robot-side rewrites
    # both robots' authorized_keys down to akos's own lines, dropping the hub/mobile
    # entries (file mtimes cluster on operator-action days;
    # ~apapp/.ssh/authorized_keys.pre-autoimprover.bak hints at a robot-side
    # auto-improver tool - still unidentified). Symptoms: the tunnels crash-loop on
    # "Permission denied (publickey)" and a failed lab-web unit rolls back hp's
    # deploy-rs activation. Fix: re-append users/herdr-hub.pub (+ users/herdr-mobile.pub)
    # to both through akos@legion5's herdr-r4uai0{0,1} aliases (grep-guarded, chmod 600),
    # reset-failed the tunnels. Check the robots' sshd (StrictModes / rewritten ~/.ssh)
    # BEFORE suspecting hp.
    machines.r4uai00 = {
      hostname = "10.210.0.10";
      user = "apapp";
      knownHosts = [
        "r4uai00 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHaTaGV9iR5N1uZNDtGQ52tC8/YUS9uAjfATPY9ccD+U"
      ];
    };
    machines.r4uai01 = {
      hostname = "10.210.0.50";
      user = "apapp";
      knownHosts = [
        "r4uai01 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHK6sRVfSpV3k8XGKlapnhyhqmBZTYZ6Tds8JJJicjOx"
      ];
    };
  };
  # Phone's core mobile SSH key; shared public material, no private key on hosts.
  users.users.root.openssh.authorizedKeys.keys = [
    (lib.removeSuffix "\n" (builtins.readFile ../../users/herdr-mobile.pub))
  ];

  # Terminal access to the Hermes agent (modules/services/hermes-agent.nix sshAccess),
  # 2026-11-10: the agent's interactive TUI must run AS THE HERMES UID - upstream's
  # gateway attach authenticates the control socket by SO_PEERCRED (hermes_cli/
  # gateway_runtime_discovery.py connect_private: a peer uid mismatch is
  # 'unsafe_control_peer'), so a root CLI can never join the gateway that chats over
  # Matrix and runs the crons; 2026-11-10 measured: `hermes gateway attach` as hermes
  # returns state:"ready" + a ws ticket against the live gateway, and as root there is
  # not even a hermes on PATH. The trust set is deliberately the SAME keys hp's root
  # carries (laptop + hub + phone - one human owns all three; shared files under
  # users/), so `ssh hermes@hp`, mosh, and the hub's self-dial (machines.hp-hermes
  # above) all work with NO new key material, and revocation stays "delete the line,
  # redeploy". The herdr account wiring lives in the MODULES.services.herdr block
  # above (users.hermes + machines.hp-hermes).
  MODULES.services.hermes-agent.sshAccess = {
    enable = true;
    linger = true;
    authorizedKeys = [
      (lib.removeSuffix "\n" (builtins.readFile ../../users/akos-laptop.pub))
      (lib.removeSuffix "\n" (builtins.readFile ../../users/herdr-hub.pub))
      (lib.removeSuffix "\n" (builtins.readFile ../../users/herdr-mobile.pub))
    ];
  };

  # VPN-aware split DNS (modules/networking/dns/split-dns.nix): dnsmasq becomes the system
  # resolver, the tailnet/netbird forwards follow the VPNs' real state, and tailscaled stops
  # managing resolv.conf. hp is the fleet's exit node and accepts tailnet routes; the AirLab
  # forward is static here because the box physically sits in the lab.
  MODULES.networking.dns.splitDns = {
    enable = true;
    advertiseExitNode = true;
    labForward.enable = true;
    # NetBird enrolled 2026-11-11, but its zone forward stays off HERE: the lab DNS it
    # points at (100.124.160.88) is not authoritative for robo4you.at, so dnsmasq's RD=0
    # forwarding breaks CNAME chains leaving the lab's zone - measured same day:
    # stiftlerapi.robo4you.at answers the CNAME (airlab.robo4you.at) but no A via dnsmasq,
    # while RD=1 dig direct to the same server returns the full chain. Every robo4you.at
    # names hp consumes resolves identically on public DNS (idp 195.202.147.93, stiftlerapi
    # 185.199.x GitHub Pages), and wt0 DATA reachability is untouched by this flag.
    # Re-enable if the lab ever serves private-view names hp needs over NetBird.
    netbird.enable = false;
    # ...but the lab's `futurelab` zone IS private-view (r4uai00/r4uai01.futurelab exist only
    # on 100.124.160.88, measured 2026-11-11) and the phone resolves it THROUGH here: the
    # tailnet console maps the zone to this box's dnsmasq (split DNS), dnsmasq forwards over
    # wt0 while the netbird probe answers. Same mechanism as the old robo4you.at forward,
    # minus that zone's broken CNAME chain.
    netbird.extraZones = ["futurelab"];
    # Bare names for the phone (Termius has no zone suffix): MagicDNS probes `r4uai00.` and
    # `r4uai00.<search>` at the split resolver, and `datalab` has no zone at all (it's TU's
    # public cluster host, reachable via the approved TU subnet route). IPs measured against
    # the lab DNS + public DNS 2026-11-11; the robots' lab DHCP is static (10.210.0.x).
    tailnetRecords = {
      r4uai00 = "10.210.0.10";
      r4uai01 = "10.210.0.50";
      datalab = "128.130.194.213";
    };
  };
  # FutureLab subnet access; enrollment stays runtime state, DNS stays dnsmasq.
  MODULES.networking.netbird.enable = true;
  # 2026-12-21: the lab advertises 172.18.0.0/16 + 172.18.2.0/24 over netbird, but akos01's
  # ens18 (172.18.2.112/16) lives in that same space with NO netbird membership. hp's wt0
  # route for it made tailscale pick 172.18.2.112 as akos01's WG endpoint, so every
  # hp<->akos01 tailnet packet (DRBD replication included) was WireGuard-inside-WireGuard
  # through a RELAYED netbird route: hard ~113 KiB/s ceiling both directions (/tmp/ha-hp-link2.txt).
  # Deselecting these two networks sends the endpoint to akos01's WAN 195.202.147.93 (measured
  # scp 32 MiB: 249 s -> 7.9 s per direction) and the DRBD resync from ~0.04%/min to ~6%/min.
  # Nothing on hp actually consumed the 172.18 plane: r4unb02 (the only tenant, 172.18.2.21)
  # has been OFF and airlab builders are disabled above; datalab rides tun0 (TU VPN), the
  # lab robots ride 10.210.0.0/24 (tailnet route) and 10.50/10.44 (still selected). Re-select
  # (`netbird networks select --append airlab-infra airlab-general-purpose-vm` + drop these
  # lines) if a 172.18 lab VM ever needs hp again - then also fix the endpoint collision at
  # the source (re-IP akos01's VM bridge, plan item in /tmp/ha-hp-link2.txt verdict #3).
  MODULES.networking.netbird.deselectedNetworks = ["airlab-infra" "airlab-general-purpose-vm"];
  networking.enableIPv6 = false;

  MODULES.services.syncthing.deviceID = "ST66PS2-5LYQY5J-LNI3FR4-3VLG7W3-F4ZHRS2-72NZMBG-QVWV2QD-6SB2DQF";
  # The notes graph, down here so the Hermes agent can read it. `path` stays legion5's path on
  # purpose: that string is the Syncthing folder ID *and* the peer-matching key (see
  # MODULES.services.syncthing.shares), which is what wires hp into the folder legion5 and the phone
  # already share. `override_path` is where hp keeps it. The phone is a direct peer too, so notes
  # arrive even while legion5 is switched off.
  MODULES.services.syncthing.shares = [
    {
      path = "/home/akos/notes";
      override_path = "/var/lib/notes";
      # copyOwnershipFromParent deliberately NOT set: it makes syncthing lchown pulled files to
      # the parent dir's owner:group, which an unprivileged syncthing cannot do into a group it is
      # not a member of (syncthing must never join `hermes`) -> every finalize fails with
      # "copy owner from parent: lchown: invalid argument" and the folder retries forever. The
      # 2755 setgid bit the hermes module's tmpfiles rules already give new files group=hermes
      # through kernel inheritance, which is all the agent's read access needs.
      extra_devices = ["phone"];
      # git stays on legion5; hp only wants the markdown. (.obsidian used to be
      # ignored here too, but the doctrine moved the other way: the vault's
      # Obsidian config SYNCS, which is how hp's hermes-desktop setup reaches
      # the phone too; per-device UI churn self-resolves as sync-conflict files
      # and the fleet periodically cleans those.)
      ignorePatterns = ["/.git"];
    }
  ];

  PROFILES.zroot.enable = true;
  MODULES.services.hermesWebui.enable = true;
  # 2026-11-11 user request: hardened kernel on the ZFS servers. nixpkgs 26.05 removed
  # linuxPackages_hardened ("lack of maintenance"), so modules/system/hardened-kernel.nix
  # rebuilds the pinned kernel with the grafix linux-hardened patchset + the vendored
  # hardened defconfig, keeping the eBPF/kprobe floor coroot/docker/tailscale need.
  # Takes effect on the NEXT boot; the current generation stays selectable.
  MODULES.system.hardenedKernel.enable = true;
  PROFILES.server.enable = true;
  MODULES.security.sops.enable = true;
  # No X11 / ssh-agent auth on a server (2026-10-24 audit #8): nobody graphs onto hp, and a
  # forwarded agent is every key it holds. The laptop (legion5) keeps both.
  MODULES.networking.sshd.x11Forwarding = false;
  MODULES.networking.sshd.agentAuth = false;

  MODULES.networking.traefik.enable = true;
  # The public face on akosp.app: a Cloudflare Tunnel whose single wildcard ingress lands on
  # Traefik's loopback `cloudflare` entry point, plus a oneshot that keeps the zone's records
  # pointed at the tunnel through the Cloudflare API (a name appears in DNS exactly when it has
  # a route - matrix.nix is the first consumer, see the `public` options there). TLS is
  # Cloudflare's Universal SSL at their edge; no public port opens here, and unlike the Funnel
  # (RUNBOOK-public.md) this is the real domain, so clients like Matrix federation work.
  # Secrets and the one-time tunnel creation: RUNBOOK-cloudflare.md / `nix run .#cloudflare-config`.
  # Created 2026-10-24 with the setup app flow (tunnel `hp`, CNAMEs akosp.app + m.akosp.app
  # routed, credentials + cert.pem in sops).
  MODULES.networking.dns.cloudflare = {
    enable = true;
    domain = "akosp.app";
    tunnel.uuid = "c5955163-d4b6-4f01-9d60-bb33a57910b8";
  };
  # The movable HA faces of the takeover volumes (2026-12-22, design
  # local://faces-abstraction.md): one `enable` per face, hostname/origin/
  # chain-coupling/edges all derived from the attr name + PORTS + serviceHa
  # (modules/networking/ha-faces.nix). IDENTICAL block on both data hosts -
  # the cross-host parity is pinned by the ha-faces eval fixture.
  # omniroute keeps BOTH faces exactly as they were live before the registry
  # absorbed the two singleton modules: same units (cloudflared-tunnel-ha +
  # tailscale-svc-omniroute), same ingress bytes, same svc VIP - the fixture's
  # byte-identity pins are the gate.
  MODULES.networking.haFaces.omniroute = {
    tailscale.enable = true;
    cloudflare.enable = true;
  };
  # The vault rides the tailnet face ONLY (owner call 2026-12-22): no public
  # hostname for it, so no CF tunnel for ha-vaultwarden is ever created.
  MODULES.networking.haFaces.vaultwarden.tailscale.enable = true;
  # The HA/external board's face (design §1b): three VALUES, no logic - the
  # face attr (homepageHa) differs from the svc VIP name (homepage) and from
  # the resource whose volume it follows (the board reports on the gateway,
  # so it rides ha-omniroute.target). Origin derives from PORTS.homepageHa.
  MODULES.networking.haFaces.homepageHa = {
    resource = "omniroute";
    appUnit = "homepage-dashboard-ha.service";
    tailscale = {
      enable = true;
      svcName = "homepage";
    };
  };
  # Both data hosts run the board (homepage.enable below/akos01:77), so the
  # HA board instance is declared identically on both - the face is
  # chain-gated, the board itself always answers (host-local config).
  MODULES.services.homepage.enable = true;
  MODULES.services.homepage.instances.ha = {
    enable = true;
    port = config.PORTS.homepageHa;
  };
  MODULES.services.firefly-iii.enable = true;
  MODULES.services.gymlog.enable = true;
  # Grafana RETIRED here 2026-11-26 (owner ask): akos01 is the fleet's observability hub -
  # the single Grafana, the metrics store (this box remote-writes into it, see
  # prometheus.remoteWriteTargets below) and the log aggregator (this box pushes journald +
  # the edge/IDS streams there, see loki.fleetPushTargets). hp keeps its LOCAL Prometheus
  # (every host-scoped scrape job runs where the services are) and its local Loki spine.
  MODULES.services.grafana.enable = false;
  MODULES.services.loki.enable = true;
  # Ollama retired on hp (owner ask 2026-12-01, with the open-webui shutdown): hp's
  # whole role shifted to gateway+observability and the model's own 2.5 GB GGUF +
  # q8 cache was competing with the omniroute wedge fixes for the same 21 GiB. The
  # GGUF files and /var/lib/ollama stay on disk (owner's data, not mine to delete);
  # the dashboard's local Ollama connection to 127.0.0.1:11434 is dead weight now -
  # remove it in the UI when convenient. legion5 keeps its own ollama.
  MODULES.services.ollama.enable = false;

  # hp is the always-on node, so the gateway lives here rather than on the laptop. Client
  # configs speak the canonical https://omniroute.akosp.app/v1 (omniroute.nix clientBaseUrl,
  # 2026-12-22); https://omniroute.hp stays as the host-pinned tailnet face. Providers, combos and API keys are
  # dashboard state; the nix-seeded connections (openrouter, futurelab) and the first-login
  # password in /var/lib/omniroute/secrets.env (INITIAL_PASSWORD) are omniroute.nix's - see
  # that file's header for the full seed list and the phase-3 history (litellm.nix deleted
  # 2026-11-09, its upstreams - openrouter/futurelab/openai/codex - already OmniRoute
  # connections, so nothing here restates them).
  MODULES.services.omniroute.enable = true;
  # 3.8.55 (2026-12-05): the `next` tag = release/v3.8.55, which carries the
  # per-stream usage guard (streamUsageGuard.ts, #20086/#20480) - the fix for
  # the wedge family that ate 2026-12-04/05: #22093 profiles the Node build at
  # 64% estimateTokenCount + 29% GC *per SSE chunk* (the per-chunk input-token
  # estimate re-serializes the whole 100k+-token body), which is exactly this
  # fleet's traffic, and the issue's stall signature (inflight=0, durations
  # tracking stream length, rss ~1.3-1.6G) matches hp's [HEALTHZ] lines line
  # for line. Verified into the image itself: the guard's buyer_cost_micro/
  # hasOwn fingerprint is in :next's chunk 14537.js and absent from :latest
  # (3.8.54); DB backed up to db_backups/pre-3.8.55-2026-12-05.sqlite before
  # the switch. Revert this line to ":latest" if 3.8.55 seeds/migrations eat
  # anything (the seed unit re-reconciles providers on every start anyway).
  # When the maintainer tags v3.8.55 as latest, drop this override.
  MODULES.services.omniroute.image = "diegosouzapw/omniroute:next";
  # The gateway itself, on the internet: https://hp.tail546fb.ts.net:8443/omniroute/v1 through
  # the shared Funnel origin (see RUNBOOK-public.md). It exists for the Paseo installers and
  # Amp's cloud - machines/clients with no Tailscale, for whom https://omniroute.hp is not an
  # address - and for any other off-tailnet client. Only the OpenAI-compatible prefix gets a
  # route: the admin UI and its management API stay tailnet-only, and what is public answers
  # only to an OmniRoute inference key (a per-service nix-minted key, or one minted on the
  # dashboard). Took over litellm's public.enable role at phase 3 (2026-11-09).
  MODULES.services.omniroute.public.enable = true;
  # audit #7 (2026-11-14): per-service minted inference keys (omniroute.nix header documents
  # the doctrine + the /api/keys API; the seed unit mints them at switch into
  # /var/lib/omniroute/keys, root-only, znapzend'd with the gateway dataset; a wiped DB or
  # file dir re-mints and logs "*** KEY VALUE CHANGED ***" - restart the consumer). The
  # shared omniroute_api_key in sops now serves ONLY the off-gateway-host harnesses.
  # One entry per CONSUMER THAT RUNS HERE.
  # No ompBootstrap row (owner ruling 2026-11-15): the installer has no baked key -
  # every box mints its own omp-<hostname> credential, and the install DIES when the
  # mint endpoint is unreachable (a box that can't mint can't reach the gateway
  # either, so a shared fallback key would only ever install a harness that 401s).
  MODULES.services.omniroute.keys = {
    hermes = {}; # OMNIROUTE_API_KEY default fits the fork's .env line
    homepage.envVar = "HOMEPAGE_VAR_OMNIROUTE_API_KEY"; # homepage substitutes its unit env
  };
  MODULES.services.hermes-agent.apiKeyFile =
    config.MODULES.services.omniroute.keys.hermes.envFilePath;
  MODULES.services.homepage.omnirouteKeyFile =
    config.MODULES.services.omniroute.keys.homepage.envFilePath;
  # Open WebUI retired on hp (owner ask 2026-12-01): its key entry and apiKeyFile went
  # with it; the module default follows omniroute.enable, so the explicit false is what
  # cuts it. The open-webui-* containers/volumes on disk belong to the owner now.
  MODULES.services.open-webui.enable = false;
  # The omp bootstrap installer, served token-gated at /install/<token>/omp.sh by
  # modules/services/bootstrap-installers.nix (the standalone successor of the retired
  # cockpit's endpoint). This ships the fleet's omp config to off-nix Linux/macOS boxes;
  # hp runs omp itself too (the root block further down, since the 2026-11-27 replacement
  # of the opencode install), but the installer path stays independent of that.
  # No baked provider key at all: the installer mints this
  # box's own `omp-<hostname>` gateway credential at the hub's mint endpoint and DIES if
  # the mint fails (owner ruling 2026-11-15 - unreachable mint = unreachable gateway,
  # so a shared fallback key could only ever install a harness that 401s). See
  # modules/services/omp.nix's bootstrap block for what the script writes and what it
  # deliberately deviates from.
  MODULES.services.omp.bootstrap.enable = true;
  MODULES.services.omp.bootstrap.windows.enable = true;
  # The owner's short URL (2026-11-14): `curl https://hp/install-omp.sh | sh` on the
  # tailnet (the step-ca cert covers the apex, the bootstrap-installers apex router
  # answers Host(hp)), and the homepage tile points at the /omp page below, which
  # prints both this one-liner and the funnel URL with the enrollment token. The
  # script carries NO credential of its own (owner ruling 2026-11-15): a tailnet
  # stranger who curls it can only make the hub MINT a per-device key for their own
  # box (rate-capped per IP + name by the mint daemon), never read anyone else's.
  MODULES.services.bootstrapInstallers.scripts.omp.publicPath = "/install-omp.sh";
  # The public funnel face of the same script, token in a HEADER instead of the URL
  # (owner ask 2026-11-15): `curl -H "X-Install-Token: <token>"
  # https://hp.tail546fb.ts.net:8443/install/omp.sh | sh`. The token never rides a
  # URL anyone logs; the ACL is the rendered nginx include the render unit maintains.
  MODULES.services.bootstrapInstallers.headerTokens."omp.sh" = "/install-omp.sh";
  # Per-DEVICE keys for the copied one-liner (owner design 2026-11-15): the script,
  # run on ANY device (no Tailscale needed), mints its own gateway key named after
  # the box (`omp-<hostname>`, dashboard-revocable per device) through the loopback
  # installer-mint daemon - fetched via this header-gated /install/mint proxy, with
  # its OWN token (a leaked script copy mints keys; it cannot fetch other consumers'
  # scripts, and the daemon caps per-name + per-IP). The proxies.mint gate entry is
  # self-registered by MODULES.services.installerMint; this just supplies its token.
  MODULES.services.installerMint.enable = true;
  # The codex-quota-gate omp extension (modules/services/omp-codex-quota-gate.ts,
  # shipped by the omp module + this installer) reads the 5h Codex window from
  # /v1/me/status, which the gateway only answers for keys carrying the
  # self:account-quota scope. Two halves, both nix-asserted: fresh device mints
  # are BORN with the scopes, and the seed unit UNIONS them onto every existing
  # `omp-` row on each switch (shared harness key omp-laptops included - "all of
  # my omp api keys", owner ask 2026-12-07; union-not-replace so hand-added
  # scopes survive).
  MODULES.services.installerMint.keyScopes = ["self:usage" "self:account-quota"];
  MODULES.services.omniroute.keyScopeGrants = {"omp-" = ["self:usage" "self:account-quota"];};
  MODULES.services.bootstrapInstallers.apiKeys.INSTALL_MINT_TOKEN = "installer/mint_token";
  MODULES.services.omp.bootstrap.mintUrl =
    config.MODULES.networking.traefik.funnel.urlOf "/install/mint";
  # The fleet web-search MCP server (modules/services/mcp-perplexity.nix): every
  # device that ran the installer gets a perplexity entry in its mcp.json pointing at
  # the funnel /install/mcp gate; searches flow through the gateway's sonar-pro route
  # with a nix-minted key. Both halves self-register on enable (proxies.mcp gate +
  # the installer's $MCP_PERPLEXITY_TOKEN) - the mcpPerplexity key row below is the
  # only extra declaration needed.
  MODULES.services.mcpPerplexity.enable = true;
  MODULES.services.omniroute.keys.mcpPerplexity = {};
  # The homepage tile the owner asked for: opens the /omp page (next block), which
  # carries both one-liners. Icon is the project's OWN pi-symbol svg served from its
  # repo (the i2pd precedent - a remote logo URL). NOT the maintainer's GitHub avatar:
  # that is a person's face on a service tile (owner: "a random guy", 2026-11-15).
  MODULES.services.homepage.services.install-omp = {
    href = "https://${config.MODULES.networking.traefik.domain}${config.MODULES.services.omp.bootstrap.pagePath}";
    icon = "https://raw.githubusercontent.com/can1357/oh-my-pi/main/assets/icon.svg";
    description = "Install omp on Linux, macOS or Windows";
  };
  MODULES.services.omp.bootstrap.pagePath = "/omp";
  MODULES.services.prometheus.enable = true;
  # 2026-11-26 (owner ask): akos01 is the fleet's metrics hub. hp keeps scraping ITS OWN
  # services locally (immich/matrix/firefly/cloudflared/omniroute-side exporters exist only
  # here - a remote Prometheus could never assemble these jobs), and ships the whole local
  # TSDB to akos01 via remote_write; the hub's Grafana reads hp's series there, stamped
  # host="hp" (external_labels in prometheus.nix). The akos01 IP follows the loki
  # fleetPushTargets precedent two lines below: the push URL is the push DECLARATION - the
  # hub derives its firewall allow-list and service-graph ingress edge from exactly this
  # option (audit #6 doctrine), and the matching outbound edge (our tap sees these SYNs)
  # is derived from the URL, both in prometheus.nix + service-graph.nix.
  #
  # The URL below was correct all along - hp has pushed here since; measured 2026-11-29:
  # every batch died "connection refused" because the HUB never activated its hub role
  # (its /run/current-system still predates the 11-26 acceptRemoteWrite deploy: receiver
  # flags + 0.0.0.0 bind + Loki 0.0.0.0 all absent from the live units). If pushes refuse
  # again, read the hub's ss(8) FIRST, then this URL.
  MODULES.services.prometheus.remoteWriteTargets = [
    "http://100.83.255.5:${toString config.PORTS.prometheus}/api/v1/write"
  ];
  # Short local TSDB: it is the transport buffer + the box's own /metrics UI now, not the
  # fleet's store; a week comfortably covers a reboot + reconnect gap, hub retention wins.
  # Named MODULES option since 2026-12-17; the bare upstream option is written by
  # prometheus.nix — a second writer there would be an eval clash.
  MODULES.services.prometheus.retentionTime = "7d";
  # 21 GiB box; eval fails if the LIMITS table's MemoryHigh lines stop fitting (PLAN.md §1.2).
  # 19G since 2026-10-30 (the paperless row landed and broke the old 18G sum; owner measured
  # the box idle at ~60% RAM with most of that reclaimable ZFS ARC, so the throttle-line cap -
  # not the hardware - is the binding limit).
  # 2026-11-11: 19G -> 23G with the tiny/boring tier raises (below-the-working-set
  # throttles were causing real stalls - see the tier comments in limits.nix) and the
  # immich-server bump. Sum of memHigh overcommitting the 21G box is the deliberate
  # owner call: the fleet's services don't all peak at once, MemoryHigh only throttles
  # (each row's memMax is still the hard wall), and hp has no swap so the wall is the
  # real boundary anyway.
  # 2026-12-04: 23G -> 26G for the agentGhidra row (GhidraMCP headless JVM,
  # modules/dev/agentSandbox) - same doctrine.
  # scirius+rabbit raised 26G->29G 2026-12-17.
  MODULES.system.limits.memoryBudget = "29G";
  # 2026-11-26: the §1.7 PSI-pressure alert rules are authored on akos01 now (the hub);
  # Syncthing still ships the file into THIS rulesDir, and the hub evaluates them over
  # the merged fleet data.
  MODULES.system.limits.managePressureRules = false;
  # PLAN.md §2 Tier A + §3.4: per-service containment specs live in modules/security/jail.nix
  # (fleet table, enable=false default); flipped on here only for units that exist on this
  # host with a resolvable jail user (phpfpm/trilium/omniroute run as root today - they need a
  # User= before they can ride the uid-based egress chains). Every deny is LOGged
  # "egress-deny-<jail>: " into journald -> Loki. Flip `backend = "microvm"` per row when §6
  # lands; the spec carries over unchanged.
  MODULES.security.jails.postgresql.enable = true;
  MODULES.security.jails.matrixSynapse.enable = true;
  MODULES.security.jails.matrixMas.enable = true;
  MODULES.security.jails.mautrix-whatsapp.enable = true;
  MODULES.security.jails.mautrix-signal.enable = true;
  MODULES.security.jails.mautrix-slack.enable = true;
  MODULES.security.jails.mautrix-discord.enable = true;
  MODULES.security.jails.mautrix-jabber.enable = true;
  MODULES.security.jails.homepage.enable = true;
  # The HA board's own jail row (2026-12-22, design §1b; why not a units-widening
  # of `homepage`: jail.nix:689 comment).
  MODULES.security.jails.homepageHa.enable = true;
  MODULES.security.jails.searx.enable = true;
  MODULES.security.jails.prometheus.enable = true;
  MODULES.security.jails.loki.enable = true;
  # The grafana jail went with the unit (2026-11-26 hub move); akos01 carries the row.
  MODULES.security.jails.grafana.enable = false;
  MODULES.security.jails.syncthing.enable = true;
  MODULES.security.jails.firefly.enable = true;
  # PLAN §3: auditd + execve keys for the code-running class (hermes IS the agent uid;
  # matrix-synapse's tree is static so execve is near-silent) + the
  # journald forwarder + Grafana paging rules. Container workloads run as root's uid and are
  # covered by their jails' egress LOGs, not execve keys.
  MODULES.security.audit.enable = true;
  # PLAN §4: znapzend L1 snapshots + the §4.2 fleet schedule; persist/hp replicates to
  # akos01 (L2) - daemon on the source, destination pruned as part of replication.
  MODULES.system.znapzend = {
    enable = true;
    sshKeySecret = "znapzend/ssh_key_b64";
    # lands on zroot/persist/hp/dump -> rides the recursive push to akos01
    pgDumpDir = "/var/lib/pgdump";
    # PLAN's manual `zfs create` before the first 00:05 timer became this idempotent
    # ExecStartPre instead (znapzend.nix): the logical dump lands ON the dataset, which is
    # what makes it ride the L2 push to akos01.
    pgDumpDataset = "zroot/persist/hp/dump";
    jobs = [
      {
        dataset = "zroot/root";
        # 2026-12-17: journald/audit + Loki/Prometheus deliberately live in the
        # unbacked zroot siblings (logs/metrics-*) declared in ./disko.nix.
        # 2026-12-17 re-plan (owner): 8w tier dropped (month-old garbage),
        # +30m tier for same-day oops protection.
        plan = "4h=>30min,1d=>1h,2w=>1d,4w=>1w";
      }
      {
        dataset = "zroot/persist/hp";
        plan = "4h=>30min,1d=>1h,2w=>1d,4w=>1w";
        destinations.akos01 = {
          host = "root@akos01";
          dataset = "zroot/persist/hp";
        };
      }
      # The laptop replica this box receives: local snapshots only (§4.2 row 3).
      # 2026-12-17: capped at the laptop's own 7d horizon (owner call: the
      # replica must not outlive the source).
      {
        dataset = "zroot/persist/legion5";
        plan = "12h=>1h,7d=>1d";
      }
    ];
    # Operator-made restore snaps (pre-joplin-cleanup-2026-11-27 and friends) age out
    # after a week - znapzend never prunes labels it did not create (module comment).
    foreignSnapPrune.enable = true;
  };
  # PLAN §6: microVM host - prototype guest proves the pipeline before any jail flips
  # backend = "microvm" (jail.nix refuses the flip until the name is in this list).
  MODULES.system.microvmHost = {
    enable = true;
    vms = ["vm-agents"];
  };

  # Phone SSH (keeps working after audit #9): Termius authenticates with the key in
  # users/herdr-mobile.pub, provisioned declaratively above and on akos01/hermes/datalab.

  # PLAN §7: east-west service graph in ENFORCE on this host (2026-11-13 audit flipped
  # `enforce` deliberately; the stale "observe mode, flip after a week of sg-seen" gate
  # prose was what was wrong - audit finding #12) + the passive Suricata tap (hp is the
  # tailnet aggregation point - one tap is enough, akos01 added 2026-10-25). Undeclared
  # TCP still logs rate-limited "sg-seen" BEFORE the reject, so drift keeps showing up as
  # {unit="kernel"} |= "sg-seen" / {job=~".*suricata.*"} in Loki.
  MODULES.security.serviceGraph = {
    # 2026-11-12: independent nftables hook survives VPN rule reordering.
    enforce = true;
    # wt0 joins tailscale0 as a tap (2026-11-12): the owner reaches hp over
    # NetBird too, and enforce's default treats wt0 as outbound-only - leaving
    # it there would drop NEW netbird inbound (SSH included), a silent
    # regression against today's live `-i wt0 -j ACCEPT`. Tapped, netbird
    # traffic must still match a declared edge; netbird's own ACLs layer on
    # top. akos01 is NOT enrolled in netbird, so it keeps the stock pair.
    taps = ["tailscale0" "wt0"];
    enable = true;
    suricata.enable = true;
    allow = [
      # step-ca issuance arrives over the tailnet from every enrollment (incl. VMs later).
      {
        name = "step-ca";
        ports = [config.PORTS.stepCa];
        from = ["100.64.0.0/10"];
      }
      # znapzend push target is ssh (covered); the laptop replica arrives over tailscale
      # too - nothing extra needed yet, this list is where host-local edges will land.
      {
        name = "airlab-builder";
        # ssh-ng dials to r4unb02.airlab ride akos01's advertised transit /32, so OUR
        # tailscale0 tap sees them as outbound SYNs to a non-tailnet IP - undeclared,
        # that is SG-DRIFT on every nix offload (AGENTS Rule 1, both-roles).
        ports = [22];
        from = ["172.18.2.21"];
      }
    ];
  };
  # 2026-11-12: hp is the fleet's PUBLIC door (Cloudflare tunnel + funnel), so it also
  # runs the two public-facing observers: the Suricata loopback DPI tap on Traefik's
  # public entry ports (suricata.edge) and Traefik's JSON access log feeding the
  # edge-analytics Alloy pipeline.
  MODULES.security.serviceGraph.suricata.edge.enable = true;
  MODULES.networking.traefik.accessLogs.enable = true;
  # Suricata's rule-management UI (modules/services/scirius.nix), owner ask
  # 2026-12-17; rides the local rabbitmq + postgresql the module pulls in.
  MODULES.services.scirius.enable = true;
  # Weekly ZFS scrub + stale-scrub alert (modules/system/zfs-scrub.nix).
  MODULES.system.zfsScrub.enable = true;
  # 2026-11-26 (owner ask): hp is no longer the log AGGREGATOR - akos01 is (the hub:
  # Grafana + Prometheus store + Loki store). hp keeps its local Loki (the spine writes
  # there first) and pushes fleetPushTargets - plus the journald spine itself via
  # journalFleetPush - to the hub; the akos01 tailnet IP is spelled literally here the way
  # loki.nix's option example and the fleetPushTargets-declare doctrine work (audit #6:
  # naming the aggregator here IS the firewall/service-graph declaration). hp's own
  # acceptFleetPush is off: the old akos01->hp push direction inverts with this change.
  # (No fleetQueryUrl here: that option only feeds the Grafana "Loki (fleet)" datasource,
  # and hp has no Grafana any more - the hub's own Grafana queries its loopback default.)
  MODULES.services.loki = {
    fleetPushTargets = ["http://100.83.255.5:${toString config.PORTS.loki}/loki/api/v1/push"];
    journalFleetPush = true;
  };

  MODULES.security.audit.execUsers = [
    "postgres"
    "hermes"
    "matrix-synapse"
  ];

  # Coroot: node-agent only on hp (2026-10-26: the server half - UI + ClickHouse - was
  # disabled here and aggregation moved to akos01, the fleet's single Coroot server).
  # The agent pushes over Tailscale to akos01's collector (derived serverHost), hp is
  # visualised in that server's UI (coroot.<akos01's domain>); the old per-host servers
  # (2026-10-25) left the hp-local data in the now-orphaned coroot-data and
  # coroot-clickhouse-data docker volumes. Loopback OTLP emitters (open-webui)
  # key off coroot.enable and switch their trace export off on this host by themselves.
  MODULES.services.coroot.agentEnable = true;
  # Coroot RCA -> Postgres metrics for this box's cluster (role+extensions provisioned
  # by postgresql.nix; coroot.nix renders the agent's --config-file scrape target from
  # the same facts - no Coroot UI step needed, see coroot.nix header).
  MODULES.services.postgres.corootIntegration.enable = true;

  # Coroot alerting lands HERE, where the talking parts of the fleet live: a webhook
  # receiver (PORTS.corootAlerts, tailscale0-only) that posts every Coroot alert/incident
  # into a Matrix room as the @coroot bot - one message for me (@akos) plus an @hermes
  # mention asking the agent to summarize what happened and diagnose it (the agent dials
  # akos01's Coroot API/MCP over the one pinned egress hole for real evidence). hp is the
  # receiver only; the akos01 server half of the wiring derives automatically, and
  # coroot-alert-configure registers the integration on akos01 hourly - no UI step.
  # RUNBOOK-coroot-alerts.md: the sops secrets. (modules/services/coroot-alerts.nix)
  MODULES.services.corootAlerts.enable = true;
  # The UltraTrainer tunnels are SPAWNED apps (the 2026-11-13 doctrine: the herdr menu
  # row is the on-switch, so "no instances available" + "no connectivity with 1 upstream
  # service" fire all day when I'm not training). Coroot has no per-app alert mute, so
  # they ride the module's quiet-category mechanism: "_/*ultra-trainer*" catches both
  # lab-web-ultra-trainer-r4uai01 (the robot tunnel) and datalab-web-ultra-trainer (the
  # TU-head tunnel) in hp's "_" systemd namespace; their alerts+incidents stay computed
  # and visible in the Coroot UI but are no longer routed to the webhook, i.e. nothing
  # lands in the Matrix alert rooms. The reconciler on akos01 applies this
  # (quietCategories merge across flake hosts); owner ask 2026-11-18.
  MODULES.services.corootAlerts.quietCategories.spawned-on-demand = "_/*ultra-trainer*";
  # OmniRoute's Coroot-EE LLM SLO incidents are structural noise, owner ask 2026-11-24:
  # the app carries the fleet's whole inference load (every harness + service + the
  # bootstrap boxes) through ONE upstream (futurelab, whose key omniroute's own limiter
  # queues at remainingForQueue=120s; measured: p50 stream 59-86s under load, healthz
  # event-loop lag spikes to 19s, 4.1h cpu-throttle time at the 200% row). The EE
  # latency/llm-latency burn-rate engine fires a CRITICAL incident on every busy burst
  # and resolves it on the next quiet window - 182 incidents since Sep 15, 53 today -
  # pure fire/resolve ping-pong in the alert feed. The incidents stay computed and
  # visible in the Coroot UI (that's where the real signal is: the leak ramp and
  # resource_pressure 503s the limits.nix row tracks); only the webhook spam stops.
  # If the gateway is ever replaced by something that isn't a queue-heavy LLM proxy,
  # delete this line and its app falls back to the notifying "application" category.
  MODULES.services.corootAlerts.quietCategories.llm-gateway = "_/*omniroute*";
  # Owner ask 2026-12-01: the @hermes "summarize + diagnose" follow-ups are annoying -
  # the omniroute wedge bursts fire the llm-latency ping-pong the line above already
  # mutes, and whatever still reaches the room gets an agent turn on top of the alert
  # message itself. Empty diagnoseOn = the receiver announces every firing alert
  # exactly as before, but NEVER wakes Hermes (the mention is what trips
  # MATRIX_REQUIRE_MENTION, so no mention, no agent turn, no summary). The prompt,
  # the MCP egress hole and the viewer key stay wired; flip the severities back to
  # ["WARNING" "CRITICAL"] to re-enable.
  MODULES.services.corootAlerts.diagnoseOn = [];

  # n8n, the n8n-sandbox runner and LibreChat were removed from the fleet on 2026-10-24
  # (PLAN.md §1.5).

  # Paseo (hub + relay + paseo-hermes, formerly enabled here - RUNBOOK-paseo.md) and
  # litellm were retired fleet-wide on 2026-11-11: herdr (modules/services/herdr.nix)
  # replaced the Paseo hub/machine control plane, OmniRoute replaced litellm as the
  # gateway. The enable flips are gone; the modules stay for their pass-through parts
  # until the runbook/secret cleanup lands.

  # omp (the terminal coding agent) on this host, for root's shell - replacing the
  # opencode install (owner ask 2026-11-27; the laptop user consolidated onto omp alone
  # 2026-11-19, this is the same cutover for the Hermes environment's host). hp has no
  # akos uid, so the module is enabled directly with the API-key secrets mounted root:root
  # (secretOwner/secretGroup). What root gets is exactly what akos has on legion5: the
  # module's gateway catalogue from modules/services/model-catalog.nix + the
  # modelRoles overlay pin, keyed by the gateway route spelling ("omniroute/<gateway
  # id>", the module's derived default since 2026-12-10 - no host names it any more),
  # smallModel following defaultModel by the module's own default. Enabling omp also
  # activates the fleet's per-harness feeds on this host
  # (agent-documents' MCP + skills into ~/.omp/agent, mcp-perplexity's client merge,
  # herdr's skill sync) - the same layer akos gets on the laptop.
  MODULES.services.omp = {
    enable = true;
    users = ["root"];
    secretOwner = "root";
    secretGroup = "root";
  };

  # The agent dev sandbox (modules/dev/agent-sandbox.nix), owner ask 2026-12-04:
  # a SECOND rootless docker daemon (own namespace/data-root/socket - an agent
  # holding its socket can never see or kill a fleet container), the devcontainer
  # CLIs pinned to it (agent-docker / agent-devcontainer / load-sandbox-image),
  # the nix-built RE/debug dev image (gdb, stlink, openocd,
  # radare2, ARM toolchain), and the
  # gdb/stm32 MCP servers on root's omp + the tool set on Hermes' PATH.
  # No host values needed - consumers names who drives it through omp.
  MODULES.services.agentSandbox = {
    enable = true;
    consumers = ["root"];
  };

  # Personal agent stack - see RUNBOOK-hermes.md next to this file for the manual steps (sops
  # secrets, bridge logins, OAuth). The mautrix bridges put WhatsApp, Signal and Slack chats into
  # it; Hermes talks to akos there and can read the bridged rooms it is invited to.
  # Identity is the public domain now: @akos:akosp.app, served at https://m.akosp.app through the
  # Cloudflare Tunnel with federation ON (matrix.nix's `public` options: the m. + apex routes and
  # the .well-known delegations), so other homeservers can reach it. https://matrix.hp stays up on
  # the tailnet for Element and the bridges. Account creation stays closed to everyone: open
  # registration is off, and the only accounts that exist are the ones matrix.nix provisions from
  # sops (akos, hermes). Element stays tailnet-only.
  # The matrix.hp -> akosp.app server_name migration ran as a rooms-wipe (accounts, Mattermost
  # logins, channel attachments and ghost registrations kept; old Matrix-side message copies,
  # which duplicate the networks' own history, were dropped - newer Synapse recomputes v11 event
  # IDs from the event JSON, so a rewritten history can never load). Runbook: RUNBOOK-cloudflare.md.
  MODULES.services.matrix.serverName = "akosp.app";
  MODULES.services.matrix.public.enable = true;
  # One namespace for all Matrix bridges. whatsapp/signal/slack/discord are mautrix
  # appservices (see modules/services/mautrix.nix); Mattermost rides in via matterbridge
  # instead of a second appservice: relay style, one bot user, chats attached with `!mm
  # join` in the control room; its login-as-you credentials come from sops
  # (mattermost/password).
  MODULES.services.matrix = {
    enable = true;
    # 2026-11-26 (owner ask): Element's web client is OFF on hp - the desktop
    # element-desktop (users/akos.nix) and the phone clients cover it; the
    # homeserver itself (https://matrix.hp, MAS, the bridges) is unaffected.
    element.enable = false;
    # MAS delegation: browser/QR logins, per-device tokens, passwordless for humans. Legacy
    # clients (bridges, Hermes) keep working through the compat splitter. Costs double-puppeting
    # and bridge-side E2EE (appservice login is rejected by MAS) - see matrix.nix's mas option.
    mas.enable = true;
    whatsapp.enable = true;
    signal.enable = true;
    slack.enable = true;
    discord.enable = true;
    # XMPP puppeting bridge (jmpchat-matrix-bridge) against the local Prosody below - the one
    # bridge here with Matrix-side E2EE on. Login: DM @jabberbot:akosp.app, "!jabber login".
    jabber.enable = true;
    mattermost = {
      # puppeting bridge: messages appear from the real Mattermost users, and sends appear as me
      # OFF for now: too many bridged channels made Element lag (2026-10-24). Flip back on after
      # the MAS reset once the client can keep up.
      enable = false;
      user = "AkosPapp";
      teams = ["fsinf" "w-inf-tuwien"];
    };
    matterbridge = {
      # relay-style predecessor, replaced by mautrix-mattermost (everything came from one
      # account). Its rooms stay in the database as orphans until pruned by hand; re-enabling
      # this one also requires disabling mattermost above (they would double-relay).
      enable = false;
    };
  };

  # Prosody XMPP server hosting akosp.app (same domain as Matrix; JIDs like akos@akosp.app).
  # Reachability is through the Cloudflare Tunnel (websocket + XEP-0156 host-meta on
  # xmpp.akosp.app; the old IPv6-direct design died because TU Wien drops inbound v6 and the
  # bridge cannot do SRV - the header of modules/services/xmpp.nix carries the 2026-11-15
  # measurements). The DNS-01 cert from Let's Encrypt still fronts direct 5222/5269 for
  # tailnet/LAN clients. Accounts come from sops (xmpp/*_password), hashed into Prosody once
  # at first boot. Matrix side: the jabber bridge above. Runbook: RUNBOOK-xmpp.md.
  MODULES.services.xmpp.enable = true;

  MODULES.services.hermes-agent = {
    enable = true;
    # The default futurelab/main uses the API-key connection rather than the
    # quota-limited Codex pool. Every gateway model - codex/gpt-6.2-sol
    # included - stays switchable per chat via /model (discover_models) with its
    # catalogue window pinned.
    # The agent's dev-loop (owner handoff 2026-12-12): it builds Flask/web apps
    # as uid hermes and must curl them end-to-end; every non-allowlisted
    # 127.0.0.1 port died REJECT icmp-port-unreachable from the private-range
    # rule. 8300-8400 is the stated dev band (PORTS owns nothing there; 8443
    # traefikFunnelPublic stays outside it); loopback-only, owner-uid-matched.
    extraAllowedLoopbackPortRanges = [
      {
        start = 8300;
        end = 8400;
      }
    ];
    # The gateway's Webapp IS the browser workspace now (owner ask 2026-12-19: the web
    # dashboard is deprecated upstream, `hermes gateway migrate --backends` refuses to
    # touch Nix units and instructs this exact config move). The fork's activation
    # strip-legacy script + the module's settings block own config.yaml; sign-in is the
    # same akos credential the old dashboard used. The standalone hermes-webui service
    # stays enabled alongside it (its own module) - it replaced the embedded workspace
    # in December and the migration does not touch it.
    webapp.enable = true;
    # Bind the Syncthing notes share (the MODULES.services.syncthing.shares entry above) into
    # the agent's sandbox at <stateDir>/notes, with the tmpfiles modes (hermes-agent.nix -
    # whole-share 2775 since the 2026-11-27 vault restructure, agent edits the vault like the
    # owner does). hp's syncthing runs as `syncthing` - the default.
    # hostView: owner ask 2026-11-26 - `ls /var/lib/hermes/notes` from a root shell showed the
    # empty mountpoint and read as "my files are gone"; the bind makes the vault visible on the
    # host too (its real home stays the Syncthing share at /var/lib/notes).
    # editableShares=["attachments"]: notes land in the vault through devices without the
    # fleet syncthing UMask (the phone/laptop Obsidian apps write their own 0644), so the
    # one folder whose content is created THERE needs the 2775 re-assert; every folder the
    # agent or syncthing creates is already group-writable via UMask=0002.
    notes = {
      enable = true;
      hostView = true;
      editableShares = ["attachments"];
    };
  };

  # omp AS the Hermes account (modules/services/hermes-omp.nix, owner ask
  # 2026-12-12): ssh hermes@hp (the sshAccess keys above) -> `omp` with the
  # same gateway catalogue/model/memory as root's omp, Hermes' live MCP set
  # (translated from its config.yaml at activation + on change), every skill
  # pack Hermes sees, and the account's own minted key identity. The `hermes`
  # CLI stays exactly as it was.
  MODULES.services.hermesOmp.enable = true;

  # Semantic search over the notes vault (modules/services/vault-search.nix,
  # owner ask 2026-12-12): the indexer embeds changed notes through hp's own
  # OmniRoute (futurelab/embed, the mnemopi model) into a local
  # sqlite index; the loopback MCP+REST daemon feeds root's omp + Hermes here,
  # and the tailnet reaches it at https://vault-search.hp with the sops gate
  # token (vault-search/token - seed before switch or the daemon fails closed
  # by design). hp is the indexer because the whole vault lands on it via
  # syncthing (the shares block above).
  MODULES.services.vaultSearch = {
    enable = true;
    zotero.receive = true;
    ompUsers = ["root"];
    # The syncthing notes share IS the vault (the shares block above); the
    # plugin lands in its .obsidian, which hp deliberately SYNCS - so the
    # phone's Obsidian gets Vault AI Search from this one activation, and
    # hermes-desktop's Obsidian reads it from the same files.
    obsidianVaults = ["/var/lib/notes"];
  };

  # The office/document toolkit (modules/services/agent-documents.nix): the pinned
  # python env + CLI set (`python`/`office-python` shims, soffice, docx, xlsx, pdfdo,
  # md2office, office2docx, doc2md) on the Hermes units' PATH, the fleet skills pack
  # at /etc/hermes-skills (skills.external_dirs), and the stdio `documents` MCP
  # server. This is what makes Hermes' BUNDLED pdf/microsoft-office skills work on
  # NixOS (their `python -c "import docx,..."` probe hits the shim; the Docker-style
  # venv fallback can never build here, see the flake's hermes-agent input comment).
  MODULES.services.agentDocuments.enable = true;

  # Hermes' own virtual desktop (modules/services/hermes-desktop.nix), 2026-11-20:
  # Xvfb :99 + openbox + x11vnc (loopback, VNC password hermes/desktop_vnc_password
  # in sops) exported to the browser through noVNC behind Traefik as
  # https://hermes-desktop.hp (tailnet), plus a headed-Chromium Playwright MCP
  # server Hermes drives over loopback. The agent's computer-use surface; the
  # `desktop` skill (agentDocuments) documents it for the agent.
  MODULES.services.hermes-desktop.enable = true;

  # Hermes' calendar, out to the world: a token-gated ICS feed at
  # https://hp.tail546fb.ts.net:8443/ics/<token>/hermes.ics (the token lives in sops as
  # hermes/ics_token) - this is what goes into Google Calendar. It exists because Tailscale's own
  # `serve` cannot: any serve entry makes tailscaled bind 443 on the tailscale IP, which is
  # Traefik's listener, and Traefik then dies at its next restart (this took down every *.hp site
  # once already). The feed file itself is /var/lib/hermes/ics-serve/hermes.ics, rewritten by
  # Hermes' cron job. See hermes-ics.nix.
  MODULES.services.hermes-ics.enable = true;

  # Trilium Notes (https://triliumnotes.org) as the knowledge base - https://trilium.hp on the
  # tailnet. The ETAPI token was created in the UI and stored in sops (trilium/etapi_token), so
  # Hermes reads and writes notes through it (see trilium.nix).
  # Retired by the owner during the 2026-11-12 review. 2026-12-09 (owner ask): its stored data
  # is gone too - /var/lib/trilium deleted on hp (no container, volume or database survived
  # the earlier retirement), and the dead sops subtree `trilium:` (etapi_token,
  # litellm_api_key - both guarded a wiped document.db) was removed. The module file stays as
  # the how-it-was-built record, same as joplin; re-enabling mints everything fresh.
  MODULES.services.trilium.enable = false;

  # Joplin (https://joplinapp.org), the Trilium alternative (API vs FILES: Hermes read/wrote
  # its markdown sync tree directly).
  # 2026-11-26 (owner ask): fully retired - the streamed desktop is OFF, the sftpgo /joplin
  # WebDAV sync target was removed from the daemon's DB, and the sync tree, container state
  # and stray dirs were deleted on the host. The notes job lives in the Obsidian vault
  # synced by Syncthing (modules/services/syncthing.nix shares). The module file stays as
  # the how-it-was-built record, same as trilium (paperless was deleted outright, see below).
  MODULES.services.joplin.enable = false;

  # paperless-ngx was fully deleted 2026-12-09 (owner ask "i am not using paperless, you can
  # even delete it"): the module, its PORTS/jail/limits rows and the archive dir
  # /var/lib/paperless are gone (containers, volumes and the Hermes API token were already
  # off/never minted when the owner retired it - the sops key paperless/api_token never
  # landed). Git history plus PLAN/RUNBOOK hold the how-it-was-built record; unlike
  # trilium/joplin no module stub stays, because nothing about its wiring (sqlite + valkey
  # broker pair) is worth keeping as a template.

  # Outline was tried and dropped - not needed. Its data (Postgres's "outline" database,
  # /var/lib/outline) was removed by hand on the host; see git history for how it was set up if
  # it comes back. mdbook (public docs) is unrelated and stays on.
  MODULES.services.outline.enable = false;

  # Public (Tailscale Funnel -> Traefik's `funnel` entry point) at https://hp.tail546fb.ts.net:8443/mdbook,
  # behind a git.robo4you.at login - see RUNBOOK-public.md. The docs follow the baumit-docs
  # package through a Forgejo webhook (same runbook).
  MODULES.services.mdbook = {
    enable = true;
    # Only the Owners team of the baumit org on git.robo4you.at.
    allowedGroups = ["baumit:owners"];
  };
  # Client ID and secret come from sops (idp/client_id, idp/client_secret).
  MODULES.security.idp.enable = true;

  # WebDAV (Zotero's sync target, served by the EXISTING sftpgo users; accounts are managed
  # in the WebAdmin UI at https://sftpgo.hp, never declaratively - see sftpgo.nix). The old
  # /joplin vfolder was removed with the Joplin retirement 2026-11-26 (pre-edit DB backup
  # on hp at /root/sftpgo.db.bak-20261126).
  # runAsUser = hermes STAYS: Zotero's storage and sqlite DB
  # under the hermes-owned state tree depend on the same uid story (idempotent ExecStartPre in
  # sftpgo.nix), and https://webdav.hp/zotero keeps working unchanged.
  MODULES.services.sftpgo = {
    enable = true;
    runAsUser = "hermes";
    tailnetWebdav.enable = true;
  };
  MODULES.services.i2pd.enable = false;
  # ML worker retired on hp (owner ask 2026-12-01, "turn off the immich processing"):
  # it ran CPU-only (no GPU here) and only ever mattered as the failover for when
  # legion5 is offline - akos01's immich server dials the flake-derived worker chain
  # and legion5 carries priority=10, so with the laptop up NOTHING ever reached hp's
  # worker anyway. Photos keep importing fine; their CLIP/smart-search/metadata jobs
  # queue on the server and drain when legion5 comes online. The service-graph edges
  # and the tailnet forward to hp:3003 retire automatically (both derive from this
  # flag in immich.nix/service-graph.nix). Flip back to true to rejoin the chain.
  MODULES.services.immich.machineLearning.enable = false;
  # The immich SERVER moved to akos01, but the pre-migration immich database stayed
  # on this box's shared postgres, and the L3 dumpall (MODULES.system.znapzend's
  # pgDumpDir) reads every database on this cluster. That DB carries a REGISTERED
  # vchord extension (immich 3.x created it while the server was still here), so on
  # a bare package pg_dumpall dies at pg_get_indexdef on every vchord index:
  # 'could not access file "vchord"'. Re-added exactly what the nixpkgs immich module
  # shipped while services.immich.database.enable was still set here - same package
  # version, same preload. Retire together with the leftover DB itself.
  services.postgresql.extensions = ps: [
    ps.pgvector
    ps.vectorchord
  ];
  MODULES.services.postgres.preloadLibraries = ["vchord.so"];
  MODULES.services.searx.enable = true;
  MODULES.nix.substituters.airlab-attic.enable = true;
  MODULES.nix.substituters.airlab-attic.push.enable = true;

  # Networking: NetworkManager owns DHCP. Measured 2026-11-15: NM held .232 on the
  # WAN NIC while a legacy dhcpcd held a SECOND concurrent lease .235 on the same
  # interface plus one on wlo1 (profiles/global pulled NM in for the TU campus;
  # dhcpcd's mkForce from before that was never retired). dhcpcd's bridge/tap
  # deny-list (microvm-host.nix) stays as a no-op safety net.

  services.logind.settings.Login = {
    # lid closed = keep working, on battery AND external power AND docked
    # (HandleLidSwitch alone only covers the battery case; the other two keys
    # default to "lock" in systemd >= 256 and win when AC/dock is active)
    HandleLidSwitch = "ignore";
    HandleLidSwitchExternalPower = "ignore";
    HandleLidSwitchDocked = "ignore";
    HandlePowerKey = "ignore";
  };

  networking = {
    networkmanager.enable = lib.mkForce true;
    # 2026-12-21: rtw88 link power save was ON; it adds latency spikes to interactive
    # traffic on wlo1 (secondary polish, NOT the throughput ceiling - that was the
    # relayed-netbird tailscale endpoint, fixed by netbird deselection above). Turning it
    # off declaratively RESTARTS NetworkManager (wlo1 re-association, ~8s blip, the DRBD
    # connections drop and recover); the switch that first landed this line paid that cost
    # at 18:24. Don't flip it back without meaning another NM restart.
    networkmanager.wifi.powersave = false;
  };
  hardware.cpu.amd.updateMicrocode =
    lib.mkDefault config.hardware.enableRedistributableFirmware;

  boot.kernel.sysctl = {
    "net.ipv6.conf.all.disable_ipv6" = 1;
  };
  # 2026-11-09 teardown wrongly blamed unreachability; the 2026-11-11 re-enable's real
  # blockers were hp having no host-key pin for r4unb02 ("Host key verification
  # failed" logged as "failed to start SSH connection") plus a dangling identity
  # symlink - both fixed in modules/nix/builders/airlab.nix (pinned identity +
  # ssh/airlab-known-hosts, keys cross-checked against akos01's, the laptop's and a
  # fresh hp keyscan). The route is the tailnet's (table 52), not netbird's.
  # 2026-12-12: disabled again for two unrelated reasons. (a) A dead docker bridge
  # "mcp-agents" (172.18.0.0/16, created 2026-09-16, linkdown) shadowed the 172.18
  # route table-wide (ip route get -> ENOROUTE); it has been `docker network rm`'d
  # and the route resolves via the lab router (10.50.0.1) again - nothing nix owns
  # recreated it. (b) r4unb02 itself is OFF (no ARP/ICMP answer from hp or akos01).
  MODULES.nix.builders.airlab = false;

  # datalab agent sessions, 2026-11-11: hp hosts the ssh into the TU cluster inside tmux
  # so phone/laptop disconnects stop datalab's idle-reaper from killing the agent, while
  # the connection still ends WITH the harness (modules/services/datalab-harness.nix owns
  # the mechanics; tuvpn.boot keeps the tunnel up 24/7 - it is already this box's job).
  # The pi PATH was verified against a plain non-login `ssh datalab` (the opencode row
  # retired with the module 2026-11-27; the cluster keeps whatever the user installed there).
  MODULES.services.datalabHarness = {
    enable = true;
    user = "alexander.lampalzer";
    knownHosts = lib.removeSuffix "\n" (builtins.readFile ../../users/datalab-known-hosts);
    harness = {
      pi = {};
      # cmd "" = no agent, no remote tmux: a plain login shell on datalab, living and
      # dying with its dl-shell core terminal like every harness (reaper-safe).
      shell.cmd = "";
      # UltraTrainer (the A2RL video-training web app), 2026-11-13: spawned like any
      # harness (herdr menu row / `ultra-trainer` in a dl terminal / datalab-harness
      # ultra-trainer), runs `./run.sh` on the head with UT_PORT pinned to the number
      # hp's persistent loopback tunnel binds (PORTS.ultraTrainer; one port both ends).
      # The UI then answers at https://ultra-trainer.datalab.hp for the whole tailnet
      # WITHOUT any browser-side -L forward; until it is spawned the tunnel is up but
      # nothing listens head-side, so the site 502s - spawning from the menu is the
      # on-switch (the app keeps training jobs alive in its harness-ultra-trainer tmux
      # across phone disconnects, like every harness).
      ultra-trainer = {
        cmd = "cd ~/ultra-trainer && exec ./run.sh";
        portEnv = "UT_PORT";
        port = config.PORTS.ultraTrainer;
      };
    };
    # hp's third herdr identity (see the herdr block above: users.datalab +
    # machines.hp-datalab): every pane of that server execs the pinned cluster ssh
    # directly, the TU keepalive IS the terminal. Same trust set as hermes/root (one
    # human owns all keys; revocation = delete the line, redeploy).
    terminalAccess = {
      enable = true;
      authorizedKeys = [
        (lib.removeSuffix "\n" (builtins.readFile ../../users/akos-laptop.pub))
        (lib.removeSuffix "\n" (builtins.readFile ../../users/herdr-hub.pub))
        (lib.removeSuffix "\n" (builtins.readFile ../../users/herdr-mobile.pub))
      ];
    };
  };

  # The phone's ssh client keys its saved hosts by hostname, so it cannot hold hp twice
  # (root@hp and hermes@hp already exhaust it... one name, one entry). The alias gives
  # datalab its own name for the SAME sshd + tailnet IP: the phone adds
  # datalab@datalab.hp and lands in the pane-shell account. No router, no listener -
  # one address= record in the hp zone (modules/networking/dns.nix aliases).
  MODULES.networking.dns.aliases = ["datalab"];

  # The robot's UltraTrainer on the tailnet, 2026-11-13: hp dials r4uai01 through the
  # hub's herdr catalog identity (herdr-r4uai01 -> apapp@10.210.0.50 over the lab netbird
  # route, pinned keys, hub key via the Match-root rule) and republishes the app's port
  # on loopback; Traefik serves https://ultra-trainer.r4uai01.hp with a step-ca cert
  # (same "ultra-trainer" name as the datalab instance, one less spelling to remember).
  # Spawn-side: `ultra-trainer` runs ON r4uai01 (its ~/.local/bin launcher, tmux
  # attach-or-start, UT_PORT=8148 - the module header carries the exact one-time manual
  # block; r4uai01 is Ubuntu, outside this flake). The robot-side code is untouched by
  # hp - a reboot or lab power cycle needs NO tunnel restart here (Restart=always
  # re-dials) and no app start there (spawn it from the phone/laptop menu as always).
  # 502 until spawned, by design; the training outlives the pane via the robot's tmux.
  MODULES.services.labWebTunnels = {
    enable = true;
    # sshHost spelled out: the attr keys the APP (a machine can host several web UIs),
    # the alias keys the MACHINE - the module's "herdr-<attr>" default only fits when
    # the two coincide.
    tunnels."ultra-trainer-r4uai01" = {
      sshHost = "herdr-r4uai01";
      subdomain = "ultra-trainer.r4uai01";
      port = config.PORTS.ultraTrainerR4uai01;
      # r4uai01 is powered OFF and off-netbird (No route to host on 10.210.0.50,
      # restart counter >2000 pre-deploy). Its re-dial cycle kept parking start
      # jobs on the activation transaction and aborting the switch (hp 2026-12-19
      # 02:35/03:33 - both rollbacks named this unit). DNS/cert/router stay; the
      # UI answers 502 until this flips back true when the robot is up again.
      enable = false;
    };
  };

  # The music stack (owner ask 2026-12-19): Navidrome streams /var/lib/music/library
  # to the phone/laptop at https://navidrome.hp (named for the app, owner call
  # 2026-12-19), and the vendored music-glue MCP daemon
  # (search/fetch/recommend/playlist tools; modules/services/music.nix) lets Hermes
  # EDIT the library - fetches land through it, playlists too, and Navidrome's watcher
  # picks every change up on its next scan. The library was seeded by rsync from
  # legion5's /scratch/music (the project's dev state); the glue's state.db rode along,
  # so the dedupe/feedback history is intact. hp is the server host because hermes
  # runs here and every dial is loopback (the TUI clients on other hosts reach it
  # through Traefik - music-client.nix).
  MODULES.services.music = {
    enable = true;
    # root's omp gets the same MCP server Hermes does (the vault-search precedent).
    ompUsers = ["root"];
  };
  # Navidrome tile (the install-omp precedent): opens the web UI on the tailnet.
  # The icon rides the selfhst CDN, NOT navidrome's own android-chrome png: that
  # one renders as a dark near-invisible blob on the dark theme (owner report
  # 2026-12-19), and every tailnet-direct tile icon goes dark-broken whenever
  # hp's Traefik config breaks (the 404-storm of this evening).
  MODULES.services.homepage.services.navidrome = {
    href = config.MODULES.networking.traefik.urlOf "navidrome";
    icon = "sh-navidrome";
    description = "Navidrome - stream the fleet music library";
  };

  # Footprint cuts (owner ask 2026-12-17): 512M journal cap + daily store GC.
  MODULES.system.journal.enable = true;
  MODULES.nix.gc.enable = true;

  # Service-HA DRBD storage prerequisites (plan step 2), GO 2026-12-21:
  # hp is data node id 0 (preferred) via the hosts/ha-inventory.nix defaults -
  # no per-host overrides. The fail-closed gate stays in the module: the
  # mesh only renders when every ACTIVE member has its recorded tailnet IP.
  MODULES.system.serviceHa.enable = true;

  # ---- vaultwarden takeover readiness (step-3 symmetry, 2026-12-21) ----
  # The takeover is only failover-able if BOTH data hosts can run the app:
  # the promoter starts the ha-vaultwarden chain on whichever node holds
  # Primary, so hp must carry the same app module, the same jail posture
  # (jail.nix vaultwarden row: deny-all egress, clients IN), and the same
  # manage flip as akos01 - otherwise hp's manage=true trips the module's
  # "app enabled here" assertion and the placement is one-sided.
  # DORMANT BY CONSTRUCTION while the volume is Secondary here: with
  # manage.vaultwarden the app unit is NOT wanted by multi-user.target
  # (verified in the unit set: WantedBy=ha-vaultwarden.target only), so hp
  # never starts it at boot; the traefik route vaultwarden.hp (+ DNS +
  # step-ca cert) answers 502 while dormant - an unroutable pointer, not
  # an exposure. The sops admin token decrypts here too (hp is a secrets.yaml
  # recipient). DOMAIN derives per-host (https://vaultwarden.hp here vs
  # ...akos01 there): informational only (invites/links), the SQLite data
  # is host-agnostic - the movable svc:vaultwarden name is plan step 4.
  # SWITCHING TO A CLOSURE WITH manage=true IS ITSELF THE §10 GO ACTION:
  # the activation stops vaultwarden.service on akos01 (boot-start removed);
  # §10's bootstrap + `systemctl start ha-vaultwarden.target` bring it up
  # on the DRBD view. Until §10 runs, the service stays DOWN there.
  MODULES.services.vaultwarden.enable = true;
  MODULES.security.jails.vaultwarden.enable = true;
  MODULES.system.serviceHa.manage.vaultwarden = true;
  # §10.2 window (plan step 5, GO 2026-12-21): hp takes omniroute - boot
  # want drops, the promoter starts the container on the DRBD view only.
  MODULES.system.serviceHa.manage.omniroute = true;
}
