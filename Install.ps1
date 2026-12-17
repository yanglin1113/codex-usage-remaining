[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$marketplaceName = 'usage-remaining-package'
$pluginSelector = "usage-remaining@$marketplaceName"
$packageMarketplace = Join-Path $PSScriptRoot 'payload\marketplace'
$installRoot = Join-Path $env:LOCALAPPDATA 'UsageRemainingPlugin'
$marketplaceRoot = Join-Path $installRoot 'marketplace'
$pluginRoot = Join-Path $marketplaceRoot 'plugins\usage-remaining'
$dataDirectory = Join-Path $env:USERPROFILE (
    ".codex\plugins\data\usage-remaining-$marketplaceName"
)

function Get-CodexCommand {
    foreach ($name in @('codex.cmd', 'codex.exe', 'codex')) {
        $command = Get-Command $name -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($null -ne $command) { return $command.Source }
    }
    throw 'Codex CLI was not found. Install or update Codex, then try again.'
}

function Invoke-Codex {
    param(
        [Parameter(Mandatory)] [string]$CommandPath,
        [Parameter(Mandatory)] [string[]]$Arguments
    )

    & $CommandPath @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "Codex command failed with exit code $LASTEXITCODE."
    }
}

if (-not (Test-Path (Join-Path $packageMarketplace '.agents\plugins\marketplace.json'))) {
    throw 'The installer payload is incomplete.'
}

$codexCommand = Get-CodexCommand
New-Item -ItemType Directory -Path $marketplaceRoot -Force | Out-Null
Copy-Item -Path (Join-Path $packageMarketplace '*') `
    -Destination $marketplaceRoot -Recurse -Force

$marketplaceJson = & $codexCommand plugin marketplace list --json
if ($LASTEXITCODE -ne 0) {
    throw 'Could not read the configured Codex marketplaces.'
}
$configured = ($marketplaceJson | Out-String | ConvertFrom-Json).marketplaces |
    Where-Object { $_.name -eq $marketplaceName } |
    Select-Object -First 1

if ($null -eq $configured) {
    Invoke-Codex -CommandPath $codexCommand `
        -Arguments @('plugin', 'marketplace', 'add', $marketplaceRoot)
}
elseif ([IO.Path]::GetFullPath($configured.root) -ne [IO.Path]::GetFullPath($marketplaceRoot)) {
    throw "Marketplace '$marketplaceName' already exists at another location."
}

New-Item -ItemType Directory -Path $dataDirectory -Force | Out-Null
$env:PLUGIN_DATA = $dataDirectory
# Replace a live previous version before Codex cleans up its cached files.
& (Join-Path $pluginRoot 'scripts\stop-overlay.ps1')
Invoke-Codex -CommandPath $codexCommand `
    -Arguments @('plugin', 'add', $pluginSelector)

$env:PLUGIN_ROOT = $pluginRoot
$env:PLUGIN_DATA = $dataDirectory
$launcher = Join-Path $pluginRoot 'scripts\start-overlay-task.vbs'
$wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
$launchProcess = Start-Process -FilePath $wscript `
    -ArgumentList @('//B', '//Nologo', ('"{0}"' -f $launcher)) `
    -Wait -PassThru
if ($launchProcess.ExitCode -ne 0) {
    throw "Overlay startup failed with exit code $($launchProcess.ExitCode)."
}

Write-Host ''
Write-Host 'Usage Remaining is installed.' -ForegroundColor Green
Write-Host "Installed files: $installRoot"
Write-Host 'Restart Codex and create a new task to load the plugin hook.'
