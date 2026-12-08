# VPS fio 磁盘测速

8 项串行文件 I/O 测试，报告吞吐、IOPS、P95/P99 完成延迟；支持复测和 JSON 归档。只在指定目录创建临时测试文件，不直接写裸设备、不自动安装依赖。

## 一键快测

在 Linux VPS 上进入要测速的目录，再粘贴这一行。它先下载固定版本，下载成功才执行，并把结果留在当前目录。

```bash
curl -fsSL https://github.com/laozig/fio-bench/raw/main/run|bash
```

终端报告分为**测试环境、磁盘与挂载、FIO 读写测评、性能一览**四段。读写表的彩条在同一项目内按吞吐比例绘制，颜色按该项目的阈值显示。性能一览给出两种队列深度中更好的顺序吞吐、随机 IOPS 以及 4 KiB/Q1 P99 完成延迟。完整统计写入 JSON；要在终端查看每项延迟，把 `|bash` 换成 `|bash -s -- --details`。

分段排版和速率色条的设计参考 [HardwareQuality](https://github.com/xykt/HardwareQuality)。测速仍使用本项目的八项 fio 文件 I/O 测试。

需要 Bash、curl、Python 3.7+、fio（libaio）和 findmnt。Debian/Ubuntu 缺依赖时可手动运行 `sudo apt-get install curl python3 fio util-linux`。测速本身不需要 root，只需要对目标目录有写权限。

## 指定目录或复测

下载 `fio-bench.sh` 后可查询 `bash fio-bench.sh --help`，或将 `/data` 替换为要测的可写目录：

```bash
bash fio-bench.sh --dir /data --profile compare --repeats 3 --keep-json
```

快测使用 1 GiB 文件、每项 10 秒。复测预设使用 4 GiB、每项预热 5 秒并统计 30 秒；三轮报告中位数与范围。文件大小不是累计写入量上限，建议避开业务高峰。`--json-dir DIR` 可指定归档位置。
