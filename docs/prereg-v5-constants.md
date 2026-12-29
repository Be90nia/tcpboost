# prereg: V5 时间常数单因素敏感性（五常数 × 3 档 × 30m）

状态: **冻结 (FROZEN)** ｜ 冻结日期: 2026-12-30 ｜ 冻结提交: `feature/c2-v2-gate` 本文件所在提交
（sha 见 reports/v5-constants.md 冻结记录）｜ 阶段: V5（issue #1 执行序第 5 步）
纪律: 本文件冻结后修改阈值/档位 = 判据变更，须 PM 显式批准并追加变更记录节。敏感性测试**非调参**
——不改任何算法默认值，不动 create script 常量；产物为敏感性排行 + 后继建议，单轮筛选
record-only，**不构成 A/B 验收判定**（A/B 判据仍以 docs/prereg-car-d30-thresholds.md 冻结值为准）。
rig 判据: R2 口径（docs/prereg-r2-rig-gate.md，冻结于本文件之前）。

## 0. 运行时真值（dump 对照，钉死生效值）

来源: 探针 run 52493752651（label v5dump1，kernel **v7.2.11-tcpboost** release，30m 前置 1m dump）
`runtime_params.txt` 全量 dump；repo 副本 `verify/2026-12-29-v5/dump-probe/20261229T094431Z/`。
**release 内核（profile=2）实际生效值与 design §4「现值」列存在 5 处偏差**（§4 以 7.4 create
script 为准，CI runtime 是 7.2.11 release）:

| 常数 | design §4 现值 | release 运行时真值（dump，BBR_UNIT=256 解码） | 档位归属 |
|---|---|---|---|
| C10 loss_thresh | 3% | **5** ≈ 2%（编码 = %×256/100） | = 指派低档 |
| C06 startup_pacing_gain | 2.885 | **710** = 710/256 ≈ 2.77（编码 = ×256+1 族） | = 指派低档 |
| C07 drain_gain | 0.347 | **128** = 128/256 = 0.500 | = 指派中档 |
| C18 mlfq_loss_rounds | 5 | **3** | = 指派低档 |
| C24 codel_target_us | 5000 | **2000** | = 指派低档 |
| C27 pacing_gain_up/down | 三组并存待归属 | **352/217 = 1.375/0.848** | **归属: 1.375/0.85 组**（另两组 1.25/0.91=320/233、1.5/0.9=384/230 可排除） |
| （连带）kalman/pi_enable | design C16 默认 0 | **1/1**（workflow KALMAN_EN=1 PI_EN=1 硬编码，M4 F13 登记） | 15 cell 间恒定 |

**锚点规则（冻结）**: 每个常数的敏感性基线 = **与运行时真值重合的指派档**（C10=2%、C06=2.77、
C07=0.5、C18=3、C24=2000）——该档 cell 等价于运行时默认重跑，其余档位对比它。

## 1. 档位与写入值（编码对照，冻结）

参数写入走 `/sys/module/tcp_bbrplusv3/parameters/<param>`（f10dcfe harness，写后回读不符 FATAL）。
gain 族编码按 create script 公式（`BBR_UNIT×gain+1` 族，dump 实证 710=256×277/100+1）:

| cell label | 常数 | 档位（解码） | RUNTIME_PARAMS 写入值 |
|---|---|---|---|
| v5-c10-2 | C10 loss_thresh | 2% **（锚点）** | `loss_thresh=5` |
| v5-c10-3 | C10 loss_thresh | 3% | `loss_thresh=7` |
| v5-c10-8 | C10 loss_thresh | 8% | `loss_thresh=20` |
| v5-c06-277 | C06 startup_pacing_gain | 2.77 **（锚点）** | `startup_pacing_gain=710` |
| v5-c06-2885 | C06 startup_pacing_gain | 2.885 | `startup_pacing_gain=739` |
| v5-c06-30 | C06 startup_pacing_gain | 3.0 | `startup_pacing_gain=769` |
| v5-c07-0347 | C07 drain_gain | 0.347 | `drain_gain=88` |
| v5-c07-05 | C07 drain_gain | 0.5 **（锚点）** | `drain_gain=128` |
| v5-c07-075 | C07 drain_gain | 0.75 | `drain_gain=192` |
| v5-c18-3 | C18 mlfq_loss_rounds | 3 **（锚点）** | `mlfq_loss_rounds=3` |
| v5-c18-5 | C18 mlfq_loss_rounds | 5 | `mlfq_loss_rounds=5` |
| v5-c18-8 | C18 mlfq_loss_rounds | 8 | `mlfq_loss_rounds=8` |
| v5-c24-2000 | C24 codel_target_us | 2000 **（锚点）** | `codel_target_us=2000` |
| v5-c24-5000 | C24 codel_target_us | 5000 | `codel_target_us=5000` |
| v5-c24-10000 | C24 codel_target_us | 10000 | `codel_target_us=10000` |

每 cell 开跑后以 `runtime_params.txt` dump 回填验证写入生效（预期 = 写入值；不符 = cell 作废重跑）。

## 2. harness 配置（15 cell 恒定，冻结）

workflow `c1-beta-probe.yml`（--ref feature/c2-v2-gate）: `beta=76`（=模块默认，F1 修复后真实写内核，
锚定一致性）、`c2_mode=0`、`min_pacing_rate=0`、`soak_duration=30m`、`soak_loss=0.5%`、
`soak_delay_ms=75`、`soak_streams=8`、`jitter_pct=0`、`stagger_sec=0`、`weak_streams=0`、
`rotate_sec=1800`（=时长，per-flow 状态活满全程）、`tbf_rate=400mbit`、`kernel_release=v7.2.11-tcpboost`。
并发 ≤3: 每 cell 唯一 label（→ 唯一 concurrency group），调度侧分波 ≤3 并发。

## 3. 判据（跑前冻结，敏感阈值）

- **RIG 门（前置）**: 每 cell RIG_VERDICT=VALID（R2 口径: formed=iperf p50 ≥0.9×400、
  excess_retrans ≤2.5%）。INVALID → 重跑 ≤2 轮（label 追加 `-r1`/`-r2`，全部 run 留审计）；
  两轮重跑后仍 INVALID → 该 cell 记 INCONCLUSIVE（判定不可用），不凑数。
- **敏感性三指标（对照锚点 cell，同常数族内比较）**:
  1. **total**: iperf3 权威逐流记账 per-second total 的 p50（R2 口径聚合）；`|Δ| > 5%` 判敏感；
  2. **CAR**: perflow car_worst（M4 F7 修正后口径，coverage<50% 流已剔除）；`|Δ| > 20%` 判敏感；
  3. **D30**: perflow d30_worst（M4 F4 稳态窗口径）；`|Δ| > 20%` 判敏感。
  - 分析器 = 修后 `scripts/rig_gate.sh` + `scripts/analysis/perflow_analysis.py`
    （F2: ≤35m run ALGORITHM_VERDICT=SKIP，以 perflow/rig 口径为准）。
  - R_ref_acc: 无 S0 冻结值，各 cell 用本 run 稳态中位数 provisional（record-only，跨 cell 仅
    族内相对比较；R_ref 本身随公平份额波动 ~±2%，20% 阈已含此噪声）。
  - 噪声底: V4 三同配置 cell total p50 392-396（±0.5%）、excess SD 0.232 —— 5%/20% 阈高于噪声底。
- **敏感性排行**: 每常数取三档中 |Δ|max（对锚点），跨常数排序输出；方向（增/减有益）随数值报告。
- **每 cell 附加观测**: excess_retrans、probing_pct、binding_pct（观测）、Jain/min_share、
  collapse 次数/时长、恢复时间。不设门，如实记录。

## 4. 范围与非目标（冻结）

- 单机制归因: 每 cell 只动一个常数；15 cell 之外无组合 cell。
- **不在本轮**: C12/C13（需内核改动）、C27 标定（仅 dump 归属）、6h/5h 长跑、生产 VPS、
  V2/V3/V4 冻结判据变更（R2 rig 修订除外）、算法默认值与 create script 改动。
- **F6 登记（C 组，不修）**: C2' 注入点在 `bbr_check_time_to_probe_bw` 函数头，CRUISE 与 DOWN
  两 case 都调用 → 触发不限于 CRUISE，与文档不符。语义级内核修正（加 cycle_idx 守卫）PM 另行
  安排在 A1 之前；本轮 15 cell（c2_mode=0）不受影响，仅登记。
- 已知混杂（record-only 不处理）: release 内核默认与 design §4 的 5 处偏差（§0 表）使「锚点」
  ≠「design 现值」；kalman/pi=1 恒开（F13 登记）——两者在 15 cell 间恒定，不影响单因素比较，
  但外推到「design 基座」时须注明。

## 5. 变更记录

| 日期 | 变更 | 批准 |
|---|---|---|
| 2026-12-30 | 初版冻结: 15 cell 档位/写入值/三指标敏感阈值（total ±5% / CAR ±20% / D30 ±20%）、锚点=dump 真值档、RIG R2 前置 + INVALID 重跑 ≤2 | PM（V5 派单契约） |
