VERDICT: FORMAL_FAIL

# 正式轮报告：per-socket TCP 内存保底 A/B（SO_SNDBUF_LOCK + SO_RESERVE_MEM）H1-H4 判决

- 依据：docs/prereg-socket-reserve-ab.md §6.2-§6.3（判据 §1 阈值全程未动）；§6.4 条款：**H1 FAIL → 机制不成立，方向 PARKED 记档**
- 正式轮（注入）：run [51811097243](https://github.com/Be90nia/tcpboost/actions/runs/51811097243)（R3，最终数据轮）
- H3 副作用回归（无注入，§7）：run [51811108567](https://github.com/Be90nia/tcpboost/actions/runs/51811108567)（R3）
- 分支：`ci/socket-reserve-ab`（HEAD 167050ad1a）；main/内核/生产 VPS 零改动；借道触发方式不变（c1-beta-probe 分支副本 mode=socket-reserve-ab）
- 轮次预算：正式轮 R1/R2/R3、H3 R1/R2/R3 各 3 轮 harness 重触发，全部用满 → 按指令停下上报，不再触发

## 判据逐条（R3 数据，harness 三处法证修复后全指标可信）

### H1 压力保护 — **FAIL**（§6.4 → PARKED）

三种子注入腿（tcp_mem=1287 1931 2575 页，每腿注入复核+恢复复核见 run log）：

| 种子 | A 腿（无 reserve） | B 腿（reserve） |
|---|---|---|
| s1 | req=60/60, disc=0, abort=0, max=549ms | req=60/60, disc=0, max=549ms |
| s2 | req=60/60, disc=0, abort=0, max=527ms | req=60/60, disc=0, max=549ms |
| s3 | req=60/60, disc=0, abort=0, max=570ms | req=60/60, disc=0, max=543ms |

判据「A 腿 TCPAbortOnMemory≥1 或控制延迟≥5s」**三种子全部不成立**：无 reserve 的控制流零退化。且 `TCPMemoryPressures`/`TCPAbortOnMemory` 累计全程为 0——尽管池峰值 2121-2873 页已越过 pressure(1931) 甚至 max(2575)。

### H2 数据流让出 — **FAIL**（但见噪声注记）

s1: B/A=19%（B=165MB ≪ A=859MB，通过）；s2: 90%（546/607，通过）；**s3: 138%（453/328，违反）** → 按逐种子全过口径 FAIL。注记：同配置单腿 total 在 165MB-859MB 间摆动（leg 位/TCG 噪声主导），×1.05 阈值在单腿样本下信噪比不可判——s3 的 B/A 顺序为 B 先 A 后，腿位漂移贡献未剔除。判据未动，如实判 FAIL。

### H3 无压力无副作用（§7 无注入对照，独立 job）— **FAIL**（噪声注记同上）

| 种子 | 控 p99 差 | 数据 total 差 | tcp_mem 峰值差 |
|---|---|---|---|
| s1 | 4% ✓ | 17% ✗ | 5% ✓ |
| s2 | 6% ✓ | 8% ✗ | 0% ✓ |
| s3 | 19% ✗ | 20% ✗ | 1% ✓ |

内存基线（本轮修通的 sockstat mem 按名取值）三种子全部 <10% 干净通过；p99/total 差异是单腿样本噪声量级（无注入 B4 腿 943MB vs R3 同配置 2405MB，跨 run 2.5× 摆动）。

### H4 锁定值生效 — **PASS**（机制本体完全正常）

三 B 腿 `sndbuf_ret=0 reserve_ret=0 reserve_get=1048576B`（artifact ctl.log 实证）；ss 全程 tb=2097152（2×1MB，§9.2 惯例）样本 128/125/124 个、tb_bad=0、零偏移，贯穿整腿压力窗。

## 与探针轮一致性检查（PM 要求项）

| 项 | 探针 R4（run 51803527395） | 正式轮 R3 | 一致性 |
|---|---|---|---|
| SO_RESERVE_MEM 常量 | 73 | 73 | ✓ |
| setsockopt 返回 | sndbuf 0 / reserve 0 | 三 B 腿全 0/0，reserve_get=1048576B | ✓ |
| ss 锁定 | 26/26 采样 tb2097152 | 128/125/124 采样 tb2097152，0 bad | ✓ |
| 控制流延迟 | 75/75, avg 297ms, max 540ms | 60/60, avg 284-317ms, max 543-618ms | ✓（≈RTT 有界） |
| 注入有效性判据① | Pressures 0→7, Chrono 15748 | **Pressures 全 0**（见机制归因） | ✗ 差异点 |
| 池峰值 | （探针期未修 sockstat，无数据） | 注入腿 2.1-2.9k 页 vs 无注入腿 13.7-14.6k 页 | **max 限额 5× 压差实锤生效** |

## 机制归因（本轮的核心产出）

1. **限额生效、计数器哑火**：注入后池峰值被 cap 到 max(2575 页) 附近（对比无注入腿 13.7-14.6k 页，5× 差），但 `TCPMemoryPressures`/`TCPAbortOnMemory` 全程 0——v7.2 per-cpu 批量记账（prereg §9.4：mem_pcpu_rsv 默认 1MB/CPU，1G/4CPU guest ≈ 4MB = max 的 40%）吸收了全部分配请求，`__sk_mem_raise_allocated` 慢路径（唯一触发计数/拒绝的路径）从未执行。
2. **5 字节控制写结构免疫**：控制流小写在 per-cpu 批量余量内完成，与池耗尽解耦——「无 reserve 控制流会在 pressure 态被杀/卡」的 H1 前提，在本内核/负载形态下**结构性不成立**，与注入强度无关（R1 原配方、R2 div48/16 流、R3 div96 硬顶三档都未产生 A 腿退化信号；R2 反而实证 16 流在 CPU 受限态把每流 sndbuf/池压得更小，「加并发流」在此 regime 反向）。
3. **结论（§6.4 条款套用）**：SO_RESERVE_MEM+SNDBUF_LOCK 机制本体在 7.2.11 上工作正常（H4 + 探针判据②全复现），但保护收益在 CI guest regime 无可观测场景 → **H1 FAIL → 方向 PARKED 记档**，无落地动机。复活前提（如需）：①调低/关闭 mem_pcpu_rsv 使慢路径可达；②控制流形态改大突发（逼近 §3 的「单次 burst 上界×4=1MB」上界）使写路径真的需要 raise；③先在真实多连接形态复测。

## 轮次与 harness 修复史（预算 3+3 用满）

| 轮 | 正式轮 run | 结果/死因 → 修法 |
|---|---|---|
| R1 | 51805169078 | H2 total 全 0（腿内 122s 中杀 iperf(-t125)，JSON 无 end 段）→ 自然跑完再收；H1-A 无退化 |
| R2 | 51807514424 | total 仍 0/漂移：iperf stderr `2>&1` 混入 JSON（jq 解析失败静默归 0）→ stderr 分流+sum_sent 兜底；mem 恒 0：soak24h 抄来的 `/proc/sockstat` 路径不存在（真身 `/proc/net/sockstat`）→ 修路径；§9.3 升级 div48/16 流 → pressures 仍 0（加流反向实证） |
| R3 | 51811097243 | harness 全部干净（total/mem/tb 真值齐）→ 判据判决如上，预算用满停 |
| H3 | 51805329152 / 51807519553 / 51811108567 | R1 total 空转 vacuous-pass（不计）；R2 totals 污染 FAIL；R3 数据全真 → 判 FAIL（噪声界） |

## 非目标遵守

判据/阈值全程未动（H2/H3 的 FAIL 是按钉死阈值如实判）；main 零改动（分支 diff 仅 5 个交付文件 + c1-beta-probe 分支副本接线）；内核零改动；生产 VPS 零接触；无 xray 落地动作。

## 产物

- 正式轮 artifact：`socket-reserve-formal-seed1`（run 51811097243 / 51811108567，retention 7d）；本地缓存 `D:/tmp/formal_r2|formal_r3`
- 探针报告：`reports/prereg-socket-reserve-probe.md`（VERDICT: PROBE_PASS）
- 分支：`ci/socket-reserve-ab` @ 167050ad1a（含全部 harness：socket_reserve_ab.sh / control_client.c / tcpmem_inject.sh / socket-reserve-ab.yml / c1-beta-probe.yml 分支副本）
