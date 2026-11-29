"""On-demand macOS screen reading over MCP stdio. No input control."""
import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def _capture_file():
    """Run the same screenshot path used by the MCP tool and return its file."""
    if sys.platform != "darwin":
        raise RuntimeError("本机截图工具仅支持 macOS；请连接当前系统的截图 MCP")
    fd, name = tempfile.mkstemp(suffix=".png")
    os.close(fd)
    capture_result = subprocess.run(
        ["/usr/sbin/screencapture", "-x", "-m", "-t", "png", name],
        check=False, capture_output=True, timeout=20)
    if capture_result.returncode != 0:
        detail = capture_result.stderr.decode(errors="replace").strip()
        if "permission" in detail.lower() or "not permitted" in detail.lower():
            raise RuntimeError("macOS 屏幕录制权限未授予。请在系统设置 → 隐私与安全性 → 屏幕录制中允许 Agent 工作台，然后重新检查工具权限。")
        if "could not create image from display" in detail.lower():
            raise RuntimeError("macOS 截图进程无法捕获当前显示器，可能是屏幕已锁定、没有活动显示器，或屏幕录制权限登记到了另一份工作台应用副本。请从 /Applications/Agent Workbench.app 启动，并在系统设置中只保留这份应用的授权。")
        raise RuntimeError("macOS 没有返回屏幕图像，可能是桌面已锁定、当前没有可捕获的显示器，或截图进程未获得屏幕录制权限。请先在工作台工具设置中检查系统权限。")
    path = Path(name)
    if not path.is_file() or path.stat().st_size == 0:
        raise RuntimeError("macOS 没有返回屏幕图像，可能是桌面已锁定或当前没有可捕获的显示器。")
    return path


def probe():
    """Check the real MCP screenshot path without returning the image."""
    try:
        path = _capture_file()
        return {"available": True, "message": "工作台截图工具可用。"}
    except RuntimeError as exc:
        return {"available": False, "message": str(exc)}
    except (subprocess.SubprocessError, OSError):
        return {"available": False, "message": "无法启动 macOS 截图服务。请确认桌面已解锁，并在工作台工具设置中检查屏幕录制权限。"}
    finally:
        if "path" in locals():
            path.unlink(missing_ok=True)


def capture():
    path = None
    try:
        path = _capture_file()
        resize_result = subprocess.run(
            ["/usr/bin/sips", "-Z", "1600", str(path)],
            check=False, capture_output=True, timeout=20)
        if resize_result.returncode != 0:
            raise RuntimeError("截图已生成，但缩放失败；请重试屏幕读取。")
        data = path.read_bytes()
        if not data or len(data) > 12 * 1024 * 1024:
            raise RuntimeError("截图为空或过大")
        return {"content": [{"type": "image", "mimeType": "image/png",
                              "data": base64.b64encode(data).decode()}]}
    except RuntimeError:
        raise
    except (subprocess.SubprocessError, OSError):
        raise RuntimeError("无法启动 macOS 截图服务。请确认桌面已解锁，并在工作台工具设置中检查屏幕录制权限。") from None
    finally:
        if path is not None:
            path.unlink(missing_ok=True)


def response(request):
    method = request.get("method")
    if method == "initialize":
        return {"protocolVersion": request.get("params", {}).get("protocolVersion", "2024-11-05"),
                "capabilities": {"tools": {}}, "serverInfo": {"name": "workbench-screen", "version": "1.0.0"}}
    if method == "ping":
        return {}
    if method == "tools/list":
        return {"tools": [{"name": "capture_screen", "description": "按用户请求读取当前主屏幕，返回图片。需要系统屏幕录制授权和支持图片的模型。不会点击或输入。",
                "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
                "annotations": {"readOnlyHint": True, "destructiveHint": False}}]}
    if method == "tools/call" and request.get("params", {}).get("name") == "capture_screen":
        try:
            return capture()
        except RuntimeError as exc:
            return {"isError": True, "content": [{"type": "text", "text": str(exc)}]}
    raise ValueError("不支持此 MCP 方法")


def main():
    if len(sys.argv) == 2 and sys.argv[1] == "--probe":
        print(json.dumps(probe(), ensure_ascii=False))
        return
    for line in sys.stdin:
        try:
            request = json.loads(line)
            if "id" not in request:
                continue
            try:
                result = {"jsonrpc": "2.0", "id": request["id"], "result": response(request)}
            except ValueError:
                result = {"jsonrpc": "2.0", "id": request["id"], "error": {"code": -32601, "message": "Method not found"}}
            print(json.dumps(result, ensure_ascii=False), flush=True)
        except (ValueError, TypeError):
            print(json.dumps({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Parse error"}}), flush=True)


if __name__ == "__main__":
    main()
