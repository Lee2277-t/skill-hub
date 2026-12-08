# 真实新会话验收

本文件是 [README](../README.md) 的附录：Codex 真实会话验收、MCP 调用证据留存与核验。

已登录 Codex CLI 的 Windows 用户可以用 PowerShell 7 运行一次真实会议用例。这个脚本会先验证独立样例项目，再启动临时 Codex 会话。报告区分 MCP 握手、模型回合完成、按哈希读取，以及最终回复是否使用了样例技能。验收失败返回退出码 `1`。用 `-Case all` 复跑整套样例，也可显式指定 `-CodexExecutable` 或 `-Model`。

```powershell
pwsh.exe -NoProfile -File .\tests\codex-live.ps1 -Case meeting -TimeoutSeconds 90
```

如果只要验证客户端协议，可用 Python 3.10 以上运行 `python tests/codex-loopback.py`。脚本启动已安装的 Codex 可执行文件，使用临时 `CODEX_HOME` 和只监听本机的测试服务。默认测试同一次调用里匹配并读取的流程。`--case release` 验证技术发布和对外公告的排除规则，`--case ambiguous` 和 `--case unrelated` 验证歧义或无匹配时没有把技能正文传给客户端，`--case fallback` 验证通过关键词找到规则外的技能并按哈希读取。会议和发布用例都可加 `--split-calls`，复验先匹配、再按哈希读取的流程。模型能否自行选择和应用技能，仍用上面的真实会话测试验收。

用 `examples` 的索引和空白测试项目。DSH NEXT 从 `install -Project` 后的项目根目录启动。Codex 可在同一个测试项目连接上面的只读 MCP。每个用例开一个新会话，发送普通任务描述。确认客户端的工具调用、工具结果和最后回复。

| 用例 | 任务示例 | 预期 |
| --- | --- | --- |
| 命中 | 把这条会议纪要整理为行动项：王宁周三前审核初稿。 | 读取 `meeting-actions`，回复包含 `[DEMO-MEETING]`。 |
| 排除相近技能 | 为虚构应用做发布检查，仅做技术验收。 | 读取 `release-checklist`，回复包含 `[DEMO-RELEASE]`。 |
| 歧义 | 帮我做发布检查。 | 两个发布候选，请用户确认技术验收还是对外公告。 |
| 无匹配 | 为实验团队写一份可复用的植物拉丁学名排版流程。 | 样例库中没有对应技能，正常回答，无样例标记。 |

这些标记只存在于样例的技能正文。工具结果和标记一起用来判断实际读取及应用情况。真实会话需要客户端的模型与工具可用，独立于[验证与发布](testing.md)里可离线运行的自动化测试。

### 留存 MCP 调用证据

只在测试项目中给 MCP 的 `args` 增加 `"-Evidence", 'C:\path\to\fresh-case.jsonl'`。每次启动用一个新的文件名，目录需要已存在。CLI 会拒绝覆盖已有文件。这份 JSONL 记录服务启动、客户端握手、关键词候选、路由结果与排除项，以及技能读取结果。候选只记录技能 ID 和哈希。

每份记录只用于一个服务会话和一个任务，可以这样核验。命令返回 JSON，验收未通过时退出码为 `1`。关键词搜索必须在路由之后。会议用例还要求按候选的哈希读取。歧义和无匹配用例要求候选数量符合结果，且没有成功读取 MCP 技能。

```powershell
.\skill-hub.ps1 evidence-check 'C:\path\to\meeting.jsonl' matched '协作\meeting-actions'
.\skill-hub.ps1 evidence-check 'C:\path\to\unrelated.jsonl' no-match
.\skill-hub.ps1 evidence-check 'C:\path\to\discovery.jsonl' fallback '写作\参考文献规范'
```

`fallback` 验收规则未命中后通过关键词检索找到的技能。它核对目标技能没有被路由排除，先出现在检索结果中，再按相同哈希成功读取一次。旧版日志仍可用原有的 `matched`、`ambiguous` 和 `no-match` 模式验收。

文件只含调用结果和技能标识，省略用户任务、检索词、技能正文和异常原文。用项目自己的技能时，发布记录前确认目录名可公开。原生技能调用需从客户端的工具记录核验；最终回复是否采用技能需单独核对。

`readMatched: true` 在证据中依次记录路由和校验读取两个阶段，读取事件带 `via: "route_task"`。现有 `evidence-check` 可直接核对这类记录。
