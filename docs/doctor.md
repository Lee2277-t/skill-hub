# 技能库体检

本文件是 [README](../README.md) 的附录：`doctor` 的检查项、`-Fix` / `-Optimize` 的行为与 `rollback` 的边界。

## 命令

```powershell
.\skill-hub.ps1 doctor
.\skill-hub.ps1 doctor skill-hub
.\skill-hub.ps1 doctor skill-hub -Clients codex
.\skill-hub.ps1 doctor -Json
.\skill-hub.ps1 doctor -Fix -DryRun
.\skill-hub.ps1 doctor -Fix
.\skill-hub.ps1 doctor -Optimize
```

普通体检是只读操作。显式 Markdown 死链和索引失效归为**故障**，同名变体与疑似行内路径归为**待核对**，描述过短、入口过长等归为**优化建议**。`-Json` 中每条发现包含 `severity`、`code`、`path`，有源行时也会给出 `line`。

将 `doctor -Check -Json` 放进 CI 时，存在故障返回退出码 `1`，只有建议或待核对项返回 `0`。`doctor -Project ... -Check` 也可检查项目联接缺失、断链、冲突和来源失效。门禁会保留完整的 JSON 报告。

全库 `-Fix` 会重建过期、损坏或缺失的索引，并归档有同名正式入口的 `.bak-YYYYMMDD` 技能目录。目标已有同名备份时保留双方。指定技能名时只处理匹配的备份。修复前会创建逐项日志，输出 `修复日志`，JSON 对应字段为 `journal`。部分失败时，已完成的操作仍可从这份日志撤回。

```powershell
.\skill-hub.ps1 rollback -Journal '<doctor 输出的修复日志>' -DryRun
.\skill-hub.ps1 rollback -Journal '<doctor 输出的修复日志>'
```

回滚会核对文件和目录状态，跳过后来改动的索引或已有恢复目标的目录。回滚索引时，会另存修复后的索引供核查。技能正文与同名正式版本由使用者审阅。

`-Optimize` 增加名称兼容性、描述质量、超过 500 行的入口和同一客户端多份同名技能等检查。描述重叠根据开头文字判定，需要结合实际触发场景判断。
