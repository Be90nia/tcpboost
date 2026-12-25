#!/bin/bash
# socket_reserve_ab.sh — per-socket TCP 内存保底 A/B 执行层 (prereg docs/prereg-socket-reserve-ab.md §2-§5)
# 在 vng guest 内以 root 运行; 参数由 workflow 烤入 bash -c 串 (vng 不继承宿主 env, 历史铁律)。
# probe 腿 = tcp_mem 注入 -> 腿 A 120s 负载 (8 iperf3 autotune + 控制流请求-响应) -> 腿 B socketopt 30s smoke -> 恢复。
# 探针判据 (唯一 Spec, 禁改): ①TCPMemoryPressures>0; ②SO_RESERVE_MEM setsockopt 返回 0 且 ss -m sndbuf==锁定值。
set -u

LEG="${LEG:-probe}" # probe | A | B (正式轮单腿)
SEED="${SEED:-1}"
NSTREAMS="${NSTREAMS:-8}"
LOSS="${LOSS:-0%}"
DELAY_MS="${DELAY_MS:-150}"
LEG_A_SEC="${LEG_A_SEC:-120}" # 预注册 §2: 每腿 120s
SMOKE_SEC="${SMOKE_SEC:-30}"  # 预注册 §6: B smoke 30s
SOAK_DURATION="${SOAK_DURATION:-30m}" # CI 预算档位 (30m 探针纪律), 仅记录不改协议时长
LOG_DIR="${LOG_DIR:-/var/log/tcpboost-soak}"
REPO="${REPO:?REPO 未设 (workflow 烤入 \$GITHUB_WORKSPACE)}"
IPERF_PORT=5201
CTL_PORT=7600
CLI_PORT_A=7601
CLI_PORT_B=7602

OUT="$LOG_DIR"
mkdir -p "$OUT"
IPERF_SRV_PIDS=()
IPERF_CLI_PIDS=()
CTL_SRV_PID=""
SAMPLER_PID=""
injected=0

fatal() { echo "FATAL: $*"; exit 1; }

# 内存细采 (抄自 .atj-scratch/soak24h.sh mem_snapshot, prereg §5 引用现成基建)
mem_snapshot() {
  local mi slab unreclaim kstack vmalloc tcpmem
  mi=$(cat /proc/meminfo)
  slab=$(awk '/^Slab:/ {print $2}' <<<"$mi")
  unreclaim=$(awk '/^SUnreclaim:/ {print $2}' <<<"$mi")
  kstack=$(awk '/^KernelStack:/ {print $2}' <<<"$mi")
  vmalloc=$(awk '/^VmallocUsed:/ {print $2}' <<<"$mi")
  tcpmem=$(awk '/^TCP:/{print $2}' /proc/sockstat 2>/dev/null)
  echo "{\"epoch\":$(date +%s),\"slab_kb\":$slab,\"sunreclaim_kb\":$unreclaim,\"kstack_kb\":$kstack,\"vmalloc_kb\":$vmalloc,\"tcp_mem_pages\":${tcpmem:-0}}"
}

cleanup() {
  [ -n "$SAMPLER_PID" ] && kill "$SAMPLER_PID" 2>/dev/null
  local p
  for p in "${IPERF_CLI_PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
  for p in "${IPERF_SRV_PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
  [ -n "$CTL_SRV_PID" ] && kill "$CTL_SRV_PID" 2>/dev/null
  tc qdisc del dev lo root 2>/dev/null
  if [ "$injected" = 1 ]; then
    LOG_DIR="$OUT" bash "$REPO/scripts/tcpmem_inject.sh" restore 2>/dev/null \
      || echo "WARN: tcp_mem 恢复失败, 现值 $(sysctl -n net.ipv4.tcp_mem 2>/dev/null || echo '?')"
  fi
  echo "[$(date -Iseconds)] 收尾完成, 产物: $OUT"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

[ "$(id -u)" = "0" ] || fatal "需要 root"
for t in iperf3 ss nstat tc sysctl; do command -v "$t" >/dev/null || fatal "缺工具: $t"; done
[ -x "$REPO/scripts/control_client" ] || fatal "control_client 缺失: $REPO/scripts/control_client"

echo "=== socket_reserve_ab leg=$LEG seed=$SEED streams=$NSTREAMS loss=$LOSS delay=${DELAY_MS}ms budget=$SOAK_DURATION"
echo "ENV kernel=$(uname -r) memtotal_kb=$(awk '/^MemTotal:/{print $2}' /proc/meminfo) cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)"

# 负载档位: 内核默认 wmem max 4MB (tcp.c:5363) 承不起预注册 8x16MB 算术, 按 tcp.sh balanced 档提为 16MB;
# rmem 32MB 即 v7.2 默认 (tcp.c:5364), 显式钉死防漂移。tcp_mem 阈值才是预注册注入变量。
# CC 钉 bbrplusv3 + unstick=1: 预注册 §2 与 C1b/C2' 同基建 (deb guest 默认 cc=bbr, R2 实测 DRS 64KB 钉板 rwnd_limited 84%).
sysctl -w net.ipv4.tcp_wmem='4096 65536 16777216' >/dev/null
sysctl -w net.ipv4.tcp_rmem='4096 131072 33554432' >/dev/null
sysctl -w net.ipv4.tcp_rcv_ssthresh_unstick=1 >/dev/null 2>&1 || echo "WARN: unstick=1 设置失败"
sysctl -w net.ipv4.tcp_congestion_control=bbrplusv3 >/dev/null 2>&1 || echo "WARN: CC=bbrplusv3 切换失败, 沿用 $(sysctl -n net.ipv4.tcp_congestion_control)"
echo "LOAD_PROFILE tcp_wmem=$(sysctl -n net.ipv4.tcp_wmem) tcp_rmem=$(sysctl -n net.ipv4.tcp_rmem)"

# lo 双腿 netem: root 直挂 (R2 实证 prio+u32 组合吞控制小包) + 关 lo 卸载
# (netem 标准配方: lo 上 TSO/GSO 大 skb 扰乱 netem 队列记账)
ethtool -K lo tso off gso off gro off 2>/dev/null || echo "WARN: lo 卸载关闭失败, netem 行为可能异常"
tc qdisc replace dev lo root netem delay "${DELAY_MS}ms" "${DELAY_MS}ms" loss "$LOSS" 2>/dev/null
tc qdisc show dev lo | grep -q netem \
  && echo "NETEM lo ${DELAY_MS}ms/${LOSS} 双腿(root)已加" \
  || echo "WARN: netem 未生效, RTT 微秒级 sndbuf 难以成长, 压力可能注不上"

nstat -az >"$OUT/nstat_before.txt" 2>/dev/null || fatal "nstat 不可用"

# guest 无 memcg socket 记账时 SO_RESERVE_MEM 走 sock.c EOPNOTSUPP 分支恒拒 (R3 实证池空闲也 -1):
# 挂 cgroup2 + 开 memory 控制器 + 把本 shell 移入子 cgroup (prereg §9.2 语义完整性核对)。失败则 WARN 继续 honestly FAIL。
CG_OK=0
if [ -f /sys/fs/cgroup/cgroup.subtree_control ] || mount -t cgroup2 none /sys/fs/cgroup 2>/dev/null; then
  if [ -f /sys/fs/cgroup/cgroup.subtree_control ]; then
    mkdir -p /sys/fs/cgroup/init
    # no-internal-process 约束: 先把 root 内进程挪进 init/ 再开控制器
    while read -r pid; do
      [ -n "$pid" ] && echo "$pid" > /sys/fs/cgroup/init/cgroup.procs 2>/dev/null
    done < /sys/fs/cgroup/cgroup.procs
    if echo +memory > /sys/fs/cgroup/cgroup.subtree_control 2>/dev/null; then
      mkdir -p /sys/fs/cgroup/init/ctl && echo $$ > /sys/fs/cgroup/init/ctl/cgroup.procs 2>/dev/null && CG_OK=1
    fi
  fi
fi
echo "MEMCG socket 记账 ok=$CG_OK controllers=$(cat /sys/fs/cgroup/cgroup.controllers 2>/dev/null || echo '?')"
[ "$CG_OK" = 1 ] || echo "WARN: memcg 未启用, SO_RESERVE_MEM 将 -EOPNOTSUPP (判据②前半必挂)"

"$REPO/scripts/control_client" --server --port "$CTL_PORT" >"$OUT/ctl-server.log" 2>&1 &
CTL_SRV_PID=$!
sleep 0.5
ss -ltn | grep -q ":$CTL_PORT " || fatal "控制流服务端未监听 :$CTL_PORT"

# --- 注入 (预注册 §4 公式, MemTotal 动态算) ---
INJ_OUT=$(LOG_DIR="$OUT" bash "$REPO/scripts/tcpmem_inject.sh" inject 2>&1) && rc=0 || rc=$?
echo "$INJ_OUT"
[ "$rc" = 0 ] || fatal "tcp_mem 注入失败 (exit=$rc)"
injected=1
ORIG_VAL=$(sed -n 's/^INJECT orig tcp_mem=//p' <<<"$INJ_OUT")
INJ_VAL=$(sed -n 's/^INJECT now tcp_mem=//p' <<<"$INJ_OUT")
TOTAL_PAGES=$(sed -n 's/.*MemTotal_pages=\([0-9]*\).*/\1/p' <<<"$INJ_OUT")

# --- 数据流: 每流独立端口 server (soak 教训: 单端口=假并发), 客户端 autotune 无 -w ---
for i in $(seq 1 "$NSTREAMS"); do
  p=$((IPERF_PORT + i))
  iperf3 -s -1 -p "$p" >"$OUT/iperf3-server-$p.log" 2>&1 &
  IPERF_SRV_PIDS+=("$!")
done
sleep 1
for i in $(seq 1 "$NSTREAMS"); do
  p=$((IPERF_PORT + i))
  pgrep -f "iperf3 -s -1 -p $p" >/dev/null || fatal "iperf3 server $p 未启动"
done
if [ "$LEG" = probe ]; then
  TOTAL_LOAD=$((LEG_A_SEC + SMOKE_SEC + 5))
else
  TOTAL_LOAD=$((LEG_A_SEC + 5))
fi
for i in $(seq 1 "$NSTREAMS"); do
  p=$((IPERF_PORT + i))
  iperf3 -c 127.0.0.1 -p "$p" -t "$TOTAL_LOAD" -J >"$OUT/iperf3-stream-$i.json" 2>&1 &
  IPERF_CLI_PIDS+=("$!")
done
echo "IPERF x$NSTREAMS 已启动 (${TOTAL_LOAD}s, ports $((IPERF_PORT + 1))-$((IPERF_PORT + NSTREAMS)))"

sampler() { # prereg §5: ss -tinm 每 0.5s; mem_snapshot 每 2s
  local end=$1 i=0
  while [ "$(date +%s)" -lt "$end" ]; do
    printf '@%s %s\n' "$(date +%s)" "$(date -Iseconds)" >>"$OUT/ss_timeline.txt"
    ss -tinm >>"$OUT/ss_timeline.txt" 2>/dev/null
    if [ $((i % 4)) -eq 0 ]; then mem_snapshot >>"$OUT/memory.jsonl" 2>/dev/null; fi
    i=$((i + 1))
    sleep 0.5
  done
}
ctl_ss_watch() { # 控制socket 聚焦采样: 固定本地端口 -> skmem tb (sndbuf) 断言证据
  local end=$(( $(date +%s) + $1 + 2 ))
  while [ "$(date +%s)" -lt "$end" ]; do
    printf '%s %s\n' "$(date +%s)" \
      "$(ss -Htmn state established "sport = :$2" 2>/dev/null | grep -o 'tb[0-9]*' | head -1)"
    sleep 0.5
  done
}

if [ "$LEG" = probe ]; then SAMPLE_END=$(( $(date +%s) + LEG_A_SEC + SMOKE_SEC + 15 )); else SAMPLE_END=$(( $(date +%s) + LEG_A_SEC + 15 )); fi
sampler "$SAMPLE_END" &
SAMPLER_PID=$!

run_ctl() { # $1=reserve 0/1  $2=duration  $3=bind_port  $4=logfile
  if [ "$1" = 1 ]; then
    "$REPO/scripts/control_client" --reserve --host 127.0.0.1 --port "$CTL_PORT" --bind-port "$3" --duration "$2" >"$4" 2>&1
  else
    "$REPO/scripts/control_client" --host 127.0.0.1 --port "$CTL_PORT" --bind-port "$3" --duration "$2" >"$4" 2>&1
  fi
}

# 控制流客户端都在负载起点启动: B 腿建链即预扣 SO_RESERVE_MEM (池空闲时 ret=0; 压力态预扣被内核
# sock_reserve_memory 拒 -ENOMEM, R2 实证) -> 握住连接穿过压力窗, smoke 窗口只做聚焦采样与断言。
HAS_A=0
HAS_B=0
case "$LEG" in
  probe) HAS_A=1; HAS_B=1 ;;
  A) HAS_A=1 ;;
  B) HAS_B=1 ;;
esac
CTL_A_PID=""
CTL_B_PID=""
echo "=== LOAD start $(date -Iseconds)"
if [ "$HAS_A" = 1 ]; then
  echo "=== LEG A (default ctl, ${LEG_A_SEC}s)"
  run_ctl 0 "$LEG_A_SEC" "$CLI_PORT_A" "$OUT/ctl-a.log" &
  CTL_A_PID=$!
fi
if [ "$HAS_B" = 1 ]; then
  if [ "$LEG" = probe ]; then B_TOTAL=$((LEG_A_SEC + SMOKE_SEC)); else B_TOTAL=$LEG_A_SEC; fi
  echo "=== LEG B (reserve ctl, ${B_TOTAL}s, 预扣在建链时=池空闲)"
  run_ctl 1 "$B_TOTAL" "$CLI_PORT_B" "$OUT/ctl-b.log" &
  CTL_B_PID=$!
fi
if [ "$HAS_A" = 1 ]; then
  wait "$CTL_A_PID" 2>/dev/null
  echo "=== LEG A done $(date -Iseconds)"
fi
nstat -az >"$OUT/nstat_after_A.txt" 2>/dev/null
SMOKE_WATCH=""
if [ "$HAS_B" = 1 ]; then
  if [ "$LEG" = probe ]; then
    echo "=== LEG B smoke window (${SMOKE_SEC}s 聚焦采样) $(date -Iseconds)"
    ctl_ss_watch "$SMOKE_SEC" "$CLI_PORT_B" >"$OUT/ctl_smoke_ss.txt" &
    SMOKE_WATCH=$!
  fi
  wait "$CTL_B_PID" 2>/dev/null
  [ -n "$SMOKE_WATCH" ] && wait "$SMOKE_WATCH" 2>/dev/null
  echo "=== LEG B done $(date -Iseconds)"
fi
nstat -az >"$OUT/nstat_after_B.txt" 2>/dev/null

for p in "${IPERF_CLI_PIDS[@]:-}"; do kill "$p" 2>/dev/null; done
[ -n "$SAMPLER_PID" ] && kill "$SAMPLER_PID" 2>/dev/null

# --- 每流末段吞吐 (报告素材) ---
: >"$OUT/streams_summary.txt"
for i in $(seq 1 "$NSTREAMS"); do
  bps=$(grep -oE '"bits_per_second":[[:space:]]*[0-9.]+' "$OUT/iperf3-stream-$i.json" 2>/dev/null | tail -1 | grep -oE '[0-9.]+$')
  echo "STREAM $i last_bps=${bps:-0}" >>"$OUT/streams_summary.txt"
done
cat "$OUT/streams_summary.txt"

# --- 判据计算 (prereg §4 注入有效性 + 探针判据 ②) ---
nv() { awk -v k="$1" '$1==k {print $2; exit}' "$2" 2>/dev/null; }
bp=$(nv TcpExtTCPMemoryPressures "$OUT/nstat_before.txt"); bp=${bp:-0}
ap=$(nv TcpExtTCPMemoryPressures "$OUT/nstat_after_A.txt"); ap=${ap:-0}
b2p=$(nv TcpExtTCPMemoryPressures "$OUT/nstat_after_B.txt"); b2p=${b2p:-0}
press_diff=$((b2p - bp))
bc=$(nv TcpExtTCPMemoryPressuresChrono "$OUT/nstat_before.txt"); bc=${bc:-0}
b2c=$(nv TcpExtTCPMemoryPressuresChrono "$OUT/nstat_after_B.txt"); b2c=${b2c:-0}
abort=$(nv TcpExtTCPAbortOnMemory "$OUT/nstat_after_B.txt"); abort=${abort:-0}
prune=$(nv TcpExtPruneCalled "$OUT/nstat_after_B.txt"); prune=${prune:-0}
coll=$(nv TcpExtTCPRcvCollapsed "$OUT/nstat_after_B.txt"); coll=${coll:-0}

crit1=FAIL
[ "$press_diff" -gt 0 ] && crit1=PASS

expect_tb=2097152 # SO_SNDBUF 内核记录 2x (prereg §9.2): 2 x 1MB; 判定 ±2KB
crit2="N/A(no-B-leg)"
snd_ret=""; mem_ret=""; const_val=""; tb_n=0; tb_bad=0; tb_vals=""
if [ "$HAS_B" = 1 ]; then
  snd_ret=$(grep -o 'sndbuf_ret=[-0-9]*' "$OUT/ctl-b.log" 2>/dev/null | head -1 | cut -d= -f2)
  mem_ret=$(grep -o 'reserve_ret=[-0-9]*' "$OUT/ctl-b.log" 2>/dev/null | head -1 | cut -d= -f2)
  const_val=$(grep -o 'SO_RESERVE_MEM=[0-9]*' "$OUT/ctl-b.log" 2>/dev/null | head -1 | cut -d= -f2)
  tb_vals=$(grep -o 'tb[0-9]*' "$OUT/ctl_smoke_ss.txt" 2>/dev/null | sort -u | tr '\n' ' ')
  tb_n=$(grep -o 'tb[0-9]*' "$OUT/ctl_smoke_ss.txt" 2>/dev/null | wc -l)
  tb_bad=$(grep -o 'tb[0-9]*' "$OUT/ctl_smoke_ss.txt" 2>/dev/null \
    | awk -v e="$expect_tb" '{v=substr($0,3)+0; if (v < e - 2048 || v > e + 2048) c++} END{print c+0}')
  crit2=FAIL
  if [ "${snd_ret:-}" = "0" ] && [ "${mem_ret:-}" = "0" ] && [ "$tb_n" -gt 0 ] && [ "$tb_bad" -eq 0 ]; then
    crit2=PASS
  fi
fi

verdict=FAIL
case "$LEG" in
  A) verdict=$crit1 ;;
  B | probe) [ "$crit1" = PASS ] && [ "$crit2" = PASS ] && verdict=PASS ;;
esac

{
  echo "=== PROBE VERDICT leg=$LEG seed=$SEED"
  echo "ENV kernel=$(uname -r) memtotal_pages=${TOTAL_PAGES:-?} tcp_mem_orig=${ORIG_VAL:-?} tcp_mem_injected=${INJ_VAL:-?}"
  echo "CRIT1_TCPMemoryPressures before=$bp after_A=$ap after_B=$b2p diff=$press_diff -> $crit1"
  echo "CRIT1_CHRONO before=$bc after=$b2c"
  echo "CRIT2_RESERVE const=${const_val:-?} sndbuf_ret=${snd_ret:-?} reserve_ret=${mem_ret:-?} tb_samples=$tb_n tb_bad=$tb_bad tb_values=[${tb_vals}] -> $crit2"
  echo "EXTRA TCPAbortOnMemory=$abort PruneCalled=$prune RcvCollapsed=$coll"
  grep '^SUMMARY' "$OUT/ctl-a.log" "$OUT/ctl-b.log" 2>/dev/null
  echo "CTL_A reqs=$(grep -c '^REQ' "$OUT/ctl-a.log" 2>/dev/null) events=$(grep -c 'EVENT' "$OUT/ctl-a.log" 2>/dev/null)"
  echo "CTL_B reqs=$(grep -c '^REQ' "$OUT/ctl-b.log" 2>/dev/null) events=$(grep -c 'EVENT' "$OUT/ctl-b.log" 2>/dev/null)"
  echo "VERDICT_PROBE: $verdict"
} | tee "$OUT/summary.txt"

[ "$verdict" = PASS ] || exit 1
exit 0
