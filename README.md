# VPS fio 磁盘测速

在普通文件上测试吞吐、IOPS 与 P95/P99 完成延迟。不直接读写裸设备，不自动安装依赖。

## 一键测速

在 Linux VPS 的交互终端中，从任意目录运行：

```bash
curl -fsSL https://raw.githubusercontent.com/laozig/fio-bench/main/run | bash
```

输入 **`1`** 运行 **8 项快测**、**`2`** 运行 **22 项深测**，或输入 **`0`** 退出。选定档位后，入口才下载并执行固定版本的测速脚本；菜单中的预估时长不含预写和启动时间。

终端显示 CPU 型号、核心与线程数、内存容量、挂载和读写成绩；`--details` 展开 P95/P99，`--repeats 3` 额外给出每轮吞吐范围。硬件信息以 Linux 可见的规格为准，不代表虚拟机宿主机的配置或容器配额。

只测系统根文件系统 `/`，不受当前目录影响。脚本选择同一文件系统上可写的目录（通常是 `/var/tmp`），不会测试其他挂载盘，也不会把另挂的内存盘当成系统盘。

需要 Bash、curl、Python 3.7+、fio（libaio）和 findmnt。Debian/Ubuntu 缺少依赖时可运行 `sudo apt-get install curl python3 fio util-linux`。测速本身不需要 root，但系统根文件系统需要有可写目录和足够空间。终端分段与速率色条参考 [HardwareQuality](https://github.com/xykt/HardwareQuality)。

## 结果输出

测速结果只在终端显示，不上传，不生成网页链接、离线报告或 JSON 归档。fio 的 JSON 通过管道读入内存；`sustained` 和 `deep` 的吞吐采样暂存在 `/dev/shm`（须为 `tmpfs`），读取后即清理。测速所需的临时测试文件结束时自动清理。

包含快测 8 项的档位显示磁盘评分：各项吞吐除以参考吞吐，取几何平均后乘以 100。4 KiB 随机 Q1/Q32 的参考值为 50/500 MB/s，1 MiB 顺序 Q1/Q8 为 1000/2000 MB/s，读写共用同一参考值。100 是本项目的参考分，不是满分；评分不含 CPU、内存或延迟，仅建议在配置一致时比较。

## 测速档位

| `--profile` | 用途 | 默认设置 |
| --- | --- | --- |
| `quick` | 4 KiB 随机 Q1/Q32、1 MiB 顺序 Q1/Q8 | 1 GiB，8 项 × 10 秒 |
| `compare` | 相同 8 项，固定每轮随机种子 | 4 GiB，每项 5 秒预热 + 30 秒统计 |
| `sweep` | 顺序 Q4 的读写对照：4/16/64/256 KiB 和 1 MiB | 1 GiB，10 项 × 5 秒 |
| `sustained` | 1 MiB/Q8 顺序读写，绘制每秒吞吐、比较首尾采样、统计逻辑 I/O 量 | 4 GiB，2 项 × 60 秒 |
| `db` | 4 KiB/Q8 随机读写（目标 70/30）；另测 4 KiB/Q1 缓冲写 + `fdatasync` 的同步 P99 | 1 GiB，每项 2 秒预热 + 15 秒统计 |
| `deep` | 快测 + 块大小扫描 + 持续读写 + 数据库 I/O | 4 GiB，22 项，约 4 分 44 秒另计预写与启动开销 |

自动化可传入参数跳过菜单，例如：

```bash
curl -fsSL https://raw.githubusercontent.com/laozig/fio-bench/main/run | bash -s -- --profile deep --health
```

`--health` 只查询目标设备，不安装软件、不调用 `sudo`。设备支持且有权限时显示 SMART、温度和 NVMe 已用寿命；虚拟机无法看到的指标不会猜测。`--size`、`--runtime`、`--ramp` 可覆盖配置。

## 限写和历史对比

以下示例使用下载到本地的 `fio-bench.sh`（也可把选项放在一键入口的 `|bash -s --` 后）：

```bash
bash fio-bench.sh --profile deep --write-budget 16G
bash fio-bench.sh --profile compare --repeats 3 --baseline ./old-report
bash fio-bench.sh --diff ./older-report ./old-report
```

- `--write-budget SIZE` 限制 fio 的累计逻辑写入（含预写，不是物理写入量），各写入项达到预算分配或时限就结束。限写项跳过预热，持续测试可能没有足够采样。普通模式下累计写入可能远高于测试文件大小，含预热时报告的累计写入是统计下限。读写都可能影响在线业务，建议避开高峰。
- `--baseline` 在新测速后显示吞吐、IOPS 和 P99 的相对变化；`--diff` 只读既有归档，不运行 fio。档位、版本和测试条件不同的报告不直接比较。
