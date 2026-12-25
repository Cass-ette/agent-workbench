"""Authenticated desktop RPC over an existing SSH login, without exporting its token.

The terminal shown during login belongs to SSH. After authentication the same
connection carries framed requests; desktop PTYs never belong to this process.
"""
import base64
import fcntl
import json
import ipaddress
import os
import pty
import signal
import subprocess
import re
import shutil
import socket
import sys
import termios
import threading
import tty
import uuid

MAX_FRAME = 3 * 1024 * 1024
LAN_NETWORKS = tuple(ipaddress.ip_network(value) for value in
                     ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "fc00::/7"))


def is_lan_address(value):
    try:
        address = ipaddress.ip_address(value)
        return any(address.version == network.version and address in network for network in LAN_NETWORKS)
    except ValueError:
        return False


def verify_ssh_address(target, host, port, env=None):
    """Check a LAN candidate's pinned public host key without sending login credentials."""
    if target.get("platform") not in ("macos", "windows") or not target.get("user"):
        raise ValueError("请选择已配对的电脑")
    expected = target.get("host_key", "")
    parts = expected.split()
    if len(parts) != 2 or parts[0] != "ssh-ed25519":
        raise ValueError("电脑主机密钥格式无效")
    if (not isinstance(host, str) or not 1 <= len(host) <= 253 or
        not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:-]*", host) or
        type(port) is not int or not 1 <= port <= 65535):
        raise ValueError("电脑地址或端口无效")
    env = env or os.environ.copy()
    executable = shutil.which("ssh-keyscan", path=env.get("PATH"))
    if not executable:
        raise ValueError("请更新 Termux OpenSSH 后重试")
    try:
        addresses = list(dict.fromkeys(row[4][0] for row in socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)))
    except OSError:
        return {"verified": False, "reason": "network"}
    candidates = [address for address in addresses if is_lan_address(address)][:4]
    if not candidates:
        return {"verified": False, "reason": "outside_lan"}
    reason = "network"
    for address in candidates:
        try:
            output = subprocess.run([executable, "-T", "2", "-t", "ed25519", "-p", str(port), address],
                                    env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=3)
        except (OSError, subprocess.SubprocessError):
            continue
        keys = [line.split() for line in output.stdout[:65536].decode("ascii", errors="ignore").splitlines()
                if line and not line.startswith("#")]
        if any(len(key) == 3 and key[1:] == parts for key in keys):
            return {"verified": True, "host": address, "port": port}
        if keys:
            reason = "identity"
    return {"verified": False, "reason": reason}


def retryable_connection_failure(output):
    message = output.decode("utf-8", errors="replace").lower()
    return any(value in message for value in ("no route to host", "network is unreachable", "connection timed out",
        "operation timed out", "could not resolve hostname", "connection refused", "connection reset", "broken pipe",
        "server not responding"))


def connection_failure(output):
    """Return a fixed message; never expose an SSH/child-process command as a toast."""
    message = output.decode("utf-8", errors="replace").lower()
    if "remote host identification has changed" in message or "host key verification failed" in message:
        return "电脑身份校验失败，请在电脑重新复制连接码；不会跳过主机身份校验"
    if "permission denied" in message or "authentication failed" in message:
        return "SSH 登录未通过，请核对电脑账号和密码后重试"
    if "connection refused" in message:
        return "电脑拒绝了 SSH 连接，请在电脑开启远程登录/OpenSSH，并核对端口"
    if any(value in message for value in ("no route to host", "network is unreachable", "connection timed out", "operation timed out")):
        return "暂时无法到达电脑，将在前台自动查找同一局域网中的已配对电脑；也可点重新连接"
    if "could not resolve hostname" in message:
        return "找不到电脑地址，请检查连接码中的域名或重新复制连接码"
    return "连接未完成，请查看保留的电脑登录终端；电脑需更新并启用手机接续"


def remote_command(platform, marker):
    if platform == "macos":
        script = r'''
import base64,json,pathlib,sys,urllib.request
marker = MARKER
try:
    endpoint=json.loads((pathlib.Path.home()/'.agent-workbench/remote.json').read_text())
    assert endpoint['schema']==1 and 0<int(endpoint['port'])<65536
    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self,*args,**kwargs):return None
    direct=urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect())
    def request(value):
        req=urllib.request.Request('http://127.0.0.1:%d/rpc'%endpoint['port'],data=json.dumps(value).encode(),headers={'Authorization':'Bearer '+endpoint['token'],'Content-Type':'application/json'})
        with direct.open(req,timeout=60) as response:return json.load(response)
    assert request({'op':'ping'})['ok']
    print(marker+base64.b64encode(json.dumps({'ready':True,'schema':1}).encode()).decode(),flush=True)
    for line in sys.stdin:
        if len(line)>3145728:break
        req={}
        try:
            req=json.loads(base64.b64decode(line.strip(),validate=True))
            result=request(req['body'])
        except Exception:
            result={'ok':False,'error':'电脑工作台请求失败，请检查电脑服务状态'}
        print(marker+base64.b64encode(json.dumps({'id':req.get('id'),'result':result},ensure_ascii=False).encode()).decode(),flush=True)
except Exception:
    print(marker+base64.b64encode(json.dumps({'ready':False,'error':'请在电脑工作台的手机连接中启用接续，并保持工作台运行'}).encode()).decode(),flush=True)
'''.replace("MARKER", repr(marker))
        import shlex
        # No dependency download and no user-specific installation path.
        return ("for wb_python in /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3; do "
                "if [ -x \"$wb_python\" ]; then exec \"$wb_python\" -u -c " + shlex.quote(script) + "; fi; done; exit 127")
    if platform != "windows":
        raise ValueError("此电脑尚不支持工作台接续，请使用普通 SSH")
    script = r'''
$ErrorActionPreference = 'Stop'
$marker = 'MARKER'
function Emit($value) {
    $json = ConvertTo-Json -InputObject $value -Depth 64 -Compress
    [Console]::WriteLine($marker + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json)))
}
try {
    $endpoint = Get-Content -LiteralPath (Join-Path $env:USERPROFILE '.agent-workbench/remote.json') -Raw | ConvertFrom-Json
    if ($endpoint.schema -ne 1 -or $endpoint.port -lt 1 -or $endpoint.port -gt 65535) { throw 'invalid endpoint' }
    $url = 'http://127.0.0.1:' + $endpoint.port + '/rpc'
    function Rpc($body) {
        $request = [Net.WebRequest]::Create($url)
        $request.Proxy = $null
        $request.AllowAutoRedirect = $false
        $request.Method = 'POST'
        $request.ContentType = 'application/json; charset=utf-8'
        $request.Headers['Authorization'] = 'Bearer ' + $endpoint.token
        $request.Timeout = 60000
        $request.ServicePoint.Expect100Continue = $false
        $request.KeepAlive = $false
        $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $body -Depth 64 -Compress))
        $request.ContentLength = $bytes.Length
        $stream = $request.GetRequestStream()
        try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
        $response = $request.GetResponse()
        try {
            $reader = [IO.StreamReader]::new($response.GetResponseStream(), [Text.Encoding]::UTF8)
            try { ConvertFrom-Json -InputObject $reader.ReadToEnd() } finally { $reader.Dispose() }
        } finally { $response.Dispose() }
    }
    if (!(Rpc @{op='ping'}).ok) { throw 'unavailable' }
    Emit @{ready=$true;schema=1}
    while ($null -ne ($line = [Console]::ReadLine())) {
        if ($line.Length -gt 3145728) { break }
        $request = $null
        try {
            $request = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($line)) | ConvertFrom-Json
            $result = Rpc $request.body
        } catch { $result = @{ok=$false;error='Desktop workbench request failed; check the computer.'} }
        Emit @{id=$request.id;result=$result}
    }
} catch { Emit @{ready=$false;error='Enable phone continuity in the desktop workbench and keep it running.'} }
'''.replace("MARKER", marker)
    return "powershell.exe -NoLogo -NoProfile -NonInteractive -EncodedCommand " + base64.b64encode(script.encode("utf-16le")).decode()


class RemoteConnection:
    @classmethod
    def open(cls, shell_command, owner, marker):
        # Build marker before spawning, so the reader cannot race its assignment.
        obj = cls.__new__(cls)
        obj.id, obj.owner, obj.marker = uuid.uuid4().hex, owner, marker.encode()
        obj.ready, obj.error, obj.exit_code = False, "", None
        obj.ever_ready, obj.stopped = False, False
        obj.output, obj.base = bytearray(), 0
        obj.lock, obj.request_lock, obj.pending = threading.Lock(), threading.Lock(), {}
        obj.fd, slave = pty.openpty()
        try:
            # Run tty setup after exec, not Python code in a forked threaded host.
            obj.process = subprocess.Popen([sys.executable, str(__file__), "--ssh-child", shell_command],
                                           stdin=slave, stdout=slave, stderr=slave, start_new_session=True, close_fds=True)
            obj.pid = obj.process.pid
        except BaseException:
            os.close(obj.fd)
            raise
        finally:
            os.close(slave)
        threading.Thread(target=obj.read, daemon=True).start()
        return obj

    def _display(self, data):
        with self.lock:
            self.output.extend(data)
            if len(self.output) > 65536:
                removed = len(self.output) - 65536
                del self.output[:removed]
                self.base += removed

    def read(self):
        buffered = b""
        try:
            while True:
                chunk = os.read(self.fd, 65536)
                if not chunk:
                    break
                buffered += chunk
                if len(buffered) > MAX_FRAME:
                    raise ValueError("远端响应过大")
                while b"\n" in buffered:
                    line, buffered = buffered.split(b"\n", 1)
                    if self.marker in line:
                        frame = json.loads(base64.b64decode(line.split(self.marker, 1)[1].strip(), validate=True))
                        if "ready" in frame:
                            self.ready = frame["ready"] is True and frame.get("schema") == 1
                            self.ever_ready = self.ever_ready or self.ready
                            self.error = str(frame.get("error", ""))[:200]
                            self._display(("\r\n" + ("电脑工作台已连接。返回配置任务可查看运行会话。" if self.ready else self.error) + "\r\n").encode())
                        else:
                            with self.lock:
                                item = self.pending.get(frame.get("id"))
                                if item:
                                    item[1].append(frame.get("result", {}))
                                    item[0].set()
                    elif not self.ready:
                        self._display(line + b"\r\n")
                # SSH password prompts have no trailing newline.
                if not self.ready and buffered and self.marker not in buffered:
                    keep = max((n for n in range(1, min(len(buffered), len(self.marker)) + 1)
                                if buffered.endswith(self.marker[:n])), default=0)
                    self._display(buffered[:-keep] if keep else buffered)
                    buffered = buffered[-keep:] if keep else b""
        except OSError:
            self.stop(user_requested=False)
        except (ValueError, TypeError):
            if not self.error:
                self.error = "电脑接续协议响应无效，请更新两端工作台后重试"
            self.stop()
        finally:
            self.ready = False
            try:
                self.exit_code = self.process.wait()
            except ChildProcessError:
                self.exit_code = 1
            if not self.error:
                self.error = connection_failure(bytes(self.output))
            try:
                os.close(self.fd)
            except OSError:
                self.fd = -1
            with self.lock:
                for event, _ in self.pending.values():
                    event.set()

    def call(self, body):
        if not self.ready:
            raise ValueError(self.error or "请先在 SSH 登录终端完成电脑登录")
        with self.request_lock:
            identity = uuid.uuid4().hex
            event, result = threading.Event(), []
            value = {**body, "client_id": self.owner}
            frame = base64.b64encode(json.dumps({"id": identity, "body": value}).encode()) + b"\n"
            if len(frame) > MAX_FRAME:
                raise ValueError("请求过大，请分段传输附件")
            with self.lock:
                self.pending[identity] = (event, result)
            try:
                view = memoryview(frame)
                while view:
                    view = view[os.write(self.fd, view):]
                if not event.wait(65) or not result:
                    raise ValueError("电脑响应超时或连接中断；操作未自动重试，请核对会话状态")
                answer = result[0]
                if not answer.get("ok"):
                    raise ValueError(str(answer.get("error", "电脑拒绝了操作"))[:240])
                return answer.get("value", {})
            finally:
                with self.lock:
                    self.pending.pop(identity, None)

    def write(self, data):
        if self.ready:
            raise ValueError("登录已完成，请在电脑会话中输入")
        os.write(self.fd, data)

    def resize(self, cols, rows):
        return  # Only a login prompt is rendered here, not a desktop PTY.

    def snapshot(self, after):
        with self.lock:
            start = max(after, self.base)
            data = bytes(self.output[start-self.base:start-self.base+65536])
            return {"id": self.id, "data": base64.b64encode(data).decode(), "after": start + len(data),
                    "exit_code": self.exit_code, "truncated": after < self.base, "error": self.error,
                    "ready": self.ready, "phase": "ready" if self.ready else "failed" if self.exit_code is not None else "connecting"}

    @property
    def retryable(self):
        return (not self.stopped and self.exit_code is not None and
                (self.ever_ready or retryable_connection_failure(bytes(self.output))))

    def stop(self, user_requested=True):
        self.stopped = self.stopped or user_requested
        try:
            os.killpg(self.pid, signal.SIGTERM)
        except ProcessLookupError:
            return


class RemoteSession:
    def __init__(self, connection, metadata, *, read_only=False):
        self.id = uuid.uuid4().hex
        self.connection, self.remote_id = connection, metadata["id"]
        self.exit_code = None
        self.read_only = read_only

    def snapshot(self, after, *, read_only=False):
        request = {"op": "output", "session_id": self.remote_id, "after": after}
        # A reconnected viewer can have the same client ID as an old writer.
        # Polling must neither renew that lease nor silently enable input.
        if self.read_only or read_only:
            request["read_only"] = True
        value = self.connection.call(request)
        if request.get("read_only") or self.read_only:
            value = {**value, "can_write": False}
        self.exit_code = value.get("exit_code")
        return {**value, "id": self.id, "remote": True}

    def require_input(self):
        if self.read_only:
            raise ValueError("当前为只读查看，请先接管输入")

    def write(self, data):
        self.require_input()
        self.connection.call({"op": "input", "session_id": self.remote_id,
                              "input_id": uuid.uuid4().hex, "data": base64.b64encode(data).decode()})

    def resize(self, cols, rows):
        if self.read_only:
            return
        self.connection.call({"op": "resize", "session_id": self.remote_id, "cols": cols, "rows": rows})

    def stop(self):
        # Closing the phone tab only detaches; it must not stop the computer.
        if not self.read_only:
            self.connection.call({"op": "detach", "session_id": self.remote_id})

    def terminate(self):
        self.require_input()
        self.connection.call({"op": "stop", "session_id": self.remote_id})


if __name__ == "__main__" and len(sys.argv) == 3 and sys.argv[1] == "--ssh-child":
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
    tty.setraw(0)
    os.execvpe("bash", ["bash", "-c", sys.argv[2]], os.environ.copy())
