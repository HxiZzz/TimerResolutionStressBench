#requires -Version 5.1
<#
    Common.ps1  -  TimerResolutionStressBench 共享函数
    使用方式: 在 scripts\ 下的脚本里   . "$PSScriptRoot\Common.ps1"
    提供: Steam/CS2 路径探测、计时器能力查询、基准配置解析、环境预检
#>

function Get-SteamDir {
    param([string]$SteamExe = '')
    if ($SteamExe) {
        if (Test-Path -LiteralPath $SteamExe) { return (Split-Path -Parent (Resolve-Path -LiteralPath $SteamExe).Path) }
        throw "找不到指定的 Steam 可执行文件: $SteamExe"
    }
    $cands = @()
    try { $cands += (Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction Stop).SteamPath } catch { }
    try { $cands += (Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam' -ErrorAction Stop).InstallPath } catch { }
    try { $cands += (Get-ItemProperty 'HKLM:\SOFTWARE\Valve\Steam' -ErrorAction Stop).InstallPath } catch { }
    $cands += @('C:\Program Files (x86)\Steam', 'C:\Program Files\Steam', 'D:\Steam', 'D:\Program Files (x86)\Steam')
    foreach ($c in $cands) {
        if (-not $c) { continue }
        $norm = $c -replace '/', '\'
        if (Test-Path -LiteralPath (Join-Path $norm 'steam.exe')) { return $norm }
    }
    throw '找不到 Steam。请确认已安装 Steam，或用 -SteamExe 指定 steam.exe 的完整路径。'
}

function Get-Cs2Dir {
    param([string]$SteamDir, [string]$Cs2Dir = '')
    if ($Cs2Dir) {
        if (Test-Path -LiteralPath (Join-Path $Cs2Dir 'game\csgo\gameinfo.gi')) { return (Resolve-Path -LiteralPath $Cs2Dir).Path }
        throw "指定的 CS2 目录看起来不对（缺少 game\csgo\gameinfo.gi）: $Cs2Dir"
    }
    $libs = @($SteamDir)
    $vdf = Join-Path $SteamDir 'steamapps\libraryfolders.vdf'
    if (Test-Path -LiteralPath $vdf) {
        $txt = Get-Content -LiteralPath $vdf -Raw -ErrorAction SilentlyContinue
        if ($txt) {
            foreach ($m in [regex]::Matches($txt, '"path"\s+"([^"]+)"')) {
                $p = $m.Groups[1].Value -replace '\\\\', '\'
                if ($p -and ($libs -notcontains $p)) { $libs += $p }
            }
        }
    }
    foreach ($lib in $libs) {
        $cand = Join-Path $lib 'steamapps\common\Counter-Strike Global Offensive'
        if (Test-Path -LiteralPath (Join-Path $cand 'game\csgo\gameinfo.gi')) { return $cand }
    }
    throw "找不到 CS2 安装目录（已尝试库: $($libs -join '; ')）。请用 -Cs2Dir 指定 ...\steamapps\common\Counter-Strike Global Offensive。"
}

# Returns a hashtable with SteamExe, SteamDir, Cs2Dir, ConsoleLog, GameBinDir, Workshop730
function Get-Cs2Paths {
    param([string]$SteamExe = '', [string]$Cs2Dir = '')
    $steamDir = Get-SteamDir -SteamExe $SteamExe
    $cs2 = Get-Cs2Dir -SteamDir $steamDir -Cs2Dir $Cs2Dir
    return @{
        SteamDir   = $steamDir
        SteamExe   = (Join-Path $steamDir 'steam.exe')
        Cs2Dir     = $cs2
        GameBinDir = (Join-Path $cs2 'game\bin\win64')
        GameCsgoDir = (Join-Path $cs2 'game\csgo')
        ConsoleLog = (Join-Path $cs2 'game\csgo\console.log')
        Workshop730 = (Join-Path $steamDir 'steamapps\workshop\content\730')
    }
}

function Initialize-TimerNative {
    if (-not ('TimerResolutionNative' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class TimerResolutionNative {
    [DllImport("ntdll.dll")]
    public static extern int NtQueryTimerResolution(out uint minimum, out uint maximum, out uint current);
}
'@
    }
}

function Get-TimerResolutionInfo {
    Initialize-TimerNative
    $mn = [uint32]0; $mx = [uint32]0; $cur = [uint32]0
    $hr = [TimerResolutionNative]::NtQueryTimerResolution([ref]$mn, [ref]$mx, [ref]$cur)
    return [pscustomobject]@{
        Status = $hr
        MinMs = [math]::Round($mn / 10000.0, 4)
        MaxMs = [math]::Round($mx / 10000.0, 4)
        CurrentMs = [math]::Round($cur / 10000.0, 4)
    }
}

function Get-BcdSettings {
    $map = @{}
    try {
        $lines = & bcdedit /enum '{current}' 2>$null
        foreach ($line in $lines) {
            if ($line -match '^\s*([A-Za-z0-9]+)\s+(.+?)\s*$') { $map[$Matches[1].ToLowerInvariant()] = $Matches[2].Trim() }
        }
    } catch { }
    return $map
}

# 解析基准配置 JSON。支持两种取值定义:
#   "values": [5100, 5200, 5300]                 # 显式列出 (单位 0.0001 ms)
#   "start": 5100, "end": 5300, "increment": 100   # 起止步进 (含首尾)
# 其余字段: blockMs, rounds, settleMs, shuffleSeed, startIndex, maxAttempts, cooldownSec, maxMinutes
function Convert-BenchmarkConfig {
    param([Parameter(Mandatory = $true)][string]$ConfigFile)
    if (-not (Test-Path -LiteralPath $ConfigFile)) { throw "找不到配置文件: $ConfigFile" }
    try { $cfg = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { throw "配置文件不是合法 JSON: $ConfigFile ($($_.Exception.Message))" }
    $blockMs = if ($null -ne $cfg.blockMs) { [int]$cfg.blockMs } else { 1500 }
    if ($blockMs -lt 100) { throw '配置错误: blockMs 必须 >= 100' }
    $units = @()
    if ($null -ne $cfg.values) {
        foreach ($v in @($cfg.values)) { $units += [int]$v }
    } elseif ($null -ne $cfg.start -and $null -ne $cfg.end -and $null -ne $cfg.increment) {
        if ([int]$cfg.increment -le 0) { throw '配置错误: increment 必须 > 0' }
        if ([int]$cfg.end -lt [int]$cfg.start) { throw '配置错误: end 不能小于 start' }
        $v = [int]$cfg.start
        while ($v -le [int]$cfg.end) { $units += $v; $v += [int]$cfg.increment }
    } else { throw '配置错误: 需要 "values" 数组，或 "start"/"end"/"increment" 三个字段' }
    if ($units.Count -eq 0) { throw '配置错误: 没有候选取值' }
    if ($units.Count -gt 64) { throw '配置错误: 候选取值过多 (最多 64 个)' }
    $seen = @{}; foreach ($u in $units) { if ($seen.ContainsKey($u)) { throw "配置错误: 候选重复 $u" }; $seen[$u] = $true }
    foreach ($u in $units) { if ($u -lt 5000 -or $u -gt 156250) { throw "配置错误: 取值 $u 超出合法范围 (5000..156250, 即 0.5ms..15.625ms)" } }
    $spec = ($units | ForEach-Object { "${_}:$blockMs" }) -join ';'
    return [pscustomobject]@{
        Spec = $spec
        Values = $units
        BlockMs = $blockMs
        Rounds = if ($null -ne $cfg.rounds) { [int]$cfg.rounds } else { 3 }
        SettleMs = if ($null -ne $cfg.settleMs) { [int]$cfg.settleMs } else { 120 }
        ShuffleSeed = if ($null -ne $cfg.shuffleSeed) { [int]$cfg.shuffleSeed } else { 2026 }
        StartIndex = if ($null -ne $cfg.startIndex) { [int]$cfg.startIndex } else { 0 }
        MaxAttempts = if ($null -ne $cfg.maxAttempts) { [int]$cfg.maxAttempts } else { 3 }
        CooldownSec = if ($null -ne $cfg.cooldownSec) { [int]$cfg.cooldownSec } else { 3 }
        MaxMinutes = if ($null -ne $cfg.maxMinutes) { [double]$cfg.maxMinutes } else { 0 }
    }
}

function New-PreflightCheck {
    param([string]$Name, [string]$Status, [string]$Detail)
    return [pscustomobject]@{ Name = $Name; Status = $Status; Detail = $Detail }
}

# 环境预检: 返回对象数组 (Name, Status=PASS/WARN/FAIL, Detail)。不修改任何系统状态。
function Get-PreflightReport {
    param([string]$SteamExe = '', [string]$Cs2Dir = '', [string]$ToolDir = '')
    if (-not $ToolDir) { $ToolDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools' }
    $checks = New-Object System.Collections.ArrayList

    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($isAdmin) { [void]$checks.Add((New-PreflightCheck '管理员权限' 'PASS' '已提权')) } else { [void]$checks.Add((New-PreflightCheck '管理员权限' 'FAIL' '需要以管理员身份运行 PowerShell')) }

    try {
        $ti = Get-TimerResolutionInfo
        [void]$checks.Add((New-PreflightCheck '计时器能力' 'PASS' ("NtQuery hr=0x{0:X8}  范围 {1}–{2} ms  当前 {3} ms" -f $ti.Status, $ti.MinMs, $ti.MaxMs, $ti.CurrentMs)))
    } catch { [void]$checks.Add((New-PreflightCheck '计时器能力' 'FAIL' $_.Exception.Message)) }

    $gtrr = $null
    try { $gtrr = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\kernel' -Name 'GlobalTimerResolutionRequests' -ErrorAction Stop).GlobalTimerResolutionRequests } catch { }
    if ($null -ne $gtrr -and [int]$gtrr -eq 1) { [void]$checks.Add((New-PreflightCheck 'GlobalTimerResolutionRequests' 'PASS' '= 1 (已启用)')) }
    else { [void]$checks.Add((New-PreflightCheck 'GlobalTimerResolutionRequests' 'WARN' ('当前为 ' + $(if ($null -eq $gtrr) { '未设置' } else { $gtrr }) + '；建议设为 1 并重启（Windows 11 上才会使用进程请求的计时器分辨率）'))) }

    $bcd = Get-BcdSettings
    if ($bcd.Count -eq 0) { [void]$checks.Add((New-PreflightCheck 'HPET / 动态 tick' 'WARN' '无法读取 bcdedit（需要管理员）')) }
    else {
        $upc = $bcd['useplatformclock']; $ddt = $bcd['disabledynamictick']
        if ($upc -and ($upc -match '^(Yes|True|1)$')) { [void]$checks.Add((New-PreflightCheck 'HPET / 动态 tick' 'WARN' 'useplatformclock = 是（强制 HPET）；一般建议关闭（bcdedit /deletevalue useplatformclock）')) }
        else { [void]$checks.Add((New-PreflightCheck 'HPET / 动态 tick' 'PASS' ('useplatformclock 未强制' + $(if ($ddt) { "，disabledynamictick=$ddt" } else { '' })))) }
    }

    $plan = (& powercfg /getactivescheme 2>$null) -join ' '
    if ($plan -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
        $guid = $Matches[1].ToLowerInvariant()
        $pname = if ($plan -match '\(([^)]*)\)') { $Matches[1] } else { $guid }
        $balanced = '381b4222-f694-41f0-9685-ff5bb260df2e'
        if ($guid -eq $balanced) { [void]$checks.Add((New-PreflightCheck '电源计划' 'WARN' ("当前: $pname (Balanced)；高负载低延迟测试建议使用高性能/终极性能计划"))) }
        else { [void]$checks.Add((New-PreflightCheck '电源计划' 'PASS' "当前: $pname")) }
    } else { [void]$checks.Add((New-PreflightCheck '电源计划' 'WARN' '无法读取当前电源计划')) }

    $steamRunning = [bool](Get-Process -Name steam -ErrorAction SilentlyContinue)
    if ($steamRunning) { [void]$checks.Add((New-PreflightCheck 'Steam' 'PASS' '正在运行')) } else { [void]$checks.Add((New-PreflightCheck 'Steam' 'FAIL' 'Steam 未运行，请先启动并登录')) }

    $paths = $null
    try { $paths = Get-Cs2Paths -SteamExe $SteamExe -Cs2Dir $Cs2Dir; [void]$checks.Add((New-PreflightCheck 'CS2 安装' 'PASS' $paths.Cs2Dir)) }
    catch { [void]$checks.Add((New-PreflightCheck 'CS2 安装' 'FAIL' $_.Exception.Message)) }

    if ($paths) {
        $maps = [ordered]@{ '3240880604' = 'DUST2'; '3472126051' = 'ANCIENT'; '3841143152' = 'MIRAGE' }
        $missing = @()
        foreach ($kv in $maps.GetEnumerator()) { if (-not (Test-Path -LiteralPath (Join-Path $paths.Workshop730 $kv.Key))) { $missing += $kv.Value } }
        if ($missing.Count -eq 0) { [void]$checks.Add((New-PreflightCheck '工坊基准图' 'PASS' '三张图均已安装')) }
        else { [void]$checks.Add((New-PreflightCheck '工坊基准图' 'WARN' ('缺少: ' + ($missing -join ', ') + '；请在 Steam 订阅并启动一次 CS2 等下载完成'))) }
    }

    $conflict = @(Get-Process -Name 'SetTimerResolution', 'MeasureSleep' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name -Unique)
    if ($conflict.Count -eq 0) { [void]$checks.Add((New-PreflightCheck '计时器工具冲突' 'PASS' '没有常驻的 SetTimerResolution / MeasureSleep')) }
    else { [void]$checks.Add((New-PreflightCheck '计时器工具冲突' 'WARN' (($conflict -join ', ') + ' 正在运行；测试前请先退出，避免干扰/抢占请求'))) }

    foreach ($tool in @('sampler.exe', 'SetTimerResolution.exe')) {
        $tp = Join-Path $ToolDir $tool
        if (Test-Path -LiteralPath $tp) { [void]$checks.Add((New-PreflightCheck "工具 $tool" 'PASS' '存在')) }
        else { [void]$checks.Add((New-PreflightCheck "工具 $tool" 'WARN' '缺失；运行 scripts\install.ps1 自动编译/下载')) }
    }
    return @($checks)
}

function Write-PreflightReport {
    param([object[]]$Checks)
    Write-Host '=== 环境预检 ==='
    foreach ($c in $Checks) {
        $color = switch ($c.Status) { 'PASS' { 'Green' } 'WARN' { 'Yellow' } default { 'Red' } }
        Write-Host ('  [{0}] {1}: {2}' -f $c.Status, $c.Name, $c.Detail) -ForegroundColor $color
    }
    $f = @($Checks | Where-Object { $_.Status -eq 'FAIL' }).Count
    $w = @($Checks | Where-Object { $_.Status -eq 'WARN' }).Count
    Write-Host ("预检结果: {0} 项通过, {1} 项警告, {2} 项失败" -f (@($Checks | Where-Object { $_.Status -eq 'PASS' }).Count), $w, $f)
    return ($f -eq 0)
}

# 创建本次运行的输出目录: <Root>\<Prefix>-<yyMMddHHmmss>（参考截图样式），同秒冲突时追加 -2/-3...
# 例: New-RunOutputDir -Root (Join-Path $repoRoot 'results')  ->  results\TimerResolutionStressBench-261228123456
function New-RunOutputDir {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [string]$Prefix = 'TimerResolutionStressBench',
        [datetime]$Time = (Get-Date)
    )
    $stamp = $Time.ToString('yyMMddHHmmss')
    $base = Join-Path $Root ($Prefix + '-' + $stamp)
    $dir = $base
    $n = 2
    while (Test-Path -LiteralPath $dir) { $dir = $base + '-' + $n; $n++ }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    return (Resolve-Path -LiteralPath $dir).Path
}

# 查找可用的 Python 3（PATH 里的 python / py -3 / python3，或便携安装：DSH_PYTHON、~/.dsh/dsh-runtimes、常见目录）
# 返回 @{ Exe = <路径>; Prefix = @(<额外参数>) } 或 $null
function Get-Python3Spec {
    param([string]$Python = '')
    if ($Python) {
        if (Test-Path -LiteralPath $Python) { return @{ Exe = $Python; Prefix = @() } }
        return $null
    }
    $cands = New-Object System.Collections.ArrayList
    [void]$cands.Add(@('python'))
    [void]$cands.Add(@('py', '-3'))
    [void]$cands.Add(@('python3'))
    $alts = @()
    if ($env:DSH_PYTHON) { $alts += $env:DSH_PYTHON }
    if ($env:USERPROFILE) {
        $rt = Join-Path $env:USERPROFILE '.dsh\dsh-runtimes'
        if (Test-Path -LiteralPath $rt) {
            Get-ChildItem -LiteralPath $rt -Directory -ErrorAction SilentlyContinue | ForEach-Object {
                $alts += (Join-Path $_.FullName 'dependencies\python\python.exe')
            }
        }
    }
    foreach ($a in @('C:\Python312\python.exe', 'C:\Python311\python.exe', 'C:\Python310\python.exe')) { $alts += $a }
    foreach ($a in $alts) { if ($a -and (Test-Path -LiteralPath $a)) { [void]$cands.Add(@($a)) } }
    foreach ($cand in $cands) {
        $exe = $cand[0]; $pre = @()
        if ($cand.Count -gt 1) { $pre = @($cand[1..($cand.Count - 1)]) }
        try {
            if ($exe -match '[\\/]' -and -not (Test-Path -LiteralPath $exe)) { continue }
            $ver = & $exe @pre '--version' 2>&1
            if ($LASTEXITCODE -eq 0 -and ($ver -join ' ') -match 'Python 3') {
                $resolved = if ($exe -match '[\\/]') { $exe } else { (Get-Command $exe -ErrorAction SilentlyContinue).Source }
                if ($resolved) { return @{ Exe = $resolved; Prefix = $pre } }
            }
        } catch { }
    }
    return $null
}

# 调用 analysis\benchmark_report.py 生成融合报告。成功返回 $true。
function Invoke-FusedReport {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$StressDir,
        [string]$OutDir = '',
        [string]$Python = ''
    )
    $report = Join-Path $RepoRoot 'analysis\benchmark_report.py'
    $spec = Get-Python3Spec -Python $Python
    if (-not $spec) {
        Write-Warning ("未找到可用的 Python 3；请手动运行: python analysis\benchmark_report.py `"$StressDir`" --out-dir `"$OutDir`"")
        return $false
    }
    $env:PYTHONIOENCODING = 'utf-8'
    $all = @($spec.Prefix) + @($report, $StressDir)
    if ($OutDir) { $all += @('--out-dir', $OutDir) }
    & $spec.Exe @all 2>&1 | Out-Host
    return ($LASTEXITCODE -eq 0)
}
