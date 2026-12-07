{
  lib,
  python3,
  fetchPypi,
}:
# gdb-mcp (PyPI `gdb-mcp`, github.com/datobena/gdb-mcp): a stdio MCP server that
# drives GDB - it spawns `gdb --quiet` itself as a pipe-fed child per session
# (gdb_session.py: asyncio create_subprocess_exec, prompt-scraped, not GDB/MI)
# and exposes start_binary / attach_to_pid / gdb_command / batch_commands /
# stop_session. Not in nixpkgs (verified against the pinned input 2026-12-04), so
# the sdist is built here from the repo's `callPackage ../../packages/*.nix`
# pattern (mcp-for-blender precedent).
#
# Bump: version + sdist sha256 from https://pypi.org/project/gdb-mcp/ (the sdist
# `nix hash file` prints; the fetchPypi pname keeps the underscore spelling).
#
# Deps are `mcp>=1.0.0` + `toml` (pyproject METADATA of 1.0.1). 26.11 moved the
# top-level mcp to 2.x, where `mcp.server.fastmcp` is GONE (FastMCP -> MCPServer,
# mcp.server.mcpserver) - the server code imports FastMCP, so it rides
# python3Packages.mcp_1 (the 1.29 ABI sibling that keeps fastmcp). Tests drive a
# live gdb; doCheck off.
#
# spawn-time PATH: the server does `shutil.which("gdb")` per session. omp
# spawns MCP servers with the harness' own (login) PATH, and the fleet's
# sandbox module puts the SYSTEM gdb on environment.systemPackages, so the
# binary is found - and it stays the NixOS gdb on purpose: the debug MCP is
# meant to attach to HOST processes (ptrace), not a private copy. If a future
# harness spawns without a PATH, wrap this package's bin with pkgs.gdb the way
# stm32-gdb-mcp.nix wraps its toolchain.
python3.pkgs.buildPythonApplication rec {
  pname = "gdb-mcp";
  version = "1.0.1";
  pyproject = true;

  src = fetchPypi {
    pname = "gdb_mcp";
    inherit version;
    hash = "sha256-mtDKFq9ZtBSB+eE7PNVxdbwI2ClXfmH00EJvj3OZExI=";
  };

  build-system = with python3.pkgs; [
    setuptools
    wheel
  ];

  dependencies = with python3.pkgs; [
    mcp_1
    toml
  ];

  doCheck = false;

  meta = {
    description = "MCP server that drives GDB (spawns gdb per session over stdio)";
    homepage = "https://github.com/datobena/gdb-mcp";
    license = lib.licenses.mit;
    mainProgram = "gdb-mcp";
  };
}
