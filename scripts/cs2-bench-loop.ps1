#requires -Version 5.1
<#
    cs2-bench-loop.ps1  -  CS2 三图 FPS 基准循环器
    ---------------------------------------------------------------
    轮流启动三张 CS2 创意工坊 FPS 基准图，直到指定轮数 / 时长到达或你创建 stop.flag 停止。

      DUST2   3240880604  de_dust2    (Angel / ONE MAN ARMY)
      ANCIENT 3472126051  de_ancient  (ONE MAN ARMY / Angel / FPSHEAVEN)
      MIRAGE  3841143152  de_mirage   (danskyi)

    每轮流程:
      关闭残留 cs2 -> 把旧 console.log 改名留档 -> steam.exe -applaunch 730 +map_workshop <工坊ID> <地图名> -condebug
      (MIRAGE 额外 +hostname DANSKYI_AUTO 让它自动开始，否则要手动按 DONE -> START)
      -> 轮询 console.log 看到 [Client] Map: "<地图名>" 确认进图
      -> 轮询到 [VProf] FPS: Avg=..., P1=... 即本轮结束，记录结果 -> 关 cs2 -> 冷却 -> 下一张图

    只使用 Steam 官方启动参数、读取游戏自己的 console.log、正常关闭 cs2.exe；不注入、不读游戏内存。

    常用参数:
      -Rounds 0          0 = 一直循环直到 stop.flag；3 = 正好 3 轮（一张图一轮）
      -MaxMinutes 0      例如 30 = 30 分钟后收尾（当前轮跑完后退出）
      -StartIndex 0      从第几张图开始：0 DUST2 / 1 ANCIENT / 2 MIRAGE（方便续跑）
      -SpecFile ...      可选：换成“压力基准采样”，每轮会自动调用 stress_run.ps1 与 sampler.exe
      -InstallDir ...    可选：启动时用此目录下的 SetTimerResolution.exe 来应用某个分辨率（普通循环不需要）
#>
[CmdletBinding()]
param(
    [int]$Rounds = 0,
    [double]$MaxMinutes = 0,
    [int]$StartIndex = 0,
    [int]$MaxAttempts = 3,
    [string]$OutDir = '',
    [string]$StopFile = '',
    [string]$SteamExe = '',
    [string]$Cs2Dir = '',
    [int]$MapMountTimeoutSec = 120,
    [int]$BenchmarkTimeoutSec = 320,
    [int]$CooldownSec = 4,
    [int]$KillWaitSec = 8,
    [string]$SpecFile = '',
    [int]$SettleMs = 120,
    [int]$ShuffleSeed = 0
)

$ErrorActionPreference = 'Stop'
if (-not $PSScriptRoot) { $PSScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path }
. (Join-Path $PSScriptRoot 'Common.ps1')

if (-not $OutDir) {
    $OutDir = New-RunOutputDir -Root (Join-Path (Split-Path -Parent $PSScriptRoot) 'results') -Prefix 'TimerResolutionStressBench'
    Write-Host ("本次输出目录: {0}" -f $OutDir)
} else {
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    $OutDir = (Resolve-Path -LiteralPath $OutDir).Path
}
$stopFile = if ($StopFile) { $StopFile } else { Join-Path $OutDir 'stop.flag' }
$statusFile = Join-Path $OutDir 'status.txt'
$loopLog = Join-Path $OutDir 'loop.log'
$resultCsv = Join-Path $OutDir 'cs2-bench-results.csv'

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    try { Add-Content -LiteralPath $loopLog -Value $line -Encoding UTF8 } catch { }
}
function Set-Status {
    param([string]$State, [int]$Round = 0, [string]$Map = '-', [string]$Note = '')
    $line = '{0} round={1} map={2} state={3} note={4}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Round, $Map, $State, $Note
    try { Set-Content -LiteralPath $statusFile -Value $line -Encoding UTF8 } catch { }
}

# --- paths & preflight ---------------------------------------------------------
$paths = Get-Cs2Paths -SteamExe $SteamExe -Cs2Dir $Cs2Dir
$consoleLog = $paths.ConsoleLog
if (-not (Get-Process -Name steam -ErrorAction SilentlyContinue)) { Write-Log 'Steam 没有运行。请先启动并登录 Steam。' 'FATAL'; exit 2 }

$stressMode = $false
if ($SpecFile) {
    $stressMode = $true
    if (-not (Test-Path -LiteralPath $SpecFile)) { throw "Spec 文件不存在: $SpecFile" }
    $stressScript = Join-Path $PSScriptRoot 'stress_run.ps1'
    if (-not (Test-Path -LiteralPath $stressScript)) { throw "找不到 $stressScript" }
    $samplerPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\sampler.exe'
    if (-not (Test-Path -LiteralPath $samplerPath)) { throw "找不到 tools\sampler.exe。请先运行 scripts\install.ps1 或 scripts\build.ps1。" }
}

if (Test-Path -LiteralPath $stopFile) { Remove-Item -LiteralPath $stopFile -Force; Write-Log "清除了上次遗留的停止标志: $stopFile" }

if (-not $stressMode) {
    if (Test-Path -LiteralPath $resultCsv) {
        $bak = [System.IO.Path]::ChangeExtension($resultCsv, '') + '.' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.csv'
        Move-Item -LiteralPath $resultCsv -Destination $bak -Force
        Write-Log "上一次的结果保存为 $bak"
    }
    'round,started,finished,map,workshop_id,map_name,status,mount_seconds,bench_seconds,avg_fps,p1_fps,mirage_score,mirage_typical_ms,mirage_worst_ms,mirage_stutters' |
        Set-Content -LiteralPath $resultCsv -Encoding UTF8
}

$MapDefs = @(
    [pscustomobject]@{ Key='DUST2';   Id='3240880604'; Name='de_dust2';   Extra=@() }
    [pscustomobject]@{ Key='ANCIENT'; Id='3472126051'; Name='de_ancient'; Extra=@() }
    [pscustomobject]@{ Key='MIRAGE';  Id='3841143152'; Name='de_mirage';  Extra=@('+hostname','DANSKYI_AUTO') }
)

function Stop-Game {
    Get-Process -Name cs2 -ErrorAction SilentlyContinue | ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { } }
    $dl = (Get-Date).AddSeconds($KillWaitSec)
    while ((Get-Date) -lt $dl) {
        if (-not (Get-Process -Name cs2 -ErrorAction SilentlyContinue)) { return $true }
        Start-Sleep -Milliseconds 250
    }
    return -not [bool](Get-Process -Name cs2 -ErrorAction SilentlyContinue)
}
function Read-Text {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    try {
        $fs = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
        try { $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8); return $sr.ReadToEnd() } finally { $fs.Dispose() }
    } catch { return '' }
}

$startedAt = Get-Date
$deadline = if ($MaxMinutes -gt 0) { $startedAt.AddMinutes($MaxMinutes) } else { [datetime]::MaxValue }
$totalRounds = if ($Rounds -gt 0) { $Rounds } else { [int]::MaxValue }
Write-Log ("循环开始: Rounds={0} (0=直到 stop.flag) MaxMinutes={1} StartIndex={2} OutDir={3}" -f $Rounds, $MaxMinutes, $StartIndex, $OutDir)
Write-Log ("Steam: {0} | CS2: {1}" -f $paths.SteamDir, $paths.Cs2Dir)

if ($stressMode) {
    # 压力模式：把参数原样交给 stress_run.ps1（它负责启动 sampler + 三图轮转）。
    $stressArgs = @{
        OutDir = (Join-Path $OutDir 'stress')
        Spec = (Get-Content -LiteralPath $SpecFile -Raw).Trim()
        Rounds = $(if ($Rounds -gt 0) { $Rounds } else { 0 })
        SettleMs = $SettleMs
        ShuffleSeed = $ShuffleSeed
        StartIndex = $StartIndex
        MaxAttempts = $MaxAttempts
        CooldownSec = $CooldownSec
        SteamExe = $paths.SteamExe
        Cs2Dir = $paths.Cs2Dir
        MapMountTimeoutSec = $MapMountTimeoutSec
        BenchTimeoutSec = $BenchmarkTimeoutSec
        KillWaitSec = $KillWaitSec
    }
    if ($MaxMinutes -gt 0) { $stressArgs.MaxMinutes = $MaxMinutes }
    try {
        & $stressScript @stressArgs
    } finally {
        Write-Log ("循环结束 (stress mode)")
        Set-Status -State 'stopped' -Note 'stress_mode_done'
    }
    [void](Invoke-FusedReport -RepoRoot (Split-Path -Parent $PSScriptRoot) -StressDir (Join-Path $OutDir 'stress') -OutDir $OutDir)
    exit 0
}

$round = 0
$exitReason = 'completed'
try {
    while ($round -lt $totalRounds) {
        if (Test-Path -LiteralPath $stopFile) { $exitReason = 'stop flag'; break }
        if ((Get-Date) -ge $deadline) { $exitReason = 'MaxMinutes reached'; break }

        $round++
        $map = $MapDefs[(($round - 1 + $StartIndex) % $MapDefs.Count)]
        $roundStart = Get-Date
        Write-Log ("--- round {0}: {1} ({2}) ---" -f $round, $map.Key, $map.Name)
        Set-Status -State 'starting' -Round $round -Map $map.Key

        $roundDone = $false
        for ($attempt = 1; $attempt -le $MaxAttempts -and -not $roundDone; $attempt++) {
            if ($attempt -gt 1) { Write-Log ("round {0} {1}: 第 {2}/{3} 次尝试" -f $round, $map.Key, $attempt, $MaxAttempts) }
            if (-not (Stop-Game)) { Write-Log '无法结束残留的 cs2.exe，放弃本轮' 'WARN'; break }
            Start-Sleep -Milliseconds 800

            if (Test-Path -LiteralPath $consoleLog) {
                try { Move-Item -LiteralPath $consoleLog -Destination (Join-Path $OutDir ("console_round{0}_{1}_{2}.log" -f $round, $map.Key, $attempt)) -Force } catch { }
            }
            $launchArgs = @('-applaunch', '730', '+map_workshop', $map.Id, $map.Name, '-condebug') + $map.Extra
            Write-Log ("launch: steam.exe " + ($launchArgs -join ' '))
            Start-Process -FilePath $paths.SteamExe -ArgumentList $launchArgs | Out-Null

            $t0 = Get-Date
            $mounted = $false
            $sawCs2 = $false
            $mountedAt = $null
            $mapPattern = '\[Client\] Map: "' + [regex]::Escape($map.Name) + '"'
            while (((Get-Date) - $t0).TotalSeconds -lt $MapMountTimeoutSec) {
                Start-Sleep -Milliseconds 300
                if ((Read-Text $consoleLog) -match $mapPattern) { $mounted = $true; $mountedAt = Get-Date; break }
                $cs2p = Get-Process -Name cs2 -ErrorAction SilentlyContinue
                if ($cs2p) { $sawCs2 = $true }
                if (-not $cs2p -and $sawCs2 -and ((Get-Date) - $t0).TotalSeconds -gt 15) { break }
                if (-not $cs2p -and -not $sawCs2 -and ((Get-Date) - $t0).TotalSeconds -gt 60) { break }
            }
            if (-not $mounted) { Write-Log ("round {0} {1}: 进图超时/失败（attempt {2}）" -f $round, $map.Key, $attempt) 'WARN'; Stop-Game | Out-Null; Start-Sleep -Seconds 6; continue }
            $mountSec = [math]::Round(($mountedAt - $roundStart).TotalSeconds, 1)
            Write-Log ("{0}: 进图成功（{1}s），等待基准结果..." -f $map.Key, $mountSec)
            Set-Status -State 'benchmarking' -Round $round -Map $map.Key

            $tB = Get-Date
            $result = $null
            while (((Get-Date) - $tB).TotalSeconds -lt $BenchmarkTimeoutSec) {
                Start-Sleep -Milliseconds 250
                $txt = Read-Text $consoleLog
                $m = [regex]::Match($txt, '\[VProf\] FPS: Avg=([0-9.]+), P1=([0-9.]+)')
                if ($m.Success) { $result = $m; break }
                if (-not (Get-Process -Name cs2 -ErrorAction SilentlyContinue)) {
                    Start-Sleep -Milliseconds 800
                    $m = [regex]::Match((Read-Text $consoleLog), '\[VProf\] FPS: Avg=([0-9.]+), P1=([0-9.]+)')
                    if ($m.Success) { $result = $m }
                    break
                }
            }
            $finished = Get-Date
            $status = 'result_timeout'; $avg = ''; $p1 = ''; $mScore = ''; $mTyp = ''; $mWorst = ''; $mStut = ''; $benchSec = ''
            if ($result) {
                $status = 'ok'
                $avg = $result.Groups[1].Value; $p1 = $result.Groups[2].Value
                $benchSec = [math]::Round(($finished - $mountedAt).TotalSeconds, 1)
                Write-Log ("{0}: RESULT Avg={1} P1={2} (进图 {3}s, 测量 {4}s)" -f $map.Key, $avg, $p1, $mountSec, $benchSec)
                if ($map.Key -eq 'MIRAGE') {
                    $mm = [regex]::Match((Read-Text $consoleLog), 'smoothness\s+(\d+)/100.*?typical frame\s+([0-9.]+)\s*ms.*?worst\s+([0-9.]+)\s*ms.*?stutters\s+(\d+)')
                    if ($mm.Success) { $mScore = $mm.Groups[1].Value; $mTyp = $mm.Groups[2].Value; $mWorst = $mm.Groups[3].Value; $mStut = $mm.Groups[4].Value }
                }
            } else {
                Write-Log ("{0}: {1}s 内没有等到结果（status={2}）" -f $map.Key, $BenchmarkTimeoutSec, $status) 'WARN'
            }
            Stop-Game | Out-Null
            $row = '{0},{1},{2},{3},{4},{5},{6},{7},{8},{9},{10},{11},{12},{13},{14}' -f $round, $roundStart.ToString('s'), $finished.ToString('s'), $map.Key, $map.Id, $map.Name, $status, $mountSec, $benchSec, $avg, $p1, $mScore, $mTyp, $mWorst, $mStut
            Add-Content -LiteralPath $resultCsv -Value $row -Encoding UTF8
            Set-Status -State $status -Round $round -Map $map.Key -Note ("Avg=$avg P1=$p1")
            $roundDone = $true
        }
        Start-Sleep -Seconds $CooldownSec
    }
} finally {
    if ($exitReason -eq 'completed') { $exitReason = "达到 Rounds 上限 ($totalRounds)" }
    if (Test-Path -LiteralPath $stopFile) { $exitReason = 'stop flag' }
    Write-Log ("循环结束: {0}，共 {1} 轮，用时 {2:N1} 分钟" -f $exitReason, $round, ((Get-Date) - $startedAt).TotalMinutes)
    Set-Status -State 'stopped' -Round $round -Map '-' -Note $exitReason
}
