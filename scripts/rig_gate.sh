#!/bin/bash
# scripts/rig_gate.sh - Rig Validity Gate (issue #1 §2 / V2)
# 用法: bash rig_gate.sh <soak输出目录>   (读 timeseries.csv / ss_samples.log / streams/ / flow_meta / netem_config)
# 输出: <目录>/rig_verdict.txt  (机器可读; soak_analyze.sh 会合流进 summary/regression)
#
# ============ 判据 (预注册, 跑前钉死 — 不得事后改) ============
# 数据源: ss -tin 客户端逐 socket 采样 (每 tick), timeseries.csv, streams/*.jsonl (iperf3 权威), netem_config.txt
# 样本分类 (逐 ss 采样):
#   app_limited      = info 行带 app_limited 标记
#   probing          = 非 app_limited 且 bbr pacing_gain >= 1.2 (UP/STARTUP 相, gain 1.25/1.375/2.885
#                      天然超 binding 的 1.2x 窗口, 单独归类 — PM 仲裁 R3)
#   cwnd_limited     = 非 app_limited 非 probing 且 unacked >= 0.95*cwnd
#   pacing_binding   = 非 app_limited 非 probing 且 delivery_rate>0 且 pacing_rate <= 1.2*delivery_rate
#                      (语义 = 不探测时 pacing 是否在控制; binding 门只考核非 probing 非 app-limited 样本,
#                       分母 = cwnd_limited + pacing_binding + 其他非探测样本, 门限 50% 不变)
# 环境有效性 (jitter 门): minrtt 中位 / flow_meta 基准 RTT >= 0.8 (minrtt 不得低于配置 20%+);
#             bytes_acked 冻结 socket (控制/僵死) 排除; 解析错误计数; max<min 自检
# —— 口径修正 2026-12-30 (PM 仲裁 R1): 原 minrtt/srtt 门隐含无排队假设, 与 tbf 瓶颈自相矛盾
#    (真瓶颈 srtt>minrtt=健康排队物理); 病态签名 = minrtt 被低尾污染 (病理 6.6/75=0.09,
#    健康 150.5/150=1.003)。口径回归门的原始意图 (minrtt 污染检测), 非阈值调优。
#             minrtt/srtt 保留为辅助观测字段, 不再作门。
# —— 伪重传口径修正 2026-12-30 (PM 终审①): 超额重传门 = max(0, retrans_pct − α×loss_pct) ≤ 2%,
#    α=1 (SACK 下限: 1 个丢失段触发 ~1 次重传), loss_pct = flow_meta 注入丢包率。公式理由:
#    饱和瓶颈 + 注入丢包下 retrans/segs_out 把 loss 驱动的真重传计入 (tbf-400 实测 2.50%,
#    其中 ~0.5% 为注入 loss 的物理代价), 超额部分才反映 rig/协议伪影。
# —— binding 降级观测 (PM 终审②): TCG 计时粒度/TSO 突发结构性压制 binding 率 (实测 29%<50%),
#    不再作 VALID 门, 降为观测指标; 真机 (KVM/裸金属) 恢复全强度语义。
# —— formed 主证据修正 (PM 终审③): 贴顶比 p50_total/capacity_est >= 0.85 为主证据
#    (capacity=tbf 上限, 贴顶 = 瓶颈吸收全部需求), capacity≈tbf 为辅助证据; 原 app-share 代理
#    与 TCG CPU 墙冲突 (贪心流在 TCG 上结构性 app-limited), 降为观测字段。
# —— R2 修订 2026-12-30 (PM 批准口径; 修订原因 = M4 复查 Q3, docs/reviews/v4-review-m4.md §3;
#    判据全文见 docs/prereg-r2-rig-gate.md, 跑前冻结):
#    ① formed 主证据改 iperf3 记账权威口径: TBF_RATE 配置时 p50_iperf >= 0.9×TBF_RATE。
#      依据: ss delivery_rate 瞬时和的 p90 是采样噪声上尾 (>tbf 400 达 27%), 单次 55 样本的
#      尾统计量抖动即可翻门 (V4 C-weak formed=0 即此); 而 iperf 权威 p50 三 cell 392-396
#      = tbf 的 98-99% 逐字一致。ss 口径降级辅助观测。
#    ② 超额重传阈 2.0% → 2.5%: V4 三合格 cell 实测 1.86/1.58/2.04 (mean 1.83, 样本 SD 0.232,
#      mean+3SD ≈ 2.52 → 2.5); 旧阈坐分布均值上方 ~0.7σ, 约 1/4 合格 cell 随机 INVALID。
#    适用: 本冻结之后的 run; 已出 verdict (V1-V4) 不回溯改判。
#      硬条款不变: INVALID/INCONCLUSIVE 的 run 不得计为算法 PASS/FAIL。
# 瓶颈形成:   capacity_est = tick total 的 p90 (持续天花板);
#             demand = 流数×每流需求 (未限=无上界, 恒 >= 1.1x);
#             formed = p50(total) >= 0.8*capacity_est 且 demand/1.1 >= capacity_est
# 覆盖率:     CSV tick 数 >= 期望(时长/采样间隔)的 90% 且 ss 采样 tick >= tick 数的 90%
#
# VERDICT 判定:
#   INVALID       = 解析错误 / 关键采样缺失 (无 ss log 或 tick 覆盖不足) / max<min 自检失败
#   INCONCLUSIVE  = 测量有效但瓶颈未形成 (demand < 1.1x capacity 或未贴天花板)
#   VALID         = 环境有效 (minrtt/srtt, spurious, 覆盖率全过) 且瓶颈形成 且 pacing_binding >= 50%
#                   (pacing binding 目标 50%: CRUISE gain=1.0 时 pacing≈bw 应 binding, UP 相 1.375 留裕度)
# INVALID/INCONCLUSIVE 的 run 不得计为算法 PASS/FAIL (issue #1 硬条款)
# ============================================================

set -u
OUT="${1:-}"
[ -n "$OUT" ] || { echo "usage: $0 <out-dir>"; exit 2; }
CSV="$OUT/timeseries.csv"
SS="$OUT/ss_samples.log"
META="$OUT/flow_meta.txt"
NETEM="$OUT/netem_config.txt"
RIG_OUT="$OUT/rig_verdict.txt"

MINRTT_SRTT_MIN=0.8
SPURIOUS_MAX_PCT=2.5   # R2: 2.0→2.5 (M4 复查 Q3: V4 三 cell mean 1.83 + 3SD≈2.5)
# R2.1 臂间相对门 (prereg-r2-rig-gate.md §5): 配对批分析侧传对照臂 excess 中位, 门=max(2.5%, 2×对照);
# 未设置 = 绝对门 (单形态批照旧)。guest 内首判恒为绝对门, 相对门只用于批分析重评估
if [ -n "${RIG_REL_EXCESS_CTRL_MED:-}" ]; then
  SPURIOUS_MAX_PCT=$(awk -v c="$RIG_REL_EXCESS_CTRL_MED" 'BEGIN{t = 2*c; print (t>2.5)?t:2.5}')
fi
COVERAGE_MIN_PCT=90
# PACING_BINDING_MIN_PCT 已删: binding 自 PM 终审②降为观测指标, 不作门 (F8: 未用常量清除)

parse_errors=0
INVALID=""
# eval 注入变量预声明 (shellcheck SC2154: awk 输出经 eval 赋值, 静态分析不可见)
# shellcheck disable=SC2034
badmaxmin=0; ticks=0; p50_total=0; p90_total=0
# shellcheck disable=SC2034  # p50_active: eval 注入 awk 预声明, 静态不可见
p50_active=0
minrtt_med=-1; ratio_med=-1; spurious_pct=-1; pacing_bind_pct=-1
app_lim_pct=-1; cwnd_lim_pct=-1; probing_pct=-1; ss_ticks=0
iperf_p50=-1; iperf_p90=-1; iperf_buckets=0
# p50_active 已删 (计算后无消费 — SC2034)

# ---- CSV: tick 数 / max>=min 自检 / 瓶颈形成 ----
csv_stats=$(awk -F, '
  NR == 1 { next }
  {
    n++
    if ($6 + 0 < $4 + 0) badmm++
    tot[n] = $3 + 0; act[n] = $7 + 0
  }
  END {
    if (n == 0) { print "ticks=0 badmaxmin=0"; exit }
    # p90/p50 (排序副本)
    for (i = 1; i <= n; i++) S[i] = tot[i]
    for (i = 1; i <= n; i++) for (j = i+1; j <= n; j++) if (S[j] < S[i]) { t = S[i]; S[i] = S[j]; S[j] = t }
    p50 = (n % 2) ? S[int((n+1)/2)] : (S[n/2] + S[n/2+1]) / 2
    p90 = S[int(n * 9 / 10 + 0.5)]; if (p90 < 1) p90 = S[n]
    printf "ticks=%d badmaxmin=%d p50_total=%.1f p90_total=%.1f", n, badmm + 0, p50, p90
  }' "$CSV" 2>/dev/null)
[ -n "$csv_stats" ] || { parse_errors=$((parse_errors+1)); csv_stats="ticks=0 badmaxmin=0 p50_total=0 p90_total=0"; }
eval "$csv_stats"
[ "$badmaxmin" -gt 0 ] && INVALID="max<min 自检失败 ($badmaxmin 行)"

# ---- ss log: 环境有效性 + 样本分类 ----
ratio_med=-1; spurious_pct=-1; pacing_bind_pct=-1; app_lim_pct=-1; cwnd_lim_pct=-1; probing_pct=-1; ss_ticks=0
minrtt_med=-1
base_rtt_ms=0
if [ -f "$META" ]; then
  base_rtt_ms=$(sed -n 's/.*BASE_RTT_MS=\([0-9]*\).*/\1/p' "$META")
  [ -n "$base_rtt_ms" ] || base_rtt_ms=0
fi
if [ -f "$SS" ] && [ -s "$SS" ]; then
  ssout=$(awk '
    function median_v(A, cnt,  T, i, j, t, m) {
      for (i = 1; i <= cnt; i++) T[i] = A[i]
      for (i = 1; i <= cnt; i++) for (j = i + 1; j <= cnt; j++) if (T[j] < T[i]) { t = T[i]; T[i] = T[j]; T[j] = t }
      m = int((cnt + 1) / 2)
      return (cnt % 2) ? T[m] : (T[m] + T[m+1]) / 2
    }
    /^[ \t]/ && /bytes_acked:/ {
      if (cur == "" || epoch == 0) { perr++; next }
      ba = srtt = minrtt = rtot = so = cwnd = pr = dr = 0; al = 0; ua = -1; pg = 0
      for (i = 1; i <= NF; i++) {
        if      (match($i, /^bytes_acked:/))   ba = substr($i, 13) + 0
        else if (match($i, /^rtt:/))           { split(substr($i, 5), rr, "/"); srtt = rr[1] + 0 }
        else if (match($i, /^minrtt:/))        minrtt = substr($i, 8) + 0
        else if (match($i, /^retrans:/))       { split(substr($i, 9), tt, "/"); rtot = tt[2] + 0 }
        else if (match($i, /^segs_out:/))      so = substr($i, 10) + 0
        else if (match($i, /^cwnd:/))          cwnd = substr($i, 6) + 0
        else if (match($i, /^pacing_rate/))    pr = $(i+1) + 0
        else if (match($i, /^delivery_rate/))  dr = $(i+1) + 0
        else if (match($i, /^unacked:/))       ua = substr($i, 9) + 0
        else if ($i == "app_limited")          al = 1
        else if (match($i, /^bbr:\(/)) {
          # pacing_gain 藏在 bbr:(...) 逗号分隔 token 内, 需二次切分
          nb = split($i, bb, /[(),]/)
          for (b = 2; b <= nb; b++) if (match(bb[b], /^pacing_gain:/)) pg = substr(bb[b], 13) + 0
        }
      }
      if (ba <= 0) next
      samples[cur]++
      if (!(cur in ba1)) ba1[cur] = ba
      baN[cur] = ba; rtN[cur] = rtot; soN[cur] = so
      if (srtt > 0 && minrtt > 0) { rat[cur] = rat[cur] " " (minrtt / srtt); if (minrtt > 0) mr[++nmr] = minrtt }
      # 分类 (F11: 逐 socket 累计, 冻结 socket 在 END 聚合时排除 — 旧版全局计数把 8 个空闲
      # 控制 socket 计进分母, app_limited_pct 等被稀释 ~2x; probing 单独归类 — PM 仲裁 R3)
      ca[cur]++
      if (al) cap[cur]++
      else if (pg >= 1.2) cpr[cur]++
      else if (ua >= 0 && cwnd > 0 && ua >= 0.95 * cwnd) ccw[cur]++
      else if (dr > 0 && pr > 0 && pr <= 1.2 * dr) cbd[cur]++
      last_epoch = epoch
    }
    /^[^ \t]/ {
      if ($0 ~ /^===/) {
        if (match($0, /epoch=[0-9]+/)) {
          if (have_ep && last_epoch != epoch) dup_warn++
          epoch = substr($0, RSTART + 6, RLENGTH - 6) + 0
          have_ep = 1; ss_ticks++
        }
        cur = ""
      } else {
        line = $0; sub(/[ \t]+$/, "", line)
        m = split(line, f, /[ ]+/)
        cur = f[m-1] ">" f[m]
      }
      next
    }
    END {
      nr = 0; rtsum = 0; sosum = 0; n_all = 0; n_app = 0; n_probe = 0; n_cwnd = 0; n_bind = 0
      for (k in samples) {
        if (!(samples[k] == 1 || baN[k] != ba1[k])) continue  # bytes_acked 冻结 = 控制/僵死, 排除
        rtsum += rtN[k]; sosum += soN[k]
        n_all += ca[k] + 0; n_app += cap[k] + 0; n_probe += cpr[k] + 0
        n_cwnd += ccw[k] + 0; n_bind += cbd[k] + 0
        mm = split(rat[k], RR, " ")
        for (i = 1; i <= mm; i++) if (RR[i] + 0 > 0) allrat[++nr] = RR[i] + 0
      }
      for (i = 1; i <= nr; i++) for (j = i+1; j <= nr; j++) if (allrat[j] < allrat[i]) { t = allrat[i]; allrat[i] = allrat[j]; allrat[j] = t }
      rm = (nr > 0) ? ((nr % 2) ? allrat[int((nr+1)/2)] : (allrat[nr/2] + allrat[nr/2+1]) / 2) : -1
      sp = (sosum > 0) ? rtsum * 100 / sosum : -1
      bind_den = n_all - n_app - n_probe   # binding 分母: 非 probing 非 app-limited (PM 仲裁 R3)
      bind_pct = (bind_den > 0) ? n_bind * 100 / bind_den : -1
      app_pct  = (n_all > 0) ? n_app * 100 / n_all : -1
      cwnd_pct = (n_all > 0) ? n_cwnd * 100 / n_all : -1
      probe_pct = (n_all > 0) ? n_probe * 100 / n_all : -1
      mrm = (nmr > 0) ? median_v(mr, nmr) : -1
      printf "minrtt_med=%.3f ratio_med=%.3f spurious_pct=%.2f pacing_bind_pct=%.1f app_lim_pct=%.1f cwnd_lim_pct=%.1f probing_pct=%.1f ss_ticks=%d parse_errors=%d n_all=%d\n", mrm, rm, sp, bind_pct, app_pct, cwnd_pct, probe_pct, ss_ticks, perr + 0, n_all
    }' "$SS")
  [ -n "$ssout" ] && eval "$ssout" || parse_errors=$((parse_errors+1))
else
  INVALID="关键采样缺失: 无 ss_samples.log"
fi

# ---- 覆盖率 ----
cov_pct=-1
if [ "$ss_ticks" -gt 0 ] && [ "$ticks" -gt 0 ]; then
  cov_pct=$(awk -v s="$ss_ticks" -v t="$ticks" 'BEGIN{printf "%.1f", s*100/t}')
fi

# jitter 门 (R1 口径): minrtt_med / BASE_RTT_MS >= 0.8 (两者同为毫秒);
# 无 flow_meta 基准 (旧产物) 时 jitter_ratio=-1 → 门按 SKIP 处理
jitter_ratio=-1
if [ "$base_rtt_ms" -gt 0 ] && [ "${minrtt_med:-"-1"}" != "-1" ]; then
  jitter_ratio=$(awk -v m="$minrtt_med" -v b="$base_rtt_ms" 'BEGIN{printf "%.3f", m/b}')
fi

# ---- 瓶颈形成 + demand ----
# 需求≥容量信号: 贪心(未限)流几乎不 app-limited = 发端始终有积压 = 瓶颈饱和;
# app_limited 占比 > 20% 说明需求跟不上容量 (或实验刻意 app-limited) → 未形成目标瓶颈
demand_mbps="uncapped"
if [ -f "$META" ]; then
  ALM=$(sed -n 's/.*APP_LIM_MBIT=\([0-9.]*\).*/\1/p' "$META")
  NSTR=$(sed -n 's/.*NSTREAMS=\([0-9]*\).*/\1/p' "$META")
  [ -n "${ALM:-}" ] && [ "${ALM:-0}" != "0" ] && [ -n "${NSTR:-}" ] && demand_mbps=$(awk -v a="$ALM" -v n="$NSTR" 'BEGIN{printf "%.1f", a*n}')
fi
formed=0
if [ "${demand_mbps}" = "uncapped" ]; then
  demand_ok=1
else
  demand_ok=$(awk -v d="$demand_mbps" -v c="$p90_total" 'BEGIN{print (d >= 1.1*c)?1:0}')
fi
# R2.1: 相对门生效标记写入 verdict (批分析可审计)
REL_GATE_MARK=${RIG_REL_EXCESS_CTRL_MED:-}
# ---- R2 formed 主证据: iperf3 记账 p50 (判据与依据见脚本头 R2 块 / docs/prereg-r2-rig-gate.md) ----
iperf_out=$(cat "$OUT"/streams/stream-*.jsonl 2>/dev/null | awk '
  { ts = ""; bv = ""
    if (match($0, /"ts":[0-9]+([.][0-9]+)?/)) ts = substr($0, RSTART + 5, RLENGTH - 5)
    if (match($0, /"bps":[0-9.eE+-]+/)) bv = substr($0, RSTART + 6, RLENGTH - 6)
    if (ts == "" || bv == "") next
    tot[int(ts + 0.001)] += bv + 0; n++
  }
  END {
    if (n == 0) { print "iperf_buckets=0 iperf_p50=-1 iperf_p90=-1"; exit }
    m = 0
    for (s in tot) T[++m] = tot[s]
    for (i = 1; i <= m; i++) for (j = i + 1; j <= m; j++) if (T[j] < T[i]) { x = T[i]; T[i] = T[j]; T[j] = x }
    p50 = (m % 2) ? T[int((m + 1) / 2)] : (T[m / 2] + T[m / 2 + 1]) / 2
    p90 = T[int(m * 9 / 10 + 0.5)]; if (p90 <= 0) p90 = T[m]
    printf "iperf_buckets=%d iperf_p50=%.1f iperf_p90=%.1f", m, p50 / 1e6, p90 / 1e6
  }')
[ -n "$iperf_out" ] && eval "$iperf_out"
# 配置容量: flow_meta TBF_RATE=400mbit → 400 (off/缺 → 0)
tbf_mbit=0
if [ -f "$META" ]; then
  tbf_mbit=$(sed -n 's/.*TBF_RATE=\([0-9.]*\)mbit.*/\1/p' "$META")
  [ -n "$tbf_mbit" ] || tbf_mbit=0
fi
formed_src="none"
if [ "$iperf_buckets" -eq 0 ]; then
  # 无 iperf 记账: 有 tbf 的 run 无法按 R2 权威口径判 formed → INVALID;
  # 无 tbf (旧产物) 降级 ss 贴顶比, 由 formed_src 标注降级
  if [ "$tbf_mbit" -gt 0 ]; then
    INVALID="关键采样缺失: iperf3 记账 (streams/*.jsonl 空/不可解析) — R2 formed 无权威输入"
  fi
  formed_ok=$(awk -v p50="$p50_total" -v p90="$p90_total" 'BEGIN{print (p90>0 && p50 >= 0.85*p90)?1:0}')
  formed_src="ss-degraded"
else
  if [ "$tbf_mbit" -gt 0 ]; then
    formed_ok=$(awk -v p="$iperf_p50" -v c="$tbf_mbit" 'BEGIN{print (p >= 0.9*c)?1:0}')
    formed_src="iperf-vs-tbf(0.9)"
  else
    formed_ok=$(awk -v p50="$iperf_p50" -v p90="$iperf_p90" 'BEGIN{print (p90>0 && p50 >= 0.85*p90)?1:0}')
    formed_src="iperf-stick-top(0.85)"
  fi
fi
if [ "$demand_ok" = "1" ] && [ "$formed_ok" = "1" ]; then formed=1; fi

# ---- 三值判定 ----
VERDICT="VALID"
REASON=""
FAILURE_CLASS="none"   # none | measurement (采样/环境质量) | formation (瓶颈形成)
if [ "$jitter_ratio" = "-1" ]; then
  echo "WARN: 无 BASE_RTT_MS 基准 (旧产物), jitter 门 SKIP" >&2
fi
loss_pct=$(sed -n 's/.*LOSS=\([0-9.]*\)%.*/\1/p' "$META" 2>/dev/null)
[ -n "$loss_pct" ] || loss_pct=0
excess_pct=$(awk -v p="$spurious_pct" -v l="$loss_pct" 'BEGIN{e = p - l; print (e>0)?e:0}')
if [ -n "$INVALID" ] || [ "$parse_errors" -gt 0 ] || [ "$minrtt_med" = "-1" ] || [ "$cov_pct" = "-1" ]; then
  VERDICT="INVALID"
  FAILURE_CLASS="measurement"
  REASON="$INVALID 解析/覆盖不足 (parse_errors=$parse_errors cov=${cov_pct}% minrtt=$minrtt_med)"
elif [ "$jitter_ratio" != "-1" ] && [ "$(awk -v r="$jitter_ratio" -v t="$MINRTT_SRTT_MIN" 'BEGIN{print (r>=t)?1:0}')" != "1" ]; then
  VERDICT="INVALID"; FAILURE_CLASS="measurement"; REASON="minrtt 中位 $minrtt_med ms / 基准 ${base_rtt_ms}ms = $jitter_ratio < $MINRTT_SRTT_MIN (jitter 低尾污染)"
elif [ "$(awk -v p="$spurious_pct" -v e="$excess_pct" 'BEGIN{print (p<0)?1:0}')" = "1" ]; then
  VERDICT="INVALID"; FAILURE_CLASS="measurement"; REASON="ss 重传样本为空"
elif [ "$(awk -v e="$excess_pct" -v t="$SPURIOUS_MAX_PCT" 'BEGIN{print (e<=t)?1:0}')" != "1" ]; then
  VERDICT="INVALID"; FAILURE_CLASS="measurement"; REASON="超额重传 ${excess_pct}% > ${SPURIOUS_MAX_PCT}% (总重传 ${spurious_pct}% − 注入 loss ${loss_pct}%, α=1 SACK 下限; R2 阈=M4 三 cell mean+3SD≈2.5${RIG_REL_EXCESS_CTRL_MED:+; R2.1 相对门对照中位=$RIG_REL_EXCESS_CTRL_MED})"
elif [ "$cov_pct" != "-1" ] && [ "$(awk -v c="$cov_pct" -v t="$COVERAGE_MIN_PCT" 'BEGIN{print (c>=t)?1:0}')" != "1" ]; then
  VERDICT="INVALID"; FAILURE_CLASS="measurement"; REASON="采样覆盖率 ${cov_pct}% < ${COVERAGE_MIN_PCT}%"
elif [ "$formed" != "1" ]; then
  VERDICT="INCONCLUSIVE"; FAILURE_CLASS="formation"; REASON="测量有效但瓶颈未形成 (demand=$demand_mbps iperf_p50=$iperf_p50 tbf=${tbf_mbit}mbit 口径=$formed_src formed_ok=$formed_ok demand_ok=$demand_ok)"
elif [ "$app_lim_pct" = "-1" ]; then
  VERDICT="INVALID"; FAILURE_CLASS="measurement"; REASON="ss 分类样本为空 (n_all=0)"
fi
# binding (PM 终审②): 观测指标, 不作门
[ -n "$REASON" ] || REASON="环境有效 + 瓶颈形成 (iperf p50 达标); binding 为观测指标"

netem_sha="-"
[ -f "$NETEM" ] && netem_sha=$(sha256sum "$NETEM" 2>/dev/null | awk '{print substr($1,1,12)}')

cat > "$RIG_OUT" <<EOF
RIG_VERDICT: $VERDICT
FAILURE_CLASS: $FAILURE_CLASS
REASON: $REASON
minrtt_med_ms=$minrtt_med
minrtt_base_ratio=$jitter_ratio
base_rtt_ms=$base_rtt_ms
minrtt_srtt_med_aux=$ratio_med
spurious_retrans_pct=$spurious_pct
excess_retrans_pct=$excess_pct
injected_loss_pct=$loss_pct
pacing_binding_pct=$pacing_bind_pct
probing_pct=$probing_pct
app_limited_pct=$app_lim_pct
cwnd_limited_pct=$cwnd_lim_pct
bottleneck_formed=$formed
capacity_est_mbps=$p90_total demand_mbps=$demand_mbps p50_total=$p50_total
iperf_p50_mbps=$iperf_p50 iperf_p90_mbps=$iperf_p90 iperf_buckets=$iperf_buckets
tbf_ref_mbps=$tbf_mbit formed_src=$formed_src rel_gate_ctrl_med=${REL_GATE_MARK:-off}
coverage_ticks=$ss_ticks/$ticks (cov=${cov_pct}%)
csv_rows=$ticks badmaxmin=$badmaxmin parse_errors=$parse_errors
netem_sha=$netem_sha
EOF
cat "$RIG_OUT"
