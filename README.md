# update-ai-codeing

Windows 每日检查并按需更新常用 AI CLI 工具（claude code / codex / gemini / ccg-workflow），并在 `claude` 更新后自动更新 `ccline` 与执行补丁。

## 运行

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\scripts\daily-update.ps1
```

## 计划任务（示例）

```powershell
SCHTASKS /Create /SC DAILY /TN "AI Tools Daily Update" /ST 09:00 `
  /TR "pwsh -NoProfile -ExecutionPolicy Bypass -File `"$PWD\\scripts\\daily-update.ps1`""
```

> 如使用的是 Windows PowerShell，可将 `pwsh` 替换为 `powershell`。

