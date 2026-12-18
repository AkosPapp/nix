# scratch-artifacts: the build-artifact redirector (see the C file's header
# comment for the full mechanism and its honest limits). One binary, two
# subcommands - `watch` (fanotify FAN_CREATE hook) and `sweep` (reconciliation
# pass) - consumed by modules/system/scratch-artifacts.nix as a service + timer.
#
# Plain C, no library deps beyond libc: the fanotify event loop and the
# gitignore gate do not justify a runtime - the gate delegates pattern parsing
# wholesale to `git check-ignore`, invoked in batches. Every helper tool
# (cp/rm/git) is baked in as an absolute store path, because the systemd
# units run with no PATH at all and nothing may be steered through the
# environment. git is therefore a RUNTIME reference of the derivation, not a
# build one.
{
  lib,
  stdenv,
  coreutils,
  git,
}:
stdenv.mkDerivation {
  pname = "scratch-artifacts";
  version = "1.0";

  # A single source file: no unpack - compile straight from the store path
  # (26.11's lib.fileset carries toSource, not toFileset; neither is needed
  # for one .c).
  src = ./scratch-artifacts.c;

  phases = ["buildPhase"];

  # The embedded quotes survive unquoted $NIX_CFLAGS_COMPILE expansion, so
  # each macro lands as a C string literal.
  NIX_CFLAGS_COMPILE = toString [
    "-DPROG_CP=\"${coreutils}/bin/cp\""
    "-DPROG_RM=\"${coreutils}/bin/rm\""
    "-DPROG_GIT=\"${git}/bin/git\""
    "-Wall"
    "-Wextra"
  ];

  buildPhase = ''
    runHook preBuild
    mkdir -p "$out/bin"
    $CC -O2 $NIX_CFLAGS_COMPILE "$src" -o "$out/bin/scratch-artifacts"
    runHook postBuild
  '';

  meta = {
    description = "Redirect build-artifact directories into a /scratch mirror (fanotify + sweeper)";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
  };
}
