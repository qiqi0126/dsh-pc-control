# 测试说明 · Testing

## 简体中文

| 检查项 | 方式 / 命令 | 结果 |
| --- | --- | --- |
| JavaScript 语法 | 对 `index.js`、`lib/*.js` 运行 `node --check` | 全部通过 |
| PowerShell 语法 | 用 `Parser::ParseFile` 解析 `backend/*.ps1` 与 `test/*.ps1`（13 个文件） | 0 错误 |
| 端到端 GUI 回归（需交互桌面） | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File test\verify-all.ps1` | 随仓库提供；发布前未自动运行，以免抢占真实键鼠 |
| 输入专项回归 | `test\check-input.ps1` + `test\target-input.ps1` | 随仓库提供 |
| UIA 专项回归 | `test\check-uia.ps1` + `test\target-uia.ps1` | 随仓库提供 |

`test\verify-all.ps1` 依次执行：静态检查（后端脚本纯 ASCII 且可解析）、启动 `agent.ps1` 握手，以及逐项调用每个操作并输出 PASS/FAIL；退出码为失败项数量（0 表示全部通过）。运行回归会打开测试窗口并发送真实输入，请在无人使用电脑时执行。

## English

| Check | How / command | Result |
| --- | --- | --- |
| JavaScript syntax | `node --check` on `index.js` and `lib/*.js` | all passed |
| PowerShell syntax | `Parser::ParseFile` on 13 scripts under `backend/*.ps1` and `test/*.ps1` | 0 errors |
| Full GUI regression (interactive desktop) | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File test\verify-all.ps1` | included; not auto-run during publishing to avoid taking over real input |
| Input regression | `test\check-input.ps1` + `test\target-input.ps1` | included |
| UIA regression | `test\check-uia.ps1` + `test\target-uia.ps1` | included |

`test\verify-all.ps1` runs static checks (backend scripts pure ASCII and parsable), spawns `agent.ps1` for the handshake, then drives every op once with PASS/FAIL; exit code equals the number of failed checks (0 = all good). It opens test windows and sends real input — run it when nobody is using the computer.
