#requires -Version 5.1
<#
    tests\unit_common.ps1  -  Common.ps1 的纯逻辑单元测试（不启动游戏、不改系统）
    用法: powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\unit_common.ps1
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
. (Join-Path $root 'scripts\Common.ps1')
$fail = 0
function Assert-True { param([bool]$Cond, [string]$Name) if ($Cond) { Write-Host "  [PASS] $Name" -ForegroundColor Green } else { Write-Host "  [FAIL] $Name" -ForegroundColor Red; $script:fail++ } }

$tmp = Join-Path $env:TEMP ('bsbench-unit-' + [guid]::NewGuid().ToString('N') + '.json')
try {
    '{"values":[5100,5200,5300],"blockMs":1500,"rounds":3,"shuffleSeed":2026}' | Set-Content -LiteralPath $tmp -Encoding UTF8
    $c = Convert-BenchmarkConfig -ConfigFile $tmp
    Assert-True ($c.Spec -eq '5100:1500;5200:1500;5300:1500') 'values -> spec'
    Assert-True ($c.ShuffleSeed -eq 2026 -and $c.Rounds -eq 3 -and $c.MaxAttempts -eq 3) 'defaults/explicit'

    '{"start":5100,"end":5300,"increment":100,"blockMs":800}' | Set-Content -LiteralPath $tmp -Encoding UTF8
    $c2 = Convert-BenchmarkConfig -ConfigFile $tmp
    Assert-True ($c2.Spec -eq '5100:800;5200:800;5300:800') 'range -> spec'
    Assert-True ($c2.SettleMs -eq 120 -and $c2.StartIndex -eq 0 -and $c2.CooldownSec -eq 3) 'range defaults'

    $threw = $false; try { '{"values":[4000]}' | Set-Content -LiteralPath $tmp -Encoding UTF8; Convert-BenchmarkConfig -ConfigFile $tmp | Out-Null } catch { $threw = $true }
    Assert-True $threw 'out-of-range value rejected'
    $threw = $false; try { '{"values":[5100,5100]}' | Set-Content -LiteralPath $tmp -Encoding UTF8; Convert-BenchmarkConfig -ConfigFile $tmp | Out-Null } catch { $threw = $true }
    Assert-True $threw 'duplicate value rejected'
    $threw = $false; try { '{"start":5200,"end":5100,"increment":100}' | Set-Content -LiteralPath $tmp -Encoding UTF8; Convert-BenchmarkConfig -ConfigFile $tmp | Out-Null } catch { $threw = $true }
    Assert-True $threw 'end<start rejected'
    $threw = $false; try { '{not json' | Set-Content -LiteralPath $tmp -Encoding UTF8; Convert-BenchmarkConfig -ConfigFile $tmp | Out-Null } catch { $threw = $true }
    Assert-True $threw 'invalid JSON rejected'
} finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }

$ti = Get-TimerResolutionInfo
Assert-True ($ti.Status -eq 0 -and $ti.MaxMs -le 0.5 -and $ti.MinMs -ge 15) 'NtQueryTimerResolution sane'
$checks = Get-PreflightReport
Assert-True ($checks.Count -ge 8) 'preflight returns checks'
$allValid = $true; foreach ($c in $checks) { if ($c.Status -notin @('PASS', 'WARN', 'FAIL')) { $allValid = $false } }
Assert-True $allValid 'preflight statuses valid'

$root = Join-Path $env:TEMP ('bsbench-rundir-' + [guid]::NewGuid().ToString('N'))
try {
    $d1 = New-RunOutputDir -Root $root -Time ([datetime]'2026-12-28 12:30:45')
    $d2 = New-RunOutputDir -Root $root -Time ([datetime]'2026-12-28 12:30:45')
    $d3 = New-RunOutputDir -Root $root -Time ([datetime]'2026-12-28 12:30:46')
    Assert-True ((Split-Path -Leaf $d1) -eq 'TimerResolutionStressBench-261228123045') 'run dir name has yyMMddHHmmss timestamp prefix'
    Assert-True ((Split-Path -Leaf $d2) -eq 'TimerResolutionStressBench-261228123045-2') 'same-second run gets -2 suffix'
    Assert-True ((Split-Path -Leaf $d3) -eq 'TimerResolutionStressBench-261228123046') 'later run gets its own folder'
} finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
$pySpec = Get-Python3Spec
Assert-True ($null -ne $pySpec -and $pySpec.Exe -match 'python') 'Get-Python3Spec returns python (when available)'
if ($fail -gt 0) { Write-Host ("{0} test(s) failed" -f $fail) -ForegroundColor Red; exit 1 }
Write-Host 'all tests passed' -ForegroundColor Green
