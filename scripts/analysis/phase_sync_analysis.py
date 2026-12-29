#!/usr/bin/env python3
"""V4 相位同步与强流探测↔弱流 collapse 对齐分析 (docs/prereg-phase-sync.md 冻结口径).

输入: soak 输出目录 (ss_samples.log + streams/stream-*.jsonl + perflow.json + flow_meta.txt)
输出: stdout markdown (报告/核对用) + 可选 --json <path> 机器可读。

指标 (冻结定义见 docs/prereg-phase-sync.md §1):
  UP      = pacing_gain ∈ [1.2, 2.0)      (probeUP 探测相)
  STARTUP = pacing_gain ≥ 2.0
  PSI_state = Σ_t C(k_t,2) / Σ_t C(n_t,2)  ÷  mean_{i<j}(q_i·q_j)   (tick 尺度瞬时重合)
  PSI_start = 观测 UP 起点 ±1 tick 重合数 / Σ_{i≠j} N_i·λ_j·2τ     (泊松起点重合)
  collapse↔UP 对齐: 弱流 collapse 窗口 ±τ 内有其它流 UP tick = 邻接; 恢复期内有其它流 UP = 打断
采样限制: ss 快照 ~30-34s 粒度, 无法分辨 w=1×min_rtt≈150ms 亚秒对齐 (tracepoint 未来项)。
"""
import json
import re
import statistics
import sys
from pathlib import Path

UP_LO, UP_HI = 1.2, 2.0
STARTUP_MIN = 2.0
STEADY_SKIP_S = 120.0
PSI_SYNC_THRESHOLD = 1.5
D30_THRESHOLD = 0.30
MIN_COLLAPSE_SAMPLES = 3
RECOVERY_RATIO = 0.80

HDR_RE = re.compile(r"^=== epoch=(\d+) ===")
SOCK_RE = re.compile(r"^\s*\d+\s+\d+\s+127\.0\.0\.1:\d+\s+127\.0\.0\.1:(\d+)")
GAIN_RE = re.compile(r"pacing_gain:([0-9.]+)")
BW_RE = re.compile(r"bbr:\(bw:([0-9.]+)bps")
DR_RE = re.compile(r"delivery_rate ([0-9.]+)bps")
MRTT_RE = re.compile(r"minrtt:([0-9.]+)")
CWND_RE = re.compile(r"\bcwnd:([0-9.]+)")
ACKED_RE = re.compile(r"bytes_acked:([0-9.]+)")
APP_LIM_RE = re.compile(r"\bapp_limited\b")


def classify(gain):
    if gain is None:
        return None
    if gain >= STARTUP_MIN:
        return "STARTUP"
    if gain >= UP_LO:
        return "UP"
    if gain < 1.0:
        return "DOWN"
    return "CRUISE"


def parse_ss(ss_path):
    """返回 (epochs, flows) — flows[idx][epoch] = rec(dict), idx = 1..N (port-5201)。"""
    epochs = []
    flows = {}
    cur_epoch = None
    cur_socks = None
    sock = None
    for line in ss_path.read_text(encoding="utf-8", errors="replace").splitlines():
        m = HDR_RE.match(line)
        if m:
            cur_epoch = int(m.group(1))
            cur_socks = {}
            epochs.append((cur_epoch, cur_socks))
            continue
        if cur_socks is None:
            continue
        m = SOCK_RE.match(line)
        if m:
            sock = int(m.group(1))
            continue
        if line.startswith("\t") and sock is not None:
            def num(rx):
                mm = rx.search(line)
                return float(mm.group(1)) if mm else None
            rec = {
                "pacing_gain": num(GAIN_RE),
                "bw": num(BW_RE),
                "delivery_rate": num(DR_RE),
                "minrtt": num(MRTT_RE),
                "cwnd": num(CWND_RE),
                "bytes_acked": num(ACKED_RE) or 0.0,
                "app_limited": bool(APP_LIM_RE.search(line)),
            }
            cur_socks.setdefault(sock, []).append(rec)
            sock = None
    for ep, socks in epochs:
        for port, recs in socks.items():
            data = max(recs, key=lambda r: r["bytes_acked"])
            flow = port - 5201
            if flow >= 1:
                flows.setdefault(flow, {})[ep] = data
    return [ep for ep, _ in epochs], flows


def phase_of(rec):
    return classify(rec.get("pacing_gain")) if rec else None


def tick_dt(epochs):
    diffs = [epochs[i + 1] - epochs[i] for i in range(len(epochs) - 1) if epochs[i + 1] > epochs[i]]
    return float(statistics.median(diffs)) if diffs else 30.0


def steady_start(flows):
    return {f: min(by_ep) + STEADY_SKIP_S for f, by_ep in flows.items() if by_ep}


def compute_psi(epochs, flows, dt):
    """冻结口径 PSI_state / PSI_start + 逐流相位统计。"""
    st = steady_start(flows)
    order = sorted(flows)
    # --- PSI_state: pair-tick 瞬时重合 ---
    obs_pairs = 0.0
    tot_pairs = 0.0
    steady_ticks = {f: 0 for f in order}
    up_ticks = {f: 0 for f in order}
    for ep in epochs:
        active = [f for f in order if ep in flows[f] and ep >= st[f]]
        if len(active) < 2:
            continue
        k = 0
        for f in active:
            steady_ticks[f] += 1
            if phase_of(flows[f][ep]) == "UP":
                up_ticks[f] += 1
                k += 1
        obs_pairs += k * (k - 1) / 2.0
        tot_pairs += len(active) * (len(active) - 1) / 2.0
    q = {f: (up_ticks[f] / steady_ticks[f] if steady_ticks[f] else 0.0) for f in order}
    obs_rate = obs_pairs / tot_pairs if tot_pairs else None
    exp_pairs = [(q[a], q[b]) for i, a in enumerate(order) for b in order[i + 1:]]
    exp_rate = statistics.mean(p * r for p, r in exp_pairs) if exp_pairs else None
    psi_state = (obs_rate / exp_rate) if (obs_rate is not None and exp_rate) else None

    # --- PSI_start: UP 起点 ±1 tick 重合 vs 泊松期望 ---
    starts = {}
    span = {}
    for f in order:
        eps = sorted(ep for ep in flows[f] if ep >= st[f])
        ev = []
        for i, ep in enumerate(eps):
            if phase_of(flows[f][ep]) != "UP":
                continue
            prev = flows[f].get(epochs[epochs.index(ep) - 1]) if epochs.index(ep) > 0 else None
            if prev is not None and phase_of(prev) == "UP":
                continue
            if prev is None and i == 0:
                continue  # 边界首 tick 无前态, 不算起点
            ev.append(ep)
        starts[f] = ev
        span[f] = (eps[-1] - eps[0]) if len(eps) >= 2 else 0
    lam = {f: (len(starts[f]) / span[f] if span[f] else 0.0) for f in order}
    obs_c = 0.0
    exp_c = 0.0
    for i, a in enumerate(order):
        for b in order[i + 1:]:
            for (x, y) in ((a, b), (b, a)):
                if not starts[x] or lam[y] <= 0:
                    continue
                for t in starts[x]:
                    obs_c += 1.0 if any(abs(t - u) <= dt for u in starts[y]) else 0.0
                exp_c += len(starts[x]) * lam[y] * 2 * dt
    psi_start = (obs_c / exp_c) if exp_c > 0 else None

    per_flow = {}
    for f in order:
        eps = sorted(flows[f])
        cnt = {"UP": 0, "STARTUP": 0, "DOWN": 0, "CRUISE": 0}
        app = 0
        bws = []
        for ep in eps:
            rec = flows[f][ep]
            ph = phase_of(rec)
            if ph:
                cnt[ph] += 1
            if rec.get("app_limited"):
                app += 1
            if rec.get("bw"):
                bws.append(rec["bw"] / 1e6)
        n = len(eps) or 1
        per_flow[f] = {
            "ticks": len(eps), "first_epoch": eps[0], "last_epoch": eps[-1],
            **{k.lower(): v for k, v in cnt.items()},
            "up_duty": round(cnt["UP"] / n, 3),
            "app_limited_duty": round(app / n, 3),
            "bw_median_mbps": round(statistics.median(bws), 1) if bws else None,
            "up_start_epochs": sorted(starts[f]),
        }
    return {
        "tick_dt_s": round(dt, 1),
        "psi_state": round(psi_state, 3) if psi_state is not None else None,
        "psi_state_obs_pair_rate": round(obs_rate, 4) if obs_rate is not None else None,
        "psi_state_exp_pair_rate": round(exp_rate, 4) if exp_rate is not None else None,
        "psi_start": round(psi_start, 3) if psi_start is not None else None,
        "psi_start_obs": obs_c, "psi_start_exp": round(exp_c, 2),
        "q_up": {f: round(q[f], 3) for f in order},
        "pair_coincident_ticks": round(obs_pairs, 1), "pair_total_ticks": round(tot_pairs, 1),
        "per_flow": per_flow,
    }


def permutation_p(epochs, flows, observed_psi, n_perm=2000, seed=42):
    """独立置换检验: 各流 UP 标记在其稳态 tick 内独立打乱 → PSI_state 零分布单侧 p 值。"""
    import random
    rng = random.Random(seed)
    st = steady_start(flows)
    order = sorted(flows)
    flow_ticks = {f: [ep for ep in epochs if ep in flows[f] and ep >= st[f]] for f in order}
    up = {f: [1 if phase_of(flows[f][ep]) == "UP" else 0 for ep in flow_ticks[f]] for f in order}
    pos = {f: {ep: i for i, ep in enumerate(flow_ticks[f])} for f in order}

    def psi_from(upmap):
        obs = tot = 0.0
        for ep in epochs:
            active = [f for f in order if ep in pos[f]]
            if len(active) < 2:
                continue
            k = sum(upmap[f][pos[f][ep]] for f in active)
            obs += k * (k - 1) / 2.0
            tot += len(active) * (len(active) - 1) / 2.0
        q = {f: (sum(upmap[f]) / len(upmap[f]) if upmap[f] else 0.0) for f in order}
        pairs = [q[a] * q[b] for i, a in enumerate(order) for b in order[i + 1:]]
        exp = statistics.mean(pairs)
        return (obs / tot) / exp if (tot and exp > 0) else None

    null = [psi_from({f: rng.sample(up[f], len(up[f])) for f in order}) for _ in range(n_perm)]
    null = [v for v in null if v is not None]
    if observed_psi is None or not null:
        return None
    ge = sum(1 for v in null if v >= observed_psi)
    return {"p_one_sided": round(ge / len(null), 4), "null_mean": round(statistics.mean(null), 3),
            "null_p95": round(sorted(null)[int(len(null) * 0.95)], 3), "n_perm": len(null)}


def load_stream_series(stream_path):
    recs = []
    for line in stream_path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            o = json.loads(line)
            d = float(o.get("e", 0)) - float(o.get("s", 0))
            if d > 0:
                recs.append((float(o["ts"]), d, float(o["bps"]) / 1e6))
        except (json.JSONDecodeError, KeyError, ValueError, TypeError):
            continue
    recs.sort()
    return recs


def collapse_events(recs, rref):
    """与 perflow_analysis.series_stats 完全一致的 collapse 事件提取。"""
    if not recs:
        return []
    below = [(ts, d) for ts, d, r in recs if r < D30_THRESHOLD * rref]
    runs, cur, prev_end = [], [], None
    for ts, d in below:
        if prev_end is not None and ts - prev_end > max(2 * 1.0, 5):
            if cur:
                runs.append(cur)
            cur = []
        cur.append((ts, d))
        prev_end = ts + d
    if cur:
        runs.append(cur)
    runs = [r for r in runs if len(r) >= MIN_COLLAPSE_SAMPLES]
    out = []
    for r in runs:
        start = r[0][0]
        end = r[-1][0] + r[-1][1]
        post = [(ts, rt) for ts, d, rt in recs if ts >= end]
        rec = next(((ts, rt) for ts, rt in post if rt >= RECOVERY_RATIO * rref), None)
        out.append({
            "start_abs": start, "end_abs": end, "dur_s": round(end - start, 1),
            "recover_abs": rec[0] if rec else None,
            "recover_s": round(rec[0] - end, 1) if rec else None,
            "recovered": rec is not None,
        })
    return out


def analyze_collapse_align(out_dir, epochs, flows, psi, weak_set=None):
    pf = out_dir / "perflow.json"
    if not pf.exists():
        return None
    rref = json.loads(pf.read_text(encoding="utf-8"))["r_ref_acc_mbps"]
    dt = psi["tick_dt_s"]
    order = sorted(flows)
    q = psi["q_up"]
    events = []
    for f in order:
        sf = out_dir / "streams" / f"stream-{f}.jsonl"
        if not sf.exists():
            continue
        recs = load_stream_series(sf)
        if not recs:
            continue
        t0 = recs[0][0]
        for ev in collapse_events(recs, rref):
            win = [ep for ep in epochs if ev["start_abs"] - dt <= ep <= ev["end_abs"] + dt]
            others_up = []
            others_startup = []
            for ep in win:
                for j in order:
                    if j == f or ep not in flows[j]:
                        continue
                    ph = phase_of(flows[j][ep])
                    if ph == "UP":
                        others_up.append((j, round(ep - ev["start_abs"], 1)))
                    elif ph == "STARTUP":
                        others_startup.append((j, round(ep - ev["start_abs"], 1)))
            interrupted = False
            if ev["recover_abs"] is not None:
                for ep in epochs:
                    if ev["end_abs"] < ep <= ev["recover_abs"]:
                        if any(j != f and phase_of(flows[j].get(ep)) == "UP" for j in order):
                            interrupted = True
                            break
            # 独立基线: 窗口覆盖 tick 数 k 内至少一个其它流 UP 的概率
            k = max(1, int(round((ev["end_abs"] - ev["start_abs"] + 2 * dt) / dt)) + 1)
            qs = [q.get(str(j), q.get(j, 0.0)) for j in order if j != f]
            p_none = 1.0
            for v in qs:
                p_none *= (1.0 - v)
            p_adj = 1.0 - p_none ** k
            events.append({
                "flow": f,
                "is_weak": (f in weak_set) if weak_set else None,
                "steady": (ev["start_abs"] - t0) >= STEADY_SKIP_S,
                "start_rel_s": round(ev["start_abs"] - t0, 1),
                "dur_s": ev["dur_s"],
                "recovered": ev["recovered"], "recover_s": ev["recover_s"],
                "adjacent": len(others_up) > 0,
                "others_up": others_up,
                "others_startup": others_startup,
                "interrupted_in_recovery": interrupted,
                "p_adj_independent": round(p_adj, 3),
            })
    return {"r_ref_acc_mbps": rref, "events": events, "weak_set": sorted(weak_set) if weak_set else None}


def main():
    if len(sys.argv) < 2:
        print("usage: phase_sync_analysis.py <soak-out-dir> [--json <path>] [--weak 7,8]")
        sys.exit(2)
    out_dir = Path(sys.argv[1])
    json_out = None
    weak_set = None
    args = sys.argv[2:]
    if "--json" in args:
        json_out = args[args.index("--json") + 1]
    if "--weak" in args:
        weak_set = {int(x) for x in args[args.index("--weak") + 1].split(",") if x}
    perm_n = int(args[args.index("--perm") + 1]) if "--perm" in args else 0
    epochs, flows = parse_ss(out_dir / "ss_samples.log")
    if not epochs:
        print("FATAL: ss_samples.log 无 tick")
        sys.exit(1)
    dt = tick_dt(epochs)
    psi = compute_psi(epochs, flows, dt)
    perm = permutation_p(epochs, flows, psi["psi_state"], perm_n) if perm_n else None
    align = analyze_collapse_align(out_dir, epochs, flows, psi, weak_set)
    res = {"dir": str(out_dir), "psi": psi, "perm": perm, "collapse_align": align}

    print(f"## 相位同步与 collapse↔probeUP 对齐 — `{out_dir.name}`")
    print()
    print(f"- tick 数 {len(epochs)} (τ={psi['tick_dt_s']}s), 流数 {len(flows)}")
    print(f"- **PSI_state = {psi['psi_state']}** "
          f"(观测 pair-tick 重合率 {psi['psi_state_obs_pair_rate']} vs 独立期望 {psi['psi_state_exp_pair_rate']}; "
          f"{psi['pair_coincident_ticks']}/{psi['pair_total_ticks']} pair-ticks)")
    print(f"- PSI_start = {psi['psi_start']} (观测 {psi['psi_start_obs']} vs 泊松期望 {psi['psi_start_exp']})")
    if perm:
        print(f"- 置换检验(各流稳态 UP 独立打乱 {perm['n_perm']} 次): null 均值 {perm['null_mean']}, "
              f"p95 {perm['null_p95']}, 单侧 p = {perm['p_one_sided']}")
    print(f"- 判读: PSI_state {'≥' if (psi['psi_state'] or 0) >= PSI_SYNC_THRESHOLD else '<'} {PSI_SYNC_THRESHOLD} → "
          f"{'同步签名' if (psi['psi_state'] or 0) >= PSI_SYNC_THRESHOLD else '无同步签名'}")
    print()
    print("| 流 | ticks | UP | STARTUP | DOWN | CRUISE | UP duty | app_lim duty | bw 中位 Mbps |")
    print("|---|---|---|---|---|---|---|---|---|")
    for f, p in psi["per_flow"].items():
        print(f"| stream-{f} | {p['ticks']} | {p['up']} | {p['startup']} | {p['down']} | {p['cruise']} | "
              f"{p['up_duty']} | {p['app_limited_duty']} | {p['bw_median_mbps']} |")
    if align:
        print()
        print(f"### collapse ↔ 其它流 probeUP 对齐 (R_ref_acc={align['r_ref_acc_mbps']} Mbps)")
        if not align["events"]:
            print("- 无 collapse 事件（≥3 连续区间）")
        else:
            print("| 流 | 弱流? | 稳态? | collapse 相对起点 s | dur s | 恢复 s | 邻接 UP | 邻接其它流 UP (流,相对起点s) | 其它流 STARTUP | 恢复期打断 | 独立基线 P_adj |")
            print("|---|---|---|---|---|---|---|---|---|---|---|")
            for ev in align["events"]:
                w = "" if ev["is_weak"] is None else ("是" if ev["is_weak"] else "否")
                print(f"| stream-{ev['flow']} | {w} | {'是' if ev['steady'] else '否'} | {ev['start_rel_s']} | {ev['dur_s']} | "
                      f"{ev['recover_s']} | {'是' if ev['adjacent'] else '否'} | {ev['others_up']} | "
                      f"{ev['others_startup']} | {'是' if ev['interrupted_in_recovery'] else '否'} | {ev['p_adj_independent']} |")
            for label, evs in (("全部", align["events"]),
                               ("稳态(排除首120s)", [e for e in align["events"] if e["steady"]]),
                               ("弱流稳态", [e for e in align["events"] if e["steady"] and e["is_weak"]])):
                if not evs:
                    continue
                adj = sum(1 for e in evs if e["adjacent"])
                exp = statistics.mean(e["p_adj_independent"] for e in evs)
                inter = sum(1 for e in evs if e["interrupted_in_recovery"])
                print(f"- 汇总({label}): n={len(evs)} 邻接 {adj}/{len(evs)} ({adj / len(evs):.2f}), "
                      f"独立期望均值 {exp:.3f}, 观测/期望 {(adj / len(evs) / exp) if exp else 'NA'}, "
                      f"恢复期打断 {inter}/{len(evs)}")
    if json_out:
        Path(json_out).write_text(json.dumps(res, ensure_ascii=False, indent=1), encoding="utf-8")


if __name__ == "__main__":
    main()
