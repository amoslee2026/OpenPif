// openpif_vreg_scoreboard.sv — 向量寄存器写后读记分板（P2a）
//
// 为什么需要它：VR 不重命名 ⇒ 没有“物理号回卷”也没有 RAT 回滚，写后读只能靠 busy 位
// 在**发射级**拦住读者。本模块只做 32 位的 busy 维护，读写口由向量单元/Q 使用。
//
// 语义
//   - `set`：该 VR 被一条在飞指令写成“将要写”；同拍多个 set 支持（LMUL>1 的整组置位由
//     上游把 m 个 idx 一起打上来，或按 m 个 set 项）。
//   - `clr`：写回完成；同拍多清（写回 lane）。
//   - `flush`：squash 冲掉比 flush 点年轻的 set。**保留**唯一可能存活的在飞写
//     （`i_keep_vld/i_keep_idx`：ROB head 的那条向量写，若它正是被 flush 点保护的最老项）。
//     ⇒ `busy' = (busy & ~{N{i_flush}}) | keep_mask`。没有这条，flush 会让幸存写的 busy
//     位消失，后续读者在 VR 还没写完时就发射（静默读到旧值）。
//   - 同拍 flush + clr：flush 优先（clr 来自更年轻的写回，已被 wb_arb 的 flush_mask 屏蔽）。
//
// 时序
//   纯寄存状态 + 一级 OR；`o_busy` 组合给发射级。若发射判据走向量 IQ 内部（推荐），
//   本模块不进 rename 的 ready 锥（`rvv_p2_wiring.md` §4）。
//
// @spec-ref spec/design/microarch/rvv_p2_wiring.md §1
module openpif_vreg_scoreboard
  import openpif_params_pkg::*;
#(
    parameter int VREG_N = VEC_VREG   // 32
) (
    input  logic                     clk,
    input  logic                     rst_n,

    // 置位（发射）
    input  logic                     i_set_vld,
    input  logic [4:0]               i_set_idx,
    // S2：组置位（LMUL 组一次打上来；与单 idx 口相或，旧 TB 口保持兼容）
    input  logic [VREG_N-1:0]        i_set_mask,
    // 清除（写回完成）
    input  logic                     i_clr_vld,
    input  logic [VREG_N-1:0]        i_clr_mask,
    // squash
    input  logic                     i_flush,
    input  logic                     i_keep_vld,   // flush 点之后仍存活的在飞写（旧单 idx 口）
    input  logic [4:0]               i_keep_idx,
    // S2：flush 存活掩码（在飞且比 flush 点老的 uop 的整组 vd 位），与旧口相或
    input  logic [VREG_N-1:0]        i_keep_mask,

    // 查询
    output logic [VREG_N-1:0]        o_busy
);

  logic [VREG_N-1:0] busy_q;

  // keep 掩码：旧单 idx 口 + S2 整组掩码，flush 拍相或
  logic [VREG_N-1:0] keep_mask;
  always_comb begin
    keep_mask = i_keep_mask;
    if (i_keep_vld) keep_mask[i_keep_idx[4:0]] = 1'b1;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      busy_q <= '0;
    end else if (i_flush) begin
      // 先冲掉所有年轻 set，再恢复存活组（顺序不可交换）
      busy_q <= keep_mask;
    end else begin
      logic [VREG_N-1:0] nxt;
      nxt = busy_q;
      if (i_clr_vld) nxt = nxt & ~i_clr_mask;
      if (i_set_vld) nxt[i_set_idx[4:0]] = 1'b1;
      nxt = nxt | i_set_mask;
      busy_q <= nxt;
    end
  end

  assign o_busy = busy_q;

`ifndef SYNTHESIS
  // 同拍对同一 VR 又 set 又 clr：语义上“写回在前、新 set 在后”，允许；但必须不是同一条
  // uop 的自我清除（那会让 busy 永不置位）。这里只查 idx 越界。
  always_ff @(posedge clk) begin
    if (rst_n && i_set_vld)
      assert (int'(i_set_idx) < VREG_N) else $error("vreg_scoreboard: set idx 越界");
    if (rst_n && i_flush && i_keep_vld)
      assert (int'(i_keep_idx) < VREG_N) else $error("vreg_scoreboard: keep idx 越界");
  end
`endif

endmodule
