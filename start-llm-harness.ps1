# LLM Harness launcher
# Lightweight local LLM setup: one PowerShell script + llama.cpp's built-in chat UI (no Electron, no Python, no Docker).
#   1. Checks your hardware against the model size
#   2. Starts a local llama.cpp server with the Hugging Face model listed in model.txt
#   3. Opens the chat UI in Chrome once the server is ready
#
# Usage:  start-llm-harness.ps1 [-Model "<hf link | user/repo[:quant] | local.gguf>"] [-Port 8080] [-NoBrowser]

param(
    [string]$Model,
    [int]$Port = 8080,
    [switch]$NoBrowser
)

$ErrorActionPreference = 'Stop'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }

$Root   = $PSScriptRoot
$LogDir = Join-Path $Root 'logs'
$OutLog = Join-Path $LogDir 'server.out.log'
$ErrLog = Join-Path $LogDir 'server.err.log'
$Url    = "http://127.0.0.1:$Port"

Add-Type -AssemblyName System.Windows.Forms

function Show-Dialog([string]$Text, [string]$Title, [string]$Icon = 'Error') {
    [void][System.Windows.Forms.MessageBox]::Show($Text, $Title, 'OK', $Icon)
}

function Fail([string]$Message) {
    Write-Host ""
    Write-Host "ERROR: $Message" -ForegroundColor Red
    Show-Dialog $Message 'LLM Harness' 'Error'
    exit 1
}

function Get-Health {
    try {
        $r = Invoke-WebRequest -Uri "$Url/health" -UseBasicParsing -TimeoutSec 2
        return [int]$r.StatusCode
    } catch {
        if ($_.Exception.Response) {
            try { return [int]$_.Exception.Response.StatusCode } catch { return 0 }
        }
        return 0
    }
}

function Get-ExitCode($Proc) {
    try { $Proc.Refresh(); if ($null -ne $Proc.ExitCode) { return $Proc.ExitCode } } catch { }
    return 'unknown'
}

function Open-HarnessInChrome {
    $chrome = @(
        "${env:ProgramFiles}\Google\Chrome\Application\chrome.exe",
        "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
        "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe"
    ) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if ($chrome) {
        Start-Process -FilePath $chrome -ArgumentList @('--new-window', $Url)
    } else {
        Start-Process $Url
    }
}

# ---- Log tailing (lets this console show llama-server's output live) ----
$script:LogPositions = @{}
function Write-NewLog([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    if (-not $script:LogPositions.ContainsKey($Path)) { $script:LogPositions[$Path] = [long]0 }
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            if ($fs.Length -lt $script:LogPositions[$Path]) { $script:LogPositions[$Path] = [long]0 }
            [void]$fs.Seek($script:LogPositions[$Path], [System.IO.SeekOrigin]::Begin)
            $sr = New-Object System.IO.StreamReader($fs)
            $chunk = $sr.ReadToEnd()
            $script:LogPositions[$Path] = $fs.Position
            if ($chunk) {
                $chunk = $chunk -replace "`r(?!`n)", "`n"
                Write-Host -NoNewline $chunk
            }
        } finally { $fs.Dispose() }
    } catch { }
}

# ---- Parse the model link ----
function Resolve-ModelSpec([string]$Text) {
    $t = $Text.Trim().Trim('"').Trim("'")
    if (-not $t) { Fail "model.txt is empty. Paste a Hugging Face link (or local .gguf path) into:`n$Root\model.txt" }

    $rx = '(?i)^(https?://)?(www\.)?(huggingface\.co|hf\.co|hf-mirror\.com)/(.+)$'
    if ($t -match $rx) {
        $rest  = ($Matches[4] -split '[?#]')[0].Trim('/')
        $parts = $rest -split '/'
        if ($parts.Length -lt 2) { Fail "Could not understand the Hugging Face link:`n$t" }
        $repo = "$($parts[0])/$($parts[1])"
        if ($parts.Length -ge 5 -and ($parts[2] -eq 'blob' -or $parts[2] -eq 'resolve')) {
            $file = ($parts[4..($parts.Length - 1)] -join '/')
            $file = [System.Uri]::UnescapeDataString($file)
            return @{ Kind = 'hf'; Repo = $repo; File = $file; Quant = ''; Args = @('-hf', $repo, '--hf-file', $file); Label = "$repo / $file" }
        }
        return @{ Kind = 'hf'; Repo = $repo; File = ''; Quant = ''; Args = @('-hf', $repo); Label = $repo }
    }

    if ($t -match '\.gguf$' -and (Test-Path -LiteralPath $t)) {
        $item = Get-Item -LiteralPath $t
        return @{ Kind = 'local'; Path = $item.FullName; File = ''; Quant = ''; Args = @('-m', $item.FullName); Label = $item.Name; SizeBytes = [int64]$item.Length }
    }

    # Short form: user/repo or user/repo:quant
    if ($t -match '^([^/\s]+/[^\s:]+)(?::([^\s:]+))?$') {
        $repo = $Matches[1]; $quant = $Matches[2]
        if ($quant) { return @{ Kind = 'hf'; Repo = $repo; File = ''; Quant = $quant; Args = @('-hf', "$repo`:$quant"); Label = "$repo`:$quant" } }
        return @{ Kind = 'hf'; Repo = $repo; File = ''; Quant = ''; Args = @('-hf', $repo); Label = $repo }
    }

    Fail "Unrecognized model link:`n$t`n`nUse a Hugging Face link like https://huggingface.co/<user>/<repo> or a local .gguf path."
}

# ---- Ask Hugging Face which GGUF file will be used and how big it is ----
function Get-HfModelFile([string]$Repo, [string]$WantedFile, [string]$Quant) {
    $api = "https://huggingface.co/api/models/$Repo`?blobs=true"
    $d = Invoke-RestMethod -Uri $api -Headers @{ 'User-Agent' = 'llm-harness' } -TimeoutSec 20
    $files = @($d.siblings | Where-Object { $_.rfilename -match '(?i)\.gguf$' -and $_.rfilename -notmatch '(?i)mmproj' })
    if ($WantedFile) {
        $hit = $files | Where-Object { $_.rfilename -ieq $WantedFile } | Select-Object -First 1
        if ($hit) { return @{ File = $hit.rfilename; Bytes = [int64]$hit.size; Split = $false } }
        return $null
    }
    if ($files.Count -eq 0) { return $null }

    $q  = if ($Quant) { $Quant } else { 'Q4_K_M' }
    $rx = '(?i)(^|[._-])' + [regex]::Escape($q) + '([._-]|$)'
    $cands = @($files | Where-Object { $_.rfilename -match $rx })
    $usedDefault = $false
    if ($cands.Count -eq 0) {
        $cands = @($files | Sort-Object { [int64]$_.size } | Select-Object -First 1)
        $usedDefault = $true
    }

    # Split GGUF shards (name-00001-of-0000N.gguf): use first shard, sum the sizes
    $first = $cands | Where-Object { $_.rfilename -match '-00001-of-\d+\.gguf$' } | Select-Object -First 1
    if ($first) {
        $prefix = $first.rfilename -replace '-00001-of-\d+\.gguf$', ''
        $shards = @($files | Where-Object { $_.rfilename -like "$prefix-*-of-*.gguf" })
        $sum = ($shards | Measure-Object -Property size -Sum).Sum
        return @{ File = $first.rfilename; Bytes = [int64]$sum; Split = $true; UsedDefault = $usedDefault }
    }

    # If a quant tag matches multiples (e.g. plain + MTP variants), prefer the plain one
    $plain = @($cands | Where-Object { $_.rfilename -notmatch '(?i)mtp' })
    if ($plain.Count -gt 0) { $cands = $plain }
    $pick = $cands | Sort-Object { [int64]$_.size } -Descending | Select-Object -First 1
    return @{ File = $pick.rfilename; Bytes = [int64]$pick.size; Split = $false; UsedDefault = $usedDefault }
}

# ---- Hardware detection ----
# llama.cpp's -hf downloads models into the Hugging Face hub cache.
function Get-CacheDir {
    if ($env:HF_HUB_CACHE) { return $env:HF_HUB_CACHE }
    if ($env:HF_HOME)      { return (Join-Path $env:HF_HOME 'hub') }
    return (Join-Path $env:USERPROFILE '.cache\huggingface\hub')
}

function Get-HardwareInfo {
    $cacheDir = Get-CacheDir
    $hw = @{
        Cpu = ''; RamTotalGB = 0.0; RamFreeGB = 0.0
        GpuName = ''; HasNvidia = $false; VramTotalGB = 0.0; VramFreeGB = 0.0
        DiskFreeGB = 0.0; DiskDrive = 'C:'; CacheDir = $cacheDir
    }
    try {
        $os = Get-CimInstance Win32_OperatingSystem
        $cs = Get-CimInstance Win32_ComputerSystem
        $hw.RamTotalGB = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
        $hw.RamFreeGB  = [math]::Round($os.FreePhysicalMemory / 1MB, 1)
        $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
        if ($cpu) { $hw.Cpu = "$($cpu.Name.Trim()) ($($cpu.NumberOfCores) cores / $($cpu.NumberOfLogicalProcessors) threads)" }
    } catch { }

    $smi = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
    if ($smi) {
        try {
            $out = & $smi.Source --query-gpu=name,memory.total,memory.free --format=csv,noheader,nounits 2>$null
            $lines = @($out | Where-Object { $_ -and $_.Trim() })
            if ($lines.Count -gt 0) {
                $hw.HasNvidia = $true
                $gpus = @(); $tot = 0.0; $free = 0.0
                foreach ($ln in $lines) {
                    $p = $ln -split '\s*,\s*'
                    if ($p.Count -ge 3) {
                        $t = [double]$p[1]; $f = [double]$p[2]
                        $tot += $t; $free += $f
                        $gpus += "$($p[0].Trim()) ($([math]::Round($t / 1024, 1)) GB VRAM, $([math]::Round($f / 1024, 1)) GB free)"
                    }
                }
                $hw.VramTotalGB = [math]::Round($tot / 1024, 1)
                $hw.VramFreeGB  = [math]::Round($free / 1024, 1)
                $hw.GpuName = $gpus -join '; '
            }
        } catch { }
    }
    if (-not $hw.HasNvidia) {
        try {
            $names = @(Get-CimInstance Win32_VideoController | Select-Object -ExpandProperty Name)
            if ($names.Count -gt 0) { $hw.GpuName = ($names -join '; ') + ' (no NVIDIA CUDA GPU detected)' }
        } catch { }
    }

    $drive = $hw.CacheDir.Substring(0, 1).ToUpper()
    $hw.DiskDrive = "${drive}:"
    try {
        $drv = Get-PSDrive -Name $drive -ErrorAction Stop
        $hw.DiskFreeGB = [math]::Round($drv.Free / 1GB, 1)
    } catch { }
    return $hw
}

function Test-ModelInCache([string]$Repo, [string]$FileName) {
    if (-not $Repo -or -not $FileName) { return $false }
    $repoDir = Join-Path (Get-CacheDir) ('models--' + ($Repo -replace '/', '--'))
    if (-not (Test-Path -LiteralPath $repoDir)) { return $false }
    $leaf = Split-Path -Leaf $FileName
    try {
        $hit = Get-ChildItem -LiteralPath $repoDir -Recurse -File -Filter $leaf -ErrorAction SilentlyContinue | Select-Object -First 1
        return [bool]$hit
    } catch { return $false }
}

# ---- Compatibility report ----
function Show-Compatibility($Spec, $Hw, [int64]$SizeBytes, [bool]$NeedsDownload, [string]$ResolvedFile) {
    $sizeGB = if ($SizeBytes -gt 0) { $SizeBytes / 1GB } else { 0.0 }
    $warnings = @()
    $level = 'UNKNOWN'
    $summary = ''

    Write-Host ""
    Write-Host "Hardware check" -ForegroundColor Cyan
    Write-Host "----------------------------------------------------------------"
    if ($Hw.Cpu)       { Write-Host ("  CPU   : " + $Hw.Cpu) }
    if ($Hw.GpuName)   { Write-Host ("  GPU   : " + $Hw.GpuName) }
    else               { Write-Host "  GPU   : none detected" }
    Write-Host ("  RAM   : {0} GB total, {1} GB free" -f $Hw.RamTotalGB, $Hw.RamFreeGB)
    Write-Host ("  Disk  : {0} GB free on {1} (model cache: {2})" -f $Hw.DiskFreeGB, $Hw.DiskDrive, $Hw.CacheDir)
    if ($SizeBytes -gt 0) {
        $dl = if ($NeedsDownload) { 'download needed' } else { 'already cached' }
        $shownName = if ($ResolvedFile) { Split-Path -Leaf $ResolvedFile } else { $Spec.Label }
        Write-Host ("  Model : {0} (~{1} GB, {2})" -f $shownName, [math]::Round($sizeGB, 2), $dl)
    } else {
        Write-Host ("  Model : {0} (size unknown - Hugging Face API unreachable or gated repo)" -f $Spec.Label)
    }
    Write-Host "----------------------------------------------------------------"

    if ($SizeBytes -gt 0) {
        $overhead = 0.7   # llama.cpp runtime + small context/KV cache
        if ($Hw.HasNvidia) {
            if ($sizeGB + $overhead -le $Hw.VramFreeGB) {
                $level = 'EXCELLENT'; $summary = 'Fits fully in GPU VRAM - fast.'
            } elseif ($sizeGB + 0.3 -le $Hw.VramTotalGB) {
                $level = 'GOOD'; $summary = 'Fits in VRAM, but free VRAM is tight - close other GPU apps; a few layers may use CPU/RAM.'
            } elseif ($sizeGB -le ($Hw.VramFreeGB + $Hw.RamFreeGB * 0.7)) {
                $level = 'FAIR'; $summary = "Will split between GPU and RAM (CPU offload) - works, but slower."
            } elseif ($sizeGB -le ($Hw.VramTotalGB + $Hw.RamTotalGB * 0.7)) {
                $level = 'POOR'; $summary = 'Needs most of your RAM (heavy CPU offload) - expect slow generation.'
            } else {
                $level = 'NOT COMPATIBLE'; $summary = 'Model is larger than your total GPU VRAM + system RAM.'
                $warnings += $summary
            }
        } else {
            if ($sizeGB + $overhead -le $Hw.RamFreeGB) {
                $level = 'FAIR (CPU only)'; $summary = 'No NVIDIA GPU detected - runs on CPU; fine for small models.'
            } elseif ($sizeGB -le $Hw.RamTotalGB * 0.7) {
                $level = 'POOR (CPU only)'; $summary = 'No NVIDIA GPU detected and the model is large - expect very slow CPU inference.'
            } else {
                $level = 'NOT COMPATIBLE'; $summary = 'Model is too large for your system RAM (and no NVIDIA GPU was detected).'
                $warnings += $summary
            }
        }

        if ($NeedsDownload -and $Hw.DiskFreeGB -gt 0 -and $Hw.DiskFreeGB -lt ($sizeGB + 2.0)) {
            $warnings += ("Low disk space on {0}: {1} GB free, need ~{2} GB (model {3} GB + 2 GB buffer)." -f $Hw.DiskDrive, $Hw.DiskFreeGB, [math]::Round($sizeGB + 2.0, 1), [math]::Round($sizeGB, 1))
            if ($level -ne 'NOT COMPATIBLE') { $level = 'NOT RECOMMENDED (low disk)' }
        }
    }

    switch -Wildcard ($level) {
        'EXCELLENT*' { Write-Host ("  Result: {0} - {1}" -f $level, $summary) -ForegroundColor Green }
        'GOOD*'      { Write-Host ("  Result: {0} - {1}" -f $level, $summary) -ForegroundColor Green }
        'FAIR*'      { Write-Host ("  Result: {0} - {1}" -f $level, $summary) -ForegroundColor Yellow }
        'POOR*'      { Write-Host ("  Result: {0} - {1}" -f $level, $summary) -ForegroundColor Yellow }
        'NOT*'       { Write-Host ("  Result: {0} - {1}" -f $level, $summary) -ForegroundColor Red }
        default      { Write-Host "  Result: skipped (model size unknown)" -ForegroundColor DarkGray }
    }
    foreach ($w in $warnings) { Write-Host ("  ! " + $w) -ForegroundColor Red }
    Write-Host ""

    $level -match '^(NOT|POOR)'
}

# ---- Already running / already loading? Just open Chrome ----
$health = Get-Health
if ($health -eq 200) {
    Write-Host "LLM server is already running at $Url - opening Chrome..."
    if (-not $NoBrowser) { Open-HarnessInChrome }
    exit 0
}
if ($health -eq 503) {
    Write-Host "LLM server is already loading at $Url - waiting for it to become ready..."
    while ($true) {
        Start-Sleep -Seconds 2
        $h = Get-Health
        if ($h -eq 200) {
            Write-Host "Server is ready - opening Chrome..."
            if (-not $NoBrowser) { Open-HarnessInChrome }
            exit 0
        }
        if ($h -eq 0) { Fail "A server was loading on port $Port but is no longer reachable." }
    }
}

# ---- Single instance guard (another launcher may still be downloading/loading) ----
$createdNew = $false
$script:LauncherMutex = New-Object System.Threading.Mutex($true, 'Local\LLMHarnessLauncher', [ref]$createdNew)
if (-not $createdNew) {
    Write-Host "LLM Harness is already starting up or running in another window." -ForegroundColor Yellow
    Write-Host "Wait for the server to finish downloading/loading - Chrome opens automatically when it is ready." -ForegroundColor Yellow
    [void][System.Windows.Forms.MessageBox]::Show("LLM Harness is already starting up or running in another window.`n`nWait for the server to finish downloading/loading - Chrome opens automatically when it is ready.", 'LLM Harness', 'OK', 'Information')
    exit 0
}

# ---- Locate llama ----
$llama = @(
    "$env:LOCALAPPDATA\Microsoft\WindowsApps\llama.exe",
    "$env:LOCALAPPDATA\llama-app\llama.exe",
    "$env:LOCALAPPDATA\llama-app\llama-server.exe",
    "$env:LOCALAPPDATA\Microsoft\WindowsApps\llama-server.exe"
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $llama) {
    $cmd = Get-Command llama.exe, llama-server.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $llama = $cmd.Source }
}
if (-not $llama) {
    Fail "llama.exe was not found. Install it in PowerShell with:`nirm https://llama.app/install.ps1 | iex"
}

# ---- Read model link ----
if (-not $Model) {
    $modelFile = Join-Path $Root 'model.txt'
    if (-not (Test-Path -LiteralPath $modelFile)) { Fail "Missing $modelFile - paste a Hugging Face model link into it." }
    $Model = (Get-Content -LiteralPath $modelFile | Where-Object { $_.Trim() -and -not $_.TrimStart().StartsWith('#') } | Select-Object -First 1)
}
$spec = Resolve-ModelSpec $Model

# ---- Resolve the exact GGUF file + size from Hugging Face ----
$sizeBytes = 0
if ($spec.Kind -eq 'local') {
    $sizeBytes = $spec.SizeBytes
    $needsDownload = $false
} else {
    $info = $null
    try {
        $info = Get-HfModelFile -Repo $spec.Repo -WantedFile $spec.File -Quant $spec.Quant
    } catch {
        Write-Host "Could not reach the Hugging Face API to check the model size: $($_.Exception.Message)" -ForegroundColor DarkYellow
    }
    if ($info) {
        $sizeBytes = $info.Bytes
        $spec.File = $info.File
        $spec.Args = @('-hf', $spec.Repo, '--hf-file', $info.File)
        $spec.Label = "$($spec.Repo) / $($info.File)"
        if ($info.UsedDefault) { Write-Host "No '$($spec.Quant)' match (or no quant given) - using $($info.File)" -ForegroundColor DarkYellow }
    }
    $needsDownload = -not (Test-ModelInCache $spec.Repo $spec.File)
}

# ---- Hardware compatibility check ----
$hw = Get-HardwareInfo
$risky = Show-Compatibility -Spec $spec -Hw $hw -SizeBytes $sizeBytes -NeedsDownload $needsDownload -ResolvedFile $spec.File
if ($risky) {
    $msg = "Your hardware may struggle with this model:`n`nGPU: $($hw.GpuName)`nVRAM: $($hw.VramTotalGB) GB total / $($hw.VramFreeGB) GB free`nRAM: $($hw.RamTotalGB) GB total / $($hw.RamFreeGB) GB free`nDisk: $($hw.DiskFreeGB) GB free on $($hw.DiskDrive)`nModel: ~$([math]::Round(($sizeBytes / 1GB), 1)) GB`n`nSee the console window for details.`n`nStart anyway?"
    $ans = [System.Windows.Forms.MessageBox]::Show($msg, 'LLM Harness - hardware warning', 'YesNo', 'Warning')
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { Write-Host "Cancelled." -ForegroundColor Yellow; exit 1 }
}

# ---- Read optional extra args ----
$extraLine = ''
$argsFile = Join-Path $Root 'args.txt'
if (Test-Path -LiteralPath $argsFile) {
    $extraLine = (Get-Content -LiteralPath $argsFile | Where-Object { $_.Trim() -and -not $_.TrimStart().StartsWith('#') } | Select-Object -First 1)
}
$extraArgs = @()
if ($extraLine -and $extraLine.Trim()) { $extraArgs = @($extraLine.Trim() -split '\s+' | Where-Object { $_ }) }

$llamaArgs = @('serve') + $spec.Args + @('--host', '127.0.0.1', '--port', "$Port") + $extraArgs

# ---- Start the model server ----
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
Set-Content -LiteralPath $OutLog -Value '' -Encoding UTF8
Set-Content -LiteralPath $ErrLog -Value '' -Encoding UTF8
$script:LogPositions = @{}

try { $Host.UI.RawUI.WindowTitle = "LLM Harness - $($spec.Label) - port $Port" } catch { }

Write-Host "================================================================" -ForegroundColor Cyan
Write-Host " LLM Harness  (llama.cpp server + built-in lightweight web UI)" -ForegroundColor Cyan
Write-Host " Model : $($spec.Label)"
Write-Host " Server: $Url  (chat UI opens in Chrome when ready)"
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "Starting llama-server... (the first launch downloads the model from Hugging Face, this can take a while)" -ForegroundColor DarkGray
Write-Host ""

$argLine = ($llamaArgs | ForEach-Object { if ($_ -match '\s') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' '
$proc = Start-Process -FilePath $llama -ArgumentList $argLine -WorkingDirectory $Root -NoNewWindow -PassThru -RedirectStandardOutput $OutLog -RedirectStandardError $ErrLog

# ---- Wait until the server answers /health with 200 ----
$deadline = (Get-Date).AddMinutes(90)
$started = Get-Date
$nextStatus = $started.AddSeconds(4)
$repoCacheDir = ''
if ($spec.Kind -eq 'hf' -and $spec.Repo) {
    $repoCacheDir = Join-Path (Get-CacheDir) ('models--' + ($spec.Repo -replace '/', '--'))
}
$ready = $false
while ((Get-Date) -lt $deadline) {
    Write-NewLog $ErrLog
    Write-NewLog $OutLog
    $code = Get-Health
    if ($code -eq 200) { $ready = $true; break }
    if ((Get-Date) -ge $nextStatus) {
        $elapsed = [int]((Get-Date) - $started).TotalSeconds
        $status = "  ...waiting for server ({0}s elapsed) - Chrome opens automatically when ready" -f $elapsed
        if ($needsDownload -and $sizeBytes -gt 0 -and $repoCacheDir -and (Test-Path -LiteralPath $repoCacheDir)) {
            $have = 0
            try { $have = [int64](Get-ChildItem -LiteralPath $repoCacheDir -Recurse -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum } catch { }
            if ($have -gt 0) {
                $pct = [math]::Min(99, [int](100 * $have / $sizeBytes))
                $status = "  ...downloading/loading model: {0:N0} / {1:N0} MB ({2}%) - Chrome opens automatically when ready" -f ($have / 1MB), ($sizeBytes / 1MB), $pct
            } elseif ($elapsed -ge 10) {
                $status = "  ...downloading/loading model ({0}s elapsed) - Chrome opens automatically when ready" -f $elapsed
            }
        } elseif ($elapsed -ge 10) {
            $status = "  ...loading model into memory ({0}s elapsed) - Chrome opens automatically when ready" -f $elapsed
        }
        Write-Host $status -ForegroundColor DarkGray
        $nextStatus = (Get-Date).AddSeconds(10)
    }
    if ($proc.HasExited) {
        Write-NewLog $ErrLog
        Write-NewLog $OutLog
        $tail = ''
        foreach ($lf in @($ErrLog, $OutLog)) {
            if (Test-Path -LiteralPath $lf) {
                $lines = @(Get-Content -LiteralPath $lf -Tail 12 -ErrorAction SilentlyContinue)
                if ($lines) { $tail += "`n--- $(Split-Path -Leaf $lf) ---`n" + ($lines -join "`n") }
            }
        }
        Fail "The model server exited before it became ready (exit code $(Get-ExitCode $proc)).`n$tail"
    }
    Start-Sleep -Milliseconds 700
}

if (-not $ready) {
    try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
    Fail "Timed out waiting for the model server to become ready at $Url"
}

# ---- Ready: open the harness in Chrome, then keep streaming logs ----
Write-Host ""
Write-Host "Server is ready: $Url" -ForegroundColor Green
Write-Host "Opening the chat harness in Chrome..." -ForegroundColor Green
if (-not $NoBrowser) { Open-HarnessInChrome }
Write-Host ""
Write-Host "Keep this window open while you use the model. Close it (or press Ctrl+C) to stop the server." -ForegroundColor Yellow
Write-Host ""

while (-not $proc.HasExited) {
    Write-NewLog $ErrLog
    Write-NewLog $OutLog
    Start-Sleep -Milliseconds 500
}
Write-NewLog $ErrLog
Write-NewLog $OutLog
Write-Host ""
Write-Host "Model server has stopped (exit code $(Get-ExitCode $proc))." -ForegroundColor Yellow
