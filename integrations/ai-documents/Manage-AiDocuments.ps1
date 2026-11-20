param(
    [Parameter(Position = 0, Mandatory = $true)]
    [ValidateSet('start', 'stop', 'restart', 'status', 'ready')]
    [string]$Action
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$deployment = 'E:\work\liberchat'
$dockerContext = 'desktop-linux'
$healthUrl = 'http://127.0.0.1:18446/ai-documents/health'
$expected = @{
    'liberchat' = @('api', 'mongodb', 'searxng')
    'liberchat-office-browser' = @('gateway', 'nextcloud', 'nextcloud-cron', 'database', 'documentserver')
    'liberchat-code' = @('api', 'service-worker', 'egress_gateway', 'tool_call_server', 'sandbox-runner', 'file_server', 'redis', 'minio')
}
$chat = @('--env-file', '.env', '-p', 'liberchat', '-f', 'compose.yaml')
$office = @('--env-file', 'office-browser/.env', '-p', 'liberchat-office-browser', '-f', 'compose.office-browser.yaml')
$sandbox = @('--env-file', '.env.code-interpreter', '-p', 'liberchat-code',
    '-f', 'upstream-code-interpreter/docker-compose.yaml', '-f', 'compose.code-interpreter.yaml')

function Invoke-Stack {
    param([string[]]$Stack, [string[]]$Command)
    Set-Location -LiteralPath $deployment
    & docker.exe --context $dockerContext compose @Stack @Command
    if ($LASTEXITCODE -ne 0) {
        throw "Docker Compose failed for $($Stack[3]) ($($Command[0])), exit code $LASTEXITCODE."
    }
}

function Get-DocumentStatus {
    $containers = & docker.exe --context $dockerContext ps --all --filter 'label=com.docker.compose.project' --format '{{json .}}'
    if ($LASTEXITCODE -ne 0) { throw 'Failed to query Docker Desktop containers.' }

    $running = 0
    $ready = @{}
    foreach ($line in $containers) {
        $container = $line | ConvertFrom-Json
        $labels = $container.Labels -split ','
        $project = ($labels -like 'com.docker.compose.project=*' | Select-Object -First 1) -replace '^com.docker.compose.project=', ''
        $service = ($labels -like 'com.docker.compose.service=*' | Select-Object -First 1) -replace '^com.docker.compose.service=', ''
        if ($labels -contains 'com.docker.compose.oneoff=True' -or -not $project -or -not $expected.ContainsKey($project) -or
            $service -notin $expected[$project]) { continue }
        if ($container.State -in @('running', 'restarting', 'paused')) { $running++ }
        if ($container.State -eq 'running' -and $container.HealthStatus -in @('healthy', 'none', '')) {
            $ready["$project/$service"] = $true
        }
    }
    if ($running -eq 0) { return 'stopped' }
    $required = ($expected.Values | ForEach-Object { $_.Count } | Measure-Object -Sum).Sum
    if ($ready.Count -ne $required) { return 'unhealthy' }

    try {
        $health = Invoke-WebRequest -Uri $healthUrl -UseBasicParsing -TimeoutSec 1
        if ($health.Content -ceq 'ai-documents-ready') { return 'running' }
    } catch [System.Net.WebException], [System.Net.Http.HttpRequestException] {
        Write-Verbose $_.Exception.Message
    }
    return 'unhealthy'
}

function Start-Documents {
    Invoke-Stack $sandbox @('up', '-d', '--no-recreate', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '140')
    Invoke-Stack $chat @('up', '-d', '--no-recreate', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '75')
    Invoke-Stack $office @('up', '-d', '--no-recreate', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '240')
    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    do {
        if ((Get-DocumentStatus) -eq 'running') { return }
        Start-Sleep -Seconds 1
    } while ([DateTime]::UtcNow -lt $deadline)
    throw 'The AI Documents gateway or one of its components did not become ready.'
}

function Stop-Documents {
    # Leave Nextcloud running while ONLYOFFICE sends its shutdown callbacks.
    Invoke-Stack $office @('stop', 'documentserver')
    Invoke-Stack $office @('stop')
    Invoke-Stack $chat @('stop')
    Invoke-Stack $sandbox @('stop')
}

switch ($Action) {
    'status' { Get-DocumentStatus }
    'ready' {
        $null = & docker.exe --context $dockerContext info --format '{{.ServerVersion}}' 2>$null
        if ($LASTEXITCODE -eq 0) { 'ready' } else { 'unavailable' }
    }
    'start' { Start-Documents }
    'stop' { Stop-Documents }
    'restart' { Stop-Documents; Start-Documents }
}
