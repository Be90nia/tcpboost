#!/bin/bash
# scripts/soak_analyze.sh - 长跑结果分析器
# 用法: sudo bash soak_analyze.sh <输出目录>
# 输入: <目录>/timeseries.csv + samples.jsonl
# 输出: <目录>/summary.md + regression.md (机器可读 VERDICT)

set -u
OUT="${1:-}"
[ -n "$OUT" ] || { echo "usage: $0 <out-dir>"; exit 2; }
CSV="$OUT/timeseries.csv"
[ -f "$CSV" ] || { echo "FATAL: $CSV 缺失"; exit 1; }

# 阈值
WARN_TOTAL_DROP="${WARN_TOTAL_DROP:-5}"   # %
FAIL_TOTAL_DROP="${FAIL_TOTAL_DROP:-15}"
WARN_P50_DROP="${WARN_P50_DROP:-10}"
FAIL_MIN_DROP="${FAIL_MIN_DROP:-30}"
WARN_ORPHAN_GROW="${WARN_ORPHAN_GROW:-100}"  # 绝对增量
FAIL_PSI_CPU="${FAIL_PSI_CPU:-5}"      # %
WARN_MEM_RISE="${WARN_MEM_RISE:-5}"    # 绝对 % 增量
FAIL_LOAD_RISE="${FAIL_LOAD_RISE:-1.0}"

# ============ 环境门 (fail-fast, M4 审计新增): 先算, 传给主 awk 做 INVALID 覆盖 ============
# 权威口径声明: 退化判定只用 iperf3 服务端逐流记账 (streams/*.jsonl);
# timeseries 的 ss 点采样列在 TCG+netem 下 tick 间摆动 20x (run c2v2a0/aG 实证), 降级为辅助观测
SS_LOG="$OUT/ss_samples.log"
ENV_GATE="SKIP"
MAXMIN_BAD=0
GATE_RATIO=""
GATE_RETRANS=""
if [ -f "$SS_LOG" ]; then
  ENV_GATE="OK"
  MAXMIN_BAD=$(awk -F, 'NR>1 && ($6+0)<($4+0){c++} END{print c+0}' "$CSV")
  EVAL=$(awk '
    /^[^ \t]/ {
      # "=== epoch=N ===" 的 "===" 是三个分隔符, split 下标不稳 — 用 regex 提取 (mawk 安全)
      if ($0 ~ /^===/) {
        if (match($0, /epoch=[0-9]+/)) epoch = substr($0, RSTART + 6, RLENGTH - 6) + 0
        cur = ""; next
      }
      line = $0; sub(/[ \t]+$/, "", line)
      m = split(line, f, /[ ]+/)
      cur = f[m-1] ">" f[m]
      next
    }
    /bytes_acked:/ {
      if (cur == "" || epoch == 0) next
      ba = srtt = minrtt = rtot = so = 0
      for (i = 1; i <= NF; i++) {
        if (match($i, /^bytes_acked:/))   ba = substr($i, 13) + 0
        else if (match($i, /^rtt:/))      { split(substr($i, 5), rr, "/"); srtt = rr[1] + 0 }
        else if (match($i, /^minrtt:/))   minrtt = substr($i, 8) + 0
        else if (match($i, /^retrans:/))  { split(substr($i, 9), tt, "/"); rtot = tt[2] + 0 }
        else if (match($i, /^segs_out:/)) so = substr($i, 10) + 0
      }
      samples[cur]++
      if (!(cur in ba1)) ba1[cur] = ba
      baN[cur] = ba; rtN[cur] = rtot; soN[cur] = so
      if (srtt > 0 && minrtt > 0) rat[cur] = rat[cur] " " (minrtt / srtt)
    }
    END {
      nr = 0; rtsum = 0; sosum = 0
      for (k in samples) {
        if (!(samples[k] == 1 || baN[k] != ba1[k])) continue  # bytes_acked 冻结 = 控制/僵死 socket, 排除
        rtsum += rtN[k]; sosum += soN[k]
        mm = split(rat[k], R, " ")
        for (i = 1; i <= mm; i++) if (R[i] > 0) allrat[++nr] = R[i] + 0
      }
      for (i = 1; i <= nr; i++) for (j = i+1; j <= nr; j++) if (allrat[j] < allrat[i]) { t = allrat[i]; allrat[i] = allrat[j]; allrat[j] = t }
      ratio_med = (nr > 0) ? ((nr % 2) ? allrat[int((nr+1)/2)] : (allrat[nr/2] + allrat[nr/2+1]) / 2) : -1
      retrans_pct = (sosum > 0) ? rtsum * 100 / sosum : -1
      printf "RATIO_MED=%.3f RETRANS_PCT=%.2f\n", ratio_med, retrans_pct
    }
  ' "$SS_LOG")
  GATE_RATIO=$(echo "$EVAL" | sed -n 's/.*RATIO_MED=\([-0-9.]*\).*/\1/p')
  GATE_RETRANS=$(echo "$EVAL" | sed -n 's/.*RETRANS_PCT=\([-0-9.]*\).*/\1/p')
  # 任一门不过 → 环境无效
  if [ "${GATE_RATIO:-0}" = "-1" ] || [ -z "$GATE_RATIO" ]; then
    ENV_GATE="FAIL"   # 无有效 minrtt/srtt 样本 = 采样或环境坏
  elif [ "$(awk -v r="$GATE_RATIO" 'BEGIN{print (r+0>=0.8)?1:0}')" != "1" ]; then
    ENV_GATE="FAIL"
  fi
  if [ -n "$GATE_RETRANS" ] && [ "$(awk -v p="$GATE_RETRANS" 'BEGIN{print (p+0<=2)?1:0}')" != "1" ]; then
    ENV_GATE="FAIL"
  fi
  if [ "$MAXMIN_BAD" -gt 0 ]; then
    ENV_GATE="FAIL"
  fi
fi

# Rig Validity Gate (V2, issue #1 §2): 三值判定 VALID/INVALID/INCONCLUSIVE, 判据钉死在脚本头
RIG_VERDICT="SKIP"
RIG_FAILURE="none"
if [ -f "$(dirname "$0")/rig_gate.sh" ]; then
  bash "$(dirname "$0")/rig_gate.sh" "$OUT" > /dev/null 2>&1
  if [ -f "$OUT/rig_verdict.txt" ]; then
    RIG_VERDICT=$(sed -n 's/^RIG_VERDICT: //p' "$OUT/rig_verdict.txt")
    RIG_FAILURE=$(sed -n 's/^FAILURE_CLASS: //p' "$OUT/rig_verdict.txt")
  fi
fi
# Measurement verdict = 采样/环境质量 (issue #1 三 verdict 之 Measurement)
# 单一权威 = rig_gate FAILURE_CLASS (R1 口径后 rig_gate 独占环境门; 本脚本 ENV_GATE 降级为
# 信息性细节, 避免双口径打架 — run 52451457394 实锤: rig VALID 而 ENV_GATE 按 minrtt/srtt 旧式 FAIL)
MEASUREMENT_VERDICT="SKIP"
if [ "$RIG_FAILURE" = "measurement" ]; then
  MEASUREMENT_VERDICT="INVALID"
elif [ "$RIG_VERDICT" != "SKIP" ]; then
  MEASUREMENT_VERDICT="OK"
fi

awk -F, -v out="$OUT" -v env_gate="$ENV_GATE" -v maxmin_bad="$MAXMIN_BAD" \
    -v gate_ratio="$GATE_RATIO" -v gate_retrans="$GATE_RETRANS" -v rig_verdict="$RIG_VERDICT" \
    -v meas_verdict="$MEASUREMENT_VERDICT" -v rig_failure="$RIG_FAILURE" \
    -v warn_total="$WARN_TOTAL_DROP" -v fail_total="$FAIL_TOTAL_DROP" \
    -v warn_p50="$WARN_P50_DROP" -v fail_min="$FAIL_MIN_DROP" \
    -v warn_orphan="$WARN_ORPHAN_GROW" -v fail_psi="$FAIL_PSI_CPU" \
    -v warn_mem="$WARN_MEM_RISE" -v fail_load="$FAIL_LOAD_RISE" '
function pct(a, b) {  # 变化率 % (b 基线, a 当前)
  if (b == 0) return (a == 0 ? 0 : 999)
  return (a - b) * 100 / b
}
function verdict(pct_drop, warn_thr, fail_thr) {
  if (pct_drop < 0) {
    # 下降
    if (-pct_drop >= fail_thr) return "FAIL"
    if (-pct_drop >= warn_thr) return "WARN"
    return "OK"
  }
  return "OK"  # 上升算 OK (吞吐涨是好)
}
function reg_row(metric, baseline, current, ver, note) {
  delta = current - baseline
  dpct = pct(current, baseline)
  return metric " | baseline=" baseline " current=" current " delta=" delta " dpct=" dpct " | " ver " | " note
}
BEGIN { OFS="|"; }
NR == 1 { next }  # 跳表头
{ data[NR-1] = $0; n++; if (n == 1) start_epoch = $1 }
END {
  if (n < 10) { print "FATAL: 数据点 < 10"; exit 1 }

  # 找首末 30min 区间
  end_epoch = data[n]
  first_30_end = start_epoch + 1800
  last_30_start = end_epoch - 1800

  # CSV 实际布局: 1=epoch 2=wall(字符串) 3=total 4=min 5=p50 6=max 7=active 8=tcp_estab
  # 9=tw 10=inuse 11=orphan 12=conntrack 13=psicpu 14=psimem 15=psiio 16=load1 17=load5
  # 18=load15 19=cpu 20=mem 21=unstick (旧版映射漏了 wall 列, 全部指标偏 1 → regression 垃圾)
  for (i = 1; i <= n; i++) {
    split(data[i], a, ",")
    if (a[1] <= first_30_end) { fn++; for (k=2;k<=NF;k++) first_30[k] += a[k] }
    if (a[1] >= last_30_start) { ln++; for (k=2;k<=NF;k++) last_30[k] += a[k] }
  }
  for (k=2;k<=21;k++) {
    first_30[k] = (fn>0) ? first_30[k]/fn : 0
    last_30[k]  = (ln>0) ? last_30[k]/ln : 0
  }

  issues = 0
  fail_count = 0
  warn_count = 0
  print "metric | baseline (首30min) | current (末30min) | delta | dpct% | verdict | note"
  print "---|---|---|---|---|---|---"

  # total_mbps
  dpct = pct(last_30[3], first_30[3])
  v = verdict(dpct, warn_total+0, fail_total+0)
  print reg_row("total_mbps", first_30[3], last_30[3], v, "")
  if (v == "FAIL") fail_count++; else if (v == "WARN") warn_count++

  # p50_mbps
  dpct = pct(last_30[5], first_30[5])
  v = verdict(dpct, warn_p50+0, 999)
  print reg_row("p50_mbps", first_30[5], last_30[5], v, "")
  if (v == "WARN") warn_count++

  # min_mbps (饿死指标)
  dpct = pct(last_30[4], first_30[4])
  if (dpct < 0 && -dpct >= fail_min) { v = "FAIL" } else if (dpct < 0 && -dpct >= fail_min/2) { v = "WARN" } else { v = "OK" }
  print reg_row("min_mbps", first_30[4], last_30[4], v, "饿死敏感")
  if (v == "FAIL") fail_count++; else if (v == "WARN") warn_count++

  # active streams
  dpct = pct(last_30[7], first_30[7])
  if (dpct < -20) { v = "WARN" } else { v = "OK" }
  print reg_row("active_streams", first_30[7], last_30[7], v, "")
  if (v == "WARN") warn_count++

  # orphan 增长 (泄漏信号)
  delta = last_30[11] - first_30[11]
  if (delta > warn_orphan) { v = "FAIL" } else if (delta > warn_orphan/2) { v = "WARN" } else { v = "OK" }
  print reg_row("tcp_orphan", first_30[11], last_30[11], v, "泄漏/未清理 fd")
  if (v == "FAIL") fail_count++; else if (v == "WARN") warn_count++

  # psi.cpu sustained
  if (last_30[13] >= fail_psi) { v = "FAIL" } else if (last_30[13] >= fail_psi/2) { v = "WARN" } else { v = "OK" }
  print reg_row("psi.cpu_some", first_30[13], last_30[13], v, "持续 CPU 争抢")
  if (v == "FAIL") fail_count++; else if (v == "WARN") warn_count++

  # psi.mem
  if (last_30[14] >= fail_psi*2) { v = "WARN" } else { v = "OK" }
  print reg_row("psi.mem_some", first_30[14], last_30[14], v, "")
  if (v == "WARN") warn_count++

  # psi.io
  if (last_30[15] >= fail_psi*2) { v = "WARN" } else { v = "OK" }
  print reg_row("psi.io_some", first_30[15], last_30[15], v, "")
  if (v == "WARN") warn_count++

  # load1
  delta = last_30[16] - first_30[16]
  if (delta > fail_load) { v = "FAIL" } else if (delta > fail_load/2) { v = "WARN" } else { v = "OK" }
  print reg_row("load1", first_30[16], last_30[16], v, "")
  if (v == "FAIL") fail_count++; else if (v == "WARN") warn_count++

  # mem_pct
  delta = last_30[20] - first_30[20]
  if (delta > warn_mem) { v = "FAIL" } else if (delta > warn_mem/2) { v = "WARN" } else { v = "OK" }
  print reg_row("mem_pct", first_30[20], last_30[20], v, "进程内存压力")
  if (v == "FAIL") fail_count++; else if (v == "WARN") warn_count++

  # verdict 汇总 (局部变量改名 final_v: 与上方 function verdict() 同名会令 gawk 解析报错)
  if (fail_count > 0) final_v = "FAIL"
  else if (warn_count >= 3) final_v = "FAIL"
  else if (warn_count > 0) final_v = "WARN"
  else final_v = "PASS"

  # rig verdict 覆盖: INVALID/INCONCLUSIVE 不得计为算法 PASS/FAIL (issue #1)
  # 旧 ENV_GATE (minrtt/srtt + 总重传) 已被 R1 重基 + rig_gate FAILURE_CLASS 取代 → 只作信息性观测, 不覆盖 verdict
  # (否则 rig VALID 时 ALGORITHM_VERDICT 被旧口径打成 INVALID, 双口径打架 — run 52475716705 实锤)
  if (rig_verdict == "INVALID") final_v = "INVALID"
  else if (rig_verdict == "INCONCLUSIVE" && final_v != "INVALID") final_v = "INCONCLUSIVE"
  # F2 (M4 审计): ≤35min run 的首/末 30min 窗重合 → baseline≡current, delta=0 恒等 PASS 空判
  # (V3/V4 实测 56 tick 全 delta=0)。窗口比较不适用 → SKIP; 退化判定看 perflow CAR/D30 + rig 三值
  dur_sec = end_epoch - start_epoch
  win_ok = (dur_sec >= 2100) ? 1 : 0
  if (!win_ok && final_v != "INVALID" && final_v != "INCONCLUSIVE") {
    final_v = "SKIP"
    printf "\n窗口比较不适用: run 时长 %ds < 2100s — 首/末窗重合, 首末窗回归判定已废 (M4 F2); 退化判定以 perflow CAR/D30 + rig 三值为准\n", dur_sec
  }
  if (env_gate == "FAIL") {
    printf "\nENV_GATE(legacy): FAIL (info only; 权威环境门=rig_gate, 不覆盖 verdict — M4 F16 改名防误读) (旧判据 minrtt/srtt 中位=%s <0.8 或 伪重传=%s%% >2%% 或 max<min %d 行)\n", gate_ratio, gate_retrans, maxmin_bad
  } else if (env_gate == "SKIP") {
    printf "\nENV_GATE(legacy): SKIP (无 ss_samples.log, 旧 run 环境门不适用)\n"
  } else {
    printf "\nENV_GATE(legacy): OK\n"
  }

  printf "\nFAIL=%d WARN=%d\n", fail_count, warn_count
  # issue #1 三 verdict 并列: Rig (瓶颈形成) / Measurement (采样质量) / Algorithm (控制效果)
  alg_v = final_v
  if (rig_verdict != "VALID" || meas_verdict != "OK") alg_v = "SKIP"
  if (!win_ok) alg_v = "SKIP"
  if (rig_verdict == "INVALID") rig_out = "INVALID"
  else if (rig_verdict == "INCONCLUSIVE") rig_out = "INCONCLUSIVE"
  else if (rig_verdict == "VALID") rig_out = "VALID"
  else rig_out = "SKIP"
  printf "RIG_VERDICT: %s\n", rig_out
  printf "MEASUREMENT_VERDICT: %s\n", (meas_verdict == "OK" ? "OK" : (meas_verdict == "INVALID" ? "INVALID" : "SKIP"))
  printf "ALGORITHM_VERDICT: %s\n", alg_v
  printf "VERDICT: %s\n", final_v
}' "$CSV" > "$OUT/regression.md"

# ============ Bug3 升级块: Theil-Sen 趋势 + 慢性不公平 + iperf3 权威记账 ============
# 趋势判据: 块中值降采样(≤120点)后 Sen 斜率, |斜率×span| ≥ 5%×中位数 才算趋势
if [ -d "$OUT/streams" ]; then
  IPERF_LINE=$(for f in "$OUT"/streams/stream-*.jsonl; do
    [ -f "$f" ] || continue
    # F16 归一: 时间加权均速 Mbps (Σbps×dur/Σdur) + 观测秒数 — 旧版 Σbps/1e9 是累计量,
    # 不同时长 run 之间不可比。legacy 裸数值行无 ts/dur, 不入本块 (perflow 有 legacy 注记)
    awk '
      /^\{/ {
        ts = ""; ss = ""; ee = ""; bv = ""
        if (match($0, /"ts":[0-9.]+/)) ts = substr($0, RSTART + 5, RLENGTH - 5)
        if (match($0, /"s":[0-9.]+/))  ss = substr($0, RSTART + 4, RLENGTH - 4)
        if (match($0, /"e":[0-9.]+/))  ee = substr($0, RSTART + 4, RLENGTH - 4)
        if (match($0, /"bps":[0-9.eE+-]+/)) bv = substr($0, RSTART + 6, RLENGTH - 6)
        if (ts == "" || bv == "") next
        d = ee - ss; if (d <= 0) d = 1
        ws += bv * d; ds += d
      }
      END { if (ds > 0) printf "%.0f %.1f", ws / ds, ds }
    ' "$f"
  done | awk '
    { s[NR] = $1; sp[NR] = $2; tot += $1 }
    END {
      if (NR == 0) { print "streams=0"; exit }
      mn = s[1]; for (i = 2; i <= NR; i++) if (s[i] < mn) mn = s[i]
      printf "total=%.1f min_stream=%.1f min_over_mean=%.3f streams=%d span_s=%.0f", tot / 1e6, mn / 1e6, mn / (tot / NR), NR, sp[1]
    }')
  {
    echo ""
    echo "## iperf3 逐流记账 (权威口径 — 退化判定以此为准)"
    echo ""
    echo "$IPERF_LINE" | awk -F'[= ]' '
      {
        printf "- total=%.1f Mbps  min_stream=%.1f Mbps  min/mean=%.3f  streams=%s  (时间加权均速, F16 归一)\n", $2, $4, $6, $8
        printf "- ss 点采样列 (total_mbps/min_mbps) 仅为辅助观测\n"
      }'
  } >> "$OUT/regression.md"
fi

awk -F, '
  NR == 1 { next }
  { n++; t[n] = $1 + 0; tot[n] = $3 + 0; mn[n] = $4 + 0; act[n] = $7 + 0 }
  function qsort(A, lo, hi,  i, j, pv, tp) {
    i = lo; j = hi; pv = A[int((lo + hi) / 2)]
    while (i <= j) {
      while (A[i] < pv) i++
      while (A[j] > pv) j--
      if (i <= j) { tp = A[i]; A[i] = A[j]; A[j] = tp; i++; j-- }
    }
    if (lo < j) qsort(A, lo, j)
    if (i < hi) qsort(A, i, hi)
  }
  function median(A, cnt,  T, i, m) {
    for (i = 1; i <= cnt; i++) T[i] = A[i]
    qsort(T, 1, cnt)
    m = int((cnt + 1) / 2)
    return (cnt % 2) ? T[m] : (T[m] + T[m+1]) / 2
  }
  function sen_slope(Y, cnt,  sl, ns, i, j, N, varr, d, lo, hi) {
    ns = 0
    for (i = 1; i <= cnt; i++) for (j = i + 1; j <= cnt; j++)
      if (Tb[j] > Tb[i]) sl[++ns] = (Y[j] - Y[i]) / (Tb[j] - Tb[i])
    CI_M = median(sl, ns)
    N = ns; varr = cnt * (cnt - 1) * (2 * cnt + 5) / 18; d = 1.96 * sqrt(varr)
    lo = int((N - d) / 2); if (lo < 1) lo = 1
    hi = int((N + d) / 2) + 1; if (hi > N) hi = N
    qsort(sl, 1, N)
    CI_LO = sl[lo]; CI_HI = sl[hi]
    return CI_M
  }
  END {
    B = int((n + 119) / 120); step = int((n + B - 1) / B)
    nb = 0
    for (b = 1; b <= n; b += step) {
      e = (b + step - 1 < n) ? b + step - 1 : n; c = 0
      for (i = b; i <= e; i++) { Tt[c+1] = t[i]; A1[c+1] = tot[i]; A2[c+1] = mn[i]; c++ }
      nb++; Tb[nb] = median(Tt, c); Ytot[nb] = median(A1, c); Ymin[nb] = median(A2, c)
    }
    printf "\n## 趋势 (Theil-Sen, 块中值降采样 %d→%d 点)\n\n", n, nb
    if (nb < 2) {
      printf "- INSUFFICIENT_SAMPLES: 降采样后 %d 点 (<2), 斜率不可估 — 不出趋势结论 (M4 F5: 旧版对 n<120 退化为 1 块, 恒斜率 0/CI[0,0]/FLAT)\n", nb
      printf "- 慢性不公平口径: 以 perflow D30/Jain 为准 (ss min_mbps 含空闲控制 socket, 假警源 — M4 F3)\n"
      exit
    }
    span = t[n] - t[1]
    med_tot = median(Ytot, nb); med_min = median(Ymin, nb)
    st = sen_slope(Ytot, nb); clo = CI_LO; chi = CI_HI
    sm = sen_slope(Ymin, nb); mlo = CI_LO; mhi = CI_HI
    # F5: TREND 需幅值过阈且 CI95 排除 0 (旧版只看幅值; CI 含 0 = 方向未定)
    trend_tot = ((clo > 0 || chi < 0) && (st < 0 ? -st : st) * span >= 0.05 * med_tot) ? "TREND" : ((clo <= 0 && 0 <= chi) ? "UNDETERMINED(CI含0)" : "FLAT")
    trend_min = ((mlo > 0 || mhi < 0) && (sm < 0 ? -sm : sm) * span >= 0.05 * med_min) ? "TREND" : ((mlo <= 0 && 0 <= mhi) ? "UNDETERMINED(CI含0)" : "FLAT")
    printf "- total_mbps: 斜率 %.4g Mbps/s, CI95 [%.4g, %.4g], |Δspan|=%.1f%%中位 → %s\n", st, clo, chi, (st * span * 100 / med_tot), trend_tot
    printf "- min_mbps:   斜率 %.4g Mbps/s, CI95 [%.4g, %.4g], |Δspan|=%.1f%%中位 → %s\n", sm, mlo, mhi, (sm * span * 100 / med_min), trend_min
    printf "- 慢性不公平口径: 以 perflow D30/Jain 为准 (ss min_mbps 含 8 空闲控制 socket, 假警源 — M4 F3)\n"
    printf "- 趋势判据: |斜率×观测span| ≥ 5%%×中位数 且 CI95 排除 0 才判 TREND\n"
  }
' "$CSV" >> "$OUT/regression.md"

# rig verdict 明细合流
if [ -f "$OUT/rig_verdict.txt" ]; then
  {
    echo ""
    echo "## Rig Validity Gate (判据钉死见 scripts/rig_gate.sh 头注释)"
    echo ""
    cat "$OUT/rig_verdict.txt"
  } >> "$OUT/regression.md"
fi

# per-flow 时序分析 (V3): CAR/D30/collapse/恢复/公平 — python3 (宿主 rootfs) 就绪时执行;
# R_ref_acc 冻结值经环境变量 R_REF_MBPS 传入 (prereg docs/prereg-car-d30-thresholds.md);
# 未冻结时用本 run 稳态中位数作 provisional S0 (record-only, 不得用于 A/B 判定)
PERFLOW="$(dirname "$0")/analysis/perflow_analysis.py"
if [ -f "$PERFLOW" ] && command -v python3 > /dev/null 2>&1; then
  if python3 "$PERFLOW" "$OUT" ${R_REF_MBPS:+--rref "$R_REF_MBPS"} > "$OUT/perflow.md" 2> "$OUT/perflow.err"; then
    { echo ""; echo "## Per-flow CAR/D30 (V3 时序管道)"; echo ""; cat "$OUT/perflow.md"; } >> "$OUT/regression.md"
  else
    { echo ""; echo "## Per-flow CAR/D30: 分析器失败"; cat "$OUT/perflow.err"; } >> "$OUT/regression.md"
  fi
else
  { echo ""; echo "## Per-flow CAR/D30: SKIP (python3 或分析器不可用)"; } >> "$OUT/regression.md"
fi

# 渲染人类可读 summary.md
SUMMARY="$OUT/summary.md"
TOTAL_LINES=$(wc -l < "$CSV")
DUR=$(awk -F, 'NR==2{start=$1} END{print int(($1-start)/60)"min"}' "$CSV")
UNSTICK=$(awk -F, 'NR==2{print $21}' "$CSV")
{
  echo "# 长跑套件结果 - $(basename "$OUT")"
  echo ""
  echo "- 时长: $DUR (共 $TOTAL_LINES 个 30s 采样点)"
  echo "- unstick sysctl 状态: $UNSTICK"
  echo "- 生成: $(date -Iseconds)"
  echo ""
  echo "## 退化判定"
  echo ""
  echo '```'
  cat "$OUT/regression.md"
  echo '```'
  echo ""
  echo "## 判读指南"
  echo ""
  echo "- **权威口径**: 退化判定只用 iperf3 服务端逐流记账 (streams/*.jsonl); timeseries 的 ss 点采样列仅辅助观测 (TCG+netem 下 tick 间摆动 20x, run c2v2a0/aG 实证)"
  echo "- **VERDICT: PASS** = 5h 持久运行无显著退化, 放心上生产 (≥35min run 首末窗比较)"
  echo "- **VERDICT: SKIP** = 窗口比较不适用 (≤35min cell 首末窗重合, M4 F2) — 退化判定以 perflow CAR/D30 + rig 三值为准"
  echo "- **VERDICT: WARN** = 存在轻度退化, 需看具体 metric 决定 (min_mbps 降 = 饿死重现)"
  echo "- **VERDICT: FAIL** = 显著退化, **不能上生产**, 复现你之前\"用久降速\"问题"
  echo "- **VERDICT: INVALID** = 环境 fail-fast 门未过 (minrtt/srtt<0.8 或 伪重传>2% 或 max<min 数据自检失败) — 环境无效, 数据不可作 PASS/FAIL 依据, 修环境重跑"
  echo ""
  echo "## 重点关注指标"
  echo ""
  echo "| 指标 | 含义 | FAIL 含义 |"
  echo "|---|---|---|"
  echo "| min_mbps | 最慢 socket 速率 (含 8 个空闲控制 socket, 辅助观测) | 数值被控制 socket 污染, 不可直接判饿死; 以 perflow D30/Jain 为准 (M4 F3) |"
  echo "| total_mbps | 8 流总吞吐 | 整体性能下降 |"
  echo "| tcp_orphan | 未挂载的 socket | fd 泄漏 (用户态/内核态) |"
  echo "| psi.cpu_some | CPU 压力 | 内核/进程在争 CPU (可能软锁/自旋) |"
  echo "| mem_pct | 内存占用 | 内存泄漏 |"
  echo "| load1 | 系统负载 | 综合退化 |"
  echo ""
  echo "## 原始数据"
  echo ""
  echo "- 时序 CSV: timeseries.csv"
  echo "- 详细 JSONL: samples.jsonl"
  echo "- 每流速率: streams/stream-1..8.jsonl"
  echo ""
} > "$SUMMARY"

# 终端 echo
echo ""
echo "================================================"
echo "  长跑套件分析结果: $OUT"
echo "================================================"
cat "$OUT/regression.md"
echo ""
echo "详情: $SUMMARY"
