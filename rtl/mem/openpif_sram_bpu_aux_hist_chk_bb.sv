// @@GENERATED_BANNER@@
// openpif_sram_bpu_aux_hist_chk_bb.sv — 分支历史检查点快照（4 × 312，1R / 2W，flop 阵列）
//
// 职责
//   保存 4 个 RAT 检查点对应的 {GHR 256, ih 56} 快照；D2 每拍最多写 2 个，
//   重定向时读回 1 个恢复 GHR/ih（bpu.md §5.3、§5.4）。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口。快照有效位 `chk_vld_q` 仍是
//   `openpif_hist` 内的 4 bit flop（控制位不进入阵列），复位/清空只清 vld，
//   阵列内容由 vld 屏蔽（logic_implementation_guideline.md §2）。
//
// 固定参数（与 sram_inventory.json 的 BPU_AUX_HIST_CHK 行一致）
//   DEPTH=4、WIDTH=312（GHR 256 + ih 56）、RD_PORTS=1、WR_PORTS=2、
//   **RDLAT=0**（同拍出数）、整字写、无校验位。
//
// 关键不变量
//   I-1 2 个写口对应同拍 2 个检查点分配（`i_chk_valid[1:0]`）；两槽 br_id 不同。
//   I-2 同拍同址多写按写口编号大者胜（模型 I-4）；同 br_id 的两次分配本就等价。
//   I-3 `WR_BYPASS=0`：恢复读看到的是本拍上升沿之前的内容；RTL 的 restore 与
//       检查点写入互斥，故无同拍依赖。
//   I-4 `rd_en_i=0` 时输出 0；恢复路径先查 `chk_vld_q` 再用。
//
// @spec-ref spec/design/microarch/bpu.md §5.3（检查点快照与恢复）、§2.1（历史表）
// @spec-ref spec/ip/logic_implementation_guideline.md §6（阵列必须由 rtl/mem 生成并登记）
// @agent-caution 312 bit 是 `BPU_GHR_BITS=256` + `BPU_IH_BITS=56` 的当前值；两参数
//   变化时必须同步改 inventory 的 width 与 width 分解，否则字段会错位。

module openpif_sram_bpu_aux_hist_chk_bb (
    input  logic                  clk_i,
    // 读口（1）：重定向恢复
    input  logic                  rd_en_i,
    input  logic [2:0]  rd_addr_i,       // br_id（BPU_CHKPT 个检查点）
    output logic [311:0]          rd_data_o,       // {GHR[255:0], ih[55:0]}
    input  logic [311:0]          bit_flip_i,
    // 写口（2）：D2 每拍最多 2 个检查点快照
    input  logic [1:0]            wr_en_i,
    input  logic [1:0][2:0] wr_addr_i,
    input  logic [1:0][311:0]     wr_data_i
);

  // ---- 单 flop 阵列：1 组合读 + 2 同步写 --------------------------------------
  // 本阵列无校验位：模型的 CHK_* 钩子按 CHK_MODE=0 留空。
  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_bb #(
        .DEPTH    (8),
        .WIDTH    (312),
        .RD_PORTS (1),
        .WR_PORTS (2),
        .RDLAT    (0),
        .MASK_GRAN(312),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_hist_chk (
      .clk_i       (clk_i),
      .rd_en_i     (rd_en_i),
      .rd_addr_i   (rd_addr_i),
      .rd_data_o   (rd_data_o),
      .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出（PINCONNECTEMPTY 已豁免）
      .rd_chk_o    (),
      .rd_chk_err_o(),
      .rd_chk_err_i('0),
      .rd_flip_i   (bit_flip_i),
      .wr_en_i     (wr_en_i),
      .wr_addr_i   (wr_addr_i),
      .wr_data_i   (wr_data_i),
      .wr_strb_i   ('1),
      .wr_chk_i    ('0)
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule
