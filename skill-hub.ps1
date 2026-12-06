<#
.SYNOPSIS
    技能中心 —— 把散落在各处的技能与知识库收拢成一份可检索的索引。

.DESCRIPTION
    问题不是"技能不够"，是"agent 不知道有什么"。

    这个工具做三件事：
      index   扫描技能目录，解析 SKILL.md 的 frontmatter，生成 index.json
      find    按关键词检索索引（给 agent 用，比自己翻目录快）
      sync    把中心库同步进各客户端的 skills 目录，让它们看到同一份
      doctor  核对技能索引、客户端副本及本地文件引用

.EXAMPLE
    .\kb.ps1 index
.EXAMPLE
    .\kb.ps1 find "PPT 排版"
.EXAMPLE
    .\kb.ps1 sync -DryRun
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Command = 'help',
    [Parameter(Position = 1, ValueFromRemainingArguments = $true)][string[]]$Query,
    [string]$Root = '',
    [string]$Hub = '',
    [string[]]$Clients = @('codex', 'qoder', 'workbuddy', 'claude'),
    [int]$Top = 10,
    [switch]$Json,
    [switch]$DryRun,
    [switch]$Fix,
    [switch]$Optimize,
    [switch]$Check,
    [string]$Journal = '',
    [string]$Project = '',
    [string]$FromIndex = '',
    [switch]$Launch,
    [switch]$ShareReport,
    [ValidateRange(0, 2147483647)][int]$InstructionBudgetBytes = 32768,
    [string]$Routes = '',
    [switch]$ReadMatch,
    [string]$ProposedRoutes = '',
    [string]$Cases = '',
    [string]$SkillLock = '',
    [string]$ExpectedSha256 = '',
    [string]$Evidence = '',
    [switch]$Prune,
    [switch]$All,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
# Windows PowerShell can omit Get-FileHash during module auto-loading in redirected hosts.
if ($PSVersionTable.PSVersion.Major -lt 6) { Import-Module Microsoft.PowerShell.Utility }
$script:DoctorClientsSpecified = $PSBoundParameters.ContainsKey('Clients')
$explicitRoot = $PSBoundParameters.ContainsKey('Root')
$explicitHub = $PSBoundParameters.ContainsKey('Hub')
$script:RepairJournal = $null
if (-not $Hub) { $Hub = Join-Path $env:USERPROFILE '.skill-hub' }
if (-not $Root) { $Root = Join-Path $env:USERPROFILE '.skills' }
$script:Hub = $Hub
$script:IndexPath = Join-Path $Hub 'index.json'
$script:Version = '1.28.3'

# ---------------------------------------------------------------- 配置
#
# 优先读脚本旁边的 skill-hub.config.json，没有就用下面的默认值。
# 配置文件让你不用改代码就能换技能库位置、加知识库、加客户端。

function Expand-PathTemplate {
    param([string]$Template)
    if (-not $Template) { return '' }
    $p = $Template
    if ($p.StartsWith('~')) { $p = $env:USERPROFILE + $p.Substring(1) }
    # $VAR / ${VAR} 形式（JSON 配置里常用）
    $p = [regex]::Replace($p, '\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?', {
        param($m)
        $v = [Environment]::GetEnvironmentVariable($m.Groups[1].Value)
        if ($v) { $v } else { $m.Value }
    })
    $p = [Environment]::ExpandEnvironmentVariables($p)
    if ($p -match '^(?:\$\{?[A-Za-z_][A-Za-z0-9_]*\}?|%[A-Za-z_][A-Za-z0-9_]*%)(?:[/\\]|$)') { return '' }
    if (-not [IO.Path]::IsPathRooted($p)) { $p = Join-Path $PSScriptRoot $p }
    return [IO.Path]::GetFullPath($p)
}

function Write-ShareReportFailure {
    param([string]$Result)
    ConvertTo-Json -InputObject @{
        schema = 'skill-hub.launch-summary.v1'; version = $script:Version; ready = $false; result = $Result
    }
}

try {
    $script:ConfigPath = Join-Path $PSScriptRoot 'skill-hub.config.json'
    $script:Config = $null
    if (Test-Path -LiteralPath $script:ConfigPath) {
        $script:Config = [IO.File]::ReadAllText($script:ConfigPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    }

    if ($script:Config) {
        if ($script:Config.hubDir -and -not $explicitHub) { $script:Hub = Expand-PathTemplate $script:Config.hubDir }
        if ($script:Config.skillsRoot -and -not $explicitRoot) { $Root = Expand-PathTemplate $script:Config.skillsRoot }
    }
    $script:RoutesPath = if ($Routes) {
        $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Routes)
    } elseif ($script:Config -and $script:Config.routes) {
        Expand-PathTemplate $script:Config.routes
    }
    $script:SkillLockPaths = @{}
    if ($null -ne $script:Config.skillLocks) {
        if ($script:Config.skillLocks -isnot [pscustomobject]) { throw 'skillLocks must map skill IDs to lock file paths.' }
        foreach ($property in $script:Config.skillLocks.PSObject.Properties) {
            $id = $property.Name.Replace('/', '\')
            if (-not $id.Trim() -or $property.Value -isnot [string] -or -not $property.Value.Trim() -or
                $script:SkillLockPaths.ContainsKey($id)) { throw 'Invalid or duplicate skillLocks mapping.' }
            $script:SkillLockPaths[$id] = Expand-PathTemplate $property.Value
        }
    }
    if (-not $Root -or -not $script:Hub) { throw '技能库根目录或索引目录的路径变量没有设置。' }
    $Root = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Root)
    $script:Hub = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($script:Hub)
    $script:IndexPath = Join-Path $script:Hub 'index.json'

    $dshHomePath = if ($env:DSH_HOME) { $env:DSH_HOME } else { Join-Path $env:USERPROFILE '.dsh' }
    $codexHomePath = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }
    # 客户端 skills 目录
    $script:ClientDirs = @{}
    $clientMap = if ($script:Config -and $script:Config.clients) { $script:Config.clients } else {
        [pscustomobject]@{
            codex = Join-Path $codexHomePath 'skills'
            dsh = Join-Path $dshHomePath 'skills'
            qoder = '~/.qoder-cn/skills'
            workbuddy = '~/.workbuddy/skills'; claude = '~/.claude/skills'
            agents = '~/.agents/skills'
        }
    }
    foreach ($prop in $clientMap.PSObject.Properties) {
        $script:ClientDirs[$prop.Name] = Expand-PathTemplate $prop.Value
    }

    # 知识库（不是技能，但 agent 同样找不到）
    $script:KnowledgeRoots = @()
    if ($script:Config -and $script:Config.knowledgeRoots) {
        foreach ($k in $script:Config.knowledgeRoots) {
            $script:KnowledgeRoots += @{ Id = $k.id; Path = (Expand-PathTemplate $k.path); Desc = $k.desc }
        }
    }

    # 要注入说明的文件
    $script:InstructionTargets = @()
    if ($script:Config -and $script:Config.instructionTargets) {
        foreach ($x in $script:Config.instructionTargets) {
            $script:InstructionTargets += @{ Label = $x.label; Path = (Expand-PathTemplate $x.path) }
        }
    } else {
        $script:InstructionTargets = @(
            @{ Label = 'DSH 全局'; Path = (Join-Path $dshHomePath 'AGENTS.md') }
            @{ Label = 'Codex 全局'; Path = (Join-Path $codexHomePath 'AGENTS.md') }
        )
    }
} catch {
    if ($Command -ieq 'doctor' -and $ShareReport) {
        Write-ShareReportFailure 'configuration-error'
        exit 1
    }
    throw
}

function Write-H { param($t) Write-Host "`n=== $t ===" -ForegroundColor Cyan }
function Write-Ok { param($t) Write-Host "  OK   $t" -ForegroundColor Green }
function Write-No { param($t) Write-Host "  注意 $t" -ForegroundColor Yellow }
function Write-Bad { param($t) Write-Host "  错误 $t" -ForegroundColor Red }
function Write-Dim { param($t) Write-Host "        $t" -ForegroundColor DarkGray }

# ---------------------------------------------------------------- frontmatter

function Get-Frontmatter {
    <#
      解析 SKILL.md 的 YAML frontmatter。
      要处理 description: > 和 description: | 这种多行块（本库里 08-办公文档 全是这种写法），
      只抓第一行会得到 ">" 或 "|"。
    #>
    param([string]$Path)

    $lines = @(Get-Content -LiteralPath $Path -Encoding UTF8 -TotalCount 120)
    if (-not $lines.Count -or $lines[0].Trim() -ne '---') { return @{ Name = ''; Description = ''; Raw = $false } }

    $end = -1
    for ($i = 1; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^---[ \t]*$') { $end = $i; break } }
    if ($end -lt 0) { return @{ Name = ''; Description = ''; Raw = $false } }

    $name = ''
    $desc = ''
    $hasDescription = $false
    $i = 1
    while ($i -lt $end) {
        $line = $lines[$i]
        if ($line -match '^name:\s*(.+)$') { $name = $Matches[1].Trim().Trim('"', "'"); $i++; continue }
        if ($line -match '^(description|summary|when_to_use):\s*(.*)$') {
            if ($Matches[1] -eq 'description') { $hasDescription = $true } elseif ($hasDescription) { $i++; continue }
            $first = $Matches[2].Trim()
            if ($first -match '^[>|](?:[1-9][+-]?|[+-][1-9]?)?(?:[ \t]+#.*)?$') {
                # 块标量：收集后面缩进的行
                $buf = @()
                $i++
                while ($i -lt $end -and ($lines[$i] -match '^\s+\S' -or $lines[$i].Trim() -eq '')) {
                    $buf += $lines[$i].Trim()
                    $i++
                }
                $desc = ($buf | Where-Object { $_ }) -join ' '
            } else {
                $desc = $first.Trim('"', "'")
                $i++
                # 引号包裹的多行
                while ($i -lt $end -and $lines[$i] -match '^\s+\S' -and -not ($lines[$i] -match '^\s*[a-z_]+:')) {
                    $desc += ' ' + $lines[$i].Trim()
                    $i++
                }
            }
            continue
        }
        $i++
    }

    return @{ Name = $name; Description = ($desc -replace '\s+', ' ').Trim(); Raw = $true; HasDescription = $hasDescription }
}

# ---------------------------------------------------------------- index

function Get-CenterSkillFiles {
    param([string]$RootPath = $Root)

    $rootItem = Get-Item -LiteralPath $RootPath -ErrorAction Stop
    if (-not $rootItem.PSIsContainer) { throw "技能库根目录不可用：$RootPath" }
    $prefix = $rootItem.FullName.TrimEnd('\') + '\'
    Get-ChildItem -LiteralPath $rootItem.FullName -Recurse -Filter 'SKILL.md' -File -ErrorAction Stop |
        Where-Object {
            $relative = $_.FullName.Substring($prefix.Length)
            ($relative -split '\\', 2)[0] -notlike '_*'
        }
}

function Read-IndexSnapshot {
    param([string]$Path = $script:IndexPath)
    $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
    $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8)
    try { ConvertFrom-Json -InputObject ($reader.ReadToEnd()) }
    finally { $reader.Dispose() }
}

function Write-IndexSnapshot {
    param($Index, [string]$ExpectedHash, [switch]$JournalRepair)

    [IO.Directory]::CreateDirectory($script:Hub) | Out-Null
    $suffix = [guid]::NewGuid().ToString('N')
    $temporary = "$script:IndexPath.$suffix.tmp"
    $backup = $null
    try {
        $json = ConvertTo-Json -InputObject $Index -Depth 6
        [IO.File]::WriteAllText($temporary, $json, (New-Object Text.UTF8Encoding($false)))
        $replace = [IO.File]::Exists($script:IndexPath)
        if ($JournalRepair) {
            $replace = [bool]$ExpectedHash
            if ($replace) {
                if ((Get-FileHash -LiteralPath $script:IndexPath -Algorithm SHA256).Hash -ne $ExpectedHash) {
                    throw '索引在体检时已被其他进程更新，请重新运行 doctor。'
                }
                $backup = "$script:IndexPath.$suffix.bak"
            }
            Add-RepairJournalEntry @{ kind = 'index'; path = $script:IndexPath; backup = $backup; before = $ExpectedHash; after = (Get-FileHash -LiteralPath $temporary).Hash }
        }
        if ($replace) {
            $backupPath = if ($backup) { $backup } else { [System.Management.Automation.Language.NullString]::Value }
            [IO.File]::Replace($temporary, $script:IndexPath, $backupPath)
        } else { [IO.File]::Move($temporary, $script:IndexPath) }
    } finally { [IO.File]::Delete($temporary) }
    return $backup
}

function Invoke-Index {
    param([switch]$DataOnly)

    $skills = @()
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
        throw "技能库根目录不存在：$Root"
    }

    $rootPath = (Get-Item -LiteralPath $Root).FullName.TrimEnd('\')
    $files = @(Get-CenterSkillFiles)
    if (-not ($DataOnly -or $Json)) {
        Write-Host "  扫描 $(Split-Path $Root -Leaf) 下的 $($files.Count) 个 SKILL.md"
    }

    $hashes = @{}
    foreach ($f in $files) {
        $fm = Get-Frontmatter -Path $f.FullName
        $dir = $f.Directory
        $rel = $dir.FullName.Substring($rootPath.Length).TrimStart('\')
        $parts = $rel.Split('\')
        $category = if ($parts.Count -gt 1) { $parts[0] } else { '(未分类)' }
        $hash = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash

        if (-not $hashes.ContainsKey($hash)) { $hashes[$hash] = New-Object System.Collections.Generic.List[string] }
        $hashes[$hash].Add($rel)

        $fileCount = @(Get-ChildItem -LiteralPath $dir.FullName -Recurse -File -ErrorAction SilentlyContinue).Count

        $skills += [pscustomobject]@{
            name        = if ($fm.Name) { $fm.Name } else { $dir.Name }
            folder      = $dir.Name
            category    = $category
            dir         = $rel
            path        = $dir.FullName
            description = $fm.Description
            descLen     = $fm.Description.Length
            hash        = $hash
            files       = $fileCount
            hasRaw      = $fm.Raw
        }
    }

    # 知识库
    $knowledge = @()
    foreach ($k in $script:KnowledgeRoots) {
        if (-not (Test-Path -LiteralPath $k.Path)) { continue }
        $docs = @(Get-ChildItem -LiteralPath $k.Path -Recurse -Include '*.md', '*.txt' -File -ErrorAction SilentlyContinue)
        $topics = @()
        foreach ($d in ($docs | Select-Object -First 60)) {
            $first = Get-Content -LiteralPath $d.FullName -Encoding UTF8 -TotalCount 5 -ErrorAction SilentlyContinue |
                Where-Object { $_ -match '^#\s+' } | Select-Object -First 1
            $title = if ($first) { ($first -replace '^#\s+', '').Trim() } else { $d.BaseName }
            $topics += $title
        }
        $knowledge += [pscustomobject]@{
            id      = $k.Id
            path    = $k.Path
            desc    = $k.Desc
            docs    = $docs.Count
            topics  = $topics
            bytes   = ($docs | Measure-Object Length -Sum).Sum
        }
    }

    $dups = @()
    foreach ($h in $hashes.Keys) {
        if ($hashes[$h].Count -gt 1) { $dups += ($hashes[$h] -join ' == ') }
    }

    $index = [pscustomobject]@{
        version     = $script:Version
        generated   = (Get-Date).ToString('s')
        root        = (Resolve-Path -LiteralPath $Root).Path
        skillCount  = $skills.Count
        skills      = @($skills | Sort-Object category, folder)
        knowledge   = @($knowledge)
        duplicates  = @($dups)
    }

    if ($DataOnly) { return $index }
    if ($Json) { ConvertTo-Json -InputObject $index -Depth 6; return }

    Write-IndexSnapshot -Index $index

    Write-H '索引完成'
    Write-Host "  技能: $($skills.Count) 个"
    Write-Host "  分类: $(($skills | Group-Object category).Count) 个"
    Write-Host "  知识库: $($knowledge.Count) 个（$(($knowledge | ForEach-Object { $_.docs } | Measure-Object -Sum).Sum) 篇文档）"
    if ($dups.Count -gt 0) { Write-No "内容完全重复: $($dups.Count) 组" }
    Write-Dim "索引文件: $script:IndexPath"

    Write-Host ''
    $skills | Group-Object category | Sort-Object Name | ForEach-Object {
        Write-Host ('  {0}{1}' -f (Format-CellLocal $_.Name 24), ("{0,3} 个" -f $_.Count))
    }
}

function Format-CellLocal {
    param([string]$Text, [int]$Width)
    $w = 0
    foreach ($ch in $Text.ToCharArray()) { if ([int]$ch -gt 127) { $w += 2 } else { $w += 1 } }
    if ($w -ge $Width) {
        $out = ''; $acc = 0
        foreach ($ch in $Text.ToCharArray()) {
            $cw = if ([int]$ch -gt 127) { 2 } else { 1 }
            if ($acc + $cw -gt $Width - 1) { break }
            $out += $ch; $acc += $cw
        }
        return $out + '…' + (' ' * [Math]::Max(0, $Width - $acc - 1))
    }
    return $Text + (' ' * ($Width - $w))
}

# ---------------------------------------------------------------- find

function Read-Index {
    if (-not (Test-Path -LiteralPath $script:IndexPath)) {
        Write-Bad "索引不存在，先运行：kb.ps1 index"; return $null
    }
    Read-IndexSnapshot
}

function Invoke-Find {
    param([string[]]$Terms = $Query, [int]$Limit = $Top, $SearchIndex, [switch]$ReturnObject)

    $words = @($Terms | ForEach-Object { $_ -split '\s+' } | Where-Object { $_ } | Select-Object -Unique)
    if ($Json -and -not $ReturnObject) {
        $searchError = $null
        if (-not $words.Count) { $searchError = 'empty-query' }
        elseif (-not (Test-Path -LiteralPath $script:IndexPath -PathType Leaf)) { $searchError = 'index-missing' }
        else {
            try {
                $SearchIndex = Read-IndexSnapshot
                if ($SearchIndex.skills -isnot [array]) { $searchError = 'index-invalid' }
            } catch { $searchError = 'index-invalid' }
        }
        if ($searchError) {
            ConvertTo-Json -InputObject @{ query = ($words -join ' '); skills = @(); knowledge = @(); error = $searchError }
            exit 1
        }
    }
    $idx = if ($SearchIndex) { $SearchIndex } else { Read-Index }
    if (-not $idx) { return }

    if ($words.Count -eq 0) { Write-Bad '用法: kb.ps1 find <关键词...>'; return }

    $form = [Text.NormalizationForm]::FormKC
    $patterns = @{}
    foreach ($word in $words) {
        $key = $word.Normalize($form)
        $patterns[$key] = '*' + [System.Management.Automation.WildcardPattern]::Escape($key) + '*'
    }
    $scored = @(foreach ($s in $idx.skills) {
        $name = ([string]$s.name).Normalize($form)
        $category = ([string]$s.category).Normalize($form)
        $folder = ([string]$s.folder).Normalize($form)
        $description = ([string]$s.description).Normalize($form)
        $directory = ([string]$s.dir).Normalize($form)
        $score = 0
        foreach ($key in $patterns.Keys) {
            $pattern = $patterns[$key]
            if ($name -ieq $key) { $score += 20 }
            if ($name -like $pattern) { $score += 10 }
            if ($category -like $pattern) { $score += 4 }
            if ($folder -like $pattern) { $score += 6 }
            if ($description -like $pattern) { $score += 3 }
            if ($directory -like $pattern) { $score += 1 }
        }
        if ($score -gt 0) { [pscustomobject]@{ Score = $score; Skill = $s } }
    })

    # 知识库也算
    $kbHits = @(foreach ($k in $idx.knowledge) {
        $id = ([string]$k.id).Normalize($form)
        $description = ([string]$k.desc).Normalize($form)
        $topics = @($k.topics | ForEach-Object { ([string]$_).Normalize($form) })
        $score = 0
        foreach ($pattern in $patterns.Values) {
            if ($id -like $pattern) { $score += 10 }
            if ($description -like $pattern) { $score += 3 }
            foreach ($topic in $topics) { if ($topic -like $pattern) { $score += 2 } }
        }
        if ($score -gt 0) { [pscustomobject]@{ Score = $score; KB = $k } }
    })

    $scored = @($scored | Sort-Object @{Expression = 'Score'; Descending = $true}, @{Expression = { $_.Skill.name }}, @{Expression = { $_.Skill.path }} | Select-Object -First $Limit)
    $kbHits = @($kbHits | Sort-Object @{Expression = 'Score'; Descending = $true}, @{Expression = { $_.KB.id }}, @{Expression = { $_.KB.path }})

    if ($Json -or $ReturnObject) {
        $result = [pscustomobject]@{
            query = ($words -join ' ')
            skills = @($scored | ForEach-Object { $_.Skill })
            knowledge = @($kbHits | ForEach-Object { $_.KB })
        }
        if ($ReturnObject) { return $result }
        ConvertTo-Json -InputObject $result -Depth 5
        return
    }

    Write-H "检索「$($words -join ' ')」"
    if ($kbHits.Count -gt 0) {
        Write-Host '  知识库:' -ForegroundColor Magenta
        foreach ($h in $kbHits) {
            Write-Host ("    {0}  {1}" -f (Format-CellLocal $h.KB.id 16), $h.KB.desc) -ForegroundColor Magenta
            Write-Dim ("路径: " + $h.KB.path + " · " + $h.KB.docs + " 篇")
        }
    }
    if ($scored.Count -eq 0 -and $kbHits.Count -eq 0) {
        Write-No '没有命中。换个说法，或用 kb.ps1 list 看全部'
        return
    }
    if ($scored.Count -gt 0) {
        Write-Host '  技能:' -ForegroundColor Green
        foreach ($r in $scored) {
            $s = $r.Skill
            Write-Host ("    {0}{1}" -f (Format-CellLocal $s.name 28), $s.category) -ForegroundColor Green
            if ($s.description) { Write-Dim $s.description.Substring(0, [Math]::Min(110, $s.description.Length)) }
            Write-Dim ("SKILL.md: " + (Join-Path $s.path 'SKILL.md'))
        }
    }
}

function Get-NormalizedRouteText {
    param([string]$Text)
    return $Text.Normalize([Text.NormalizationForm]::FormKC).Trim() -replace '\s+', ' '
}

function ConvertTo-RoutePhrases {
    param([string[]]$Phrases)
    foreach ($phrase in $Phrases) {
        [pscustomobject]@{ text = $phrase; normalized = (Get-NormalizedRouteText $phrase) }
    }
}

function Read-RouteRules {
    param($Index, [string]$Path = $script:RoutesPath)
    if (-not $Path) { throw 'Configure routes or provide -Routes.' }
    $file = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $policy = [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8) | ConvertFrom-Json
    if ($policy.schema -cne 'skill-hub.routes.v1' -or $policy.rules -isnot [array] -or -not $policy.rules.Count) {
        throw 'Expected a skill-hub.routes.v1 document with a nonempty rules array.'
    }
    $skillsById = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::InvariantCulture)
    foreach ($entry in $Index.skills) {
        if ($entry.dir -isnot [string]) { continue }
        if ($skillsById.ContainsKey($entry.dir)) { $skillsById[$entry.dir] = $null }
        else { $skillsById.Add($entry.dir, $entry) }
    }
    $seen = @{}
    foreach ($rule in $policy.rules) {
        $unknown = @($rule.PSObject.Properties.Name | Where-Object { $_ -notin @('id', 'any', 'exclude') })
        if ($unknown.Count -or $rule.id -isnot [string] -or -not $rule.id.Trim() -or $rule.any -isnot [array] -or
            -not $rule.any.Count -or ($null -ne $rule.exclude -and $rule.exclude -isnot [array])) {
            throw 'Invalid route rule. Use id, any, and optional exclude.'
        }
        $id = $rule.id.Replace('/', '\')
        if ($seen.ContainsKey($id)) { throw "Duplicate route rule: $id" }
        $seen[$id] = $true
        $directory = if ($id -ceq '.') { '' } else { $id }
        $skill = $null
        if (-not $skillsById.TryGetValue($directory, [ref]$skill) -or $null -eq $skill) {
            throw "Route id does not identify one indexed skill: $id"
        }
        if ($skill.hash -isnot [string] -or $skill.hash -notmatch '\A[a-f0-9]{64}\z') {
            throw "Indexed skill is missing a valid SHA-256 digest: $id"
        }
        $vetoes = if ($null -eq $rule.exclude) { @() } else { $rule.exclude }
        foreach ($phrase in (@($rule.any) + @($vetoes))) {
            if ($phrase -isnot [string] -or $phrase.Trim().Length -lt 2) { throw "Route phrases must have at least two characters: $id" }
        }
        [pscustomobject]@{
            id = $id; skill = $skill; any = $rule.any; exclude = $vetoes
            matchAny = @(ConvertTo-RoutePhrases $rule.any); matchExclude = @(ConvertTo-RoutePhrases $vetoes)
        }
    }
}

function Find-RoutePhrases {
    param([string]$Text, [object[]]$Phrases)
    foreach ($phrase in $Phrases) {
        if ($Text.IndexOf($phrase.normalized, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $phrase.text }
    }
}

function Get-RouteDecision {
    param([string]$Task, [object[]]$Rules)
    if (-not $Task.Trim() -or $Task.Length -gt 4096) { throw 'Task must be 1 to 4096 characters.' }
    $text = Get-NormalizedRouteText $Task
    $eligible = [Collections.Generic.List[object]]::new()
    $excluded = [Collections.Generic.List[object]]::new()
    foreach ($rule in $Rules) {
        $terms = @(Find-RoutePhrases $text $rule.matchAny)
        if (-not $terms.Count) { continue }
        $vetoes = @(Find-RoutePhrases $text $rule.matchExclude)
        if ($vetoes.Count) {
            $excluded.Add(@{ id = $rule.id; matched = $terms; excludedBy = $vetoes })
        } else {
            $eligible.Add(@{ id = $rule.id; name = $rule.skill.name; sha256 = $rule.skill.hash; matched = $terms })
        }
    }
    $status = switch ($eligible.Count) { 0 { 'no-match' }; 1 { 'matched' }; default { 'ambiguous' } }
    $selected = if ($status -eq 'matched') { $eligible[0] } else { $null }
    return [pscustomobject]@{
        status = $status
        selected = $selected
        candidates = $eligible.ToArray()
        excluded = $excluded.ToArray()
    }
}

function Get-ConfiguredIndex {
    $check = [pscustomobject]@{ status = 'missing'; path = $script:IndexPath; expectedRoot = $Root; indexedRoot = $null; error = $null }
    $snapshot = [pscustomobject]@{ check = $check; data = $null }
    if (-not (Test-Path -LiteralPath $script:IndexPath -PathType Leaf)) {
        $check.error = 'Run index to create the configured index.'
        return $snapshot
    }
    try {
        $idx = Read-IndexSnapshot
        if ($idx.root -isnot [string] -or -not [IO.Path]::IsPathRooted($idx.root) -or $idx.skills -isnot [array]) {
            throw 'The index must contain an absolute root and a skills array.'
        }
        $check.indexedRoot = [IO.Path]::GetFullPath($idx.root).TrimEnd('\')
        if ($check.indexedRoot -ine $Root.TrimEnd('\')) {
            $check.status = 'root-mismatch'
            $check.error = 'The index belongs to a different skill root. Select the correct -Root or rebuild the index.'
        } else {
            $check.status = 'ready'
            $snapshot.data = $idx
        }
    } catch {
        $check.status = 'invalid'
        $check.error = $_.Exception.Message
    }
    return $snapshot
}

function Get-RouteIndex {
    $snapshot = Get-ConfiguredIndex
    if ($snapshot.check.status -cne 'ready') { throw $snapshot.check.error }
    return $snapshot.data
}

function Read-RouteCases {
    param([string]$File)
    if (-not $File) { throw 'Provide a routing cases file.' }
    $set = [IO.File]::ReadAllText($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($File), [Text.Encoding]::UTF8) | ConvertFrom-Json
    if ($set.schema -cne 'skill-hub.routing-cases.v1' -or $set.cases -isnot [array] -or -not $set.cases.Count) {
        throw 'Expected a skill-hub.routing-cases.v1 document with a nonempty cases array.'
    }
    $seen = @{}
    foreach ($case in $set.cases) {
        if ($case.name -isnot [string] -or -not $case.name.Trim() -or $seen.ContainsKey($case.name) -or $case.task -isnot [string] -or
            $case.status -cnotin @('matched', 'ambiguous', 'no-match') -or $case.ids -isnot [array]) { throw 'Invalid or duplicate routing case.' }
        $seen[$case.name] = $true
        $case.ids = @($case.ids | ForEach-Object {
            if ($_ -isnot [string] -or -not $_.Trim()) { throw 'Case ids must be nonempty strings.' }
            $_.Replace('/', '\')
        })
        $case
    }
}

function Invoke-RouteCheck {
    param([object[]]$Cases, [object[]]$Rules)
    $results = @(foreach ($case in $Cases) {
        $result = Get-RouteDecision $case.task $Rules
        $actual = @($result.candidates | ForEach-Object { $_.id })
        $same = @(Compare-Object -CaseSensitive -ReferenceObject $case.ids -DifferenceObject $actual).Count -eq 0
        [pscustomobject]@{ name = $case.name; ok = ($same -and $result.status -ceq $case.status)
            expectedStatus = $case.status; expectedIds = $case.ids; decision = $result }
    })
    $failed = @($results | Where-Object { -not $_.ok }).Count
    return [pscustomobject]@{ ok = $failed -eq 0; passed = $results.Count - $failed; failed = $failed; cases = $results }
}

function Get-RouteCoverage {
    param([object[]]$Rules, $Checked)

    $coverage = @{}
    foreach ($rule in $Rules) {
        $coverage[$rule.id] = @{
            unique = [Collections.Generic.List[string]]::new()
            ambiguous = [Collections.Generic.List[string]]::new()
            vetoed = [Collections.Generic.List[object]]::new()
            matchedTerms = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            vetoTerms = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        }
    }
    foreach ($case in ($Checked.cases | Where-Object ok)) {
        $decision = $case.decision
        if ($decision.status -ceq 'matched') {
            $matched = $coverage[$decision.selected.id]
            $matched.unique.Add($case.name)
            $matched.matchedTerms.UnionWith([string[]]$decision.selected.matched)
        } elseif ($decision.status -ceq 'ambiguous') {
            foreach ($candidate in $decision.candidates) { $coverage[$candidate.id].ambiguous.Add($case.name) }
        }
        foreach ($veto in $decision.excluded) {
            $excluded = $coverage[$veto.id]
            $excluded.vetoed.Add([pscustomobject]@{ name = $case.name; terms = $veto.excludedBy })
            $excluded.vetoTerms.UnionWith([string[]]$veto.excludedBy)
        }
    }
    $entries = @(foreach ($rule in $Rules) {
        $result = $coverage[$rule.id]
        [pscustomobject]@{
            id = $rule.id
            uniqueCases = $result.unique.ToArray()
            ambiguousCases = $result.ambiguous.ToArray()
            vetoCases = $result.vetoed.ToArray()
            unverifiedTriggers = @($rule.any | Where-Object { -not $result.matchedTerms.Contains($_) })
            unverifiedExclusions = @($rule.exclude | Where-Object { $_ -and -not $result.vetoTerms.Contains($_) })
        }
    })
    $gaps = @($entries | Where-Object { -not $_.uniqueCases.Count -or $_.unverifiedTriggers.Count -or $_.unverifiedExclusions.Count })
    return [pscustomobject]@{
        schema = 'skill-hub.route-coverage.v1'
        ok = ($Checked.ok -and (-not $Check -or -not $gaps.Count))
        casePassed = $Checked.passed
        caseFailed = $Checked.failed
        failedCases = @($Checked.cases | Where-Object { -not $_.ok })
        skillsWithGaps = $gaps.Count
        skills = $entries
    }
}

function Invoke-RouteReview {
    param([object[]]$Cases, [object[]]$Current, [object[]]$Proposed)

    $checked = Invoke-RouteCheck $Cases $Proposed
    $reviewed = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    for ($i = 0; $i -lt $Cases.Count; $i++) {
        if ($checked.cases[$i].ok) {
            $key = Get-NormalizedRouteText $Cases[$i].task
            $reviewed[$key] = $Cases[$i].name
        }
    }

    $probes = [Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($rule in ($Current + $Proposed)) {
        foreach ($phrase in $rule.matchAny) {
            $trigger = $phrase.normalized
            if ($trigger.Length -le 4096) { [void]$probes.Add($trigger) }
            foreach ($veto in $rule.matchExclude) {
                $probe = "$trigger $($veto.normalized)"
                if ($probe.Length -le 4096) { [void]$probes.Add($probe) }
                if ($trigger -match '[\u3400-\u4dbf\u4e00-\u9fff]\z' -and $veto.normalized -match '\A[\u3400-\u4dbf\u4e00-\u9fff]') {
                    $joinedProbe = $trigger + $veto.normalized
                    if ($joinedProbe.Length -le 4096) { [void]$probes.Add($joinedProbe) }
                }
            }
        }
    }

    $currentById = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    foreach ($rule in $Current) { $currentById.Add($rule.id, $rule) }
    $changedTriggers = @(foreach ($rule in $Proposed) {
        $previous = $null
        if (-not $currentById.TryGetValue($rule.id, [ref]$previous)) {
            $rule.any
            continue
        }
        [void]$currentById.Remove($rule.id)
        $oldTerms = ConvertTo-Json -InputObject @($previous.any, $previous.exclude) -Compress
        $newTerms = ConvertTo-Json -InputObject @($rule.any, $rule.exclude) -Compress
        if (-not [string]::Equals($oldTerms, $newTerms, [StringComparison]::Ordinal)) {
            $previous.any
            $rule.any
        }
    }
    foreach ($rule in $currentById.Values) { $rule.any })

    $changedPhrases = @(ConvertTo-RoutePhrases $changedTriggers)
    $changes = @(foreach ($probe in $probes) {
        # An unchanged rule or an unmatched trigger cannot change the candidate set.
        if (-not (Find-RoutePhrases $probe $changedPhrases)) { continue }
        $before = Get-RouteDecision $probe $Current
        $after = Get-RouteDecision $probe $Proposed
        $beforeIds = @($before.candidates | ForEach-Object { $_.id })
        $afterIds = @($after.candidates | ForEach-Object { $_.id })
        $added = @($afterIds | Where-Object { $_ -cnotin $beforeIds })
        $removed = @($beforeIds | Where-Object { $_ -cnotin $afterIds })
        if (-not ($added.Count -or $removed.Count)) { continue }
        $reasons = @(
            if ($before.status -eq 'matched') { 'previous-match-changed' }
            if ($after.status -eq 'ambiguous' -and $added.Count) { 'new-ambiguity' }
            if ($before.excluded | Where-Object { $_.id -cin $added }) { 'exclusion-lost' }
            if ($before.status -eq 'no-match' -and $before.excluded.Count -and $added.Count) { 'previous-abstention-changed' }
        )
        $approval = if ($reviewed.ContainsKey($probe)) { $reviewed[$probe] } else { $null }
        [pscustomobject]@{
            probe = $probe; before = $before; after = $after; added = $added; removed = $removed
            reasons = $reasons; reviewedBy = $approval; blocked = ($reasons.Count -gt 0 -and -not $approval)
        }
    })
    $blocked = @($changes | Where-Object blocked).Count
    return [pscustomobject]@{
        schema = 'skill-hub.route-review.v1'; ok = ($checked.ok -and $blocked -eq 0)
        casesPassed = $checked.passed; casesFailed = $checked.failed
        caseFailures = @($checked.cases | Where-Object { -not $_.ok })
        probesChecked = $probes.Count; blocked = $blocked; changes = $changes
    }
}

# ---------------------------------------------------------------- list

function Invoke-List {
    $idx = Read-Index
    if (-not $idx) { return }
    $groups = $idx.skills | Group-Object category | Sort-Object Name
    Write-H "技能库：$($idx.skillCount) 个技能 · $(($groups).Count) 个分类 · 索引更新于 $($idx.generated)"
    foreach ($g in $groups) {
        Write-Host "`n  $($g.Name)" -ForegroundColor Cyan
        foreach ($s in ($g.Group | Sort-Object name)) {
            $short = if ($s.description) { $s.description.Substring(0, [Math]::Min(60, $s.description.Length)) } else { '(无描述)' }
            Write-Host ('    {0}{1}' -f (Format-CellLocal $s.name 26), $short)
        }
    }
    if ($idx.knowledge.Count -gt 0) {
        Write-Host "`n  知识库" -ForegroundColor Magenta
        foreach ($k in $idx.knowledge) {
            Write-Host ('    {0}{1} 篇' -f (Format-CellLocal $k.id 16), $k.docs) -ForegroundColor Magenta
        }
    }
}

# ---------------------------------------------------------------- sync

function Invoke-Sync {
    <#
      默认只装一个"路由器技能"（skill-hub），不把 164 个技能全链进去。
      原因：技能列表会进系统提示，164 条描述反而稀释路由精度，
      而且客户端自己的目录里已经有同名技能的英文版，重复链会冲突。

      需要全量镜像时用 -All（会按 frontmatter 的 name 命名，冲突的跳过）。
    #>
    $idx = Get-RouteIndex

    # 先生成路由器技能
    $routerDir = Join-Path $script:Hub 'skill-hub'
    if (-not $DryRun) { Write-Router -Dir $routerDir }

    $wanted = [ordered]@{}
    if ($All) {
        foreach ($s in $idx.skills) {
            if ($s.category -like '_*') { continue }
            $key = if ($s.name) { $s.name } else { $s.folder }
            if ($wanted.Contains($key)) { continue }
            $wanted[$key] = $s.path
        }
    }

    Write-H $(if ($All) { "同步全量（$($wanted.Count) 个技能 + 路由器）" } else { '同步路由器到各客户端' })

    $hasConflicts = $false
    foreach ($c in $Clients) {
        if (-not $script:ClientDirs[$c]) {
            Write-No "未知客户端或路径不可用: $c"
            $hasConflicts = $true
            continue
        }
        $dir = $script:ClientDirs[$c]
        if (-not (Test-Path -LiteralPath $dir)) {
            if ($DryRun) { Write-Dim "[$c] 目录不存在，会创建: $dir" }
            else { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        }

        $created = 0; $skipped = 0; $conflict = 0
        $pairs = [ordered]@{}
        if (-not $DryRun -or $true) { $pairs['skill-hub'] = $routerDir }
        foreach ($k in $wanted.Keys) { $pairs[$k] = $wanted[$k] }

        foreach ($name in $pairs.Keys) {
            $target = Join-Path $dir $name
            if (Get-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue) {
                if (Test-ProjectJunction $target $pairs[$name]) { $skipped++ }
                else { $conflict++ }
                continue
            }
            if ($DryRun) { $created++; continue }
            try {
                New-SkillJunction $target $pairs[$name]
                $created++
            } catch { $conflict++ }
        }

        $label = Format-CellLocal "[$c]" 14
        if ($conflict) { $hasConflicts = $true }
        if ($DryRun) { Write-Host "  $label 会新增 $created · 已存在 $skipped · 冲突 $conflict（DryRun）" }
        else { Write-Host "  $label 新增 $created · 已存在 $skipped · 冲突 $conflict" }
    }

    Write-Host ''
    if ($DryRun) { Write-No 'DryRun：没有做任何改动' }
    elseif ($hasConflicts) { Write-No '同步完成，列表中的冲突和未配置客户端需要核对。' }
    else {
        Write-Ok '完成'
        Write-Dim 'skill-hub 现在出现在各客户端的技能列表里；它会让 agent 先检索再动手。'
        if (-not $All) { Write-Dim '想让客户端直接看到全部技能，用：kb.ps1 sync -All' }
    }
    if ($Check -and $hasConflicts) { exit 1 }
}
function Get-RouterInstructions {
    param([switch]$NativeProject)

    $scriptArgument = "'" + $PSCommandPath.Replace("'", "''") + "'"
    $hubArgument = "'" + $script:Hub.Replace("'", "''") + "'"
    $rootArgument = "'" + $Root.Replace("'", "''") + "'"
    if ($script:RoutesPath) {
        $routesArgument = "'" + $script:RoutesPath.Replace("'", "''") + "'"
        $nativeFallback = if ($NativeProject) { '只能使用原生技能工具时，从项目的 .agents/skills 发现匹配技能。多个技能都可能适用且用户还未明确范围时，先询问再应用。' }
        return @"
## 本机技能库：先按任务路由

在会议、文档、发布、排错、设计等可复用任务中，**把完整用户任务送进路由，然后再读取技能**。这个步骤先于关键词搜索和客户端原生技能发现。

- 有 MCP 时先调用 route_task，并设置 readMatched 为 true。唯一命中时直接使用已校验的 content。工具不支持该参数时，把 selected.id 和 selected.sha256 传给 read_skill。
- 有终端时先执行路由命令。唯一命中时直接使用已校验的 content；需要消歧时，才用下面的读取命令。用单引号包住字面值，值中的单引号要加倍。

``````powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scriptArgument route '完整任务' -Root $rootArgument -Hub $hubArgument -Routes $routesArgument -ReadMatch -Json
powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scriptArgument read '技能 ID' -ExpectedSha256 'SHA-256' -Root $rootArgument -Hub $hubArgument
``````

- ambiguous 只在 candidates 中按用户任务消歧，并使用选中候选的 id 和 sha256。仍无法判断时询问。
- no-match 时，如果任务适合复用技能，用两三个关键词继续检索。MCP 用 search_skills，将候选 id 和可用的 sha256 传给 read_skill。终端用同一脚本的 find 命令，保留 -Hub 并加 -Json；用候选 dir 和 hash 运行上面的读取命令，空 dir 写成 '.'。后续检索跳过 excluded 中的技能。没有合适候选就继续完成任务。
- $nativeFallback 读完技能正文后应用相关步骤。用户点名时可读取指定技能。问候、计算和闲聊可直接回答。
"@
    }
    $projectLine = if ($NativeProject) { '项目技能从 `.agents/skills` 发现。优先选择这里的匹配技能，读完正文后再应用。同名或多个候选时，根据完整路径和任务范围选择。原生搜索可用时先查；若结果未包含项目的相关技能，再查下方索引。' + "`n`n" }
    $routing = '收到适合复用技能的任务时，若已连接 skill_hub MCP，先调用 search_skills 查询配置的技能库，再用 read_skill 打开最合适的结果。'
    @"
## 本机技能库：先检索，再用

$routing

${projectLine}收到新对话的第一个实际任务时，按任务决定要不要查技能。会议纪要、行动项、文档加工、代码审查、发布检查、排错和设计都先查。用户点名技能时优先读取该技能；其他适用任务先提取两三个具体关键词，把检索作为第一步：

``````powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scriptArgument find '具体关键词' -Hub $hubArgument -Top 5
``````

把“具体关键词”换成任务术语。核对命中的候选属于这个项目的技能目录或上方配置的索引。根据候选简介读取最相关的 SKILL.md，并在当前回复或交付物中使用适用步骤。候选接近时，增加能区分它们的任务关键词。无匹配就继续完成任务。问候、简单计算和闲聊可直接回答。终端不可用时，可用普通文件工具读取 ``$script:IndexPath`` 并按关键词查找，再读取匹配的 SKILL.md。
"@
}

function Write-Router {
    param([string]$Dir)

    if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Path $Dir -Force | Out-Null }
    $header = @'
---
name: skill-hub
description: Search the configured local skill library before reusable workflows, such as document work, code review, troubleshooting, or design. 本机技能检索与工作流导航。
---

'@
    [IO.File]::WriteAllText((Join-Path $Dir 'SKILL.md'), $header + "`n" + (Get-RouterInstructions) + "`n", (New-Object System.Text.UTF8Encoding($false)))
}

# ---------------------------------------------------------------- install

function Get-InstructionBlock {
    param([string]$FilePath, [string]$Block, [string]$Label)

    $begin = '<!-- SKILL-HUB:BEGIN'
    $end = '<!-- SKILL-HUB:END -->'
    $item = Get-Item -LiteralPath $FilePath -Force -ErrorAction SilentlyContinue
    if ($item -and ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
        throw "[$Label] 规则文件必须是普通文件：$FilePath"
    }
    $encoding = New-Object System.Text.UTF8Encoding($false, $true)
    $existing = ''
    $bytes = $null
    if ($item) {
        $bytes = [IO.File]::ReadAllBytes($FilePath)
        $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191
        $encoding = New-Object System.Text.UTF8Encoding($bom, $true)
        $offset = if ($bom) { 3 } else { 0 }
        try { $existing = $encoding.GetString($bytes, $offset, $bytes.Length - $offset) }
        catch { throw "[$Label] 规则文件需要使用 UTF-8：$FilePath" }
    }
    $newline = if ($existing.Contains("`r`n")) { "`r`n" } else { "`n" }
    $blockForFile = $Block.Replace("`r`n", "`n").Replace("`n", $newline)
    $matchesFound = [regex]::Matches($existing, '(?ms)^' + [regex]::Escape($begin) + '[^\r\n]*\r?\n.*?^' + [regex]::Escape($end) + '(?=\r?$)')
    $beginCount = [regex]::Matches($existing, [regex]::Escape($begin)).Count
    $endCount = [regex]::Matches($existing, [regex]::Escape($end)).Count
    if ($beginCount -ne $endCount -or $beginCount -gt 1 -or $beginCount -ne $matchesFound.Count) {
        throw "[$Label] 已有不完整或重复的 skill-hub 标记：$FilePath"
    }
    $blockStart = 0
    $updated = if ($matchesFound.Count) {
        $m = $matchesFound[0]
        $blockStart = $m.Index
        $existing.Substring(0, $m.Index) + $blockForFile + $existing.Substring($m.Index + $m.Length)
    } elseif ($existing.Length) {
        $prefix = $existing + $newline + $newline
        $blockStart = $prefix.Length
        $prefix + $blockForFile + $newline
    } else {
        $blockForFile + $newline
    }
    $status = if ($updated -ceq $existing) { 'current' } elseif ($matchesFound.Count) { 'stale-block' } else { 'missing-block' }
    $blockEndBytes = $encoding.GetPreamble().Length + $encoding.GetByteCount($updated.Substring(0, $blockStart + $blockForFile.Length))
    [pscustomobject]@{ status = $status; bytes = $bytes; updated = $updated; encoding = $encoding; blockEndBytes = $blockEndBytes }
}

function Write-InstructionBlock {
    param([string]$FilePath, [string]$Label, $Plan, [switch]$Quiet, [string]$UpgradeProject)

    if ($Plan.status -ceq 'current') { if (-not $Quiet) { Write-Ok "[$Label] 已是最新：$FilePath" }; return }
    if ($DryRun) { Write-Dim "[$Label] 计划写入：$FilePath"; return }

    $dir = Split-Path -Parent $FilePath
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $temporary = "$FilePath.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temporary, $Plan.updated, $Plan.encoding)
        $backup = $null
        if ($null -ne $Plan.bytes) {
            $current = Get-Item -LiteralPath $FilePath -Force
            if ($current.PSIsContainer -or ($current.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                [Convert]::ToBase64String([IO.File]::ReadAllBytes($FilePath)) -cne [Convert]::ToBase64String($Plan.bytes)) {
                throw "[$Label] 规则文件刚被其他进程修改：$FilePath"
            }
            $backup = "$FilePath.skill-hub-$([guid]::NewGuid().ToString('N')).bak"
        }
        if ($UpgradeProject) {
            $before = $null
            if ($backup) {
                $original = [IO.MemoryStream]::new([byte[]]$Plan.bytes)
                try { $before = (Get-FileHash -InputStream $original -Algorithm SHA256).Hash }
                finally { $original.Dispose() }
            }
            Add-RepairJournalEntry @{
                kind = 'project-guide'; project = $UpgradeProject; path = $FilePath; backup = $backup
                before = $before; after = (Get-FileHash -LiteralPath $temporary -Algorithm SHA256).Hash
            }
        }
        if ($backup) { [IO.File]::Replace($temporary, $FilePath, $backup) }
        else { [IO.File]::Move($temporary, $FilePath) }
    } finally {
        [IO.File]::Delete($temporary)
    }
    if (-not $Quiet) { Write-Ok "[$Label] 已写入：$FilePath" }
}

function Get-EffectiveInstructionPath {
    param([string]$Path, [switch]$ProjectScope)

    if ((Split-Path -Leaf $Path) -ieq 'AGENTS.md') {
        $override = Join-Path (Split-Path -Parent $Path) 'AGENTS.override.md'
        $item = Get-Item -LiteralPath $override -Force -ErrorAction SilentlyContinue
        if ($item -and -not $item.PSIsContainer -and
            ($ProjectScope -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            ($item.Length -gt 0 -and -not [string]::IsNullOrWhiteSpace([IO.File]::ReadAllText($override))))) {
            return $override
        }
    }
    return $Path
}

function Get-ProjectGitRoot {
    param([string]$ProjectPath)

    $directory = Get-Item -LiteralPath $ProjectPath
    while ($directory) {
        if (Test-Path -LiteralPath (Join-Path $directory.FullName '.git')) { return $directory.FullName }
        $directory = $directory.Parent
    }
    return $ProjectPath
}

function Get-AncestorInstructionBytes {
    param([string]$ProjectPath, [string]$GitRoot)

    $bytes = 0L
    $directory = Get-Item -LiteralPath $ProjectPath
    while ($directory.FullName -ine $GitRoot) {
        $directory = $directory.Parent
        $path = Get-EffectiveInstructionPath (Join-Path $directory.FullName 'AGENTS.md') -ProjectScope
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $stream = [IO.File]::OpenRead($path)
            try { $bytes += $stream.Length } finally { $stream.Dispose() }
        }
    }
    return $bytes
}

function Get-ProjectSkillDirectory {
    param([string]$ProjectPath)

    $root = Get-Item -LiteralPath $ProjectPath -ErrorAction Stop
    if (-not $root.PSIsContainer -or ($root.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "项目路径必须是普通目录：$ProjectPath"
    }
    $agents = Join-Path $root.FullName '.agents'
    $skills = Join-Path $agents 'skills'
    foreach ($dir in @($agents, $skills)) {
        $item = Get-Item -LiteralPath $dir -Force -ErrorAction SilentlyContinue
        if ($item -and (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
            throw "项目技能目录必须是普通目录：$dir"
        }
    }
    return $skills
}

function Get-ProjectSkillLinks {
    param($Index, [string]$Destination)

    $existingLinks = @{}
    if (Test-Path -LiteralPath $Destination -PathType Container) {
        foreach ($item in (Get-ChildItem -LiteralPath $Destination -Force)) { $existingLinks[$item.Name] = $item }
    }

    $sourcePrefix = [IO.Path]::GetFullPath($Index.root).TrimEnd('\') + '\'
    foreach ($group in ($Index.skills | Group-Object name | Sort-Object Name)) {
        $name = $group.Name
        $entry = [ordered]@{ name = $name; path = $null; source = $null; actualSource = $null; status = $null; action = $null; error = $null }
        if ($name.Length -gt 64 -or $name -cnotmatch '^[a-z0-9]+(?:-[a-z0-9]+)*$') {
            $entry.status = 'invalid-name'
        } else {
            $entry.path = Join-Path $Destination $name
            $existing = $existingLinks[$name]
            if ($existing) { $entry.actualSource = @($existing.Target)[0] }
            $existingLinks.Remove($name)
            if ($group.Count -ne 1) {
                $entry.status = 'duplicate-source'
            } else {
                $source = [IO.Path]::GetFullPath($group.Group[0].path)
                $entry.source = $source
                if (-not ($source.TrimEnd('\') + '\').StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase) -or
                    ($Destination + '\').StartsWith($source.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) -or
                    -not (Test-Path -LiteralPath (Join-Path $source 'SKILL.md') -PathType Leaf)) {
                    $entry.status = 'source-missing'
                } elseif (-not $existing) {
                    $entry.status = 'missing'
                } elseif ($existing.LinkType -eq 'Junction' -and @($existing.Target) -contains $source) {
                    $entry.status = 'linked'
                } elseif ($existing.LinkType -eq 'Junction' -and -not (Test-Path -LiteralPath (Join-Path $entry.path 'SKILL.md') -PathType Leaf)) {
                    $entry.status = 'broken-link'
                } else { $entry.status = 'conflict' }
            }
        }
        [pscustomobject]$entry
    }
    foreach ($item in ($existingLinks.Values | Sort-Object Name)) {
        [pscustomobject]@{
            name = $item.Name; path = $item.FullName; source = $null; actualSource = @($item.Target)[0]; status = 'project-only'; action = $null; error = $null
        }
    }
}

function Connect-ProjectSkillLinks {
    param([object[]]$Links, [string]$Destination)

    foreach ($link in ($Links | Where-Object status -eq 'missing')) {
        if ($DryRun) { $link.action = 'planned'; continue }
        try {
            [IO.Directory]::CreateDirectory($Destination) | Out-Null
            New-SkillJunction $link.path $link.source
            try {
                Add-RepairJournalEntry @{ kind = 'project-link'; path = $link.path; source = $link.source; directory = $Destination }
            } catch {
                $created = Get-Item -LiteralPath $link.path -Force
                if ($created.LinkType -eq 'Junction' -and @($created.Target) -contains $link.source) {
                    [IO.Directory]::Delete($created.FullName, $false)
                }
                throw
            }
            $link.status = 'linked'
            $link.actualSource = $link.source
            $link.action = 'connected'
        } catch {
            $link.action = 'failed'
            $link.error = $_.Exception.Message
        }
    }
}

function Test-ProjectJunction {
    param([string]$Path, [string]$Target)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    return ($item.LinkType -eq 'Junction' -and @($item.Target) -contains $Target)
}

function New-SkillJunction {
    param([string]$Path, [string]$Target)
    # Windows PowerShell expands wildcards in the junction target; PowerShell 7 uses it literally.
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        $Target = [System.Management.Automation.WildcardPattern]::Escape($Target)
    }
    [void](New-Item -ItemType Junction -Path $Path -Target $Target -ErrorAction Stop)
}

function Set-ProjectRelocationPlan {
    param([object[]]$Links, [string]$PreviousIndexPath)

    $file = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($PreviousIndexPath)
    $previous = Read-IndexSnapshot $file
    if (-not $previous.root -or -not [IO.Path]::IsPathRooted($previous.root) -or $previous.skills -isnot [array]) {
        throw '旧索引需要包含绝对技能库根目录和技能列表。'
    }
    $prefix = [IO.Path]::GetFullPath($previous.root).TrimEnd('\') + '\'
    $oldNames = $previous.skills | Group-Object name -AsHashTable -AsString
    foreach ($link in ($Links | Where-Object status -in @('broken-link', 'conflict'))) {
        if (-not $oldNames) { break }
        $entries = @($oldNames[$link.name])
        if ($entries.Count -ne 1 -or -not [IO.Path]::IsPathRooted([string]$entries[0].path)) { continue }
        $oldSource = [IO.Path]::GetFullPath($entries[0].path)
        if (($oldSource.TrimEnd('\') + '\').StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and
            (Test-ProjectJunction $link.path $oldSource)) {
            $link.status = 'relocatable'
        }
    }
}

function Move-ProjectSkillLinks {
    param([object[]]$Links, [string]$Destination)

    $parent = Split-Path -Parent $Destination
    foreach ($link in ($Links | Where-Object status -eq 'relocatable')) {
        if ($DryRun) { $link.action = 'planned-move'; continue }
        $slot = Join-Path $parent ".skill-hub-$([guid]::NewGuid().ToString('N'))"
        $backup = "$slot.previous"
        $staged = "$slot.next"
        try {
            Add-RepairJournalEntry @{
                kind = 'project-relink'; path = $link.path; directory = $Destination
                source = $link.source; previousSource = $link.actualSource; backup = $backup
            }
            New-SkillJunction $staged $link.source
            if (-not (Test-ProjectJunction $link.path $link.actualSource)) { throw '当前联接已变更，请重新体检。' }
            [IO.Directory]::Move($link.path, $backup)
            try { [IO.Directory]::Move($staged, $link.path) }
            catch {
                if (-not (Get-Item -LiteralPath $link.path -Force -ErrorAction SilentlyContinue)) {
                    [IO.Directory]::Move($backup, $link.path)
                }
                throw
            }
            $link.actualSource = $link.source
            $link.status = 'linked'
            $link.action = 'relocated'
        } catch {
            $link.action = 'failed'
            $link.error = $_.Exception.Message
        } finally {
            if (Test-ProjectJunction $staged $link.source) { [IO.Directory]::Delete($staged, $false) }
        }
    }
}

function Write-ProjectSkillLinks {
    param([object[]]$Links)

    $labels = @{
        linked = '已连接'; missing = '缺少联接'; conflict = '同名位置已有其他文件或目录'; 'project-only' = '仅存在于项目'
        'source-missing' = '来源不可用'; 'duplicate-source' = '索引有多个同名来源'; 'invalid-name' = '名称不兼容'; 'broken-link' = '已有联接失效'
        relocatable = '可迁移'
    }
    foreach ($item in $Links) {
        $label = switch ($item.action) { 'planned' { '计划连接' }; 'planned-move' { '计划迁移' }; 'relocated' { '已迁移' }; 'failed' { '联接操作失败' }; default { $labels[$item.status] } }
        Write-Host "  [$label] $($item.name)"
        if ($item.status -ne 'linked' -and $item.path) { Write-Dim $item.path }
        if ($item.source -and ($item.action -or $item.status -ne 'linked')) { Write-Dim "索引来源：$($item.source)" }
        if ($item.actualSource -and $item.actualSource -ne $item.source) { Write-Dim "当前联接：$($item.actualSource)" }
        if ($item.error) { Write-Bad $item.error }
    }
    if ($script:RepairJournal) { Write-Dim "修复日志：$script:RepairJournal" }
}

function Get-DshProjectDiscovery {
    param([string]$ProjectPath, [string]$GitRoot, [object[]]$Links)

    $shared = @{}
    foreach ($link in $Links) { if ($link.source) { $shared[$link.name] = $link.source } }
    $dshSkills = Join-Path $GitRoot '.dsh/skills'
    $entries = if ($shared.Count) { Get-ChildItem -LiteralPath $dshSkills -Force -ErrorAction SilentlyContinue | Sort-Object Name }
    $overrides = @(foreach ($item in $entries) {
        $entry = if ($item.PSIsContainer) { Join-Path $item.FullName 'SKILL.md' }
        elseif ($item.Extension -ceq '.md') { $item.FullName }
        if (-not $entry -or -not (Test-Path -LiteralPath $entry -PathType Leaf)) { continue }
        try { $metadata = Get-Frontmatter $entry } catch { continue }
        if ($metadata.Name -cnotmatch '^[a-z0-9]+(?:-[a-z0-9]+)*$' -or -not $metadata.HasDescription -or -not $metadata.Description) { continue }
        $source = $shared[$metadata.Name]
        if ($source -and -not ($item.PSIsContainer -and (Test-ProjectJunction $item.FullName $source))) {
            [pscustomobject]@{ name = $metadata.Name; dshEntry = $entry; sharedSource = $source }
        }
    })
    return [pscustomobject]@{ root = $GitRoot; usesAncestor = ($GitRoot -ine $ProjectPath); skillDirectory = $dshSkills; overrides = $overrides }
}

function Get-ProjectLaunchReport {
    param($Index, [string]$ProjectRoot, [object[]]$Links)

    $gitRoot = Get-ProjectGitRoot $ProjectRoot
    $report = [pscustomobject]@{
        path = Join-Path $ProjectRoot 'AGENTS.md'
        status = 'blocked'
        action = $null
        error = $null
        routing = [pscustomobject]@{ status = 'disabled'; ruleCount = 0; issues = @() }
        caseCheck = $null
        skillLock = $null
        configuredLocks = [pscustomobject]@{ status = 'disabled'; checked = 0; failures = @() }
        instructionBudget = [pscustomobject]@{ limitBytes = $InstructionBudgetBytes; ancestorBytes = $null; blockEndBytes = $null; fits = $null }
        dshDiscovery = Get-DshProjectDiscovery $ProjectRoot $gitRoot $Links
    }
    if ($null -eq $Index) { $report.routing.status = 'index-unavailable' }
    elseif ($script:RoutesPath -or ($script:Config -and $script:Config.routes)) {
        try {
            $rules = @(Read-RouteRules $Index)
            $report.routing.ruleCount = $rules.Count
            $report.routing.issues = @(foreach ($rule in $rules) {
                try { $null = Read-IndexedSkill -Index $Index -Id $rule.id -ExpectedSha256 $rule.skill.hash }
                catch { [pscustomobject]@{ id = $rule.id; error = $_.Exception.Message } }
            })
            $report.routing.status = if ($report.routing.issues.Count) { 'unreadable-skills' } else { 'ready' }
        } catch {
            $report.routing.status = 'invalid-rules'
            $report.routing.issues = @([pscustomobject]@{ id = $null; error = $_.Exception.Message })
        }
    }
    if ($Cases) {
        $report.caseCheck = [pscustomobject]@{
            status = 'routes-unavailable'; passed = 0; failed = 0; failures = @(); error = $null
        }
        if ($report.routing.status -in @('ready', 'unreadable-skills')) {
            try {
                $checked = Invoke-RouteCheck @(Read-RouteCases $Cases) $rules
                $report.caseCheck.status = if ($checked.ok) { 'passed' } else { 'failed' }
                $report.caseCheck.passed = $checked.passed
                $report.caseCheck.failed = $checked.failed
                $report.caseCheck.failures = @($checked.cases | Where-Object { -not $_.ok })
            } catch {
                $report.caseCheck.status = 'invalid-cases'
                $report.caseCheck.error = $_.Exception.Message
            }
        }
    }
    if ($SkillLock) {
        $report.skillLock = [pscustomobject]@{ status = 'index-unavailable'; result = $null; error = $null }
        if ($null -ne $Index) {
            try {
                $report.skillLock.result = Test-SkillBundleLock $Index $SkillLock
                $report.skillLock.status = if ($report.skillLock.result.ok) { 'verified' } else { 'drift' }
            } catch {
                $report.skillLock.status = 'invalid-lock'
                $report.skillLock.error = $_.Exception.Message
            }
        }
    }
    if ($script:SkillLockPaths.Count) {
        $report.configuredLocks.status = 'index-unavailable'
        if ($null -ne $Index) {
            $report.configuredLocks.checked = $script:SkillLockPaths.Count
            $report.configuredLocks.failures = @(foreach ($id in ($script:SkillLockPaths.Keys | Sort-Object)) {
                try {
                    $file = $script:SkillLockPaths[$id]
                    if (-not $file) { throw "The configured skill lock path could not be resolved: $id" }
                    $checked = Test-SkillBundleLock -Index $Index -File $file -ExpectedId $id
                    if (-not $checked.ok) { [pscustomobject]@{ id = $id; changes = $checked.changes; error = $null } }
                } catch { [pscustomobject]@{ id = $id; changes = @(); error = $_.Exception.Message } }
            })
            $report.configuredLocks.status = if ($report.configuredLocks.failures.Count) { 'failed' } else { 'verified' }
        }
    }
    try {
        $report.path = Get-EffectiveInstructionPath $report.path -ProjectScope
        $block = '<!-- SKILL-HUB:BEGIN -->' + "`n" + (Get-RouterInstructions -NativeProject) + "`n" + '<!-- SKILL-HUB:END -->'
        $plan = Get-InstructionBlock -FilePath $report.path -Block $block -Label '项目启动规则'
        $report.instructionBudget.ancestorBytes = Get-AncestorInstructionBytes $ProjectRoot $gitRoot
        $report.status = $plan.status
        $report.instructionBudget.blockEndBytes = $plan.blockEndBytes
        $report.instructionBudget.fits = ($plan.blockEndBytes + $report.instructionBudget.ancestorBytes) -le $InstructionBudgetBytes
        if ($Fix -and $plan.status -cne 'current' -and $report.routing.status -in @('disabled', 'ready') -and
            (-not $Cases -or $report.caseCheck.status -ceq 'passed') -and (-not $SkillLock -or $report.skillLock.status -ceq 'verified') -and
            $report.configuredLocks.status -in @('disabled','verified') -and $report.instructionBudget.fits) {
            if ($DryRun) { $report.action = 'planned' }
            else {
                $upgradeProject = if ($FromIndex) { $ProjectRoot }
                Write-InstructionBlock -FilePath $report.path -Label '项目启动规则' -Plan $plan -Quiet -UpgradeProject $upgradeProject
                $report.status = 'current'
                $report.action = 'updated'
            }
        }
    } catch { $report.status = 'blocked'; $report.error = $_.Exception.Message }
    return $report
}

function Get-ShareableLaunchReport {
    param($Report)

    $launch = $Report.launch
    $linkCounts = [ordered]@{}
    foreach ($group in ($Report.links | Group-Object status | Sort-Object Name)) { $linkCounts[$group.Name] = $group.Count }
    [pscustomobject]@{
        schema = 'skill-hub.launch-summary.v1'; version = $script:Version; ready = $Report.ready
        index = $Report.index.status
        links = $linkCounts
        instructions = [pscustomobject]@{ file = Split-Path -Leaf $launch.path; status = $launch.status; budget = $launch.instructionBudget }
        dshDiscovery = [pscustomobject]@{ usesAncestor = $launch.dshDiscovery.usesAncestor; overrides = $launch.dshDiscovery.overrides.Count }
        routing = [pscustomobject]@{ status = $launch.routing.status; rules = $launch.routing.ruleCount; issues = $launch.routing.issues.Count }
        cases = if ($launch.caseCheck) {
            [pscustomobject]@{ status = $launch.caseCheck.status; passed = $launch.caseCheck.passed; failed = $launch.caseCheck.failed }
        } else { $null }
        lock = if ($launch.skillLock) { $launch.skillLock.status } else { $null }
        configuredLocks = [pscustomobject]@{
            status = $launch.configuredLocks.status; checked = $launch.configuredLocks.checked; failures = $launch.configuredLocks.failures.Count
        }
    }
}

function Invoke-ProjectDoctor {
    if ($Launch -and ($Query -join ' ').Trim()) { throw '-Launch checks the whole project. Omit the skill filter.' }
    $indexCheck = $null
    if ($Launch) {
        $snapshot = Get-ConfiguredIndex
        $indexCheck = $snapshot.check
        $index = $snapshot.data
    } else {
        $index = Get-RouteIndex
    }
    $destination = Get-ProjectSkillDirectory -ProjectPath $Project
    $links = @(if ($index) { Get-ProjectSkillLinks -Index $index -Destination $destination })
    $filter = ($Query -join ' ').Trim()
    if ($filter) { $links = @($links | Where-Object { $_.name.IndexOf($filter, [StringComparison]::OrdinalIgnoreCase) -ge 0 }) }
    if ($index -and $FromIndex) { Set-ProjectRelocationPlan -Links $links -PreviousIndexPath $FromIndex }
    $launchReport = if ($Launch) {
        Get-ProjectLaunchReport -Index $index -ProjectRoot (Split-Path -Parent (Split-Path -Parent $destination)) -Links $links
    }
    $validationFailed = ($Cases -and $launchReport.caseCheck.status -cne 'passed') -or
        ($SkillLock -and $launchReport.skillLock.status -cne 'verified') -or
        ($Launch -and ($launchReport.routing.status -notin @('disabled', 'ready') -or
            $launchReport.configuredLocks.status -notin @('disabled', 'verified') -or
            $launchReport.instructionBudget.fits -eq $false))
    $guideBlocked = $FromIndex -and $Launch -and $launchReport.status -cne 'current' -and $launchReport.action -cne 'planned'
    if ($index -and $Fix -and -not $validationFailed -and -not $guideBlocked) {
        if ($FromIndex) { Move-ProjectSkillLinks -Links $links -Destination $destination }
        Connect-ProjectSkillLinks -Links $links -Destination $destination
    }
    $report = [ordered]@{ directory = $destination; links = $links; journal = $script:RepairJournal }
    $projectErrors = @($links | Where-Object status -in @('missing','source-missing','broken-link','conflict','relocatable'))
    $launchFailure = $false
    if ($Launch) {
        $report.index = $indexCheck
        $report.launch = $launchReport
        $launchFailure = $report.launch.status -cne 'current' -or $validationFailed
        $report.ready = (-not $launchFailure -and -not $projectErrors.Count -and
            -not @($links | Where-Object status -in @('duplicate-source', 'invalid-name')).Count)
    }
    if ($ShareReport) {
        Get-ShareableLaunchReport $report | ConvertTo-Json -Depth 6
    } elseif ($Json) {
        ConvertTo-Json -InputObject ([pscustomobject]$report) -Depth 10
    } else {
        Write-H '项目技能联接'
        Write-ProjectSkillLinks -Links $links
        if ($Launch) {
            Write-H '新会话启动入口'
            Write-Host "  [索引 $($report.index.status)] $($report.index.path)"
            if ($report.index.error) { Write-Bad $report.index.error }
            Write-Host "  [$($report.launch.status)] $($report.launch.path)"
            if ($report.launch.action) { Write-Dim $report.launch.action }
            if ($report.launch.error) { Write-Bad $report.launch.error }
            if ($report.launch.instructionBudget.fits -eq $false) {
                $totalBytes = $report.launch.instructionBudget.ancestorBytes + $report.launch.instructionBudget.blockEndBytes
                Write-Bad "父级说明和启动块末尾共占 $totalBytes 字节，超过检查上限 $InstructionBudgetBytes 字节。"
            }
            if ($report.launch.dshDiscovery.usesAncestor) {
                Write-No "DSH NEXT 使用 Git 根目录下的项目技能：$($report.launch.dshDiscovery.root)"
            }
            foreach ($override in $report.launch.dshDiscovery.overrides) {
                Write-No "DSH NEXT 有优先级更高的同名入口 $($override.name)：$($override.dshEntry)"
            }
            Write-Host "  [路由 $($report.launch.routing.status)] $($report.launch.routing.ruleCount)"
            foreach ($issue in $report.launch.routing.issues) { Write-Bad "$($issue.id) $($issue.error)" }
            if ($Cases) {
                $test = $report.launch.caseCheck
                Write-Host "  [用例 $($test.status)] $($test.passed) 通过 · $($test.failed) 失败"
                if ($test.error) { Write-Bad $test.error }
                foreach ($failure in $test.failures) {
                    Write-Bad "$($failure.name) expected $($failure.expectedStatus) [$($failure.expectedIds -join ', ')], got $($failure.decision.status) [$($failure.decision.candidates.id -join ', ')]"
                }
            }
            if ($SkillLock) {
                $lock = $report.launch.skillLock
                Write-Host "  [技能清单 $($lock.status)] $($lock.result.id)"
                if ($lock.error) { Write-Bad $lock.error }
                foreach ($change in $lock.result.changes) { Write-Bad "$($change.status) $($change.path)" }
            }
            if ($report.launch.configuredLocks.status -ne 'disabled') {
                $locks = $report.launch.configuredLocks
                Write-Host "  [已配置的技能清单 $($locks.status)] $($locks.checked)"
                foreach ($failure in $locks.failures) {
                    if ($failure.error) { Write-Bad "$($failure.id) $($failure.error)" }
                    foreach ($change in $failure.changes) { Write-Bad "$($failure.id) $($change.status) $($change.path)" }
                }
            }
        }
    }
    if ($links.action -contains 'failed' -or ($Launch -and $Fix -and -not $DryRun -and $launchFailure) -or
        ($Check -and ($projectErrors.Count -or ($Launch -and -not $report.ready)))) { exit 1 }
}

function Invoke-Install {
    $native = [bool]$Project
    $idx = if ($native) { Get-RouteIndex } else { Read-Index }
    if (-not $idx) { throw '请先运行 index。' }
    if ($native -and ($script:RoutesPath -or ($script:Config -and $script:Config.routes))) {
        $null = @(Read-RouteRules $idx)
    }
    Write-H "安装启动规则（$($idx.skillCount) 个技能）"
    $block = '<!-- SKILL-HUB:BEGIN -->' + "`n" + (Get-RouterInstructions -NativeProject:$native) + "`n" + '<!-- SKILL-HUB:END -->'
    $targets = $script:InstructionTargets
    if ($native) {
        $destination = Get-ProjectSkillDirectory -ProjectPath $Project
        $projectRoot = Split-Path -Parent (Split-Path -Parent $destination)
        $targets = @(@{ Label = '项目启动规则'; Path = (Join-Path $projectRoot 'AGENTS.md') })
    }
    foreach ($target in $targets) {
        if (-not $target.Path) { Write-No "[$($target.Label)] 路径未配置"; continue }
        $path = Get-EffectiveInstructionPath $target.Path -ProjectScope:$native
        $plan = Get-InstructionBlock -FilePath $path -Block $block -Label $target.Label
        if ($native) {
            $totalBytes = (Get-AncestorInstructionBytes $projectRoot (Get-ProjectGitRoot $projectRoot)) + $plan.blockEndBytes
            if ($totalBytes -gt $InstructionBudgetBytes) {
                throw "父级说明和启动块末尾共占 $totalBytes 字节，超过安装上限 $InstructionBudgetBytes 字节：$path"
            }
            $links = @(Get-ProjectSkillLinks -Index $idx -Destination $destination)
            Connect-ProjectSkillLinks -Links $links -Destination $destination
            Write-ProjectSkillLinks -Links $links
            if ($links.action -contains 'failed') { exit 1 }
        }
        Write-InstructionBlock -FilePath $path -Label $target.Label -Plan $plan
    }
}

# ---------------------------------------------------------------- adopt

function Get-SuggestCategory {
    param([string]$Name, [string]$Desc)
    $text = "$Name $Desc".ToLower()
    if ($text -match 'mv|音乐|歌词|分镜|song|lyric|video') { return '09-设计与创意' }
    if ($text -match 'ppt|slide|演示|幻灯') { return '08-办公文档' }
    if ($text -match 'word|docx|排版|文档|写作|文案') { return '08-办公文档' }
    if ($text -match '翻译|双语|translat') { return '06-翻译与双语文档' }
    if ($text -match '小程序|miniprogram|miniapp') { return '02-微信小程序' }
    if ($text -match 'electron|桌宠|pet|桌面应用') { return '03-桌面应用与桌宠' }
    if ($text -match '网站|部署|seo|deploy|站点') { return '10-网站与部署' }
    if ($text -match '图片|图像|抠图|素材|image|icon') { return '01-图片与游戏素材' }
    if ($text -match '清理|cleanup|磁盘|storage') { return '11-开发辅助' }
    if ($text -match '语言|写作|措辞|rewrite|plain|copy') { return '08-办公文档' }
    return '00-通用技能'
}

function Invoke-Adopt {
    <#
      把只存在于客户端 skills 目录里的技能并入中心库。
      只复制，不删除、不改动原来的客户端目录。
    #>
    $idx = Read-Index
    if (-not $idx) { return }

    $known = @{}
    foreach ($s in $idx.skills) { $known[$s.name.ToLower()] = $true; $known[$s.folder.ToLower()] = $true }

    $found = @()
    foreach ($c in $script:ClientDirs.Keys) {
        $dir = $script:ClientDirs[$c]
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -Filter 'SKILL.md' -File -ErrorAction SilentlyContinue) {
            if ($f.FullName -match '\\\\\.system\\\\') { continue }   # 客户端的系统内置技能，不并
            $fm = Get-Frontmatter -Path $f.FullName
            $name = if ($fm -and $fm.Name) { $fm.Name } else { $f.Directory.Name }
            if ($known.ContainsKey($name.ToLower()) -or $known.ContainsKey($f.Directory.Name.ToLower())) { continue }
            $found += [pscustomobject]@{
                Name = $name; Folder = $f.Directory.Name; Source = $f.Directory.FullName
                Desc = if ($fm) { $fm.Description } else { '' }
                Client = $c
            }
        }
    }

    if ($found.Count -eq 0) { Write-Ok '没有需要并入的技能'; return }

    Write-H "发现 $($found.Count) 个只存在于客户端的技能"
    $plan = @()
    foreach ($f in $found) {
        $cat = Get-SuggestCategory -Name "$($f.Name) $($f.Folder)" -Desc $f.Desc
        $dest = Join-Path (Join-Path $Root $cat) $f.Folder
        $plan += [pscustomobject]@{ Item = $f; Category = $cat; Dest = $dest }
        Write-Host ("  {0}{1}{2}" -f (Format-CellLocal $f.Name 34), (Format-CellLocal $cat 18), $(if (Test-Path -LiteralPath $dest) { '(目标已存在，跳过)' } else { '' }))
        Write-Dim ("从 " + $f.Source)
    }

    if ($DryRun) { Write-Host ''; Write-No 'DryRun：没有复制任何东西'; return }
    if (-not $Force -and $plan.Count -gt 0) {
        Write-Host ''
        $a = Read-Host "  复制这些技能到中心库？原目录不会动 (y/N)"
        if ($a -notmatch '^[yY]') { Write-No '已取消'; return }
    }

    $ok = 0; $skip = 0
    foreach ($p in $plan) {
        if (Test-Path -LiteralPath $p.Dest) { $skip++; continue }
        try {
            New-Item -ItemType Directory -Path (Split-Path $p.Dest -Parent) -Force | Out-Null
            Copy-Item -LiteralPath $p.Item.Source -Destination $p.Dest -Recurse -Force -ErrorAction Stop
            $ok++
        } catch { Write-Bad "复制失败 $($p.Item.Name)：$($_.Exception.Message)" }
    }
    Write-Host ''
    Write-Ok "并入 $ok 个 · 跳过 $skip 个"
    Write-Dim '原客户端的目录没动。想让它们共用一份，确认无误后手工删掉旧目录再跑 sync。'
    Write-Dim '重新索引：kb.ps1 index'
}
# ---------------------------------------------------------------- doctor

function Get-DoctorClientEntries {
    param([string]$Directory, [switch]$RootDirectory)

    foreach ($folder in (Get-ChildItem -LiteralPath $Directory -Directory -Force -ErrorAction Stop)) {
        if ($folder.Name -in @('.git', 'node_modules')) { continue }
        $entry = Join-Path $folder.FullName 'SKILL.md'
        $isLink = $folder.LinkType -in @('Junction', 'SymbolicLink')
        $sourceFolder = $folder.FullName
        if ($isLink -and $folder.Target) {
            $sourceFolder = @($folder.Target)[0]
            if (-not [IO.Path]::IsPathRooted($sourceFolder)) {
                $sourceFolder = Join-Path $Directory $sourceFolder
            }
        }
        if (Test-Path -LiteralPath $entry -PathType Leaf) {
            [pscustomobject]@{ Path = $entry; Source = [IO.Path]::GetFullPath((Join-Path $sourceFolder 'SKILL.md')); Status = 'ok' }
        } elseif ($isLink) {
            $status = if ($folder.Target -and (Test-Path -LiteralPath $sourceFolder -PathType Container)) { 'missing-entry' } else { 'broken-link' }
            [pscustomobject]@{ Path = $entry; Source = $sourceFolder; Status = $status }
        } elseif ($RootDirectory -or $folder.Name -notlike '.*') {
            Get-DoctorClientEntries -Directory $folder.FullName
        }
    }
}

function New-DoctorFinding {
    param($Code, $Name, $Path, $Detail, $Line = $null, $Severity = '')

    if (-not $Severity) {
        $Severity = if ($Code -in @('short-description','nonportable-name','long-skill','overlapping-descriptions')) { 'advice' }
        elseif ($Code -in @('same-name','client-route-collision','identical-index-content')) { 'review' }
        else { 'error' }
    }
    [pscustomobject]@{ code = $Code; severity = $Severity; name = $Name; path = $Path; detail = $Detail; line = $Line }
}

function Get-DoctorReferences {
    param([string]$Path, [string]$Name)

    $folder = Split-Path -Parent $Path
    $lineNumber = 0
    $fence = ''
    # Match paired parentheses inside a bare Markdown destination without consuming the link's closing delimiter.
    $bareDestination = '(?>(?:\\[^\s]|[^\s()\\<>]|(?<parenthesis>\()|(?<-parenthesis>\)))+)(?(parenthesis)(?!))'
    $linkPattern = '\]\(\s*(?:<([^>]+)>|(' + $bareDestination + '))(?=\s|\))'
    foreach ($line in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
        $lineNumber++
        if ($line -match '^ {0,3}(`{3,}|~{3,})(.*)$') {
            $marker = $Matches[1]
            if (-not $fence) { $fence = $marker }
            elseif ($marker[0] -eq $fence[0] -and $marker.Length -ge $fence.Length -and -not $Matches[2].Trim()) { $fence = '' }
            continue
        }
        if ($fence) { continue }

        $inlinePattern = '(`+)([^`]+)\1'
        $plainLine = [regex]::Replace($line, $inlinePattern, '')
        $linkTargets = @{}
        $targets = @(
            foreach ($link in [regex]::Matches($plainLine, $linkPattern)) {
                $value = if ($link.Groups[1].Success) { $link.Groups[1].Value } else { $link.Groups[2].Value }
                $linkTargets[$value] = $true
                $value
            }
            foreach ($inline in [regex]::Matches($line, $inlinePattern)) {
                $value = $inline.Groups[2].Value.Trim()
                if ($value -match '^(?:\.{1,2}|scripts|references|assets|agents|prompts)[/\\]' -and
                    $value -match '\.[\w-]+$' -and $value -notmatch '\s+-') { $value }
            }
        )
        foreach ($target in ($targets | Sort-Object -Unique)) {
            $destination = if ($linkTargets.ContainsKey($target)) { $target -replace '\\([()])', '$1' } else { $target }
            $relative = [uri]::UnescapeDataString(($destination -split '[#?]', 2)[0])
            if (-not $relative -or $relative -match '^([/\\~]|[A-Za-z][\w+.-]*:)' -or
                $relative -match '[<>:"|*?${}]') { continue }
            if (-not (Test-Path -LiteralPath (Join-Path $folder $relative))) {
                $level = if ($linkTargets.ContainsKey($target)) { 'error' } else { 'review' }
                New-DoctorFinding 'missing-reference' $Name $Path $relative $lineNumber $level
            }
        }
    }
}

function Add-RepairJournalEntry {
    param($Record)

    if (-not $script:RepairJournal) {
        [IO.Directory]::CreateDirectory($script:Hub) | Out-Null
        $script:RepairJournal = Join-Path $script:Hub "repair-$([guid]::NewGuid().ToString('N')).jsonl"
    }
    [IO.File]::AppendAllText($script:RepairJournal, ($Record | ConvertTo-Json -Depth 3 -Compress) + "`n", (New-Object System.Text.UTF8Encoding($false)))
}

function Invoke-Rollback {
    if (-not $Journal -or -not (Test-Path -LiteralPath $Journal -PathType Leaf)) { throw '请提供 doctor 输出的 -Journal 路径。' }
    $raw = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $Journal).Path, [Text.Encoding]::UTF8)
    $lines = $raw -split "`n"
    $records = @(
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if (-not $lines[$i].Trim()) { continue }
            try { ConvertFrom-Json -InputObject $lines[$i] }
            catch {
                # No action is attempted before its newline-terminated journal entry is written.
                if ($i -ne $lines.Count - 1 -or $raw.EndsWith("`n")) { throw }
            }
        }
    )
    [Array]::Reverse($records)
    $outcomes = @(
        foreach ($entry in $records) {
            $status = 'skipped'
            $detail = '已恢复、未执行，或当前文件已变更。'
            try {
                if ($Project -and $entry.kind -notin @('project-link', 'project-relink', 'project-guide')) { throw '此日志包含非项目操作，请使用对应的回滚方式。' }
                switch ($entry.kind) {
                    'project-guide' {
                        if (-not $Project) { throw '请用 -Project 指定原来的项目目录。' }
                        $destination = Get-ProjectSkillDirectory -ProjectPath $Project
                        $root = Split-Path -Parent (Split-Path -Parent $destination)
                        $name = Split-Path -Leaf $entry.path
                        if ($entry.project -ine $root -or $name -notin @('AGENTS.md', 'AGENTS.override.md') -or
                            $entry.path -ine (Join-Path $root $name) -or $entry.after -notmatch '\A[a-f0-9]{64}\z') {
                            throw '日志中的启动规则与项目不符。'
                        }
                        $item = Get-Item -LiteralPath $entry.path -Force -ErrorAction SilentlyContinue
                        if (-not $item -or $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                            (Get-FileHash -LiteralPath $entry.path).Hash -ine $entry.after) { break }
                        if ($entry.before) {
                            $pattern = '\A' + [regex]::Escape($entry.path) + '\.skill-hub-[a-f0-9]{32}\.bak\z'
                            if ($entry.backup -notmatch $pattern -or $entry.before -notmatch '\A[a-f0-9]{64}\z') {
                                throw '启动规则备份路径或哈希与日志不符。'
                            }
                            $backup = Get-Item -LiteralPath $entry.backup -Force -ErrorAction SilentlyContinue
                            if (-not $backup -or $backup.PSIsContainer -or ($backup.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                                (Get-FileHash -LiteralPath $backup.FullName).Hash -ine $entry.before) {
                                throw '启动规则备份缺失或已变更。'
                            }
                        }
                        if (-not $DryRun) {
                            if ($entry.before) {
                                $copy = "$($entry.path).$([guid]::NewGuid().ToString('N')).tmp"
                                try {
                                    [IO.File]::Copy($entry.backup, $copy)
                                    [IO.File]::Replace($copy, $entry.path, [System.Management.Automation.Language.NullString]::Value)
                                } finally { [IO.File]::Delete($copy) }
                            } else { [IO.File]::Delete($entry.path) }
                        }
                        $status = if ($DryRun) { 'planned' } else { 'restored' }
                        $detail = '恢复升级前的项目启动规则。'
                    }
                    { $_ -in @('project-link', 'project-relink') } {
                        if (-not $Project) { throw '请用 -Project 指定原来的项目目录。' }
                        $destination = Get-ProjectSkillDirectory -ProjectPath $Project
                        $name = Split-Path -Leaf $entry.path
                        if ($entry.directory -ine $destination -or $name -cnotmatch '^[a-z0-9]+(?:-[a-z0-9]+)*$' -or
                            $entry.path -ine (Join-Path $destination $name) -or -not [IO.Path]::IsPathRooted([string]$entry.source)) {
                            throw '日志中的联接路径与项目不符。'
                        }
                        $item = Get-Item -LiteralPath $entry.path -Force -ErrorAction SilentlyContinue
                        $isNewLink = $item.LinkType -eq 'Junction' -and @($item.Target) -contains $entry.source
                        if ($entry.kind -eq 'project-relink') {
                            $parent = Split-Path -Parent $destination
                            $backupPattern = '\A' + [regex]::Escape($parent + '\') + '\.skill-hub-[a-f0-9]{32}\.previous\z'
                            if ($entry.backup -notmatch $backupPattern -or -not [IO.Path]::IsPathRooted([string]$entry.previousSource)) {
                                throw '日志中的旧联接备份路径与项目不符。'
                            }
                            if (($item -and -not $isNewLink) -or -not (Test-ProjectJunction $entry.backup $entry.previousSource)) { break }
                            if (-not $DryRun) {
                                $parked = "$($entry.backup).rollback"
                                if ($isNewLink) { [IO.Directory]::Move($entry.path, $parked) }
                                try { [IO.Directory]::Move($entry.backup, $entry.path) }
                                catch {
                                    if ($isNewLink -and -not (Get-Item -LiteralPath $entry.path -Force -ErrorAction SilentlyContinue)) {
                                        [IO.Directory]::Move($parked, $entry.path)
                                    }
                                    throw
                                }
                                $staged = [IO.Path]::ChangeExtension($entry.backup, 'next')
                                foreach ($path in @($parked, $staged)) {
                                    if (Test-ProjectJunction $path $entry.source) { [IO.Directory]::Delete($path, $false) }
                                }
                            }
                            $detail = '恢复旧项目联接。'
                        } else {
                            if (-not $isNewLink) { break }
                            if (-not $DryRun) { [IO.Directory]::Delete($item.FullName, $false) }
                            $detail = '仅撤回项目联接。'
                        }
                        $status = if ($DryRun) { 'planned' } else { 'restored' }
                    }
                    'index' {
                        if ($entry.path -ine $script:IndexPath) { throw '日志中的索引不属于当前技能库。' }
                        if (-not (Test-Path -LiteralPath $entry.path -PathType Leaf) -or
                            (Get-FileHash -LiteralPath $entry.path).Hash -ne $entry.after) { break }
                        if ($entry.before) {
                            $pattern = '^' + [regex]::Escape($script:IndexPath) + '\.[a-f0-9]{32}\.bak$'
                            if ($entry.backup -notmatch $pattern -or -not (Test-Path -LiteralPath $entry.backup -PathType Leaf) -or
                                (Get-FileHash -LiteralPath $entry.backup).Hash -ne $entry.before) { throw '索引备份路径或内容无法核对。' }
                        }
                        $stash = "$script:IndexPath.$([guid]::NewGuid().ToString('N')).rollback"
                        if (-not $DryRun) {
                            if ($entry.before) {
                                $copy = "$stash.tmp"
                                try {
                                    [IO.File]::Copy($entry.backup, $copy)
                                    [IO.File]::Replace($copy, $entry.path, $stash)
                                } finally { [IO.File]::Delete($copy) }
                            } else { [IO.File]::Move($entry.path, $stash) }
                        }
                        $status = if ($DryRun) { 'planned' } else { 'restored' }
                        $detail = if ($DryRun) { '恢复修复前的索引状态。' } else { "修复后的索引保留在 $stash" }
                    }
                    'archive' {
                        if (-not $script:ClientDirs.ContainsKey($entry.client)) { throw '日志中的客户端未配置。' }
                        $root = Get-Item -LiteralPath $script:ClientDirs[$entry.client] -Force
                        $name = Split-Path -Leaf $entry.path
                        $archiveRoot = Join-Path $root.Parent.FullName ('skill-hub-backups-' + $root.Name)
                        $expected = Join-Path $archiveRoot $name
                        if (-not $root.PSIsContainer -or ($root.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                            $name -notmatch '\.bak-\d{8}$' -or $entry.path -ine (Join-Path $root.FullName $name) -or
                            $entry.backup -ine $expected) { throw '日志中的归档路径与配置不符。' }
                        if ((Test-Path -LiteralPath $entry.path) -or -not (Test-Path -LiteralPath $expected -PathType Container)) { break }
                        $parent = Get-Item -LiteralPath $archiveRoot -Force
                        $backup = Get-Item -LiteralPath $expected -Force
                        if (($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) -or ($backup.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                            (Get-FileHash -LiteralPath (Join-Path $expected 'SKILL.md')).Hash -ne $entry.before) { throw '归档位置或技能内容已变更。' }
                        if (-not $DryRun) { [IO.Directory]::Move($expected, $entry.path) }
                        $status = if ($DryRun) { 'planned' } else { 'restored' }
                        $detail = $expected
                    }
                    default { throw '日志包含未知操作。' }
                }
            } catch {
                $status = 'failed'
                $detail = $_.Exception.Message
            }
            [pscustomobject]@{ kind = $entry.kind; path = $entry.path; status = $status; detail = $detail }
        }
    )
    if ($Json) { ConvertTo-Json -InputObject ([pscustomobject]@{ journal = $Journal; outcomes = $outcomes }) -Depth 4 }
    else {
        foreach ($item in $outcomes) { Write-Host "[$($item.status)] $($item.path) $($item.detail)" }
    }
    if ($outcomes.status -contains 'failed') { exit 1 }
}

function Invoke-DoctorRepair {
    param([string[]]$ClientNames, [string]$Filter)

    foreach ($client in ($ClientNames | Select-Object -Unique)) {
        $configured = $script:ClientDirs[$client]
        if (-not $configured -or -not (Test-Path -LiteralPath $configured -PathType Container)) { continue }
        $rootItem = Get-Item -LiteralPath $configured -Force
        if ($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint -or -not $rootItem.Parent) { continue }
        $root = $rootItem.FullName
        $archive = Join-Path $rootItem.Parent.FullName ('skill-hub-backups-' + $rootItem.Name)
        $scanRoots = @($script:ClientDirs.Values) + @($Root)
        $archivePrefix = $archive.TrimEnd('\') + '\'
        if ($scanRoots | Where-Object {
            if ($_) {
                $scanPrefix = [IO.Path]::GetFullPath($_).TrimEnd('\') + '\'
                $archivePrefix.StartsWith($scanPrefix, [StringComparison]::OrdinalIgnoreCase) -or
                    $scanPrefix.StartsWith($archivePrefix, [StringComparison]::OrdinalIgnoreCase)
            }
        }) { continue }
        $archiveItem = Get-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
        if ($archiveItem -and (-not $archiveItem.PSIsContainer -or ($archiveItem.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
            [pscustomobject]@{ client = $client; name = $null; from = $root; to = $archive; status = 'failed'; error = '归档位置不是可用的普通目录。' }
            continue
        }

        foreach ($backup in (Get-ChildItem -LiteralPath $root -Directory -Force)) {
            if ($backup.Name -notmatch '^(.+)\.bak-\d{8}$' -or ($backup.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
            $currentPath = Join-Path (Join-Path $root $Matches[1]) 'SKILL.md'
            $backupPath = Join-Path $backup.FullName 'SKILL.md'
            if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf) -or -not (Test-Path -LiteralPath $currentPath -PathType Leaf)) { continue }
            $old = Get-Frontmatter -Path $backupPath
            $current = Get-Frontmatter -Path $currentPath
            if (-not $old.Name -or $old.Name -ne $current.Name) { continue }
            if ($Filter -and $old.Name.IndexOf($Filter, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }

            $destination = Join-Path $archive $backup.Name
            $message = $null
            $status = if (Test-Path -LiteralPath $destination) { 'destination-exists' } elseif ($DryRun) { 'planned' } else {
                try {
                    [IO.Directory]::CreateDirectory($archive) | Out-Null
                    Add-RepairJournalEntry @{ kind = 'archive'; client = $client; path = $backup.FullName; backup = $destination; before = (Get-FileHash -LiteralPath $backupPath).Hash }
                    [IO.Directory]::Move($backup.FullName, $destination)
                    'archived'
                } catch {
                    $message = $_.Exception.Message
                    'failed'
                }
            }
            [pscustomobject]@{ client = $client; name = $old.Name; from = $backup.FullName; to = $destination; status = $status; error = $message }
        }
    }
}

function Get-DoctorIndexDrift {
    param($Index)

    $indexed = @{}
    foreach ($skill in $Index.skills) { $indexed[(Join-Path $skill.path 'SKILL.md')] = $skill }
    foreach ($file in (Get-CenterSkillFiles)) {
        $record = $indexed[$file.FullName]
        if (-not $record) {
            $fm = Get-Frontmatter -Path $file.FullName
            $name = if ($fm.Name) { $fm.Name } else { $file.Directory.Name }
            New-DoctorFinding 'unindexed-skill' $name $file.FullName '运行 index 把它加入检索。'
        } else {
            $indexed.Remove($file.FullName)
            if ((Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash -ne $record.hash) {
                New-DoctorFinding 'changed-index-entry' $record.name $file.FullName '入口内容已变更，运行 index 更新检索。'
            }
        }
    }
    foreach ($path in ($indexed.Keys | Sort-Object)) {
        $code = if (Test-Path -LiteralPath $path -PathType Leaf) { 'outdated-index-entry' } else { 'missing-index-entry' }
        New-DoctorFinding $code $indexed[$path].name $path '该入口已移出当前的索引范围，运行 index 更新。'
    }
}

function Repair-DoctorIndex {
    param([string]$ExpectedHash)

    $index = Invoke-Index -DataOnly
    $backup = Write-IndexSnapshot -Index $index -ExpectedHash $ExpectedHash -JournalRepair
    [pscustomobject]@{ index = $index; backup = $backup }
}

function Get-DoctorQuality {
    param($Skill, $Frontmatter)

    if (-not $Frontmatter.Raw) { return }
    if (-not $Frontmatter.Name) {
        New-DoctorFinding 'missing-skill-name' $Skill.name $Skill.source '补上 name，让客户端可以识别技能。'
    } elseif ($Frontmatter.Name.Length -gt 64 -or $Frontmatter.Name -cnotmatch '^[\p{Ll}\p{Lo}\p{Nd}]+(?:-[\p{Ll}\p{Lo}\p{Nd}]+)*$') {
        New-DoctorFinding 'nonportable-name' $Skill.name $Skill.source '发布时使用小写字母、数字和单个连字符，长度不超过 64 个字符。'
    }
    if (-not $Frontmatter.HasDescription -or -not $Frontmatter.Description) {
        New-DoctorFinding 'missing-description' $Skill.name $Skill.source '填写 description，写清能做什么、什么任务会触发。'
    } elseif ($Frontmatter.Description.Length -gt 1024) {
        New-DoctorFinding 'long-description' $Skill.name $Skill.source "当前 $($Frontmatter.Description.Length) 字符。保留用途和触发边界，将展开说明放到正文。"
    }
    $lines = @(Get-Content -LiteralPath $Skill.source -Encoding UTF8 -TotalCount 501).Count
    if ($lines -gt 500) {
        New-DoctorFinding 'long-skill' $Skill.name $Skill.source '入口超过 500 行。可将低频示例和详细步骤移到 references/，在入口保留链接。'
    }
}

function Get-DoctorRoutingOverlap {
    param($Skills)

    # Compare sustained wording, independently of punctuation and script/language.
    $byWording = @{}
    foreach ($skill in $Skills) {
        $wording = ([string]$skill.description).ToLowerInvariant() -replace '[^\p{L}\p{N}]', ''
        if ($wording.Length -lt 48) { continue }
        $prefix = $wording.Substring(0, 48)
        if (-not $byWording.ContainsKey($prefix)) { $byWording[$prefix] = New-Object 'System.Collections.Generic.List[object]' }
        $byWording[$prefix].Add($skill)
    }
    foreach ($group in $byWording.Values) {
        $names = @($group.name | Sort-Object -Unique)
        if ($names.Count -gt 1) {
            $paths = @($group.source | Sort-Object -Unique)
            New-DoctorFinding 'overlapping-descriptions' ($names -join ' / ') $paths '描述开头高度相近。分别补充触发条件、产物与边界，并用相近请求检查检索结果。'
        }
    }
}

function Invoke-Doctor {
    $filter = ($Query -join ' ').Trim()
    $indexExists = Test-Path -LiteralPath $script:IndexPath -PathType Leaf
    $indexHash = if ($Fix -and $indexExists) { (Get-FileHash -LiteralPath $script:IndexPath -Algorithm SHA256).Hash }
    $indexIssue = if (-not $indexExists) { 'missing-index' }
    $idx = @{ skills = @(); skillCount = 0 }
    if ($indexExists) {
        try {
            $loaded = Read-Index
            if ($null -eq $loaded.skills -or $null -eq $loaded.skillCount -or @($loaded.skills | Where-Object { -not $_.path -or -not $_.name }).Count) {
                throw '索引缺少技能清单或必填字段。'
            }
            $idx = $loaded
        } catch {
            $indexIssue = 'invalid-index'
        }
    }
    $indexFindings = @(if ($indexIssue) {
        New-DoctorFinding $indexIssue '中心索引' $script:IndexPath '运行 doctor -Fix 从技能文件重建索引。'
    } else {
        Get-DoctorIndexDrift -Index $idx
    })
    $indexRepair = $null
    if ($Fix -and -not $filter -and $indexFindings.Count) {
        if ($DryRun) {
            $indexRepair = @{ status = 'planned'; backup = $null }
        } else {
            $rebuilt = Repair-DoctorIndex -ExpectedHash $indexHash
            $idx = $rebuilt.index
            $indexRepair = @{ status = 'rebuilt'; backup = $rebuilt.backup }
            $indexFindings = @()
        }
    }
    $clientNames = if ($script:DoctorClientsSpecified) { $Clients } else { $script:ClientDirs.Keys | Sort-Object }
    $repairs = @(if ($Fix) { Invoke-DoctorRepair -ClientNames $clientNames -Filter $filter })
    $clientStatus = [ordered]@{}
    $entries = @(
        foreach ($skill in $idx.skills) {
            $path = Join-Path $skill.path 'SKILL.md'
            $status = if (Test-Path -LiteralPath $path -PathType Leaf) { 'ok' } else { 'missing-index-entry' }
            [pscustomobject]@{ name = $skill.name; owner = '中心库'; path = $path; source = $path; status = $status; hash = $null }
        }
        foreach ($client in $clientNames) {
            $directory = $script:ClientDirs[$client]
            if (-not $directory) {
                $clientStatus[$client] = @{ path = $null; status = 'unknown'; count = 0 }
                continue
            }
            if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
                $clientStatus[$client] = @{ path = $directory; status = 'missing'; count = 0 }
                continue
            }
            $found = @(Get-DoctorClientEntries -Directory $directory -RootDirectory)
            $clientStatus[$client] = @{ path = $directory; status = 'ok'; count = $found.Count }
            foreach ($entry in $found) {
                [pscustomobject]@{
                    name = Split-Path -Leaf (Split-Path -Parent $entry.Path)
                    owner = $client; path = $entry.Path; source = $entry.Source; status = $entry.Status; hash = $null
                }
            }
        }
    )

    $routingSources = New-Object 'System.Collections.Generic.List[object]'
    $issues = @(
        $indexFindings
        foreach ($entry in ($entries | Where-Object { $_.owner -ne '中心库' -and $_.status -ne 'ok' })) {
            New-DoctorFinding $entry.status $entry.name $entry.path $entry.source
        }
        foreach ($group in ($entries | Where-Object status -eq 'ok' | Group-Object source)) {
            $path = $group.Group[0].source
            $fm = Get-Frontmatter -Path $path
            $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
            foreach ($entry in $group.Group) {
                if ($fm.Name) { $entry.name = $fm.Name }
                $entry.hash = $hash
            }
            $name = $group.Group[0].name
            if ($group.Group.owner -contains '中心库') {
                if (-not $fm.Raw) { New-DoctorFinding 'missing-frontmatter' $name $path '' }
                if ($fm.Description.Length -lt 40) { New-DoctorFinding 'short-description' $name $path $fm.Description }
            }
            if ($Optimize -or $Check) {
                Get-DoctorQuality -Skill $group.Group[0] -Frontmatter $fm
                if ($group.Group.owner -contains '中心库') {
                    $routingSources.Add([pscustomobject]@{ name = $name; source = $path; description = $fm.Description })
                }
            }
            Get-DoctorReferences -Path $path -Name $name
        }
        foreach ($group in ($entries | Where-Object status -eq 'ok' | Group-Object name)) {
            $sources = @($group.Group.source | Sort-Object -Unique)
            if ($sources.Count -gt 1) {
                $detail = if (@($group.Group.hash | Sort-Object -Unique).Count -eq 1) { 'SKILL.md 内容相同' } else { 'SKILL.md 内容不同' }
                New-DoctorFinding 'same-name' $group.Name $sources $detail
                if ($Optimize) {
                    foreach ($clientGroup in ($group.Group | Where-Object owner -ne '中心库' | Group-Object owner)) {
                        if (@($clientGroup.Group.source | Sort-Object -Unique).Count -gt 1) {
                            New-DoctorFinding 'client-route-collision' $group.Name $clientGroup.Group.path "[$($clientGroup.Name)] 同一个客户端有多个来源。比对触发范围后再决定使用哪一份。"
                        }
                    }
                }
            }
        }
        if ($Optimize) { Get-DoctorRoutingOverlap -Skills $routingSources }
        foreach ($group in ($entries | Where-Object { $_.owner -eq '中心库' -and $_.hash } | Group-Object hash)) {
            if ($group.Count -gt 1) {
                New-DoctorFinding 'identical-index-content' $group.Group[0].name $group.Group.path ''
            }
        }
    )

    if ($filter) {
        $entries = @($entries | Where-Object { $_.name.IndexOf($filter, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
        $issues = @($issues | Where-Object { $_.name.IndexOf($filter, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
    }
    $hasErrors = $issues.severity -contains 'error'
    $failed = $repairs.status -contains 'failed' -or ($Check -and $hasErrors)
    if ($Json) {
        ConvertTo-Json -InputObject ([pscustomobject]@{
            index = $script:IndexPath; indexedCount = $idx.skillCount; clients = $clientStatus; entries = $entries; issues = $issues; repairs = $repairs; indexRepair = $indexRepair; journal = $script:RepairJournal
        }) -Depth 6
        if ($failed) { exit 1 }
        return
    }

    if ($script:RepairJournal) { Write-Dim "修复日志：$script:RepairJournal" }
    if ($indexRepair) {
        Write-H '索引修复'
        if ($indexRepair.status -eq 'planned') { Write-No '拟从磁盘重新生成中心索引' }
        else { Write-Ok '已重新生成中心索引' }
        if ($indexRepair.backup) { Write-Dim $indexRepair.backup }
    }
    if ($Fix) {
        Write-H '备份归档'
        if (-not $repairs.Count) { Write-Ok '没有符合条件的备份' }
        $repairLabels = @{ planned = '拟归档'; archived = '已归档'; 'destination-exists' = '目标已存在，跳过'; failed = '归档失败' }
        foreach ($repair in $repairs) {
            Write-Host "  [$($repairLabels[$repair.status])] $($repair.from)"
            Write-Dim $repair.to
            if ($repair.error) { Write-Bad $repair.error }
        }
    }
    Write-H "体检：中心索引 $($idx.skillCount) 个技能"
    foreach ($client in $clientStatus.Keys) {
        $state = $clientStatus[$client]
        switch ($state.status) {
            'ok' { Write-Host "  [$client] $($state.count) 个技能入口" }
            'missing' { Write-No "[$client] 目录不可用：$($state.path)" }
            'unknown' { Write-No "[$client] 未配置" }
        }
    }
    if ($filter) {
        Write-H "技能位置：$filter"
        if (-not $entries.Count) { Write-No '没有匹配的技能' }
        foreach ($entry in $entries) {
            Write-Host "  [$($entry.owner)] $($entry.name)"
            Write-Dim $entry.path
            if ($entry.source -and $entry.source -ne $entry.path) { Write-Dim "来源：$($entry.source)" }
        }
    }
    $labels = @{
        'missing-index' = '缺少索引'; 'invalid-index' = '索引损坏'; 'unindexed-skill' = '技能未纳入索引'; 'changed-index-entry' = '索引内容过期'
        'outdated-index-entry' = '技能已移出索引范围'; 'missing-index-entry' = '索引路径失效'; 'broken-link' = '客户端目录链接失效'; 'missing-entry' = '客户端链接缺少 SKILL.md'
        'missing-frontmatter' = '没有 frontmatter'; 'short-description' = '描述太短'; 'same-name' = '同名技能有多份来源'
        'missing-skill-name' = '缺少技能名称'; 'nonportable-name' = '名称兼容性建议'; 'missing-description' = '缺少标准描述'
        'long-description' = '描述超过 1024 字符'; 'long-skill' = '入口拆分建议'; 'overlapping-descriptions' = '技能触发描述可能重叠'; 'client-route-collision' = '同一客户端有多个同名技能'
        'missing-reference' = '引用路径未找到'; 'identical-index-content' = '中心库 SKILL.md 内容完全重复'
    }
    $severityLabels = @{ error = '故障'; review = '待核对'; advice = '优化建议' }
    foreach ($key in 'error', 'review', 'advice') {
        $count = @($issues | Where-Object severity -eq $key).Count
        if ($count) { Write-Host "  $($severityLabels[$key]) $count 项" }
    }
    foreach ($group in ($issues | Group-Object -Property severity, code)) {
        $first = $group.Group[0]
        Write-H "[$($severityLabels[$first.severity])] $($labels[$first.code])：$($group.Count)"
        foreach ($issue in $group.Group) {
            Write-Host "  $($issue.name) $($issue.detail)"
            foreach ($path in $issue.path) {
                if ($issue.line) { Write-Dim ('{0}:{1}' -f $path, $issue.line) } else { Write-Dim $path }
            }
        }
    }
    if ($issues.Count) { Write-No "共 $($issues.Count) 条发现" } else { Write-Ok '没有发现技能问题' }
    if ($failed) { exit 1 }
}

# ---------------------------------------------------------------- read-only MCP

function Get-IndexedSkillFile {
    param($Index, [string]$Id)

    $directory = if ($Id -ceq '.') { '' } else { $Id }
    $skill = @($Index.skills | Where-Object dir -CEQ $directory)
    if ($skill.Count -ne 1) { throw '技能标识不存在，请先检索并使用返回的 id。' }
    $rootPath = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    $file = [IO.Path]::GetFullPath((Join-Path $skill[0].path 'SKILL.md'))
    if (-not $file.StartsWith($rootPath + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw '该入口不在已配置的技能库内。'
    }
    $item = Get-Item -LiteralPath $file -Force
    if ($item.PSIsContainer -or $item.Length -gt 262144) { throw 'SKILL.md 需要是小于 256 KiB 的普通文件。' }
    for ($part = $item; $part -and $part.FullName.TrimEnd('\') -ine $rootPath; $part = (Get-Item -LiteralPath (Split-Path -Parent $part.FullName) -Force)) {
        if ($part.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw '技能读取不接受库内的链接或重解析点。' }
    }
    return $item
}

function Read-IndexedSkill {
    param($Index, [string]$Id, [string]$ExpectedSha256)

    $file = (Get-IndexedSkillFile $Index $Id).FullName
    if ($script:SkillLockPaths.ContainsKey($Id)) {
        $lockFile = $script:SkillLockPaths[$Id]
        if (-not $lockFile) { throw "The configured skill lock path could not be resolved: $Id" }
        $lock = Test-SkillBundleLock -Index $Index -File $lockFile -ExpectedId $Id
        if (-not $lock.ok) { throw "Skill resource lock verification failed: $Id. Review the skill-check result." }
        if (-not $ExpectedSha256) { $ExpectedSha256 = $lock.entrySha256 }
        elseif ($ExpectedSha256 -ine $lock.entrySha256) { throw "Skill lock and indexed entry hashes differ: $Id" }
    }
    if (-not $ExpectedSha256) { return [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8) }
    $bytes = [IO.File]::ReadAllBytes($file)
    $hasher = [Security.Cryptography.SHA256]::Create()
    try { $digest = [BitConverter]::ToString($hasher.ComputeHash($bytes)).Replace('-', '') }
    finally { $hasher.Dispose() }
    if ($digest -ine $ExpectedSha256) { throw 'Skill content changed after indexing. Rebuild the index and route again.' }
    return [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xfeff)
}

function Get-SkillBundleSnapshot {
    param($Index, [string]$Id)

    $entry = Get-IndexedSkillFile $Index $Id
    $folder = $entry.Directory
    $prefix = $folder.FullName.TrimEnd('\') + '\'
    $resourceFolders = @('references', 'scripts', 'assets', 'agents', 'prompts')
    $files = [Collections.Generic.SortedDictionary[string, string]]::new([StringComparer]::Ordinal)
    $files.Add('SKILL.md', (Get-FileHash -LiteralPath $entry.FullName -Algorithm SHA256).Hash)
    $pending = [Collections.Generic.Stack[object]]::new()
    foreach ($item in (Get-ChildItem -LiteralPath $folder.FullName -Force)) {
        if ($item.Name -in $resourceFolders) { $pending.Push($item) }
    }
    while ($pending.Count) {
        $item = $pending.Pop()
        $relative = $item.FullName.Substring($prefix.Length).Replace('\', '/')
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Resource links are unsupported in skill locks: $relative" }
        if ($item.PSIsContainer) {
            foreach ($child in (Get-ChildItem -LiteralPath $item.FullName -Force)) { $pending.Push($child) }
        } elseif ($relative -notmatch '/') {
            throw "Expected a resource directory: $relative"
        } else {
            $files.Add($relative, (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash)
        }
    }
    [pscustomobject]@{
        schema = 'skill-hub.skill-lock.v1'; id = $Id
        files = @(foreach ($pair in $files.GetEnumerator()) { [pscustomobject]@{ path = $pair.Key; sha256 = $pair.Value } })
    }
}

function Test-SkillBundleLock {
    param($Index, [string]$File, [string]$ExpectedId)

    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($File)
    $expected = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json
    if ($expected.schema -cne 'skill-hub.skill-lock.v1' -or $expected.id -isnot [string] -or
        -not $expected.id.Trim() -or $expected.files -isnot [array]) { throw 'Expected a skill-hub.skill-lock.v1 document.' }
    if ($ExpectedId -and $expected.id -cne $ExpectedId) { throw "The configured lock belongs to a different skill: $ExpectedId" }
    $old = [Collections.Generic.SortedDictionary[string, string]]::new([StringComparer]::Ordinal)
    foreach ($saved in $expected.files) {
        if ($saved.path -isnot [string] -or -not $saved.path.Trim() -or $saved.path -match '\\|:|(?:^|/)\.{1,2}(?:/|$)|^/|/$|//' -or
            $saved.sha256 -isnot [string] -or $saved.sha256 -notmatch '\A[a-f0-9]{64}\z' -or $old.ContainsKey($saved.path)) {
            throw 'Invalid or repeated file entry in the skill lock.'
        }
        $old.Add($saved.path, $saved.sha256)
    }
    if (-not $old.ContainsKey('SKILL.md')) { throw 'The skill lock must include SKILL.md.' }
    $actual = Get-SkillBundleSnapshot $Index $expected.id
    $changes = @(foreach ($item in $actual.files) {
        if (-not $old.ContainsKey($item.path)) { [pscustomobject]@{ path = $item.path; status = 'added' } }
        elseif ($item.sha256 -ine $old[$item.path]) { [pscustomobject]@{ path = $item.path; status = 'changed' } }
        [void]$old.Remove($item.path)
    }
    foreach ($missing in $old.Keys) { [pscustomobject]@{ path = $missing; status = 'removed' } })
    [pscustomobject]@{
        ok = $changes.Count -eq 0; id = $actual.id; fileCount = $actual.files.Count
        entrySha256 = ($actual.files | Where-Object path -CEQ 'SKILL.md').sha256
        changes = $changes
    }
}

function Add-RouteMatchContent {
    param($Index, $Decision)
    $content = if ($Decision.status -ceq 'matched') {
        Read-IndexedSkill -Index $Index -Id $Decision.selected.id -ExpectedSha256 $Decision.selected.sha256
    } else { $null }
    $Decision | Add-Member -NotePropertyName content -NotePropertyValue $content
}

function Invoke-SkillMcp {
    param([IO.StreamWriter]$EvidenceWriter)

    $utf8 = New-Object Text.UTF8Encoding($false)
    # UTF-8 clients may emit a preamble before the first JSON-RPC message.
    $stdin = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Text.Encoding]::UTF8, $false)
    [Console]::OutputEncoding = $utf8
    $readOnly = @{ readOnlyHint = $true; openWorldHint = $false }
    $mcpTools = @(
        @{
            name = 'search_skills'; description = 'Search the configured local Skill Hub by task keywords. Use after a no-match from route_task for reusable work, or first when routing is unavailable. Returns candidate IDs, indexed SHA-256 digests and descriptions.'
            inputSchema = @{ type = 'object'; properties = @{ query = @{ type = 'string'; minLength = 1; maxLength = 512 }; limit = @{ type = 'integer'; minimum = 1; maximum = 10 } }; required = @('query'); additionalProperties = $false }
            annotations = $readOnly
        }
        @{
            name = 'read_skill'; description = 'Read the full SKILL.md for a candidate returned by route_task or search_skills. Use the returned sha256 as expectedSha256 when available.'
            inputSchema = @{ type = 'object'; properties = @{ id = @{ type = 'string'; minLength = 1 }; expectedSha256 = @{ type = 'string'; pattern = '^[a-fA-F0-9]{64}$' } }; required = @('id'); additionalProperties = $false }
            annotations = $readOnly
        }
    )
    if ($script:RoutesPath) {
        $mcpTools += @{
            name = 'route_task'; description = 'Resolve the full task with project rules. Set readMatched to true to return the verified skill content on a unique match. Check candidates when ambiguous.'
            inputSchema = @{ type = 'object'; properties = @{ task = @{ type = 'string'; minLength = 1; maxLength = 4096 }; readMatched = @{ type = 'boolean' } }; required = @('task'); additionalProperties = $false }
            annotations = $readOnly
        }
    }
    $instructions = if ($script:RoutesPath) {
        'Before reusable work call route_task with the complete user task and readMatched=true, before search or native discovery. On a unique match use the verified content. If content was not requested pass selected.id and selected.sha256 to read_skill. If ambiguous use only the returned candidates and their digests. On no-match for reusable work, use search_skills with two or three specific keywords. Exclude all returned excluded IDs from fallback discovery. Pass the chosen candidate ID and available sha256 to read_skill. If no skill applies, complete the task normally.'
    } else {
        'Before reusable work such as meeting notes, release checklists, document work or troubleshooting, use search_skills on this configured library. Use two or three task keywords, pass the chosen ID and available sha256 to read_skill, then apply the skill. Continue normally when no skill matches.'
    }
    while ($null -ne ($line = $stdin.ReadLine())) {
        if (-not $line.Trim()) { continue }
        $response = @{ jsonrpc = '2.0'; id = $null }
        try { $message = ConvertFrom-Json -InputObject $line }
        catch {
            $response.error = @{ code = -32700; message = 'Parse error' }
            [Console]::WriteLine((ConvertTo-Json -InputObject $response -Depth 12 -Compress))
            continue
        }
        if ($null -eq $message.id) { continue }
        $response.id = $message.id
        $evidenceEntry = $null
        $readEvidence = $null
        switch ($message.method) {
            'initialize' {
                $protocol = if ($message.params.protocolVersion -in @('2024-11-05', '2025-03-26', '2025-06-18', '2025-11-25')) { $message.params.protocolVersion } else { '2025-11-25' }
                $response.result = @{
                    protocolVersion = $protocol; serverInfo = @{ name = 'skill-hub'; version = $script:Version }; capabilities = @{ tools = @{} }
                    instructions = $instructions
                }
                $evidenceEntry = @{ event = 'initialize'; version = $script:Version }
            }
            'ping' { $response.result = @{} }
            'tools/list' { $response.result = @{ tools = $mcpTools } }
            'tools/call' {
                try {
                    $arguments = $message.params.arguments
                    if (-not (Test-Path -LiteralPath $script:IndexPath -PathType Leaf)) { throw '索引不存在，请先运行 index。' }
                    $index = Read-IndexSnapshot
                    if (-not $index.root -or [IO.Path]::GetFullPath($index.root).TrimEnd('\') -ine $Root.TrimEnd('\')) {
                        throw '索引根目录与配置不同，请使用正确的 -Root 或重新生成索引。'
                    }
                    switch ($message.params.name) {
                        'search_skills' {
                            if ($arguments.query -isnot [string] -or -not $arguments.query.Trim() -or $arguments.query.Length -gt 512) {
                                throw 'query 必须是 1 到 512 字符的检索词。'
                            }
                            $limit = if ($null -ne $arguments.limit) { [Math]::Max(1, [Math]::Min(10, [int]$arguments.limit)) } else { 5 }
                            $found = Invoke-Find -Terms @($arguments.query) -Limit $limit -SearchIndex $index -ReturnObject
                            $candidates = @($found.skills | ForEach-Object {
                                $id = if ($_.dir) { $_.dir } else { '.' }
                                @{ id = $id; name = $_.name; description = $_.description; sha256 = $_.hash }
                            })
                            $body = ConvertTo-Json -InputObject @{ skills = $candidates } -Depth 5 -Compress
                            if ($EvidenceWriter) {
                                $evidenceEntry = @{ event = 'search_skills'; outcome = 'ok'; candidateCount = $candidates.Count; candidates = @(
                                    $candidates | ForEach-Object { @{ id = $_.id; sha256 = $_.sha256 } }
                                ) }
                            }
                        }
                        'read_skill' {
                            if ($arguments.id -isnot [string] -or -not $arguments.id) { throw '请提供检索返回的技能 id。' }
                            if ($null -ne $arguments.expectedSha256 -and ($arguments.expectedSha256 -isnot [string] -or
                                $arguments.expectedSha256 -notmatch '^[a-f0-9]{64}$')) { throw 'expectedSha256 must be a SHA-256 hex digest.' }
                            $body = Read-IndexedSkill -Index $index -Id $arguments.id -ExpectedSha256 $arguments.expectedSha256
                            $evidenceEntry = @{ event = 'read_skill'; outcome = 'ok'; id = $arguments.id; sha256 = $arguments.expectedSha256 }
                        }
                        'route_task' {
                            if ($arguments.task -isnot [string]) { throw 'Provide a task string.' }
                            if ($arguments.PSObject.Properties['readMatched'] -and $arguments.readMatched -isnot [bool]) {
                                throw 'readMatched must be a boolean.'
                            }
                            $decision = Get-RouteDecision $arguments.task @(Read-RouteRules $index)
                            if ($EvidenceWriter) {
                                $evidenceEntry = @{
                                    event = 'route_task'; outcome = $decision.status
                                    candidates = @($decision.candidates | ForEach-Object { @{ id = $_.id; sha256 = $_.sha256 } })
                                    excludedIds = @($decision.excluded | ForEach-Object { $_.id })
                                }
                            }
                            if ($arguments.readMatched) {
                                if ($EvidenceWriter -and $decision.status -ceq 'matched') {
                                    $readEvidence = @{ event = 'read_skill'; outcome = 'error'; via = 'route_task' }
                                }
                                Add-RouteMatchContent -Index $index -Decision $decision
                                if ($readEvidence) {
                                    $readEvidence.outcome = 'ok'
                                    $readEvidence.id = $decision.selected.id
                                    $readEvidence.sha256 = $decision.selected.sha256
                                }
                            }
                            $body = ConvertTo-Json -InputObject $decision -Depth 8 -Compress
                        }
                        default { throw '未知工具。' }
                    }
                    $response.result = @{ content = @(@{ type = 'text'; text = $body }) }
                } catch {
                    $response.result = @{ isError = $true; content = @(@{ type = 'text'; text = $_.Exception.Message }) }
                    if (-not $readEvidence -and $message.params.name -in @('search_skills', 'route_task', 'read_skill')) {
                        $evidenceEntry = @{ event = $message.params.name; outcome = 'error' }
                    }
                }
            }
            default { $response.error = @{ code = -32601; message = 'Method not found' } }
        }
        if ($EvidenceWriter -and $evidenceEntry) {
            $EvidenceWriter.WriteLine((ConvertTo-Json -InputObject $evidenceEntry -Depth 5 -Compress))
            if ($readEvidence) { $EvidenceWriter.WriteLine((ConvertTo-Json -InputObject $readEvidence -Depth 5 -Compress)) }
        }
        [Console]::WriteLine((ConvertTo-Json -InputObject $response -Depth 12 -Compress))
    }
    $stdin.Dispose()
}

function Test-McpEvidence {
    param([string]$File, [string]$Status, [string]$Id)

    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($File)
    $events = @([IO.File]::ReadAllLines($path, [Text.Encoding]::UTF8) | ForEach-Object { ConvertFrom-Json -InputObject $_ })
    if (-not $events.Count -or $events[0].schema -cne 'skill-hub.mcp-evidence.v1' -or $events[0].event -cne 'start') {
        throw 'Expected a skill-hub.mcp-evidence.v1 recording.'
    }
    $routes = @($events | Where-Object event -CEQ 'route_task')
    $reads = @($events | Where-Object { $_.event -ceq 'read_skill' -and $_.outcome -ceq 'ok' })
    $expectedRoute = if ($Status -ceq 'fallback') { 'no-match' } else { $Status }
    $outcome = $null
    $routeOffset = -1
    $candidates = @()
    if ($routes.Count -eq 1) {
        $outcome = $routes[0].outcome
        $routeOffset = [Array]::IndexOf($events, $routes[0])
        $candidates = $routes[0].candidates
    }

    $result = if ($events.Count -lt 2 -or $events[1].event -cne 'initialize') { 'not-initialized' }
    elseif (@($events | Where-Object event -CEQ 'start').Count -ne 1 -or
        @($events | Where-Object event -CEQ 'initialize').Count -ne 1) { 'multiple-sessions' }
    elseif ($routes.Count -eq 0) { 'not-routed' }
    elseif ($routes.Count -gt 1) { 'multiple-route-calls' }
    elseif (@($events | Where-Object { $_.event -ceq 'search_skills' -and [Array]::IndexOf($events, $_) -lt $routeOffset }).Count) {
        'search-before-route'
    }
    elseif ($outcome -cne $expectedRoute) { 'unexpected-route-outcome' }
    elseif ($candidates -isnot [array] -or ($expectedRoute -ceq 'no-match' -and $candidates.Count) -or
        ($expectedRoute -ceq 'ambiguous' -and $candidates.Count -lt 2) -or
        @($candidates | Where-Object {
            $_.id -isnot [string] -or -not $_.id.Trim() -or $_.sha256 -isnot [string] -or $_.sha256 -notmatch '\A[a-f0-9]{64}\z'
        }).Count -or
        @($candidates.id | Where-Object { $_ } | Select-Object -Unique).Count -ne $candidates.Count) {
        'unexpected-route-candidates'
    }
    elseif ($Status -ceq 'fallback') {
        if ($routes[0].excludedIds -isnot [array]) { 'missing-route-exclusions' }
        elseif ($routes[0].excludedIds -contains $Id) { 'excluded-fallback-skill' }
        elseif (-not $reads.Count) { 'missing-read' }
        elseif ($reads.Count -ne 1 -or $reads[0].id -cne $Id -or
            $reads[0].sha256 -isnot [string] -or $reads[0].sha256 -notmatch '\A[a-f0-9]{64}\z') {
            'unexpected-or-unpinned-read'
        } else {
            $read = $reads[0]
            $readOffset = [Array]::IndexOf($events, $read)
            $pinned = @(for ($i = $routeOffset + 1; $i -lt $readOffset; $i++) {
                $search = $events[$i]
                if ($search.event -ceq 'search_skills' -and $search.outcome -ceq 'ok' -and $search.candidates -is [array]) {
                    $search.candidates | Where-Object { $_.id -ceq $Id -and $_.sha256 -ieq $read.sha256 }
                }
            })
            if ($pinned.Count) { 'verified' } else { 'missing-pinned-search-candidate' }
        }
    }
    elseif ($Status -cne 'matched') {
        if ($reads.Count) { 'unexpected-read' } else { 'verified' }
    } else {
        $candidate = $candidates[0]
        if ($candidates.Count -ne 1 -or $candidate.id -cne $Id) {
            'unexpected-route-candidate'
        } elseif (-not $reads.Count) { 'missing-read' }
        elseif (@($reads | Where-Object {
            $_.id -cne $Id -or $_.sha256 -ine $candidate.sha256 -or [Array]::IndexOf($events, $_) -lt $routeOffset
        }).Count) { 'unexpected-or-unpinned-read' }
        else { 'verified' }
    }
    [pscustomobject]@{ ok = ($result -ceq 'verified'); result = $result; routeOutcome = $outcome; routeCalls = $routes.Count; successfulReads = $reads.Count }
}

# ---------------------------------------------------------------- 入口

function Show-Help {
    Write-Host @"
skill-hub v$script:Version

  skill-hub.ps1 index            扫描技能库，生成 index.json
  skill-hub.ps1 find <关键词>     检索技能与知识库
  skill-hub.ps1 route <完整任务> [-Routes <规则文件>] [-ReadMatch]  判定技能路由，可同时读取唯一命中
  skill-hub.ps1 read <技能 ID> -ExpectedSha256 <哈希>  核对并读取索引内的技能
  skill-hub.ps1 skill-lock <技能 ID>  输出技能及约定资源文件的校验清单
  skill-hub.ps1 skill-check <校验清单>  检查新增、改动和删除的技能资源
  skill-hub.ps1 route-check <用例文件> [-Routes <规则文件>] [-Json]  检验路由结果
  skill-hub.ps1 route-coverage <用例文件> [-Routes <规则文件>] [-Check] [-Json]  检查触发词和排除词的用例覆盖
  skill-hub.ps1 route-review <用例文件> -ProposedRoutes <规则文件> [-Routes <当前规则>] [-Json]  检查规则变更影响
  skill-hub.ps1 list             按分类列出全部技能
  skill-hub.ps1 sync [-All]      装路由器技能到各客户端（-All 才全量镜像）
  skill-hub.ps1 doctor -Project <目录> [-Fix] [-DryRun]  检查并补齐项目联接
  skill-hub.ps1 doctor -Project <目录> -Launch [-Cases <用例文件>] [-SkillLock <清单>] [-Fix] [-Check]  检查启动和资源
  skill-hub.ps1 doctor -Project <目录> -FromIndex <旧索引> [-Fix] [-DryRun]  核对并迁移旧联接
  skill-hub.ps1 doctor -Fix [-DryRun]  修复索引并归档旧备份
  skill-hub.ps1 rollback -Journal <路径> [-Project <目录>] [-DryRun]  撤销指定的修复
  skill-hub.ps1 doctor -Optimize       检查入口、描述和技能检索重叠
  skill-hub.ps1 doctor [技能名]  核对索引、客户端技能及本地文件引用
  skill-hub.ps1 mcp [-Evidence <新文件>]  启动 MCP，可选记录最小验收证据
  skill-hub.ps1 evidence-check <文件> <matched|ambiguous|no-match|fallback> [技能 ID]  核验一次 MCP 验收
  skill-hub.ps1 install -Project <目录> [-DryRun]  连接项目的原生技能并写入启动规则
  skill-hub.ps1 install          把"先检索再动手"的说明写进 DSH/Codex 的 AGENTS.md
  skill-hub.ps1 adopt [-DryRun]  把只在客户端里的技能并入中心库（只复制）

参数
  -Root <路径>      技能库根目录（默认 ~/.skills）
  -Clients <列表>   要同步的客户端（codex,dsh,qoder,workbuddy,claude,agents）
  -Top <n>          find 返回条数
  -InstructionBudgetBytes <n>  项目安装和 -Launch 的 Codex 启动说明字节上限（默认 32768）
  -ShareReport      输出适合分享的只读 -Launch JSON 摘要
  -Json             find/index/route-check/route-review/doctor/rollback 输出 JSON
  -Check            doctor 和 sync 发现故障或冲突时返回退出码 1
  -DryRun           只演练
"@ -ForegroundColor Gray
}

switch ($Command.ToLower()) {
    'index' { Invoke-Index }
    'find' { Invoke-Find }
    'route' {
        $routeIndex = Get-RouteIndex
        $decision = Get-RouteDecision ($Query -join ' ') @(Read-RouteRules $routeIndex)
        if ($ReadMatch) { Add-RouteMatchContent -Index $routeIndex -Decision $decision }
        ConvertTo-Json -InputObject $decision -Depth 8
    }
    'read' {
        if (@($Query).Count -ne 1 -or $ExpectedSha256 -notmatch '\A[a-f0-9]{64}\z') { throw 'Provide one skill ID and -ExpectedSha256.' }
        Read-IndexedSkill -Index (Get-RouteIndex) -Id $Query[0] -ExpectedSha256 $ExpectedSha256
    }
    'skill-lock' {
        if (@($Query).Count -ne 1 -or -not $Query[0].Trim()) { throw 'Provide one indexed skill ID.' }
        $id = $Query[0].Replace('/', '\')
        Get-SkillBundleSnapshot (Get-RouteIndex) $id | ConvertTo-Json -Depth 5
    }
    'skill-check' {
        if (@($Query).Count -ne 1) { throw 'Provide one skill lock file.' }
        $report = Test-SkillBundleLock (Get-RouteIndex) $Query[0]
        ConvertTo-Json -InputObject $report -Depth 5
        if (-not $report.ok) { exit 1 }
    }
    'route-check' {
        if (@($Query).Count -ne 1) { throw 'Provide one routing cases file.' }
        $report = Invoke-RouteCheck @(Read-RouteCases $Query[0]) @(Read-RouteRules (Get-RouteIndex))
        if ($Json) { ConvertTo-Json -InputObject $report -Depth 9 }
        else {
            Write-Host "$($report.passed) passed, $($report.failed) failed"
            $report.cases | Where-Object { -not $_.ok } | ForEach-Object {
                $ids = $_.decision.candidates.id -join ', '
                Write-Bad "$($_.name) expected $($_.expectedStatus) [$($_.expectedIds -join ', ')], got $($_.decision.status) [$ids]"
            }
        }
        if (-not $report.ok) { exit 1 }
    }
    'route-review' {
        if (@($Query).Count -ne 1 -or -not $ProposedRoutes) { throw 'Provide one routing cases file and -ProposedRoutes.' }
        $routeIndex = Get-RouteIndex
        $report = Invoke-RouteReview @(Read-RouteCases $Query[0]) @(Read-RouteRules $routeIndex) @(Read-RouteRules $routeIndex $ProposedRoutes)
        if ($Json) { ConvertTo-Json -InputObject $report -Depth 9 }
        else {
            Write-Host "$($report.casesPassed) cases passed, $($report.casesFailed) failed; $($report.probesChecked) probes, $($report.blocked) blocked"
            foreach ($failure in $report.caseFailures) { Write-Bad "Case failed: $($failure.name)" }
            foreach ($change in $report.changes) {
                $line = "'$($change.probe)' [$($change.before.candidates.id -join ', ')] -> [$($change.after.candidates.id -join ', ')]"
                if ($change.blocked) { Write-Bad "$line ($($change.reasons -join ', '))" }
                elseif ($change.reviewedBy) { Write-Ok "$line [reviewed: $($change.reviewedBy)]" }
                else { Write-Dim $line }
            }
        }
        if (-not $report.ok) { exit 1 }
    }
    'route-coverage' {
        if (@($Query).Count -ne 1) { throw 'Provide one routing cases file.' }
        $rules = @(Read-RouteRules (Get-RouteIndex))
        $checked = Invoke-RouteCheck @(Read-RouteCases $Query[0]) $rules
        $report = Get-RouteCoverage $rules $checked
        if ($Json) { ConvertTo-Json -InputObject $report -Depth 9 }
        else {
            Write-Host "$($report.casePassed) passed, $($report.caseFailed) failed; $($report.skillsWithGaps) skills with coverage gaps"
            foreach ($failure in $report.failedCases) { Write-Bad "Case failed: $($failure.name)" }
            foreach ($entry in $report.skills) {
                Write-Host "  $($entry.id) · $($entry.uniqueCases.Count) unique, $($entry.ambiguousCases.Count) ambiguous, $($entry.vetoCases.Count) excluded"
                if ($entry.unverifiedTriggers.Count) { Write-Dim "Unverified trigger phrases: $($entry.unverifiedTriggers -join ', ')" }
                if ($entry.unverifiedExclusions.Count) { Write-Dim "Unverified exclusions: $($entry.unverifiedExclusions -join ', ')" }
            }
        }
        if (-not $report.ok) { exit 1 }
    }
    'list' { Invoke-List }
    'sync' { Invoke-Sync }
    'doctor' {
        if (($FromIndex -or $Launch) -and -not $Project) { throw '-FromIndex and -Launch require -Project.' }
        if (($Cases -or $SkillLock) -and -not $Launch) { throw '-Cases and -SkillLock require -Project and -Launch.' }
        if ($PSBoundParameters.ContainsKey('InstructionBudgetBytes') -and -not $Launch) { throw '-InstructionBudgetBytes requires -Project and -Launch.' }
        if ($ShareReport) {
            if (-not $Project -or -not $Launch -or $Fix) { throw '-ShareReport requires -Project and -Launch and is read-only.' }
            try { Invoke-ProjectDoctor }
            catch {
                Write-ShareReportFailure 'inspection-error'
                exit 1
            }
        } elseif ($Project) { Invoke-ProjectDoctor } else { Invoke-Doctor }
    }
    'rollback' { Invoke-Rollback }
    'mcp' {
        if (-not $Evidence) { Invoke-SkillMcp; break }
        $file = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Evidence)
        $stream = [IO.File]::Open($file, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
        try {
            $writer = [IO.StreamWriter]::new($stream, [Text.UTF8Encoding]::new($false))
            try {
                $writer.AutoFlush = $true
                $writer.WriteLine('{"schema":"skill-hub.mcp-evidence.v1","event":"start"}')
                Invoke-SkillMcp -EvidenceWriter $writer
            } finally { $writer.Dispose() }
        } finally { $stream.Dispose() }
    }
    'evidence-check' {
        $status = @($Query)[1]
        $needsId = $status -cin @('matched', 'fallback')
        if ($status -cnotin @('matched', 'ambiguous', 'no-match', 'fallback') -or
            ($needsId -and (@($Query).Count -ne 3 -or -not $Query[2].Trim())) -or
            (-not $needsId -and @($Query).Count -ne 2)) {
            throw 'Provide a recording, expected outcome, and a skill ID for matched or fallback.'
        }
        $report = Test-McpEvidence $Query[0] $status $Query[2]
        ConvertTo-Json -InputObject $report -Compress
        if (-not $report.ok) { exit 1 }
    }
    'install' { Invoke-Install }
    'adopt' { Invoke-Adopt }
    default { Show-Help }
}
