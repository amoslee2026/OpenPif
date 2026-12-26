// @@GENERATED_BANNER@@
// openpif_sram_l1i_tagw.sv — L1I 8-way 并行 tag 字（128 set × 232 bit，waySplit=2）
//
// 职责
//   L1I 的 tag 体按「一个 set 一次读出全部 8 路」组织：128 set、每 set 232 bit
//   （8 lane × 29 bit）。逻辑 lane = `{parity, valid, tag[26:0]}`，lane 顺序 = way 号。
//   物理上拆成两个同址同拍读的 1R1W 宏（way0–3 / way4–7），每个宏 128 × (112 + 4)：
//   载荷 112 = 4 lane × 28 bit `{tag[26:0], valid}`，校验 4 bit = 每 lane 1 位偶校验。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口（spec/ip/sram_list.md §1.1）。清空只走 fence.i/CMO
//   的硬件 invalidate：对目标 lane 写 `{tag, 1'b0}`。
//
// 固定参数（与 sram_inventory.json 的 L1I_TAGW 行一致）
//   DEPTH=128/bank、WIDTH=112、1R1W、RDLAT=1、写掩码 28 bit（每 way 一个 strobe）、
//   parity CHK_GRAN=28（每 way 1 位）、WR_BYPASS=0、无端口复位。
//   两个宏地址相同（set），读出拼接为 232 bit；写只命中目标 way 所在宏的一个 strobe。
//
// 关键不变量
//   I-1 读口是**单一 set 读口**：每拍最多读一个 64 B 组的 tag 字；不允许为提速
//       增加第二读口（frontend.md §3 / l1i_parallel_tag.md §2.1）。
//   I-2 同一物理行在 L1I 内最多 1 份，因此同一次读出的 8 个 lane 至多一个匹配；
//       多匹配属非法状态（由消费方断言）。
//   I-3 `valid` 在 lane 内 1 bit；写无效 = 写 `{tag, 1'b0}`，不提供按位清零。
//   I-4 写只覆盖 `wr_way_i` 指定的 lane（同宏其余 lane 的 strobe 为 0），不会
//       连带刷新兄弟 way 的 parity。parity 由模型按合并后的整字重算。
//   I-5 WR_BYPASS=0：同拍同址读写返回旧值；fill 后由取指侧的「fill 触发重扫」
//       兜底，消费方不得依赖同拍写后读。
//   I-6 `rd_par_err_o[w]` 是**读出数据**（含 `bit_flip_i` 注入）对该 lane 存储
//       parity 的偶校验结果；`rd_en_i=0` 时随 Q 保持。
//
// @spec-ref spec/design/microarch/l1i_parallel_tag.md §1–§2、§4
// @spec-ref spec/ip/sram_list.md §2.1 SRAM-01（L1 I-Cache TAG RAM）
// @agent-caution 本阵列不含 way_pred/替换元数据；way_pred 仍是每 set 4 bit flop 表。
//   位域顺序（lane = {parity, valid, tag}）与消费方 openpif_fetch_pipe 的
//   `TAG_LANE_W` 强绑定，改动必须同时改两侧与 l1i_parallel_tag.md。

module openpif_sram_l1i_tagw (
    input  logic         clk_i,
    // 读口：单 set 读口，两个宏同址同拍
    input  logic         rd_en_i,
    input  logic [6:0]   rd_addr_i,        // set[6:0]
    output logic [231:0] rd_data_o,        // 8 × {parity, valid, tag[26:0]}
    output logic [7:0]   rd_chk_o,         // 每 way 存储的偶校验位
    output logic [7:0]   rd_par_err_o,     // 每 way 读出数据的校验失配
    input  logic [223:0] bit_flip_i,       // 注入钩子：8 × 28 bit 载荷翻转
    // 写口：fill / invalidate 只覆盖一个 way lane
    input  logic         wr_en_i,
    input  logic [6:0]   wr_addr_i,        // set[6:0]
    input  logic [2:0]   wr_way_i,         // way[2:0]
    input  logic [27:0]  wr_data_i,        // {tag[26:0], valid}
    input  logic         wr_strb_i         // 1 = 覆盖目标 lane
);

  logic [1:0][111:0] bank_rd;      // 每宏 4 lane × 28 bit 载荷
  logic [1:0][3:0]   bank_chk;     // 每宏 4 lane 的存储 parity
  logic [1:0]        bank_err;     // 每宏聚合校验错（调试）
  logic [1:0]        bank_wr_en;
  logic [1:0][111:0] bank_wr_data;
  logic [1:0][3:0]   bank_wr_strb;

  always_comb begin
    for (int m = 0; m < 2; m++) begin
      // 只有目标 way 所在的宏置写使能；另一个宏整拍保持。
      bank_wr_en[m]   = wr_en_i && wr_strb_i && (wr_way_i[2] == 1'(m));
      bank_wr_data[m] = '0;
      bank_wr_data[m][(int'(wr_way_i[1:0]) * 28) +: 28] = wr_data_i;
      bank_wr_strb[m] = 4'b0001 << wr_way_i[1:0];
    end
  end

  // ---- way0–3：128 × (112 + 4 parity) -------------------------------------
  openpif_sram_model #(
        .DEPTH    (128),
        .WIDTH    (112),
        .RD_PORTS (1),
        .WR_PORTS (1),
        .RDLAT    (1),
        .MASK_GRAN(28),
        .CHK_MODE (1),
        .CHK_GRAN (28),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_ways0_3 (
      .clk_i       (clk_i),
      .rd_en_i     (rd_en_i),
      .rd_addr_i   (rd_addr_i),
      .rd_data_o   (bank_rd[0]),
      .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出
      .rd_chk_o    (bank_chk[0]),
      .rd_chk_err_o(bank_err[0]),
      .rd_chk_err_i(1'b0),
      .rd_flip_i   (bit_flip_i[111:0]),
      .wr_en_i     (bank_wr_en[0]),
      .wr_addr_i   (wr_addr_i),
      .wr_data_i   (bank_wr_data[0]),
      .wr_strb_i   (bank_wr_strb[0]),
      .wr_chk_i    (4'd0)
  );

  // ---- way4–7：128 × (112 + 4 parity) -------------------------------------
  openpif_sram_model #(
        .DEPTH    (128),
        .WIDTH    (112),
        .RD_PORTS (1),
        .WR_PORTS (1),
        .RDLAT    (1),
        .MASK_GRAN(28),
        .CHK_MODE (1),
        .CHK_GRAN (28),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_ways4_7 (
      .clk_i       (clk_i),
      .rd_en_i     (rd_en_i),
      .rd_addr_i   (rd_addr_i),
      .rd_data_o   (bank_rd[1]),
      .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出
      .rd_chk_o    (bank_chk[1]),
      .rd_chk_err_o(bank_err[1]),
      .rd_chk_err_i(1'b0),
      .rd_flip_i   (bit_flip_i[223:112]),
      .wr_en_i     (bank_wr_en[1]),
      .wr_addr_i   (wr_addr_i),
      .wr_data_i   (bank_wr_data[1]),
      .wr_strb_i   (bank_wr_strb[1]),
      .wr_chk_i    (4'd0)
  );

  // ---- 逻辑 lane 拼接：lane[w] = {parity[w], valid[w], tag[w]} -------------
  always_comb begin
    rd_data_o    = '0;
    rd_chk_o     = '0;
    rd_par_err_o = '0;
    for (int w = 0; w < 8; w++) begin
      // 逻辑 lane = {parity, valid, tag[26:0]}；宏载荷 = {tag[26:0], valid}。
      rd_data_o[w*29 +: 29] = {bank_chk[w/4][w & 3],
                               bank_rd[w/4][(w & 3)*28],
                               bank_rd[w/4][(w & 3)*28 + 1 +: 27]};
      rd_chk_o[w]           = bank_chk[w/4][w & 3];
      rd_par_err_o[w]       = (^bank_rd[w/4][(w & 3)*28 +: 28]) ^ bank_chk[w/4][w & 3];
    end
  end

  // bank_err 已由 rd_par_err_o 按 lane 拆分；保留端口连接，避免悬空。
  logic unused_bank_err;
  assign unused_bank_err = ^bank_err;

endmodule
