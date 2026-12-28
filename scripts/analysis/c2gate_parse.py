#!/usr/bin/env python3
"""C2' v2 gate (GATE-A/GATE-B) arm parser.

输入: soak 输出目录 (timeseries.csv + 可选 ss_samples.log)。
输出: JSON 指标 —
  total_mean/median, min_stream_mean/min_overall (Mbps, 去掉前 warmup_trim_s 秒),
  active_frac, cwnd_steps (cwnd 环比 >=+20% 阶跃次数), steps_per_hour,
  pacing_osc (pacing_rate 环比 >=+20% 次数), sample ticks。

用法: python3 c2gate_parse.py <soak_out_dir> [--warmup-trim 120]
"""
import csv
import json
import re
import statistics
import sys
from collections import defaultdict
from pathlib import Path

CWND_STEP_RATIO = 1.20  # 环比 >= +20% 记一次阶跃 (CRUISE→UP 代理)


def parse_timeseries(path, trim_s):
    rows = []
    with open(path, newline="") as f:
        for r in csv.DictReader(f):
            rows.append((int(r["epoch"]), float(r["total_mbps"]), float(r["min_mbps"]),
                         int(r["active_streams"])))
    if not rows:
        return {}
    t0 = rows[0][0]
    kept = [r for r in rows if r[0] - t0 >= trim_s]
    if not kept:
        kept = rows
    totals = [r[1] for r in kept]
    mins = [r[2] for r in kept]
    active = [r[3] for r in kept]
    return {
        "ticks": len(rows), "ticks_used": len(kept),
        "span_s": rows[-1][0] - rows[0][0],
        "total_mean_mbps": round(statistics.mean(totals), 2),
        "total_median_mbps": round(statistics.median(totals), 2),
        "min_stream_mean_mbps": round(statistics.mean(mins), 2),
        "min_stream_overall_mbps": round(min(mins), 2),
        "active_frac": round(sum(1 for a in active if a > 0) / len(active), 3),
    }


# ss -tin: 头行 ESTAB ... local:port peer:port, 随后缩进 info 行含 cwnd:N pacing_rate X
HDR = re.compile(r"ESTAB\s+\S+\s+\S+\s+(\S+):(\d+)\s+(\S+):(\d+)")
CW = re.compile(r"\bcwnd:(\d+)")
PR = re.compile(r"\bpacing_rate ([0-9.]+)([KMGT]?)")


def parse_ss_log(path):
    conns = defaultdict(list)  # (stream_port, peer) -> [(epoch, cwnd, pacing_bps)]
    epoch = None
    cur = None
    unit = {"": 1.0, "K": 1e3, "M": 1e6, "G": 1e9, "T": 1e12}
    with open(path) as f:
        for line in f:
            m = HDR.search(line)
            if m:
                cur = (m.group(2), m.group(3))
                continue
            if line.startswith("==="):
                epoch = int(re.search(r"epoch=(\d+)", line).group(1))
                continue
            if cur is None or epoch is None:
                continue
            cw = CW.search(line)
            pr = PR.search(line)
            if cw:
                conns[cur].append((epoch, int(cw.group(1)),
                                   float(pr.group(1)) * unit[pr.group(2)] if pr else None))
    steps = osc = 0
    for series in conns.values():
        for a, b in zip(series, series[1:]):
            if b[1] >= a[1] * CWND_STEP_RATIO:
                steps += 1
            if a[2] and b[2] and b[2] >= a[2] * CWND_STEP_RATIO:
                osc += 1
    span = max((s[-1][0] for s in conns.values()), default=0) - \
        min((s[0][0] for s in conns.values()), default=0)
    return {
        "conns": len(conns),
        "cwnd_steps": steps,
        "pacing_osc": osc,
        "steps_per_hour": round(steps * 3600 / span, 1) if span > 0 else None,
    }


def main():
    out_dir = Path(sys.argv[1])
    trim_s = 120
    if "--warmup-trim" in sys.argv:
        trim_s = int(sys.argv[sys.argv.index("--warmup-trim") + 1])
    res = {"dir": str(out_dir)}
    ts = out_dir / "timeseries.csv"
    if ts.exists():
        res.update(parse_timeseries(ts, trim_s))
    else:
        res["error"] = "timeseries.csv missing"
    ss = out_dir / "ss_samples.log"
    if ss.exists():
        res.update(parse_ss_log(ss))
        res["ss_log"] = True
    else:
        res["ss_log"] = False
    print(json.dumps(res, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
