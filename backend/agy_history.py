"""Read Antigravity's local summary index and match workbench homes to their launch settings."""
from contextlib import closing
import hashlib
import json
import os
import tempfile
from pathlib import Path
import sqlite3
from urllib.parse import unquote, urlsplit
from uuid import UUID, uuid4

from session_history import _session_ref, _same_workspace, MAX_SESSION_ROWS


def scope_id(profile_id, base, protocol, model, workspace):
    identity = json.dumps([profile_id, base, protocol, model, str(workspace)])
    return hashlib.sha256(identity.encode()).hexdigest()


def ensure_default_project(home):
    # agy can restore by conversation ID before its new-chat initialization
    # creates this registry entry. Use the native empty project definition.
    folder = home / ".gemini/config/projects"
    path = folder / "default-cli-project.json"
    if folder.resolve() != home.resolve() / ".gemini/config/projects" or path.is_symlink():
        raise ValueError("Antigravity 私有项目路径无效。")
    if path.is_file():
        return
    folder.mkdir(parents=True, mode=0o700, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=folder, prefix=".workbench-project-") as staged:
        staged.write(b'{"id":"default-cli-project","name":"CLI Project","projectResources":{}}\n')
        staged.flush()
        try:
            os.link(staged.name, path)
        except FileExistsError:
            if path.is_symlink() or not path.is_file():
                raise ValueError("Antigravity 默认项目路径无效。") from None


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
            path = data.resolve() / "conversations" / (sid + ".db")
            if not path.is_file() or path.resolve() != path:
                continue
            profile_id = settings.get("profile_id", "global" if system else "")
            result.append(dict(id=sid, client="agy", history_ref=_session_ref("agy", path), _path=str(path),
                               title=title, preview=preview, workspace=directory, updated_at=modified or 0,
                               profile_id=profile_id, profile_name="系统 CLI" if system else labels.get(profile_id, ""),
                               gateway=settings.get("gateway", ""), model=settings.get("model", ""),
                               agy_protocol=settings.get("protocol", ""), agy_idle=(status or "").endswith("_IDLE") and not busy,
                               scope="global" if system else "workbench"))
    return sorted(result, key=lambda row: row["updated_at"], reverse=True)[:MAX_SESSION_ROWS]


def fork_conversation(source, target_home):
    """Snapshot one trajectory, then publish it under a fresh conversation ID."""
    source_path = Path(source["_path"])
    if not source["agy_idle"]:
        raise ValueError("原 Antigravity 对话仍在运行，请等本轮结束再创建分支。")
    if source_path.is_symlink() or source_path.resolve() != source_path or not source_path.is_file():
        raise ValueError("原 Antigravity 会话文件已移动。")
    folder = target_home / ".gemini/antigravity-cli/conversations"
    if folder.resolve() != target_home.resolve() / ".gemini/antigravity-cli/conversations":
        raise ValueError("目标会话目录无效。")
    folder.mkdir(parents=True, mode=0o700, exist_ok=True)
    fork_id = str(uuid4())
    with tempfile.TemporaryDirectory(dir=folder, prefix=".fork-") as staging:
        snapshot = Path(staging) / "snapshot.db"
        try:
            with closing(sqlite3.connect(source_path.as_uri() + "?mode=ro", uri=True)) as original, \
                 closing(sqlite3.connect(snapshot)) as branch:
                original.backup(branch)
                branch.execute("PRAGMA journal_mode=DELETE")
                # Preserve historical step/trajectory IDs. Only the enclosing conversation
                # changes owner. agy reconstructs its summary from the new trajectory on resume.
                changed = branch.execute("UPDATE trajectory_meta SET cascade_id=? WHERE cascade_id=?",
                                         (fork_id, source["id"])).rowcount
                if changed != 1:
                    raise ValueError("无法确认原 Antigravity 对话的存储格式，未创建分支。")
                branch.commit()
        except sqlite3.Error as exc:
            raise ValueError("无法复制 Antigravity 会话数据库，未创建分支。") from exc
        snapshot.chmod(0o600)
        os.link(snapshot, folder / (fork_id + ".db"))
    return fork_id
