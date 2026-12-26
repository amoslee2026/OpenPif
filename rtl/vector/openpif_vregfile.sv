// openpif_vregfile.sv — RVV 向量架构寄存器堆（32 × 128 bit，P2a）
//
// 契约（`spec/design/microarch/rvv.md` §3.2、`rvv_p2_wiring.md` §1）
//   - **架构号即物理号，不重命名**：v0..v31 就是 32 个 128 bit 抽屉；
//   - **4 读 1 写**：r0=vs1、r1=vs2、r2=vd 旧值（tail/mask agnostic / merge）、r3=v0 掩码；
//   - **写口带字节掩码**（16 bit，每字节 1 位）：元素粒度写 + tail/mask undisturbed 的“不改”；
//   - **无复位**：RVV 规定向量状态复位后不可用（`vtype.vill=1`），若给 4 096 个 FF 加复位，
//     面积与复位扇出都不划算。软件在第一条向量指令前必然先 `vsetvli`，而 VR 内容在
//     `vstart/vl` 语义下要么被写、要么按 undisturbed 保留（未定义内容不得被读）。
//     ⇒ 本模块按“未初始化存储”处理，仿真侧由 TB 先写后读。
//   - **单写者**：同一拍至多一个写请求（P2a 只有向量单元一个写口）；不提供旁路，写后读
//     由 busy 记分板（`openpif_vreg_scoreboard`）在发射级保证。
//
// LMUL 组：本模块只提供**单寄存器**粒度读写；`vlmul=m` 的组读（m 个连续寄存器）由向量单元
// 在拍序上逐片发起（每拍 1 片），组号对齐与“非法组号”已在 decode/`openpif_vec_defs_pkg` 判掉
// —— 不在存储阵列里做第二份 LMUL 解码（避免两处口径）。
//
// @spec-ref spec/design/microarch/rvv.md §3.2
// @spec-ref spec/design/microarch/rvv_p2_wiring.md §1
// @spec-ref RVV 1.0 §4（向量寄存器分组与 LMUL 上限）
module openpif_vregfile
  import openpif_params_pkg::*;
#(
    parameter int VREG_N   = VEC_VREG,   // 32
    parameter int VREG_W   = VLEN,       // 128
    parameter int RD_PORTS = 4,
    parameter int WR_BYTES = VLEN / 8    // 16
) (
    input  logic                                 clk,
    // ---- 读口（组合）---------------------------------------------------
    input  logic [RD_PORTS-1:0][4:0]             i_rd_addr,
    output logic [RD_PORTS-1:0][VREG_W-1:0]      o_rd_data,
    // ---- 写口（单写者，字节掩码）---------------------------------------
    input  logic                                 i_wr_en,
    input  logic [4:0]                           i_wr_addr,
    input  logic [VREG_W-1:0]                    i_wr_data,
    input  logic [WR_BYTES-1:0]                  i_wr_mask
);

  logic [VREG_N-1:0][VREG_W-1:0] vreg_q;

  // ---- 读（纯组合；同拍写后读不保证，由 busy 记分板在发射级拦）----------
  always_comb begin
    for (int p = 0; p < RD_PORTS; p++) begin
      o_rd_data[p] = vreg_q[i_rd_addr[p]];
    end
  end

  // ---- 写（字节掩码）----------------------------------------------------
  always_ff @(posedge clk) begin
    if (i_wr_en) begin
      for (int b = 0; b < WR_BYTES; b++) begin
        if (i_wr_mask[b])
          vreg_q[i_wr_addr][b*8 +: 8] <= i_wr_data[b*8 +: 8];
      end
    end
  end

  // ---- 断言 -------------------------------------------------------------
`ifndef SYNTHESIS
  // 地址不越界（decode 保证，但仍是廉价的结构检查）
  always_comb begin
    for (int p = 0; p < RD_PORTS; p++) begin
      assert (int'(i_rd_addr[p]) < VREG_N)
        else $error("vregfile: rd_addr %0d out of range", i_rd_addr[p]);
    end
    if (i_wr_en)
      assert (int'(i_wr_addr) < VREG_N)
        else $error("vregfile: wr_addr %0d out of range", i_wr_addr);
    // 像素/掩码类写必须至少选一个字节：全 0 掩码的“空写”是上游的 bug（不是合法的 undisturbed）
    if (i_wr_en)
      assert (|i_wr_mask)
        else $error("vregfile: write with all-zero byte mask (no-op write)");
  end
`endif

endmodule
