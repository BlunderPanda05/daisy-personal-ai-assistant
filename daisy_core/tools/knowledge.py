from __future__ import annotations

from typing import Any

from daisy_core.knowledge.indexer import SecondBrainIndex


def search_second_brain(
    index: SecondBrainIndex,
    query: str,
    filename_filter: str | None = None,
) -> dict[str, Any]:
    hits = index.search(query=query, filename_filter=filename_filter, top_k=5)
    if not hits:
        return {
            "ok": True,
            "matches": [],
            "message": "No matching passages found in Second Brain indexed folders.",
        }
    return {
        "ok": True,
        "count": len(hits),
        "matches": hits,
    }


def read_document_page(
    index: SecondBrainIndex,
    filename: str,
    start_page: int = 1,
    end_page: int | None = None,
) -> dict[str, Any]:
    return index.read_document_page(filename=filename, start_page=start_page, end_page=end_page)


def list_indexed_documents(index: SecondBrainIndex) -> dict[str, Any]:
    docs = index.list_documents()
    return {
        "ok": True,
        "stats": index.stats(),
        "documents": docs[:80],
    }
