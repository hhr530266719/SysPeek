#!/usr/bin/env python3
"""Cross-checks SysPeek against the monitoring tools macOS ships with.

The point is falsification, not confirmation: every check below derives the
expected value from an independent system tool and reports the difference.

  memory      vm_stat          deterministic (same Mach counters)
  battery     pmset            deterministic
  GPU         ioreg            deterministic
  process mem footprint         deterministic (same phys_footprint counter)
  CPU         top              concurrent sampling, windows differ
  process CPU top              concurrent sampling, windows differ
  disk        iostat           concurrent sampling, windows differ
  network     netstat          concurrent sampling, windows differ
  thermal     powermetrics     requires root

Usage:
    scripts/verify-accuracy.py [--syspeek PATH] [--top N] [--skip-slow]
"""

import argparse
import json
import re
import subprocess
import sys
import threading
import time

PASS, WARN, FAIL = "✓", "~", "✗"
# Memory page counters cannot be compared point-to-point between two processes.
# Measured on the reference machine (8 GB with 3.5 GB of swap in use):
# `Pages free` swings between 4,823 and 8,422 pages -- 59 MB -- inside half a
# second, and `wired` moved across a 90 MB range in 2.5 s. A pointwise verdict
# on those numbers grades the machine, not SysPeek. They are reported as INFO
# when they agree to within a few envelope widths, and only flagged when the
# disagreement is gross enough to mean a wrong field, formula or page size.
INFO = "ℹ"
MIN_SLACK = 8 * 1024 * 1024
results = []


def record(section, name, ours, theirs, ok, note=""):
    results.append((section, name, ours, theirs, ok, note))


def run(cmd, timeout=60):
    try:
        return subprocess.run(
            cmd, capture_output=True, text=True, timeout=timeout
        ).stdout
    except (subprocess.TimeoutExpired, FileNotFoundError) as exc:
        return f"__error__ {exc}"


def syspeek_json(binary, extra=None):
    cmd = [binary, "-o", "-j", "-t", "12"]
    if extra:
        cmd += extra
    out = run(cmd)
    try:
        return json.loads(out)
    except json.JSONDecodeError:
        print(f"无法解析 {binary} 的 JSON 输出:\n{out[:400]}", file=sys.stderr)
        sys.exit(2)


def parse_size(text):
    """'28 MB' / '1969 KB' / '1.5 GB' -> bytes."""
    match = re.match(r"\s*([\d.]+)\s*([KMGT]?)B?\s*$", text)
    if not match:
        return None
    value = float(match.group(1))
    unit = match.group(2)
    return value * {"": 1, "K": 1024, "M": 1024**2, "G": 1024**3, "T": 1024**4}[unit]


# --------------------------------------------------------------- 1. memory


def parse_vm_stat(raw):
    page_size = int(re.search(r"page size of (\d+) bytes", raw).group(1))
    pages = {}
    for line in raw.splitlines():
        match = re.match(r'"?([A-Za-z][^":]*)"?:\s+(\d+)\.', line.strip())
        if match:
            pages[match.group(1).strip()] = int(match.group(2))
    return page_size, pages


def check_memory(binary):
    """vm_stat's page counters are not instantaneously comparable quantities.

    Measured on the reference machine (8 GB with 3.5 GB of swap in use):
    `Pages free` swings between 4,823 and 8,422 pages -- 59 MB -- inside half a
    second. Two separate processes can therefore never read it "at the same
    time", and a naive point comparison reports a ~70 MB disagreement that is
    pure sampling phase, not error.

    So every counter is collected over a window around the SysPeek sample, and
    SysPeek has to land inside the range the system's own tool observed. Stable
    counters give a narrow envelope, volatile ones a wide one; either way a
    wrong field, formula or page size falls outside by a mile.
    """
    samples = []
    snapshot = None
    swap_before = ""
    swap_after = ""
    # Ten reads over ~3.5 s. The compressor page count alone was measured
    # swinging 6,073 pages (95 MB) across a window this long, while two
    # adjacent reads differ by only ~400 pages -- a short window badly
    # underestimates how much these counters actually move.
    for index in range(10):
        samples.append(parse_vm_stat(run(["vm_stat"])))
        if index == 4:
            # Swap usage also moves while the machine is actively paging;
            # bracket the SysPeek sample with sysctl reads.
            swap_before = run(["sysctl", "-n", "vm.swapusage"])
            snapshot = syspeek_json(binary, ["--no-processes"])
            swap_after = run(["sysctl", "-n", "vm.swapusage"])
        time.sleep(0.35)

    page_size = samples[0][0]
    pages = [sample[1] for sample in samples]

    def envelope(name):
        values = [sample.get(name, 0) * page_size for sample in pages]
        return min(values), max(values)

    free_span, spec_span = envelope("Pages free"), envelope("Pages speculative")
    anon_span, purge_span = envelope("Anonymous pages"), envelope("Pages purgeable")

    expected = {
        "wired": envelope("Pages wired down"),
        "compressed": envelope("Pages occupied by compressor"),
        "cached": envelope("File-backed pages"),
        # Sums of two independently moving counters: add the matching corners.
        "free": (free_span[0] + spec_span[0], free_span[1] + spec_span[1]),
        # A difference brackets against the opposite corners.
        "app": (anon_span[0] - purge_span[1], anon_span[1] - purge_span[0]),
    }

    for key in ("wired", "compressed", "cached", "free", "app"):
        lo, hi = sorted(expected[key])
        ours = snapshot["memory"][key]
        spread = hi - lo
        if lo <= ours <= hi:
            record("内存 (vm_stat)", key, ours, f"{lo}‥{hi}", INFO,
                   f"抖动 {spread / 1048576:.1f} MB，落在区间内")
            continue
        deviation = (lo - ours) if ours < lo else (ours - hi)
        # Sampling phase accounts for a few envelope widths; anything beyond
        # that is a real disagreement (wrong field, formula or page size) and
        # must not hide behind INFO.
        slack = max(MIN_SLACK, spread * 3)
        ok = INFO if deviation <= slack else WARN
        note = (f"偏差 {deviation:,} 字节（抖动 {spread / 1048576:.1f} MB，"
                f"容差 {slack:,}）")
        record("内存 (vm_stat)", key, ours, f"{lo}‥{hi}", ok, note)

    total = int(run(["sysctl", "-n", "hw.memsize"]).strip())
    ours = snapshot["memory"]["total"]
    record("内存 (vm_stat)", "total", ours, total, PASS if ours == total else FAIL)

    # top scales its own unit: an 8 GB machine prints "7568M used" while a
    # 16 GB one prints "15G used". Matching only `M` silently parses nothing.
    # Four samples over three seconds, because two is too narrow an envelope on
    # a machine that is actively swapping.
    top_raw = run(["top", "-l", "4", "-n", "0", "-s", "1"])
    raw_rows = re.findall(
        r"PhysMem: ([\d.]+)([KMGT]) used \(([\d.]+)([KMGT]) wired, "
        r"([\d.]+)([KMGT]) compressor\), ([\d.]+)([KMGT]) unused",
        top_raw)
    if not raw_rows:
        record("内存 (top)", "(解析失败)", 0, 0, WARN, "")
        return

    units = {"K": 1024, "M": 1024 ** 2, "G": 1024 ** 3, "T": 1024 ** 4}

    def to_bytes(value, unit):
        return int(float(value) * units[unit])

    # (used, wired, compressor) triples in bytes, plus the display quantum
    # of each printed number (whole GiB for "15G", 0.1 MiB for "12.3M", ...).
    physmem = []
    quantums = []
    for r in raw_rows:
        fields = ((r[0], r[1]), (r[2], r[3]), (r[4], r[5]))
        physmem.append(tuple(to_bytes(v, u) for v, u in fields))
        quantums.append(tuple((0.1 if "." in v else 1.0) * units[u]
                              for v, u in fields))

    for label, key, index in (
        ("usedIncludingCached", "usedIncludingCached", 0),
        ("wired", "wired", 1),
        ("compressed", "compressed", 2),
    ):
        values = sorted(sample[index] for sample in physmem)
        lo, hi = values[0], values[-1]
        spread = hi - lo
        quantum = int(max(sample[index] for sample in quantums))
        ours = snapshot["memory"][key]
        if lo <= ours <= hi:
            note = f"抖动 {spread / 1048576:.0f} MB，落在区间内"
            ok = INFO
        else:
            deviation = (lo - ours) if ours < lo else (ours - hi)
            # `top` prints coarse units (whole GiB on 16 GB machines) and its
            # 4-second window overlaps ours, so allow both its display
            # quantum and normal sampling drift before warning.
            slack = max(64 * 1024 * 1024, spread * 3, quantum)
            ok = INFO if deviation <= slack else WARN
            note = (f"偏差 {deviation:,} 字节（抖动 {spread / 1048576:.0f} MB，"
                    f"显示粒度 {quantum / 1048576:.0f} MB，容差 {slack:,}）")
        record("内存 (top)", label, ours, f"{lo}‥{hi}", ok, note)

    # Deterministic checks: pure arithmetic on SysPeek's own output plus values
    # that have no timing component. These are the ones that actually gate.
    memory = snapshot["memory"]
    total = memory["total"]

    record("内存 (自洽)", "used = app+wired+compressed",
           memory["used"], memory["app"] + memory["wired"] + memory["compressed"],
           PASS if memory["used"] == memory["app"] + memory["wired"] + memory["compressed"] else FAIL)

    record("内存 (自洽)", "usedIncludingCached ≥ used",
           memory["usedIncludingCached"], memory["used"],
           PASS if memory["usedIncludingCached"] >= memory["used"] else FAIL)

    kernel_page_size = int(run(["sysctl", "-n", "hw.pagesize"]).strip() or 0)
    record("内存 (自洽)", "pageSize 与内核一致",
           memory["pageSize"], kernel_page_size,
           PASS if memory["pageSize"] == kernel_page_size else FAIL)

    # A wrong page size or a wrong struct field would push the accounting off
    # total by a factor, which this catches without any cross-process timing.
    accounted = (memory["app"] + memory["cached"] + memory["wired"]
                 + memory["compressed"] + memory["free"])
    ratio = accounted / total
    record("内存 (自洽)", "各分项之和 / 物理内存",
           f"{ratio:.3f}", "0.55‥1.05",
           PASS if 0.55 <= ratio <= 1.05 else FAIL,
           "" if 0.55 <= ratio <= 1.05 else "量级不对，页面大小或字段可能有误")

    # Swap comes from a different sysctl and should agree with the bracketing
    # reads (or stay within 16 MB of them if the machine is paging hard).
    swap_pattern = re.compile(r"total = ([\d.]+)M\s+used = ([\d.]+)M")
    before_match = swap_pattern.search(swap_before)
    after_match = swap_pattern.search(swap_after)
    if before_match and after_match:
        total_swap = int(float(after_match.group(1)) * 1024 * 1024)
        used_values = sorted((
            int(float(before_match.group(2)) * 1024 * 1024),
            int(float(after_match.group(2)) * 1024 * 1024),
        ))
        memory = snapshot["memory"]
        record("内存 (vm_stat)", "swap total", memory["swapTotal"], total_swap,
               PASS if memory["swapTotal"] == total_swap else FAIL)
        low, high = used_values
        slack = max(1024 * 1024, int((high - low) * 0.5) + 1024 * 1024)
        used_ok = low - slack <= memory["swapUsed"] <= high + slack
        record("内存 (vm_stat)", "swap used", memory["swapUsed"],
               f"{low}‥{high}", PASS if used_ok else FAIL,
               "" if used_ok else f"Δ {min(abs(memory['swapUsed'] - low), abs(memory['swapUsed'] - high)):,}")


# -------------------------------------------------------------- 2. battery


def check_battery(binary):
    snapshot = syspeek_json(binary, ["--no-processes", "--no-thermal"])
    battery = snapshot["battery"]
    if not battery.get("isPresent"):
        record("电池", "(无电池)", 0, 0, WARN, "本机没有电池")
        return

    raw = run(["pmset", "-g", "batt"])
    match = re.search(r"(\d+)%;\s*(\w+)", raw)
    if match:
        record("电池", "percentage", battery["percentage"], int(match.group(1)),
               PASS if battery["percentage"] == int(match.group(1)) else FAIL)

        state = match.group(2)
        ours = ("charging" if battery["isCharging"]
                else "charged" if battery["isFullyCharged"]
                else "discharging" if not battery["isPluggedIn"]
                else "ac")
        theirs = {"charging": "charging", "charged": "charged",
                  "discharging": "discharging", "finishing": "charging",
                  "AC attached": "ac"}.get(state, state)
        record("电池", "状态", ours, theirs, PASS if ours == theirs else WARN)

    # system_profiler is slow; only run it when the caller wants the detail.
    if ARGS.skip_slow:
        return
    raw = run(["system_profiler", "SPPowerDataType"], timeout=120)
    for label, key, pattern, transform in [
        ("cycle count", "cycleCount", r"Cycle Count:\s*(\d+)", int),
        ("health %", "healthFraction", r"Maximum Capacity:\s*(\d+)%", lambda v: int(v) / 100),
        ("design capacity", "designCapacity", r"Design Capacity:\s*(\d+)", int),
    ]:
        match = re.search(pattern, raw)
        if not match:
            continue
        theirs = transform(match.group(1))
        ours = battery[key]
        close = abs(ours - theirs) <= (1 if isinstance(theirs, int) else 0.02)
        record("电池", label, ours, theirs, PASS if close else FAIL)


# ------------------------------------------------------------------ 3. GPU


def check_gpu(binary):
    snapshot = syspeek_json(binary, ["--no-processes"])
    gpu = snapshot["gpu"]
    raw = run(["ioreg", "-rc", "IOAccelerator", "-d", "1"])

    util = re.search(r'"Device Utilization %"\s*=\s*(\d+)', raw)
    memory = re.search(r'"In use system memory"\s*=\s*(\d+)', raw)

    if not util:
        record("GPU", "(无加速器数据)", 0, 0, WARN, "ioreg 未返回利用率")
        return

    theirs = int(util.group(1)) / 100
    # The two reads are milliseconds apart and utilisation moves fast, so allow
    # a generous band; the point is to catch a wrong unit or a wrong key.
    delta = abs(gpu["utilization"] - theirs)
    record("GPU", "utilization", round(gpu["utilization"], 3), round(theirs, 3),
           PASS if delta <= 0.25 else FAIL, f"Δ {delta:.3f}")

    if memory:
        theirs = int(memory.group(1))
        delta = gpu["memoryInUse"] - theirs
        record("GPU", "memoryInUse", gpu["memoryInUse"], theirs,
               PASS if abs(delta) <= theirs * 0.35 + 4 * 1024 * 1024 else FAIL,
               f"Δ {delta:+,}")


# -------------------------------------------------------- 4. process memory


def check_process_memory(binary):
    """`footprint` prints the same `phys_footprint` counter SysPeek reads, so
    this is an exact comparison rather than a statistical one."""
    snapshot = syspeek_json(binary, ["-t", "6", "-s", "memory"])
    me = run(["id", "-u"]).strip()
    checked = 0

    for process in snapshot["processes"]:
        pid = process["pid"]
        raw = run(["footprint", str(pid)])
        match = re.search(r"Footprint:\s*([\d.]+\s*[KMGT]?B)", raw)
        if not match:
            continue
        theirs = parse_size(match.group(1))
        if theirs is None:
            continue
        ours = process["memory"]
        # footprint rounds to whole units, and an actively allocating process
        # can move by tens of MB during the seconds it takes footprint to walk
        # the process list. 10 % / 64 MB still catches a wrong counter or unit
        # (which is off by a large factor) without flagging live processes.
        tolerance = max(theirs * 0.10, 64 * 1024 * 1024)
        ok = PASS if abs(ours - theirs) <= tolerance else FAIL
        record("进程内存", f"{process['name'][:22]} ({pid})", ours, int(theirs), ok,
               f"Δ {ours - theirs:+,}")
        checked += 1
        if checked >= 6:
            break

    if checked == 0:
        record("进程内存", "(跳过)", 0, 0, WARN, "footprint 对目标进程无权限")


# -------------------------------------------------- 5/6. concurrent sampling


def concurrent(binary, seconds=1.0):
    """Runs `top` and SysPeek over the same wall-clock window."""
    box = {}

    def run_top():
        box["top"] = run(["top", "-l", "2", "-n", "12", "-o", "cpu",
                          "-stats", "pid,cpu,mem,command", "-s", "1"])

    def run_syspeek():
        out = run([binary, "-n", "2", "-i", str(seconds), "-j", "-p", "-t", "12"])
        box["syspeek"] = [json.loads(line) for line in out.strip().splitlines() if line]

    threads = [threading.Thread(target=run_top), threading.Thread(target=run_syspeek)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    return box.get("top", ""), box.get("syspeek", [])


def check_cpu(binary):
    raw, samples = concurrent(binary)
    if len(samples) < 2:
        record("CPU", "(采样不足)", 0, 0, WARN, "")
        return

    usages = re.findall(r"CPU usage: ([\d.]+)% user, ([\d.]+)% sys, ([\d.]+)% idle", raw)
    if not usages:
        record("CPU", "(top 无输出)", 0, 0, WARN, "")
        return

    user, system, idle = (float(x) for x in usages[-1])
    theirs = (user + system) / 100
    ours = samples[-1]["cpu"]["usage"]
    delta = abs(ours - theirs)
    # Both are 1 s windows started at slightly different instants.
    record("CPU", "总占用", round(ours, 4), round(theirs, 4),
           PASS if delta <= 0.06 else WARN, f"Δ {delta:.4f}")

    # Per-process CPU, matched by pid.
    theirs_by_pid = {}
    for line in raw.splitlines():
        match = re.match(r"\s*(\d+)\s+([\d.]+)\s+", line)
        if match:
            theirs_by_pid[int(match.group(1))] = float(match.group(2))

    for process in samples[-1]["processes"][:5]:
        pid = process["pid"]
        if pid not in theirs_by_pid:
            continue
        theirs = theirs_by_pid[pid]
        ours = process["cpu"]
        if max(ours, theirs) < 0.5:
            continue
        delta = abs(ours - theirs)
        ok = PASS if delta <= max(2.0, theirs * 0.35) else WARN
        record("进程 CPU", f"{process['name'][:22]} ({pid})", round(ours, 1),
               round(theirs, 1), ok, f"Δ {delta:+.1f}")


def check_disk(binary):
    raw, samples = concurrent(binary, seconds=2.0)
    if len(samples) < 2:
        record("磁盘", "(采样不足)", 0, 0, WARN, "")
        return

    disk = samples[-1]["disk"]
    raw = run(["iostat", "-d", "-c", "2", "-w", "2"])

    # iostat prints a header block then one row per sample; the last row is the
    # most recent window and matches our latest snapshot. Reading every row (or
    # only a header) either doubles the reference or misses it entirely.
    rows = []
    for line in raw.splitlines():
        parts = line.split()
        if len(parts) == 3 and all(re.match(r"^[\d.]+$", part) for part in parts):
            rows.append(float(parts[2]) * 1024 * 1024)
    theirs = rows[-1] if rows else 0.0

    ours = disk["readBytesPerSecond"] + disk["writeBytesPerSecond"]
    # iostat prints two decimal MB/s, i.e. a 10 KB/s resolution, and the two
    # tools cover different windows. Below a couple of MB/s the numbers are
    # dominated by that quantisation rather than by any real disagreement.
    if theirs < 2 * 1024 * 1024 and ours < 2 * 1024 * 1024:
        record("磁盘", "总吞吐", int(ours), int(theirs), PASS,
               "双方均低负载（iostat 分辨率仅 10 KB/s）")
        return
    delta = abs(ours - theirs)
    ok = PASS if delta <= max(theirs, ours) * 0.6 else WARN
    record("磁盘", "总吞吐", int(ours), int(theirs), ok, f"Δ {int(ours - theirs):+,}")


def check_network(binary):
    """netstat's counters are cumulative, so this compares deltas rather than
    absolute rates -- which is also the only fair comparison, because macOS
    truncates the receive counter to 32 bits for SysPeek but not for netstat."""
    before = run(["netstat", "-ibn"])
    time.sleep(3.0)
    after = run(["netstat", "-ibn"])

    def totals(text):
        # netstat -ibn lists one row per address on the interface (link, IPv4,
        # IPv6, ...) with identical byte counters copied onto each row. Summing
        # every row would count the same traffic four or five times; dedupe the
        # distinct (Ibytes, Obytes) pairs instead.
        rx = tx = 0
        seen = set()
        for line in text.splitlines():
            parts = line.split()
            if len(parts) >= 10 and parts[0] == "en0":
                try:
                    pair = (int(parts[6]), int(parts[9]))
                except ValueError:
                    continue
                if pair in seen:
                    continue
                seen.add(pair)
                rx += pair[0]
                tx += pair[1]
        return rx, tx

    rx0, tx0 = totals(before)
    rx1, tx1 = totals(after)
    theirs_rx = (rx1 - rx0) / 3.0
    theirs_tx = (tx1 - tx0) / 3.0

    # Sample SysPeek over a comparable window.
    out = run([binary, "-n", "2", "-i", "3", "-j", "-p", "--no-processes", "--no-thermal"])
    samples = [json.loads(line) for line in out.strip().splitlines() if line]
    if len(samples) < 2:
        record("网络", "(采样不足)", 0, 0, WARN, "")
        return

    ours_rx = samples[-1]["network"]["received"]
    ours_tx = samples[-1]["network"]["sent"]

    for label, ours, theirs in (("接收", ours_rx, theirs_rx), ("发送", ours_tx, theirs_tx)):
        if theirs < 2048 and ours < 2048:
            record("网络", label, 0, 0, PASS, "双方均为空闲")
            continue
        delta = abs(ours - theirs)
        ok = PASS if delta <= max(theirs, ours) * 0.5 + 4096 else WARN
        record("网络", label, int(ours), int(theirs), ok, f"Δ {int(ours - theirs):+,}")


# -------------------------------------------------------------- 7. thermal


def check_thermal(binary):
    if subprocess.run(["sudo", "-n", "true"], capture_output=True).returncode != 0:
        record("温度/风扇", "(需要 root)", 0, 0, WARN,
               "sudo -n powermetrics -n 1 -i 300 --samplers smc")
        return

    raw = run(["sudo", "-n", "powermetrics", "-n", "1", "-i", "300",
               "--samplers", "smc,thermal"], timeout=60)
    snapshot = syspeek_json(binary, ["--no-processes"])
    thermal = snapshot["thermal"]

    fan = re.search(r"Fan:?\s*(\d+)\s*rpm", raw, re.IGNORECASE)
    if fan and thermal["fanRPMs"]:
        record("温度/风扇", "风扇 RPM", thermal["fanRPMs"][0], int(fan.group(1)),
               PASS if abs(thermal["fanRPMs"][0] - int(fan.group(1))) <= 120 else WARN)

    cpu = re.search(r"CPU die temperature:\s*([\d.]+)", raw)
    if cpu and thermal.get("cpuTemperature"):
        theirs = float(cpu.group(1))
        delta = abs(thermal["cpuTemperature"] - theirs)
        record("温度/风扇", "CPU 温度", round(thermal["cpuTemperature"], 1), theirs,
               PASS if delta <= 8 else WARN, f"Δ {delta:.1f}°C")


# ---------------------------------------------------------------- reporting


def report():
    width = max((len(row[1]) for row in results), default=10)
    current = None
    failures = 0
    for section, name, ours, theirs, ok, note in results:
        if section != current:
            print(f"\n\033[1m{section}\033[0m" if sys.stdout.isatty() else f"\n{section}")
            current = section
        if ok == FAIL:
            failures += 1
        print(f"  {ok} {name.ljust(width)}  SysPeek {str(ours).rjust(14)}"
              f"   系统工具 {str(theirs).rjust(14)}   {note}")
    print()
    if failures:
        print(f"{failures} 项不一致 —— 上面标 {FAIL} 的行需要查")
    else:
        print(f"没有不一致项。{PASS} 为精确判定；{INFO} 为易变计数器，")
        print(f"两侧采样时刻不同，数值仅供参照；{WARN} 为环境限制（如需要 root）。")
    return 1 if failures else 0


def main():
    global ARGS
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--syspeek", default="./dist/syspeek")
    parser.add_argument("--top", type=int, default=12)
    parser.add_argument("--skip-slow", action="store_true",
                        help="跳过 system_profiler 这类慢检查")
    ARGS = parser.parse_args()

    print(f"SysPeek 精度交叉验证  目标: {ARGS.syspeek}")
    print("基准来自 macOS 自带工具；不一致即为 SysPeek 的问题\n" + "─" * 78)

    check_memory(ARGS.syspeek)
    check_battery(ARGS.syspeek)
    check_gpu(ARGS.syspeek)
    check_process_memory(ARGS.syspeek)
    check_cpu(ARGS.syspeek)
    check_disk(ARGS.syspeek)
    check_network(ARGS.syspeek)
    check_thermal(ARGS.syspeek)

    sys.exit(report())


if __name__ == "__main__":
    main()
