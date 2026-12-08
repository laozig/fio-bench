#!/usr/bin/env bash
if ! command -v python3 >/dev/null 2>&1; then
    printf '%s\n' '错误：缺少 python3，请先手动安装。' >&2
    exit 127
fi

exec python3 - "${0##*/}" "$@" <<'PYTHON'
import argparse
import json
import math
import os
import re
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import unicodedata
from contextlib import suppress
from dataclasses import asdict, dataclass
from datetime import datetime, timezone
from pathlib import Path


MIB = 1024 ** 2
GIB = 1024 * MIB
PRESETS = {"quick": (GIB, 10, 0), "compare": (4 * GIB, 30, 5)}
DIRECTIONS = (("read", "读取:"), ("write", "写入:"))
COLORS = ((160, 31), (208, 33), (42, 32))
CYAN = "\033[36m"
GREEN = "\033[32m"
YELLOW = "\033[33m"
RESET = "\033[0m"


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


class BenchError(Exception):
    pass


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


def parse_args():
    parser = argparse.ArgumentParser(
        prog=sys.argv[1],
        description="在目标目录用临时文件串行执行 8 项 fio 测试，不直接写裸设备。",
        epilog="依赖：Linux、fio（libaio）、Python 3.7+、findmnt。"
        "测速会占用磁盘 I/O；文件大小不是累计写入量上限。",
        allow_abbrev=False,
    )
    parser.add_argument("--dir", type=Path, default=Path.cwd(), metavar="DIR",
                        help="测试哪个文件系统（默认当前目录）")
    parser.add_argument("--profile", choices=PRESETS, default="quick",
                        help="quick：1 GiB / 10 秒；compare：4 GiB / 预热 5 秒 + 测试 30 秒")
    parser.add_argument("--size", type=parse_size, metavar="SIZE", help="覆盖预设文件大小，例如 2G")
    parser.add_argument("--runtime", type=int, metavar="SEC", help="覆盖每项统计时间（秒，正整数）")
    parser.add_argument("--ramp", type=int, metavar="SEC", help="覆盖每项预热时间（秒，可为 0）")
    parser.add_argument("--repeats", type=int, default=1, metavar="N",
                        help="重复完整的 8 项测试（默认 1；用 3 做复测）")
    parser.add_argument("--keep-json", action="store_true", help="在当前目录保存原始 JSON、参数和汇总")
    parser.add_argument("--json-dir", type=Path, metavar="DIR", help="将结果保存到指定父目录，隐含 --keep-json")
    parser.add_argument("--details", action="store_true", help="在主表之后显示 P95/P99 延迟详情")
    parser.add_argument("--no-color", action="store_true", help="禁用颜色（重定向时自动禁用）")
    args = parser.parse_args(sys.argv[2:])
    size, runtime, ramp = PRESETS[args.profile]
    args.size = size if args.size is None else args.size
    args.runtime = runtime if args.runtime is None else args.runtime
    args.ramp = ramp if args.ramp is None else args.ramp
    if args.runtime < 1 or args.ramp < 0 or args.repeats < 1:
        parser.error("--runtime 和 --repeats 须大于 0，--ramp 须大于等于 0")
    return args


def format_size(size):
    for factor, unit in ((1024 ** 4, "TiB"), (GIB, "GiB"), (MIB, "MiB"), (1024, "KiB")):
        if size >= factor:
            return f"{size / factor:.4g} {unit}"
    return f"{size} B"


def capture(command):
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True, errors="replace", check=False)
    if result.returncode:
        detail = (result.stderr or result.stdout).strip()
        raise BenchError(f"{Path(command[0]).name} 退出码 {result.returncode}：{detail}")
    return result.stdout


def styled(text, code, color):
    return f"{code}{text}{RESET}" if color else text


def display_width(text):
    return sum(2 if unicodedata.east_asian_width(char) in ("W", "F") else 1 for char in text)


def print_banner(title, color):
    width = min(60, shutil.get_terminal_size(fallback=(80, 24)).columns)
    border = styled("=" * width, CYAN, color)
    padding = " " * max(0, (width - display_width(title)) // 2)
    print(f"\n{border}\n{styled(padding + title, CYAN, color)}\n{border}")


def preflight(args, color):
    paths = {name: shutil.which(name) for name in ("fio", "findmnt")}
    missing = [name for name, path in paths.items() if not path]
    if missing:
        raise BenchError(f"缺少 {', '.join(missing)}。Debian/Ubuntu 可手动运行："
                         "sudo apt-get install fio util-linux")
    fio = os.path.abspath(paths["fio"])
    version = capture([fio, "--version"]).strip()
    if not re.fullmatch(r"fio-[0-9][^\s]*", version):
        raise BenchError(f"{fio} 不是预期的 Flexible I/O Tester（版本输出：{version!r}）")
    target = args.dir.resolve(strict=True)
    if not target.is_dir():
        raise BenchError(f"测试目标必须是目录：{target}")
    mounts = capture([paths["findmnt"], "--json", "--target", str(target), "--output", "SOURCE,FSTYPE,TARGET"])
    try:
        mount = json.loads(mounts)["filesystems"][0]
        source, filesystem, mountpoint = (mount[key] for key in ("source", "fstype", "target"))
    except (IndexError, KeyError, TypeError, ValueError) as error:
        raise BenchError(f"无法识别 {target} 的挂载点：{error}") from error
    free = shutil.disk_usage(target).free
    required = args.size + max(128 * MIB, args.size // 10)
    if free < required:
        raise BenchError(f"{target} 可用 {format_size(free)}，需要 {format_size(required)}（含安全余量）")
    print_banner("VPS FIO 硬盘性能测试", color)
    print(f"\n{styled('硬盘信息：', YELLOW, color)}")
    print(f"设备：{source}（{filesystem}）；挂载点：{mountpoint}")
    print(f"目录：{target}；可用：{format_size(free)}")
    print(f"\n测试文件：{format_size(args.size)}；{args.profile} / {version} / libaio / Direct I/O")
    if filesystem in ("tmpfs", "ramfs", "devtmpfs"):
        print("警告：目标是内存文件系统，结果不代表磁盘速度。", file=sys.stderr)
    seconds = (args.runtime + args.ramp) * len(WORKLOADS) * len(DIRECTIONS) * args.repeats
    print(f"每项预热 {args.ramp} 秒、统计 {args.runtime} 秒；共 {args.repeats} 轮，约 {seconds} 秒（另计预写）。")
    print("写入量可超过文件大小，建议避开业务高峰。", flush=True)
    return fio, version, target, mount


def write_json(path, data):
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def archive_results(args, version, target, mount):
    if not args.keep_json and args.json_dir is None:
        return None
    parent = (args.json_dir or Path.cwd()).resolve()
    parent.mkdir(parents=True, exist_ok=True)
    archive = Path(tempfile.mkdtemp(prefix="fio-bench-results.", dir=parent))
    print(f"结果目录：{archive}", flush=True)
    write_json(archive / "metadata.json", {
        "started_at_utc": datetime.now(timezone.utc).isoformat(),
        "fio_version": version,
        "target_dir": str(target),
        "mount": mount,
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
        "workloads_in_order": [asdict(workload) for workload in WORKLOADS],
    })
    return archive


def stop_fio(process):
    with suppress(ProcessLookupError):
        os.killpg(process.pid, signal.SIGTERM)
    try:
        process.communicate(timeout=3)
    except subprocess.TimeoutExpired:
        with suppress(ProcessLookupError):
            os.killpg(process.pid, signal.SIGKILL)
        process.communicate()


def run_job(fio, work, archive, size, name, label, options):
    output = (archive or work) / f"{label}.json"
    command = [fio, f"--name={name}", "--filename=testfile", f"--size={size}",
               "--ioengine=libaio", "--direct=1", "--numjobs=1", "--eta=never",
               "--output-format=json", f"--output={output}", *options]
    try:
        with subprocess.Popen(command, cwd=work, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                              stderr=subprocess.PIPE, text=True, errors="replace",
                              start_new_session=True) as process:
            try:
                _, stderr = process.communicate()
            except Interrupted:
                stop_fio(process)
                raise
    except OSError as error:
        raise BenchError(f"{label}：无法执行 fio：{error}") from error
    if stderr.strip():
        if archive is not None:
            (archive / f"{label}.stderr.log").write_text(stderr, encoding="utf-8")
        print(f"\n{label}：{stderr.strip()}", file=sys.stderr)
    if process.returncode:
        raise BenchError(f"{label}：fio 退出码 {process.returncode}")
    try:
        job, = json.loads(output.read_text(encoding="utf-8"))["jobs"]
        job_error = job["error"]
        if type(job_error) is not int:
            raise ValueError("jobs[0].error 不是整数")
    except (KeyError, OSError, TypeError, ValueError) as error:
        raise BenchError(f"{label}：无效的 fio JSON：{error}") from error
    if job_error:
        raise BenchError(f"{label}：jobs[0].error={job_error}")
    return job


def read_metrics(job, direction, label):
    try:
        data = job[direction]
        if data["total_ios"] <= 0:
            raise ValueError("没有完成 I/O")
        percentiles = data["clat_ns"]["percentile"]
        metrics = {
            "mb_s": data["bw_bytes"] / 1_000_000,
            "iops": data["iops"],
            "p95_ms": percentiles["95.000000"] / 1_000_000,
            "p99_ms": percentiles["99.000000"] / 1_000_000,
        }
        if not all(math.isfinite(value) and value >= 0 for value in metrics.values()):
            raise ValueError("统计值不是有效的非负数")
        return metrics
    except (KeyError, TypeError, ValueError, OverflowError) as error:
        raise BenchError(f"{label}：缺少或无法读取 {direction} 统计：{error}") from error


def benchmark(args, fio, target, archive, color):
    samples = {workload.job_name(direction): []
               for workload in WORKLOADS for direction, _ in DIRECTIONS}
    with tempfile.TemporaryDirectory(prefix=".fio-bench.", dir=target) as directory:
        work = Path(directory)
        print(f"\n{styled('正在初始化测试文件...', YELLOW, color)}", flush=True)
        prepared = run_job(fio, work, archive, args.size, "prepare", "prepare",
                           ["--rw=write", f"--bs={MIB}", "--iodepth=8", "--end_fsync=1"])
        try:
            if prepared["write"]["io_bytes"] < args.size or not (work / "testfile").is_file():
                raise ValueError("未写满测试文件")
        except (KeyError, TypeError, ValueError) as error:
            raise BenchError(f"prepare：{error}") from error
        print(styled("初始化完成！", GREEN, color), flush=True)
        print(f"\n{styled('开始硬盘读写测试...', CYAN, color)}\n", flush=True)
        for repeat in range(1, args.repeats + 1):
            randomness = (["--randrepeat=1", f"--randseed={repeat}"] if args.profile == "compare"
                          else ["--randrepeat=0"])
            prefix = f"[{repeat}/{args.repeats}] " if args.repeats > 1 else ""
            for workload in WORKLOADS:
                for direction, direction_label in DIRECTIONS:
                    name = workload.job_name(direction)
                    label = f"{repeat:02d}-{name}"
                    pattern = f"rand{direction}" if workload.random else direction
                    options = [f"--rw={pattern}", f"--bs={workload.block_size}", f"--iodepth={workload.depth}",
                               f"--runtime={args.runtime}s", f"--ramp_time={args.ramp}s", "--time_based",
                               "--group_reporting", "--norandommap", "--allow_file_create=0",
                               "--clat_percentiles=1", "--percentile_list=95:99", *randomness]
                    progress = f"{prefix}正在测试 {workload.title} {direction_label.rstrip(':')} ..."
                    print(styled(progress, YELLOW, color), end=" ", flush=True)
                    job = run_job(fio, work, archive, args.size, name, label, options)
                    samples[name].append(read_metrics(job, direction, label))
                    print(styled("完成", GREEN, color), flush=True)
    return samples


def summarize(samples):
    summary = {}
    for name, runs in samples.items():
        metrics = {}
        for field in runs[0]:
            values = [run[field] for run in runs]
            metrics[field] = {"median": statistics.median(values), "min": min(values), "max": max(values)}
        summary[name] = metrics
    return summary


def format_iops(value):
    if value < 1_000:
        return f"{value:.0f}"
    factor, unit = (1_000, "k") if value < 1_000_000 else (1_000_000, "m")
    precision = 1 if value < 10 * factor else 0
    return f"{value / factor:.{precision}f}{unit}"


def speed_cell(metrics, workload, color, compact):
    speed = metrics["mb_s"]["median"]
    precision = 2 if speed < 10 else 1 if speed < 100 else 0
    width = 9 if compact else 10
    speed_text = f"{speed:.{precision}f}MB/s"
    if len(speed_text) > width:
        speed_text = f"{speed / 1000:.0f}GB/s"
    speed_block = f" {speed_text:<{width}} "
    iops = f"{format_iops(metrics['iops']['median']):>5}"
    if color:
        low, high = workload.thresholds
        background, foreground = COLORS[int(speed >= low) + int(speed >= high)]
        speed_block = f"\033[48;5;{background}m\033[38;5;255m{speed_block}{RESET}"
        iops = f"\033[{foreground}m{iops}{RESET}"
    return f"{speed_block}{iops}||" if compact else f" {speed_block}{iops} ||"


def print_row(label, cells):
    print(label + " " * (8 - display_width(label)) + "".join(cells))


def print_details(summary, repeats, color):
    print(f"\n{styled('详细统计：', CYAN, color)}P95/P99 完成延迟（ms）")
    if repeats > 1:
        print("主表为各轮中位数；吞吐范围为各轮最小值–最大值。")
    for workload in WORKLOADS:
        for direction, label in DIRECTIONS:
            metrics = summary[workload.job_name(direction)]
            p95 = metrics["p95_ms"]["median"]
            p99 = metrics["p99_ms"]["median"]
            line = f"  {workload.title:<9} {label} {p95:.3g}/{p99:.3g} ms"
            if repeats > 1:
                speed = metrics["mb_s"]
                line += f"；{speed['min']:.4g}–{speed['max']:.4g} MB/s"
            print(line)


def print_table(summary, args, color):
    columns = shutil.get_terminal_size(fallback=(80, 24)).columns
    compact = columns < 92
    cell_width = 18 if compact else 21
    group_size = 4 if columns >= 8 + 4 * cell_width else 2 if columns >= 8 + 2 * cell_width else 1
    print_banner("FIO 硬盘测速结果", color)
    for start in range(0, len(WORKLOADS), group_size):
        group = WORKLOADS[start:start + group_size]
        print()
        if compact:
            print_row("Fio测试:", (f" {workload.title:<10}{'IOPS':>5}||" for workload in group))
        else:
            print_row("Fio测试:", (f" {workload.title:<11} {'IOPS':>5} ||" for workload in group))
        for direction, label in DIRECTIONS:
            cells = (speed_cell(summary[workload.job_name(direction)], workload, color, compact)
                     for workload in group)
            print_row(label, cells)
    if args.details or args.repeats > 1:
        print_details(summary, args.repeats, color)
    print(f"\n{styled('FIO 硬盘测试完成！', GREEN, color)}")


def main():
    args = parse_args()
    color = (sys.stdout.isatty() and not args.no_color and not os.environ.get("NO_COLOR")
             and os.environ.get("TERM", "dumb") != "dumb")
    fio, version, target, mount = preflight(args, color)
    archive = archive_results(args, version, target, mount)
    try:
        samples = benchmark(args, fio, target, archive, color)
        summary = summarize(samples)
        if archive is not None:
            write_json(archive / "summary.json", {"summary": summary, "samples": samples})
        print_table(summary, args, color)
    except (BenchError, OSError, Interrupted) as error:
        if archive is not None:
            with suppress(OSError):
                (archive / "error.log").write_text(f"{error}\n", encoding="utf-8")
        raise


signal.signal(signal.SIGINT, interrupt)
signal.signal(signal.SIGTERM, interrupt)
try:
    main()
except Interrupted as error:
    print(f"\n{error}", file=sys.stderr)
    sys.exit(128 + error.signum)
except (BenchError, OSError) as error:
    print(f"\n错误：{error}", file=sys.stderr)
    sys.exit(1)
PYTHON
