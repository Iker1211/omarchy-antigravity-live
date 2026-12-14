#!/usr/bin/env python3
"""
Antigravity Live — Native Hyprland & Wayland Computer-Use MCP Server (stdio).
Zero external dependencies (Python 3 stdlib only). Works with Antigravity CLI,
Antigravity App, and Antigravity IDE.
"""

import json
import os
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import time

SERVER_NAME = "antigravity-live-desktop"
SERVER_VERSION = "1.3.2"
MAX_MESSAGE_BYTES = 1024 * 1024
MAX_CLIPBOARD_BYTES = 65536
ADDR_RE = re.compile(r"^0x[0-9a-fA-F]+$")
MONITOR_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
BLOCKED_EXECUTABLES = frozenset({
    "sh", "bash", "zsh", "fish", "dash", "ash", "ksh", "csh", "tcsh",
    "env", "nohup", "setsid", "xargs",
})

STATE_DIR = os.path.join(
    os.environ.get("XDG_RUNTIME_DIR") or os.path.expanduser("~/.cache"),
    "antigravity-live",
)
CU_STATE_FILE = os.path.join(STATE_DIR, "computer-use")


def ensure_safe_state_dir():
    """Verify STATE_DIR is a real, non-symlink, user-owned 0700 directory."""
    try:
        st = os.lstat(STATE_DIR)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
            return False
        if st.st_uid != os.getuid():
            return False
        if stat.S_IMODE(st.st_mode) != 0o700:
            os.chmod(STATE_DIR, 0o700)
        return True
    except FileNotFoundError:
        try:
            old_umask = os.umask(0o077)
            try:
                os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
            finally:
                os.umask(old_umask)
            st = os.lstat(STATE_DIR)
            if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid():
                return False
            os.chmod(STATE_DIR, 0o700)
            return True
        except OSError:
            return False
    except OSError:
        return False


def is_desktop_access_enabled():
    """Per-call TOCTOU-free, non-blocking runtime gate checked before starting
    each tool request. Applies to sessions running this helper and requests not
    yet started."""
    if not ensure_safe_state_dir():
        return False
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    fd = None
    try:
        fd = os.open(CU_STATE_FILE, flags)
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid():
            return False
        data = os.read(fd, 16)
        return data.decode("utf-8", "replace").strip() == "on"
    except OSError:
        return False
    finally:
        if fd is not None:
            try:
                os.close(fd)
            except OSError:
                pass


def run_cmd(argv, timeout=8, input_bytes=None, discard_output=False):
    try:
        kwargs = {
            "timeout": timeout,
            "shell": False,
        }
        if input_bytes is None:
            kwargs["stdin"] = subprocess.DEVNULL
        else:
            kwargs["input"] = input_bytes
        if discard_output:
            kwargs["stdout"] = subprocess.DEVNULL
            kwargs["stderr"] = subprocess.DEVNULL
        else:
            kwargs["stdout"] = subprocess.PIPE
            kwargs["stderr"] = subprocess.PIPE
        proc = subprocess.run(argv, **kwargs)
        out = "" if discard_output else proc.stdout.decode("utf-8", "replace")
        err = "" if discard_output else proc.stderr.decode("utf-8", "replace")
        return proc.returncode, out, err
    except subprocess.TimeoutExpired:
        return 124, "", f"Command timed out after {timeout}s"
    except Exception as exc:
        return 1, "", str(exc)


def hypr_json(subcmd, expected_type):
    rc, out, _ = run_cmd(["hyprctl", subcmd, "-j"], timeout=5)
    if rc != 0:
        return None
    try:
        parsed = json.loads(out)
        return parsed if isinstance(parsed, expected_type) else None
    except Exception:
        return None


def hypr_eval_or_dispatch(lua_expr, classic_args=None):
    rc, out, err = run_cmd(["hyprctl", "eval", lua_expr], timeout=5)
    low = (out + " " + err).lower()
    if rc == 0 and out.strip().lower() in ("ok", "") and "error" not in low and "unknown" not in low and "invalid" not in low:
        return True, out.strip() or "ok"
    if classic_args:
        rc2, out2, err2 = run_cmd(["hyprctl", "dispatch", *classic_args], timeout=5)
        low2 = (out2 + " " + err2).lower()
        if rc2 == 0 and "error" not in low2 and "unknown" not in low2 and "invalid" not in low2:
            return True, out2.strip() or "ok"
        return False, (err2 or out2 or err or out).strip()
    return False, (err or out).strip()


def lua_quote(value):
    s = str(value).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\r", "\\r")
    return f'"{s}"'


def parse_workspace_arg(args, required=True):
    if "workspace" not in args or args["workspace"] is None:
        if required:
            return None, "workspace is required (integer 1-20)"
        return None, None
    val = args["workspace"]
    if isinstance(val, bool) or not isinstance(val, int):
        return None, "workspace must be an integer between 1 and 20"
    if val < 1 or val > 20:
        return None, "workspace must be between 1 and 20"
    return val, None


def find_window(address=None, win_class=None, title=None):
    clients = hypr_json("clients", list) or []
    if address is not None:
        if not isinstance(address, str) or not ADDR_RE.match(address.strip()):
            return None
        target = address.strip().lower()
        for c in clients:
            if isinstance(c, dict) and str(c.get("address", "")).lower() == target:
                return c
        return None
    if win_class is None and title is None:
        return None
    cls_needle = str(win_class).lower() if isinstance(win_class, str) and win_class else None
    title_needle = str(title).lower() if isinstance(title, str) and title else None
    if cls_needle is None and title_needle is None:
        return None
    for c in clients:
        if not isinstance(c, dict):
            continue
        if cls_needle is not None:
            c_cls = str(c.get("class", "")).lower()
            c_icls = str(c.get("initialClass", "")).lower()
            if cls_needle not in c_cls and cls_needle not in c_icls:
                continue
        if title_needle is not None:
            if title_needle not in str(c.get("title", "")).lower():
                continue
        return c
    return None


def tool_list_windows(_args):
    clients = hypr_json("clients", list) or []
    active = hypr_json("activewindow", dict) or {}
    active_addr = str(active.get("address", ""))
    rows = []
    for c in clients:
        if not isinstance(c, dict):
            continue
        ws = c.get("workspace") if isinstance(c.get("workspace"), dict) else {}
        rows.append({
            "address": c.get("address", ""),
            "class": c.get("class", ""),
            "title": str(c.get("title", ""))[:100],
            "workspace": ws.get("id", 0),
            "focused": str(c.get("address", "")) == active_addr,
            "floating": bool(c.get("floating", False)),
        })
    return {"windows": rows, "count": len(rows)}


def tool_active_state(_args):
    ws = hypr_json("activeworkspace", dict) or {}
    aw = hypr_json("activewindow", dict) or {}
    mons = hypr_json("monitors", list) or []
    tools = {
        "hyprctl": bool(shutil.which("hyprctl")),
        "grim": bool(shutil.which("grim")),
        "wtype": bool(shutil.which("wtype")),
        "wl-copy": bool(shutil.which("wl-copy")),
        "wl-paste": bool(shutil.which("wl-paste")),
        "chrome": bool(shutil.which("google-chrome-stable") or shutil.which("google-chrome") or shutil.which("chromium")),
    }
    return {
        "workspace": {"id": ws.get("id", 0), "name": ws.get("name", ""), "windows": ws.get("windows", 0)},
        "activeWindow": {
            "address": aw.get("address", ""),
            "class": aw.get("class", ""),
            "title": str(aw.get("title", ""))[:100],
        },
        "monitors": [
            {
                "name": m.get("name"),
                "width": m.get("width"),
                "height": m.get("height"),
                "scale": m.get("scale"),
                "focused": m.get("focused"),
            }
            for m in mons
            if isinstance(m, dict)
        ],
        "capabilities": tools,
    }


def tool_switch_workspace(args):
    ws, err = parse_workspace_arg(args, required=True)
    if err:
        return {"ok": False, "error": err}
    lua = f"if o and o.workspaces and o.workspaces.focus then o.workspaces.focus({ws})() else hl.dispatch(hl.dsp.focus({{ workspace = {lua_quote(str(ws))} }})) end"
    ok, msg = hypr_eval_or_dispatch(lua, ["workspace", str(ws)])
    return {"ok": ok, "workspace": ws, "result": msg}


def tool_focus_window(args):
    win = find_window(args.get("address"), args.get("class"), args.get("title"))
    if not win:
        return {"ok": False, "error": "No matching window found"}
    addr = str(win.get("address", ""))
    if not ADDR_RE.match(addr):
        return {"ok": False, "error": "Invalid window address"}
    lua = f"hl.dispatch(hl.dsp.focus({{ window = {lua_quote('address:' + addr)} }}))"
    ok, msg = hypr_eval_or_dispatch(lua, ["focuswindow", f"address:{addr}"])
    ws = win.get("workspace") if isinstance(win.get("workspace"), dict) else {}
    return {
        "ok": ok,
        "window": {
            "address": addr,
            "class": win.get("class"),
            "title": win.get("title"),
            "workspace": ws.get("id", 0),
        },
        "result": msg,
    }


def tool_move_window(args):
    ws, err = parse_workspace_arg(args, required=True)
    if err:
        return {"ok": False, "error": err}
    follow = args.get("follow", True)
    if not isinstance(follow, bool):
        return {"ok": False, "error": "follow must be a boolean"}
    win = find_window(args.get("address"), args.get("class"), args.get("title"))
    if not win:
        return {"ok": False, "error": "No matching window found"}
    addr = str(win.get("address", ""))
    if not ADDR_RE.match(addr):
        return {"ok": False, "error": "Invalid window address"}
    follow_lua = "true" if follow else "false"
    lua = f"hl.dispatch(hl.dsp.window.move({{ workspace = {lua_quote(str(ws))}, follow = {follow_lua}, window = {lua_quote('address:' + addr)} }}))"
    ok, msg = hypr_eval_or_dispatch(lua, ["movetoworkspace" if follow else "movetoworkspacesilent", f"{ws},address:{addr}"])
    return {"ok": ok, "address": addr, "workspace": ws, "follow": follow, "result": msg}


def tool_launch_app(args):
    raw_cmd = args.get("command")
    if not isinstance(raw_cmd, str) or not raw_cmd.strip():
        return {"ok": False, "error": "command must be a non-empty string"}
    cmd = raw_cmd.strip()
    ws, err = parse_workspace_arg(args, required=False)
    if err:
        return {"ok": False, "error": err}

    bin_alias = {
        "chrome": shutil.which("google-chrome-stable") or shutil.which("google-chrome") or shutil.which("chromium"),
        "google-chrome": shutil.which("google-chrome-stable") or shutil.which("google-chrome"),
        "antigravity": shutil.which("antigravity"),
    }
    lower = cmd.lower()
    if lower in bin_alias:
        exe = bin_alias[lower]
        if not exe:
            return {"ok": False, "error": f"Executable for '{cmd}' not found"}
        argv = [exe]
        if lower in ("chrome", "google-chrome"):
            argv.append("--new-window")
    else:
        try:
            argv = shlex.split(cmd)
        except ValueError as exc:
            return {"ok": False, "error": f"Invalid command syntax: {exc}"}
        if not argv:
            return {"ok": False, "error": "command is empty"}
        prog = argv[0]
        if os.sep in prog or prog.startswith("."):
            return {"ok": False, "error": "Executable must be a bare name on PATH (paths are not allowed)"}
        if prog.lower() in BLOCKED_EXECUTABLES:
            return {"ok": False, "error": f"Launching shell or privilege wrapper '{prog}' is not allowed"}
        resolved = shutil.which(prog)
        if not resolved:
            return {"ok": False, "error": f"Executable not found on PATH: {prog}"}
        argv[0] = resolved

    if ws is not None:
        sw = tool_switch_workspace({"workspace": ws})
        if not sw.get("ok"):
            return sw
        time.sleep(0.2)

    try:
        subprocess.Popen(
            argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            shell=False,
        )
        return {"ok": True, "launched": argv, "workspace": ws}
    except Exception as exc:
        return {"ok": False, "error": str(exc)}


def tool_screenshot(args):
    if not shutil.which("grim"):
        return {"ok": False, "error": "grim is not installed"}
    if not ensure_safe_state_dir():
        return {"ok": False, "error": "State directory is not a safe user-owned directory"}

    output_name = None
    if "monitor" in args and args["monitor"] is not None:
        if not isinstance(args["monitor"], str) or not MONITOR_RE.match(args["monitor"].strip()):
            return {"ok": False, "error": "Invalid monitor name"}
        output_name = args["monitor"].strip()
    else:
        mons = hypr_json("monitors", list) or []
        for m in mons:
            if isinstance(m, dict) and m.get("focused"):
                cand = str(m.get("name") or "")
                if MONITOR_RE.match(cand):
                    output_name = cand
                break

    out_path = os.path.join(STATE_DIR, "screen.png")
    fd, tmp_path = tempfile.mkstemp(dir=STATE_DIR, prefix="screen-", suffix=".png")
    os.close(fd)
    try:
        argv = ["grim"]
        if output_name:
            argv += ["-o", output_name]
        argv.append(tmp_path)
        rc, _, err = run_cmd(argv, timeout=10)
        if rc != 0:
            return {"ok": False, "error": err.strip() or "grim failed"}
        os.chmod(tmp_path, 0o600)
        os.replace(tmp_path, out_path)
        tmp_path = None
        return {"ok": True, "path": out_path, "note": "Read this PNG with read_file to visually inspect the desktop."}
    except OSError as exc:
        return {"ok": False, "error": str(exc)}
    finally:
        if tmp_path is not None:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def tool_type_text(args):
    if not shutil.which("wtype"):
        return {"ok": False, "error": "wtype is not installed"}
    text = args.get("text")
    if not isinstance(text, str) or not text:
        return {"ok": False, "error": "text must be a non-empty string"}
    if len(text) > 4000:
        return {"ok": False, "error": "text exceeds 4000 character limit"}
    if "\x00" in text:
        return {"ok": False, "error": "NUL characters are not allowed"}
    press_enter = args.get("enter", False)
    if not isinstance(press_enter, bool):
        return {"ok": False, "error": "enter must be a boolean"}
    if not press_enter and ("\n" in text or "\r" in text):
        return {"ok": False, "error": "Newlines require enter=true"}
    rc, _, err = run_cmd(["wtype", "--", text], timeout=8)
    if rc != 0:
        return {"ok": False, "error": err.strip() or "wtype failed"}
    if press_enter:
        rc2, _, err2 = run_cmd(["wtype", "-k", "Return"], timeout=5)
        if rc2 != 0:
            return {"ok": False, "error": err2.strip() or "wtype Return failed"}
    return {"ok": True, "typedLength": len(text), "enter": press_enter}


def tool_clipboard(args):
    action = args.get("action")
    if not isinstance(action, str) or action.lower() not in ("get", "set"):
        return {"ok": False, "error": "action must be 'get' or 'set'"}
    action = action.lower()
    if action == "set":
        if not shutil.which("wl-copy"):
            return {"ok": False, "error": "wl-copy is not installed"}
        text = args.get("text")
        if not isinstance(text, str):
            return {"ok": False, "error": "text must be a string"}
        raw = text.encode("utf-8")
        if len(raw) > MAX_CLIPBOARD_BYTES:
            return {"ok": False, "error": f"text exceeds {MAX_CLIPBOARD_BYTES} byte limit"}
        # Redirect stdout/stderr to DEVNULL so wl-copy's forked selection holder
        # does not keep pipes open and hang subprocess.run.
        rc, _, err = run_cmd(["wl-copy"], timeout=5, input_bytes=raw, discard_output=True)
        return {"ok": rc == 0, "error": err.strip() if rc != 0 else ""}

    if not shutil.which("wl-paste"):
        return {"ok": False, "error": "wl-paste is not installed"}
    try:
        proc = subprocess.Popen(
            ["wl-paste", "--no-newline", "--type", "text/plain"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            shell=False,
        )
        try:
            data = proc.stdout.read(MAX_CLIPBOARD_BYTES + 1) if proc.stdout else b""
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            return {"ok": False, "error": "wl-paste timed out"}
        if proc.returncode != 0:
            err = proc.stderr.read(512).decode("utf-8", "replace").strip() if proc.stderr else ""
            return {"ok": False, "text": "", "error": err or "wl-paste failed"}
        return {"ok": True, "text": data.decode("utf-8", "replace")[:4000]}
    except Exception as exc:
        return {"ok": False, "text": "", "error": str(exc)}


TOOLS = [
    {
        "name": "desktop_active_state",
        "description": "Inspect the active Hyprland workspace, focused window, monitors, and available Wayland computer-use tools.",
        "inputSchema": {"type": "object", "properties": {}},
        "handler": tool_active_state,
    },
    {
        "name": "desktop_list_windows",
        "description": "List all open Hyprland windows with their address, class, title, workspace ID, and focus state.",
        "inputSchema": {"type": "object", "properties": {}},
        "handler": tool_list_windows,
    },
    {
        "name": "desktop_switch_workspace",
        "description": "Switch Hyprland to a target workspace number (1-20) using Omarchy's native Lua IPC.",
        "inputSchema": {
            "type": "object",
            "properties": {"workspace": {"type": "integer", "description": "Workspace number (1-20)"}},
            "required": ["workspace"],
        },
        "handler": tool_switch_workspace,
    },
    {
        "name": "desktop_focus_window",
        "description": "Focus an open Hyprland window by address, class substring, or title substring.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "address": {"type": "string"},
                "class": {"type": "string"},
                "title": {"type": "string"},
            },
        },
        "handler": tool_focus_window,
    },
    {
        "name": "desktop_move_window",
        "description": "Move an open Hyprland window (matched by address, class, or title) to a target workspace.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "workspace": {"type": "integer"},
                "address": {"type": "string"},
                "class": {"type": "string"},
                "title": {"type": "string"},
                "follow": {"type": "boolean", "default": True},
            },
            "required": ["workspace"],
        },
        "handler": tool_move_window,
    },
    {
        "name": "desktop_launch_app",
        "description": "Launch a desktop application executable by bare name on PATH (e.g. 'chrome', 'antigravity', or an app binary with arguments; no shell expansion or shell wrappers), optionally switching to a target workspace first.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "command": {"type": "string"},
                "workspace": {"type": "integer"},
            },
            "required": ["command"],
        },
        "handler": tool_launch_app,
    },
    {
        "name": "desktop_screenshot",
        "description": "Capture the focused Wayland monitor with grim into an owner-only 0600 PNG and return its path for multimodal inspection.",
        "inputSchema": {
            "type": "object",
            "properties": {"monitor": {"type": "string"}},
        },
        "handler": tool_screenshot,
    },
    {
        "name": "desktop_type_text",
        "description": "Type text into the currently focused Wayland window using wtype.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "text": {"type": "string"},
                "enter": {"type": "boolean", "default": False},
            },
            "required": ["text"],
        },
        "handler": tool_type_text,
    },
    {
        "name": "desktop_clipboard",
        "description": "Read or write plain text on the Wayland clipboard via wl-paste / wl-copy.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "enum": ["get", "set"]},
                "text": {"type": "string"},
            },
            "required": ["action"],
        },
        "handler": tool_clipboard,
    },
]
TOOL_MAP = {t["name"]: t["handler"] for t in TOOLS}


def send_message(msg, framed):
    body = json.dumps(msg, separators=(",", ":")).encode("utf-8")
    try:
        if framed:
            header = f"Content-Length: {len(body)}\r\n\r\n".encode("ascii")
            sys.stdout.buffer.write(header + body)
        else:
            sys.stdout.buffer.write(body + b"\n")
        sys.stdout.buffer.flush()
    except BrokenPipeError:
        sys.exit(0)


def handle_request(req):
    if not isinstance(req, dict):
        return {"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "Invalid Request"}}

    method = req.get("method")
    req_id = req.get("id")
    has_id = "id" in req and req_id is not None

    if not isinstance(method, str):
        if not has_id:
            return None
        return {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32600, "message": "Invalid Request"}}

    raw_params = req.get("params")
    if raw_params is None:
        params = {}
    elif isinstance(raw_params, dict):
        params = raw_params
    else:
        if not has_id:
            return None
        return {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32602, "message": "Invalid params: expected object"}}

    if not has_id:
        return None

    if method == "initialize":
        proto = params.get("protocolVersion")
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": proto if isinstance(proto, str) and proto else "2024-11-05",
                "capabilities": {"tools": {}},
                "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
            },
        }
    if method == "ping":
        return {"jsonrpc": "2.0", "id": req_id, "result": {}}
    if method == "tools/list":
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "tools": [
                    {"name": t["name"], "description": t["description"], "inputSchema": t["inputSchema"]}
                    for t in TOOLS
                ]
            },
        }
    if method == "tools/call":
        name = params.get("name")
        if not isinstance(name, str) or not name:
            return {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32602, "message": "Invalid params: name required"}}
        raw_args = params.get("arguments")
        if raw_args is None:
            arguments = {}
        elif isinstance(raw_args, dict):
            arguments = raw_args
        else:
            return {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32602, "message": "Invalid params: arguments must be an object"}}

        if not is_desktop_access_enabled():
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "isError": True,
                    "content": [{
                        "type": "text",
                        "text": "Desktop access is disabled in Antigravity Live. Re-enable Optimal Computer Use in the Omarchy panel to run desktop tools.",
                    }],
                },
            }
        fn = TOOL_MAP.get(name)
        if not fn:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {"isError": True, "content": [{"type": "text", "text": f"Unknown tool: {name}"}]},
            }
        try:
            res = fn(arguments)
            is_err = isinstance(res, dict) and res.get("ok") is False
            result_obj = {"content": [{"type": "text", "text": json.dumps(res)}]}
            if is_err:
                result_obj["isError"] = True
            return {"jsonrpc": "2.0", "id": req_id, "result": result_obj}
        except Exception as exc:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {"isError": True, "content": [{"type": "text", "text": str(exc)}]},
            }

    return {
        "jsonrpc": "2.0",
        "id": req_id,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }


HEADER_LINE_RE = re.compile(rb"^[A-Za-z0-9-]+:")


def drain_bytes(stream, count):
    remaining = count
    while remaining > 0:
        chunk = stream.read(min(remaining, 65536))
        if not chunk:
            return False
        remaining -= len(chunk)
    return True


def main():
    stdin = sys.stdin.buffer
    while True:
        line = stdin.readline(MAX_MESSAGE_BYTES + 1)
        if not line:
            break
        if len(line) > MAX_MESSAGE_BYTES and not line.endswith(b"\n"):
            # Drain remainder of oversized line to prevent stream desync
            while True:
                extra = stdin.readline(65536)
                if not extra or extra.endswith(b"\n"):
                    break
            send_message({"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "Request too large"}}, False)
            continue

        if HEADER_LINE_RE.match(line):
            content_length = None
            cur = line
            eof_hit = False
            while cur and cur not in (b"\r\n", b"\n"):
                parts = cur.split(b":", 1)
                if len(parts) == 2 and parts[0].strip().lower() == b"content-length":
                    try:
                        content_length = int(parts[1].strip())
                    except ValueError:
                        content_length = -1
                cur = stdin.readline(4096)
                if not cur:
                    eof_hit = True
                    break
            if eof_hit:
                break
            if content_length is None or content_length <= 0:
                send_message({"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "Invalid Content-Length"}}, True)
                continue
            if content_length > MAX_MESSAGE_BYTES:
                if not drain_bytes(stdin, content_length):
                    break
                send_message({"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "Request too large"}}, True)
                continue
            raw = stdin.read(content_length)
            if len(raw) < content_length:
                break
            framed = True
        else:
            raw = line.strip()
            if not raw:
                continue
            framed = False

        try:
            req = json.loads(raw.decode("utf-8"))
        except Exception:
            send_message({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Parse error"}}, framed)
            continue

        resp = handle_request(req)
        if resp is not None:
            send_message(resp, framed)


if __name__ == "__main__":
    main()
