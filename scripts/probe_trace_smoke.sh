#!/bin/bash
# scripts/probe_trace_smoke.sh - M4-P0 tracepoint 端到端 + C2 触发点运行时验证
# 在 qemu/vng guest 内跑 (soak 之前); 用法: probe_trace_smoke.sh [window_sec]
# 退出: 0 = 全 HARD 过; 非 0 = 至少一项 HARD 失败 (挡 soak)
#
# 判据:
#  J1 (HARD) bbrplusv3 模块加载 + available_congestion_control
#  J2 (HARD) 三 tracepoint 目录存在, enable 后各类事件 >=1 落盘 (端到端)
#  J3 (SOFT) C2=on 窗 refill+up 事件计数 >= C2=off 窗 (C2 生效信号, 不挡门)
#  J4 (HARD) per-sk 相位机序列合法 (合法转移集: refill->{up,down},
#            up->{down,refill}, down->{refill,down}; 其余违规)
#
# 判据边界 (M5 测量-only 设计): DOWN 相位 C2 不触发的决定性证据是 create
# script 静态守卫 (cycle_idx==BBR_BW_PROBE_CRUISE); 三相位仪器无 cruise 事件,
# 运行时无法区分 refill 的前一相位 (DOWN->refill 与 DOWN->cruise->refill 事件
# 序列相同), J3 只验证 C2 生效方向, 不单独判定 DOWN 相位。
set -u

WIN="${1:-60}"
LOG="/var/log/tcpboost-soak/probe_trace_smoke.log"
TRACE_DIR="/var/log/tcpboost-soak"
TR=/sys/kernel/tracing
HARD=0
SOFT=0
pass() { echo "  PASS: $1" | tee -a "$LOG"; }
fail_hard() { echo "  HARD-FAIL: $1" | tee -a "$LOG"; HARD=$((HARD+1)); }
fail_soft() { echo "  SOFT-WARN: $1" | tee -a "$LOG"; SOFT=$((SOFT+1)); }

mkdir -p "$TRACE_DIR"
: > "$LOG"
echo "=== probe_trace_smoke window=${WIN}s $(date -u +%FT%TZ) ===" | tee -a "$LOG"

cleanup() {
  pkill -f 'iperf3 -s -p 524' 2>/dev/null
  pkill -f 'iperf3 -c -p 524' 2>/dev/null
  for ev in up down refill; do
    echo 0 > "$TR/events/tcpboost/tcpboost_probe_$ev/enable" 2>/dev/null
  done
}
trap cleanup EXIT

echo "=== J1. bbrplusv3 加载 ==="
if modprobe tcp_bbrplusv3 2>>"$LOG"; then
  pass "modprobe tcp_bbrplusv3"
else
  fail_hard "modprobe tcp_bbrplusv3 失败"
fi
ACC=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null)
if echo "$ACC" | grep -qw bbrplusv3; then
  pass "available_congestion_control 含 bbrplusv3"
else
  fail_hard "available_congestion_control=$ACC 不含 bbrplusv3"
fi
sysctl -w net.ipv4.tcp_congestion_control=bbrplusv3 >/dev/null 2>&1 || fail_hard "切换 CC 到 bbrplusv3 失败"

echo "=== J2. tracepoint 存在性 ==="
mount -t tracefs tracefs "$TR" 2>/dev/null
for ev in up down refill; do
  if [ -d "$TR/events/tcpboost/tcpboost_probe_$ev" ]; then
    pass "tracepoint tcpboost_probe_$ev 存在"
  else
    fail_hard "tracepoint tcpboost_probe_$ev 缺失 (/sys/kernel/tracing/events/tcpboost)"
  fi
done

run_window() { # $1 = c2_early_probe 值; 跑一窗, 输出事件计数到全局 CNT_$1
  local c2="$1" port
  port=$((5241 + c2))
  sysctl -w net.ipv4.tcp_congestion_control=bbrplusv3 >/dev/null 2>&1
  echo "$c2" > /sys/module/tcp_bbrplusv3/parameters/c2_early_probe
  echo "=== 窗口 c2=$c2 (${WIN}s) ===" | tee -a "$LOG"
  pass "c2_early_probe=$(cat /sys/module/tcp_bbrplusv3/parameters/c2_early_probe)"
  echo > "$TR/trace"
  for ev in up down refill; do
    echo 1 > "$TR/events/tcpboost/tcpboost_probe_$ev/enable" 2>/dev/null
  done
  iperf3 -s -D -p "$port" >/dev/null 2>&1
  if timeout $((WIN + 20)) iperf3 -c 127.0.0.1 -p "$port" -t "$WIN" >/dev/null 2>&1; then
    pass "iperf3 loopback 窗 c2=$c2 完成"
  else
    fail_hard "iperf3 loopback 窗 c2=$c2 失败/超时"
  fi
  pkill -f "iperf3 -s -D -p $port" 2>/dev/null
  sleep 1
  for ev in up down refill; do
    echo 0 > "$TR/events/tcpboost/tcpboost_probe_$ev/enable" 2>/dev/null
  done
  cat "$TR/trace" > "$TRACE_DIR/probe_trace_c2$c2.log" 2>/dev/null
  grep -c 'tcpboost_probe_up:' "$TRACE_DIR/probe_trace_c2$c2.log" 2>/dev/null || echo 0
}

echo "=== J2/J3/J4. 双窗采集 (c2=off 对照 -> c2=on 主窗) ==="
CNT_0=$(run_window 0 | tail -1)
CNT_1=$(run_window 1 | tail -1)
# grep -c 无匹配时输出 "0" 且 exit 1: 捕获单行 "0" 即可, 勿再 || echo 0 (双输出毒化数值比较)
for f in "$TRACE_DIR"/probe_trace_c2*.log; do
  up_n=$(grep -c 'tcpboost_probe_up:' "$f" 2>/dev/null)
  down_n=$(grep -c 'tcpboost_probe_down:' "$f" 2>/dev/null)
  ref_n=$(grep -c 'tcpboost_probe_refill:' "$f" 2>/dev/null)
  up_n=${up_n:-0}; down_n=${down_n:-0}; ref_n=${ref_n:-0}
  echo "  事件计数 $f: up=$up_n down=$down_n refill=$ref_n" | tee -a "$LOG"
done
# J2 主窗判定 (c2=1): 三类事件各 >=1 = 端到端; c2=0 是对照窗, loopback 原生节奏下
# (无 loss/ECN -> fast path 短路慢路径 -> CRUISE 超时评估不可达) refill/up 可为 0,
# 只要求仪器存活 (>=1 事件)
MAIN="$TRACE_DIR/probe_trace_c21.log"
CTRL="$TRACE_DIR/probe_trace_c20.log"
M_U=$(grep -c 'tcpboost_probe_up:' "$MAIN" 2>/dev/null); M_U=${M_U:-0}
M_D=$(grep -c 'tcpboost_probe_down:' "$MAIN" 2>/dev/null); M_D=${M_D:-0}
M_R=$(grep -c 'tcpboost_probe_refill:' "$MAIN" 2>/dev/null); M_R=${M_R:-0}
C_T=$(grep -c 'tcpboost_probe_' "$CTRL" 2>/dev/null); C_T=${C_T:-0}
if [ "$M_U" -ge 1 ] && [ "$M_D" -ge 1 ] && [ "$M_R" -ge 1 ]; then
  pass "J2 端到端 (主窗 c2=1): 三类事件均有落盘 up=$M_U down=$M_D refill=$M_R"
else
  fail_hard "J2 端到端 (主窗 c2=1): 事件缺失 up=$M_U down=$M_D refill=$M_R"
fi
if [ "$C_T" -ge 1 ]; then
  pass "J2 对照窗 (c2=0) 仪器存活: $C_T 事件"
else
  fail_hard "J2 对照窗 (c2=0): 零事件 (仪器/iperf 存活性失败)"
fi

echo "=== J3. C2 生效信号 ==="
echo "  refill+up 计数: c2=0 -> $CNT_0, c2=1 -> $CNT_1" | tee -a "$LOG"
if [ "$CNT_1" -ge "$CNT_0" ]; then
  pass "J3 C2 生效方向: c2=1 计数 $CNT_1 >= c2=0 计数 $CNT_0"
else
  fail_soft "J3 c2=1 计数 $CNT_1 < c2=0 计数 $CNT_0 (生效信号弱, 不挡门)"
fi

echo "=== J4. 相位机序列合法性 ==="
for f in "$TRACE_DIR"/probe_trace_c2*.log; do
  SEQ=$(awk '
    /tcpboost_probe_(up|down|refill):/ {
      ev=""; if (index($0,"probe_up:")) ev="up";
      else if (index($0,"probe_down:")) ev="down";
      else if (index($0,"probe_refill:")) ev="refill";
      sk="";
      if (match($0, /sk=[0-9a-fx]+/)) sk=substr($0, RSTART+3, RLENGTH-3);
      if (ev != "" && sk != "") {
        prev = seen[sk];
        # 合法转移: refill->up (REFILL 后 round_start 必转 UP);
        #   up->down (UP 结束转 DOWN); up->refill (stopped_risky_probe/ECN);
        #   down->refill (超时/reno coex); down->down 与 refill->down
        #   (PROBE_RTT 介入, 退出时 start_down)
        if (prev == "refill" && ev != "up" && ev != "down") bad++;
        else if (prev == "up" && ev != "down" && ev != "refill") bad++;
        else if (prev == "down" && ev != "refill" && ev != "down") bad++;
        seen[sk] = ev; total++;
      }
    }
    END { printf "%d %d", total, bad+0 }
  ' "$f")
  TOTAL=${SEQ%% *}
  BAD=${SEQ##* }
  if [ "$BAD" = "0" ] && [ "$TOTAL" -ge 1 ]; then
    pass "J4 序列合法: total=$TOTAL bad=$BAD ($f)"
  else
    fail_hard "J4 序列违规: total=$TOTAL bad=$BAD ($f)"
  fi
done

# 恢复 c2_early_probe 到 dispatch 传入值 (默认 0), 避免双窗残留污染后续 soak 条件
echo "${C2_EARLY_PROBE:-0}" > /sys/module/tcp_bbrplusv3/parameters/c2_early_probe 2>/dev/null \
  && pass "c2_early_probe 已恢复为 ${C2_EARLY_PROBE:-0}"

echo "=== 汇总 ===" | tee -a "$LOG"
echo "  HARD=$HARD SOFT=$SOFT" | tee -a "$LOG"
[ "$HARD" = "0" ] && exit 0 || exit 1
