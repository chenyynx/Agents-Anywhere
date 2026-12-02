"""Local full-text search for Wiki vaults.

The index lives in the connector data directory, never in the vault. It is a
derived artifact: files are the only source of truth, and every search first
reconciles the index with the filesystem (mtime + size), so a lost or corrupt
index rebuilds itself. Note bodies never leave the connector; the server only
receives query results and snippets.

Tokenization has two tracks:

- `fts_tri` uses SQLite FTS5's `trigram` tokenizer, which handles substring and
  CJK queries of 3+ characters.
- `fts_seg` stores a jieba-segmented copy, so Chinese word queries rank well.
- Queries shorter than 3 characters fall back to LIKE because the trigram
  tokenizer cannot match them.
"""

from __future__ import annotations

import hashlib
import os
import re
import sqlite3
import threading
import time
from pathlib import Path
from typing import Any

from connector.paths import connector_data_dir

MAX_INDEX_FILES = 20_000
MAX_INDEX_BYTES = 2 * 1024 * 1024
REFRESH_CACHE_SECONDS = 2.0
SKIPPED_DIRS = {".trash", "node_modules"}
_CJK_RE = re.compile(r"[㐀-鿿豈-﫿]")


def _index_path(root: Path) -> Path:
    digest = hashlib.sha256(str(root).encode("utf-8")).hexdigest()[:16]
    return connector_data_dir() / "wiki-index" / f"{digest}.sqlite"


def _connect(path: Path) -> sqlite3.Connection:
    path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(path, timeout=15)
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA synchronous=NORMAL")
    conn.execute("PRAGMA busy_timeout=15000")
    return conn


def _ensure_schema(conn: sqlite3.Connection) -> None:
    conn.executescript(
        """
        CREATE TABLE IF NOT EXISTS files (
            path TEXT PRIMARY KEY,
            mtime_ms INTEGER NOT NULL,
            size INTEGER NOT NULL,
            sha256 TEXT NOT NULL,
            title TEXT NOT NULL,
            body TEXT NOT NULL,
            indexed_at INTEGER NOT NULL
        );
        CREATE VIRTUAL TABLE IF NOT EXISTS fts_tri USING fts5(
            path UNINDEXED, title, body, tokenize='trigram'
        );
        CREATE VIRTUAL TABLE IF NOT EXISTS fts_seg USING fts5(
            path UNINDEXED, title, body, tokenize='unicode61'
        );
        """
    )
    conn.commit()


def _seg(text: str) -> str:
    try:
        import jieba
    except ImportError:  # pragma: no cover - dependency is declared
        return text
    return " ".join(jieba.cut_for_search(text))


def _title_for(path: str, body: str) -> str:
    for line in body.splitlines():
        stripped = line.strip()
        if stripped.startswith("#"):
            title = stripped.lstrip("#").strip()
            if title:
                return title
    return Path(path).stem


def _read_note(path: Path) -> tuple[str, str, int] | None:
    try:
        stat = path.stat()
        if stat.st_size > MAX_INDEX_BYTES:
            return None
        body = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    return body, _title_for(path.name, body), stat.st_size


def _walk_notes(root: Path) -> tuple[list[Path], bool]:
    notes: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        dirnames[:] = sorted(
            name
            for name in dirnames
            if name not in SKIPPED_DIRS
            and not name.startswith(".")
            and not os.path.islink(os.path.join(dirpath, name))
        )
        for name in sorted(filenames):
            if name.startswith(".") or not name.lower().endswith(".md"):
                continue
            full = Path(dirpath) / name
            if full.is_symlink():
                continue
            notes.append(full)
            if len(notes) >= MAX_INDEX_FILES:
                return notes, True
    return notes, False


class _Index:
    def __init__(self, root: Path) -> None:
        self.root = root
        self.path = _index_path(root)
        self.lock = threading.Lock()
        self.last_refresh = 0.0

    def refresh(self, *, force: bool = False) -> None:
        now = time.monotonic()
        if not force and now - self.last_refresh < REFRESH_CACHE_SECONDS:
            return
        with self.lock:
            now = time.monotonic()
            if not force and now - self.last_refresh < REFRESH_CACHE_SECONDS:
                return
            conn = _connect(self.path)
            try:
                _ensure_schema(conn)
                existing = {
                    row[0]: (row[1], row[2])
                    for row in conn.execute("SELECT path, mtime_ms, size FROM files")
                }
                seen: set[str] = set()
                notes, truncated = _walk_notes(self.root)
                for note in notes:
                    try:
                        stat = note.stat()
                    except OSError:
                        continue
                    relative = note.relative_to(self.root).as_posix()
                    seen.add(relative)
                    mtime_ms = int(stat.st_mtime * 1000)
                    size = stat.st_size
                    if existing.get(relative) == (mtime_ms, size):
                        continue
                    loaded = _read_note(note)
                    if loaded is None:
                        continue
                    body, title, _ = loaded
                    sha = hashlib.sha256(body.encode("utf-8")).hexdigest()
                    self._replace(conn, relative, mtime_ms, size, sha, title, body)
                if not truncated:
                    removed = set(existing) - seen
                    for relative in removed:
                        self._delete(conn, relative)
                conn.commit()
                self.last_refresh = time.monotonic()
            finally:
                conn.close()

    @staticmethod
    def _replace(
        conn: sqlite3.Connection,
        path: str,
        mtime_ms: int,
        size: int,
        sha: str,
        title: str,
        body: str,
    ) -> None:
        conn.execute("DELETE FROM fts_tri WHERE path = ?", (path,))
        conn.execute("DELETE FROM fts_seg WHERE path = ?", (path,))
        conn.execute(
            "INSERT INTO fts_tri(path, title, body) VALUES (?, ?, ?)",
            (path, title, body),
        )
        conn.execute(
            "INSERT INTO fts_seg(path, title, body) VALUES (?, ?, ?)",
            (path, title, _seg(body)),
        )
        conn.execute(
            """
            INSERT INTO files(path, mtime_ms, size, sha256, title, body, indexed_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(path) DO UPDATE SET
                mtime_ms=excluded.mtime_ms,
                size=excluded.size,
                sha256=excluded.sha256,
                title=excluded.title,
                body=excluded.body,
                indexed_at=excluded.indexed_at
            """,
            (path, mtime_ms, size, sha, title, body, int(time.time())),
        )

    @staticmethod
    def _delete(conn: sqlite3.Connection, path: str) -> None:
        conn.execute("DELETE FROM fts_tri WHERE path = ?", (path,))
        conn.execute("DELETE FROM fts_seg WHERE path = ?", (path,))
        conn.execute("DELETE FROM files WHERE path = ?", (path,))


_indexes: dict[str, _Index] = {}
_indexes_lock = threading.Lock()


def _get_index(root: Path) -> _Index:
    key = str(root)
    with _indexes_lock:
        index = _indexes.get(key)
        if index is None:
            index = _Index(root)
            _indexes[key] = index
        return index


def _fts_query(query: str, mode: str) -> str:
    tokens = [token for token in query.split() if token]
    if not tokens:
        return '""'
    quoted = ['"' + token.replace('"', '""') + '"' for token in tokens]
    if mode == "phrase":
        return '"' + query.replace('"', '""') + '"'
    if mode == "any":
        return " OR ".join(quoted)
    return " AND ".join(quoted)


def _snippet(body: str, query: str, max_chars: int) -> str:
    normalized = body.replace("\r\n", "\n")
    lowered = normalized.lower()
    tokens = [token for token in query.split() if token] or [query]
    position = -1
    matched = ""
    for token in tokens:
        found = lowered.find(token.lower())
        if found >= 0 and (position < 0 or found < position):
            position = found
            matched = token
    if position < 0:
        return normalized[:max_chars].strip()
    start = max(0, position - max_chars // 3)
    end = min(len(normalized), start + max_chars)
    text = normalized[start:end]
    if matched:
        local = text.lower().find(matched.lower())
        if local >= 0:
            text = (
                text[:local]
                + "<mark>"
                + text[local : local + len(matched)]
                + "</mark>"
                + text[local + len(matched) :]
            )
    return text


def search_notes(
    *,
    root: Path,
    folder: str,
    query: str,
    limit: int,
    offset: int,
    snippet_chars: int,
    mode: str,
) -> dict[str, Any]:
    """Search one vault. `folder` is relative to the vault ('' for the root)."""
    index = _get_index(root)
    index.refresh()
    folder = folder.strip().strip("/")
    prefix = f"{folder}/%" if folder else "%"

    conn = _connect(index.path)
    try:
        _ensure_schema(conn)
        scores: dict[str, float] = {}
        use_like = len(query.strip()) < 3
        if not use_like:
            for table in ("fts_tri", "fts_seg"):
                try:
                    rows = conn.execute(
                        f"""
                        SELECT path, bm25({table}) AS score
                        FROM {table}
                        WHERE {table} MATCH ? AND path LIKE ?
                        ORDER BY score
                        LIMIT 200
                        """,
                        (_fts_query(query, mode), prefix),
                    ).fetchall()
                except sqlite3.OperationalError:
                    continue
                for path, score in rows:
                    current = scores.get(path)
                    if current is None or score < current:
                        scores[path] = float(score)
        if use_like or not scores:
            pattern = f"%{query}%"
            rows = conn.execute(
                """
                SELECT path FROM files
                WHERE path LIKE ? AND (body LIKE ? OR title LIKE ?)
                ORDER BY mtime_ms DESC
                LIMIT 200
                """,
                (prefix, pattern, pattern),
            ).fetchall()
            for (path,) in rows:
                scores.setdefault(path, 0.0)

        ordered = sorted(scores.items(), key=lambda item: item[1])
        total = len(ordered)
        page = ordered[offset : offset + limit]
        results = []
        for path, score in page:
            row = conn.execute(
                "SELECT title, body, mtime_ms, size, sha256 FROM files WHERE path = ?",
                (path,),
            ).fetchone()
            if row is None:
                continue
            title, body, mtime_ms, size, sha = row
            results.append(
                {
                    "path": path,
                    "title": title,
                    "snippet": _snippet(body, query, snippet_chars),
                    "score": score,
                    "modifiedMs": mtime_ms,
                    "size": size,
                    "sha256": sha,
                }
            )
        return {
            "query": query,
            "mode": mode,
            "folder": folder,
            "results": results,
            "total": total,
            "truncated": offset + len(results) < total,
            "indexedFiles": conn.execute("SELECT COUNT(*) FROM files").fetchone()[0],
        }
    finally:
        conn.close()
