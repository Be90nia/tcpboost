#!/bin/bash
# tcpmem_inject.sh — net.ipv4.tcp_mem 压低注入/恢复 (prereg docs/prereg-socket-reserve-ab.md §4)
# 公式 (页单位, 4KB/页): max = 总页数/24, pressure = max*3/4, min = max/2
# 仅限一次性 CI qemu guest; 生产/多租户机禁用本脚本 (prereg §4 硬条款)。
set -euo pipefail

LOG_DIR="${LOG_DIR:-/var/log/tcpboost-soak}"

usage() {
  echo "usage: $0 inject | restore [min pressure max] | dryrun <total_pages>" >&2
  exit 2
}

calc_thresholds() { # $1 = total pages
  local pages_max=$(( $1 / 24 ))
  local pages_press=$(( pages_max * 3 / 4 ))
  local pages_min=$(( pages_max / 2 ))
  echo "$pages_min $pages_press $pages_max"
}

case "${1:-}" in
  dryrun)
    [ $# -eq 2 ] || usage
    read -r mn pr mx <<< "$(calc_thresholds "$2")"
    echo "DRYRUN total_pages=$2 -> tcp_mem(min pressure max) = $mn $pr $mx"
    echo "DRYRUN in_bytes: min=$((mn*4))KB press=$((pr*4))KB max=$((mx*4))KB"
    # 自检 (验收钉死): 注入 max x 4KB < 8 流 x 16MB sndbuf = 131072KB, 否则 8 流顶不死
    if [ $(( mx * 4 )) -lt $(( 8 * 16 * 1024 )) ]; then
      echo "DRYRUN_CHECK: PASS (max=$((mx*4))KB < 131072KB)"
    else
      echo "DRYRUN_CHECK: FAIL (max=$((mx*4))KB >= 131072KB)"
      exit 1
    fi
    ;;
  inject)
    mkdir -p "$LOG_DIR"
    local_orig=$(sysctl -n net.ipv4.tcp_mem)
    printf '%s\n' "$local_orig" > "$LOG_DIR/tcpmem_orig.txt"
    total_pages=$(( $(awk '/^MemTotal:/{print $2}' /proc/meminfo) / 4 )) # meminfo kB -> 页
    read -r mn pr mx <<< "$(calc_thresholds "$total_pages")"
    echo "INJECT orig tcp_mem=$local_orig (MemTotal_pages=$total_pages)"
    sysctl -w net.ipv4.tcp_mem="$mn $pr $mx"
    now=$(sysctl -n net.ipv4.tcp_mem)
    echo "INJECT now tcp_mem=$now"
    [ "$now" = "$mn $pr $mx" ] || { echo "FATAL: 注入后复核失败"; exit 1; }
    ;;
  restore)
    shift
    if [ $# -ne 3 ]; then
      [ -f "$LOG_DIR/tcpmem_orig.txt" ] || usage
      read -r mn pr mx < "$LOG_DIR/tcpmem_orig.txt"
      set -- "$mn" "$pr" "$mx"
    fi
    sysctl -w net.ipv4.tcp_mem="$1 $2 $3"
    now=$(sysctl -n net.ipv4.tcp_mem)
    echo "RESTORE tcp_mem=$now"
    [ "$now" = "$1 $2 $3" ] || { echo "FATAL: 恢复读核失败"; exit 1; }
    ;;
  *)
    usage
    ;;
esac
