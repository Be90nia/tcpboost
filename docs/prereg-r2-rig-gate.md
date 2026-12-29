# prereg: Rig Validity Gate 判据修订 R2（formed / excess_retrans）

状态: **冻结 (FROZEN)** ｜ 冻结日期: 2026-12-30 ｜ 修订原因: **M4 复查 Q3**（docs/reviews/v4-review-m4.md §3：rig 门两条判据落在噪声带，约 1/4 合格 cell 随机 INVALID）｜ 批准: PM（已批口径，V5 派单契约）
纪律: 本文件与 `scripts/rig_gate.sh` 头注释 R2 块共同构成审计痕迹；冻结后修改阈值 = 判据变更，
须 PM 显式批准并追加变更记录节。**本修订只影响冻结之后的 run；V1–V4 已出 verdict 不回溯改判**
（V4 C-weak 的 INVALID 维持原判，其成因由 M4 复查解释）。硬条款不变：INVALID/INCONCLUSIVE 的
run 不得计为算法 PASS/FAIL（issue #1）。

## 1. formed 判据修订

**旧判据（作废）**: 贴顶比 `p50(ss total) / p90(ss total) >= 0.85`，capacity_est = ss delivery_rate
瞬时和的 p90。

**失效原因（M4 复查 §3.1，本复核重算）**: ss p90 是采样噪声上尾（>tbf 400 达 27%，v4weak 507），
单次 55 样本的尾统计量抖动即可翻门（v4sync/v4rand/v4weak 的 ss-p50 逐字相同 425.9/425.1/426.6，
差别全部来自 p90 462.1/458.9/507.4 → formed 0.921/0.926/**0.841**）。权威 iperf 口径三 cell p50
396.2/392.2/395.1（= tbf 400 的 98-99%）→ C-weak 的瓶颈与另外两个 cell 一样形成了，`formed=0`
纯属测量口径伪影。

**R2 判据（冻结）**:
- **TBF_RATE 配置时**: `p50_iperf3 >= 0.9 × TBF_RATE`。iperf3 记账 = streams/*.jsonl 逐流区间
  求和按秒桶聚合（权威口径，docs/prereg-car-d30-thresholds.md §5 同源）。PM 批准系数 0.9
  （M4 原文建议 0.85；实测稳态 p50 ≈ 0.98-0.99×tbf，0.9 仍留 8-9% 裕度且更保守）。
- **无 TBF_RATE（off）**: 回退 `p50_iperf3 >= 0.85 × p90_iperf3`（贴顶比，同构旧判据但改用
  iperf 权威口径）。
- **ss delivery_rate 口径降级辅助观测**: p50_total/p90_total 照常计算并写入 rig_verdict.txt
  （capacity_est_mbps 等字段保留），不参与 formed 判定。
- **iperf3 记账缺失且 TBF_RATE 配置时**: `INVALID`（关键采样缺失 — R2 权威口径无输入，不得静默
  降级；rig_verdict.txt 注明）。无 tbf 的旧产物沿用 ss 降级口径并在 `formed_src=ss-degraded` 标注。
- demand 判据不变（贪心形态 demand=uncapped → 恒过；app-limited 形态维持 `demand >= 1.1×p90_ss`
  现状，非本轮修订对象）。

实现: `scripts/rig_gate.sh` formed 块（`formed_src` 字段记录口径: iperf-vs-tbf(0.9) /
iperf-stick-top(0.85) / ss-degraded）。

## 2. excess_retrans 阈值修订

**旧阈（作废）**: `max(0, retrans_pct − α×loss_pct) <= 2.0%`（α=1，PM 终审①）。

**失效原因（M4 复查 §3.2）**: V4 三合格 cell 实测 1.86 / 1.58 / 2.04，mean 1.83、样本 SD 0.232、
极差 0.46pp → 旧阈 2.0 坐在分布均值上方约 0.7σ，**约 1/4 的合格 cell 随机 INVALID**（v4weak
2.04 > 2.0 即此）。阈值坐在噪声带里 = 门在掷硬币，不是 cell 配错。

**R2 阈值（冻结）**: `max(0, retrans_pct − α×loss_pct) <= 2.5%`。
- 依据: 校准分布 mean + 3SD = 1.83 + 3×0.232 ≈ 2.52 → 取 2.5（3σ 上界，覆盖合格 cell 的
  TCG 抖动带）。
- α=1（SACK 下限）与 loss_pct 扣减口径不变（PM 终审①公式原样）。
- 已知残余: 校准样本 n=3，SD 估计本身不确定性大；更多合格 cell 入校准集后由 PM 批准再校
  （不在本冻结内调）。

实现: `scripts/rig_gate.sh` `SPURIOUS_MAX_PCT=2.5`（常量化，F8 一并修复：判定块改用常量，
不再硬编码字面量）。

## 3. 校准分布（V2-V4 合格 cell，审计痕迹）

| cell | excess_retrans | iperf p50 (Mbps) | 判定来源 |
|---|---|---|---|
| v4sync | 1.86% | 396.2 | M4 复查 §0 重算 |
| v4rand | 1.58% | 392.2 | M4 复查 §0 重算 |
| v4weak | 2.04% | 395.1 | M4 复查 §0 重算 |
| 统计 | mean 1.83 / SD 0.232 / max 2.04 | — | mean+3SD ≈ 2.52 → 2.5 |

## 4. 生效与回滚

- 生效: 本文件随 `scripts/rig_gate.sh` 修订同一提交冻结；其后所有 rig 判定（V5 15 cell 起）
  按 R2 口径。
- 回滚: 仅 PM 批准后在变更记录节登记，禁止静默调阈。
- 与既有判据的关系: jitter 门（minrtt/BASE ≥0.8）、覆盖率门（≥90%）、binding 观测降级、
  minrtt/srtt 观测降级均**不动**（R1/终审②口径维持）。

## 5. R2.1 修订: 臂间相对超额重传门（A1 缺口，PM 批口径）

**缺口来源**: A1（reports/a1-c2-offon.md）实证 C2' 早重探臂机制性抬升超额重传
（on 臂三轮 4.55/3.48/4.22% vs off 臂 1.81/1.89/2.21%）——"机制本身抬升重传"的处理臂会被
绝对门 2.5% 结构性拦截（三轮 INVALID → A/B 判 INCONCLUSIVE），门把处理效应误判为 rig 失效。

**R2.1 判据（冻结）**: 配对 A/B 批中，**处理臂 cell 的 excess_retrans 门 =
max(2.5%, 2 × 对照臂中位)**；对照臂 = 同 run 批的 off/基线臂三轮 rig_verdict 的
excess_retrans_pct 中位。对照臂缺失的单臂 cell 沿用绝对门 2.5%。
- 实现: `scripts/rig_gate.sh` 接受可选环境变量 `RIG_REL_EXCESS_CTRL_MED`（对照臂中位数，
  批分析侧计算后传入重评估）; 未设置 = 绝对门（H2′ 等单形态批照旧）。
- **guest 内首判维持绝对门不变**（rig_verdict.txt 原样留存审计）；相对门只在批分析重评估时
  生效并双重记录（绝对门 verdict + 相对门 verdict），禁止只留一份。
- 已知局限: 对照臂 n=3 中位数本身有噪声；2× 系数 = A1 实测比值 ~2.2 的保守化取整。

## 6. 变更记录

| 日期 | 变更 | 批准 |
|---|---|---|
| 2026-12-30 | 初版冻结: formed 改 iperf 权威口径（0.9×tbf），excess_retrans 2.0→2.5 | PM（V5 派单契约，M4 复查 Q3） |
| 2026-12-30 | R2.1: 臂间相对门 max(2.5%, 2×对照中位)（A1 缺口，处理臂不因机制性重传被误判 rig 失效） | PM（H2′ 派单契约） |
