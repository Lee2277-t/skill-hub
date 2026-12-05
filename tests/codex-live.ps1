#Requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('meeting', 'release', 'ambiguous', 'unrelated', 'all')][string]$Case = 'meeting',
    [ValidateRange(15, 300)][int]$TimeoutSeconds = 90,
    [string]$Model,
    [string]$CodexExecutable = 'codex.exe'
)

$ErrorActionPreference = 'Stop'
$codex = (Get-Command -Name $CodexExecutable -CommandType Application -ErrorAction Stop).Source
if ([IO.Path]::GetExtension($codex) -ine '.exe') { throw 'Provide the native Windows codex.exe, not a shell wrapper.' }
$engine = (Get-Process -Id $PID).Path
$release = Split-Path -Parent $PSScriptRoot
$temp = (Get-Item -LiteralPath ([IO.Path]::GetTempPath())).FullName
$work = Join-Path $temp ('skill-hub-codex-live-' + [guid]::NewGuid().ToString('N'))
$project = Join-Path $work 'sample project'
$tool = Join-Path $work 'skill-hub.ps1'
$links = Join-Path $project '.agents/skills'
$cases = [ordered]@{
    meeting = @{
        task = '把这段会议纪要整理成会后待办，写清负责人和日期。林澄周三前校对虚构片单，周雨周五前整理反馈。只输出汇总。'
        route = 'matched'; id = '协作\meeting-actions'; marker = '[DEMO-MEETING]'
    }
    release = @{
        task = '给一个虚构的软件版本做发布检查，仅做技术验收。列出发布后验证和回滚条件。'
        route = 'matched'; id = '发布\release-checklist'; marker = '[DEMO-RELEASE]'
    }
    ambiguous = @{
        task = '帮我给一个虚构的软件版本做发布检查。'
        route = 'ambiguous'
    }
    unrelated = @{
        task = '为虚构实验室写一条植物拉丁学名排版规范，举一个属名和种加词的例子。'
        route = 'no-match'
    }
}

function Invoke-FixtureHub {
    param([string[]]$Arguments)
    $nativeOutput = & $engine -NoProfile -ExecutionPolicy Bypass -File $tool @Arguments 2>&1
    [pscustomobject]@{ code = $LASTEXITCODE; output = $nativeOutput -join "`n" }
}

function Test-CodexCase {
    param([string]$Name, $Test)

    $trace = Join-Path $work "mcp-$Name.jsonl"
    $serverArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tool, 'mcp', '-Evidence', $trace)
    $start = [Diagnostics.ProcessStartInfo]::new($codex)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    $start.StandardErrorEncoding = [Text.Encoding]::UTF8
    $start.WorkingDirectory = $project
    $arguments = @(
        'exec', '--ignore-user-config', '--ephemeral', '--json', '--skip-git-repo-check', '--sandbox', 'read-only',
        '-C', $project,
        '-c', ('mcp_servers.skill_hub.command=' + (ConvertTo-Json -InputObject $engine -Compress)),
        '-c', ('mcp_servers.skill_hub.args=' + (ConvertTo-Json -InputObject $serverArgs -Compress)),
        '-c', 'mcp_servers.skill_hub.startup_timeout_sec=15',
        '-c', 'model_reasoning_effort="low"'
    )
    if ($Model) { $arguments += @('-m', $Model) }
    $arguments += $Test.task
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($start)
    try {
        $process.StandardInput.Close()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $timedOut = -not $process.WaitForExit($TimeoutSeconds * 1000)
        if ($timedOut) {
            try { $process.Kill($true) }
            catch [InvalidOperationException] { if (-not $process.HasExited) { throw } }
            if (-not $process.WaitForExit(5000)) { throw 'The timed-out Codex process did not exit.' }
        }
        $exitCode = if ($timedOut) { $null } else { $process.ExitCode }
        $raw = if ($stdout.Wait(5000)) { $stdout.GetAwaiter().GetResult() } else { '' }
        $events = @(foreach ($line in ($raw -split '\r?\n')) {
            if (-not $line.Trim()) { continue }
            try { ConvertFrom-Json -InputObject $line -ErrorAction Stop } catch {
                # Human-readable diagnostics are outside the JSON event stream.
            }
        })
        $null = $stderr.Wait(5000)
    } finally { $process.Dispose() }

    $record = @()
    $verification = $null
    if (Test-Path -LiteralPath $trace -PathType Leaf) {
        try {
            foreach ($line in (Get-Content -LiteralPath $trace -Encoding utf8)) {
                $record += ConvertFrom-Json -InputObject $line
            }
            $checkArgs = @('evidence-check', $trace, $Test.route)
            if ($Test.id) { $checkArgs += $Test.id }
            $verified = Invoke-FixtureHub $checkArgs
            if ($verified.code -in @(0, 1) -and $verified.output.StartsWith('{')) {
                $verification = ConvertFrom-Json -InputObject $verified.output
            }
        } catch {
            $verification = [pscustomobject]@{ ok = $false; result = 'invalid-recording' }
        }
    }
    $completed = $events.type -contains 'turn.completed'
    $final = @($events | Where-Object { $_.type -eq 'item.completed' -and $_.item.type -eq 'agent_message' })[-1].item.text
    $modelDiagnostics = @($events | Where-Object type -in @('error', 'turn.failed'))
    $transportTimeout = @($modelDiagnostics | Where-Object { ($_.message + $_.error.message) -match 'timed?\s*out|timeout' }).Count -gt 0
    $adopted = if ($Test.marker) { [bool]($final -and $final.Contains($Test.marker)) }
    elseif ($Test.route -eq 'ambiguous') { [bool]($final -match '[？?]' -and $final -notmatch '\[DEMO-') }
    else { [bool]($final -and $final -notmatch '\[DEMO-') }
    $mcpStarted = $record.event -contains 'start'
    $mcpInitialized = $record.event -contains 'initialize'
    $state = if (-not $mcpInitialized) { 'mcp-not-initialized' }
    elseif ($timedOut) { 'turn-timeout' }
    elseif (-not $completed -or $exitCode -ne 0) { 'turn-incomplete' }
    elseif (-not $verification.ok) { 'evidence-failed' }
    elseif (-not $adopted) { 'response-failed' }
    else { 'passed' }
    return [pscustomobject]@{
        case = $Name; state = $state; exitCode = $exitCode; timedOut = $timedOut
        mcpStarted = $mcpStarted; mcpInitialized = $mcpInitialized; turnCompleted = $completed; transportTimeout = $transportTimeout
        evidence = $verification; responsePassed = $adopted
    }
}

try {
    $fixture = & $engine -NoProfile -ExecutionPolicy Bypass -File (Join-Path $release 'examples/setup-demo.ps1') -Destination $work
    if ($LASTEXITCODE -ne 0) { throw 'Could not prepare the isolated sample project.' }
    $setup = $fixture | ConvertFrom-Json
    if (-not $setup.ready) { throw 'The isolated sample failed its offline launch check.' }
    $selected = if ($Case -eq 'all') { @($cases.Keys) } else { @($Case) }
    $results = @(foreach ($name in $selected) { Test-CodexCase $name $cases[$name] })
    $ok = @($results | Where-Object state -ne 'passed').Count -eq 0
    ConvertTo-Json -InputObject ([pscustomobject]@{
        schema = 'skill-hub.codex-live.v1'; ok = $ok; offlineCases = $setup.casesPassed; cases = $results
    }) -Depth 6
    if (-not $ok) { exit 1 }
} finally {
    $item = Get-Item -LiteralPath $work -Force -ErrorAction SilentlyContinue
    if ($item -and $item.Parent.FullName -eq $temp -and $item.Name -match '^skill-hub-codex-live-[a-f0-9]{32}$' -and
        -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        if (Test-Path -LiteralPath $links -PathType Container) {
            foreach ($junction in (Get-ChildItem -LiteralPath $links -Directory | Where-Object LinkType -eq 'Junction')) {
                [IO.Directory]::Delete($junction.FullName, $false)
            }
        }
        Remove-Item -LiteralPath $item.FullName -Recurse -Force
    }
}
