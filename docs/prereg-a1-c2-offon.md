# prereg: A1 — C2' 早重探 off/on 单机制配对（release 内核 runtime param，零内核重建）

状态: **冻结 (FROZEN)** ｜ 冻结日期: 2026-12-30 ｜ 冻结提交: 本文件所在提交（sha 回填 reports/a1-c2-offon.md）｜ 阶段: A1（issue #1 执行序第 6 步前哨，design §5 A0/A1 臂）
纪律: 冻结后修改判据 = 变更，须 PM 批准并追加变更记录。**ALGORITHM_VERDICT 不作为判定**（M4 F2 修复后 ≤35m run 恒 SKIP）；R2 rig 门 VALID 前置。

## 0. 臂定义与标签勘误

| 臂 | c2_early_probe | 语义 |
|---|---|---|
| **A0（基线）** | **0**（= release 默认，V5 dump 实证） | C2' 早重探 off |
| **A1（变化臂）** | **1**（裸门；release 内核上 gated≡裸门，workflow 臂守卫同口径） | C2' 早重探 on |

**勘误注记**: 派单原文 "A0 = c2_early_probe=1 vs A1 = c2_early_probe=0" 与 design §5 惯例
（A0=基线臂 / A1=变化臂）相反，按 design §5 语义执行（上表）；全部方向声明按**参数值**表述，
标签不影响配对判定。如 PM 意图确为反转命名，仅影响报告标题不改结论。

实现: workflow `c1-beta-probe.yml`（c2_mode=0 恒定，env 层不变），臂差异只走 `params`
（RUNTIME_PARAMS 写后回读 FATAL 机制，V5 已验证）: off=`c2_early_probe=0`、on=`c2_early_probe=1`，
每 cell dump 回填验证。其余恒定 = V5 冻结基座: beta=76、30m、tbf 400mbit、loss 0.5%、delay 75ms、
jitter 0、8 流、rotate 1800、min_pacing_rate=0、**mlfq_loss_rounds=3 锁定**（V5 排行第 1 敏感常数，
runtime 默认即最优，本轮不作为变量）。

## 1. 轮数与排程

- 每臂 **≥3 轮**（prereg-car-d30 §5: ≥3 轮中位数才可 A/B）。
- **BA 交替防时段漂移**: 启动序列 off→on→off | on→off→on（并发 ≤3，两波）。
- label: `a1-off-r1..r3` / `a1-on-r1..r3`；RIG INVALID → 重跑 ≤2 轮（label 追加 `-x1/-x2`，全部留审计）。

## 2. 指标（冻结）

- **主指标（判 A/B）**: per-flow CAR_worst / D30_worst（perflow.json，M4 F4/F7 修正后口径；
  R_ref_acc = 各 run provisional 稳态中位数——S0 冻结值缺位，沿用 prereg-car-d30 §1 provisional
  规则，**record-only 相对比较**并全文注明）。
- **辅指标（同表报告，不单独设门）**: CAR_mean / D30_mean / Jain_mean / min_share_mean /
  iperf3 权威 total p50（R2 口径）/ min_stream（F16 时间加权 Mbps）。
- 分析器 = V5 修复版 rig_gate（R2）+ perflow_analysis + soak_analyze（SKIP 不判定）。

## 3. 判定规则（跑前冻结）

1. **双臂中位数差**: 每臂 3 轮的 car_worst / d30_worst 各取中位数，A1(on) − A0(off)。
2. **区间与显著性**: 6 轮标签**精确置换**（C(6,3)=20 种分组，置换分布给出 p 与差值区间；
   n=3+3 下 bootstrap 退化，置换是精确检验）；辅以逐轮重采样 bootstrap（10k）95% CI 作参考区间。
3. **PASS（C2' on 有益）**: 同时满足 prereg-car-d30 §2/§3 通过条件（多轮中位数口径）——
   CAR_worst 下降 ≥20% 且无单流 CAR 恶化 >10%（逐流 3 轮中位数对比）；D30_worst 下降 ≥30%
   （基线臂 D30 中位 <1% 时此条自动满足，报告写明）；且置换 p < 0.05（单侧，方向=有益）。
4. **FAIL（有害）**: CAR_worst 或 D30_worst 中位数恶化 ≥20% 且置换 p < 0.05（方向=有害）。
5. **INCONCLUSIVE**: 其余情形（含方向相反不显著、某臂轮次不足、RIG 反复 INVALID）。
6. 负结果如实报告不包装（战役纪律）；背景先验: C2' 旧口径 CI 5h +39.2%/+36.1%、VPS FAIL
   （c811f10）、GATE-B +20.8%——本轮为**首个有效 rig（R2 门）下的 C2' 单机制定量**。

## 4. 非目标

不动 create script/算法；不碰 6h；生产 VPS 禁入；mlfq/C10/C06/C07/C24 档位不动（V5 已锁定基座）；
不改 V2–V4/V5 冻结判据。

## 5. 变更记录

| 日期 | 变更 | 批准 |
|---|---|---|
| 2026-12-30 | 初版冻结: A0/A1 值定义（含派单标签勘误）、3+3 BA 交替、中位数差+精确置换+bootstrap CI、prereg-car-d30 通过条件移植 | PM（A1 任务书） |
