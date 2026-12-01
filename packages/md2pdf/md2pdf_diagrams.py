#!/usr/bin/env python3
"""md2pdf figure pre-pass (packages/md2pdf/default.nix).

Rewrites ```tikz / ```schematex fenced blocks in a markdown file into
raw-HTML <img> tags pointing at SVGs, so the existing pandoc -> Chromium
print pipeline embeds figures as vectors. ```mermaid stays on its own
dedicated pass (md2pdf_mermaid.py); this pass skips mermaid fences.

Why pre-pass + <img> (same reasons, established by the mermaid pass): a
pandoc Lua filter cannot run subprocesses, and inline <svg> embedding
risks id/style collisions between figures - each file:// <img> gets its
own document. --allow-file-access-from-files (MathJax already needs it)
covers loading them at print time. Explicit width/height attrs from the
SVG's viewBox keep Chromium from collapsing SVGs without intrinsic size.

tikz fences compile through a pinned texlive (preamble written HERE, not
trusted from the document): standalone + tikz + tikz-cd + circuitikz +
amssymb, so commutative diagrams (tikz-cd), circuit schematics
(circuitikz) and plain vector/geometry maths all work. Output goes
pdflatex (standalone's crop -> tight page) -> dvisvgm --pdf -> SVG with
vectorised (Type42) fonts. pdflatex failing on a construct it cannot
handle (e.g. unicode-math) falls back to lualatex once before the fence
degrades to its literal source block.

schematex fences render through the schematex npm engine via
md2pdf_schematex.js (pure string -> string SVG, no browser): 50+
industry diagram families - IEEE/IEC logic gates, SPICE-style circuit
netlists, ladder logic, SLD, P&ID, UML, BPMN, Petri nets, fault trees,
ERDs, genograms. Strict render; invalid DSL falls back to the source
block, loud on stderr.

Usage: md2pdf_diagrams.py SRC OUT.md TMPDIR TEXLIVE_BIN DVISVGM NODE JS
                         STXDIR STRICT
Exit: 0 ok (failures fall back to the literal code block, warnings on
stderr); 4 when STRICT=1 and a figure failed to render.
"""

import os
import re
import subprocess
import sys

# Same fence shape as the mermaid pass (3-space indent, ``` or ~~~),
# extended with the language + optional ```mermaid-style "Title".
FENCE = re.compile(r"^( {0,3})(`{3,}|~{3,})[ \t]*(tikz|schematex)([ \t]+.*)?$")

# Everything a tikz fence may assume, and nothing more (see the header).
# The exact class/package lines were the verified-compact-crop set on
# legion5 2026-12-01: \documentclass[tikz,...]{standalone} + circuitikz
# produced a 612x792pt page in the SVG (crop lost to the preview layer)
# where plain [border=...] + \usepackage{tikz} crops tight.
TIKZ_PREAMBLE = [
    r"\documentclass[border=4pt]{standalone}",
    r"\usepackage{tikz}",
    r"\usepackage{tikz-cd}",
    r"\usepackage{circuitikz}",
    r"\usepackage{amssymb}",
    r"\usetikzlibrary{calc, patterns, decorations.markings, arrows.meta, positioning, shapes.geometric}",
]

# dvisvgm writes SINGLE-quoted attributes, schematex double-quoted; match both.
VIEWBOX = re.compile(r"""viewBox=['"]([^'"]+)['"]""")


def svg_size(svg_head: str):
    """(width, height) from the viewBox, or None when it is not a finite,
    positive box. schematex parses some bad-but-detectable DSL into an
    EMPTY diagram whose SVG carries viewBox="0 0 20 -Infinity" (measured
    2026-12-01 with a colon-style `input:` header): render() does not
    throw, so the only honest signal is the degenerate geometry - treat
    it as a render failure and fall back to the code block."""
    m = VIEWBOX.search(svg_head)
    if not m:
        return None
    parts = m.group(1).replace(",", " ").split()
    if len(parts) != 4:
        return None
    try:
        nums = [float(p) for p in parts]
    except ValueError:  # "-Infinity", "NaN", ...
        return None
    w, h = nums[2], nums[3]
    if not all(n == n and abs(n) != float("inf") for n in nums):
        return None
    if w <= 0 or h <= 0 or w > 1e5 or h > 1e5:
        return None
    return w, h


def render_tikz(body, tmpdir, i, texlive, dvisvgm):
    """Return (svg_path, error)."""
    job = f"fig-{i}"
    tex_path = os.path.join(tmpdir, f"{job}.tex")
    with open(tex_path, "w", encoding="utf-8") as fh:
        fh.write("\n".join(TIKZ_PREAMBLE + [r"\begin{document}", *body, r"\end{document}"]) + "\n")
    engines = [
        os.path.join(texlive, "pdflatex"),
        os.path.join(texlive, "lualatex"),  # \text fontspec fallback
    ]
    ok = False
    err = ""
    for engine in engines:
        if not os.path.exists(engine):
            continue
        proc = subprocess.run(
            [engine, "-interaction=nonstopmode", "-halt-on-error",
             f"-jobname={job}", f"{job}.tex"],
            cwd=tmpdir, capture_output=True, text=True, timeout=120,
        )
        if proc.returncode == 0:
            ok = True
            break
        err = (proc.stdout + proc.stderr)  # pdflatex logs to stdout
    if not ok:
        first = next((l for l in err.splitlines() if l.startswith("! ")),
                     engines[0] + " exited nonzero")
        return None, f"latex: {first}"

    pdf, dvi = (os.path.join(tmpdir, f) for f in (f"{job}.pdf", f"{job}.dvi"))
    svg = os.path.join(tmpdir, f"{job}.svg")
    # `-o` (not `--output`): dvisvgm 3.6's own option parser rejects the
    # space-separated long form ("option --output: string argument
    # 'pattern' expected", measured 2026-12-01); the short form takes a
    # separate argument fine.
    if os.path.exists(pdf):
        cmd = [dvisvgm, "--pdf", "-o", svg, f"{job}.pdf"]
    elif os.path.exists(dvi):
        cmd = [dvisvgm, "-o", svg, f"{job}.dvi"]
    else:
        return None, "latex produced neither PDF nor DVI"
    proc = subprocess.run(cmd, cwd=tmpdir, capture_output=True, text=True, timeout=120)
    if proc.returncode != 0 or not os.path.exists(svg):
        return None, "dvisvgm: " + (proc.stderr.strip().splitlines() or ["conversion failed"])[-1]
    return svg, ""


def render_schematex(body, tmpdir, i, node, js, stxdir):
    """Return (svg_path, error)."""
    job = f"stx-{i}"
    dsl_path = os.path.join(tmpdir, f"{job}.stx")
    svg = os.path.join(tmpdir, f"{job}.svg")
    with open(dsl_path, "w", encoding="utf-8") as fh:
        fh.write("\n".join(body) + "\n")
    proc = subprocess.run([node, js, stxdir, dsl_path, svg],
                          capture_output=True, text=True, timeout=120)
    if proc.returncode != 0 or not os.path.exists(svg):
        return None, (proc.stderr.strip().splitlines() or ["schematex render failed"])[-1]
    return svg, ""


def main() -> int:
    src, out_md, tmpdir, texlive, dvisvgm, node, js, stxdir, strict = sys.argv[1:10]
    os.makedirs(tmpdir, exist_ok=True)

    with open(src, encoding="utf-8") as fh:
        lines = fh.read().splitlines()

    out = []
    i = 0
    n = {"tikz": 0, "schematex": 0}
    failed = 0
    while i < len(lines):
        m = FENCE.match(lines[i])
        if not m:
            out.append(lines[i])
            i += 1
            continue
        indent, fence, lang, title = m.group(1), m.group(2), m.group(3), (m.group(4) or "").strip()
        close = re.compile(r"^ {0,3}" + re.escape(fence[0]) + "{" + str(len(fence)) + ",}[ \t]*$")
        body = []
        i += 1
        while i < len(lines) and not close.match(lines[i]):
            body.append(lines[i])
            i += 1
        i += 1  # consume the closing fence (absent = EOF: still render what we have)

        n[lang] += 1
        label = f"{lang} figure {n[lang]}" + (f' "{title}"' if title else "")
        if lang == "tikz":
            svg, err = render_tikz(body, tmpdir, n[lang], texlive, dvisvgm)
        else:
            svg, err = render_schematex(body, tmpdir, n[lang], node, js, stxdir)

        if svg is None:
            failed += 1
            print(f"md2pdf: {label} failed to render: {err}", file=sys.stderr)
            # keep the source block verbatim so the PDF still carries the text
            out.append(f"{indent}{fence} {lang}" + (f" {title}" if title else ""))
            out.extend(body)
            out.append(f"{indent}{fence}")
            continue

        with open(svg, encoding="utf-8") as fh:
            head = fh.read(8192)
        size = svg_size(head)
        if size is None:
            failed += 1
            print(
                f"md2pdf: {label} rendered an unusable SVG (empty or "
                "non-finite viewBox); check the DSL/preamble",
                file=sys.stderr,
            )
            out.append(f"{indent}{fence} {lang}" + (f" {title}" if title else ""))
            out.extend(body)
            out.append(f"{indent}{fence}")
            continue
        w, h = size
        # Cap the print width at the A4 column (657.6px, same as the mermaid
        # pass); height:auto in the CSS keeps the aspect ratio. The cap is
        # ALSO baked into the SVG's root width/height attrs: the width probe
        # measures <img>.naturalWidth (the SVG's INTRINSIC size), so an
        # over-wide dvisvgm/schematex figure would trip the whole-page-shrink
        # warning even though the <img> attrs constrain layout (measured
        # 2026-12-01: a 770px-wide fault-tree warned while printing at 657).
        maxw = min(w, 657.0)
        if w > 657.0:
            with open(svg, encoding="utf-8") as fh:
                doc = fh.read()
            tag0 = doc.find("<svg")
            tag1 = doc.find(">", tag0)
            root = re.sub(r"""\bwidth=['"][^'"]+['"]""",
                          f'width="{maxw:g}px"', doc[tag0:tag1], count=1)
            root = re.sub(r"""\bheight=['"][^'"]+['"]""",
                          f'height="{h * maxw / w:g}px"', root, count=1)
            with open(svg, "w", encoding="utf-8") as fh:
                fh.write(doc[:tag0] + root + doc[tag1:])
        out.append("")
        out.append(f'<div class="md2pdf-{lang}">')
        out.append(
            f'<img src="file://{os.path.realpath(svg)}" width="{maxw:g}" '
            f'height="{h * maxw / w:g}" alt="{label}">'
        )
        out.append("</div>")
        out.append("")

    with open(out_md, "w", encoding="utf-8") as fh:
        fh.write("\n".join(out) + "\n")

    if failed and strict == "1":
        print(f"md2pdf: aborting (--strict), {failed} tikz/schematex figure(s) failed", file=sys.stderr)
        return 4
    return 0


if __name__ == "__main__":
    sys.exit(main())
