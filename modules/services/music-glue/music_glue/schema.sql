CREATE TABLE IF NOT EXISTS tracks (
    id           INTEGER PRIMARY KEY,
    source       TEXT NOT NULL,                -- youtube | soundcloud | spotify | ...
    canonical_id TEXT UNIQUE,                  -- e.g. "yt:dQw4...", "sp:3n..."
    url          TEXT,                         -- source URL it was fetched from
    title        TEXT NOT NULL,
    artist       TEXT NOT NULL,
    album        TEXT,
    duration     REAL,                         -- seconds
    path         TEXT NOT NULL UNIQUE,         -- relative to library/
    format       TEXT,                         -- opus | m4a | ...
    bytes        INTEGER,
    fetched_at   TEXT NOT NULL DEFAULT (datetime('now'))
);
CREATE INDEX IF NOT EXISTS idx_tracks_artist_title ON tracks(lower(artist), lower(title));

CREATE TABLE IF NOT EXISTS fetch_log (
    id     INTEGER PRIMARY KEY,
    ts     TEXT NOT NULL DEFAULT (datetime('now')),
    tool   TEXT NOT NULL,                      -- fetch_track | fetch_spotify
    source TEXT NOT NULL,                      -- source URL or query
    status TEXT NOT NULL,                      -- ok | skipped | error
    detail TEXT                                -- result path or error message
);

CREATE TABLE IF NOT EXISTS feedback (
    id       INTEGER PRIMARY KEY,
    ts       TEXT NOT NULL DEFAULT (datetime('now')),
    track_ref TEXT NOT NULL,                   -- canonical id or "artist|title"
    kind     TEXT NOT NULL CHECK (kind IN ('like','dislike','skip')),
    track_id INTEGER REFERENCES tracks(id)
);

CREATE TABLE IF NOT EXISTS lyrics (
    track_id INTEGER PRIMARY KEY REFERENCES tracks(id),
    text     TEXT NOT NULL,
    source   TEXT                              -- e.g. "lrclib"
);

CREATE TABLE IF NOT EXISTS track_embeddings (
    track_id INTEGER PRIMARY KEY REFERENCES tracks(id),
    model    TEXT NOT NULL,
    dim      INTEGER NOT NULL,
    vec      BLOB NOT NULL                     -- float32 little-endian, struct-packed
);

-- Audit log written by music_glue.scrobbler; read by scrobble_status().
CREATE TABLE IF NOT EXISTS scrobbles (
    id          INTEGER PRIMARY KEY,
    track_ref   TEXT,                          -- normalized "artist|title"
    artist      TEXT,
    title       TEXT,
    listened_at INTEGER,                       -- unix seconds reported to LB
    status      TEXT CHECK(status IN ('submitted','error','skipped')),
    detail      TEXT,                          -- error/skip reason
    ts          TEXT DEFAULT (datetime('now')) -- when the decision was made
);

-- Playlists written by create_playlist(); newest row wins per name.
CREATE TABLE IF NOT EXISTS saved_playlists (
    name       TEXT PRIMARY KEY,
    path       TEXT NOT NULL,                  -- relative to playlists/
    created_at TEXT NOT NULL DEFAULT (datetime('now'))
);

-- Taste profile: free-text observations (taste_notes) and per-signal
-- like/dislike/skip events (taste_signals). hour_bucket is computed in
-- Python from the UTC timestamp — sqlite datetime('now') is UTC — see
-- db.current_hour_bucket(): night 22-5, morning 5-11, afternoon 11-17,
-- evening 17-22 (UTC hours).
CREATE TABLE IF NOT EXISTS taste_notes (
    id          INTEGER PRIMARY KEY,
    ts          TEXT DEFAULT (datetime('now')),  -- UTC
    note        TEXT NOT NULL,
    mood        TEXT,
    hour_bucket TEXT                             -- UTC bucket at note time
);

CREATE TABLE IF NOT EXISTS taste_signals (
    id          INTEGER PRIMARY KEY,
    ts          TEXT DEFAULT (datetime('now')),  -- UTC
    track_ref   TEXT NOT NULL,                   -- canonical id or "artist|title"
    kind        TEXT CHECK (kind IN ('like','dislike','skip')),
    mood        TEXT,
    hour_bucket TEXT                             -- UTC bucket at signal time
);
