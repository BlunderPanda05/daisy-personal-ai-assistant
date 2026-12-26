from __future__ import annotations

import html
import re
from pathlib import Path
from typing import Any
import urllib.parse

import httpx


def _strip_tags(raw: str) -> str:
    txt = re.sub(r"<[^>]+>", " ", raw)
    return re.sub(r"\s+", " ", html.unescape(txt)).strip()


def web_search(*, query: str, api_key: str = "") -> dict[str, Any]:
    """Fast, reliable live web search (DuckDuckGo HTML + Wikipedia fallback, zero API quota exhaustion)."""
    results: list[dict[str, str]] = []
    headers = {
        "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
    }

    try:
        with httpx.Client(timeout=8.0, follow_redirects=True, headers=headers) as client:
            resp = client.post("https://html.duckduckgo.com/html/", data={"q": query})
            if resp.status_code == 200:
                blocks = re.findall(
                    r'<a[^>]*class="result__a"[^>]*href="([^"]+)"[^>]*>(.*?)</a>.*?<a[^>]*class="result__snippet"[^>]*>(.*?)</a>',
                    resp.text,
                    flags=re.S,
                )
                for href, title_html, snip_html in blocks[:5]:
                    url = href
                    if "uddg=" in href:
                        qs = urllib.parse.parse_qs(urllib.parse.urlparse(href).query)
                        if "uddg" in qs:
                            url = qs["uddg"][0]
                    results.append({
                        "title": _strip_tags(title_html),
                        "snippet": _strip_tags(snip_html),
                        "url": url,
                    })

            # Also pull Wikipedia quick summary if results are sparse
            if not results:
                wiki_url = f"https://en.wikipedia.org/api/rest_v1/page/summary/{urllib.parse.quote(query.strip())}"
                wresp = client.get(wiki_url)
                if wresp.status_code == 200:
                    data = wresp.json()
                    if data.get("extract"):
                        results.append({
                            "title": data.get("title", query),
                            "snippet": data["extract"][:600],
                            "url": data.get("content_urls", {}).get("desktop", {}).get("page", ""),
                        })
    except Exception as exc:
        return {"query": query, "ok": False, "error": str(exc)}

    if not results:
        return {"query": query, "ok": False, "summary": "No clear search results found."}

    summary_lines = [f"- {r['title']}: {r['snippet']}" for r in results]
    return {
        "query": query,
        "ok": True,
        "summary": "\n".join(summary_lines),
        "sources": [r["url"] for r in results if r.get("url")],
    }


def save_research_note(title: str, content: str) -> dict[str, Any]:
    notes_dir = Path.home() / "Documents" / "Daisy Notes"
    notes_dir.mkdir(parents=True, exist_ok=True)
    slug = re.sub(r"[^A-Za-z0-9_\-\u0980-\u09FF ]+", "", title).strip().replace(" ", "_") or "note"
    out_path = notes_dir / f"{slug[:60]}.md"
    out_path.write_text(f"# {title}\n\n{content.strip()}\n", encoding="utf-8")
    return {"ok": True, "saved_path": str(out_path)}
