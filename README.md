# desktop-tree-HolyMelody

让 AI 在不抢鼠标、不切窗口的前提下看清 Windows 桌面，找到控件，并把动作落下去。

这不是一个「让模型看截图然后猜坐标」的方案。它先走系统语义接口，只有在语义接口真的给不出答案时才降级到视觉，所有推理留给你自己的 agent，**不消耗任何模型 API**。

## 四层观察，一层比一层贵

| 层 | 命令 | 成本 | 拿得到 | 拿不到 |
|---|---|---|---|---|
| 结构 UIA | `look.ps1` | 1–6 KB 文本 | 控件、角色、状态、可执行动作 | 自绘窗口、无名元素、图标含义 |
| 语义 CDP | `cdp.ps1` | 一次 WebSocket | Chromium 的 DOM 级语义 + 精确坐标 + 无焦点点击 | 非 Chromium、纯 canvas |
| 文字 OCR | `see.ps1` | 2.4 s / 7 s | 画面上任何文字 + 坐标 | 图标、开关状态 |
| 自己看 | `shot.ps1` + 读图 | 一张图 | 图标、布局、视觉状态 | 像素级控件边界 |

`look.ps1` 按 UIA → CDP → OCR 的顺序自动降级，命中即停。

## 实测读数

同一台机器（Windows 10 22H2、150% 缩放、agent-desktop 1.4.0）：

| 项目 | 读数 |
|---|---|
| 记事本 UIA | 17 refs，5 次一致 |
| 百度网盘 UIA | 0 → 127（Chromium 懒构建，重试即解法）；也常报 `ACTION_FAILED` 薄树 / `TIMEOUT` |
| 豆包 UIA | 76–114 波动，`complete:false`，3.4–6.8 s |
| Clash（egui）UIA | 恒 0，只能视觉 |
| UIA 延迟重尾 | 同一原生对话框 0.66 s / 1.03 s / 7.83 s（12 倍差） |
| 骨架快照 | 3.19 s，只 2 个节点且容器无 ref（省不了钱，也没法下钻） |
| 系统 OCR（2240×1354） | 2.4–3.4 s，101–118 行 |
| RapidOCR 常驻热 | 7–8 s（空闲）/ 29–30 s（同机有 Electron 负载），98 行 |
| PrintWindow 抓图 | 5/5 窗口拿到非黑图，物理像素原图，4.6 s |
| 后台 UIA 点击 | 命中，前台窗口不变 |
| CDP 点击 | 命中，不动系统鼠标指针；3 次里 1 次会把目标窗口提到前台 |
| 观测确定性（豆包静止窗口 10 次） | refs 38–87（2.3 倍波动），complete 恒 false，identity_unproven 恒 true |
| 长流程（记事本 20 步 × 3 轮） | 60/60 全通，单步 2.4–2.8 s |
| 常驻手单步（记事本，20 步 × 3 轮） | **24.0 ms**（空闲）/ **25.6 ms**（CPU 100% 负载，去掉首次 dump）；p_hat 1.0 |
| 常驻手 vs 每步起进程 | 2.4–2.8 s → 24–26 ms，固定开销摊掉约 94–117 倍 |
| 大树仍慢（豆包 586 节点） | `hand` 3.9–4.7 s，与 `agent-desktop` 4.2–4.7 s 同量级；慢在逐节点跨进程，不在启动 |
| 提供程序侧定位（`locate -Name`） | **9–16 ms** 命中（负例 132–144 ms），比整树 dump 快 250–400 倍 |
| 常驻手资源 | WS 156 MB / 私有 74 MB；空闲 CPU ≈ 0；首次请求约 1.0 s |
| 同一窗口换根节点 | 记事本：窗口根 2 节点（`Edit` 为 `Pane`、无 ValuePattern，只能 `WM_SETTEXT`）/ 进程根 17 节点 |
| 同题对照（五个引擎，同一记事本） | 本仓库 16 ms/步 · pywinauto/win32 2.4 ms（3 节点）· pywinauto/uia 52.5 ms（26 节点）· Windows-MCP 0.8.5 2871 ms（整桌面 3 窗口，冷启动 21.6 s）· agent-desktop 1.4–5.6 s；见 `docs/跨方案同题实测.md` |
| 端到端 vs 引擎内 | 引擎内 16 ms/步，而 CLI 客户端一次往返 4.0–5.4 s（`pwsh` 冷启动 2.2–2.6 s、node 0.71 s、python 0.39 s）——瓶颈在"每步起进程"，不在 UIA |
| 合批 K=20（`hand-batch.ps1`） | 一次进程 20 步：引擎内 283–285 ms（中位 13–14 ms），墙钟 3.0–4.3 s → **152–216 ms/步**，比 K=1 快 **16–23 倍**；天花板仍是 13 ms/步 |
| 原生客户端 `handc`（Rust，137 KB） | 单步 **62–71 ms**（纯启动 68 ms，往返≈0）；`--batch` 20 步 **34 ms/步**，20 步墙钟 **0.68 s**（≈125 倍于一次一步） |
| 提权通道往返 | `01-self-test.ps1` 走计划任务：`isAdmin:true, exit:0`，**556 ms**；ACL 收紧 **1985 ms** |
| Excel COM（`E:\考公` 只读） | 42 文件 123 s；`Open` 中位 555 ms（p90 7553）；表头不在首行 23/41；假维度 2 个（15751 列 / 1048576 行） |

## 依赖

- `agent-desktop` 1.4+（提供 UIA 快照与动作）
- PowerShell 7（`pwsh`）；`ocr.ps1` 需要 Windows PowerShell 5.1 跑 WinRT
- node 22+：只有 CDP 层需要（用内置 WebSocket，不装 npm 包）
- python + `rapidocr_onnxruntime`：只有 RapidOCR 升级层需要；找不到就自动只用系统 OCR

## 快速开始

```powershell
$s = "$env:USERPROFILE\Doubao\skills\desktop-tree-HolyMelody\scripts"

# 装完先跑这条：四组自检，默认只读，不通过会指出坏在哪一层
pwsh -NoProfile -File "$s\doctor.ps1"

# 看一眼这个窗口有什么
pwsh -NoProfile -File "$s\look.ps1" -App 'notepad.exe'

# 找某个词，UIA 没有就自动走 CDP / OCR
pwsh -NoProfile -File "$s\look.ps1" -App 'Doubao.exe' -Match '置顶'

# 只看视觉层，物理像素抓图 + 系统 OCR
pwsh -NoProfile -File "$s\see.ps1" -Window 'w-348456106' -Match '新工作任务'

# 分型：原生 / Chromium / 无树
pwsh -NoProfile -File "$s\probe.ps1" -App 'clash-desktop-ui.exe'

# 路由：这个窗口该走哪条通道（含实测耗时、CDP 是否可达、常驻手在不在）
pwsh -NoProfile -File "$s\route.ps1" -Window 'w-348456106'

# 0 号通道：这事有没有命令行/COM 接口，有就别碰界面
pwsh -NoProfile -File "$s\route.ps1" -Action git

# 常驻手：一个进程挂住，之后每步只付管道往返
pwsh -NoProfile -File "$s\hand.ps1" -Serve
pwsh -NoProfile -File "$s\bench-hand.ps1" -Runs 3 -Steps 20

# 动手前过闸门
pwsh -NoProfile -File "$s\guard.ps1" -Text '删除某个目录'
```

## 目录

```
SKILL.md              技能说明：分型表、参数速查、边界
scripts\
  doctor.ps1          装机自检：四组检查，只读；-Deep 加跑三条实路径
  look.ps1            四级阶梯入口
  route.ps1           通道路由：类名/Chromium/CDP/UIA 实测耗时 → 该走哪层；`-Action` 查 0 号通道
  hand.ps1            常驻手：命名管道 + UIA 读取 + 分级语义动作（value / wm_text）
  bench-hand.ps1      常驻手单步基准（单进程循环，记录当时 CPU 与可用内存）
  dump.ps1            UIA 控件表压缩（带 ref）
  probe.ps1           窗口分型探针
  see.ps1             视觉层（抓图 + OCR）
  capture.ps1         PrintWindow 物理像素抓图
  ocr.ps1             Windows.Media.Ocr 入口（PS 5.1）
  ocr_rapid.ps1       RapidOCR 入口（自动拉起常驻服务）
  ocr_rapid.py        RapidOCR 一次性 / HTTP 服务
  cdp.ps1             CDP 语义树与无焦点点击
  cdp-tree.mjs        CDP 协议实现（node 22）
  shot.ps1            截图给自己看
  recall.ps1          跨会话记忆
  guard.ps1           风险闸门
references\
  electron.md         Chromium / Electron 三型分型与三种解法
  sources.md          UFO²、OmniParser、Windows-Use 等方案拆解
docs\
  安装自检.md           doctor.ps1 的判据表、四态语义与复跑口径
  方法谱系与代价测量.md   长文：六族方法谱系、代价模型、公开基准对照、可缝合零件
  长流程与观测稳定性.md   20 步 × 3 轮、三类状态突变的实验设计
  常驻手实测.md          hand 的单步代价、大树仍慢、提供程序侧定位、资源账
notes\                每台机器的本地状态（端口号、python 路径）
```

## 边界，说清楚

- **隐藏桌面不可用**：`CreateDesktop` 在本机哪怕是计划任务起的干净进程也返回 87，与 agent 沙箱无关。
- **客户端版 Windows 只有一个交互会话额度**，所以"无人值守（独占会话）"做不到；能做的是"后台语义操作"。
- **CDP 只能连带着 `--remote-debugging-port` 启动的进程**，已在跑的 Electron 应用事后开不了端口；端口无鉴权，只绑回环。
  新版 Chrome/Edge 还会对**默认资料目录**静默忽略该端口，必须另给 `--user-data-dir`；
  `agent-desktop launch --cdp` 不带资料目录，因此在本机 30 s 后超时失败，别用它起浏览器。
- **ref 只在本次快照有效**，跨调用会 `STALE_REF`，重新取表而不是重试。
- 截图与 OCR 结果含屏幕内容，按敏感数据处理，临时文件默认即用即删。

## 出处

`references\electron.md` 与 `references\sources.md` 里逐条标了文档出处与可复现命令。凡称"实测"的读数都能用同目录脚本重跑。

## 产品验收

复跑隔离的文件、原生 UI、窗口恢复、MCP、策略路由、档案治理和负向基线：

    pwsh -NoProfile -File "$env:USERPROFILE\Doubao\skills\desktop-tree-HolyMelody\bench\product_baseline.ps1"

验收条件、测量边界和未覆盖项见 docs\产品验收路线.md。

强模型可选接本机 MCP stdio 适配器：mcp\desktop_tree_mcp.ps1。它提供只读 inspect_window 与带只读状态判据的 run_verified_task。接入前阅读 mcp\README.md。MCP Host 需在每次可能改变状态的工具调用前征得用户确认。接口自身不等于真实模型对照结果。

## 源代码分发包

用 pwsh 7 生成 ZIP、SHA-256 清单和摘要，并在临时目录解压逐项校验：

```powershell
pwsh -NoProfile -File .\bench\package_release.ps1 -OutputDirectory "$env:TEMP\desktop-tree-release-check"
```

输出目录必须尚不存在且位于仓库外。打包要求 Git 工作树和暂存区干净，只收录当前提交的跟踪文件，并在清单内记录提交号。解压复读只验证包内文件与清单一致，不代表干净 Windows 安装、升级或回滚已验收。

当前脚本文档示例仍按 %USERPROFILE%\Doubao\skills\desktop-tree-HolyMelody 安装路径编写。换路径解压可运行部分脚本，但 doctor 会对目录位置/名称发出 WARN，文档命令中的固定路径也需要相应调整。源码 ZIP 目前是可校验归档，不承诺任意目录即用。
