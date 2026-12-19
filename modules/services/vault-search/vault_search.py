#!/usr/bin/env python3
"""vault-search: semantic (embedding) search over the fleet's Obsidian notes vault.

Two modes, one file, one env (modules/services/vault-search.nix):

  index   walk the syncthing vault share, chunk changed .md files, embed each chunk
          through this host's OmniRoute gateway (futurelab/qwen3-embedding-4b), store
          float32 vectors + text + line offsets in a local sqlite db. Incremental:
          a file is re-embedded only when mtime/size/hash changed; a deleted file's
          chunks go with it.

  serve   loopback streamable-HTTP MCP server (tool: vault_search) plus a plain REST
          POST /search twin for non-agent clients. Query -> embedded (with the Qwen3
          instruct prefix) -> cosine top-k over the stored vectors -> snippets.

Auth doctrine (mirrors the module's service-graph reasoning): direct loopback
connections are already "on this box" and pass token-free (the omp/hermes feeds on
hp); anything arriving through Traefik carries X-Forwarded-For and must present
X-Vault-Token equal to the shared sops gate token - the last XFF hop is the value
uvicorn's peer would be anyway, so a remote client cannot forge the loopback case
(Traefik always appends the real peer).

Embeddings ALWAYS ride the gateway (PORTS.omniroute): one credential
(MODULES.services.omniroute.keys.vaultSearch, scoped to the embedding model),
metering and the call log stay at the hub, zero new upstream secrets. The vectors
are stored locally; only chunk text and the query leave toward the owner's own
FutureLab GPUs, which is the exact privacy boundary mnemopi's omnirouteMemory
already draws for session memory.

Runs on the vault-search python env (mcp_1 ABI pin + numpy + uvicorn - the
mcp-perplexity precedent: stable 26.11's top-level mcp 2.3.0 removed
mcp.server.fastmcp).
"""

import array
import json
import os
import re
import sqlite3
import sys
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path
import zotero_corpus

DB_PATH = os.environ.get("VS_DB", "/var/lib/vault-search/index.db")
ROOT = os.environ.get("VS_ROOT", "/var/lib/notes")
ZOTERO_ROOT = Path(os.environ["VS_ZOTERO_ROOT"]) if os.environ.get("VS_ZOTERO_ROOT") else None
ZOTERO_ATTACHMENT_ROOT = Path(os.environ.get("VS_ZOTERO_ATTACHMENT_ROOT", str(ZOTERO_ROOT)))
UPSTREAM = os.environ.get("VS_UPSTREAM", "http://127.0.0.1:8102/v1").rstrip("/")
KEY_FILE = os.environ.get("VS_KEY_FILE", "")
MODEL = os.environ.get("VS_MODEL", "futurelab/qwen3-embedding-4b")
# Qwen3-Embedding query dialect: bare task text in, composed prefix out.
_TASK = os.environ.get("VS_QUERY_TASK", "")
QUERY_PREFIX = ("Instruct: " + _TASK + "\nQuery: ") if _TASK else ""
PORT = int(os.environ.get("VS_PORT", "8155"))
EMBED_BATCH = int(os.environ.get("VS_EMBED_BATCH", "16"))
CHUNK_MAX = int(os.environ.get("VS_CHUNK_MAX_CHARS", "1600"))
TOP_K_MAX = 24
SKIP_DIRS = set((os.environ.get("VS_SKIP_DIRS", ".obsidian:attachments:bak")).split(":"))
SKIP_NAME_PARTS = (".sync-conflict-",)
FRONT_RE = re.compile(r"\A---\n.*?\n---\n", re.S)
HEAD_RE = re.compile(r"^(#{1,6})\s+(.*)$")


# ---------------------------------------------------------------- sqlite ----
def open_db(readonly=False):
    d = os.path.dirname(DB_PATH)
    if d:
        os.makedirs(d, exist_ok=True)
    if readonly:
        conn = sqlite3.connect("file:%s?mode=ro" % DB_PATH, uri=True)
    else:
        conn = sqlite3.connect(DB_PATH)
        conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA busy_timeout=10000")
    return conn


def ensure_schema(conn):
    conn.executescript(
        """
        CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);
        CREATE TABLE IF NOT EXISTS files (
            path TEXT PRIMARY KEY, mtime REAL, size INTEGER, hash TEXT);
        CREATE TABLE IF NOT EXISTS chunks (
            id INTEGER PRIMARY KEY, path TEXT, line INTEGER,
            text TEXT, vec BLOB, token_estimate INTEGER);
        CREATE INDEX IF NOT EXISTS chunks_path ON chunks(path);
        """
    )


def index_zotero(conn, seen):
    if ZOTERO_ROOT is None:
        return
    try:
        sources = list(zotero_corpus.sources(ZOTERO_ROOT))
    except FileNotFoundError:
        # A first sync or atomic replacement may not have landed yet.
        seen.update(p for p, in conn.execute("SELECT path FROM files WHERE path LIKE 'zotero:%'"))
        return
    import hashlib
    for key, context, path in sources:
        seen.add(key)
        st = path.stat() if path else None
        stamp = (st.st_mtime if st else 0, st.st_size if st else 0, hashlib.sha256(context.encode()).hexdigest())
        if conn.execute("SELECT mtime, size, hash FROM files WHERE path=?", (key,)).fetchone() == stamp:
            continue
        passages = [(page, text) for page, page_text in (zotero_corpus.pages(path) if path else [(0, context)])
                    for _, _, text in chunk_markdown(page_text)]
        conn.execute("DELETE FROM chunks WHERE path=?", (key,))
        for i in range(0, len(passages), EMBED_BATCH):
            batch = passages[i:i + EMBED_BATCH]
            vectors = embed([context + "\n" + text if path else text for _, text in batch])
            conn.executemany("INSERT INTO chunks(path,line,text,vec,token_estimate) VALUES (?,?,?,?,?)", (
                (key, page, text, array.array("f", vec).tobytes(), max(1, len(text) // 4))
                for (page, text), vec in zip(batch, vectors, strict=True)
            ))
        conn.execute("INSERT OR REPLACE INTO files VALUES (?,?,?,?)", (key, *stamp))
        conn.commit()

# ---------------------------------------------------------------- embed ----
_key_cache = None


def gateway_key():
    """Reads the minted key fresh on every call (a gateway re-mint lands without
    a restart). Accepts BOTH root-side copy shapes: the raw sk-... file (the
    indexer unit installs keys.<name>.filePath) and the dotenv twin
    KEY=sk-... (keys.<name>.envFilePath) - last non-empty assignment wins,
    the .env doctrine."""
    with open(KEY_FILE) as f:
        raw = f.read().strip()
    if "=" in raw.split("\n")[0] and raw.lstrip()[:4] != "sk-":
        vals = [
            line.split("=", 1)[1].strip().strip('"').strip("'")
            for line in raw.splitlines()
            if "=" in line and line.split("=", 1)[1].strip()
        ]
        return vals[-1] if vals else ""
    return raw


def embed(texts, retries=8):
    """One /embeddings round trip with backoff. 429/5xx are retried with exponential
    backoff (honoring Retry-After); anything else raises immediately - a 401/404 is a
    config bug and must be loud. The retry exists for cold per-key rate buckets at mint
    time (measured on hp 2026-12-12: two oneshots died HTTP 429 seconds after the key
    was minted; manual probes a minute later all 200'd)."""
    body = {"model": MODEL, "input": texts}
    delay = 2.0
    for attempt in range(retries):
        req = urllib.request.Request(
            UPSTREAM + "/embeddings",
            data=json.dumps(body).encode(),
            headers={
                "Authorization": "Bearer " + gateway_key(),
                "Content-Type": "application/json",
                "User-Agent": "vault-search/1.0",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                data = json.loads(r.read().decode())
            break
        except urllib.error.HTTPError as e:
            if e.code not in (429, 500, 502, 503, 504) or attempt == retries - 1:
                raise
            ra = e.headers.get("Retry-After") if e.headers else None
            try:
                wait = float(ra) if ra else delay
            except ValueError:
                wait = delay
            wait = min(max(wait, 1.0), 60.0)
            print(
                "gateway HTTP %d on /embeddings, backing off %.0fs (attempt %d/%d)"
                % (e.code, wait, attempt + 1, retries),
                file=sys.stderr,
                flush=True,
            )
            time.sleep(wait)
            delay = min(delay * 2, 60.0)
    rows = sorted(data["data"], key=lambda d: d.get("index", 0))
    return [row["embedding"] for row in rows]


# ---------------------------------------------------------------- chunker ----
def chunk_markdown(text):
    """Heading-aware packing: chunks never straddle a heading without naming it,
    paragraphs glue up to CHUNK_MAX chars. Returns [(line, crumbs, chunk_text)]."""
    text = FRONT_RE.sub("", text, count=1)
    blocks = []  # (line, crumbs, paragraph)
    crumbs = []
    para, para_line = [], 1
    for i, raw in enumerate(text.split("\n"), start=1):
        m = HEAD_RE.match(raw)
        if m:
            if para:
                blocks.append((para_line, tuple(crumbs), "\n".join(para).strip()))
                para = []
            level = len(m.group(1))
            crumbs = crumbs[: level - 1] + [m.group(2).strip()]
            para, para_line = [raw], i
            continue
        if raw.strip() == "":
            if para:
                blocks.append((para_line, tuple(crumbs), "\n".join(para).strip()))
                para = []
        else:
            if not para:
                para_line = i
            para.append(raw)
    if para:
        blocks.append((para_line, tuple(crumbs), "\n".join(para).strip()))

    out = []
    buf, buf_line, buf_crumbs = "", 0, ()
    for line, crumbs, para in blocks:
        if not para:
            continue
        if len(para) > CHUNK_MAX:  # oversized single paragraph: hard split
            if buf:
                out.append((buf_line, buf_crumbs, buf))
                buf = ""
            for start in range(0, len(para), CHUNK_MAX):
                out.append((line, crumbs, para[start : start + CHUNK_MAX]))
            continue
        if buf and len(buf) + 1 + len(para) > CHUNK_MAX:
            out.append((buf_line, buf_crumbs, buf))
            buf, buf_line, buf_crumbs = para, line, crumbs
        elif buf:
            buf += "\n" + para
        else:
            buf, buf_line, buf_crumbs = para, line, crumbs
    if buf:
        out.append((buf_line, buf_crumbs, buf))
    return out


def iter_vault_files():
    for dirpath, dirnames, filenames in os.walk(ROOT):
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
        for fn in filenames:
            if not fn.endswith(".md"):
                continue
            if any(p in fn for p in SKIP_NAME_PARTS):
                continue
            full = os.path.join(dirpath, fn)
            yield os.path.relpath(full, ROOT), full


# ---------------------------------------------------------------- index ----
def cmd_index():
    import hashlib

    conn = open_db()
    ensure_schema(conn)
    cur = conn.cursor()
    cur.execute("INSERT OR IGNORE INTO meta VALUES ('model', ?)", (MODEL,))
    stored_model = cur.execute("SELECT value FROM meta WHERE key='model'").fetchone()[0]
    if stored_model != MODEL:
        # Model swap: every stored vector is meaningless; wipe and rebuild whole.
        cur.execute("DELETE FROM chunks")
        cur.execute("DELETE FROM files")
        cur.execute("UPDATE meta SET value=? WHERE key='model'", (MODEL,))
        conn.commit()

    seen = set()
    changed = 0
    for rel, full in iter_vault_files():
        rel = rel.replace(os.sep, "/")
        seen.add(rel)
        try:
            st = os.stat(full)
        except OSError:
            continue
        row = cur.execute("SELECT mtime, size, hash FROM files WHERE path=?", (rel,)).fetchone()
        if row and abs(row[0] - st.st_mtime) < 1e-6 and row[1] == st.st_size:
            continue
        try:
            with open(full, encoding="utf-8", errors="replace") as f:
                text = f.read()
        except OSError:
            continue
        h = hashlib.sha256(text.encode("utf-8", "replace")).hexdigest()
        if row and row[2] == h:
            cur.execute("UPDATE files SET mtime=?, size=? WHERE path=?", (st.st_mtime, st.st_size, rel))
            conn.commit()
            continue
        # chunk_markdown strips frontmatter, so its line numbers are relative to
        # the stripped text; the stored line must be absolute in the FILE or the
        # Obsidian plugin's cursor jump lands N lines early on every note that
        # has frontmatter. base = the lines the strip removed.
        fm = FRONT_RE.match(text)
        base = fm.group(0).count("\n") if fm else 0
        chunks = chunk_markdown(text)
        cur.execute("DELETE FROM chunks WHERE path=?", (rel,))
        for i in range(0, len(chunks), EMBED_BATCH):
            batch = chunks[i : i + EMBED_BATCH]
            # The embed context names the file + section so a bare snippet ("the fix:
            # set UMask=0002") still carries where it lives.
            inputs = [
                "%s\n%s\n%s" % (rel, " > ".join(crumbs), chunk) if crumbs else "%s\n%s" % (rel, chunk)
                for _, crumbs, chunk in batch
            ]
            vecs = embed(inputs)
            for (line, _crumbs, chunk), vec in zip(batch, vecs):
                blob = array.array("f", vec).tobytes()
                cur.execute(
                    "INSERT INTO chunks(path, line, text, vec, token_estimate) VALUES (?,?,?,?,?)",
                    (rel, line + base, chunk, blob, max(1, len(chunk) // 4)),
                )
        cur.execute(
            "INSERT INTO files(path, mtime, size, hash) VALUES (?,?,?,?) "
            "ON CONFLICT(path) DO UPDATE SET mtime=excluded.mtime, size=excluded.size, hash=excluded.hash",
            (rel, st.st_mtime, st.st_size, h),
        )
        conn.commit()
        changed += 1
        print("indexed %s (%d chunks)" % (rel, len(chunks)), flush=True)

    index_zotero(conn, seen)
    removed = [r[0] for r in cur.execute("SELECT path FROM files").fetchall() if r[0] not in seen]
    for rel in removed:
        cur.execute("DELETE FROM chunks WHERE path=?", (rel,))
        cur.execute("DELETE FROM files WHERE path=?", (rel,))
        print("dropped %s" % rel, flush=True)
    if removed:
        conn.commit()

    n_chunks = cur.execute("SELECT COUNT(*) FROM chunks").fetchone()[0]
    n_files = cur.execute("SELECT COUNT(*) FROM files").fetchone()[0]
    cur.execute("INSERT OR REPLACE INTO meta VALUES ('dim', ?)", (str(_db_dim(cur) or ""),))
    conn.commit()
    print("vault-search index: %d files, %d chunks, %d updated this run" % (n_files, n_chunks, changed), flush=True)


def _db_dim(cur):
    row = cur.execute("SELECT vec FROM chunks LIMIT 1").fetchone()
    return len(row[0]) // 4 if row else None


# ---------------------------------------------------------------- query ----
class Matrix:
    """Full in-memory vector table (the vault is small; brute-force cosine beats
    babysitting an ANN extension at this size). Reloaded when the db's fingerprint
    moves (the indexer's writes)."""

    def __init__(self, corpus):
        self.lock = threading.Lock()
        self.where = "substr(path,1,7) = 'zotero:'" if corpus == "zotero" else "substr(path,1,7) != 'zotero:'"
        self.fingerprint = None
        self.paths = []
        self.lines = []
        self.texts = []
        self.mat = None

    def load(self):
        try:
            import numpy as np

            if not os.path.exists(DB_PATH):
                self.mat = None
                return False
            # Plain open, not mode=ro: reading a WAL db read-only needs the -shm
            # sidecar the daemon could not create that way.
            conn = open_db()
            try:
                conn.execute("BEGIN")
                # WAL makes the db file's mtime useless as a change signal (commits
                # land in -wal between checkpoints); this PK index scan is the cheap
                # truth. The sqlite3.Error catch below covers the WAL mid-recovery
                # window a read-only opener can hit - the next query retries.
                fp = conn.execute(f"SELECT COUNT(*), COALESCE(MAX(id), -1), COALESCE(SUM(id), 0) FROM chunks WHERE {self.where}").fetchone()
                if self.mat is not None and fp == self.fingerprint:
                    return True
                rows = conn.execute(f"SELECT path, line, text, vec FROM chunks WHERE {self.where} ORDER BY id").fetchall()
            finally:
                conn.close()
            if not rows:
                self.mat = None
                return False
            dim = len(rows[0][3]) // 4
            mat = np.empty((len(rows), dim), dtype=np.float32)
            self.paths, self.lines, self.texts = [], [], []
            for i, (p, ln, t, blob) in enumerate(rows):
                v = array.array("f")
                v.frombytes(blob)
                mat[i] = v
                self.paths.append(p)
                self.lines.append(ln)
                self.texts.append(t)
            norms = np.linalg.norm(mat, axis=1, keepdims=True)
            norms[norms == 0] = 1
            self.mat = mat / norms
            self.fingerprint = fp
            return True
        except (sqlite3.Error, OSError):
            self.mat = None
            return False


_matrix = Matrix("notes")
_zotero_matrix = Matrix("zotero")


def search(query, k=8, corpus="notes"):
    import numpy as np

    matrix = _zotero_matrix if corpus == "zotero" else _matrix
    with matrix.lock:
        if not matrix.load():
            return {"error": f"No {corpus} index yet", "results": []}
        vectors, paths, lines, texts = matrix.mat, matrix.paths, matrix.lines, matrix.texts
    prefix = "Instruct: Retrieve relevant papers and passages from a Zotero library\nQuery: " if corpus == "zotero" else QUERY_PREFIX
    qv = embed([prefix + query])[0]
    q = np.asarray(qv, dtype=np.float32)
    n = np.linalg.norm(q)
    if n == 0:
        return {"error": "empty query embedding", "results": []}
    scores = vectors @ (q / n)
    k = max(1, min(int(k), TOP_K_MAX))
    top = np.argsort(-scores)[:k]
    return {
        "results": [
            {
                "path": paths[int(i)],
                "line": lines[int(i)],
                "score": round(float(scores[int(i)]), 4),
                "snippet": texts[int(i)][:700],
            }
            for i in top
        ]
    }


# ---------------------------------------------------------------- serve ----
def cmd_serve():
    import uvicorn
    from mcp.server.fastmcp import FastMCP
    from mcp.server.transport_security import TransportSecuritySettings
    from starlette.requests import Request
    from starlette.responses import JSONResponse

    instructions = (
        "The `vault-search` MCP server gives SEMANTIC (embedding) search over the "
        "owner's Obsidian notes vault (the syncthing 'notes' share). "
        "vault_search(query, top_k) returns vault-relative .md paths + line numbers + "
        "cosine scores + snippets. Use it for 'where did I write about X' / "
        "concept-finding questions; use plain grep for exact strings. Paths are "
        "vault-relative; the vault on THIS host may be at a different mount - the "
        "paths are always relative to its root."
    )
    # FastMCP's rebinding guard: with protection ON an empty allow-list 421s
    # everything, so loopback is always listed; the module appends the Traefik
    # service hostname when the tailnet face is up.
    allowed_hosts = ["127.0.0.1:*", "localhost:*", "[::1]:*"] + [
        h for h in os.environ.get("VS_ALLOWED_HOSTS", "").split(",") if h
    ]
    # Origin is only checked when PRESENT (agents/curl send none; an Obsidian
    # plugin fetch would send app://obsidian.md or null): defaults below,
    # extendable per host.
    allowed_origins = ["app://obsidian.md", "null"] + [
        o for o in os.environ.get("VS_ALLOWED_ORIGINS", "").split(",") if o
    ]
    mcp = FastMCP(
        "vault-search",
        instructions=instructions,
        stateless_http=True,
        transport_security=TransportSecuritySettings(
            enable_dns_rebinding_protection=True,
            allowed_hosts=allowed_hosts,
            allowed_origins=[],
        ),
    )

    @mcp.tool()
    def vault_search(query: str, top_k: int = 8) -> dict:
        """Semantic search of the owner's notes vault. Returns ranked
        {path, line, score, snippet} rows; open the file for the full context."""
        try:
            return search(query, top_k)
        except Exception as e:  # noqa: BLE001 - surface failures as tool text
            return {"error": "%s: %s" % (type(e).__name__, e), "results": []}

    if ZOTERO_ROOT is not None:
        @mcp.tool()
        def zotero_search(query: str, top_k: int = 8) -> dict:
            """Find relevant Zotero papers and PDF passages. Path starts zotero:libraryID/itemKey; line is the PDF page (0 for metadata). Use zotero_item to read the citation and find the attachments."""
            return search(query, top_k, "zotero")

        @mcp.tool()
        def zotero_item(key: str) -> dict:
            """Read one Zotero citation by libraryID/itemKey. Open its attachment paths with the document tools, then write requested literature notes in the Obsidian vault. Cite PDF pages and distinguish facts from inference."""
            record = zotero_corpus.catalog(ZOTERO_ROOT).get(key)
            if record is None:
                return {"error": "Unknown Zotero item"}
            for attachment in record["attachments"]:
                path = (ZOTERO_ROOT / attachment["path"]).resolve()
                attachment["path"] = (
                    str(ZOTERO_ATTACHMENT_ROOT / path.relative_to(ZOTERO_ROOT))
                    if path.is_relative_to(ZOTERO_ROOT / "storage") and path.is_file() else None
                )
            return record

    @mcp.custom_route("/search", methods=["POST"])
    async def search_rest(request: Request):
        try:
            body = await request.json()
            return JSONResponse(search(str(body.get("q", "")), int(body.get("k", 8))))
        except Exception as e:  # noqa: BLE001
            return JSONResponse({"error": "%s: %s" % (type(e).__name__, e)}, status_code=400)

    if ZOTERO_ROOT is not None:
        @mcp.custom_route("/zotero/search", methods=["POST"])
        async def zotero_rest(request: Request):
            from starlette.concurrency import run_in_threadpool

            try:
                body = await request.json()
                q = str(body.get("q", "")).strip()
                if not q or len(q) > 4000:
                    return JSONResponse({"error": "Query must contain 1–4000 characters"}, status_code=400)
                return JSONResponse(await run_in_threadpool(search, q, int(body.get("k", 8)), "zotero"))
            except Exception as e:
                return JSONResponse({"error": "%s: %s" % (type(e).__name__, e)}, status_code=400)

    @mcp.custom_route("/health", methods=["GET"])
    async def health(request: Request):
        with _matrix.lock:
            ok = _matrix.load()
            chunks = 0 if _matrix.mat is None else int(_matrix.mat.shape[0])
        return JSONResponse(
            {
                "indexed": ok,
                "chunks": chunks,
                "model": MODEL,
            }
        )

    inner = mcp.streamable_http_app()
    gate_token = b""
    tf = os.environ.get("VS_TOKEN_FILE", "")
    if tf:
        try:
            with open(tf) as f:
                gate_token = f.read().strip().encode()
        except OSError:
            pass
    # Fail CLOSED when a remote face is expected but no token is loaded: an
    # empty sops value or an unmounted secret must never silently leave the
    # Traefik route open (the module sets VS_REQUIRE_TOKEN=1 exactly when it
    # publishes the route).
    if os.environ.get("VS_REQUIRE_TOKEN") == "1" and not gate_token:
        raise SystemExit(
            "vault-search: VS_REQUIRE_TOKEN=1 but the token file %r is missing/empty - "
            "seed the sops key (sops set sops/secrets.yaml '[\"vault-search\"][\"token\"]') "
            "or disable exposeTailnet" % tf
        )

    # The owner-facing face: a browser clicking https://vault-search.hp/ cannot
    # set the X-Vault-Token header, so a fully closed gate made the site look
    # broken (bare 401, then the browser's own favicon fetch 401s too - owner
    # report 2026-12-19). These paths answer PUBLICLY but carry zero vault data:
    # a static landing card and a static icon. /health, /search and /mcp stay
    # gated exactly as before - nothing indexed, no counts, no results.
    LANDING = (
        b"<!DOCTYPE html><html><head><meta charset='utf-8'><title>vault-search</title>"
        b"<link rel='icon' type='image/svg+xml' href='/favicon.svg'>"
        b"<style>body{font-family:system-ui,sans-serif;background:#101418;color:#d7dee8;"
        b"display:flex;align-items:center;justify-content:center;min-height:100vh;margin:0}"
        b".card{max-width:34rem;padding:2rem;border:1px solid #2a3441;border-radius:12px;"
        b"background:#161c24}h1{font-size:1.2rem;margin:0 0 .6rem}code{background:#0d1117;"
        b"padding:.1rem .35rem;border-radius:4px}a{color:#7aa2f7}</style></head>"
        b"<body><div class='card'><h1>&#128269; vault-search</h1><p>Semantic search over "
        b"the owner's Obsidian vault (and Zotero, where mounted). This is the honest root: "
        b"the daemon is an <b>MCP/REST API for agents</b>, not a website.</p>"
        b"<p>Agents dial <code>POST /mcp</code> (loopback) or the gated tailnet face; "
        b"REST lives at <code>POST /search</code>, <code>POST /zotero/search</code>, "
        b"<code>GET /health</code> - all behind the token gate over Traefik.</p>"
        + (
            ("<p><a href='%s'>back to the fleet homepage</a></p>"
             % os.environ.get("VS_HOMEPAGE_URL", "").replace("'", "")).encode()
            if os.environ.get("VS_HOMEPAGE_URL", "")
            else b""
        )
        + b"</div></body></html>"
    )
    FAVICON = (
        b'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32">'
        b'<rect width="32" height="32" rx="7" fill="#1e2630"/>'
        b'<circle cx="14" cy="14" r="6.5" fill="none" stroke="#7aa2f7" stroke-width="2.5"/>'
        b'<line x1="19" y1="19" x2="26" y2="26" stroke="#7aa2f7" stroke-width="3" stroke-linecap="round"/>'
        b'<line x1="11" y1="14" x2="17" y2="14" stroke="#7aa2f7" stroke-width="1.6" stroke-linecap="round"/>'
        b'<line x1="14" y1="11" x2="14" y2="17" stroke="#7aa2f7" stroke-width="1.6" stroke-linecap="round"/>'
        b"</svg>"
    )

    class Gate:
        """Traefik-carried traffic (XFF present) must show the gate token; direct
        loopback clients pass free. See the module header for the trust argument.
        Two static zero-data paths (the landing card and its favicon) answer for
        browsers that cannot send the header."""

        PUBLIC_STATIC = {"/": LANDING, "/favicon.svg": FAVICON}

        def __init__(self, app):
            self.app = app

        async def __call__(self, scope, receive, send):
            if scope["type"] == "http" and gate_token:
                headers = dict(scope.get("headers") or [])
                if b"x-forwarded-for" in headers and headers.get(b"x-vault-token") != gate_token:
                    path = scope.get("path", "")
                    body = self.PUBLIC_STATIC.get(path) if scope.get("method") == "GET" else None
                    if body is not None:
                        ctype = b"text/html; charset=utf-8" if path == "/" else b"image/svg+xml"
                        await send({"type": "http.response.start", "status": 200, "headers": [
                            (b"content-type", ctype),
                            (b"content-length", str(len(body)).encode()),
                            (b"x-content-type-options", b"nosniff"),
                        ]})
                        await send({"type": "http.response.body", "body": body})
                        return
                    await send({"type": "http.response.start", "status": 401, "headers": [(b"content-length", b"0")]})
                    await send({"type": "http.response.body", "body": b""})
                    return
            await self.app(scope, receive, send)

    print(
        "vault-search serve: loopback :%d upstream=%s model=%s gate=%s hosts=%s"
        % (PORT, UPSTREAM, MODEL, "on" if gate_token else "off(loopback-only)", ",".join(allowed_hosts)),
        file=sys.stderr,
        flush=True,
    )
    uvicorn.run(Gate(inner), host="127.0.0.1", port=PORT, log_level="warning")


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else "serve"
    if mode == "index":
        cmd_index()
    elif mode == "serve":
        cmd_serve()
    else:
        raise SystemExit("usage: vault_search.py [index|serve]")
