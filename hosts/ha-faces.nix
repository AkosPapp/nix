# The HA faces of the takeover workloads - the Cloudflare `ha` tunnel identity
# and the Tailscale Service name the DRBD-Primary host advertises for the
# gateway. Same shape and same reasoning as hosts/ha-placement.nix (the unit
# names and policies there are this file's precedent): facts that MUST be
# byte-identical on every data host live HERE, the modules import it for their
# defaults, hosts write one `enable` line. A per-host restatement is the
# divergence bug this file exists to prevent (Rule 2).
#
# Created 2026-12-21 (design /tmp/ha-single-url.txt):
# - tunnel `ha` (uuid below): created with `cloudflared tunnel create ha` on hp
#   using the account cert (sops cloudflare/cert_pem); credentials JSON stored
#   as sops cloudflare/ha_tunnel_credentials (both data hosts are sops
#   recipients - .sops.yaml). The hostnames on it are served EXCLUSIVELY by
#   promoter-gated connectors (modules/networking/dns/cloudflare-ha-tunnel.nix);
#   the always-on per-host `hp` tunnel must NEVER carry any of these labels -
#   Cloudflare tunnel routing is per-tunnel with no per-connector health
#   gating (see the module header for the doc-validated failure mode).
# - svc:omniroute: created via the Tailscale API (PUT
#   /api/v2/tailnet/<tailnet>/services/svc:omniroute, ports ["tcp:443"]; see
#   RUNBOOK-tailscale-policy.md "Services"); advertised chain-gated by
#   modules/networking/ha-faces.nix on whichever data host is Primary.
# - 2026-12-22 (design local://faces-abstraction.md §1/§7): every NEW tailscale
#   face needs the SAME one-time API create for its svc object
#   (`svc:<name>`, ports ["tcp:443"]) - tailscale-sync validates svc:
#   destinations but NEVER creates them; every NEW cloudflare face needs
#   `cloudflared tunnel create ha-<res>` + its credentials JSON in sops + a
#   `tunnels.<name>` line below. This file stays facts-only (values that are
#   NOT derivable: uuids, sops keys, the omniroute /v1 path pin).
{
  cloudflareHa = {
    # The zone fact only: tunnel identity moved under `tunnels` (one tunnel PER
    # RESOURCE - see modules/networking/ha-faces.nix header for why), keyed by
    # tunnel name, consumed by the registry's cloudflare sub-face defaults.
    domain = "akosp.app";
  };

  tunnels = {
    # omniroute's live tunnel, UNCHANGED (uuid/credentials as created
    # 2026-12-21); a ha-vaultwarden-style entry appears only when a CF face is
    # ever enabled for another resource.
    ha = {
      uuid = "f711c867-1f88-476b-8ff4-d7d7417423e9";
      credentialsSecret = "cloudflare/ha_tunnel_credentials";
    };
  };

  faces = {
    omniroute = {
      tailscale.svcName = "omniroute";
      # The svc:<name> MagicDNS + TailVIP belongs to this tailnet only; clients
      # resolve https://omniroute.tail546fb.ts.net (tailnet-internal, not public).
      cloudflare.paths = ["^/v1(/|$)"];
    };
  };
}
