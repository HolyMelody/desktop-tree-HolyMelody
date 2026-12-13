"""跨方案同题实测：同一台机器、同一个窗口、同一件事，量出各引擎的代价。

被测对象（均为"语义优先"这一族，不需要模型、不联网）：
  1. pywinauto / uia    —— Python，UIA 后端，最接近"库级 UIA"的基线
  2. pywinauto / win32  —— Python，直接发 Win32 消息（WM_SETTEXT），最省的一族
  3. windows-mcp 0.8.5  —— Python，MCP 服务形态，UIA 树 + 可选视觉/标注

题目固定为记事本：
  T1 观察：连上窗口，枚举后代，记录节点数与耗时
  T2 动作 + 复读：写入固定串，再读回比对
指针位移与前台切换不在这里测（pywinauto 的 type_keys 会走键盘，本脚本不使用它）。

用法：
  & C:\\Users\\xyh\\Doubao\\skills\\_rivals\\venv\\Scripts\\python.exe C:\\Users\\xyh\\Doubao\\skills\\desktop-tree-HolyMelody\\bench\\bench_rivals.py
  & ... bench_rivals.py --runs 5 --json
"""

import argparse
import ctypes
import json
import statistics
import time

USER32 = ctypes.windll.user32


def find_notepad():
    hits = []

    @ctypes.WINFUNCTYPE(ctypes.c_bool, ctypes.c_void_p, ctypes.c_void_p)
    def cb(hwnd, _):
        if not USER32.IsWindowVisible(hwnd):
            return True
        buf = ctypes.create_unicode_buffer(256)
        USER32.GetWindowTextW(hwnd, buf, 256)
        if "记事本" in buf.value:
            hits.append(hwnd)
        return True

    USER32.EnumWindows(cb, 0)
    if not hits:
        raise SystemExit("没有找到记事本窗口，先打开一个")
    return hits[0]


def stat(xs):
    xs = sorted(xs)
    return {
        "n": len(xs),
        "median_ms": round(statistics.median(xs), 1),
        "min_ms": round(xs[0], 1),
        "max_ms": round(xs[-1], 1),
    }


def bench_pywinauto(hwnd, backend, runs):
    from pywinauto import Application

    obs, nodes = [], None
    for _ in range(runs):
        t = time.perf_counter()
        app = Application(backend=backend).connect(handle=hwnd)
        dlg = app.window(handle=hwnd)
        nodes = len(dlg.descendants())
        obs.append((time.perf_counter() - t) * 1000)
    return {"observe": stat(obs), "nodes": nodes}


def bench_pywinauto_action(hwnd, runs):
    """win32 后端：set_edit_text 走 WM_SETTEXT，window_text 走 WM_GETTEXT。"""
    from pywinauto import Application

    app = Application(backend="win32").connect(handle=hwnd)
    dlg = app.window(handle=hwnd)
    edit = dlg.child_window(class_name="Edit")
    if not edit.exists(timeout=1):
        edits = [
            item for item in dlg.descendants()
            if "EDIT" in (item.element_info.class_name or "").upper()
        ]
        if not edits:
            raise RuntimeError("no Edit control found below the explicit target HWND")
        edit = edits[0]
    act, ver, ok = [], [], 0
    for i in range(runs):
        want = f"rival-{i}"
        t = time.perf_counter()
        edit.set_edit_text(want)
        act.append((time.perf_counter() - t) * 1000)
        t = time.perf_counter()
        got = edit.window_text()
        ver.append((time.perf_counter() - t) * 1000)
        ok += got == want
    return {"act": stat(act), "verify": stat(ver), "ok": ok, "n": runs, "via": "WM_SETTEXT/WM_GETTEXT"}


def bench_mcp(runs):
    from windows_mcp.desktop.service import Desktop

    d = Desktop()
    obs, win_count = [], None
    for _ in range(runs):
        t = time.perf_counter()
        st = d.get_state(use_annotation=False, use_vision=False, use_dom=False, use_ui_tree=True)
        obs.append((time.perf_counter() - t) * 1000)
        win_count = len(st.windows)
    return {"observe": stat(obs), "windows": win_count, "chars": len(repr(st))}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--skip-mcp", action="store_true")
    ap.add_argument("--hwnd", type=lambda value: int(value, 0), help="explicit target HWND; requires --skip-mcp")
    args = ap.parse_args()

    if args.hwnd is not None:
        if not args.skip_mcp:
            ap.error("--hwnd requires --skip-mcp because Windows-MCP scans the whole desktop")
        if not USER32.IsWindow(ctypes.c_void_p(args.hwnd)):
            ap.error("--hwnd does not identify a live window")
        hwnd = args.hwnd
        target = "explicit_hwnd"
    else:
        hwnd = find_notepad()
        target = "visible_notepad"
    out = {"hwnd": hwnd, "target": target, "runs": args.runs}

    out["pywinauto_uia"] = bench_pywinauto(hwnd, "uia", args.runs)
    out["pywinauto_win32"] = bench_pywinauto(hwnd, "win32", args.runs)
    out["pywinauto_win32_action"] = bench_pywinauto_action(hwnd, max(3, args.runs))
    if not args.skip_mcp:
        out["windows_mcp"] = bench_mcp(min(2, args.runs))

    print(json.dumps(out, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
