#requires -Version 5.1
<#
    run_benchmark.ps1  -  一键满载基准 (配置 -> 预检 -> CS2 三图轮转 + 采样 -> 融合分析)
    ---------------------------------------------------------------
    用法示例:
      powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\run_benchmark.ps1 -ConfigFile .\benchmark.config.example.json
      powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\run_benchmark.ps1 -Spec "5100:1500;5200:1500;5300:1500" -Rounds 3 -ShuffleSeed 1234

    流程:
      1. 解析配置: -ConfigFile (JSON, 见 benchmark.config.example.json) 或 -Spec / -SpecFile
      2. 环境预检 (Common.ps1 Get-PreflightReport): 管理员 / 计时器能力 / GTRR / HPET / 电源计划 / Steam / CS2 / 工坊图 / 工具
      3. 调用 stress_run.ps1: 三图轮转 + sampler 按 spec 随机顺序切换 + 崩溃/超时自动重试本轮
      4. 调用 analysis\benchmark_report.py: 融合报告 (Avg/STDEV/中位数/P95/P99/尖峰率/逐轮稳定性 + 自动选优)
      * 退出时确保 cs2.exe 与 sampler.exe 已结束。
#>
[CmdletBinding()]
param(
    [string]$ConfigFile = '',
    [string]$Spec = '',
    [string]$SpecFile = '',
    [string]$OutDir = '',
    [int]$Rounds = 0,
    [int]$ShuffleSeed = -1,
    [switch]$SkipPreflight,
    [string]$SteamExe = '',
    [string]$Cs2Dir = '',
    [string]$Python = '',
    [switch]$SkipReport
)
$ErrorActionPreference = 'Stop'
if (-not $PSScriptRoot) { $PSScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path }
. (Join-Path $PSScriptRoot 'Common.ps1')
$repoRoot = Split-Path -Parent $PSScriptRoot

$settleMs = 120
$startIndex = 0
$maxAttempts = 3
$cooldownSec = 3
$maxMinutes = 0
$cfg = $null
if ($ConfigFile) {
    $cfg = Convert-BenchmarkConfig -ConfigFile $ConfigFile
    $Spec = $cfg.Spec
    if ($Rounds -le 0) { $Rounds = $cfg.Rounds }
    $settleMs = $cfg.SettleMs; $startIndex = $cfg.StartIndex; $maxAttempts = $cfg.MaxAttempts; $cooldownSec = $cfg.CooldownSec; $maxMinutes = $cfg.MaxMinutes
    if ($ShuffleSeed -lt 0) { $ShuffleSeed = $cfg.ShuffleSeed }
    Write-Host ("配置: values=[{0}] blockMs={1} rounds={2} settleMs={3} shuffleSeed={4}" -f (($cfg.Values | ForEach-Object { $_ / 10000.0 }) -join ', '), $cfg.BlockMs, $Rounds, $settleMs, $ShuffleSeed)
} else {
    if ($SpecFile) { $Spec = (Get-Content -LiteralPath $SpecFile -Raw).Trim() }
    if (-not $Spec) { throw '请提供 -ConfigFile，或 -Spec / -SpecFile' }
    if ($Rounds -le 0) { $Rounds = 3 }
    if ($ShuffleSeed -lt 0) { $ShuffleSeed = 0 }
}

if (-not $OutDir) {
    $OutDir = New-RunOutputDir -Root (Join-Path $repoRoot 'results') -Prefix 'TimerResolutionStressBench'
    Write-Host ("本次输出目录: {0}" -f $OutDir)
} else {
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    $OutDir = (Resolve-Path -LiteralPath $OutDir).Path
}

if (-not $SkipPreflight) {
    $checks = Get-PreflightReport -SteamExe $SteamExe -Cs2Dir $Cs2Dir
    $ok = Write-PreflightReport -Checks $checks
    if (-not $ok) { throw '环境预检存在失败项（见上），已中止。解决后重试，或加 -SkipPreflight 强制继续。' }
}

$runStarted = Get-Date
$stressScript = Join-Path $PSScriptRoot 'stress_run.ps1'
$stressOutDir = Join-Path $OutDir 'stress'
$stressArgs = @{
    OutDir = $stressOutDir; Spec = $Spec; Rounds = $Rounds; SettleMs = $settleMs; ShuffleSeed = $ShuffleSeed;
    StartIndex = $startIndex; MaxAttempts = $maxAttempts; CooldownSec = $cooldownSec;
    SteamExe = $SteamExe; Cs2Dir = $Cs2Dir
}
if ($maxMinutes -gt 0) { $stressArgs.MaxMinutes = $maxMinutes }
try {
    & $stressScript @stressArgs
} finally {
    # 防御性收尾: 任何异常退出都不留 sampler
    Get-Process -Name sampler -ErrorAction SilentlyContinue | ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { } }
}

$summary = [ordered]@{
    outDir = $OutDir
    stressDir = $stressOutDir
    spec = $Spec
    rounds = $Rounds
    shuffleSeed = $ShuffleSeed
    started = $runStarted.ToString('s')
    finished = (Get-Date).ToString('s')
}
$summary | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $OutDir 'run_summary.json') -Encoding UTF8

if (-not $SkipReport) {
    [void](Invoke-FusedReport -RepoRoot $repoRoot -StressDir $stressOutDir -OutDir $OutDir -Python $Python)
}
Write-Host ("全部完成，结果目录: {0}" -f $OutDir)
