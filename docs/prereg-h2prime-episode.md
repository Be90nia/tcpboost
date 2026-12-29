# prereg: H2′ episode 重测（容量阶跃扰动，事件级仪器）

状态: **冻结 (FROZEN)** ｜ 冻结日期: 2026-12-30 ｜ 冻结提交: 本文件所在提交（sha 回填 reports/h2prime-episode.md）｜ 阶段: H2′（M4 复查 §5.1 P2，非 V4 原样重跑）
纪律: 冻结后改判据须 PM 批准。**判定指标全部走事件级**（tracepoint probe 事件 + iperf -i 0.5）；
ss 只作 sanity；ALGORITHM_VERDICT=SKIP 不作判定；RIG 门 VALID 前置（本批单形态 → 绝对门 2.5%，
R2.1 相对门不适用）。

## 0. 扰动与 episode 定义（冻结，M4 §5.1 移植）

- **配置**: 30m × 3 轮（h2p-ep-r1..r3），kernel_run_id=52569961781（F6 守卫 + tcpboost_probe_* tracepoint），
  c2_early_probe=0（原生 probing，不重启 C2' 线），8 流贪心，tbf 400 基线，
  **TBF_STEPS = "420:200,480:400,1020:200,1080:400,1620:200,1680:400"**（3 episode/cell，降速 60s 恢复，
  错峰时刻冻结于此刻表），rotate 1800，event_probe=1，event_iperf_interval=0.5。
- **episode（逐流逐 T0）**: baseline_i = [T0−120, T0) iperf 加权均速；start = T0 后首个
  R_i < 0.7×baseline；end = start 后首个 R_i ≥ 0.9×baseline（至下一 T0/数据尾未达 = censored）；
  恢复窗 = [start, end]。72 episodes 总量（8 流 × 3 T0 × 3 轮）。

## 1. 事件级口径（冻结）

- **probe 事件**: 新内核 tracepoint `events/tcpboost/tcpboost_probe_{up,down,refill}`
  （字段 sk/cycle_idx/bw），guest 经 tracefs enable + trace_pipe 采集（scripts/event_probe.sh
  tracepoint 模式），落 probe_events.jsonl（ts=trace 单调钟）。
- **时轴对齐**: 每次 tc 改率向 trace_marker 写 `TBF_STEP <rate> <epoch>` 内锚 → 单调钟↔epoch
  中位偏移；无锚 = anchor_degraded，**判定降级为描述性**（如实报告）。
- **sk 归属限制（冻结口径）**: tracepoint 无端口/ino 字段，sk↔流精确映射不可得 → 密度分子 =
  事件计数 Top-8 客户端 sk 聚类（服务器 app-limited socket 结构性低频；每轮 sanity 报告聚簇
  双峰分离）的 UP 事件，**含 episode 自身流**（两侧对称，方向无偏、幅度轻度稀释；M4 原文
  「其它流」口径待 tracepoint 加 port 字段后收紧）。
- iperf 逐流 0.5s 区间为 R_i(t) 权威（prereg-car-d30 §5 同源）。

## 2. 判定（冻结，M4 §5.1）

- **(a) 主判据**: 逐 episode 恢复窗 UP 密度 / 匹配对照窗密度（对照 = pre-T0 等长窗 + 10 随机等长窗
  取中位，排除 episode 邻域），**轮内中位比 ≥ 2 且 episode 重采样 bootstrap（10k）95%CI 下界 > 1**。
- **(b) 辅证**: 逐 episode 密度 vs 恢复时长 Spearman ρ > 0 单侧 p < 0.05（5000 次置换）。
- **(c) 复现**: 轮向 = 该轮中位比 ≥ 2；≥3 轮中 ≥2 同向成立。
- **EVIDENCE** = (a) + (c)；(b) 作辅证；**NO_EVIDENCE** = (a) CI 含 1（两方向指标均如实报告，
  不换指标重判）；r1 兼任仪器验证（tracepoint 事件/阶跃/对齐全链路），仪器失效 → 修复后该轮重跑。
- RIG 门: 每 cell VALID（绝对门 2.5%，对照臂缺失单形态）；INVALID → 重跑 ≤2 轮。

## 3. 变更记录

| 日期 | 变更 | 批准 |
|---|---|---|
| 2026-12-30 | 初版冻结: T0 时刻表/episode 语义/tracepoint 口径/sk 归属限制/判定 (a)(b)(c)/r1 兼任仪器验证 | PM（H2′ 派单契约） |
