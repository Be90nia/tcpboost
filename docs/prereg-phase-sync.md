# prereg: V4 相位同步与弱流恢复干扰假设检验（issue #1 §3 / design §2-§3）

状态: **冻结 (FROZEN)** ｜ 冻结日期: 2026-12-29 ｜ 阶段: V4（issue #1 执行序第 4 步 = A2/A3 前假设检验轮）
纪律: 本文件冻结 V4 的观测定义与 cell 判据；不改既有冻结文件（`docs/prereg-car-d30-thresholds.md`、
`docs/prereg-srp-thresholds.md`、V2 rig 判据）。本文件只做**假设检验/证据分级**，不做算法 A/B 判定。

> 透明性声明: 指标口径在**查看既有 run 52475716705（V3 验证 run）的探索性统计之后**冻结；
> 冻结先于任何 V4 Stage B cell 派单与数据采集，Stage A 既有数据仅按本冻结口径重算一遍。
> 因无内核 tracepoint（V4 不动内核），probe 时刻只能用 harness `ss -tin` 30s 采样点代理——
> 分辨率 ~34s vs design §2.3 的 w=1×min_rtt≈150ms（粗 ~226×），**亚秒级相位对齐不可判定**，
> 本文件测的是 34s 尺度上的 UP 风暴/持续重合（PSI_tick），不冒充 tracepoint PSI。

## 1. 观测定义（冻结）

数据源: soak 输出目录 `ss_samples.log`（每 tick 每流 socket 快照）+ `streams/stream-*.jsonl`（iperf3 逐流区间）+ `perflow.json`。

### 1.1 逐流相位分类（每 tick 取该流数据 socket = 该端口 bytes_acked 最大者）
- `UP`（probe 探测相）= `pacing_gain ∈ [1.2, 2.0)`（实测 1.25/1.375 族）
- `STARTUP` = `pacing_gain ≥ 2.0`（实测 2.885）——与 UP 分开计，不计入 probeUP
- `DOWN` = `pacing_gain < 1.0`（0.75/0.85 族）
- `CRUISE` = 其余 `[1.0, 1.2)`
稳态窗: 剔除每个流自身首个 ss tick 起 **120s**（与 CAR/D30 稳态窗一致）。

### 1.2 PSI（Phase Sync Index，tick 代理）
- **主指标 PSI_state**（瞬时重合）:
  - 观测重合率 `O = Σ_t C(k_t, 2) / (T · C(n,2))`，`k_t` = tick t 处于 UP 的流数，T = 稳态 tick 数，n 流数
  - 独立期望 `E = mean_{i<j}(q_i·q_j)`，`q_i` = 流 i 稳态 UP tick 占比（各流边际独立假设）
  - `PSI_state = O / E`；≈1 独立，≫1 同步；E=0 时记 null。
- **辅助指标 PSI_start**（UP 起点重合，泊松）: UP 起点 = UA tick 且上一 tick 非 UP（稳态窗内）；
  两流起点 tick 差 ≤ 1 tick（≈34s）计重合。`PSI_start = O_start / E_start`，
  `E_start = Σ_{i≠j} N_i · (λ_j · 2τ)`，λ_j = N_j/稳态跨度，τ = tick 中位间隔。
- 判读阈值（跑 cell 前钉死）: `PSI_state ≥ 1.5` 记 **同步签名**；`< 1.5` 记无签名。

### 1.3 collapse 与 probeUP 对齐
- collapse 事件: 与 `scripts/analysis/perflow_analysis.py` 完全一致（`R_i(t) < 0.30·R_ref` 连续 ≥3 区间，
  间隔 > max(2×区间,5s) 断开）；每 run 用其 `perflow.json` 的 `r_ref_acc_mbps`（provisional S0）。
- **probe 邻接事件**: 弱流 collapse 窗口 `[start−τ, end+τ]` 内，至少一个**其它流** tick 处于 UP（`gain∈[1.2,2.0)`）。
- **恢复期打断**: collapse 结束后到首次恢复（`R ≥ 0.8·R_ref`，同 perflow 定义）之间，至少一个其它流 tick 处于 UP。
- 独立期望基线: `P_adj = 1 − Π_{other}(1 − q_other)^{k_ticks}`，k_ticks = 窗口覆盖的 tick 数
  = max(1, round((end−start+2τ)/τ)+1)，q_other = 其它流稳态 UP 边际占比均值（保守按单流最大 q 亦报）。
- 每事件记录: collapse 起止相对流起点秒、dur、邻接其它流 UP tick 偏移、恢复耗时、是否恢复期被打断。

## 2. Stage B cells（30m 探针；不动内核/算法；c2_mode=0，release v7.2.11，beta=64，tbf 400mbit，jitter 0，loss 0.5%，8 流）

| Cell | label | 启动形态 | 目的 |
|---|---|---|---|
| C-sync | v4sync | `stagger_sec=0`（固定同步启动，8 流全同起） | 同步基线 PSI |
| C-rand | v4rand | `stagger_sec=rand:60`（各流独立均匀 0–60s） | 去同步对照 PSI |
| C-weak | v4weak | `stagger_sec=0, weak_streams=2, weak_delay_sec=60`（6 强全速同步起 + 2 弱晚 60s） | 强流探测 vs 弱流 collapse/恢复 |

每 cell 必须 `RIG_VERDICT: VALID` 且 `perflow.json` 含 8 流；否则该 cell 无效（INVALID，不纳入结论）。
单轮 30m → 全为 **record-only**（无多轮中位数，不做算法收益声明）。

## 3. 假设判据（跑 cell 前冻结）

- **H1 相位同步签名**: C-sync `PSI_state ≥ 1.5` 且 C-rand `PSI_state < 1.5`（启动形态可改变稳态重合度）
  → 同步对启动相位敏感；两 cell 均 <1.5 → 无同步签名（稳态自去同步）；两 cell 均 ≥1.5 → 启动无关的持续同步。
- **H2 强流探测压回弱流恢复**: 在 C-weak 中（弱流 = 晚启动 2 流；事件排除各流自身首 120s）:
  - n_collapse(弱流) ≥ 2；
  - probe 邻接率 `observed ≥ 0.5` 且 `observed / P_adj ≥ 2.0`；
  - 且至少 1 个弱流 collapse 的恢复期被强流 UP tick 打断。
  三条同时成立 → **H2 EVIDENCE**；n_collapse < 2 → INCONCLUSIVE；否则 NO_EVIDENCE。
- **V4 总裁决**:
  - `V4_EVIDENCE`: H2 EVIDENCE（强流探测与弱流 collapse/恢复时间耦合；D3/SRP 立项建议成立的前提之一，
    tracepoint 级复验仍是立项最终门槛——见 design §6）。
  - `V4_INCONCLUSIVE`: 关键 cell 无效（RIG≠VALID）或 C-weak 弱流事件 <2。
  - `V4_NO_EVIDENCE`: 其余（H2 未成立且/或无同步签名）。
- 负结果纪律: 任一判据不成立即如实记录，不换指标重判、不调阈值；D2/D3 内核实现不在本轮范围。

## 4. 冻结记录

| 日期 | 变更 | 批准 |
|---|---|---|
| 2026-12-29 | 初版冻结（V4 假设检验轮：tick 代理 PSI_state/PSI_start + H1/H2/V4 判据） | V4 任务书（PM） |
