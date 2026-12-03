#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Deploys a new version of a .NET app to IIS with backup, health check and automatic rollback.

.EXAMPLE
  .\deploy.ps1
  .\deploy.ps1 -HealthUrl "http://localhost:8080/weatherforecast"
#>
param(
    [string]$PackagePath = "",   # pipeline mode: folder with the already-built output
    [string]$ProjectPath = "C:\Users\DELL\newprj",   # local mode: build from source
    [string]$SiteName    = "newprj",
    [string]$PoolName    = "newprj",
    [string]$DeployPath  = "C:\inetpub\CrmApi",
    [string]$BackupRoot  = "C:\inetpub\backups",
    [string]$HealthUrl   = "http://localhost:8080/health",
    [int]$KeepBackups    = 5
)

$ErrorActionPreference = "Stop"
Import-Module WebAdministration

function Write-Step($msg) { Write-Host "[$(Get-Date -Format HH:mm:ss)] $msg" -ForegroundColor Cyan }

function Stop-Pool {
    if ((Get-WebAppPoolState $PoolName).Value -ne "Stopped") { Stop-WebAppPool $PoolName }
    while ((Get-WebAppPoolState $PoolName).Value -ne "Stopped") { Start-Sleep -Seconds 1 }
}

function Start-Pool {
    if ((Get-WebAppPoolState $PoolName).Value -ne "Started") { Start-WebAppPool $PoolName }
}

function Sync-Folder($From, $To) {
    # /MIR mirrors the folder; /XD logs keeps the logs folder untouched
    robocopy $From $To /MIR /XD logs /NFL /NDL /NJH /NJS /NP | Out-Null
    # Robocopy exit codes 0-7 are success, 8 or higher is failure
    if ($LASTEXITCODE -ge 8) { throw "Robocopy failed with exit code $LASTEXITCODE" }
}

function Test-Health {
    for ($i = 1; $i -le 5; $i++) {
        try {
            $r = Invoke-WebRequest $HealthUrl -UseBasicParsing -TimeoutSec 10
            if ($r.StatusCode -eq 200) { return $true }
        } catch {
            Write-Host "  Attempt $i failed: $($_.Exception.Message)" -ForegroundColor Yellow
        }
        Start-Sleep -Seconds 3
    }
    return $false
}

$stamp  = Get-Date -Format "yyyyMMdd-HHmmss"
$backup = Join-Path $BackupRoot $stamp

# 1. Get the build: use the CI artifact if given, otherwise publish locally
if ($PackagePath) {
    Write-Step "Using pre-built package from $PackagePath"
    if (-not (Test-Path (Join-Path $PackagePath "web.config"))) {
        throw "Package at $PackagePath has no web.config. Aborting before touching the server."
    }
    $stage = $PackagePath
    $builtHere = $false
} else {
    $stage = Join-Path $env:TEMP "publish-$stamp"
    Write-Step "Publishing to staging folder $stage"
    dotnet publish $ProjectPath -c Release -o $stage --nologo
    if ($LASTEXITCODE -ne 0) { throw "Build failed. Nothing was changed on the server." }
    $builtHere = $true
}

# 2. Back up the live folder
Write-Step "Backing up $DeployPath to $backup"
New-Item -ItemType Directory -Path $backup -Force | Out-Null
Sync-Folder $DeployPath $backup

# 3-6. Stop pool, copy files, start pool, health check
try {
    Write-Step "Stopping app pool $PoolName"
    Stop-Pool

    Write-Step "Copying new build to $DeployPath"
    Sync-Folder $stage $DeployPath

    Write-Step "Starting app pool $PoolName"
    Start-Pool

    Write-Step "Running health check: $HealthUrl"
    if (-not (Test-Health)) { throw "Health check failed" }

    Write-Host "DEPLOYMENT SUCCEEDED ($stamp)" -ForegroundColor Green
}
catch {
    # 7. Roll back to the backup
    Write-Host "DEPLOYMENT FAILED: $($_.Exception.Message)" -ForegroundColor Red
    Write-Step "Rolling back to $backup"
    Stop-Pool
    Sync-Folder $backup $DeployPath
    Start-Pool

    if (Test-Health) {
        Write-Host "ROLLBACK SUCCEEDED. Previous version is serving traffic." -ForegroundColor Yellow
    } else {
        Write-Host "ROLLBACK ALSO FAILED. Manual intervention needed." -ForegroundColor Red
    }
    exit 1
}
finally {
    if ($builtHere) { Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue }
}

# 8. Keep only the most recent backups
Get-ChildItem $BackupRoot -Directory |
    Sort-Object Name -Descending |
    Select-Object -Skip $KeepBackups |
    Remove-Item -Recurse -Force
