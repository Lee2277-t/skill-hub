# skill-hub

**中文** · [English](README.en.md)

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE) [![Latest release](https://img.shields.io/github/v/release/Lee2277-t/skill-hub?display_name=tag)](https://github.com/Lee2277-t/skill-hub/releases)

[![Windows checks](https://github.com/Lee2277-t/skill-hub/actions/workflows/windows.yml/badge.svg)](https://github.com/Lee2277-t/skill-hub/actions/workflows/windows.yml)

Windows 上的本地技能库维护工具。它为 **Codex 和 DSH NEXT** 生成启动规则，让 Agent 收到任务后按需检索技能。`doctor` 检查索引、技能入口和引用，也能预览、修复和撤销常见故障。

合并技能规则前，可以离线比较新旧规则。[`route-review`](docs/routing.md#规则变更审查) 从规则生成复现短语，找出手写用例遗漏的技能冲突和排除词失效。

**环境**　Windows、Windows PowerShell 5.1 或 PowerShell 7。核心 CLI 和示例可离线运行。

**English:** [quick start](docs/getting-started.md#english-quick-start)

## 这是什么

- 扫描技能库生成 `index.json`，按关键词或完整任务检索技能。
- 为 Codex、DSH NEXT 写入带标记的启动规则，也可把技能联接到项目。
- 体检索引、死链、同名来源与技能入口；`-Fix` 修复，`rollback` 撤销。
- 离线回归路由规则：`route-check`、`route-coverage`、`route-review`。

## 适合谁

- 用 Codex 或 DSH NEXT、技能放在本地目录并需要统一索引与启动规则的个人或团队。
- 需要在多个项目间共享同一份技能库，并要求安装可预演、可回滚的人。
- 维护技能库，并想为项目路由规则做离线回归的维护者。

## 30 秒上手

从解压后的目录执行。命令会在临时目录建一个独立试用项目，运行启动检查和 10 个任务用例，并在 JSON 里给出项目路径和示例命中的技能 ID。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\examples\setup-demo.ps1
```

手动配置示例（把索引和两个测试用规则文件写进 `.demo`）：

```powershell
Copy-Item .\examples\skill-hub.demo.json .\skill-hub.config.json
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill-hub.ps1 index
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill-hub.ps1 find '会议纪要'
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill-hub.ps1 install -DryRun
```

`find` 应返回 `meeting-actions`。接入真实客户端、项目原生发现与升级流程见[快速上手](docs/getting-started.md)和[项目原生发现](docs/project-discovery.md)。

## 常用命令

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

## 文档索引

| 文档 | 内容 |
|---|---|
| [快速上手](docs/getting-started.md) | 五分钟试用、手动配置示例、接入真实客户端；[English quick start](docs/getting-started.md#english-quick-start) |
| [项目原生发现](docs/project-discovery.md) | `install -Project`、项目联接维护、启动入口检查、换目录升级、Codex 只读 MCP |
| [技能库体检](docs/doctor.md) | `doctor` 的检查项、`-Fix` / `-Optimize` 与 `rollback` |
| [配置与目录结构](docs/configuration.md) | 配置文件、默认路径、技能库目录结构 |
| [任务路由与规则审查](docs/routing.md) | `route`、规则文件、`route-check`、`route-review`、覆盖率 |
| [技能随附资源校验](docs/skill-locks.md) | `skill-lock` / `skill-check` 与清单配置 |
| [真实新会话验收](docs/live-acceptance.md) | Codex 真实会话验收、MCP 调用证据 |
| [验证与发布](docs/testing.md) | 自测、发布回归、候选包构建 |
| [已知限制](docs/limitations.md) | 检索、同步与格式支持的边界 |
| [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) | 第三方组件声明 |

## 验证

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/selftest.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/release.ps1
```

GitHub Actions 用 Windows PowerShell 和 PowerShell 7 跑这两个测试脚本。测试覆盖、跨版本升级与候选包发布见[验证与发布](docs/testing.md)。

## 许可

MIT。


## 相关项目

- [dsh-skill-index](https://github.com/Lee2277-t/dsh-skill-index)：同一套思路的 DSH 插件版，在 Harness 会话里直接检索技能库；本仓库是零依赖的 PowerShell 索引器。
