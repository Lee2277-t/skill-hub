# skill-hub

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE) [![Latest release](https://img.shields.io/github/v/release/Lee2277-t/skill-hub?display_name=tag)](https://github.com/Lee2277-t/skill-hub/releases)

[![Windows checks](https://github.com/Lee2277-t/skill-hub/actions/workflows/windows.yml/badge.svg)](https://github.com/Lee2277-t/skill-hub/actions/workflows/windows.yml)

Windows 上的本地技能库维护工具。它为 **Codex 和 DSH NEXT** 生成启动规则，让 Agent 收到任务后按需检索技能。`doctor` 检查索引、技能入口和引用，也能预览、修复和撤销常见故障。

合并技能规则前，可以离线比较新旧规则。[`route-review`](#规则变更审查) 从规则生成复现短语，找出手写用例遗漏的技能冲突和排除词失效。

**环境**　Windows、Windows PowerShell 5.1 或 PowerShell 7。核心 CLI 和示例可离线运行。

**English quick start.** Skill Hub checks which local skill an agent should use, verifies the files that ship with it, and lets a team preview or roll back project upgrades. On Windows, extract the package and run `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\examples\setup-demo.ps1`. The JSON report gives you an isolated sample project, three connected skills, and the results of ten routing cases. Start Codex or DSH NEXT in that sample project to try it with an agent.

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

## Codex 与 DSH NEXT 项目原生发现

`install -Project` 将当前索引里的技能用 Windows 目录联接挂到项目的 `.agents/skills`，并为该项目生成启动规则。适合两个客户端需要随同一个项目自动查找技能的场景。从该项目根目录开新会话。建议将项目相关的技能放在一个较小的索引中，大库仍可按需用命令查找。

```powershell
.\skill-hub.ps1 install -Project 'C:\path\to\project' -DryRun
.\skill-hub.ps1 install -Project 'C:\path\to\project'
```

同名的索引条目、路径失效的技能以及不符合客户端命名规则的技能会跳过。项目里已有同名文件或目录时会保留。目录联接直接指向本机技能库；分享项目时只提交自己确认可以公开的文件。默认 `install` 仍使用 `instructionTargets` 定义的入口。

如果从 Git 根目录加载的说明和当前 Skill Hub 标记块合计超过 Codex 默认的 32 KiB，安装和预演都会报错，保留团队文件和技能目录。团队使用自定义的 `project_doc_max_bytes` 时，可以给项目安装传入相同的 `-InstructionBudgetBytes`。

项目安装和项目体检要求索引记录的技能库位置与 `-Root` 或配置中的 `skillsRoot` 一致。切换技能库时先用新路径运行 `index`，再安装或修复项目联接。

项目安装会先核对已配置的路由文件。文件打不开或规则无效时，安装以及带 `-Launch` 的项目修复会保留现有说明和联接。

### 维护项目联接

```powershell
.\skill-hub.ps1 doctor -Project 'C:\path\to\project' -Json
.\skill-hub.ps1 doctor -Project 'C:\path\to\project' -Fix -DryRun
.\skill-hub.ps1 doctor -Project 'C:\path\to\project' -Fix
.\skill-hub.ps1 rollback -Project 'C:\path\to\project' -Journal '<修复日志>' -DryRun
```

项目体检会列出已连接、缺少、冲突、仅项目存在和来源失效的技能。JSON 用 `source` 表示索引期待的来源，用 `actualSource` 表示当前联接目标。项目修复只补齐来源有效且目标位置空闲的联接。已有的联接、普通目录与项目规则保留。`install -Project` 和项目修复都记录本轮新建的联接。撤回时去掉命令中的 `-DryRun`，工具会核对项目和当前目标，再撤回记录中的联接。技能源文件和 `AGENTS.md` 独立保留。

### 检查新会话启动入口

```powershell
.\skill-hub.ps1 doctor -Project 'C:\path\to\project' -Launch -Check -Json
.\skill-hub.ps1 doctor -Project 'C:\path\to\project' -Launch -Fix -DryRun -Json
.\skill-hub.ps1 doctor -Project 'C:\path\to\project' -Launch -Fix -Check
.\skill-hub.ps1 doctor -Project 'C:\path\to\project' -Launch -Cases examples/routing-cases.demo.json -Check -Json
```

`-Launch` 检查指定项目目录下实际选用的 `AGENTS.override.md` 或 `AGENTS.md`，区分缺少标记块、安装路径或配置已变更、以及格式无法安全处理。Codex 的项目级覆盖文件即使为空也会占据该目录的说明入口。如果配置了路由，也验证规则中的每个技能能否按索引的 SHA-256 读取。`-Check` 在项目就绪时返回 `0`，否则返回 `1`。该报告可用于升级后的 CI，也可以在模型服务离线时运行。

`-Fix` 可刷新有效启动文件中的 Skill Hub 标记块，保留团队文本、换行、UTF-8 BOM 和此前版本的备份。路由无效、技能校验失败或标记已经损坏时，保留该启动文件，并在报告里给出原因。检查范围是所指定的项目目录、技能联接和当前 Skill Hub 配置。子目录覆盖、客户端配置和模型有没有实际调用工具，按下方真实新会话流程单独验收。

JSON 的 `index.status` 会区分 `missing`、`invalid`、`root-mismatch` 和 `ready`。无法使用索引时，项目体检保留可解析的报告，暂不修复联接或启动文件。用 `-Cases` 加入和 `route-check` 相同的用例文件，就能在一份报告里检查同一份索引、启动说明、技能校验和任务预期。失败用例会列出预期和实际的候选技能。启用 `-Cases` 后，失败或不可运行的用例会拦住当次 `-Fix`，待用例通过后再写入变更。

`launch.dshDiscovery` 按 DSH NEXT 默认的 Git 根目录寻找项目 `.dsh/skills`，并提示其中可能盖住共享联接的同名入口。它会读取入口声明的名称，因此改过文件名的入口也能识别。发现结果供只读核对。可分享摘要给出是否使用父级 Git 根目录及同名入口数量。[DSH NEXT 技能发现顺序](https://github.com/xue-ding-e/DSH-Next/blob/main/docs/subsystems/skills.md#local-discovery-priority)

`launch.instructionBudget` 的 `blockEndBytes` 是当前文件从开头到 Skill Hub 标记块末尾的 UTF-8 字节数，`ancestorBytes` 是从最近的 Git 根目录到当前目录之前生效的说明文件字节数。两者合计默认使用 Codex 的 32 KiB 上限。超过上限时，体检会标记未就绪，保留团队文件。使用自定义 `project_doc_max_bytes` 时，用 `-InstructionBudgetBytes` 传入同一上限。自定义项目根标记、备用说明文件名和客户端加载结果可用真实会话核验。[Codex 项目说明加载代码](https://github.com/openai/codex/blob/main/codex-rs/core/src/agents_md.rs)

需要把结果发到问题单时，用 `doctor -Project <项目目录> -Launch -ShareReport -Check`。它输出只读 JSON 摘要，保留就绪状态、失败阶段和数量，省略本机路径、技能 ID、任务案例名和异常原文。如果配置文件在项目检查前就读失败，仍会输出 `configuration-error`。要定位具体文件，使用完整的本地 `-Json` 报告。

### 换目录升级已有项目

先保留旧版的 `index.json`，用新版配置指向新技能库并运行 `index`。旧索引只用于核对项目联接的原目标，旧技能目录即使已迁走也可识别。下面的命令在新版目录执行。

```powershell
$project = 'C:\path\to\project'
$previous = 'C:\path\to\previous\index.json'
.\skill-hub.ps1 doctor -Project $project -FromIndex $previous -Launch -Fix -DryRun -Json
.\skill-hub.ps1 doctor -Project $project -FromIndex $previous -Launch -Fix -Check -Json
```

预览里的 `planned-move` 是可迁移项。只有当前联接准确指向旧索引中同名技能的唯一来源，且新版也存在有效的唯一来源，才会迁移。项目自己的技能和指向无关目录的联接保留。结合 `-Launch` 时，同一轮还会更新项目启动说明；说明无法安全写入或路由不可用时，本轮暂不迁移技能联接。同名的自有技能会作为冲突保留供核对。使用 Codex MCP 时，将客户端配置中的脚本路径更新到新版安装目录。

JSON 输出的 `journal` 同时记录原技能联接和本轮改动的启动说明。用上节的 `rollback -Project … -Journal …` 可以预览或恢复两者。回滚会跳过后来由团队替换的联接或修改过的启动文件。旧技能目录若已搬走，恢复的旧联接会回到原来的失效状态。

### Codex 只读 MCP（可选）

Codex 会话可配置 `skill_hub` 后通过两个工具查询和读取当前库。在受信任项目的 `.codex/config.toml` 中填写，路径替换为自己的安装位置。如果已有 MCP 配置，把这一节合并进去。

```toml
[mcp_servers.skill_hub]
command = "powershell.exe"
args = ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", 'C:\path\to\skill-hub.ps1', "mcp"]
```

服务使用脚本旁的配置文件，也可在 `args` 末尾加 `-Root`、`-Hub` 与对应的路径。先生成索引。`search_skills` 返回候选简介、标识和索引中的 `sha256`，可将哈希作为 `expectedSha256` 传给 `read_skill` 校验读取。服务没有写入或通用命令执行工具。首次配置后开新会话验证。

## 命令

| 命令 | 作用 |
|---|---|
| `index` | 扫描技能库，生成 `index.json` |
| `find <关键词...>` | 检索技能与知识库，按相关度排序 |
| `route <完整任务> [-ReadMatch]` | 按任务匹配技能，可在唯一命中时校验并返回正文 |
| `read <技能 ID> -ExpectedSha256 <哈希>` | 对照路由返回的哈希读取索引内的技能正文 |
| `skill-lock <技能 ID>` | 生成入口和约定资源目录的文件哈希清单 |
| `skill-check <校验清单>` | 检查相同技能有哪些文件新增、修改或删除 |
| `route-check <用例文件>` | 复跑技能路由用例，发现变化时退出码为 1 |
| `route-coverage <用例文件>` | 复跑用例，找出尚无用例证明的触发词和排除词 |
| `route-review <用例文件> -ProposedRoutes <规则文件>` | 比较新旧规则，拦截未经确认的误选、歧义和排除失效 |
| `list` | 按分类列出全部 |
| `install` | 把说明写进 `AGENTS.md`（带标记，可重复运行） |
| `sync` | 装一个 `skill-hub` 路由器技能到各客户端 |
| `adopt` | 把只在客户端里的技能并入中心库（只复制，不删原件） |
| `doctor [技能名]` | 查索引失效、同名来源和缺失的本地引用 |
| `rollback -Journal <路径>` | 撤销一轮修复，可加 `-DryRun` 预览 |

常用参数：`-Root` 技能库位置 · `-Hub` 索引位置 · `-Clients` 要同步的客户端 · `-DryRun` 只演练 · `-Json` 机器可读输出。

---

## 技能库体检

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

## 配置

实际使用可复制 `skill-hub.config.example.json` 并修改路径。配置内的相对路径以脚本所在目录为基准，支持 `~`、`$变量`、`${变量}` 和 `%变量%`。显式 `-Root`、`-Hub` 优先于配置。

不建配置文件时，默认从 `~/.skills` 扫描，在 `~/.skill-hub` 保存索引。重建索引时会先生成完整快照，再替换索引文件，以便并行检索继续使用完整快照。默认启动规则目标为 `CODEX_HOME` 和 `DSH_HOME` 下的 `AGENTS.md`，未设置相应变量时分别使用 `~/.codex` 和 `~/.dsh`。

在 PowerShell 中可用 `.\skill-hub.ps1 sync -Clients codex,dsh` 将路由器同步到两个客户端的 `skills` 子目录。默认使用与 `install` 相同的 `CODEX_HOME` 和 `DSH_HOME`。配置了 `clients` 时，按其中的路径同步。

加上 `-DryRun -Check` 可将同步预演用于 CI。索引缺失、客户端路径不可用，或现有入口指向不同来源时，预演会返回退出码 `1`。发生冲突时保留现有入口。

同步要求索引记录的库目录与 `-Root` 或 `skillsRoot` 一致。切换库时，先为新目录建立索引，再同步路由器或全量技能。

## 关于目录结构

```
<skillsRoot>/
├── 01-办公文档/
│   ├── ppt-master/SKILL.md
│   └── doc-typeset/SKILL.md
└── 02-开发/
    └── code-review/SKILL.md
```

分类就是第一层目录名。`_` 开头的目录（如 `_archive`）会被当成存档，不参与检索。

技能自己的结构随意，`index` 只认 `SKILL.md`。

---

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

这里测的是项目显式路由规则。模型根据正文或客户端的原生技能发现机制做出的选择，用下方的真实新会话验收。

### 查看用例覆盖面

```powershell
.\skill-hub.ps1 route-coverage examples/routing-cases.demo.json -Routes examples/routes.demo.json -Root examples/skills -Hub .demo/index -Json
```

报告为每个技能列出通过的唯一命中、歧义和排除用例，也列出尚未被证明的触发词和排除词。比如普通回归通过全部 10 条时，仍没有用例验证会议技能的「仅翻译」排除词。通过用例才能贡献覆盖，歧义用例单独列出。可用 `-Check` 要求每个配置的触发词至少在一次唯一命中中出现，每个排除词至少有一次通过的排除用例，适合想把规则覆盖率一起纳入 CI 的项目。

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

## 已知限制

- `find` 按关键词匹配，全角和半角字母、数字及标点可互相匹配。需要在完整任务中识别同义词时，在规则文件中列出项目实际用的短语。
- `find -Json` 遇到空查询或索引缺失、损坏时，返回带 `error` 的 JSON，退出码为 `1`。有效查询无匹配时，返回空数组，退出码为 `0`。
- 多行技能描述会合并空白后进入索引。YAML 的 `>`、`|` 及其缩进、尾部换行指示符都可用于描述，描述中的缩进分隔线会保留为正文。[YAML 块标量格式](https://yaml.org/spec/1.2.2/#811-block-scalar-headers)
- **知识库只索引标题**，没有做正文全文检索。
- **`sync` 不删东西**。客户端里同名的真实目录会被记为"冲突"并跳过，
  避免误删你改过的版本。
- **只处理 `SKILL.md` 格式**。别的约定（比如纯 README 的技能）需要自己加解析。

---

## 真实新会话验收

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

这些标记只存在于样例的技能正文。工具结果和标记一起用来判断实际读取及应用情况。真实会话需要客户端的模型与工具可用，独立于下面可离线运行的自动化测试。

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

## 验证

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/selftest.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/release.ps1
```

GitHub Actions 用 Windows PowerShell 和 PowerShell 7 跑这两个测试脚本。测试目录包含中文和空格，数据为合成样例，覆盖安装、检索、修复、部分失败和回滚。真实 Agent 的触发测试需要可用的客户端和模型服务，单独记录在发布验收报告中。

GitHub Actions 还会验收从公开版 v1.0.0 更新 Codex、DSH 启动文件，以及从 v1.3.0 迁移和回滚项目。用例先运行对应旧脚本安装，再用当前版本检查结果。

维护者可以用 Python 在带 Git 历史的 Windows 克隆里生成候选包。脚本默认使用当前提交，也可用 `--revision` 选择指定提交。ZIP 内容和回归使用的升级基线都取自所选提交。它会重复归档校验 ZIP 字节，从 ZIP 解压运行双 PowerShell 回归和跨版本升级，再写入 ZIP、SHA-256 和验收记录。已有内容不同的 ZIP 或校验值会在回归前报错，便于保留旧产物并另选输出目录。

```powershell
python tools/package_candidate.py --output 'C:\path\to\candidate'
```

发布时可加 `--verify-codex` 并传入本机 `codex.exe` 的完整路径。构建会从同一份解压后的 ZIP 验证两种 PowerShell 下各五个客户端协议用例，通过后再写入候选包和含 ZIP 哈希的 `native-codex-verification.json`。用 `--revision` 选择旧版时，构建按所选版本随包的用例执行，最低支持 v1.22.1。这些用例使用本机测试服务，无需云端模型或账号。

## 许可

MIT。
