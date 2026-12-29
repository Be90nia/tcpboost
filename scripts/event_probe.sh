#!/bin/bash
# scripts/event_probe.sh - 事件级仪器 (V5 M4-P0, record-only — 不改算法)
# 用法: event_probe.sh start <outdir> | stop <outdir>
# 机制: tracefs kprobe_events 挂 bbr_start_bw_probe_{up,down,refill} (bbr-xanmod.c 探测相位
#       迁移点, arg0 = struct sock *sk → sk 指针作流 id), trace_pipe 后台 cat → probe_events.raw;
#       stop 时转 JSONL (probe_events.jsonl, ts=内核单调时钟秒) + 汇总 probe_feasibility.txt
# 不依赖 bpftrace; kprobe 挂不上 = 显式 FATAL (exit 1), 不静默降级 — 可行性结论必须可观测
set -u
CMD="${1:-}"
OUT="${2:-}"
[ -n "$CMD" ] && [ -n "$OUT" ] || { echo "usage: $0 start|stop <outdir>"; exit 2; }

find_tracing() {
  if [ -d /sys/kernel/tracing ] && [ -w /sys/kernel/tracing ]; then echo /sys/kernel/tracing; return 0; fi
  if [ -d /sys/kernel/debug/tracing ] && [ -w /sys/kernel/debug/tracing ]; then echo /sys/kernel/debug/tracing; return 0; fi
  return 1
}

start() {
  local TR
  TR=$(find_tracing) || {
    [ -d /sys/kernel/tracing ] || mkdir -p /sys/kernel/tracing 2>/dev/null
    mount -t tracefs tracefs /sys/kernel/tracing 2>/dev/null || true
    TR=$(find_tracing) || { echo "FATAL: tracefs 不可用 (未挂载且 mount 失败 / CONFIG_TRACING?)"; exit 1; }
  }
  [ -w "$TR/kprobe_events" ] || { echo "FATAL: $TR/kprobe_events 不可写 (root? CONFIG_KPROBE_EVENTS?)"; exit 1; }
  # 符号在位检查 (模块符号加载后 /proc/kallsyms 可见; CC=bbrplusv3 已触发模块加载)
  local found=0 missing=""
  local s
  for s in bbr_start_bw_probe_up bbr_start_bw_probe_down bbr_start_bw_probe_refill; do
    if grep -qw "$s" /proc/kallsyms; then found=$((found + 1)); else missing="$missing $s"; fi
  done
  echo "[$(date -Iseconds)] kallsyms: $found/3 probe 符号在位 (missing:${missing:- none})"
  [ "$found" -eq 0 ] && { echo "FATAL: kallsyms 无 bbrplusv3 probe 符号 (内联/KALLSYMS 关) — 替代: measurement-only tracepoint (design M2/M5)"; exit 1; }
  # 清上次残留同名探针 (异常退出恢复; 只动本脚本命名空间)
  local e
  for e in tcpb_up tcpb_down tcpb_refill; do echo "-:$e" >> "$TR/kprobe_events" 2>/dev/null; done
  # x86_64 arg0=%di = struct sock *sk (bbr-xanmod.c 1570/1585/1605 三函数首参)
  echo 'p:tcpb_up bbr_start_bw_probe_up sk=%di:x64' >> "$TR/kprobe_events" || { echo "FATAL: kprobe 注册失败 bbr_start_bw_probe_up"; exit 1; }
  echo 'p:tcpb_down bbr_start_bw_probe_down sk=%di:x64' >> "$TR/kprobe_events" || { echo "FATAL: kprobe 注册失败 bbr_start_bw_probe_down"; exit 1; }
  echo 'p:tcpb_refill bbr_start_bw_probe_refill sk=%di:x64' >> "$TR/kprobe_events" || { echo "FATAL: kprobe 注册失败 bbr_start_bw_probe_refill"; exit 1; }
  # 加大 buffer 防高频覆盖丢事件 (30m × 8 流 × ~1 事件/2-3s ≈ 万级, 默认 buffer 通常够, 这是保险)
  echo 4096 > "$TR/buffer_size_kb" 2>/dev/null || echo "WARN: buffer_size_kb 调整失败 (沿用默认)"
  echo 1 > "$TR/events/kprobes/tcpb_up/enable" && \
    echo 1 > "$TR/events/kprobes/tcpb_down/enable" && \
    echo 1 > "$TR/events/kprobes/tcpb_refill/enable" && \
    echo 1 > "$TR/tracing_on" || { echo "FATAL: kprobe enable 失败"; exit 1; }
  nohup cat "$TR/trace_pipe" > "$OUT/probe_events.raw" 2>/dev/null &
  echo $! > "$OUT/probe_events.cat.pid"
  echo "[$(date -Iseconds)] 事件探针已挂: up/down/refill × sk; 采集 → $OUT/probe_events.raw"
}

stop() {
  local TR
  TR=$(find_tracing) || TR=""
  if [ -n "$TR" ]; then
    local e
    for e in tcpb_up tcpb_down tcpb_refill; do
      echo 0 > "$TR/events/kprobes/$e/enable" 2>/dev/null
      echo "-:$e" >> "$TR/kprobe_events" 2>/dev/null
    done
  fi
  if [ -f "$OUT/probe_events.cat.pid" ]; then
    kill "$(cat "$OUT/probe_events.cat.pid")" 2>/dev/null
    rm -f "$OUT/probe_events.cat.pid"
  fi
  local RAW="$OUT/probe_events.raw"
  [ -f "$RAW" ] || { echo "事件探针: 无采集文件 (start 未执行)"; exit 0; }
  # trace_pipe 行: <task>-<pid> [cpu] flags <ts.sss>: tcpb_up: bbr_start_bw_probe_up sk=0x...
  awk '
    /tcpb_(up|down|refill):/ {
      ts = ""; evt = ""; sk = ""; cpu = ""
      if (match($0, /[0-9]+\.[0-9]+:/)) ts = substr($0, RSTART, RLENGTH - 1)
      if (match($0, /\[[0-9]+\]/)) cpu = substr($0, RSTART + 1, RLENGTH - 2)
      evt = $0; sub(/.*tcpb_/, "", evt); sub(/:.*/, "", evt)
      if (match($0, /sk=0x[0-9a-f]+/)) sk = substr($0, RSTART + 3, RLENGTH - 3)
      printf "{\"ts\":%s,\"event\":\"tcpb_%s\",\"sk\":\"%s\",\"cpu\":\"%s\"}\n", ts, evt, sk, cpu
    }
  ' "$RAW" > "$OUT/probe_events.jsonl"
  {
    echo "kprobe 事件采集可行性 (record-only; V5 M4-P0 事件级仪器)"
    echo "- JSONL 事件数: $(wc -l < "$OUT/probe_events.jsonl")"
    echo "- 逐相位计数 / 逐 socket (流 id = sk 指针) 计数:"
    awk -F'"' '{
      for (i = 1; i < NF; i++) {
        if ($i == "event") evt[$(i + 2)]++
        if ($i == "sk") sk[$(i + 2)]++
      }
    }
    END {
      for (e in evt) print "  phase", e, evt[e]
      for (k in sk) print "  socket", k, sk[k]
    }' "$OUT/probe_events.jsonl" | sort
    echo "- 时间跨度 (内核单调秒): $(head -1 "$OUT/probe_events.jsonl") .. $(tail -1 "$OUT/probe_events.jsonl")"
  } > "$OUT/probe_feasibility.txt"
  chmod 0644 "$OUT/probe_events.jsonl" "$OUT/probe_feasibility.txt" "$RAW" 2>/dev/null
  echo "[$(date -Iseconds)] 事件探针收尾: $(wc -l < "$OUT/probe_events.jsonl") 事件 → probe_events.jsonl (见 probe_feasibility.txt)"
}

case "$CMD" in
  start) start ;;
  stop) stop ;;
  *) echo "usage: $0 start|stop <outdir>"; exit 2 ;;
esac
