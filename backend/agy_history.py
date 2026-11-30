"""Read Antigravity's local summary index and match workbench homes to their launch settings."""
from contextlib import closing
import hashlib
import json
from pathlib import Path
import sqlite3
from urllib.parse import unquote, urlsplit
from uuid import UUID

from session_history import _session_ref, _same_workspace, MAX_SESSION_ROWS


def scope_id(profile_id, base, protocol, model, workspace):
    identity = json.dumps([profile_id, base, protocol, model, str(workspace)])
    return hashlib.sha256(identity.encode()).hexdigest()


def original_settings(home, directory, profiles, models, base_for):
    manifest = home / "workbench-profile.json"
    if manifest.is_file() and not manifest.is_symlink():
        try:
            entry = json.loads(manifest.read_text())
            if scope_id(entry["profile_id"], base_for(entry["gateway"], entry["protocol"]), entry["protocol"],
                        entry["model"], entry["workspace"]) == home.name:
                return entry
        except (ValueError, TypeError, KeyError, OSError):
            ...
    # Older releases saved only the hash. Use an exact hash match, never guess a profile.
    for profile in profiles:
        for model in models.get(profile["id"], []):
            for protocol in ("openai", "genai"):
                if scope_id(profile["id"], base_for(profile["gateway"], protocol), protocol, model, directory) == home.name:
                    return dict(profile_id=profile["id"], model=model, gateway=profile["gateway"],
                                protocol=protocol, workspace=directory)
    return {}


def rows(root, system_home, profiles, models, base_for, workspace=None, warnings=None):
    homes = [(system_home, True)]
    if root.is_dir() and not root.is_symlink():
        homes.extend((h, False) for h in root.iterdir() if h.is_dir() and not h.is_symlink() and len(h.name) == 64)
    labels = {p["id"]: p["name"] for p in profiles}
    result = []
    for home, system in homes:
        data = home / ".gemini/antigravity-cli"
        db = data / "conversation_summaries.db"
        if not db.is_file() or db.resolve() != home.resolve() / ".gemini/antigravity-cli/conversation_summaries.db":
            continue
        try:
            with closing(sqlite3.connect(db.as_uri() + "?mode=ro", uri=True)) as connection:
                records = connection.execute("""
                    SELECT conversation_id, title, substr(preview,1,180), workspace_uris,
                           cast(strftime('%s', last_modified_time) as integer), status, not_fully_idle
                    FROM conversation_summaries ORDER BY last_modified_time DESC""").fetchall()
        except sqlite3.Error:
            if warnings is None:
                raise ValueError("无法读取 Antigravity 会话索引。") from None
            warnings.append("部分 Antigravity 历史索引无法读取。")
            continue
        for sid, title, preview, uris, modified, status, busy in records:
            try:
                if str(UUID(sid)) != sid:
                    continue
                locations = [urlsplit(uri) for uri in json.loads(uris or "[]") if isinstance(uri, str)]
            except (TypeError, ValueError):
                continue
            directory = next((unquote(uri.path) for uri in locations
                              if uri.scheme == "file" and uri.netloc in ("", "localhost")), "")
            settings = {} if system else original_settings(home, directory, profiles, models, base_for)
            directory = settings.get("workspace", directory)
            if workspace and not _same_workspace(directory, workspace):
                continue
            path = data / "conversations" / (sid + ".db")
            if not path.is_file() or path.is_symlink():
                continue
            profile_id = settings.get("profile_id", "global" if system else "")
            result.append(dict(id=sid, client="agy", history_ref=_session_ref("agy", path), _path=str(path),
                               title=title, preview=preview, workspace=directory, updated_at=modified or 0,
                               profile_id=profile_id, profile_name="系统 CLI" if system else labels.get(profile_id, ""),
                               gateway=settings.get("gateway", ""), model=settings.get("model", ""),
                               agy_protocol=settings.get("protocol", ""), agy_idle=(status or "").endswith("_IDLE") and not busy,
                               scope="global" if system else "workbench"))
    return sorted(result, key=lambda row: row["updated_at"], reverse=True)[:MAX_SESSION_ROWS]
