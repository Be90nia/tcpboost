# BBRPlusV3 vNext 算法调整设计（设计稿，不含实现）

日期: 2026-12-29 ｜ 权威输入: issue #1（设计与验证规范）｜ 状态: DRAFT — 按 issue §执行顺序，本稿只定结构与验证设计，不定收益
读者契约: 本文档不写代码/patch；所有"字段/参数"是结构映射与命名约定，不是实现。所有收益断言均为待验证假设，遵守"负结果也是结论"纪律（issue §判定规则）。

## 0. 定位、证据边界与红线

**证据等级声明**（沿用 c2-v2-gate.md §5h 真判修订的三分法）：
- E-A（有效）: iperf3 逐流记账口径的总量证据（GATE-A 30m +34.7%/+40.7%，单对臂未复跑，标注"单次"）。
- E-X（作废）: 一切依赖 soak min/max 列（awk 字典序）与首末窗对比的结论（5h gated FAIL、7.2.11 5h PASS、c811f10 的 min −37.9%）。
- E-N（待取）: rig 有效条件下的 C2' 相位/强弱流干扰证据、时间常数单因素证据——**本稿全部新机制都落在 E-N 层**。

**红线（不可在本设计内越界）**：
- 不重开 PARKED 方向: socket reserve（FORMAL_FAIL）、qdisc tin（GATE_PARKED）、类盆原形进 CC（theory_check P2/P3 判定无挂载点）、淹没原样进持续流（P6 零和）。这三条约束了 §3 SRP 的形态：**只约束探测调度，不分配容量、不设类别优先、不做积压优先**。
- 不宣称 C2' 去同步 + SRP + 常数重标定组合已有收益（issue §0: 未证明 1+1+1>3）。
- 不推翻"测量有效性先行"执行顺序（issue §建议执行顺序 1-6）。

**本稿四个设计块**: D1 五模块切分（结构重构蓝图）、D2 C2' 相位去同步、D3 Service Recovery Protection（有界恢复保护）、D4 时间常数标定矩阵。D5 消融矩阵是它们的验证计划。

---

## 1. D1: 五模块职责切分 → 内核结构映射

issue §5 要求职责分离。现状（`create_bbrplusv3.sh` 生成的 tcp_bbrplusv3.c = xanmod BBRv3 拷贝 + 注入）已有三个半模块，缺 guard 与 evidence。切分原则：**依赖方向单向** `estimator → probe scheduler → rate controller`，guard 只向 probe scheduler 输出预算钳制，evidence 在内核决策路径之外。

| 模块 | 现状实体（可复用） | 新增/改动 | 状态所有者 | 输入 | 输出 | 更新频率 | 失效行为 | 可观测字段 |
|---|---|---|---|---|---|---|---|---|
| M1 容量估计 | `bbr_max_bw` 窗口 max 滤波、`bw_latest`（kalman_enable=1 时被 kalman 平滑覆写）、`min_rtt_us`/`probe_rtt_min_us`、`rs->delivery_rate`；cp-1 change-point（默认 off） | 不新增；只把"谁消费谁"钉死（D2/D3 只读） | per-flow `struct bbr`（`bw_latest`, `max_bw[]`, `kalman_x`, `min_rtt_us`, `cp_*`） | `rs->sample_bw`/`rs->rtt_us`/`rs->is_app_limited`（BBR 自带信号，全复用） | `bw_latest`, `max_bw`, `min_rtt_us` | 滤波 per-ACK；消费 per-round（`round_start`） | kalman/cp 关闭即回 vanilla 滤波链（现状默认）；无新失效面 | ss `bbr:(bw,mrtt)`；可选 tracepoint |
| M2 探测调度 | `bbr_check_time_to_probe_bw` + `probe_wait_us`（上游已含 0-1s 随机 wall jitter + 0-1 随机 rounds）、`cycle_idx`(UP/DOWN/CRUISE/REFILL)、注入的 C2' 早触发（绕过 wait）、2s0 PROBE_RTT 首触发随机化 | D2: per-flow init 相位偏移 + C2' 有界 jitter（`c2_arm_until_us`）；D3: 读 `probe_budget_cap` | per-flow `struct bbr`（`cycle_idx`, `probe_wait_us`, `probe_rtt_min_stamp`）+ 新增 2 字段（`u32 c2_arm_until_us` + `u8 c2_defer_cnt`，§2.2） | M1 估计值、guard 的 budget cap、`get_random_u32` | probe 起止、UP 幅度/时长 | wall clock + per-round 双节拍（现状即如此） | jitter=0 ⇒ 回现状；budget_cap=满 ⇒ 回现状；C2' off ⇒ 早触发消失 | `pacing_gain` 序列（ss 可见）、新增 probe 起止 tracepoint |
| M3 速率控制 | `pacing_gain`（cycle 查表 + pi_gain_delta + mlfq 乘数）、`cwnd = cwnd_gain×BDP` 钳 `inflight_hi/lo` | **不动**。guard 的约束只落在 M2 的预算上，M3 不读 guard | per-flow `struct bbr`（`pacing_rate`, `inflight_hi/lo`, `mlfq_level`） | M1 + cycle 相位 | pacing_rate, cwnd | per-ACK | 现状即 vanilla 语义 | 现有 ss 字段 |
| M4 恢复/公平 guard | **无**（现状空白；C2' 是探测触发器不是 guard） | D3 全新，默认 off | per-flow 分类状态（`struct bbr` 新增 ~24B）+ **共享仲裁 registry**（全局 bounded，先例 lotspeed-1 hashtable） | M1 只读 + registry 发布/订阅 | `probe_budget_cap`（仅此一个输出） | 发布/分类 per-round；仲裁读 per-探测决策 | registry 满/锁失败/TTL 过期 ⇒ guard 退化为 no-op（不保护也不让出） | 新增 ss/tracepoint 字段（见 §3.6） |
| M5 测量/evidence | harness 侧: iperf3 逐流记账（权威）、ss 快照（辅助）、soak_analyze 环境门 | 内核侧只加**旁路 tracepoint**（probe 起止、guard 状态迁移），不进决策路径 | harness + tracepoint | 内核事件 | CAR/D30/恢复/公平时序 | 按预注册采样周期 | 采集缺失 ⇒ 判 INVALID（issue §Rig Validity Gate），不降级为 PASS | analyzer 输出三 verdict（Algorithm/Rig/Measurement） |

**单向依赖声明**：M4 ← M1（只读）；M2 ← M4（只读 budget cap）；M3 不读 M4。禁止：guard 写 M1 状态、guard 直接写 pacing/cwnd、M5 的值回灌任何 M1-M4（验收事实与控制器内部估计分离，issue §5 末段）。

**M4 不得成为第二套速率控制器**（issue 明令 + 内部先例）：
- 先例 1（反例）: cp-1 独立 per-flow 触发器在共享瓶颈下争抢误触发自锁（run 38096269627 soak，min −63%）——per-flow 独立控制器读共享信号并各自反应 = 振荡温床。
- 先例 2（正例）: lotspeed-1 跨连接 min_rtt 缓存 = 共享状态的单一起源+审核形态（RCU 读 + spinlock 写 + TTL + bounded entries + 默认 off）。
- 结论: M4 的**仲裁状态必须共享**（谁受保护由客观比值判，不由各流自封），**让出幅度必须由 M2 常数封顶**（guard 只有开关，没有速率自由度）。

---

## 2. D2: C2' 探测相位去同步

### 2.1 现状与同步来源
- 上游 BBRv3 已有部分去同步：`bbr_reset_probe_timing` 的 `probe_wait_us = base + U[0, bw_probe_rand_us]`（rand=1s 实读）+ `bw_probe_rand_rounds=2`；2s0 已把首次 PROBE_RTT 随机回填。
- **C2' 绕过了这套随机化**：证据条件（`bw_latest×2 < max_bw && !app_lim_prev`）成立即立刻 refill→UP。共享瓶颈下各流的 max_bw 由同一轮 STARTUP 风暴定标、bw_latest 由同一次 loss 事件压低 → 条件同时成立 → 相关 probe 风暴。5h run 实测 probeUP 占比 53-57%（E-X 层 rig，仅作"持续占用"线索，不作性能结论）。

### 2.2 三层设计（由轻到重）
| 层 | 机制 | 内核形态 | 状态 | 依赖 |
|---|---|---|---|---|
| D2a | per-flow init 相位偏移 | `bbr_init` 时按先例 2s0 把 probe 相位时间戳回填 `U[0, offset_win_us]`（offset_win 上限 = 一个 probe 周期），散开新建连接的探测起点 | 无新状态（复用现有 stamp） | 无，独立可测 |
| D2b | C2' 触发 jitter | 条件成立时置 `c2_arm_until_us = now + U[0, c2_jitter_us]`，到期**复查条件仍成立**才 fire；条件失效即撤销。`c2_jitter_us` 默认 0 = 现状 | 新增 `u32 c2_arm_until_us` | 无，独立可测 |
| D2c | 同步抑制 | fire 前查 registry：若 Δw 内已有他流 fire，则顺延一个 jitter 窗（有界，最多 `c2_defer_max` 次顺延，防饿死探测） | 每流新增 `u8 c2_defer_cnt`（顺延计数）+ 复用 D3 registry 读口 | 依赖 D3 落地 |

**约束（issue §3 明令）**：jitter/顺延不得破坏恢复速度——上限 = 预注册的"预期恢复时间"的一个小比例（建议 ≤1 个 min_rtt，跑前冻结），且 D2b 到期复查保证证据消失时不空探测（保 P8a 的"证据触发"语义，不退化为固定周期）。

### 2.3 相位同步度（可测定义）
- **PSI（Phase Sync Index）** = 观测重合率 / 期望重合率。观测：一对 flow 的 probe 开始时刻差 ≤ w（w = 1×当时 min_rtt，预注册）计一次重合；期望：同一流量下泊松独立的解析期望。PSI≈1 = 独立；PSI≫1 = 同步。
- 数据源：M2 的 probe 起止 tracepoint（per-flow 时间戳），per-flow 时序采集（issue 执行顺序第 3 步）就绪后可算。
- 验证判据：固定同步启动 vs 随机启动 vs D2 开启三组对照（issue §3 要求），报 PSI + CAR/D30 + 收敛时间。**通过条件：PSI 下降且 CAR/D30/收敛时间不劣化**；若 PSI 降但收敛劣化 = FAIL（不得以降 PSI 买同步）。

### 2.4 外部对标（reports/bbr-survey-2026-12-28.md §②；momus #4）
- **PAM'24 "Promises and Potential of BBRv3"**（MPI+VU，Best Paper；25G testbed，100Mbps/100-160ms）：探测相位自同步是 v3 多流公平性差的外部实证根因之一——5 流 32×BDP 时 v3 公平性全场最差（JFI 0.80）；staggered 启动 + 16×BDP 深缓冲下晚到流 **>4min** 才拿到公平份额；RTT 不公平（160ms vs 10ms，JFI≈0.75）。
  - 借：①同步病理的同域外部实证（自同步非本稿臆造）；②staggered+深缓冲复现模板（已落 §5 E0/A3 场景与扰动注入）；③把"探测相位分布"当一等观测对象（PSI 的合法性来源）。
  - 差异为何：PAM'24 归因于 **ProbeRTT** 周期自同步（本库 2s0 已随机化其首触发）；本稿 D2b 主攻 **C2' 证据触发的相关性**（绕过了上游 0-1s 随机窗）——机制在不同层，故 A2 对照必须分源报同步贡献（PROBE_RTT vs C2'）：若 PSI 主贡献来自 PROBE_RTT，D2b 判 no-op，防修错层。
  - 避开什么：PSI 只是中介观测，禁作目标函数（issue 明令"不得仅为降低同步指标牺牲收敛"）；通过条件钉死在 CAR/D30/收敛时间。
- **KIT "Insights into BBRv3"**（IFIP Networking 2025，真硬件 100M-10G）：bw max-filter 对 jitter 敏感——1ms jitter @10ms RTT/500Mbps 即 >1% 系统性高估 → CRUISE 相位持续积队。
  - 借：§4 C04/C27 敏感性实验的方向预期（max-filter 高估 → max_bw 抬高 → C2' 阈值更易越线）；rig 门强制 jitter=0 与该结论同向。
  - 差异为何：KIT 是估计器诊断，不改调度；D2 是调度侧机制。
  - 避开什么：jitter→高估路径在 rig 修复（jitter=0）后即消失，**不得计为 D2 收益**；D2 判据只在无 jitter 配置下成立。

---

## 3. D3: Service Recovery Protection（有界恢复保护）

### 3.1 先答 issue 的三问（控制权/归属/仲裁）
- **控制权**：guard 不控制速率。唯一输出是 `probe_budget_cap ∈ [cap_min, 1]`，被 M2 消费：UP 段 `inflight_hi` 增长率 ×cap、UP 最长时长 ×cap、C2' jitter 上界抬高。`pacing_rate`/`cwnd`/`inflight_hi` 本体永不改写 → 满足"有界约束其他 flow 的探测"，而不是第二套速率控制器。
- **状态归属**：分类状态 per-flow（`struct bbr`）；**仲裁状态共享**（registry）。内核无瓶颈对象，单 NIC 代理 VPS 场景 = 单 registry 实例（per-netns），形态照抄 lotspeed-1 审核过的骨架（RCU 读 + spinlock_bh 写 + bounded entries + per-entry TTL + 默认 off）。
- **仲裁边界**：registry 判"谁受保护"（客观判据 + 排除 app_limited 流——C2' v2 门同款教训：app-limited 流的比值不可信）；受保护流不能自我豁免探测约束，让出流不能拒绝让出（让出量被封顶，无速率自由度，故无博弈空间）。保护不改变 fq/EDT 的稳态份额分配（保底交给 qdisc，P9"保底+外借"中保底已存在）。

### 3.2 保护判据（全部预注册，跑前冻结）
设 round = 一个 RTT round（`round_start`）：
- **服务基线 srv_base(flow)**（guard 运行时量）= min(自身交付速率 EMA 的历史分位地板（预注册分位，建议 P25 滚动窗）， aggregate_ema / N_active)。N_active = registry 在册非 idle 数据流数。
- **命名分离（M3 修订）**：验收参考速率一律称 **R_ref_acc**（CAR/D30 分子），其公式与数值由 **vanilla 臂（§5 S0）稳态中位数或固定速率**在 V3 阶段独立预注册、冻结于 `docs/prereg-car-d30-thresholds.md`；`srv_base` 冻结于 `docs/prereg-srp-thresholds.md`。**两公式互不引用，R_ref_acc 不取自任何 M4/guard 内部量**——否则 guard 专门作用于基线之下的流，CAR 积分将与控制器行为耦合，破坏 Algorithm verdict 独立性。
- **欠服务** = 交付速率 < srv_base 连续 ≥ K rounds（K 预注册，建议 5）。
- **恢复阶段** = 欠服务成立且交付速率 EMA 在窗口内单调改善（斜率 > 0，窗口 = W1 rounds 预注册）。
- 两者同时成立 ⇒ 该流进入 protected；对其他流生效 probe_budget_cap = 1 − yield（yield ≤ **Y_max = 0.5**，预注册上限）。

### 3.3 有界性与退出（防永久占用，issue 硬条款）
1. **最大保护时长 T_max**（预注册，建议 10 rounds）：**按流累计计（非单次 episode）**，到期无条件退出回标准探测；重入保护须间隔重入冷却窗 C_r（预注册）。累计口径封死"credit 回充 + episode 重入"绕过界（momus #6）。
2. **保护预算 credit**：每流 protect_credit 初始 = C0，保护期间每 round 衰减 δ；仅当被保护流出现可观测进展（EMA 斜率 > 0）才回充。credit 耗尽 ⇒ 保护终止。credit 与 T_max 双界相互独立——credit 封单 episode 让出量（拦零进展流），T_max 累计封流寿命内保护总时长（拦慢进展流的重入绕过），任一触发即退出。
3. **正常退出**：被保护流连续 J rounds（建议 3）≥ srv_base ⇒ 全体解除。
4. **进展停滞退出**：保护期间被保护流 W2 rounds 无改善 ⇒ 解除（继续保护无因果收益）。
5. **负对照（S5 形态，theory_check P3 纪律）**：registry 中无 protected 流 ⇒ `probe_budget_cap ≡ 1`，guard 严格 no-op，逐字段可验证。

### 3.4 与既有机制的相容性
- **mlfq-1（默认 on）冲突点必须显式处理**：mlfq 按连续 loss round 自我降档——弱流恢复期常伴 loss ⇒ mlfq 会同时把它压得更低，与保护方向相反。设计裁决：SRP 不改 mlfq（单机制归因纪律），但消融矩阵（§5）必须含 mlfq×SRP 交叉 cell，且 §4 把 mlfq_loss_rounds/boost_ms 列入标定矩阵。
- **C2' 交互**：C2' 的早重探正是"帮弱流重启探测循环"（68m 设计动机），SRP 的让出方向是"限制强流探测"。两者正交（一个帮、一个让），组合效果在 A4 cell 验证，不预设叠加收益。

### 3.5 稳定性论证摘要
让出只作用于探测预算（探测试验性流量的增长率），不作用于稳态发送率；yield 封顶 + T_max + credit 三重界 ⇒ 最坏情况 = 探测延迟上界有界，稳态速率不受影响 ⇒ 无正反馈环路（对比 cp-1 自锁：那里每流有独立自由度，这里只有一个共享开关 + 封顶幅度）。

### 3.6 可观测字段
- per-flow: `srv_ema`、`below_cnt`、`recover_cnt`、`protect_credit`、`protected`（u8 位域）。
- registry entry: `{flow_key, srv_ratio_fp, phase, last_update_jif}`，TTL + max_entries 同 lotspeed-1。
- tracepoint（旁路）: guard 状态迁移、budget_cap 变化、probe 起止（D2 共用）。harness analyzer 从 tracepoint 重建 per-flow 恢复轨迹（issue §3 要求"按 flow 记录探测相位、服务份额与恢复轨迹"）。

### 3.7 外部对标（Contracts / FaiRTT / PAM'24；momus #4）
- **Contracts**（Agarwal/Arun/Seshan，arXiv 2504.18786）：CCA 经可观测信号向竞争者"广播公平份额"（contract），该设计选择钉死鲁棒性/公平性/拥塞量三角；**固定端到端阈值属 starvation 陷阱类**（点名 BBRv3 BBRLossThresh=2%），并给出识别 starvation 设计 pitfalls 的分析框架。
  - 借：①srv_base 阈值族（K rounds、P25 地板、agg/N_active）冻结前**逐项过 contract 陷阱分析**并写入 prereg-srp-thresholds.md——固定绝对阈值（bps 级）在异质流/容量漂移下系统性误判谁欠服务，故 srv_base 只用相对比值+滚动分位地板+app_limited 排除；②反身性检查：guard 广播的信号会被竞争者利用——本稿 probe_budget_cap 是被动本地钳制、不广播份额主张，reflexivity 低于 contract 形态（补强 §3.1 控制权论证）。
  - 差异为何：Contracts 把 contract 当 CCA 设计原语（需跨流信令）；本稿不做广播协议——单机代理场景无信令面，新原语超本战役范围。
  - 避开什么：任何固定 bps 级阈值（Contracts 点名的 starvation 形态）不得进入 srv_base 与退出判据。
- **FaiRTT**（arXiv 2403.19973，IEEE 2024）：每 ACK 用 BDP×瓶颈带宽×包离站时间重算 inflight 目标，解 intra-protocol elephant/mice 不公平（吞吐比 1.08 / JFI 0.98 / 利用率 98.78%）；仅 NS-3，无内核实现。
  - 借：评测指标组（吞吐比/JFI/利用率）与"intra-protocol 不公平"问题表述——§5 A3 弱流指标与其对齐，结果外部可比。
  - 差异为何：FaiRTT 改 **M3**（inflight 目标推导）；本稿 D3 只钳 **M2** 探测预算——保守一档：改 inflight 推导即触碰速率控制本体，与 issue"guard 不得成为第二速率控制器"冲突；survey 对其处置同为"需改造，先 theory_check 预注册再谈内核"，本稿维持该门槛。
  - 避开什么：不移植 FaiRTT 机制本体（NS-3 结论外推内核无先例兜底）。

---

## 4. D4: 时间常数标定矩阵

规则（issue §4）：每个常数给来源/物理含义/与采样周期关系/敏感性实验；**单因素改动**；未标定前不得随算法结构一起改。现值以 7.4 create script 为准。

| # | 常数 | 现值 | 来源 | 物理含义 | 采样关系 | 敏感性实验设计 | 证据等级 |
|---|---|---|---|---|---|---|---|
| C01 | `min_rtt_win_sec` | 10 | 上游 BBRv3 | min_rtt 滤波窗，过期触发 PROBE_RTT | wall clock | 5/10/20s 三档，单流+8 流，测 min_rtt 滞后与 BDP 偏差 | 上游默认未标定 |
| C02 | `probe_rtt_win_ms` | 5000 | 上游 | PROBE_RTT 调度周期 | wall clock | 2/5/10s，测 PROBE_RTT 频次 vs 吞吐 | 上游默认未标定 |
| C03 | `probe_rtt_mode_ms` | 100 | 7c 注入 | PROBE_RTT 驻留时长 | wall clock | 50/100/200ms | 已注入未标定 |
| C04 | `bw_probe_base_us` / `bw_probe_rand_us` | （上游值/rand=1s） | 上游 | DOWN 后到下次探测的等待基线/随机窗 | wall clock | base±50%、rand 0/1/3s，测探测周期分布与公平收敛 | 上游默认未标定 |
| C05 | `bw_probe_rand_rounds` | 2 | 上游 | 探测等待的 round 抖动 | rounds | 0/2/4 | 上游默认未标定 |
| C06 | STARTUP `pacing_gain` | 2.885 | 7c 注入 | 起步探测幅度 | 无（相位） | 2.77/2.89/3.0，配合 A5 loss 退出 | 已注入未标定 |
| C07 | `drain_gain` | 0.347 | 7c 注入 | DRAIN 排空幅度 | 相位 | 0.347/0.5/0.75 | 已注入未标定 |
| C08 | `full_bw_thresh` | 1.25 | 上游 | STARTUP 退出判据 | rounds | 1.1/1.25/1.4 | 上游默认未标定 |
| C09 | STARTUP `win`（plateau 判定窗） | 10s | 7c 注入 | plateau 识别窗 | wall | 5/10/20s | 已注入未标定 |
| C10 | `loss_thresh` | 3% | 7c 注入 | loss 致 exit 阈值 | per-round | 2/3/8% | 已注入未标定 |
| C11 | `beta` | 76（fleet）/默认 | 上游+参数化 | DOWN 削减幅度 | 事件 | 0.70/0.76/0.85 | 未标定 |
| C12 | **C2' 阈值因子**（`bw_latest×2 < max_bw` 的 2） | 2 | d394c55 | 早重探触发比 | per-round | 1.5/2/3 ×（配 C13 冷却） | 注入未标定（GATE-A 单对臂） |
| C13 | **C2' 冷却**（现状=无） | 0 | — | 两次早重探最小间隔 | wall/rounds | 0/1/4 rounds，主指标 probeUP 占比与 CAR | **缺失，vNext 必补** |
| C14 | **`c2_jitter_us`**（D2b） | 新 | 本稿 | 触发去同步窗 | wall | 0/½min_rtt/1min_rtt/1s；判据 §2.3 | 新 |
| C15 | **SRP K/J/W1/W2/T_max（流累计）/Y_max/δ/C0/重入冷却 C_r**（§3.2-3.3） | 新 | 本稿 | 保护判据与界；T_max 按流累计 + 重入冷却防 episode 绕界 | rounds | 逐个单因素；先跑 K/T_max 两个最敏感者 | 新 |
| C16a | `kalman_enable/q/r` | 0（off）/16/64 | batch-2 | bw_latest 平滑噪声比 | per-ACK | 单独 cell：enable 0/1 × q/r 扫描；判据=bw 跟踪误差与收敛时间 | 默认 off；bisect 负结果（run 38346116724） |
| C16b | `pi_enable/kp/ki/setpoint_pct` | 0（off）/250/8/95% | batch-2 | pacing_gain PI 修正 | per-ACK | 单独 cell：enable 0/1 × kp/ki 扫描；判据=稳态偏差与振荡 | 默认 off；与 kalman 禁同 cell 组合改（bisect 教训） |
| C17 | cp-1（3σ/2 轮/10% 位移/boost 10 rounds） | enable=0 | 7c2-mercury | 估计器重置触发 | per-round | 单独 cell；先例：独立触发器自锁（run 38096269627） | 默认 off，有负结果 |
| C18 | mlfq `loss_rounds`/`boost_ms`/`l2_gain_pct` | 5/1000/70% | batch-5 | 自降档/回升节拍 | rounds/wall | 3/5/8 rounds；与 SRP 交叉 cell | 默认 on 未标定 |
| C19 | `historical_cache_enable` + lotspeed `ttl/min_samples/max_entries` | **0（off）**；300s/8/4096 | 7c-quater | 跨连接 min_rtt 缓存 | wall | 仅 app-limited/短连接形态 cell | 默认 off，登记行 |
| C20a | Cloudflare `tcp_collapse_max_bytes`（netns sysctl + `tcp_collapse_max_bytes_exceeded` tracepoint，create script §9） | 0（off） | create script L1476-1530 | 收端队列满时跳过 collapse，防 CPU 延迟尖峰 | 事件 | 本战役不动（收端通道，rwnd_limited 仅 2%）；如动先 dump 现值 | 登记行（off） |
| C20b | 7.4 基座 collapse-credit（`tcp_collapse_credit_add` / `rcv_collapse_credit` 复位） | 基座常量 | 7.4 tcp_input diff（p74-tcp_input.txt，非本 script 注入） | 收端 collapse 限频 | 事件 | 不动；**进 prereg 前按 7.4 源码复核公式与常量名**（momus #7：C20 原文误挂 script 名下，已分家） | 基座常量，登记行 |
| C21 | `full_loss_cnt` | 6→**0** | 7c-ter/A5（script L142） | **删除 STARTUP loss 退出**——loss 不再致 STARTUP exit，状态迁移语义改动 | per-round | 语义基座行：C06-C09 的 STARTUP 退出实验必须在此=0 基座上做；0/6 对照仅作基座验证 | 在役语义改动 |
| C22 | `startup_max_ms` | 10000 | 7c-ter/A5 | STARTUP 硬上限保险丝（loss 退出禁用后的兜底） | wall | 5/10/20s；判据=正常长 RTT 流被误杀率 | 在役未标定 |
| C23 | `smart_exit_enable/alpha/delta_us` | **1（on）**/85%/5000µs | 7c-quinquies（BBR-n+, PLOS One 2026） | RWND 受限流 plateau 误退修正：bw 降幅地板 + RTT 膨胀阈 | rounds/wall | enable 0/1 × alpha 80/85/90% × delta 2/5/10ms；判据=STARTUP 提前退出率、总吞吐 | 在役默认 on 未标定 |
| C24 | `codel_enable/target_us/rounds` | **1（on）**/5000µs/2 | 7c-sextus | DRAIN 退出改 sojourn 驱动（CoDel 5ms 目标） | rounds | target 2/5/10ms；判据=DRAIN 时长与队列排空率 | 在役默认 on 未标定 |
| C25 | `min_pacing_rate` | 0（off；7.2 fleet 实配 1.875M-87.5M 档） | 老机制参数化 | 速率下限（防饥饿地板） | per-ACK 钳制 | 0/1.25M/12.5M；判据=弱流地板收益 vs 深缓冲积压副作用 | fleet 在役，CI 未标定 |
| C26 | `rto_fc_enable/pct/min_rtt_us` | enable CI 默认 0（script L1212 `= 0`，收益需 RTO 风暴场景 CI 不可测；L1226 描述文案 "default=1" 与实际默认不符，以 L1212 为准）；fleet 实配待 dump；70%/100ms 门 | batch-3 | RTO 后探测上限（**backoff 族，issue §4 点名**） | 事件（RTO 后） | pct 50/70/90% × min_rtt 门 50/100/200ms；判据=RTO 后恢复墙钟与再塌；`rto_seen/rto_fc_fires`（0444）为观测计数 | 未标定 |
| C27 | `pacing_gain_up/down`（模块参数） | 表驱动三组并存：1.25/0.91、1.375/0.85、1.5/0.9 | 上游表+参数化 | PROBE_BW UP/DOWN 幅度 | 相位 | up 1.25/1.375 × down 0.85/0.91；**标定前先 dump 运行值**（三组生效归属需核对生成源） | 未标定 |
| C28 | `startup_cwnd_gain` | 2→**2.25**（9/4） | script L112 | STARTUP cwnd 增益 | 相位 | 2.0/2.25/2.5；判据=起步过冲与 loss | 在役未标定 |
| C29 | `ecn_thresh` | 上游默认（script 未改写） | 上游 | ECN 标记判退阈 | per-round | 仅 ECN 形态 cell；标定前 dump | 上游默认未标定 |
| C30 | `inflight_headroom` | 15%→**12%** | script L145 | inflight 上方保护余量 | per-round | 12/15/20%；判据=CRUISE 余量与 C2'/SRP 触发交互 | 在役未标定 |
| C31 | D2/D3 新参数族（`c2_jitter_us`、`c2_defer_max`、SRP C15 族） | 新，默认 0/off | 本稿 | 见 §2/§3 | 见 §2/§3 | §5 A2/A3 cell 内单因素 | 新 |

---

## 5. D5: 消融实验矩阵（对齐 CAR/D30 验收）

判定指标（issue §验收，跑前预注册）：CAR（**R_ref_acc**——独立预注册参考，与 guard 的 srv_base 分名分离，见 §3.2）、D30（阈值候选 0.30）、最大连续 collapse 时长、collapse 次数、恢复成功率/时间分布、再塌概率、per-flow 份额/Jain/min 份额/max starvation、P50/P95/P99 RTT、有效约束占比。
**五臂**（issue 实验矩阵最低集）：①原始控制器（vanilla xanmod BBRv3，S0/S1 臂）②当前 BBRPlusV3（A0）③仅关 C2'（A1）④去同步（A2）⑤恢复保护（A3）。映射注解：main create script 的 `c2_early_probe` 声明无初始化（内核默认 0=off），故 A0 与 A1 在默认配置下同形态——②/③的区分依赖 A0 显式开启 `c2_early_probe=1` 档（prereg 钉死档位矩阵）。
**workload 轴**（组合集预注册，随 cell 标注）：flow 数 1/2/4/8/16；同质 vs 强弱混合；启动相位 同步/staggered/随机；受控路径轴 RTT 20/75/150ms × jitter 0/5% × loss 0/0.5/2%（单轴单动）；稳态 vs 容量阶跃；app-limited vs 瓶颈受限。
每 cell ≥3 独立重复（≥2 种子），报中位数+CI，不报最佳一次。

| Cell | 内核臂（单机制差） | workload | 验证的机制 | 主要指标 |
|---|---|---|---|---|
| E0 | main（C2 off） | rig 校准配方（jitter=0 恒定延迟） | **无——rig verdict** | 环境门全项（minrtt/srtt、伪重传、约束占比） |
| S0 | vanilla xanmod BBRv3（原始控制器，五臂之一） | 单流；稳态瓶颈 | 原始控制器基线 | 单流吞吐/RTT 分布；**R_ref_acc 独立参考源（V3 冻结取此处稳态中位数）** |
| S1 | S0 与 A0 双臂 | 多流同质；flow 数 2/4/8/16 轴；RTT 20/75/150ms × loss 0/0.5/2% × jitter 0/5% 受控轴 | 同质公平基线 + flow 数/路径轴 | Jain、份额分布、RTT 分位；双臂差 = bbrplusv3 本体效应（不含 C2'） |
| A0 | main | 同上 | 基线 = 原始 bbrplusv3 | CAR/D30 基线分布 |
| A1 | A0 ± c2_early_probe | 同上 + 强弱混跑/晚启动弱流 | C2' 本体（修复 rig 后重立基线） | A0 vs A1 全套时序指标 |
| A2 | A1 + D2a/b（jitter 扫 C14） | 固定同步启动 vs 随机启动 vs 去同步（issue §3 三对照） | 相位同步假说 | PSI↓ 且 CAR/D30/收敛不劣化 |
| A3 | A1 + D3（SRP） | 弱流中途受扰后恢复 + 恢复期强流照常探测。**扰动注入 = repo 自有 PAM'24 模板**（survey §②）：staggered 启动 + 深缓冲（netem 队列上限 = 16×BDP），恢复期注入受控容量阶跃（幅度/时刻预注册） | 恢复保护假说 | 弱流恢复时间/再塌概率；强流 total 不掉出 CI |
| A4 | A2+A3 | 同 A3 | 组合（**不预设 1+1+1>3**） | 与 A2/A3 单机制对照 |
| A5 | A1 × C12/C13（阈值/冷却） | 稳态瓶颈 + 容量阶跃 | C2' 时间常数 | 触发频次、probeUP 占比、恢复墙钟 |
| A6 | workload 轴：app-limited（-b 限速+贪心热身）vs 瓶颈受限 | 同 A1 | 门的正确性（v2 门在 app-limited 形态不误触发） | 误触发率（tracepoint）、 INVALID 判定 |
| NEG | A3 关闭保护判据（负对照，S5） | 无弱流场景 | guard no-op 性 | 与 A1 无差异（有差异 = guard 有寄生效应 = FAIL） |

前置：每 cell 先过 E0 环境门（INVALID/INCONCLUSIVE 不得计入算法 PASS 比例，issue §判定规则）；30m 探针稳 2 轮才上长时 soak（战役纪律）。

---

## 6. 执行顺序对齐与依赖图

issue 顺序 → 本稿设计块的依赖关系（"可并行设计"= 文稿可先写；"实现门槛"= 动内核的前置证据）：

```
V1 awk 修复+重算(已在分支, c2-v2-gate.md §5h 真判)  ──► 一切判定口径
V2 Rig Validity Gate(E0)【已实现: scripts/rig_gate.sh + soak_analyze 合流; 校准数字见 reports/c2-v2-gate.md §V2 校准】                            ──► A1..A6 全部
V3 per-flow 时序采集+CAR/D30+阈值冻结(预注册)        ──► A1..A6 全部; D2 的 PSI; D3 的评估
V4 C2' 相位同步/强弱流干扰对照结论(=A2/A3 前的假设检验轮) ──► D3 是否立项(见下)
V5 时间常数单因素(§4 敏感性列)                       ──► 任何"调参+结构"合并改动

D1 模块切分        : 纯结构文档, 无实现门槛, 可立即采纳为重构蓝图
D2a/D2b 去同步     : 可并行设计; 实现门槛 = V2+V3 就绪(A2 cell 是其首验)
D2c 同步抑制       : 依赖 D3 registry 先落地(共享状态复用, 不另起一套)
D3 SRP             : 可并行设计; 立项门槛 = V4 出现"强流探测压回弱流"的因果证据
                     (tracepoint 级 per-flow 相位×恢复轨迹相关), 或 PM 显式授权探索轮;
                     未过门槛只保留本稿, 不进 create_bbrplusv3.sh
D4 常数矩阵        : 标定实验可随 A1..A5 逐 cell 携带(单因素), 禁一次动多个(V5)
```

**执行红线**：只有 V1→V5 全部就绪且 A1-A3 各自出结论后，才决定是否动算法结构/进新长时 soak（issue 第 6 步）。

---

## 7. 风险与负结果预案（预期收益/风险/失败判据）

| 机制 | 预期收益 | 风险 | 失败判据（预注册，出现即判 FAIL 并回退默认 off） |
|---|---|---|---|
| D2a init 相位偏移 | 降低多连接同起探测碰撞（PROBE_RTT/UP 撞车） | 破坏新连接快速定标；随机性引入方差 | PSI 无显著下降，或 A0 vs A2 total CI 下界 < −5% |
| D2b C2' jitter | 打散相关 probe 风暴；弱流恢复不被成批 UP 撞回 | 恢复墙钟变慢（P8a 收益被吃掉）；条件复查增加实现面 | 恢复时间分布 p50 劣化 > 20%，或 CAR 不降 |
| D2c 同步抑制 | 极端同步场景风暴削峰 | registry 读放大延迟；顺延饿死探测 | probe 间隔失控（>2×周期）或依赖 D3 后仍无 PSI 改善 |
| D3 SRP | 弱流恢复期不被强流探测反复打断（恢复成功率↑/再塌概率↓） | 保护误判（app-limited/短流污染基线）；强流吞吐代价；mlfq 反向叠加；第二控制器化 | 强流 total 中位掉 >5% 且弱流指标无改善；NEG cell 有寄生效应；guard 输出出现在 M3 路径（设计违规，代码评审拦） |
| C13 冷却 | 慢性触发（probeUP 53-57% 占比）降温 | 恢复变慢 | 同 D2b 失败判据 |
| 整体 | — | 把 INVALID/INCONCLUSIVE 混入算法结论 | verdict 三分类（Algorithm/Rig/Measurement）缺一即报告无效 |

**负结果纪律**：任一机制 FAIL ⇒ 默认 off + 预注册报告落 `reports/prereg-<name>.md`（先例：oBBR FAIL 留档、cp-1 自锁留档、c2 VPS FAIL 撤回 c811f10），不重试打包、不换指标重判。

---

## 8. 规范落点

- **命名/参数**：新模块参数沿用 `module_param_named(bbrplusv3_*)` 家族，0644，全部默认 off（C13 冷却、c2_jitter_us、srp_enable 及子参数）；与 §4 矩阵一一对应，每个参数有 PARM_DESC。
- **注入纪律**：沿用 create script 现行守卫三件套（声明唯一性 FATAL 守卫、函数体内位置守卫、触发条件含关键子表达式的接线守卫——7c-bis3 v2 门同款）；struct 扩容锚 unused_N 位（A5-1 同款），每个新块登记字节数（ICSK 256 余量账本）。
- **观测**：新状态走 tracepoint 旁路 + 必要时 ss `bbr:(...)` 扩展；验收事实只用 harness 侧独立记账（M5），ss 点采样列永久降级辅助观测（5h 真判已立的口径）。
- **测试策略**：qemu 功能门（measure_rsa 抗 flaky 形态）→ 30m 探针 ×2 稳 → 长时 soak 一次定生死；预注册文档先于任何 CI 派单落 `docs/prereg-*.md`。
- **文档树**：本稿 = 结构设计（vNext）；验证结论落 `reports/`；预注册**双文件分落**：验收侧 `docs/prereg-car-d30-thresholds.md`（R_ref_acc、D30 阈值、覆盖/缺失率门）与 guard 侧 `docs/prereg-srp-thresholds.md`（srv_base、K/J/W/T_max/Y_max/credit 族 + Contracts 陷阱审查节）——两文件互不引用、验收值不取自 guard 内部量（M3 纪律）。

## 9. 开放问题（不阻塞本稿，阻塞实现）

1. srv_base 公式中的"自身历史分位地板"对短寿命流（<T_max）不可估——是否对短流直接豁免保护（推荐豁免，代价写进 A3 判据）？
2. registry 键：单瓶颈 VPS 可用"每 netns 单实例"，多 NIC/多路径生产形态需要瓶颈标识——本战役先不做（生产是单 NIC 代理，issue 场景一致）。
3. D2b 到期复查的精度依赖什么定时器（软 timer vs per-ACK 检查）——实现期决策，本稿不锁。
