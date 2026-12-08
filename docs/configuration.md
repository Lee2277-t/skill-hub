# 配置与目录结构

本文件是 [README](../README.md) 的附录：配置文件、默认路径，以及技能库目录结构。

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
