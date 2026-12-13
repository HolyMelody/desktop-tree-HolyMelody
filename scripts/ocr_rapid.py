#!/usr/bin/env python
# ocr_rapid.py — RapidOCR（PaddleOCR 模型的 onnx 轻量版）离线识别，输出格式与 ocr.ps1 完全一致：
#   [{"t":"文字","x":左上X,"y":左上Y,"w":宽,"h":高}]
#
# 两种跑法：
#   一次性：  python ocr_rapid.py --img shot.png
#   常驻服务：python ocr_rapid.py --serve --port 8791     # 模型只加载一次，冷启动 7s -> 之后每次 ~3s
#
# 服务接口：
#   GET  /ping                -> {"ok":true,"engine":"rapidocr"}
#   POST /ocr   {"path":"..."} -> [ {t,x,y,w,h}, ... ]
import json
import sys
import os
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.stdout.reconfigure(encoding="utf-8", errors="replace")

_engine = None
_lock = threading.Lock()


def get_engine():
    global _engine
    if _engine is None:
        from rapidocr_onnxruntime import RapidOCR
        _engine = RapidOCR()
    return _engine


def rows_of(path, max_side=1800):
    """大图先缩到 max_side 以内再识别，坐标按比例还原。
    2240px 的窗口直喂要 ~8s，缩到 1800 只要 ~3s，中文字号本来就够大，召回不掉。"""
    scale = 1.0
    src = path
    try:
        from PIL import Image
        im = Image.open(path)
        w, h = im.size
        long_side = max(w, h)
        if long_side > max_side:
            scale = long_side / float(max_side)
            im2 = im.resize((max(1, int(w / scale)), max(1, int(h / scale))), Image.LANCZOS)
            src = path + ".small.png"
            im2.save(src)
    except Exception:
        scale = 1.0
        src = path

    eng = get_engine()
    with _lock:
        result, _elapse = eng(src)
    if src != path:
        try:
            os.remove(src)
        except Exception:
            pass
    out = []
    for item in (result or []):
        box, text, score = item[0], item[1], item[2]
        if not text:
            continue
        try:
            if float(score) < 0.4:
                continue
        except Exception:
            pass
        xs = [p[0] * scale for p in box]
        ys = [p[1] * scale for p in box]
        x1, x2, y1, y2 = min(xs), max(xs), min(ys), max(ys)
        out.append({
            "t": text,
            "x": int(x1), "y": int(y1),
            "w": int(x2 - x1), "h": int(y2 - y1),
        })
    out.sort(key=lambda r: (r["y"], r["x"]))
    return out


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def _send(self, obj, code=200):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/ping"):
            self._send({"ok": True, "engine": "rapidocr"})
        else:
            self._send({"ok": False, "error": "use POST /ocr"}, 404)

    def do_POST(self):
        if not self.path.startswith("/ocr"):
            self._send({"ok": False, "error": "not found"}, 404)
            return
        try:
            n = int(self.headers.get("Content-Length") or 0)
            req = json.loads(self.rfile.read(n) or b"{}")
            path = req.get("path")
            if not path or not os.path.exists(path):
                self._send({"ok": False, "error": "no such file: %s" % path}, 400)
                return
            self._send(rows_of(path, int(req.get("max_side") or 1800)))
        except Exception as e:
            self._send({"ok": False, "error": "%s: %s" % (type(e).__name__, e)}, 500)


def main():
    if "--serve" in sys.argv:
        port = 8791
        if "--port" in sys.argv:
            port = int(sys.argv[sys.argv.index("--port") + 1])
        try:
            get_engine()          # 先热起来，避免第一次请求撞冷启动
        except Exception as e:
            print(json.dumps({"ok": False, "error": str(e)}), flush=True)
            return 1
        # 关键：Windows 上 SO_REUSEADDR 会让多个进程"同时"绑定同一端口，谁的连接不确定。
        # 关掉它，端口被占就直接失败，由调用方换端口——不会出现"服务看着起来了但请求跑到别人那儿"。
        class Srv(ThreadingHTTPServer):
            allow_reuse_address = False

        try:
            srv = Srv(("127.0.0.1", port), Handler)
        except OSError as e:
            print(json.dumps({"ok": False, "error": "port %d busy: %s" % (port, e)}), flush=True)
            return 4
        srv.daemon_threads = True
        print(json.dumps({"ok": True, "serving": port}), flush=True)
        srv.serve_forever()
        return 0

    img = None
    if "--img" in sys.argv:
        img = sys.argv[sys.argv.index("--img") + 1]
    if not img:
        print(json.dumps({"ok": False, "error": "usage: --img <png> | --serve [--port N]"}))
        return 2
    try:
        print(json.dumps(rows_of(img), ensure_ascii=False), flush=True)
        return 0
    except Exception as e:
        print(json.dumps({"ok": False, "error": "%s: %s" % (type(e).__name__, e)}, ensure_ascii=False))
        return 1


if __name__ == "__main__":
    sys.exit(main())