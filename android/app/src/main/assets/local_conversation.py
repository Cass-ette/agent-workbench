"""Public messages from the single Codex writer belonging to an Android PTY."""
import hashlib
import json
import os
from pathlib import Path
import re
import stat
from uuid import UUID

PROC = Path("/proc")
TAIL = 2 * 1024 * 1024
LINE = 1024 * 1024
WRAPPERS = ("# AGENTS.md instructions", "<environment_context>", "<INSTRUCTIONS>",
            "<system-reminder>", "<skills_instructions>", "<turn_aborted>",
            "<subagent_notification>", "<permissions instructions>")


DOCUMENT_LIMIT = 256 * 1024
DOCUMENT_EXTENSIONS = (".md", ".mdx", ".markdown", ".txt", ".rst", ".csv")
PRIVATE_NAME = re.compile(r"secret|credential|password|passwd|auth\.|token|api[-_]?key|private[-_]?key|"
                          r"id_ed25519|id_rsa|access[-_]?key|密钥|密码|令牌|凭据|"
                          r"^(?:keys?|auth|login|cookies?|env|private)(?:\.|$)", re.I)


def preview_document(workspace, raw):
    """Read one UTF-8 document under the launch directory, never following links."""
    if (not isinstance(raw, str) or not raw or len(raw.encode()) > 4096 or raw.startswith("//")
            or "\\" in raw or re.search(r"[\x00-\x1f\x7f-\x9f]", raw)):
        raise ValueError("Invalid destination")
    root, path = Path(workspace), Path(raw)
    relative = path.relative_to(root) if path.is_absolute() else path
    if (not root.is_absolute() or root == Path("/") or root.resolve(strict=True) != root
            or relative.suffix.lower() not in DOCUMENT_EXTENSIONS
            or any(part.startswith(".") or PRIVATE_NAME.search(part) for part in relative.parts)):
        raise ValueError("Unavailable document")
    directory = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    parent = os.open(root, directory)
    try:
        for component in relative.parts[:-1]:
            child = os.open(component, directory, dir_fd=parent)
            os.close(parent)
            parent = child
        fd = os.open(relative.name, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=parent)
    finally:
        os.close(parent)
    try:
        meta = os.fstat(fd)
        if not stat.S_ISREG(meta.st_mode) or meta.st_nlink != 1 or meta.st_size > DOCUMENT_LIMIT:
            raise ValueError("Unsupported document")
        with os.fdopen(fd, "rb", closefd=False) as stream:
            data = stream.read(DOCUMENT_LIMIT + 1)
    finally:
        os.close(fd)
    text = data.decode("utf-8")
    if len(data) > DOCUMENT_LIMIT or re.search(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]", text):
        raise ValueError("Unsupported content")
    return dict(name=relative.name, text=text)


def _members(pid):
    # pty.fork creates a fresh session with the child as its leader. Filter by
    # kernel session ID before examining any file descriptors. Android kernels
    # do not consistently provide /proc/<pid>/task/<tid>/children.
    if os.getsid(pid) != pid:
        return
    for entry in PROC.iterdir():
        if not entry.name.isdecimal():
            continue
        try:
            if os.getsid(int(entry.name)) == pid:
                yield entry
        except (ProcessLookupError, PermissionError):
            continue


def _writer(pid, home):
    writers = set()
    for process in _members(pid):
        try:
            if not re.fullmatch(r"codex(?:-[\w.-]+)?", (process / "comm").read_text().strip()):
                continue
            for fd in (process / "fd").iterdir():
                try:
                    path = Path(os.readlink(fd))
                    if not path.name.startswith("rollout-") or path.suffix != ".jsonl":
                        continue
                    if not path.is_relative_to(home / "sessions") or path.resolve(strict=True) != path:
                        continue
                    info = (process / "fdinfo" / fd.name).read_text()
                    flags = re.search(r"^flags:\s*([0-7]+)$", info, re.M)
                    if not flags or (int(flags[1], 8) & os.O_ACCMODE) not in (os.O_WRONLY, os.O_RDWR):
                        continue
                    meta = fd.stat()
                    if stat.S_ISREG(meta.st_mode):
                        writers.add((process.name, path, meta.st_dev, meta.st_ino))
                except FileNotFoundError:
                    continue  # The process closed this descriptor.
        except FileNotFoundError:
            continue
    if len(writers) != 1:
        raise ValueError("Unverified terminal")
    return writers.pop()


def _visible(item):
    return (isinstance(item, dict) and not item.get("hidden") and not item.get("is_hidden")
            and item.get("visibility") != "hidden" and item.get("channel") != "analysis"
            and item.get("recipient") in (None, "all"))


def _message(kind, payload):
    if kind == "response_item" and payload.get("type") in (None, "message"):
        item = payload.get("message") if isinstance(payload.get("message"), dict) else payload
        role = item.get("role")
    elif kind == "event_msg" and payload.get("type") in ("item_completed", "user_message", "agent_message"):
        item = payload.get("item", payload)
        name = item.get("type") if isinstance(item, dict) else None
        if name in ("UserMessage", "userMessage", "user_message"):
            role = "user"
        elif name in ("AgentMessage", "agentMessage", "agent_message"):
            role = "assistant"
        else:
            return
    else:
        return
    if role not in ("user", "assistant") or not _visible(item):
        return
    text = item.get("content", item.get("message"))
    if isinstance(text, list):
        text = "\n".join(part["text"] for part in text if _visible(part) and
                         part.get("type") in ("text", "Text", "input_text", "output_text")
                         and isinstance(part.get("text"), str))
    if isinstance(text, str) and text.strip() and not (role == "user" and text.lstrip().startswith(WRAPPERS)):
        return {"role": role, "text": text}


def _project(data, truncated):
    phase, active, previous = "unknown", None, None
    messages = []
    for line in data.split(b"\n")[:-1]:  # The last record may be a partial UTF-8 write.
        if len(line) > LINE:
            truncated = True
            continue
        row = json.loads(line)
        if not _visible(row) or not _visible(row.get("payload")):
            continue
        kind, payload = row.get("type"), row["payload"]
        if kind == "session_meta":
            raise ValueError("Session changed")
        if kind == "event_msg":
            event, turn = payload.get("type"), payload.get("turn_id")
            if event in ("task_started", "turn_started"):
                phase, active, previous = "working", turn, None
            elif active and turn and turn != active:
                continue
            elif event in ("task_complete", "turn_complete"):
                phase, previous = "failed" if isinstance(payload.get("error"), dict) else "completed", None
            elif event == "turn_aborted":
                phase = "interrupted"
            elif event == "turn_failed":
                phase = "failed"
            elif event == "thread_rolled_back":
                count = payload.get("num_turns")
                if type(count) is int and count > 0:
                    while count and messages:
                        if messages.pop()["role"] == "user":
                            count -= 1
                    phase, active, previous = "unknown", None, None
        message = _message(kind, payload)
        if not message:
            continue
        raw = message["text"].encode()
        if len(raw) > 16384:
            message["text"] = raw[:16381].decode(errors="ignore") + "…"
            truncated = True
        if previous and previous != kind and messages and message == messages[-1]:
            previous = None
            continue
        previous = kind
        messages.append(message)
        if len(messages) > 64:
            messages.pop(0)
            truncated = True
    remaining = 48 * 1024
    for index in range(len(messages) - 1, -1, -1):
        remaining -= len(messages[index]["text"].encode())
        if remaining < 0:
            messages = messages[index + 1:]
            truncated = True
            break
    return dict(phase=phase, messages=messages, truncated=truncated)


def snapshot(session, if_revision=None):
    unavailable = dict(session_id=session.id, available=False, can_send=False)
    if session.exit_code is not None:
        return unavailable
    try:
        home = session.conversation["home"]
        writer = _writer(session.pid, home)
        _, path, device, inode = writer
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
            meta = os.fstat(stream.fileno())
            if (meta.st_dev, meta.st_ino) != (device, inode) or not stat.S_ISREG(meta.st_mode):
                return unavailable
            first = stream.readline(LINE + 1)
            if len(first) > LINE or not first.endswith(b"\n"):
                return unavailable
            header = json.loads(first)
            info = header["payload"]
            thread = str(UUID(info["id"]))
            if (header["type"] != "session_meta" or not path.name.endswith("-" + thread + ".jsonl")
                    or Path(info["cwd"]).resolve() != session.conversation["workspace"]
                    or isinstance(info.get("source"), dict) and "subagent" in info["source"]):
                return unavailable
            truncated = meta.st_size - len(first) > TAIL
            if truncated:
                stream.seek(-TAIL, os.SEEK_END)
                stream.readline(TAIL)
            data = stream.read(TAIL)
        if writer != _writer(session.pid, home) or session.exit_code is not None:
            return unavailable
        revision = hashlib.sha256(session.id.encode() + thread.encode() + data).hexdigest()
        page = dict(session_id=session.id, available=True, can_send=False, revision=revision)
        if if_revision == revision:
            return dict(page, unchanged=True)
        return dict(page, **_project(data, truncated))
    except (OSError, ValueError, KeyError, TypeError, AttributeError, RecursionError, RuntimeError):
        # Restricted procfs, a closed tab, ambiguous writers and stale files
        # all leave the original PTY available, without guessing a history row.
        return unavailable
