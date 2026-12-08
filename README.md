# VPS fio 磁盘测速

在普通文件上测试吞吐、IOPS 与 P95/P99 完成延迟。不直接读写裸设备，不自动安装依赖。

## 一键测速

在 Linux VPS 的 Bash 终端中，从任意目录运行：

```bash
bash <(curl -fsSL https://laozig.github.io/fio-bench/run)
```

用 **↑/↓** 或数字键高亮 **`1` 8 项快测**、**`2` 22 项深测**或 **`0` 退出**，按回车确认。不支持方向键菜单的终端可用数字加回车。选定档位后，入口才下载并执行固定版本的测速脚本；预计时长只计算磁盘测试，不含预写、启动或可选内存测速。短地址只启动测速，不生成报告；原命令 `curl -fsSL https://raw.githubusercontent.com/laozig/fio-bench/main/run | bash` 仍可用。

终端显示 CPU 型号、核心与线程数、显卡、内存用量、挂载和读写成绩；`--details` 展开 P95/P99。重复测试时主表显示各轮中位数，详情给出各轮吞吐的最小值至最大值。显卡只报告系统可见的 PCI 显示设备；有 `lspci` 时使用设备名称，否则显示 PCI ID。

内存用量按 Linux 报告的总量与可用量估算，不代表容器配额。气球驱动是否可见、KSM 是否扫描，仅是本机状态，不能判断宿主机是否超开或正回收内存。

只测系统根文件系统 `/`，不受当前目录影响。脚本选择同一文件系统上可写的目录（通常是 `/var/tmp`），不会测试其他挂载盘，也不会把另挂的内存盘当成系统盘。深测使用 2 GiB 临时文件，含安全余量需约 2.2 GiB 可用空间。

「磁盘与挂载」默认显示可从根挂载源唯一识别到的设备型号和接口（如 NVMe、SATA、VirtIO）。已安装 `smartctl` 且可读取时，同时显示 SMART 状态、温度和设备报告的 NVMe 已用寿命。不可见的项目不显示；QEMU、VirtIO 和 Hyper-V SCSI 虚拟盘上报的 `0 °C` 视为温度不可用，不推断宿主机硬盘温度。查询不安装软件、不调用 `sudo`。

需要 Bash、curl、Python 3.7+、fio（libaio）和 findmnt。Debian/Ubuntu 缺少依赖时可运行 `sudo apt-get install curl python3 fio util-linux`。测速本身不需要 root，但系统根文件系统需要有可写目录和足够空间。终端分段与速率色条参考 [HardwareQuality](https://github.com/xykt/HardwareQuality)。

可用于满足上述条件的 Linux 实体机和 VPS，例如 Debian、Ubuntu、Fedora、Rocky Linux、AlmaLinux 和 Arch Linux。WSL2 下测的是 Linux 根文件系统，不直接测 Windows 的 `C:`；原生 Windows、macOS 和 BSD 不支持。容器内只测可见的根文件系统，且需支持 Direct I/O；深测还要求 `/dev/shm` 为 `tmpfs`。

## 结果输出

报告顶部默认显示北京时间（UTC+8），不受服务器时区影响。一键入口不保存下载的脚本。测速结果只在终端显示，不上传，不生成网页链接、离线报告或 JSON 归档。fio 的 JSON 通过管道读入内存；`sustained` 和 `deep` 的吞吐采样暂存在 `/dev/shm`（须为 `tmpfs`），读取后即清理。

- **结束或中断**：测试数据占用根文件系统的空间，但写入前就没有目录项。正常结束、按 `Ctrl+C` 或收到退出信号时会关闭测试文件；即使用 `kill -9` 强制退出，剩余 fio 进程关闭文件后，系统也会自动释放空间。
- **意外退出后的残留**：新版只可能留下内存中的采样目录，重启即消失；下次测速也会清理本用户已不再使用的新版采样目录。发现旧版本的 `.fio-bench.*/testfile` 时会显示路径；确认旧测速已退出后再删除该文件，避免误删还在用的文件。

深测按编号分别显示 FIO 读写、不同块大小的速度、长时间读写的首尾速度，以及数据库式读写与保存。块大小指一次读写的数据量，Q 指队列深度。数据库式测试不需要安装数据库：混合读写目标为七成读、三成写，`完成 P99` 表示约 99% 的操作在所示时间内完成；`同步 P99` 只计算每次写入后的同步等待时间（`fdatasync`）。

FIO 主表颜色按未四舍五入的实测吞吐（MB/s）划分，只是视觉参考，不是合格标准：

| FIO 项目 | 低（红） | 中（橙） | 高（绿） |
| --- | ---: | ---: | ---: |
| 4 KiB 随机 Q1 | < 5 | 5 至 < 50 | ≥ 50 |
| 4 KiB 随机 Q32 | < 20 | 20 至 < 500 | ≥ 500 |
| 1 MiB 顺序 Q1 | < 100 | 100 至 < 1,000 | ≥ 1,000 |
| 1 MiB 顺序 Q8 | < 150 | 150 至 < 2,000 | ≥ 2,000 |

主表条长比较同列读写；块大小、持续读写和数据库结果分别以本节最快的实测速率为满格，不跨节比较。吞吐和 IOPS 越高越快，延迟越低响应越快。

深测在已安装 `sysbench` 时额外显示短时内存顺序读写速度和 1 MiB 块平均耗时，不计入 22 项磁盘测试，也不会自动安装软件。结果可能受缓存影响，块耗时不是 DRAM 单次访问延迟。

## 测速档位

| `--profile` | 用途 | 默认设置 |
| --- | --- | --- |
| `quick` | 4 KiB 随机 Q1/Q32、1 MiB 顺序 Q1/Q8 | 1 GiB，8 项 × 10 秒 |
| `compare` | 相同 8 项，固定每轮随机种子 | 4 GiB，每项 5 秒预热 + 30 秒统计 |
| `sweep` | 顺序 Q4 的读写对照：4/16/64/256 KiB 和 1 MiB | 1 GiB，10 项 × 5 秒 |
| `sustained` | 1 MiB/Q8 顺序读写，对比开头和结尾的平均速度 | 4 GiB，2 项 × 60 秒 |
| `db` | 4 KiB/Q8 随机读写（目标 70/30）；另测 4 KiB/Q1 缓冲写 + `fdatasync` 的同步 P99 | 1 GiB，每项 2 秒预热 + 15 秒统计 |
| `deep` | 快测 + 块大小扫描 + 持续读写 + 数据库 I/O | 2 GiB，22 项，约 4 分 44 秒另计预写与启动开销 |

自动化可传入参数跳过菜单，例如：

```bash
bash <(curl -fsSL https://laozig.github.io/fio-bench/run) --profile deep
```

`--health` 额外显示 SMART 探测状态，例如未安装 `smartctl` 或读取超时；能读取的数据默认显示。`--size`、`--runtime`、`--ramp` 可覆盖配置。

## 限写和历史对比

以下示例使用下载到本地的 `fio-bench.sh`（也可把选项放在一键命令后）：

```bash
bash fio-bench.sh --profile deep --write-budget 16G
bash fio-bench.sh --profile compare --repeats 3 --baseline ./old-report
bash fio-bench.sh --diff ./older-report ./old-report
```

- `--write-budget SIZE` 限制 fio 的累计逻辑写入（含预写，不是物理写入量），各写入项达到预算分配或时限就结束。限写项跳过预热，持续测试可能没有足够采样。普通模式下累计写入可能远高于测试文件大小，含预热时报告的累计写入是统计下限。读写都可能影响在线业务，建议避开高峰。
- `--baseline` 在新测速后显示吞吐、IOPS 和 P99 的相对变化；`--diff` 只读既有归档，不运行 fio。档位、版本和测试条件不同的报告不直接比较。
