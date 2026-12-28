#requires -Version 5.1
<#
    build.ps1  -  用 Windows 自带的 .NET Framework csc.exe 编译 sampler.exe
    源码: ..\src\sampler.cs   产物: ..\tools\sampler.exe
    不需要安装 SDK；任何 Windows 10/11 都带 C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
if (-not $PSScriptRoot) { $PSScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path }
$root = Split-Path -Parent $PSScriptRoot
$src = Join-Path $root 'src\sampler.cs'
$outDir = Join-Path $root 'tools'
$out = Join-Path $outDir 'sampler.exe'
if (-not (Test-Path -LiteralPath $src)) { throw "找不到源码: $src" }

$csc = Join-Path $env:windir 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) { $csc = Join-Path $env:windir 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
if (-not (Test-Path -LiteralPath $csc)) { throw '找不到 .NET Framework 的 csc.exe（这不是普通 Windows 安装）。可改用 csc 的其他路径手动编译 src\sampler.cs。' }

New-Item -ItemType Directory -Path $outDir -Force | Out-Null
& $csc /nologo /optimize+ /platform:x64 /out:"$out" "$src"
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $out)) { throw "编译 sampler.cs 失败 (csc exit=$LASTEXITCODE)" }
$hash = (Get-FileHash -LiteralPath $out -Algorithm SHA256).Hash.ToLowerInvariant()
Write-Host ("已编译 {0} ({1} bytes, sha256 {2})" -f $out, (Get-Item -LiteralPath $out).Length, $hash)
