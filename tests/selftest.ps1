# skill-hub 自测：在临时目录里造技能库，验证索引、检索、块标量解析、护栏。
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSVersion.Major -lt 6) { Import-Module Microsoft.PowerShell.Utility }
$script:Pass = 0
$script:Fail = 0

$tool = Join-Path (Split-Path -Parent $PSScriptRoot) 'skill-hub.ps1'
if (-not (Test-Path -LiteralPath $tool)) { throw "找不到 skill-hub.ps1: $tool" }

$engine = (Get-Process -Id $PID).Path
$oldProfile = $env:USERPROFILE
$temp = (Get-Item -LiteralPath $env:TEMP).FullName
$work = Join-Path $temp ('skill-hub-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$skills = Join-Path $work 'skills'
$hub = Join-Path $work 'hub'
New-Item -ItemType Directory -Path $skills, $hub -Force | Out-Null
$env:USERPROFILE = $work

function Test-That {
    param([string]$Label, [scriptblock]$Condition)
    try {
        if (& $Condition) { $script:Pass++; Write-Host "  [OK]   $Label" -ForegroundColor Green }
        else { $script:Fail++; Write-Host "  [FAIL] $Label" -ForegroundColor Red }
    } catch { $script:Fail++; Write-Host "  [FAIL] $Label ($($_.Exception.Message))" -ForegroundColor Red }
}

function Invoke-Hub {
    param([string[]]$Arguments)
    $all = $Arguments
    if ($all -notcontains '-Root') { $all += @('-Root', $skills) }
    if ($all -notcontains '-Hub') { $all += @('-Hub', $hub) }
    $ErrorActionPreference = 'Continue'
    $out = & $engine -NoProfile -ExecutionPolicy Bypass -File $tool @all 2>&1
    return @{ Output = ($out -join "`n"); Code = $LASTEXITCODE }
}

function New-Skill {
    param([string]$Category, [string]$Name, [string]$Description, [string]$Body = '# do it')
    $dir = Join-Path (Join-Path $skills $Category) $Name
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $text = "---`nname: $Name`ndescription: $Description`n---`n$Body"
    [System.IO.File]::WriteAllText((Join-Path $dir 'SKILL.md'), $text, (New-Object System.Text.UTF8Encoding($false)))
}

Write-Host "`n=== skill-hub 自测 ===" -ForegroundColor Cyan

try {
    New-Skill -Category '01-办公' -Name 'ppt-master' -Description '生成可编辑的 PPTX 演示文稿'
    New-Skill -Category '02-开发' -Name 'code-review' -Description '审查代码改动，找逻辑错误与遗漏的边界情况'
    New-Skill -Category '02-开发' -Name 'block-scalar' -Description ">2- # 显式缩进和尾部处理`n  多行描述的第一行`n  ---`n  第二行说明"
    New-Skill -Category '_archive' -Name 'old-skill' -Description '应当被排除的存档技能'

    Write-Host "`n1. 索引" -ForegroundColor Cyan
    $r = Invoke-Hub @('index')
    Test-That '索引命令成功' { $r.Code -eq 0 }
    Test-That '索引文件已生成' { Test-Path -LiteralPath (Join-Path $hub 'index.json') }
    $idx = [System.IO.File]::ReadAllText((Join-Path $hub 'index.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    Test-That '收录 3 个技能（排除 _ 开头的存档）' { @($idx.skills).Count -eq 3 }
    Test-That '分类正确识别' { @($idx.skills | Where-Object { $_.category -eq '02-开发' }).Count -eq 2 }

    Write-Host "`n2. 块标量解析" -ForegroundColor Cyan
    Test-That '带 YAML 指示符和缩进分隔线的多行 description 被完整解析' {
        $entry = $idx.skills | Where-Object name -eq 'block-scalar'
        $found = (Invoke-Hub @('find', '第二行说明', '-Json')).Output | ConvertFrom-Json
        $entry.description -ceq '多行描述的第一行 --- 第二行说明' -and $found.skills[0].name -ceq 'block-scalar'
    }

    Write-Host "`n3. 检索" -ForegroundColor Cyan
    $r = Invoke-Hub @('find', 'PPT')
    Test-That '中文关键词能命中' { $r.Output -match 'ppt-master' }
    $r = Invoke-Hub @('find', '代码')
    Test-That '描述里的词能命中' { $r.Output -match 'code-review' }
    $r = Invoke-Hub @('find', '完全不存在的词xyz')
    Test-That '无结果时给出提示而不是报错' { $r.Output -match '没有命中' }
    Test-That '检索结果带 SKILL.md 路径' { (Invoke-Hub @('find', 'PPT')).Output -match 'SKILL\.md' }

    Write-Host "`n4. 输出格式" -ForegroundColor Cyan
    $r = Invoke-Hub @('list')
    Test-That 'list 按分类分组' { $r.Output -match '01-办公' -and $r.Output -match '02-开发' }
    Test-That 'list 不包含存档分类' { $r.Output -notmatch 'old-skill' }
    $r = Invoke-Hub @('index', '-Json')
    Test-That 'index 支持 JSON 输出' { $r.Output -match '"skillCount"' }

    Write-Host "`n5. 护栏" -ForegroundColor Cyan
    $badRoot = Join-Path $work 'nope'
    $r = Invoke-Hub @('index', '-Root', $badRoot)
    Test-That '根目录不存在时返回非零退出码' { $r.Code -ne 0 -and $r.Output -match '不存在' }
    $r = Invoke-Hub @('doctor')
    Test-That 'doctor 能跑' { $r.Output -match '体检' }

    Write-Host "`n6. 技能库体检" -ForegroundColor Cyan
    $longDesc = '此测试描述用于验证技能库体检，包括同名副本、链接、索引和文件引用等检查。这个技能仅供测试。'
    $body = @'
[存在的文件](references/good%20file.md#heading)
[遗失的文档](references/missing(((v2))).md)
运行 `scripts/missing.ps1`。
命令示例 `scripts/run.ps1 --output ./example.md`。
[在线链接](https://example.com/never.md)
```md
[示例](references/example.md)
```
[文件名含括号](references/guide(v2).md)
[转义后的括号](references/guide\(v2\).md)
'@
    New-Skill -Category '03-体检' -Name 'doctor-example' -Description $longDesc -Body $body
    New-Skill -Category '03-体检' -Name 'stale-example' -Description $longDesc
    $canonical = Join-Path $skills '03-体检\doctor-example'
    $refs = Join-Path $canonical 'references'
    New-Item -ItemType Directory -Path $refs | Out-Null
    New-Item -ItemType File -Path (Join-Path $refs 'good file.md') | Out-Null
    New-Item -ItemType File -Path (Join-Path $refs 'guide(v2).md') | Out-Null
    $r = Invoke-Hub @('index')
    Test-That '体检夹具已进入索引' { $r.Code -eq 0 }
    Remove-Item -LiteralPath (Join-Path $skills '03-体检\stale-example\SKILL.md')

    $fixtureTool = Join-Path $work 'skill-hub.ps1'
    Copy-Item -LiteralPath $tool -Destination $fixtureTool
    $clientA = Join-Path $work 'client-a'
    $clientB = Join-Path $work 'client-b'
    $different = Join-Path $clientB '.system\renamed-copy'
    $unusedTarget = Join-Path $work 'unused-target'
    New-Item -ItemType Directory -Path $clientA, $different, $unusedTarget -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $different 'SKILL.md') -Encoding UTF8 -Value @('---', 'name: doctor-example', "description: $longDesc", '---', 'different body')
    $alias = Join-Path $clientA 'installed-alias'
    $broken = Join-Path $clientA 'broken-example'
    try {
        New-Item -ItemType Junction -Path $alias -Target $canonical | Out-Null
        New-Item -ItemType Junction -Path $broken -Target $unusedTarget | Out-Null
        [IO.Directory]::Delete($unusedTarget)
        $config = @{ skillsRoot = $skills; hubDir = $hub; clients = @{ 'test-a' = $clientA; 'test-b' = $clientB } }
        $config | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $work 'skill-hub.config.json') -Encoding UTF8

        $report = & $fixtureTool doctor -Json | ConvertFrom-Json
        Test-That '默认扫描自定义客户端和嵌套技能' { $report.clients.'test-a'.count -eq 2 -and $report.clients.'test-b'.count -eq 1 }
        Test-That '目录链接显示真实来源，和中心库归到同一份' {
            $installed = $report.entries | Where-Object owner -eq 'test-a' | Where-Object name -eq 'doctor-example'
            $conflict = $report.issues | Where-Object code -eq 'same-name'
            $installed.source -eq (Join-Path $canonical 'SKILL.md') -and
                @($conflict).Count -eq 1 -and @($conflict.path).Count -eq 2 -and $conflict.detail -eq 'SKILL.md 内容不同'
        }
        Test-That '失效目录链接和索引文件均被检出' {
            @($report.issues | Where-Object { $_.code -eq 'broken-link' -and $_.name -eq 'broken-example' }).Count -eq 1 -and
                @($report.issues | Where-Object { $_.code -eq 'missing-index-entry' -and $_.name -eq 'stale-example' }).Count -eq 1
        }
        Test-That '识别真实的缺失引用，跳过已有文件、URL、命令与代码示例' {
            $references = @($report.issues | Where-Object code -eq 'missing-reference')
            $references.Count -eq 2 -and
                @($references | Where-Object { $_.detail -eq 'references/missing(((v2))).md' -and $_.line -eq 6 }).Count -eq 1 -and
                @($references | Where-Object { $_.detail -eq 'scripts/missing.ps1' -and $_.line -eq 7 }).Count -eq 1
        }
        $filtered = & $fixtureTool doctor 'doctor-example' -Clients 'test-a' -Json | ConvertFrom-Json
        Test-That '按技能和客户端筛选时只显示匹配位置' {
            @($filtered.entries).Count -eq 2 -and @($filtered.issues | Where-Object code -eq 'same-name').Count -eq 0 -and
                $null -eq $filtered.clients.'test-b'
        }

        $backup = Join-Path $clientA 'installed-alias.bak-20261121'
        $mismatch = Join-Path $clientA 'broken-example.bak-20261121'
        New-Item -ItemType Directory -Path $backup, $mismatch | Out-Null
        Copy-Item -LiteralPath (Join-Path $different 'SKILL.md') -Destination $backup
        Copy-Item -LiteralPath (Join-Path $different 'SKILL.md') -Destination $mismatch
        $payload = Join-Path $backup 'preserve.txt'
        Set-Content -LiteralPath $payload -Value 'backup payload'

        $preview = & $fixtureTool doctor -Fix -DryRun -Json | ConvertFrom-Json
        $planned = $preview.repairs[0]
        Test-That '修复预览只选择有同名正式入口的备份，保留原位置' {
            @($preview.repairs).Count -eq 1 -and $planned.status -eq 'planned' -and $planned.from -eq $backup -and
                (Test-Path -LiteralPath $payload) -and -not (Test-Path -LiteralPath $planned.to)
        }
        $applied = & $fixtureTool doctor -Fix -Json | ConvertFrom-Json
        Test-That '修复归档完整目录并重新体检，保留正式入口和未匹配备份' {
            @($applied.repairs).Count -eq 1 -and $applied.repairs[0].status -eq 'archived' -and
                -not (Test-Path -LiteralPath $backup) -and (Test-Path -LiteralPath $mismatch) -and
                (Test-Path -LiteralPath (Join-Path $alias 'SKILL.md')) -and
                (Get-Content -LiteralPath (Join-Path $planned.to 'preserve.txt')) -eq 'backup payload' -and
                @($applied.entries | Where-Object { $_.path -like '*installed-alias.bak*' }).Count -eq 0
        }
        $again = & $fixtureTool doctor -Fix -Json | ConvertFrom-Json
        Test-That '重复修复不会再次移动已归档的备份' { @($again.repairs).Count -eq 0 }

        $samePrefix = '面向需要检查中文技能检索结果的开发者，核对触发场景和交付内容，保存对比记录后再继续执行维护流程与结果验证。'
        $bigBody = (@('do a thing') * 501) -join "`n"
        New-Skill -Category '03-体检' -Name 'route-example-a' -Description ($samePrefix + '适用于本地任务。') -Body $bigBody
        New-Skill -Category '03-体检' -Name 'route-example-b' -Description ($samePrefix + '适用于远程任务。')
        New-Skill -Category '03-体检' -Name 'long-description' -Description ('Long ' * 230)
        Add-Content -LiteralPath (Join-Path $canonical 'SKILL.md') -Encoding UTF8 -Value 'Live change.'
        $indexFile = Join-Path $hub 'index.json'
        $oldHash = (Get-FileHash -LiteralPath $indexFile).Hash
        $preview = & $fixtureTool doctor -Fix -Optimize -DryRun -Json | ConvertFrom-Json
        Test-That '预览识别新增和修改的入口，保留旧索引' {
            $preview.indexRepair.status -eq 'planned' -and $oldHash -eq (Get-FileHash -LiteralPath $indexFile).Hash -and
                @($preview.issues | Where-Object code -eq 'unindexed-skill').Count -eq 3 -and
                @($preview.issues | Where-Object { $_.code -eq 'changed-index-entry' -and $_.name -eq 'doctor-example' }).Count -eq 1
        }
        $optimized = & $fixtureTool doctor -Fix -Optimize -Json | ConvertFrom-Json
        Test-That '索引修复保留原文件并让检索找到新增技能' {
            $found = & $fixtureTool find '远程任务' -Json | ConvertFrom-Json
            $optimized.indexRepair.status -eq 'rebuilt' -and
                (Get-FileHash -LiteralPath $optimized.indexRepair.backup).Hash -eq $oldHash -and
                @($found.skills | Where-Object name -eq 'route-example-b').Count -eq 1
        }
        Test-That '优化指出长入口、长描述以及具体的路由重叠' {
            @($optimized.issues | Where-Object { $_.code -eq 'long-skill' -and $_.name -eq 'route-example-a' }).Count -eq 1 -and
                @($optimized.issues | Where-Object { $_.code -eq 'long-description' -and $_.name -eq 'long-description' }).Count -eq 1 -and
                @($optimized.issues | Where-Object { $_.code -eq 'overlapping-descriptions' -and $_.name -eq 'route-example-a / route-example-b' }).Count -eq 1
        }
        $freshHub = Join-Path $work 'fresh-hub'
        $config.hubDir = $freshHub
        $config | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $work 'skill-hub.config.json') -Encoding UTF8
        $fresh = & $fixtureTool doctor -Fix -Json | ConvertFrom-Json
        Test-That '缺少索引时可从磁盘重新生成' {
            $fresh.indexRepair.status -eq 'rebuilt' -and -not $fresh.indexRepair.backup -and
                (Test-Path -LiteralPath (Join-Path $freshHub 'index.json'))
        }
        $freshIndex = Join-Path $freshHub 'index.json'
        Set-Content -LiteralPath $freshIndex -Encoding UTF8 -Value '{invalid json'
        $brokenHash = (Get-FileHash -LiteralPath $freshIndex).Hash
        $invalid = & $fixtureTool doctor -Fix -DryRun -Json | ConvertFrom-Json
        $recovered = & $fixtureTool doctor -Fix -Json | ConvertFrom-Json
        Test-That '损坏索引可预览和重建，保留损坏原件' {
            $invalid.indexRepair.status -eq 'planned' -and $invalid.issues.code -contains 'invalid-index' -and
                $recovered.indexRepair.status -eq 'rebuilt' -and $recovered.indexedCount -eq $fresh.indexedCount -and
                (Get-FileHash -LiteralPath $recovered.indexRepair.backup).Hash -eq $brokenHash
        }

    } finally {
        foreach ($junction in @($alias, $broken)) {
            if ($junction -in @(Get-ChildItem -LiteralPath $clientA -Force | Select-Object -ExpandProperty FullName)) {
                [IO.Directory]::Delete($junction)
            }
        }
    }
}
finally {
    $env:USERPROFILE = $oldProfile
    $item = Get-Item -LiteralPath $work -Force
    if ($item.Parent.FullName -eq $temp -and $item.Name -like 'skill-hub-test-*' -and
        -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "`n=== 结果 ===" -ForegroundColor Cyan
Write-Host ("  通过 {0} · 失败 {1}" -f $script:Pass, $script:Fail) -ForegroundColor $(if ($script:Fail -eq 0) { 'Green' } else { 'Red' })
if ($script:Fail -gt 0) { exit 1 }
exit 0
