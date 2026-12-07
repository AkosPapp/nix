{
  lib,
  stdenv,
  python3,
  fetchurl,
  unzip,
}: let
  # mcp is the bridge's ONLY runtime dep (wheel METADATA of 7.1.0). Its pin is
  # mcp>=1.28.1,<2; the 26.11 bump moved the top-level mcp to 2.3.0, which REMOVED
  # mcp.server.fastmcp, so the env rides python3Packages.mcp_1 (1.29, the v1 ABI
  # sibling). One interpreter, one mcp, no split-path surprises - re-verified at
  # the bump: `mcp.server.fastmcp`, `mcp.server.transport_security`, `mcp.types`
  # all resolve at 1.29.
  pyEnv = python3.withPackages (ps: [
    ps.mcp_1
  ]);
in
  # ghidra-mcp-bridge (github.com/bethington/ghidra-mcp, release 7.1.0): the stdio
  # MCP end of the most-maintained Ghidra MCP project (220 tools, Ghidra
  # debugger + headless server included). The wheel is NOT on PyPI - it is a
  # GitHub release ASSET, vendored here by URL + fixed sha256. Architecture: the
  # bridge is a plain HTTP multiplexer to the companion GhidraMCP EXTENSION
  # (loaded inside the headless Ghidra server - see
  # MODULES.services.agentSandbox's agent-ghidra unit, which runs the SAME jar
  # from the SAME release via upstream's classpath entrypoint). No Ghidra, no
  # Java, no port of its own; reads GHIDRA_MCP_URL (default
  # http://127.0.0.1:8089) and refuses non-loopback URLs unless
  # GHIDRA_MCP_AUTH_TOKEN is set.
  #
  # The extension jar is built against Ghidra 12.2 exactly ("extension only
  # loads in the exact Ghidra version it was built for") - which pins the ghidra
  # trio (server jar + ghidra + the image's ghidra) to the unstable set's
  # ghidra 12.2; see MODULES.services.agentSandbox.
  #
  # Bump: version + the wheel sha256 from
  # https://github.com/bethington/ghidra-mcp/releases/latest (the .whl asset; the
  # sibling extension zip is hashed in the module, where the server jar comes
  # from it).
  stdenv.mkDerivation rec {
    pname = "ghidra-mcp-bridge";
    version = "7.1.0";

    src = fetchurl {
      url = "https://github.com/bethington/ghidra-mcp/releases/download/v${version}/ghidra_mcp_bridge-${version}-py3-none-any.whl";
      hash = "sha256-y+7o4DmDj22F8ukZOSN2XWt7/rcduKNdF2N3EZhCSGs=";
    };

    nativeBuildInputs = [unzip];

    # A wheel is a zip of an already-built package: unpack, land the import
    # package in a site-packages dir, and expose the release's own console
    # entry (bridge_mcp_ghidra.cli:main) as a wrapper around `-m` on the env
    # interpreter, with the package dir prepended to PYTHONPATH.
    unpackPhase = ''
      unzip -q $src -d wheel
    '';

    installPhase = ''
      runHook preInstall
      mkdir -p "$out/${python3.sitePackages}"
      cp -r wheel/bridge_mcp_ghidra "$out/${python3.sitePackages}/"
      mkdir -p "$out/bin"
      # The runtime wrapper. Written through a QUOTED heredoc so nothing in it
      # expands at build time (the printf attempt on 2026-12-04 emitted a eaten-
      # brace PYTHONPATH line: "site-packagesPYTHONPATH:+..." - no module was
      # ever found), then placeholder-substituted with sed.
      cat > "$out/bin/bridge-mcp-ghidra" <<'WRAP_EOF'
      #!/bin/sh
      PYTHONPATH="@@SITE@@''${PYTHONPATH:+:''${PYTHONPATH}}" exec "@@PY@@" -m bridge_mcp_ghidra "$@"
      WRAP_EOF
      sed -i "s|@@SITE@@|$out/${python3.sitePackages}|; s|@@PY@@|${pyEnv}/bin/python|" \
        "$out/bin/bridge-mcp-ghidra"
      chmod +x "$out/bin/bridge-mcp-ghidra"
      runHook postInstall
    '';

    meta = {
      description = "stdio MCP bridge to the GhidraMCP headless server (220 RE tools)";
      homepage = "https://github.com/bethington/ghidra-mcp";
      license = lib.licenses.asl20;
      mainProgram = "bridge-mcp-ghidra";
    };
  }
