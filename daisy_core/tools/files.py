from __future__ import annotations

import difflib
import os
import shutil
import subprocess
from pathlib import Path
from typing import Any

from daisy_core.tools.safety import ConfirmationGate, EmitFn, resolve_safe_user_path

EXTENSION_GROUPS = {
    "PDFs": {".pdf"},
    "Images": {".png", ".jpg", ".jpeg", ".webp", ".heic", ".gif", ".svg", ".tiff"},
    "Videos": {".mp4", ".mov", ".mkv", ".avi", ".webm"},
    "Audio": {".mp3", ".wav", ".m4a", ".flac", ".aac"},
    "Documents": {".doc", ".docx", ".txt", ".md", ".rtf", ".pages", ".ppt", ".pptx", ".xls", ".xlsx", ".csv"},
    "Archives": {".zip", ".tar", ".gz", ".rar", ".7z"},
    "Installers": {".dmg", ".pkg", ".iso"},
    "Code": {".py", ".swift", ".js", ".ts", ".html", ".css", ".json", ".yaml", ".yml", ".sh"},
}


def _category_for(ext: str) -> str:
    ext = ext.lower()
    for cat, exts in EXTENSION_GROUPS.items():
        if ext in exts:
            return cat
    return "Others"


def list_directory(path: str = "~/Downloads") -> dict[str, Any]:
    target = resolve_safe_user_path(path)
    if not target.exists() or not target.is_dir():
        return {"error": f"Directory not found: {target}"}

    items = []
    for entry in sorted(target.iterdir(), key=lambda p: p.name.lower()):
        if entry.name.startswith("."):
            continue
        kind = "folder" if entry.is_dir() else "file"
        size_kb = round(entry.stat().st_size / 1024, 1) if entry.is_file() else None
        items.append({"name": entry.name, "type": kind, "size_kb": size_kb})
        if len(items) >= 80:
            break
    return {"directory": str(target), "count": len(items), "items": items}


def organize_folder(folder_path: str = "~/Downloads", dry_run: bool = False) -> dict[str, Any]:
    target = resolve_safe_user_path(folder_path)
    if not target.exists() or not target.is_dir():
        return {"error": f"Directory not found: {target}"}

    moved: list[str] = []
    skipped: list[str] = []

    for entry in list(target.iterdir()):
        if entry.name.startswith(".") or not entry.is_file():
            continue
        category = _category_for(entry.suffix)
        dest_dir = target / category
        dest_path = dest_dir / entry.name

        if dest_path.exists():
            skipped.append(f"{entry.name} (already exists in {category}/)")
            continue

        if not dry_run:
            dest_dir.mkdir(exist_ok=True)
            shutil.move(str(entry), str(dest_path))
        moved.append(f"{entry.name} -> {category}/")

    return {
        "directory": str(target),
        "dry_run": dry_run,
        "moved_count": len(moved),
        "skipped_count": len(skipped),
        "moved_sample": moved[:20],
        "skipped": skipped[:10],
    }


async def move_files(
    sources: list[str],
    destination_folder: str,
    *,
    gate: ConfirmationGate,
    emit: EmitFn,
) -> dict[str, Any]:
    dest_dir = resolve_safe_user_path(destination_folder)
    dest_dir.mkdir(parents=True, exist_ok=True)

    resolved_sources = [resolve_safe_user_path(s) for s in sources]
    collisions = [str(dest_dir / s.name) for s in resolved_sources if (dest_dir / s.name).exists()]

    if collisions:
        approved = await gate.request(
            emit,
            title="Overwrite Existing Files?",
            summary=f"Moving files to {dest_dir} would overwrite {len(collisions)} existing file(s).",
            targets=collisions,
            risk_note="Existing files at the destination will be replaced.",
        )
        if not approved:
            return {"cancelled": True, "reason": "User declined overwrite."}

    moved = []
    for src in resolved_sources:
        if not src.exists():
            continue
        dst = dest_dir / src.name
        if dst.exists() and dst.is_file():
            dst.unlink()
        shutil.move(str(src), str(dst))
        moved.append(str(dst))

    return {"moved_count": len(moved), "destination": str(dest_dir), "moved": moved}


def _move_to_macos_trash(path: Path) -> None:
    escaped = str(path).replace('"', '\\"')
    script = f'tell application "Finder" to delete POSIX file "{escaped}"'
    res = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=15)
    if res.returncode != 0:
        raise RuntimeError(res.stderr.strip() or f"Finder failed to trash {path}")


async def trash_files(
    paths: list[str],
    *,
    gate: ConfirmationGate,
    emit: EmitFn,
) -> dict[str, Any]:
    resolved = [resolve_safe_user_path(p) for p in paths]
    existing = [p for p in resolved if p.exists()]
    if not existing:
        return {"error": "None of the specified paths exist."}

    approved = await gate.request(
        emit,
        title=f"Move {len(existing)} Item(s) to Trash?",
        summary="Daisy requires your explicit confirmation before moving files to Trash.",
        targets=[str(p) for p in existing],
        risk_note="Items will be moved safely to macOS Trash (recoverable), never permanently deleted.",
    )
    if not approved:
        return {"cancelled": True, "reason": "User declined Trash action."}

    trashed = []
    errors = []
    for p in existing:
        try:
            _move_to_macos_trash(p)
            trashed.append(str(p))
        except Exception as exc:
            errors.append(f"{p}: {exc}")

    return {"trashed_count": len(trashed), "trashed": trashed, "errors": errors}


def _default_search_roots(extra_roots: list[str] | None = None) -> list[Path]:
    roots = [
        Path.home() / "Documents",
        Path.home() / "Downloads",
        Path.home() / "Desktop",
    ]
    for r in extra_roots or []:
        p = Path(r).expanduser()
        if p.exists() and p.is_dir() and p not in roots:
            roots.append(p)
    return [r for r in roots if r.exists()]


def _score_filename(query: str, path: Path) -> float:
    q = query.lower().strip()
    name = path.name.lower()
    stem = path.stem.lower()
    if not q:
        return 0.0
    if q == name or q == stem:
        return 100.0

    score = 0.0
    if q in name:
        score += 65.0
    tokens = [t for t in q.replace("_", " ").replace("-", " ").split() if len(t) >= 2]
    if tokens:
        matched = sum(1 for t in tokens if t in name)
        score += (matched / len(tokens)) * 50.0
        # Penalize if zero tokens match directly
        if matched == 0:
            ratio = difflib.SequenceMatcher(None, q, stem).ratio()
            score += ratio * 25.0
    else:
        score += difflib.SequenceMatcher(None, q, stem).ratio() * 40.0

    if "pdf" in q and path.suffix.lower() == ".pdf":
        score += 12.0
    elif path.suffix.lower() == ".pdf":
        score += 4.0
    return score


def find_and_open_local_file(
    query: str,
    app_name: str | None = None,
    extra_roots: list[str] | None = None,
) -> dict[str, Any]:
    """Search locally across Documents, Downloads, Desktop & Second Brain folders and open in Preview / default app."""
    clean_query = (query or "").strip()
    if not clean_query:
        return {"ok": False, "error": "Please provide a filename or topic to search locally."}

    roots = _default_search_roots(extra_roots)
    candidates: set[Path] = set()

    # 1. Fast Spotlight mdfind across allowed user directories
    tokens = [t for t in clean_query.replace('"', "").split() if len(t) >= 2]
    md_query = " ".join(tokens[:4]) if tokens else clean_query
    for root in roots:
        try:
            res = subprocess.run(
                ["mdfind", "-onlyin", str(root), "-name", md_query],
                capture_output=True,
                text=True,
                timeout=4,
            )
            for line in res.stdout.splitlines():
                p = Path(line.strip())
                if p.exists() and p.is_file():
                    candidates.add(p)
        except Exception:
            pass

    # 2. Local directory walk (depth <= 4) so non-Spotlight or newly added files are always found
    skip_dirs = {".git", ".venv", "node_modules", "__pycache__", ".Trash"}
    for root in roots:
        root_depth = len(root.parts)
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = [d for d in dirnames if not d.startswith(".") and d not in skip_dirs]
            if len(Path(dirpath).parts) - root_depth >= 4:
                dirnames[:] = []
            for fn in filenames:
                if fn.startswith("."):
                    continue
                p = Path(dirpath) / fn
                if _score_filename(clean_query, p) >= 22.0:
                    candidates.add(p)

    scored = sorted(
        ((_score_filename(clean_query, p), p) for p in candidates),
        key=lambda item: item[0],
        reverse=True,
    )
    scored = [(s, p) for s, p in scored if s >= 22.0]

    if not scored:
        return {
            "ok": False,
            "not_found": True,
            "query": clean_query,
            "searched_roots": [str(r) for r in roots],
            "message": f"No local file matching '{clean_query}' found in Documents, Downloads, Desktop, or Second Brain folders.",
        }

    best_score, best_path = scored[0]
    # Ensure safe path boundaries
    best_path = resolve_safe_user_path(str(best_path))

    # Ambiguous check only when two distinct files score nearly identically and < 75
    if len(scored) >= 2 and best_score < 75.0 and (best_score - scored[1][0]) < 3.0:
        return {
            "ok": False,
            "ambiguous": True,
            "matches": [str(p) for _, p in scored[:5]],
            "message": "Multiple matching files found; ask which one to open.",
        }

    ext = best_path.suffix.lower()
    used_app = app_name
    if ext == ".pdf" and not used_app:
        used_app = "Preview"

    cmd = ["open", "-a", used_app, str(best_path)] if used_app else ["open", str(best_path)]
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=8)
    if res.returncode != 0:
        return {"ok": False, "error": res.stderr.strip() or f"Failed to open {best_path}"}

    return {
        "ok": True,
        "opened_path": str(best_path),
        "filename": best_path.name,
        "app": used_app or "Default",
        "other_matches": [p.name for _, p in scored[1:4]],
    }
