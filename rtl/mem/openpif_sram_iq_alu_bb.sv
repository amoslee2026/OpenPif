// @@GENERATED_BANNER@@
// openpif_sram_iq_alu_bb.sv — 整数 ALU 发射队列项阵列（48 × 203 bit，6W / 4R，flop 阵列）
//
// 职责
//   int IQ 的 ALU 分区（`P0`–`P2` 三个 ALU 口）。每项 203 bit = `valid`1 + `rob_tag`8 + `fu`4 +
//   `iq_tag`6 + `src_preg`27 + `src_ready`3 + `src_cyc`9 + `dst_preg`9 + `imm`64 + `pc`39 +
//   `pred_lat`4 + `replay_pri`1 + `is_load`1 + `is_store`1 + `amo_op`5 + `mem_size`2 + `unsigned`1 +
//   `br_mask`16 + `br_id`2（backend.md §3.2）。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口。`valid`/`src_ready`/`replay_pri` 的**权威副本在 IQ 的 RTL flop**
//   （见不变量 I-3），阵列里这 5 bit 只是 dispatch 时的快照。
//
// 固定参数（与 sram_inventory.json 的 IQ_ALU 行一致）
//   DEPTH=48、WIDTH=203、6W/4R、**RDLAT=0**、整字写、无校验位。
//
// 端口角色
//   wr 0..5 = dispatch 写（6 lane 可能同拍全落 ALU 分区）；地址 = 分区内 tail + lane 偏移
//   rd 0..2 = 3 个 ALU 发射口的项读取（I1 grant 后 I2 读 payload）
//   rd 3    = 预留（age matrix 重建/调试读出，或第 4 个 ALU 口）
//
// 关键不变量
//   I-1 RDLAT=0：读地址当拍出数；`rd_en_i[p]=0` 输出 0。
//   I-2 dispatch 的 6 个写地址互异（分区内连续 tail..tail+5，未满才写）。
//   I-3 唤醒置 `src_ready`、发射清 `valid`、replay 置 `replay_pri` 都是**按项就地更新**，且同拍可能
//       命中任意多项（一 broadcast 唤醒所有同 src_preg 项），无法用定址 6 个写口表达；因此 IQ 的
//       每项 live 位必须留在 `openpif_iq_int` 的 flop，阵列中这 5 bit 不得读回参与就绪/选择判定。
//   I-4 写优先读关闭：同拍同址读返回旧值；dispatch 写 tail、发射读 head 区，同址只可能出现在
//       「队列满一圈」的非法占用，由 `S4` 反压排除。
//   I-5 多写口同址按写口编号大者胜（模型 I-4），正常使用不依赖。
//
// @spec-ref spec/design/microarch/backend.md §3.2（203 b 项布局）、§3.1（P0–P2 端口映射）
// @spec-ref spec/design/microarch/rename_dispatch.md §4.1 `S4`（目标 IQ 无空项）
// @agent-caution 若把 `src_ready` 移进阵列，必须同时提供「按 src_preg 广播唤醒」的宽写口，
//   并把 6W 提升到深度级别的写口——那是另一种存储结构，需重新评估面积与 `I1` 时序。

module openpif_sram_iq_alu_bb (
    input  logic                        clk_i,
    // 读口（4）
    input  logic [3:0]                  rd_en_i,
    input  logic [3:0][5:0]             rd_addr_i,
    output logic [3:0][202:0]           rd_data_o,
    input  logic [3:0][202:0]           bit_flip_i,
    // 写口（6）：dispatch
    input  logic [5:0]                  wr_en_i,
    input  logic [5:0][5:0]             wr_addr_i,
    input  logic [5:0][202:0]           wr_data_i
);

  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_bb #(
        .DEPTH    (48),
        .WIDTH    (203),
        .RD_PORTS (4),
        .WR_PORTS (6),
        .RDLAT    (0),
        .MASK_GRAN(203),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_iq (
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
