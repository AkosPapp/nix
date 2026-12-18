{
  lib,
  fetchurl,
  beam,
}: let
  # getpaseo/paseo-relay's .tool-versions pins erlang 29 / elixir 1.20; beam.packages.erlang_29
  # carries an elixir_1_20 built against exactly that OTP. The 26.11 mix helpers no longer
  # take an `elixir` argument (2026-12-17 nixpkgs error: "mixRelease no longer takes elixir,
  # erlang or hex" - build with the package set that has the versions you need), so the set's
  # default elixir is swapped to 1.20 via overrideScope instead.
  beamPackages = beam.packages.erlang_29.overrideScope (final: prev: {
    elixir = prev.elixir_1_20;
  });
  version = "0.1.0";
  rev = "74de39d0498525436fababc49868ddebac6f8d2e";

  # No published image (Docker Hub and GHCR both lack getpaseo/paseo-relay) - upstream expects
  # `docker build` from source, so build the same OTP release with Nix instead.
  src = fetchurl {
    url = "https://github.com/getpaseo/paseo-relay/archive/${rev}.tar.gz";
    hash = "sha256-tFabkt6Vq15FRjjsMu/pFO2VzgUMPDvwtlvO+gDC2jo=";
  };

  # The GitHub archive unpacks to a <repo>-<rev>/ directory.
  sourceRoot = "paseo-relay-${rev}";

  deps = beamPackages.fetchMixDeps {
    pname = "paseo-relay-deps";
    inherit version src sourceRoot;
    mixEnv = "prod";
    hash = "sha256-0NBgnkUrIIer1bpoAjQFB7B7hJV3mctgavcmbYaIMbs=";
  };
in
  beamPackages.mixRelease {
    pname = "paseo-relay";
    inherit version src sourceRoot;
    mixFodDeps = deps;
    # mix.exs names the single release paseo_relay; systemd starts `_build/prod/rel/.../bin/paseo_relay`.
    mixReleaseName = "paseo_relay";
    # The upstream mix.exs ignores three advisory CVEs in cowlib/cowboy's *client* code paths,
    # which the relay (a server) doesn't run - same call upstream's CI makes.
    meta = {
      description = "Paseo Relay: stateless, zero-knowledge WebSocket relay for Paseo daemons/clients";
      homepage = "https://github.com/getpaseo/paseo-relay";
      license = lib.licenses.asl20;
    };
  }
