// openpif_issue_top.sv — 发射顶层：IQ + 唤醒广播 + 重定向/stall 接口
//
// 唤醒（backend.md §6）
//   写回广播直接进 IQ 的比较器（8 条 tag/拍，单拍置 `src_ready` 影子位）。
//   `wb_valid_i` 已按 lane 屏蔽掉比 flush 点年轻的完成项（wb_arb 的 flush_mask），
//   所以唤醒**不再**按 flush/redirect 整拍关断：比 flush 点老的写回必须照常广播，
//   否则保留项的 ready 永远等不到（I-26）。发射口在 redirect 拍不出 grant；
//   `flush_tag` 直接从 IQ 清窗口外项。
//
// 同拍唤醒（load-use 前递，`LD_USE_BYPASS`）
//   寄存的 `rdy` 位要到写回拍的时钟沿才置位 ⇒ 消费者最早在写回**下一拍**发射。
//   本层额外把 w5（LSU int 写回 = load/AMO 结果）的当拍写回作为"同拍就绪"送进
//   IQ 选择（`wake_ok_early`），消费者在 load 写 PRF 的同一拍即可发射，操作数由
//   `openpif_exec_top` 的 w5 前递给出（I-7）。只覆盖整数 load-use；fp 写口没有
//   前递，仍走旧时序。flush 拍不做同拍唤醒（IQ 的 valid 要到沿上才清）。
//
// 同拍唤醒（MUL 早一拍，`MUL_W4_BYPASS`，默认 0）
//   与上面同构，源是 **w4（MDU 写回）**：`wake_early_mul` + `mul_w4_wb_preg_i`，
//   数据由 exec_top 的 w4 读口前递给出（`rd_mul_hit`，`g != 3`；MULW 的截断/sext
//   在 mul 内完成，前递的是最终 64 b）。只开 ALU 分区（mul 消费者 96.9%）。
//   与 w5 **各自一条 tag**（不复用一个 mux）：w4/w5 常同拍写回，单 tag 会抢走
//   load-use 的同拍唤醒（I-507）。
//
// @spec-ref spec/design/microarch/backend.md §3.4/§6/§7/§10
// @spec-ref spec/design/microarch/interface.md §5（恢复第 3 步：IQ 按 rob_tag 清空）

module openpif_issue_top
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_issue_pkg::*;
#(
    // ---- 同拍唤醒（load-use 前递的调度半边）-------------------------------
    // 与 `openpif_exec_top` 的同名参数是**同一个逻辑开关**。置 1 时，LSU 的
    // 整数写回 lane（w5 = `wb_valid_i[5]`）当拍即可唤醒消费者，消费者在写 PRF
    // 的那一拍发射，操作数由 exec_top 的 w5 前递给出。
    // 只放 w5 一个 lane：它是唯一有写总线前递的写口（ALU 写口的前递会带来自反
    // 组合环，见 exec_top I-7）；fp 写口（lane 6/7）没有前递，保持旧时序。
    //
    // **默认 0（收口保留机制）**。最终结论（F4+BTB2 树上实测，hp10/i1）：
    //   * 只有 **MEM 分区**（u_mem）能开：它的消费者是 load/store，基址来自 load
    //     的 w5 写回（有前递），w5-only scope 下 i1 333,701 / hp10 2,818,810，
    //     CRC 0xe714/0xfcaf、retired 精确——但与 main 的 F4+BTB2 基线**同值**
    //     （CoreMark 里 load→load 地址链太少），没有增量收益。
    //   * ALU/MUL/DIV/BR 分区**不可开**：这些消费者可能在同一拍读 w0..w4 写口
    //     （exec_top 只前递 w5；给 w0..w4 直接前递会成自反/跨口组合环），同拍
    //     唤醒会让它们拿到旧操作数 → hp10 CRC 0x6a30/0x9e3e/0x5b73 一类的错值。
    //   * 全开时的收益（i1 320,379 / hp10 2,841,778、CRC 正确）**不成立**，因为
    //     它依赖上述不安全 scope；不要据此打开默认。
    // **依赖**：启用前树必须含 LSU 修复 aa3e3497（LQ 原子 kill/死槽门控）与
    // ef826f18（L1D pending-write merge）；缺任一会在 i1/hp10 出现 complete-after-free。
    // 打开条件：w0..w4 需要"寄存一级的写总线旁路"才可能有同拍消费者，而打一拍
    // 后收益归零；真正的下一处机会是 core_top 的 LSU-FIFO 同拍穿透（不改变发射
    // 时序），见 main 上的讨论。
    parameter bit LD_USE_BYPASS = 1'b1,
    // E2 前递源的唤醒范围（load-use 3→2）：透传给 openpif_iq 的逐分区开关。
    parameter bit E2_WAKE_ALU = 1'b1,
    parameter bit E2_WAKE_MD  = 1'b1,
    parameter bit E2_WAKE_MEM = 1'b1,
    // MUL 早一拍（I-506/I-507）：w4（MDU 写回）同拍唤醒的数据半边在 exec_top
    // （`MUL_W4_BYPASS`）——两者**必须同开**。本层只把 w4 的 {valid, preg} 送进
    // ALU 分区（消费者 96.9%），并且**独立于 w5 的 `wake_early_i`**（同拍两条
    // 广播各自命中，互不抢占；否则 mul 会吞掉 load-use 的同拍唤醒 I-502）。
    // 使能取 exec 的真实写使能（`exec_bypass_valid[4]`，含 flush/死代门控），
    // **不是** wb_arb 的 `wb_valid_i[4]`（后者不含 `wb_dead_tag`）。
    parameter bit MUL_W4_BYPASS = 1'b0,
    // 累加数早唤醒（I-584 / gate G-ISA-XA-2）。手册承诺 `th.mula/muls` 的延迟按
    // 「累加数相关性」分档：累加数（rd 旧值）由前一条指令产生时 1 周期 —— 即消费
    // 者可以在生产者**发射后 1 拍**发射，累加数由 `openpif_mul` 的 M1/E2 两个
    // 晚旁路窗口在后段替换（块级已由 `tb_mac_acc` 逐窗口证明）。
    // 本层只做**唤醒**：把"上一拍 P4 发射"的 {valid, dst_preg} 延时**一级触发器**
    // 广播给 IQ 的 MULDIV 分区，只置 MAC 条目（mdu_op 16..21）的 src2。
    // 与 MUL_W4_BYPASS 的关系：后者在 w4 **写回拍**唤醒（更晚、覆盖全部源）；
    // 本 lane 早 2 拍、只覆盖累加数。两者可同开（不同源、不同拍）。
    // **默认 1（2026-12-02 修复后翻回）**：根因是 MAC 第三源（读组 7 的 s1）在
    // w4 写回同拍发射（gap 3）时没有前递源 —— `openpif_mul` 的 M1/E2 晚旁路只覆盖
    // gap 1/2。修法 = `exec_top` 给 (7,1) 读口补 w4 前递（同名 `MUL_ACC_WAKE`）。
    // 修前实测（同冻结树同 X7b ELF `7ebecbd…`，单切本开关）：=1 crc **0x26ef ❌**、
    // =0 crc **0xfcaf ✅**。修后 =1 必须恢复 0xfcaf 且 retired 与 =0 一致。
    // 回退宏 `-DQY_MAC_ACC_WAKE_NO` 与 `exec_top` 的同名宏**必须同开同关**。
`ifdef QY_MAC_ACC_WAKE_NO
    parameter bit MUL_ACC_WAKE = 1'b0
`else
    parameter bit MUL_ACC_WAKE = 1'b1
`endif
    ,
    // A-232（th.fma.acc）：FP 累加早唤醒。生产者 = P5 被 FPU 接收的 FMA；接收后 7 拍
    // 广播其 dst preg，只把 FP 分区 `th.fma.acc` 条目的 src3 置就绪（rdy 下一拍
    // 生效 ⇒ 消费者最早在生产者写回前 4 拍发射，E5 正好落在写回拍/之后）。
    // 数据由 openpif_fp_fma_pipe 的 5 拍写回历史旁路提供。默认 1（只影响新指令）。
    parameter bit FP_ACC_WAKE = 1'b1,
    // BE-03：replay 脉冲/cancel 的**产生源**（`openpif_replay_ctl`，backend.md §6.3）。
    // 默认 1：按 VAR 项的 deadline 判超期 → cancel；超期项写回那一拍 → pulse。
    // 回退宏 `-DQY_RPL_NO_SRC` 与 `openpif_replay_ctl` 的 `EN` 同开同关（对照构建）。
`ifdef QY_RPL_NO_SRC
    parameter bit REPLAY_SRC = 1'b0
`else
    parameter bit REPLAY_SRC = 1'b1
`endif
) (
    input  logic                        clk_i,
    input  logic                        rst_n,
    // ---- dispatch ----------------------------------------------------------
    input  logic [5:0]                  disp_valid_i,
    input  openpif_types_pkg::uop_t [5:0] disp_uop_i,
    output logic [3:0][6:0]             free_o,        // {alu, muldiv, br, fp}
    output logic [6:0]                  mem_free_o,
    // ---- 写回广播 ----------------------------------------------------------
    input  logic [7:0]                  wb_valid_i,
    input  logic [7:0][8:0]             wb_tag_i,
    // ---- E2 前递源的唤醒（load-use 3→2）-----------------------------------
    //   LSU 在 load 的 M1 拍给出的整数 load 结果（core_top 的 `lsu_e2_*`），
    //   已含 flush/死代/槽 门控。比 w5 早一拍 ⇒ 消费者可在 load 的 M1 拍发射。
    input  logic [1:0]                  e2_wb_valid_i,
    input  logic [1:0][8:0]             e2_wb_tag_i,   // 目的 preg（与 wake_tag_i 同口径）
    // ---- MUL 早一拍（I-506/I-507）-----------------------------------------
    //   w4 = MDU 写回的**真实写使能与该 preg**（core_top 接 `exec_bypass_valid[4]`
    //   / `exec_bypass_preg[4]`，即 `int_wr_en[4]`/`int_wr_addr[4]`：已含
    //   `flush_i && rob_younger`、`wb_dead_tag`、`dst != 0` 三重门控）。
    //   取 exec 的写使能而不是 wb_arb 的 `wb_valid_i[4]` ⇒ "唤醒 ⟺ 本拍 PRF 写"
    //   按构造成立，消费者被唤醒的那一拍数据一定在 w4 总线上（exec 前递）。
    input  logic                        mul_w4_wb_valid_i,
    input  logic [8:0]                  mul_w4_wb_preg_i,
    // ---- BE-01/BE-03：三级 replay 的广播口（backend.md §6.3）----------------
    // pulse_ok/pulse_tag：第 2 级「重插 + 重醒」。tag 是重放生产者的**目的 preg**
    //   （9 b，与 `wb_tag_i` 同号段）。命中的在队消费者 rdy*=1 且获得绝对优先
    //   （见 openpif_iq_part 的 3e 段）。
    // cxl_ok/cxl_tag：第 1 级 cancel（deadline 未到）。tag 同源；命中的在队项撤就绪、
    //   项留在 IQ；同拍被 grant 的口压住 fire（openpif_iq_part 的 cxl_fire）。
    // 这两对是**外部（exec 侧）源**的口子；本设计的 exec 不产生 replay
    //   （`openpif_exec_top` I-4：分支错误只走 flush），core_top 恒接 0。
    // 实际的源在本层内部：`u_replay_ctl`（BE-03）按 VAR-LD/VAR-DIV 的 deadline
    //   判超期发 cancel、超期项写回拍发 pulse，与本口按**外部优先**合并后下发 IQ。
    input  logic                        pulse_ok_i,
    input  logic [8:0]                  pulse_tag_i,
    input  logic                        cxl_ok_i,
    input  logic [8:0]                  cxl_tag_i,
    // ---- 发射 --------------------------------------------------------------
    output logic [7:0]                  issue_valid_o,
    input  logic [7:0]                  issue_ready_i,
    output logic [7:0][7:0]             issue_tag_o,
    output openpif_types_pkg::uop_t [7:0] issue_uop_o,
    // ---- S2/M4：第 9 发射口（P8，向量分区；仅 RVV_VEC_PORT=1 时会出 grant）----
    output logic                        vec_valid_o,
    input  logic                        vec_ready_i,
    output logic [7:0]                  vec_tag_o,
    output openpif_types_pkg::uop_t     vec_uop_o,
    // S2/M4：向量分区余量（rename/dispatch 的 vec_iq_full_i）
    output logic [6:0]                  vec_free_o,
    // ---- 重定向 / flush ----------------------------------------------------
    // D-1：早期地址回执（来自 core_top 的 store 早写成功）
    input  logic                        so_ead_ack_valid_i,
    input  logic [7:0]                  so_ead_ack_rt_i,
    // D-1：确认拍该槽"地址已知"视图位（IQ 收敛断言的参照；RTL 语义不消费）
    input  logic                        so_ead_ack_view_i,
    // RVV S3：在飞向量访存（供 IQ_P_MEM 的年龄门；见 openpif_iq 的同名输入）
    input  logic                        vmem_inflight_v_i,
    input  logic [7:0]                  vmem_inflight_tag_i,
    input  logic                        flush_valid_i,
    input  logic [7:0]                  flush_tag_i,
    input  logic                        redirect_valid_i,
    // ---- PMU ---------------------------------------------------------------
    output logic [2:0]                  issue_empty_o,  // {alu, fp, mem} 非空但无 grant
    output logic                        o_iq_empty_o,   // 五个分区全空（无项可发）
    output logic                        o_evt_lduse_o   // load-use 停顿拍
);


  // I-10e：每个源的寄存器域（供 IQ 唤醒带域比较）。与 rename 换名共用
  // `openpif_types_pkg::src_is_fp()`，避免两处判域漂移。
  logic [5:0][2:0] disp_src_fp;

  always_comb begin
    for (int l = 0; l < 6; l++) begin
      for (int s = 0; s < 3; s++) begin
        disp_src_fp[l][s] = openpif_types_pkg::src_is_fp(
            disp_uop_i[l].fu, disp_uop_i[l].fp_op, s,
            disp_uop_i[l].is_fp, disp_uop_i[l].is_store);
      end
    end
  end

  logic [7:0]      wake_ok;
  // 同拍唤醒（单 bit）：只有 w5（LSU 整数写回，exec 侧有写总线前递）会置位。
  // 用单 bit 而不是 8 位掩码：既省比较器，也避免把整条写回向量卷进 IQ 选择逻辑
  // 的组合图（Verilator UNOPTFLAT 假环的来源之一）。
  logic            wake_early;   // 环已按结构断开，见下面 always_comb 里的 I-203 说明
  // MUL 早一拍（w4）的同拍唤醒：独立于 `wake_early`（w5），同拍两条各自命中。
  logic            wake_early_mul;
  // 累加数早唤醒（I-584）：上一拍 P4 发射的 dst preg（一级触发器）+ 本拍广播。
  logic            wake_acc_ok;
  logic [8:0]      wake_acc_tag;
  logic            acc_wake_v_q;
  logic [8:0]      acc_wake_tag_q;
  logic            acc_prod_ok;
  // FP 累加早唤醒（A-232）：P5 发射的 FMA dst preg 延迟 7 级后广播（写回在
  // accept+12，广播后一拍生效 ⇒ 消费者 accept = 生产者 accept+8，E5 = +12 与
  // 写回同拍）。
  logic [6:0]      fp_acc_v_q;
  logic [6:0][8:0] fp_acc_tag_q;
  logic            fp_acc_prod_ok;
  logic [7:0]      grant_masked;
  logic [7:0]      ready_masked;
  logic            iq_empty_raw;
  // S2/M4：向量分区的原始 grant（redirect 关断前）
  logic            vec_iq_grant;

  always_comb begin
    // wakeup 只看"真的要写 PRF 的 lane"。`wb_valid_i` 已经是 wb_arb 的
    // `wb_valid & ~flush_mask`（按 rob_tag 逐 lane 屏蔽比 flush_tag 年轻的完成项），
    // 因此被重定向杀掉的项本来就不会广播。此前这里再叠加
    // `!flush_valid_i && !redirect_valid_i`，会把**比 flush 点老、必须保留**的
    // 生产者写回也一起吞掉：消费者（可能正是 ROB head）永远等不到 ready，
    // MEM 分区出现"非空但 grant 恒 0"的死锁（I-26：store @0x80002e76，
    // src1 preg 0x0ba 的写回与一次 flush 同拍，wake 被抑制）。
    for (int k = 0; k < 8; k++) wake_ok[k] = wb_valid_i[k];
    // 同拍唤醒：只放 w5（LSU int 写回，exec 侧有数据前递），且 flush 拍不用
    // （IQ 的 valid 位要到沿上才清，flush 拍按同拍就绪选中会把窗口外的项发出去）。
    // `wb_valid_i` 已按 lane 屏蔽了比 flush 点年轻的完成项，故这里不需要再比较 tag。
    // ---------------------------------------------------------------------
    // I-203 已闭环（结构断环，不再靠 Verilator 豁免）：此前这里挂着
    // `/* verilator lint_off UNOPTFLAT */`，豁免理由是「待 DC link 复核」。DC 全核
    // 综合给出 `(OPT-150) Timing loop detected` ×2 + `(OPT-314) Disabling timing arc`
    // ×372，环是真的：
    //   选择 → arr_rd_addr →（IQ 阵列 RDLAT=0 读）→ uop payload / PRF 读 addr →
    //   PRF 读 → core `alu_a[3]` / `sys_src` → ex_sys `wb_valid_o` → core `wb8_valid`
    //   → `rob_wb_valid` → wb_arb `eff` / **`int_dup`** / `prf_int_wr_en_o[5]` →
    //   `wake_early` → IQ `ely` → 选择
    // 唯一让它成环的是 wb_arb 的**跨 lane 去重**（`int_dup` 要读其它 lane 的 `eff`/
    // `preg`，而 lane0..3 的 `eff`/`preg` 是当拍发射的组合结果）。现改为唤醒口径取
    // `wb_arb.wr_preg_lane_o`（lane 局部、不去重），`int_dup` 只留在 PRF 写口上
    // （见 core_top 的 `g_issue_tag_int` 与 wb_arb 端口注释）。闸门：`utils/loop_check.sh`
    // （剥掉豁免注释后跑 Verilator `--report-unoptflat`；本树 `loops=0`）。
    //
    // 另注（不要再引入）：`lsu_wb_pkt` / `wb_dead_tag_q` / 各 lane 的 `valid` 均来自
    // 触发器；exec 侧前递已排除 P3 组（`rd_fwd_hit` 的 `g != 3`）；BR 分区的同拍唤醒
    // 恒关（`EARLY_WAKE=0`）——这三条是环不成立的其它支柱，改动前先跑 loop_check。
    wake_early = LD_USE_BYPASS && !flush_valid_i && wb_valid_i[5];
    // MUL 早一拍（I-506/I-507）：w4 的同拍唤醒。**独立信号**，不并入上面的
    // `wake_early`（单 tag mux 会在 w4/w5 同拍写回时把 w5 的 load-use 唤醒抢走）。
    // 环安全性：使能来自 exec 的 `int_wr_en[4]`（mdu_wb 触发器 + 寄存的 flush/dead
    // 门控），不依赖本层选择逻辑的任何组合输出 ⇒ 与 I-203 那条环无关。
    // flush 拍同样不用（IQ valid 沿上才清）。
    wake_early_mul = MUL_W4_BYPASS && !flush_valid_i && mul_w4_wb_valid_i;
    // 累加数早唤醒（I-584）：门控在输出侧（见下面的 `wake_acc_ok`）。
    wake_acc_ok = MUL_ACC_WAKE && acc_wake_v_q && !flush_valid_i;
    wake_acc_tag = acc_wake_tag_q;
    // E2 前递源的唤醒：LSU 在 load 的 M1 拍就给出结果（比 w5 的完成 FIFO 头早
    // 一拍），把它也当成"本拍就绪"（`e2_wb_valid_i` 已在 core_top 按 flush/死代/
    // rob_tag→preg 属主门控）。两者都保留：w5 还承载 nc load / AMU·SC / FPU 整数
    // 结果等非普通 load 的完成项，去掉它会把那类消费者推后一拍。
    // flush 拍同样不用（IQ 的 valid 要到沿上才清）。
    // redirect 拍必须同时挡住**离队**（issue_ready），否则项被静默吞掉：
    // EU 看不到 grant，IQ 却已经清了 valid。
    ready_masked = issue_ready_i & {8{!redirect_valid_i}};
  end

  // ---- 累加数早唤醒的源（I-584）-----------------------------------------
  // 生产者 = 上一拍在 P4 发射的、**走 `openpif_mul` w4 写回**的微操作。DIV 组
  // （mdu_op 5..12）除外：它的结果 19 拍后才出现，也没有那条晚旁路 ⇒ 早唤醒会让
  // 消费者拿到无法补救的陈旧累加数。`issue_valid_o[4]` 已含 redirect 门控；
  // flush 拍输出侧再挡一次（与 w5 / w4 两条 lane 同口径）。
  assign acc_prod_ok = issue_valid_o[4] &&
                       (issue_uop_o[4].fu == FU_MUL) &&
                       ((issue_uop_o[4].mdu_op < 5'd5) || (issue_uop_o[4].mdu_op > 5'd12));

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      acc_wake_v_q   <= 1'b0;
      acc_wake_tag_q <= '0;
    end else begin
      acc_wake_v_q   <= acc_prod_ok;
      acc_wake_tag_q <= issue_uop_o[4].dst_preg[0];
    end
  end

  // ---- A-232：FP 累加早唤醒的源（th.fma.acc）-----------------------------
  // 生产者 = 本拍在 P5 发射的 **FMA**（含普通 fmadd 与 th.fma.acc）。
  // 延迟 7 级触发器后再广播 ⇒ IQ 的 rdy 在广播后一拍生效 ⇒ 消费者最早在
  // 生产者**写回前 4 拍**发射；它的 E5（accept+4）落在生产者写回拍（accept+12），
  // 由 fma_pipe 的 5 拍写回历史旁路取到最终舍入结果。
  // 之所以要 7 级：核级实测写回在 accept+12（FPU 单测的计分口径晚一拍），
  // E5 必须 ≥ 写回拍，否则拿到的是陈旧加数。
  // 只在**真正被 FPU 接收**的那一拍记账：FPU 的写口预约可能让同一 uop 的
  // `issue_valid_o[5]` 连续拉高数拍（IQ 等 ready），若按 valid 记账会把同一个
  // dst 多次压入延迟链 ⇒ 消费者被过早唤醒、E5 落在写回之前（实测丢 1 次累加）。
  assign fp_acc_prod_ok = FP_ACC_WAKE && issue_valid_o[5] && issue_ready_i[5] &&
                          (issue_uop_o[5].fu == FU_FMA);

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      fp_acc_v_q   <= '0;
      fp_acc_tag_q <= '0;
    end else begin
      fp_acc_v_q[0]   <= fp_acc_prod_ok;
      fp_acc_tag_q[0] <= issue_uop_o[5].dst_preg[0];
      for (int k = 1; k < 7; k++) begin
        fp_acc_v_q[k]   <= fp_acc_v_q[k-1];
        fp_acc_tag_q[k] <= fp_acc_tag_q[k-1];
      end
    end
  end

  // 广播口：年龄 7 的生产者；flush 拍不用（与 w5 / w4 / acc 三条 lane 同口径）。
  logic        wake_fp_acc_ok;
  logic [8:0]  wake_fp_acc_tag;
  assign wake_fp_acc_ok  = FP_ACC_WAKE && fp_acc_v_q[6] && !flush_valid_i;
  assign wake_fp_acc_tag = fp_acc_tag_q[6];

  // ---- BE-03：replay pulse/cancel 的产生源（backend.md §6.3）--------------
  // 真源在本层（发射域）：用"本拍离队的 VAR 项（VAR-LD/VAR-DIV）+ 完成广播"判
  // deadline。超期 ⇒ cancel（撤消费者就绪、不许同拍离队）；超期项日后写回 ⇒
  // pulse（重醒 + 绝对优先）。判别细节与同拍仲裁见 `openpif_replay_ctl` 文件头。
  //
  // 与端口 `pulse_ok_i/cxl_ok_i` 的关系：那两个口保留为**外部（exec 侧）源**，
  // 本设计的 exec 不产生 replay（`openpif_exec_top` I-4：分支错误只走 flush），
  // 故 core_top 恒接 0。合并口径 = **外部优先**（外部源是"执行面已确认的 replay"，
  // 比发射侧的 deadline 推断更权威）；两源同拍时 tag 取外部。
  logic        rpl_pulse_ok, rpl_cxl_ok;
  logic [8:0]  rpl_pulse_tag, rpl_cxl_tag;
  logic        rpl_evt_cancel, rpl_evt_replay, rpl_evt_drop, rpl_evt_ovf;
  logic        iq_pulse_ok, iq_cxl_ok;
  logic [8:0]  iq_pulse_tag, iq_cxl_tag;

  assign iq_pulse_ok  = pulse_ok_i  | rpl_pulse_ok;
  assign iq_pulse_tag = pulse_ok_i  ? pulse_tag_i  : rpl_pulse_tag;
  assign iq_cxl_ok    = cxl_ok_i    | rpl_cxl_ok;
  assign iq_cxl_tag   = cxl_ok_i    ? cxl_tag_i    : rpl_cxl_tag;

  // ---- L2：replay 入表口径 = IQ 的真实发射（含 `cxl_fire` 压火）------------
  // IQ 的 `issue_fire = sel_valid ∧ issue_ready ∧ ¬cxl_fire`，其中
  //   `cxl_fire[p] = sel_valid[p] ∧ cxl_ok ∧ ∃s: src_preg[s]==cxl_tag ∧ rdy_s`
  // （`openpif_iq_part`）。若 replay 源拿 `grant ∧ ready` 入表，会把"本拍被
  // cancel 撤回、其实没离队"的项记成在飞生产者 ⇒ 它的 dst 之后会收到一次假
  // cancel（撤掉真有消费者的就绪位）。
  //
  // 本层**免改 IQ 端口**重建同一判据：被选中的项必然所有源都"就绪或同拍前递"
  // （`sel_elig`），故"该 uop 有整数域源 == cxl_tag" ⇔ IQ 的 `cxl_fire`。唯一的
  // 偏差是同拍前递唤醒（E2/w4/acc 的 `ely`）恰好命中被 cancel 的 preg 时：本层
  // 会保守压火而 IQ 可能仍放行一次 ⇒ 至多丢一条 replay **提示**（完成广播仍是
  // 权威唤醒通道，见 `openpif_replay_ctl` 文件头的丢弃口径）。
  // 域比较必须与 IQ 的 `fp*_q` 同源（`src_is_fp()`），否则 int/fp 号段碰撞会误压。
  //
  // 负向注入（`MUT=cxl-fire-no-mask`）：摘掉压火项，证明 A6/建项耦合有鉴别力。
  logic [7:0] issue_fire;
`ifdef QY_RPL_MUT_NO_CXLFIRE
  localparam bit CXLFIRE_MASK = 1'b0;
`else
  localparam bit CXLFIRE_MASK = 1'b1;
`endif
  always_comb begin
    for (int p = 0; p < 8; p++) begin
      automatic logic src_hit = 1'b0;
      for (int s = 0; s < 3; s++) begin
        if (!openpif_types_pkg::src_is_fp(issue_uop_o[p].fu,
                                          issue_uop_o[p].fp_op, s,
                                          issue_uop_o[p].is_fp,
                                          issue_uop_o[p].is_store) &&
            (issue_uop_o[p].src_preg[s] == iq_cxl_tag))
          src_hit = 1'b1;
      end
      issue_fire[p] = grant_masked[p] & ready_masked[p] &
                      !(CXLFIRE_MASK && iq_cxl_ok && src_hit);
    end
  end

  openpif_replay_ctl #(.EN (REPLAY_SRC)) u_replay_ctl (
      .clk_i (clk_i), .rst_n (rst_n),
      // fire = IQ 的真实发射（`sel_valid ∧ issue_ready ∧ ¬cxl_fire`；
      //   `ready_masked` 已含 redirect 关断，与 `issue_valid_o` 同口径）。
      .fire_i     (issue_fire),
      .fire_uop_i (issue_uop_o),
      // 完成广播 = **真的写 PRF** 的两条口：lane5（LSU 整数）/ lane4（MDU）。
      // 刻意不接 `e2_wb_*`：E2 是"当拍 + 前递数据"的同拍唤醒源，不是 PRF 写事件
      // （见 openpif_replay_ctl 文件头的 as-built 说明）。
      .lsu_wb_valid_i (wb_valid_i[5]), .lsu_wb_tag_i (wb_tag_i[5]),
      .mdu_wb_valid_i (wb_valid_i[4]), .mdu_wb_tag_i (wb_tag_i[4]),
      .flush_valid_i (flush_valid_i), .flush_tag_i (flush_tag_i),
      .pulse_ok_o (rpl_pulse_ok), .pulse_tag_o (rpl_pulse_tag),
      .cxl_ok_o   (rpl_cxl_ok),   .cxl_tag_o   (rpl_cxl_tag),
      // 观测（PMU/波形用；本层不导出端口，避免改动 issue_top 的端口契约）
      .evt_cancel_o (rpl_evt_cancel), .evt_replay_o (rpl_evt_replay),
      .evt_drop_o   (rpl_evt_drop),   .evt_ovf_o    (rpl_evt_ovf)
  );

  // 观测口的就地汇聚（名字含 `unused` ⇒ Verilator 的 --unused-regexp 默认忽略；
  //   与 core_top 的 `unused_bits*` 同口径）。要继续上到 PMU 时，把这里换成输出端口。
  logic unused_rpl_evt;
  assign unused_rpl_evt = ^{rpl_evt_cancel, rpl_evt_replay, rpl_evt_drop, rpl_evt_ovf};

  // STORE_ORDER deliberately left at default (1'b0): passing 1'b1 makes ISA_AMO __fail
  //   (FAIL 6554, 官方 18/1) because the conservative IQ gate is incompatible with the
  //   current AMO/SQ timing. Measured 2026-11-27; see plan/ongoing/ledger_review.tsv I-360.
  openpif_iq #(.LD_USE_BYPASS(LD_USE_BYPASS),
               .E2_WAKE_ALU(E2_WAKE_ALU), .E2_WAKE_MD(E2_WAKE_MD),
               .E2_WAKE_MEM(E2_WAKE_MEM),
               .MUL_W4_WAKE_ALU(MUL_W4_BYPASS),
               .MUL_ACC_WAKE(MUL_ACC_WAKE),
               .FP_ACC_WAKE(FP_ACC_WAKE)) u_iq (
      .clk_i (clk_i), .rst_n (rst_n),
      .disp_valid_i (disp_valid_i), .disp_uop_i (disp_uop_i),
      .disp_src_fp_i (disp_src_fp),
      .wake_tag_i (wb_tag_i), .wake_ok_i (wake_ok),
      .wake_early_i (wake_early),
      .wake_early_mul_i (wake_early_mul),
      .wake_early_mul_tag_i (mul_w4_wb_preg_i),
      .wake_acc_ok_i (wake_acc_ok),
      .wake_acc_tag_i (wake_acc_tag),
      .wake_fp_acc_ok_i (wake_fp_acc_ok),
      .wake_fp_acc_tag_i (wake_fp_acc_tag),
      // flush 拍不用（与上面 w5 同口径：IQ 的 valid 要到沿上才清）
      .wake_e2_ok_i (e2_wb_valid_i & {2{!flush_valid_i}}),
      .wake_e2_tag_i (e2_wb_tag_i),
      // BE-01/BE-03：replay pulse/cancel 广播（透传给全部 6 片）。源 = 外部口
      //   （exec 侧，恒 0）∪ 本层的 deadline 判定（`u_replay_ctl`），外部优先。
      .pulse_ok_i (iq_pulse_ok), .pulse_tag_i (iq_pulse_tag),
      .cxl_ok_i (iq_cxl_ok), .cxl_tag_i (iq_cxl_tag),
      .flush_valid_i (flush_valid_i), .flush_tag_i (flush_tag_i),
      .free_o (free_o), .mem_free_o (mem_free_o),
      // S2/M4：向量分区余量（dispatch 的 vec_iq_full_i 消费）
      .vec_free_o (vec_free_o),
      .issue_valid_o (grant_masked), .issue_ready_i (ready_masked),
      .issue_tag_o (issue_tag_o), .issue_uop_o (issue_uop_o),
      // S2/M4：第 9 口（redirect 拍不出 grant，与其余 8 口同口径）
      .vec_valid_o (vec_iq_grant), .vec_ready_i (vec_ready_i && !redirect_valid_i),
      .vec_tag_o (vec_tag_o), .vec_uop_o (vec_uop_o),
      .so_ead_ack_valid_i (so_ead_ack_valid_i),
      .so_ead_ack_rt_i    (so_ead_ack_rt_i),
      .so_ead_ack_view_i  (so_ead_ack_view_i),
      // RVV S3：在飞向量访存（IQ_P_MEM 的年龄门）
      .vmem_inflight_v_i  (vmem_inflight_v_i),
      .vmem_inflight_tag_i(vmem_inflight_tag_i),
      .o_evt_lduse (o_evt_lduse_o), .o_iq_empty (iq_empty_raw)
  );

  // PMU "IQ 空"口径与模型/软件一致：本拍没有任何 grant，且所有分区都没有项。
  // （`free_o` 把本拍离队的槽算作可用，故单独看"槽全空"会在有 grant 的拍也成立。）
  assign o_iq_empty_o = iq_empty_raw && (grant_masked == '0) && !vec_iq_grant;

  // redirect 拍不出 grant（flush_mask 与 IQ 清空同拍生效）
  always_comb begin
    for (int p = 0; p < 8; p++) issue_valid_o[p] = grant_masked[p] && !redirect_valid_i;
  end
  // S2/M4：第 9 口同口径
  assign vec_valid_o = vec_iq_grant && !redirect_valid_i;

  always_comb begin
    issue_empty_o[0] = (free_o[0] != 7'(IQ_ALU_N))    && (grant_masked[2:0] == 3'd0);
    issue_empty_o[1] = (free_o[3] != 7'(IQ_FP_N))     && !grant_masked[5];
    issue_empty_o[2] = (mem_free_o != 7'(IQ_MEM_N))   && (grant_masked[7:6] == 2'd0);
  end

endmodule
