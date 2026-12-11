<#
.SYNOPSIS
  Optimized calibration & benchmark script for LM Studio on single or mixed multi-GPU
  systems (e.g., RTX 5070 12GB + RTX 2080 8GB).
  - Pre-flight check for `lms` CLI and LM Studio local server
  - Reads live GPU VRAM via nvidia-smi to skip impossible GPU offload ratios
  - Probes ctx=4096 first per GPU tier, then steps up (8192 -> 16384 -> 32768)
  - Runs a 4-token warmup before timing a 32-token benchmark for accurate tok/s
  - Saves lm-studio-optimized.csv and .json incrementally after each model
  - Leaves the primary orchestrator model loaded at the end
#>

$BaseUrl = "http://127.0.0.1:1234"
$PrimaryModel = "qwen/qwen3.6-35b-a3b"
$StepUpContexts = @(8192, 16384, 32768)
$GpuRatios = @(1.0, 0.9, 0.8, 0.7, 0.55, 0.4, 0.25, 0.0)

$desktop = [Environment]::GetFolderPath("Desktop")
$csvPath = Join-Path $desktop "lm-studio-optimized.csv"
$jsonPath = Join-Path $desktop "lm-studio-optimized.json"

# 0. Pre-flight checks
if (-not (Get-Command lms -ErrorAction SilentlyContinue)) {
  Write-Error "LM Studio CLI ('lms') not found on PATH. Open LM Studio -> Developer -> Install CLI."
  exit 1
}
try {
  $modelsResp = Invoke-RestMethod "$BaseUrl/api/v0/models" -TimeoutSec 5
} catch {
  Write-Error "LM Studio server is not reachable at $BaseUrl. Start the Local Server in LM Studio first."
  exit 1
}

# 1. Detect GPU inventory & total free VRAM
$totalVramGb = 20.0
$gpuSummary = "unknown"
if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
  $gpuLines = nvidia-smi --query-gpu=name,memory.total,memory.free --format=csv,noheader,nounits 2>$null
  if ($gpuLines) {
    $freeMb = 0
    $names = @()
    foreach ($line in $gpuLines) {
      $parts = $line -split ","
      if ($parts.Count -ge 3) {
        $names += "$($parts[0].Trim()) ($([math]::Round([double]$parts[1]/1024,1))GB)"
        $freeMb += [double]$parts[2]
      }
    }
    if ($freeMb -gt 0) { $totalVramGb = [math]::Round($freeMb / 1024.0, 2) }
    $gpuSummary = $names -join " + "
  }
}
Write-Host "Detected GPUs: $gpuSummary | Free VRAM: $totalVramGb GB" -ForegroundColor Cyan

function Get-EstimatedModelGb([string]$id) {
  if ($id -match "(\d+)b") { return [math]::Round([double]$Matches[1] * 0.62, 1) }
  if ($id -match "(\d+)m") { return 0.4 }
  return 6.0
}

function Test-Inference([string]$modelId) {
  $warmBody = @{
    model = $modelId
    messages = @(@{ role = "user"; content = "Hi" })
    max_tokens = 4
    temperature = 0
  } | ConvertTo-Json -Depth 4
  Invoke-RestMethod -Uri "$BaseUrl/v1/chat/completions" -Method Post -ContentType "application/json" -Body $warmBody -TimeoutSec 120 | Out-Null

  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $benchBody = @{
    model = $modelId
    messages = @(@{ role = "user"; content = "Count from 1 to 20 separated by spaces." })
    max_tokens = 32
    temperature = 0
  } | ConvertTo-Json -Depth 4
  $resp = Invoke-RestMethod -Uri "$BaseUrl/v1/chat/completions" -Method Post -ContentType "application/json" -Body $benchBody -TimeoutSec 120
  $sw.Stop()

  $elapsedS = [math]::Round($sw.Elapsed.TotalSeconds, 2)
  $tok = [int]($resp.usage.completion_tokens)
  $tps = if ($tok -gt 0 -and $sw.Elapsed.TotalSeconds -gt 0) { [math]::Round($tok / $sw.Elapsed.TotalSeconds, 2) } else { 0.0 }
  return @{ TokPerS = $tps; LatencyS = $elapsedS }
}

function Save-Results($rows) {
  $rows | Export-Csv -NoTypeInformation -Path $csvPath
  $rows | ConvertTo-Json -Depth 3 | Set-Content -Path $jsonPath -Encoding UTF8
}

$models = $modelsResp.data |
  Where-Object { $_.id -notmatch "embedding" } |
  Select-Object -ExpandProperty id

$results = @()
$bestPrimary = $null
$skipModels = @{}
$needsUnload = $true

# 2. Check for past test results
if ((Test-Path $jsonPath) -or (Test-Path $csvPath)) {
  $ans = (Read-Host "Found previous calibration results on Desktop. Keep PASS results and retry only failed/new models? (Y/N)").Trim().ToUpper()
  if ($ans -eq "Y" -or $ans -eq "YES") {
    $prev = @()
    if (Test-Path $jsonPath) {
      $raw = Get-Content -Path $jsonPath -Raw | ConvertFrom-Json
      if ($raw) { $prev = @($raw) }
    } elseif (Test-Path $csvPath) {
      $prev = @(Import-Csv -Path $csvPath)
    }
    foreach ($row in $prev) {
      if ($row.Status -eq "PASS" -and $row.Model) {
        $results += $row
        $skipModels[$row.Model] = $row
        if ($row.Model -eq $PrimaryModel) { $bestPrimary = $row }
      }
    }
    Write-Host "Keeping $($skipModels.Count) passing model(s); retrying failed/untested models." -ForegroundColor Cyan
  } else {
    Remove-Item -Path $csvPath, $jsonPath -Force -ErrorAction SilentlyContinue
    Write-Host "Removed previous calibration files. Starting fresh." -ForegroundColor Yellow
  }
}

foreach ($m in $models) {
  if ($skipModels.ContainsKey($m)) {
    $cached = $skipModels[$m]
    Write-Host "SKIP (PASS): $m -> gpu=$($cached.GPU), ctx=$($cached.Context), speed=$($cached.TokPerS) tok/s" -ForegroundColor DarkCyan
    continue
  }
  $estGb = Get-EstimatedModelGb $m
  $placement = if ($estGb -le 10.0) { "5070 only" } elseif ($estGb -le ($totalVramGb - 1.5)) { "60/40 split" } else { "Split + RAM spill" }
  $maxSensibleGpu = if ($estGb -gt 0) { [math]::Min(1.0, ($totalVramGb * 0.92) / $estGb) } else { 1.0 }
  $candidateGpus = $GpuRatios | Where-Object { $_ -le ($maxSensibleGpu + 0.15) -or $_ -eq 0.0 }
  if (-not $candidateGpus) { $candidateGpus = $GpuRatios }

  $bestRow = $null
  foreach ($gpu in $candidateGpus) {
    # Probe ctx=4096 first for this GPU tier; if it fails, skip straight to lower GPU
    if ($needsUnload) { lms unload --all 2>$null | Out-Null; $needsUnload = $false }
    Write-Host "Probing $m (~${estGb}GB) | gpu=$gpu | ctx=4096 ..." -ForegroundColor DarkGray
    lms load $m --context-length 4096 --gpu $gpu --yes 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { continue }
    $needsUnload = $true

    try {
      $perf = Test-Inference $m
    } catch {
      Write-Host "  Inference failed at ctx=4096, gpu=${gpu}: $($_.Exception.Message)" -ForegroundColor Yellow
      continue
    }

    $bestCtx = 4096
    $bestPerf = $perf

    # Step up context within this passing GPU tier
    foreach ($ctx in $StepUpContexts) {
      lms unload --all 2>$null | Out-Null; $needsUnload = $false
      Write-Host "  Stepping up $m | gpu=$gpu | ctx=$ctx ..." -ForegroundColor DarkGray
      lms load $m --context-length $ctx --gpu $gpu --yes 2>&1 | Out-Null
      if ($LASTEXITCODE -ne 0) { break }
      $needsUnload = $true
      try {
        $bestPerf = Test-Inference $m
        $bestCtx = $ctx
      } catch {
        break
      }
    }

    $bestRow = [PSCustomObject]@{
      Model     = $m
      EstGB     = $estGb
      GPU       = $gpu
      Context   = $bestCtx
      TokPerS   = $bestPerf.TokPerS
      LatencyS  = $bestPerf.LatencyS
      Placement = $placement
      Status    = "PASS"
    }
    Write-Host "PASS: $m -> gpu=$gpu, ctx=$bestCtx, speed=$($bestPerf.TokPerS) tok/s ($placement)" -ForegroundColor Green
    break
  }

  if (-not $bestRow) {
    Write-Host "FAIL: $m" -ForegroundColor Red
    $bestRow = [PSCustomObject]@{
      Model     = $m
      EstGB     = $estGb
      GPU       = 0
      Context   = 0
      TokPerS   = 0
      LatencyS  = 0
      Placement = $placement
      Status    = "FAIL"
    }
  }

  $results += $bestRow
  if ($m -eq $PrimaryModel -and $bestRow.Status -eq "PASS") { $bestPrimary = $bestRow }
  Save-Results $results
}

if ($needsUnload) { lms unload --all 2>$null | Out-Null }
if ($bestPrimary) {
  Write-Host "Reloading primary model $PrimaryModel (gpu=$($bestPrimary.GPU), ctx=$($bestPrimary.Context))..." -ForegroundColor Cyan
  lms load $PrimaryModel --context-length $bestPrimary.Context --gpu $bestPrimary.GPU --yes | Out-Null
}

$results | Sort-Object -Property TokPerS -Descending | Format-Table -AutoSize
Write-Host "Saved: $csvPath and $jsonPath" -ForegroundColor Cyan
