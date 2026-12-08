---
name: md2pdf
description: "md2pdf: markdown -> PDF with real math, page breaks, and drawings - mermaid, TikZ (tikz-cd, circuitikz), and SchemaTex (logic gates, circuits, ladder, UML, fault trees) fenced diagrams."
---

# md2pdf (markdown -> PDF with figures)

`md2pdf report.md` renders markdown through pandoc -> HTML (bundled
MathJax) -> headless Chromium print, then post-passes the PDF (trailing
blank trim, bookmark titles). Available where `MODULES.dev.md2pdf` is on;
check with `command -v md2pdf` and fall back to `md2office report.md pdf`.
`md2pdf --help` prints the full capability menu (engines, the tikz package
set, exit codes) if this skill is unavailable.

What the pipeline understands:

- **Inline/display math** `$...$` / `$$...$$` through MathJax (offline,
  bundled 3.2.2 fonts). `\mathbb`, `\tfrac`, `\Longleftrightarrow`,
  `aligned` etc. are safe.
- **`---` on its own line is a PAGE break.**
- **Fenced diagrams** - each renders to vector SVG and is embedded as a
  figure (centered, never split across pages):

| Fence | Engine | Use for |
| --- | --- | --- |
| `mermaid` | mermaid-cli | flowcharts, sequence, state, gantt, ER, class |
| `tikz` | pdflatex + dvisvgm | maths drawings: geometry, vectors, plots of figures, commutative diagrams, circuit schematics |
| `schematex` | schematex (node) | standards diagrams: IEEE/IEC logic gates, SPICE-style circuits, ladder logic, SLD, P&ID, UML, BPMN, Petri nets, fault trees, ERD, genograms (~50 families) |

## tikz fences

A fixed preamble is prepended for you - `standalone` (tight crop),
`tikz`, `tikz-cd`, `circuitikz`, `amssymb`, plus libraries `calc,
patterns, decorations.markings, arrows.meta, positioning,
shapes.geometric`. Do NOT write `\documentclass` or `\usepackage` lines;
the body is bare TikZ (`\begin{tikzpicture}...\end{tikzpicture}`,
`tikzcd`, or a plain circuitikz picture). More `tikzlibrary` use may
work if the package is in scheme-small, but the five above are the
guaranteed set. Unicode-math-style input can fail pdflatex; the pass
retries once with lualatex, then degrades to showing the code block.

    ```tikz
    \begin{tikzcd}
      A \ar[r, "f"] \ar[d, "g"'] & B \ar[d, "h"] \\
      C \ar[r, "k"'] & D
    \end{tikzcd}
    ```

    ```tikz
    \begin{circuitikz}[american]
      \draw (0,0) to[R=$R_1$] (0,3) to[lamp] (3,3)
            to[C=$C_1$] (3,0) -- (1,0) node[ground]{} (3,0);
    \end{circuitikz}
    ```

## schematex fences

Pure text DSL; the diagram family is picked from the first keyword, so a
bad first line fails with "Cannot detect diagram type" listing every
family. Verified patterns (render them exactly like this):

    ```schematex
    logic "Full adder"
    input A, B, Cin
    output Sum, Cout
    s1 = XOR(A, B)
    Sum = XOR(s1, Cin)
    c1 = AND(A, B)
    c2 = AND(s1, Cin)
    Cout = OR(c1, c2)
    ```

    ```schematex
    circuit "Rectifier" netlist
    V1 ac1 ac2 12Vac
    D1 ac1 vout 1N4007
    C1 vout 0 470u
    Rload vout 0 1k
    ```

    ```schematex
    ladder "Motor Start/Stop"
    rung 1 "Seal-in circuit":
      XIC(START_PB, "IN 1.0")
      XIO(STOP_PB, "IN 1.1")
      OTE(MOTOR_CMD, "OUT 2.0")
    ```

    ```schematex
    sld "Backup feed"
    UTIL = utility [voltage: "480V"]
    BUS1 = bus [voltage: "480V"]
    CB1 = breaker [rating: "200A"]
    L1 = load [label: "Critical Load"]
    UTIL -> BUS1
    BUS1 -> CB1
    CB1 -> L1
    ```

    ```schematex
    faulttree "System failure"
    top T "System fails" = OR(G1, C)
    gate G1 "Both fail" = AND(A, B)
    basic A "A fails" p: 0.01
    basic B "B fails" p: 0.02
    basic C "Supply fails" p: 0.005
    ```

`flowchart` and `state` accept Mermaid-compatible syntax (`flowchart TD`
+ `-->`, `stateDiagram-v2` + `[*] --> Idle`). Declarations have no
`colon` form (`input A, B`, never `input: A, B` - the latter parses to an
empty diagram). A fence whose render comes back empty or malformed is
left as a code block with a stderr warning instead of an invisible
figure. Full per-family grammars: <https://schematex.js.org/docs> (each
family page shows the canonical pattern), and
`node -e "console.log(require('<schematex-store-path>/dist/ai/index.cjs').getSyntax('logic').syntax.content)"`
prints the grammar + a canonical example for any family.

## Failure behaviour and flags

- A fence that fails to render is left as a literal code block in the
  PDF and reported on stderr; `--strict` makes any figure failure fatal
  (exit 4), `--no-diagrams` skips the tikz/schematex pass,
  `--no-mermaid` the mermaid one.
- The width probe warns (exit 3 with `--strict`) when a display formula
  or figure is wider than the 657.6px print column - Chromium then
  silently SHRINKS EVERY PAGE. Split long formulas (`aligned`), or pass
  `--no-probe` to accept it.
- Other flags: `-o out.pdf`, `-t title`, `-c extra.css`, `--no-outline`
  (no bookmarks).

Always verify output before delivering: `pdfdo info out.pdf`, and for
layout-critical jobs `pdfdo images out.pdf --outdir /tmp/peek` + look at
the PNGs (figure fences that failed show as code text - check stderr,
not just the PDF).
