param([Parameter(Mandatory)][string]$PreviousScript)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSVersion.Major -lt 6) { Import-Module Microsoft.PowerShell.Utility }
$engine = (Get-Process -Id $PID).Path
$release = Split-Path -Parent $PSScriptRoot
$temp = (Get-Item -LiteralPath $env:TEMP).FullName
$work = Join-Path $temp ('skill-hub-legacy-' + [guid]::NewGuid().ToString('N'))
$old = Join-Path $work 'previous package'
$new = Join-Path $work 'next package'
$library = Join-Path $work 'skills'
$codex = Join-Path $work 'codex/AGENTS.md'
$dsh = Join-Path $work 'dsh/AGENTS.md'
$override = Join-Path $work 'codex/AGENTS.override.md'
$utf8 = New-Object Text.UTF8Encoding($true)
$checks = 0

function Invoke-Package {
    param([string]$Package, [string[]]$Arguments)
    $capture = & $engine -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Package 'skill-hub.ps1') @Arguments 2>&1
    if ($LASTEXITCODE) { throw "Legacy compatibility command failed: $Package $Arguments`n$capture" }
    return ($capture -join "`n")
}

function Assert-Legacy {
    param([string]$Label, [bool]$Ok)
    if (-not $Ok) { throw "[FAIL] $Label" }
    $script:checks++
    Write-Host "[OK] $Label"
}

try {
    foreach ($dir in @($old, $new, (Split-Path -Parent $codex), (Split-Path -Parent $dsh))) {
        [IO.Directory]::CreateDirectory($dir) | Out-Null
    }
    Copy-Item -LiteralPath (Join-Path $release 'examples/skills') -Destination $library -Recurse
    Copy-Item -LiteralPath (Resolve-Path -LiteralPath $PreviousScript).Path -Destination (Join-Path $old 'skill-hub.ps1')
    Copy-Item -LiteralPath (Join-Path $release 'skill-hub.ps1') -Destination (Join-Path $new 'skill-hub.ps1')
    [IO.File]::WriteAllText($codex, "Original Codex notes`r`n", $utf8)
    [IO.File]::WriteAllText($dsh, "Original DSH notes`r`n", $utf8)
    $settings = ConvertTo-Json -Depth 4 -InputObject @{
        skillsRoot = $library; hubDir = Join-Path $work 'shared index'
        instructionTargets = @(@{ label = 'Codex fixture'; path = $codex }, @{ label = 'DSH fixture'; path = $dsh })
    }
    foreach ($package in @($old, $new)) {
        [IO.File]::WriteAllText((Join-Path $package 'skill-hub.config.json'), $settings, $utf8)
    }
    Invoke-Package $old @('index') | Out-Null
    Invoke-Package $old @('install') | Out-Null
    $newTool = Join-Path $new 'skill-hub.ps1'
    $oldCodex = (Get-FileHash -LiteralPath $codex).Hash
    $oldDshRules = [IO.File]::ReadAllText($dsh)
    $oldDshPrefix = $oldDshRules.Split('<')[0]
    Assert-Legacy 'The public baseline installs into both isolated instruction files' (
        [IO.File]::ReadAllText($codex).Contains('<!-- SKILL-HUB:BEGIN ') -and
        $oldDshRules.Contains('<!-- SKILL-HUB:BEGIN ') -and $oldDshRules.Contains('skill-hub.ps1 find'))
    [IO.File]::WriteAllText($override, "Team Codex override`r`n", $utf8)
    Invoke-Package $new @('index') | Out-Null
    Invoke-Package $new @('install') | Out-Null
    $dshRules = [IO.File]::ReadAllText($dsh)
    $activeCodex = [IO.File]::ReadAllText($override)
    Assert-Legacy 'An old DSH block is replaced and a new Codex override wins without changing the base file' (
        $dshRules.StartsWith($oldDshPrefix) -and $dshRules.Contains($newTool) -and
        ([regex]::Matches($dshRules, 'SKILL-HUB:BEGIN')).Count -eq 1 -and
        $activeCodex.StartsWith("Team Codex override`r`n") -and $activeCodex.Contains($newTool) -and
        (Get-FileHash -LiteralPath $codex).Hash -ceq $oldCodex)
    $beforeRepeat = (Get-FileHash -LiteralPath @($override, $dsh)).Hash -join ','
    Invoke-Package $new @('install') | Out-Null
    Assert-Legacy 'Updating legacy guidance repeatedly preserves bytes and discovers the sample skill' (
        ((Get-FileHash -LiteralPath @($override, $dsh)).Hash -join ',') -ceq $beforeRepeat -and
        (Invoke-Package $new @('find', '会议纪要', '-Json') | ConvertFrom-Json).skills[0].name -eq 'meeting-actions')
    $savedProfile = $env:USERPROFILE
    $savedCodexHome = $env:CODEX_HOME
    $savedDshHome = $env:DSH_HOME
    try {
        $env:USERPROFILE = Join-Path $work 'default profile'
        $env:CODEX_HOME = Join-Path $work 'custom Codex [dev] home'
        $env:DSH_HOME = Join-Path $work "custom DSH team's home"
        $currentHub = Join-Path $work 'current index [fixture]'
        Invoke-Package $new @('index', '-Hub', $currentHub) | Out-Null
        $secondLibrary = Join-Path $work 'different skill library'
        [IO.Directory]::CreateDirectory($secondLibrary) | Out-Null
        $ErrorActionPreference = 'Continue'
        try {
            $badSync = & $engine -NoProfile -ExecutionPolicy Bypass -File $newTool sync -Clients dsh -All -Check -Root $secondLibrary -Hub $currentHub 2>&1
            $badExit = $LASTEXITCODE
        } finally { $ErrorActionPreference = 'Stop' }
        Assert-Legacy 'Global sync rejects an index from a different skill library before making junctions' (
            $badExit -eq 1 -and ($badSync -join [Environment]::NewLine) -match 'different skill root' -and
            -not (Test-Path -LiteralPath (Join-Path $env:DSH_HOME 'skills')) -and
            -not (Test-Path -LiteralPath (Join-Path $currentHub 'skill-hub')))
        Invoke-Package $new @('sync', '-Clients', 'codex', '-Check', '-Hub', $currentHub) | Out-Null
        Invoke-Package $new @('sync', '-Clients', 'dsh', '-Check', '-Hub', $currentHub) | Out-Null
        $codexLink = Get-Item -LiteralPath (Join-Path $env:CODEX_HOME 'skills/skill-hub')
        $dshLink = Get-Item -LiteralPath (Join-Path $env:DSH_HOME 'skills/skill-hub')
        $router = Join-Path $currentHub 'skill-hub'
        Assert-Legacy 'Codex and DSH router junctions follow their custom client homes' (
            $codexLink.LinkType -eq 'Junction' -and @($codexLink.Target) -contains $router -and
            $dshLink.LinkType -eq 'Junction' -and @($dshLink.Target) -contains $router -and
            -not (Test-Path -LiteralPath (Join-Path $env:USERPROFILE '.codex/skills/skill-hub')) -and
            -not (Test-Path -LiteralPath (Join-Path $env:USERPROFILE '.dsh/skills/skill-hub')))
        [IO.Directory]::Delete($codexLink.FullName, $false)
        [IO.Directory]::Delete($dshLink.FullName, $false)
        $previousRouter = Join-Path $work 'previous DSH router'
        [IO.Directory]::CreateDirectory($previousRouter) | Out-Null
        New-Item -ItemType Junction -Path $dshLink.FullName -Target $previousRouter | Out-Null
        $syncPreview = & $engine -NoProfile -ExecutionPolicy Bypass -File $newTool sync -Clients dsh -DryRun -Check -Hub $currentHub
        $previewExit = $LASTEXITCODE
        $oldJunction = Get-Item -LiteralPath $dshLink.FullName -Force
        Assert-Legacy 'Sync preflight reports a junction to a different source and preserves it' (
            $previewExit -eq 1 -and ($syncPreview -join [Environment]::NewLine) -match '冲突 1' -and
            @($oldJunction.Target) -contains $previousRouter)
        [IO.Directory]::Delete($oldJunction.FullName, $false)
    } finally {
        $env:USERPROFILE = $savedProfile
        $env:CODEX_HOME = $savedCodexHome
        $env:DSH_HOME = $savedDshHome
    }
    Write-Host "Passed $script:checks legacy checks."
} finally {
    $item = Get-Item -LiteralPath $work -Force -ErrorAction SilentlyContinue
    if ($item -and $item.Parent.FullName -eq $temp -and $item.Name -cmatch '^skill-hub-legacy-[a-f0-9]{32}$' -and
        -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Remove-Item -LiteralPath $item.FullName -Recurse -Force
    }
}
