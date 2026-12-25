# 常见问题 · FAQ

## 简体中文

**Q：截图全是黑的？**
A：DSH 必须运行在当前登录用户的交互桌面会话（session 1）。服务、计划任务或其他用户会话中的 DSH 位于 session 0，只能截到黑屏。

**Q：`pc_ui tree` 几乎读不到控件？**
A：游戏、部分 Electron / Qt 应用与完全自绘界面不实现 UI Automation。回退到 `pc_screen screenshot` + `pc_mouse` 坐标点击，或改用 `ref` 之前先确认目标支持 UIA。

**Q：出现 `E_NO_WINDOW` / `E_AMBIGUOUS_WINDOW` / `E_STALE_REF`？**
A：分别表示窗口选择器未匹配、匹配到多个窗口、`ref` 已过期。先 `pc_window list` 拿到明确 `hwnd`，再重新 `pc_ui tree/find`。

**Q：为什么点击或输入没反应 / 报权限错误？**
A：目标窗口可能以管理员权限运行，Windows UIPI 会阻止非提权进程注入输入。用相同或更高权限启动 DSH；`pc_system action=run elevated=true` 会弹真实 UAC，由用户确认。

**Q：`pc_system` 会不会误删文件或关机？**
A：删除默认进回收站（只有显式 `permanent=true` 才永久删除）；关机/重启默认延迟 10 秒并可用 `op=cancel` 取消；可在配置中关闭 `allowPowerActions`、`allowShell`、`allowWindowClose` 或开启 `confirmBeforeAction`。

**Q：怎么审计它做过什么？**
A：调用 `pc_system action=audit` 读取 `%LOCALAPPDATA%\dsh-pc-control\audit.jsonl`，每行一条 JSON，含时间、动作、参数与结果。

## English

**Q: Screenshots are all black.**
A: DSH must run inside the logged-in interactive desktop session (session 1). DSH running as a service, scheduled task or under another user lands in session 0 and can only capture black.

**Q: `pc_ui tree` returns almost nothing.**
A: Games, some Electron / Qt apps and fully custom-drawn UIs do not implement UI Automation. Fall back to `pc_screen screenshot` + `pc_mouse` coordinate clicks, or confirm the target supports UIA before using `ref`.

**Q: `E_NO_WINDOW` / `E_AMBIGUOUS_WINDOW` / `E_STALE_REF`?**
A: The window selector matched nothing, matched several windows, or the ref is stale. Run `pc_window list` for an explicit `hwnd`, then re-run `pc_ui tree/find`.

**Q: Clicks or typing do nothing / permission errors?**
A: The target may run elevated; Windows UIPI blocks input from non-elevated processes. Run DSH at the same or higher integrity level. `pc_system action=run elevated=true` triggers a real UAC prompt for the human.

**Q: Can `pc_system` delete files or shut down by accident?**
A: Deletes go to the Recycle Bin unless `permanent=true` is explicit; shutdown/restart waits 10 seconds and can be aborted with `op=cancel`. Disable `allowPowerActions`, `allowShell` or `allowWindowClose`, or enable `confirmBeforeAction` in config.

**Q: How do I audit what it did?**
A: Call `pc_system action=audit` to read `%LOCALAPPDATA%\dsh-pc-control\audit.jsonl` — one JSON object per line with timestamp, action, arguments and outcome.
