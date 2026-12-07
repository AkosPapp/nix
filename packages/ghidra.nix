{
  lib,
  stdenv,
  fetchurl,
  unzip,
  makeWrapper,
  autoPatchelfHook,
  java,
  pam,
}:
# Ghidra 12.2 (the NSA release ZIP, binary redistribution - the same
# provenance nixpkgs' own ghidra had before it moved to a source build). The
# fleet needs EXACTLY 12.2 because the GhidraMCP headless-server jar is built
# against it and refuses to load anywhere else, and nixpkgs 26.05's ghidra is
# 12.0.4 while the unstable one compiles from source (a multi-GB gradle build
# per new revision). This port of the stable 12.0.4 recipe (unzip + launch.sh
# wrapper, no desktop item) gives the same runtime tree in seconds, on either
# package pool - which is what MODULES.services.agentSandbox (host server +
# dev image) pins.
#
# The zip sha256 is PUBLISHED upstream (and mirrored in the GhidraMCP
# project's own docker/Dockerfile ARG), so fetchurl+unzip is the honest fetch -
# no unpacked-tree hash to precompute.
#
# Bump: version + versiondate + hash from
# https://github.com/NationalSecurityAgency/ghidra/releases (the
# ghidra_<ver>_PUBLIC_<date>.zip asset + its sha256 in the release notes);
# keep MODULES.services.agentSandbox.ghidraMcpVersion in lockstep (the
# extension zip + server jar are version-locked to this release).
stdenv.mkDerivation rec {
  pname = "ghidra-bin";
  version = "12.2";
  versiondate = "20261016";

  src = fetchurl {
    url = "https://github.com/NationalSecurityAgency/ghidra/releases/download/Ghidra_${version}_build/ghidra_${version}_PUBLIC_${versiondate}.zip";
    hash = "sha256-LCzXdts8H2oJe6QYkiN4rDZJyt1ehEpvXwiK5iinvmc=";
  };

  sourceRoot = "ghidra_${version}_PUBLIC";

  nativeBuildInputs = [
    unzip
    makeWrapper
    autoPatchelfHook
  ];

  buildInputs = [
    (lib.getLib stdenv.cc.cc)
    pam
  ];

  dontStrip = true;

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/lib/ghidra"
    cp -a . "$out/lib/ghidra/"
    runHook postInstall
  '';

  postFixup = ''
    mkdir -p "$out/bin"
    ln -s "$out/lib/ghidra/ghidraRun" "$out/bin/ghidra"
    for bin in "$out"/lib/ghidra/support/*; do
      if [ -x "$bin" ]; then
        ln -s "$bin" "$out/bin/ghidra-$(basename "$bin")"
      fi
    done
    # Every support script (analyzeHeadless et al.) execs through launch.sh,
    # which resolves java off PATH: wrap THAT (the stable recipe's hook).
    wrapProgram "$out/lib/ghidra/support/launch.sh" \
      --prefix PATH : ${lib.makeBinPath [java]}
  '';

  meta = {
    description = "Ghidra software reverse engineering suite (upstream binary release, version-pinned for the GhidraMCP extension ABI)";
    homepage = "https://github.com/NationalSecurityAgency/ghidra";
    platforms = ["x86_64-linux"];
    sourceProvenance = with lib.sourceTypes; [binaryBytecode];
    license = lib.licenses.asl20;
    mainProgram = "ghidra";
  };
}
