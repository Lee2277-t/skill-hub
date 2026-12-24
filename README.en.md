# skill-hub

[中文说明](README.md) · **English** · [Getting Started (EN)](docs/getting-started.md#english-quick-start)

Windows PowerShell CLI for maintaining local agent skill libraries: builds `index.json`, installs marked routing rules into **Codex and DSH NEXT** (with `-DryRun` and `rollback`), diagnoses broken links and duplicate names via `doctor`, and runs offline routing regression checks (`route-check`, `route-coverage`, `route-review`).

## Quick Start (Windows PowerShell 5.1+ / 7+)

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\examples\setup-demo.ps1
```

Manual demo flow:

```powershell
Copy-Item .\examples\skill-hub.demo.json .\skill-hub.config.json
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill-hub.ps1 index
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill-hub.ps1 find '会议纪要'
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill-hub.ps1 install -DryRun
```

## License

[MIT](LICENSE) © 2026 LeeConstantine
