# LLM Harness - installer
# Creates the "LLM Harness" Start Menu shortcut and prepares the config files.
# Re-run it any time (e.g. after moving the folder) to refresh the shortcut.
#
# Usage:  powershell -ExecutionPolicy Bypass -File .\install.ps1 [-DesktopShortcut]

param(
    [switch]$DesktopShortcut
)

$ErrorActionPreference = 'Stop'
$Root    = $PSScriptRoot
$Launcher = Join-Path $Root 'start-llm-harness.ps1'
if (-not (Test-Path -LiteralPath $Launcher)) { throw "start-llm-harness.ps1 not found next to install.ps1" }

# ---- First-run config files ----
$modelFile = Join-Path $Root 'model.txt'
$example   = Join-Path $Root 'model.example.txt'
if (-not (Test-Path -LiteralPath $modelFile) -and (Test-Path -LiteralPath $example)) {
    Copy-Item -LiteralPath $example -Destination $modelFile
    Write-Host "Created model.txt from model.example.txt - edit it to change the model." -ForegroundColor Cyan
}

# ---- Check for llama (llama.cpp) ----
$llama = @(
    "$env:LOCALAPPDATA\Microsoft\WindowsApps\llama.exe",
    "$env:LOCALAPPDATA\llama-app\llama.exe",
    "$env:LOCALAPPDATA\llama-app\llama-server.exe"
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $llama) {
    $cmd = Get-Command llama.exe, llama-server.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $llama = $cmd.Source }
}
if ($llama) {
    Write-Host "Found llama: $llama" -ForegroundColor Green
} else {
    Write-Host "llama.exe was not found." -ForegroundColor Yellow
    Write-Host "Install llama.cpp's CLI in PowerShell first:" -ForegroundColor Yellow
    Write-Host "  irm https://llama.app/install.ps1 | iex" -ForegroundColor White
}

# ---- Create shortcut(s) ----
$powershellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -LiteralPath $powershellExe)) { $powershellExe = (Get-Command powershell.exe).Source }

$chromeIcon = @(
    "${env:ProgramFiles}\Google\Chrome\Application\chrome.exe",
    "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
    "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe"
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
$icon = if ($chromeIcon) { "$chromeIcon,0" } else { "$powershellExe,0" }

function New-HarnessShortcut([string]$Path) {
    $ws = New-Object -ComObject WScript.Shell
    $lnk = $ws.CreateShortcut($Path)
    $lnk.TargetPath       = $powershellExe
    $lnk.Arguments        = "-NoProfile -ExecutionPolicy Bypass -File `"$Launcher`""
    $lnk.WorkingDirectory = $Root
    $lnk.WindowStyle      = 1
    $lnk.IconLocation     = $icon
    $lnk.Description      = "Start the local LLM server with the Hugging Face model in model.txt and open the chat harness in Chrome"
    $lnk.Save()
}

$startMenuDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
$startLnk = Join-Path $startMenuDir 'LLM Harness.lnk'
New-HarnessShortcut $startLnk
Write-Host "Start Menu shortcut created: $startLnk" -ForegroundColor Green

if ($DesktopShortcut) {
    $desktop = [Environment]::GetFolderPath('Desktop')
    $deskLnk = Join-Path $desktop 'LLM Harness.lnk'
    New-HarnessShortcut $deskLnk
    Write-Host "Desktop shortcut created: $deskLnk" -ForegroundColor Green
}

Write-Host ""
Write-Host "Done. Open 'LLM Harness' from the Start Menu." -ForegroundColor Cyan
Write-Host "To change the model, edit: $modelFile" -ForegroundColor Cyan
