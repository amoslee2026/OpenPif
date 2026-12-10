// openpif_l2_fill.sv — refill beat → 数据阵列写入（`l2_bus.md` §7）
//
// 职责
//   把总线 4 × 128 bit 的 refill beat 拼成整行（512 bit / 64 B），在 `last` 拍一次性
//   写入数据阵列，并给出 `line_done_o` 供 L2 写 tag/state 与放行响应。
//
// 为什么整行一次写
//   数据阵列是「外部 SEC-DED」模式：校验位随字一起整体写入（`sram_list.md` §1.1 的
//   `CHK_MODE=2`，`wr_chk_i` 不做按组掩码）。若逐 beat 部分写，未覆盖的 64 bit 组会被
//   写入 `ECC(0)` 的校验位，与该组旧数据不匹配，读出时会被误判为可纠错并「纠正」成错误
//   数据。因此本模块先累积 4 拍，再以全 1 字节掩码写整行（校验位与整行数据一致）。
//
// 关键不变量
//   I-1 每组一行 4 拍；beat 序号由总线侧给出，必须与 `last` 对齐。
//   I-2 `beat_ack_o` 在 `beat_valid_i` 同拍给出（R 通道 1 beat/cycle）。
//   I-3 写口只在 `last` 拍有效，`wr_strb_o` 为全 1（整行覆盖）。
//   I-4 **出错（任一拍 RRESP 非 OKAY）的 refill 不写数据阵列**：出错时调用方不写
//       tag（该行不建立），而被替换的 victim 行仍由旧 tag 指向 ⇒ 若把出错 refill
//       的数据写进阵列，victim 行会被静默改成错误数据，之后的命中读到垃圾。
//       数据阵列写与 tag 写必须**同生同死**（I-L2-WB-LOSS）。
//
// @spec-ref spec/design/microarch/l2_bus.md §7（填充 128 bit × 4 拍、last 拍置 VALID）
// @spec-ref spec/ip/sram_list.md §1.1（外部 ECC 模式下校验位整字写入）
module openpif_l2_fill
  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;
(
    input  logic                          clk_i,
    input  logic                          rst_n_i,
    // ---- refill beat（来自总线 R）----------------------------------------
    input  logic                          beat_valid_i,
    input  logic [127:0]                  beat_data_i,
    input  logic                          beat_last_i,
    input  logic [1:0]                    beat_idx_i,
    // 本笔 refill 已出现（或本拍出现）错误响应 ⇒ 整行丢弃（I-4）
    input  logic                          beat_err_i,
    input  logic                          tgt_bank_i,
    input  logic [L2_LSET_W-1:0]          tgt_set_i,
    input  logic [L2_WAY_W-1:0]           tgt_way_i,
    // ---- 数据阵列写口 -----------------------------------------------------
    output logic [1:0]                    wr_en_o,
    output logic [1:0][L2_LSET_W-1:0]     wr_set_o,
    output logic [1:0][L2_WAY_W-1:0]      wr_way_o,
    output logic [1:0][511:0]             wr_data_o,
    output logic [1:0][63:0]              wr_strb_o,
    // ---- 状态 -------------------------------------------------------------
    output logic                          beat_ack_o,
    output logic                          line_done_o,
    output logic [L2_LSET_W-1:0]          done_set_o,
    output logic                          done_bank_o
);


  logic [511:0] acc_q;         // 已收 beat 的累积行
  logic [511:0] line_next;     // 含当前 beat 的整行

  assign beat_ack_o = beat_valid_i;
  // I-4：出错突发的最后一拍不写数据阵列（也不写 strb），保证「tag 不建立」时行的
  //   旧内容（victim 行）保持完整。
  assign wr_en_o    = (beat_valid_i && beat_last_i && !beat_err_i)
                      ? (2'b01 << tgt_bank_i) : 2'b00;

  assign wr_set_o[0] = tgt_set_i;
  assign wr_set_o[1] = tgt_set_i;
  assign wr_way_o[0] = tgt_way_i;
  assign wr_way_o[1] = tgt_way_i;

  always_comb begin
    line_next = acc_q;
    line_next[beat_idx_i*128 +: 128] = beat_data_i;

    wr_data_o = '0;
    wr_strb_o = '0;
    wr_data_o[tgt_bank_i] = line_next;
    wr_strb_o[tgt_bank_i] = {64{1'b1}};
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      acc_q       <= '0;
      line_done_o <= 1'b0;
      done_set_o  <= '0;
      done_bank_o <= 1'b0;
    end else begin
      line_done_o <= 1'b0;
      if (beat_valid_i) begin
        acc_q[beat_idx_i*128 +: 128] <= beat_data_i;
        if (beat_last_i) begin
          acc_q       <= '0;
          line_done_o <= 1'b1;
          done_set_o  <= tgt_set_i;
          done_bank_o <= tgt_bank_i;
        end
      end
    end
  end

endmodule
