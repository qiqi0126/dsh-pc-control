# Security Policy · 安全策略

## 支持范围 / Supported versions

| 版本 / Version | 支持 / Supported |
| --- | --- |
| 0.1.0（最新 / latest） | ✅ |
| 更早版本 / Older versions | ❌ |

## 安全模型 / Security model

此插件会发送真实输入并真的更改本机状态。可在配置中关闭 `allowWindowClose`、`allowPowerActions`、`allowShell`，或开启 `confirmBeforeAction`；删除默认移入回收站，关机默认延迟 10 秒，提权永远走真实 UAC，所有写操作记录到 `%LOCALAPPDATA%\dsh-pc-control\audit.jsonl`。请仅在受信任的会话与已授权电脑上使用。

This plugin sends real input and really changes local machine state. Disable `allowWindowClose`, `allowPowerActions` or `allowShell`, or enable `confirmBeforeAction` in config. Deletes go to the Recycle Bin by default, shutdown waits 10 seconds, elevation always uses a real UAC prompt, and every write is recorded in `%LOCALAPPDATA%\dsh-pc-control\audit.jsonl`. Use it only in trusted sessions on authorized computers.

## 报告漏洞 / Reporting a vulnerability

请使用 GitHub 的私密漏洞报告渠道（Security → Report a vulnerability），不要为安全问题开公开 Issue，也不要在 Issue 中粘贴真实凭据、主机地址、会话 ID 或日志。

Please use GitHub private vulnerability reporting (Security → Report a vulnerability). Do not open a public issue for security problems and never paste real credentials, host addresses, session IDs or logs into an issue.

请尽量包含：受影响版本、复现步骤、影响范围、最小化脱敏后的证据，以及你希望的修复方向。

Include the affected version, reproduction steps, impact, minimized redacted evidence and any suggested fix.

## 不在范围内的内容 / Out of scope

- 需要本机已被入侵、管理员权限已丢失或恶意插件已安装才能触发的场景 / Scenarios that require an already-compromised machine, admin access or a malicious plugin
- 社会工程、物理访问或第三方软件（DSH、ToDesk、SSH 服务器、pnpm 等）自身漏洞 / Social engineering, physical access or vulnerabilities in third-party software
- 未按 README 提示配置导致的误操作 / Misuse caused by ignoring README guidance
