"""One graphical conversation over stdio. The CLI owns history, tools and auth.

Only snapshots leave this process. UI actions are deliberately *not* arbitrary
JSON-RPC, including for a mobile controller connected over the desktop bridge.
"""
import json
import os
import queue
import signal
import subprocess
import sys
import threading
import time
import uuid


def launch_spec(command, workspace):
    """Translate a NEW terminal launch, preserving profile overrides and permissions."""
    args = [command[0], "app-server", "--listen", "stdio://"]
    params = dict(cwd=str(workspace), ephemeral=False, approvalsReviewer="user")
    flags = iter(command[1:])
    network = None
    for flag in flags:
        if flag in ("--no-daemon", "--no-alt-screen"):
            continue
        if flag == "--dangerously-bypass-approvals-and-sandbox":
            params.update(sandbox="danger-full-access", approvalPolicy="never")
            continue
        if flag not in ("-c", "--model", "--cd", "--sandbox", "--ask-for-approval"):
            raise ValueError("图形对话不支持此启动方式。")
        value = next(flags, None)
        if not isinstance(value, str) or not value:
            raise ValueError("启动参数不完整。")
        if flag == "-c":
            args += [flag, value]
            if value.startswith("sandbox_workspace_write.network_access="):
                network = value.endswith("=true")
        elif flag == "--cd":
            if os.path.realpath(value) != os.path.realpath(workspace):
                raise ValueError("项目目录不一致。")
        else:
            key = {"--model": "model", "--sandbox": "sandbox", "--ask-for-approval": "approvalPolicy"}[flag]
            params[key] = value
    if (params.get("sandbox") not in ("workspace-write", "danger-full-access")
            or params.get("approvalPolicy") not in ("on-request", "never")):
        raise ValueError("未指定受支持的启动权限。")
    return args, params, network


def clipped(text, limit):
    return text if len(text) <= limit else text[:limit] + "\n…（内容过长，仅展示部分）"


class Conversation:
    """Versioned, bounded view of a single harness thread."""
    def __init__(self):
        self.state = dict(messages=[], phase="starting", turn_id="", error="", activities=[],
                          diff="", model="", thread_id="", last_input_id="", closed=False)
        self.accepted = set()
        self.revision = 0

    def snapshot(self):
        self.revision += 1
        return dict(self.state, revision=str(self.revision))

    def activity(self, label):
        rows = self.state["activities"]
        rows.append(clipped(label, 320))
        del rows[:-40]

    def message(self, role, text):
        row = dict(role=role, text=text)
        self.state["messages"].append(row)
        del self.state["messages"][:-64]
        return row

    def trim(self):
        # Also bound the ASCII-escaped copy sent over the SSH bridge.
        rows = self.state["messages"]
        size = 0
        for i in range(len(rows)-1, -1, -1):
            size += len(rows[i]["text"])
            if size > 96000:
                del rows[:i+1]
                break

    def fail(self, message):
        self.state.update(phase="failed", closed=True, error=message, turn_id="")
        self.state.pop("approval", None)


class CodexChat(Conversation):
    def __init__(self, write, params, network):
        super().__init__()
        self.write = write
        self.params = params
        self.network = network
        self.seq = 0
        self.pending = {}
        self.items = {}
        self.changes = {}
        self.approvals = {}
        self.early = []

    def call(self, method, **params):
        self.seq += 1
        self.pending[self.seq] = method
        self.write(dict(id=self.seq, method=method, params=params))

    def start(self):
        self.call("initialize", clientInfo=dict(name="agent_workbench", title="Agent Workbench", version="1.0"))

    def action(self, request):
        """Accept a single action against the current turn. No retries on ambiguous sends."""
        state = self.state
        action = request.get("action")
        if state["closed"] or action == "state":
            return
        if action == "send":
            text, key = request.get("text"), request.get("input_id")
            try:
                identity = uuid.UUID(str(key))
            except ValueError:
                raise ValueError("无效消息标识。") from None
            if identity in self.accepted:
                return
            if not isinstance(text, str) or not text.strip() or len(text.encode()) > 16384:
                raise ValueError("请输入消息，单次最多 16 KiB。")
            if not state["thread_id"] or state["phase"] not in ("idle", "failed", "interrupted"):
                raise ValueError("请等待当前操作结束。")
            self.accepted.add(identity)
            self.items.clear()
            self.changes.clear()
            self.message("user", text)
            state.update(phase="working", last_input_id=key, diff="", activities=[], error="")
            self.call("turn/start", threadId=state["thread_id"], input=[dict(type="text", text=text)])
        elif action == "stop":
            turn = state["turn_id"]
            if not turn or request.get("turn_id") != turn or "turn/interrupt" in self.pending.values():
                raise ValueError("当前轮次已变化或正在停止。")
            self.call("turn/interrupt", threadId=state["thread_id"], turnId=turn)
            for token in list(self.approvals):
                self.decide(token, False)
        elif action == "decision":
            key = request.get("request_id")
            if (not key or state.get("approval", {}).get("id") != key
                    or type(request.get("allow")) is not bool):
                raise ValueError("此审批已失效。")
            self.decide(key, request["allow"])
        else:
            raise ValueError("未支持的对话操作。")

    def response(self, method, result):
        state = self.state
        if method == "initialize":
            self.write(dict(method="initialized", params={}))
            self.call("thread/start", **self.params)
        elif method == "thread/start":
            sandbox = result["sandbox"]
            kind = {"workspace-write": "workspaceWrite", "danger-full-access": "dangerFullAccess"}
            if (sandbox.get("type") != kind[self.params["sandbox"]]
                    or (sandbox["type"] == "workspaceWrite" and self.network is not None
                        and sandbox.get("networkAccess") is not self.network)
                    or result.get("approvalPolicy") != self.params["approvalPolicy"]
                    or result.get("approvalsReviewer", "user") != "user"):
                self.fail("Codex 返回的权限与所选设置不一致，已停止。")
                return
            state.update(thread_id=result["thread"]["id"], model=result["model"], phase="idle")
        elif method == "turn/start":
            state.update(turn_id=result["turn"]["id"])
            early, self.early = self.early, []
            for event in early:
                self.receive(event)

    def show_next(self):
        if self.approvals:
            _, approval = next(iter(self.approvals.values()))
            self.state.update(phase="approval", approval=approval)
        else:
            self.state.pop("approval", None)
            self.state["phase"] = "working"

    def decide(self, token, allow):
        server_id, _ = self.approvals.pop(token)
        self.write(dict(id=server_id, result=dict(decision="accept" if allow else "decline")))
        self.activity("已允许本次操作" if allow else "已拒绝本次操作")
        self.show_next()

    def server_request(self, method, server_id, p, current):
        command = ""
        reason = p.get("reason") or ""
        if method == "item/commandExecution/requestApproval":
            command = p.get("command") or ""
            if p.get("cwd"):
                reason = "目录 " + p["cwd"] + "\n" + reason
            if p.get("networkApprovalContext"):
                reason = "网络访问 " + json.dumps(p["networkApprovalContext"], ensure_ascii=False) + "\n" + reason
        elif method == "item/fileChange/requestApproval":
            paths = self.changes.get(p.get("itemId"), "")
            if paths or p.get("grantRoot"):
                command = "修改文件\n" + paths
                if p.get("grantRoot"):
                    command += "\n授权目录 " + p["grantRoot"]
        else:
            self.write(dict(id=server_id, error=dict(code=-32601, message="Unsupported workbench request")))
            if current:
                self.activity("此交互需在终端中处理，图形对话已拒绝")
            return
        # Never allow an incomplete, truncated, foreign or stale operation.
        if (not current or not command or len(command) + len(reason) > 16384
                or "turn/interrupt" in self.pending.values() or len(self.approvals) >= 16):
            self.write(dict(id=server_id, result=dict(decision="decline")))
            if current:
                self.activity("操作信息不完整或请求已失效，已拒绝")
            return
        token = str(uuid.uuid4())
        self.approvals[token] = (server_id, dict(id=token, command=command, reason=reason.strip()))
        self.show_next()

    def item(self, kind, item):
        key = item["id"]
        started = kind == "item/started"
        name = item["type"]
        if name == "agentMessage":
            if not started:
                self.reply(key, item["text"], final=True)
        elif name == "fileChange":
            paths = "\n".join(change["path"] for change in item["changes"])
            if started:
                self.changes[key] = paths
            else:
                self.changes.pop(key, None)
            self.activity(("准备修改 " if started else "文件操作 ") + paths)
        elif name == "commandExecution":
            if started:
                self.activity("执行命令 " + item.get("command", ""))
            elif item.get("status") in ("failed", "declined"):
                self.activity("命令未完成")
        elif started and name in ("mcpToolCall", "webSearch", "collabAgentToolCall"):
            self.activity({"mcpToolCall": "调用工具 ", "webSearch": "搜索 ", "collabAgentToolCall": "协作 "}[name]
                          + (item.get("tool") or item.get("query") or ""))

    def reply(self, key, text, final=False):
        if key not in self.items:
            self.items[key] = self.message("assistant", "")
        row = self.items[key]
        if row is not None:
            row["text"] = clipped(text if final else row["text"] + text, 64000)
        if final:
            self.items[key] = None

    def receive(self, packet):
        method = packet.get("method")
        state = self.state
        if not method:
            op = self.pending.pop(packet.get("id"), None)
            if not op:
                return False
            if "error" in packet:
                if op == "turn/interrupt":
                    if state["turn_id"]:
                        state["error"] = "未能停止，请检查本轮状态。"
                elif op == "turn/start":
                    self.early.clear()
                    state.update(phase="failed", error="未能开始本轮对话，请检查模型和登录状态。")
                else:
                    self.fail("无法启动图形对话，请检查 Codex CLI 版本和配置。")
            else:
                self.response(op, packet["result"])
            return True
        p = packet.get("params") or {}
        active = bool(state["thread_id"] and p.get("threadId") == state["thread_id"]
                      and state["phase"] in ("working", "approval"))
        # Notifications may beat the acknowledgement. Replay only after binding the exact turn.
        if active and not state["turn_id"] and "turn/start" in self.pending.values():
            if len(self.early) >= 256:
                self.fail("无法确认当前轮次，已结束连接。")
            else:
                self.early.append(packet)
            return False
        turn = p.get("turn") or {}
        current = active and state["turn_id"] == (turn.get("id") or p.get("turnId"))
        if "id" in packet:
            self.server_request(method, packet["id"], p, current)
        elif active and method == "serverRequest/resolved":
            for key, (server_id, _) in list(self.approvals.items()):
                if server_id == p.get("requestId"):
                    del self.approvals[key]
                    self.show_next()
        elif not current:
            return False
        elif method == "turn/completed":
            phase = {"completed": "idle", "interrupted": "interrupted"}.get(turn["status"], "failed")
            state.update(phase=phase, turn_id="", error="")
            state.pop("approval", None)
            self.approvals.clear()
            self.changes.clear()
            self.items.clear()
            if phase == "failed":
                state["error"] = "本轮失败，请检查网络、登录状态和模型可用性。"
        elif method == "turn/diff/updated":
            state["diff"] = clipped(p["diff"], 32000)
        elif method == "item/agentMessage/delta":
            self.reply(p["itemId"], p["delta"])
        elif method in ("item/started", "item/completed"):
            self.item(method, p["item"])
        else:
            return False
        return True


def _read(fd, source, inbox):
    # Raw reads avoid a buffered stdin lock during interpreter shutdown.
    buffer = bytearray()
    try:
        while True:
            data = os.read(fd, 65536)
            if not data:
                break
            buffer.extend(data)
            lines = buffer.split(b"\n")
            buffer = lines.pop()
            if len(buffer) > (16 * 1024 * 1024 if source == "cli" else 128 * 1024):
                break
            for line in lines:
                if line.strip():
                    inbox.put((source, json.loads(line)))
    except (OSError, ValueError, RecursionError):
        pass
    finally:
        inbox.put((source, None))


def _emit(chat):
    chat.trim()
    data = json.dumps(chat.snapshot(), ensure_ascii=False, separators=(",", ":"))
    sys.stdout.buffer.write(data.encode("utf-8") + b"\n")
    sys.stdout.buffer.flush()


def _serve(chat, process):
    inbox = queue.Queue(maxsize=128)
    for source, fd in (("ui", sys.stdin.fileno()), ("cli", process.stdout.fileno())):
        threading.Thread(target=_read, args=(fd, source, inbox), daemon=True).start()
    chat.start()
    _emit(chat)
    deadline = time.monotonic() + 60
    dirty = False
    last = 0
    while not chat.state["closed"]:
        now = time.monotonic()
        if (chat.state["phase"] == "starting" or "turn/start" in chat.pending.values()) and now > deadline:
            chat.fail("等待 Codex 确认超时，连接已结束。")
            break
        if dirty and now - last >= 0.08:
            _emit(chat)
            dirty, last = False, now
        try:
            source, value = inbox.get(timeout=max(0, last + 0.08 - now) if dirty else 1)
        except queue.Empty:
            continue
        if source == "ui":
            if value is None:
                return
            try:
                if not isinstance(value, dict):
                    raise ValueError("无效操作。")
                previous = chat.state["last_input_id"]
                chat.action(value)
                if previous != chat.state["last_input_id"]:
                    deadline = now + 60
            except ValueError:
                chat.state["error"] = "操作无效或已过期，请检查当前会话。"
            dirty, last = True, 0
        elif value is None:
            chat.fail("Codex 已退出，请检查 CLI 版本和启动配置。")
        elif chat.receive(value):
            dirty = True
            if chat.state["phase"] != "working":
                last = 0


def run(command, env, workspace):
    """Run in a dedicated helper, never start a listener or attach to another CLI."""
    args, params, network = launch_spec(command, workspace)
    process = None

    def write(packet):
        process.stdin.write(json.dumps(packet).encode() + b"\n")
        process.stdin.flush()

    def stop(*_):
        raise SystemExit(0)

    chat = CodexChat(write, params, network)
    previous = signal.signal(signal.SIGTERM, stop)
    try:
        process = subprocess.Popen(args, cwd=workspace, env=env, stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        _serve(chat, process)
    except (OSError, ValueError, TypeError, KeyError, AttributeError, subprocess.SubprocessError):
        chat.fail("图形对话连接失败，请检查 Codex CLI 版本和运行环境。")
    finally:
        signal.signal(signal.SIGTERM, previous)
        if process is not None:
            try:
                process.stdin.close()
            except OSError:
                pass
            try:
                process.wait(timeout=1)
            except subprocess.TimeoutExpired:
                process.terminate()
                try:
                    process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
            process.stdout.close()
    if chat.state["closed"]:
        try:
            _emit(chat)
        except OSError:
            pass
        return 1
    return 0
