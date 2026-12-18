{
  lib,
  stdenv,
  python3,
  fetchurl,
  unzip,
}: let
  # Runtime deps (wheel METADATA of 7.2.0): mcp>=2.3,<3 + mcp-types + pydantic.
  # 7.2.0 moved the bridge to the 2.x API (mcp.server.mcpserver,
  # mcp.shared.jsonrpc_dispatcher, mcp_types - none exist at 1.x), so the env
  # rides python3Packages.mcp (2.3.0 in 26.11), not the mcp_1 sibling.
  pyEnv = python3.withPackages (ps: [
    ps.mcp
    ps."mcp-types"
  ]);
in
  # ghidra-mcp-bridge (github.com/bethington/ghidra-mcp, release 7.2.0): the stdio
  # MCP end of the project - a plain HTTP multiplexer to the companion GhidraMCP
  # EXTENSION (loaded inside a headless Ghidra server running the SAME jar from
  # the SAME release; the fleet's host-side agent-ghidra unit was removed from
  # MODULES.services.agentSandbox 2026-12-17). No Ghidra, no Java, no port of its
  # own; reads GHIDRA_MCP_URL (default http://127.0.0.1:8089) and refuses
  # non-loopback URLs unless GHIDRA_MCP_AUTH_TOKEN is set. The wheel is NOT on
  # PyPI - a GitHub release asset, vendored by URL + fixed sha256.
  #
  # The extension jar loads only in the exact Ghidra it was built for (12.2),
  # which pins any ghidra trio (server jar + ghidra + the image's ghidra) to the
  # unstable set's ghidra 12.2 (git history of MODULES.services.agentSandbox
  # carries the retired wiring).
  #
  # Bump: version + the wheel sha256 from
  # https://github.com/bethington/ghidra-mcp/releases/latest (the .whl asset).
  stdenv.mkDerivation rec {
    pname = "ghidra-mcp-bridge";
    version = "7.2.0";

    src = fetchurl {
      url = "https://github.com/bethington/ghidra-mcp/releases/download/v${version}/ghidra_mcp_bridge-${version}-py3-none-any.whl";
      hash = "sha256-9GPruoe3JKJTadkWFjEpHE9h5u0HeVU1rAVVI8+7xKw=";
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
