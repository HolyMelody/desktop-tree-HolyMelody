# Electron / Chromium 窗口为什么读不出控件，怎么办

## 一、先分型，别猜

Windows 窗口的无障碍树有三种状态，处理方式完全不同。先跑：

```powershell
pwsh -NoProfile -File scripts\probe.ps1 -App <exe>
```

| 型 | 表现 | 原因 | 正确做法 |
|---|---|---|---|
| T1 原生 | refs 十几到几十，含 button/menuitem/edit | Win32 / UWP / WinUI | 直接 `dump.ps1` |
| T2 Chromium | 首次 0 或个位数，多次读逐次变多 | 渲染进程按需构建 a11y 树 | `-Warm 5` 重试；语义仍差则加 `--force-renderer-accessibility=complete` 重启 |
| T3 无树 | 永远 0，只有一个 window 节点 | 自绘 UI（egui / 游戏 / 部分 Qt / Canvas） | UIA 无效，只能截图 + 坐标 |

本机实测（2026-12-13，agent-desktop 1.4.0）：

| 应用 | 型 | 连续 5 次读数 |
|---|---|---|
| 记事本 notepad.exe | T1 | 17 / 17 / 17 / 17 / 17 |
| 画图 mspaint.exe | T1（UWP 边框） | 18 → 57（重试后变厚） |
| 百度网盘 BaiduNetdiskUnite.exe | T2 | 0（首次）→ 127 稳定 |
| Clash of Rust clash-desktop-ui.exe | T3 | 0 / 0 / 0 / 0 / 0 |
| 豆包 Doubao.exe | T2 | 76–111 波动（窗口正在被操作） |

## 二、T2 的根因：a11y 树是「懒构建」

Chromium 不预先构建完整无障碍树，只在一件事发生时开始构建：有 UIA/AT-SPI 客户端来查询。
构建是渐进的，所以第一次读常常只拿到骨架。

社区实测（npm `uia-tree` 作者）：对 VS Code 连续读三次，元素数为 **6 → 241 → 3011**。
本机百度网盘从 0 到 127 只需要两次。**结论：重试本身就是解法，不需要改任何配置。**

`dump.ps1` 的 `-Warm`（默认 3）就是干这个：连读，取元素最多的那次，并在表头打印
`~ 唤醒 3 次: 0 -> 127 refs`。

顺带一个副产品：唤醒对**超时**也有效。本机画图出现过 `TIMEOUT -> 18 -> 25 -> 57`，
第一次直接超时，第二三次才拿到树。所以看到 `TIMEOUT` 不要立刻放弃，`-Warm 5` 再来。

## 三、语义仍然差的时候：强制开启无障碍

先给一个本机的实证，说明"ref 多"和"语义好"是两件事。百度网盘 127 个 ref 时：

| 搜索词 | 命中 |
|---|---|
| `button` | 8 条（"上传"、"会员中心"、"关闭自动备份提示"…） |
| `会员` | 2 条 |
| `文件` | **0 条**（127 个 ref 里一个都没有） |
| `头像` | **0 条** |

界面左侧"我的文件"、右上角头像都真实存在，但无障碍树里只有匿名 `group`，
名字为空。也就是说：**能点到的控件拿得到，"看起来是文字的东西"拿不到。**
这时不要怀疑脚本，是页面没写 ARIA。

T2 唤醒后可能出现大量无名 `group`（百度网盘就是这样：127 个 ref，一半没有名字）。
这是因为页面没有写 ARIA，Chromium 只能报结构不报语义。此时换一条路：

### 3.1 冷启动加 flag（最简单）

```powershell
& "E:\app\某Electron应用\app.exe" --force-renderer-accessibility
```

Chromium 官方文档明确写：要给 Chrome/Chromium 开启无障碍，启动时加
`--force-renderer-accessibility`。UiPath 在 2023 年的实践里用的是更强的
`--force-renderer-accessibility=complete`，用来绕开 Chrome/Edge 114 之后
"必须检测到读屏器才开 UIA" 的改动。

代价：该进程会一直维护无障碍树，CPU 占用上升。这正是它默认关闭的原因。

### 3.2 应用自己开

Electron 提供 `app.setAccessibilitySupportEnabled(true)`，可以在应用设置里
暴露 Chrome 的无障碍树；系统里有读屏器（JAWS/NVDA）时 Electron 会自动开启。
所以偶尔有个偏门办法：装了 NVDA 并运行，Electron 应用会主动开树。

### 3.3 走 DevTools 协议（绕开 UIA）

Chromium 系进程可以用 `--remote-debugging-port=9222` 起，然后用 CDP 的
`Accessibility.getFullAXTree` 直接拿渲染器的完整无障碍树 —— 不经 Windows UIA，
不受"懒构建"和"UIA 桥"影响。

agent-desktop 已内置这条路：

```powershell
agent-desktop launch --cdp 9222 <程序>
# 返回 data.cdp，端口只绑回环
```

注意它只对新启动的 Chromium 进程有效（已运行实例会 `ACTION_FAILED`），
且端口**无鉴权**，任何本地进程都能控制该应用的内容 —— 只在你需要的那一步开，
用完 `close-agent` / `close-app` 关掉。

### 3.4 本 skill 自带的 CDP 通道（已实测）

`scripts\cdp.ps1` + `scripts\cdp-tree.mjs`，只依赖 node 22+（内置 WebSocket），不用装 npm 包。

```powershell
pwsh -NoProfile -File scripts\cdp.ps1 -Port 9222 -Match '保存配置'        # 语义树 + 坐标
pwsh -NoProfile -File scripts\cdp.ps1 -Port 9222 -Match '保存配置' -Click # 无鼠标点击
```

本机实测（Edge 159 + 一个自带按钮的测试页）：AX 树报 6 个节点，`保存配置` 命中并给出
`56,141` 坐标；`-Click` 后页面标题变成 `CDP测试页-已保存`，说明点击真的送到了渲染器。

三条必须记住的边界：

- **点完不一定完全不打扰**：`Input.dispatchMouseEvent` 不移动系统鼠标指针，但 3 次点击里
  有 1 次观察到目标浏览器窗口被提到前台。要绝对静默，把原前台窗口还原。
- **坐标是页面坐标**，不是屏幕坐标。窗口有缩放（Ctrl+/-）或多显示器缩放不一致时会偏。
- **只能连"带着端口启动"的进程**；对已经在跑的 Electron 应用事后开不了，只能冷启动一份新的。
  连不上时脚本报 `CDP_UNREACHABLE`，`look.ps1` 会自动跳过这层去 OCR。

## 四、T3 别浪费时间

Clash of Rust 这种：窗口返回 `role=window`，零子节点，`complete=true`。
这不是"没读完"，是**这个应用根本没实现无障碍** —— 它把界面画在 canvas 上，
系统里没有可供 UIA 读取的控件对象。加 `--force-renderer-accessibility` 也没用
（它不是 Chromium）。唯一出路是截图 + 坐标点击。

## 五、出处

- Chromium `accessibility/inspect` 文档：`--force-renderer-accessibility` 的开法
  https://chromium.googlesource.com/chromium/src/tools/+/refs/heads/main/accessibility/inspect
- Electron 官方《Accessibility》：自动开启条件与 `setAccessibilitySupportEnabled`
  https://www.electronjs.org/docs/latest/tutorial/accessibility/
- npm `uia-tree`：Electron 渐进唤醒实测 6 → 241 → 3011
  https://www.npmjs.com/package/uia-tree
- Blue Prism 文档：不带 flag 时首次读会失败，后续成功
  https://documentation.blueprism.com/bp-7-2/en-us/Guides/chrome-firefox/chrome-firefox-uia.htm
- UiPath 23.4 发布说明：`--force-renderer-accessibility=complete`
  https://docs.uipath.com/ja/activities/other/latest/ui-automation/release-notes-uipath-uiautomation-activities-v23-4

以上 5 条为文档出处；本文第一节的读数为本机 agent-desktop 实测，可用
`probe.ps1` 复现。