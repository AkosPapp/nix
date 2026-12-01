// md2pdf schematex renderer (packages/md2pdf/default.nix).
// Runs one ```schematex fence body through the schematex engine and
// writes the resulting SVG. schematex is pure string -> string (no DOM),
// so plain node renders it headless - no chromium pass like mermaid needs.
// Usage: node md2pdf_schematex.js <schematexPkgDir> <dslFile> <svgFile>
// Exit non-zero with the diagnostic's first line on stderr (the strict
// render() throws on invalid DSL; md2pdf_diagrams.py falls back to the
// literal code block, as it does for every failed figure).
const path = require("node:path");
const fs = require("node:fs");

const [stxDir, inPath, outPath] = process.argv.slice(2);
try {
  // require the CJS build by file: the package is ESM-by-default and
  // resolving its exports map from an arbitrary dir needs import().
  const { render } = require(path.join(stxDir, "dist", "index.cjs"));
  const svg = render(fs.readFileSync(inPath, "utf8"));
  fs.writeFileSync(outPath, svg);
} catch (e) {
  console.error(String((e && e.message) || e).split("\n")[0]);
  process.exit(1);
}
