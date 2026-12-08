# 快速上手

本文件是 [README](../README.md) 的附录：五分钟试用、手动配置示例，以及接入真实客户端前的准备。

## 五分钟试用

从解压后的目录执行。命令会在临时目录建一个独立试用项目，运行启动检查和 10 个任务用例，并在 JSON 里给出项目路径和示例命中的技能 ID。可以用 `-Destination` 指定一个尚不存在的目录。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\examples\setup-demo.ps1
```

### 手动配置示例

下载或克隆本仓库，在仓库目录执行。示例把索引和两个测试用规则文件写进 `.demo`。

```powershell
Copy-Item .\examples\skill-hub.demo.json .\skill-hub.config.json
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill-hub.ps1 index
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill-hub.ps1 find '会议纪要'
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill-hub.ps1 install -DryRun
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill-hub.ps1 install
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill-hub.ps1 doctor -Optimize
```

`find` 应返回 `meeting-actions`。把关键词改为 `发布检查` 会看到两个候选，加上 `回滚清单` 后工程发布流程排在前面。示例的 `AGENTS.md` 带有可直接运行的搜库命令。

接入真实客户端时，修改 `skillsRoot`、`hubDir`，并把 `instructionTargets` 指向自己的规则文件。先用 `install -DryRun` 核对写入位置，再运行 `install`。Codex 读取用户级 `AGENTS.md`，DSH NEXT 可使用其配置主目录的 `AGENTS.md`。目标旁存在非空的 `AGENTS.override.md` 时，安装器会更新生效的覆盖文件。已有规则文件变更前会留存备份。

全局规则会随新会话加载，实际选择和使用技能由 Agent 完成。Agent 需要能够执行检索命令并读取技能文件；不同客户端的权限和运行环境可能不同。

## English quick start

Skill Hub checks which local skill an agent should use, verifies the files that ship with it, and lets a team preview or roll back project upgrades. On Windows, extract the package and run `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\examples\setup-demo.ps1`. The JSON report gives you an isolated sample project, three connected skills, and the results of ten routing cases. Start Codex or DSH NEXT in that sample project to try it with an agent.
