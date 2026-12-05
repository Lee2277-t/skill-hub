param([Parameter(Mandatory)][string]$PreviousScript)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSVersion.Major -lt 6) { Import-Module Microsoft.PowerShell.Utility }
$previous = (Resolve-Path -LiteralPath $PreviousScript).Path
$release = Split-Path -Parent $PSScriptRoot
$engine = (Get-Process -Id $PID).Path
$temp = (Get-Item -LiteralPath $env:TEMP).FullName
$work = Join-Path $temp ('skill-hub-upgrade-中文 &' + [guid]::NewGuid().ToString('N'))
$project = Join-Path $work 'Team Project'
$old = Join-Path $work 'Previous package'
$new = Join-Path $work 'New package'
$links = Join-Path $project '.agents/skills'
$guide = Join-Path $project 'AGENTS.override.md'
$baseGuide = Join-Path $project 'AGENTS.md'
$utf8 = New-Object Text.UTF8Encoding($true)
$script:Checks = 0

function Run-Hub {
    param([string]$Script, [string[]]$Arguments, [int]$Code = 0)
    $ErrorActionPreference = 'Continue'
    $output = & $engine -NoProfile -ExecutionPolicy Bypass -File $Script @Arguments 2>&1
    if ($LASTEXITCODE -ne $Code) { throw ("Expected exit $Code for $Arguments, got $LASTEXITCODE." + "`n" + ($output -join "`n")) }
    $output -join "`n"
}

function Assert-Upgrade {
    param([string]$Name, [bool]$Pass)
    if (-not $Pass) { throw "[FAIL] $Name" }
    $script:Checks++
    Write-Host "[OK] $Name"
}

try {
    foreach ($path in @($old, $new, $links)) { [IO.Directory]::CreateDirectory($path) | Out-Null }
    $oldTool = Join-Path $old 'skill-hub.ps1'
    $newTool = Join-Path $new 'skill-hub.ps1'
    Copy-Item -LiteralPath $previous -Destination $oldTool
    Copy-Item -LiteralPath (Join-Path $release 'skill-hub.ps1') -Destination $newTool
    foreach ($package in @($old, $new)) {
        Copy-Item -LiteralPath (Join-Path $release 'examples') -Destination $package -Recurse
        Copy-Item -LiteralPath (Join-Path $package 'examples/skill-hub.demo.json') -Destination (Join-Path $package 'skill-hub.config.json')
    }
    [IO.File]::WriteAllText($baseGuide, 'Team base file', $utf8)
    [IO.File]::WriteAllText($guide, "Team override before the block`r`n", $utf8)
    $foreign = Join-Path $work 'Independent skill'
    $unrelated = Join-Path $links 'release-announcement'
    $personal = Join-Path $links 'team-local'
    foreach ($dir in @($foreign, $personal)) {
        [IO.Directory]::CreateDirectory($dir) | Out-Null
        [IO.File]::WriteAllText((Join-Path $dir 'SKILL.md'), 'Team owned', $utf8)
    }
    [void](New-Item -ItemType Junction -Path $unrelated -Target $foreign)
    Run-Hub $oldTool @('index') | Out-Null
    Run-Hub $oldTool @('install', '-Project', $project) | Out-Null
    [IO.File]::AppendAllText($guide, "Team note after the block`r`n", [Text.Encoding]::UTF8)

    Run-Hub $newTool @('index') | Out-Null
    $oldIndex = Join-Path $old '.demo/index/index.json'
    $newIndex = Join-Path $new '.demo/index/index.json'
    $oldMeeting = Join-Path $old 'examples\skills\协作\meeting-actions'
    $oldRelease = Join-Path $old 'examples\skills\发布\release-checklist'
    [IO.Directory]::Move($oldRelease, "$oldRelease.retired")
    $meetingLink = Join-Path $links 'meeting-actions'
    $releaseLink = Join-Path $links 'release-checklist'
    $hashes = (Get-FileHash -LiteralPath @($guide, $baseGuide, $oldIndex, $newIndex)).Hash -join ','
    $prior = Run-Hub $oldTool @('doctor', '-Project', $project, '-Root', (Join-Path $new 'examples/skills'), '-Hub', (Split-Path -Parent $newIndex), '-Check', '-Json') 1 | ConvertFrom-Json
    Assert-Upgrade 'The previous release reproduced a foreign target and a broken retired target' (
        ($prior.links | Where-Object name -eq 'meeting-actions').status -eq 'conflict' -and
        ($prior.links | Where-Object name -eq 'release-checklist').status -eq 'broken-link')

    $migrate = @('doctor', '-Project', $project, '-FromIndex', $oldIndex, '-Fix', '-Json')
    $preview = Run-Hub $newTool ($migrate + '-DryRun') | ConvertFrom-Json
    Assert-Upgrade 'Preview recognizes only the old index links and writes no journal or files' (
        @($preview.links | Where-Object action -eq 'planned-move').Count -eq 2 -and -not $preview.journal -and
        (Get-Item -LiteralPath $meetingLink -Force).Target -contains $oldMeeting -and
        $hashes -ceq ((Get-FileHash -LiteralPath @($guide, $baseGuide, $oldIndex, $newIndex)).Hash -join ','))

    $applied = Run-Hub $newTool $migrate | ConvertFrom-Json
    $records = @(Get-Content -LiteralPath $applied.journal -Encoding utf8 | ForEach-Object { ConvertFrom-Json -InputObject $_ })
    Assert-Upgrade 'Both usable and broken old junctions move to the new indexed targets' (
        @($applied.links | Where-Object action -eq 'relocated').Count -eq 2 -and $records.Count -eq 2 -and
        [IO.File]::ReadAllText((Join-Path $releaseLink 'SKILL.md')).Contains('[DEMO-RELEASE]') -and
        (Get-Item -LiteralPath $releaseLink -Force).Target -contains (Join-Path $new 'examples\skills\发布\release-checklist'))

    $again = Run-Hub $newTool $migrate | ConvertFrom-Json
    Assert-Upgrade 'Reapplying makes no changes and preserves foreign junctions and team skills' (
        -not $again.journal -and (Get-Item -LiteralPath $unrelated -Force).Target -contains $foreign -and
        [IO.File]::ReadAllText((Join-Path $personal 'SKILL.md')) -ceq 'Team owned')

    $cases = Join-Path $new 'examples/routing-cases.demo.json'
    $startup = Run-Hub $newTool @('doctor', '-Project', $project, '-Launch', '-Cases', $cases, '-Fix', '-Json') | ConvertFrom-Json
    $rules = [IO.File]::ReadAllText($guide)
    $routeCommand = ($rules -split '\r?\n' | Where-Object { $_ -like 'powershell.exe* route *' }) -replace '完整任务', '整理会后待办'
    $decision = & ([scriptblock]::Create($routeCommand)) | ConvertFrom-Json
    Assert-Upgrade 'Refreshing the launch instructions preserves the override, reports conflicts and routes through the new package' (
        $startup.launch.action -eq 'updated' -and $startup.launch.status -eq 'current' -and
        $startup.index.status -eq 'ready' -and $startup.launch.caseCheck.passed -eq 10 -and -not $startup.ready -and
        ($startup.links | Where-Object name -eq 'release-announcement').status -eq 'conflict' -and
        $rules.StartsWith("Team override before the block`r`n") -and $rules.EndsWith("Team note after the block`r`n") -and
        [IO.File]::ReadAllBytes($guide)[0] -eq 239 -and $rules.Contains($newTool) -and -not $rules.Contains($oldTool) -and
        [IO.File]::ReadAllText($baseGuide) -ceq 'Team base file' -and $decision.selected.id -ceq '协作\meeting-actions')

    $rollback = @('rollback', '-Project', $project, '-Journal', $applied.journal, '-Json')
    $planned = Run-Hub $newTool ($rollback + '-DryRun') | ConvertFrom-Json
    Assert-Upgrade 'Rollback preview leaves both migrated links in place' (
        @($planned.outcomes | Where-Object status -eq 'planned').Count -eq 2 -and
        [IO.File]::ReadAllText((Join-Path $releaseLink 'SKILL.md')).Contains('[DEMO-RELEASE]'))
    $fullRollback = Run-Hub $newTool $rollback | ConvertFrom-Json
    $repeatRollback = Run-Hub $newTool $rollback | ConvertFrom-Json
    Assert-Upgrade 'Rollback restores both targets and can safely be repeated' (
        @($fullRollback.outcomes | Where-Object status -eq 'restored').Count -eq 2 -and
        @($repeatRollback.outcomes | Where-Object status -eq 'skipped').Count -eq 2 -and
        (Get-Item -LiteralPath $meetingLink -Force).Target -contains $oldMeeting -and
        (Get-Item -LiteralPath $releaseLink -Force).Target -contains $oldRelease)
    $reapplied = Run-Hub $newTool $migrate | ConvertFrom-Json
    $rollback = @('rollback', '-Project', $project, '-Journal', $reapplied.journal, '-Json')
    [IO.Directory]::Delete($meetingLink, $false)
    [IO.Directory]::CreateDirectory($meetingLink) | Out-Null
    [IO.File]::WriteAllText((Join-Path $meetingLink 'SKILL.md'), 'New team replacement', $utf8)
    [IO.Directory]::Delete($releaseLink, $false)
    $rolled = Run-Hub $newTool $rollback | ConvertFrom-Json
    Assert-Upgrade 'Rollback can restore a broken old junction at an empty slot and skips user changes' (
        ($rolled.outcomes | Where-Object path -eq $releaseLink).status -eq 'restored' -and
        ($rolled.outcomes | Where-Object path -eq $meetingLink).status -eq 'skipped' -and
        (Get-Item -LiteralPath $releaseLink -Force).Target -contains $oldRelease -and
        [IO.File]::ReadAllText((Join-Path $meetingLink 'SKILL.md')) -ceq 'New team replacement')
    Write-Host "Passed $script:Checks upgrade checks."
} finally {
    $item = Get-Item -LiteralPath $work -Force -ErrorAction SilentlyContinue
    if ($item -and $item.Parent.FullName -eq $temp -and $item.Name -like 'skill-hub-upgrade-*' -and
        -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        foreach ($dir in @($links, (Split-Path -Parent $links))) {
            if (Test-Path -LiteralPath $dir -PathType Container) {
                foreach ($junction in (Get-ChildItem -LiteralPath $dir -Force | Where-Object LinkType -eq 'Junction')) {
                    [IO.Directory]::Delete($junction.FullName, $false)
                }
            }
        }
        Remove-Item -LiteralPath $item.FullName -Recurse -Force
    }
}
