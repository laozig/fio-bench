#!/usr/bin/env bash
if ! command -v python3 >/dev/null 2>&1; then
    printf '%s\n' '错误：缺少 python3，请先手动安装。' >&2
    exit 127
fi

exec python3 - "${0##*/}" "$@" <<'PYTHON'
import argparse
import base64
import fcntl
import ipaddress
import json
import locale
import math
import os
import re
import shlex
import shutil
import signal
import stat
import statistics
import subprocess
import sys
import tempfile
import termios
import time
import unicodedata
from contextlib import ExitStack, contextmanager, suppress
from dataclasses import asdict, dataclass, replace
from datetime import datetime, timedelta, timezone
from pathlib import Path


SCRIPT_VERSION = "v2026.12.14.1"
MIB = 1024 ** 2
GIB = 1024 * MIB
RESELECT_PROFILE = 75
PRESETS = {"quick": (GIB, 10, 0), "compare": (4 * GIB, 30, 5),
           "sweep": (GIB, 5, 0), "sustained": (4 * GIB, 60, 0),
           "db": (GIB, 15, 2), "deep": (2 * GIB, 10, 0)}
PROFILE_TITLES = {"quick": "快测", "compare": "复测", "sweep": "块大小扫描",
                  "sustained": "持续吞吐", "db": "数据库 I/O", "deep": "完整深测"}
SWEEP_BLOCKS = (4096, 16384, 65536, 262144, MIB)
DIRECTIONS = (("read", "读取:"), ("write", "写入:"))
COLORS = ((160, 31), (208, 33), (42, 32))
CYAN = "\033[36m"
GREEN = "\033[32m"
BOLD = "\033[1m"
MUTED = "\033[90m"
STORAGE_BADGE = "\033[48;5;250m\033[30m"
RESET = "\033[0m"
ANSI_COLOR = re.compile(r"\033\[[0-9;]+m")
FIELD_WIDTH = 16
TABLE_LABEL_WIDTH = 9
TEMP_SUFFIX = "[a-z0-9_]" * 8
TRACE_PREFIX = ".fio-bench.trace."
TRACE_MARKER = ".ready"
TRACE_LOG = re.compile(r"[0-9]+-LONG_(?:READ|WRITE)_bw(?:\.[0-9]+)?\.log")


@dataclass(frozen=True)
class Workload:
    key: str
    title: str
    random: bool
    block_size: int
    depth: int
    thresholds: tuple

    def job_name(self, direction):
        return f"{self.key}_{direction.upper()}"


WORKLOADS = (
    Workload("R1", "RND4K/Q1", True, 4096, 1, (5, 50)),
    Workload("R32", "RND4K/Q32", True, 4096, 32, (20, 500)),
    Workload("S1", "SEQ1M/Q1", False, MIB, 1, (100, 1000)),
    Workload("S8", "SEQ1M/Q8", False, MIB, 8, (150, 2000)),
)


@dataclass(frozen=True)
class TestCase:
    name: str
    group: str
    title: str
    rw: str
    block_size: int
    depth: int
    runtime: int
    ramp: int
    trace: bool = False
    sync: bool = False
    limit: int = 0

    @property
    def directions(self):
        return ("read", "write") if self.rw == "randrw" else (self.rw.replace("rand", ""),)

    def result_key(self, direction):
        return f"{self.name}_{direction.upper()}" if self.rw == "randrw" else self.name


class BenchError(Exception):
    pass


class InsufficientSpace(BenchError):
    def __init__(self, target, free, required):
        super().__init__(f"{target} 可用 {format_size(free)}，需要 {format_size(required)}（含安全余量）")
        self.free = free


class Interrupted(Exception):
    def __init__(self, signum):
        super().__init__(f"测试中断（{signal.Signals(signum).name}）。")
        self.signum = signum


def interrupt(signum, _frame):
    raise Interrupted(signum)


def parse_size(text):
    match = re.fullmatch(r"([0-9]{1,19})([KMGT](?:IB)?|B)?", text.upper())
    if not match:
        raise argparse.ArgumentTypeError("使用字节数或二进制单位，例如 1G、512MiB")
    unit = (match[2] or "B")[0]
    size = int(match[1]) * 1024 ** "BKMGT".index(unit)
    if size < MIB or size % MIB or size > (1 << 63) - 1:
        raise argparse.ArgumentTypeError("文件大小须为 1 MiB 的正整数倍，且小于 8 EiB")
    return size


def parse_only(values):
    selectors = []
    for value in values or ():
        for part in value.split(","):
            selector = part.strip().upper()
            if not selector:
                raise BenchError("--only 不能包含空项目，请用逗号分隔测试项编号")
            if selector not in selectors:
                selectors.append(selector)
    return selectors


def parse_args():
    parser = argparse.ArgumentParser(
        prog=sys.argv[1],
        description="使用 fio 测试系统根文件系统，只读写临时普通文件，不对裸设备测速。",
        epilog="依赖：Linux、fio（libaio）、Python 3.7+、findmnt。"
        "测速会占用磁盘 I/O；文件大小不是累计写入量上限。",
        allow_abbrev=False,
    )
    parser.add_argument("--profile", choices=PRESETS, default="quick",
                        help="quick 快测 / compare 复测 / sweep 块大小 / sustained 长测 / db 数据库 / deep 全部 I/O")
    parser.add_argument("--size", type=parse_size, metavar="SIZE", help="覆盖预设文件大小，例如 2G")
    parser.add_argument("--runtime", type=int, metavar="SEC", help="覆盖每项统计时间（秒，正整数）")
    parser.add_argument("--ramp", type=int, metavar="SEC", help="覆盖每项预热时间（秒，可为 0）")
    parser.add_argument("--only", action="append", metavar="ITEMS",
                        help="只运行指定测试项，逗号分隔；基名运行读写，也可写 S1_READ 等单向项目")
    parser.add_argument("--list-tests", action="store_true", help="列出当前档位可选测试项并退出")
    parser.add_argument("--repeats", type=int, default=1, metavar="N",
                        help="重复该档位的所有测试（默认 1；用 3 做复测）")
    parser.add_argument("--details", action="store_true", help="显示每轮吞吐与 IOPS 范围")
    parser.add_argument("--health", action="store_true", help="额外显示 SMART 探测状态（可见指标默认显示）")
    parser.add_argument("--no-web-report", action="store_true", help="不上传数据或生成网页报告链接")
    parser.add_argument("--write-budget", type=parse_size, metavar="SIZE", help="逻辑写入总预算，含预写；限写项不预热")
    parser.add_argument("--baseline", type=Path, metavar="REPORT", help="与旧的归档目录或 summary.json 对比")
    parser.add_argument("--diff", type=Path, nargs=2, metavar=("BEFORE", "AFTER"), help="比较两个旧报告，不运行 fio")
    parser.add_argument("--no-color", action="store_true", help="禁用颜色（重定向时自动禁用）")
    parser.add_argument("--check-space", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args(sys.argv[2:])
    args.runtime_override, args.ramp_override = args.runtime, args.ramp
    args.only_items = parse_only(args.only)
    size, runtime, ramp = PRESETS[args.profile]
    args.size = size if args.size is None else args.size
    args.runtime = runtime if args.runtime is None else args.runtime
    args.ramp = ramp if args.ramp is None else args.ramp
    if args.runtime < 1 or args.ramp < 0 or args.repeats < 1:
        parser.error("--runtime 和 --repeats 须大于 0，--ramp 须大于等于 0")
    if args.diff and args.baseline:
        parser.error("--diff 与 --baseline 不能同时指定")
    return args


def system_test_directories():
    root = Path("/")
    root_device = root.stat().st_dev
    candidates = [Path("/var/tmp"), Path("/tmp")]
    with suppress(RuntimeError):
        candidates.append(Path.home())
    directories = []
    for candidate in (*candidates, root):
        if not candidate.is_absolute():
            continue
        with suppress(OSError, RuntimeError):
            directory = candidate.resolve(strict=True)
            if (directory not in directories and directory.is_dir() and directory.stat().st_dev == root_device
                    and os.access(directory, os.W_OK | os.X_OK)):
                directories.append(directory)
    if directories:
        return directories
    raise BenchError("系统根文件系统没有可写的测速目录；请确认 /var/tmp 或用户目录位于该文件系统且可写")


def build_plan(args):
    cases = []

    def add(name, group, title, rw, block, depth, runtime, ramp=0, trace=False, sync=False):
        seconds = runtime if args.runtime_override is None else args.runtime_override
        warmup = ramp if args.ramp_override is None else args.ramp_override
        cases.append(TestCase(name, group, title, rw, block, depth, seconds, warmup, trace, sync))

    if args.profile in ("quick", "compare", "deep"):
        for workload in WORKLOADS:
            for direction, _ in DIRECTIONS:
                rw = f"rand{direction}" if workload.random else direction
                add(workload.job_name(direction), "core", workload.title, rw,
                    workload.block_size, workload.depth, args.runtime, args.ramp)
    if args.profile in ("sweep", "deep"):
        for block in SWEEP_BLOCKS:
            for direction, _ in DIRECTIONS:
                add(f"SWEEP{block}_{direction.upper()}", "sweep", format_size(block), direction, block, 4, 5)
    if args.profile in ("sustained", "deep"):
        for direction, _ in DIRECTIONS:
            add(f"LONG_{direction.upper()}", "sustained", "顺序 1 MiB/Q8", direction, MIB, 8, 60, trace=True)
    if args.profile in ("db", "deep"):
        add("DB_MIX", "db", "4 KiB 混合读写 70/30", "randrw", 4096, 8, 15, 2)
        add("DB_SYNC", "db", "4 KiB 同步写", "write", 4096, 1, 15, 2, sync=True)
    if not cases:
        raise BenchError("当前档位没有可运行的项目")
    selectors = getattr(args, "only_items", [])
    if selectors:
        available = {}
        for case in cases:
            names = [case.name]
            if case.name.endswith(("_READ", "_WRITE")):
                names.append(case.name.rsplit("_", 1)[0])
            for name in names:
                available.setdefault(name, set()).add(case.name)
        unknown = [selector for selector in selectors if selector not in available]
        if unknown:
            choices = "、".join(sorted(available))
            raise BenchError(f"--only 含当前档位不存在的项目：{'、'.join(unknown)}。可选：{choices}")
        selected = set().union(*(available[selector] for selector in selectors))
        cases = [case for case in cases if case.name in selected]
    if args.write_budget is not None:
        writers = [case for case in cases if "write" in case.directions]
        if not writers:
            raise BenchError("--write-budget 需要至少一个写入测试项目")
        allocation = (args.write_budget - args.size) // (args.repeats * len(writers))
        if allocation < max(case.block_size for case in writers):
            raise BenchError("写入预算太小：须覆盖预写和各轮写入项目的至少一个块")
        cases = [replace(case, limit=allocation // case.block_size * case.block_size, ramp=0)
                 if "write" in case.directions else case for case in cases]
    return cases


def selected_workloads(plan):
    selected = {case.name for case in plan if case.group == "core"}
    return [workload for workload in WORKLOADS
            if workload.job_name("read") in selected or workload.job_name("write") in selected]


def selected_directions(plan, group):
    return [(direction, label) for direction, label in DIRECTIONS
            if any(case.group == group and direction in case.directions for case in plan)]


def print_test_choices(args, plan):
    print(f"{PROFILE_TITLES[args.profile]}（--profile {args.profile}）可选测试项：")
    families = {}
    for case in plan:
        family = case.name.rsplit("_", 1)[0] if case.name.endswith(("_READ", "_WRITE")) else case.name
        families.setdefault(family, []).append(case)
    for family, cases in families.items():
        directions = []
        for case in cases:
            for direction in case.directions:
                if direction not in directions:
                    directions.append(direction)
        direction_text = "、".join("读取" if direction == "read" else "写入" for direction in directions)
        print(f"  {family:<12} {cases[0].title:<16} {direction_text}")
        variants = [case.name for case in cases if case.name != family]
        if variants:
            print(f"  {'':<12} 单向项目：{'、'.join(variants)}")
    print("用 --only 选择基名可同时运行读写，例如 --only S1,S8；也可指定单项如 S1_READ。")


def format_size(size):
    for factor, unit in ((1024 ** 4, "TiB"), (GIB, "GiB"), (MIB, "MiB"), (1024, "KiB")):
        if size >= factor:
            return f"{size / factor:.4g} {unit}"
    return f"{size} B"


def required_space(size):
    return size + max(128 * MIB, size // 10)


def check_disk_space(target, size):
    disk = shutil.disk_usage(target)
    required = required_space(size)
    if disk.free < required:
        raise InsufficientSpace(target, disk.free, required)
    return disk


def capture(command, timeout=None, env=None):
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True, errors="replace", check=False, timeout=timeout, env=env)
    if result.returncode:
        detail = (result.stderr or result.stdout).strip()
        raise BenchError(f"{Path(command[0]).name} 退出码 {result.returncode}：{detail}")
    return result.stdout


def optional_output(command, timeout=2):
    with suppress(BenchError, OSError, subprocess.TimeoutExpired):
        return capture(command, timeout=timeout, env=dict(os.environ, LC_ALL="C")).strip()
    return None


def read_text(path):
    with suppress(OSError):
        return Path(path).read_text(encoding="utf-8", errors="replace").strip()
    return ""


def styled(text, code, color):
    return f"{code}{text}{RESET}" if color else text


def display_width(text):
    return sum(2 if unicodedata.east_asian_width(char) in ("W", "F") else 1
               for char in ANSI_COLOR.sub("", text) if not unicodedata.combining(char))


def pad(text, width, center=False):
    gap = width - display_width(text)
    if gap < 0:
        plain = ANSI_COLOR.sub("", text)
        end = 0
        remaining = width - 1
        for char in plain:
            size = display_width(char)
            if size > remaining:
                break
            remaining -= size
            end += 1
        text = plain[:end] + "…"
        gap = remaining
    left = gap // 2 if center else 0
    return " " * left + text + " " * (gap - left)


def table_layout(columns):
    cell_width = 20 if columns >= 92 else 17
    groups = 4 if columns >= 80 else 2 if columns >= 44 else 1
    return cell_width, groups


def rule(width, color):
    print(styled("─" * width, MUTED, color))


def report_header(width, color):
    stamp = datetime.now(timezone(timedelta(hours=8))).strftime("%Y-%m-%d %H:%M:%S")
    label = f"{stamp} 北京时间"
    if display_width(label) > width:
        label = f"{stamp} UTC+8"
    digest = os.environ.get("FIO_BENCH_SCRIPT_SHA256", "")
    version = f"版本 {SCRIPT_VERSION}"
    if re.fullmatch(r"[0-9a-f]{64}", digest):
        version += f" / {digest[:8]}"
    heading = f"{label} · {version}"
    print()
    rule(width, color)
    print(styled(pad("FIO 磁盘性能报告", width, center=True).rstrip(), BOLD + CYAN, color))
    for line in ("https://github.com/laozig/fio-bench",
                 "bash <(curl -fsSL https://laozig.github.io/fio-bench/run)"):
        print(pad(line, max(width, display_width(line)), center=True).rstrip())
    for line in (heading,) if display_width(heading) <= width else (label, version):
        print(styled(pad(line, width, center=True).rstrip(), MUTED, color))
    rule(width, color)


def section(number, title, color, *, spaced=True):
    print(("\n" if spaced else "") + styled(f"{number}、{title}", BOLD + CYAN, color))


def field(label, value, width, color, accent=GREEN):
    name = pad(f"{label}：" if label else "", FIELD_WIDTH)
    text = pad(value, width - FIELD_WIDTH).rstrip()
    print(styled(name, CYAN, color) + styled(text, accent, color and bool(accent)))


def field_parts(label, parts, width, color):
    line = ""
    for part in parts:
        joined = f"{line} · {part}" if line else part
        if line and display_width(joined) > width - FIELD_WIDTH:
            field(label, line, max(width, FIELD_WIDTH + display_width(line)), color)
            label, line = "", part
        else:
            line = joined
    if line:
        field(label, line, max(width, FIELD_WIDTH + display_width(line)), color)


def meter(value, total, length, color, minimum=0):
    filled = min(length, max(minimum, round(length * value / total))) if value and total else 0
    remaining = length - filled
    if not color:
        return "[" + "#" * filled + "." * remaining + "]"
    return styled(" " * filled, "\033[48;5;37m", True) + styled(" " * remaining, "\033[48;5;238m", True)


def show_progress(completed, total, title, width, color):
    prefix = meter(completed, total, min(16, max(6, width - 28)), color)
    status = f"{prefix}  {completed:02d}/{total:02d}  {title}"
    print("\r\033[2K" + pad(status, width - 1).rstrip(), end="", flush=True)


def system_disk(source):
    device = source.split("[", 1)[0] if isinstance(source, str) else ""
    lsblk = shutil.which("lsblk")
    if not lsblk or not device.startswith("/dev/"):
        return None
    try:
        columns = "NAME,KNAME,TYPE,MODEL,TRAN"
        devices = json.loads(capture([lsblk, "-Jslp", "-o", columns, "--", device], timeout=3))["blockdevices"]
        disks = {info["name"]: info for info in devices
                 if info["type"] == "disk" and info["name"].startswith("/dev/")}
    except (BenchError, OSError, AttributeError, KeyError, TypeError, ValueError, subprocess.TimeoutExpired):
        return None
    return next(iter(disks.values())) if len(disks) == 1 else None


def disk_interface(info):
    transport = str(info.get("tran") or "").strip().lower()
    interfaces = {"nvme": "NVMe", "sata": "SATA", "ata": "ATA", "sas": "SAS", "usb": "USB",
                  "virtio": "VirtIO", "scsi": "SCSI", "spi": "SCSI", "iscsi": "iSCSI", "fc": "FC"}
    if transport in interfaces and transport not in ("scsi", "spi"):
        return interfaces[transport]
    drivers = {"virtio_blk": "VirtIO", "virtio_scsi": "VirtIO", "hv_storvsc": "Hyper-V SCSI", "nvme": "NVMe"}
    kernel_name = Path(str(info.get("kname") or info["name"])).name
    with suppress(OSError, RuntimeError):
        path = (Path("/sys/class/block") / kernel_name / "device").resolve(strict=True)
        for parent in (path, *path.parents):
            if parent == Path("/sys"):
                break
            with suppress(OSError, RuntimeError):
                driver = (parent / "driver").resolve(strict=True).name
                if driver in drivers:
                    return drivers[driver]
    return interfaces.get(transport, "")


def device_label(value):
    return "".join(char for char in str(value or "") if char.isprintable()).strip()


def device_health(source):
    result = {"diagnostic": "未找到可查询的单个磁盘"}
    info = system_disk(source)
    if info is None:
        return result
    result["model"] = device_label(info.get("model"))
    result["interface"] = disk_interface(info)
    smartctl = shutil.which("smartctl")
    if not smartctl:
        result["diagnostic"] = "未安装 smartctl"
        return result
    result["diagnostic"] = "未读到设备数据"
    try:
        probe = subprocess.run([smartctl, "-ja", info["name"]], capture_output=True, text=True,
                               errors="replace", timeout=8, check=False)
        if probe.returncode < 0 or probe.returncode & 0x03:
            return result
        data = json.loads(probe.stdout)
        if not result["model"]:
            result["model"] = device_label(data.get("model_name"))
        nvme = data.get("nvme_smart_health_information_log") or {}
        temperature = nvme.get("temperature", (data.get("temperature") or {}).get("current"))
        wear = nvme.get("percentage_used")
        zero_is_unknown = (result["interface"] in ("VirtIO", "Hyper-V SCSI")
                           or result["model"].casefold().startswith("qemu"))
        if type(temperature) is int and -273 < temperature < 1000 and (temperature != 0 or not zero_is_unknown):
            result["temperature_c"] = temperature
        if type(wear) is int and 0 <= wear <= 255:
            result["wear_percent"] = wear
        passed = (data.get("smart_status") or {}).get("passed")
        critical = nvme.get("critical_warning")
        if passed is False or probe.returncode & 0x38 or (type(critical) is int and critical > 0):
            result["status"] = "告警"
        elif probe.returncode & 0xC0:
            result["status"] = "有错误或自检记录"
        elif passed is True:
            result["status"] = "通过"
        elif "temperature_c" in result or "wear_percent" in result:
            result["diagnostic"] = "部分指标可见"
    except subprocess.TimeoutExpired:
        result["diagnostic"] = "读取超时"
    except (OSError, TypeError, ValueError, AttributeError):
        pass
    return result


def health_rows(health, details=False):
    rows = []
    if health.get("model"):
        rows.append(["设备型号", health["model"]])
    if health.get("interface"):
        rows.append(["磁盘接口", health["interface"]])
    status = health.get("status") or (health.get("diagnostic") if details else None)
    if status:
        rows.append(["SMART", status])
    if "temperature_c" in health:
        rows.append(["温度", f"{health['temperature_c']} °C"])
    if "wear_percent" in health:
        rows.append(["已用寿命", f"{health['wear_percent']}% · NVMe"])
    return rows


def distribution_name():
    release = read_text("/etc/os-release") or read_text("/usr/lib/os-release")
    match = re.search(r"^PRETTY_NAME=(.+)$", release, flags=re.MULTILINE)
    if match:
        with suppress(ValueError):
            return device_label(" ".join(shlex.split(match[1])))
    return ""


def uptime_label():
    match = re.match(r"([0-9]+)(?:\.[0-9]+)?(?:\s|$)", read_text("/proc/uptime"))
    if match:
        days, minutes = divmod(int(match[1]) // 60, 1440)
        hours, minutes = divmod(minutes, 60)
        return f"{days} 天 {hours} 小时 {minutes} 分钟"
    return ""


def process_status():
    parts = []
    sessions = optional_output(["who"])
    if sessions is not None:
        users = {line.split(None, 1)[0] for line in sessions.splitlines() if line.strip()}
        parts.append(f"{len(users)} 登录用户")
    with suppress(OSError):
        processes = sum(entry.name.isdecimal() for entry in Path("/proc").iterdir())
        parts.append(f"{processes} 进程")
    services = optional_output(["systemctl", "list-units", "--type=service", "--all",
                                "--no-legend", "--no-pager", "--plain", "--full"])
    if services is not None:
        active = total = 0
        for line in services.splitlines():
            columns = line.split(None, 3)
            if len(columns) >= 3 and columns[0].endswith(".service") and columns[1] == "loaded":
                total += 1
                active += columns[2] == "active"
        parts.append(f"服务 {active}/{total} 活跃")
    return parts


def regional_settings():
    name = locale.setlocale(locale.LC_CTYPE)
    parts = [name] if "." in name else [name, locale.nl_langinfo(locale.CODESET)]
    zone = os.environ.get("TZ")
    if zone is None:
        with suppress(OSError):
            zone = os.readlink("/etc/localtime").partition("/zoneinfo/")[2]
    zone = (zone or "").lstrip(":").rsplit("/zoneinfo/", 1)[-1]
    local_time = datetime.now().astimezone().strftime("%Z %z").strip()
    if re.fullmatch(r"[A-Za-z0-9_.+-]+(?:/[A-Za-z0-9_.+-]+)+", zone):
        local_time = f"{zone} {local_time}"
    return [device_label(part) for part in (*parts, local_time) if part]


def cpu_fields(number):
    fields = {}
    selected = {}
    for block in read_text("/proc/cpuinfo").split("\n\n"):
        details = {}
        for line in block.splitlines():
            key, _, value = line.partition(":")
            if value.strip():
                details[key.strip()] = value.strip()
        for key, value in details.items():
            fields.setdefault(key, value)
        if details.get("processor") == str(number):
            selected = details
    fields.update(selected)
    return fields


def cpu_topology(available, directory):
    threads = len(available) or os.cpu_count()
    if available:
        cores = {read_text(directory / f"cpu{number}/topology/thread_siblings_list") for number in available}
        if all(cores):
            return f"{len(cores)} 核 / {threads} 线程"
    return f"{threads} 线程（核心数不可见）" if threads is not None else "不可见"


def cpu_frequency(fields, directory):
    for value, scale in ((fields.get("cpu MHz", ""), 1),
                         (read_text(directory / "cpufreq/scaling_cur_freq"), 1000)):
        with suppress(ValueError):
            frequency = float(value) / scale
            if math.isfinite(frequency) and frequency > 0:
                return frequency
    return None


def cpu_counters():
    with suppress(OSError, ValueError):
        with Path("/proc/stat").open(encoding="ascii", errors="replace") as details:
            name, *values = details.readline().split()
        ticks = [int(value) for value in values[:8]]
        if name == "cpu" and len(ticks) >= 5:
            return sum(ticks), sum(ticks[3:5]) + sum(ticks[7:8])
    return None


def cpu_utilization():
    before = cpu_counters()
    if before is not None:
        time.sleep(0.2)
        after = cpu_counters()
        if after is not None and after[0] > before[0]:
            idle = after[1] - before[1]
            return min(100, max(0, 100 * (1 - idle / (after[0] - before[0]))))
    return None


def cpu_cache(directory):
    sizes = {}
    for index in sorted((directory / "cache").glob("index*")):
        level, kind = (read_text(index / name) for name in ("level", "type"))
        size = re.fullmatch(r"([0-9]+)([KMG])", read_text(index / "size"))
        if not level.isdecimal() or not size or kind not in ("Data", "Instruction", "Unified"):
            continue
        suffix = {"Data": "d", "Instruction": "i", "Unified": ""}[kind]
        sizes[f"L{level}{suffix}"] = int(size[1]) * 1024 ** ("KMG".index(size[2]) + 1)
    return [f"{key} {format_size(size)}" for key, size in sorted(sizes.items()) if size]


def cpu_instruction_set(flags):
    features = (("VT-x/AMD-V", bool(flags & {"vmx", "svm"})), ("AES-NI", "aes" in flags),
                ("AVX2", "avx2" in flags), ("BMI1/2", {"bmi1", "bmi2"} <= flags),
                ("EPT/NPT", bool(flags & {"ept", "npt"})))
    return [f"{label} {'✔' if present else '✘'}" for label, present in features]


def sysbench_cpu(tool, threads):
    output = optional_output([tool, "cpu", f"--threads={threads}", "--time=3", "--cpu-max-prime=10000", "run"], timeout=6)
    rate = re.search(r"^\s*events per second:\s*([0-9]+(?:\.[0-9]+)?)\s*$", output or "", flags=re.MULTILINE)
    if rate:
        events = float(rate[1])
        if math.isfinite(events) and events > 0:
            return events
    return None


def cpu_information(architecture):
    available = set()
    with suppress(AttributeError, OSError):
        available = os.sched_getaffinity(0)
    number = min(available, default=0)
    directory = Path("/sys/devices/system/cpu")
    processor = directory / f"cpu{number}"
    fields = cpu_fields(number)
    model = next((fields[key] for key in ("model name", "Processor", "Hardware", "cpu") if key in fields), "型号不可见")
    model = device_label(model)
    topology = cpu_topology(available, directory)
    x86 = re.fullmatch(r"x86_64|i[3-6]86", architecture) is not None
    flags = set(fields.get("flags", "").split())
    status = []
    if x86 and (flags or architecture == "x86_64"):
        status.append("32/64 位" if architecture == "x86_64" or "lm" in flags else "32 位")
    if fields.get("stepping", "").isdecimal():
        status.append(f"步进 {fields['stepping']}")
    frequency = cpu_frequency(fields, processor)
    if frequency is not None:
        status.append(f"{frequency:.1f} MHz")
    utilization = cpu_utilization()
    if utilization is not None:
        status.append(f"利用率 {utilization:.0f}%")
    caches = cpu_cache(processor)
    instructions = cpu_instruction_set(flags) if x86 and flags else []
    details = [(label, parts) for label, parts in (("CPU 状态", status), ("CPU 缓存", caches), ("指令集", instructions))
               if parts]
    return model, topology, details, len(available)


def pci_devices():
    output = optional_output(["lspci", "-Dnn"], timeout=3) or ""
    devices = re.findall(r"\[([0-9a-f]{4})\]:[ \t]+([^\n]+)", output, flags=re.IGNORECASE)
    if devices:
        for category, model in devices:
            yield category.lower(), device_label(model)
        return
    vendors = {"8086": "Intel", "10de": "NVIDIA", "1002": "AMD", "1af4": "Red Hat/VirtIO"}
    for device in sorted(Path("/sys/bus/pci/devices").glob("*")):
        category = re.fullmatch(r"0x([0-9a-f]{4})[0-9a-f]{2}", read_text(device / "class"))
        vendor, product, revision = (read_text(device / name)[2:] for name in ("vendor", "device", "revision"))
        if category and re.fullmatch(r"[0-9a-f]{4}:[0-9a-f]{4}", f"{vendor}:{product}"):
            model = f"{vendors.get(vendor, 'PCI')} [{vendor}:{product}]"
            if re.fullmatch(r"[0-9a-f]{2}", revision):
                model += f" (rev {revision})"
            yield category[1], model


def pci_models():
    models = {"芯片组": [], "声卡": [], "网卡": [], "显卡": []}
    for category, model in pci_devices():
        if category in ("0600", "0601"):
            label = "芯片组"
        elif category in ("0401", "0403"):
            label = "声卡"
        elif category.startswith("02"):
            label = "网卡"
        elif category.startswith("03"):
            label = "显卡"
        else:
            continue
        if model and model not in models[label]:
            models[label].append(model)
    return models


def memory_stats():
    sizes = {}
    with suppress(OSError):
        with Path("/proc/meminfo").open(encoding="ascii", errors="replace") as details:
            for line in details:
                match = re.fullmatch(r"(MemTotal|MemAvailable):\s+(\d+)\s+kB", line.strip())
                if match:
                    sizes[match.group(1)] = int(match.group(2)) * 1024
    return sizes.get("MemTotal"), sizes.get("MemAvailable")


def memory_status():
    total, available = memory_stats()
    if not total:
        parts = ["容量不可见"]
    else:
        parts = [f"总量 {format_size(total)}"]
        if available is not None and available <= total:
            used = total - available
            parts.extend([f"已用 {format_size(used)} ({used / total:.0%})",
                          f"可用 {format_size(available)} ({available / total:.0%})"])
        else:
            parts.append("用量不可见")
    return parts


def memory_virtualization():
    balloon = any((Path("/sys/module") / driver).is_dir()
                  for driver in ("virtio_balloon", "hv_balloon", "vmw_balloon", "xen_balloon"))
    ksm = "KSM 不可见"
    with suppress(OSError):
        state = Path("/sys/kernel/mm/ksm/run").read_text(encoding="ascii").strip()
        ksm = {"1": "KSM 扫描中", "0": "KSM 未扫描", "2": "KSM 未扫描"}.get(state, ksm)
    return ["气球驱动可见" if balloon else "未见气球驱动", ksm]


def masked_public_ip():
    curl = shutil.which("curl")
    if not curl:
        return None
    for family, endpoint in (("-4", "https://api.ipify.org"), ("-6", "https://api6.ipify.org")):
        try:
            result = subprocess.run(
                [curl, "-q", family, "-fsS", "--connect-timeout", "1", "--max-time", "3", endpoint],
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False, timeout=3.5,
            )
            if result.returncode:
                continue
            address = ipaddress.ip_address(result.stdout.decode("ascii", errors="ignore").strip())
            if address.version == 4 and family == "-4":
                octets = str(address).split(".")
                return f"{octets[0]}.{octets[1]}.*.*"
            if address.version == 6 and family == "-6":
                hextets = [f"{int(part, 16):x}" for part in address.exploded.split(":")]
                return ":".join(hextets[:3] + ["*"] * 5)
        except (OSError, subprocess.TimeoutExpired, ValueError):
            continue
    return None


def sysbench_memory(tool, operation):
    command = [tool, "memory", "--threads=1", "--time=2", "--memory-block-size=1M", "--memory-total-size=1G",
               "--memory-access-mode=seq", f"--memory-oper={operation}", "run"]
    output = optional_output(command, timeout=4) or ""
    rate = re.search(r"\(([0-9]+(?:\.[0-9]+)?)\s+MiB/sec\)", output)
    if rate:
        bandwidth = float(rate.group(1))
        if math.isfinite(bandwidth) and bandwidth > 0:
            latency = re.search(r"^[ \t]*avg:[ \t]+([0-9]+(?:\.[0-9]+)?)[ \t]*$", output, flags=re.MULTILINE)
            average = float(latency.group(1)) if latency else None
            return bandwidth, average if average is not None and math.isfinite(average) else None
    return None


def describe_sysbench(available_threads, details, width, color):
    tool = shutil.which("sysbench")
    if not tool:
        if details:
            field_parts("Sysbench", ["未安装，跳过 CPU 和内存测速"], width, color)
        return [("Sysbench", ["未安装，跳过 CPU 和内存测速"])]
    overview = []
    cpu_parts = []
    thread_counts = (1, available_threads) if available_threads > 1 else (1,)
    for threads in thread_counts:
        rate = sysbench_cpu(tool, threads)
        if rate is not None:
            label = "单线程" if threads == 1 else f"{threads} 线程合计"
            cpu_parts.append(f"{label} {rate:,.2f} 次/秒")
    if cpu_parts:
        cpu_parts[0] = f"Sysbench {cpu_parts[0]}"
        overview.append(("CPU 测速", cpu_parts))
        if details:
            field_parts("CPU 测速", cpu_parts, width, color)
    results = [sysbench_memory(tool, direction) for direction, _ in DIRECTIONS]
    if all(result is not None for result in results):
        speeds = [f"{rate:,.1f}" for rate, _ in results]
        overview.append(("内存测速", [f"Sysbench 读/写 {' / '.join(speeds)} MiB/s"]))
        if details:
            field_parts("内存测速", [f"Sysbench 读 {speeds[0]} MiB/s", f"写 {speeds[1]} MiB/s"], width, color)
            if all(latency is not None for _, latency in results):
                times = [f"{format_number(latency)} ms" if latency else "低于计时精度" for _, latency in results]
                field_parts("块平均耗时", [f"{label} {value}" for label, value in zip(("读", "写"), times)], width, color)
    elif details:
        field_parts("内存测速", ["Sysbench 未取得有效结果"], width, color)
    return overview


def virtualization_label():
    names = {
        "docker": "Docker 容器", "podman": "Podman 容器", "lxc": "LXC 容器",
        "lxc-libvirt": "LXC 容器", "openvz": "OpenVZ 容器",
        "systemd-nspawn": "systemd-nspawn 容器", "wsl": "WSL",
        "kvm": "KVM 虚拟机", "qemu": "QEMU 虚拟机", "vmware": "VMware 虚拟机",
        "microsoft": "Hyper-V 虚拟机", "xen": "Xen 虚拟机",
        "oracle": "VirtualBox 虚拟机", "bhyve": "bhyve 虚拟机",
        "amazon": "Amazon EC2 虚拟机", "parallels": "Parallels 虚拟机",
    }
    container = device_label(read_text("/run/systemd/container") or os.environ.get("container", ""))
    if container:
        return names.get(container, f"{container} 容器")
    if Path("/.dockerenv").exists():
        return names["docker"]
    if Path("/run/.containerenv").exists():
        return names["podman"]
    detector = shutil.which("systemd-detect-virt")
    physical = False
    if detector:
        try:
            probe = subprocess.run([detector], capture_output=True, text=True,
                                   errors="replace", timeout=2, check=False)
            kind = device_label(probe.stdout)
            if probe.returncode == 0 and kind and kind != "none":
                return names.get(kind, kind)
            physical = probe.returncode == 1 and kind == "none" and not probe.stderr.strip()
        except (OSError, subprocess.TimeoutExpired):
            pass
    release = os.uname().release.casefold()
    if "microsoft" in release or "wsl" in release:
        return names["wsl"]
    if Path("/proc/vz").exists() and not Path("/proc/bc").exists():
        return names["openvz"]
    dmi = Path("/sys/class/dmi/id")
    hardware = " ".join(read_text(dmi / item) for item in
                        ("sys_vendor", "product_name", "board_vendor")).casefold()
    for marker, kind in (("vmware", "vmware"), ("virtualbox", "oracle"), ("kvm", "kvm"),
                         ("qemu", "qemu"), ("xen", "xen"), ("parallels", "parallels")):
        if marker in hardware:
            return names[kind]
    if "microsoft corporation" in hardware and "virtual machine" in hardware:
        return names["microsoft"]
    if re.search(r"\bhypervisor\b", read_text("/proc/cpuinfo")):
        return "虚拟机（类型未知）"
    return "物理机" if physical else "未知（未取得可靠探测结果）"


def describe_environment(deep, details, width, color):
    system = os.uname()
    distribution = distribution_name()
    kernel = f"{system.sysname} {system.release}"
    virtualization = virtualization_label()
    uptime = uptime_label()
    load = ""
    with suppress(OSError):
        load = ", ".join(f"{average:.2f}" for average in os.getloadavg())
    processes = process_status()
    region = regional_settings()
    public_ip = masked_public_ip()
    models = pci_models()
    dmi = Path("/sys/class/dmi/id")
    bios_vendor, bios_version = (device_label(read_text(dmi / name)) for name in ("bios_vendor", "bios_version"))
    bios = [part for part in (bios_vendor, f"版本 {bios_version}" if bios_version else "") if part]
    model, topology, cpu_details, cpu_threads = cpu_information(system.machine)
    memory = memory_status()
    memory_hints = memory_virtualization()
    if details:
        section("一", "设备环境", color)
        print(styled("  系统状态", BOLD, color))
        field("容器/虚拟化", virtualization, width, color)
        field("架构", system.machine, width, color)
        field_parts("操作系统/内核", [part for part in (distribution, kernel) if part], width, color)
        if uptime:
            field("运行时间", uptime, width, color)
        if load:
            field("负载", load, width, color)
        field_parts("进程", processes, width, color)
        field_parts("区域设置", region, width, color)
        if public_ip:
            field("公网 IP", public_ip, width, color)

        if bios or any(models[label] for label in ("芯片组", "声卡", "网卡")):
            print("\n" + styled("  主板与外设", BOLD, color))
            field_parts("BIOS", bios, width, color)
            for label in ("芯片组", "声卡", "网卡"):
                for index, device in enumerate(models[label]):
                    field(label if index == 0 else "", device, width, color)

        print("\n" + styled("  CPU、显卡与内存", BOLD, color))
        field("CPU 型号", model, width, color)
        field("CPU 核心", topology, width, color)
        for label, parts in cpu_details:
            field_parts(label, parts, width, color)
        for index, gpu in enumerate(models["显卡"] or ["未发现可见的 PCI 显卡"]):
            field("显卡" if index == 0 else "", gpu, width, color)
        field_parts("内存", memory, width, color)
        field_parts("内存线索", memory_hints, width, color)
    status = [f"{label} {value}" for label, value in (("运行", uptime), ("负载", load)) if value]
    system_rows = (("容器/虚拟化", [virtualization]), ("架构", [system.machine]),
                   ("操作系统/内核", [part for part in (distribution, kernel) if part]),
                   ("系统状态", status), ("进程", processes), ("区域设置", region),
                   ("公网 IP", [public_ip] if public_ip else []),
                   ("BIOS", bios), ("网卡", models["网卡"][:1]))
    overview = [(label, parts) for label, parts in system_rows if parts]
    overview.append(("CPU", [model, topology]))
    overview.extend(cpu_details)
    if models["显卡"]:
        overview.append(("显卡", models["显卡"][:1]))
    overview.extend((("内存", memory), ("内存线索", memory_hints)))
    overview.extend(describe_sysbench(cpu_threads, details, width, color))
    return overview


@contextmanager
def temporary_screen(enabled):
    tput = shutil.which("tput") if enabled else None
    if not tput:
        yield False
        return
    enter, leave = (optional_output([tput, capability]) for capability in ("smcup", "rmcup"))
    if not enter or not leave:
        yield False
        return
    terminal = sys.stdout.fileno()
    settings = None
    with suppress(OSError, termios.error):
        if os.tcgetpgrp(terminal) == os.getpgrp():
            settings = termios.tcgetattr(terminal)
    if settings is None:
        yield False
        return
    quiet = settings[:]
    quiet[3] &= ~(termios.ECHO | termios.ECHONL)
    try:
        try:
            termios.tcsetattr(terminal, termios.TCSANOW, quiet)
        except (OSError, termios.error):
            settings = None
            yield False
            return
        try:
            print(enter, end="", flush=True)
            yield True
        finally:
            print(leave, end="", flush=True)
    finally:
        if settings is not None:
            with suppress(OSError, termios.error):
                termios.tcsetattr(terminal, termios.TCSAFLUSH, settings)


@contextmanager
def benchmark_view(args, target, plan, color, width, interactive):
    paths = {name: shutil.which(name) for name in ("fio", "findmnt")}
    missing = [name for name, path in paths.items() if not path]
    if missing:
        raise BenchError(f"缺少 {', '.join(missing)}。Debian/Ubuntu 可手动运行："
                         "sudo apt-get install fio util-linux")
    fio = os.path.abspath(paths["fio"])
    version = capture([fio, "--version"]).strip()
    if not re.fullmatch(r"fio-[0-9][^\s]*", version):
        raise BenchError(f"{fio} 不是预期的 Flexible I/O Tester（版本输出：{version!r}）")
    if not target.is_dir():
        raise BenchError(f"测试目标必须是目录：{target}")
    mounts = capture([paths["findmnt"], "--json", "--target", str(target), "--output", "SOURCE,FSTYPE"])
    try:
        mount = json.loads(mounts)["filesystems"][0]
        source, filesystem = (mount[key] for key in ("source", "fstype"))
    except (IndexError, KeyError, TypeError, ValueError) as error:
        raise BenchError(f"无法识别 {target} 的挂载点：{error}") from error
    disk = check_disk_space(target, args.size)
    if filesystem in ("tmpfs", "ramfs", "devtmpfs"):
        print("警告：目标是内存文件系统，结果不代表磁盘速度。", file=sys.stderr)
    deep = args.profile == "deep"
    with temporary_screen(deep and interactive) as temporary:
        if temporary:
            print(styled("深测前 · 硬件明细", BOLD + CYAN, color), flush=True)
        elif deep:
            print(f"\n准备深测 · {len(plan) * args.repeats} 项 · {format_size(args.size)} 临时文件", flush=True)
        health = device_health(source)
        if not deep:
            report_header(width, color)
        details = not deep or temporary
        overview = describe_environment(deep, details, width, color)
        overview.extend(describe_disk(args, source, filesystem, disk, health, version, plan, details, width, color))
        sys.stdout.flush()
        yield fio, version, overview, color or temporary


def disk_properties(source):
    rows = []
    if isinstance(source, str) and source.startswith("/dev/"):
        device = Path(source.split("[", 1)[0]).resolve().name
        with suppress(OSError, RuntimeError):
            path = (Path("/sys/class/block") / device).resolve(strict=True)
            queue = path / "queue"
            if not queue.is_dir() and (path / "partition").exists():
                queue = path.parent / "queue"
            logical, physical = (read_text(queue / name) for name in
                                 ("logical_block_size", "physical_block_size"))
            sectors = [f"{label} {value} B" for label, value in
                       (("逻辑", logical), ("物理", physical)) if value.isdigit()]
            if sectors:
                rows.append(("扇区大小", sectors))
            scheduler = re.search(r"\[([^\]]+)\]", read_text(queue / "scheduler"))
            if scheduler:
                rows.append(("I/O 调度", [scheduler[1]]))
            cache = read_text(queue / "write_cache")
            if cache in ("write back", "write through"):
                rows.append(("写入缓存", [cache]))
            rotational = read_text(queue / "rotational")
            if rotational in ("0", "1"):
                rows.append(("旋转标志", [f"{rotational}（系统呈报）"]))
            discard = read_text(queue / "discard_max_bytes")
            if discard.isdigit():
                rows.append(("TRIM/discard", [f"系统上限 {format_size(int(discard))}"]))
    with suppress(OSError):
        filesystem = os.statvfs("/")
        if filesystem.f_files:
            used = filesystem.f_files - filesystem.f_ffree
            rows.append(("Inode 使用", [f"{used:,} / {filesystem.f_files:,} ({used / filesystem.f_files:.0%})"]))
    return rows


def describe_disk(args, source, filesystem, disk, health, version, plan, details, width, color):
    free = disk.free
    mode = PROFILE_TITLES[args.profile] + " " + args.profile.upper()
    if args.only_items:
        mode += f" · 自选 {len(plan)} 项"
    size = format_size(args.size)
    health_fields = health_rows(health, details=args.health)
    properties = disk_properties(source)
    percent = 100 * disk.used / disk.total if disk.total else 0
    io_mode = "libaio / Direct I/O"
    sync_mode = "psync / 缓冲写 + fdatasync" if any(case.sync for case in plan) else ""
    if details:
        section("二", "磁盘与测试配置", color)
        field("测试设备", f"{source} · {filesystem}", width, color)
        for label, value in health_fields:
            field(label, value, width, color)
        for label, values in properties:
            field_parts(label, values, width, color)
        capacity = f"总计 {format_size(disk.total)}  /  已用 {format_size(disk.used)}  /  可用 {format_size(free)}"
        if display_width(capacity) <= width - FIELD_WIDTH:
            field("磁盘空间", capacity, width, color, STORAGE_BADGE)
        else:
            field("磁盘空间", f"总 {format_size(disk.total)}", width, color)
            field("", f"可用 {format_size(free)}", width, color)
        usage = meter(disk.used, disk.total, min(16, max(4, width - FIELD_WIDTH - 10)), color)
        field("占用率", f"{usage}  {percent:.0f}%", width, color, "")
        jobs = len(plan) * args.repeats
        seconds = sum(case.runtime + case.ramp for case in plan) * args.repeats
        field("测试配置", f"{mode} · {size} · {args.repeats} 轮", width, color)
        field("测试计划", f"{jobs} 项 · 约 {seconds}s", width, color)
        field("I/O 引擎", f"{version} · {io_mode}", width, color)
        if sync_mode:
            field("同步写项", sync_mode, width, color)
        if args.write_budget is not None:
            field("限写预算", format_size(args.write_budget), width, color)
    overview = [("测试设备", [f"{source} · {filesystem}"])]
    for label, key in (("磁盘型号", "model"), ("磁盘接口", "interface")):
        if health.get(key):
            overview.append((label, [health[key]]))
    space = f"总计 {format_size(disk.total)}  /  已用 {format_size(disk.used)}  /  可用 {format_size(free)}"
    overview.extend((("磁盘空间", [space]), ("占用率", [f"{percent:.0f}%"])))
    overview.extend(properties)
    diagnostics = [f"{label} {value}" for label, value in health_fields if label not in ("设备型号", "磁盘接口")]
    if diagnostics:
        overview.append(("磁盘健康", diagnostics))
    config = [mode, size, f"{args.repeats} 轮", version]
    if args.write_budget is not None:
        config.append(f"限写 {format_size(args.write_budget)}")
    jobs = len(plan) * args.repeats
    seconds = sum(case.runtime + case.ramp for case in plan) * args.repeats
    overview.extend((("测试配置", config), ("测试计划", [f"{jobs} 项 · 约 {seconds}s"])))
    engines = [io_mode, f"同步 {sync_mode}"] if sync_mode else [io_mode]
    overview.append(("I/O 引擎", engines))
    return overview


def make_metadata(args, version, plan):
    requested = list(getattr(args, "only_items", []))
    return {
        "script_version": SCRIPT_VERSION,
        "script_sha256": os.environ.get("FIO_BENCH_SCRIPT_SHA256", ""),
        "revision": os.environ.get("FIO_BENCH_REVISION", "本地脚本"),
        "fio_version": version,
        "profile": args.profile,
        "size_bytes": args.size,
        "runtime_seconds": args.runtime,
        "ramp_seconds": args.ramp,
        "repeats": args.repeats,
        "ioengine": "libaio",
        "direct": True,
        "numjobs": 1,
        "norandommap": True,
        "randrepeat": args.profile == "compare",
        "randseed_by_round": list(range(1, args.repeats + 1)) if args.profile == "compare" else None,
        "directions_in_order": [direction for direction, _ in DIRECTIONS],
        "workloads_in_order": [asdict(workload) for workload in selected_workloads(plan)],
        "tests": [asdict(case) for case in plan],
        "selection": {"custom": bool(requested), "requested": requested,
                      "tests": [case.name for case in plan]},
        "read_only": False,
        "write_budget_bytes": args.write_budget,
    }


def stop_fio(process):
    with suppress(ProcessLookupError):
        os.killpg(process.pid, signal.SIGTERM)
    try:
        process.communicate(timeout=3)
    except subprocess.TimeoutExpired:
        with suppress(ProcessLookupError):
            os.killpg(process.pid, signal.SIGKILL)
        process.communicate()


def run_job(fio, target, test_fd, size, name, label, options, read_only=False, trace_fd=None):
    command = [fio, *(["--readonly"] if read_only else []), f"--name={name}",
               f"--filename=/proc/self/fd/{test_fd}", "--allow_file_create=0",
               f"--size={size}", "--numjobs=1", "--eta=never",
               "--output-format=json", *options]
    descriptors = (test_fd,) if trace_fd is None else (test_fd, trace_fd)
    try:
        with subprocess.Popen(command, cwd=target, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True, errors="replace",
                              start_new_session=True, pass_fds=descriptors) as process:
            try:
                stdout, stderr = process.communicate()
            except Interrupted:
                stop_fio(process)
                raise
    except OSError as error:
        raise BenchError(f"{label}：无法执行 fio：{error}") from error
    if stderr.strip():
        print(f"\n{label}：{stderr.strip()}", file=sys.stderr)
    if process.returncode:
        raise BenchError(f"{label}：fio 退出码 {process.returncode}")
    try:
        job, = json.loads(stdout)["jobs"]
        job_error = job["error"]
        if type(job_error) is not int:
            raise ValueError("jobs[0].error 不是整数")
    except (KeyError, TypeError, ValueError) as error:
        raise BenchError(f"{label}：无效的 fio JSON：{error}") from error
    if job_error:
        raise BenchError(f"{label}：jobs[0].error={job_error}")
    return job


def logical_bytes(job, direction, label):
    try:
        volume = job[direction]["io_bytes"]
        if type(volume) is not int or volume < 0:
            raise ValueError("io_bytes 不是非负整数")
        return volume
    except (KeyError, TypeError, ValueError) as error:
        raise BenchError(f"{label}：无法读取 {direction} 字节数：{error}") from error


def read_metrics(job, direction, label, case):
    try:
        data = job[direction]
        if data["total_ios"] <= 0:
            if case.rw == "randrw":
                return None
            raise ValueError("没有完成 I/O")
        metrics = {
            "mb_s": data["bw_bytes"] / 1_000_000,
            "iops": data["iops"],
            "io_bytes": logical_bytes(job, direction, label),
        }
        if case.group == "db":
            percentiles = data["clat_ns"]["percentile"]
            metrics["p99_ms"] = percentiles["99.000000"] / 1_000_000
            if case.sync:
                sync_percentiles = (job.get("sync") or {}).get("lat_ns", {}).get("percentile", {})
                if "99.000000" in sync_percentiles:
                    metrics["sync_p99_ms"] = sync_percentiles["99.000000"] / 1_000_000
        if not all(math.isfinite(value) and value >= 0 for value in metrics.values()):
            raise ValueError("统计值不是有效的非负数")
        return metrics
    except (KeyError, TypeError, ValueError, OverflowError) as error:
        raise BenchError(f"{label}：缺少或无法读取 {direction} 统计：{error}") from error


def trace_memory():
    memory = Path("/dev/shm")
    with suppress(BenchError, OSError, subprocess.TimeoutExpired):
        if memory.is_dir() and capture(["findmnt", "-n", "-o", "FSTYPE", "--target", str(memory)], timeout=3).strip() == "tmpfs":
            return memory
    return None


@contextmanager
def locked_workspace(path):
    descriptor = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        info = os.fstat(descriptor)
        if info.st_uid != os.geteuid() or info.st_mode & 0o077 or info.st_dev != path.parent.stat().st_dev:
            raise PermissionError
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if not os.path.samestat(path.lstat(), info):
            raise FileNotFoundError
        yield descriptor, info
    finally:
        os.close(descriptor)


def workspace_file(descriptor, name, device):
    info = os.stat(name, dir_fd=descriptor, follow_symlinks=False)
    if stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and info.st_nlink == 1 and info.st_dev == device:
        return info
    return None


def remove_stale_trace_dirs(memory):
    removed = 0
    for path in memory.glob(f"{TRACE_PREFIX}{TEMP_SUFFIX}"):
        with suppress(OSError), locked_workspace(path) as (descriptor, info):
            marker = workspace_file(descriptor, TRACE_MARKER, info.st_dev)
            if marker is None or marker.st_size:
                continue
            logs = set(os.listdir(descriptor)) - {TRACE_MARKER}
            if any(not TRACE_LOG.fullmatch(name) or workspace_file(descriptor, name, info.st_dev) is None for name in logs):
                continue
            for name in logs:
                os.unlink(name, dir_fd=descriptor)
            os.unlink(TRACE_MARKER, dir_fd=descriptor)
            if os.path.samestat(path.lstat(), info):
                path.rmdir()
                removed += 1
    return removed


def legacy_testfile(descriptor, device):
    if os.listdir(descriptor) == ["testfile"]:
        return workspace_file(descriptor, "testfile", device)
    return None


def find_legacy_files(directories):
    for directory in directories:
        for path in sorted(directory.glob(f".fio-bench.{TEMP_SUFFIX}")):
            with suppress(OSError), locked_workspace(path) as (descriptor, info):
                data = legacy_testfile(descriptor, info.st_dev)
                if data is not None:
                    yield path, info, data


def approve_legacy_cleanup(files, interactive):
    with ExitStack() as stack:
        reader, screen = None, sys.stderr
        if interactive:
            with suppress(OSError):
                input_tty = stack.enter_context(open("/dev/tty", encoding="utf-8", errors="replace"))
                screen = stack.enter_context(open("/dev/tty", "w", encoding="utf-8", errors="replace"))
                reader = input_tty
        for path, _, data in files:
            print(f"提示：发现旧版测试文件 {path / 'testfile'}（{format_size(data.st_size)}）", file=screen)
        if reader is not None:
            print("只有确认旧测速已全部结束才能删除。删除以上文件？[y/N] ", end="", file=screen, flush=True)
            return reader.readline().strip().lower() in ("y", "yes")
        print("旧版文件没有运行锁，未自动删除。", file=screen)
    return False


def remove_legacy_file(path, previous_dir, previous_data):
    with suppress(OSError), locked_workspace(path) as (descriptor, info):
        data = legacy_testfile(descriptor, info.st_dev)
        if (data is None or not os.path.samestat(info, previous_dir) or not os.path.samestat(data, previous_data)
                or data.st_ctime_ns != previous_data.st_ctime_ns):
            return False
        os.unlink("testfile", dir_fd=descriptor)
        with suppress(OSError):
            if os.path.samestat(path.lstat(), info):
                path.rmdir()
        return True
    return False


def cleanup_previous_runs(directories, interactive=False):
    memory = trace_memory()
    traces = remove_stale_trace_dirs(memory) if memory is not None else 0
    if traces:
        print(f"启动清理：已清理 {traces} 个残留的采样目录。", file=sys.stderr)
    files = list(find_legacy_files(directories))
    if files and approve_legacy_cleanup(files, interactive):
        removed = sum(remove_legacy_file(*record) for record in files)
        if removed:
            print(f"启动清理：已删除 {removed} 个旧版测试文件。", file=sys.stderr)
        if removed < len(files):
            print("提示：部分旧版文件已变化或无法安全删除，未处理。", file=sys.stderr)


@contextmanager
def trace_workspace(memory):
    work = tempfile.TemporaryDirectory(prefix=TRACE_PREFIX, dir=memory)
    descriptor = None
    try:
        descriptor = os.open(work.name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        (Path(work.name) / TRACE_MARKER).touch(mode=0o600, exist_ok=False)
        yield descriptor
    finally:
        try:
            work.cleanup()
        finally:
            if descriptor is not None:
                os.close(descriptor)


def read_trace(log_prefix, direction):
    indexes = {"read": 0, "write": 1}
    buckets = {}
    for path in sorted(log_prefix.parent.glob(f"{log_prefix.name}_bw*.log")):
        with path.open(encoding="utf-8") as log:
            for line in log:
                try:
                    elapsed, rate, mode, *_ = line.split(",")
                    second = round(int(elapsed) / 1000)
                    if second >= 1 and int(mode) == indexes[direction] and int(rate) >= 0:
                        buckets.setdefault(second, []).append(int(rate) * 1024 / 1_000_000)
                except ValueError as error:
                    raise BenchError(f"{log_prefix.name}：fio 吞吐日志格式无效：{error}") from error
        path.unlink()
    return [[second, statistics.mean(values)] for second, values in sorted(buckets.items())]


def case_options(case, randomness, trace_log):
    engine, direct = ("psync", 0) if case.sync else ("libaio", 1)
    options = [f"--rw={case.rw}", f"--bs={case.block_size}", f"--iodepth={case.depth}",
               f"--ioengine={engine}", f"--direct={direct}", f"--runtime={case.runtime}s",
               f"--ramp_time={case.ramp}s", "--group_reporting", "--norandommap",
               "--clat_percentiles=1", "--percentile_list=95:99", *randomness]
    options.append(f"--io_size={case.limit}" if case.limit else "--time_based")
    if "write" in case.directions:
        options.extend(["--overwrite=1", "--fallocate=none"])
    if case.rw == "randrw":
        options.append("--rwmixread=70")
    if case.sync:
        options.append("--fdatasync=1")
    if trace_log is not None:
        options.extend([f"--write_bw_log={trace_log}", "--log_avg_msec=1000"])
    return options


def benchmark(args, fio, target, plan, color, width, *, refresh):
    samples, traces = {}, {}
    testing_time = 0.0
    bytes_written = 0
    total_steps = args.repeats * len(plan)
    with ExitStack() as cleanup:
        trace_fd = None
        if any(case.trace for case in plan):
            memory = trace_memory()
            if memory is None:
                raise BenchError("持续吞吐采样需要 /dev/shm 挂载为 tmpfs，以免结果落盘")
            trace_fd = cleanup.enter_context(trace_workspace(memory))
        test_fd = cleanup.enter_context(tempfile.TemporaryFile(dir=target)).fileno()
        if os.fstat(test_fd).st_nlink:
            raise BenchError("测试文件无法在写入前解除目录链接，已取消测速")
        if refresh:
            print()
            show_progress(0, total_steps, "准备测试文件", width, color)
        else:
            print("\n正在初始化测试文件...", flush=True)
        prepare_started = time.monotonic()
        prepared = run_job(fio, target, test_fd, args.size, "prepare", "prepare",
                           ["--rw=write", f"--bs={MIB}", "--ioengine=libaio", "--direct=1",
                            "--iodepth=8", "--end_fsync=1", "--create_on_open=1", "--fallocate=none"])
        bytes_written = logical_bytes(prepared, "write", "prepare")
        if bytes_written != args.size or os.fstat(test_fd).st_size != args.size:
            raise BenchError("prepare：预写字节数或测试文件大小不符")
        prepare_time = time.monotonic() - prepare_started
        step = 0
        if not refresh:
            print(f"初始化完成。测试进度 · {total_steps} 项", flush=True)
        for repeat in range(1, args.repeats + 1):
            randomness = (["--randrepeat=1", f"--randseed={repeat}"] if args.profile == "compare"
                          else ["--randrepeat=0"])
            for case in plan:
                step += 1
                label = f"{repeat:02d}-{case.name}"
                read_only = case.directions == ("read",)
                title = case.title if case.group == "db" else f"{case.title:<10} {'读取' if read_only else '写入'}"
                if refresh:
                    show_progress(step - 1, total_steps, title, width, color)
                else:
                    print(f"  [{step:02d}/{total_steps:02d}]  {title}  …", end=" ", flush=True)
                step_started = time.monotonic()
                trace_log = Path(f"/proc/self/fd/{trace_fd}") / label if case.trace else None
                job = run_job(fio, target, test_fd, args.size, case.name, label,
                              case_options(case, randomness, trace_log), read_only=read_only,
                              trace_fd=trace_fd if case.trace else None)
                written = logical_bytes(job, "write", label)
                bytes_written += written
                if (read_only and written) or (case.limit and written > case.limit):
                    raise BenchError(f"{label}：fio 写入量超过该项配额")
                if args.write_budget is not None and bytes_written > args.write_budget:
                    raise BenchError(f"{label}：fio 写入量超过总预算")
                for direction in case.directions:
                    metrics = read_metrics(job, direction, label, case)
                    if metrics is not None:
                        samples.setdefault(case.result_key(direction), []).append(metrics)
                if trace_log is not None:
                    traces.setdefault(case.name, []).append(read_trace(trace_log, case.directions[0]))
                testing_time += time.monotonic() - step_started
                if not refresh:
                    print("完成", flush=True)
    return samples, traces, bytes_written, prepare_time, testing_time


def summarize(samples):
    summary = {}
    for name, runs in samples.items():
        metrics = {}
        for metric in sorted({key for run in runs for key in run}):
            values = [run[metric] for run in runs if metric in run]
            metrics[metric] = {"median": statistics.median(values), "min": min(values), "max": max(values)}
        summary[name] = metrics
    return summary


def export_report(args, version, plan, overview, summary, traces, written, elapsed):
    report = {
        "schema": 1,
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "metadata": make_metadata(args, version, plan),
        "overview": [{"label": label, "values": parts} for label, parts in overview],
        "summary": summary,
        "traces": traces,
        "logical_bytes_written": written,
        "elapsed_seconds": round(elapsed, 3),
    }
    payload = json.dumps(report, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    api = os.environ.get("FIO_BENCH_REPORT_API", "https://fio-api.456121212.xyz")
    curl = shutil.which("curl")
    if not curl:
        return None, "未找到 curl"
    try:
        response = subprocess.run(
            [curl, "-q", "-4", "-fsS", "--connect-timeout", "10", "--max-time", "40",
             "-H", "Content-Type: application/json", "-H", f"Content-Length: {len(payload)}",
             "-H", "Origin: https://laozig.github.io",
             "--data-binary", "@-", api + "/api/reports"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            check=False, timeout=42, input=payload)
        if response.returncode:
            detail = response.stderr.decode("utf-8", errors="replace").strip()
            return None, detail or f"curl 退出码 {response.returncode}"
        result = json.loads(response.stdout.decode("utf-8"))
        report_id = result.get("id", "")
        if not re.fullmatch(r"[0-9a-f]{32}", report_id):
            raise BenchError("报告服务返回了无效编号")
        token = base64.urlsafe_b64encode(bytes.fromhex(report_id)).decode("ascii").rstrip("=")
        return f"https://laozig.github.io/fio-bench/?r={token}", None
    except (OSError, subprocess.TimeoutExpired, ValueError, BenchError) as error:
        return None, str(error)


def format_iops(value):
    if value < 1_000:
        return f"{value:.0f}"
    factor, unit = (1_000, "k") if value < 1_000_000 else (1_000_000, "m")
    precision = 1 if value < 10 * factor else 0
    return f"{value / factor:.{precision}f}{unit}"


def format_speed(speed, width):
    precision = 2 if speed < 10 else 1 if speed < 100 else 0
    speed_text = f"{speed:.{precision}f}MB/s"
    if len(speed_text) > width:
        speed_text = f"{speed / 1000:.0f}GB/s"
    return speed_text


def swatch(text, background, color):
    return styled(text, f"\033[48;5;{background}m\033[38;5;255m", color)


def speed_cell(metrics, workload, scale, cell_width, color):
    if metrics is None:
        return pad("—", cell_width)
    speed = metrics["mb_s"]["median"]
    speed_width = cell_width - 6
    iops = format_iops(metrics["iops"]["median"])
    text = pad(format_speed(speed, speed_width), speed_width) + pad(iops.rjust(5), 5) + " "
    if not color:
        return text
    low, high = workload.thresholds
    background, foreground = COLORS[int(speed >= low) + int(speed >= high)]
    fill = max(1, round((cell_width - 1) * speed / scale)) if speed and scale else 0
    return swatch(text[:fill], background, color) + styled(text[fill:], f"\033[{foreground}m", color)


def print_details(summary, repeats):
    for workload in WORKLOADS:
        for direction, label in DIRECTIONS:
            metrics = summary.get(workload.job_name(direction))
            if metrics is None:
                continue
            speed, iops = metrics["mb_s"], metrics["iops"]
            print(f"  {workload.title} · {label}：吞吐 {format_number(speed['min'], 1)}–"
                  f"{format_number(speed['max'], 1)} MB/s · IOPS {format_iops(iops['min'])}–"
                  f"{format_iops(iops['max'])}（{repeats} 轮）")


def print_report(summary, plan, color, width):
    cell_width, group_size = table_layout(width)
    separator = styled("│", CYAN, color)
    workloads = selected_workloads(plan)
    directions = selected_directions(plan, "core")
    for start in range(0, len(workloads), group_size):
        group = workloads[start:start + group_size]
        scales = [max(result_value(summary, workload.job_name(direction), "mb_s") or 0
                      for direction, _ in directions) for workload in group]
        headings = [f"{pad(workload.title, cell_width - 6)}{'IOPS':>5} " for workload in group]
        heading = pad("FIO 测试", TABLE_LABEL_WIDTH) + separator.join(headings)
        print(styled(heading, BOLD + CYAN, color))
        for direction, label in directions:
            cells = (speed_cell(summary.get(workload.job_name(direction)), workload, scale, cell_width, color)
                     for workload, scale in zip(group, scales))
            print(styled(pad(label, TABLE_LABEL_WIDTH), CYAN, color) + separator.join(cells))


def result_value(summary, key, metric):
    return summary.get(key, {}).get(metric, {}).get("median")


def overview_group(label):
    if label in {"系统", "容器/虚拟化", "架构", "操作系统/内核", "系统状态", "进程", "区域设置", "公网 IP"}:
        return "系统信息"
    if label in {"BIOS", "芯片组", "声卡", "网卡", "CPU", "CPU 状态", "CPU 缓存", "指令集",
                 "显卡", "内存", "内存线索", "CPU 测速", "内存测速", "Sysbench"}:
        return "硬件信息"
    if label in {"磁盘", "测试设备", "磁盘型号", "磁盘接口", "磁盘空间", "占用率", "磁盘健康", "扇区大小", "I/O 调度", "写入缓存", "旋转标志", "TRIM/discard", "Inode 使用"}:
        return "磁盘信息"
    return "测试配置"


def items_for(plan):
    directions = {"read": "读", "write": "写"}
    for case in plan:
        for direction in case.directions:
            suffix = "" if case.sync else f" · {directions[direction]}"
            yield case.result_key(direction), case.title + suffix


def format_number(value, digits=3):
    if value is None:
        return "—"
    if 0 < abs(value) < 1:
        digits = 6 if abs(value) < 0.01 else 3
    return f"{value:,.{digits}f}".rstrip("0").rstrip(".")


def sustained_edges(plan, traces):
    edges = {}
    for case in plan:
        if not case.trace:
            continue
        direction = case.directions[0]
        buckets = {}
        for series in traces.get(case.name, []):
            for second, rate in series:
                buckets.setdefault(second, []).append(rate)
        rates = [round(statistics.median(values), 2) for _, values in sorted(buckets.items())]
        window = min(10, len(rates) // 2)
        edges[direction] = (statistics.mean(rates[:window]), statistics.mean(rates[-window:])) if window >= 2 else None
    return edges


def print_speed_pairs(headings, rows, width, color):
    values = [speed for _, pair, _ in rows for speed in pair]
    scale = max((speed or 0 for speed in values), default=0)
    label_width = max(display_width(headings[0]), *(display_width(label) for label, _, _ in rows)) + 2
    note_column = any(note for _, _, note in rows)
    count = len(headings) - 1 + int(note_column)
    cell_width = max(16, (width - label_width - count - 1) // count)
    columns = [label_width] + [cell_width] * (len(headings) - 1) + ([max(12, cell_width - 4)] if note_column else [])
    print(styled("│".join(pad(title, col) for title, col in zip(
        [headings[0], *headings[1:], *( ["变化"] if note_column else [])], columns)), BOLD + CYAN, color))
    for label, pair, note in rows:
        cells = [pad(label, label_width)]
        for speed, cell in zip(pair, columns[1:]):
            if speed is None:
                value = "样本不足"
            else:
                length = min(12, max(4, cell - 13))
                bar = meter(speed, scale, length, color, minimum=1)
                value = f"{bar} {format_number(speed, 1)}"
            cells.append(pad(value, cell))
        if note_column:
            cells.append(pad(note or "", columns[-1]))
        print("│".join(cells).rstrip())


def print_block_speeds(summary, plan, width, color):
    selected = {case.name for case in plan if case.group == "sweep"}
    directions = selected_directions(plan, "sweep")
    blocks = [block for block in SWEEP_BLOCKS
              if f"SWEEP{block}_READ" in selected or f"SWEEP{block}_WRITE" in selected]
    rows = []
    for block in blocks:
        pair = tuple(result_value(summary, f"SWEEP{block}_{direction.upper()}", "mb_s")
                     for direction, _ in directions)
        rows.append((format_size(block), pair, ""))
    print_speed_pairs(("每次大小", *(label.rstrip(":") for _, label in directions)), rows, width, color)


def print_sustained_speeds(edges, plan, width, color):
    rows = []
    for direction, label in selected_directions(plan, "sustained"):
        pair = edges.get(direction)
        if pair is None:
            rows.append((label.rstrip(":"), (None, None), "样本不足"))
            continue
        first, last = pair
        trend = ""
        if first:
            change = round(100 * (last / first - 1), 1)
            trend = f"{'上升' if change > 0 else '下降'} {abs(change):.1f}%" if change else "首尾基本相同"
        rows.append((label.rstrip(":"), pair, trend))
    print_speed_pairs(("操作", "开头", "结尾"), rows, width, color)


def print_database_results(summary, plan, width, color):
    selected = {case.name for case in plan if case.group == "db"}
    tests = []
    if "DB_MIX" in selected:
        tests.extend((("DB_MIX_READ", "混合读取"), ("DB_MIX_WRITE", "混合写入")))
    if "DB_SYNC" in selected:
        tests.append(("DB_SYNC", "同步写入"))
    rows = [(key, label, summary.get(key, {})) for key, label in tests]
    scale = max((metrics.get("mb_s", {}).get("median", 0) for _, _, metrics in rows), default=0)
    headings = ("测试项目", "吞吐 MB/s", "IOPS", "P99 完成 / 同步")
    widths = (18, max(18, (width - 18 - 3 - 26 - 3) // 2), 12, 26)
    print(styled("│".join(pad(title, col) for title, col in zip(headings, widths)), BOLD + CYAN, color))
    for key, label, metrics in rows:
        speed = metrics.get("mb_s", {}).get("median")
        iops = metrics.get("iops", {}).get("median")
        p99 = metrics.get("sync_p99_ms" if key == "DB_SYNC" else "p99_ms")
        p99 = p99.get("median") if isinstance(p99, dict) else p99
        length = min(10, max(4, widths[1] - 8))
        bar = meter(speed, scale, length, color, minimum=1) if speed is not None else "—"
        speed_text = f"{bar} {format_number(speed, 1)}" if speed is not None else "—"
        cells = (pad(label, widths[0]), pad(speed_text, widths[1]),
                 pad(format_iops(iops) if iops is not None else "—", widths[2]),
                 pad(f"{format_number(p99, 3)} ms" if p99 is not None else "—", widths[3]))
        print("│".join(cells).rstrip())


def format_written(plan, written):
    warmup_writes = any(case.ramp and "write" in case.directions for case in plan)
    return ("≥ " if warmup_writes else "") + format_size(written)


def print_timings(elapsed, prepare, testing, width, color):
    parts = [f"预写 {prepare:.1f}s", f"测试 {testing:.1f}s"]
    other = max(0.0, elapsed - prepare - testing)
    if other >= 0.05:
        parts.append(f"其他 {other:.1f}s")
    field_parts("耗时拆分", parts, width, color)


def load_report(path):
    index = path / "summary.json" if path.is_dir() else path
    try:
        metadata = json.loads(index.with_name("metadata.json").read_text(encoding="utf-8"))
        data = json.loads(index.read_text(encoding="utf-8"))
        if not isinstance(metadata, dict) or not isinstance(data["summary"], dict) or not data["summary"]:
            raise ValueError("缺少报告统计或参数")
        return metadata, data
    except (KeyError, TypeError, ValueError, OSError) as error:
        raise BenchError(f"无法读取报告 {index}：{error}") from error


def config_mismatches(before, after):
    attributes = {"profile": "档位", "size_bytes": "文件大小", "runtime_seconds": "统计时间",
                  "ramp_seconds": "预热时间", "repeats": "轮数", "fio_version": "fio 版本",
                  "ioengine": "引擎", "direct": "Direct I/O", "numjobs": "并发数",
                  "norandommap": "随机映射", "randrepeat": "随机种子模式", "randseed_by_round": "各轮随机种子",
                  "write_budget_bytes": "写入预算", "read_only": "只读模式", "directions_in_order": "读写顺序"}
    defaults = {"read_only": False}
    issues = [label for key, label in attributes.items()
              if before.get(key, defaults.get(key)) != after.get(key, defaults.get(key))]
    if "tests" in before and "tests" in after:
        if before["tests"] != after["tests"]:
            issues.append("项目参数")
    else:
        def geometry(metadata):
            return [tuple(case.get(key) for key in ("key", "random", "block_size", "depth"))
                    for case in metadata.get("workloads_in_order", [])]

        if geometry(before) != geometry(after):
            issues.append("项目参数")
    return issues


def require_matching_config(before, after):
    issues = config_mismatches(before, after)
    if issues:
        raise BenchError(f"报告参数不一致，不能直接比较：{'、'.join(issues)}")


def compare_scores(before, after, labels):
    result = {"title": "历史对比 · 相对变化", "headers": ["项目", "吞吐", "IOPS"], "rows": []}
    for key, label in labels:
        if key not in before or key not in after:
            continue
        row = [label]
        for metric in ("mb_s", "iops"):
            try:
                base, current = (result_value(summary, key, metric) for summary in (before, after))
                value = 100 * (current / base - 1) if base > 0 and current >= 0 else None
            except (TypeError, AttributeError, OverflowError):
                value = None
            row.append(f"{value:+.1f}%" if value is not None and math.isfinite(value) else "—")
        result["rows"].append(row)
    return result


def print_comparison(changes):
    if not changes["rows"]:
        print("没有共同可比的项目。")
    else:
        for label, speed, iops in changes["rows"]:
            print(f"  {label}：吞吐 {speed} · IOPS {iops}")


def recorded_plan(metadata):
    if "tests" in metadata:
        return [TestCase(**case) for case in metadata["tests"]]
    return build_plan(argparse.Namespace(profile=metadata["profile"], runtime=metadata["runtime_seconds"],
                                         ramp=metadata["ramp_seconds"], runtime_override=None,
                                         ramp_override=None, write_budget=None))


def main():
    args = parse_args()
    if args.list_tests:
        print_test_choices(args, build_plan(args))
        return
    if args.check_space or not args.diff:
        directories = system_test_directories()
        target = directories[0]
        startup = os.environ.get("FIO_BENCH_STARTUP")
        if startup != "checked":
            cleanup_previous_runs(directories, interactive=args.check_space and startup == "confirm")
    if args.check_space:
        try:
            check_disk_space(target, args.size)
        except InsufficientSpace as error:
            if args.profile != "deep" or error.free < required_space(PRESETS["quick"][0]):
                raise
            print(f"\n错误：{error}", file=sys.stderr)
            return RESELECT_PROFILE
        return
    interactive = sys.stdout.isatty() and os.environ.get("TERM", "dumb") != "dumb"
    color = interactive and not args.no_color and not os.environ.get("NO_COLOR")
    width = max(26, min(92, shutil.get_terminal_size(fallback=(80, 24)).columns))
    if args.diff:
        before, after = (load_report(path) for path in args.diff)
        require_matching_config(before[0], after[0])
        try:
            labels = list(items_for(recorded_plan(after[0])))
        except (KeyError, TypeError, ValueError):
            labels = [(key, key) for key in after[1]["summary"]]
        changes = compare_scores(before[1]["summary"], after[1]["summary"], labels)
        section("一", changes["title"], color)
        print_comparison(changes)
        return
    plan = build_plan(args)
    baseline = load_report(args.baseline) if args.baseline else None
    with benchmark_view(args, target, plan, color, width, interactive) as (fio, version, overview, refresh):
        if baseline:
            require_matching_config(baseline[0], make_metadata(args, version, plan))
        started = time.monotonic()
        try:
            samples, traces, written, prepare_time, testing_time = benchmark(
                args, fio, target, plan, color, width, refresh=refresh)
        finally:
            if refresh:
                print("\r\033[2K", end="", flush=True)
        elapsed = time.monotonic() - started
    summary = summarize(samples)
    exported = None if args.no_web_report else export_report(args, version, plan, overview, summary,
                                                              traces, written, elapsed)
    changes = compare_scores(baseline[1]["summary"], summary, items_for(plan)) if baseline else None
    groups = {case.group for case in plan}
    if args.profile == "deep" and overview:
        report_header(width, color)
        disk_labels = {"磁盘", "测试设备", "磁盘型号", "磁盘接口", "磁盘空间", "占用率", "磁盘健康", "扇区大小", "I/O 调度", "写入缓存", "旋转标志", "TRIM/discard", "Inode 使用",
                       "测试配置", "测试计划", "I/O 引擎", "同步写项", "限写预算"}
        section("一", "设备环境", color)
        current_group = None
        for label, parts in overview:
            if label in disk_labels:
                continue
            group = overview_group(label)
            if group != current_group:
                print("\n" + styled("  " + group, BOLD, color))
                current_group = group
            field_parts(label, parts, width, color)
        section("二", "磁盘与测试配置", color)
        current_group = None
        for label, parts in overview:
            if label not in disk_labels:
                continue
            group = "磁盘信息" if label in disk_labels - {"测试配置", "测试计划", "I/O 引擎", "同步写项", "限写预算"} else "测试配置"
            if group != current_group:
                print("\n" + styled("  " + group, BOLD, color))
                current_group = group
            if label == "占用率" and parts:
                percent = float(parts[0].rstrip("%"))
                usage = meter(percent, 100, min(16, max(4, width - FIELD_WIDTH - 10)), color)
                field(label, f"{usage}  {percent:.0f}%", width, color, "")
            else:
                field_parts(label, parts, width, color)
    numbers = iter("三四五六七八" if overview else "一二三四五六")
    if "core" in groups:
        section(next(numbers), "FIO 读写测评", color)
        print_report(summary, plan, color, width)
    if "sweep" in groups:
        section(next(numbers), "不同块大小 · 顺序 Q4 · MB/s", color, spaced=not overview)
        print_block_speeds(summary, plan, width, color)
    if "sustained" in groups:
        section(next(numbers), "长时间读写 · 首尾平均 · MB/s", color, spaced=not overview)
        print_sustained_speeds(sustained_edges(plan, traces), plan, width, color)
    if "db" in groups:
        section(next(numbers), "数据库式读写与保存 · 4 KiB · 混合 70/30", color, spaced=not overview)
        print_database_results(summary, plan, width, color)
    if "core" in groups and (args.details or args.repeats > 1):
        section(next(numbers), "每轮吞吐与 IOPS 范围", color)
        print_details(summary, args.repeats)
    if changes:
        section(next(numbers), changes["title"], color)
        print_comparison(changes)
    rule(width, color)
    print(f"{styled('测试完成', BOLD + GREEN, color)}  ·  {len(plan) * args.repeats} 项  ·  {elapsed:.1f} 秒（含预写）")
    field("逻辑写入", format_written(plan, written), width, color)
    print_timings(elapsed, prepare_time, testing_time, width, color)
    if exported:
        url, error = exported
        if url:
            print(f"网页报告：{url}")
        else:
            print(f"网页报告上传失败：{error}（结果未写入本地文件）", file=sys.stderr)


for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    signal.signal(signum, interrupt)
try:
    sys.exit(main())
except Interrupted as error:
    print(f"\n{error}", file=sys.stderr)
    sys.exit(128 + error.signum)
except (BenchError, OSError) as error:
    print(f"\n错误：{error}", file=sys.stderr)
    sys.exit(1)
PYTHON
