[CmdletBinding()]
param([string]$Destination)

$ErrorActionPreference = 'Stop'
if (-not $Destination) {
    $Destination = Join-Path ([IO.Path]::GetTempPath()) ('skill-hub-demo-' + [guid]::NewGuid().ToString('N'))
}
$Destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
$release = Split-Path -Parent $PSScriptRoot
$tool = Join-Path $Destination 'skill-hub.ps1'
$project = Join-Path $Destination 'sample project'
$engine = (Get-Process -Id $PID).Path

function Invoke-DemoHub {
    param([string[]]$Arguments)
    $output = & $engine -NoProfile -ExecutionPolicy Bypass -File $tool @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Sample command failed: $($Arguments[0])." }
    $output -join "`n"
}

# New-Item without -Force rejects an existing destination.
New-Item -ItemType Directory -Path $Destination | Out-Null
New-Item -ItemType Directory -Path $project | Out-Null
Copy-Item -LiteralPath (Join-Path $release 'skill-hub.ps1') -Destination $tool
Copy-Item -LiteralPath $PSScriptRoot -Destination (Join-Path $Destination 'examples') -Recurse
Copy-Item -LiteralPath (Join-Path $Destination 'examples/skill-hub.demo.json') -Destination (Join-Path $Destination 'skill-hub.config.json')
Invoke-DemoHub @('index') | Out-Null
Invoke-DemoHub @('install', '-Project', $project) | Out-Null
$launch = Invoke-DemoHub @('doctor', '-Project', $project, '-Launch', '-Cases',
    (Join-Path $Destination 'examples/routing-cases.demo.json'), '-Check', '-Json') | ConvertFrom-Json
$decision = Invoke-DemoHub @('route', '请把这段会议纪要整理成会后待办。') | ConvertFrom-Json
ConvertTo-Json -InputObject ([pscustomobject]@{
    schema = 'skill-hub.demo-setup.v1'; project = $project; tool = $tool
    ready = $launch.ready; linked = @($launch.links | Where-Object status -eq 'linked').Count
    casesPassed = $launch.launch.caseCheck.passed; sampleDecision = $decision.status; sampleSkill = $decision.selected.id
}) -Depth 4
