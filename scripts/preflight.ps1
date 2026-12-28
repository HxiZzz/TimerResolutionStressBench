#requires -Version 5.1
<#
    preflight.ps1  -  只做环境预检，不修改系统、不启动游戏
    检查: 管理员权限 / 计时器能力(NtQueryTimerResolution) / GlobalTimerResolutionRequests /
          HPET(useplatformclock)与 dynamic tick / 电源计划 / Steam 进程 / CS2 安装 / 工坊基准图 /
          工具是否存在 / 是否有 SetTimerResolution 或 MeasureSleep 常驻冲突
    用法: powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\preflight.ps1
#>
[CmdletBinding()]
param([string]$SteamExe = '', [string]$Cs2Dir = '')
$ErrorActionPreference = 'Stop'
if (-not $PSScriptRoot) { $PSScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path }
. (Join-Path $PSScriptRoot 'Common.ps1')
$checks = Get-PreflightReport -SteamExe $SteamExe -Cs2Dir $Cs2Dir
$ok = Write-PreflightReport -Checks $checks
if (-not $ok) { exit 2 }
exit 0
