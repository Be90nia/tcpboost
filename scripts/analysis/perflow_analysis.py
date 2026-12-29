#!/usr/bin/env python3
"""per-flow 时序分析器 (V3, issue #1 执行序第 3 步 / §判定指标预注册).

输入: soak 输出目录 (streams/stream-*.jsonl 逐流时序 + flow_meta.txt)。
输出: stdout markdown (被 soak_analyze.sh 合流) + <目录>/perflow.json (机器可读)。

指标 (docs/prereg-car-d30-thresholds.md 冻结):
  CAR_i = Σ max(0, R_ref − R_i(t))·dt / (R_ref · T)          (欠服务积分比, per-flow)
  D30_i  = duration(R_i(t) < 0.30·R_ref) / T                  (深欠服务时间占比)
  collapse = 连续 ≥MIN_COLLAPSE_SAMPLES 个采样 R_i < 0.30·R_ref
  恢复 = collapse 后 R_i 回到 ≥0.8·R_ref; 再塌 = 恢复后 60s 内再次 collapse
  公平: 份额 share_i = R_i/ΣR, Jain = (ΣR)²/(n·ΣR²) 逐 tick 均值, min 份额, max starvation

R_ref_acc: 预注册冻结值 (--rref, Mbps) 或本 run 稳态中位数 (provisional S0, record-only —
不得用于 A/B 判定; A/B 判定必须用 S0 vanilla 臂独立冻结值, M3 纪律: 与 guard srv_base 互不引用)。

时序格式: V3 JSON 行 {"ts":..,"s":..,"e":..,"bps":..} (iperf3 逐流区间, 权威口径);
兼容 legacy 裸数值行 (按采样间隔 SAMPLE_INTERVAL 对齐, 仅旧产物回放用)。
"""
import json
import statistics
import sys
from pathlib import Path

# ---- 预注册常量 (docs/prereg-car-d30-thresholds.md 冻结, 不得调参凑结论) ----
D30_THRESHOLD = 0.30          # 深欠服务阈值 (R < 0.30·R_ref)
MIN_COLLAPSE_SAMPLES = 3      # 连续 ≥3 个采样才算 collapse (过滤单 tick 抖动)
RECOVERY_RATIO = 0.80         # 恢复判定: R 回到 ≥0.8·R_ref
RECOLLAPSE_WINDOW_S = 60.0    # 再塌观测窗: 恢复后 60s 内再塌计一次
STEADY_SKIP_S = 120.0         # 稳态窗口: 跳过首 120s (慢启动/启动瞬态)
VALID_COVERAGE_MIN = 0.50     # 有效采样覆盖率 <50% → flow 结果标 insufficient


def load_flow(f):
    """返回 [(ts, dur_s, bps)] — ts=绝对 epoch 秒, dur=区间秒, bps=区间均速 bits/s."""
    recs = []
    legacy = []
    for line in f.read_text().splitlines():
        line = line.strip()
        if not line or line == "0":
            continue
        if line.startswith("{"):
            try:
                o = json.loads(line)
                recs.append((float(o["ts"]), float(o.get("e", 0)) - float(o.get("s", 0)),
                             float(o["bps"])))
            except (json.JSONDecodeError, KeyError, ValueError, TypeError):
                pass  # iperf3 null 字段/畸形行跳过 (run 52451457394 实锤: bps null → TypeError)
        else:
            try:
                legacy.append(float(line))
            except ValueError:
                pass
    return recs, legacy


def series_stats(recs, rref, dur_hint):
    """per-flow 指标; recs = [(ts, dur, bps)] 按时间升序."""
    if not recs:
        return None
    pts = [(ts, d, b / 1e6) for ts, d, b in recs if d > 0]  # Mbps
    if not pts:
        return None
    t_end = pts[-1][0] + pts[-1][1]
    t_start = pts[0][0]
    span = t_end - t_start
    steady = [(ts, d, r) for ts, d, r in pts if ts - t_start >= STEADY_SKIP_S] or pts
    total = sum(d for _, d, _ in pts)
    mean_r = sum(r * d for _, d, r in pts) / total
    car = sum(max(0.0, rref - r) * d for _, d, r in steady) / (rref * span)
    # F4 (M4): D30/collapse/恢复 与 CAR 同套稳态窗 (prereg §2 稳态窗口径 — 旧版用全程 pts
    # 含启动瞬态, V3 实测 D30 虚高 ~2x / collapse 4→2)。分母 span 维持全程 (F18 分母口径已登记,
    # 本修复不动它); coverage 也维持全程口径 (prereg §5)
    below = [(ts, d) for ts, d, r in steady if r < D30_THRESHOLD * rref]
    d30 = sum(d for _, d in below) / span
    # collapse 连续段 (相邻区间时间连续性: 间隔 ≤ dur_hint×2 视为连续)
    runs, cur = [], []
    prev_end = None
    for ts, d in below:
        if prev_end is not None and ts - prev_end > max(dur_hint * 2, 5):
            if cur:
                runs.append(cur)
            cur = []
        cur.append((ts, d))
        prev_end = ts + d
    if cur:
        runs.append(cur)
    runs = [r for r in runs if len(r) >= MIN_COLLAPSE_SAMPLES]
    longest = max((sum(d for _, d in r) for r in runs), default=0.0)
    # 恢复/再塌
    recoveries, recollapses, rec_times = 0, 0, []
    for r in runs:
        end = r[-1][0] + r[-1][1]
        post = [(ts, d, rt) for ts, d, rt in steady if ts >= end]
        rec = next(((ts, rt) for ts, d, rt in post if rt >= RECOVERY_RATIO * rref), None)
        if rec is None:
            continue
        recoveries += 1
        rec_times.append(rec[0] - end)
        if any(ts <= rec[0] + RECOLLAPSE_WINDOW_S and rt < D30_THRESHOLD * rref
               for ts, d, rt in post if ts > rec[0]):
            recollapses += 1
    return {
        "samples": len(pts), "span_s": round(span, 1),
        "mean_mbps": round(mean_r, 2),
        "car": round(car, 4),
        "d30": round(d30, 4),
        "collapse_count": len(runs),
        "longest_collapse_s": round(longest, 1),
        "recoveries": recoveries,
        "recollapse": recollapses,
        "rec_time_p50_s": round(statistics.median(rec_times), 1) if rec_times else None,
        "coverage": round(total / span, 3) if span > 0 else 0,
    }


def main():
    out_dir = Path(sys.argv[1])
    rref = None
    if "--rref" in sys.argv:
        rref = float(sys.argv[sys.argv.index("--rref") + 1])
    streams = {}
    legacy_all = False
    sdir = out_dir / "streams"
    for f in sorted(sdir.glob("stream-*.jsonl")):
        recs, legacy = load_flow(f)
        if recs:
            streams[f.stem] = recs
        elif legacy:
            streams[f.stem] = None
            legacy_all = True
    if not streams:
        print("Per-flow 分析: 无 stream 数据")
        return
    n = len(streams)
    if any(v is None for v in streams.values()):
        print(f"Per-flow 分析: {sum(1 for v in streams.values() if v is None)} 流为 legacy 格式, "
              "无法秒级对齐 — CAR/D30 需要 V3 JSON 时序 (重跑采集)")
    # R_ref_acc (provisional S0: 各流稳态窗 [剔除首 120s] 区间速率中位数 → 再取流间中位数; Mbps 单位)
    prov = False
    if rref is None:
        means = []
        for recs in streams.values():
            if not recs:
                continue
            pts = [(ts, b / 1e6) for ts, d, b in recs if d > 0]
            if not pts:
                continue
            t0 = pts[0][0]
            steady = [r for ts, r in pts if ts - t0 >= STEADY_SKIP_S] or [r for _, r in pts]
            means.append(statistics.median(steady))
        steady_m = statistics.median(means) if means else 0
        rref = round(steady_m, 2)
        prov = True
    # 每流
    per = {}
    for k in sorted(streams):
        if streams[k] is None:
            continue
        st = series_stats(streams[k], rref, 1.0)
        if st:
            per[k] = st
    # 公平 (逐区间对齐到秒桶的份额)
    agg = {}
    for k, recs in streams.items():
        if recs is None:
            continue
        for ts, d, b in recs:
            if d <= 0:
                continue
            sec = int(ts)
            agg.setdefault(sec, {})[k] = agg.setdefault(sec, {}).get(k, 0.0) + b * d
    shares, jains, min_shares = [], [], []
    for sec in sorted(agg):
        d = {k: v for k, v in agg[sec].items() if v > 0}
        if len(d) < 2:
            continue
        tot = sum(d.values())
        sh = {k: v / tot for k, v in d.items()}
        shares.append(sh)
        min_shares.append(min(sh.values()))
        vals = list(d.values())
        jains.append(sum(vals) ** 2 / (len(vals) * sum(v * v for v in vals)))
    # F7 (M4/prereg §5): coverage<50% 的流从 mean/worst 聚合剔除 (旧版只标注不剔除)
    valid = {k: p for k, p in per.items() if p["coverage"] >= VALID_COVERAGE_MIN}
    excluded = sorted(k for k in per if k not in valid)
    res = {
        "r_ref_acc_mbps": rref, "r_ref_provisional": prov,
        "flows": n, "flows_valid": len(valid),
        "flows_excluded_coverage": excluded,
        "per_flow": per,
        "jain_mean": round(statistics.mean(jains), 4) if jains else None,
        "jain_min": round(min(jains), 4) if jains else None,
        "min_share_mean": round(statistics.mean(min_shares), 4) if min_shares else None,
        "min_share_p05": round(sorted(min_shares)[max(0, int(len(min_shares) * 0.05))], 4)
                         if min_shares else None,
        "car_mean": round(statistics.mean([p["car"] for p in valid.values()]), 4) if valid else None,
        "car_worst": round(max([p["car"] for p in valid.values()]), 4) if valid else None,
        "d30_mean": round(statistics.mean([p["d30"] for p in valid.values()]), 4) if valid else None,
        "d30_worst": round(max([p["d30"] for p in valid.values()]), 4) if valid else None,
    }
    Path(out_dir / "perflow.json").write_text(json.dumps(res, ensure_ascii=False, indent=1))
    print(f"- R_ref_acc = {rref} Mbps ({'provisional S0 本 run 稳态中位数 — record-only' if prov else '预注册冻结值'})")
    print(f"- 流数 {n}, CAR 均值 {res['car_mean']} / 最差 {res['car_worst']}, "
          f"D30 均值 {res['d30_mean']} / 最差 {res['d30_worst']}")
    for k, p in sorted(per.items()):
        insuff = " [coverage<50%, 结果降权]" if p["coverage"] < VALID_COVERAGE_MIN else ""
        print(f"  {k}: mean={p['mean_mbps']}Mbps CAR={p['car']} D30={p['d30']} "
              f"collapse={p['collapse_count']}({p['longest_collapse_s']}s) "
              f"恢复={p['recoveries']} 再塌={p['recollapse']}{insuff}")
    if excluded:
        print(f"- [F7] coverage<50% 剔除出 mean/worst 聚合: {', '.join(excluded)}")
    print(f"- 公平: Jain 均值 {res['jain_mean']} / 最差 {res['jain_min']}, "
          f"min 份额均值 {res['min_share_mean']}, p05 {res['min_share_p05']}")
    if legacy_all or any(v is None for v in streams.values()):
        print("- [warn] 部分/全部流为 legacy 格式, 未纳入秒级分析")


if __name__ == "__main__":
    main()
