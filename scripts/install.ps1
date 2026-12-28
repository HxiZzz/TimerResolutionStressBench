#requires -Version 5.1
<#
    install.ps1  -  TimerResolutionStressBench 一键安装 / 重装
    ---------------------------------------------------------------
    做三件事（都可单独跳过）:
      1. 编译 tools\sampler.exe（来自 src\sampler.cs，Windows 自带 csc.exe）
      2. 下载上游 SetTimerResolution.exe 到 tools\，并用 SHA-256 校验
      3. 检查三张 CS2 创意工坊基准图是否已经订阅下载

    上游:
      valleyofdoom/TimerResolution  SetTimerResolution v1.0.0 (GPLv3)
      https://github.com/valleyofdoom/TimerResolution/releases
    注意：这些工具是未签名的，SmartScreen 可能会提示"未知发布者"；只从官方 release 地址下载。

    用法:
      powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\install.ps1
      ... -SkipDownload   仅编译 sampler.exe
      ... -SkipBuild      仅下载并校验 SetTimerResolution.exe
      ... -Proxy http://127.0.0.1:8080    需要走代理时（示例端口，按实际修改）
#>
[CmdletBinding()]
param(
    [switch]$SkipBuild,
    [switch]$SkipDownload,
    [string]$Proxy = '',
    [string]$UpstreamUrl = 'https://github.com/valleyofdoom/TimerResolution/releases/download/SetTimerResolution-v1.0.0/SetTimerResolution.exe',
    [string]$ExpectedSha256 = 'c5bfc7d4b3cba390bf766f8cd68be116bdfd1151009428f951ddfa04bd73abb1',
    [string]$SteamExe = '',
    [string]$Cs2Dir = ''
)
$ErrorActionPreference = 'Stop'
if (-not $PSScriptRoot) { $PSScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path }
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'Common.ps1')

function Write-Info([string]$m) { Write-Host "[install] $m" }

# 1. build sampler.exe
if (-not $SkipBuild) {
    Write-Info '编译 sampler.exe ...'
    & (Join-Path $PSScriptRoot 'build.ps1')
} else { Write-Info '跳过编译' }

# 2. download + verify SetTimerResolution.exe
$tool = Join-Path $root 'tools\SetTimerResolution.exe'
if (-not $SkipDownload) {
    $tmp = Join-Path $env:TEMP ('SetTimerResolution-' + [guid]::NewGuid().ToString('N') + '.exe')
    Write-Info "下载上游工具: $UpstreamUrl"
    $ok = $false
    try {
        $ProgressPreference = 'SilentlyContinue'
        if ($Proxy) { Invoke-WebRequest -Uri $UpstreamUrl -OutFile $tmp -Proxy $Proxy -TimeoutSec 180 -UseBasicParsing -ErrorAction Stop }
        else { Invoke-WebRequest -Uri $UpstreamUrl -OutFile $tmp -TimeoutSec 180 -UseBasicParsing -ErrorAction Stop }
        $ok = $true
    } catch { $ok = $false; Write-Info "Invoke-WebRequest 失败: $($_.Exception.Message)" }
    if (-not $ok) {
        try {
            Write-Info '改用 curl.exe 重试...'
            $curlArgs = @('-L', '-sS', '--ssl-no-revoke', '-m', '180', '-o', $tmp)
            if ($Proxy) { $curlArgs += @('-x', $Proxy) }
            $curlArgs += $UpstreamUrl
            & curl.exe @curlArgs
            if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $tmp) -and (Get-Item $tmp).Length -gt 0) { $ok = $true }
        } catch { Write-Info "curl 也失败: $($_.Exception.Message)" }
    }
    if (-not $ok) {
        throw "无法下载 SetTimerResolution.exe。请检查网络/代理，或手动从 $UpstreamUrl 下载后放到 $tool（再运行本脚本会校验哈希）。"
    }
    $actual = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $ExpectedSha256.ToLowerInvariant()) {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw "SetTimerResolution.exe 的 SHA-256 不匹配！期望 $ExpectedSha256，实际 $actual。已拒绝安装。"
    }
    New-Item -ItemType Directory -Path (Split-Path -Parent $tool) -Force | Out-Null
    Move-Item -LiteralPath $tmp -Destination $tool -Force
    Write-Info "已保存并校验: $tool  (SHA256 $actual)"
} else { Write-Info '跳过下载 SetTimerResolution.exe' }

# 3. check workshop maps
try {
    $paths = Get-Cs2Paths -SteamExe $SteamExe -Cs2Dir $Cs2Dir
    Write-Info ("Steam: {0}" -f $paths.SteamDir)
    Write-Info ("CS2  : {0}" -f $paths.Cs2Dir)
    $need = [ordered]@{ '3240880604' = 'CS2 FPS BENCHMARK DUST2'; '3472126051' = 'CS2 FPS BENCHMARK ANCIENT'; '3841143152' = 'CS2 FPS BENCHMARK MIRAGE | FPS Test' }
    foreach ($kv in $need.GetEnumerator()) {
        $dir = Join-Path $paths.Workshop730 $kv.Key
        if (Test-Path -LiteralPath $dir) { Write-Info ("工坊图已安装: {0} ({1})" -f $kv.Value, $kv.Key) }
        else { Write-Warning ("缺少工坊图: {0} (ID {1})  → 在 Steam 里打开 https://steamcommunity.com/sharedfiles/filedetails/?id={1} 点订阅，启动一次 CS2 等下载完成。" -f $kv.Value, $kv.Key) }
    }
} catch { Write-Warning "无法检查 CS2 安装: $($_.Exception.Message)" }

Write-Info '完成。下一步看 README.md 的“使用步骤”。'
