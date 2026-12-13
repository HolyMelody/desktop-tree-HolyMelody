#!/usr/bin/env python
# bench_ocr_phases.py —— 拆开 RapidOCR 的"冷启动"：到底是模型加载、图预处理，还是第一次推理。
#
# 背景：同一台机器上量到"冷启动 19–24 s、热态 7–8 s"，两者差 2–3 倍，之前只写了一句
# "冷启动更慢"，没有分项。这里把一次识别拆成五段分别计时，冷热差异就落在具体某一段上。
#
# 用法：
#   python bench_ocr_phases.py                 # 自己截屏（PIL ImageGrab，全屏）
#   python bench_ocr_phases.py --img shot.png  # 指定图
#   python bench_ocr_phases.py --runs 2        # 同一进程里连续识别几次（第 2 次起是热态）
#
# 输出一行 JSON：{ok, img, size, phases:{...}, runs:[...]}
import json
import sys
import time

def main():
    img = None
    runs = 3
    if "--img" in sys.argv:
        img = sys.argv[sys.argv.index("--img") + 1]
    if "--runs" in sys.argv:
        runs = int(sys.argv[sys.argv.index("--runs") + 1])

    t0 = time.perf_counter()
    phases = {}

    if img is None:
        from PIL import ImageGrab
        img = "bench_shot.png"
        ImageGrab.grab().save(img)
        phases["grabMs"] = round((time.perf_counter() - t0) * 1000)
    else:
        phases["grabMs"] = 0

    t = time.perf_counter()
    import onnxruntime  # noqa: F401
    phases["importOnnxMs"] = round((time.perf_counter() - t) * 1000)

    t = time.perf_counter()
    from rapidocr_onnxruntime import RapidOCR
    phases["importRapidMs"] = round((time.perf_counter() - t) * 1000)

    t = time.perf_counter()
    eng = RapidOCR()
    phases["constructMs"] = round((time.perf_counter() - t) * 1000)

    # 与 ocr_rapid.py 同口径的预处理：长边超过 1800 先缩放
    from PIL import Image
    t = time.perf_counter()
    im = Image.open(img)
    w, h = im.size
    long_side = max(w, h)
    max_side = 1800
    if long_side > max_side:
        scale = long_side / float(max_side)
        im2 = im.resize((max(1, int(w / scale)), max(1, int(h / scale))), Image.LANCZOS)
        src = img + ".small.png"
        im2.save(src)
    else:
        src = img
    prep_ms = round((time.perf_counter() - t) * 1000)
    phases["prepMs"] = prep_ms

    out = []
    for i in range(runs):
        t = time.perf_counter()
        result, elapse = eng(src)
        ms = round((time.perf_counter() - t) * 1000)
        out.append({"run": i + 1, "ms": ms, "lines": len(result or []),
                    "engineElapse": [round(float(x), 1) for x in (elapse or [])]})
    phases["totalColdMs"] = phases["importOnnxMs"] + phases["importRapidMs"] + phases["constructMs"] + prep_ms + out[0]["ms"]

    print(json.dumps({"ok": True, "img": img, "size": [w, h], "scaled": src != img,
                      "phases": phases, "runs": out}, ensure_ascii=False))
    return 0

if __name__ == "__main__":
    sys.exit(main())