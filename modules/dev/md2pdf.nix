{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.MODULES.dev.md2pdf;
in {
  options.MODULES.dev.md2pdf = {
    enable = lib.mkEnableOption ''
      md2pdf, a Markdown -> PDF converter that renders LaTeX math for real
      (pandoc -> HTML with bundled MathJax -> headless Chromium print-to-pdf;
      emoji and CJK included), renders ```mermaid fences through mermaid-cli
      and ```tikz / ```schematex fences as vector SVGs (tikz via a pinned
      texlive with tikz-cd + circuitikz - commutative diagrams and circuit
      schematics; schematex for IEEE/IEC logic gates, netlists, ladder
      logic, UML, fault trees and ~50 more standards families), and treats
      a '---' line as a PAGE break. Installs the `md2pdf` binary into
      environment.systemPackages. The agent-facing fence docs live in the
      `md2pdf` skill of MODULES.services.agentDocuments.
    '';

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ../../packages/md2pdf/default.nix {};
      description = ''
        The md2pdf derivation to install. Override to retarget the MathJax
        pin or the bundled stylesheet without forking the module.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [cfg.package];
  };
}
