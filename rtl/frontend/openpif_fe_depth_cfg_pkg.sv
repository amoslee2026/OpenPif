// openpif_fe_depth_cfg_pkg.sv — frontend 双配置档开关（T 轨 2.5 GHz / 0.4 ns）
//
// 为什么需要这个文件
//   X-12（01b 全量投 2.5 GHz）要求**同一份 RTL、两套编译期配置**：
//     OPENPIF_CFG_TIMING  0.4 ns 轨：允许加深流水（换 fmax，可付 CPI）；
//     OPENPIF_CFG_PERF    score 轨（**默认**）：不加深度，保持逐位不变的 CPI 口径。
//   宏语义与 `rtl/bpu/openpif_bpu_pkg.sv` 完全一致（不另立第三套开关名）：
//     未定义任何宏 ⇒ 默认 PERF；同时定义两档 ⇒ 编译期报错。
//
// 本文件只放**开关**（localparam），不放逻辑；"某档下才存在"的寄存器仍写在
// 原模块里并用这里的 localparam 门控，避免两套网表分叉。
//
// 用法
//   仿真：  QY_RTL_DEFINES="-DOPENPIF_CFG_TIMING" bash utils/run_coremark.sh ...
//          （PERF 档不传任何宏）
//   DC：    SYN_DEFINES=OPENPIF_CFG_TIMING（dc_synth.sh 转成 analyze -define）
//
// @spec-ref plan/ongoing/x12-x13-decision.md
// @agent-caution PERF 档必须逐位不变：所有新逻辑只能出现在 TIMING 档，且默认参数
//   直接由本文件的 localparam 给出（不要另加显式覆盖点，防止两轨漂移）。

`ifndef OPENPIF_FE_DEPTH_CFG_SV
`define OPENPIF_FE_DEPTH_CFG_SV

package openpif_fe_depth_cfg_pkg;

  // ---- 互斥（硬）：两档同时定义 ⇒ 引用一个不存在的标识符 ⇒ 编译期报错 ----
  // 标识符名本身就是错误原因；DC/VCS 都在 elaborate 前失败。
`ifdef OPENPIF_CFG_PERF
  `ifdef OPENPIF_CFG_TIMING
  localparam bit FE_CFG_ERR_PICK_ONLY_ONE =
      OPENPIF_CFG_PERF_AND_TIMING_ARE_MUTUALLY_EXCLUSIVE;
  `endif
`endif

  // ---- 档位标识（证据/断言用；不参与逻辑）-------------------------------
`ifdef OPENPIF_CFG_TIMING
  localparam bit FE_CFG_IS_TIMING = 1'b1;
`else
  localparam bit FE_CFG_IS_TIMING = 1'b0;
`endif

  // ---- loop-fill 影子消费者的 lane 输入打一拍（TIMING 档唯一新增级）------
  // 动机：块级 0.4 ns 最差锥是
  //   `u_fetch_pipe/f3_pc_q → 对齐/发射 → ibuf 写口 → 写→读直通 mux →
  //    openpif_loop_fill_pipe A 级 → b1_contig_st_q`
  // loop buffer 的填充是**影子消费者**：它只把 D1 已交付的 lane 抄一份进循环体，
  // 不影响 D1→rename 的交付流。给这一支的 lane 束（含 dec_ready/dec_acc_num）
  // 同拍打一拍，等于在「ibuf 读口」这条结构边界上把长锥一分为二：
  //   前段 = f3_pc_q → … → ibuf 读口（进新寄存器）；
  //   后段 = 新寄存器 → fill A 级 → b1_contig_*_q。
  // 交付流（fe_dec_*）逐位不动 ⇒ fe_stream_check 契约不受影响。
  // PERF 档必须为 0（新增触发器在常量折叠后不参与逻辑，行为逐位不变）。
`ifdef OPENPIF_CFG_TIMING
 `ifdef OPENPIF_CFG_NO_FILL_REG
  localparam bit FE_CFG_FILL_IN_REG = 1'b0;   // A/B：TIMING 档关掉 fill 影子寄存器
 `else
  localparam bit FE_CFG_FILL_IN_REG = 1'b1;
 `endif
`else
  localparam bit FE_CFG_FILL_IN_REG = 1'b0;
`endif

  // ---- F2 拍内 scan|sel 拆一级（TIMING 档）--------------------------------
  // 动机：块级 0.4 ns 的第二族是 `f2_pc_q → fe_scan → fe_sel → f3_ofs*_q`（0.56）。
  // F2 拍保留 `fe_scan`（位图/秩：`start_off` + 整行 2 bit 头），scan 结果寄存进
  // **s2**；s2 拍跑 `fe_sel`（rank/select）并直接落 `f3_ofs_*`。F1→F2→s2→F3 的
  // 吞吐仍是 1 组/拍，流水多一级 ⇒ 重定向后第一个交付组晚一拍（CPI 代价须实测）。
  //
  // 交付契约（`verification/tb/core/fe_stream_check.sv` 的 uop-stream/f1-group 判据）随之改写：
  // 改道拍杀掉的 s2 组**从未交付**，检查器需要"被消去组"这个身份（T1 设计稿）。
  // PERF 档必须为 0（s2 级与全部新逻辑被常量折叠，行为逐位不变）。
  // 开关：`-DOPENPIF_CFG_F2_SPLIT` 强制**开**（PERF 档做 A/B 用），
  //       `-DOPENPIF_CFG_NO_F2_SPLIT` 强制**关**（TIMING 档回退用）。
  // 默认：TIMING 档**开**、PERF 档关。
  // 为什么 TIMING 档改默认开（2026-12-06，I-FETCH-400 / D-FETCH-400-BUDGET）：
  //   块级 400 ps 的 scan 族实测 `f2_pc_q → fe_bmap(0.05) → fe_rank(0.21) →
  //   fe_sel(0.15) → f3_ofs4_A` = 0.45 / slack −0.11，是 fetch 块三族平顶之一；
  //   拆级后 F2 只跑 bmap+rank（arrival 0.29）、s2 只跑 sel（0.15），两拍都在
  //   0.34 预算内。代价实测 asm10 **1,327,144**（+2.61%，门 ≤1,388,889），crc ok。
  //   注意：**不能再把 bmap|rank 拆开**——rank+sel 合在一拍是 0.21+0.15=0.36，
  //   已超 0.34；而 bmap 只有 0.05，拆它不换 slack 只多一级重定向恢复。
  // PERF 档必须为 0（s2 级与全部新逻辑被常量折叠，行为逐位不变）。
`ifdef OPENPIF_CFG_NO_F2_SPLIT
  localparam bit F2_SCAN_SPLIT = 1'b0;
`else
 `ifdef OPENPIF_CFG_F2_SPLIT
  localparam bit F2_SCAN_SPLIT = 1'b1;
 `else
  `ifdef OPENPIF_CFG_TIMING
  localparam bit F2_SCAN_SPLIT = 1'b1;
  `else
  localparam bit F2_SCAN_SPLIT = 1'b0;
  `endif
 `endif
`endif

  // 负结果留档（2026-12-01，**未启用**）：F3→ibuf 直写（F4 bypass）在 TIMING 档
  // 关掉能再插一级（写口只用 F4 寄存器），块级 reg2reg 从 0.48 再降到见报告；
  // 但 TIMING 档参考 TB 全量例里 `didt_wfi_novec` 变成 **stuck self-loop**（cut-1
  // 单独跑是 19/0/0），属交付契约破坏 ⇒ 已撤回，不设开关。

endpackage

`endif
