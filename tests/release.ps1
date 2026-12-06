$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSVersion.Major -lt 6) { Import-Module Microsoft.PowerShell.Utility }
$release = Split-Path -Parent $PSScriptRoot
$engine = (Get-Process -Id $PID).Path
$temp = (Get-Item -LiteralPath $env:TEMP).FullName
$work = Join-Path $temp ('skill-hub-release-中文 空格-' + [guid]::NewGuid().ToString('N'))
$checks = 0

function Assert-Test {
    param([string]$Name, [bool]$Passed)
    if (-not $Passed) { throw "[FAIL] $Name" }
    $script:checks++
    Write-Host "[OK] $Name"
}

function Run-Hub {
    param([string[]]$Arguments, [int]$ExitCode = 0)
    $ErrorActionPreference = 'Continue'
    $result = & $engine -NoProfile -ExecutionPolicy Bypass -File $tool @Arguments 2>&1
    if ($LASTEXITCODE -ne $ExitCode) { throw "Unexpected exit code $LASTEXITCODE for $Arguments`n$result" }
    $result -join "`n"
}

function Write-Text {
    param([string]$Path, [string]$Content)
    [IO.Directory]::CreateDirectory((Split-Path -Parent $Path)) | Out-Null
    [IO.File]::WriteAllText($Path, $Content, (New-Object Text.UTF8Encoding($false)))
}

try {
    New-Item -ItemType Directory -Path $work | Out-Null
    Copy-Item -LiteralPath (Join-Path $release 'skill-hub.ps1') -Destination $work
    Copy-Item -LiteralPath (Join-Path $release 'examples') -Destination $work -Recurse
    $tool = Join-Path $work 'skill-hub.ps1'
    $configPath = Join-Path $work 'skill-hub.config.json'
    $indexPath = Join-Path $work '.demo\index\index.json'
    $codexFile = Join-Path $work '.demo\codex\AGENTS.md'
    $override = Join-Path $work '.demo\codex\AGENTS.override.md'
    $dshFile = Join-Path $work '.demo\dsh\AGENTS.md'
    $clientRoot = Join-Path $work '.demo\codex\skills'
    $archiveRoot = Join-Path $work '.demo\codex\skill-hub-backups-skills'
    Copy-Item -LiteralPath (Join-Path $work 'examples\skill-hub.demo.json') -Destination $configPath

    $demoScript = Join-Path $work 'examples/setup-demo.ps1'
    $isolated = Join-Path $work 'new demo 项目'
    $previousConfig = (Get-FileHash -LiteralPath $configPath).Hash
    $demo = & $engine -NoProfile -ExecutionPolicy Bypass -File $demoScript -Destination $isolated | ConvertFrom-Json
    try {
        Assert-Test 'One-command demo checks a fresh project and leaves its source installation alone' (
            $LASTEXITCODE -eq 0 -and $demo.ready -and $demo.linked -eq 3 -and $demo.casesPassed -eq 10 -and
            $demo.sampleSkill -ceq '协作\meeting-actions' -and
            -not (Test-Path -LiteralPath $indexPath) -and (Get-FileHash -LiteralPath $configPath).Hash -ceq $previousConfig)
        $demoConfig = Join-Path $isolated 'skill-hub.config.json'
        $beforeDemo = (Get-FileHash -LiteralPath $demoConfig).Hash
        $ErrorActionPreference = 'Continue'
        try { & $engine -NoProfile -ExecutionPolicy Bypass -File $demoScript -Destination $isolated 2>&1 | Out-Null }
        finally { $ErrorActionPreference = 'Stop' }
        Assert-Test 'Demo setup rejects an occupied destination without changing its existing configuration' (
            $LASTEXITCODE -eq 1 -and (Get-FileHash -LiteralPath $demoConfig).Hash -ceq $beforeDemo)
    } finally {
        $trialLinks = Join-Path $isolated 'sample project/.agents/skills'
        if (Test-Path -LiteralPath $trialLinks -PathType Container) {
            foreach ($junction in (Get-ChildItem -LiteralPath $trialLinks -Directory | Where-Object LinkType -eq 'Junction')) {
                [IO.Directory]::Delete($junction.FullName, $false)
            }
        }
    }

    Run-Hub @('index') | Out-Null
    $before = (Get-FileHash -LiteralPath $indexPath).Hash
    $index = Get-Content -LiteralPath $indexPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-Test 'Clean start resolves relative paths from the script directory' ($index.skillCount -eq 3)
    $index | Add-Member -NotePropertyName fixtureOldSnapshot -NotePropertyValue $true
    [IO.File]::WriteAllText($indexPath, (ConvertTo-Json -InputObject $index -Depth 6))
    $held = [IO.File]::Open($indexPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    $reader = New-Object IO.StreamReader($held, [Text.Encoding]::UTF8)
    try {
        Run-Hub @('index') | Out-Null
        $openSnapshot = ConvertFrom-Json -InputObject ($reader.ReadToEnd())
    } finally { $reader.Dispose() }
    $before = (Get-FileHash -LiteralPath $indexPath).Hash
    $newSnapshot = Get-Content -LiteralPath $indexPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-Test 'An open reader keeps the old complete snapshot during atomic index replacement' (
        $openSnapshot.fixtureOldSnapshot -eq $true -and $openSnapshot.skillCount -eq 3 -and
        -not $newSnapshot.fixtureOldSnapshot -and $newSnapshot.skillCount -eq 3)
    $checkDemo = Run-Hub @('doctor', '-Check', '-Json') | ConvertFrom-Json
    Assert-Test 'Index can replace a populated snapshot and CI allows advisory findings' ($checkDemo.indexedCount -eq 3 -and
        $checkDemo.issues.severity -notcontains 'error' -and -not (Get-ChildItem -LiteralPath (Split-Path -Parent $indexPath) -Filter '*.tmp'))
    Run-Hub @('install', '-DryRun') | Out-Null
    Assert-Test 'Install preview creates neither platform file' (-not (Test-Path -LiteralPath $codexFile) -and -not (Test-Path -LiteralPath $dshFile))
    Write-Text $codexFile "Codex base`r`n"
    Write-Text $override "Personal override`r`n"
    Run-Hub @('install') | Out-Null
    $rule = [IO.File]::ReadAllText($override)
    $dshRule = [IO.File]::ReadAllText($dshFile)
    Assert-Test 'Both sessions receive the command at their effective rule file' ($rule.Contains($tool) -and $dshRule.Contains($tool) -and
        $rule.StartsWith("Personal override`r`n") -and [IO.File]::ReadAllText($codexFile) -ceq "Codex base`r`n")
    $ruleHash = (Get-FileHash -LiteralPath $override).Hash
    Run-Hub @('install') | Out-Null
    Assert-Test 'Installing twice does not change the effective instructions' ((Get-FileHash -LiteralPath $override).Hash -eq $ruleHash)
    $commands = @($dshRule -split '\r?\n' | Where-Object { $_ -like 'powershell.exe*' })
    $decision = & ([scriptblock]::Create($commands[0].Replace('完整任务', '请把会后待办发给负责人。'))) | ConvertFrom-Json
    $readCommand = $commands[1].Replace('技能 ID', $decision.selected.id).Replace('SHA-256', $decision.selected.sha256)
    $guideBody = & ([scriptblock]::Create($readCommand))
    Assert-Test 'Generated terminal commands route and read pinned skill content from a different working directory' (
        $commands.Count -eq 2 -and $commands[0] -match ' route ' -and $commands[1] -match ' read ' -and
        $LASTEXITCODE -eq 0 -and $decision.selected.id -ceq '协作\meeting-actions' -and $decision.content.Contains('[DEMO-MEETING]') -and
        ($guideBody -join "`n").Contains('[DEMO-MEETING]'))
    $ambiguous = Run-Hub @('find', '发布检查', '-Json') | ConvertFrom-Json
    $chosen = Run-Hub @('find', '发布检查 回滚清单 技术变更', '-Json') | ConvertFrom-Json
    $none = Run-Hub @('find', '海水盐分 [?', '-Json') | ConvertFrom-Json
    Assert-Test 'Matching, disambiguation and no-result CLI output are distinct' ($ambiguous.skills.Count -eq 2 -and $chosen.skills[0].name -eq 'release-checklist' -and $none.skills.Count -eq 0)
    $wideSearch = Run-Hub @('find', 'ｍｅｅｔｉｎｇ－ａｃｔｉｏｎｓ', '-Json') | ConvertFrom-Json
    $knowledgeHub = Join-Path $work 'knowledge search fixture'
    Write-Text (Join-Path $knowledgeHub 'index.json') '{"skills":[],"knowledge":[{"id":"notes","desc":"落地发布"},{"id":"落地发布"}]}'
    $knowledgeSearch = Run-Hub @('find', '落地发布', '-Hub', $knowledgeHub, '-Json') | ConvertFrom-Json
    Assert-Test 'Keyword search normalizes width and orders knowledge by actual relevance' (
        $wideSearch.skills.Count -eq 1 -and $wideSearch.skills[0].name -ceq 'meeting-actions' -and
        $knowledgeSearch.knowledge.Count -eq 2 -and $knowledgeSearch.knowledge[0].id -ceq '落地发布')
    $emptyQuery = Run-Hub -Arguments @('find', '-Json') -ExitCode 1 | ConvertFrom-Json
    $searchHub = Join-Path $work 'missing search index'
    $missingSearchIndex = Run-Hub -Arguments @('find', '会议纪要', '-Hub', $searchHub, '-Json') -ExitCode 1 | ConvertFrom-Json
    Write-Text (Join-Path $searchHub 'index.json') '{ malformed search index'
    $invalidSearchIndex = Run-Hub -Arguments @('find', '会议纪要', '-Hub', $searchHub, '-Json') -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'JSON search distinguishes valid empty results from an empty query or an unusable index' (
        -not $none.error -and $none.skills.Count -eq 0 -and $emptyQuery.error -ceq 'empty-query' -and
        $missingSearchIndex.error -ceq 'index-missing' -and $invalidSearchIndex.error -ceq 'index-invalid')

    $skillText = [IO.File]::ReadAllText((Join-Path $work 'examples\skills\协作\meeting-actions\SKILL.md'))
    $backupName = 'meeting-actions.bak-20261129'
    $backup = Join-Path $clientRoot $backupName
    $archived = Join-Path $archiveRoot $backupName
    Write-Text (Join-Path $clientRoot 'meeting-actions\SKILL.md') $skillText
    Write-Text (Join-Path $backup 'SKILL.md') $skillText
    Write-Text (Join-Path $backup 'payload.txt') 'archive me'
    Write-Text (Join-Path $work 'examples\skills\测试\fixture\SKILL.md') "---`nname: fixture`ndescription: Fixture.`n---`n[broken](references/absent.md)`n`n``scripts/possible.ps1``"
    $plan = Run-Hub @('doctor', '-Fix', '-DryRun', '-Json') | ConvertFrom-Json
    Assert-Test 'Fix preview preserves the index and backup directory' ($plan.indexRepair.status -eq 'planned' -and $plan.repairs[0].status -eq 'planned' -and
        -not $plan.journal -and (Get-FileHash -LiteralPath $indexPath).Hash -eq $before -and (Test-Path -LiteralPath $backup))
    Write-Text (Join-Path $archived 'payload.txt') 'existing copy'
    $conflict = Run-Hub @('doctor', '-Fix', '-Json') | ConvertFrom-Json
    Assert-Test 'Fix preserves an occupied destination and classifies findings' ($conflict.repairs[0].status -eq 'destination-exists' -and
        [IO.File]::ReadAllText((Join-Path $archived 'payload.txt')) -eq 'existing copy' -and (Test-Path -LiteralPath $backup) -and
        ($conflict.issues | Where-Object detail -eq 'references/absent.md').severity -eq 'error' -and
        ($conflict.issues | Where-Object detail -eq 'scripts/possible.ps1').severity -eq 'review' -and
        ($conflict.issues | Where-Object code -eq 'short-description').severity -contains 'advice')
    $gate = Run-Hub -Arguments @('doctor', '-Check', '-Json') -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'CI gate reports existing hard errors in machine-readable output' ($gate.issues.severity -contains 'error')
    $conflictUndo = Run-Hub @('rollback', '-Journal', $conflict.journal, '-Json') | ConvertFrom-Json
    Assert-Test 'Index rollback restores original bytes despite a skipped archive' ($conflictUndo.outcomes[0].status -eq 'restored' -and (Get-FileHash -LiteralPath $indexPath).Hash -eq $before)
    [IO.Directory]::Move($archived, (Join-Path $archiveRoot 'prior-copy'))

    $dshRoot = Join-Path $work '.demo\dsh\skills'
    [IO.Directory]::CreateDirectory($dshRoot) | Out-Null
    Write-Text (Join-Path $work '.demo\dsh\skill-hub-backups-skills') 'occupied by file'
    $partial = Run-Hub -Arguments @('doctor', '-Fix', '-Json') -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'A partial failure reports the failed target and journals completed changes' ($partial.indexRepair.status -eq 'rebuilt' -and $partial.repairs.status -contains 'failed' -and
        $partial.repairs.status -contains 'archived' -and (Test-Path -LiteralPath $partial.journal) -and -not (Test-Path -LiteralPath $backup))
    [IO.File]::AppendAllText($partial.journal, '{"kind":')
    $undoPlan = Run-Hub @('rollback', '-Journal', $partial.journal, '-DryRun', '-Json') | ConvertFrom-Json
    Assert-Test 'Rollback preview tolerates an interrupted final journal entry' (@($undoPlan.outcomes | Where-Object status -eq 'planned').Count -eq 2 -and (Test-Path -LiteralPath $archived) -and
        (Get-FileHash -LiteralPath $indexPath).Hash -ne $before)
    $undo = Run-Hub @('rollback', '-Journal', $partial.journal, '-Json') | ConvertFrom-Json
    Assert-Test 'Rollback restores both index and backup payload' (@($undo.outcomes | Where-Object status -eq 'restored').Count -eq 2 -and
        (Get-FileHash -LiteralPath $indexPath).Hash -eq $before -and [IO.File]::ReadAllText((Join-Path $backup 'payload.txt')) -eq 'archive me')
    $again = Run-Hub @('rollback', '-Journal', $partial.journal, '-Json') | ConvertFrom-Json
    Assert-Test 'Repeated rollback does not apply again' (@($again.outcomes | Where-Object status -eq 'skipped').Count -eq 2)

    $malformed = '<!-- SKILL-HUB:BEGIN --> broken'
    Write-Text $override $malformed
    Run-Hub -Arguments @('install') -ExitCode 1 | Out-Null
    Assert-Test 'A malformed marker leaves the user file intact' ([IO.File]::ReadAllText($override) -ceq $malformed)
    [IO.File]::WriteAllBytes($override, [byte[]]@(255, 254, 65, 0))
    $foreignHash = (Get-FileHash -LiteralPath $override).Hash
    Run-Hub -Arguments @('install') -ExitCode 1 | Out-Null
    Assert-Test 'Unsupported encoding leaves the original instructions intact' ((Get-FileHash -LiteralPath $override).Hash -eq $foreignHash)
    $largeProject = Join-Path $work '首次安装长说明'
    $largeGuide = Join-Path $largeProject 'AGENTS.override.md'
    $teamInstructions = '说明' * 6000
    Write-Text $largeGuide $teamInstructions
    $installArgs = @('install', '-Project', $largeProject)
    Run-Hub -Arguments ($installArgs + '-DryRun') -ExitCode 1 | Out-Null
    Run-Hub -Arguments $installArgs -ExitCode 1 | Out-Null
    $preserved = [IO.File]::ReadAllText($largeGuide) -ceq $teamInstructions -and
        -not (Test-Path -LiteralPath (Join-Path $largeProject '.agents'))
    Run-Hub ($installArgs + @('-InstructionBudgetBytes', '65536')) | Out-Null
    $largeLaunch = Run-Hub @('doctor', '-Project', $largeProject, '-Launch', '-InstructionBudgetBytes', '65536', '-Check', '-Json') | ConvertFrom-Json
    Assert-Test 'Initial install checks the Codex budget before writing rules or links and accepts a larger shared limit' (
        $preserved -and $largeLaunch.ready -and $largeLaunch.launch.instructionBudget.blockEndBytes -gt 32768 -and
        [IO.File]::ReadAllText($largeGuide).StartsWith($teamInstructions))
    $nestedRepo = Join-Path $work 'nested instruction fixture'
    [IO.Directory]::CreateDirectory((Join-Path $nestedRepo '.git')) | Out-Null
    $parentGuide = Join-Path $nestedRepo 'AGENTS.override.md'
    Write-Text (Join-Path $nestedRepo 'AGENTS.md') $teamInstructions
    Write-Text $parentGuide $teamInstructions
    $nestedProject = Join-Path $nestedRepo 'service'
    [IO.Directory]::CreateDirectory($nestedProject) | Out-Null
    Run-Hub -Arguments @('install', '-Project', $nestedProject) -ExitCode 1 | Out-Null
    $nestedPreserved = @(Get-ChildItem -LiteralPath $nestedProject -Force).Count -eq 0
    Run-Hub @('install', '-Project', $nestedProject, '-InstructionBudgetBytes', '65536') | Out-Null
    $nestedArgs = @('doctor', '-Project', $nestedProject, '-Launch', '-Check', '-Json')
    $nestedLimit = Run-Hub -Arguments $nestedArgs -ExitCode 1 | ConvertFrom-Json
    Write-Text $parentGuide ''
    $emptyParent = Run-Hub $nestedArgs | ConvertFrom-Json
    Assert-Test 'Ancestor instructions share the project budget and an empty ancestor override suppresses its base file' (
        $nestedPreserved -and $nestedLimit.launch.instructionBudget.blockEndBytes -lt 32768 -and
        $nestedLimit.launch.instructionBudget.ancestorBytes -eq 36000 -and -not $nestedLimit.ready -and
        $emptyParent.ready -and $emptyParent.launch.instructionBudget.ancestorBytes -eq 0 -and
        $emptyParent.launch.dshDiscovery.usesAncestor -and $emptyParent.launch.dshDiscovery.root -ceq $nestedRepo)
    $launchProject = Join-Path $work '启动验收项目'
    [IO.Directory]::CreateDirectory($launchProject) | Out-Null
    $otherLibrary = Join-Path $work 'another library'
    [IO.Directory]::CreateDirectory($otherLibrary) | Out-Null
    $badInstall = Run-Hub -Arguments @('install', '-Project', $launchProject, '-Root', $otherLibrary) -ExitCode 1
    $badRepair = Run-Hub -Arguments @('doctor', '-Project', $launchProject, '-Root', $otherLibrary, '-Fix', '-Check') -ExitCode 1
    Assert-Test 'Project install and repair refuse an index from a different library before writing links or instructions' (
        $badInstall -match 'different skill root' -and $badRepair -match 'different skill root' -and
        @(Get-ChildItem -LiteralPath $launchProject -Force).Count -eq 0)
    $brokenRoutes = Join-Path $work 'malformed first install routes.json'
    Write-Text $brokenRoutes '{ malformed route fixture'
    Run-Hub -Arguments @('install', '-Project', $launchProject, '-Routes', $brokenRoutes) -ExitCode 1 | Out-Null
    $blockedInstallRepair = Run-Hub -Arguments @('doctor', '-Project', $launchProject, '-Launch', '-Fix', '-Routes', $brokenRoutes, '-Json') -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'Invalid routes prevent project install and launch repair from writing files or junctions' (
        $blockedInstallRepair.launch.routing.status -eq 'invalid-rules' -and -not $blockedInstallRepair.ready -and
        @(Get-ChildItem -LiteralPath $launchProject -Force).Count -eq 0)
    Run-Hub @('install', '-Project', $launchProject) | Out-Null
    $launchBase = Join-Path $launchProject 'AGENTS.md'
    $launchOverride = Join-Path $launchProject 'AGENTS.override.md'
    $baseHash = (Get-FileHash -LiteralPath $launchBase).Hash
    $launchArgs = @('doctor', '-Project', $launchProject, '-Launch', '-Json')
    $dshEntry = Join-Path $launchProject '.dsh/skills/renamed-entry.md'
    Write-Text $dshEntry (@('---', 'name: meeting-actions', 'description: Existing DSH team workflow.', '---', 'Team body.') -join [Environment]::NewLine)
    $sharedDshSource = Run-Hub ($launchArgs + '-Check') | ConvertFrom-Json
    $sharedDshSummary = Run-Hub @('doctor', '-Project', $launchProject, '-Launch', '-ShareReport', '-Check')
    $dshSummary = $sharedDshSummary | ConvertFrom-Json
    Assert-Test 'Project launch detects a higher-priority DSH entry by its declared name without exposing it in a shared summary' (
        $sharedDshSource.ready -and $sharedDshSource.launch.dshDiscovery.overrides.Count -eq 1 -and
        $sharedDshSource.launch.dshDiscovery.overrides[0].dshEntry -ceq $dshEntry -and
        $sharedDshSource.launch.dshDiscovery.overrides[0].name -ceq 'meeting-actions' -and
        $dshSummary.dshDiscovery.overrides -eq 1 -and $sharedDshSummary -notmatch 'renamed-entry|meeting-actions' -and
        [IO.File]::ReadAllText($dshEntry).Contains('Team body.'))
    Remove-Item -LiteralPath $dshEntry
    Write-Text $launchOverride ' '
    $blankOverride = Run-Hub -Arguments ($launchArgs + '-Check') -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'Whitespace in a project override still shadows the already installed base guide' (
        $blankOverride.launch.path -ceq $launchOverride -and $blankOverride.launch.status -eq 'missing-block' -and
        [IO.File]::ReadAllText($launchOverride) -ceq ' ' -and (Get-FileHash -LiteralPath $launchBase).Hash -ceq $baseHash)
    $badHub = Join-Path $work 'invalid index fixture'
    $absentIndex = Run-Hub -Arguments ($launchArgs + @('-Hub', $badHub, '-Fix', '-Check')) -ExitCode 1 | ConvertFrom-Json
    $badIndexPath = Join-Path $badHub 'index.json'
    Write-Text $badIndexPath '{missing brace'
    $badIndexHash = (Get-FileHash -LiteralPath $badIndexPath).Hash
    $corruptIndex = Run-Hub -Arguments ($launchArgs + @('-Hub', $badHub, '-Fix')) -ExitCode 1 | ConvertFrom-Json
    $wrongRoot = Run-Hub -Arguments ($launchArgs + @('-Root', $otherLibrary, '-Check')) -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'Launch outputs structured index failures and leaves corrupt snapshots and launch files intact' (
        $absentIndex.index.status -eq 'missing' -and -not $absentIndex.ready -and $absentIndex.launch.routing.status -eq 'index-unavailable' -and
        $corruptIndex.index.status -eq 'invalid' -and -not $corruptIndex.launch.action -and
        $wrongRoot.index.status -eq 'root-mismatch' -and $wrongRoot.index.expectedRoot -ne $wrongRoot.index.indexedRoot -and
        $badIndexHash -ceq (Get-FileHash -LiteralPath $badIndexPath).Hash -and $baseHash -ceq (Get-FileHash -LiteralPath $launchBase).Hash)
    Write-Text $launchOverride "Team instructions`r`n"
    $launchHash = (Get-FileHash -LiteralPath $launchOverride).Hash
    $baseline = Run-Hub @('doctor', '-Project', $launchProject, '-Check', '-Json') | ConvertFrom-Json
    $shadowed = Run-Hub -Arguments ($launchArgs + '-Check') -ExitCode 1 | ConvertFrom-Json
    $launchPreview = Run-Hub ($launchArgs + @('-Fix', '-DryRun')) | ConvertFrom-Json
    Assert-Test 'Launch gate detects a real override hiding an otherwise working installation and previews without writes' (
        @($baseline.links | Where-Object status -ne 'linked').Count -eq 0 -and
        $shadowed.launch.path -eq $launchOverride -and $shadowed.launch.status -eq 'missing-block' -and
        $launchPreview.launch.action -eq 'planned' -and $launchHash -ceq (Get-FileHash -LiteralPath $launchOverride).Hash)

    $updatedLaunch = Run-Hub ($launchArgs + @('-Fix', '-Check')) | ConvertFrom-Json
    $cleanOverride = [IO.File]::ReadAllText($launchOverride)
    Assert-Test 'Launch fix writes only the effective instruction block and leaves a prior copy' (
        $updatedLaunch.ready -and $updatedLaunch.launch.action -eq 'updated' -and $updatedLaunch.launch.routing.ruleCount -eq 3 -and
        $cleanOverride.StartsWith("Team instructions`r`n") -and (Get-FileHash -LiteralPath $launchBase).Hash -ceq $baseHash -and
        @(Get-ChildItem -LiteralPath $launchProject -Filter 'AGENTS.override.md.skill-hub-*.bak').Count -eq 1)
    Write-Text $launchOverride $cleanOverride.Replace($tool, (Join-Path $work 'retired\skill-hub.ps1'))
    $staleLaunch = Run-Hub -Arguments ($launchArgs + '-Check') -ExitCode 1 | ConvertFrom-Json
    $fixedLaunch = Run-Hub ($launchArgs + @('-Fix', '-Check')) | ConvertFrom-Json
    $repeatLaunch = Run-Hub ($launchArgs + @('-Fix', '-Check')) | ConvertFrom-Json
    Assert-Test 'Launch check identifies an obsolete command and the fix is idempotent' (
        $staleLaunch.launch.status -eq 'stale-block' -and $fixedLaunch.launch.action -eq 'updated' -and
        $repeatLaunch.ready -and -not $repeatLaunch.launch.action -and [IO.File]::ReadAllText($launchOverride) -ceq $cleanOverride)
    $longNote = '说明' * 6000
    $bomUtf8 = New-Object Text.UTF8Encoding($true)
    $longBefore = $longNote + "`r`n" + $cleanOverride
    [IO.File]::WriteAllText($launchOverride, $longBefore, $bomUtf8)
    $longHash = (Get-FileHash -LiteralPath $launchOverride).Hash
    $ending = '<!-- SKILL-HUB:END -->'
    $lastByte = 3 + [Text.Encoding]::UTF8.GetByteCount($longBefore.Substring(0, $longBefore.IndexOf($ending) + $ending.Length))
    $truncated = Run-Hub -Arguments ($launchArgs + @('-Fix', '-Check')) -ExitCode 1 | ConvertFrom-Json
    $higherBudget = Run-Hub ($launchArgs + @('-InstructionBudgetBytes', '65536', '-Check')) | ConvertFrom-Json
    Assert-Test 'Codex budget checks UTF-8 bytes through the end of the managed block and holds unsafe repair' (
        $truncated.launch.status -eq 'current' -and -not $truncated.ready -and -not $truncated.launch.instructionBudget.fits -and
        $truncated.launch.instructionBudget.limitBytes -eq 32768 -and $truncated.launch.instructionBudget.blockEndBytes -eq $lastByte -and
        $higherBudget.ready -and $higherBudget.launch.instructionBudget.fits -and
        $longHash -ceq (Get-FileHash -LiteralPath $launchOverride).Hash)
    Write-Text $launchOverride ($cleanOverride + "`r`n" + $longNote)
    $longAfter = Run-Hub ($launchArgs + '-Check') | ConvertFrom-Json
    $cutByte = [string]($longAfter.launch.instructionBudget.blockEndBytes - 1)
    $oneByteShort = Run-Hub -Arguments ($launchArgs + @('-InstructionBudgetBytes', $cutByte, '-Check')) -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'Text after the managed block does not consume its budget and the exact end boundary is checked' (
        $longAfter.ready -and (Get-Item -LiteralPath $launchOverride).Length -gt 32768 -and
        -not $oneByteShort.launch.instructionBudget.fits)
    Write-Text $launchOverride $cleanOverride

    $launchSkill = Join-Path $work 'examples/skills/协作/meeting-actions/SKILL.md'
    $launchSkillBytes = [IO.File]::ReadAllBytes($launchSkill)
    [IO.File]::AppendAllText($launchSkill, 'Edited after indexing')
    $badRead = Run-Hub -Arguments ($launchArgs + '-Check') -ExitCode 1 | ConvertFrom-Json
    [IO.File]::WriteAllBytes($launchSkill, $launchSkillBytes)
    $badRules = Run-Hub -Arguments ($launchArgs + @('-Routes', (Join-Path $work 'absent-routes.json'), '-Fix')) -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'Launch gate fails for changed routed content or invalid rules and never installs invalid guidance' (
        $badRead.launch.status -eq 'current' -and $badRead.launch.routing.status -eq 'unreadable-skills' -and
        $badRead.launch.routing.issues[0].id -ceq '协作\meeting-actions' -and
        $badRules.launch.routing.status -eq 'invalid-rules' -and -not $badRules.launch.action -and
        [IO.File]::ReadAllText($launchOverride) -ceq $cleanOverride)
    $publicReport = Run-Hub -Arguments ($launchArgs + @('-Routes', (Join-Path $work 'private-project-routes.json'), '-ShareReport', '-Check')) -ExitCode 1
    $shared = $publicReport | ConvertFrom-Json
    $brokenPublic = Run-Hub -Arguments @('doctor', '-Project', (Join-Path $work 'private-missing-project'),
        '-Launch', '-ShareReport', '-Check') -ExitCode 1
    $brokenSummary = $brokenPublic | ConvertFrom-Json
    Assert-Test 'A shareable report keeps the gate result and omits paths, IDs, and raw exception messages' (
        -not $shared.ready -and $shared.schema -ceq 'skill-hub.launch-summary.v1' -and
        $shared.index -ceq 'ready' -and $shared.instructions.file -ceq 'AGENTS.override.md' -and
        $shared.routing.status -ceq 'invalid-rules' -and $shared.routing.issues -eq 1 -and
        $publicReport -notmatch 'private-project|meeting-actions|[^a-z][a-z]:[\\/]' -and
        $brokenSummary.result -ceq 'inspection-error' -and $brokenPublic -notmatch 'private-missing-project')
    $validShareConfig = [IO.File]::ReadAllBytes($configPath)
    Write-Text $configPath '{ "local_config_private_fixture": '
    try {
        $configurationFailure = Run-Hub -Arguments ($launchArgs + @('-ShareReport', '-Check')) -ExitCode 1
    } finally { [IO.File]::WriteAllBytes($configPath, $validShareConfig) }
    $configurationSummary = $configurationFailure | ConvertFrom-Json
    Assert-Test 'A shareable report masks configuration failures before the project can load' (
        $configurationSummary.result -ceq 'configuration-error' -and -not $configurationSummary.ready -and
        $configurationFailure -notmatch 'local_config_private_fixture|skill-hub\.config\.json')
    $withCases = $launchArgs + @('-Cases', (Join-Path $work 'examples/routing-cases.demo.json'), '-Check')
    $passingGate = Run-Hub $withCases | ConvertFrom-Json
    $launchRoutes = Join-Path $work 'examples/routes.demo.json'
    $originalRoutes = [IO.File]::ReadAllBytes($launchRoutes)
    $changedRoutes = [IO.File]::ReadAllText($launchRoutes).Replace('"新闻稿"', '"新闻稿", "会后待办"')
    Write-Text $launchRoutes $changedRoutes
    $ordinaryGate = Run-Hub ($launchArgs + '-Check') | ConvertFrom-Json
    $routingGate = Run-Hub -Arguments $withCases -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'Integrated cases catch a behavior regression with the same launch file, paths, and readable skills' (
        $passingGate.ready -and $passingGate.launch.caseCheck.passed -eq 10 -and $ordinaryGate.ready -and
        -not $routingGate.ready -and $routingGate.launch.caseCheck.failed -eq 1 -and
        $routingGate.launch.caseCheck.failures[0].name -eq 'continuous Chinese' -and
        $routingGate.launch.caseCheck.failures[0].decision.status -eq 'ambiguous')
    $launchMeetingLink = Join-Path $launchProject '.agents/skills/meeting-actions'
    [IO.Directory]::Delete($launchMeetingLink, $false)
    Write-Text $launchOverride 'Team-only replacement'
    $heldRelease = Run-Hub -Arguments ($withCases + '-Fix') -ExitCode 1 | ConvertFrom-Json
    [IO.File]::WriteAllBytes($launchRoutes, $originalRoutes)
    Assert-Test 'A failing case gate holds both the missing link repair and the launch block change' (
        $heldRelease.launch.caseCheck.status -eq 'failed' -and -not $heldRelease.journal -and
        -not (Test-Path -LiteralPath $launchMeetingLink) -and [IO.File]::ReadAllText($launchOverride) -ceq 'Team-only replacement')
    $invalidGuide = $cleanOverride.Replace('<!-- SKILL-HUB:END -->', 'missing end marker')
    Write-Text $launchOverride $invalidGuide
    $blockedLaunch = Run-Hub -Arguments ($launchArgs + '-Fix') -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'Malformed instructions fail closed and keep the team file byte-for-byte' (
        $blockedLaunch.launch.status -eq 'blocked' -and [IO.File]::ReadAllText($launchOverride) -ceq $invalidGuide)
    $launchLinks = Join-Path $launchProject '.agents/skills'
    foreach ($junction in (Get-ChildItem -LiteralPath $launchLinks -Directory | Where-Object LinkType -eq 'Junction')) {
        [IO.Directory]::Delete($junction.FullName, $false)
    }
    $project = Join-Path $work '共享项目'
    [IO.Directory]::CreateDirectory($project) | Out-Null
    $projectRule = Join-Path $project 'AGENTS.md'
    $projectSkills = Join-Path $project '.agents\skills'
    Run-Hub @('install', '-Project', $project, '-DryRun') | Out-Null
    Assert-Test 'Native install preview writes neither project rules nor skill links' (-not (Test-Path -LiteralPath $projectRule) -and -not (Test-Path -LiteralPath $projectSkills))
    $personalSkill = Join-Path $projectSkills 'release-announcement\SKILL.md'
    Write-Text $personalSkill 'This project already owns this skill.'
    Write-Text (Join-Path $work 'examples\skills\duplicate\release-checklist\SKILL.md') "---`nname: release-checklist`ndescription: Duplicate fixture.`n---`n"
    Run-Hub @('index') | Out-Null
    Run-Hub @('install', '-Project', $project) | Out-Null
    $candidate = Join-Path $projectSkills 'meeting-actions'
    $duplicate = Join-Path $projectSkills 'release-checklist'
    $link = Get-Item -LiteralPath $candidate
    $source = Join-Path $work 'examples\skills\协作\meeting-actions\SKILL.md'
    Assert-Test 'Project search sees original skill content and preserves conflicts' ($link.LinkType -eq 'Junction' -and
        [IO.File]::ReadAllText((Join-Path $candidate 'SKILL.md')) -ceq [IO.File]::ReadAllText($source) -and
        [IO.File]::ReadAllText($personalSkill) -ceq 'This project already owns this skill.' -and
        -not (Test-Path -LiteralPath $duplicate) -and [IO.File]::ReadAllText($projectRule).Contains('.agents/skills'))
    $beforeProjectInstall = (Get-FileHash -LiteralPath $projectRule).Hash
    Run-Hub @('install', '-Project', $project) | Out-Null
    Assert-Test 'Project native install is idempotent' ((Get-FileHash -LiteralPath $projectRule).Hash -eq $beforeProjectInstall -and
        (Get-Item -LiteralPath $candidate).LinkType -eq 'Junction')
    $localPath = Join-Path $projectSkills 'project-local\SKILL.md'
    Write-Text $localPath 'Local skill'
    $status = Run-Hub @('doctor', '-Project', $project, '-Json') | ConvertFrom-Json
    Assert-Test 'Project audit separates linked, conflicting, duplicate and local-only skills' (
        ($status.links | Where-Object name -eq 'meeting-actions').status -eq 'linked' -and
        ($status.links | Where-Object name -eq 'release-announcement').status -eq 'conflict' -and
        ($status.links | Where-Object name -eq 'release-checklist').status -eq 'duplicate-source' -and
        ($status.links | Where-Object name -eq 'project-local').status -eq 'project-only' -and -not $status.journal)

    [IO.Directory]::Delete($candidate, $false)
    $preview = Run-Hub @('doctor', '-Project', $project, '-Fix', '-DryRun', '-Json') | ConvertFrom-Json
    $projectGate = Run-Hub -Arguments @('doctor', 'meeting-actions', '-Project', $project, '-Check', '-Json') -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'Project CI gate detects a missing native link' ($projectGate.links[0].status -eq 'missing')
    $planned = @($preview.links | Where-Object action -eq 'planned')
    Assert-Test 'Project repair preview reports missing links without creating a link or journal' (
        $planned.Count -eq 1 -and $planned[0].name -eq 'meeting-actions' -and $planned[0].status -eq 'missing' -and
        -not $preview.journal -and -not (Test-Path -LiteralPath $candidate))

    $repaired = Run-Hub @('doctor', '-Project', $project, '-Fix', '-Json') | ConvertFrom-Json
    Assert-Test 'Project repair restores missing link and journals only its own creation' (
        ($repaired.links | Where-Object name -eq 'meeting-actions').action -eq 'connected' -and
        [IO.File]::ReadAllText((Join-Path $candidate 'SKILL.md')) -ceq [IO.File]::ReadAllText($source) -and
        @(Get-Content -LiteralPath $repaired.journal).Count -eq 1)
    $wrong = Run-Hub -Arguments @('rollback', '-Project', $work, '-Journal', $repaired.journal, '-Json') -ExitCode 1 | ConvertFrom-Json
    $previewUndo = Run-Hub @('rollback', '-Project', $project, '-Journal', $repaired.journal, '-DryRun', '-Json') | ConvertFrom-Json
    Assert-Test 'Project rollback enforces project scope and previews safely' (
        $wrong.outcomes[0].status -eq 'failed' -and $previewUndo.outcomes[0].status -eq 'planned' -and (Test-Path -LiteralPath $candidate))
    $undoProject = Run-Hub @('rollback', '-Project', $project, '-Journal', $repaired.journal, '-Json') | ConvertFrom-Json
    Assert-Test 'Project rollback removes only the recorded junction' (
        $undoProject.outcomes[0].status -eq 'restored' -and -not (Test-Path -LiteralPath $candidate) -and
        (Test-Path -LiteralPath $source) -and (Test-Path -LiteralPath $localPath) -and
        (Get-FileHash -LiteralPath $projectRule).Hash -eq $beforeProjectInstall)

    $repairedAgain = Run-Hub @('doctor', '-Project', $project, '-Fix', '-Json') | ConvertFrom-Json
    [IO.Directory]::Delete($candidate, $false)
    Write-Text (Join-Path $candidate 'SKILL.md') 'replacement owned by project'
    $changedLink = Run-Hub @('rollback', '-Project', $project, '-Journal', $repairedAgain.journal, '-Json') | ConvertFrom-Json
    Assert-Test 'Project rollback preserves an entry replaced with a user directory' (
        $changedLink.outcomes[0].status -eq 'skipped' -and [IO.File]::ReadAllText((Join-Path $candidate 'SKILL.md')) -eq 'replacement owned by project')
    $brokenSkill = Join-Path $work 'examples\skills\测试\broken-fixture'
    Write-Text (Join-Path $brokenSkill 'SKILL.md') "---`nname: broken-fixture`ndescription: Broken native link fixture.`n---`n"
    Run-Hub @('index') | Out-Null
    $gone = Join-Path $work 'old-broken-target'
    [IO.Directory]::CreateDirectory($gone) | Out-Null
    New-Item -ItemType Junction -Path (Join-Path $projectSkills 'broken-fixture') -Target $gone | Out-Null
    [IO.Directory]::Delete($gone, $false)
    $brokenPreview = Run-Hub @('doctor', '-Project', $project, '-Fix', '-DryRun', '-Json') | ConvertFrom-Json
    $brokenEntry = $brokenPreview.links | Where-Object name -eq 'broken-fixture'
    Assert-Test 'An existing broken junction reports actual and expected sources without claiming it' (
        $brokenEntry.status -eq 'broken-link' -and $brokenEntry.source -eq $brokenSkill -and
        $brokenEntry.actualSource -eq $gone -and -not $brokenEntry.action -and -not $brokenPreview.journal)
    foreach ($item in (Get-ChildItem -LiteralPath $projectSkills -Directory | Where-Object LinkType -eq 'Junction')) {
        [IO.Directory]::Delete($item.FullName)
    }
    $routingCases = Join-Path $work 'examples/routing-cases.demo.json'
    $beforeRouting = (Get-FileHash -LiteralPath $indexPath).Hash
    $routeCheck = Run-Hub @('route-check', $routingCases, '-Json') | ConvertFrom-Json
    Assert-Test 'Bundled full-task routes pass, report an explicit veto, and leave the index intact' (
        $routeCheck.ok -and $routeCheck.passed -eq 10 -and (Get-FileHash -LiteralPath $indexPath).Hash -eq $beforeRouting -and
        ($routeCheck.cases | Where-Object name -eq 'translation veto').decision.excluded[0].excludedBy -contains '只翻译')
    $wrongCases = Get-Content -LiteralPath $routingCases -Raw -Encoding UTF8 | ConvertFrom-Json
    $wrongCases.cases[0].status = 'no-match'
    $wrongCases.cases[0].ids = @()
    $wrongPath = Join-Path $work 'wrong cases.json'
    Write-Text $wrongPath (ConvertTo-Json -InputObject $wrongCases -Depth 8)
    $failed = Run-Hub -Arguments @('route-check', $wrongPath, '-Json') -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'Route regression returns a failing exit code and identifies the changed decision' ($failed.failed -eq 1 -and -not $failed.cases[0].ok)
    $coverage = Run-Hub @('route-coverage', $routingCases, '-Json') | ConvertFrom-Json
    $strictCoverage = Run-Hub -Arguments @('route-coverage', $routingCases, '-Check', '-Json') -ExitCode 1 | ConvertFrom-Json
    $onMeeting = $coverage.skills | Where-Object id -ceq '协作\meeting-actions'
    $onRelease = $coverage.skills | Where-Object id -ceq '发布\release-checklist'
    Assert-Test 'Coverage distinguishes proven triggers, exclusions, ambiguity, and remaining gaps' (
        $coverage.ok -and $coverage.casePassed -eq 10 -and $coverage.skillsWithGaps -eq 3 -and -not $strictCoverage.ok -and
        $onMeeting.uniqueCases -contains 'continuous Chinese' -and $onMeeting.unverifiedTriggers -notcontains '会后待办' -and
        $onMeeting.unverifiedExclusions -contains '仅翻译' -and $onMeeting.unverifiedExclusions -notcontains '只翻译' -and
        $onRelease.ambiguousCases -contains 'shared phrase')
    $badCoverage = Run-Hub -Arguments @('route-coverage', $wrongPath, '-Json') -ExitCode 1 | ConvertFrom-Json
    $focus = $badCoverage.skills | Where-Object id -ceq '协作\meeting-actions'
    Assert-Test 'Failing cases never contribute to coverage of a newly broken trigger' (
        -not $badCoverage.ok -and $badCoverage.caseFailed -eq 1 -and
        $focus.uniqueCases -notcontains 'continuous Chinese' -and $focus.unverifiedTriggers -contains '会后待办')
    $smallPolicy = Join-Path $work 'focused routes.json'
    $smallCases = Join-Path $work 'focused cases.json'
    Write-Text $smallPolicy '{"schema":"skill-hub.routes.v1","rules":[{"id":"协作/meeting-actions","any":["会后待办"],"exclude":["只翻译"]}]}'
    Write-Text $smallCases '{"schema":"skill-hub.routing-cases.v1","cases":[{"name":"choose","task":"整理会后待办","status":"matched","ids":["协作/meeting-actions"]},{"name":"decline","task":"会后待办只翻译","status":"no-match","ids":[]}]}'
    $fullCoverage = Run-Hub @('route-coverage', $smallCases, '-Routes', $smallPolicy, '-Check', '-Json') | ConvertFrom-Json
    Assert-Test 'Strict coverage passes when successful cases exercise the unique route and every exclusion' (
        $fullCoverage.ok -and $fullCoverage.skillsWithGaps -eq 0 -and $fullCoverage.skills[0].vetoCases[0].name -eq 'decline')
    $boundaryBefore = Join-Path $work 'Chinese boundary before.json'
    $boundaryAfter = Join-Path $work 'Chinese boundary after.json'
    $boundaryRules = '{"schema":"skill-hub.routes.v1","rules":[{"id":"协作/meeting-actions","any":["会后待办"],"exclude":["只翻译"]},{"id":"发布/release-announcement","any":["新闻稿"]}]}'
    Write-Text $boundaryBefore $boundaryRules
    Write-Text $boundaryAfter $boundaryRules.Replace('"新闻稿"', '"新闻稿","待办只"')
    $boundaryCases = Join-Path $work 'Chinese boundary cases.json'
    Write-Text $boundaryCases '{"schema":"skill-hub.routing-cases.v1","cases":[{"name":"ordinary meeting task","task":"整理会后待办","status":"matched","ids":["协作/meeting-actions"]}]}'
    $boundaryReview = Run-Hub -Arguments @('route-review', $boundaryCases, '-Routes', $boundaryBefore, '-ProposedRoutes', $boundaryAfter, '-Json') -ExitCode 1 | ConvertFrom-Json
    $joinedCollision = $boundaryReview.changes | Where-Object probe -ceq '会后待办只翻译'
    Assert-Test 'Review catches a cross-phrase collision when Chinese task text contains no spaces' (
        $boundaryReview.casesPassed -eq 1 -and $joinedCollision.blocked -and
        $joinedCollision.before.status -ceq 'no-match' -and $joinedCollision.after.selected.id -ceq '发布\release-announcement' -and
        $joinedCollision.reasons -contains 'previous-abstention-changed')
    $currentPath = Join-Path $work 'examples/routes.demo.json'
    $proposalPath = Join-Path $work 'examples/routes.proposed.demo.json'
    $reviewInputs = @($currentPath, $proposalPath, $routingCases, $indexPath)
    $beforeReview = foreach ($inputPath in $reviewInputs) { (Get-FileHash -LiteralPath $inputPath).Hash }
    $proposalCheck = Run-Hub @('route-check', $routingCases, '-Routes', $proposalPath, '-Json') | ConvertFrom-Json
    $review = Run-Hub -Arguments @('route-review', $routingCases, '-ProposedRoutes', $proposalPath, '-Json') -ExitCode 1 | ConvertFrom-Json
    $collision = $review.changes | Where-Object probe -ceq '会议行动项'
    $lostVeto = $review.changes | Where-Object probe -ceq '会后待办 仅翻译'
    Assert-Test 'Review catches an untested cross-skill collision and a dropped veto while all declared cases pass' (
        $proposalCheck.passed -eq 10 -and $review.casesPassed -eq 10 -and
        $collision.blocked -and $collision.before.status -eq 'matched' -and $collision.after.status -eq 'ambiguous' -and
        $null -eq $collision.after.selected -and $null -eq $collision.reviewedBy -and
        $collision.added -contains '发布\release-announcement' -and $collision.reasons -contains 'new-ambiguity' -and
        $lostVeto.blocked -and $lostVeto.before.status -eq 'no-match' -and $lostVeto.reasons -contains 'exclusion-lost' -and
        $lostVeto.before.excluded[0].excludedBy -contains '仅翻译')
    $afterReview = foreach ($inputPath in $reviewInputs) { (Get-FileHash -LiteralPath $inputPath).Hash }
    Assert-Test 'Review leaves both policies, the case file, and the index byte-identical' (
        ($beforeReview -join ',') -ceq ($afterReview -join ','))
    $extension = Get-Content -LiteralPath $currentPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $extension.rules[2].any += '上线通知'
    [array]::Reverse($extension.rules)
    $extensionPath = Join-Path $work 'safe routing extension.json'
    Write-Text $extensionPath (ConvertTo-Json -InputObject $extension -Depth 8)
    $safeReview = Run-Hub @('route-review', $routingCases, '-ProposedRoutes', $extensionPath, '-Json') | ConvertFrom-Json
    Assert-Test 'Review permits new unique coverage and ignores a reorder of existing candidates' (
        $safeReview.ok -and $safeReview.changes.Count -eq 1 -and
        $safeReview.changes[0].probe -eq '上线通知' -and $safeReview.changes[0].after.status -eq 'matched')
    $extension.rules[2].any = @($extension.rules[2].any | Where-Object { $_ -cne 'meeting action items' })
    Write-Text $extensionPath (ConvertTo-Json -InputObject $extension -Depth 8)
    $removedTrigger = Run-Hub -Arguments @('route-review', $routingCases, '-ProposedRoutes', $extensionPath, '-Json') -ExitCode 1 | ConvertFrom-Json
    $lostMatch = $removedTrigger.changes | Where-Object probe -ceq 'meeting action items'
    Assert-Test 'Review still checks phrases removed from the proposed rules' (
        $removedTrigger.casesPassed -eq 10 -and $lostMatch.blocked -and $lostMatch.after.status -eq 'no-match')
    $declared = Get-Content -LiteralPath $routingCases -Raw -Encoding UTF8 | ConvertFrom-Json
    $declared.cases += @{ name = 'reviewed literal collision'; task = ' 会议行动项 '; status = 'ambiguous'; ids = @('协作/meeting-actions', '发布/release-announcement') }
    $declaredPath = Join-Path $work 'reviewed routing changes.json'
    Write-Text $declaredPath (ConvertTo-Json -InputObject $declared -Depth 8)
    $reviewed = Run-Hub -Arguments @('route-review', $declaredPath, '-ProposedRoutes', $proposalPath, '-Json') -ExitCode 1 | ConvertFrom-Json
    $approved = $reviewed.changes | Where-Object probe -ceq '会议行动项'
    Assert-Test 'A declared passing case reviews only that exact probe' (
        $reviewed.casesPassed -eq 11 -and -not $approved.blocked -and $approved.reviewedBy -eq 'reviewed literal collision' -and
        ($reviewed.changes | Where-Object probe -ceq '会后待办 仅翻译').blocked)
    $failedReview = Run-Hub -Arguments @('route-review', $wrongPath, '-ProposedRoutes', $currentPath, '-Json') -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'An invalid expected decision blocks a review even when the policies are identical' (
        $failedReview.casesFailed -eq 1 -and $failedReview.blocked -eq 0 -and
        $failedReview.caseFailures[0].name -eq 'continuous Chinese')
    $task = '把这段讨论整理成会后待办，标上负责人和时间。'
    $cliRoute = Run-Hub @('route', $task, '-Json') | ConvertFrom-Json
    $meetingDirectory = Join-Path $work 'examples/skills/协作/meeting-actions'
    $meetingEntry = Join-Path $meetingDirectory 'SKILL.md'
    $entryDigest = (Get-FileHash -LiteralPath $meetingEntry).Hash
    $helperFile = Join-Path $meetingDirectory 'scripts/nested/check.ps1'
    $referenceFile = Join-Path $meetingDirectory 'references/中文 note.md'
    Write-Text $helperFile "throw 'Sample script must not be executed by the lock command.'"
    Write-Text $referenceFile 'Reference contents.'
    Write-Text (Join-Path $meetingDirectory 'unrelated.txt') 'Outside the conventional resource directories.'
    $lockFile = Join-Path $work 'meeting skill lock.json'
    $manifest = Run-Hub @('skill-lock', '协作/meeting-actions')
    Write-Text $lockFile $manifest
    $lock = $manifest | ConvertFrom-Json
    $intact = Run-Hub @('skill-check', $lockFile) | ConvertFrom-Json
    Assert-Test 'Skill locks are portable, include conventional resources and never execute helpers' (
        $intact.ok -and $intact.fileCount -eq 3 -and
        ($lock.files.path -join ',') -ceq 'SKILL.md,references/中文 note.md,scripts/nested/check.ps1' -and
        $manifest -notmatch [regex]::Escape($work))
    $beforeLocksConfig = [IO.File]::ReadAllBytes($configPath)
    $lockedConfig = Get-Content -LiteralPath $configPath -Raw -Encoding utf8 | ConvertFrom-Json
    $lockedConfig | Add-Member -NotePropertyName skillLocks -NotePropertyValue @{ '协作/meeting-actions' = $lockFile }
    try {
        Write-Text $configPath (ConvertTo-Json -InputObject $lockedConfig -Depth 8)
        $lockedRead = Run-Hub @('route', $task, '-ReadMatch') | ConvertFrom-Json
        Write-Text $helperFile 'Edited script body'
        $driftedRead = Run-Hub -Arguments @('route', $task, '-ReadMatch') -ExitCode 1
    } finally { [IO.File]::WriteAllBytes($configPath, $beforeLocksConfig) }
    Assert-Test 'Configured resource locks guard the actual combined read and stop changed dependencies' (
        $lockedRead.content.Contains('[DEMO-MEETING]') -and
        $driftedRead -match 'resource lock verification failed' -and $driftedRead -notmatch '\[DEMO-MEETING\]')
    $releaseLockFile = Join-Path $work 'different skill lock.json'
    Write-Text $releaseLockFile (Run-Hub @('skill-lock', '发布/release-checklist'))
    $lockedConfig.skillLocks['协作/meeting-actions'] = $releaseLockFile
    try {
        Write-Text $configPath (ConvertTo-Json -InputObject $lockedConfig -Depth 8)
        $wrongSkillLock = Run-Hub -Arguments @('route', $task, '-ReadMatch') -ExitCode 1
    } finally { [IO.File]::WriteAllBytes($configPath, $beforeLocksConfig) }
    Assert-Test 'A read cannot satisfy one skill with another skill resource lock' (
        $wrongSkillLock -match 'belongs to a different skill' -and $wrongSkillLock -notmatch '\[DEMO-MEETING\]')
    Write-Text $helperFile 'Edited script body'
    [IO.File]::Delete($referenceFile)
    Write-Text (Join-Path $meetingDirectory 'assets/new.txt') 'Added asset'
    $lockDrift = Run-Hub -Arguments @('skill-check', $lockFile) -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'Skill locks detect added, edited and removed resources while SKILL.md remains identical' (
        -not $lockDrift.ok -and ($lockDrift.changes.status -join ',') -ceq 'added,changed,removed' -and
        $entryDigest -ceq (Get-FileHash -LiteralPath $meetingEntry).Hash)
    $lockedProject = Join-Path $work '资源清单验收项目'
    [IO.Directory]::CreateDirectory($lockedProject) | Out-Null
    $heldLock = Run-Hub -Arguments @('doctor', '-Project', $lockedProject, '-Launch', '-SkillLock', $lockFile, '-Fix', '-Check', '-Json') -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'Project readiness reports skill resource drift and holds the launch repair' (
        -not $heldLock.ready -and $heldLock.launch.skillLock.status -ceq 'drift' -and
        $heldLock.launch.skillLock.result.changes.Count -eq 3 -and -not $heldLock.journal -and
        -not (Test-Path -LiteralPath (Join-Path $lockedProject 'AGENTS.md')) -and
        -not (Test-Path -LiteralPath (Join-Path $lockedProject '.agents/skills')))
    $lockedConfig.skillLocks = @{ '协作/meeting-action' = $lockFile }
    try {
        Write-Text $configPath (ConvertTo-Json -InputObject $lockedConfig -Depth 8)
        $unusedLock = Run-Hub -Arguments @('doctor', '-Project', $lockedProject, '-Launch', '-Fix', '-Check', '-Json') -ExitCode 1 | ConvertFrom-Json
    } finally { [IO.File]::WriteAllBytes($configPath, $beforeLocksConfig) }
    Assert-Test 'Launch catches misbound configured locks even if the ID never appears in routing' (
        $unusedLock.launch.routing.status -eq 'ready' -and $unusedLock.launch.configuredLocks.status -eq 'failed' -and
        $unusedLock.launch.configuredLocks.failures[0].id -ceq '协作\meeting-action' -and
        -not $unusedLock.journal -and -not (Test-Path -LiteralPath (Join-Path $lockedProject 'AGENTS.md')))
    $resourceLink = Join-Path $meetingDirectory 'references/outside'
    [void](New-Item -ItemType Junction -Path $resourceLink -Target $launchProject)
    try {
        $unsupported = Run-Hub -Arguments @('skill-lock', $cliRoute.selected.id) -ExitCode 1
        Assert-Test 'Skill locks reject resource junctions instead of hashing external workspace files' (
            $unsupported -match 'Resource links are unsupported' -and $unsupported -match 'references/outside')
    } finally { [IO.Directory]::Delete($resourceLink, $false) }
    $oldRelease = Run-Hub @('route', '今晚做技术发布，写一下验证和回滚方案。', '-Json') | ConvertFrom-Json
    [IO.File]::AppendAllText((Join-Path $work 'examples/skills/发布/release-checklist/SKILL.md'), 'modified after routing')
    $staleRead = Run-Hub -Arguments @('read', $oldRelease.selected.id, '-ExpectedSha256', $oldRelease.selected.sha256) -ExitCode 1
    $noPin = Run-Hub -Arguments @('read', $cliRoute.selected.id) -ExitCode 1
    Assert-Test 'Terminal reads require a digest and reject edited skill content' (
        $staleRead -match 'changed after indexing' -and $staleRead -notmatch 'modified after routing' -and $noPin -match 'ExpectedSha256')
    $staleMatch = Run-Hub -Arguments @('route', '今晚做技术发布，写一下验证和回滚方案。', '-ReadMatch') -ExitCode 1
    $unknownMatch = Run-Hub @('route', '为实验团队编写植物拉丁学名排版规则。', '-ReadMatch') | ConvertFrom-Json
    Assert-Test 'Terminal route and read returns no content if unknown or edited since the index' (
        $staleMatch -match 'changed after indexing' -and $staleMatch -notmatch 'modified after routing' -and
        $unknownMatch.status -ceq 'no-match' -and $null -eq $unknownMatch.content)
    $wrappedTrigger = Run-Hub @('route', "Summarize meeting`n action   items") | ConvertFrom-Json
    $wrappedExclusion = Run-Hub @('route', "发布检查 technical`tonly") | ConvertFrom-Json
    Assert-Test 'Wrapped task text preserves both multiword triggers and exclusions' (
        $wrappedTrigger.selected.id -ceq '协作\meeting-actions' -and $wrappedTrigger.selected.matched -ccontains 'meeting action items' -and
        $wrappedExclusion.selected.id -ceq '发布\release-checklist' -and $wrappedExclusion.excluded[0].excludedBy -ccontains 'technical only')
    $ambiguousIndex = [IO.File]::ReadAllText($indexPath) | ConvertFrom-Json
    $duplicateId = $ambiguousIndex.skills | Where-Object dir -ceq $wrappedTrigger.selected.id
    $ambiguousIndex.skills = @($ambiguousIndex.skills) + $duplicateId
    $ambiguousHub = Join-Path $work 'duplicate indexed ID'
    Write-Text (Join-Path $ambiguousHub 'index.json') (ConvertTo-Json -InputObject $ambiguousIndex -Depth 8)
    $duplicateRoute = Run-Hub -Arguments @('route', '会后待办', '-Hub', $ambiguousHub) -ExitCode 1
    Assert-Test 'A repeated skill ID in an index cannot be silently selected by a rule' (
        $duplicateRoute -match 'does not identify one indexed skill')
    $requests = @(
        @{ jsonrpc = '2.0'; id = 0; method = 'initialize'; params = @{ protocolVersion = '2025-11-25' } }
        @{ jsonrpc = '2.0'; id = 1; method = 'tools/list' }
        @{ jsonrpc = '2.0'; id = 2; method = 'tools/call'; params = @{ name = 'search_skills'; arguments = @{ query = '会议纪要 行动项' } } }
        @{ jsonrpc = '2.0'; id = 3; method = 'tools/call'; params = @{ name = 'read_skill'; arguments = @{ id = '协作\meeting-actions' } } }
        @{ jsonrpc = '2.0'; id = 4; method = 'tools/call'; params = @{ name = 'search_skills'; arguments = @{ query = '拉丁学名' } } }
        @{ jsonrpc = '2.0'; id = 5; method = 'tools/call'; params = @{ name = 'read_skill'; arguments = @{ id = '..\unrelated' } } }
        @{ jsonrpc = '2.0'; id = 6; method = 'tools/call'; params = @{ name = 'route_task'; arguments = @{ task = $task } } }
        @{ jsonrpc = '2.0'; id = 7; method = 'tools/call'; params = @{ name = 'read_skill'; arguments = @{ id = $cliRoute.selected.id; expectedSha256 = $cliRoute.selected.sha256 } } }
        @{ jsonrpc = '2.0'; id = 8; method = 'tools/call'; params = @{ name = 'read_skill'; arguments = @{ id = $oldRelease.selected.id; expectedSha256 = $oldRelease.selected.sha256 } } }
        @{ jsonrpc = '2.0'; id = 9; method = 'tools/call'; params = @{ name = 'route_task'; arguments = @{ task = '为实验团队编写植物拉丁学名排版规则。' } } }
        @{ jsonrpc = '2.0'; id = 10; method = 'tools/call'; params = @{ name = 'route_task'; arguments = @{ task = '发布检查' } } }
        @{ jsonrpc = '2.0'; id = 11; method = 'tools/call'; params = @{ name = 'route_task'; arguments = @{ task = $task; readMatched = $true } } }
        @{ jsonrpc = '2.0'; id = 12; method = 'tools/call'; params = @{ name = 'route_task'; arguments = @{ task = '发布检查'; readMatched = $true } } }
        @{ jsonrpc = '2.0'; id = 13; method = 'tools/call'; params = @{ name = 'route_task'; arguments = @{ task = '今晚做技术发布'; readMatched = $true } } }
        @{ jsonrpc = '2.0'; id = 14; method = 'tools/call'; params = @{ name = 'route_task'; arguments = @{ task = $task; readMatched = 'true' } } }
    ) | ForEach-Object { ConvertTo-Json -InputObject $_ -Depth 7 -Compress }
    $utf8 = New-Object Text.UTF8Encoding($false)
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $engine
    $evidencePath = Join-Path $work '证据.jsonl'
    $start.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $tool + '" mcp -Evidence "' + $evidencePath + '"'
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    # .NET Framework can write a preamble when starting a redirected process.
    $previousInputEncoding = [Console]::InputEncoding
    try {
        [Console]::InputEncoding = $utf8
        $process = [Diagnostics.Process]::Start($start)
    } finally { [Console]::InputEncoding = $previousInputEncoding }
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        [byte[]]$bytes = [Text.Encoding]::UTF8.GetPreamble() + $utf8.GetBytes(($requests -join "`n") + "`n")
        $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $process.StandardInput.BaseStream.Close()
        if (-not $process.WaitForExit(30000)) {
            $process.Kill()
            throw 'MCP did not exit after stdin closed.'
        }
        $errors = $stderr.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0 -or $errors) { throw "MCP exited with code $($process.ExitCode): $errors" }
        $answers = @($stdout.GetAwaiter().GetResult().TrimEnd() -split '\r?\n' | ForEach-Object { ConvertFrom-Json -InputObject $_ })
    } finally { $process.Dispose() }
    $match = $answers[2].result.content[0].text | ConvertFrom-Json
    $noMatch = $answers[4].result.content[0].text | ConvertFrom-Json
    $mcpHandshakeOk = $answers.Count -eq 15 -and
        $answers[0].id -eq 0 -and $answers[0].result.protocolVersion -eq '2025-11-25' -and
        ($answers[1].result.tools.name -join ',') -eq 'search_skills,read_skill,route_task' -and $answers[1].result.tools.annotations.readOnlyHint -notcontains $false
    if (-not $mcpHandshakeOk) {
        $handshake = $answers | Select-Object -First 2 | ConvertTo-Json -Depth 8 -Compress
        throw "Unexpected MCP handshake for PowerShell $($PSVersionTable.PSVersion). Response IDs: $($answers.id -join ','). Handshake: $handshake"
    }
    Assert-Test 'MCP stdio supports UTF-8 discovery and exposes read-only tools' $mcpHandshakeOk
    Assert-Test 'Configured MCP tells the client to route the full task and read the returned digest first' (
        $answers[0].result.instructions -match 'call route_task with the complete user task' -and
        $answers[0].result.instructions -match 'before search or native discovery' -and
        $answers[0].result.instructions -match 'selected\.sha256' -and
        $answers[0].result.instructions -match 'On no-match for reusable work, use search_skills' -and
        $cleanOverride -match 'no-match.+跳过 excluded')
    Assert-Test 'MCP searches and reads selected skills from the configured index, with an empty no-match' ($match.skills[0].name -eq 'meeting-actions' -and
        $match.skills[0].sha256 -ceq $cliRoute.selected.sha256 -and
        $answers[3].result.content[0].text.Contains('[DEMO-MEETING]') -and $noMatch.skills.Count -eq 0)
    Assert-Test 'MCP rejects a file request that is not an indexed skill ID' ($answers[5].result.isError -eq $true)
    $mcpRoute = $answers[6].result.content[0].text | ConvertFrom-Json
    Assert-Test 'MCP and CLI return the same route and pinned read returns matching skill content' (
        $mcpRoute.status -eq $cliRoute.status -and $mcpRoute.selected.id -ceq $cliRoute.selected.id -and
        $mcpRoute.selected.sha256 -ceq $cliRoute.selected.sha256 -and
        $answers[7].result.content[0].text.Contains('[DEMO-MEETING]'))
    Assert-Test 'Pinned MCP read blocks skill content edited since the routing decision' (
        $answers[8].result.isError -and $answers[8].result.content[0].text -match 'changed after indexing' -and
        $answers[8].result.content[0].text -notmatch 'modified after routing')
    $routedRead = $answers[11].result.content[0].text | ConvertFrom-Json
    $routedAmbiguous = $answers[12].result.content[0].text | ConvertFrom-Json
    Assert-Test 'One MCP request reads only a uniquely routed and verified skill' (
        $routedRead.selected.id -ceq $cliRoute.selected.id -and $routedRead.content.Contains('[DEMO-MEETING]') -and
        -not $mcpRoute.PSObject.Properties['content'] -and $routedAmbiguous.status -ceq 'ambiguous' -and $null -eq $routedAmbiguous.content -and
        $answers[13].result.isError -and $answers[13].result.content[0].text -match 'changed after indexing' -and
        $answers[13].result.content[0].text -notmatch 'modified after routing' -and
        $answers[14].result.isError -and $answers[14].result.content[0].text -match 'boolean')
    $evidenceLines = @(Get-Content -LiteralPath $evidencePath -Encoding utf8)
    $evidence = @($evidenceLines | ForEach-Object { ConvertFrom-Json -InputObject $_ })
    Assert-Test 'Evidence distinguishes tool startup, fallback search, unpinned and pinned reads, and failed reads' (
        ($evidence[0..10].event -join ',') -ceq 'start,initialize,search_skills,read_skill,search_skills,read_skill,route_task,read_skill,read_skill,route_task,route_task' -and
        $evidence[0].schema -ceq 'skill-hub.mcp-evidence.v1' -and $evidence[2].candidateCount -eq 1 -and $null -eq $evidence[3].sha256 -and
        $evidence[6].outcome -ceq 'matched' -and $evidence[6].candidates[0].id -ceq $evidence[7].id -and
        $evidence[6].candidates[0].sha256 -ceq $evidence[7].sha256 -and $evidence[8].outcome -ceq 'error' -and $null -eq $evidence[8].id)
    $beforeEvidence = (Get-FileHash -LiteralPath $evidencePath).Hash
    $publicFields = [IO.File]::ReadAllText($evidencePath)
    Run-Hub -Arguments @('mcp', '-Evidence', $evidencePath) -ExitCode 1 | Out-Null
    Assert-Test 'Evidence omits prompts, content, and failed inputs, and a later server cannot overwrite it' (
        $beforeEvidence -ceq (Get-FileHash -LiteralPath $evidencePath).Hash -and
        $publicFields -notmatch 'DEMO-MEETING|会后待办|会议纪要|unrelated|modified after routing')
    $checkFile = Join-Path $work '一轮证据.jsonl'
    Write-Text $checkFile ($evidenceLines[0, 1, 6, 7] -join "`n")
    $verified = Run-Hub @('evidence-check', $checkFile, 'matched', $cliRoute.selected.id) | ConvertFrom-Json
    Write-Text $checkFile ($evidenceLines[0, 1, 9] -join "`n")
    $noSkillVerified = Run-Hub @('evidence-check', $checkFile, 'no-match') | ConvertFrom-Json
    Assert-Test 'Evidence gate verifies a matching pinned read and a no-match with no read' (
        $verified.ok -and $verified.successfulReads -eq 1 -and $noSkillVerified.ok -and $noSkillVerified.successfulReads -eq 0)
    Write-Text $checkFile ($evidenceLines[0, 1] -join "`n")
    $onlyHandshake = Run-Hub -Arguments @('evidence-check', $checkFile, 'matched', $cliRoute.selected.id) -ExitCode 1 | ConvertFrom-Json
    Write-Text $checkFile ($evidenceLines[0, 1, 3, 6, 7] -join "`n")
    $earlyRead = Run-Hub -Arguments @('evidence-check', $checkFile, 'matched', $cliRoute.selected.id) -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'Evidence gate rejects client handshake without routing and an early unpinned read' (
        $onlyHandshake.result -ceq 'not-routed' -and $earlyRead.result -ceq 'unexpected-or-unpinned-read')
    Write-Text $checkFile ($evidenceLines[0, 1, 2, 6, 7] -join "`n")
    $earlySearch = Run-Hub -Arguments @('evidence-check', $checkFile, 'matched', $cliRoute.selected.id) -ExitCode 1 | ConvertFrom-Json
    Write-Text $checkFile ($evidenceLines[0, 1, 6, 7, 0, 1] -join "`n")
    $mixed = Run-Hub -Arguments @('evidence-check', $checkFile, 'matched', $cliRoute.selected.id) -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'Evidence requires routing before keywords and one server session per recording' (
        $earlySearch.result -ceq 'search-before-route' -and $mixed.result -ceq 'multiple-sessions')
    Write-Text $checkFile ($evidenceLines[0, 1, 9, 4] -join "`n")
    $fallbackVerified = Run-Hub @('evidence-check', $checkFile, 'no-match') | ConvertFrom-Json
    Write-Text $checkFile ($evidenceLines[0, 1, 10] -join "`n")
    $ambiguousVerified = Run-Hub @('evidence-check', $checkFile, 'ambiguous') | ConvertFrom-Json
    $incomplete = $evidenceLines[10] | ConvertFrom-Json
    $incomplete.candidates = @($incomplete.candidates[0])
    $duringReplay = ConvertTo-Json -InputObject $incomplete -Compress -Depth 5
    Write-Text $checkFile ((@($evidenceLines[0, 1]) + $duringReplay) -join "`n")
    $invalidAmbiguity = Run-Hub -Arguments @('evidence-check', $checkFile, 'ambiguous') -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'Evidence accepts a routed fallback and real ambiguity but rejects inconsistent candidates' (
        $fallbackVerified.ok -and $ambiguousVerified.ok -and $invalidAmbiguity.result -ceq 'unexpected-route-candidates')
    $fallbackArgs = @('evidence-check', $checkFile, 'fallback', $cliRoute.selected.id)
    Write-Text $checkFile ($evidenceLines[0, 1, 9, 2, 7] -join "`n")
    $pinnedFallback = Run-Hub $fallbackArgs | ConvertFrom-Json
    Write-Text $checkFile ($evidenceLines[0, 1, 9, 7, 2] -join "`n")
    $lateSearch = Run-Hub -Arguments $fallbackArgs -ExitCode 1 | ConvertFrom-Json
    Write-Text $checkFile ($evidenceLines[0, 1, 9, 2, 3] -join "`n")
    $unpinnedFallback = Run-Hub -Arguments $fallbackArgs -ExitCode 1 | ConvertFrom-Json
    $excludedRoute = $evidenceLines[9] | ConvertFrom-Json
    $excludedRoute.excludedIds = @($cliRoute.selected.id)
    $blockedRoute = ConvertTo-Json -InputObject $excludedRoute -Compress -Depth 5
    Write-Text $checkFile ((@($evidenceLines[0, 1]) + $blockedRoute + $evidenceLines[2, 7]) -join "`n")
    $excludedFallback = Run-Hub -Arguments $fallbackArgs -ExitCode 1 | ConvertFrom-Json
    Assert-Test 'Fallback evidence requires a preceding search, a matching pinned read, and a non-excluded skill' (
        $pinnedFallback.ok -and $pinnedFallback.routeOutcome -ceq 'no-match' -and $pinnedFallback.successfulReads -eq 1 -and
        $lateSearch.result -ceq 'missing-pinned-search-candidate' -and $unpinnedFallback.result -ceq 'unexpected-or-unpinned-read' -and
        $excludedFallback.result -ceq 'excluded-fallback-skill')
    Write-Text $checkFile ($evidenceLines[0, 1, 11, 12] -join "`n")
    $combinedProof = Run-Hub @('evidence-check', $checkFile, 'matched', $cliRoute.selected.id) | ConvertFrom-Json
    Assert-Test 'A combined request preserves routing and read evidence without storing the returned content' (
        $combinedProof.ok -and $combinedProof.routeCalls -eq 1 -and $combinedProof.successfulReads -eq 1 -and
        $evidence[12].via -ceq 'route_task' -and $evidence[13].outcome -ceq 'ambiguous' -and
        $evidence[14].outcome -ceq 'matched' -and $evidence[15].outcome -ceq 'error' -and $evidence[16].outcome -ceq 'error' -and
        $publicFields -notmatch '\[DEMO-')
    Write-Host "Passed $checks release checks."
} finally {
    if (Test-Path -LiteralPath $work -PathType Container) {
        $item = Get-Item -LiteralPath $work -Force
        if ($item.Parent.FullName -eq $temp -and $item.Name -like 'skill-hub-release-*' -and
            -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { Remove-Item -LiteralPath $item.FullName -Recurse -Force }
    }
}
