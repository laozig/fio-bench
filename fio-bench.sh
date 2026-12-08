#!/usr/bin/env bash
if ! command -v python3 >/dev/null 2>&1; then
    printf '%s\n' '错误：缺少 python3，请先手动安装。' >&2
    exit 127
fi

exec python3 - "${0##*/}" "$@" <<'PYTHON'
import argparse
import base64
import gzip
import io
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
import time
import unicodedata
from contextlib import suppress
from dataclasses import asdict, dataclass, replace
from datetime import datetime, timezone
from pathlib import Path


MIB = 1024 ** 2
GIB = 1024 * MIB
PRESETS = {"quick": (GIB, 10, 0), "compare": (4 * GIB, 30, 5),
           "sweep": (GIB, 5, 0), "sustained": (4 * GIB, 60, 0),
           "db": (GIB, 15, 2), "deep": (4 * GIB, 10, 0)}
PROFILE_TITLES = {"quick": "快测", "compare": "复测", "sweep": "块大小扫描",
                  "sustained": "持续吞吐", "db": "数据库 I/O", "deep": "完整深测"}
SWEEP_BLOCKS = (4096, 16384, 65536, 262144, MIB)
DIRECTIONS = (("read", "读取:"), ("write", "写入:"))
COLORS = ((160, 31), (208, 33), (42, 32))
CYAN = "\033[36m"
GREEN = "\033[32m"
YELLOW = "\033[33m"
BOLD = "\033[1m"
MUTED = "\033[90m"
SUMMARY_BADGE = "\033[48;5;23m\033[97m"
STORAGE_BADGE = "\033[48;5;250m\033[30m"
RESET = "\033[0m"
ANSI_COLOR = re.compile(r"\033\[[0-9;]+m")
FIELD_WIDTH = 12
TABLE_LABEL_WIDTH = 9
VIEWER_URL = "https://laozig.github.io/fio-bench/"
VIEWER_HTML = r'''<!doctype html>
<html lang="zh-CN">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="referrer" content="no-referrer">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
<title>FIO · 磁盘性能报告</title>
<style>
:root{color-scheme:dark;--bg:#0b111b;--panel:#121c2c;--line:#26374b;--ink:#e8f3ff;--muted:#9fb0c6;--read:#44d7e6;--write:#f7b96b}
*{box-sizing:border-box}body{margin:0;background:radial-gradient(ellipse at top,#172d43,var(--bg) 48%);color:var(--ink);font:15px/1.6 system-ui,sans-serif}
main{max-width:1000px;margin:auto;padding:clamp(16px,4vw,45px)}header{margin-bottom:22px}h1{font-size:clamp(28px,6vw,45px);line-height:1.2;margin:.25em 0}h2{font-size:19px;margin:0 0 12px}
.kicker{color:var(--read);font-weight:700;letter-spacing:.16em}.muted,footer{color:var(--muted)}footer{font-size:13px;padding-top:16px}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(130px,1fr));gap:12px;margin-bottom:18px}.tile,section{background:var(--panel);border:1px solid var(--line);border-radius:15px;padding:15px 17px}.tile strong{display:block;font-size:24px;color:var(--read);overflow-wrap:anywhere}
section{margin-bottom:14px;overflow:auto}table{border-collapse:collapse;width:100%;font-variant-numeric:tabular-nums}th,td{text-align:left;padding:8px;white-space:nowrap;border-bottom:1px solid var(--line)}th{color:var(--read);font-size:13px}tr:last-child td{border:0}
.bar-row{display:grid;grid-template-columns:62px minmax(65px,1fr) minmax(65px,1fr);gap:8px;align-items:center;margin:8px 0}.track{position:relative;isolation:isolate;border-radius:5px;background:var(--bg);padding:4px 6px;overflow:hidden;font-size:12px;font-variant-numeric:tabular-nums}.fill{position:absolute;inset:0 auto 0 0;width:0;background:#176475;z-index:-1}.write .fill{background:#815526}
svg{width:100%;height:auto;display:block;overflow:visible}.stroke-read{stroke:var(--read)}.stroke-write{stroke:var(--write)}.axis{fill:var(--muted);font:12px system-ui,sans-serif}.gridline{stroke:var(--line);stroke-width:1}
</style>
<main>
<header><div class="kicker">FIO / STORAGE BENCHMARK</div><h1>磁盘性能报告</h1><div id="intro" class="muted">正在读取结果…</div></header>
<div id="stats" class="grid"></div><div id="results"></div>
<footer>网页仅解析链接中的成绩，不上传测试结果。分享链接即分享其中的数据。</footer>
</main>
<script type="text/plain" id="embedded">__FIO_EMBEDDED__</script>
<script>
const intro = document.getElementById('intro'), stats = document.getElementById('stats'), results = document.getElementById('results');
const el = (tag, value, cls) => {
  const node = document.createElement(tag);
  if (value !== undefined) node.textContent = String(value);
  if (cls) node.className = cls;
  return node;
};
const svgEl = (tag, properties, value) => {
  const node = document.createElementNS('http://www.w3.org/2000/svg', tag);
  for (const [key, item] of Object.entries(properties)) node.setAttribute(key, String(item));
  if (value !== undefined) node.textContent = String(value);
  return node;
};
const box = title => {
  const section = el('section'); section.append(el('h2', title)); results.append(section); return section;
};
const number = value => Number.isFinite(value) && value >= 0 ? value : 0;
const fmt = value => new Intl.NumberFormat('zh-CN', {maximumFractionDigits: 2}).format(number(value));
function table(spec) {
  const area = box(spec.title), grid = el('table'), head = el('thead'), labels = el('tr');
  for (const label of spec.headers.slice(0, 9)) labels.append(el('th', label));
  head.append(labels); grid.append(head);
  const body = el('tbody');
  for (const row of spec.rows.slice(0, 100)) {
    const line = el('tr'); for (const value of row.slice(0, 9)) line.append(el('td', value ?? '—')); body.append(line);
  }
  grid.append(body); area.append(grid);
}
function bars(rows) {
  if (!rows.length) return;
  const area = box('块大小扫描 · MB/s');
  area.append(el('div', '读（青） / 写（橙） · 全图使用相同比例', 'muted'));
  const max = Math.max(1, ...rows.flatMap(row => row.slice(1).map(number)));
  for (const [name, read, write] of rows) {
    const row = el('div', undefined, 'bar-row'); row.append(el('span', name));
    for (const [value, kind] of [[read, 'read'], [write, 'write']]) {
      const bar = el('div', undefined, `track ${kind}`), fill = el('span', undefined, 'fill');
      fill.style.width = `${number(value) / max * 100}%`;
      bar.append(fill, el('span', value == null ? '—' : fmt(value))); row.append(bar);
    }
    area.append(row);
  }
}
function trace(plot) {
  const area = box(plot.title); area.append(el('div', plot.note, 'muted'));
  const data = plot.points.slice(0, 100).filter(point => Array.isArray(point) && point.length === 2 && point.every(Number.isFinite));
  if (!data.length) return;
  const end = Math.max(1, ...data.map(point => number(point[0]))), peak = Math.max(1, ...data.map(point => number(point[1])));
  const chart = svgEl('svg', {viewBox:'0 0 560 146',role:'img','aria-label':'吞吐量随时间变化'});
  for (const fraction of [0, .5, 1]) {
    const height = 118 - 95 * fraction;
    chart.append(svgEl('line', {x1:64,x2:546,y1:height,y2:height,class:'gridline'}));
    chart.append(svgEl('text', {x:59,y:height+4,'text-anchor':'end',class:'axis'}, fmt(peak * fraction)));
  }
  chart.append(svgEl('text', {x:64,y:138,class:'axis'}, '0 s'));
  chart.append(svgEl('text', {x:546,y:138,'text-anchor':'end',class:'axis'}, `${fmt(end)} s`));
  const coords = data.map(([sec, value]) => [64 + number(sec) / end * 482, 118 - number(value) / peak * 95]);
  const kind = plot.direction === 'write' ? 'stroke-write' : 'stroke-read';
  chart.append(svgEl('polyline', {points:coords.map(point => point.join(',')).join(' '),class:kind,fill:'none','stroke-width':2.5,'stroke-linejoin':'round'}));
  if (coords.length === 1) chart.append(svgEl('circle', {cx:coords[0][0],cy:coords[0][1],r:3,class:kind,fill:'currentColor'}));
  area.append(chart);
}
async function unpack(token) {
  if (!/^[gj]\.[A-Za-z0-9_-]{1,32768}$/.test(token)) throw Error('链接格式无效');
  const encoded = token.slice(2).replace(/-/g,'+').replace(/_/g,'/');
  const bytes = Uint8Array.from(atob(encoded), char => char.charCodeAt(0)), decoder = new TextDecoder();
  if (token.startsWith('j.')) return JSON.parse(decoder.decode(bytes));
  if (typeof DecompressionStream !== 'function') throw Error('请用新版浏览器或打开本地 report.html');
  const reader = new Blob([bytes]).stream().pipeThrough(new DecompressionStream('gzip')).getReader();
  let used = 0, output = '';
  for (;;) {
    const {done, value} = await reader.read(); if (done) break;
    used += value.byteLength;
    if (used > 262144) { await reader.cancel(); throw Error('报告过大'); }
    output += decoder.decode(value, {stream:true});
  }
  return JSON.parse(output + decoder.decode());
}
async function show() {
  const token = document.getElementById('embedded').textContent.trim() || location.hash.slice(1);
  if (!token) { intro.textContent = '请打开测速脚本输出的完整报告链接（须包含 # 后的内容）。'; return; }
  const data = await unpack(token);
  if (!data || data.v !== 1 || !Array.isArray(data.tables)) throw Error('不支持的报告格式');
  intro.textContent = `${data.created} · ${data.profile}${data.readOnly ? ' · 只读' : ''}${data.capped ? ' · 限写' : ''}`;
  for (const [label, value] of [['测试项', data.jobs], ['实测用时', data.elapsed == null ? '—' : `${fmt(data.elapsed)} 秒`], ['逻辑写入（含预写）', data.written]]) {
    const tile = el('div', undefined, 'tile'); tile.append(el('div', label, 'muted'),el('strong', value)); stats.append(tile);
  }
  if (Array.isArray(data.bars)) bars(data.bars.slice(0, 16));
  if (Array.isArray(data.traces)) for (const plot of data.traces.slice(0, 8)) trace(plot);
  for (const spec of data.tables.slice(0, 12)) table(spec);
}
show().catch(error => { intro.textContent = `无法打开报告：${error.message}`; });
</script>
</html>
'''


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
        description="fio 快测、块大小扫描、持续曲线和数据库场景；不对裸设备测速。",
        epilog="依赖：Linux、fio（libaio）、Python 3.7+、findmnt。"
        "测速会占用磁盘 I/O；文件大小不是累计写入量上限。",
        allow_abbrev=False,
    )
    parser.add_argument("--dir", type=Path, metavar="DIR",
                        help="测试哪个文件系统（默认当前目录）")
    parser.add_argument("--profile", choices=PRESETS, default="quick",
                        help="quick 快测 / compare 复测 / sweep 块大小 / sustained 长测 / db 数据库 / deep 全部 I/O")
    parser.add_argument("--size", type=parse_size, metavar="SIZE", help="覆盖预设文件大小，例如 2G")
    parser.add_argument("--runtime", type=int, metavar="SEC", help="覆盖每项统计时间（秒，正整数）")
    parser.add_argument("--ramp", type=int, metavar="SEC", help="覆盖每项预热时间（秒，可为 0）")
    parser.add_argument("--repeats", type=int, default=1, metavar="N",
                        help="重复该档位的所有测试（默认 1；用 3 做复测）")
    parser.add_argument("--keep-json", action="store_true", help="保存原始 JSON、参数、曲线和离线 report.html")
    parser.add_argument("--json-dir", type=Path, metavar="DIR", help="将结果保存到指定父目录，隐含 --keep-json")
    parser.add_argument("--details", action="store_true", help="在主表之后显示 P95/P99 延迟详情")
    parser.add_argument("--health", action="store_true", help="只读查询目标磁盘的设备型号和 SMART（可选依赖 smartctl）")
    parser.add_argument("--readonly", "--read-only", type=Path, metavar="FILE", help="仅从已有普通文件读取，不预写")
    parser.add_argument("--write-budget", type=parse_size, metavar="SIZE", help="逻辑写入总预算，含预写；限写项不预热")
    parser.add_argument("--baseline", type=Path, metavar="REPORT", help="与旧的归档目录或 summary.json 对比")
    reports = parser.add_mutually_exclusive_group()
    reports.add_argument("--diff", type=Path, nargs=2, metavar=("BEFORE", "AFTER"), help="比较两个旧报告，不运行 fio")
    reports.add_argument("--report", type=Path, metavar="REPORT", help="从已有归档生成网页和链接，不运行 fio")
    parser.add_argument("--no-link", action="store_true", help="不打印可分享的网页报告链接")
    parser.add_argument("--build-viewer", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--no-color", action="store_true", help="禁用颜色（重定向时自动禁用）")
    args = parser.parse_args(sys.argv[2:])
    args.size_override, args.runtime_override, args.ramp_override = args.size, args.runtime, args.ramp
    size, runtime, ramp = PRESETS[args.profile]
    args.size = size if args.size is None else args.size
    args.runtime = runtime if args.runtime is None else args.runtime
    args.ramp = ramp if args.ramp is None else args.ramp
    if args.runtime < 1 or args.ramp < 0 or args.repeats < 1:
        parser.error("--runtime 和 --repeats 须大于 0，--ramp 须大于等于 0")
    if args.readonly is not None and args.write_budget is not None:
        parser.error("--readonly 与 --write-budget 不能同时指定")
    if (args.diff or args.report) and args.baseline:
        parser.error("--diff 或 --report 不与 --baseline 同时使用")
    return args


def resolve_target(args):
    if args.readonly is not None:
        args.readonly = args.readonly.resolve(strict=True)
        if not args.readonly.is_file():
            raise BenchError("--readonly 只接受已有普通文件，不接受目录或块设备")
        source_size = args.readonly.stat().st_size
        if args.size_override is None:
            args.size = min(args.size, source_size // MIB * MIB)
        if not MIB <= args.size <= source_size:
            raise BenchError("只读文件须至少 1 MiB，且不能小于指定的 --size")
        if args.dir and args.dir.resolve(strict=True) != args.readonly.parent:
            raise BenchError("--readonly 已决定测试目标；请省略 --dir 或使用该文件的目录")
        return args.readonly.parent
    return (args.dir or Path.cwd()).resolve(strict=True)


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
    if args.readonly is not None:
        cases = [case for case in cases if case.directions == ("read",)]
    if not cases:
        raise BenchError("当前档位没有纯读项目；只读请使用 quick、sweep、sustained 或 deep")
    if args.write_budget is not None:
        writers = [case for case in cases if "write" in case.directions]
        allocation = (args.write_budget - args.size) // (args.repeats * len(writers))
        if allocation < max(case.block_size for case in writers):
            raise BenchError("写入预算太小：须覆盖预写和各轮写入项目的至少一个块")
        cases = [replace(case, limit=allocation // case.block_size * case.block_size, ramp=0)
                 if "write" in case.directions else case for case in cases]
    return cases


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
    stamp = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
    print()
    rule(width, color)
    print(styled(pad("FIO 磁盘性能报告", width, center=True).rstrip(), BOLD + CYAN, color))
    print(pad("github.com/laozig/fio-bench", width, center=True).rstrip())
    print(styled(pad(stamp, width, center=True).rstrip(), MUTED, color))
    rule(width, color)


def section(number, title, color):
    print(f"\n{styled(f'{number}、{title}', BOLD + CYAN, color)}")


def field(label, value, width, color, accent=GREEN):
    name = pad(f"{label}：" if label else "", FIELD_WIDTH)
    text = pad(value, width - FIELD_WIDTH).rstrip()
    print(styled(name, CYAN, color) + styled(text, accent, color and bool(accent)))


def meter(value, total, length, color):
    filled = min(length, max(0, round(length * value / total))) if total else 0
    remaining = length - filled
    if not color:
        return "[" + "#" * filled + "." * remaining + "]"
    return styled(" " * filled, "\033[48;5;37m", True) + styled(" " * remaining, "\033[48;5;238m", True)


def show_progress(completed, total, title, width):
    prefix = meter(completed, total, min(16, max(6, width - 28)), True)
    status = f"{prefix}  {completed:02d}/{total:02d}  {title}"
    print("\r\033[2K" + pad(status, width - 1).rstrip(), end="", flush=True)


def device_health(source):
    device = source.split("[", 1)[0] if isinstance(source, str) else ""
    lsblk = shutil.which("lsblk")
    result = {"status": "未找到可查询的单个磁盘"}
    if not lsblk or not device.startswith("/dev/"):
        return result
    try:
        def identify(path):
            columns = "NAME,TYPE,PKNAME,MODEL"
            device_info, = json.loads(capture([lsblk, "-Jndp", "-o", columns, "--", path]))["blockdevices"]
            return device_info

        info = identify(device)
        if info.get("type") == "part" and info.get("pkname"):
            parent = info["pkname"]
            info = identify(parent if parent.startswith("/dev/") else f"/dev/{parent}")
        device = info.get("name", "")
        if info.get("type") != "disk" or not device.startswith("/dev/"):
            return result
    except (BenchError, OSError, KeyError, TypeError, ValueError):
        return result
    result["model"] = "".join(char for char in str(info.get("model") or "") if char.isprintable()).strip()
    smartctl = shutil.which("smartctl")
    if not smartctl:
        result["status"] = "SMART 未查询（未安装 smartctl）"
        return result
    result["status"] = "SMART 不可见或权限不足"
    try:
        probe = subprocess.run([smartctl, "-ja", device], capture_output=True, text=True,
                               errors="replace", timeout=8, check=False)
        if probe.returncode < 0 or probe.returncode & 0x03:
            return result
        data = json.loads(probe.stdout)
        nvme = data.get("nvme_smart_health_information_log") or {}
        temperature = nvme.get("temperature", (data.get("temperature") or {}).get("current"))
        wear = nvme.get("percentage_used")
        if type(temperature) is int and -273 < temperature < 1000:
            result["temperature_c"] = temperature
        if type(wear) is int and 0 <= wear <= 255:
            result["wear_percent"] = wear
        passed = (data.get("smart_status") or {}).get("passed")
        critical = nvme.get("critical_warning")
        if passed is False or probe.returncode & 0x38 or (type(critical) is int and critical > 0):
            result["status"] = "设备报告 SMART 告警"
        elif probe.returncode & 0xC0:
            result["status"] = "设备有 SMART 错误或自检日志记录"
        elif passed is True:
            result["status"] = "设备报告 SMART 通过"
        elif "temperature_c" in result or "wear_percent" in result:
            result["status"] = "仅部分 SMART 指标可见"
    except (OSError, TypeError, ValueError, AttributeError, subprocess.TimeoutExpired):
        pass
    return result


def health_rows(health, include_model=False):
    rows = [["SMART", health["status"]]]
    if include_model and health.get("model"):
        rows.insert(0, ["设备型号", health["model"]])
    if "temperature_c" in health:
        rows.append(["温度", f"{health['temperature_c']} °C"])
    if "wear_percent" in health:
        rows.append(["NVMe 已用寿命", f"{health['wear_percent']}%（设备估计）"])
    return rows


def preflight(args, target, plan, color, width):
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
    subject = args.readonly or target
    mounts = capture([paths["findmnt"], "--json", "--target", str(subject), "--output", "SOURCE,FSTYPE,TARGET"])
    try:
        mount = json.loads(mounts)["filesystems"][0]
        source, filesystem, mountpoint = (mount[key] for key in ("source", "fstype", "target"))
    except (IndexError, KeyError, TypeError, ValueError) as error:
        raise BenchError(f"无法识别 {target} 的挂载点：{error}") from error
    disk = shutil.disk_usage(subject)
    free = disk.free
    required = args.size + max(128 * MIB, args.size // 10)
    if args.readonly is None and free < required:
        raise BenchError(f"{target} 可用 {format_size(free)}，需要 {format_size(required)}（含安全余量）")
    mode = PROFILE_TITLES[args.profile] + " " + args.profile.upper()
    health = device_health(source) if args.health else None
    system = os.uname()
    report_header(width, color)
    section("一", "测试环境", color)
    field("系统内核", f"{system.sysname} {system.release} · {system.machine}", width, color)
    field("测试配置", f"{mode} · {format_size(args.size)} · {args.repeats} 轮", width, color)
    field("I/O 引擎", f"{version} · libaio / Direct I/O", width, color)
    if any(case.sync for case in plan):
        field("同步写项", "psync / 缓冲写 + fdatasync", width, color)
    section("二", "磁盘与挂载", color)
    field("测试设备", f"{source} · {filesystem}", width, color)
    field("只读文件" if args.readonly else "测试目录", str(subject), width, color)
    field("挂载点", str(mountpoint), width, color)
    capacity = f"总计 {format_size(disk.total)}  /  已用 {format_size(disk.used)}  /  可用 {format_size(free)}"
    if display_width(capacity) <= width - FIELD_WIDTH:
        field("磁盘空间", capacity, width, color, STORAGE_BADGE)
    else:
        field("磁盘空间", f"总 {format_size(disk.total)}", width, color)
        field("", f"可用 {format_size(free)}", width, color)
    percent = 100 * disk.used / disk.total if disk.total else 0
    usage = meter(disk.used, disk.total, min(16, max(4, width - FIELD_WIDTH - 10)), color)
    field("占用率", f"{usage}  {percent:.0f}%", width, color, "")
    if health:
        for label, value in health_rows(health, include_model=True):
            field(label, value, width, color)
    if filesystem in ("tmpfs", "ramfs", "devtmpfs"):
        print("警告：目标是内存文件系统，结果不代表磁盘速度。", file=sys.stderr)
    jobs = len(plan) * args.repeats
    seconds = sum(case.runtime + case.ramp for case in plan) * args.repeats
    field("测试计划", f"{jobs} 项 · 约 {seconds}s（不含 fio 启动与预写）", width, color)
    if args.readonly:
        notice = "仅对已有文件发起读 I/O；不创建或预写测试数据。"
    elif args.write_budget is not None:
        notice = f"逻辑写入上限 {format_size(args.write_budget)}（含预写，达到配额或时限即结束写入项）。"
    else:
        notice = "累计写入量可能远大于测试文件，请避开业务高峰。"
    print(styled(notice, YELLOW, color), flush=True)
    return fio, version, mount, health


def write_json(path, data):
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def make_metadata(args, version, target, mount, plan, health):
    return {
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
        "workloads_in_order": [asdict(workload) for workload in WORKLOADS] if any(case.group == "core" for case in plan) else [],
        "tests": [asdict(case) for case in plan],
        "read_only": args.readonly is not None,
        "write_budget_bytes": args.write_budget,
        "health": health,
    }


def archive_results(args, metadata):
    if not args.keep_json and args.json_dir is None:
        return None
    parent = (args.json_dir or Path.cwd()).resolve()
    parent.mkdir(parents=True, exist_ok=True)
    archive = Path(tempfile.mkdtemp(prefix="fio-bench-results.", dir=parent))
    print(f"结果目录：{archive}", flush=True)
    write_json(archive / "metadata.json", metadata)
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


def run_job(fio, work, archive, size, name, label, options, read_only=False):
    output = (archive or work) / f"{label}.json"
    command = [fio, *(["--readonly"] if read_only else []), f"--name={name}",
               "--filename=testfile", f"--size={size}", "--numjobs=1", "--eta=never",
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
        percentiles = data["clat_ns"]["percentile"]
        metrics = {
            "mb_s": data["bw_bytes"] / 1_000_000,
            "iops": data["iops"],
            "p95_ms": percentiles["95.000000"] / 1_000_000,
            "p99_ms": percentiles["99.000000"] / 1_000_000,
            "io_bytes": logical_bytes(job, direction, label),
        }
        if case.sync:
            latency = (job.get("sync") or {}).get("lat_ns") or {}
            sync_p99 = (latency.get("percentile") or {}).get("99.000000")
            if sync_p99 is not None:
                metrics["sync_p99_ms"] = sync_p99 / 1_000_000
        if not all(math.isfinite(value) and value >= 0 for value in metrics.values()):
            raise ValueError("统计值不是有效的非负数")
        return metrics
    except (KeyError, TypeError, ValueError, OverflowError) as error:
        raise BenchError(f"{label}：缺少或无法读取 {direction} 统计：{error}") from error


def read_trace(work, label, direction, archive):
    indexes = {"read": 0, "write": 1}
    buckets = {}
    for path in sorted(work.glob(f"{label}_bw*.log")):
        with path.open(encoding="utf-8") as log:
            for line in log:
                try:
                    elapsed, rate, mode, *_ = line.split(",")
                    second = round(int(elapsed) / 1000)
                    if second >= 1 and int(mode) == indexes[direction] and int(rate) >= 0:
                        buckets.setdefault(second, []).append(int(rate) * 1024 / 1_000_000)
                except ValueError as error:
                    raise BenchError(f"{label}：fio 吞吐日志格式无效：{error}") from error
        if archive is not None:
            shutil.move(str(path), str(archive / path.name))
    return [[second, statistics.mean(values)] for second, values in sorted(buckets.items())]


def case_options(case, randomness, label):
    engine, direct = ("psync", 0) if case.sync else ("libaio", 1)
    options = [f"--rw={case.rw}", f"--bs={case.block_size}", f"--iodepth={case.depth}",
               f"--ioengine={engine}", f"--direct={direct}", f"--runtime={case.runtime}s",
               f"--ramp_time={case.ramp}s", "--group_reporting", "--norandommap", "--allow_file_create=0",
               "--clat_percentiles=1", "--percentile_list=95:99", *randomness]
    options.append(f"--io_size={case.limit}" if case.limit else "--time_based")
    if "write" in case.directions:
        options.extend(["--overwrite=1", "--fallocate=none"])
    if case.rw == "randrw":
        options.append("--rwmixread=70")
    if case.sync:
        options.append("--fdatasync=1")
    if case.trace:
        options.extend([f"--write_bw_log={label}", "--log_avg_msec=1000"])
    return options


def benchmark(args, fio, target, archive, plan, color, width):
    samples, traces = {}, {}
    bytes_written = 0
    total_steps = args.repeats * len(plan)
    with tempfile.TemporaryDirectory(prefix=".fio-bench.", dir=target if args.readonly is None else None) as directory:
        work = Path(directory)
        if args.readonly:
            (work / "testfile").symlink_to(args.readonly)
        else:
            if color:
                print()
                show_progress(0, total_steps, "准备测试文件", width)
            else:
                print("\n正在初始化测试文件...", flush=True)
            prepared = run_job(fio, work, archive, args.size, "prepare", "prepare",
                               ["--rw=write", f"--bs={MIB}", "--ioengine=libaio", "--direct=1",
                                "--iodepth=8", "--end_fsync=1", "--create_on_open=1", "--fallocate=none"])
            bytes_written = logical_bytes(prepared, "write", "prepare")
            path = work / "testfile"
            if bytes_written != args.size or not path.is_file() or path.stat().st_size != args.size:
                raise BenchError("prepare：预写字节数或测试文件大小不符")
        step = 0
        if not color:
            print(f"{'只读模式' if args.readonly else '初始化完成'}。测试进度 · {total_steps} 项", flush=True)
        for repeat in range(1, args.repeats + 1):
            randomness = (["--randrepeat=1", f"--randseed={repeat}"] if args.profile == "compare"
                          else ["--randrepeat=0"])
            for case in plan:
                step += 1
                label = f"{repeat:02d}-{case.name}"
                read_only = case.directions == ("read",)
                title = case.title if case.group == "db" else f"{case.title:<10} {'读取' if read_only else '写入'}"
                if color:
                    show_progress(step - 1, total_steps, title, width)
                else:
                    print(f"  [{step:02d}/{total_steps:02d}]  {title}  …", end=" ", flush=True)
                job = run_job(fio, work, archive, args.size, case.name, label,
                              case_options(case, randomness, label), read_only=read_only)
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
                if case.trace:
                    traces.setdefault(case.name, []).append(read_trace(work, label, case.directions[0], archive))
                if not color:
                    print("完成", flush=True)
    return samples, traces, bytes_written


def summarize(samples):
    summary = {}
    for name, runs in samples.items():
        metrics = {}
        for metric in sorted({key for run in runs for key in run}):
            values = [run[metric] for run in runs if metric in run]
            metrics[metric] = {"median": statistics.median(values), "min": min(values), "max": max(values)}
        summary[name] = metrics
    return summary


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


def print_details(summary, repeats, color):
    section("附", "详细统计（P95 / P99 完成延迟，ms）", color)
    if repeats > 1:
        print("主表为各轮中位数；吞吐范围为各轮最小值–最大值。")
    for workload in WORKLOADS:
        for direction, label in DIRECTIONS:
            metrics = summary.get(workload.job_name(direction))
            if metrics is None:
                continue
            p95 = metrics["p95_ms"]["median"]
            p99 = metrics["p99_ms"]["median"]
            line = f"  {workload.title:<9} {label} {p95:.3g}/{p99:.3g} ms"
            if repeats > 1:
                speed = metrics["mb_s"]
                line += f"；{speed['min']:.4g}–{speed['max']:.4g} MB/s"
            print(line)


def highlight_pair(label, values, width, color):
    left, right = values
    if right == "—":
        field(label, f"读 {left}", width, color)
        return
    if display_width(f"读  {left}    写  {right}") <= width - FIELD_WIDTH:
        read_badge = styled(f" {left} ", SUMMARY_BADGE, color)
        write_badge = styled(f" {right} ", SUMMARY_BADGE, color)
        field(label, f"读{read_badge}  写{write_badge}", width, color, "")
    else:
        field(label, f"读 {left}", width, color)
        field("", f"写 {right}", width, color)


def print_highlights(summary, width, color):
    section("四", "性能一览", color)
    for random_io, metric, title in ((False, "mb_s", "最佳顺序"), (True, "iops", "最佳随机")):
        values = []
        for direction, _ in DIRECTIONS:
            choices = [workload for workload in WORKLOADS
                       if workload.random == random_io and workload.job_name(direction) in summary]
            if not choices:
                values.append("—")
                continue
            best = max(choices, key=lambda workload: summary[workload.job_name(direction)][metric]["median"])
            value = summary[best.job_name(direction)][metric]["median"]
            result = f"{format_iops(value)} IOPS" if random_io else format_speed(value, 10)
            values.append(f"{result} Q{best.depth}")
        highlight_pair(title, values, width, color)
    q1 = WORKLOADS[0]
    latencies = [f"{summary[q1.job_name(direction)]['p99_ms']['median']:.3g} ms"
                 if q1.job_name(direction) in summary else "—" for direction, _ in DIRECTIONS]
    highlight_pair("4K Q1 P99", latencies, width, color)


def print_report(summary, args, color, width):
    cell_width, group_size = table_layout(width)
    separator = styled("│", CYAN, color)
    section("三", "FIO 读写测评", color)
    for start in range(0, len(WORKLOADS), group_size):
        group = WORKLOADS[start:start + group_size]
        scales = [max(result_value(summary, workload.job_name(direction), "mb_s") or 0 for direction, _ in DIRECTIONS)
                  for workload in group]
        headings = [f"{pad(workload.title, cell_width - 6)}{'IOPS':>5} " for workload in group]
        heading = pad("FIO 测试", TABLE_LABEL_WIDTH) + "│".join(headings)
        print(styled(heading, BOLD + CYAN, color))
        for direction, label in DIRECTIONS:
            if args.readonly and direction == "write":
                continue
            cells = (speed_cell(summary.get(workload.job_name(direction)), workload, scale, cell_width, color)
                     for workload, scale in zip(group, scales))
            print(styled(pad(label, TABLE_LABEL_WIDTH), CYAN, color) + separator.join(cells))
    if color:
        legend = " ".join(swatch(f" {label} ", background, color)
                          for label, (background, _) in zip(("低", "中", "高"), COLORS))
        field("配色图例", legend, width, color, "")
        print(styled("条长比较同列读写，配色按各项目阈值。", MUTED, color))
    print_highlights(summary, width, color)
    if args.details or args.repeats > 1:
        print_details(summary, args.repeats, color)


def result_value(summary, key, metric):
    return summary.get(key, {}).get(metric, {}).get("median")


def items_for(plan):
    directions = {"read": "读", "write": "写"}
    for case in plan:
        for direction in case.directions:
            suffix = "" if case.sync else f" · {directions[direction]}"
            yield case.result_key(direction), case.title + suffix


def format_number(value):
    if value is None:
        return "—"
    digits = 6 if 0 < abs(value) < 0.01 else 3
    return f"{value:,.{digits}f}".rstrip("0").rstrip(".")


def scores_table(title, plan, summary, sync=False):
    metrics = ["mb_s", "iops", "p95_ms", "p99_ms"]
    headers = ["项目", "MB/s", "IOPS", "P95 ms", "P99 ms"]
    if sync:
        metrics.append("sync_p99_ms")
        headers.append("fdatasync P99 ms")
    rows = [[label, *(format_number(result_value(summary, key, metric)) for metric in metrics)]
            for key, label in items_for(plan)]
    return {"title": title, "headers": headers, "rows": rows}


def thin(points, count):
    if len(points) <= count:
        return points
    return [points[round(index * (len(points) - 1) / (count - 1))] for index in range(count)]


def make_plots(plan, samples, traces):
    plots = []
    for case in plan:
        if not case.trace:
            continue
        direction = case.directions[0]
        buckets = {}
        for series in traces.get(case.name, []):
            for second, rate in series:
                buckets.setdefault(second, []).append(rate)
        points = [[second, round(statistics.median(rates), 2)] for second, rates in sorted(buckets.items())]
        window = min(10, len(points) // 2)
        if window < 2:
            note = "有效秒采样不足，不能判断是否降速。"
        else:
            early = statistics.mean(rate for _, rate in points[:window])
            late = statistics.mean(rate for _, rate in points[-window:])
            note = f"首/尾 {window} 个有效样本均值：{format_number(early)} / {format_number(late)} MB/s"
        if any("io_bytes" in run for run in samples.get(case.name, [])):
            total = sum(run.get("io_bytes", 0) for run in samples[case.name])
            note += f" · 统计期逻辑 I/O {format_size(total)}"
        plots.append({"title": "持续读取 · MB/s" if direction == "read" else "持续写入 · MB/s",
                      "note": note, "direction": direction, "points": thin(points, 60)})
    return plots


def print_extra_tables(report, width, color):
    bars = report["bars"]
    if bars:
        section("附", "块大小扫描 · 顺序 Q4 · MB/s", color)
        peak = max((value or 0 for row in bars for value in row[1:]), default=1)
        length = min(12, max(3, (width - 48) // 2))
        for label, read, write in bars:
            print(f"  {label:>7}", end="")
            for name, value, accent in (("读", read, CYAN), ("写", write, YELLOW)):
                if value is None:
                    continue
                filled = max(1, round(length * value / peak)) if value and peak else 0
                bar = styled("█" * filled, accent, color) + styled("░" * (length - filled), MUTED, color)
                print(f"  {name} {bar} {format_number(value):>9}", end="\n" if width < 60 else "")
            if width >= 60:
                print()
    if report["traces"]:
        section("附", "持续吞吐 · 顺序 1 MiB/Q8", color)
        for plot in report["traces"]:
            values = [value for _, value in thin(plot["points"], min(38, width - 4))]
            peak = max(values, default=0) or 1
            spark = "".join("▁▂▃▄▅▆▇█"[round(7 * value / peak)] for value in values)
            print(f"  {styled(plot['title'], CYAN, color)}  {styled(spark, GREEN, color)}".rstrip())
            print(f"    {plot['note']}")
    for table in report["tables"]:
        if table["title"] == "数据库 I/O":
            section("附", table["title"], color)
            for title, speed, iops, p95, p99, sync in table["rows"]:
                print(f"  {styled(title, CYAN, color)}")
                print(f"    {speed} MB/s · {iops} IOPS · 完成延迟 P95/P99 {p95}/{p99} ms")
                if title == "4 KiB 同步写":
                    print(f"    fdatasync P99：{sync + ' ms' if sync != '—' else '无有效样本'}")


def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def make_report(plan, metadata, summary, samples, traces, elapsed, written, changes):
    tables = []
    read_only, budget = metadata["read_only"], metadata["write_budget_bytes"]
    warmup_writes = any(case.ramp and "write" in case.directions for case in plan)
    written_text = "—" if written is None else ("≥ " if warmup_writes else "") + format_size(written)
    settings = [["测试文件大小", format_size(metadata["size_bytes"])],
                ["统计时长", " / ".join(str(value) for value in sorted({case.runtime for case in plan})) + " s"],
                ["预热时长", " / ".join(str(value) for value in sorted({case.ramp for case in plan})) + " s"],
                ["fio", metadata["fio_version"]], ["轮数", metadata["repeats"]]]
    if warmup_writes:
        settings.append(["逻辑写入量", "含预写，不含 fio 未计入的预热写入"])
    if budget is not None:
        settings.append(["逻辑写入预算", format_size(budget) + "（达配额或时限即结束写入项）"])
    if read_only:
        settings.append(["只读模式", "无需预写，不发起写 I/O"])
    if any(case.sync for case in plan):
        settings.append(["同步写", "psync / 缓冲写 + fdatasync（单独统计）"])
    if metadata.get("health"):
        tables.append({"title": "设备健康", "headers": ["指标", "值"], "rows": health_rows(metadata["health"])})
    bars = []
    for group, title in (("core", "FIO 读写成绩"), ("db", "数据库 I/O"),
                         ("sweep", "块大小扫描明细 · 顺序 Q4"), ("sustained", "持续吞吐明细")):
        cases = [case for case in plan if case.group == group]
        if cases:
            tables.append(scores_table(title, cases, summary, sync=group == "db"))
        if group == "sweep" and cases:
            bars = [[format_size(block), *(result_value(summary, f"SWEEP{block}_{direction.upper()}", "mb_s")
                                           for direction, _ in DIRECTIONS)] for block in SWEEP_BLOCKS]
    if changes:
        tables.append(changes)
    tables.append({"title": "测试参数", "headers": ["参数", "值"], "rows": settings})
    stamp = metadata["started_at_utc"]
    return {"v": 1, "profile": PROFILE_TITLES[metadata["profile"]], "created": stamp[0:16].replace("T", " ") + " UTC",
            "jobs": len(plan) * metadata["repeats"], "elapsed": elapsed,
            "readOnly": read_only, "capped": budget is not None, "written": written_text,
            "tables": tables, "bars": bars, "traces": make_plots(plan, samples, traces)}


def publish_report(report, archive, args, color):
    payload = json.dumps(report, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode("utf-8")
    html_path = archive / "report.html" if archive is not None else None
    if html_path is not None:
        with tempfile.TemporaryDirectory(prefix=".report.", dir=archive) as directory:
            output = Path(directory) / html_path.name
            output.write_text(VIEWER_HTML.replace("__FIO_EMBEDDED__", "j." + b64url(payload)), encoding="utf-8")
            output.replace(html_path)
    if not args.no_link:
        compressed = io.BytesIO()
        with gzip.GzipFile(fileobj=compressed, mode="wb", mtime=0) as stream:
            stream.write(payload)
        link = VIEWER_URL + "#g." + b64url(compressed.getvalue())
        label = "打开网页报告"
        if color:
            label = f"\033]8;;{link}\033\\{label}\033]8;;\033\\"
        print(f"{label}（复制完整链接）：")
        print(link)
    if html_path is not None:
        print(f"离线网页：{html_path}")
        print(f"JSON 归档：{archive}")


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
    result = {"title": "历史对比 · 相对变化", "headers": ["项目", "吞吐", "IOPS", "P99 延迟", "同步 P99"], "rows": []}
    for key, label in labels:
        if key not in before or key not in after:
            continue
        row = [label]
        for metric in ("mb_s", "iops", "p99_ms", "sync_p99_ms"):
            try:
                base, current = (result_value(summary, key, metric) for summary in (before, after))
                value = 100 * (current / base - 1) if base > 0 and current >= 0 else None
            except (TypeError, AttributeError, OverflowError):
                value = None
            row.append(f"{value:+.1f}%" if value is not None and math.isfinite(value) else "—")
        result["rows"].append(row)
    return result


def print_comparison(changes, color):
    section("附", changes["title"], color)
    if not changes["rows"]:
        print("没有共同可比的项目。")
    else:
        print("  吞吐和 IOPS 越高越好；延迟越低越好。")
        for label, speed, iops, p99, sync in changes["rows"]:
            suffix = "" if sync == "—" else f" · 同步 P99 {sync}"
            print(f"  {label}：吞吐 {speed} · IOPS {iops} · P99 {p99}{suffix}")


def recorded_plan(metadata):
    if "tests" in metadata:
        return [TestCase(**case) for case in metadata["tests"]]
    return build_plan(argparse.Namespace(profile=metadata["profile"], runtime=metadata["runtime_seconds"],
                                         ramp=metadata["ramp_seconds"], runtime_override=None,
                                         ramp_override=None, readonly=None, write_budget=None))


def existing_report(args, color):
    path = args.report.resolve(strict=True)
    metadata, data = load_report(path)
    try:
        plan = recorded_plan(metadata)
        metadata.setdefault("read_only", False)
        metadata.setdefault("write_budget_bytes", None)
        report = make_report(plan, metadata, data["summary"], data.get("samples", {}), data.get("traces", {}),
                             data.get("elapsed_seconds"), data.get("write_bytes"), data.get("comparison"))
    except (KeyError, TypeError, ValueError, AttributeError) as error:
        raise BenchError(f"归档格式不支持生成网页：{error}") from error
    publish_report(report, path if path.is_dir() else path.parent, args, color)


def main():
    args = parse_args()
    if args.build_viewer:
        print(VIEWER_HTML.replace("__FIO_EMBEDDED__", ""), end="")
        return
    color = (sys.stdout.isatty() and not args.no_color and not os.environ.get("NO_COLOR")
             and os.environ.get("TERM", "dumb") != "dumb")
    width = max(26, min(92, shutil.get_terminal_size(fallback=(80, 24)).columns))
    if args.diff:
        before, after = (load_report(path) for path in args.diff)
        require_matching_config(before[0], after[0])
        try:
            labels = list(items_for(recorded_plan(after[0])))
        except (KeyError, TypeError, ValueError):
            labels = [(key, key) for key in after[1]["summary"]]
        print_comparison(compare_scores(before[1]["summary"], after[1]["summary"], labels), color)
        return
    if args.report:
        existing_report(args, color)
        return
    target = resolve_target(args)
    plan = build_plan(args)
    baseline = load_report(args.baseline) if args.baseline else None
    fio, version, mount, health = preflight(args, target, plan, color, width)
    metadata = make_metadata(args, version, target, mount, plan, health)
    if baseline:
        require_matching_config(baseline[0], metadata)
    archive = archive_results(args, metadata)
    try:
        started = time.monotonic()
        try:
            samples, traces, written = benchmark(args, fio, target, archive, plan, color, width)
        finally:
            if color:
                print("\r\033[2K", end="", flush=True)
        elapsed = time.monotonic() - started
        summary = summarize(samples)
        changes = compare_scores(baseline[1]["summary"], summary, items_for(plan)) if baseline else None
        report = make_report(plan, metadata, summary, samples, traces, elapsed, written, changes)
        if archive is not None:
            write_json(archive / "summary.json", {"summary": summary, "samples": samples, "traces": traces,
                       "elapsed_seconds": elapsed, "write_bytes": written, "comparison": changes})
        if any(case.group == "core" for case in plan):
            print_report(summary, args, color, width)
        print_extra_tables(report, width, color)
        if changes:
            print_comparison(changes, color)
        rule(width, color)
        mode = "（仅读）" if args.readonly else "（含预写）"
        print(f"{styled('测试完成', BOLD + GREEN, color)}  ·  {report['jobs']} 项  ·  {elapsed:.1f} 秒{mode}")
        field("逻辑写入", report["written"], width, color)
        publish_report(report, archive, args, color)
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
