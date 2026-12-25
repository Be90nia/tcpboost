VERDICT: PROBE_PASS

# 预注册探针轮报告：per-socket TCP 内存保底 A/B（SO_SNDBUF_LOCK + SO_RESERVE_MEM）

- 依据：docs/prereg-socket-reserve-ab.md §2-§6（探针轮唯一目的：§4 注入在 guest 内有效 + SO_RESERVE_MEM socketopt 不返回错误）
- 探针 run：https://github.com/Be90nia/tcpboost/actions/runs/51803527395（job 绿，`VERDICT_PROBE: PASS`）
- 分支：`ci/socket-reserve-ab`（HEAD d6f0bd4feb）；main 零改动、内核零改动、判据与阈值零改动
- 触发形态：`gh workflow run c1-beta-probe.yml --ref ci/socket-reserve-ab -f mode=socket-reserve-ab`（GitHub 仅注册 default branch 的 workflow，新 workflow 文件未进 main 前不可 dispatch，实测 404；探针借已注册 workflow 的分支副本 + `--ref` 触发，bisect-batch2 分支接线同款先例；`.github/workflows/socket-reserve-ab.yml` 随本分支 merge 后即为正式轮入口）

## 判据逐条核对（唯一 Spec §4/§6.1，跑后未改）

### 判据① 注入有效（TCPMemoryPressures>0 且 Chrono 增长）— PASS

| 指标 | 注入前 | 腿A 后 | 腿B 后 |
|---|---|---|---|
| TcpExtTCPMemoryPressures | 0 | 6 | 7 |
| TcpExtTCPMemoryPressuresChrono (μs) | 0 | — | 15748 |

辅助：`PruneCalled=62`（压力下真发生 prune）、注入公式按 guest 实测 `MemTotal_pages=247241` → `tcp_mem 10644 14193 21288 → 5150 7725 10301`（min/pressure/max，页），恢复后复核回原值 ✓。

### 判据② SO_RESERVE_MEM setsockopt 返回 0 且 ss -m sndbuf==锁定值 — PASS

- `RESERVE_CONST SO_RESERVE_MEM=73`（v7.2 uapi 实测，脚本启动打印并断言）
- `sndbuf_ret=0`（SO_SNDBUF=1MB）、`reserve_ret=0`（SO_RESERVE_MEM=1MB）、`reserve_get=1048576B`
- `ss -tmn 'sport = :7602'` 聚焦采样：**26/26 样本 `tb2097152`，tb_bad=0**（内核记录 2×1MB=2097152，prereg §9.2 惯例；±2KB 容差内零偏移，压力态全程不折半不缩）
- 佐证：腿 B 控制流 75/75 请求全成、0 断连、avg 297ms / max 540ms（RTT≈300ms 量级 → 压力态下延迟有界，H1 方向信号）

## 执行环境（guest 内实测）

- vng `--disable-kvm --memory 1G --cpus 4`，kernel `7.2.11-tcpboost+`
- CC=bbrplusv3、`tcp_rcv_ssthresh_unstick=1`（soak 同款，解 DRS 64KB 钉板）、`tcp_wmem='4096 65536 16777216'`（tcp.sh balanced 档，内核默认 4MB 承不起 8×16MB 算术）、`tcp_rmem='4096 131072 33554432'`（=v7.2 默认，钉死）
- netem：root qdisc 直挂 lo `delay 150ms 150ms loss 0%`（双腿 RTT≈300ms）+ `ethtool -K lo tso/gso/gro off`
- memcg：guest 挂 cgroup2 + memory 控制器 + 进程移子组（`ok=1`）——**必要条件**：无 memcg 时 `SO_RESERVE_MEM` 走 sock.c EOPNOTSUPP 分支恒拒（R3 实证池空闲也 -1）
- 交付物：`scripts/socket_reserve_ab.sh`（编排+判据）、`scripts/control_client.c`（--reserve 双模式）、`scripts/tcpmem_inject.sh`（注入/恢复/dryrun）、`.github/workflows/socket-reserve-ab.yml`（正式轮入口）+ c1-beta-probe.yml 分支副本 mode 接线

## 轮次历史（探针纪律 ≤3 轮修配方重触发，全部配方/harness 层，判据未动）

| 轮 | run | 结果 | 死因 → 修法 |
|---|---|---|---|
| R1 | 51801095313 | CI 失败 | v7.2 `/proc/sys` 回读 TAB 分隔，注入复核字符串比对永假 → read 归一化 |
| R2 | 51801467662 | FAIL | ①prio+u32+netem 组合吞控制小包（server 零字节）→ root netem+关 lo 卸载；②压力态预扣被 `sock_reserve_memory` 拒 -ENOMEM（源码钉死）→ B 腿改建链即预扣（prereg §8 语义）；③DRS 64KB 钉板 → unstick=1 |
| R3 | 51802700208 | FAIL | 判据②解析被旧变量名守卫整段跳过（自伤 bug）→ 改 HAS_B；SO_RESERVE_MEM 池空闲也 -1 = EOPNOTSUPP 分支 → memcg 启用步；C 客户端从未 write PING（grep 实证无 `write(s,`）→ 补发送半程 |
| R4 | 51803527395 | **PASS** | — |

R2 佐证（次强证据，判据②的 ss 半）：同断言 tb2097152 29/29 采样零偏移，当时 reserve_ret=-1（压力态 ENOMEM，即预扣时机错误的反面教材）。

## 残留与正式轮注意事项

1. **顺序 echo 服务端局限**：A/B 两控制客户端并发连入时，顺序 accept 只服务先到者直至其 EOF——R4 腿 A（无 reserve）requests=0 是 harness 伪影（其 PING 从未被服务端读取），**不构成压力效应证据**；正式轮 H1 的 A 腿判据需要并发服务端（fork/线程或 A/B 分端口）后才能可信采数。腿 B 在 R4 独占被服务，75/75 证据有效。
2. `mem_snapshot` 的 `tcp_mem_pages` 字段恒 0：照抄 soak24h.sh 的 awk 取列（`/proc/sockstat` TCP 行 mem 是第 10 列非 $2），该死值形态源文件本就有——池时序证据以 nstat/ss skmem 为准；修列号属 soak 基建，未在本单动。
3. 聚合吞吐 ~90Mbps 级（rcv 窗受限未完全放开），数据流 sndbuf 实际长到 ~4-5MB/流即撞 30.9MB pressure 线；8×16MB sndbuf 场景未复现——H2/H3 判据正式轮若需更高压力，§9.3 已预授权加并发流或再压低 PAGES_MAX（判据不动）。
4. `SO_SNDBUF` 内核记录 2×（prereg §9.2）实测确认；正式轮 H4 断言以 ss tb=2×锁定值 ±2KB 为准。
5. 本地缓存：`D:/tmp/probe_r2|probe_r3|probe_r4`（CI artifact `socket-reserve-probe-seed1` 保留 7 天，run URL 见上）。

## code-level 验收

- `bash -n` 双 .sh 本地过；CI shellcheck：**本单两个 .sh 零 lint**；仓库级 shellcheck 红源自 main 既有 `vps_sim_ab.sh`/`vps_sim_collect.sh`（63d63e2，本分支 diff 不含此二文件，属既有债不属本单）
- gcc `-O2 -Wall -Wextra` 零警告（CI Build 步绿，无 control_client.c warning）
- 注入公式干跑：`bash scripts/tcpmem_inject.sh dryrun 262144` → `5461 8191 10922`，`DRYRUN_CHECK: PASS (max=43688KB < 131072KB)`；1G guest 实页 247241 → `5150 7725 10301` 同口径
- 端到端：CI run 51803527395 job 绿 + guest 内 `VERDICT_PROBE: PASS` + artifact 28 文件落盘

## 结论

探针轮两判据全 PASS → 按预注册 §6.1 停在此，等 PM 审后决定正式轮（3 种子 × {A,B}，BA 交替）。CI≠真实警示（§6.5）：CI PASS 只解锁 §8 落地映射实现，xray 侧上线前仍需真实环境轻负载验证。
