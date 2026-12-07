{
  lib,
  python3,
  fetchPypi,
  openocd,
  stlink,
  gcc-arm-embedded,
  makeWrapper,
}:
# stm32-gdb-mcp (PyPI, github.com/Zeraissh/stm32-gdb-mcp): a stdio MCP server for
# STM32 targets - proper GDB/MI (pygdbmi) driving `arm-none-eabi-gdb` against a
# gdbserver backend, where the backend it can spawn itself is either OPENOCD or
# stlink's `st-util` (env_check.py probes exactly these PATH names:
# arm-none-eabi-gdb, openocd, st-util, JLinkGDBServerCL). It is the ST-Link MCP:
# flash/erase (via the gdb load path), halt/step/run, memory + peripheral
# registers by name (pyelftools + SVD), RTOS-aware variables, serial console.
# Not in nixpkgs (verified against the pinned input 2026-12-04).
#
# Deps `mcp>=1.7,<2` + pygdbmi/pyserial/PyYAML: 26.11 moved the top-level mcp to
# 2.3.0, so the `<2` pin rides python3Packages.mcp_1 (1.29, the v1 ABI sibling).
# doCheck off: the suite drives live hardware.
#
# spawn-time PATH: like gdb-mcp this is spawned by omp with a login PATH, but the
# ARM cross-gdb name (arm-none-eabi-gdb) is NOT a system package (it lives in
# gcc-arm-embedded, unfree, container/dev-side), so the binary itself is wrapped
# with the toolchain + probe servers on PATH - the server must find them even
# when the caller's PATH does not carry them. `pkgs.stlink` ships st-util;
# openocd covers every non-STLink probe the same board might wear.
python3.pkgs.buildPythonApplication rec {
  pname = "stm32-gdb-mcp";
  version = "0.15.1";
  pyproject = true;

  src = fetchPypi {
    pname = "stm32_gdb_mcp";
    inherit version;
    hash = "sha256-m4KhIiRdfsCuSxv2FRmJId8eyRkxj3K3xvx9r0fcWdE=";
  };

  build-system = with python3.pkgs; [
    hatchling
  ];

  dependencies = with python3.pkgs; [
    mcp_1
    pygdbmi
    pyserial
    pyyaml
  ];

  nativeBuildInputs = [makeWrapper];

  # The console script is `stm32-gdb-mcp`; wrap it (and the env_check sibling)
  # so the probe servers resolve regardless of the spawn PATH.
  postInstall = ''
    wrapProgram $out/bin/stm32-gdb-mcp \
      --prefix PATH : ${
      lib.makeBinPath [
        openocd
        stlink
        gcc-arm-embedded
      ]
    }
  '';

  doCheck = false;

  meta = {
    description = "MCP server for STM32 debugging (GDB/MI over openocd or st-util backends)";
    homepage = "https://github.com/Zeraissh/stm32-gdb-mcp";
    license = lib.licenses.mit;
    mainProgram = "stm32-gdb-mcp";
    # gcc-arm-embedded is ARM-made (unfree); this package inherits that via its
    # wrapper PATH, so its effective license is the same fleet-wide situation the
    # devcontainer images live with (allowUnfree is fleet-on).
    broken = false;
  };
}
