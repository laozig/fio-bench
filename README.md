# VPS fio 磁盘测速

在普通文件上测试吞吐、IOPS 与 P95/P99 完成延迟。不直接读写裸设备，不自动安装依赖。

## 一键快测

在 Linux VPS 上进入要测试的目录，运行：

```bash
curl -fsSL https://github.com/laozig/fio-bench/raw/main/run|bash
```

入口先下载固定版本，下载成功才执行。默认跑 **8 项**（1 GiB 文件，每项 10 秒），显示 4 KiB 随机与 1 MiB 顺序读写。终端保留环境、挂载、读写测评和性能一览；`--details` 展开 P95/P99，`--repeats 3` 额外给出每轮吞吐范围。

需要 Bash、curl、Python 3.7+、fio（libaio）和 findmnt。Debian/Ubuntu 缺少依赖时可运行 `sudo apt-get install curl python3 fio util-linux`。测速本身不需要 root；写入模式需要目标目录可写。终端分段与速率色条参考 [HardwareQuality](https://github.com/xykt/HardwareQuality)。

## 网页报告

测速结束后复制 **完整网页链接**（含 `#` 后所有内容），用浏览器打开。GitHub Pages 仅提供静态查看器，成绩在浏览器解码；脚本不上传 JSON 或成绩。链接包含成绩和时间，不含主机 IP、主机名、路径、设备型号或序列号。拿到链接的人可以看到其中的成绩；不需要分享时加 `--no-link`。

一键入口也会把 `report.html`、`metadata.json`、`summary.json` 和 fio 原始记录保存到本地归档。`report.html` 可下载后离线打开。`--json-dir DIR` 自定义归档位置；直接使用本地脚本时可用 `--keep-json` 保存。

旧版归档有 `metadata.json` 和 `summary.json` 就能补生成，不会重新测速：

```bash
curl -fsSL https://github.com/laozig/fio-bench/raw/main/run|bash -s -- --report /path/to/fio-bench-results.xxxxxx
```

## 测速档位

| `--profile` | 用途 | 默认设置 |
| --- | --- | --- |
| `quick` | 4 KiB 随机 Q1/Q32、1 MiB 顺序 Q1/Q8 | 1 GiB，8 项 × 10 秒 |
| `compare` | 相同 8 项，固定每轮随机种子 | 4 GiB，每项 5 秒预热 + 30 秒统计 |
| `sweep` | 顺序 Q4 的读写对照：4/16/64/256 KiB 和 1 MiB | 1 GiB，10 项 × 5 秒 |
| `sustained` | 1 MiB/Q8 顺序读写，绘制每秒吞吐、比较首尾采样、统计逻辑 I/O 量 | 4 GiB，2 项 × 60 秒 |
| `db` | 4 KiB/Q8 随机读写（目标 70/30）；另测 4 KiB/Q1 缓冲写 + `fdatasync` 的同步 P99 | 1 GiB，每项 2 秒预热 + 15 秒统计 |
| `deep` | 快测 + 块大小扫描 + 持续读写 + 数据库 I/O | 4 GiB，22 项，约 4 分 44 秒另计预写与启动开销 |

```bash
curl -fsSL https://github.com/laozig/fio-bench/raw/main/run|bash -s -- --profile deep --health
```

`--health` 只查询目标设备，不安装软件、不调用 `sudo`。设备支持且有权限时显示 SMART、温度和 NVMe 已用寿命；虚拟机无法看到的指标不会猜测。`--dir /data` 指定目标文件系统，`--size`、`--runtime`、`--ramp` 可覆盖配置。

## 只读、限写和历史对比

以下示例使用下载到本地的 `fio-bench.sh`（也可把选项放在一键入口的 `|bash -s --` 后）：

```bash
bash fio-bench.sh --readonly /data/existing.bin --keep-json
bash fio-bench.sh --dir /data --profile deep --write-budget 16G --keep-json
bash fio-bench.sh --profile compare --repeats 3 --baseline ./old-report --keep-json
bash fio-bench.sh --diff ./old-report ./new-report
```

- `--readonly FILE` 只测已有普通文件的读取，不预写；至少 1 MiB，默认按档位和文件大小取较小值。归档本身仍会写入报告文件；如有需要，用 `--json-dir` 把归档放到另一个文件系统。
- `--write-budget SIZE` 限制 fio 的累计逻辑写入（含预写，不是物理写入量），各写入项达到预算分配或时限就结束。限写项跳过预热，持续测试可能没有足够采样。普通模式下累计写入可能远高于测试文件大小，含预热时报告的累计写入是统计下限。读写都可能影响在线业务，建议避开高峰。
- `--baseline` 在新测速后显示吞吐、IOPS 和 P99 的相对变化；`--diff` 只读既有归档，不运行 fio。档位、版本和测试条件不同的报告不直接比较。
