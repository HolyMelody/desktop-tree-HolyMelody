#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""生成论文三张图（纯标准库，输出 SVG，无第三方依赖）。

数据全部来自 docs/方法谱系与代价测量.md 附录 C 的实测台账，
不引入任何未测量的量（特别是"覆盖率"这种没有统一口径的纵轴，不画）。

用法：python make_figs.py <输出目录>
"""
import sys, os, math

W, H = 860, 460
ML, MR, MT, MB = 92, 40, 54, 78


def esc(s):
    return (s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;"))


def head(title, sub):
    return [
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}" font-family="Segoe UI, Microsoft YaHei, system-ui, sans-serif">',
        f'<rect width="{W}" height="{H}" fill="#ffffff"/>',
        f'<text x="{ML}" y="28" font-size="17" font-weight="600" fill="#1a1a1a">{esc(title)}</text>',
        f'<text x="{ML}" y="46" font-size="12" fill="#6b7280">{esc(sub)}</text>',
    ]


def axes(x0, y0, x1, y1, xlabel, ylabel, yticks, ylabels, logy=True):
    out = [f'<line x1="{x0}" y1="{y1}" x2="{x1}" y2="{y1}" stroke="#9ca3af" stroke-width="1"/>',
           f'<line x1="{x0}" y1="{y0}" x2="{x0}" y2="{y1}" stroke="#9ca3af" stroke-width="1"/>']
    for v, lab in zip(yticks, ylabels):
        out.append(f'<line x1="{x0-5}" y1="{v}" x2="{x0}" y2="{v}" stroke="#9ca3af"/>')
        out.append(f'<text x="{x0-9}" y="{v+4}" font-size="11" fill="#4b5563" text-anchor="end">{esc(lab)}</text>')
        out.append(f'<line x1="{x0}" y1="{v}" x2="{x1}" y2="{v}" stroke="#e5e7eb" stroke-width="1"/>')
    out.append(f'<text x="{(x0+x1)/2}" y="{y1+40}" font-size="12" fill="#374151" text-anchor="middle">{esc(xlabel)}</text>')
    out.append(f'<text transform="translate(22,{(y0+y1)/2}) rotate(-90)" font-size="12" fill="#374151" text-anchor="middle">{esc(ylabel)}</text>')
    return out


def fig1(path):
    """一次观测的成本：同一台机器、同一时段，十个通道跨四个数量级。"""
    data = [
        ("win32 消息读 3 字段", 2.4, "#0ea5e9"),
        ("locate 单点定位", 12, "#0ea5e9"),
        ("常驻手单步", 16, "#0ea5e9"),
        ("pywinauto 26 节点", 52.5, "#0ea5e9"),
        ("抓图（进程内）", 250, "#22c55e"),
        ("Windows-MCP 整桌面", 2871, "#f59e0b"),
        ("系统 OCR（引擎内）", 2900, "#22c55e"),
        ("CDP 快照", 3900, "#f59e0b"),
        ("UIA 全树 dump 586 节点", 4400, "#0ea5e9"),
        ("RapidOCR 空闲", 7500, "#22c55e"),
        ("RapidOCR 争用", 29500, "#ef4444"),
    ]
    x0, y0, x1, y1 = ML, MT + 18, W - MR, H - MB
    lo, hi = 1.0, 40000.0

    def X(v):
        return x0 + (math.log10(v) - math.log10(lo)) / (math.log10(hi) - math.log10(lo)) * (x1 - x0)

    ticks = [1, 10, 100, 1000, 10000, 40000]
    labs = ["1 ms", "10", "100", "1 s", "10 s", "40 s"]
    out = head("图 1　一次观测的成本：同一台机、同一时段，跨四个数量级",
               "横轴对数；数据取自附录 C。颜色=通道族：蓝 UIA/消息，绿 视觉，橙 全桌面/协议，红 争用下的视觉")
    out += axes(x0, y0, x1, y1, "单次观测耗时（对数轴）", "通道", ticks, labs)
    for v, lab in zip(ticks, labs):
        out.append(f'<line x1="{X(v)}" y1="{y1}" x2="{X(v)}" y2="{y1+5}" stroke="#9ca3af"/>')
        out.append(f'<text x="{X(v)}" y="{y1+20}" font-size="11" fill="#4b5563" text-anchor="middle">{esc(lab)}</text>')
    n = len(data)
    for i, (name, v, color) in enumerate(data):
        y = y0 + 12 + i * ((y1 - y0 - 20) / (n - 1))
        out.append(f'<line x1="{x0}" y1="{y}" x2="{X(v)}" y2="{y}" stroke="{color}" stroke-width="2" opacity="0.35"/>')
        out.append(f'<circle cx="{X(v)}" cy="{y}" r="5" fill="{color}"/>')
        out.append(f'<text x="{x0+8}" y="{y-6}" font-size="11" fill="#374151">{esc(name)}</text>')
        txt = f"{v:g} ms" if v < 1000 else f"{v/1000:g} s"
        out.append(f'<text x="{X(v)+9}" y="{y+4}" font-size="11" fill="{color}" font-weight="600">{esc(txt)}</text>')
    out.append("</svg>")
    open(path, "w", encoding="utf-8").write("\n".join(out))


def fig2(path):
    """单步耗时的四种调用形态：区间图，端点都是实测值。"""
    rows = [
        ("一次性客户端（每步起 pwsh）", 2829, 5431, "#ef4444"),
        ("合批 K=20（一次进程跑 20 步）", 152, 216, "#f59e0b"),
        ("原生 handc 单发", 50, 163, "#0ea5e9"),
        ("原生 handc 合批 K=20", 34, 34, "#22c55e"),
        ("常驻手单步（热态）", 12, 97, "#22c55e"),
    ]
    x0, y0, x1, y1 = ML, MT + 18, W - MR, H - MB
    lo, hi = 5.0, 8000.0

    def X(v):
        return x0 + (math.log10(v) - math.log10(lo)) / (math.log10(hi) - math.log10(lo)) * (x1 - x0)

    ticks = [10, 100, 1000, 8000]
    labs = ["10 ms", "100 ms", "1 s", "8 s"]
    out = head("图 2　每一步要付多少：四种调用形态的单步耗时",
               "横轴对数；区间为该形态实测的 min–max，不是四分位。原生合批的 34 ms 是 682 ms / 20 步")
    out += axes(x0, y0, x1, y1, "单步耗时（对数轴）", "调用形态", ticks, labs)
    for v, lab in zip(ticks, labs):
        out.append(f'<line x1="{X(v)}" y1="{y1}" x2="{X(v)}" y2="{y1+5}" stroke="#9ca3af"/>')
        out.append(f'<text x="{X(v)}" y="{y1+20}" font-size="11" fill="#4b5563" text-anchor="middle">{esc(lab)}</text>')
    n = len(rows)
    for i, (name, a, b, color) in enumerate(rows):
        y = y0 + 26 + i * ((y1 - y0 - 40) / max(1, n - 1))
        out.append(f'<text x="{x0+8}" y="{y-10}" font-size="11" fill="#374151">{esc(name)}</text>')
        out.append(f'<line x1="{X(a)}" y1="{y}" x2="{X(b) if b > a else X(a)+2}" y2="{y}" stroke="{color}" stroke-width="7" stroke-linecap="round" opacity="0.55"/>')
        out.append(f'<circle cx="{X(a)}" cy="{y}" r="4" fill="{color}"/>')
        if b > a:
            out.append(f'<circle cx="{X(b)}" cy="{y}" r="4" fill="{color}"/>')
        lab = f"{a:g} ms" if b == a else f"{a:g}–{b:g} ms"
        if b >= 1000:
            lab = f"{a/1000:.1f}–{b/1000:.1f} s"
        out.append(f'<text x="{min(X(b)+10, x1-70)}" y="{y+4}" font-size="11" fill="{color}" font-weight="600">{esc(lab)}</text>')
    out.append("</svg>")
    open(path, "w", encoding="utf-8").write("\n".join(out))


def fig3(path):
    """节点数 vs 耗时：斜率的墙。"""
    pts = [(2, 16, "记事本窗口根", "#0ea5e9"),
           (20, 97, "离屏画图", "#22c55e"),
           (20, 149, "离屏写字板", "#22c55e"),
           (26, 52.5, "pywinauto 26 节点", "#0ea5e9"),
           (72, 344, "主桌面计算器", "#0ea5e9"),
           (82, 4400, "agent-desktop（截断 82）", "#f59e0b"),
           (571, 4142, "豆包 locate 全树", "#0ea5e9"),
           (586, 4400, "豆包 dump 全树", "#0ea5e9")]
    x0, y0, x1, y1 = ML, MT + 18, W - MR, H - MB
    xs, ys = 0, 600  # 节点数范围

    def X(v):
        return x0 + (v - xs) / (ys - xs) * (x1 - x0)

    def Y(v):
        return y1 - (v / 4800.0) * (y1 - y0)

    out = head("图 3　节点数 vs 耗时：7.5 ms/节点的斜率就是那堵墙",
               "实测点，纵轴线性。虚线为 (2,16)→(586,4400) 的连线，斜率 ≈7.5 ms/节点")
    out += axes(x0, y0, x1, y1, "窗口节点数", "耗时 (ms)",
                [Y(0), Y(1200), Y(2400), Y(3600), Y(4800)],
                ["0", "1200", "2400", "3600", "4800"])
    for v in [0, 100, 200, 300, 400, 500, 600]:
        out.append(f'<line x1="{X(v)}" y1="{y1}" x2="{X(v)}" y2="{y1+5}" stroke="#9ca3af"/>')
        out.append(f'<text x="{X(v)}" y="{y1+20}" font-size="11" fill="#4b5563" text-anchor="middle">{v}</text>')
    out.append(f'<line x1="{X(2)}" y1="{Y(16)}" x2="{X(586)}" y2="{Y(4400)}" stroke="#9ca3af" stroke-dasharray="6 5" stroke-width="1.5"/>')
    for n, t, name, color in pts:
        out.append(f'<circle cx="{X(n)}" cy="{Y(t)}" r="6" fill="{color}" opacity="0.85"/>')
        dx, dy = 10, -8
        if n > 400:
            dx, dy = -12, -12
        anchor = "end" if n > 400 else "start"
        out.append(f'<text x="{X(n)+dx}" y="{Y(t)+dy}" font-size="10.5" fill="#374151" text-anchor="{anchor}">{esc(name)}　{t:g} ms</text>')
    out.append(f'<text x="{X(300)}" y="{Y(3050)}" font-size="11" fill="#6b7280">常数项小、斜率固定：树越大越慢，换语言/换进程都不改这一项</text>')
    out.append("</svg>")
    open(path, "w", encoding="utf-8").write("\n".join(out))


if __name__ == "__main__":
    outdir = sys.argv[1] if len(sys.argv) > 1 else "."
    os.makedirs(outdir, exist_ok=True)
    fig1(os.path.join(outdir, "fig1-observe-cost.svg"))
    fig2(os.path.join(outdir, "fig2-step-dist.svg"))
    fig3(os.path.join(outdir, "fig3-nodes-time.svg"))
    print("written to", os.path.abspath(outdir))