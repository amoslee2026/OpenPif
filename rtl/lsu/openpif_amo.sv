// openpif_amo.sv — AMO 的读-改-写数据通路 + LR/SC reservation 监视器
//
// 职责
//   1) `rmw_*`：把 (old, operand, op, size) 变成写回存储的新值。覆盖 RISC-V
//      amoswap/add/xor/and/or/min/max/minu/maxu 的 .W/.D 两种宽度；
//      .W 在 32 bit 上运算（min/max 比 32 bit 有/无符号），结果零/符号扩展进 64 bit，
//      SQ 只写 `size` 字节，高位不参与写。
//   2) `resv_*`：LR/SC 的本地 reservation 监视器（memory.md §8）。粒度固定 8 B
//      （`pa[PA_W-1:3]`），记录 LR 的字节集合 [pa+0, pa+size-1]；SC 的字节集合
//      必须落在其中才算成功（ISA 的 reservation 是字节集合，不是宽度）。
//      同 hart 同 8 B 粒度的 store 写入、SC（成败均清）、flush/trap 均清除。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步复位 `rst_n_i`（低有效）。`rmw_*` 为纯组合。
//
// 关键不变量
//   I-1 RMW 组合路径不读写任何状态；`rmw_op_i` 为 AMO_LR/AMO_SC/AMO_NONE 时输出未定义，
//       由 top 保证只在真正的 AMO（>= AMO_SWAP）时使用。
//   I-2 reservation 的置位只来自 LR 完成拍；清除优先于置位（同拍 SC 与 store 写都清）。
//   I-3 `resv_hit_o` 是纯组合输出，供 SC 在 M1 当拍决定成败，不引入额外状态。
//
// @spec-ref spec/design/microarch/memory.md §8（AMO/LR/SC 语义与清除条件）、§11（非对齐 cause 6）
// @spec-ref spec/design/microarch/memory.md §9（aq/rl 复用 fence 计数器，由 top 实现）
// @agent-caution 本模块不含总线事务：不可缓存/Device 页的读-算-写三段事务由 top 的
//   nc 通路与后续 CIU exclusive 通道完成，本 wave 仅实现可缓存页（L1D 内）RMW。
// @agent-caution AMO 的“必须独占发射”由 `openpif_lsu` 的门控（`amo_any_pipe`）实现，
//   本模块不持有流水状态，不能单独保证独占。

module openpif_amo
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_lsu_pkg::*;        // SEQ_W / lsu_is_older（保留位的年龄门）
(
    input  logic         clk_i,
    input  logic         rst_n_i,
    // ---- RMW 组合通路 -----------------------------------------------------
    input  amo_op_e      rmw_op_i,
    input  logic [1:0]   rmw_size_i,
    input  logic [63:0]  rmw_old_i,
    input  logic [63:0]  rmw_operand_i,
    output logic [63:0]  rmw_new_o,
    // ---- LR/SC reservation ------------------------------------------------
    /* verilator lint_off UNUSEDSIGNAL */
    // reservation 按 8 B 粒度判定（memory.md §8），三个 PA 的 bit[2:0] 故意不参与比较
    input  logic         resv_set_valid_i,      // LR 完成：置本地 reservation
    input  logic [PA_W-1:0] resv_set_pa_i,
    input  logic [1:0]   resv_set_size_i,
    input  logic         resv_chk_valid_i,      // SC 执行：检查
    input  logic [PA_W-1:0] resv_chk_pa_i,
    input  logic [1:0]   resv_chk_size_i,
    output logic         resv_hit_o,            // 1 = SC 可以写、rd=0
    input  logic         resv_clear_i,          // SC（成败）/flush/trap/sfence/写 satp
    input  logic         st_wr_valid_i,         // 同 hart 的实际存储写（L1D/nc 应答）
    input  logic [PA_W-1:0] st_wr_pa_i,
    // ---- 年龄（程序序 seq）：更老的 store 不得清掉更年轻 LR 的保留 -------------
    input  logic            resv_set_global_i,  // 该 LR 是否拿到 slave 的独占监视器（AXI EXOKAY）
    output logic            resv_global_o,      // 保留位是否为"全局监视器"语义（SC 需独占写）
    input  logic [SEQ_W-1:0] resv_set_seq_i,    // LR 的 seq（置保留时存下）
    input  logic [SEQ_W-1:0] st_wr_seq_i,       // 该次实际写的 store 的 seq
    /* verilator lint_on UNUSEDSIGNAL */
    output logic         resv_valid_o
);


  localparam int GRAN_W    = PA_W - 3;               // reservation 粒度固定 8 B（pa[PA_W-1:3]）

  // =====================================================================
  // RMW：唯一实现处是 `openpif_lsu_pkg::lsu_amo_rmw()`（非缓存 AMO 共用）
  // =====================================================================
  assign rmw_new_o = lsu_amo_rmw(rmw_op_i, rmw_size_i, rmw_old_i, rmw_operand_i);

  // =====================================================================
  // reservation：8 B 粒度 + 字节集合包含
  // =====================================================================
  logic                 resv_valid_q;
  logic [GRAN_W-1:0]    resv_gran_q;
  logic [2:0]           resv_off_q;      // LR 地址在 8 B 粒度内的字节偏移
  logic [1:0]           resv_size_q;
  logic [SEQ_W-1:0]     resv_seq_q;      // 置保留的那条 LR 的程序序序号
  logic                 resv_global_q;   // 1 = 该保留对应 slave 的独占监视器（SC 走独占写）

  assign resv_valid_o  = resv_valid_q;
  assign resv_global_o = resv_valid_q && resv_global_q;

  // 命中 = 同一 8 B 粒度 && SC 的字节集合 ⊆ LR 的字节集合。
  //   RISC-V ISA：保留的是 LR 访问的**字节集合**（不是宽度）。因此
  //   `lr.d 8 B` 允许同地址的 4 B `sc.w`；`lr.w 4 B` 拒绝同地址的 8 B `sc.d`；
  //   `lr.w @+0` 也拒绝 `sc.w @+4`（不同地址，字节集合不相交）。
  //   LSU-05 的修正即此判据（此前用"尺寸一致"近似）。
  logic [4:0] lr_lo5, lr_hi5, sc_lo5, sc_hi5;
  assign lr_lo5 = {2'b0, resv_off_q};
  assign lr_hi5 = lr_lo5 + 5'((5'd1 << resv_size_q) - 5'd1);
  assign sc_lo5 = {2'b0, resv_chk_pa_i[2:0]};
  assign sc_hi5 = sc_lo5 + 5'((5'd1 << resv_chk_size_i) - 5'd1);
  assign resv_hit_o   = resv_valid_q && resv_chk_valid_i &&
                        (resv_gran_q == resv_chk_pa_i[PA_W-1:3]) &&
                        (sc_lo5 >= lr_lo5) && (sc_hi5 <= lr_hi5);

  logic gran_hit_st;

  assign gran_hit_st = (resv_gran_q == st_wr_pa_i[PA_W-1:3]);

  // 年龄门（I-83）：只有**比 LR 更年轻**的 store 才能清掉该 LR 的保留。
  //   更老的 store 虽然提交后很久才 drain（trace: sd retire cyc1133 / lr.d cyc1134，
  //   drain 完成晚于 LR 的 M1），但 LR 读到的已经是它之后的值 —— 不得误清，
  //   否则 `sd; lr.d; …; sc.d` 这种合法序列的 SC 会必失败。
  //   同地址更年轻的 store（含 AMO）照常清；等 seq（同一条指令）不清（保守）。
  logic st_wr_younger;
  assign st_wr_younger = lsu_is_older(resv_seq_q, st_wr_seq_i);

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      resv_valid_q <= 1'b0;
      resv_gran_q  <= '0;
      resv_off_q   <= '0;
      resv_size_q   <= '0;
      resv_seq_q    <= '0;
      resv_global_q <= 1'b0;
    end else if (resv_clear_i) begin
      resv_valid_q <= 1'b0;
    end else if (resv_set_valid_i) begin
      // 置位优先于"store 清位"：同拍到达时，正在 M1 的 LR 一定比任何 drain 中的
      //   store 年轻（drain 项已退休，LR 尚未），所以本次 store 不可能清掉它的保留。
      resv_valid_q <= 1'b1;
      resv_gran_q  <= resv_set_pa_i[PA_W-1:3];
      resv_off_q   <= resv_set_pa_i[2:0];
      resv_size_q   <= resv_set_size_i;
      resv_seq_q    <= resv_set_seq_i;
      resv_global_q <= resv_set_global_i;
    end else if (st_wr_valid_i && gran_hit_st && st_wr_younger) begin
      // 同 hart 同 8 B 粒度、且**年轻于 LR** 的实际写：使 reservation 失效
      resv_valid_q <= 1'b0;
    end
  end


endmodule
