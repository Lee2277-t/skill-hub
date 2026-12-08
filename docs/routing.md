# 任务路由与规则审查

本文件是 [README](../README.md) 的附录：用完整任务匹配技能、审查规则变更，以及检查用例覆盖面。

## 用完整任务匹配技能

把项目里已经确认的术语记录在规则文件中，通过配置的 `routes` 或命令行的 `-Routes` 指向它。规则文件跟项目一起管理，用相对于技能库的 ID 指定入口。下面的示例使用仓库随附的合成技能。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill-hub.ps1 index -Root examples/skills -Hub .demo/index
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill-hub.ps1 route '把会后待办按负责人整理一下。' -Root examples/skills -Hub .demo/index -Routes examples/routes.demo.json
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill-hub.ps1 route-check examples/routing-cases.demo.json -Root examples/skills -Hub .demo/index -Routes examples/routes.demo.json -Json
```

命中一条规则时，结果给出技能 ID、命中的原始短语和索引里的 SHA-256。命中多条时保留候选，明确返回 `ambiguous`。排除词命中的技能会出现在 `excluded` 中，便于核对原因。匹配支持连续中文、全角英文和粘贴文本中的换行、多余空格及制表符。预期结果保存在用例文件中，可以连同规则提交给团队并放进 CI。

配置了规则的 MCP 会公开 `route_task`。传入 `readMatched: true` 时，唯一命中会在同一次调用中校验 SHA-256，并在 `content` 返回正文。歧义或无匹配时，`content` 为 `null`。省略这个参数仍可只查看路由，随后把 `selected.id` 和 `selected.sha256` 分别作为 `read_skill` 的 `id` 和 `expectedSha256`。文件在索引后被改动时，读取会失败，重建索引后可复验。随包的 10 个用例涵盖连续中文、相似技能、明确排除、全角字符和无匹配。

显式规则只覆盖配置的技能。收到仍适合复用技能的未命中任务时，启动规则会让 Agent 继续用关键词检索索引并跳过 `excluded` 中的候选。查到合适技能后，可按候选的索引哈希校验正文。

终端可在 `route` 加 `-ReadMatch` 完成同样的操作。需要从歧义候选里选择时，用 `read '<id>' -ExpectedSha256 '<sha256>'`，并使用和路由命令相同的 `-Root` 与 `-Hub`。已经安装过项目规则的用户可重新运行 `install -Project` 更新引导。

### 规则变更审查

运行下面三条命令。示例提案故意把「行动项」加进发布公告规则，同时移除了会议技能的「仅翻译」排除词。首次运行时，先建示例索引。

```powershell
.\skill-hub.ps1 index -Root examples/skills -Hub .demo/index
.\skill-hub.ps1 route-check examples/routing-cases.demo.json -Routes examples/routes.proposed.demo.json -Root examples/skills -Hub .demo/index
.\skill-hub.ps1 route-review examples/routing-cases.demo.json -Routes examples/routes.demo.json -ProposedRoutes examples/routes.proposed.demo.json -Root examples/skills -Hub .demo/index
```

普通回归仍通过 10 个用例。变更审查生成 77 条探测输入，其中 10 条拦截合并。例如「会议行动项」从唯一命中变成两个技能都匹配，「会后待办仅翻译」从无匹配变成选中会议技能。

- 当前规则使用 `-Routes` 或项目配置中的 `routes`。提案用 `-ProposedRoutes` 指定。两份规则共用当前索引，审查不会写入索引、配置或技能文件。
- 探测输入取自两份规则的触发短语，并把每条规则的触发短语与它的排除短语逐一拼接。两个短语在中文字符处相接时，还会检查不加空格的连写形式。普通新增的唯一命中允许通过。原来的唯一命中变了、歧义加入了新技能，或者明确排除被绕过时，默认拦截。对有意改变的结果，在用例里加入该探测短语和期望的状态、候选 ID。通过的用例只确认对应输入。
- `-Json` 输出每个变化的复现短语、新旧状态、技能 ID、匹配及排除原因。用例失败或存在未经确认的拦截项时，退出码为 `1`。CI 可以直接保留这份报告。

这里测的是项目显式路由规则。模型根据正文或客户端的原生技能发现机制做出的选择，用[真实新会话验收](live-acceptance.md)。

### 查看用例覆盖面

```powershell
.\skill-hub.ps1 route-coverage examples/routing-cases.demo.json -Routes examples/routes.demo.json -Root examples/skills -Hub .demo/index -Json
```

报告为每个技能列出通过的唯一命中、歧义和排除用例，也列出尚未被证明的触发词和排除词。比如普通回归通过全部 10 条时，仍没有用例验证会议技能的「仅翻译」排除词。通过用例才能贡献覆盖，歧义用例单独列出。可用 `-Check` 要求每个配置的触发词至少在一次唯一命中中出现，每个排除词至少有一次通过的排除用例，适合想把规则覆盖率一起纳入 CI 的项目。
