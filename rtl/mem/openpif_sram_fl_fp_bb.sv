// @@GENERATED_BANNER@@
// openpif_sram_fl_fp_bb.sv — 浮点 freelist FIFO（160 × 9 bit，6R / 6W，flop 阵列）
//
// 职责
//   浮点物理寄存器号（`PREG_W=9`）的空闲队列。6 pop（rename 每拍最多 6 个整数目的）+
//   6 push（退休每拍最多释放 6 个 `old_preg`，fp 池仅 160 项）。head/tail 指针与空满计数留在
//   `openpif_freelist` 的 RTL 里，并按拍快照进 checkpoint 阵列。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口。上电由 reset/`rebuild` 路径写满 288 项（`fl_cnt_fp` 初值 128
//   由已映射 32 项扣除），阵列本身不带复位。
//
// 固定参数（与 sram_inventory.json 的 FREELIST_FP 行一致）
//   DEPTH=160、WIDTH=9、6R/6W、**RDLAT=0**、整字写、无校验位。
//
// 端口角色
//   rd 0..5 = pop（读 head..head+5），rename R1 取目的 preg
//   wr 0..5 = push（写 tail..tail+5），retire 释放 old_preg
//
// 关键不变量
//   I-1 6 读/6 写的地址由消费方按 head/tail 递增给出；本包装不检查环绕，越界由指针取模保证。
//   I-2 同拍同址写后读返回旧值：pop 与 push 命中同一项只可能发生在队列满/空边界，由 rename 的
//       `S2` stall 排除，因此关闭写旁路是正确的。
//   I-3 6 个写口同拍落不同地址（连续的 tail..tail+5 互异）；多写口同址兜底（写口编号大者胜）不可依赖。
//   I-4 本阵列为 **FIFO 形态**：与 `spec/design/microarch/rename_dispatch.md` §3 的「位图 + 轮转游标」
//       实现互斥，二者只能选一。backend 波次按 FIFO 落地（6 pop/6 push、checkpoint 只存 head/tail，
//       快照 34 bit 而非 448 bit 位图）；规格 §3 需同步更新，否则以本条 notes 为准。
//
// @spec-ref spec/design/microarch/rename_dispatch.md §3（空闲池 288/160）、§4.1 `S2`
// @spec-ref spec/design/microarch/rename_dispatch.md §7.1（快照/恢复）
// @agent-caution 由位图改 FIFO 会改变 checkpoint 宽度（611 而非 1043）与恢复逻辑；不要两套并存。

module openpif_sram_fl_fp_bb (
    input  logic                        clk_i,
    // 读口（CORE_WIDTH）：pop
    input  logic [5:0]                  rd_en_i,
    input  logic [5:0][7:0]             rd_addr_i,
    output logic [5:0][8:0]             rd_data_o,
    input  logic [5:0][8:0]             bit_flip_i,
    // 写口（CORE_WIDTH）：push
    input  logic [5:0]                  wr_en_i,
    input  logic [5:0][7:0]             wr_addr_i,
    input  logic [5:0][8:0]             wr_data_i
);

  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_bb #(
        .DEPTH    (160),
        .WIDTH    (9),
        .RD_PORTS (6),
        .WR_PORTS (6),
        .RDLAT    (0),
        .MASK_GRAN(9),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_fl (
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
