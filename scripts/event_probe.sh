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

# kallsyms 符号解析: ①up/refill 被编译器内联, 全词匹配缺失 → 前缀子串接 .constprop/.isra 变体;
# ②6.x rethunk/CFI 内核还有 __pfx_<fn>/__cfi_<fn> 前缀符号且按地址排在真函数前 — 首轮对
# __pfx 挂 kprobe 直接 EINVAL。规则: 精确名优先, 其次排除 __ 系的前缀命中; 全无才 FATAL,
# 部分缺失 → 继续但显式 PARTIAL 标记 (不静默降级, 可行性结论按可解析集落档)
resolve_sym() { awk -v base="$1" '
  index($3, base) == 1 {
    if ($3 == base) { print $3; found = 1; exit }
    if ($3 !~ /^__/ && cand == "") cand = $3
  }
  END { if (!found && cand != "") print cand }
' found=0 cand="" /proc/kallsyms 2>/dev/null; }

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
  # 路线 A (新内核, M4-F6+P0): 内置三相位 measurement-only tracepoint, 零 kprobe 依赖
  local TPDIR="$TR/events/tcpboost"
  if [ -d "$TPDIR" ]; then
    local reg_ok=0
    echo "[$(date -Iseconds)] tracepoint 模式: $TPDIR 存在 (新内核) — 跳过 kprobe 阶梯"
    for e in tcpboost_probe_up tcpboost_probe_down tcpboost_probe_refill; do
      echo "-:tcpb_${e#tcpboost_probe_}" >> "$TR/kprobe_events" 2>/dev/null
      if echo 1 > "$TPDIR/$e/enable" 2>/dev/null; then
        reg_ok=$((reg_ok + 1))
        echo "$e: tracepoint enable OK" >> "$OUT/probe_regdiag.txt"
      else
        echo "$e: tracepoint enable 失败" >> "$OUT/probe_regdiag.txt"
      fi
    done
    [ "$reg_ok" -gt 0 ] || { echo "FATAL: tracepoint enable 全败 ($TPDIR)"; exit 1; }
    echo tracepoint > "$OUT/probe_mode.txt"
    echo 1 > "$TR/tracing_on" || { echo "FATAL: tracing_on 失败"; exit 1; }
    nohup cat "$TR/trace_pipe" > "$OUT/probe_events.raw" 2>/dev/null &
    echo $! > "$OUT/probe_events.cat.pid"
    echo "[$(date -Iseconds)] 事件探针已挂 $reg_ok 个 tracepoint; 采集 → $OUT/probe_events.raw"
    return 0
  fi
  # 路线 B (旧内核回退): kprobe 阶梯 (v7.2.11 实判死 — reports/v5-constants.md §6, 保留只为兼容)
  local found=0 missing="" resolved="" s full reg_ok=0
  : > "$OUT/probe_kallsyms.txt"
  for s in bbr_start_bw_probe_up bbr_start_bw_probe_down bbr_start_bw_probe_refill bbr_set_cycle_idx; do
    full=$(resolve_sym "$s")
    awk -v base="$s" 'index($3, base) == 1' /proc/kallsyms 2>/dev/null >> "$OUT/probe_kallsyms.txt"
    if [ -n "$full" ]; then
      found=$((found + 1)); resolved="$resolved $full"
    else
      missing="$missing $s"
    fi
  done
  echo "[$(date -Iseconds)] kallsyms: $found/4 probe 符号可解析 (resolved:${resolved:- none} missing:${missing:- none}) (原始行见 probe_kallsyms.txt, 含类型字母)"
  [ "$found" -eq 0 ] && { echo "FATAL: kallsyms 无任何 bbrplusv3 probe 符号 (内联/KALLSYMS 关) — 替代: measurement-only tracepoint (design M2/M5, 需内核改动)"; exit 1; }
  [ "$found" -lt 4 ] && echo "WARN: 部分符号不可解析 (编译器内联) — 只挂可解析集, PARTIAL 落 probe_feasibility.txt"
  printf '%s\n' "$resolved" > "$OUT/probe_resolved.txt"
  # 清上次残留同名探针 (异常退出恢复; 只动本脚本命名空间)
  local e
  for e in tcpb_up tcpb_down tcpb_refill tcpb_cycle; do echo "-:$e" >> "$TR/kprobe_events" 2>/dev/null; done
  # x86_64: arg0=%di = struct sock *sk (bbr-xanmod.c 1570/1585/1605); set_cycle_idx 另带 arg1=%si = cycle_idx
  # 注意: 不能用 pipe|while — 子 shell 会丢 reg_ok 计数; resolved 是空格分隔的符号名, for 词循环安全
  # 注册阶梯 (每符号独立, 失败降下一级, 诊断留 probe_regdiag.txt):
  #   L1 = 符号+sk fetch;  L2 = 符号+4+sk (IBT 内核入口是 endbr64, 禁 probe → 跳 4 字节);
  #   L3 = 裸符号 (连 fetch 语法都被拒时的最后手段, 无流 id 只剩时间戳)
  kreg() {  # $1=event $2=定义行 → 0=成功
    echo "-:$1" >> "$TR/kprobe_events" 2>/dev/null
    echo "$2" >> "$TR/kprobe_events" 2>/dev/null && [ -d "$TR/events/kprobes/$1" ]
  }
  : > "$OUT/probe_regdiag.txt"
  for sym in $resolved; do
    [ -n "$sym" ] || continue
    case "$sym" in
      bbr_start_bw_probe_up*)    evt=tcpb_up;    args="sk=%di:x64" ;;
      bbr_start_bw_probe_down*)  evt=tcpb_down;  args="sk=%di:x64" ;;
      bbr_start_bw_probe_refill*) evt=tcpb_refill; args="sk=%di:x64" ;;
      bbr_set_cycle_idx*)        evt=tcpb_cycle; args="sk=%di:x64 idx=%si:x32" ;;
      *) continue ;;
    esac
    lvl=""
    if kreg "$evt" "p:$evt $sym $args"; then lvl="L1:$sym"
    elif kreg "$evt" "p:$evt $sym+4 $args"; then lvl="L2:$sym+4 (L1 EINVAL — 疑 endbr64/IBT)"
    elif kreg "$evt" "p:$evt $sym"; then lvl="L3:$sym 无 fetch (fetch 语法被拒, 无流 id)"
    fi
    if [ -n "$lvl" ]; then
      echo "$evt: $lvl" >> "$OUT/probe_regdiag.txt"
      echo 1 > "$TR/events/kprobes/$evt/enable" && reg_ok=$((reg_ok + 1)) || echo "$evt: enable 失败" >> "$OUT/probe_regdiag.txt"
    else
      echo "$evt: 三级注册全败 ($sym) — 见 dmesg 尾部" >> "$OUT/probe_regdiag.txt"
    fi
  done
  # 对照组: 上游主线符号 tcp_sendmsg (exported, 非 static) — 区分 "kprobe 机制全坏" vs
  # "仅 bbrplusv3 模块符号不可挂"。对照也挂不上 → guest kprobe_events 全局不可用;
  # 对照可挂而 down 不可挂 → 模块符号/段特异问题 (结论进可行性报告)
  if kreg tcpb_ctrl "p:tcpb_ctrl tcp_sendmsg"; then
    echo "control tcp_sendmsg: 注册成功 (L1 裸符号) → kprobe 机制可用, bbrplusv3 模块符号特异不可挂" >> "$OUT/probe_regdiag.txt"
    echo 1 > "$TR/events/kprobes/tcpb_ctrl/enable" 2>/dev/null
    echo "-:tcpb_ctrl" >> "$TR/kprobe_events" 2>/dev/null
  else
    echo "control tcp_sendmsg: 注册失败 → guest kprobe_events 对模块/内核符号全局不可挂 (CONFIG 层问题)" >> "$OUT/probe_regdiag.txt"
  fi
  [ "$reg_ok" -gt 0 ] || {
    dmesg 2>/dev/null | tail -5 >> "$OUT/probe_regdiag.txt" || true
    echo "FATAL: 全部 kprobe 注册失败 (L1/L2/L3 阶梯全灭, 诊断见 probe_regdiag.txt) — 替代: measurement-only tracepoint (需内核改动, design M2/M5)"
    exit 1
  }
  # 加大 buffer 防高频覆盖丢事件 (30m × 8 流 × ~1 事件/2-3s ≈ 万级, 默认 buffer 通常够, 这是保险)
  echo 4096 > "$TR/buffer_size_kb" 2>/dev/null || echo "WARN: buffer_size_kb 调整失败 (沿用默认)"
  echo 1 > "$TR/tracing_on" || { echo "FATAL: tracing_on 失败"; exit 1; }
  nohup cat "$TR/trace_pipe" > "$OUT/probe_events.raw" 2>/dev/null &
  echo $! > "$OUT/probe_events.cat.pid"
  echo "[$(date -Iseconds)] 事件探针已挂 $reg_ok 个探针 (kprobe 模式); 采集 → $OUT/probe_events.raw"
  echo kprobe > "$OUT/probe_mode.txt"
}

stop() {
  local TR
  TR=$(find_tracing) || TR=""
  if [ -n "$TR" ]; then
    local e
    for e in tcpb_up tcpb_down tcpb_refill tcpb_cycle; do
      echo 0 > "$TR/events/kprobes/$e/enable" 2>/dev/null
      echo "-:$e" >> "$TR/kprobe_events" 2>/dev/null
    done
    for e in tcpboost_probe_up tcpboost_probe_down tcpboost_probe_refill; do
      echo 0 > "$TR/events/tcpboost/$e/enable" 2>/dev/null
    done
  fi
  if [ -f "$OUT/probe_events.cat.pid" ]; then
    kill "$(cat "$OUT/probe_events.cat.pid")" 2>/dev/null
    rm -f "$OUT/probe_events.cat.pid"
  fi
  local RAW="$OUT/probe_events.raw"
  [ -f "$RAW" ] || { echo "事件探针: 无采集文件 (start 未执行)"; exit 0; }
  # trace_pipe 行: <task>-<pid> [cpu] flags <ts.sss>: tcpboost_probe_up: sk=0x.. cycle_idx=.. bw=..
  # (新内核 tracepoint 名) 或 <ts>: tcpb_up: ... (旧内核 kprobe 名) — 双族兼容
  awk '
    /tcpboost_probe_(up|down|refill):/ || /tcpb_(up|down|refill):/ {
      ts = ""; evt = ""; sk = ""; cpu = ""; bw = ""; cidx = ""
      if (match($0, /[0-9]+\.[0-9]+:/)) ts = substr($0, RSTART, RLENGTH - 1)
      if (match($0, /\[[0-9]+\]/)) cpu = substr($0, RSTART + 1, RLENGTH - 2)
      evt = $0
      sub(/.*(tcpboost_probe_|tcpb_)/, "", evt); sub(/:.*/, "", evt)
      if (match($0, /sk=[0-9a-f]+/)) sk = substr($0, RSTART + 3, RLENGTH - 3)  # %pK 哈希无 0x 前缀
      if (match($0, /bw=[0-9]+/)) bw = substr($0, RSTART + 3, RLENGTH - 3)
      if (match($0, /cycle_idx=[0-9]+/)) cidx = substr($0, RSTART + 10, RLENGTH - 10)
      printf "{\"ts\":%s,\"event\":\"%s\",\"sk\":\"%s\",\"cpu\":\"%s\",\"bw\":\"%s\",\"cycle_idx\":\"%s\"}\n", ts, evt, sk, cpu, bw, cidx
    }
  ' "$RAW" > "$OUT/probe_events.jsonl"
  {
    echo "kprobe 事件采集可行性 (record-only; V5 M4-P0 事件级仪器)"
    echo "- 可解析符号: $(cat "$OUT/probe_resolved.txt" 2>/dev/null || tr '\n' ' ' < /dev/null)"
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
