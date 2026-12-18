# Lathe - a personal Zed fork (https://github.com/paterschris/lathe) - from the
# upstream GitHub release tarballs. Prebuilt binaries only: building a Zed fork
# from source is a full rustPlatform build of ~1000 crates for a binary upstream
# already ships, and the tarball is self-contained (bundled lib/, $ORIGIN/../lib
# RUNPATH), so all packaging needs is unpack + two missing libs (see buildInputs).
#
# Bumping:
#   1. version = "<new>" below; the src URL is derived from it.
#   2. Re-hash both platform hashes:
#        nix-prefetch-url --type sha256 \
#          https://github.com/paterschris/lathe/releases/download/v<ver>/Lathe-<ver>-x86_64-linux.tar.gz
#        nix hash convert --hash-algo sha256 --to sri <base32-above>
#      (the GitHub releases API also prints each asset's sha256 digest - they
#      match; `passthru.updateScript` does all of this automatically:
#      `nix run .#packages.x86_64-linux.lathe.updateScript --` from the repo root.)
#   3. Asset naming assumed stable: Lathe-<ver>-<arch>-linux.tar.gz. If upstream
#      renames assets the fetchurl fails loudly, not silently wrong.
#
# Upstream license is GPL-3.0-or-later (source at the GitHub repo); the closure
# of this package contains the binaries plus the bundled runtime libs only.
{
  lib,
  stdenvNoCC,
  fetchurl,
  autoPatchelfHook,
  alsa-lib,
  gcc-unwrapped,
  curl,
  jq,
  gnused,
  nix,
  writeShellApplication,
}: let
  platforms = {
    x86_64-linux = {
      asset = "x86_64";
      hash = "sha256-Gh1asPd2BfEyOmhpmcqoLw4zp0ez4zh5E65b6C3twuE=";
    };
    aarch64-linux = {
      asset = "aarch64";
      hash = "sha256-mwpQyc0Ug205CQ7X3y0IX+sEmHqpsPJvwJfOvEQ4paM=";
    };
  };
  platform =
    platforms.${stdenvNoCC.hostPlatform.system}
    or (throw "lathe: unsupported system ${stdenvNoCC.hostPlatform.system}");
in
  stdenvNoCC.mkDerivation (finalAttrs: {
    pname = "lathe";
    version = "1.28.0";

    src = fetchurl {
      url = "https://github.com/paterschris/lathe/releases/download/v${finalAttrs.version}/Lathe-${finalAttrs.version}-${platform.asset}-linux.tar.gz";
      hash = platform.hash;
    };

    # Tarball root is lathe.app/{bin,lib,libexec,share}.
    sourceRoot = "lathe.app";

    nativeBuildInputs = [autoPatchelfHook];
    # libasound.so.2 and libgcc_s.so.1 are the two NEEDED libs the bundle omits
    # (everything else - xcb, glib, xkbcommon, stdc++ - ships in the tarball's
    # lib/). They go in buildInputs, not runtimeDependencies: autoPatchelf only
    # resolves dependencies from buildInputs' lib dirs (runtimeDependencies just
    # extends RPATH); stdenvNoCC supplies no cc, hence naming libgcc explicitly.
    buildInputs = [
      alsa-lib
      gcc-unwrapped.lib
    ];

    installPhase = ''
      runHook preInstall

      mkdir -p $out/bin
      install -Dm755 bin/lathe $out/bin/lathe
      # bin/lathe resolves libexec/lathe-editor and lib/ relative to itself
      # ($ORIGIN/../lib RUNPATH) - keep the layout under one $out.
      cp -r lib libexec $out/

      # Desktop file: absolute Exec/TryExec so it launches without $out/bin on PATH.
      substituteInPlace share/applications/dev.lathe.lathe.desktop \
        --replace-fail "TryExec=lathe" "TryExec=$out/bin/lathe" \
        --replace-fail "Exec=lathe " "Exec=$out/bin/lathe "
      cp -r share $out/

      runHook postInstall
    '';

    passthru.updateScript = writeShellApplication {
      name = "lathe-update";
      runtimeInputs = [
        curl
        jq
        gnused
        nix
      ];
      text = ''
        file="$PWD/packages/lathe.nix"
        [ -f "$file" ] || { echo "run from the repo root ($file not found)"; exit 1; }
        tag_version="$(curl -fsSL https://api.github.com/repos/paterschris/lathe/releases/latest | jq -r .tag_name)"
        version="''${tag_version#v}"
        latest="$(curl -fsSL "https://api.github.com/repos/paterschris/lathe/releases/latest")"
        for arch in x86_64 aarch64; do
          # The releases API ships each asset's sha256; trust-but-verify against
          # the download once per bump is still a good habit (nix-prefetch-url).
          digest="$(jq -er --arg name "Lathe-$version-$arch-linux.tar.gz" \
            '.assets[] | select(.name == $name) | .digest' <<<"$latest")"
          sri="$(nix hash convert --hash-algo sha256 --to sri "''${digest#sha256:}")"
          sed -i "/asset = \"$arch\";/,/};/ s|hash = \"[^\"]*\"|hash = \"$sri\"|" "$file"
        done
        sed -i "s|version = \"[^\"]*\";|version = \"$version\";|" "$file"
        echo "lathe bumped to $version in $file"
      '';
    };

    meta = {
      description = "High-performance code editor (personal fork of Zed)";
      homepage = "https://github.com/paterschris/lathe";
      license = lib.licenses.gpl3Plus;
      mainProgram = "lathe";
      sourceProvenance = [lib.sourceTypes.binaryNativeCode];
      platforms = [
        "x86_64-linux"
        "aarch64-linux"
      ];
    };
  })
