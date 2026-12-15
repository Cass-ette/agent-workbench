"""A chat owns its uploads. Only opaque, completed IDs cross the Android send API."""
import base64
import os
from pathlib import Path
import re
import shlex
import stat
import uuid


class ChatUploads:
    def __init__(self, vm=False, home=None):
        self.vm = vm
        self.home = Path(home or Path.home())
        self.pending = {}

    def cancel(self, key):
        entry = self.pending.pop(key, None)
        if entry:
            entry["path"].unlink(missing_ok=True)
            try:
                entry["path"].parent.rmdir()
            except OSError:
                return

    def receive(self, payload):
        key = payload.get("upload_id")
        if not isinstance(key, str) or str(uuid.UUID(key)) != key:
            raise ValueError("附件标识无效")
        if payload.get("op") == "attachment-cancel":
            self.cancel(key)
            return {"cancelled": True}
        size, offset, encoded = (payload.get(k) for k in ("size", "offset", "data"))
        if not (type(size) is int and 0 < size <= 20 * 1024 * 1024 and type(offset) is int
                and offset >= 0 and isinstance(encoded, str)):
            raise ValueError("附件参数无效或超过 20 MB")
        data = base64.b64decode(encoded, validate=True)
        if not 0 < len(data) <= 131072 or offset + len(data) > size:
            raise ValueError("附件分段无效")
        if key not in self.pending:
            if offset or len(self.pending) >= 8:
                raise ValueError("请重新选择附件，单次最多 8 个")
            name = re.sub(r"[^\w. -]", "_", Path(str(payload.get("name") or "")).name).strip(" .")
            if not name or len(name.encode()) > 210:
                raise ValueError("附件名为空或过长")
            root = self.home / ".local/share/agent-workbench/attachments"
            root.mkdir(parents=True, exist_ok=True, mode=0o700)
            if root.resolve() != root:
                raise ValueError("附件目录无效")
            # Do not let the Android client choose even the upload directory.
            directory = root / uuid.uuid4().hex
            directory.mkdir(mode=0o700)
            self.pending[key] = dict(path=directory / name, size=size, received=0)
        entry = self.pending[key]
        if entry["received"] != offset or entry["size"] != size:
            raise ValueError("附件传输顺序错误")
        path = entry["path"]
        flags = os.O_WRONLY | os.O_NOFOLLOW | os.O_NONBLOCK | (os.O_APPEND if offset else os.O_CREAT | os.O_EXCL)
        with os.fdopen(os.open(path, flags, 0o600), "ab") as stream:
            meta = os.fstat(stream.fileno())
            if not stat.S_ISREG(meta.st_mode) or meta.st_size != offset or path.resolve() != path:
                raise ValueError("附件已变化")
            stream.write(data)
        entry["received"] += len(data)
        if entry["received"] == size:
            target = path
            if self.vm:
                # The guest mounts only /projects. Transfer privately instead of
                # putting user screenshots or documents in the Git checkout.
                from linux_vm import LinuxVM
                target = Path("/root/.local/share/agent-workbench/attachments") / path.parent.name / path.name
                command = ("umask 077; mkdir -p " + shlex.quote(str(target.parent.parent)) +
                           " && mkdir " + shlex.quote(str(target.parent)) + " && cat > " + shlex.quote(str(target)))
                with path.open("rb") as source:
                    LinuxVM(self.home).ssh(command, stdin=source, capture_output=True, check=True, timeout=45)
                path.unlink()
                path.parent.rmdir()
            entry["target"] = str(target)
        return dict(received=entry["received"], complete="target" in entry)

    def resolve(self, ids):
        if not isinstance(ids, list) or len(ids) > 8 or not all(isinstance(key, str) for key in ids) or len(set(ids)) != len(ids):
            raise ValueError("附件标识无效")
        result = []
        for key in ids:
            target = self.pending.get(key, {}).get("target")
            if not target:
                raise ValueError("附件不存在或尚未传输完成")
            image = Path(target).suffix.lower() in (".png", ".jpg", ".jpeg", ".webp")
            result.append(dict(path=target, kind="image" if image else "file"))
        return result
