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

# PAGES_DIV=24 为 prereg §4 原配方; §9.3 预授权压低 PAGES_MAX 时由调用方传更大除数 (判据阈值不动)
calc_thresholds() { # $1 = total pages
  local div="${PAGES_DIV:-24}"
  local pages_max=$(( $1 / div ))
  local pages_press=$(( pages_max * 3 / 4 ))
  local pages_min=$(( pages_max / 2 ))
  echo "$pages_min $pages_press $pages_max"
}

case "${1:-}" in
  dryrun)
    [ $# -eq 2 ] || usage
    read -r mn pr mx <<< "$(calc_thresholds "$2")"
    echo "DRYRUN total_pages=$2 div=${PAGES_DIV:-24} -> tcp_mem(min pressure max) = $mn $pr $mx"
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
    # v7.2 /proc/sys 回读是 TAB 分隔: 统一 read 归一化, 否则字符串比对永假 (探针轮 R1 死因)
    read -r mn pr mx <<< "$(sysctl -n net.ipv4.tcp_mem)"
    printf '%s %s %s\n' "$mn" "$pr" "$mx" > "$LOG_DIR/tcpmem_orig.txt"
    total_pages=$(( $(awk '/^MemTotal:/{print $2}' /proc/meminfo) / 4 )) # meminfo kB -> 页
    echo "INJECT orig tcp_mem=$mn $pr $mx (MemTotal_pages=$total_pages)"
    read -r mn pr mx <<< "$(calc_thresholds "$total_pages")"
    sysctl -w net.ipv4.tcp_mem="$mn $pr $mx"
    read -r na nb nc <<< "$(sysctl -n net.ipv4.tcp_mem)"
    echo "INJECT now tcp_mem=$na $nb $nc"
    [ "$na $nb $nc" = "$mn $pr $mx" ] || { echo "FATAL: 注入后复核失败 now=[$na $nb $nc] want=[$mn $pr $mx]"; exit 1; }
    ;;
  restore)
    shift
    if [ $# -ne 3 ]; then
      [ -f "$LOG_DIR/tcpmem_orig.txt" ] || usage
      read -r mn pr mx < "$LOG_DIR/tcpmem_orig.txt"
      set -- "$mn" "$pr" "$mx"
    fi
    sysctl -w net.ipv4.tcp_mem="$1 $2 $3"
    read -r na nb nc <<< "$(sysctl -n net.ipv4.tcp_mem)"
    echo "RESTORE tcp_mem=$na $nb $nc"
    [ "$na $nb $nc" = "$1 $2 $3" ] || { echo "FATAL: 恢复读核失败 now=[$na $nb $nc] want=[$1 $2 $3]"; exit 1; }
    ;;
  *)
    usage
    ;;
esac
