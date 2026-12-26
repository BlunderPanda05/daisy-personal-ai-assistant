from __future__ import annotations

import json
import math
import os
from pathlib import Path
import re
import sqlite3
import struct
from typing import Any

SUPPORTED_TEXT_EXTS = {".tex", ".md", ".txt", ".py", ".r"}
SUPPORTED_PDF_EXTS = {".pdf"}
SKIP_DIRS = {".git", ".venv", "node_modules", "__pycache__", ".Trash", ".build"}


def app_support_dir() -> Path:
    d = Path.home() / "Library" / "Application Support" / "Daisy"
    d.mkdir(parents=True, exist_ok=True)
    return d


def default_second_brain_db() -> Path:
    return app_support_dir() / "second_brain.db"


def default_second_brain_config() -> Path:
    return app_support_dir() / "second_brain_config.json"


def load_configured_folders() -> list[str]:
    cfg_path = default_second_brain_config()
    if not cfg_path.exists():
        # Sensible non-intrusive default: ~/Documents/Daisy Notes if present
        default_dir = Path.home() / "Documents" / "Daisy Notes"
        folders = [str(default_dir)] if default_dir.exists() else []
        save_configured_folders(folders)
        return folders
    try:
        data = json.loads(cfg_path.read_text(encoding="utf-8"))
        return [str(p) for p in data.get("folders", []) if isinstance(p, str)]
    except Exception:
        return []


def save_configured_folders(folders: list[str]) -> None:
    deduped = []
    seen = set()
    for f in folders:
        p = str(Path(f).expanduser())
        if p not in seen:
            seen.add(p)
            deduped.append(p)
    default_second_brain_config().write_text(
        json.dumps({"folders": deduped}, indent=2),
        encoding="utf-8",
    )


def _extract_pdf_pages(path: Path) -> list[tuple[int, str]]:
    """Extract (1-based page_num, text) preserving exact PDF page numbers."""
    pages: list[tuple[int, str]] = []
    try:
        import pymupdf
        doc = pymupdf.open(str(path))
        try:
            for idx, page in enumerate(doc, start=1):
                txt = (page.get_text("text") or "").strip()
                if txt:
                    pages.append((idx, txt))
        finally:
            doc.close()
        return pages
    except Exception:
        pass

    try:
        from pypdf import PdfReader
        reader = PdfReader(str(path))
        for idx, page in enumerate(reader.pages, start=1):
            txt = (page.extract_text() or "").strip()
            if txt:
                pages.append((idx, txt))
    except Exception:
        pass
    return pages


def _extract_text_pages(path: Path) -> list[tuple[int, str]]:
    """Split .tex/.md/.txt/.py/.R files into clean logical ~1500-char sections numbered 1..N."""
    raw = path.read_text(encoding="utf-8", errors="replace").strip()
    if not raw:
        return []
    chunk_size = 1500
    overlap = 150
    pages: list[tuple[int, str]] = []
    start = 0
    idx = 1
    while start < len(raw):
        end = min(len(raw), start + chunk_size)
        snippet = raw[start:end].strip()
        if snippet:
            pages.append((idx, snippet))
            idx += 1
        if end >= len(raw):
            break
        start = max(start + 1, end - overlap)
    return pages


def _split_page_chunks(text: str, max_chars: int = 900, overlap: int = 120) -> list[str]:
    clean = re.sub(r"\s+", " ", text).strip()
    if not clean:
        return []
    if len(clean) <= max_chars:
        return [clean]
    out: list[str] = []
    pos = 0
    while pos < len(clean):
        end = min(len(clean), pos + max_chars)
        out.append(clean[pos:end].strip())
        if end >= len(clean):
            break
        pos = max(pos + 1, end - overlap)
    return out


def _pack_vec(vec: list[float]) -> bytes:
    return struct.pack(f"<{len(vec)}f", *vec)


def _unpack_vec(blob: bytes) -> list[float]:
    n = len(blob) // 4
    return list(struct.unpack(f"<{n}f", blob))


def _cosine_sim(a: list[float], b: list[float]) -> float:
    if not a or len(a) != len(b):
        return 0.0
    dot = sum(x * y for x, y in zip(a, b))
    na = math.sqrt(sum(x * x for x in a))
    nb = math.sqrt(sum(y * y for y in b))
    return dot / (na * nb) if na > 0 and nb > 0 else 0.0


class SecondBrainIndex:
    """Lightweight local SQLite FTS5 + optional Gemini embedding RAG store."""

    def __init__(self, db_path: Path | str | None = None) -> None:
        self.db_path = Path(db_path) if db_path is not None else default_second_brain_db()
        self._init_db()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(str(self.db_path), timeout=10.0)
        conn.row_factory = sqlite3.Row
        return conn

    def _init_db(self) -> None:
        with self._connect() as conn:
            conn.execute("PRAGMA journal_mode=WAL;")
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS documents (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    path TEXT UNIQUE NOT NULL,
                    filename TEXT NOT NULL,
                    mtime REAL NOT NULL,
                    size INTEGER NOT NULL,
                    page_count INTEGER NOT NULL DEFAULT 0,
                    indexed_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
                );
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS chunks (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    doc_id INTEGER NOT NULL,
                    filename TEXT NOT NULL,
                    page_num INTEGER NOT NULL,
                    chunk_idx INTEGER NOT NULL,
                    content TEXT NOT NULL,
                    embedding BLOB,
                    FOREIGN KEY(doc_id) REFERENCES documents(id) ON DELETE CASCADE
                );
                """
            )
            conn.execute(
                """
                CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(
                    chunk_id UNINDEXED,
                    doc_id UNINDEXED,
                    filename,
                    page_num UNINDEXED,
                    content
                );
                """
            )
            conn.commit()

    def stats(self) -> dict[str, Any]:
        with self._connect() as conn:
            doc_cnt = conn.execute("SELECT COUNT(*) FROM documents").fetchone()[0]
            page_cnt = conn.execute("SELECT COALESCE(SUM(page_count), 0) FROM documents").fetchone()[0]
            chunk_cnt = conn.execute("SELECT COUNT(*) FROM chunks").fetchone()[0]
        size_mb = round((self.db_path.stat().st_size / (1024 * 1024)), 2) if self.db_path.exists() else 0.0
        return {
            "folders": load_configured_folders(),
            "documents_count": int(doc_cnt),
            "pages_count": int(page_cnt),
            "chunks_count": int(chunk_cnt),
            "db_size_mb": size_mb,
        }

    def list_documents(self) -> list[dict[str, Any]]:
        with self._connect() as conn:
            rows = conn.execute(
                "SELECT id, path, filename, page_count, indexed_at FROM documents ORDER BY filename COLLATE NOCASE"
            ).fetchall()
            return [dict(r) for r in rows]

    def sync_folders(self, folders: list[str] | None = None, api_key: str = "") -> dict[str, Any]:
        target_folders = folders if folders is not None else load_configured_folders()
        discovered: dict[str, Path] = {}

        for folder in target_folders:
            root = Path(folder).expanduser()
            if not root.exists() or not root.is_dir():
                continue
            for dirpath, dirnames, filenames in os.walk(root):
                dirnames[:] = [d for d in dirnames if not d.startswith(".") and d not in SKIP_DIRS]
                for fn in filenames:
                    if fn.startswith("."):
                        continue
                    p = Path(dirpath) / fn
                    ext = p.suffix.lower()
                    if ext in SUPPORTED_PDF_EXTS or ext in SUPPORTED_TEXT_EXTS:
                        discovered[str(p.resolve())] = p.resolve()

        added_or_updated = 0
        skipped_unchanged = 0
        removed = 0

        with self._connect() as conn:
            existing_rows = {
                row["path"]: dict(row)
                for row in conn.execute("SELECT id, path, mtime, size FROM documents").fetchall()
            }

            # Prune removed files
            for old_path, row in existing_rows.items():
                if old_path not in discovered:
                    doc_id = row["id"]
                    conn.execute("DELETE FROM chunks_fts WHERE doc_id = ?", (doc_id,))
                    conn.execute("DELETE FROM chunks WHERE doc_id = ?", (doc_id,))
                    conn.execute("DELETE FROM documents WHERE id = ?", (doc_id,))
                    removed += 1

            # Index new or modified files incrementally
            for abs_path, path_obj in discovered.items():
                try:
                    st = path_obj.stat()
                except OSError:
                    continue
                prev = existing_rows.get(abs_path)
                if prev and abs(prev["mtime"] - st.st_mtime) < 0.01 and prev["size"] == st.st_size:
                    skipped_unchanged += 1
                    continue

                ext = path_obj.suffix.lower()
                pages = _extract_pdf_pages(path_obj) if ext in SUPPORTED_PDF_EXTS else _extract_text_pages(path_obj)
                if not pages:
                    continue

                if prev:
                    doc_id = prev["id"]
                    conn.execute("DELETE FROM chunks_fts WHERE doc_id = ?", (doc_id,))
                    conn.execute("DELETE FROM chunks WHERE doc_id = ?", (doc_id,))
                    conn.execute(
                        "UPDATE documents SET filename=?, mtime=?, size=?, page_count=?, indexed_at=datetime('now','localtime') WHERE id=?",
                        (path_obj.name, st.st_mtime, st.st_size, len(pages), doc_id),
                    )
                else:
                    cur = conn.execute(
                        "INSERT INTO documents (path, filename, mtime, size, page_count) VALUES (?, ?, ?, ?, ?)",
                        (abs_path, path_obj.name, st.st_mtime, st.st_size, len(pages)),
                    )
                    doc_id = cur.lastrowid

                for page_num, page_text in pages:
                    subchunks = _split_page_chunks(page_text)
                    for c_idx, ch_text in enumerate(subchunks):
                        cur = conn.execute(
                            "INSERT INTO chunks (doc_id, filename, page_num, chunk_idx, content) VALUES (?, ?, ?, ?, ?)",
                            (doc_id, path_obj.name, page_num, c_idx, ch_text),
                        )
                        chunk_id = cur.lastrowid
                        conn.execute(
                            "INSERT INTO chunks_fts (chunk_id, doc_id, filename, page_num, content) VALUES (?, ?, ?, ?, ?)",
                            (chunk_id, doc_id, path_obj.name, page_num, ch_text),
                        )
                added_or_updated += 1
            conn.commit()

        # Best-effort lightweight embedding enrichment (capped, non-blocking on 429)
        if api_key.strip() and added_or_updated > 0:
            self._enrich_missing_embeddings(api_key.strip(), max_chunks=40)

        out = self.stats()
        out.update({
            "added_or_updated": added_or_updated,
            "skipped_unchanged": skipped_unchanged,
            "removed": removed,
        })
        return out

    def _enrich_missing_embeddings(self, api_key: str, max_chunks: int = 40) -> None:
        try:
            from google import genai
            client = genai.Client(api_key=api_key)
            with self._connect() as conn:
                rows = conn.execute(
                    "SELECT id, content FROM chunks WHERE embedding IS NULL LIMIT ?",
                    (max_chunks,),
                ).fetchall()
                for row in rows:
                    res = client.models.embed_content(
                        model="gemini-embedding-001",
                        contents=row["content"][:1000],
                    )
                    vec = list(res.embeddings[0].values)
                    conn.execute(
                        "UPDATE chunks SET embedding = ? WHERE id = ?",
                        (_pack_vec(vec), row["id"]),
                    )
                conn.commit()
        except Exception:
            # FTS5 remains 100% functional even when embedding quota is unavailable
            pass

    def search(self, query: str, filename_filter: str | None = None, top_k: int = 5) -> list[dict[str, Any]]:
        clean_q = re.sub(r"[^\w\s\u0980-\u09FF.\-]+", " ", query or "").strip()
        if not clean_q:
            return []

        tokens = [t for t in clean_q.split() if len(t) >= 2]
        fts_expr = " OR ".join(f'"{t}"*' for t in tokens[:8]) if tokens else f'"{clean_q}"'

        with self._connect() as conn:
            sql = """
                SELECT c.id, c.doc_id, c.filename, d.path, c.page_num, c.content, bm25(chunks_fts) AS rank
                FROM chunks_fts
                JOIN chunks c ON c.id = chunks_fts.chunk_id
                JOIN documents d ON d.id = c.doc_id
                WHERE chunks_fts MATCH ?
            """
            params: list[Any] = [fts_expr]
            if filename_filter and filename_filter.strip():
                sql += " AND LOWER(c.filename) LIKE LOWER(?)"
                params.append(f"%{filename_filter.strip()}%")
            sql += " ORDER BY rank LIMIT ?"
            params.append(max(1, min(12, top_k * 2)))

            rows = [dict(r) for r in conn.execute(sql, params).fetchall()]

            # Fallback LIKE scan if FTS5 tokens didn't hit
            if not rows and tokens:
                like_sql = """
                    SELECT c.id, c.doc_id, c.filename, d.path, c.page_num, c.content, 0.0 AS rank
                    FROM chunks c
                    JOIN documents d ON d.id = c.doc_id
                    WHERE LOWER(c.content) LIKE LOWER(?)
                """
                like_params: list[Any] = [f"%{tokens[0]}%"]
                if filename_filter and filename_filter.strip():
                    like_sql += " AND LOWER(c.filename) LIKE LOWER(?)"
                    like_params.append(f"%{filename_filter.strip()}%")
                like_sql += " LIMIT ?"
                like_params.append(top_k)
                rows = [dict(r) for r in conn.execute(like_sql, like_params).fetchall()]

        return [
            {
                "filename": r["filename"],
                "path": r["path"],
                "page_num": r["page_num"],
                "excerpt": r["content"],
            }
            for r in rows[:top_k]
        ]

    def read_document_page(self, filename: str, start_page: int = 1, end_page: int | None = None) -> dict[str, Any]:
        fn = (filename or "").strip()
        if not fn:
            return {"ok": False, "error": "Provide a filename."}
        p_start = max(1, int(start_page))
        p_end = max(p_start, min(p_start + 2, int(end_page) if end_page else p_start))

        with self._connect() as conn:
            doc = conn.execute(
                "SELECT id, path, filename, page_count FROM documents WHERE LOWER(filename) LIKE LOWER(?) ORDER BY LENGTH(filename) ASC LIMIT 1",
                (f"%{fn}%",),
            ).fetchone()
            if not doc:
                return {"ok": False, "error": f"Document matching '{fn}' is not indexed in Second Brain."}

            rows = conn.execute(
                "SELECT page_num, content FROM chunks WHERE doc_id = ? AND page_num BETWEEN ? AND ? ORDER BY page_num, chunk_idx",
                (doc["id"], p_start, p_end),
            ).fetchall()

        pages_map: dict[int, list[str]] = {}
        for r in rows:
            pages_map.setdefault(r["page_num"], []).append(r["content"])

        return {
            "ok": True,
            "filename": doc["filename"],
            "path": doc["path"],
            "total_pages": doc["page_count"],
            "pages": [
                {"page_num": pg, "text": " ".join(parts)}
                for pg, parts in sorted(pages_map.items())
            ],
        }
