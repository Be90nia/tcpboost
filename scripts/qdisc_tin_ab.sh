#!/bin/bash
# scripts/qdisc_tin_ab.sh — qdisc 类别 tin A/B 探针 (prereg docs/prereg-qdisc-tin-ab.md)
# 派生自 scripts/aqm_ab_test.sh (yve, feature/aqm-ab-ci@4bf56c5): 拓扑/容量校准/腿框架/五轮修复链
# (纯 egress 拓扑不串 netem / netem 选项不引号 / 固定 75ms 单向不抖动 / tee 死锁禁裸 wait / netem 串链撤离)
# 原样继承; yve 原文件语义不动 (本文件是独立扩展, 不改 yve)。
#
# 本实验新增 (prereg §2):
#   - 控制流角色: control_client 每 2s 请求-响应 (--tos CS6 0xC0 打标), echo 服务端 fork 并发化;
#   - 臂扩展: cake3 = `cake bandwidth $SHAPE diffserv3` (数据流 iperf3 TOS 默认 0 -> BE tin);
#   - H0 病灶 gate (§3, 钉死): fq 基线腿控制流 p50<=225ms 且 p95<=350ms 且无挤压签名 -> GATE_PARKED;
#   - cake3 60s smoke: tc -s tin 计数验证控制包进 Latency tin (打标生效判据, 失败修 <=3 轮)。
# MODE=probe (本单): fq gate 腿 + cake3 smoke。MODE=formal (预留): ARMS x loss/clean 全矩阵。
# env (vng 命令行烤入, guest 不继承宿主 env):
#   MODE probe|formal  LEG_SEC gate 腿秒数(默认 1200)  SMOKE_SEC smoke 秒数(默认 60)
#   SHAPE_REQ 请求限速(默认 200Mbit, TCG 容量不足自动下调)  RTT_HALF_MS(默认 75)  LOSS_PCT(默认 0.5)
#   BYTES 单流字节(默认 12.5M)  REPO 仓库路径(workflow 烤入)  OUT 输出目录
set -u

MODE="${MODE:-probe}"
# 时长解析: 30m/1800s/2h/裸秒 (workflow 的 soak_duration 默认 '30m', atoi 会截成 30 秒)
parse_sec() {
  case "$1" in
    *m) echo $(( ${1%m} * 60 )) ;;
    *h) echo $(( ${1%h} * 3600 )) ;;
    *s) echo "${1%s}" ;;
    *) echo "$1" ;;
  esac
}
GATE_LEG_SEC=$(parse_sec "${LEG_SEC:-1200}")
SMOKE_SEC=$(parse_sec "${SMOKE_SEC:-60}")
ARMS="${ARMS:-fq cake3}" # 预留正式轮; probe 模式只用 fq(gate) + cake3(smoke)
BYTES="${BYTES:-12.5M}"
SHAPE_REQ="${SHAPE_REQ:-200Mbit}"
RTT_HALF_MS="${RTT_HALF_MS:-75}"
LOSS_PCT="${LOSS_PCT:-0.5}"
CTL_PORT=7600
REPO="${REPO:?REPO 未设 (workflow 烤入)}"
OUT="${OUT:-/var/log/tcpboost-soak/qdisc_tin}"
LOGS="$OUT/logs"
DATA="$OUT/data"
SRV_IP=10.0.1.1
PERFLOW_TIMEOUT=300
mkdir -p "$LOGS" "$DATA"
exec > >(tee -a "$LOGS/harness.log") 2>&1

SHAPE=0   # 校准后的实际限速 Mbit
fail() { echo "FATAL: $*"; exit 3; }

# RTT 相关钉死阈值 (prereg §3): PARKED p50<=1.5xRTT=225ms, p95<=2xRTT+50=350ms;
# 挤压签名操作化: 批窗口内 median>225 或 p95>350 或任一批次起始 15s 窗 median>2xRTT=300ms
# (具体倍数硬编码在 gate_eval 的 python 内, 由 RTT_HALF_MS 推导)

qdisc_reset() {
  ip netns exec ns_srv tc qdisc del dev ve_s root 2>/dev/null
  tc qdisc del dev v_c root 2>/dev/null
  tc qdisc del dev v_s root 2>/dev/null
}

cleanup() {
  pkill -x iperf3 2>/dev/null
  [ -n "${CTL_SRV_PID:-}" ] && kill "$CTL_SRV_PID" 2>/dev/null
  pkill -f "control_client --server" 2>/dev/null
  ip netns del ns_srv 2>/dev/null
  ip netns del ns_cli 2>/dev/null
  ip link del v_s 2>/dev/null
  ip link del v_c 2>/dev/null
}
trap cleanup EXIT

dump_diag() {
  echo "--- diag dump ---"
  ip -br link 2>&1
  ip route 2>&1
  ip netns exec ns_cli ip route 2>&1
  ip netns exec ns_cli ss -tin 2>&1 | head -20
  tc -s qdisc show dev v_c 2>&1
  tc -s qdisc show dev v_s 2>&1
  ip netns exec ns_srv tc -s qdisc show dev ve_s 2>&1
  echo "--- diag end ---"
}

# 臂名 -> 被测 qdisc tc 参数 (cake3 = diffserv3 三 tin, 数据流 TOS 0 -> BE tin)
qdisc_args_for() {
  case "$1" in
    fq) echo "fq" ;;
    cake3) echo "cake bandwidth ${SHAPE}Mbit diffserv3" ;;
    cake0) echo "cake bandwidth ${SHAPE}Mbit besteffort" ;;
    fq_codel) echo "fq_codel" ;;
    cake) echo "cake" ;;
    *) fail "未知臂 $1" ;;
  esac
}

# 一个 batch: 8 并发 iperf3 下载各 BYTES (默认 TOS=0 -> BE tin), 追加 CSV, stdout 出聚合 Mbps
# 相对 yve 的新增: 批墙钟窗口追加 batch_times.txt (H0 挤压签名 = 控制延迟 x 批窗口相关性)
run_batch() {
  local bl="$1" csv="$2" t0 pids="" i port out part
  part=$(mktemp)
  t0=$(date +%s)
  for i in 0 1 2 3 4 5 6 7; do
    port=$((5201 + i))
    (
      out=$(timeout -k 5 "$PERFLOW_TIMEOUT" ip netns exec ns_cli iperf3 -c "$SRV_IP" -p "$port" -R -n "$BYTES" -J 2>/dev/null)
      if [ -n "$out" ]; then
        printf '%s' "$out" | jq -r --arg b "$bl" --argjson f "$i" --argjson t0 "$t0" --argjson t1 "$(date +%s)" \
          '[$b, $f, (.end.sum_received.seconds // ($t1 - $t0)), ((.end.sum_received.bits_per_second // 0) / 1000000), (.end.sum_sent.retransmits // -1)] | @csv'
      else
        awk -v b="$bl" -v f="$i" -v t="$PERFLOW_TIMEOUT" 'BEGIN{printf "%s,%d,%d,%.3f,-2\n", b, f, t, 800/t}'
      fi
    ) >> "$part" &
    pids="$pids $!"
  done
  wait $pids
  if [ "$csv" != "-" ]; then
    [ -f "$csv" ] || echo "batch,flow,secs,mbps,retrans" > "$csv"
    cat "$part" >> "$csv"
    echo "$bl $t0 $(date +%s)" >> "$DATA/batch_times.txt"
  fi
  awk -F, 'NR>1 && $4+0>0 {s+=$4} END{printf "%.1f", s+0}' "$part"
  rm -f "$part"
}

# 腿内控制流: ns_cli 起 marked 客户端 (持久连接, 每 2s 请求-响应), 前台等完
run_control() { # $1=duration  $2=logfile
  ip netns exec ns_cli "$REPO/scripts/control_client" --tos --host "$SRV_IP" \
    --port "$CTL_PORT" --bind-port 7601 --duration "$1" >"$2" 2>&1
}

run_leg() { # $1=ARM  $2=LEG(loss|clean)  $3=LEGSEC  $4=TAG
  local ARM=$1 LEG=$2 LEGSEC=$3 TAG=$4
  local PID_PING PID_SS PID_TC
  local -a qargs
  read -r -a qargs <<< "$(qdisc_args_for "$ARM")"
  local data_netem="delay ${RTT_HALF_MS}ms limit 10000"
  [ "$LEG" = loss ] && data_netem="delay ${RTT_HALF_MS}ms loss ${LOSS_PCT}% limit 10000"
  echo "--- leg $TAG start $(date +%s) ---"
  qdisc_reset
  if ! { tc qdisc add dev v_c root netem $data_netem \
         && tc qdisc add dev v_s root netem delay ${RTT_HALF_MS}ms limit 10000; }; then
    fail "netem 建立失败 $TAG"
  fi
  # 瓶颈在 ve_s (ns_srv 数据出口): tbf 优先, 拒绝子 graft 时回落 htb (队列真落在被测 qdisc)
  local graft=tbf
  if ip netns exec ns_srv tc qdisc add dev ve_s root handle 1: tbf rate "${SHAPE}Mbit" burst 256kb latency 1000ms 2>/dev/null \
     && ip netns exec ns_srv tc qdisc add dev ve_s parent 1:1 handle 10: "${qargs[@]}" 2>/dev/null; then
    :
  else
    qdisc_reset
    tc qdisc add dev v_c root netem $data_netem || fail "netem 重建失败 $TAG"
    tc qdisc add dev v_s root netem delay ${RTT_HALF_MS}ms limit 10000 || fail "v_s netem 重建失败 $TAG"
    ip netns exec ns_srv tc qdisc add dev ve_s root handle 1: htb default 1 || fail "htb root $TAG"
    ip netns exec ns_srv tc qdisc add dev ve_s parent 1: classid 1:1 htb rate "${SHAPE}Mbit" burst 1mb || fail "htb class $TAG"
    ip netns exec ns_srv tc qdisc add dev ve_s parent 1:1 handle 10: "${qargs[@]}" || fail "被测 qdisc $ARM $TAG"
    graft=htb
  fi
  # 连通性 fail-fast: ICMP + 2s TCP 预检 (SYN 黑洞教训: 诊断后即停, 不烧腿)
  ip netns exec ns_cli ping -c 3 -i 0.3 -W 2 "$SRV_IP" > "$LOGS/ping_base_$TAG.txt" 2>&1 \
    || { dump_diag; fail "ICMP base ping 失败 $TAG"; }
  timeout 15 ip netns exec ns_cli iperf3 -c "$SRV_IP" -p 5201 -R -t 2 -J > "$LOGS/probe_$TAG.json" 2>&1 \
    || { dump_diag; fail "TCP 探针失败 $TAG"; }

  ip netns exec ns_cli ping -i 0.2 -D "$SRV_IP" > "$LOGS/ping_$TAG.txt" 2>&1 &
  PID_PING=$!
  ( while :; do echo "=== $(date +%s)"; ip netns exec ns_cli ss -tin dst "$SRV_IP"; sleep 5; done ) > "$LOGS/ss_$TAG.txt" 2>&1 &
  PID_SS=$!
  ( while :; do echo "=== $(date +%s)"; ip netns exec ns_srv tc -s qdisc show dev ve_s; sleep 30; done ) > "$LOGS/tc_$TAG.txt" 2>&1 &
  PID_TC=$!

  local CSV="$DATA/$TAG.csv" deadline b=0 nrows ctl_pid
  deadline=$(( $(date +%s) + LEGSEC ))
  # 控制流与数据批并行: gate 采的就是负载下的控制延迟 (串行跑 = 采不到挤压, H0 失真)
  run_control "$LEGSEC" "$LOGS/ctl_$TAG.log" &
  ctl_pid=$!
  while [ "$(date +%s)" -lt "$deadline" ]; do
    b=$((b + 1))
    run_batch "$b" "$CSV"
  done
  wait "$ctl_pid" 2>/dev/null
  kill "$PID_PING" "$PID_SS" "$PID_TC" 2>/dev/null
  # 禁裸 wait: 会等 exec> >(tee) 的 tee 子进程 (等 stdout EOF) -> 死锁 (yve run 39039732757 实证)
  sleep 1
  ip netns exec ns_srv tc -s qdisc show dev ve_s > "$LOGS/tc_final_$TAG.txt" 2>&1
  nrows=$(wc -l < "$CSV")
  [ "$nrows" -gt 8 ] || { dump_diag; fail "leg $TAG 产出不足 1 批"; }
  ctl_ok=$(grep -c '^REQ' "$LOGS/ctl_$TAG.log" 2>/dev/null)
  [ "${ctl_ok:-0}" -ge 60 ] || { dump_diag; fail "leg $TAG 控制流样本不足 60 (得 ${ctl_ok:-0})"; }
  qdisc_reset
  sleep 5
  echo "--- leg $TAG done batches=$((nrows - 1)) ctl_samples=$ctl_ok graft=$graft ---"
}

gate_eval() { # GATE-T 病灶 gate (v2 修正令: p95<=250 p99<=400 挤压零; 阈值钉死): ctl log + batch 窗口 + CSV 满载 -> GATE_VERDICT
  python3 - "$LOGS/ctl_fq_gate.log" "$DATA/batch_times_gate.txt" "$OUT/summary.txt" "$RTT_HALF_MS" "$SHAPE" "$DATA" <<'PYEOF'
import os, sys, re

ctl, btf, outp, rtt_half, shape, data_dir = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4]), float(sys.argv[5]), sys.argv[6]
rtt = rtt_half * 2  # 150ms
spikems = 2.0 * rtt  # 300

reqs = []
if os.path.exists(ctl):
    for ln in open(ctl, errors='ignore'):
        m = re.match(r'REQ seq=(\d+) ms=(\d+) t=(\d+)', ln)
        if m:
            reqs.append((int(m.group(3)), int(m.group(2))))
batches = []
if os.path.exists(btf):
    for ln in open(btf, errors='ignore'):
        parts = ln.split()
        if len(parts) == 3:
            batches.append((int(parts[1]), int(parts[2])))

def pct(v, q):
    if not v:
        return float('nan')
    s = sorted(v)
    return s[min(len(s) - 1, int(len(s) * q))]

delays = [d for _, d in reqs]
p50, p95, p99 = pct(delays, .50), pct(delays, .95), pct(delays, .99)

def in_win(t, a, b):
    return a <= t < b

inb = [d for t, d in reqs if any(in_win(t, a, b) for a, b in batches)]
ib_p50, ib_p95, ib_p99 = pct(inb, .50), pct(inb, .95), pct(inb, .99)
# 批起始挤压: 每批前 15s 窗口内控制请求 median > 2xRTT
spikes = 0
for a, _ in batches:
    w = [d for t, d in reqs if a <= t < a + 15]
    if w and pct(w, .50) > spikems:
        spikes += 1

# v2 GATE-T (修正令钉死): p95<=250 且 p99<=400 且挤压签名零 (RR 等待伤尾, 用 p95/p99 不用 p50)
p95g, p99g = 250.0, 400.0
squeeze = (len(inb) > 0 and (ib_p95 > p95g or ib_p99 > p99g)) or spikes > 0
parked = len(delays) >= 60 and p95 <= p95g and p99 <= p99g and not squeeze

lines = [
    f'GATE p50={p50:.0f}ms p95={p95:.0f}ms (gate<={p95g:.0f}) p99={p99:.0f}ms (gate<={p99g:.0f}) samples={len(delays)}',
    f'GATE in-batch p95={ib_p95:.0f}ms p99={ib_p99:.0f}ms (in-batch n={len(inb)})',
    f'GATE batch_start_spikes={spikes} (win median>{spikems:.0f}ms 签名)',
]
# 数据流满载检查: 批 total 中位数 vs 瓶颈 SHAPE ±10% (单种子探针的满载成立判据)
tot_rows = []
csvp = os.path.join(data_dir, 'fq_gate.csv')
if os.path.exists(csvp):
    bt = {}
    for ln in open(csvp, errors='ignore'):
        parts = ln.strip().split(',')
        if len(parts) == 5 and parts[0] != 'batch':
            try:
                bt.setdefault(parts[0], 0.0)
                bt[parts[0]] += float(parts[3])
            except ValueError:
                pass
    tot_rows = sorted(bt.values())
tot_med = pct(tot_rows, .50)
if tot_med == tot_med and tot_med > 0:
    lo, hi = shape * 0.9, shape * 1.1
    sat = 'OK' if lo <= tot_med <= hi else 'UNDER'
    lines.append(f'LOAD batch_total_median={tot_med:.1f}Mbps (瓶颈 {shape}Mbit ±10% = {lo:.0f}-{hi:.0f}) -> 满载 {sat}')
else:
    lines.append('LOAD batch_total_median=nan (无 CSV 数据, 满载未证)')
if parked:
    lines.append('GATE_VERDICT: GATE_PARKED (fq+EDT 已保护控制流尾延迟, 病灶不存在, 方向 PARKED 终审)')
else:
    lines.append('GATE_VERDICT: GATE_CONTINUE (尾延迟超标, 进三臂正式对比 fq/cake3/fq_codel)')
report = '\n'.join(lines)
print(report)
with open(outp, 'a') as fh:
    fh.write(report + '\n')
sys.exit(0)
PYEOF
}

# ============ 预检 ============
for m in sch_netem sch_tbf sch_fq sch_fq_codel sch_cake; do
  modprobe "$m" 2>/dev/null || fail "内核模块 $m 不可用 (未编入本内核)"
done
echo "modules: sch_netem/sch_tbf/sch_fq/fq_codel/cake 全部 OK"
for b in tc ip ss ping jq python3 ethtool iperf3; do
  command -v "$b" >/dev/null 2>&1 || fail "二进制 $b 缺失"
done
[ -x "$REPO/scripts/control_client" ] || fail "control_client 缺失: $REPO/scripts/control_client"
sysctl -qw net.ipv4.ip_forward=1 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0 \
  || fail "sysctl (ip_forward/rp_filter)"
echo "uname -r = $(uname -r)"

# ============ 拓扑 (yve 原样: 双 netns 路由, 被测 qdisc 在瓶颈 ve_s egress) ============
pkill -x iperf3 2>/dev/null
ip netns add ns_srv || fail "netns ns_srv"
ip netns add ns_cli || fail "netns ns_cli"
ip link add v_s type veth peer name ve_s || fail "veth v_s"
ip link add v_c type veth peer name ve_c || fail "veth v_c"
ip link set ve_s netns ns_srv
ip link set ve_c netns ns_cli
ip addr add 10.0.1.254/24 dev v_s
ip addr add 10.0.2.254/24 dev v_c
ip link set v_s up
ip link set v_c up
ip netns exec ns_srv ip addr add 10.0.1.1/24 dev ve_s
ip netns exec ns_cli ip addr add 10.0.2.1/24 dev ve_c
ip netns exec ns_srv ip link set ve_s up
ip netns exec ns_cli ip link set ve_c up
ip netns exec ns_srv ip link set lo up
ip netns exec ns_cli ip link set lo up
ip netns exec ns_srv ip route add default via 10.0.1.254
ip netns exec ns_cli ip route add default via 10.0.2.254

# v2 修正令: GSO/TSO 保持内核默认 ON (打满瓶颈需要大段; yve 关卸载是 AQM 粒度需要, 本实验不要)
for d in v_s v_c; do
  tso=$(ethtool -k "$d" 2>/dev/null | awk '/^tcp-segmentation-offload:/{print $2}')
  gso=$(ethtool -k "$d" 2>/dev/null | awk '/^generic-segmentation-offload:/{print $2}')
  echo "offloads $d: tso=$tso gso=$gso"
  [ "$tso" = "on" ] && [ "$gso" = "on" ] || echo "WARN: $d 卸载非 on, 满载剂量可能不足"
done

for i in 0 1 2 3 4 5 6 7; do
  ip netns exec ns_srv iperf3 -s -p $((5201 + i)) -D >/dev/null 2>&1
done
sleep 1

# 控制流 echo 服务端 (fork 并发化, 常驻 ns_srv:10.0.1.1 — 宿主命名空间起它 ns_cli 路由不到, R1 实证)。
# 服务端也打 CS6: cake 在 ve_s egress, 只有响应方向过它 — 请求走 ingress, 客户端打标 cake 看不见 (R3 实证)
ip netns exec ns_srv "$REPO/scripts/control_client" --server --tos --port "$CTL_PORT" >"$LOGS/ctl-server.log" 2>&1 &
CTL_SRV_PID=$!
sleep 0.5
ip netns exec ns_srv ss -ltn | grep -q ":$CTL_PORT " || { dump_diag; fail "控制流服务端未监听 :$CTL_PORT"; }
echo "control echo server up (fork 并发, ns_srv:$CTL_PORT)"

# ============ 容量校准 (3 batch 取 max, 单点极值防 flaky) ============
CAP=0
for c in 1 2 3; do
  qdisc_reset
  agg=$(run_batch "calib$c" "-")
  echo "calib batch $c: agg=${agg}Mbps"
  awk -v a="$CAP" -v b="$agg" 'BEGIN{exit !(b > a)}' && CAP="$agg"
done
SHAPE=$(awk -v cap="$CAP" -v req="$SHAPE_REQ" 'BEGIN{
  sub(/Mbit.*/, "", req); r = req + 0; s = int(cap * 0.6);
  if (s > r) s = r; if (s < 1) s = 1; print s}')
echo "SHAPE=${SHAPE}Mbit (req=$SHAPE_REQ, raw_cap=${CAP}Mbps, 0.6x 余量)"
awk -v s="$SHAPE" 'BEGIN{exit !(s < 30)}' && echo "WARN: TCG 容量过低 (<30Mbit), 绝对值仅做相对比较"

if [ "$MODE" = formal ]; then
  # ============ 正式轮 (预留; gate 过后才跑, 本单不触发): ARMS x loss/clean ============
  echo "=== formal 腿矩阵 (loss 先, arms=$ARMS) ==="
  for ARM in $ARMS; do
    for LEG in loss clean; do
      rm -f "$DATA/batch_times.txt"
      run_leg "$ARM" "$LEG" "$(parse_sec "${LEG_SEC:-1200}")" "${ARM}_${LEG}"
    done
  done
  echo "FORMAL_LEGS_DONE (判据 H1-H3 由 reports 阶段按 prereg §3 计算)"
  echo "HARNESS_DONE out=$OUT"
  exit 0
fi

# ============ MODE=probe: fq 基线 gate 腿 + cake3 smoke (prereg §4.1) ============
echo "=== 3. fq 基线 gate 腿 (${GATE_LEG_SEC}s, H0 病灶采数) ==="
rm -f "$DATA/batch_times.txt"
run_batch "gate_pre" "-" >/dev/null # 预热批 (校准后首批虚高, 不入 gate 数据)
run_leg fq clean "$GATE_LEG_SEC" "fq_gate"
mv "$DATA/batch_times.txt" "$DATA/batch_times_gate.txt" 2>/dev/null

echo "=== 4. cake3 smoke (${SMOKE_SEC}s, tin 计数验证打标; 与 gate 判决无关, 打标生效是中性识别判据) ==="
qdisc_reset
read -r -a qargs <<< "$(qdisc_args_for cake3)"
tc qdisc add dev v_c root netem delay ${RTT_HALF_MS}ms limit 10000 || fail "smoke netem v_c"
tc qdisc add dev v_s root netem delay ${RTT_HALF_MS}ms limit 10000 || fail "smoke netem v_s"
ip netns exec ns_srv tc qdisc add dev ve_s root handle 1: tbf rate "${SHAPE}Mbit" burst 256kb latency 1000ms \
  && ip netns exec ns_srv tc qdisc add dev ve_s parent 1:1 handle 10: "${qargs[@]}" \
  || { dump_diag; fail "smoke cake3 建立失败"; }
ip netns exec ns_srv tc -s qdisc show dev ve_s > "$LOGS/tc_smoke_before.txt" 2>&1
run_batch "smoke" "$DATA/smoke.csv" >/dev/null
run_control "$SMOKE_SEC" "$LOGS/ctl_smoke.log" &
CTL_SMOKE_PID=$!
run_batch "smoke2" "$DATA/smoke.csv" >/dev/null
wait "$CTL_SMOKE_PID" 2>/dev/null
ip netns exec ns_srv tc -s qdisc show dev ve_s > "$LOGS/tc_smoke.txt" 2>&1
qdisc_reset

# tc cake 输出是列式表: 头行 "Bulk Best Effort Voice" + 数据行 "pkts 0 N 0" (第三 tin tc 标 Voice, 即 prereg 的 Latency tin)
read -r l_pkts be_pkts bulk_pkts <<EOF
$(python3 - "$LOGS/tc_smoke.txt" <<'PYEOF'
import sys
lines = open(sys.argv[1], errors='ignore').read().splitlines()
bulk = be = voice = 0
hdr = next((i for i, ln in enumerate(lines) if 'Bulk' in ln and 'Voice' in ln), None)
if hdr is not None:
    for ln in lines[hdr + 1:]:
        t = ln.split()
        if t and t[0] == 'pkts' and len(t) >= 4:
            bulk, be, voice = t[1], t[2], t[3]
            break
# 打印顺序对齐外层 read: l_pkts(Voice) be_pkts(Best) bulk_pkts(Bulk)
print(voice, be, bulk)
PYEOF
)
EOF
l_pkts=${l_pkts:-0}
be_pkts=${be_pkts:-0}
echo "SMOKE tin counts: Latency(Voice列)=$l_pkts / Best=$be_pkts / Bulk=$bulk_pkts"
if [ "${l_pkts:-0}" -ge 10 ] && [ "${be_pkts:-0}" -ge 100 ]; then
  echo "TIN_CHECK: OK (控制包进 Latency tin=$l_pkts, 数据包进 BE tin=$be_pkts)" | tee -a "$OUT/summary.txt"
else
  echo "TIN_CHECK: FAIL (Latency=$l_pkts <10 或 BE=$be_pkts <100, 打标未生效, 中性识别 per §3)" | tee -a "$OUT/summary.txt"
  tail -40 "$LOGS/tc_smoke.txt" >> "$OUT/summary.txt" 2>/dev/null
  exit 4
fi
echo "=== 5. H0 gate 判决 ==="
gate_eval
grep -q '^GATE_VERDICT: GATE_PARKED' "$OUT/summary.txt" \
  && echo "GATE=PARKED (prereg §4.1: 不跑 tin 正式轮, 方向停)" \
  || echo "GATE=CONTINUE (病灶实锤, 进正式轮)"
{
  echo "SMOKE ctl: $(grep -c '^REQ' "$LOGS/ctl_smoke.log" 2>/dev/null) reqs"
} >> "$OUT/summary.txt"
echo "HARNESS_DONE out=$OUT"
exit 0
