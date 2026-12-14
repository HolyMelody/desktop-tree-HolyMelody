# 这些方案好在哪、我们取了什么、丢了什么

调研时间 2026-12-13。判据一律写清，凡是"实测"都是本机跑出来的。

## 一句话结论

主流方案分两派：**结构派**（读无障碍树，UFO / Windows-Use / 我们）和**视觉派**
（截图给模型，Anthropic CU / OmniParser）。它们真正的分歧不是"哪个准"，而是
**谁来付那笔账**：结构派付工程复杂度，视觉派付算力和 token。

本机的约束很硬：不装模型、不买 API、不加显存。所以取法是：
**结构为主干，视觉用两样不要钱的东西顶上去**——Windows 自带的离线 OCR 拿文字坐标，
我自己的眼睛（Read 截图）拿图标和布局。

## 当前整合状态（2026-12-14）

后文保留历史调研，里面的固定 UIA 优先、CDP 尚未实现、反复唤醒与无焦点等说法不能当作当前接口契约；实际选路以 SKILL.md 和操作手册为准。

| 来源 | 已吸收或可复用的部分 | 当前状态 |
|---|---|---|
| fastsh | 单命令与独立命令批处理，输出与退出码整理 | fastsh.ps1 已调用外部程序，不随仓库分发。 |
| Windows-MCP | 桌面状态、可选标注截图；按 schema 省略 UI 树、限定显示器；复用输入与等待工具 | 已加入条件选路。本机有 0.8.5 包元数据，本次静态核对源码；当前会话未暴露其 MCP 工具，未完成真实 Host 验证。 |
| pywinauto | Win32/UIA 双后端，按 HWND 定位与读回 | 已有对照脚本和条件选路，未加入运行时自动调用适配层。 |
| Computer Use | 截图理解与必要的可见输入 | 可选协作通道，取决于 Host 工具。 |
| UFO²、Windows-Use、OmniParser、Anthropic CU、RPA 经验 | 混合观察、控件压缩、候选框、坐标空间与状态核验 | 方法借鉴，没有捆绑代理框架、API 或视觉模型。 |
| Terminator / FlaUI 等 | 已有工具能提供的定位与动作 | 条件选路，当前未验证；列入路由不代表已安装。 |

Windows-MCP 官方项目为 https://github.com/CursorTouch/Windows-MCP 。本次源码读取位置是本机 _rivals/venv/Lib/site-packages/windows_mcp/tools/，未启动服务或操作桌面；包元数据不保证目录没有本地改动。执行规则见 [操作手册](operator-guide.md) 的外部后端部分。项目自己的 mcp/desktop_tree_mcp.ps1 不等于 Windows-MCP。

## 逐家拆解

### 1. UFO / UFO²（微软）

HostAgent + AppAgent 两层：HostAgent 决定"用哪个应用、什么顺序"，AppAgent 决定
"怎么点、点哪个"。UFO² 加了 **hybrid control detection**：UIA 层先枚举控件，
再用 OmniParser-v2 从截图上补 UIA 看不见的元素，两路合成一张 control graph。

- **可取**：hybrid 这个思路本身就是我们 `look.ps1` 的骨架（UIA 优先，失败切视觉）。
- **可取**：HOST/APP 分工——但对我们没用，我本来就是那个 Host，不需要再套一层 agent。
- **不可取**：OmniParser 要跑 YOLOv8 + Florence-2（0.23B），A100 上 0.6 s/帧、
  4090 上 0.8 s/帧。这台笔记本没有独显预算，装了也是负担。
- 出处：<http://microsoft.github.io/UFO/ufo2/overview/>、<https://arxiv.org/pdf/2504.14603.pdf>

### 2. OmniParser v2

YOLOv8 检测"可交互区域"（框），Florence-2 给每个框写 caption（"这个是设置齿轮"），
输出 set-of-marks。**它是全行业视觉派的公共底座**。

有一组数字很能说明问题：在 ScreenSpot Pro 上，GPT-4o 裸眼看图只有 0.8%，
接上 OmniParser 变 39.6%。也就是说——**裸视觉定位基本不可用，必须先有"框"**。

- **可取**：这个结论直接决定了我们的做法。我不能让模型对着一张 1803×1203 的
  截图去猜像素，必须先给出候选框。我们的"框"来自两处：UIA 的 ref（原生应用）
  和 OCR 的 bounding box（自绘应用）。
- **不可取**：模型本体。许可还打架（icon_detect 是 AGPL-3.0，v3 才换 MIT）。
- 出处：<https://huggingface.co/microsoft/OmniParser-v2.0>、<https://codersera.com/blog/run-microsoft-omniparser-v2-on-windows-step-by-step-guide/>

### 3. Windows-Use（Jeomon）

`pip install windows-use`，用 UIA 树喂 LLM，动作走 win32，`shell_tool` 直通 PowerShell。
读树 → 决策 → 动作都在它自己的 loop 里，必须传 `llm`。

- **可取**：控件树扁平化（我们 `dump.ps1` 的压缩）、跨步骤记忆。
- **不可取**：整个 agent loop（我的决策能力就是它的 llm 位置，再套一层等于双大脑）；
  它没有动作后验证层；`shell_tool` 全开但没有白名单。

### 4. Anthropic Computer Use

只有五个动词：screenshot / click(x,y) / type / key / scroll。

- **可取**：**坐标缩放这条坑**。官方文档明确写：API 把图压到长边 1568 px，
  模型返回的是压缩后的坐标，工具必须在原始屏幕空间执行，不做换算就会点偏。
  我们的 `see.ps1` / `shot.ps1` 都打印了 `绝对X = 窗口x + 图上x * 系数`，
  就是为了不踩这个坑。
- **可取**：动作后验、日志、"能用键盘就别点鼠标"。
- 出处：<https://docs.anthropic.com/en/docs/agents-and-tools/tool-use/computer-use-tool>

### 5. uia-tree（npm）

不是 agent，是一个读 Electron 无障碍树的库。作者实测 VS Code 连读三次：
**6 → 241 → 3011 个元素**。

- **可取**：这条就是我们 `-Warm` 的依据，也是最省事的一招——重试。
- 出处：<https://www.npmjs.com/package/uia-tree>

### 6. Blue Prism / UiPath 的工程实践

两家 RPA 厂商踩过同一个坑：Chrome/Edge 114 之后，Chromium 只在检测到读屏器时才开 UIA，
于是 `--force-renderer-accessibility`（UiPath 用 `=complete`）成了标配启动参数；
Blue Prism 则记录了"不带 flag 时第一次读失败、后续成功"的现象。

- **可取**：flag 与"首读失败"的因果解释，写进了 `references/electron.md`。
- **不可取**：一般不建议常开——它让进程持续维护无障碍树，是实打实的 CPU 开销。

## 我们最后剩下的东西

| 层 | 成本 | 覆盖 | 用在哪 |
|---|---|---|---|
| UIA 控件表（dump/look） | 4–24 KB → 1–6 KB | 原生应用、唤醒后的 Chromium | 主路径 |
| 离线 OCR（see/ocr） | 本地 CPU，约 1 秒，零联网零费用 | 任何画得出字的窗口 | 自绘窗口、UIA 缺语义 |
| 我自己看截图（shot + Read） | 一张图 | 图标、开关状态、布局 | 前两层都给不出名字时 |
| 记忆（recall） | 几十字节 | 跨会话 | 省掉重复探索 |

三层的关系不是"谁更好"，是**一层比一层贵，也一层比一层盲**。所以顺序写死在
`look.ps1` 里：先 UIA，读不到自动掉到 OCR，还需要认图标就自己看图。

## 没做、但知道怎么做

- **CDP 取完整无障碍树**：`launch --cdp` 起 Chromium，用 `Accessibility.getFullAXTree`
  绕开 UIA。语义最好，但要冷启动应用、端口无鉴权，只在必要时用。
- **装 OmniParser 补图标**：需要 Python + torch + 权重，本机没 GPU，性价比不成立。
- **鼠标坐标点击**：`mouse-click --xy "x,y"` 在本机 1.4.0 上必须 `--headed`，
  而且这个版本没有 `--window-xy`（skill 文档里写了，二进制里没有）。所以坐标点击
  是唯一需要用户点头的动作，其余全部 headless。
