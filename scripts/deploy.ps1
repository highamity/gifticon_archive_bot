# Deploy the current origin/main to the QNAP NAS (run from the repo root).
#
#   .\scripts\deploy.ps1              # deploy only if origin/main moved
#   .\scripts\deploy.ps1 -Force       # rebuild + recreate the same commit
#   .\scripts\deploy.ps1 -NoCache     # docker build --no-cache
#   .\scripts\deploy.ps1 -DryRun      # pull + build, leave the container alone
#   .\scripts\deploy.ps1 -Logs        # show the remote deploy log and exit
#
# The script is piped to the NAS over stdin, so PowerShell quoting and CRLF
# line endings cannot corrupt it. Requires an SSH alias "nas" (see ~/.ssh/config).
param(
    [string]$Target = "nas",
    [switch]$Force,
    [switch]$NoCache,
    [switch]$DryRun,
    [switch]$Logs
)

$ErrorActionPreference = "Stop"
$repo = Split-Path -Parent $PSScriptRoot

if ($Logs) {
    & ssh $Target "tail -n 60 /share/homes/highlucky/gifticon_archive_bot/deploy.log"
    exit $LASTEXITCODE
}

$unpushed = & git -C $repo status --porcelain
if ($LASTEXITCODE -ne 0) { throw "not a git repository: $repo" }
if ($unpushed) {
    Write-Warning "Uncommitted changes are NOT deployed. Commit and push first:"
    $unpushed | ForEach-Object { Write-Host "  $_" }
}

$localHead = (& git -C $repo rev-parse HEAD).Trim()
$remoteHead = (& git -C $repo ls-remote origin refs/heads/main | ForEach-Object { ($_ -split "\s+")[0] })
if (-not $remoteHead) { throw "could not read origin/main" }

if ($localHead -ne $remoteHead) {
    Write-Warning "Local HEAD ($localHead) differs from origin/main ($remoteHead)."
    Write-Warning "The NAS deploys origin/main - push first if you want the local commit."
}

$envPrefix = @()
if ($Force) { $envPrefix += "FORCE=1" }
if ($NoCache) { $envPrefix += "NO_CACHE=1" }
if ($DryRun) { $envPrefix += "DRY_RUN=1" }
$remoteCommand = ($envPrefix + @("sh -s")) -join " "

$scriptPath = Join-Path $PSScriptRoot "nas_deploy.sh"
if (-not (Test-Path -LiteralPath $scriptPath)) { throw "missing $scriptPath" }

# Normalise to LF; ssh passes the bytes straight to the remote shell.
$content = (Get-Content -LiteralPath $scriptPath -Raw) -replace "`r`n", "`n"
$temp = Join-Path $env:TEMP "gifticon_nas_deploy.sh"
[System.IO.File]::WriteAllText($temp, $content, (New-Object System.Text.UTF8Encoding($false)))

Write-Host "Deploying origin/main ($remoteHead) to $Target ..."
& cmd.exe /c ('type "{0}" | ssh {1} {2}' -f $temp, $Target, $remoteCommand)
$code = $LASTEXITCODE
Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue
if ($code -ne 0) { throw "deploy failed (exit $code). Run .\scripts\deploy.ps1 -Logs for details." }
