# 技能随附资源校验

本文件是 [README](../README.md) 的附录：用文件清单锁定技能入口与随附资源，并在 CLI、MCP 与项目检查中核验。

### 检查技能随附资源

用文件清单锁定一个技能的 `SKILL.md` 及 `references/`、`scripts/`、`assets/`、`agents/`、`prompts/` 内的文件。清单使用相对于技能目录的路径和 SHA-256，可以和项目一起提交，并在另一台 Windows 机器的索引上核验。

```powershell
.\skill-hub.ps1 skill-lock '协作/meeting-actions' | Set-Content -Encoding utf8 meeting.skill-lock.json
.\skill-hub.ps1 skill-check meeting.skill-lock.json
.\skill-hub.ps1 doctor -Project 'C:\path\to\project' -Launch -SkillLock meeting.skill-lock.json -Check -Json
```

`skill-check` 输出新增、修改和删除的文件，发现变化时以退出码 `1` 结束。把清单传给 `doctor -Launch -SkillLock`，就能同时验收项目入口和资源；清单无效或资源已变时，保留待修复的项目文件。核验只读取文件并计算哈希。支持目录里遇到目录联接或符号链接时会给出错误，便于把资源范围保留在技能目录内。

希望 CLI 和 MCP 在实际读取时也核验资源，可以在 `skill-hub.config.json` 配置清单。路径相对于脚本目录。

```json
{
  "skillLocks": {
    "协作/meeting-actions": "./meeting.skill-lock.json"
  }
}
```

这项配置会在读取该技能前验证资源。当清单属于另一个技能、文件有增删改、或入口哈希与索引不一致时，读取报错。`doctor -Launch` 会预检全部已配置的清单，包括当前路由用不到的技能 ID。
