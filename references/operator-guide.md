# Desktop-tree 操作手册

本手册整理跨应用的路由与操作细节；Codex Skill 入口见根目录的 SKILL.md。先按任务选择最低成本、且能独立核验结果的通道，再按需要降级。复用已确认的会话、窗口 id、应用档案和批处理入口；不要每步重启服务或全树扫描。

## 常用入口与结果

已知任务类型时直接调用，无需先跑 doctor 或 route：

    & "$s\look.ps1" -App 'notepad.exe' -Match '设置' -Json
    & "$s\look.ps1" -Window 'w-1234' -Match '设置' -Json
    & "$s\route.ps1" -Action excel -Json
    & "$s\fastsh.ps1" -Commands @('rg -n TODO src', 'fd -e md docs')

$s 指向已安装 Skill 的 scripts 目录；上面的 & 调用可放在同一个 PowerShell 7 会话中，避免每行再启动一个 pwsh。重复 GUI 任务转到下文 hand/drive；单次读窗口用 look，不再先 route 再 look。

look 的 JSON 结果保留各层字段，并提供共享入口字段：

| 字段 | 用法 |
|---|---|
| schema_version、channel、window/target | 识别结果版本、实际使用的通道和已解析窗口。App 只解析一次，后续观察固定到同一窗口；多窗口匹配需显式 -Window。 |
| items、matched | 实际返回的内容与命中数；没有 -Match 时 matched 为 null。UIA 引用仍以所属快照为准。 |
| status | matched：命中目标；observed：无匹配条件的观察完成；needs_review：未能确认所需目标；error：读取失败。 |
| needs_review、uncertainty | 标出需补充观察的情况；ok 不代表请求的 GUI 动作已成功。 |
| next | 下一条只读建议的脚本和参数；需要时执行，不自动派发动作。 |

显式 -CdpPort 表示调用者已经核对端点属于目标应用；给了 -Match 时优先尝试它，不再扫描 9222–9225 等无关端口。未指定端点时做一次有界 UIA，再按需要转 OCR；已知自绘界面可 -Vision 直接跳过 UIA。需要图标或开关状态时用 shot.ps1；OCR 没有命中不证明目标不存在。

按需定位下文：快速路由、语义观察 look、常驻手 hand、离屏桌面 offscreen、视觉层 see、Chromium/CDP、动作、任务级 drive。历史测量只说明记录中的应用和负载，不证明当前性能。维护子进程截止和 JSON 解析时改共享 scripts/tool-runtime.ps1，避免在 dump/route 中各维护一份逻辑。

## 快速路由

| 任务 / 应用线索 | 首选通道 | 何时降级或换路 | 典型入口 |
|---|---|---|---|
| 文件、文本、代码、批量处理，或应用已有确定 CLI/API | 原生命令或 API；多条独立命令可批处理 | 没有稳定接口且任务确实发生在 GUI 内，再走桌面通道 | 应用 CLI；route.ps1 -Action 解析命令/COM 能力 |
| Office 文档与工作簿 | 文件格式库、应用 CLI 或已注册的 Office COM | COM 不可用、任务依赖当前 GUI 状态时，转 UIA/视觉 | Word/Excel/PowerPoint COM；route.ps1 -Action word、excel、ppt |
| 已运行且开放调试端口的 Chromium/Electron | CDP 语义树与 DOM 状态 | 没有现成端口时不重启用户应用造端口；用 UIA，或自绘/canvas 时用 OCR/截图 | scripts/cdp.ps1 -Port <port> |
| 原生 Windows 控件、重复读写或多步 GUI 任务 | 复用 hand.ps1 -Serve；先 locate，按需读局部/整树 | 不驻留时用 hand-batch.ps1；任务级流程用 drive.ps1；语义不足再换路 | scripts/hand.ps1、scripts/hand-batch.ps1、scripts/drive.ps1 |
| 传统 Win32 控件没有合适 UIA pattern | 对已确认控件尝试 hand 支持的 WM_SETTEXT/WM_GETTEXT 或 post 消息点击 | 应用不接受消息、句柄不明确或需要真实输入时，转可见输入；消息已发不等于操作成功 | hand.ps1 / handc 对应操作 |
| Win32 应用须在用户桌面之外运行 | offscreen.ps1 + handc 的 UIA 语义通道 | 自绘界面、坐标输入、UWP、跨桌面消息不适用；转到当前桌面的视觉通道 | scripts/offscreen.ps1 |
| 自绘界面、canvas、图标/布局或 UIA 无有用控件 | see.ps1 OCR 读字；shot.ps1 截图辨图标与状态 | OCR 不能识别所需状态或操作未生效时，使用当前可用的视觉交互；Computer Use 是可选项 | scripts/see.ps1、scripts/shot.ps1 |

fastsh 是命令批处理器，不提供 UIA、COM 或窗口操作；handc 是 hand 管道客户端，不是通用桌面代理。当前 hand 实现的 MSAA/LegacyIAccessible 路径尚不可用；遇到 NO_PATTERN 时按降级路线处理，不要把 MSAA 写成已支持能力。细节见 [fastsh 说明](fastsh.md)。

## 复用 Windows-MCP 与其他外部后端

先看当前 Host 实际暴露的工具与参数；包已安装、工具已连接、目标任务已验证是三种不同状态。已有可用工具时直接复用，不再包装一层 MCP 客户端或复制服务代码。

| 后端 | 何时选用 | 执行规则 |
|---|---|---|
| Windows-MCP | 已连接的服务能提供所需窗口状态、截图、输入、等待状态或剪贴板接口时 | 按当前 schema 选择最小读取；只看图时，若提供 Screenshot 或 Snapshot 的 use_ui_tree=false，就跳过控件树提取。支持 display 选择时只读所需显示器，不要每步都抓全桌面。 |
| pywinauto | 已有 Python 环境，需要 Win32/UIA 定位，或现有 hand 路径缺少所需信息时 | 绑定已确认的 HWND；传统控件可选 win32，需要 UIA 时再选 uia。复用解释器与连接，动作后重新读回。 |
| Terminator、FlaUI、Windows-Use 等 | 已有安装或当前 Host 工具能补足定位与动作能力时 | 按实际后台语义或可见输入能力选择；未暴露时不宣称可调用，不自动启动另一套代理循环。 |

Windows-MCP 的元素 label 属于它自己的快照，不能与 agent-desktop ref、hand 引用或 DOM id 混用。界面变化后重新定位；跨后端核验时用窗口/进程、控件名称与实际状态重新关联。Click/Move/Type/Shortcut 等输入可能移动指针或改变焦点，不能因为走 MCP 就视为后台操作。结果不明的动作先核验，再决定是否换路。

本机 _rivals 环境的包元数据为 windows-mcp 0.8.5；本次只静态读取源码，发现 Snapshot/Screenshot 可控制 UI 树与显示器读取，但这不能替代运行确认或证明发行版一致。当前会话未暴露 Windows-MCP 工具，尚未完成真实 Host 接入。仓库自己的 mcp/desktop_tree_mcp.ps1 与 CursorTouch/Windows-MCP 是不同实现。旧版整桌面耗时只作历史记录，不据此排除其他版本。来源与整合状态见 [来源记录](sources.md)。

## 快速、低干扰并且可核验

1. 先判断任务需要的是数据/命令，还是 GUI 状态。复用已知应用档案、进程/窗口 id、常驻 hand 会话和已核对的 CDP 端点；doctor.ps1 只用于环境变化或故障诊断，不是每次使用的前置步骤。
2. GUI 中只查所需节点：优先 locate，随后按需读局部；整窗 dump/look 只在需要理解整窗时用。route.ps1 对新鲜档案或已识别的 hand/CDP 快路可跳过 UIA；需要有界 UIA 诊断时显式加 -ProbeUia。CDP 端口可达只说明有候选页面，必须先匹配页面与目标应用，窗口关联才算确认。route.ps1 -Action 是 CLI/COM 能力解析。
3. 可满足任务的后台语义动作优先，但按应用行为判断是否无焦点/无指针影响。UIA ValuePattern 和受支持的窗口消息可后台执行；post 点击可能被忽略。CDP 点击也要核实焦点影响。cursor/SendInput 和截图后的坐标输入会影响用户桌面。
4. 每次动作后独立读回：重新读取目标值/控件状态、应用 API/状态文件，或新截图。ok、delivered、消息发送成功只说明请求已派发。状态改变后重取 ref；坐标要绑定当前截图、窗口边界、DPI 和坐标空间。
5. 一次有界 UIA 读取超时后，不重复读取同一整棵树。仅在已知正在加载时做一次有理由的短重试；否则转已有 CDP、OCR/截图或可见交互，并说明仍无法确认的部分。不要对结果不明的 toggle、提交或发送操作盲目重试。

区分窗口发现失败、状态目录 ACL、目标完整性级别/UIPI、完整快照中没有有用控件、超时和部分快照。PERM_DENIED 或空结果本身不能证明目标拒绝访问；以对应错误、状态字段和受控比较为证据。agent-desktop 的 private file DACL grants an untrusted principal 指状态根目录诊断，不等于目标窗口提权问题。窗口解析见 scripts/resolve-window.ps1，环境诊断见 doctor.ps1。

NotchMon 管理页曾观察到 UIA 没有可用控件，可作为视觉降级的验收案例：先看截图，执行一个有界动作，再用应用状态/API 或新截图独立核验。这个案例不改变其他应用的首选路由；Computer Use 可用时是视觉通道选项，不是所有软件的默认入口。

当前 agent-desktop 默认状态目录为 %LOCALAPPDATA%\desktop-tree\agent-desktop，已有 AGENT_DESKTOP_HOME 优先。下文裸 agent-desktop 示例实际执行时使用 pwsh -NoProfile -File "$skillRoot\scripts\ad.ps1" 代替，保证快照和动作读取同一目录。显式 home 必须在二者共同父进程中设置。doctor 的 rt.ad.state 会实际检查 status 的 state_root_privacy.ok；版本成功不证明 UIA 成功。旧目录不迁移、不改权限；新目录通过也不代表目标控件树已通过。

未指定已核对的 CDP 端点时，look.ps1 默认做一次 UIA 快照；dump.ps1 传递 --timeout-ms（默认 8 秒）。超时后 look.ps1 转到一次截图/OCR。只有目标已知较慢且 UIA 仍是必需通道时，才提高 -TimeoutMs。
脚本路径应相对 Skill 实际安装目录定位，不能假定它安装在 Doubao\skills。环境异常或所需通道不可用时再运行 doctor.ps1；按实际可用通道降级，并说明未能确认的部分。

Codex 默认安装目录下，可用以下 PowerShell 命令启动只读自检：

    $codexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
    $skillRoot = Join-Path $codexHome 'skills\desktop-tree-HolyMelody'
    $s = Join-Path $skillRoot 'scripts'
    pwsh -NoProfile -File (Join-Path $s 'doctor.ps1')

若 Codex 使用自定义 Skill 安装目录，应将 $skillRoot 改成该 Skill 的实际目录。首次不要运行 -Deep，它会启动并清理本技能自己的测试进程与窗口。

CDP 的 headless 回归可运行 `node bench/cdp_headless_smoke.mjs <browser.exe> <new-output-directory>`。它只用临时 profile 和本地 HTML，覆盖负向不点击、DOM 节点重建后重新定位，以及旧页面关闭后的新页面选择。结果不能替代真实 Chromium 应用验收。未验范围和本轮回滚入口见 [产品验收路线](../docs/产品验收路线.md) 与方法论文台账 #148。

CDP 传输故障的本地靶场可运行 `node bench/cdp_failure_smoke.mjs <new-output-directory>`。最终 11-case 记录见方法论文台账 #151，覆盖 WebSocket 断开/畸形响应、HTTP 连接与 body 超时、HTTP 503，以及 `/json/list` 响应形状错误。靶场使用本地假服务，复读结构化错误、子进程退出、服务监听与连接状态，不连接真实浏览器，也不代表真实浏览器故障率。

2026-12-14 竞争方案核验见 [跨方案同题实测](../docs/跨方案同题实测.md)。Windows-MCP 当前官方资料与本机 0.8.5 实测分开记录；UFO² 基础运行不因 PiP 路线而被判定必须使用虚拟机，官方 README 仍将 PiP 标为 coming soon。竞品替换需要同口径任务及负向对照，当前没有新版竞品成绩。

以下成本是 2026-12-13 本机样本记录，用于说明可能的量级与盲区，不是当前机器或所有应用的性能保证；通道按前面的任务路由选择：

| 层 | 命令 | 成本 | 看得到 | 看不到 |
|---|---|---|---|---|
| 结构 UIA | `look.ps1` | 0.3–7.8 s（随树大小，见下）/ 1–6 KB 文本 | 控件、角色、状态、可执行动作 | 自绘窗口、无名元素、图标含义 |
| 语义 CDP | `cdp.ps1` | 1–2 s / 一次 WebSocket | Chromium 的 DOM 级语义与精确坐标；点击不移动物理指针，焦点影响需核验 | 非 Chromium、纯 canvas |
| 文字 OCR | `see.ps1` | 系统 2.4–3.4 s；Rapid 7–8 s（空闲）/ 29–30 s（CPU 争用） | 任何画出来的字 + 坐标 | 图标、开关状态 |
| 自己看 | `shot.ps1` + Read | 一张图（抓图本身 4.6 s） | 图标、布局、视觉状态 | 精确到像素的控件边界 |

**历史样本提示 UIA 成本可能受遍历树规模影响，不只受返回文本量影响。** 同一台机器实测（2026-12-13）：

| 窗口 | 树规模 | 全树 `-i` 耗时 |
|---|---|---|
| 原生对话框（5 控件） | 极小 | 0.66 s / 1.03 s（两次）/ 7.83 s（离群） |
| 记事本 | 17 控件 | 0.3 s 级 |
| 豆包（Electron） | 82–115 refs，`complete:false` | 3.4 / 3.7 / 4.1 / 4.8 / 6.8 s |
| 百度网盘（Chromium） | 0→127，常薄树 | 3.4 s 起，常触发 `ACTION_FAILED` 或 `TIMEOUT` |

这组历史记录中 UIA 延迟波动较大，骨架快照也没有降低耗时；它们只支持对这些样本的描述。当前 Chromium/Electron 窗口应按快速路由核对可用 CDP，不能将这组测量当作普遍性能结论。

`look.ps1` 先尝试显式指定且已匹配目标的 CDP（有 -Match 时），否则一次有界 UIA → 按需 OCR；不扫描其他端口。
**动作由 `agent-desktop` 或 `cdp.ps1` 执行，这里只换观察方式。**

## 何时用

凡是需要观察或操作 Windows GUI 时，先判断应用与任务类型，再从上方“快速路由”选择通道。只读文件、跑命令、写代码时不需要启动桌面通道。入口按已安装 Skill 的实际路径定位：

    $codexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
    $skillRoot = Join-Path $codexHome 'skills\desktop-tree-HolyMelody'
    $s = Join-Path $skillRoot 'scripts'

已知目标窗口 id 时直接带该 id 操作；不确定窗口才刷新列表并解析窗口。需要首次环境检查、环境变化或诊断故障时运行 doctor.ps1，不要把它放进每次任务热路径。route.ps1 对已知/候选 hand 或 CDP 快路默认跳过 UIA；加 -ProbeUia 才执行一次有界 UIA 诊断。CDP 端口探测尚未证明页面属于所选窗口，先核对页面标题/应用身份，再使用 CDP。
## 这个技能只有一个目的：让不够强的模型也快

前沿模型能"看一眼就懂"，小模型不能。对策不是让它多想，而是**把决策写进脚本**：脚本负责分型、兜底、
重试与退路，模型只做"选哪一个"。三条规矩：

1. **每步不新起解释器。** 本机一次 `pwsh` 启动 2.2–2.6 s，而引擎干活 16 ms——不常驻，98% 的时间都花在起进程上。
   单步走常驻（`hand.ps1 -Serve` 管道），连不上就一次进程跑 K 步（K=20 约 126 ms/步）。
2. **先按应用与任务分型。** CLI/API/COM 有确定接口就优先使用；route.ps1 -Action 只核对内置命令能力，窗口路由按需现场探测。
3. **只拿需要的节点。** 要一个用 `locate`（命中 10 ms），要一片用局部子树，只有真要理解整窗才付那 4 秒全树。

再加上一条安全阀：任何破坏性动作先过 `guard.ps1`，涉权先跑 `elevate.ps1 -Op status`。

## 语义观察：look.ps1

```powershell
# 整窗（默认一次有界 UIA，不反复唤醒）
pwsh -NoProfile -File "$s\look.ps1" -App 'notepad.exe'
pwsh -NoProfile -File "$s\look.ps1" -Window 'w-39193392'      # 同名窗口多个时用 w-id

# 找某个词：一次有界 UIA；没有所需内容时转 OCR 找坐标
pwsh -NoProfile -File "$s\look.ps1" -App 'BaiduNetdiskUnite.exe' -Match '上传'

# 先确认端点属于目标应用；显式端口有 -Match 时优先尝试 CDP
pwsh -NoProfile -File "$s\look.ps1" -App 'Doubao.exe' -Match '置顶' -CdpPort 9222

# 强制只看视觉层 / 两层都要 / 禁用 CDP
pwsh -NoProfile -File "$s\look.ps1" -Window 'w-124715320' -Vision
pwsh -NoProfile -File "$s\look.ps1" -App 'xxx.exe' -Both -NoCdp
```

输出每行一个控件：`ref  角色  "名称"  = "值"  #automation_id  [状态]  可用动作`

- `ref` 形如 `e4`，动作时拼成 **完整 ref** `'@<snap>:e4'`，snap 在表头。
- `[off]` disabled，`[offs]` 窗口外，`[pop]` 会弹子窗口，`[sel]` 已选中。
- 缩写：`click` `set`(=set-value) `exp/col`(展开/折叠) `sel` `scr` `tog`。
- `#automation_id` 跨快照稳定，写进 notes 比 ref 耐久。
- `~ 唤醒 3 次: 0 -> 127 refs` = Chromium 懒构建，重试拿到的读数。
- `!PARTIAL` = 这次没读完，不是空窗口。

## 读不出控件：先分型，别硬试

```powershell
pwsh -NoProfile -File "$s\route.ps1" -Window <w-id>               # 快路判定；已知 hand/CDP 时不读 UIA
pwsh -NoProfile -File "$s\route.ps1" -Window <w-id> -ProbeUia # 加一次有界 UIA 诊断
pwsh -NoProfile -File "$s\route.ps1" -Action git         # 0 号通道：这事有没有命令行/COM 接口
pwsh -NoProfile -File "$s\probe.ps1"  -App <exe>          # 要不要唤醒重试
```

`route.ps1` 一次给出四样本钱：窗口类名与 pid、是否 Chromium、CDP 端口是否可达、
仅在需要或指定 -ProbeUia 时，才给出 UIA 控件数、complete 和耗时；最后给出 channel 与 why：

| channel | 判据 | 下一步 |
|---|---|---|
| `cli` | `-Action` 命中能力表（git / rg / 7z / Word·Excel·PPT 的 COM / python / node） | 直接调命令或 COM，**不读控件树、不碰指针** |
| `hand` | 常驻手管道在线，且窗口是原生类型 | `hand.ps1` 的 dump/find/locate/setvalue，单步毫秒级 |
| cdp-candidate | Chromium/Electron 窗口 + 调试端口有页面目标；尚未确认目标关联 | 先匹配页面标题/应用进程，再调用 CDP；未匹配前不把它当作目标窗口已确认 |
| uia-cdp-needed | Chromium 类窗口 + UIA 能读但 complete:false | 复用已匹配目标的现有 CDP；否则按所需信息做一次有界 UIA 或转视觉层，不自动重启应用 |
| cdp-or-ocr | Chromium UIA 报 ACTION_FAILED，当前语义观察不足 | 复用已匹配的现有 CDP，或转 OCR/截图；不自动重启或反复唤醒全树 |
| uia-timeout | 报 TIMEOUT | 转已匹配的现有 CDP 或视觉层；仅在有加载依据且必须用 UIA 时加一次有界重试 |
| `uia` | 非 Chromium 且 refs>0 | `look.ps1` 直接取表 |
| `ocr` | 正常返回但 refs=0 | 自绘窗口，`see.ps1` |

注意 `uia-error` 与 `ocr` 不是一回事：读失败（超时、错误码）**不能**当成"窗口里没有控件"。

| 型 | 判据 | 本机样本 | 路线 |
|---|---|---|---|
| T1 原生 | refs 十几到几十，有 button/edit | 记事本 17、画图 57 | `look.ps1` 直接取表 |
| T2 Chromium | 当前快照为薄树或部分读数 | 百度网盘、豆包的历史案例 | 默认一次有界 UIA；优先已有且匹配的 CDP，语义不足转 OCR/截图 |
| T3 当前无可用控件 | 本次完整快照只有根/window 节点，没有所需控件 | Clash of Rust 的历史快照 | 已匹配的现有 CDP / OCR / 截图；不据此判定应用永久无障碍不可用 |

T3 只证明该窗口在本次快照没有可用控件，不证明应用永久不支持无障碍，也不说明权限原因。超时和部分读数仍须单独处理。
详见 `references/electron.md`。

## 常驻手：hand.ps1（把每步的进程启动摊掉）

`agent-desktop` 每次调用都要起一个 node 进程，固定开销约 0.8–1.4 s。多步流程里这笔钱按步重复付，
而真正的 UIA 遍历在轻窗口上只要十几毫秒。`hand.ps1` 把 UIA 留在**一个常驻进程**里，用命名管道收发 JSON：

```powershell
# 1) 常量：另开一个窗口挂住（会打印 pipe 名与 pid）
pwsh -NoProfile -File "$s\hand.ps1" -Serve

# 2) 之后每个请求只是一次管道往返
pwsh -NoProfile -File "$s\hand.ps1" -Op ping
pwsh -NoProfile -File "$s\hand.ps1" -Op dump   -Window 'w-247071092'
pwsh -NoProfile -File "$s\hand.ps1" -Op find   -Class Edit
pwsh -NoProfile -File "$s\hand.ps1" -Op locate -Window 'w-348456106' -Name '最小化'   # 提供程序侧过滤
pwsh -NoProfile -File "$s\hand.ps1" -Op setvalue -Ref 0 -Value 'hello'
pwsh -NoProfile -File "$s\hand.ps1" -Op get      -Ref 0
pwsh -NoProfile -File "$s\hand.ps1" -Op shutdown
```

实测（同一台机器，记事本 2 节点窗口，20 步 × 3 轮 = 60 次，全部成功）：

| 口径 | 每步总耗时 | 观察 | 动作 | 复读 |
|---|---|---|---|---|
| 空闲（CPU 84%，可用 2.6 GB） | **24.0 ms**（p95 30） | 16.5 | 4.6 | 2.9 |
| 满负荷（CPU 100%，可用 1.9 GB） | **25.6 ms**（p95 89，去掉首次 dump） | 16.2 | 6.0 | 3.4 |
| 对照：`agent-desktop` 每步（含 node 启动） | 2400–2800 ms | 820–1080 | 780–960 | 760–780 |

也就是**固定开销被摊掉两个数量级**，剩下的只有树遍历本身。三条边界必须记住：

- **它不缩短大树。** 同一个豆包窗口（586 节点）`hand` 的整树 dump 是 3.9–4.7 s，和 `agent-desktop` 的 4.2–4.7 s 同量级——慢在提供程序逐节点跨进程，不在启动。所以"能定位就别枚举"：
  `locate -Name` 让提供程序侧过滤，实测 **9–16 ms**（负例全树扫空 132–144 ms），比整树 dump 快 250–400 倍。
- **根节点不同，看到的不是同一棵树。** 记事本按窗口句柄只出 2 个节点（`Edit` + 状态栏），
  按进程根出 17 个。`Edit` 在 UIA 里是 `Pane`、**没有 ValuePattern**，只能 `WM_SETTEXT` 直发（`via: wm_text`）。
  所以动作要分级：`value` → `wm_text` → 退回 `agent-desktop`，不假设"看得见就点得动"。
- **常驻进程自己要占资源。** 实测 WS 156 MB / 私有 74 MB（含 UIA 程序集）；空闲 CPU 近 0，只在请求时跳一下。
  这是"无感"的真实成本，论文里按第四轴单独记。

第一次请求含跨进程提供程序初始化（1.0 s 量级），别把它算进单步；`-Serve` 启动时已预热 JSON 解析，
否则第一帧还要再多付约 1 s。

## 离屏桌面：offscreen.ps1（用户看不见，但只通语义）

把一个 Win32 应用和一只常驻手放进私有桌面，主桌面枚举不到它们，用户屏幕上什么都不出现，也不夺焦。启动：

```powershell
pwsh -NoProfile -File scripts\offscreen.ps1 -App mspaint.exe -PipeName offhand
# 输出 {"ok":true,"desktop":"hand-off-xxxxxx","appPid":..,"handPid":..,"pipe":"offhand"}
handc --pipe offhand --json '{"op":"windows"}'
handc --pipe offhand --json '{"op":"dump","window":"w-1234","max":600}'
```

**它只通一半，四条边界必须记住**（实测，见论文 5.4）：

- 通：窗口枚举、UIA 观测（离屏写字板 20 节点 / 149 ms）、UIA 语义动作（invoke 离屏画图的「关闭」真的关掉了）、管道回传（主桌面客户端连离屏手的管道，ping 28 ms）。
- 不通：`SendInput`（输入只投 input desktop，坐标点击在离屏等于零）；跨桌面窗口消息；UWP 应用（计算器经 shell 代理启动，落不回指定桌面）。
- 不通就不试：目标是自绘 UI / 只支持坐标的应用时，这条路直接放弃，别在上面耗。
- `CreateDesktop` 的 87 是**参数错**（`pDevmode`/`dwFlags` 不能非空），不是策略封禁；规范调用返回有效句柄。

两个实测坑：子进程若不脱离调用方的控制台，调用方会一直等句柄（表现为“脚本卡死”），脚本用 `CREATE_NO_WINDOW` 解决；改用 `DETACHED_PROCESS` 则 pwsh 起不来。

## 视觉层：see.ps1

```powershell
pwsh -NoProfile -File "$s\see.ps1" -Window 'w-124715320'
pwsh -NoProfile -File "$s\see.ps1" -Window 'w-124715320' -Match '设置'
pwsh -NoProfile -File "$s\see.ps1" -Window 'w-124715320' -Engine win     # 只要快，容忍漏字
pwsh -NoProfile -File "$s\see.ps1" -Window 'w-124715320' -Engine rapid   # 只要全，接受 7 秒
```

输出 `窗口内cx,cy  宽x高  "文字"`，表头写明用了哪个引擎、哪种抓图、花了多少毫秒。

**双引擎，默认 `-Engine auto`**：

| 引擎 | 本机实测（豆包 2240×1354） | 特点 |
|---|---|---|
| `Windows.Media.Ocr` | 2.4–2.7 s，101–118 行 | 快、断行规整；偶有整段漏字 |
| `RapidOCR`（onnx） | 7–8 s，98 行，常驻进程 | 召回强（百度网盘那张图 12/12 关键词全中）；会把字拆碎、偶发错字（`豆包工亻乍`） |

auto 的策略：系统 OCR 先跑；给了 `-Match` 却没命中，或整页不足 8 行，才升级到 RapidOCR。
命中就停，所以常见情况是 2.4 秒出结果。

**抓图默认走 PrintWindow**（`-Capture pw`），不用 `agent-desktop screenshot`：

```powershell
pwsh -NoProfile -File "$s\capture.ps1" -Window 'w-348456106' -Out 'C:\temp\a.png' -Json
```

- 本进程先声明 Per-Monitor-V2 DPI 感知，拿到的是物理像素原图（1.5 倍屏不缩水），字更清楚。
- `PW_RENDERFULLCONTENT` 对 DWM 合成窗口有效，本机 5 个窗口全部抓到非黑图。
- 返回 `x,y` 用 DWM 的 frame bounds（不含阴影），坐标与屏幕对齐；豆包窗口比 agent-desktop 的
  bounds 少 22 px，差值就是阴影。
- 失败（受保护/文档化窗口）自动退回 `agent-desktop screenshot`，表头 `capture` 字段会写明是哪种。

其他细节：

- 中文被 OCR 插的空格会自动去掉（`开 始 检 测` → `开始检测`），匹配用归一化后的字。
- 只认字，不认图标。找"头像""齿轮"这种，走 `shot.ps1`。
- 系统 OCR 的硬边界：宽 40 高 50 以下基本返回空；手写基本不支持；旋转页返回噪声；
  两栏会行交错；表格丢行列关系；语言包没装不报错而是吐乱码。

### RapidOCR 常驻进程

```powershell
pwsh -NoProfile -File "$s\ocr_rapid.ps1" -Status      # 看服务在不在
pwsh -NoProfile -File "$s\ocr_rapid.ps1" -Path a.png  # 第一次调用自动拉起
pwsh -NoProfile -File "$s\ocr_rapid.ps1" -Path a.png -NoServe   # 一次性，不常驻
```

- 模型加载 7 s 只付一次，之后每次是纯推理（7–8 s，按文字行数计费，不按像素）。
- 端口从 8941 起自动找空位，选中的写进 `notes\ocr-port.txt`；python 路径缓存在 `notes\py.txt`。
- 只认 `engine=rapidocr` 的 `/ping` 应答，避免撞上别的程序占用的端口。
- 长边超过 1800 会先缩图再识别，坐标自动还原。
- 重启机器后第一次调用会重新拉起；进程没了先 `-Status` 看，别怀疑脚本坏了。

## Chromium / Electron：cdp.ps1

前提是那个应用**带 `--remote-debugging-port` 启动**，跑起来的进程没法事后开端口。

```powershell
# 起一个带调试端口的实例（端口无鉴权，只能在本机用，别绑 0.0.0.0）
# 关键：新版 Chrome/Edge 对默认资料目录拒绝开调试端口，必须另给 --user-data-dir
$prof = "$env:TEMP\dt-cdp-prof"
Start-Process 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe' `
  -ArgumentList '--remote-debugging-port=9333', "--user-data-dir=$prof", '--no-first-run', 'about:blank'

pwsh -NoProfile -File "$s\cdp.ps1" -Port 9333                      # 列节点
pwsh -NoProfile -File "$s\cdp.ps1" -Port 9333 -Match '保存配置'     # 过滤 + 给坐标
pwsh -NoProfile -File "$s\cdp.ps1" -Port 9333 -Match '保存配置' -Click
```

**`agent-desktop launch --cdp 9333 <exe>` 在本机会失败**：实测 30 s 后 `ACTION_FAILED`
（`cdp_endpoint_unavailable`），因为该命令只加 `--remote-debugging-port`、不加独立资料目录，
Edge/Chrome 静默忽略端口。自己 `Start-Process` 带 `--user-data-dir` 后，端口 0.5 s 起来
（实测 `Edg/159.0.4402.55`，`/json/list` 4 个目标）。用完杀进程并删资料目录。

- 读的是 `Accessibility.getFullAXTree`，比 Chromium 懒构建的 UIA 树干净得多，坐标来自
  `DOM.getBoxModel`，是页面坐标。
- `-Click` 走 `Input.dispatchMouseEvent`：**不动系统鼠标指针**。本机实测点中测试页按钮、
  页面标题按预期改变。
- 它仍不是绝对无感：3 次点击里有 1 次观察到目标浏览器窗口被提到前台。所以 `-Click` 会先记下
  原前台窗口，点完再还回去，并在输出里说明还原是否成功（系统前台锁可能拒绝）。
- 多标签时会逐页扫，优先用真正命中 `-Match` 的那一页，不切用户当前标签（`--pages` 控制最多扫几页）。
- 连不上时的报错是 `CDP_UNREACHABLE`，含义就一句：这个进程不是带调试端口启动的。

## 认图标：shot.ps1 + Read

```powershell
pwsh -NoProfile -File "$s\shot.ps1" -Window 'w-124715320'
# 输出 path 与换算公式，然后用 Read 直接看这张 PNG
```

自己看图比任何 OCR 都强的地方：判断开关是开还是关、哪个是齿轮、弹窗有没有遮住按钮。
看完把图上坐标按输出里的换算公式折成屏幕坐标。

默认也走 `capture.ps1`（PrintWindow 物理像素），表头第一行会写 `抓图: printwindow` 或
`抓图: agent-desktop`；要强制走旧路用 `-Capture ad`。受保护窗口抓不到时自动降级，不会空手回来。

## 动作

```powershell
agent-desktop click '@s8f3k2p9:e12' --wait-for 'role:text'
agent-desktop set-value '@s8vctaek6ms03:e1' '要写的字'
agent-desktop type '@s8vctaek6ms03:e1' '追加在光标后'
agent-desktop get '@s8vctaek6ms03:e1' --property value
```

顺序固定：**改前先取表 → 动作 → 独立复读**。命令返回 ok 不等于成功：

- `delivered_verified` 只证明控件值变了，不证明应用已保存/提交。
- 点按钮要看 `effect`：`observed` 才算看到变化。
- 连续操作同一窗口时，每次 dump 都会生成新 snap，旧 ref 会 `STALE_REF`，重新取表。
- 历史样本：一次对后台窗口的 UIA 点击观察到前台窗口未变且动作生效。后台行为受应用、控件和动作类型影响；每个目标都要独立核验，不能据此保证后台操作普遍可用。

坐标点击（`hand` 自带，优先于 `agent-desktop mouse-click`）：

```powershell
# 按名字点：坐标由 hand 自己从 UIA 算，不跨进程传裸坐标
handc --json '{"op":"click","window":"w-1234","name":"选项B","mode":"post"}'
# 按坐标点（客户坐标，物理像素）；mode=post 不动物理指针，cursor 会抢指针
handc --json '{"op":"click","window":"w-1234","x":420,"y":330,"mode":"post"}'
handc --json '{"op":"rect","window":"w-1234"}'    # 窗口物理矩形 + 客户区尺寸，用来换算
```

- `post` 用 `PostMessage` 发 `WM_LBUTTONDOWN/UP`，**不移动指针、不抢前台**，但应用可以拒收；
  `cursor` 用 `SetCursorPos` + `mouse_event`，几乎一定生效，代价是抢指针。
- 消息必须投给"命中点下的那个子窗口"：投给顶层窗会返回 `ok:true` 却毫无效果（实测 0 行日志）。
  `click` 内部已用 `ChildWindowFromPointEx` 逐层下降，别在外面自己发消息。
- 坐标一律物理像素。`hand` 启动时已声明 Per-Monitor-V2；**外部进程不要自己算坐标传进来**，
  非 DPI 感知进程算出来的点会整体偏 1/1.5（症状是"点 A 打开了 B"）。
- 返回里的 `delivered` 恒为 `unverified`：点完必须复读目标状态，别拿 `ok:true` 当成功。
- `agent-desktop mouse-click --xy` 只在 hand 的两条路都不通时用（见下条限制）。

老的 `agent-desktop mouse-click` 路径：

```powershell
agent-desktop mouse-click --xy "absX,absY" --headed
```

- 坐标值必须加引号，否则 PowerShell 把 `900,600` 解析成两个参数。
- 本机 1.4.0 上 `--xy` 必须配 `--headed`（会真的移动鼠标）；**`--window-xy` 不存在**。
  官方 SKILL 文档描述的是 2.7 才有的"无头、窗口相对坐标点击"，本机二进制没有这个选项：
  `agent-desktop version` 会同时报 `version:2.7`（外壳）和 `data.version:1.4.0`（二进制），
  两个数字不一致时**以 `agent-desktop <cmd> --help` 为准**，别照文档写命令。
- 先用 `shot.ps1` 或 `see.ps1` 拿到坐标，再让用户确认一次方向对不对。

## 动手前的闸门：guard.ps1

```powershell
pwsh -NoProfile -File "$s\guard.ps1" -Text '删除 D:\Wu\old 目录' -Json
pwsh -NoProfile -File "$s\guard.ps1" -Text '覆盖 config.json' -BackupPath 'D:\Wu\config.json'
```

三档：`ALLOW` / `WARN` / `BLOCK`（BLOCK 时退出码 1）。命中删除、支付、转账、发送、覆盖、
卸载这类词就是 BLOCK，规矩是：先不动手 → 把对象写给用户 → 文件先备份成
`<原名>.bak_yyyyMMdd_HHmmss` → 只做一次 → 回读校验 → 失败不重试第二次写操作。

## 记忆：recall.ps1

```powershell
pwsh -NoProfile -File "$s\recall.ps1" -App notepad --Show
pwsh -NoProfile -File "$s\recall.ps1" -App notepad -Add '文本区=#15，set-value 可直接写'
pwsh -NoProfile -File "$s\recall.ps1" -App clash -Add '设置入口：OCR 在 94,834，属 T3'
```

notes 存在 `skills\desktop-tree-HolyMelody\notes\<app>.md`，跨会话复用。值得记的只有三类：
某按钮的 `automation_id`、某窗口属于哪一型、某个 OCR 坐标。

## 参数速查

`look.ps1`：

- `-App <exe>` / `-Window <w-id>`：选目标
- `-Match <词>`：只出匹配项（命中名字/角色/id/值），带祖先路径面包屑
- `-Max N`（默认 60）、`-Warm N`（默认 1）
- `-CdpPort N`：尝试调用者指定且已核对的调试端口；默认不扫描其他端口
- `-NoCdp`：跳过 CDP 层
- `-Vision` / `-Both`：强制视觉层 / 两层都要

`see.ps1`：

- `-Engine auto|win|rapid`（默认 auto）
- `-Capture pw|ad|auto`（默认 pw）
- `-MaxSide N`（默认 1800，RapidOCR 缩图阈值）
- `-Top N`、`-Match`、`-Json`、`-Lang`、`-KeepPng`、`-ShotRetry`

`capture.ps1`：`-Window w-xxx` / `-Hwnd n` / `-Out <png>` / `-Json`

`route.ps1`：`-Window <w-id>` / `-App <exe>`（不给则取当前前台）/ `-CdpPort N`（默认 9222）/ `-UiaTimeoutMs N` / `-Json`

`cdp.ps1`：`-Port N` / `-Match` / `-Click` / `-Max` / `-Json`

`dump.ps1`：`-App` / `-Window` / `-Max` / `-Warm` / `-Filter` / `-Fold` / `-Root` / `-Windows` / `-Json` / `-NoActions`

`offscreen.ps1`：`-App`（默认 `notepad.exe`）/ `-PipeName`（默认 `offhand`）/ `-Keep`

## 注意

- ref 只在自己那次快照里有效，跨调用必 `STALE_REF`，重新 dump 而不是重试。
- 起 `-Serve` 前确认只有一个：管道名被别的实例占住时，新进程连实例都建不出来。老版本会先打印"已就绪"再退出（看起来像启动成功），现在提示语放在建实例之后，但仍应只留一个手。
- 客户端报 `ERROR_PIPE_BUSY`（"所有的管道范例都在使用中"）**不等于服务没起**：先看服务端日志有没有"接受连接失败"。服务端把实例用废了（`Disconnect()` 后又复用同一实例，第二次 `WaitForConnection()` 必抛 `Cannot access a closed pipe`）时，进程活着但谁都连不上。现在的代码是一客户端一实例，遇到这条报错就重启服务。
- serve 模式当前有两个已知缺陷（2026-12-14，台账 #82）：响应里**中文变 `?`**、name 含 `"` 时 **JSON 解析失败**。大树 dump 与中文名搜索走一次性客户端（`hand.ps1 -Op dump` / `-Op locate`），serve 上只跑 locate/click/invoke 这类小响应操作，修复前别在 serve 上依赖中文响应内容。
- 默认 headless。`--headed` 只在用户明确要求真实鼠标/前台操作时加，不用于绕过失败。
- 截图与 OCR 结果含屏幕内容，按敏感数据处理，临时 PNG 用完即删（`see.ps1` 默认删）。
- 折叠只吃"无 ref 的空壳容器"，有 ref 的一律展示，宁可截断也不隐瞒。
- 别把 UIA 读不到当成"窗口是空的"。薄树 / 超时 / 部分读数都不是空。
- 隐藏桌面（`CreateDesktop`）**可用**，前一版"本机不可用"是错结论：当时传了非空 `pDevmode` 才拿到 87。
  现在通的是"离屏语义执行"（`offscreen.ps1`）；输入注入、跨桌面消息、UWP 仍然不通，别混为一谈。
- 判 `dump` 成败要看 `count` 与 `truncated` 两个字段：漏传 `max` 会按 0 截断，返回 `count=0, truncated=true`，
  外观和"树读不出来"一模一样。
- 客户端版 Windows 只有一个交互会话额度，所以"无人值守（独占会话）"做不到；
  能做到的是"后台语义操作"，也就是本 skill 的 L0 路径。

## 提权：装一次，之后不再弹 UAC

**规则：任何一步需要管理员权限，先跑 `elevate.ps1 -Op status`。`task_exists` 为 false 就停下，
告诉用户"双击桌面『设置管理员任务』快捷方式，只需一次"，然后等。不要自己找办法绕过 UAC，也不要用
`Start-Process -Verb RunAs` 反复触发弹窗——那不是解决问题，是把问题推给用户。**

| 动作 | 命令 |
|---|---|
| 查状态（每次涉权前必跑） | `pwsh -NoProfile -File elevate.ps1 -Op status` |
| 看可跑哪些脚本 | `-Op list` |
| 跑一个已批准的提权动作 | `-Op run -Job 01-self-test.ps1 -Wait 25` |
| 装 / 重装（用户点一次） | 桌面快捷方式 → 仓库 `desktop\设置管理员任务.cmd` |
| 新增提权动作 | 脚本放 `scripts\jobs\` → 双击上面那个入口 |

验收标准：`status` 里 `last.exit` 必须是 0，光看 `last.isAdmin` 为 true 不算通过——
提权侧的 `isAdmin` 由运行器自报，与批准脚本本身是否跑通无关（2026-12-13 真踩过，见 `docs\常驻与提权.md` 坑 4）。

实现方式：计划任务 `HolyMelody-AgentElevated`（最高权限、按需触发）+ 队列文件。
用户级进程把任务名写进 `%LOCALAPPDATA%\HolyMelody\elevate\job.json`，`schtasks /run` 触发，
提权进程读结果回写 `result.json`。**全程无 UAC 弹窗**，因为任务主体已经是管理员上下文。

安全边界（别改）：队列目录用户可写，所以提权进程**只执行 `C:\Program Files\HolyMelody\jobs\`
里的脚本**，队列里携带的代码一律不跑。要新增一个提权动作，就把脚本放进本技能 `scripts\jobs\`
（跟着 git 走），再双击一次入口。这条约束换来的是"能触发的动作集合恒等于批准过的集合"，
而不是给本机留一个任意命令的管理员后门。

**这条边界的真正实现是 ACL，不是路径名。** `C:\Program Files` 默认给 `Authenticated Users`
留了 inherit-only 的 `Modify`，已存在的子目录全部继承——第一版装完实测普通用户能直接往 `jobs\`
写脚本，整个批准模型等于没有。现在 `scripts\jobs\99-tighten-acl.ps1` 由安装器在最后自动跑一次，
断继承、只留 SYSTEM + Administrators；实测收紧后普通进程写入返回 `UnauthorizedAccessException`。
装机后可以这样自证：往 `jobs\` 写一个测试文件，应当被拒。

已知边界：家庭版没有 gpedit，但计划任务可用；任务只在用户登录时运行（`Interactive`），
不是系统服务，所以无人值守的锁屏场景要另测。

## 装机自检：doctor.ps1（一条命令看四层）

装完、换机、升级 `agent-desktop`、加了 jobs 脚本之后，先跑这一条，别等用的时候才发现某一层是空的：

```powershell
pwsh -NoProfile -File "$s\doctor.ps1"              # 只读：不改安装状态、不起常驻服务、不动提权通道
pwsh -NoProfile -File "$s\doctor.ps1" -Deep        # 再加跑三条最小实路径
pwsh -NoProfile -File "$s\doctor.ps1" -Json        # 机器可读，给台账用
pwsh -NoProfile -File "$s\doctor.ps1" -Group elevate,runtime   # 只查某几组
```

四组检查：`repo`（关键文件、语法、**5.1 能否解析且带 BOM**、技能名、notes 可写）、`runtime`（pwsh 7 与 5.1、**冷启动成本**、agent-desktop 版本、node、RapidOCR、handc、OCR 常驻端口）、`elevate`（计划任务及其启用/权限/动作、运行器、**result.json 的 exit**、**批准目录 ACL**）、`hand`（管道、起停、记事本读表）。

四态：`PASS` 通 / `WARN` 缺了也能用（可选层，会自动降级）/ `FAIL` 这一层用不了 / `SKIP` 没跑（要 `-Deep`，或本来就没起）。**WARN 不改退出码**：可选层没装不该挡住安装流程。退出码 `0` 无 FAIL、`1` 有 FAIL、`2` 参数错。

`-Deep` 会真的走一次提权通道（跑 `01-self-test.ps1`，会改写 `result.json`）、起停一只常驻手、起一只自己的记事本读表后只关这一只。机器忙时每次起解释器要十几秒，整轮一到两分钟属正常读数，不是脚本坏了；超时用 `-TimeoutMs` 放宽。

判据与修法见 `docs\安装自检.md`。

**doctor 必须在 pwsh 7 下跑。** 5.1 下 `rt.ad`（npm 无扩展名 shim 被当成坏路径）、`elv.runner`/`elv.acl`（收紧后的 ACL 普通用户读不了）会假 FAIL——2026-12-14 实测 5.1 报 3 FAIL 全为假阳性，7 下 plain 15 PASS / `-Deep` 18 PASS 全 0 FAIL。`FAIL` 先换 7 重跑一遍再定性。

## 源码包的隔离安装、更新和回滚

`scripts\install-package.ps1` 会在独立目标目录校验并展开 ZIP，安装后复读清单内文件哈希；更新时写出 receipt 与旧版 ZIP 快照。首次试用可把目标放进临时模拟 Codex Home：

```powershell
$target = Join-Path $env:TEMP 'codex-home-check/skills/desktop-tree-HolyMelody'
pwsh -NoProfile -File .\scripts\install-package.ps1 `
  -Target $target -Package '<release.zip>' -ExpectedSha256 '<trusted-sha256>'
```

更新使用相同目标与包参数。若要撤回，使用本次安装输出的 receipt：

```powershell
pwsh -NoProfile -File .\scripts\install-package.ps1 `
  -Target $target -Rollback '<receipt.json>'
```

摘要中的 SHA-256 应来自可信发布记录。安装器保护目标路径的重解析点，并在更新后保留本地文件；包与本地文件冲突时停止。安装器只验证包内容与磁盘读回，不会自动运行包内脚本。安装完成后由操作者单独运行 doctor 检查主机依赖与通道；临时模拟目录的 smoke 通过也不能替代干净机器验收。

## 工具箱：一个入口，多条通道

调用前先分型，别把所有事都塞给 UIA：

| 通道 | 用在 | 入口 |
|---|---|---|
| `hand` | 窗口内有控件、要快（10–30 ms/步） | `hand.ps1 -Serve` + 管道 |
| `hand` 合批 | 调用方没法常驻时：一次进程跑 K 步（K=20 实测 152–216 ms/步） | `hand-batch.ps1 -Window w-xxx -Repeat 20 -Op locate -Name '关闭' -Quiet` |
| `handc` | 要单步就得快：原生客户端，单步 62–71 ms、批量 34 ms/步 | `native\handc\target\release\handc.exe --json '{"op":"locate",...}'`；没编译过先 `cd native\handc; cargo build --release` |
| `fastsh` | 批量文件 / 文本 / 多命令 / 构建，**没有 UIA、不能提权** | `scripts\fastsh.ps1 -Command "..."`，边界见 `references\fastsh.md` |
| `cli` | 有现成 CLI 的活（git、7z、Office COM） | `route.ps1 -Action <name>` |
| `uia` | hand 不可用时的整树读 | `look.ps1` / `dump.ps1` |
| `cdp` | Chromium / Electron（无标准控件） | `cdp.ps1` |
| `ocr` | 纯图像、无文本层 | `ocr_rapid.ps1` |
| `elevate` | 需要管理员 | `elevate.ps1` |
| `offscreen` | 要用户完全看不见（Win32 应用）：离屏语义执行，输入注入不通 | `offscreen.ps1 -App <exe>` + `handc --pipe offhand` |
| `archive` | 整理一堆文件：按类型归档、去重、处理重名、出报告、可重跑 | `archive.ps1 -Root <目录> -Out <目录> [-DryRun]`；先 `-DryRun` 看清单 |
| `drive` | **一整件事**：多步 + 自动判完成 + 失败重试 + 出报告 | `drive.ps1 -Task task.json`，任务写法见下节 |
| `click` | 语义通道报了 ok 但目标没动（自绘/Chromium 开关）：合成点击或真指针点击 | `handc --json '{"op":"click","window":"w-xxx","name":"开关名","mode":"post"}'` |
| `onboard` | 首次使用一个应用：建档（通道 + 能力普查 + 失效触发器），之后查档不重探；回写经验留 `.bak` 可回滚 | `onboard.ps1 -Window w-xxx`（`-Check` 查新鲜度 exit 0/3/4；`-App <名> -MergeQuirkCode <码> -MergeQuirkNote <话>` 回写；`-MarkUse`；`-List`） |
| `bench` | 量"谁更快"，横向复跑五个引擎 | `bench\bench_rivals.py`，见 `references\cross-bench.md`；隔离对照用 `bench\check_hidden_edit_target.ps1`（需 pywinauto venv 和已构建 handc）；Chromium 实验脚本需显式传 `-AllowVisibleWindow`，可能改变前台；不指定 HWND 时不要运行会扫描桌面的 MCP 对照 |

**调用约定（硬约束）：** 每步不要新起解释器——一次进程启动 2.2–2.6 s，比干活的 16 ms 贵两个数量级。
单步走常驻（`hand -Serve` 管道）；连不上就一次进程里跑 K 步（K=20 约 126 ms/步）；
`fastsh` 的收益同样来自"不派生新 shell"。批量命令是否划算取决于工作负载，当前没有固定条数的盈亏点；它不替代 UIA。边界见 `references/fastsh.md`。

**动作之后必须重新观测，ref 用一次就作废。** 实测代价：点完一个分类按钮后面板重绘，ref 全体平移，
继续用旧 ref 点下一个按钮 → 点到别处、面板被点没、页面被切走。同理，`invoke` 返回
`{"ok":true,"delivered":"unverified"}` 只代表"投递了"：在豆包的开关上实测过 `ok:true` 配 **0.00% 像素变化**
（86 710 个采样点）。判生效要么读回值，要么比像素，别信返回值。

**Electron 客户端的设置面板：语义通道改不动，坐标通道已验证能改。** 开关在能力探测里自称
`acts=value,toggle`，真调用大半 `NO_PATTERN`，偶发"成功"也没有任何可见变化（8.17 靶子 A）。
但 `post` 合成点击已在豆包真实设置开关上验证生效（2026-12-14，见论文 8.22）：OCR 锚定文字 →
截图上按颜色找开关药丸（ON=主题蓝：B≥200、R<130）→ 折成客户坐标发
`{"op":"click","x":..,"y":..,"mode":"post"}`，一次命中、指针不动、前台不变，应用还自发弹出确认 toast。
定位要点：OCR 给的是**文字**的坐标，开关在行的另一侧，动作坐标必须回到像素层再取一次；
frame→client 的 offset 用 `GetWindowRect`/`ClientToScreen` 现场算（豆包最大化无边框时是 (11,11)）。

`fastsh` 的三十余个内置命令说明留在它自己的 `SKILL.md` 里，本文件只留路由，不复制一份——
两份说明必然不同步，路由表同步一处就够了。

## 任务级：drive.ps1（一件事，一次跑完）

`hand` 解决"一步多快"，`archive` 解决"一类事怎么做"，`drive` 解决"做完了没有"——判据写进任务文件，脚本自己跑、自己判、失败自己重来，最后给出逐步骤结果和任务级成功率。

```json
{
  "name": "归档并核对",
  "budgetMs": 120000,
  "steps": [
    { "id": "s1", "op": "exec", "cmd": "pwsh -NoProfile -File scripts\\archive.ps1 -Root D:\\in -Out D:\\in\\归档",
      "verify": { "fileExists": "D:\\in\\归档\\manifest.json" }, "retry": 0 },
    { "id": "s2", "op": "wait", "settleMs": 200,
      "verify": { "fileCount": { "dir": "D:\\in\\归档\\文档", "equals": 15 } }, "retry": 1 },
    { "id": "s3", "op": "invoke", "window": "w-1234", "name": "关闭", "settleMs": 400,
      "verify": { "gone": { "window": "w-1234", "name": "关闭" } }, "retry": 2 }
  ]
}
```

`op`：`locate` / `invoke` / `setvalue` / `get` / `dump` / `click` / `exec` / `wait`。
`verify`：`exists` / `gone` / `value` / `nodes` / `fileExists` / `fileCount` / `logContains`。

**`via`：一条步骤按序换通道**（撞墙就换方法，不在同一个办法上死磕）：

```json
{ "id": "t1", "window": "w-1234", "settleMs": 400, "retry": 0,
  "via": [
    { "op": "invoke", "name": "启动时打开新对话" },
    { "op": "click",  "name": "启动时打开新对话", "mode": "post" },
    { "op": "click",  "name": "启动时打开新对话", "mode": "cursor" }
  ],
  "verify": { "logContains": { "path": "E:\\t\\switch.log", "text": "新对话=True" } }
}
```

谁先过判据算谁成功，报告里记 `[通道k/n]`；`via` 里每一项都可以覆盖 `op`/`x`/`y`/`name`/`mode`/`settleMs`。

按应用类型选首通道（默认顺序即此表）：

| 应用类型 | 首选 | 次选 | 末选 |
|---|---|---|---|
| 原生 WinForms / WPF | `invoke`（InvokePattern） | `invoke`（Toggle/Selection） | `click post` |
| 传统 Win32（只暴露 Pane+MSAA） | `setvalue`（WM_SETTEXT） | `click post` | — |
| Chromium / Electron | `invoke`（能查到就用） | `click post` | `click cursor` |
| Canvas / 游戏 / 纯自绘 | `click post` | `click cursor` | 交回人工 |
| 有 CLI / COM | `exec` | — | — |

三条规矩别绕开：动作前重新观测（`ref` 一次性，脚本已按此实现）；**判据只认可读状态，不认动作返回值**；一步失败只重试，不判整任务失败，失败原因会留在报告里。hand 服务不在时 `drive.ps1` 自己起、跑完自己关，所以入口只有一个。

**`settleMs` 的语义（自适应）**：带 `verify` 的步不再是"睡满 settleMs 再判"——先睡 60 ms 最小反应窗，然后每 80 ms 轮询一次判据，判据一过立刻走，`settleMs` 只当上限（默认 250）；**无 `verify` 的步保留原语义**（睡满 settleMs）。实测 ui 热步 726 → 180–207 ms；代价是判据型步骤会多跑几次只读校验，对只读判据可以忽略。

本机实测（`bench\drill_drive.ps1`，可复跑）：界面任务 3/3、**1120 ms**（自适应 settle 后，改前 1818–2179 ms）；文件任务 4/4；恢复任务 8/8（invoke 步 410–460 → 137–218 ms）；负向对照（点不存在的按钮）0/1、重试 3 次、`LOCATE_NOT_FOUND`。通道升级（`E:\target-drive\click-esc.json`）：通道1 坐标打空 → 通道2 按名字点击 → 通过、`[通道2/2]`、1632 ms。**报告里出现 `p_hat` 时必须连任务与步数一起说**，它只对那一组任务成立。

判据写法上有一条实测教训：**判据写严了会造假失败**。同一次任务里，动作确实成功（控件写了 `SNAP 选项A=False; 选项B=True; 选项C=False`），但判据写成整行相等 `SNAP 选项B=True` 就判 FAIL。判据要比真值松一格（只匹配关键片段），别把整行当等号。

**失败契约（纲领层接口）**：报告顶层新增 `failures[]`，每条失败步骤给 `{code, evidence, triedChannels, nextSuggestions}`。`code` 是机器判读键：`LOCATE_NOT_FOUND`（树里没有）/ `LOCATE_*`（定位层出错，先核窗口还在不在——窗口重建后 id 会变）/ `NO_PATTERN`（自绘控件，改坐标点击）/ `VERIFY_FAIL`（先怀疑判据过严）/ `HAND_UNAVAILABLE` / `EXIT_n`（exec 看输出）/ `ACTION_ERROR` / `BUDGET_EXCEEDED`。`nextSuggestions` 按台账教训排好、逐条带编号——上层编排（人或模型）据此换通道或写档案；**建议只是建议，采纳与否仍要过判据**。契约不做额外观测（evidence 只汇编已发生的尝试），失败路径保持便宜。

**档案层（`onboard.ps1`）**：首次使用一个应用先建档——route 的通道判断 + 进程内 UIA 能力普查（invoke/toggle/value 计数），存 `notes\profiles\<app>.json`（本机状态，不入库）。失效触发器：exe 版本变 / 窗口类名变（`-Check`，exit 0=新 3=过期 4=无档）——窗口重建、应用升级后自动过期，其余情况快路零损耗。学到的经验用 `-MergeQuirkCode/-MergeQuirkNote` 回写，成功使用用 `-MarkUse` 记数；两种已有档案写入都会先写唯一 `.bak` 再改，audit.log 留一行摘要；**回滚 = 把 `.bak` 复制回去**。注意：能力普查反映的是建档那一刻的窗口状态（比如设置面板关着时 toggle=0），只作参考不作判据。`route.ps1` 已接热路径读档：FRESH 档案直接返回通道（`source=profile`，跳过 snapshot 与 CDP 探测），STALE/无档回退实测（`source=live`）；route 只读档不写档，写档权在 onboard。过期档案重新普查时保留已有 stats 与 quirks；failure、MarkUse、MergeQuirk 和重建共用按档案路径命名的互斥锁。drive 失败统计回写通过 `-RecordProfileFailures` 显式启用：按失败步骤窗口解析进程名，按应用与失败码聚合，只增加 `stats.failures`；按档案路径互斥读改写，MarkUse 与 MergeQuirk 共用同一把锁，写入前留备份并记录审计；若审计写入失败，则从备份恢复档案并报告失败，不改 route 或 quirks。默认关闭。合成靶场覆盖失败回写、无档跳过、默认关闭，共 31/31 断言，并覆盖目标窗口销毁后的安全跳过、同应用同失败码双失败合并和 8 个并发失败写回无丢增量；真实用户任务收益与打包应用进程名稳定性仍未验证。

## 参考文档

- `references/electron.md` — Chromium / Electron 三型分型、实测读数、三种解法与出处
- `references/sources.md` — UFO²、OmniParser、Windows-Use、Computer Use 等方案拆解，
  每一家取了什么、丢了什么、为什么
- `docs/方法谱系与代价测量.md` — 设计依据（六族谱系、代价模型、全部实测台账）
- `docs/常驻手实测.md` — `hand.ps1` 的方法、负载表、边界与复现
- `docs/跨方案同题实测.md` — 与本仓库同题对照的五个引擎、读数与"能抄/不能抄"
- 横向复跑：`..\rivals-bench\SKILL.md`

## 任务级基线复跑

需要复核任务驱动器时，用 pwsh 7 在新目录串行运行文件、原生 UI 和负向靶场：

    pwsh -NoProfile -File (Join-Path $skillRoot 'bench\product_baseline.ps1')

脚本会创建唯一临时目录并写入每项任务报告和 baseline-summary.json。指定 -Base 时目录必须尚不存在。正向 files、ui、recover、rebuild、mcp、decision 项须按各自状态判据通过。原始 negative 必须为 0/1、p_hat=0、LOCATE_NOT_FOUND、尝试 3 次。其他负例必须明确失败，预算用尽时超时动作与跳过步骤都计入分母。命令返回码不作为动作成功证据，脚本会复读状态 JSON 与靶窗日志。测量串行，每项采三次 CPU。doctor 结果只采信 pwsh 7。

MCP 适配器位于 mcp\desktop_tree_mcp.ps1。它只接受有验证判据的有界任务，禁止 exec 和动作重试，并提供只读窗口树检查。MCP Host 需要在有副作用的调用前征得用户确认。线协议自测不能替代真实 Host 或模型互操作测试，参阅 mcp\README.md。

当前边界与成熟度验收路线见 docs\产品验收路线.md。
