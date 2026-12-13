# fastsh：批量与检索的快通道

外部工具，单文件常驻执行器，不随本仓库分发。

```
C:\Users\xyh\AppData\Local\fastsh\fastsh.exe
```

调用走包装脚本 `scripts\fastsh.ps1`（会找路径、剥掉末尾计时行、返回 JSON）。

## 它省的是什么

它把 rg / fd / awk / jq / sed / diff / outline / slice / compact / xargs / nl / stat / du / fold / tee
等三十余个工具编进**同一个进程**，命令在进程内解析执行，不派生新 shell。

所以它省的是"每条命令起一次进程"的钱——本机一次 `pwsh` 启动 2.2–2.6 s、一次 `node` 0.71 s，
它把这笔固定开销从"每条命令"降到"每次调用一次"。

## 它省不了什么（三条硬边界）

1. **没有 UIA / COM。** 做不了控件树读取、`ValuePattern`、`WM_SETTEXT`、Office 自动化。
   窗口级操作还是走 `hand.ps1` / `look.ps1` / `cdp.ps1`。
2. **不能提权。** 它跑在调用者令牌里，写计划任务、动服务、开受限设备都不行。提权走 `elevate.ps1`。
3. **单条小命令收益有限。** 只跑一条 `git status` 时，包装脚本自己的一次 `pwsh` 启动就把省下的又花掉了。
   批量（≥5 条）才有意义；预算允许时优先让它一次跑完一组。

## 三个容易踩的坑

- `fetch` / `slice` / `outline` / `websearch` 是**内置命令**，不是子命令：写 `fastsh run "slice app.log:120-160"`，
  不是 `fastsh fetch ...`。
- 每条结果末尾有一行计时标记，**写在 stdout**：`[3ms · built-in]`、`[1503ms · external · timed out]`。
  解析前必须先剥掉，否则 JSON/CSV 必错。包装脚本默认已剥。
- 内置命令单行多命令用 `|` 连接时行为与 shell 不同，复杂管道先拆成多条独立命令。

## 什么时候选它

| 场景 | 选 |
|---|---|
| 一次要跑十几条独立命令、扫多个目录、批量改名/统计 | fastsh |
| 有现成 CLI（git / 7z / Office COM） | `route.ps1 -Action` |
| 要读窗口控件、点按钮、改设置 | `hand.ps1` |
| 要管理员 | `elevate.ps1` |

## 出处

上游说明在本机 `C:\Users\xyh\Doubao\skills\fastsh\SKILL.md`。本文件只留路由与边界，
不复制它的三十余条命令说明——复制两份必然不同步。