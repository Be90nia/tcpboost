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
INJECT="${INJECT:-1}" # 1=正式轮注入 (prereg §6.2); 0=无注入对照 (§7 H3 副作用回归)
DSNDBUF_M="${DSNDBUF_M:-}" # 数据流 sndbuf 锁定 (MB): 空=autotune; v2 剂量=16 (8x16MB 真撞池, IP 修正令)
GATE_R="${GATE_R:-0}"      # 1=LEG=A 跑 GATE-R 病灶 gate (控制退化任一: aborts/请求失败/p95>=5s)
EXPECT_TB=2097152     # SO_SNDBUF 内核记录 2x (prereg §9.2): 2 x 1MB; 判定 ±2KB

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
  # 真身是 /proc/net/sockstat (soak24h 抄来的 /proc/sockstat 不存在 -> 恒 0); mem 按名取值
  tcpmem=$(awk '/^TCP:/{for (i = 1; i < NF; i++) if ($i == "mem") {print $(i + 1); exit}}' /proc/net/sockstat 2>/dev/null)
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

sampler() { # prereg §5: ss -tinm 每 0.5s; mem_snapshot 每 2s; $2=目录 (缺省 $OUT)
  local end=$1 dir=${2:-$OUT} i=0
  while [ "$(date +%s)" -lt "$end" ]; do
    printf '@%s %s\n' "$(date +%s)" "$(date -Iseconds)" >>"$dir/ss_timeline.txt"
    ss -tinm >>"$dir/ss_timeline.txt" 2>/dev/null
    if [ $((i % 4)) -eq 0 ]; then mem_snapshot >>"$dir/memory.jsonl" 2>/dev/null; fi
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
run_ctl() { # $1=reserve 0/1  $2=duration  $3=bind_port  $4=logfile
  if [ "$1" = 1 ]; then
    "$REPO/scripts/control_client" --reserve --host 127.0.0.1 --port "$CTL_PORT" --bind-port "$3" --duration "$2" >"$4" 2>&1
  else
    "$REPO/scripts/control_client" --host 127.0.0.1 --port "$CTL_PORT" --bind-port "$3" --duration "$2" >"$4" 2>&1
  fi
}

# ============ 正式轮 (LEG=formal): 3 种子 x {A,B} BA 交替, 单 guest 串行 6 腿 (prereg §6.2) ============
# INJECT=0 同结构无注入对照 = §7 H3 副作用回归 (出 VERDICT_H3)。判据阈值全部按 prereg §1, 不改。
if [ "$LEG" = formal ]; then
  for t in jq; do command -v "$t" >/dev/null || fatal "缺工具: $t"; done
  LEG_PLAN="B:1 A:1 A:2 B:2 B:3 A:3" # 种子钉死常量 (prereg §5); BA/AB/BA 交替消时段偏差
  echo "FORMAL plan=($LEG_PLAN) inject=$INJECT streams=$NSTREAMS pages_div=${PAGES_DIV:-24} leg=${LEG_A_SEC}s"
  : >"$OUT/formal_metrics.txt"
  legno=0
  for spec in $LEG_PLAN; do
    legno=$((legno + 1))
    l=${spec%%:*}
    s=${spec##*:}
    DIR="$OUT/leg$legno-$l-s$s"
    mkdir -p "$DIR"
    IPERF_SRV_PIDS=()
    IPERF_CLI_PIDS=()
    echo "=== LEG$legno $l seed=$s start $(date -Iseconds)"
    nstat -az >"$DIR/nstat_before.txt" 2>/dev/null
    if [ "$INJECT" = 1 ]; then
      INJ_OUT=$(LOG_DIR="$OUT" bash "$REPO/scripts/tcpmem_inject.sh" inject 2>&1) && lrc=0 || lrc=$?
      echo "$INJ_OUT"
      [ "$lrc" = 0 ] || fatal "tcp_mem 注入失败 (leg$legno exit=$lrc)"
      injected=1
    fi
    for i in $(seq 1 "$NSTREAMS"); do
      p=$((IPERF_PORT + i))
      iperf3 -s -1 -p "$p" >"$DIR/iperf3-server-$p.log" 2>&1 &
      IPERF_SRV_PIDS+=("$!")
    done
    sleep 1
    for i in $(seq 1 "$NSTREAMS"); do
      p=$((IPERF_PORT + i))
      pgrep -f "iperf3 -s -1 -p $p" >/dev/null || fatal "iperf3 server $p 未启动 (leg$legno)"
    done
    for i in $(seq 1 "$NSTREAMS"); do
      p=$((IPERF_PORT + i))
      # stderr 分流: 混进 json 的 iperf_errexit 尾行会让 jq 解析失败 -> total=0 (正式轮 R1/R2 死因)
      iperf3 -c 127.0.0.1 -p "$p" ${DSNDBUF_M:+-w "${DSNDBUF_M}M"} -t "$((LEG_A_SEC + 5))" -J >"$DIR/iperf3-stream-$i.json" 2>"$DIR/iperf3-stream-$i.err" &
      IPERF_CLI_PIDS+=("$!")
    done
    sampler "$(( $(date +%s) + LEG_A_SEC + 16 ))" "$DIR" &
    leg_sampler=$!
    bwatch=""
    if [ "$l" = A ]; then
      run_ctl 0 "$LEG_A_SEC" "$CLI_PORT_A" "$DIR/ctl.log" &
      ctlpid=$!
    else
      ctl_ss_watch "$LEG_A_SEC" "$CLI_PORT_B" >"$DIR/ctl_smoke_ss.txt" &
      bwatch=$!
      run_ctl 1 "$LEG_A_SEC" "$CLI_PORT_B" "$DIR/ctl.log" &
      ctlpid=$!
    fi
    wait "$ctlpid" 2>/dev/null
    if [ -n "$bwatch" ]; then wait "$bwatch" 2>/dev/null; fi
    # iperf (-t LEG+5) 自然跑完再收: 腿内中杀会使 JSON 无 end 段 -> total=0 (正式轮 R1 死因), 且 A/B 腿对齐
    sleep 5
    for p in "${IPERF_CLI_PIDS[@]:-}"; do kill "$p" 2>/dev/null; done
    kill "$leg_sampler" 2>/dev/null
    sleep 2
    nstat -az >"$DIR/nstat_after.txt" 2>/dev/null
    if [ "$injected" = 1 ]; then
      LOG_DIR="$OUT" bash "$REPO/scripts/tcpmem_inject.sh" restore 2>&1 | tail -1
      injected=0
    fi
    sum=$(grep '^SUMMARY' "$DIR/ctl.log" 2>/dev/null | tail -1)
    reqs=$(sed -n 's/.*requests=\([0-9]*\).*/\1/p' <<<"$sum"); reqs=${reqs:-0}
    disc=$(sed -n 's/.*disconnects=\([0-9]*\).*/\1/p' <<<"$sum"); disc=${disc:-0}
    maxms=$(sed -n 's/.*max_ms=\([-0-9]*\).*/\1/p' <<<"$sum"); maxms=${maxms:--1}
    avgms=$(sed -n 's/.*avg_ms=\([-0-9]*\).*/\1/p' <<<"$sum"); avgms=${avgms:--1}
    p99=$(grep -o 'ms=[0-9]*' "$DIR/ctl.log" 2>/dev/null | grep -o '[0-9]*$' | sort -n | awk '{a[NR]=$1} END{if (NR>0) print a[int((NR*99+99)/100)]}')
    p99=${p99:--1}
    total_bytes=0
    for i in $(seq 1 "$NSTREAMS"); do
      b=$(jq -r '.end.sum_sent.bytes // 0' "$DIR/iperf3-stream-$i.json" 2>/dev/null)
      case "$b" in '' | *[!0-9]*) b=0 ;; esac
      if [ "$b" = 0 ]; then # jq 兜底: 直接抓 sum_sent 块首 bytes
        b=$(sed -n '/"sum_sent"/,/"sender"/s/.*"bytes": *\([0-9]*\).*/\1/p' "$DIR/iperf3-stream-$i.json" 2>/dev/null | head -1)
        case "$b" in '' | *[!0-9]*) b=0 ;; esac
      fi
      total_bytes=$((total_bytes + b))
    done
    tb_n=0
    tb_bad=0
    if [ "$l" = B ]; then
      tb_n=$(grep -o 'tb[0-9]*' "$DIR/ctl_smoke_ss.txt" 2>/dev/null | wc -l)
      tb_bad=$(grep -o 'tb[0-9]*' "$DIR/ctl_smoke_ss.txt" 2>/dev/null | awk -v e="$EXPECT_TB" '{v=substr($0,3)+0; if (v < e - 2048 || v > e + 2048) c++} END{print c+0}')
    fi
    mem_peak=$(sed -n 's/.*"tcp_mem_pages":\([0-9]*\).*/\1/p' "$DIR/memory.jsonl" 2>/dev/null | sort -n | tail -1)
    mem_peak=${mem_peak:-0}
    pb=$(nv TcpExtTCPMemoryPressures "$DIR/nstat_before.txt"); pb=${pb:-0}
    pa=$(nv TcpExtTCPMemoryPressures "$DIR/nstat_after.txt"); pa=${pa:-0}
    cb=$(nv TcpExtTCPMemoryPressuresChrono "$DIR/nstat_before.txt"); cb=${cb:-0}
    ca=$(nv TcpExtTCPMemoryPressuresChrono "$DIR/nstat_after.txt"); ca=${ca:-0}
    ab=$(nv TcpExtTCPAbortOnMemory "$DIR/nstat_after.txt"); ab=${ab:-0}
    echo "LEG n=$legno leg=$l seed=$s pressures_diff=$((pa - pb)) chrono_diff=$((ca - cb)) aborts=$ab reqs=$reqs disc=$disc max_ms=$maxms avg_ms=$avgms p99_ms=$p99 total_bytes=$total_bytes tb_n=$tb_n tb_bad=$tb_bad mem_tcp_pages_peak=$mem_peak inject=$INJECT" | tee -a "$OUT/formal_metrics.txt"
    [ "$legno" -lt 6 ] && { echo "COOL 30s (prereg §5 间隔)"; sleep 30; }
  done

  mrow() { grep "^LEG .*leg=$1 seed=$2 " "$OUT/formal_metrics.txt"; }
  mfield() { sed -n "s/.*$2=\([-0-9]*\).*/\1/p" <<<"$1"; }
  h1=PASS
  h2=PASS
  h4=PASS
  h3=PASS
  det_h1=""
  det_h2=""
  det_h3=""
  for s in 1 2 3; do
    ra=$(mrow A "$s")
    rb=$(mrow B "$s")
    a_abort=$(mfield "$ra" aborts); a_max=$(mfield "$ra" max_ms); a_disc=$(mfield "$ra" disc); a_req=$(mfield "$ra" reqs); a_p99=$(mfield "$ra" p99_ms); a_tot=$(mfield "$ra" total_bytes); a_mem=$(mfield "$ra" mem_tcp_pages_peak)
    b_disc=$(mfield "$rb" disc); b_max=$(mfield "$rb" max_ms); b_req=$(mfield "$rb" reqs); b_p99=$(mfield "$rb" p99_ms); b_tot=$(mfield "$rb" total_bytes); b_mem=$(mfield "$rb" mem_tcp_pages_peak); b_tbn=$(mfield "$rb" tb_n); b_tbb=$(mfield "$rb" tb_bad)
    # H1 (prereg §1): A 腿压力可见 (TCPAbortOnMemory>=1 或控制延迟>=5s 或断连>=1) 且 B 腿保护 (RST=0 且延迟<2s)
    if ! { [ "$a_abort" -ge 1 ] || [ "$a_max" -ge 5000 ] || [ "$a_disc" -ge 1 ]; } || ! { [ "$b_disc" -eq 0 ] && [ "$b_max" -lt 2000 ] && [ "$b_req" -gt 0 ]; }; then
      h1=FAIL
      det_h1="$det_h1 s$s[A:abort=$a_abort,max=$a_max,disc=$a_disc,req=$a_req|B:disc=$b_disc,max=$b_max,req=$b_req]"
    fi
    # H2: B 腿数据 total <= A 腿 total x 1.05
    ratio=0
    [ "$a_tot" -gt 0 ] && ratio=$((b_tot * 100 / a_tot))
    det_h2="$det_h2 s$s[A=${a_tot} B=${b_tot} ratio=${ratio}%]"
    [ "$ratio" -gt 105 ] && h2=FAIL
    # H4: B 腿 ss 全程 tb == 锁定值 ±2KB
    { [ "$b_tbn" -gt 0 ] && [ "$b_tbb" -eq 0 ]; } || h4=FAIL
    # H3 (仅无注入对照 job): 控 p99 差 <10%、数据 total 差 <2%、tcp_mem_pages 峰值差 <10%
    if [ "$INJECT" = 0 ]; then
      p99d=$(( (b_p99 - a_p99) * 100 / (a_p99 > 0 ? a_p99 : 1) )); p99d=$(( p99d < 0 ? -p99d : p99d ))
      totd=$(( (b_tot - a_tot) * 100 / (a_tot > 0 ? a_tot : 1) )); totd=$(( totd < 0 ? -totd : totd ))
      memd=$(( (b_mem - a_mem) * 100 / (a_mem > 0 ? a_mem : 1) )); memd=$(( memd < 0 ? -memd : memd ))
      det_h3="$det_h3 s$s[p99=${a_p99}/${b_p99}(${p99d}%) tot=${a_tot}/${b_tot}(${totd}%) mem=${a_mem}/${b_mem}(${memd}%)]"
      { [ "$p99d" -lt 10 ] && [ "$totd" -lt 2 ] && [ "$memd" -lt 10 ]; } || h3=FAIL
    fi
  done
  if [ "$INJECT" = 1 ]; then
    fv=FAIL
    { [ "$h1" = PASS ] && [ "$h2" = PASS ] && [ "$h4" = PASS ]; } && fv=PASS
    {
      echo "=== FORMAL VERDICT inject=$INJECT (H3 由无注入对照 job 出 VERDICT_H3)"
      cat "$OUT/formal_metrics.txt"
      echo "H1=$h1 det=[$det_h1]"
      echo "H2=$h2 det=[$det_h2]"
      echo "H4=$h4"
      echo "VERDICT_FORMAL: $fv"
    } | tee "$OUT/summary.txt"
    [ "$fv" = PASS ] || exit 1
  else
    {
      echo "=== H3 REGRESSION (no inject, prereg §7)"
      cat "$OUT/formal_metrics.txt"
      echo "H3=$h3 det=[$det_h3]"
      echo "VERDICT_H3: $h3"
    } | tee "$OUT/summary.txt"
    [ "$h3" = PASS ] || exit 1
  fi
  exit 0
fi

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
  iperf3 -c 127.0.0.1 -p "$p" ${DSNDBUF_M:+-w "${DSNDBUF_M}M"} -t "$TOTAL_LOAD" -J >"$OUT/iperf3-stream-$i.json" 2>&1 &
  IPERF_CLI_PIDS+=("$!")
done
echo "IPERF x$NSTREAMS 已启动 (${TOTAL_LOAD}s, ports $((IPERF_PORT + 1))-$((IPERF_PORT + NSTREAMS)))"

if [ "$LEG" = probe ]; then SAMPLE_END=$(( $(date +%s) + LEG_A_SEC + SMOKE_SEC + 15 )); else SAMPLE_END=$(( $(date +%s) + LEG_A_SEC + 15 )); fi
sampler "$SAMPLE_END" &
SAMPLER_PID=$!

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

# ============ GATE-R (v2 剂量病灶 gate, 修正令): A 腿 5150 页级剂量下控制退化任一 -> 病灶实锤 ============
if [ "${GATE_R:-0}" = 1 ] && [ "$LEG" = A ]; then
  ctl_fail=$(grep -c 'EVENT disconnect\|EVENT connect_fail\|EVENT write_fail\|EVENT corrupt_echo' "$OUT/ctl-a.log" 2>/dev/null)
  ctl_fail=${ctl_fail:-0}
  p95=$(grep -o 'ms=[0-9]*' "$OUT/ctl-a.log" 2>/dev/null | grep -o '[0-9]*$' | sort -n | awk '{a[NR]=$1} END{if (NR>0) print a[int((NR*95+99)/100)]}')
  p95=${p95:--1}
  ab_a=$(nv TcpExtTCPAbortOnMemory "$OUT/nstat_after_A.txt"); ab_a=${ab_a:-0}
  gr=NO
  { [ "$ab_a" -ge 1 ] || [ "$ctl_fail" -ge 1 ] || [ "$p95" -ge 5000 ]; } && gr=YES
  {
    echo "=== GATE-R (v2 剂量: pages_div=${PAGES_DIV:-24} sndbuf=${DSNDBUF_M:-off}M streams=$NSTREAMS) ==="
    echo "GATE_R aborts=$ab_a ctl_fail=$ctl_fail ctl_p95_ms=$p95 pressures_before=$bp after_A=$ap"
    if [ "$gr" = YES ]; then
      echo "GATE_R_VERDICT: DISEASE_CONFIRMED (控制退化实锤, 进 B 腿对比)"
    else
      echo "GATE_R_VERDICT: PARKED_FINAL (5150 页剂量下控制流全程零退化, 真无病灶, 不再重试)"
    fi
  } | tee "$OUT/summary_gate_r.txt"
  exit 0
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
