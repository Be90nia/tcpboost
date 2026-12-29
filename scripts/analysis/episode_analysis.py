#!/usr/bin/env python3
"""H2′ episode 分析器 (M4 复查 §5.1, docs/prereg-h2prime-episode.md 冻结判据).

输入: soak 输出目录 (probe_events.jsonl 事件级 tracepoint / streams/*.jsonl iperf -i 0.2~0.5 /
tbf_steps.log 容量阶跃时刻表 + trace_marker 绝对时锚).
输出: stdout markdown + <目录>/episodes.json。

episode 语义 (冻结): 每次降速 T0 (tbf_steps.log rate 下降项):
  baseline_i = 流 i 在 [T0-120, T0) 的 iperf 均速;
  episode start = T0 后首个 R_i < 0.7·baseline;  end = start 后首个 R_i >= 0.9·baseline
  (窗尾 = 下一 T0 或数据尾, 未恢复标记 censored); 恢复窗 = [start, end]。

判定 (a) 恢复窗 probe-UP 密度 / 匹配对照窗密度: 中位 ≥2 且 episode 重采样 bootstrap 95%CI 下界 >1;
(b) 逐 episode 密度 vs 恢复时长 Spearman ρ>0 单侧 p<0.05 (辅证);
(c) ≥3 轮 ≥2 同向 (轮向 = 该轮中位比 ≥2)。

已知口径限制 (prereg 冻结): tracepoint 无端口/ino 字段, sk↔流精确映射不可得 →
密度分子含全部客户端 Top-N sk (含自身流; 两侧对称, 方向无偏幅度轻度稀释);
客户端 sk = 事件计数 Top-N 聚类 (服务器 app-limited socket 低频, sanity 报告双簇分离)。
时轴: trace 单调钟 ↔ iperf epoch 对齐用 trace_marker 内锚 (TBF_STEP 行, 精确);
无 marker 时退回 probe_events.cat 首行近似并在 JSON 标注 degraded_anchor。
"""
import json
import random
import statistics
import sys
from pathlib import Path

BASELINE_WIN_S = 120.0     # 阶跃前基线窗
COLLAPSE_RATIO = 0.70      # episode start 阈
RECOVER_RATIO = 0.90       # episode end 阈
TOP_N_SKS = 8              # 客户端流 sk 聚类数
N_RANDOM_CONTROLS = 10     # 每 episode 随机对照窗数
BOOTSTRAP_N = 10000
DEGRADE_S = 60.0           # 降速时长 (tbf_steps 语义 400→200→400)


def load_steps(p):
    """tbf_steps.log → [(T0_epoch, rate_mbit)] 按 epoch 升序 (含 schedule 首行)."""
    steps = []
    for line in p.read_text().splitlines():
        parts = line.split()
        if len(parts) >= 3 and "tbf_rate=" in line:
            steps.append((float(parts[0]), float(line.split("tbf_rate=")[1].split("mbit")[0])))
    return sorted(steps)


def time_anchor(raw_lines, steps):
    """trace 单调钟 → 绝对 epoch 偏移: trace_marker 内锚 (TBF_STEP 行 epoch 字段) 优先."""
    offs = []
    for line in raw_lines:
        if "TBF_STEP" in line:
            parts = line.split()
            if "TBF_STEP" in parts:
                i = parts.index("TBF_STEP")
                try:
                    epoch = float(parts[i + 2])                      # TBF_STEP <rate> <epoch>
                    ts = float(parts[i - 2].rstrip(":"))             # i-1=tracing_mark_write:, i-2=ts:
                    offs.append(epoch - ts)
                except (ValueError, IndexError):
                    pass
    degraded = False
    if offs:
        off = statistics.median(offs)
    else:
        # 退回: 事件首行 ts 视作 run 开始 (采集启动与首事件同秒级) — 精度降级, 标注
        m = [ln for ln in raw_lines if ("tcpboost_probe_" in ln or "tcpb_" in ln)]
        off = 0.0
        degraded = True
        if m:
            first = m[0].split()
            for tok in first:
                try:
                    off = float(tok) % 1  # 占位, 无法恢复绝对时轴
                    break
                except ValueError:
                    continue
            off = 0.0
    return off, degraded, len(offs)


def load_events(out_dir, steps):
    raw = (out_dir / "probe_events.raw").read_text(errors="replace").splitlines()
    off, degraded, n_anchor = time_anchor(raw, steps)
    ups = []
    for line in (out_dir / "probe_events.jsonl").read_text().splitlines():
        try:
            o = json.loads(line)
        except json.JSONDecodeError:
            continue
        if o.get("event") == "up" and o.get("ts"):
            ups.append((float(o["ts"]) + off, o.get("sk", "")))
    ups.sort()
    return ups, degraded, n_anchor


def load_flow_rates(out_dir):
    """每流 [(ts, dur, mbps)] — iperf -i 0.2~0.5 区间."""
    flows = {}
    for f in sorted((out_dir / "streams").glob("stream-*.jsonl")):
        recs = []
        for line in f.read_text().splitlines():
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                o = json.loads(line)
                d = float(o.get("e", 0)) - float(o.get("s", 0))
                if d > 0 and o.get("bps"):
                    recs.append((float(o["ts"]), d, float(o["bps"]) / 1e6))
            except (json.JSONDecodeError, KeyError, ValueError, TypeError):
                pass
        recs.sort()
        if recs:
            flows[f.stem] = recs
    return flows


def rate_at(recs, t0, t1):
    """[t0,t1) 加权均速 Mbps; 空窗 None."""
    num = den = 0.0
    for ts, d, r in recs:
        if ts + d <= t0 or ts >= t1:
            continue
        num += r * d
        den += d
    return num / den if den > 0 else None


def episodes_for_run(out_dir):
    steps = load_steps(out_dir / "tbf_steps.log")
    downs = [t for t, r in steps if r < 400]  # 降速 T0
    ups, degraded, n_anchor = load_events(out_dir, steps)
    flows = load_flow_rates(out_dir)
    data_start = min((recs[0][0] for recs in flows.values()), default=0.0)
    data_end = max((recs[-1][0] + recs[-1][1] for recs in flows.values()), default=0.0)
    eps = []
    sk_counts = {}
    for ts, sk in ups:
        sk_counts[sk] = sk_counts.get(sk, 0) + 1
    client_sks = [k for k, _ in sorted(sk_counts.items(), key=lambda kv: -kv[1])[:TOP_N_SKS]]
    client_set = set(client_sks)
    guard = [(t - 10, t + DEGRADE_S + 190) for t in downs]
    for t0 in downs:
        for name, recs in sorted(flows.items()):
            baseline = rate_at(recs, t0 - BASELINE_WIN_S, t0)
            if baseline is None or baseline <= 0:
                continue
            start = end = None
            for ts, d, r in recs:
                if ts < t0:
                    continue
                if start is None and r < COLLAPSE_RATIO * baseline:
                    start = ts
                elif start is not None and ts >= start and r >= RECOVER_RATIO * baseline:
                    end = ts
                    break
            if start is None:
                continue
            nxt = min([t for t in downs if t > t0], default=data_end)
            censored = end is None
            end = end if end is not None else min(nxt, data_end)
            tau = end - start
            # 分子: 恢复窗 [start,end) 内全部 Top-N 客户端 sk 的 UP 事件 (口径限制见文件头)
            # 对照: pre-T0 等长窗 + N 个随机窗 (排除所有 episode 邻域 ±10s), 各自全 sk 密度
            win_up = sum(1 for ts, sk in ups if sk in client_set and start <= ts < end)
            dur = max(tau, 0.5)
            dens = win_up / dur
            pre_t0 = sum(1 for ts, sk in ups
                         if sk in client_set and start - dur <= ts < start) / dur
            rnd = []
            for _ in range(N_RANDOM_CONTROLS):
                s = random.uniform(data_start, max(data_start + 1, data_end - dur))
                if any(s < g1 + dur and s + dur > g0 for g0, g1 in guard):
                    continue
                rnd.append(sum(1 for ts, sk in ups
                               if sk in client_set and s <= ts < s + dur) / dur)
            ctrl = statistics.median([pre_t0] + rnd) if (rnd or pre_t0 is not None) else None
            ratio = dens / ctrl if (ctrl and ctrl > 0) else None
            eps.append({"flow": name, "t0": t0, "baseline": round(baseline, 2),
                        "start": start, "end": end, "tau_s": round(tau, 2),
                        "censored": censored, "up_events": win_up, "density": round(dens, 3),
                        "control": round(ctrl, 3) if ctrl else None,
                        "ratio": round(ratio, 3) if ratio else None})
    return eps, ups, degraded, n_anchor


def spearman_rho(xs, ys):
    def rank(v):
        order = sorted(range(len(v)), key=lambda i: v[i])
        r = [0.0] * len(v)
        i = 0
        while i < len(order):
            j = i
            while j + 1 < len(order) and v[order[j + 1]] == v[order[i]]:
                j += 1
            avg = (i + j) / 2 + 1
            for k in range(i, j + 1):
                r[order[k]] = avg
            i = j + 1
        return r
    if len(xs) < 3:
        return None, None
    rx, ry = rank(xs), rank(ys)
    n = len(xs)
    d2 = sum((a - b) ** 2 for a, b in zip(rx, ry))
    rho = 1 - 6 * d2 / (n * (n * n - 1))
    # 精确置换 (单侧 ρ>0): 5000 次 y 标签打乱
    rng = random.Random(20261230)
    cnt = 0
    for _ in range(5000):
        ys2 = ys[:]
        rng.shuffle(ys2)
        d2p = sum((a - b) ** 2 for a, b in zip(rx, rank(ys2)))
        if 1 - 6 * d2p / (n * (n * n - 1)) >= rho:
            cnt += 1
    return rho, cnt / 5000


def main():
    out_dir = Path(sys.argv[1])
    eps, ups, degraded, n_anchor = episodes_for_run(out_dir)
    if not eps:
        print("H2′ episode: 无 episode (检查 tbf_steps.log 与 iperf 采样)")
        return
    ratios = [e["ratio"] for e in eps if e["ratio"] is not None]
    taus = [e["tau_s"] for e in eps if e["ratio"] is not None]
    med_ratio = statistics.median(ratios) if ratios else None
    rng = random.Random(20261230)
    boots = []
    for _ in range(BOOTSTRAP_N):
        s = [rng.choice(ratios) for _ in ratios]
        boots.append(statistics.median(s))
    boots.sort()
    ci_lo, ci_hi = boots[int(BOOTSTRAP_N * 0.025)], boots[min(BOOTSTRAP_N - 1, int(BOOTSTRAP_N * 0.975))]
    rho, p = spearman_rho(taus, ratios)
    res = {"episodes": len(eps), "censored": sum(1 for e in eps if e["censored"]),
           "median_ratio": med_ratio, "ci95": [ci_lo, ci_hi],
           "spearman_rho": rho, "spearman_p_one_sided": p,
           "a_criterion": bool(med_ratio and med_ratio >= 2 and ci_lo > 1),
           "anchor_degraded": degraded, "anchors": n_anchor, "detail": eps}
    (out_dir / "episodes.json").write_text(json.dumps(res, ensure_ascii=False, indent=1))
    print(f"- trace 时锚: {'DEGRADED (无 trace_marker 内锚 — 判定降级)' if degraded else f'OK ({n_anchor} 锚)'}"
          f", 事件 {len(ups)} UP, episodes {len(eps)} (censored {res['censored']})")
    print(f"- (a) 恢复窗/对照窗 UP 密度比: 中位 {med_ratio}, bootstrap95% CI [{ci_lo:.2f}, {ci_hi:.2f}]"
          f" → {'过阈 (≥2 且 CI 下界>1)' if res['a_criterion'] else '未过阈'}")
    if rho is not None:
        print(f"- (b) 密度 vs 恢复时长 Spearman ρ={rho:.3f} (单侧 p={p:.3f}) → {'辅证成立' if (rho > 0 and p < 0.05) else '辅证不成立'}")
    for e in eps:
        print(f"  {e['flow']}@T0={e['t0']:.0f}: baseline={e['baseline']} τ={e['tau_s']}s"
              f"{' (未恢复)' if e['censored'] else ''} up={e['up_events']} ratio={e['ratio']}")


if __name__ == "__main__":
    main()
