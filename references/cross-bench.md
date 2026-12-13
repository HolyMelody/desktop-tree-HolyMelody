# 跨方案同题实测：怎么跑、怎么加一个引擎

脚本：`bench\bench_rivals.py`。题目固定为记事本上的"观察 → 写入 → 读回"，不调模型、不联网。

## 环境

独立虚拟环境，不污染全局 Python（放在仓库外，不入库）：

```
C:\Users\xyh\Doubao\skills\_rivals\venv\Scripts\python.exe
```

重建：

```powershell
uv venv C:\Users\xyh\Doubao\skills\_rivals\venv --python 3.13
uv pip install --python C:\Users\xyh\Doubao\skills\_rivals\venv\Scripts\python.exe pywinauto windows-mcp==0.8.5
```

## 跑

```powershell
$py = 'C:\Users\xyh\Doubao\skills\_rivals\venv\Scripts\python.exe'
Start-Process notepad

# pywinauto 两后端 + 动作复读（快）
& $py C:\Users\xyh\Doubao\skills\desktop-tree-HolyMelody\bench\bench_rivals.py --runs 3 --skip-mcp

# 加上 Windows-MCP（整桌面状态，单次 3–20 s）
& $py ...\bench_rivals.py --runs 1
```

## 读数纪律

- 只比**同一根、同一字段集**下的观察耗时。记事本：窗口根 2 节点（`hand`）、26 节点（pywinauto/uia）、
  17 节点（agent-desktop 进程根）。节点数不同，耗时不具可比性。
- **首次读数单独记**：冷启动含提供程序初始化，本机 8.8 s（hand）/ 21.6 s（Windows-MCP 首调）。
- 成功率一起看，快而失败率高的通道没有意义。

## 已测（2026-12-13，同一记事本 `w-203031718`，CPU 约 100%）

| 引擎 | 族 | 观察（中位） | 动作 | 复读 | 成功 | 动指针 |
|---|---|---|---|---|---|---|
| 本仓库 `hand.ps1` | 语义 + 消息 | 10 ms（2 节点） | 3 ms | 2 ms | 20/20 | 否 |
| pywinauto / win32 | 消息 | 2.4 ms（3 节点） | 25–34 ms | 1.2–6.5 ms | 3/3 | 否 |
| pywinauto / uia | 语义 | 52.5 ms（26 节点） | 未成（无 ValuePattern） | — | — | 否 |
| Windows-MCP 0.8.5 | 语义 + 可选视觉 | 2871 ms（整桌面 3 窗口，16 KB） | 标号→坐标→真输入 | — | — | 是 |
| agent-desktop 1.4.0 | 语义（node） | 1400–5600 ms | 780–960 ms | 760–780 ms | 60/60 | 否 |

## 加一个引擎

1. 装进 `_rivals\venv`，不要装全局。
2. 在脚本里加一个 `bench_<name>(hwnd, runs)`：连窗口、读一次、写一次读回，三件事就够。
3. `--runs 3` 取中位，把数字写进上表，并注明根与字段集。
4. 需要模型或 GPU 的（OmniParser / UI-TARS / Agent-S / UFO²）不要装：在文档里标"未装 + 原因"，
   比装了跑不动更有信息量。