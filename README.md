# FIO 磁盘性能测速

在 Linux VPS、虚拟机或实体机上，用 `fio` 测量磁盘顺序读写、随机 I/O 和持续吞吐。默认只测试 **系统根文件系统 `/`**：使用临时普通文件，不直接写入裸设备。

测试结束后显示彩色终端报告，并生成可分享的 **SVG 网页报告**。网页提供“复制 NodeSeek 格式”，可直接用于论坛发帖。报告 JSON 在内存中生成和上传，不保存到测速机器的本地磁盘。支持用 `--only` 按编号单独测试任意 FIO 项目，或在 `deep` 档位跨组任意组合。

**第一次使用：安装依赖 → 运行一键命令 → 选择 `1` 快测 → 打开网页报告。**

## 目录

- [快速开始](#快速开始)
- [选择测试档位](#选择测试档位)
- [查看和分享报告](#查看和分享报告)
- [读懂测试结果](#读懂测试结果)
- [常用命令和参数](#常用命令和参数)
- [采集哪些信息](#采集哪些信息)
- [适用环境与文件清理](#适用环境与文件清理)
- [常见问题](#常见问题)
- [项目文件与参考](#项目文件与参考)

## 快速开始

### 1. 安装依赖

需要 **Linux、Bash、curl、Python 3.7+、fio（支持 libaio）、findmnt（支持 JSON 输出）**。`findmnt` 通常由 `util-linux` 提供。

Debian / Ubuntu：

```bash
sudo apt update
sudo apt install -y curl python3 fio util-linux sysbench
```

Rocky Linux / AlmaLinux / Fedora 等使用 DNF 的系统：

```bash
sudo dnf install -y curl python3 fio util-linux sysbench
```

已经以 `root` 登录时，可以去掉命令中的 `sudo`。软件包是否可用取决于系统版本和已启用的软件源。

`sysbench` 用于补测 CPU 单线程、多线程和内存读写；快测、深测都支持。未安装时，一键菜单会在支持 APT/DNF 且具备管理员权限的系统上提示安装：**回车或 `y` 安装，`n` 跳过**。跳过或安装失败后，磁盘测试仍会继续。

可选安装，用于读取更多设备名称和磁盘健康信息：

```bash
# Debian / Ubuntu
sudo apt install -y pciutils smartmontools
```

### 2. 运行一键命令

在 Linux 的 **Bash 终端**中，从任意目录执行：

```bash
bash <(curl -fsSL https://laozig.github.io/fio-bench/run)
```

出现菜单后，用 **↑/↓ 或数字键**选择，再按回车确认：

```text
1) 快测：8 项 · 1 GiB 临时文件 · 约 80 秒
2) 深测：22 项 · 2 GiB 临时文件 · 约 4 分 44 秒
0) 退出
```

第一次建议选 `1`。需要查看持续读写、不同块大小和数据库式 I/O，再选 `2`。不支持方向键的终端可以输入数字后回车。

### 3. 等待测试完成

选档后会检查可用空间，采集设备环境，运行已安装的 Sysbench，然后预写测试文件并开始 FIO 测试。

结束后终端会显示读写成绩、耗时、逻辑写入量和网页报告链接。**测速会占用磁盘 I/O，建议避开业务高峰。临时文件大小是占用空间，不是累计写入量。**

## 选择测试档位

### 菜单中的两种选择

| 档位 | 内容 | 临时文件 | 最低可用空间 | FIO 计划时间 |
| --- | --- | ---: | ---: | ---: |
| `1` 快测 | 4 KiB 随机 Q1/Q32，1 MiB 顺序 Q1/Q8，分别测试读写 | 1 GiB | 1.125 GiB | 约 80 秒 |
| `2` 深测 | 快测 + 不同块大小 + 持续读写 + 数据库式读写与保存 | 2 GiB | 约 2.2 GiB | 约 4 分 44 秒 |

时间按一轮计算，包含计划内预热，不包含环境采集、Sysbench、依赖安装、预写和 fio 启动开销。实际耗时可能更长。

深测空间不足、但仍够快测时，会返回菜单让你选择快测或退出。两档都不够时会报出空间要求，不自动缩小测试文件。

### 通过参数选择的完整档位

| `--profile` | 测试内容 | 默认文件 | FIO 项数 | 每项时长 |
| --- | --- | ---: | ---: | --- |
| `quick` | 基础随机、顺序读写 | 1 GiB | 8 | 10 秒统计 |
| `deep` | 全部磁盘测试 | 2 GiB | 22 | 按下列各组组合 |
| `compare` | 基础读写，固定每轮随机种子，便于复测 | 4 GiB | 8 | 5 秒预热 + 30 秒统计 |
| `sweep` | 顺序 Q4，4/16/64/256 KiB 和 1 MiB 读写 | 1 GiB | 10 | 5 秒统计 |
| `sustained` | 顺序 1 MiB/Q8，持续读取、写入 | 4 GiB | 2 | 60 秒统计 |
| `db` | 4 KiB/Q8 混合读写 70/30，4 KiB/Q1 同步写入 | 1 GiB | 2 | 2 秒预热 + 15 秒统计 |

数据库混合测试是一个 FIO 项目，会分别显示读取、写入成绩。因此 `db` 有 2 个测试项目、3 行结果。无需安装数据库。Sysbench 不计入 FIO 项数。

### 单项测试与任意组合

所有 FIO 测试项都可以通过 `--only` 单独运行，也可以组合运行。`--only` 只能选择当前 `--profile` 包含的项目；需要跨随机、顺序、块大小扫描、持续测试和数据库测试组合时，使用包含全部项目的 `deep` 档位。

```bash
# 查看深测全部可选项目
bash <(curl -fsSL https://laozig.github.io/fio-bench/run) --profile deep --list-tests

# 单项：只测顺序 Q1 读取
bash <(curl -fsSL https://laozig.github.io/fio-bench/run) --profile deep --only S1_READ

# 极简顺序读写：512 MiB 临时文件，1 MiB 顺序 Q1/Q8，每项 5 秒
bash <(curl -fsSL https://laozig.github.io/fio-bench/run) \
  --profile deep --only S1,S8 --size 512MiB --runtime 5 --ramp 0

# 跨组组合：顺序 Q1、长测读取、数据库混合读写、同步写入
bash <(curl -fsSL https://laozig.github.io/fio-bench/run) \
  --profile deep --only S1,LONG_READ,DB_MIX,DB_SYNC \
  --size 512MiB --runtime 5 --ramp 0
```

完整编号如下：

| 编号 | 测试内容 | 可选方向 | 所在档位 |
| --- | --- | --- | --- |
| `R1` | 4 KiB 随机 Q1 | 读取、写入 | `quick`、`compare`、`deep` |
| `R32` | 4 KiB 随机 Q32 | 读取、写入 | `quick`、`compare`、`deep` |
| `S1` | 1 MiB 顺序 Q1 | 读取、写入 | `quick`、`compare`、`deep` |
| `S8` | 1 MiB 顺序 Q8 | 读取、写入 | `quick`、`compare`、`deep` |
| `SWEEP4096` | 4 KiB 顺序 Q4 | 读取、写入 | `sweep`、`deep` |
| `SWEEP16384` | 16 KiB 顺序 Q4 | 读取、写入 | `sweep`、`deep` |
| `SWEEP65536` | 64 KiB 顺序 Q4 | 读取、写入 | `sweep`、`deep` |
| `SWEEP262144` | 256 KiB 顺序 Q4 | 读取、写入 | `sweep`、`deep` |
| `SWEEP1048576` | 1 MiB 顺序 Q4 | 读取、写入 | `sweep`、`deep` |
| `LONG` | 1 MiB 顺序 Q8 持续读写 | 读取、写入 | `sustained`、`deep` |
| `DB_MIX` | 4 KiB/Q8 混合读写 70/30 | 混合读写，作为一项运行 | `db`、`deep` |
| `DB_SYNC` | 4 KiB/Q1 同步写入 | 仅写入 | `db`、`deep` |

选择规则：

- 使用基名会运行读写两个方向，例如 `--only R1` 等于 `--only R1_READ,R1_WRITE`。
- 普通读写项目可加 `_READ` 或 `_WRITE` 只运行一个方向，例如 `S8_WRITE`、`LONG_READ`、`SWEEP65536_READ`。
- `DB_MIX` 是一个混合读写 FIO 项目，不支持拆成 `DB_MIX_READ`；`DB_SYNC` 本身只有写入。
- 多个编号用逗号连接，例如 `--only S1,R32_READ,DB_SYNC`。也可以重复传入 `--only`。
- 结果按档位内置顺序生成，不受 `--only` 中编号的排列顺序影响。

常用组合参考：

| 目的 | 组合 |
| --- | --- |
| 快速比较顺序吞吐 | `--profile quick --only S1,S8` |
| 查看队列深度影响 | `--profile quick --only S1_READ,S8_READ` |
| 随机与顺序一起比较 | `--profile quick --only R1,R32,S1,S8` |
| 扫描不同请求大小 | `--profile sweep --only SWEEP4096,SWEEP65536,SWEEP1048576` |
| 查看长时间稳定性 | `--profile sustained --only LONG` |
| 数据库混合与同步延迟 | `--profile db --only DB_MIX,DB_SYNC` |
| 任意跨组组合 | `--profile deep --only ...` |

`--only` 只过滤项目，不会绕过测试文件预写。所有选中的项目共用同一个 `--size` 临时文件，极简测试时应同时设置较小的 `--size`。自定义选测会在报告中标为“自选”，对比时应保持完全相同的 `--only`、文件大小、统计时间和轮数。

## 查看和分享报告

<details>
<summary>展开查看终端结果格式示例</summary>

下列数值仅用于展示格式；实际测试还会显示设备环境、磁盘配置和耗时拆分。支持颜色的终端会显示彩色条形。

```text
三、FIO 读写测评
FIO 测试 RND4K/Q1    IOPS │RND4K/Q32   IOPS │SEQ1M/Q1    IOPS │SEQ1M/Q8    IOPS
读取:    66.1MB/s     16k │437MB/s     107k │2615MB/s    2.5k │3094MB/s    3.0k
写入:    50.0MB/s     12k │317MB/s      77k │1824MB/s    1.7k │2413MB/s    2.3k
测试完成  ·  8 项  ·  83.5 秒（含预写）
逻辑写入：      43.89 GiB
网页报告：https://laozig.github.io/fio-bench/?r=<报告编号>
```

</details>

### 网页报告

终端末尾会输出类似下面的链接，复制实际链接到浏览器打开即可：

```text
网页报告：https://laozig.github.io/fio-bench/?r=<报告编号>
```

报告编号为 22 字符，包含原编号的完整信息。旧版 `#<32字符编号>` 链接仍可打开。**在线报告保留 30 天**，到期后链接可能无法读取。

网页用 SVG 显示设备环境、磁盘配置和测试结果。不同块大小、持续读写和数据库部分带横向条形；数据库部分保留 P99。只显示本次实际运行的测试。

### 复制到 NodeSeek

1. 打开本次网页报告。
2. 点击页面上方的 **复制 NodeSeek 格式**。
3. 在 NodeSeek 发帖编辑框粘贴。
4. 查看论坛预览后发布。

复制内容是一个带 ANSI 配色的 Markdown 代码块，包含居中的报告头、脱敏 IP、对齐的成绩和条形；网页报告链接放在代码块下面，**不使用 tabs 分栏**。不要把复制内容再包进另一个代码块。

新版脚本会显示发布版本与代码摘要，例如 `v2026.12.13.3 / <代码摘要>`。旧报告没有记录脚本版本时，网页显示“未记录（旧报告）”。

### 不上传报告

只需要本机终端结果时，执行：

```bash
bash <(curl -fsSL https://laozig.github.io/fio-bench/run) --profile quick --no-web-report
```

此模式不会上传报告，也不会生成网页链接。上传失败时，终端测试结果仍保留，不会改为写出本地 JSON 文件。

## 读懂测试结果

| 项目或指标 | 含义 | 重点看什么 |
| --- | --- | --- |
| `RND4K/Q1` | 4 KiB 随机 I/O，队列深度 1 | 小块、低并发读写的 IOPS |
| `RND4K/Q32` | 4 KiB 随机 I/O，队列深度 32 | 提高并发后的吞吐与 IOPS |
| `SEQ1M/Q1` / `SEQ1M/Q8` | 1 MiB 顺序 I/O，队列深度 1/8 | 大文件读写的 MB/s |
| 不同块大小 | 相同顺序 Q4 下，不同请求大小的读写 | 每次 I/O 大小改变后的速度 |
| 持续读写 | 长测开头、结尾各一段采样的平均速度 | 是否明显下降，以及变化比例 |
| 混合读写 | 目标为 70% 读、30% 写的随机 I/O | 吞吐、IOPS、完成 P99 |
| 同步写入 | 缓冲写入后使用 `fdatasync` 同步保存 | 同步写入速度、同步 P99 |
| MB/s | 十进制兆字节/秒 | 数据吞吐，通常越高越好 |
| IOPS | 每秒完成的 I/O 次数 | 小块 I/O 能力，通常越高越好 |
| P99 | 99% 的操作在该时间内完成或同步，单位 ms | 数据库部分的尾部耗时，通常越低越好 |
| 逻辑写入 | 本次 FIO 写入的累计数据量，含预写 | 和临时文件大小不同，也不等于物理盘实际写入量 |

`Q` 表示队列深度，即允许同时在途的 I/O 请求数。MB/s、IOPS 和块大小互相关联，比较时应保持相同项目与配置。

### 颜色和横条

主表配色按实测吞吐（MB/s）区分，只用于阅读参考：

| 项目 | 红色 | 黄/橙色 | 绿色 |
| --- | ---: | ---: | ---: |
| 4 KiB 随机 Q1 | < 5 | 5 至 < 50 | ≥ 50 |
| 4 KiB 随机 Q32 | < 20 | 20 至 < 500 | ≥ 500 |
| 1 MiB 顺序 Q1 | < 100 | 100 至 < 1,000 | ≥ 1,000 |
| 1 MiB 顺序 Q8 | < 150 | 150 至 < 2,000 | ≥ 2,000 |

主表横条比较同一项目的读取与写入。块大小、持续读写、数据库横条各自按本节最快值缩放；满格不代表硬盘达到理论上限，也不跨节比较。

不同机器对比时，应保持档位、文件大小、统计时间、轮数和负载接近。虚拟化、宿主机负载、缓存和存储限额都会影响结果，单次短测不能确定宿主机硬盘类型。

## 常用命令和参数

指定档位会直接运行，跳过选择菜单。此时不会提示安装 Sysbench；需要补测 CPU 和内存时，先按“快速开始”安装。

```bash
# 直接快测
bash <(curl -fsSL https://laozig.github.io/fio-bench/run) --profile quick

# 直接深测
bash <(curl -fsSL https://laozig.github.io/fio-bench/run) --profile deep

# 复测 3 轮，显示每轮范围
bash <(curl -fsSL https://laozig.github.io/fio-bench/run) --profile compare --repeats 3 --details

# 自定义文件大小与每项统计时长
bash <(curl -fsSL https://laozig.github.io/fio-bench/run) --profile quick --size 2G --runtime 20

# 只测全部 1 MiB 顺序读写，并把文件和预写降到 512 MiB
bash <(curl -fsSL https://laozig.github.io/fio-bench/run) --profile quick --only S1,S8 --size 512MiB --runtime 5

# 列出当前档位的测试项编号
bash <(curl -fsSL https://laozig.github.io/fio-bench/run) --list-tests

# 给深测设置 16 GiB 的逻辑写入预算，包含预写
bash <(curl -fsSL https://laozig.github.io/fio-bench/run) --profile deep --write-budget 16G

# 查看完整帮助
bash <(curl -fsSL https://laozig.github.io/fio-bench/run) --help
```

| 参数 | 作用 |
| --- | --- |
| `--profile NAME` | 选择上述 6 种档位之一 |
| `--size SIZE` | 临时文件大小，如 `1G`、`512MiB`；按二进制单位解析，须为 1 MiB 的整数倍 |
| `--runtime SEC` | 每项统计时间，正整数；深测时会覆盖各组原有时间 |
| `--ramp SEC` | 每项预热时间，非负整数 |
| `--only ITEMS` | 只运行当前档位中的指定项目，逗号分隔；基名运行读写，也可写 `S1_READ` 等单向项目 |
| `--list-tests` | 列出当前 `--profile` 可选的测试项编号并退出 |
| `--repeats N` | 重复全部 FIO 项目，默认 1；多轮主表显示中位数 |
| `--details` | 显示每轮吞吐和 IOPS 的范围 |
| `--health` | 额外显示 SMART 探测状态；已有可见健康指标默认显示 |
| `--write-budget SIZE` | 限制累计逻辑写入量，包含预写；预算须足够各个写入项目分配至少一个块 |
| `--no-web-report` | 禁止报告上传，保留终端结果 |
| `--no-color` | 禁用终端颜色；输出重定向时也会自动禁用 |

写入预算模式下，写入项目达到分配量或时间限制就结束，跳过这些项目的预热。持续测试可能因此没有足够采样。

<details>
<summary>高级：读取旧版归档进行对比</summary>

当前版本默认不保存本地 JSON。下面两个参数用于读取你已经持有的旧版归档：归档中需要相邻的 `metadata.json` 和 `summary.json`，不能直接把网页链接作为参数。

```bash
# 新测一次，并与已有归档对比
bash <(curl -fsSL https://laozig.github.io/fio-bench/run) --profile compare --repeats 3 --baseline ./old-report

# 只比较两个已有归档，不运行 FIO
bash <(curl -fsSL https://laozig.github.io/fio-bench/run) --diff ./older-report ./old-report
```

档位、文件大小、预热、轮数、fio 版本等测试配置必须匹配。

</details>

## 采集哪些信息

| 分类 | 显示内容 |
| --- | --- |
| 系统环境 | 容器/虚拟化、架构、操作系统/内核、运行时间、负载、用户/进程/服务数量、区域设置 |
| 公网 IP | 优先 IPv4，失败时回退 IPv6；IPv4 只显示前两段，IPv6 只显示前三段 |
| 硬件 | BIOS、网卡、CPU 型号/线程/状态/缓存/指令集、显卡、内存用量和可见的内存线索 |
| Sysbench | CPU 单线程、多线程（可用时）和内存顺序读写 |
| 磁盘 | 测试设备、文件系统、型号、接口、总/已用/可用空间、占用率 |
| 磁盘属性 | 逻辑/物理扇区大小、I/O 调度器、写入缓存、旋转标志、TRIM/discard 上限、Inode 使用量 |
| 磁盘健康 | 有 `smartctl` 且能读取时显示 SMART 状态、温度、NVMe 已用寿命 |

只显示系统可见的信息。虚拟化探测失败时显示“未知”，未取得可靠结果不会直接写成“物理机”。虚拟盘属性、气球驱动和 KSM 状态不能说明宿主机物理硬件情况。

Sysbench CPU 每轮约 3 秒，内存每项最多约 2 秒；多线程仅在进程可用的逻辑 CPU 多于 1 时运行。内存成绩可能受 CPU 缓存影响。

报告上传包含这些系统、硬件和测速信息，公网 IP 在上传前已经脱敏。完整报告保存在在线服务中 30 天；需要禁止上传时使用 `--no-web-report`。

## 适用环境与文件清理

### 适用环境

- **Linux VPS、虚拟机、实体机**：按依赖和文件系统能力判断。不同发行版、旧版本系统的软件包可能不同。
- **WSL2**：测 Linux 根文件系统，不测试 Windows `C:` 目录。
- **Docker / LXC**：根文件系统须可写且支持所需 I/O 模式；结果是容器可见的表现。
- **原生 Windows、macOS、BSD**：不能直接运行这份 Linux 脚本。

测速不要求 root，但系统根文件系统上必须有可写目录和足够空间。默认优先选择 `/var/tmp`，只使用与 `/` 位于同一文件系统的目录；不测独立挂载的 `/data`。持续读写采样要求 `/dev/shm` 为 `tmpfs`，深测也包含此要求。

### 临时文件与退出

正常结束或按 **Ctrl+C** 会关闭测试文件并清理采样。测试文件在创建后解除目录链接，关闭后释放空间；强制退出时，若 fio 子进程仍在运行，空间要等这些进程关闭文件后才释放。

启动时只清理当前用户创建、具有项目标记且没有活跃测速锁的采样目录。对于旧版本遗留的有名测试文件，会先列出路径和大小；一键菜单中确认旧测速已退出后，输入 `y` 才删除。

FIO 原始 JSON 通过管道读入内存，持续采样在 `/dev/shm` 中临时保存并清理；两者都不是保存在磁盘上的报告 JSON。

## 常见问题

### 缺少 Python、fio 或 findmnt

先运行对应系统的依赖安装命令。如果 `fio --version` 不是 `fio-数字版本`，确认安装的是 **Flexible I/O Tester**。

### 空间不足

先查看根文件系统剩余空间：

```bash
df -h /
```

需要的空间为测试文件大小加安全余量。可以选快测，或用 `--size 512MiB` 等明确修改文件大小；修改配置后应使用相同配置做对比。

### 找不到 /dev/tty，或者菜单不能操作

在交互 Bash 终端中运行。自动化、脚本和管道环境应显式指定档位：

```bash
bash <(curl -fsSL https://laozig.github.io/fio-bench/run) --profile quick
```

### CPU/内存测速没有成绩

确认安装了 `sysbench`。单线程机器不显示多线程成绩；未安装时显示跳过提示，FIO 磁盘测试继续。

### 不显示温度、寿命，或虚拟化显示未知

说明系统没有提供可读取的信息，或检测工具不可用。安装 `smartmontools` 后也不保证 VPS 能读取宿主机硬盘 SMART。

### 网页报告打不开、空白或找不到

先检查网络并按 **Ctrl+F5** 强制刷新；页面提示连接失败时可点击“重试读取报告”。确认使用终端输出的完整链接。报告保留 30 天，过期或上传失败的报告无法凭链接恢复。

### NodeSeek 复制失败或显示不对

允许网页访问剪贴板，刷新后重新点击“复制 NodeSeek 格式”。直接粘贴生成的 Markdown，不再套代码块。手机或很窄的页面可能需要横向查看完整表格。

### 短测很快，长测下降明显

先在相近负载下复测同一档位，再查看持续读写的首尾变化。缓存、限额和宿主机负载都可能影响速度，不能仅凭这一点确定原因。

## 项目文件与参考

| 文件 | 用途 |
| --- | --- |
| [run](run) | 一键入口、档位菜单、Sysbench 安装提示 |
| [fio-bench.sh](fio-bench.sh) | 环境采集、FIO 测试和报告上传 |
| [docs/index.html](docs/index.html) | SVG 网页报告和 NodeSeek 复制功能 |
| [worker/index.js](worker/index.js) | 在线报告 API 与 30 天保留设置 |

终端布局、ANSI 配色与报告展示参考 [HardwareQuality](https://github.com/xykt/HardwareQuality) 和 [NodeQuality](https://nodequality.com/)。
