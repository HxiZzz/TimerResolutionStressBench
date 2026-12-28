# TimerResolutionStressBench

用 CS2 三张创意工坊帧率基准图的真实满载，循环切换计时器分辨率并测量 `Sleep(1)` 延迟，找出更稳定、延迟更低的取值。

## 使用前准备

- 64 位 Windows 10 或 11，使用管理员 PowerShell；Steam 已登录，已安装 CS2。
- 在 Steam 创意工坊订阅三张基准图，然后启动一次 CS2 等下载完成：

- DUST2：`3240880604`
- ANCIENT：`3472126051`
- MIRAGE：`3841143152`

- 安装 Python 3（仅用于生成统计报告）。
- 启用系统计时器开关并重启一次电脑（只需做一次）：

```powershell
reg add "HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\kernel" /v GlobalTimerResolutionRequests /t REG_DWORD /d 1 /f
```

## 使用示例

从开始菜单以管理员身份打开 PowerShell，进入项目文件夹：

```powershell
# 1. 安装：编译采样器、下载并校验上游计时器工具、检查三张工坊图
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\install.ps1

# 2. 环境预检（只读，不修改系统，不启动游戏）
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\preflight.ps1

# 3. 复制示例配置，然后跑满载基准（示例取值 0.5100 / 0.5200 / 0.5300 毫秒，三张图各 1 轮）
Copy-Item .\benchmark.config.example.json .\benchmark.config.json
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\run_benchmark.ps1 -ConfigFile .\benchmark.config.json
```

示例配置 `benchmark.config.json`（取值单位 0.0001 毫秒，`5100` 表示 0.5100 毫秒；示例值仅用于跑通流程）：

```json
{
  "values": [5100, 5200, 5300],
  "blockMs": 1500,
  "rounds": 3,
  "shuffleSeed": 1234
}
```

- `values` 列出候选值，也可改用 `start`、`end`、`increment` 自动生成。
- `rounds` 是总轮数（三张图轮转，3 即每张图 1 轮），`blockMs` 是每个候选值持续毫秒数，`shuffleSeed` 是每轮打乱顺序的种子。
- 可选字段：`settleMs`、`startIndex`、`maxAttempts`、`cooldownSec`、`maxMinutes`。
- 也可以不用配置文件，直接写取值：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\run_benchmark.ps1 -Spec "5100:1500;5200:1500;5300:1500" -Rounds 3 -ShuffleSeed 1234
```

## 查看结果

每次运行都会生成单独的结果文件夹 `results\TimerResolutionStressBench-<年月日时分秒>\`：

```
results\TimerResolutionStressBench-261228123456\
├─ report.txt      推荐结果（直接看 BEST 行）
├─ results.csv     全部指标
├─ results.txt     请求值、平均延迟、标准差
├─ run_summary.json
└─ stress\        原始数据与日志（windows.csv、blocks.csv、samples.csv、run.log、console 日志）
```

- `report.txt` 里的 `BEST:` 行就是推荐取值；`results.csv` 中 `mean_ms` 越小越低延迟，`stdev_ms`、`p95_ms`、`p99_ms`、`spike_0p5_pct`（尖峰率）和 `block_cv` 越小越稳定。
- 选优规则：先比较 `mean_ms`，统计并列（差距不超过 1.5 倍标准误）时依次比较 `stdev_ms`、`spike_0p5_pct`、`p99_ms`、`block_cv`。
- 已有结果可重新生成报告（把目录名换成自己的）：

```powershell
python analysis\benchmark_report.py results\TimerResolutionStressBench-261228123456\stress
```

## 应用测出的值

```powershell
tools\SetTimerResolution.exe --resolution 5400 --no-console
```

把 `5400` 换成测出的首选值（毫秒数 × 10000，以上为示例）。

## 其它常用命令

```powershell
# 只循环跑三张图帧率，不测计时器分辨率
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\cs2-bench-loop.ps1 -Rounds 3

# 只采样并自动生成报告
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\stress_run.ps1 -Spec "5100:1500;5200:1500;5300:1500" -Rounds 3 -ShuffleSeed 1234 -Report

# 项目自检（不启动游戏）
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\unit_common.ps1
```

## 注意

- 需要管理员权限；测试前关闭常驻的 `SetTimerResolution.exe` / `MeasureSleep.exe` 等计时器工具，CS2 先不要开（脚本会自行启动/关闭）
- 结果取决于 CPU、Windows 版本、电源计划与后台程序，换机器或重装后请重跑
- 游戏崩溃记为 `crashed_partial`（崩溃前的活跃窗口仍计入），脚本会自动重试该轮
- 第三方：`SetTimerResolution.exe` 来自 [valleyofdoom/TimerResolution](https://github.com/valleyofdoom/TimerResolution)（GPLv3），由 `install.ps1` 下载并校验，不随仓库分发；三张工坊图版权归各自作者
