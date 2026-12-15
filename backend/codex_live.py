"""A private Codex app-server for one local Mac terminal and its conversation pane."""
import base64
import hashlib
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import time

# queue/add and queue/list can echo up to 20 MiB of local images as data URLs.
MAX_QUEUE_PACKET = 32 * 1024 * 1024


def address(root, launcher):
    return root / "run" / f"codex-{launcher}.sock"


def _peer(sock, path, timeout=3):
    sock.settimeout(timeout)
    sock.connect(str(path))
    # Darwin sys/un.h: SOL_LOCAL, LOCAL_PEERPID.
    return sock.getsockopt(0, 2)


def _stop(process):
    if process is None or process.poll() is not None:
        return
    process.terminate()
    try:
        process.wait(timeout=1)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait()


def launch(root, command, environment, workspace):
    """Return None only before launching a TUI. Never replay a failed resume."""
    if sys.platform != "darwin" or not os.isatty(0) or "--no-daemon" not in command:
        return None
    path = address(root, os.getpid())
    home = Path(environment.get("CODEX_HOME", "")).resolve()
    if not home.is_relative_to(root.resolve() / "codex"):
        return None
    # Codex treats custom endpoints as remote. Only its local address honors
    # explicit sandbox and approval changes on resume/fork. Never share or
    # displace a listener already running in this isolated profile.
    restoring = any(action in command[1:] for action in ("resume", "fork"))
    listener = home / "app-server-control/app-server-control.sock" if restoring else path
    try:
        if restoring and (listener.parent.is_symlink() or os.path.lexists(listener)):
            return None
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        directory = path.parent.lstat()
        if (path.parent.is_symlink() or directory.st_uid != os.getuid()
                or directory.st_mode & 0o077 or os.path.lexists(path)):
            return None
        # A wrapper can spawn a detached server with a different owner PID.
        with open(command[0], "rb") as cli:
            if cli.read(2) == b"#!":
                return None
        help_text = subprocess.check_output([command[0], "--help"], env=environment, cwd=workspace,
                                            stderr=subprocess.DEVNULL, timeout=2)
        if b"--remote" not in help_text or b"unix://" not in help_text:
            return None
    except (OSError, subprocess.SubprocessError):
        return None

    url = "unix://" if restoring else "unix://" + str(path)
    server_args = [command[0], "app-server", "--listen", url]
    for i, arg in enumerate(command[:-1]):
        if arg == "-c":
            server_args.extend(("-c", command[i + 1]))
    tui_args = [command[0], "--remote", url, *command[1:]]
    tui_args.remove("--no-daemon")
    server = tui = None
    owned = False
    previous = {}

    def shutdown(signum, _frame):
        raise SystemExit(128 + signum)

    try:
        for sig in (signal.SIGHUP, signal.SIGTERM):
            previous[sig] = signal.signal(sig, shutdown)
        try:
            server = subprocess.Popen(server_args, env=environment, cwd=workspace,
                                      stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                      stderr=subprocess.DEVNULL)
            deadline = time.monotonic() + 3
            while not listener.is_socket():
                if server.poll() is not None or time.monotonic() > deadline:
                    return None
                time.sleep(.015)
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as probe:
                if _peer(probe, listener.resolve(strict=True)) != server.pid:
                    return None
            if restoring:
                path.symlink_to(listener.resolve(strict=True))
            owned = True
        except OSError:
            return None
        tui = subprocess.Popen(tui_args, env=environment, cwd=workspace)
        previous[signal.SIGINT] = signal.signal(signal.SIGINT, signal.SIG_IGN)
        return tui.wait()
    finally:
        for sig in previous:
            signal.signal(sig, signal.SIG_IGN)
        _stop(tui)
        _stop(server)
        if owned and path.is_symlink():
            path.unlink(missing_ok=True)
        for sig, handler in previous.items():
            signal.signal(sig, handler)


class LocalQueue:
    """Plain WebSocket over the CLI's Unix socket. No TCP or global daemon."""
    def __init__(self, sock, reader):
        self.sock = sock
        self.reader = reader
        self.deadline = time.monotonic() + 6
        key = base64.b64encode(os.urandom(16))
        sock.sendall(b"GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
                     b"Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
                     b"Sec-WebSocket-Key: " + key + b"\r\n\r\n")
        digest = hashlib.sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest()
        if not reader.readline(256).startswith(b"HTTP/1.1 101 "):
            raise ValueError()
        headers = {}
        for _ in range(32):
            line = reader.readline(1024)
            if line == b"\r\n":
                break
            name, value = line.split(b":", 1)
            headers[name.lower()] = value.strip()
        else:
            raise ValueError()
        if headers.get(b"sec-websocket-accept") != base64.b64encode(digest):
            raise ValueError()

    def write(self, payload, opcode=1):
        mask = os.urandom(4)
        size = len(payload)
        length = (bytes([128 + size]) if size < 126 else b"\xfe" + size.to_bytes(2, "big")
                  if size <= 65535 else b"\xff" + size.to_bytes(8, "big"))
        self.sock.sendall(bytes([128 + opcode]) + length + mask
                          + bytes(c ^ mask[i % 4] for i, c in enumerate(payload)))

    def read(self, size):
        remaining = self.deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError()
        self.sock.settimeout(remaining)
        data = self.reader.read(size)
        if len(data) != size:
            raise EOFError()
        return data

    def receive(self):
        message = bytearray()
        started = False
        while True:
            flags, size = self.read(2)
            if flags & 0x70 or size & 128:
                raise ValueError()
            if size >= 126:
                size = int.from_bytes(self.read(2 if size == 126 else 8), "big")
            if size + len(message) > MAX_QUEUE_PACKET:
                raise ValueError()
            payload = self.read(size)
            if flags == 0x89 and size <= 125:
                self.write(payload, opcode=10)
                continue
            if flags == 0x8a:
                continue
            if flags & 15 != (0 if started else 1):
                raise ValueError()
            message.extend(payload)
            if flags & 128:
                return json.loads(message)
            started = True


def submit(endpoint, send, *, timeout=3):
    path, server_pid = endpoint
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock, sock.makefile("rb") as reader:
        # Recheck after connecting, before sending any message.
        if _peer(sock, path, timeout) != server_pid:
            raise RuntimeError("终端进程已变更，消息未发送。")
        queue = LocalQueue(sock, reader)
        queue.deadline = min(queue.deadline, time.monotonic() + 2 * timeout)
        return send(queue.write, queue.receive)


def _thread_status(target, timeout):
    """Read metadata only. Never subscribe, resume or decide."""
    thread = target["id"]

    def probe(write, receive):
        def call(seq, method, params):
            write(json.dumps(dict(id=seq, method=method, params=params)).encode())
            while True:
                reply = receive()
                if "method" not in reply and reply.get("id") == seq:
                    return reply["result"]

        info = call(1, "initialize", dict(clientInfo=dict(name="agent_workbench", version="1.0")))
        if not Path(target["path"]).is_relative_to(Path(info["codexHome"]).resolve() / "sessions"):
            return None
        write(b'{"method":"initialized","params":{}}')
        row = call(2, "thread/read", dict(threadId=thread, includeTurns=False))["thread"]
        return row["status"] if row["id"] == thread else None

    return submit(target["endpoint"], probe, timeout=timeout)


def verify_join(target):
    try:
        if (_thread_status(target, 1) or {}).get("type") in ("idle", "active"):
            return
    except (KeyError, TypeError, AttributeError, ValueError, OSError, RuntimeError, EOFError):
        pass
    raise RuntimeError("原终端未确认该会话已加载，未启动新进程。请回到原标签检查。")


def interaction(target):
    try:
        status = _thread_status(target, .15)
        if not status or status["type"] != "active":
            return None
        flags = status.get("activeFlags", [])
        if "waitingOnApproval" in flags:
            return "awaitingApproval"
        if "waitingOnUserInput" in flags:
            return "awaitingReply"
        return None

    except (KeyError, TypeError, AttributeError, ValueError, OSError, RuntimeError, EOFError):
        # The PTY and transcript remain usable on older CLIs and transient failures.
        return None
