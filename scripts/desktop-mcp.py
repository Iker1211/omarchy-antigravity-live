#!/usr/bin/env python3
"""
Antigravity Live — Native Hyprland & Wayland Computer-Use MCP Server (stdio).
Zero external dependencies (Python 3 stdlib only). Works with Antigravity CLI,
Antigravity App, and Antigravity IDE.
"""

import json
import os
import re
import shutil
import subprocess
import sys
import time

SERVER_NAME = "antigravity-live-desktop"
SERVER_VERSION = "1.2.2"
STATE_DIR = os.path.join(
    os.environ.get("XDG_RUNTIME_DIR") or os.path.expanduser("~/.cache"),
    "antigravity-live",
)
os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
CU_STATE_FILE = os.path.join(STATE_DIR, "computer-use")


def is_desktop_access_enabled():
    """Per-call runtime kill-switch: immediately blocks tool execution in already-running
    sessions the moment Computer Use is turned off."""
    try:
        with open(CU_STATE_FILE, "r", encoding="utf-8") as fh:
            return fh.read().strip() == "on"
    except OSError:
        return False


def run_cmd(argv, timeout=8, input_bytes=None):
    try:
        proc = subprocess.run(
            argv,
            input=input_bytes,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout,
        )
        return proc.returncode, proc.stdout.decode("utf-8", "replace"), proc.stderr.decode("utf-8", "replace")
    except Exception as exc:
        return 1, "", str(exc)


def hypr_json(subcmd):
    rc, out, _ = run_cmd(["hyprctl", subcmd, "-j"])
    if rc != 0:
        return None
    try:
        return json.loads(out)
    except Exception:
        return None


def hypr_eval_or_dispatch(lua_expr, classic_args=None):
    rc, out, err = run_cmd(["hyprctl", "eval", lua_expr])
    if rc == 0 and "error:" not in (out + err).lower():
        return True, out.strip() or "ok"
    if classic_args:
        rc2, out2, err2 = run_cmd(["hyprctl", "dispatch", *classic_args])
        if rc2 == 0 and "error:" not in (out2 + err2).lower():
            return True, out2.strip() or "ok"
        return False, (err2 or out2 or err or out).strip()
    return False, (err or out).strip()


def lua_quote(value):
    return json.dumps(str(value))


def find_window(address=None, win_class=None, title=None):
    clients = hypr_json("clients") or []
    if address:
        target = address.lower()
        for c in clients:
            if str(c.get("address", "")).lower() == target:
                return c
    if win_class:
        needle = win_class.lower()
        for c in clients:
            if needle in str(c.get("class", "")).lower() or needle in str(c.get("initialClass", "")).lower():
                return c
    if title:
        needle = title.lower()
        for c in clients:
            if needle in str(c.get("title", "")).lower():
                return c
    return None


def tool_list_windows(_args):
    clients = hypr_json("clients") or []
    active = hypr_json("activewindow") or {}
    active_addr = str(active.get("address", ""))
    rows = []
    for c in clients:
        rows.append({
            "address": c.get("address", ""),
            "class": c.get("class", ""),
            "title": str(c.get("title", ""))[:100],
            "workspace": (c.get("workspace") or {}).get("id", 0),
            "focused": str(c.get("address", "")) == active_addr,
            "floating": bool(c.get("floating", False)),
        })
    return {"windows": rows, "count": len(rows)}


def tool_active_state(_args):
    ws = hypr_json("activeworkspace") or {}
    aw = hypr_json("activewindow") or {}
    mons = hypr_json("monitors") or []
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
        "monitors": [{"name": m.get("name"), "width": m.get("width"), "height": m.get("height"), "scale": m.get("scale"), "focused": m.get("focused")} for m in mons],
        "capabilities": tools,
    }


def tool_switch_workspace(args):
    ws = int(args.get("workspace", 1))
    if ws < 1 or ws > 20:
        return {"ok": False, "error": "workspace must be between 1 and 20"}
    lua = f"if o and o.workspaces and o.workspaces.focus then o.workspaces.focus({ws})() else hl.dispatch(hl.dsp.focus({{ workspace = {lua_quote(str(ws))} }})) end"
    ok, msg = hypr_eval_or_dispatch(lua, ["workspace", str(ws)])
    return {"ok": ok, "workspace": ws, "result": msg}


def tool_focus_window(args):
    win = find_window(args.get("address"), args.get("class"), args.get("title"))
    if not win:
        return {"ok": False, "error": "No matching window found"}
    addr = win.get("address", "")
    lua = f"hl.dispatch(hl.dsp.focus({{ window = {lua_quote('address:' + addr)} }}))"
    ok, msg = hypr_eval_or_dispatch(lua, ["focuswindow", f"address:{addr}"])
    return {"ok": ok, "window": {"address": addr, "class": win.get("class"), "title": win.get("title"), "workspace": (win.get("workspace") or {}).get("id", 0)}, "result": msg}


def tool_move_window(args):
    ws = int(args.get("workspace", 1))
    follow = bool(args.get("follow", True))
    win = find_window(args.get("address"), args.get("class"), args.get("title"))
    if not win:
        return {"ok": False, "error": "No matching window found"}
    addr = win.get("address", "")
    follow_lua = "true" if follow else "false"
    lua = f"hl.dispatch(hl.dsp.window.move({{ workspace = {lua_quote(str(ws))}, follow = {follow_lua}, window = {lua_quote('address:' + addr)} }}))"
    ok, msg = hypr_eval_or_dispatch(lua, ["movetoworkspace" if follow else "movetoworkspacesilent", f"{ws},address:{addr}"])
    return {"ok": ok, "address": addr, "workspace": ws, "follow": follow, "result": msg}


def tool_launch_app(args):
    cmd = str(args.get("command", "")).strip()
    if not cmd:
        return {"ok": False, "error": "command is required"}
    ws = args.get("workspace")
    if ws is not None:
        tool_switch_workspace({"workspace": int(ws)})
        time.sleep(0.2)
    # Launch cleanly detached in background
    bin_alias = {
        "chrome": shutil.which("google-chrome-stable") or shutil.which("google-chrome") or shutil.which("chromium") or "google-chrome-stable",
        "google-chrome": shutil.which("google-chrome-stable") or shutil.which("google-chrome") or "google-chrome-stable",
        "antigravity": shutil.which("antigravity") or "antigravity",
    }
    lower = cmd.lower()
    if lower in bin_alias:
        argv = [bin_alias[lower]]
        if lower in ("chrome", "google-chrome"):
            argv.append("--new-window")
    else:
        argv = ["bash", "-lc", cmd]
    try:
        subprocess.Popen(argv, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        return {"ok": True, "launched": argv, "workspace": ws}
    except Exception as exc:
        return {"ok": False, "error": str(exc)}


def tool_screenshot(args):
    if not shutil.which("grim"):
        return {"ok": False, "error": "grim is not installed"}
    out_path = os.path.join(STATE_DIR, "screen.png")
    argv = ["grim"]
    output_name = args.get("monitor")
    if not output_name:
        mons = hypr_json("monitors") or []
        for m in mons:
            if m.get("focused"):
                output_name = m.get("name")
                break
    if output_name:
        argv += ["-o", str(output_name)]
    argv.append(out_path)
    rc, _, err = run_cmd(argv, timeout=10)
    if rc != 0:
        return {"ok": False, "error": err.strip() or "grim failed"}
    return {"ok": True, "path": out_path, "note": "Read this PNG with read_file to visually inspect the desktop."}


def tool_type_text(args):
    if not shutil.which("wtype"):
        return {"ok": False, "error": "wtype is not installed"}
    text = str(args.get("text", ""))
    if not text:
        return {"ok": False, "error": "text is required"}
    press_enter = bool(args.get("enter", False))
    argv = ["wtype", "--", text]
    rc, _, err = run_cmd(argv, timeout=8)
    if rc != 0:
        return {"ok": False, "error": err.strip() or "wtype failed"}
    if press_enter:
        run_cmd(["wtype", "-k", "Return"], timeout=5)
    return {"ok": True, "typedLength": len(text), "enter": press_enter}


def tool_clipboard(args):
    action = str(args.get("action", "get")).lower()
    if action == "set":
        if not shutil.which("wl-copy"):
            return {"ok": False, "error": "wl-copy is not installed"}
        text = str(args.get("text", ""))
        rc, _, err = run_cmd(["wl-copy"], timeout=5, input_bytes=text.encode("utf-8"))
        return {"ok": rc == 0, "error": err.strip() if rc != 0 else ""}
    if not shutil.which("wl-paste"):
        return {"ok": False, "error": "wl-paste is not installed"}
    rc, out, err = run_cmd(["wl-paste", "--no-newline"], timeout=5)
    return {"ok": rc == 0, "text": out[:4000] if rc == 0 else "", "error": err.strip() if rc != 0 else ""}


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
        "description": "Switch Hyprland to a target workspace number (1-10) using Omarchy's native Lua IPC.",
        "inputSchema": {
            "type": "object",
            "properties": {"workspace": {"type": "integer", "description": "Workspace number (1-10)"}},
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
        "description": "Launch a desktop app (e.g. 'chrome', 'antigravity', or any binary/command), optionally switching to a target workspace first.",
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
        "description": "Capture the focused Wayland monitor with grim and return the saved PNG path for multimodal visual inspection.",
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
        "description": "Read or write the Wayland clipboard via wl-paste / wl-copy.",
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
    method = req.get("method")
    req_id = req.get("id")
    params = req.get("params") or {}

    if method == "initialize":
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": params.get("protocolVersion") or "2024-11-05",
                "capabilities": {"tools": {}},
                "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
            },
        }
    if method == "notifications/initialized":
        return None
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
        name = params.get("name", "")
        arguments = params.get("arguments") or {}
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
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {"content": [{"type": "text", "text": json.dumps(res)}]},
            }
        except Exception as exc:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {"isError": True, "content": [{"type": "text", "text": str(exc)}]},
            }
    if req_id is None:
        return None
    return {
        "jsonrpc": "2.0",
        "id": req_id,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }


def main():
    stdin = sys.stdin.buffer
    while True:
        line = stdin.readline()
        if not line:
            break
        if line.startswith(b"Content-Length:"):
            length = int(line.split(b":", 1)[1].strip())
            while True:
                h = stdin.readline()
                if not h or h in (b"\r\n", b"\n"):
                    break
            raw = stdin.read(length)
            framed = True
        else:
            raw = line.strip()
            if not raw:
                continue
            framed = False
        try:
            req = json.loads(raw.decode("utf-8"))
        except Exception:
            continue
        resp = handle_request(req)
        if resp is not None:
            send_message(resp, framed)


if __name__ == "__main__":
    main()
