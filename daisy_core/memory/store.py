from __future__ import annotations

import os
import sqlite3
from pathlib import Path
from typing import Any


def default_db_path() -> Path:
    base = Path.home() / "Library" / "Application Support" / "Daisy"
    base.mkdir(parents=True, exist_ok=True)
    return base / "memory.db"


class MemoryStore:
    """Lightweight SQLite persistent memory store (<5 MB)."""

    def __init__(self, db_path: Path | None = None) -> None:
        self.db_path = db_path or default_db_path()
        self._init_db()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(str(self.db_path), timeout=5.0)
        conn.row_factory = sqlite3.Row
        return conn

    def _init_db(self) -> None:
        with self._connect() as conn:
            conn.execute("PRAGMA journal_mode=WAL;")
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS memories (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    category TEXT NOT NULL DEFAULT 'PREFERENCE',
                    content TEXT NOT NULL,
                    created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
                );
                """
            )
            conn.commit()

    def add_memory(self, category: str, content: str) -> dict[str, Any]:
        clean_cat = (category or "PREFERENCE").strip().upper()[:24]
        clean_content = content.strip()
        if not clean_content:
            raise ValueError("Memory content cannot be empty")
        with self._connect() as conn:
            cur = conn.execute(
                "INSERT INTO memories (category, content) VALUES (?, ?)",
                (clean_cat, clean_content),
            )
            conn.commit()
            row_id = cur.lastrowid
            row = conn.execute(
                "SELECT id, category, content, created_at FROM memories WHERE id = ?",
                (row_id,),
            ).fetchone()
            return dict(row) if row else {"id": row_id, "category": clean_cat, "content": clean_content, "created_at": ""}

    def list_memories(self, limit: int = 100) -> list[dict[str, Any]]:
        with self._connect() as conn:
            rows = conn.execute(
                "SELECT id, category, content, created_at FROM memories ORDER BY id DESC LIMIT ?",
                (limit,),
            ).fetchall()
            return [dict(r) for r in rows]

    def delete_memory(self, memory_id: int) -> bool:
        with self._connect() as conn:
            cur = conn.execute("DELETE FROM memories WHERE id = ?", (memory_id,))
            conn.commit()
            return cur.rowcount > 0

    def delete_matching(self, query: str) -> int:
        q = query.strip()
        if not q:
            return 0
        with self._connect() as conn:
            cur = conn.execute(
                "DELETE FROM memories WHERE LOWER(content) LIKE LOWER(?)",
                (f"%{q}%",),
            )
            conn.commit()
            return cur.rowcount

    def get_context_block(self, limit: int = 25) -> str:
        items = self.list_memories(limit=limit)
        if not items:
            return ""
        lines = [f"- [{item['category']}] {item['content']}" for item in reversed(items)]
        return "\n".join(lines)

    def stats_bytes(self) -> int:
        return os.path.getsize(self.db_path) if self.db_path.exists() else 0
