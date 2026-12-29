#!/bin/bash
# scripts/soak_test_5h.sh - 5 小时持久长跑套件
# 在你的 VPS 上跑 (需要 root, 装好 tcpboost 内核并启用 unstick=1)
# 测的是: 持续负载下吞吐是否退化 + 内核态资源是否泄漏/压力上升
# 用法:
#   sudo ./soak_test_5h.sh                    # 默认 5h, lo, 8 流, netem 双腿 5%/75ms
#   sudo DURATION=2h IFACE=eth0 LOSS=0.5% ./soak_test_5h.sh
#
# 输出: /var/log/tcpboost-soak/<ts>/{timeseries.csv, samples.jsonl, streams/*.jsonl, summary.md, regression.md}

set -u
STREAM_PORTS=()   # 提前初始化: EXIT trap 在数组定义前就可能触发 (启动期 FATAL)
STREAM_PIDS=()

# ============ 参数 ============
DURATION="${DURATION:-5h}"
IFACE="${IFACE:-lo}"
NSTREAMS="${NSTREAMS:-8}"
LOSS="${LOSS:-5%}"
DELAY_MS="${DELAY_MS:-75}"
SAMPLE_INTERVAL="${SAMPLE_INTERVAL:-30}"   # 秒
SNAPSHOT_INTERVAL="${SNAPSHOT_INTERVAL:-300}"  # 秒
STREAM_ROTATE_SEC="${STREAM_ROTATE_SEC:-300}"  # 每条流 5min 重连一次
LOG_ROOT="${LOG_ROOT:-/var/log/tcpboost-soak}"
CC="${CC:-bbrplusv3}"
IPERF_PORT="${IPERF_PORT:-5201}"
# C2' GATE-B 形态: 每流 iperf3 -b 限速 Mbit (空=贪心); 先贪心热身再限速 —
# 全程 app-limited 的流困在 STARTUP (full_bw 判定跳过 app-limited 样本),
# C2 触发路径 (PROBE_BW cycle phase) 根本不执行, 必须先让 max_bw 定标
APP_LIM_MBIT="${APP_LIM_MBIT:-}"
GREEDY_WARMUP_SEC="${GREEDY_WARMUP_SEC:-60}"
# V4 相位/强弱形态 (docs/prereg-phase-sync.md):
# STAGGER_SEC: 0=全部同起 | N>0=第 i 流延迟 (i-1)*N 秒 | rand:M=每流 U[0,M] 随机延迟
# WEAK_STREAMS: 最后 k 条流为弱流 (晚 WEAK_DELAY_SEC 启动; 可选 WEAK_LIM_MBIT 限速)
STAGGER_SEC="${STAGGER_SEC:-0}"
WEAK_STREAMS="${WEAK_STREAMS:-0}"
WEAK_DELAY_SEC="${WEAK_DELAY_SEC:-0}"
WEAK_LIM_MBIT="${WEAK_LIM_MBIT:-}"
# V5 时间常数单因素覆盖: "key=value;key2=value2" → 写 /sys/module/tcp_bbrplusv3/parameters/
# (module_param_named 名, 值按 BBR_UNIT/原始单位; 空=全部默认). 写失败/回读不符即 FATAL
RUNTIME_PARAMS="${RUNTIME_PARAMS:-}"
# netem jitter 显式参数 (默认 0=off): delay 第二参数是 jitter, 旧形态 "75ms 75ms" 把
# min_rtt 锁进 6.6ms 低尾 → BDP 低估 20-60x → cwnd 受限/伪重传 (M4 审计实锤);
# 慢性效应实验需要 per-flow 状态活满全程, 旋转必须 ≥ DURATION
JITTER_PCT="${JITTER_PCT:-0}"
# Rig 瓶颈元素 (V2, PM 批准): tbf 管速率, netem 只管 delay/loss — 挂 netem 子级
# (被测路径之外), yve 先例: tbf 校准瓶颈精度好于 netem rate; 空=off
TBF_RATE="${TBF_RATE:-}"
# H2′/A3 容量阶跃旋钮 (M4 F15 缺口): "offset_sec:rate_mbit,offset:rate,..."
# 相对采样开始的 tbf 改率时刻表; 每次变更落 tbf_steps.log (epoch + ISO + 速率)。仅 lo rig (handle 40: 为 lo 专属)
TBF_STEPS="${TBF_STEPS:-}"
# F1 (M4 审计): workflow 导出 BETA/MIN_PACING_RATE 此前无消费点 (beta=64 从未落到内核,
# 实际一直=模块默认 76); 现真实写进模块参数 (空=跳过), 臂标签自此与内核实态一致
BETA="${BETA:-}"
MIN_PACING_RATE="${MIN_PACING_RATE:-}"
# 事件级仪器 (V5 可行性, record-only — 不改算法): 1=挂 kprobe 采集 probe 事件;
# iperf3 -i 逐流采样间隔秒 (空=默认 1s; 事件 cell 传 0.2~0.5)
EVENT_PROBE="${EVENT_PROBE:-0}"
EVENT_IPERF_INTERVAL="${EVENT_IPERF_INTERVAL:-}"
# F13 (M4 审计): provenance — git sha 落 flow_meta + runtime_params.txt
GIT_SHA="$(git -C "$(dirname "$0")/.." rev-parse HEAD 2>/dev/null || echo unknown)"

ts="$(date -u +%Y%m%dT%H%M%SZ)"
OUT="$LOG_ROOT/$ts"
mkdir -p "$OUT/streams"
echo "[$(date -Iseconds)] 长跑套件启动: duration=$DURATION iface=$IFACE streams=$NSTREAMS loss=$LOSS delay=${DELAY_MS}ms cc=$CC"
[ -n "$APP_LIM_MBIT" ] && echo "[$(date -Iseconds)] app-limited 形态: 每流 -b ${APP_LIM_MBIT}M (贪心热身 ${GREEDY_WARMUP_SEC}s)"
echo "[$(date -Iseconds)] 输出: $OUT"

# ============ 前置检查 ============
[ "$(id -u)" = "0" ] || { echo "FATAL: 需要 root"; exit 2; }
which iperf3 >/dev/null 2>&1 || { echo "FATAL: iperf3 未装 (apt install iperf3)"; exit 2; }
which bc >/dev/null 2>&1 || apt-get install -y bc >/dev/null 2>&1
sysctl -w net.ipv4.tcp_congestion_control="$CC" >/dev/null 2>&1 || echo "WARN: CC=$CC 切换失败, 沿用当前"

# batch-2 特性运行时开关 (KALMAN_EN/PI_EN 由 workflow 烤进来, 默认 1=开)
# 用于 bisect 解剖: min 流回归是 kalman 还是 pi (2026-10-12 配对 A/B 发现)
PD=/sys/module/tcp_bbrplusv3/parameters
if [ -d "$PD" ]; then
  echo "${KALMAN_EN:-1}" > "$PD/kalman_enable" 2>/dev/null && \
    echo "[$(date -Iseconds)] kalman_enable=$(cat "$PD/kalman_enable" 2>/dev/null)"
  echo "${PI_EN:-1}" > "$PD/pi_enable" 2>/dev/null && \
    echo "[$(date -Iseconds)] pi_enable=$(cat "$PD/pi_enable" 2>/dev/null)"
  # C2 探针: 未恢复早重探测 (0=off; 仅新内核有此参数, 旧内核静默跳过)
  if [ -n "${C2_EARLY_PROBE:-}" ]; then
    echo "$C2_EARLY_PROBE" > "$PD/c2_early_probe" 2>/dev/null && \
      echo "[$(date -Iseconds)] c2_early_probe=$(cat "$PD/c2_early_probe" 2>/dev/null)"
  fi
  # F1: beta (BBR_UNIT) 与 min_pacing_rate (bytes/s) — 写失败/回读不符 FATAL (臂标签失真比中断更贵)
  if [ -n "$BETA" ]; then
    [ -f "$PD/beta" ] || { echo "FATAL: 内核无 beta 参数 — BETA=$BETA 无法应用 (臂标签将失真)"; exit 1; }
    printf '%s\n' "$BETA" > "$PD/beta" || { echo "FATAL: 写 beta=$BETA 失败"; exit 1; }
    got=$(cat "$PD/beta" 2>/dev/null)
    [ "$got" = "$BETA" ] || { echo "FATAL: beta 回读 '$got' != '$BETA'"; exit 1; }
    echo "[$(date -Iseconds)] beta=$got (F1 修复后首次真实落内核)"
  fi
  if [ -n "$MIN_PACING_RATE" ]; then
    [ -f "$PD/min_pacing_rate" ] || { echo "FATAL: 内核无 min_pacing_rate 参数 — MIN_PACING_RATE=$MIN_PACING_RATE 无法应用"; exit 1; }
    printf '%s\n' "$MIN_PACING_RATE" > "$PD/min_pacing_rate" || { echo "FATAL: 写 min_pacing_rate=$MIN_PACING_RATE 失败"; exit 1; }
    got=$(cat "$PD/min_pacing_rate" 2>/dev/null)
    [ "$got" = "$MIN_PACING_RATE" ] || { echo "FATAL: min_pacing_rate 回读 '$got' != '$MIN_PACING_RATE'"; exit 1; }
    echo "[$(date -Iseconds)] min_pacing_rate=$got"
  fi
fi
# V5 runtime 常数覆盖 (单因素): 先写后回读, 不匹配/未知参数/模块缺失一律 FATAL
if [ -n "$RUNTIME_PARAMS" ]; then
  [ -d "$PD" ] || { echo "FATAL: RUNTIME_PARAMS 非空但 $PD 不存在 (模块未加载)"; exit 1; }
  IFS=';' read -ra _kv <<< "$RUNTIME_PARAMS"
  for kv in "${_kv[@]}"; do
    [ -n "$kv" ] || continue
    k="${kv%%=*}"; v="${kv#*=}"
    [ -f "$PD/$k" ] || { echo "FATAL: 未知 module_param '$k' ($PD/$k 不存在)"; exit 1; }
    printf '%s\n' "$v" > "$PD/$k" 2>/dev/null || { echo "FATAL: 写 $PD/$k=$v 失败"; exit 1; }
    got=$(cat "$PD/$k" 2>/dev/null)
    [ "$got" = "$v" ] || { echo "FATAL: $k 写后回读 '$got' != '$v'"; exit 1; }
    echo "[$(date -Iseconds)] runtime param 覆盖: $k=$got"
  done
fi
# 全量 dump 当前生效参数 (V5 step0 / 审计; 含 profile 展开后的实际值)
if [ -d "$PD" ]; then
  printf 'git_sha=%s\n' "$GIT_SHA" > "$OUT/runtime_params.txt"
  for f in "$PD"/*; do
    [ -f "$f" ] && printf '%s=%s\n' "$(basename "$f")" "$(cat "$f" 2>/dev/null)"
  done >> "$OUT/runtime_params.txt"
fi
# 事件级仪器: kprobe 挂 bbr_start_bw_probe_{up,down,refill} (record-only; 挂不上 = FATAL 不静默降级)
if [ "$EVENT_PROBE" = "1" ]; then
  bash "$(dirname "$0")/event_probe.sh" start "$OUT" || { echo "FATAL: 事件探针启动失败 (可行性未验证)"; exit 1; }
fi

# ============ 启 netem ============
cleanup_netem() {
  tc qdisc del dev "$IFACE" root 2>/dev/null
}

# 收尾唯一入口 (正常到点 / TERM / INT / 异常 FATAL 都走同一 EXIT trap):
# 清现场 + 无条件出 summary.md — 原来分析器只在正常 24h 到点后跑,
# 104 那轮 4h 被定点重启杀掉后连 summary 都没有
analyzer_done=0
run_analyzer() {
  [ "$analyzer_done" = 1 ] && return 0
  analyzer_done=1
  if [ "$EVENT_PROBE" = "1" ]; then
    bash "$(dirname "$0")/event_probe.sh" stop "$OUT" || echo "[$(date -Iseconds)] WARN: event_probe stop 失败 (raw trace 留存 artifact)"
  fi
  [ -s "$OUT/timeseries.csv" ] || return 0   # 启动期 FATAL: 无数据可析
  salvage_streams   # V3: 收尾时被杀 watcher 的 raw JSON 补齐进 streams/*.jsonl (定义见下)
  local analyze
  analyze="$(dirname "$0")/soak_analyze.sh"
  if [ -x "$analyze" ]; then
    echo "[$(date -Iseconds)] 跑分析: $analyze $OUT"
    bash "$analyze" "$OUT"
  else
    echo "[$(date -Iseconds)] 分析器未找到 ($analyze), 跳过"
  fi
}
on_exit() {
  [ -n "$STEP_SCHED_PID" ] && kill "$STEP_SCHED_PID" 2>/dev/null
  cleanup_netem
  stop_streams
  for p in "${STREAM_PORTS[@]:-}"; do pkill -f "iperf3 -s -p $p" 2>/dev/null; done
  pkill -f "iperf3 -c 127.0.0.1" 2>/dev/null
  run_analyzer
  echo "[$(date -Iseconds)] 长跑套件收尾完成"
  echo "结果: $OUT"
  ls -la "$OUT"
}
trap on_exit EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
trap 'exit 129' HUP

# lo/eth 上网段 netem (双向同 delay 同 loss) - delay 单参=恒定延迟 (无 jitter);
# 旧行第二参数是 jitter (uniform ±DELAY), 非 jitter_pct 显式传入不加
JIT_ARG=""
if [ "$(awk -v p="$JITTER_PCT" 'BEGIN{print (p+0>0)?1:0}')" = "1" ]; then
  JIT_ARG=$(awk -v d="$DELAY_MS" -v p="$JITTER_PCT" 'BEGIN{printf "%.1fms ", d*p/100}')
fi
if [ "$IFACE" = "lo" ]; then
  tc qdisc add dev lo root handle 1: prio bands 4 2>/dev/null
  tc qdisc add dev lo parent 1:4 handle 40: netem delay "${DELAY_MS}ms" ${JIT_ARG}loss "$LOSS" 2>/dev/null
  # 把目标 IP 重定向到 band 4 (本机 127.0.0.1)
  tc filter add dev lo protocol ip parent 1:0 prio 3 u32 match ip dst 127.0.0.1 flowid 1:4 2>/dev/null
  # tbf 瓶颈: netem 子级 (仅被测流过 netem+tbf, 其余流量不经过)
  # burst 单位是字节: "1mbit" 会被当比特解析成 125000B≈128Kb 微突发 (tbf 轮1 伪重传 2.06% 伪影源)
  [ -n "$TBF_RATE" ] && tc qdisc add dev lo parent 40: handle 50: tbf rate "$TBF_RATE" burst 1mb latency 50ms 2>/dev/null
else
  tc qdisc add dev "$IFACE" root netem delay "${DELAY_MS}ms" ${JIT_ARG}loss "$LOSS" 2>/dev/null
fi
echo "[$(date -Iseconds)] netem 已加: $IFACE 双腿 ${DELAY_MS}ms/jitter${JITTER_PCT}%/$LOSS tbf=${TBF_RATE:-off}"
# 容量阶跃调度器 (H2′ episode 扰动源): 到点 tc replace 改 tbf 速率, 每次落 tbf_steps.log
# (epoch 为事件分析 T0 锚); 收尾 kill 由 on_exit 统一处理
STEP_SCHED_PID=""
if [ -n "$TBF_STEPS" ]; then
  if [ "$IFACE" != "lo" ] || [ -z "$TBF_RATE" ]; then
    echo "FATAL: TBF_STEPS 仅支持 lo+tbf rig (parent 40: handle 50: 专属)"; exit 1
  fi
  STEP_LOG="$OUT/tbf_steps.log"
  (
    T0=$(date +%s)
    echo "$T0 $(date -Iseconds) tbf_steps_schedule=$TBF_STEPS" > "$STEP_LOG"
    echo "$TBF_STEPS" | tr ',' '\n' | while IFS= read -r st; do
      [ -n "$st" ] || continue
      off="${st%%:*}"; rate="${st#*:}"
      d=$(( T0 + off - $(date +%s) ))
      [ "$d" -gt 0 ] && sleep "$d"
      tc qdisc replace dev "$IFACE" parent 40: handle 50: tbf rate "${rate}mbit" burst 1mb latency 50ms 2>/dev/null \
        && { echo "$(date +%s) $(date -Iseconds) tbf_rate=${rate}mbit (offset=${off}s)" >> "$STEP_LOG"; \
             echo "TBF_STEP ${rate}mbit $(date +%s)" > /sys/kernel/tracing/trace_marker 2>/dev/null; } \
        || echo "$(date +%s) $(date -Iseconds) tbf_step_FAIL rate=${rate} (offset=${off}s)" >> "$STEP_LOG"
    done
  ) &
  STEP_SCHED_PID=$!
  echo "[$(date -Iseconds)] 容量阶跃调度器已启: $TBF_STEPS (pid=$STEP_SCHED_PID)"
fi

# Rig Validity Gate 输入: netem 配置 + hash + 流元数据 (issue #1 §2)
tc qdisc show dev "$IFACE" > "$OUT/netem_config.txt" 2>/dev/null
tc -s qdisc show dev "$IFACE" >> "$OUT/netem_config.txt" 2>/dev/null
# BASE_RTT_MS: rig 基准 RTT = netem 单向 delay × 2 (lo 上 dst=src=127.0.0.1, 双向都过整形带) —
# rig_gate 的 jitter 门 (minrtt/BASE ≥0.8) 以此为分母, 不用 srtt (真瓶颈 srtt 含排队, 物理必然 >minrtt)
if [ "$IFACE" = "lo" ]; then BASE_RTT_MS=$((DELAY_MS * 2)); else BASE_RTT_MS="$DELAY_MS"; fi
printf 'IFACE=%s DELAY_MS=%s BASE_RTT_MS=%s JITTER_PCT=%s LOSS=%s TBF_RATE=%s TBF_STEPS=%s NSTREAMS=%s APP_LIM_MBIT=%s STREAM_ROTATE_SEC=%s CC=%s STAGGER_SEC=%s WEAK_STREAMS=%s WEAK_DELAY_SEC=%s WEAK_LIM_MBIT=%s RUNTIME_PARAMS=%s BETA=%s MIN_PACING_RATE=%s git_sha=%s started_epoch=%s\n' \
  "$IFACE" "$DELAY_MS" "$BASE_RTT_MS" "$JITTER_PCT" "$LOSS" "${TBF_RATE:-off}" "${TBF_STEPS:-off}" "$NSTREAMS" "${APP_LIM_MBIT:-0}" "$STREAM_ROTATE_SEC" "$CC" "$STAGGER_SEC" "$WEAK_STREAMS" "$WEAK_DELAY_SEC" "${WEAK_LIM_MBIT:-0}" "${RUNTIME_PARAMS:-default}" "${BETA:-unset}" "${MIN_PACING_RATE:-unset}" "$GIT_SHA" "$(date +%s)" \
  > "$OUT/flow_meta.txt"

# ============ 启 iperf3 server (每流独立端口) ============
# 单端口 server 一次只接一个测试: 8 个 watcher 抢 1 口 = 假 8 并发
# (历史 soak 实为 1-2 条并发流轮转, streams/*.jsonl 恒零的根因之一)
STREAM_PORTS=()
for i in $(seq 1 "$NSTREAMS"); do
  p=$((IPERF_PORT + i))
  iperf3 -s -p "$p" > "$OUT/iperf3-server-$p.log" 2>&1 &
  STREAM_PORTS+=("$p")
done
sleep 1
for p in "${STREAM_PORTS[@]}"; do
  pgrep -f "iperf3 -s -p $p" >/dev/null || { echo "FATAL: iperf3 server $p 启动失败"; exit 1; }
done
echo "[$(date -Iseconds)] iperf3 servers x$NSTREAMS ports=${STREAM_PORTS[*]}"

# V3 per-flow 时序提取: 递归扫 iperf3 JSON 任意 schema (sum/streams 嵌套不限) + [start,end]
# 去重 + 区间 ≤10s 排除 end-of-test 汇总; 单权威口径 — watcher 与收尾 salvage 共用
extract_stream_json() {  # $1=raw json 文件, $2=轮转起始 epoch (整数秒)
  jq -rc --argjson ts "$2" '
    [ .. | objects | select(has("start") and has("end") and has("bits_per_second")
                            and ((.end - .start) <= 10)) ]
    | unique_by([.start, .end])
    | sort_by(.start)
    | .[]
    | select(.bits_per_second > 0)
    | {ts: ($ts + .start), s: .start, e: .end, bps: .bits_per_second}' "$1" 2>/dev/null
}

# 收尾 salvage (V3): soak 到点时正在轮转的 watcher 被 stop_streams 杀掉, 其 raw JSON 可能
# 已由 iperf3 在 SIGTERM 时写完但未 append 进 stream-*.jsonl (run 52465663743: rotate_sec=1800
# = soak 时长 → 8 流全撞收尾, 仅 1 流侥幸落盘)。分析前从 raw-* 提取, 与已有行 sort -u 去重
# (同一轮重复提取的 JSON 行字节级一致, 且 ts 首键 10 位定长 → 字典序即时间序)
salvage_streams() {
  local raw idx t0 tmp merged
  for _ in $(seq 1 25); do
    pgrep -f "iperf3 -c 127.0.0.1" > /dev/null 2>&1 || break
    sleep 0.2
  done
  for raw in "$OUT"/raw-[0-9]*-[0-9]*.json; do
    [ -f "$raw" ] || continue
    idx=$(basename "$raw" | sed -E 's/^raw-([0-9]+)-[0-9]+\.json$/\1/')
    t0=$(basename "$raw" | sed -E 's/^raw-[0-9]+-([0-9]+)\.json$/\1/')
    tmp=$(mktemp)
    if extract_stream_json "$raw" "$t0" > "$tmp" && [ -s "$tmp" ]; then
      mkdir -p "$OUT/streams"
      merged=$(mktemp)
      if [ -f "$OUT/streams/stream-$idx.jsonl" ]; then
        sort -u "$OUT/streams/stream-$idx.jsonl" "$tmp" > "$merged"
      else
        sort -u "$tmp" > "$merged"
      fi
      mv "$merged" "$OUT/streams/stream-$idx.jsonl"
      chmod 0644 "$OUT/streams/stream-$idx.jsonl"   # mktemp 是 600; artifact 上传以非 root 读取 (run 52470978847 EACCES)
      rm -f "$tmp" "$raw"
    else
      rm -f "$tmp"
      mv "$raw" "$OUT/raw-debug-$idx-$t0.json" 2>/dev/null || true
    fi
  done
}

# ============ 流 watcher 循环 (每流 5min 一轮) ============
STREAM_PIDS=()
stop_streams() {
  for pid in "${STREAM_PIDS[@]:-}"; do
    kill "$pid" 2>/dev/null
    pkill -P "$pid" 2>/dev/null
  done
}

stream_watcher() {
  local idx=$1
  local log="$OUT/streams/stream-$idx.jsonl"
  local t0
  local lim_mbit="$APP_LIM_MBIT"
  local delay=0
  local smax
  # 事件 cell 逐流采样开关 (EVENT_IPERF_INTERVAL 空 = iperf3 默认 1s)
  local -a iv_args=()
  [ -n "$EVENT_IPERF_INTERVAL" ] && iv_args=(-i "$EVENT_IPERF_INTERVAL")
  if [ "$WEAK_STREAMS" -gt 0 ] && [ "$idx" -gt $(( NSTREAMS - WEAK_STREAMS )) ]; then
    lim_mbit="$WEAK_LIM_MBIT"
    delay=$(( delay + WEAK_DELAY_SEC ))
  fi
  case "$STAGGER_SEC" in
    0|"") : ;;
    rand:*) smax="${STAGGER_SEC#rand:}"; delay=$(( delay + RANDOM % (smax + 1) )) ;;
    *) delay=$(( delay + (idx - 1) * STAGGER_SEC )) ;;
  esac
  [ "$delay" -gt 0 ] && sleep "$delay"
  local -a lim_args=()
  [ -n "$lim_mbit" ] && lim_args=(-b "${lim_mbit}M")
  # app-limited 形态: 先贪心热身 (exit STARTUP + max_bw 定标), 再进限速循环
  if [ -n "$lim_mbit" ]; then
    iperf3 -c 127.0.0.1 -p "$((IPERF_PORT + idx))" -t "$GREEDY_WARMUP_SEC" -J "${iv_args[@]}" 2>/dev/null \
      | grep -oE '"bits_per_second":[[:space:]]*[0-9.]+' | grep -oE '[0-9.]+$' \
      >> "$log" || true
    echo "0" >> "$log"
  fi
  while true; do
    t0=$(date +%s)
    # per-flow 时序 (V3, issue #1 执行序第 3 步): 每区间一行
    # {"ts":<区间起始绝对 epoch>,"s":..,"e":..,"bps":..} — 权威交付口径 (iperf3 逐流记账);
    # jq 缺席时回退 legacy 裸值行 (c2gate_parse/perflow_analysis 双格式兼容)
    # 原始 JSON 落盘 → jq 提取; jq 输出空 (schema 不认识) 时保留原始 JSON 进 artifact 自证
    rawf="$OUT/raw-$idx-$t0.json"
    iperf3 -c 127.0.0.1 -p "$((IPERF_PORT + idx))" -t "$STREAM_ROTATE_SEC" "${lim_args[@]}" "${iv_args[@]}" -J > "$rawf" 2>/dev/null || true
    rot_out=$(extract_stream_json "$rawf" "$t0") || rot_out=""
    if [ -n "$rot_out" ]; then
      printf '%s\n' "$rot_out" >> "$log"
      rm -f "$rawf"
    else
      mv "$rawf" "$OUT/raw-debug-$idx-$t0.json" 2>/dev/null || true
      iperf3 -c 127.0.0.1 -p "$((IPERF_PORT + idx))" -t "$STREAM_ROTATE_SEC" "${lim_args[@]}" "${iv_args[@]}" -J 2>/dev/null \
        | grep -oE '"bits_per_second":[[:space:]]*[0-9.]+' | grep -oE '[0-9.]+$' \
        >> "$log" || true
    fi
    # 流轮转空档标记
    echo "0" >> "$log"
    # iperf3 秒退 (server 忙/死) 时退避, 防热循环刷 0; 正常跑满一轮不 sleep
    [ "$(( $(date +%s) - t0 ))" -lt 10 ] && sleep 5
  done
}

for i in $(seq 1 "$NSTREAMS"); do
  stream_watcher "$i" &
  STREAM_PIDS+=($!)
done
echo "[$(date -Iseconds)] 启动 $NSTREAMS 个流 watcher, pids=${STREAM_PIDS[*]}"

# ============ 采样器 ============
CSV="$OUT/timeseries.csv"
# mean_mbps = Σ/n 均值 (M4 F10 正名: 旧列名 p50_mbps 名实不符, 从未是中位数)
echo "epoch,wall,total_mbps,min_mbps,mean_mbps,max_mbps,active_streams,tcp_estab,tcp_timewait,tcp_inuse,sockstat_orphan,conntrack_used,psicpu_some,psimem_some,psiio_some,load1,load5,load15,cpu_pct,mem_used_pct,unstick" > "$CSV"
SAMPLES="$OUT/samples.jsonl"
echo '{"epoch":0}' > "$SAMPLES"
echo '{"epoch":0}' > "$OUT/memory.jsonl"
SS_LOG="$OUT/ss_samples.log"

# 把秒数转 epoch + 总时长终止点
DURATION_SEC=$(echo "$DURATION" | awk '{
  if ($1 ~ /[0-9]+h$/) print substr($1,1,length($1)-1)*3600;
  else if ($1 ~ /[0-9]+m$/) print substr($1,1,length($1)-1)*60;
  else if ($1 ~ /[0-9]+s$/) print substr($1,1,length($1)-1);
  else if ($1 ~ /^[0-9]+$/) print $1;
  else { print "5*3600" }
}')
DEADLINE=$(($(date +%s) + DURATION_SEC))
echo "[$(date -Iseconds)] 计划运行 ${DURATION_SEC}s ($(date -d @$DEADLINE -u +%FT%TZ) 结束)"

# 当前每流 bps (从 ss -tin 实时抓; 只看 8 条流的 CLIENT 侧 socket —
# 不加过滤会把 server 侧 socket 一起数, 同连接双计)
sample_streams() {
  local filt="" p
  for p in "${STREAM_PORTS[@]:-}"; do filt+="dport = :$p or "; done
  [ -z "$filt" ] && { echo "0 0 0 0 0"; return; }
  filt="( ${filt%or } )"
  ss -tin state established "$filt" 2>/dev/null | awk '
    /delivery_rate/ {
      for (i=1;i<=NF;i++) {
        # M4 F9: ss 现恒输出原始 bps, 数值化后的单位分支永假 = 死代码已删 (格式变更由 rig max<min 自检兜底)
        if ($i == "delivery_rate") { r = $(i+1); sub(/bps,?/, "", r); rates[++n] = r + 0 }
      }
    }
    END { printf "%d %d %d %d %d\n", n, (n>0?min(rates):0), (n>0?max(rates):0), sum(rates), (n>0?int(sum(rates)/n):0) }
    function min(a,  i,m) { m=a[1]; for (i=2;i<=length(a);i++) if (a[i]<m) m=a[i]; return m }
    function max(a,  i,m) { m=a[1]; for (i=2;i<=length(a);i++) if (a[i]>m) m=a[i]; return m }
    function sum(a,  i,s) { for (i=1;i<=length(a);i++) s+=a[i]; return s }
  ' 2>/dev/null
}

# C2' GATE-B 观测: 客户端侧 socket 的 cwnd/pacing 原始序列 (每采样 tick 一份,
# epoch 分隔); CRUISE→UP 阶跃频次离线统计 (cwnd 环比 ≥+20% 计一次阶跃)
ss_snapshot() {
  local filt="" p
  for p in "${STREAM_PORTS[@]:-}"; do filt+="dport = :$p or "; done
  [ -z "$filt" ] && return 0
  filt="( ${filt%or } )"
  echo "=== epoch=$(date +%s) ===" >> "$SS_LOG"
  ss -tin state established "$filt" >> "$SS_LOG" 2>/dev/null
}

# 全局 TCP sockstat: "estab tw inuse orphan alloc" 五个数值, 供 CSV/samples.jsonl 落盘
tcp_sockstat() {
  local estab
  estab=$(awk '$4 == "01"' /proc/net/tcp /proc/net/tcp6 2>/dev/null | wc -l)
  awk -v e="$estab" '/^TCP:/ { for (i = 2; i < NF; i += 2) v[$i] = $(i+1) }
    END { printf "%d %d %d %d\n", e, v["tw"]+0, v["inuse"]+0, v["orphan"]+0 }' /proc/net/sockstat 2>/dev/null
}

# 取 PSI 值 (百分比, 1位小数)
psi() {
  local f="/proc/pressure/$1"
  # -1 = PSI 不可用 (LXC/老内核), 输出数值保证 samples.jsonl 每行合法 JSON
  [ -r "$f" ] || { echo "-1"; return; }
  awk '/^some/ {printf "%.1f", $2}' "$f"
}

# mpstat 1 秒 1 次; 没有 sysstat 用 top
cpu_pct() {
  if which mpstat >/dev/null 2>&1; then
    mpstat 1 1 2>/dev/null | awk '/^Average/ && NF>=12 {print 100-$NF}'
  else
    top -bn2 -d1 2>/dev/null | awk '/^%Cpu/ {gsub(",","",$0); print $0; exit}' | awk '{print 100-$8}'
  fi
}

# 内存细采: slab/内核栈/碎片化/compact/iperf3 RSS — 5min 粒度落 memory.jsonl
# 碎片化观测点: buddyinfo order-0/4/9 空闲页 (order-9 ≈ 2MB 巨页, 持续下降=碎片化)
# 泄漏观测点: SUnreclaim(不可回收slab)/KernelStack/Vmalloc 持续单调涨=泄漏
mem_snapshot() {
  local pid="$1"
  local mi slab unreclaim kstack vmalloc tcpmem
  mi=$(cat /proc/meminfo)
  slab=$(awk '/^Slab:/ {print $2}' <<<"$mi")
  unreclaim=$(awk '/^SUnreclaim:/ {print $2}' <<<"$mi")
  kstack=$(awk '/^KernelStack:/ {print $2}' <<<"$mi")
  vmalloc=$(awk '/^VmallocUsed:/ {print $2}' <<<"$mi")
  tcpmem=$(awk '/^TCP:/ { for (i = 2; i < NF; i += 2) v[$i] = $(i+1) } END { print v["mem"]+0 }' /proc/net/sockstat 2>/dev/null)
  # buddyinfo: node0 各 order free 页数; 取 order0/4/9 (第4/9/15列, buddyinfo 从第4列起是 order0)
  read -r b0 b4 b9 <<< "$(awk 'NR==2{print $4, $8, $13}' /proc/buddyinfo 2>/dev/null)"
  # compact/alloc 压力事件
  read -r cstall cfail csucc allocstall <<< "$(awk '/compact_stall/{s=$2}/compact_fail/{f=$2}/compact_success/{c=$2}/allocstall/{a+=$2}END{print s+0,f+0,c+0,a+0}' /proc/vmstat)"
  # iperf3 进程 RSS (kB)
  local rss=0
  [ -n "$pid" ] && [ -r "/proc/$pid/status" ] && rss=$(awk '/^VmRSS:/{print $2}' "/proc/$pid/status")
  echo "{\"epoch\":$(date +%s),\"slab_kb\":$slab,\"sunreclaim_kb\":$unreclaim,\"kstack_kb\":$kstack,\"vmalloc_kb\":$vmalloc,\"tcp_mem_pages\":${tcpmem:-0},\"buddy_o0\":${b0:-0},\"buddy_o4\":${b4:-0},\"buddy_o9\":${b9:-0},\"compact_stall\":$cstall,\"compact_fail\":$cfail,\"compact_success\":$csucc,\"allocstall\":$allocstall,\"iperf3_rss_kb\":$rss}"
}

UNSTICK=$(sysctl -n net.ipv4.tcp_rcv_ssthresh_unstick 2>/dev/null || echo 0)

last_snap=0
echo "[$(date -Iseconds)] 采样循环开始 (interval=${SAMPLE_INTERVAL}s)"
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
  now=$(date +%s)
  wall=$(date -Iseconds)

  # watcher 探活: 被外部杀死 (OOM/运维) 的 watcher 原位重生, 兄弟流与采样不受影响
  for i in $(seq 1 "$NSTREAMS"); do
    if ! kill -0 "${STREAM_PIDS[$((i - 1))]}" 2>/dev/null; then
      stream_watcher "$i" &
      STREAM_PIDS[$((i - 1))]=$!
      echo "[$wall] watcher-$i 死亡, 已重生 pid=${STREAM_PIDS[$((i - 1))]}"
    fi
  done

  # 流数据: 活跃数/总bps/最小/最大/平均 (Mbps)
  read -r active minbps maxbps sumbps meanbps <<<"$(sample_streams)"
  ss_snapshot
  total_mbps=$(echo "scale=2; ${sumbps:-0} / 1000000" | bc 2>/dev/null || echo 0)
  min_mbps=$(echo "scale=2; ${minbps:-0} / 1000000" | bc 2>/dev/null || echo 0)
  max_mbps=$(echo "scale=2; ${maxbps:-0} / 1000000" | bc 2>/dev/null || echo 0)
  mean_mbps=$(echo "scale=2; ${meanbps:-0} / 1000000" | bc 2>/dev/null || echo 0)

  # sockstat: /proc/net/sockstat 的 TCP 行是 "标签 值" 交替 (TCP: inuse N orphan N tw N
  # alloc N mem N), 固定列位会抓到标签字符串; estab 全局数从 /proc/net/tcp{,6} state==01 计数
  read -r ss_estab ss_tw ss_inuse ss_orphan <<< "$(tcp_sockstat)"

  # conntrack
  [[ -r /proc/net/nf_conntrack ]] && ct_used=$(wc -l < /proc/net/nf_conntrack) || ct_used=0

  # PSI
  psicpu=$(psi cpu)
  psimem=$(psi memory)
  psiio=$(psi io)

  # load
  read -r load1 load5 load15 _ < /proc/loadavg

  # CPU + mem (兜底空值, 保证 samples.jsonl 每行合法 JSON)
  cpu=$(cpu_pct)
  mem=$(free | awk '/^Mem:/ {printf "%.1f", $3/$2*100}')
  cpu=${cpu:-0}; mem=${mem:-0}

  # 5min 一次完整快照
  if [ $((now - last_snap)) -ge "$SNAPSHOT_INTERVAL" ] || [ "$last_snap" = "0" ]; then
    last_snap=$now
    # 内存/碎片化细采 (memory.jsonl, 5min 粒度)
    iperf3_pid=$(pgrep -f 'iperf3 -s' | head -1)
    mem_snapshot "$iperf3_pid" >> "$OUT/memory.jsonl"
    # 落 JSONL (详细)
    snap_json=$(cat <<EOF
{"epoch":$now,"wall":"$wall","active":$active,"total_mbps":$total_mbps,"min_mbps":$min_mbps,"max_mbps":$max_mbps,"mean_mbps":$mean_mbps,"tcp_estab":${ss_estab:-0},"tcp_tw":${ss_tw:-0},"tcp_inuse":${ss_inuse:-0},"orphan":${ss_orphan:-0},"conntrack":$ct_used,"psicpu":$psicpu,"psimem":$psimem,"psiio":$psiio,"load1":$load1,"cpu_pct":$cpu,"mem_pct":$mem,"unstick":$UNSTICK,"tcp_rcv_ssthresh_unstick":$UNSTICK}
EOF
)
    echo "$snap_json" >> "$SAMPLES"
    echo "[$wall] SNAPSHOT: total=${total_mbps}Mbps mean=${mean_mbps}Mbps min=${min_mbps}Mbps active=$active estab=${ss_estab} cpu=${cpu}% mem=${mem}% psi.cpu=$psicpu"
  fi

  # 始终落 CSV (30s 粒度)
  echo "$now,$wall,$total_mbps,$min_mbps,$mean_mbps,$max_mbps,$active,${ss_estab:-0},${ss_tw:-0},${ss_inuse:-0},${ss_orphan:-0},$ct_used,$psicpu,$psimem,$psiio,$load1,$load5,$load15,$cpu,$mem,$UNSTICK" >> "$CSV"

  sleep "$SAMPLE_INTERVAL"
done

echo "[$(date -Iseconds)] 采样循环结束"
exit 0   # 清理+分析统一走 EXIT trap (异常终止也出 summary.md)
