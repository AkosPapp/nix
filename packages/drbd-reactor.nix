# drbd-reactor v1.12.0 (LINBIT) - the promoter plugin that drives the
# ha-<res> unit chains in hosts/ha-placement.nix. NOT in nixpkgs (checked
# 2026-12-21: pkgs/by-name 404, search.nixos.org has no entry for 26.11),
# so it is packaged in-repo. The ONE new package of the service-HA plan.
#
# Pin: tag v1.12.0 - the exact version the placement TOML schema was
# verified against (its promoter reference documents preferred-nodes-policy,
# on-quorum-loss and stop-services-on-exit as used by ha-placement.nix).
# Pairs with the plan's drbd-utils 9.34.0 / driver 9.3.4.
#
# Hash bootstrap note (2026-12-21): the fetch hashes below were learned by
# deliberately-failing fixed-output builds (throwaway evals, network OK);
# cargoHash is the vendor of the committed Cargo.lock.
{
  lib,
  fetchFromGitHub,
  rustPlatform,
  openssl,
  pkg-config,
  installShellFiles,
}:
rustPlatform.buildRustPackage rec {
  pname = "drbd-reactor";
  version = "1.12.0";

  src = fetchFromGitHub {
    owner = "LINBIT";
    repo = "drbd-reactor";
    rev = "v${version}";
    hash = "sha256-4OrlaLVI3sc+N/pzqaJWiJtQ35vc6RwUAkzGWuruM9Y=";
  };

  cargoHash = "sha256-yUbOegnFatV/SEeKL0otAXi/hW6hCVeVTBkRV6ZaCms=";

  nativeBuildInputs = [
    pkg-config
    installShellFiles
  ];

  buildInputs = [openssl];

  # The upstream Makefile is not used (buildRustPackage drives cargo);
  # upstream ships no completion data to install. Tests need a live DRBD
  # (proc drbd + drbdsetup) which the sandbox has no access to; upstream
  # CI runs them in privileged containers.
  doCheck = false;

  postInstall = ''
    install -Dm644 example/drbd-reactor.toml $out/share/doc/drbd-reactor/drbd-reactor.toml
    install -Dm644 doc/promoter.md $out/share/doc/drbd-reactor/promoter.md
  '';

  meta = {
    description = "Reacts to DRBD events via plugins (promoter, prometheus, umh, agentx)";
    homepage = "https://github.com/LINBIT/drbd-reactor";
    license = lib.licenses.asl20;
    mainProgram = "drbd-reactor";
    maintainers = [];
  };
}
