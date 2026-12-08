# 项目原生发现与项目维护

本文件是 [README](../README.md) 的附录：把技能联接到 Codex / DSH NEXT 项目、检查启动入口、换目录升级，以及可选的只读 MCP。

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

`-Fix` 可刷新有效启动文件中的 Skill Hub 标记块，保留团队文本、换行、UTF-8 BOM 和此前版本的备份。路由无效、技能校验失败或标记已经损坏时，保留该启动文件，并在报告里给出原因。检查范围是所指定的项目目录、技能联接和当前 Skill Hub 配置。子目录覆盖、客户端配置和模型有没有实际调用工具，按[真实新会话验收](live-acceptance.md)单独验收。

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
