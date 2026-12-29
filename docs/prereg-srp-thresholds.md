# prereg: SRP/guard srv_base 阈值族（guard 侧）

状态: **冻结 (FROZEN)** ｜ 冻结日期: 2026-12-29（提交 8dff414；2026-12-30 为笔误，M4 审计 F12 更正）｜ 阶段: V3（issue #1 执行序第 3 步）
范围: 本文件只管 guard 侧运行时量 **srv_base 阈值族**；验收侧 R_ref_acc / CAR / D30 冻结于
`docs/prereg-car-d30-thresholds.md`，**两文件互不引用**——srv_base 的公式与数值不进入任何验收
判定，R_ref_acc 不取自 srv_base/aggregate_ema/N_active 任何内部量（M3 纪律，
docs/bbrplusv3-vnext-design.md §3.2/§3.7）。

## 1. srv_base 公式族（冻结）

```
srv_base(flow) = min( floor_i, agg_ema / N_active )
  floor_i  = 自身交付速率 EMA 的滚动 P25 分位地板（窗口 W = 30 rounds）
  agg_ema  = aggregate 交付速率 EMA（α_ema = 0.1/round）
  N_active = registry 在册非 idle 数据流数
欠服务(flow)   = 交付速率 < srv_base(flow) 连续 ≥ K rounds
保护进入       = 欠服务成立 → 该流标记 protected
保护退出       = protected 流连续 ≥ J rounds ≥ srv_base → 解除；全体非欠服务 → 全体解除
```

| 参数 | 冻结值 | 依据 |
|---|---|---|
| 分位地板 P25 | **25**（`P25`） | 滚动低分位抗瞬时抖动；P25 在 8 流稳态下 ≈ 最慢流带附近（issue §3 建议值） |
| 窗口 W | **30 rounds**（`W`） | 覆盖 BBR 3+ probe 周期，避免地板被单次塌陷拉穿 |
| EMA α | **0.1/round**（`α_ema`） | 平滑 scale 秒级波动 |
| K（欠服务进入） | **5 rounds**（`K`） | issue §3 建议值；<5 易误触发，>5 恢复保护过慢 |
| J（保护退出） | **3 rounds**（`J`） | issue §3 建议值；防止进出振荡 |
| T_max（短流豁免） | 寿命 < 30 rounds 的流**豁免保护**（仍被计入 N_active 的候选，豁免期不计入） | floor 对短流不可估（issue §开放问题 1 推荐豁免）；代价写入 A3 判据 |
| Y_max（保护上限） | 同时刻 protected 流 ≤ **N/2**（超过则按欠服务深度排序取前 N/2，防保护风暴） | issue §3 押后条款；防 guard 自身制造公平性反转 |
| credit 族 | **不启用**（V3 冻结期） | 合同未定（design §3.7 差异节：本稿无跨流信令面） |

## 2. Contracts 陷阱逐项检查（design §3.7 / arXiv 2504.18786）

| 陷阱类 | 本设计的规避 | 检查结论 |
|---|---|---|
| 固定端到端阈值（bps 级）= starvation 陷阱（Contracts 点名 BBRv3 BBRLossThresh=2% 形态） | srv_base **只含相对比值与滚动分位**：P25 分位地板（随 run 自标定）、agg/N_active（随容量漂移自动缩放）；**无任何固定 bps 常量** | ✅ 通过——阈值族随容量/流数自适应，异质流/容量漂移下不会系统性误判欠服务 |
| 反身性（guard 广播的信号被竞争者利用，破坏原始份额主张） | guard 信号**不广播**——probe_budget_cap 为被动本地钳制，无跨流信令；竞争流看到的只是自身 srv_base（本地量） | ✅ 通过——reflexivity 低于 contract 形态（design §3.7 差异节）；遗留: 竞争流仍可间接受益于他人被压制，A3 判据以 CAR/D30 兜底 |
| 阈值→行为→阈值自证（serv_base 被保护行为拉低→保护永远成立） | floor 取自**交付速率**（受控流自身的实测），agg_ema 与 N_active 独立更新；protected 状态不改变 srv_base 计算输入 | ✅ 通过——srv_base 对 guard 自身动作无反馈回路（J 轮退出 + Y_max 上限双保险） |
| 单一信号误导（仅一个维度判欠服务） | 欠服务判定仅用交付速率维度（K 连续轮）+ app_limited 排除（app-limited 流不算欠服务——发端无数据非网络欠服务） | ✅ 通过——app_limited 排除采纳 Contracts 对"发送端饥饿 vs 网络饥饿"的区分 |
| 异质流（RTT/大小差异）误判 | 短流豁免（T_max）+ per-flow 独立 floor（每流自己的 P25） | ✅ 通过——留 A3 判据观察豁免代价 |

## 3. 冻结记录

| 日期 | 变更 | 批准 |
|---|---|---|
| 2026-12-29 | 初版冻结（V3；M3 命名分离纪律：与 prereg-car-d30-thresholds.md 互不引用） | PM（V3 任务书） |
