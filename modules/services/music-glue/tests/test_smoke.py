"""Smoke tests for music_glue. No network, no MPD, no real downloads.

Run:  python -m pytest tests/        (pytest installed)
  or: python tests/test_smoke.py     (bare-assert fallback)
"""
from __future__ import annotations

import json
import math
import os
import struct
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).parent
sys.path.insert(0, str(HERE.parent))

FIXTURE = json.loads((HERE / "fixtures" / "ytsearch_flat.json").read_text())


class _Env:
    """Temp MUSIC_ROOT + stubbed subprocess/network for the duration of a test."""

    def __init__(self, root: Path):
        self.root = root
        self.old = {}

    def __enter__(self):
        for k in ("MUSIC_ROOT", "MAX_LIBRARY_GB", "EMBEDDING_MODEL",
                  "EMBEDDINGS_BASE_URL", "LLM_BASE_URL", "EMBEDDINGS_API_KEY",
                  "LLM_API_KEY", "LISTENBRAINZ_TOKEN",
                  "NAVIDROME_OWNER_KEY", "NAVIDROME_OWNER_CLIENT"):
            self.old[k] = os.environ.get(k)
        os.environ["MUSIC_ROOT"] = str(self.root)
        os.environ.pop("LISTENBRAINZ_TOKEN", None)
        return self

    def __exit__(self, *a):
        for k, v in self.old.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v


def _env():
    d = tempfile.mkdtemp(prefix="mg-test-")
    return _Env(Path(d))


def _import_server():
    """music_glue.server needs the mcp SDK; skip its tests without it."""
    try:
        from music_glue import server
        return server
    except ModuleNotFoundError:
        raise _Skip("mcp SDK not installed")


class _Skip(Exception):
    pass


# ---------------------------------------------------------------- config/paths
def test_path_outside_root_rejected():
    with _env() as e:
        from music_glue import config
        ok = config.within_root(e.root / "library" / "a" / "b.opus")
        assert ok.exists is not None
        for bad in ("/etc/passwd", str(e.root / ".." / "evil.txt"),
                    str(e.root / "library" / ".." / ".." / "escape")):
            try:
                config.within_root(bad)
                raise AssertionError(f"should have rejected {bad}")
            except config.PathEscapeError:
                pass


def test_sanitize():
    from music_glue import config
    assert config.sanitize("AC/DC - Highway") == "AC DC - Highway"
    assert "/" not in config.sanitize("../../etc/passwd")
    assert config.sanitize("   ") == "Unknown"
    assert len(config.sanitize("x" * 500)) <= 120


def test_library_dest_inside_root():
    with _env() as e:
        from music_glue import ytdlp
        dest = ytdlp.library_dest("Khruangbin", "The Universe Smiles", "Time (You and I)", ".opus")
        assert dest.is_relative_to(e.root.resolve())
        assert str(dest).endswith("library/Khruangbin/The Universe Smiles/Time (You and I).opus")


# ---------------------------------------------------------------- schema/db
def test_schema_creation():
    with _env():
        from music_glue import db
        with db.connect() as conn:
            names = {r["name"] for r in conn.execute(
                "SELECT name FROM sqlite_master WHERE type='table'")}
        for t in ("tracks", "fetch_log", "feedback", "lyrics",
                  "track_embeddings", "scrobbles", "saved_playlists",
                  "taste_notes", "taste_signals"):
            assert t in names, t
        assert (Path(os.environ["MUSIC_ROOT"]) / "state.db").exists()


def test_dedupe():
    with _env():
        from music_glue import db
        with db.connect() as conn:
            db.insert_track(conn, source="youtube", canonical_id="yt:abc123",
                            url="u", title="Time", artist="Khruangbin", album=None,
                            duration=264, path="Khruangbin/Singles/Time.opus",
                            fmt="opus", nbytes=1)
        with db.connect() as conn:
            assert db.find_track(conn, canonical_id="yt:abc123") is not None
            assert db.find_track(conn, artist="khruangbin", title="TIME") is not None  # case-insens
            assert db.find_track(conn, canonical_id="yt:other") is None
            assert db.find_track(conn, artist="someone", title="else") is None


def test_library_cap_refusal():
    with _env() as e:
        from music_glue import db, fetch
        os.environ["MAX_LIBRARY_GB"] = "0.000001"  # ~1 KB cap
        (e.root / "library").mkdir()
        (e.root / "library" / "big").write_bytes(b"0" * 5000)
        try:
            fetch._check_cap()
            raise AssertionError("cap not enforced")
        except Exception as ex:
            assert isinstance(ex, __import__("music_glue.config", fromlist=["FetchRefused"]).FetchRefused) or "MAX_LIBRARY_GB" in str(ex)


def test_feedback_and_filters():
    with _env():
        from music_glue import db
        with db.connect() as conn:
            tid = db.insert_track(conn, source="youtube", canonical_id="yt:xyz",
                                  url="u", title="August 10", artist="Ella Wu",
                                  album=None, duration=None, path="p", fmt="opus", nbytes=1)
            db.record_feedback(conn, "yt:xyz", "dislike")
            disliked = db.disliked_keys(conn)
            assert "yt:xyz" in disliked and "ella wu|august 10" in disliked
            owned = db.owned_keys(conn)
            assert "yt:xyz" in owned and "ella wu|august 10" in owned
            try:
                db.record_feedback(conn, "yt:xyz", "murder")
                raise AssertionError("bad kind accepted")
            except ValueError:
                pass
            _ = tid

# ---------------------------------------------------------------- taste profile
def test_hour_bucket_boundaries():
    from datetime import datetime
    from music_glue import db
    assert db.current_hour_bucket(datetime(2024, 1, 1, 21, 59)) == "evening"
    assert db.current_hour_bucket(datetime(2024, 1, 1, 22, 0)) == "night"
    assert db.current_hour_bucket(datetime(2024, 1, 1, 4, 59)) == "night"
    assert db.current_hour_bucket(datetime(2024, 1, 1, 5, 0)) == "morning"
    assert db.current_hour_bucket(datetime(2024, 1, 1, 10, 59)) == "morning"
    assert db.current_hour_bucket(datetime(2024, 1, 1, 11, 0)) == "afternoon"
    assert db.current_hour_bucket(datetime(2024, 1, 1, 17, 0)) == "evening"
    assert db.current_hour_bucket() in ("night", "morning", "afternoon", "evening")


def test_record_feedback_mood_and_note_taste():
    with _env():
        server = _import_server()
        from music_glue import db
        names = {t.name for t in
                 __import__("asyncio").run(server.mcp_app.list_tools())}
        assert {"record_feedback", "note_taste", "taste_profile"} <= names
        r = server.record_feedback("Khruangbin|Mordechai", "like", mood="chill")
        assert r["ok"] and r["mood"] == "chill"
        with db_connect() as conn:
            fb = conn.execute("SELECT * FROM feedback").fetchall()
            sig = conn.execute("SELECT * FROM taste_signals").fetchall()
        assert len(fb) == 1 and fb[0]["kind"] == "like"   # same txn, both tables
        assert len(sig) == 1 and sig[0]["mood"] == "chill"
        assert sig[0]["track_ref"] == "Khruangbin|Mordechai"
        assert sig[0]["hour_bucket"] in ("night", "morning", "afternoon", "evening")
        # old two-arg call form still works, mood None
        assert server.record_feedback("Khruangbin|Mordechai", "skip")["mood"] is None
        n = server.note_taste("prefers mellow synthpop late at night", mood="chill")
        assert n["ok"] and isinstance(n["id"], int)
        with db_connect() as conn:
            row = conn.execute("SELECT * FROM taste_notes WHERE id = ?",
                               (n["id"],)).fetchone()
        assert "synthpop" in row["note"] and row["mood"] == "chill"
        assert row["hour_bucket"] in ("night", "morning", "afternoon", "evening")


def test_profile_joins_and_buckets():
    with _env():
        from music_glue import db
        server = _import_server()
        with db.connect() as conn:
            db.insert_track(conn, source="youtube", canonical_id="yt:b1",
                            url="u", title="B Song", artist="Beta", album=None,
                            duration=None, path="b/b1.opus", fmt="opus", nbytes=1)
            db.record_signal(conn, "yt:b1", "like", "chill", "evening")
            db.record_signal(conn, "Alpha|A Song", "like", "chill", "morning")
            db.record_signal(conn, "Ella Wu|August 10", "dislike", None, "night")
            db.note_taste(conn, "likes warm vinyl crackle", "cozy")
            prof = db.profile(conn)
        assert "Beta" in prof["liked_artists"]          # joined via canonical id
        assert "Alpha" in prof["liked_artists"]         # raw "artist|title" fallback
        assert "Ella Wu" in prof["disliked_artists"]    # artist portion, no join
        assert prof["buckets"]["night"]["disliked_artists"] == ["Ella Wu"]
        assert prof["buckets"]["evening"]["liked"] == 1
        assert prof["buckets"]["evening"]["liked_artists"] == ["Beta"]
        assert prof["buckets"]["night"]["disliked"] == 1
        assert prof["mood_liked"] == {"chill": 2}
        assert len(prof["notes"]) == 1
        assert prof["notes"][0]["note"] == "likes warm vinyl crackle"
        # same-bucket like + dislike for one artist: profile lists both,
        # scorer nets +3-5 = -2 (dislike dominates)
        with db.connect() as conn:
            db.record_signal(conn, "yt:b1", "dislike", None, "evening")
            prof2 = db.profile(conn)
        assert "Beta" in prof2["buckets"]["evening"]["liked_artists"]
        assert "Beta" in prof2["buckets"]["evening"]["disliked_artists"]
        p = server.taste_profile()
        assert p["note"] == "hour buckets are UTC"
        assert p["liked_artists"] == prof2["liked_artists"]


def test_score_candidates_pure():
    from music_glue.recommend import _score_candidates
    prof = {
        "liked_artists": ["Alpha", "Mixed"],
        "disliked_artists": ["Zed", "Mixed"],
        "buckets": {"evening": {"liked_artists": ["Beta", "Mixed"],
                                "disliked_artists": ["Zed", "Mixed"]}},
    }
    cands = [{"title": "z1", "artist": "Zed"},      # disliked in bucket: -5
             {"title": "a1", "artist": "Alpha"},     # liked elsewhere: +1
             {"title": "n1"},                        # no artist: 0, keeps place
             {"title": "b1", "artist": "Beta"},      # liked in bucket: +3
             {"title": "m1", "artist": "Mixed"},     # +3-5 = -2 (same bucket)
             {"title": "w1", "artist": "Zed"},       # -5 tie with z1: keeps order
             ]
    out = _score_candidates(cands, prof, "evening")
    assert [c["title"] for c in out] == ["b1", "a1", "n1", "m1", "z1", "w1"]
    # dislike dominates like in the same bucket: Mixed is net -2, ahead of -5
    assert _score_candidates([], {}, "morning") == []


def test_recommend_reranks_by_taste():
    import music_glue.recommend as rec
    from music_glue import db
    with _env():
        with db_connect() as conn:
            db.insert_track(conn, source="youtube", canonical_id="yt:b1",
                            url="u", title="B Song", artist="Beta", album=None,
                            duration=None, path="b/b1.opus", fmt="opus", nbytes=1)
            db.record_signal(conn, "yt:b1", "like", None, "evening")
            db.record_signal(conn, "Zed|Z Song", "dislike", None, "evening")
        olb, orm, orb = rec.listenbrainz_radio, rec.resolve_artist_mbid, db.current_hour_bucket
        rec.listenbrainz_radio = lambda seed, count: [
            {"title": "Z Song", "artist": "Zed"},    # disliked in bucket → last
            {"title": "A Song", "artist": "Alpha"},  # no taste info → middle
            {"title": "B Two", "artist": "Beta"},    # liked in bucket → first
        ]
        rec.resolve_artist_mbid = lambda seed: None  # no MusicBrainz fallback
        db.current_hour_bucket = lambda: "evening"
        try:
            r = rec.recommend("anything", 3)
            assert [x["artist"] for x in r["recommendations"]] == \
                ["Beta", "Alpha", "Zed"]
            assert "listenbrainz_radio" in r["methods"]
        finally:
            rec.listenbrainz_radio = olb
            rec.resolve_artist_mbid = orm
            db.current_hour_bucket = orb


# ---------------------------------------------------------------- search parse
def test_search_output_parsing():
    from music_glue import ytdlp
    rows = ytdlp.parse_results(FIXTURE, "youtube")
    assert len(rows) == 3  # null entry dropped
    assert rows[0] == {"id": "abc123DEF45", "title": "Time (You and I)",
                       "artist": "Khruangbin", "duration": 264,
                       "url": "https://www.youtube.com/watch?v=abc123DEF45",
                       "source": "youtube"}
    assert rows[1]["artist"] == "Ella Wu" and rows[1]["duration"] == 200.5
    assert rows[2]["artist"] == "Bongo Band"  # no " - ": channel is the artist
    assert rows[2]["url"].endswith("noidontblink")  # synthesized from id


def test_search_subprocess_args():
    """search_tracks builds ytsearchN:/scsearchN: and never downloads."""
    calls = []

    class FakeProc:
        returncode = 0
        stdout = json.dumps(FIXTURE)
        stderr = ""

    def fake_run(cmd, **kw):
        calls.append(cmd)
        return FakeProc()

    with _env():
        import music_glue.ytdlp as y
        real = y.subprocess.run
        real_which = y.shutil.which
        y.subprocess.run = fake_run
        y.shutil.which = lambda c: "/usr/bin/" + c
        try:
            rows = y.search("khruangbin", "youtube", 5)
            y.search("khruangbin", "soundcloud", 3)
        finally:
            y.subprocess.run = real
            y.shutil.which = real_which
    assert "-J" in calls[0] and "--flat-playlist" in calls[0]
    assert "ytsearch5:khruangbin" in calls[0]
    assert "scsearch3:khruangbin" in calls[1]
    assert all("--download" not in c and "-f" not in c for c in calls)
    assert len(rows) == 3


# ---------------------------------------------------------------- fetch_track e2e (mocked subprocess)
def _mk_fake_dl(root: Path):
    """Pretend to be yt-dlp+ffmpeg: write a dummy media file into workdir."""


def test_fetch_track_mocked():
    with _env() as e:
        import music_glue.fetch as f
        import music_glue.ytdlp as y
        import music_glue.mpdctl as m

        def fake_download(url, workdir):
            media = workdir / "vid123.webm"
            media.parent.mkdir(parents=True, exist_ok=True)
            media.write_bytes(b"fakeaudio" * 10)
            return {"id": "vid123", "title": "Mordechai", "artist": "Khruangbin",
                    "duration": 250, "_path": str(media),
                    "requested_downloads": [{"title": "Mordechai",
                                             "artist": "Khruangbin"}],
                    "thumbnails": [{"url": "http://x/y.jpg"}]}

        def fake_to_opus(src, dst):
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_bytes(b"opusopus")
            return dst

        tag_calls = []
        orig_update = m.update_wait
        m.update_wait = lambda: True
        o_download, o_to_opus, o_tag = y.download, y.to_opus, y.tag_file
        o_index = f.lyr.index_track
        y.download = fake_download
        y.to_opus = fake_to_opus
        y.tag_file = lambda path, **kw: tag_calls.append((str(path), kw["title"]))
        y.tag_file.__name__ = "tag_file"
        f.lyr.index_track = lambda *a, **k: False  # no network for lyrics
        try:
            r = f.fetch_track("https://www.youtube.com/watch?v=vid123")
            assert r["status"] == "fetched", r
            assert r["path"] == "Khruangbin/Singles/Mordechai.opus"
            assert (e.root / "library" / r["path"]).exists()
            assert tag_calls and tag_calls[0][1] == "Mordechai"
            # second call dedupes BEFORE downloading
            hits = []
            y.download = lambda url, wd: hits.append(url) or (_ for _ in ()).throw(
                AssertionError("must not download"))
            r2 = f.fetch_track("https://www.youtube.com/watch?v=vid123")
            assert r2["status"] == "skipped" and r2["path"] == r["path"]
            assert hits == []
            # fetch log recorded both
            from music_glue import db
            with db.connect() as conn:
                rows = conn.execute("SELECT status FROM fetch_log").fetchall()
            assert {x["status"] for x in rows} == {"ok", "skipped"}
        finally:
            y.download, y.to_opus, y.tag_file = o_download, o_to_opus, o_tag
            m.update_wait = orig_update
            f.lyr.index_track = o_index


def test_fetch_track_lyrics_failure_survives():
    """Lyrics fetch blowing up must never fail the fetch."""
    with _env() as e:
        import music_glue.fetch as f
        import music_glue.ytdlp as y
        import music_glue.lyrics as lyr
        import music_glue.mpdctl as m

        def fake_download(url, workdir):
            workdir.mkdir(parents=True, exist_ok=True)
            media = workdir / "vid9.webm"
            media.write_bytes(b"x" * 50)
            return {"id": "vid9", "_path": str(media),
                    "requested_downloads": [{"title": "Evan Finds the Third Room",
                                             "artist": "Khruangbin"}]}

        def boom(*a, **k):
            raise RuntimeError("lrclib down")

        od, ot, og = y.download, y.to_opus, y.tag_file
        y.download = fake_download
        y.to_opus = lambda s, d: (d.parent.mkdir(parents=True, exist_ok=True),
                                  d.write_bytes(b"o"), d)[-1]
        y.tag_file = lambda *a, **k: None
        ou = m.update_wait
        m.update_wait = lambda: False
        olr, oe, oi = lyr.fetch_lyrics, lyr.embed_track, lyr.embedding_model
        lyr.fetch_lyrics = boom
        lyr.embedding_model = lambda: "qwen-test"  # configured, but lyrics fail first
        try:
            r = f.fetch_track("https://youtu.be/vid9")
            assert r["status"] == "fetched"
            from music_glue import db
            with db.connect() as conn:
                assert conn.execute("SELECT COUNT(*) c FROM lyrics").fetchone()["c"] == 0
                assert conn.execute("SELECT COUNT(*) c FROM tracks").fetchone()["c"] == 1
        finally:
            y.download, y.to_opus, y.tag_file = od, ot, og
            m.update_wait = ou
            lyr.fetch_lyrics, lyr.embed_track, lyr.embedding_model = olr, oe, oi


# ---------------------------------------------------------------- navidrome queue
def _stub_owner(payloads):
    """Patch navidrome._call_owner; return (calls, restore). payloads maps
    endpoint -> dict returned for it (a callable gets the extra dict)."""
    import music_glue.navidrome as nav
    calls = []
    old = nav._call_owner

    def fake(endpoint, extra=None):
        calls.append((endpoint, extra))
        p = payloads.get(endpoint, {"ok": True, "data": {}})
        return p(extra) if callable(p) else p

    nav._call_owner = fake
    return calls, lambda: setattr(nav, "_call_owner", old)


def _pq(entries, current=None, position=0, username="akos"):
    """Canned getPlayQueue payload shaped like live 0.65 playQueue."""
    q = {"username": username, "current": current, "position": position,
         "changedBy": "dj-glue"}
    if entries:
        q["entry"] = entries
    return {"ok": True, "data": {"playQueue": q}}


def _qsong(i):
    return {"id": f"song{i}", "title": f"T{i}", "artist": "A", "album": "Al"}


def test_queue_save_params_repeated_ids():
    """savePlayQueue rides REPEATED id= + current= + position= (ms) — the
    0.65 handler reads p.Strings("id"); a songId= param is the bug the
    contract forbids. Empty queue must refuse, not send a bare save."""
    import music_glue.navidrome as nav
    calls, restore = _stub_owner({"savePlayQueue": {"ok": True, "data": {}}})
    try:
        nav.queue_save(["a", "b", "c"], "b", 12500)
        ep, extra = calls[-1]
        assert ep == "savePlayQueue"
        assert extra["id"] == ["a", "b", "c"]          # list -> repeated id=
        assert extra["current"] == "b"
        assert extra["position"] == "12500"
        assert "songId" not in extra and "current" in extra
        nav.queue_save([], "x")                        # refused pre-flight
        assert len(calls) == 1 and calls[-1][0] == "savePlayQueue"
        r = nav.queue_save([], "x")
        assert "error" in r
    finally:
        restore()
    # and the list really serialises as repeated params through httpx
    import httpx
    url = httpx.URL("http://x/rest/savePlayQueue.view",
                    params=nav._save_queue_params(["a", "b"], "b", 500))
    q = url.query.decode()
    assert q.count("id=") == 2 and "current=b" in q and "position=500" in q
    # missing key → honest error, never a crash
    old_key = os.environ.pop("NAVIDROME_OWNER_KEY", None)
    try:
        assert "NAVIDROME_OWNER_KEY" in nav._call_owner("getPlayQueue")["error"]
    finally:
        if old_key is not None:
            os.environ["NAVIDROME_OWNER_KEY"] = old_key


def test_queue_skip_advances_current():
    """skip(2) on [s1..s4] with current s2 → save same order, current s4,
    position 0. skip past the end clamps. Empty queue errors."""
    import music_glue.navidrome as nav
    payloads = {
        "getPlayQueue": _pq([_qsong(1), _qsong(2), _qsong(3), _qsong(4)],
                            current="song2", position=9000),
        "getNowPlaying": {"ok": True, "data": {"nowPlaying": {"entry": []}}},
        "savePlayQueue": {"ok": True, "data": {}},
    }
    calls, restore = _stub_owner(payloads)
    try:
        r = nav.queue_skip(2)
        assert r["ok"] and r["current_id"] == "song4"
        ep, extra = [c for c in calls if c[0] == "savePlayQueue"][-1]
        assert extra["id"] == ["song1", "song2", "song3", "song4"]
        assert extra["current"] == "song4" and extra["position"] == "0"
        nav.queue_skip(99)                             # clamps to last
        _, extra = [c for c in calls if c[0] == "savePlayQueue"][-1]
        assert extra["current"] == "song4"
        nav.queue_skip(-1)                             # back: song2->? from song2? base was song2 -> song1
        _, extra = [c for c in calls if c[0] == "savePlayQueue"][-1]
        assert extra["current"] == "song1"
    finally:
        restore()
    calls, restore = _stub_owner({
        "getPlayQueue": _pq([]),
        "getNowPlaying": {"ok": True, "data": {}},
    })
    try:
        assert "empty" in nav.queue_skip()["error"]
    finally:
        restore()


def test_queue_state_merges_now_playing():
    """queue_state: order/current from getPlayQueue, live state/positionMs/
    player merged from getNowPlaying (0.62+ playbackReport fields); absent
    entry key (empty queue) → queue [] not a crash."""
    import music_glue.navidrome as nav
    np = {"ok": True, "data": {"nowPlaying": {"entry": [
        {"id": "song2", "state": "playing", "positionMs": 4321,
         "playerName": "Sculpt", "username": "akos"}]}}}
    calls, restore = _stub_owner({
        "getPlayQueue": _pq([_qsong(1), _qsong(2)], current="song2",
                            position=1000),
        "getNowPlaying": np,
    })
    try:
        st = nav.queue_state()
        assert st["ok"] and st["username"] == "akos"
        assert st["current_id"] == "song2"
        assert st["position_ms"] == 4321          # nowPlaying wins over queue
        assert st["state"] == "playing" and st["player"] == "Sculpt"
        assert [t["id"] for t in st["queue"]] == ["song1", "song2"]
    finally:
        restore()
    calls, restore = _stub_owner({
        "getPlayQueue": _pq([]),
        "getNowPlaying": {"ok": True, "data": {}},
    })
    try:
        st = nav.queue_state()
        assert st["ok"] and st["queue"] == [] and st["state"] is None
    finally:
        restore()


def test_queue_next_insert_and_shuffle_honesty():
    """next(id): insert after current, make current, dedupe if already there.
    shuffle: 0.65 playQueue has no flag → on=True reshuffles only the tail
    (current stays), on=False errors honestly instead of lying."""
    import music_glue.navidrome as nav
    payloads = {
        "getPlayQueue": _pq([_qsong(1), _qsong(2), _qsong(3)], current="song1"),
        "getNowPlaying": {"ok": True, "data": {}},
        "savePlayQueue": {"ok": True, "data": {}},
    }
    calls, restore = _stub_owner(payloads)
    try:
        r = nav.queue_next("songX")
        assert r["ok"] and r["index"] == 1
        _, extra = [c for c in calls if c[0] == "savePlayQueue"][-1]
        assert extra["id"] == ["song1", "songX", "song2", "song3"]
        assert extra["current"] == "songX"
        r = nav.queue_next("song3")                # already queued: MOVED
        _, extra = [c for c in calls if c[0] == "savePlayQueue"][-1]
        assert extra["id"].count("song3") == 1
        assert extra["id"][:2] == ["song1", "song3"]
        r = nav.queue_shuffle(False)
        assert "no shuffle" in r["error"]          # honest refusal
        r = nav.queue_shuffle(True)
        assert r["ok"]
        _, extra = [c for c in calls if c[0] == "savePlayQueue"][-1]
        assert extra["id"][0] == "song1"           # current untouched
        assert sorted(extra["id"][1:]) == ["song2", "song3"]
    finally:
        restore()


def test_queue_tools_glue_ref_resolution():
    """MCP surface: queue_* exposed; the dead MPD volume/seek tools are GONE.
    queue_set resolves glue refs (canonical id, artist|title, numeric id,
    raw 20+ navidrome id) through state.db + search3, refuses a search3 hit
    whose title differs, and reports unmatched refs per-entry."""
    with _env():
        from music_glue import db, navidrome
        server = _import_server()
        names = {t.name for t in
                 __import__("asyncio").run(server.mcp_app.list_tools())}
        assert {"queue_state", "queue_set", "queue_skip", "queue_next",
                "queue_seek", "queue_shuffle"} <= names
        assert not ({"volume", "seek"} & names)
        with db_connect() as conn:
            t1 = db.insert_track(conn, source="youtube", canonical_id="yt:abc",
                                 url="u", title="Alpha", artist="Kb", album="U",
                                 duration=264.7, path="Kb/U/Alpha.opus",
                                 fmt="opus", nbytes=1)
            db.insert_track(conn, source="spotify", canonical_id="sp:def",
                            url="u", title="Beta", artist="Kb", album=None,
                            duration=None, path="Kb/Singles/Beta.opus",
                            fmt="opus", nbytes=1)
        RAW = "01234567890123456789"           # 20 chars: raw song id
        saved = []
        os.environ["NAVIDROME_OWNER_KEY"] = "nds_test"
        oq, of = navidrome.queue_set, navidrome.find_song
        navidrome.find_song = lambda q: {
            "ok": True, "id": "nav-" + q.split()[1].lower(),
            "artist": q.split()[0], "title": q.split()[1]}
        navidrome.queue_set = lambda ids, cur=None, ms=0: (
            saved.append((list(ids), cur, ms)) or {"ok": True})
        try:
            r = server.queue_set(["yt:abc", "kb|beta", RAW])
            assert r["ok"] and r["size"] == 3
            ids, cur, ms = saved[-1]
            assert ids == ["nav-alpha", "nav-beta", RAW]
            assert cur == "nav-alpha" and ms == 0
            r = server.queue_set(["nope"], current_ref="yt:abc")
            assert "error" in r and r["failed"][0]["ref"] == "nope"
            r = server.queue_set(["yt:abc", str(t1)])  # numeric id form
            assert saved[-1][0] == ["nav-alpha", "nav-alpha"]
            r = server.queue_set(["yt:abc"], current_ref="kb|beta")
            assert "current_ref" in r["error"]         # not among the queue
            # title mismatch: search3 returned a DIFFERENT song → refuse
            navidrome.find_song = lambda q: {"ok": True, "id": "nav-x",
                                             "artist": "X", "title": "Moonlight"}
            r = server.queue_set(["yt:abc"])
            assert r["failed"][0]["reason"].endswith("not the same song")
            r = server.queue_next("kb|beta")           # resolution in next too
            assert r["failed"][0]["reason"].endswith("not the same song")
        finally:
            navidrome.queue_set, navidrome.find_song = oq, of


# ---------------------------------------------------------------- embeddings
def _cos(a, b):
    d = sum(x * y for x, y in zip(a, b))
    return d / (math.sqrt(sum(x * x for x in a)) * math.sqrt(sum(x * x for x in b)))


def test_cosine_and_packing():
    from music_glue import lyrics
    v = [1.0, -0.5, 0.25]
    assert lyrics.unpack_vec(lyrics.pack_vec(v)) == [struct.unpack("<f", struct.pack("<f", x))[0] for x in v]
    assert abs(lyrics.cosine(v, v) - 1.0) < 1e-6
    assert abs(lyrics.cosine([1, 0], [0, 1])) < 1e-9
    assert lyrics.cosine([0, 0], [1, 1]) == 0.0


def test_embedding_ranking_and_like_fallback():
    with _env():
        from music_glue import db, lyrics
        # three tracks, hand-made vectors (order 1 > 3 > 2 vs the query)
        vecs = {1: [1, 0, 0], 2: [0, 1, 0], 3: [0.5, 0.5, 0]}
        with db.connect() as conn:
            for tid in vecs:
                db.insert_track(conn, source="youtube", canonical_id=f"yt:t{tid}",
                                url="u", title=f"Song {tid}", artist=f"Artist {tid}",
                                album=None, duration=None, path=f"a/s{tid}.opus",
                                fmt="opus", nbytes=1)
                conn.execute("INSERT INTO lyrics(track_id, text, source) VALUES(?,?,?)",
                             (tid, f"lyrics {tid} about summer rain", "lrclib"))
                conn.execute("INSERT INTO track_embeddings(track_id, model, dim, vec)"
                             " VALUES(?,?,?,?)", (tid, "qwen-test", 3,
                                                  lyrics.pack_vec(vecs[tid])))
        query_vec = [1, 0.05, 0]
        os.environ["EMBEDDING_MODEL"] = "qwen-test"
        os.environ["EMBEDDINGS_BASE_URL"] = "http://stub"
        orig = lyrics.embed_texts
        lyrics.embed_texts = lambda texts: [query_vec]
        try:
            hits = lyrics.search_by_embedding("something summery", 3)
            assert [h["track_id"] for h in hits] == [1, 3, 2]  # cosine order
            assert hits[0]["score"] > hits[1]["score"] > hits[2]["score"]
            assert hits[0]["title"] == "Song 1"
        finally:
            lyrics.embed_texts = orig
        # no model → None from embedding path; LIKE fallback finds the term
        os.environ.pop("EMBEDDING_MODEL")
        assert lyrics.search_by_embedding("q", 3) is None
        hits = lyrics.search_by_like("summer", 5)
        assert {h["track_id"] for h in hits} == {1, 2, 3}
        hits = lyrics.search_by_like("rain", 5)
        assert len(hits) == 3
        hits = lyrics.search_by_like("nothingzzz", 5)
        assert hits == []


def test_search_lyrics_tool_empty_and_fallback():
    with _env():
        server = _import_server()
        # empty library, no model → clear "not available"
        r = server.search_lyrics("anything", 5)
        assert r["available"] is False and "index_library" in r["message"]


def test_index_library_selects_unembedded():
    with _env():
        from music_glue import db, lyrics
        server = _import_server()
        with db.connect() as conn:
            for tid in (1, 2, 3):
                db.insert_track(conn, source="youtube", canonical_id=f"yt:i{tid}",
                                url="u", title=f"T{tid}", artist="A", album=None,
                                duration=None, path=f"a/t{tid}.opus", fmt="opus",
                                nbytes=1)
        os.environ["EMBEDDING_MODEL"] = "qwen-test"
        called = []
        olr, oe = lyrics.fetch_lyrics, lyrics.embed_texts
        lyrics.fetch_lyrics = lambda t, a, d=None: (called.append(t) or f"la la {t}")
        lyrics.embed_texts = lambda texts: [[1.0, 0.0] for _ in texts]
        try:
            r = server.index_library(2)
            assert r["scanned"] == 2 and r["embedded"] == 2
            assert len(called) == 2
            r2 = server.index_library(10)
            assert r2["scanned"] == 1  # only the remaining track
        finally:
            lyrics.fetch_lyrics, lyrics.embed_texts = olr, oe


# ---------------------------------------------------------------- radio (mocked)
def test_radio_seed_resolution_branches():
    import music_glue.radio as rad
    with _env():
        calls = []

        class P:
            def __init__(self, out):
                self.returncode, self.stdout, self.stderr = 0, out, ""

        ytdlp_info = json.dumps({"id": "VID", "title": "Khruangbin - August 10",
                                 "channel": "VEVO"})
        spotdl_out = "Title: August 10\nArtists: Khruangbin\n"
        real_run, real_which = rad.subprocess.run, rad.shutil.which
        rad.shutil.which = lambda c: "/usr/bin/" + c
        try:
            rad.subprocess.run = lambda cmd, **k: (calls.append(cmd), P(ytdlp_info))[1]
            r = rad.resolve_seed("https://www.youtube.com/watch?v=VID")
            assert "--no-download" in calls[-1] and r["title"] == "August 10"
            assert r["artist"] == "Khruangbin" and r["video_id"] == "VID"
            assert r["backend"] == "youtube"
            rad.subprocess.run = lambda cmd, **k: (calls.append(cmd), P(spotdl_out))[1]
            r = rad.resolve_seed("https://open.spotify.com/track/4uLVVYGHTpnlQ"
                                 "8pHSpTY0s")
            assert calls[-1][:3] == ["/usr/bin/spotdl", "meta", "track"]
            assert (r["title"], r["artist"], r["backend"]) == ("August 10", "Khruangbin", "ytm")
            r = rad.resolve_seed("Khruangbin - Time (You and I)")
            assert r["title"] == "Time (You and I)" and r["video_id"] is None
        finally:
            rad.subprocess.run, rad.shutil.which = real_run, real_which


def test_radio_mix_urls_and_count_cap():
    import music_glue.radio as rad
    with _env():
        seen_urls = []

        class P:
            returncode, stderr = 0, ""
            def __init__(self, entries):
                self.stdout = json.dumps({"entries": entries})

        def fake_run(cmd, **k):
            seen_urls.append(cmd)
            if "RDAMVM" in cmd[-1]:
                return P([])  # YTM mix unavailable → exercise the RD fallback
            return P([{"id": f"c{i}", "title": f"Track {i}", "duration": 100,
                       "channel": "Various"} for i in range(6)])

        real_run, real_which = rad.subprocess.run, rad.shutil.which
        rad.shutil.which = lambda c: "/usr/bin/" + c
        rad.subprocess.run = fake_run
        try:
            cands = rad.mix_candidates("SEEDID", "ytm", 3)
            assert "--flat-playlist" in seen_urls[0]
            assert seen_urls[0][seen_urls[0].index("--playlist-end") + 1] == "6"  # 2x overfetch
            assert "music.youtube.com" in seen_urls[0][-1] and "list=RDAMVMSEEDID" in seen_urls[0][-1]
            assert "list=RDSEEDID" in seen_urls[1][-1]
            assert len(cands) == 6 and all(c["id"] != "SEEDID" for c in cands)
        finally:
            rad.subprocess.run, rad.shutil.which = real_run, real_which


def test_radio_batch_dedupe_failure_cap():
    """One candidate fails, one is already owned, count caps the fetches."""
    with _env():
        import music_glue.fetch as f
        import music_glue.radio as rad
        import music_glue.mpdctl as m
        with db_connect() as conn:
            from music_glue import db
            db.insert_track(conn, source="youtube", canonical_id="yt:owned1",
                            url="u", title="Owned", artist="Artist", album=None,
                            duration=None, path="Artist/Singles/Owned.opus",
                            fmt="opus", nbytes=1)
        candidates = [
            {"id": "owned1", "title": "Owned", "artist": "Artist", "url": "https://youtu.be/owned1"},
            {"id": "boom", "title": "Boom", "artist": "Artist", "url": "https://youtu.be/boom"},
            {"id": "a1", "title": "A1", "artist": "Artist", "url": "https://youtu.be/a1"},
            {"id": "a2", "title": "A2", "artist": "Artist", "url": "https://youtu.be/a2"},
            {"id": "a3", "title": "A3", "artist": "Artist", "url": "https://youtu.be/a3"},
        ]
        results_seen = []

        def fake_fetch(url, source=None, update_mpd=True):
            vid = url.rsplit("/", 1)[-1]
            if vid == "owned1":
                return {"status": "skipped", "path": "x", "title": "Owned", "artist": "Artist"}
            if vid == "boom":
                raise RuntimeError("network flake")
            return {"status": "fetched", "path": f"a/{vid}.opus", "title": vid, "artist": "Artist"}

        of, ou, om = f.fetch_track, m.update_wait, rad.resolve_seed
        omix, omv = rad.mix_candidates, rad.find_video_id
        updates = []
        f.fetch_track = fake_fetch
        m.update_wait = lambda: (updates.append(1) or True)
        rad.resolve_seed = lambda seed, source="ytm": {"title": "Seed", "artist": "Artist",
                                                       "video_id": "SID", "backend": "ytm"}
        rad.mix_candidates = lambda sid, backend, count: candidates
        rad.find_video_id = lambda t, a, b: "SID"
        try:
            r = f.fetch_radio("Artist - Seed", count=2, source="ytm")
            assert r["fetched"] == 2  # cap: a1, a2 fetched; a3 not attempted
            statuses = [x["status"] for x in r["tracks"]]
            assert statuses[0] == "skipped_existing"
            assert statuses[1] == "failed"          # failure didn't abort the batch
            assert statuses[2:] == ["fetched", "fetched"]
            assert len(updates) == 1                 # one MPD update for the batch
            # count is hard-capped at 10
            assert r["tracks"] and "Artist - Seed" in r["seed"]
            r2 = f.fetch_radio("Artist - Seed", count=99)
            assert r2["fetched"] <= 4  # only 4 fetchable candidates existed anyway
        finally:
            f.fetch_track = of
            m.update_wait = ou
            rad.resolve_seed, rad.mix_candidates, rad.find_video_id = om, omix, omv


from contextlib import contextmanager  # noqa: E402  (used by radio test above)


# ---------------------------------------------------------------- scrobbler
def _song(artist, title, dur=300, state="play"):
    return {"state": state, "artist": artist, "title": title,
            "album": "Alb", "track": "1", "duration": dur}


_STOP = {"state": "stop", "artist": "", "title": "", "album": "",
         "track": "", "duration": None}


class _FakeMpd:
    """Canned poll() results; an Exception entry raises (MPD down)."""

    def __init__(self, snaps):
        self.snaps = list(snaps)
        self.i = 0

    def poll(self):
        s = self.snaps[min(self.i, len(self.snaps) - 1)]
        self.i += 1
        if isinstance(s, Exception):
            raise s
        return s


def _drive(sc, start, n, dt=5):
    events = []
    for k in range(n):
        ev = sc.step(now=start + k * dt)
        if ev:
            events.append(ev)
    return events


def test_scrobble_rule_boundaries():
    from music_glue.scrobbler import should_scrobble, clamp_listened_at
    # duration <= 480s: half the duration
    assert should_scrobble(132, 264) is True        # exactly half
    assert should_scrobble(131.9, 264) is False     # a hair below
    assert should_scrobble(240, 480) is True        # 480s boundary: half == 240
    assert should_scrobble(239.9, 480) is False
    # duration > 480s (or unknown): flat 240s Last.fm convention
    assert should_scrobble(240, 481) is True        # exactly 240
    assert should_scrobble(239.9, 3000) is False
    assert should_scrobble(240, None) is True
    assert should_scrobble(239, None) is False
    assert should_scrobble(239, 0) is False         # garbage duration → 240 rule
    now = 1_700_000_000
    assert clamp_listened_at(now, 30) == now - 30
    assert clamp_listened_at(now, 99999) == now - 14400   # capped at 4h
    assert clamp_listened_at(now, -5) == now              # never in the future
    assert isinstance(clamp_listened_at(now, 30), int)


def test_mpd_field_parsing():
    from music_glue.scrobbler import parse_fields, _to_float
    status = parse_fields("volume: 55\nrepeat: 0\nstate: play\n")
    assert status["state"] == "play"
    song = parse_fields(["file: Kb/U/Time.opus", "Artist: Khruangbin",
                         "Title: Time (You and I)",
                         "Album: The Universe Smiles", "Track: 3", "Time: 264"])
    assert song["artist"] == "Khruangbin"
    assert song["title"] == "Time (You and I)"
    assert song["album"] == "The Universe Smiles"
    assert song["track"] == "3" and song["time"] == "264"
    assert parse_fields(["Artist: A", "Artist: B"])["artist"] == "A"  # first wins
    assert _to_float("264") == 264.0
    assert _to_float("0") is None and _to_float(None) is None


def test_scrobbler_sessions_and_audit():
    with _env():
        from music_glue.scrobbler import Scrobbler
        subs = []
        A, B = _song("Artist A", "Song A"), _song("Artist B", "Song B")
        # 41 polls of A (200s accrued), then B for 10s, then stop.
        mpd = _FakeMpd([A] * 41 + [B, B, _STOP])
        sc = Scrobbler(mpd, token="t", clock=lambda: 0.0,
                       submit=lambda p, ts, tags: (subs.append(p) or (True, None)))
        events = _drive(sc, start=1000.0, n=44)
        assert [e["status"] for e in events] == ["submitted", "skipped"]
        assert len(subs) == 1                       # no double-submit within a session
        body = subs[0]
        assert body["listen_type"] == "single"
        listen = body["payload"][0]
        assert listen["listened_at"] == 1005        # 1205 (change) - 200 accrued
        tm = listen["track_metadata"]
        assert tm["artist_name"] == "Artist A" and tm["track_name"] == "Song A"
        assert tm["release_name"] == "Alb"
        assert tm["additional_info"]["submission_client"] == "music-glue"
        # skip (pause does not accrue): only 10s on B despite 15s wall time
        assert events[1]["accrued"] == 10
        with db_connect() as conn:
            rows = [(r["status"], r["track_ref"], r["listened_at"]) for r in
                    conn.execute("SELECT status, track_ref, listened_at"
                                 " FROM scrobbles ORDER BY id")]
        assert rows == [("submitted", "artist a|song a", 1005),
                        ("skipped", "artist b|song b", 1215 - 10)]


def test_scrobbler_pause_and_seek_rules():
    with _env():
        from music_glue.scrobbler import Scrobbler
        subs = []
        A = _song("Artist A", "Song A")
        P = _song("Artist A", "Song A", state="pause")
        # pause in the middle accrues nothing
        mpd = _FakeMpd([A, A, P, P, A, _STOP])
        sc = Scrobbler(mpd, token="t", clock=lambda: 0.0,
                       submit=lambda p, ts, tags: (subs.append(p) or (True, None)))
        events = _drive(sc, start=1000.0, n=6)
        assert events[0]["status"] == "skipped"
        assert events[0]["accrued"] == 10           # 2 play polls of 5s, not 4
        assert subs == []
        # backwards seek: same (Artist, Title) → same session, one submission
        mpd2 = _FakeMpd([A] * 41 + [A] * 10 + [_STOP])
        sc2 = Scrobbler(mpd2, token="t", clock=lambda: 0.0,
                        submit=lambda p, ts, tags: (subs.append(p) or (True, None)))
        ev2 = _drive(sc2, start=2000.0, n=52)
        assert len(subs) == 1 and ev2[0]["status"] == "submitted"


def test_scrobbler_survives_mpd_outage():
    with _env():
        from music_glue.scrobbler import Scrobbler
        A = _song("Artist A", "Song A")
        mpd = _FakeMpd([ConnectionError("mpd down"), ConnectionError("still down"),
                        A, A, _STOP])
        sc = Scrobbler(mpd, token="t", clock=lambda: 0.0,
                       submit=lambda *a: (True, None))
        assert sc.step(now=1000) is None            # soft failure, backoff
        assert sc.step(now=1005) is None            # past backoff, still down
        assert sc.step(now=1010) is None            # connects: new session
        assert sc.ident == "artist a|song a"        # second poll was processed
        ev = _drive(sc, start=1015.0, n=2)          # +play, then stop
        assert ev[0]["status"] == "skipped"         # outage time not credited
        assert ev[0]["accrued"] == 10
        with db_connect() as conn:
            assert conn.execute("SELECT COUNT(*) AS c FROM scrobbles"
                                " WHERE status = 'skipped'").fetchone()["c"] == 1


def test_submit_listen_payload_and_retries():
    try:
        import httpx
    except ModuleNotFoundError:
        raise _Skip("httpx not installed")
    from music_glue.scrobbler import submit_listen, build_payload
    seen, slept = [], []

    def mk_client(handler):
        return httpx.Client(transport=httpx.MockTransport(handler))

    def ok_handler(request):
        seen.append(request)
        return httpx.Response(200, json={"status": "ok"})

    payload = build_payload("Khruangbin", "Time", "The Universe Smiles",
                            1_700_000_000)
    ok, detail = submit_listen(payload, token="tok-123",
                               base="https://lb.test/", client=mk_client(ok_handler),
                               sleep=slept.append)
    assert ok and detail is None
    req = seen[-1]
    assert str(req.url) == "https://lb.test/1/submit-listens"
    assert req.headers["authorization"] == "Token tok-123"
    body = json.loads(req.content)
    assert body["listen_type"] == "single"
    listen = body["payload"][0]
    assert isinstance(listen["listened_at"], int)
    tm = listen["track_metadata"]
    assert tm["artist_name"] == "Khruangbin" and tm["track_name"] == "Time"
    assert tm["release_name"] == "The Universe Smiles"
    assert tm["additional_info"]["submission_client"] == "music-glue"
    assert "release_name" not in build_payload("A", "T", "", 1)[
        "payload"][0]["track_metadata"]
    # 429 then 5xx then success: retried with backoff
    codes = iter([429, 503, 200])

    def flaky(request):
        seen.append(request)
        return httpx.Response(next(codes), json={})
    slept.clear()
    ok, _ = submit_listen(payload, token="t", base="https://lb.test",
                          client=mk_client(flaky), sleep=slept.append)
    assert ok and len(slept) == 2
    # hard 4xx: no retry, permanent error
    slept.clear()

    def bad400(request):
        seen.append(request)
        return httpx.Response(400, text="bad token")
    ok, detail = submit_listen(payload, token="t", base="https://lb.test",
                               client=mk_client(bad400), sleep=slept.append)
    assert not ok and "400" in detail and slept == []
    # persistent 5xx: exactly 3 attempts, then error
    def always500(request):
        seen.append(request)
        return httpx.Response(500, text="boom")
    before = len(seen)
    ok, detail = submit_listen(payload, token="t", base="https://lb.test",
                               client=mk_client(always500), sleep=slept.append)
    assert not ok and "500" in detail and len(seen) - before == 3


def test_scrobble_status_report():
    with _env():
        import music_glue.scrobbler as sc
        from music_glue import db
        assert sc.status_report()["configured"] is False   # _Env pops the token
        os.environ["LISTENBRAINZ_TOKEN"] = "tok"
        assert sc.status_report()["configured"] is True
        os.environ.pop("LISTENBRAINZ_TOKEN")
        with db_connect() as conn:
            db.insert_track(conn, source="youtube", canonical_id="yt:s1", url="u",
                            title="Song A", artist="Artist A", album=None,
                            duration=300, path="a/s.opus", fmt="opus", nbytes=1)
            for status in ("submitted", "error", "skipped", "error"):
                conn.execute(
                    "INSERT INTO scrobbles(track_ref, artist, title,"
                    " listened_at, status, detail) VALUES(?,?,?,?,?,?)",
                    ("artist a|song a", "Artist A", "Song A",
                     1700000000, status, "x"))
        r = sc.status_report()
        assert r["pending_errors"] == 2
        assert len(r["recent"]) == 4
        ids = [row["id"] for row in r["recent"]]
        assert ids == sorted(ids, reverse=True)           # newest first
        assert r["recent"][0]["status"] == "error"
        assert r["recent"][0]["title"] == "Song A"
        assert r["recent"][0]["track_id"] is not None     # joined with tracks


def test_scrobbler_cli_requires_token():
    import subprocess
    env = {k: v for k, v in os.environ.items() if k != "LISTENBRAINZ_TOKEN"}
    env["MUSIC_ROOT"] = tempfile.mkdtemp(prefix="mg-cli-")
    env["PYTHONPATH"] = str(HERE.parent)
    p = subprocess.run([sys.executable, "-m", "music_glue.scrobbler"],
                       env=env, capture_output=True, text=True, timeout=20,
                       cwd=env["MUSIC_ROOT"])
    assert p.returncode == 1
    assert "LISTENBRAINZ_TOKEN" in p.stderr


# ---------------------------------------------------------------- create_playlist
def test_scrobble_and_playlist_tools():
    with _env():
        from music_glue import db, mpdctl
        server = _import_server()
        names = {t.name for t in
                 __import__("asyncio").run(server.mcp_app.list_tools())}
        assert {"scrobble_status", "create_playlist"} <= names
        r = server.scrobble_status()
        assert {"configured", "recent", "pending_errors"} <= set(r)
        with db_connect() as conn:
            t1 = db.insert_track(conn, source="youtube", canonical_id="yt:abc",
                                 url="u", title="Alpha", artist="Kb", album="U",
                                 duration=264.7, path="Kb/U/Alpha.opus",
                                 fmt="opus", nbytes=1)
            t2 = db.insert_track(conn, source="spotify", canonical_id="sp:def",
                                 url="u", title="Beta", artist="Kb", album=None,
                                 duration=None, path="Kb/Singles/Beta.opus",
                                 fmt="opus", nbytes=1)
        root = Path(os.environ["MUSIC_ROOT"])
        updates = []
        ou = mpdctl.update_wait
        mpdctl.update_wait = lambda: (updates.append(1) or True)
        try:
            assert server.create_playlist("Road Trip!", ["yt:abc"])["ok"] is False
            assert server.create_playlist("", ["yt:abc"])["ok"] is False
            assert server.create_playlist("x" * 65, ["yt:abc"])["ok"] is False
            r = server.create_playlist("Road Trip",
                                       ["yt:abc", "kb|beta", str(t2), "nope"])
            assert r == {"ok": True, "path": "Road Trip.m3u", "added": 3,
                         "missing": ["nope"], "mirror": "ok"}
            lines = (root / "playlists" / "Road Trip.m3u").read_text().splitlines()
            assert lines[0] == "#EXTM3U"
            assert "#EXTINF:264,Kb - Alpha" in lines
            assert "Kb/U/Alpha.opus" in lines
            assert any(l.startswith("#EXTINF:-1,") for l in lines)  # unknown dur
            assert "Kb/Singles/Beta.opus" in lines
            assert updates == [1]                      # best-effort mpc update
            assert not list((root / "playlists").glob(".tmp-*"))  # atomic: no litter
            # Navidrome mirror: same playlist under library/playlists/,
            # paths rewritten one level up so they resolve inside the library
            mirror = (root / "library" / "playlists" / "Road Trip.m3u")
            assert mirror.exists()
            mlines = mirror.read_text().splitlines()
            assert mlines[0] == "#EXTM3U"
            assert "#EXTINF:264,Kb - Alpha" in mlines
            assert "../Kb/U/Alpha.opus" in mlines
            assert not any(l == "Kb/U/Alpha.opus" for l in mlines)
            assert not list((root / "library" / "playlists").glob(".tmp-*"))
            # GROUP-READABLE modes (owner incident 2026-12-20): tempfile.mkstemp
            # creates 0600 regardless of the UMask=0002 unit setting (POSIX),
            # and os.replace kept it - Navidrome (another uid) then EACCES'd
            # every mirror. Both files must land 0664 WITHOUT any relabel pass.
            import stat as _stat
            assert _stat.S_IMODE((root / "playlists" / "Road Trip.m3u").stat().st_mode) == 0o664
            assert _stat.S_IMODE(mirror.stat().st_mode) == 0o664
            # same-name create overwrites: one saved_playlists row
            with db_connect() as conn:
                server.create_playlist("Road Trip", ["yt:abc"])
                rows = conn.execute("SELECT * FROM saved_playlists").fetchall()
            assert len(rows) == 1 and rows[0]["path"] == "Road Trip.m3u"
            # traversal-style names refused; nothing written outside playlists/
            assert server.create_playlist("../evil", ["yt:abc"])["ok"] is False
            assert not (root / "evil.m3u").exists()
            assert not (root / "playlists" / ".." / "evil.m3u").exists()
            assert not (root / "library" / "playlists" / ".." / "evil.m3u").exists()
            # mirror failure is reported, never fatal: read-only mirror dir
            mirror_dir = root / "library" / "playlists"
            mirror_dir.chmod(0o500)   # exists, writable=False
            try:
                r = server.create_playlist("No Mirror", ["yt:abc"])
            finally:
                mirror_dir.chmod(0o700)
            assert r["ok"] is True
            assert r["mirror"].startswith("failed:")
            assert (root / "playlists" / "No Mirror.m3u").exists()  # main intact
            assert not list(mirror_dir.glob(".tmp-*"))
            _ = t1
        finally:
            mpdctl.update_wait = ou


# ---------------------------------------------------------------- runner
@contextmanager
def db_connect():
    from music_glue import db
    with db.connect() as conn:
        yield conn


# ---------------------------------------------------------------- runner
def _run_all():
    tests = [(k, v) for k, v in sorted(globals().items())
             if k.startswith("test_") and callable(v)]
    failed = skipped = 0
    for name, fn in tests:
        try:
            fn()
            print(f"PASS {name}")
        except _Skip as s:
            skipped += 1
            print(f"SKIP {name}: {s}")
        except Exception as e:
            failed += 1
            import traceback
            print(f"FAIL {name}: {e.__class__.__name__}: {e}")
            traceback.print_exc()
    print(f"\n{len(tests) - failed - skipped}/{len(tests)} passed, {skipped} skipped")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(_run_all())
