#requires -Version 5.1
<#
    stress_run.ps1  -  CS2 三图轮转 + 计时器分辨率并发采样
    ---------------------------------------------------------------
    让 DUST2 -> ANCIENT -> MIRAGE 三张 FPS 基准图轮流跑，同时由 sampler.exe 按 Spec 轮流
    请求不同的 NtSetTimerResolution 值，并把每一次 Sleep(1) 的 delta 记录下来。
    只统计每张图“基准活跃窗口”内（VProf 开始标记到 FPS 结果行 / 崩溃时刻）的样本。

    容错（重要）：
      * 游戏崩溃（进程在出结果前消失，通常伴随 cs2_*.mdmp）：崩溃前的活跃窗口仍记为
        crashed_partial（数据有效），随后自动重试本轮，直到拿到完整 ok 结果或用完 MaxAttempts。
      * 进图超时 / 没看到基准开始标记 / 等结果超时：同样自动重试本轮。
      * 每轮的每次尝试单独归档 console 日志为 console_r<round>_<map>_a<attempt>.log，
        避免把上一轮崩溃的日志误记到下一轮名下。

    Spec 格式:  "单位:块时长毫秒;单位:块时长毫秒;..."  单位=0.0001ms（也即 100ns）
      例如: "5100:1500;5200:1500;5300:1500"  表示 0.5100ms / 0.5200ms / 0.5300ms 各 1.5s，循环
    每次请求后先等 SettleMs 让设置生效，再开始采样该块。

    输出 (在 -OutDir 下；不指定时自动创建 results\TimerResolutionStressBench-<时间戳>):
      windows.csv   round,map,map_name,start_epoch_ms,end_epoch_ms,avg_fps,p1_fps,notes,attempt
      blocks.csv    block_id,cycle,spec_units,requested_ms,ntstatus,granted_units,granted_ms,actual_units,actual_ms,wall_start_epoch_ms,wall_end_epoch_ms,samples
      samples.csv   block_id,wall_epoch_ms,slept_ms,delta_ms
      sampler_out.log / sampler_err.log / run.log / console_r*.log
#>
[CmdletBinding()]
    param(
        [string]$OutDir = '',
        [string]$Spec = '',
        [string]$SpecFile = '',
        [int]$Rounds = 3,
        [int]$SettleMs = 120,
        [int]$ShuffleSeed = 0,
        [int]$StartIndex = 0,
        [int]$MaxAttempts = 3,
        [int]$CooldownSec = 3,
        [int]$CrashRetryDelaySec = 12,
        [double]$MaxMinutes = 0,
        [string]$SteamExe = '',
        [string]$Cs2Dir = '',
        [int]$MapMountTimeoutSec = 120,
        [int]$BenchTimeoutSec = 320,
        [int]$KillWaitSec = 8,
        [switch]$Report
    )
    $ErrorActionPreference = 'Stop'
    if (-not $PSScriptRoot) { $PSScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path }
    . (Join-Path $PSScriptRoot 'Common.ps1')

    if ($SpecFile) { $Spec = (Get-Content -LiteralPath $SpecFile -Raw).Trim() }
    if (-not $Spec) { throw '必须提供 -Spec 或 -SpecFile' }

    $repoRoot = Split-Path -Parent $PSScriptRoot
    $samplerExe = Join-Path $repoRoot 'tools\sampler.exe'
    if (-not (Test-Path -LiteralPath $samplerExe)) { throw "找不到 tools\sampler.exe。请先运行 scripts\install.ps1 或 scripts\build.ps1。" }
    $timerTool = Join-Path $repoRoot 'tools\SetTimerResolution.exe'

    $paths = Get-Cs2Paths -SteamExe $SteamExe -Cs2Dir $Cs2Dir
    $consoleLog = $paths.ConsoleLog
    $steamExe = $paths.SteamExe
    if (-not (Get-Process -Name steam -ErrorAction SilentlyContinue)) { throw 'Steam 没有运行。请先启动并登录 Steam。' }

    if (-not $OutDir) {
        $OutDir = New-RunOutputDir -Root (Join-Path $repoRoot 'results') -Prefix 'TimerResolutionStressBench'
        Write-Host ("本次输出目录: {0}" -f $OutDir)
    } else {
        New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
        $OutDir = (Resolve-Path -LiteralPath $OutDir).Path
    }
    $runLog = Join-Path $OutDir 'run.log'
    $windowsCsv = Join-Path $OutDir 'windows.csv'
    $samplesCsv = Join-Path $OutDir 'samples.csv'
    $blocksCsv = Join-Path $OutDir 'blocks.csv'
    $samplerOut = Join-Path $OutDir 'sampler_out.log'
    $samplerErr = Join-Path $OutDir 'sampler_err.log'

    function Write-Log {
        param([string]$m, [string]$Level = 'INFO')
        $line = '{0} {1}' -f (Get-Date -Format 'HH:mm:ss.fff'), $m
        if ($Level -eq 'WARN') { Write-Host $line -ForegroundColor Yellow } else { Write-Host $line }
        try { Add-Content -LiteralPath $runLog -Value $line -Encoding UTF8 } catch { }
    }
    function Stop-Game {
        Get-Process -Name cs2 -ErrorAction SilentlyContinue | ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { } }
        $dl = (Get-Date).AddSeconds($KillWaitSec)
        while ((Get-Date) -lt $dl) { if (-not (Get-Process -Name cs2 -ErrorAction SilentlyContinue)) { return $true }; Start-Sleep -Milliseconds 250 }
        return -not [bool](Get-Process -Name cs2 -ErrorAction SilentlyContinue)
    }
    function Read-ConsoleText {
        if (-not (Test-Path -LiteralPath $consoleLog)) { return '' }
        try {
            $fs = [System.IO.File]::Open($consoleLog, 'Open', 'Read', 'ReadWrite')
            try { $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8); return $sr.ReadToEnd() } finally { $fs.Dispose() }
        } catch { return '' }
    }
    function Archive-ConsoleLog {
        param([int]$Round, [string]$MapKey, [int]$Attempt, [string]$Suffix = '')
        if (Test-Path -LiteralPath $consoleLog) {
            $name = 'console_r{0}_{1}_a{2}{3}.log' -f $Round, $MapKey, $Attempt, $Suffix
            try { Move-Item -LiteralPath $consoleLog -Destination (Join-Path $OutDir $name) -Force } catch { Write-Log ("无法归档 console.log: " + $_.Exception.Message) 'WARN' }
        }
    }
    function Add-WindowRow {
        param([int]$Round, [string]$MapKey, [string]$MapName, [long]$StartMs, [long]$EndMs, [string]$Avg, [string]$P1, [string]$Notes, [int]$Attempt)
        $row = '{0},{1},{2},{3},{4},{5},{6},{7},{8}' -f $Round, $MapKey, $MapName, $StartMs, $EndMs, $Avg, $P1, $Notes, $Attempt
        Add-Content -LiteralPath $windowsCsv -Value $row -Encoding ASCII
    }

    if ($Rounds -le 0 -and $MaxMinutes -le 0) { throw '必须指定 -Rounds (>0) 或 -MaxMinutes (>0)' }
    $loopRounds = if ($Rounds -gt 0) { $Rounds } else { 1000000 }
    # 采样器最大运行时间：-MaxMinutes 限定时按时间上限 + 余量；否则每轮最坏约 400s 再留 2 分钟
    if ($MaxMinutes -gt 0) { $maxSec = [int]($MaxMinutes * 60 + 180) } else { $maxSec = [int](($loopRounds * 400) + 120) }

    Remove-Item -LiteralPath $samplesCsv, $blocksCsv, $samplerOut, $samplerErr, $windowsCsv, $runLog -ErrorAction SilentlyContinue
    $samplerArgs = @("`"$samplesCsv`"", "`"$blocksCsv`"", "`"$Spec`"", $SettleMs, $maxSec, $ShuffleSeed)
    Write-Log ("启动 sampler: spec=$Spec settle=${SettleMs}ms maxSec=$maxSec shuffleSeed=$ShuffleSeed")
    $sampler = Start-Process -FilePath $samplerExe -ArgumentList $samplerArgs -PassThru -WindowStyle Hidden -RedirectStandardOutput $samplerOut -RedirectStandardError $samplerErr
    Write-Log ("sampler pid=$($sampler.Id)")

    $MapDefs = @(
        [pscustomobject]@{ Key='DUST2';   Id='3240880604'; Name='de_dust2';   Extra=@() }
        [pscustomobject]@{ Key='ANCIENT'; Id='3472126051'; Name='de_ancient'; Extra=@() }
        [pscustomobject]@{ Key='MIRAGE';  Id='3841143152'; Name='de_mirage';  Extra=@('+hostname','DANSKYI_AUTO') }
    )

    'round,map,map_name,start_epoch_ms,end_epoch_ms,avg_fps,p1_fps,notes,attempt' | Set-Content -LiteralPath $windowsCsv -Encoding ASCII

    $startTime = Get-Date
    try {
        for ($r = 1; $r -le $loopRounds; $r++) {
            if ($sampler.HasExited) { Write-Log 'sampler 提前退出，停止'; break }
            if ($MaxMinutes -gt 0 -and ((Get-Date) - $startTime).TotalMinutes -ge $MaxMinutes) { Write-Log '到达 MaxMinutes，停止轮次'; break }
            $map = $MapDefs[(($r - 1 + $StartIndex) % $MapDefs.Count)]
            Write-Log ("--- round {0} {1} ({2}) ---" -f $r, $map.Key, $map.Name)

            $roundDone = $false
            for ($attempt = 1; $attempt -le $MaxAttempts -and -not $roundDone; $attempt++) {
                if ($attempt -gt 1) { Write-Log ("round {0} {1}: 第 {2}/{3} 次尝试" -f $r, $map.Key, $attempt, $MaxAttempts) }
                if (-not (Stop-Game)) { Write-Log '无法结束残留的 cs2.exe，放弃本轮' 'WARN'; break }
                Start-Sleep -Milliseconds 800
                Archive-ConsoleLog -Round $r -MapKey $map.Key -Attempt $attempt -Suffix '_prev'

                $launchArgs = @('-applaunch', '730', '+map_workshop', $map.Id, $map.Name, '-condebug') + $map.Extra
                Write-Log ("launch: steam.exe " + ($launchArgs -join ' '))
                Start-Process -FilePath $steamExe -ArgumentList $launchArgs | Out-Null

                $t0 = Get-Date
                $mounted = $false
                $sawCs2 = $false
                $marker = '\[Client\] Map: "' + [regex]::Escape($map.Name) + '"'
                while (((Get-Date) - $t0).TotalSeconds -lt $MapMountTimeoutSec) {
                    Start-Sleep -Milliseconds 300
                    if ((Read-ConsoleText) -match $marker) { $mounted = $true; break }
                    $cs2p = Get-Process -Name cs2 -ErrorAction SilentlyContinue
                    if ($cs2p) { $sawCs2 = $true }
                    elseif ($sawCs2 -and ((Get-Date) - $t0).TotalSeconds -gt 15) { break }
                    elseif (-not $sawCs2 -and ((Get-Date) - $t0).TotalSeconds -gt 60) { break }
                }
                if (-not $mounted) {
                    Write-Log ("round {0} {1}: 进图失败 (attempt {2})" -f $r, $map.Key, $attempt) 'WARN'
                    Archive-ConsoleLog -Round $r -MapKey $map.Key -Attempt $attempt
                    Stop-Game | Out-Null
                    Start-Sleep -Seconds 6
                    continue
                }
                Write-Log ("round {0} 进图成功，用时 {1:N1}s，等待基准开始标记..." -f $r, ((Get-Date) - $t0).TotalSeconds)

                $tMount = Get-Date
                $startedText = $false
                $startPat = '\[VProf\] VProfLite started\.|\[cs_script\].*RUNNING'
                while (((Get-Date) - $tMount).TotalSeconds -lt $MapMountTimeoutSec) {
                    Start-Sleep -Milliseconds 150
                    $txt = Read-ConsoleText
                    if ($txt -match $startPat) { $startedText = $true; break }
                    if ($txt -match '\[VProf\] FPS: Avg=') { break }
                }
                if (-not $startedText) {
                    Write-Log ("round {0}: 没有看到基准开始标记 (attempt {1})" -f $r, $attempt) 'WARN'
                    Archive-ConsoleLog -Round $r -MapKey $map.Key -Attempt $attempt
                    Stop-Game | Out-Null
                    Start-Sleep -Seconds 4
                    continue
                }
                $benchStartMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - 300
                Write-Log ("round {0} 基准活跃开始 epoch={1}，等待结果..." -f $r, $benchStartMs)

                $tB = Get-Date
                $result = $null
                $crashed = $false
                $crashEndMs = [long]0
                while (((Get-Date) - $tB).TotalSeconds -lt $BenchTimeoutSec) {
                    Start-Sleep -Milliseconds 250
                    $txt = Read-ConsoleText
                    $m = [regex]::Match($txt, '\[VProf\] FPS: Avg=([0-9.]+), P1=([0-9.]+)')
                    if ($m.Success) { $result = $m; break }
                    if (-not (Get-Process -Name cs2 -ErrorAction SilentlyContinue)) {
                        Start-Sleep -Milliseconds 800
                        $m = [regex]::Match((Read-ConsoleText), '\[VProf\] FPS: Avg=([0-9.]+), P1=([0-9.]+)')
                        if ($m.Success) { $result = $m; break }
                        $mdmp = Get-ChildItem -Path $paths.GameBinDir -Filter 'cs2_*.mdmp' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -gt $tB } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
                        $crashEndMs = if ($mdmp) { ([DateTimeOffset]$mdmp.LastWriteTime).ToUnixTimeMilliseconds() } else { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
                        Write-Log ("round {0}: cs2 进程在出结果前消失 epoch={1} (new crash dump: {2}) -> 记为 crashed_partial，稍后重试本轮" -f $r, $crashEndMs, $(if ($mdmp) { $mdmp.Name } else { 'none' })) 'WARN'
                        Add-WindowRow -Round $r -MapKey $map.Key -MapName $map.Name -StartMs $benchStartMs -EndMs $crashEndMs -Avg '' -P1 '' -Notes 'crashed_partial' -Attempt $attempt
                        $crashed = $true
                        break
                    }
                }
                if ($crashed) {
                    Archive-ConsoleLog -Round $r -MapKey $map.Key -Attempt $attempt
                    Stop-Game | Out-Null
                    Start-Sleep -Seconds $CrashRetryDelaySec
                    continue
                }
                $endMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
                if ($result) {
                    $avg = $result.Groups[1].Value; $p1 = $result.Groups[2].Value
                    Write-Log ("round {0} RESULT avg={1} p1={2} active={3:N1}s" -f $r, $avg, $p1, (($endMs - $benchStartMs) / 1000.0))
                    Add-WindowRow -Round $r -MapKey $map.Key -MapName $map.Name -StartMs $benchStartMs -EndMs $endMs -Avg $avg -P1 $p1 -Notes 'ok' -Attempt $attempt
                    $roundDone = $true
                } else {
                    Write-Log ("round {0} {1}s 内无结果 -> timeout (attempt {2})" -f $r, $BenchTimeoutSec, $attempt) 'WARN'
                    Add-WindowRow -Round $r -MapKey $map.Key -MapName $map.Name -StartMs $benchStartMs -EndMs $endMs -Avg '' -P1 '' -Notes 'timeout' -Attempt $attempt
                }
                Stop-Game | Out-Null
                Start-Sleep -Milliseconds 500
                Archive-ConsoleLog -Round $r -MapKey $map.Key -Attempt $attempt
            }
            if (-not $roundDone) { Write-Log ("round {0} {1}: {2} 次尝试均未拿到完整结果，进入下一轮" -f $r, $map.Key, $MaxAttempts) 'WARN' }
            Start-Sleep -Seconds $CooldownSec
        }
    } finally {
        if ($sampler -and -not $sampler.HasExited) { try { Stop-Process -Id $sampler.Id -Force -ErrorAction SilentlyContinue } catch { }; Write-Log 'sampler stopped' }
        Stop-Game | Out-Null
        Write-Log ("DONE outDir=$OutDir")
    }
    if ($Report) { [void](Invoke-FusedReport -RepoRoot $repoRoot -StressDir $OutDir -OutDir $OutDir) }
