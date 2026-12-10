// openpif_l2_tag_bank.sv — L2 TAG + 状态阵列访问与 16 路比较（`l2_bus.md` §4 §5 §6.1）
//
// 职责
//   1) 每 bank 一份 512 组 × 16 路 TAG（24 bit + 7 bit SEC-DED）与状态字（8 bit + 5 bit
//      SEC-DED），同址同拍读写（tag/state 必须同步，见 I-1）；
//   2) `L2_TAG_SETUP_FLOP=1` 的输入打拍 + 阵列 2 拍访问 + 1 拍 16 路比较寄存器：
//      请求注入后第 4 拍给出 `cmp_valid_o/hit_o/way_o`（accept 拍为第 0 拍）；
//   3) 同一次读出的 16 路状态字与 tag 一并输出，供替换（min-age）与 CMO 使用，
//      避免为 victim/age 另建 flop 阵列（状态字的 bit[7:4] 存 age）。
//
// 阵列组织
//   使用 `rtl/mem/openpif_sram_model` 以「一组一行」的 16 路宽字建宏：
//     tag  词宽 = 16 × (24 + 7)  = 496 bit
//     state 词宽 = 16 × ( 8 + 5) = 208 bit
//   写口按 per-bit 掩码只写目标 way 的 31/13 bit，其余位保持。
//   `MASK_GRAN=1` 与宏的 per-bit `WEN*` 契约一致（sram_list.md §1.1）。
//
// @spec-ref spec/design/microarch/l2_bus.md §4（TAG 512×16×24 + 7 b ECC）、§5（TAG 2 拍）
// @spec-ref spec/ip/sram_list.md §1.1（per-bit 写使能、无复位）、§2.1 SRAM-05/06/07
// @agent-caution 仓库既有的 `openpif_sram_l2_tag` 包装按 {way,set} 单路寻址（每次读 1 路），
//   无法在 10 拍预算内完成 16 路比较；本模块改用 `openpif_sram_model` 的「一组一行」组织。
//   已作为 `rtl/mem` 接口变更请求上报：建议 inventory 增加 512×496 / 512×208 两行。
module openpif_l2_tag_bank
  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;
#(
    parameter bit ECC_EN = 1'b1
) (
    input  logic                                   clk_i,
    input  logic                                   rst_n_i,
    // ---- 读请求（每 bank 一路；accept 拍 = 第 0 拍）-----------------------
    input  logic [1:0]                             req_valid_i,
    input  logic [1:0][L2_LSET_W-1:0]              req_set_i,
    input  logic [1:0][L2_TAG_W-1:0]               req_tag_i,
    // ---- 比较结果（请求后第 4 拍）---------------------------------------
    output logic [1:0]                             cmp_valid_o,
    output logic [1:0]                             hit_o,
    output logic [1:0][L2_WAY_W-1:0]               way_o,
    output logic [1:0]                             ecc_uncorr_o,
    output logic [1:0][L2_WAYS-1:0]                way_e1_o,
    output logic [1:0][L2_WAYS-1:0]                way_e2_o,
    output logic [1:0][L2_WAYS*L2_TAG_W-1:0]       tags_o,
    output logic [1:0][L2_WAYS*8-1:0]              states_o,
    // ---- 组合状态字（与 16 路比较同拍，**早一拍**于 states_o）------------
    // T-06：替换选择（`openpif_l2_evict`）改从这里取数，与 `tag_use`/`st_use`
    //   同拍，因此 victim 的选择结果可以在下一拍与 `cmp_*` 一起被寄存，而**不需要**
    //   增加流水级（bank FSM、miss 延迟、CPI 全部不变）。
    output logic [1:0][L2_WAYS-1:0][7:0]           states_now_o,
    // ---- 写口（fill / state 更新 / CMO）---------------------------------
    input  logic [1:0]                             wr_en_i,
    input  logic [1:0][L2_LSET_W-1:0]              wr_set_i,
    input  logic [1:0][L2_WAY_W-1:0]               wr_way_i,
    input  logic [1:0][L2_TAG_W-1:0]               wr_tag_i,
    input  logic [1:0][7:0]                        wr_state_i,
    // ---- ECC 注入（TB/诊断；综合恒 0）-----------------------------------
    input  logic [1:0][L2_WAYS*(L2_TAG_W+7)-1:0]   tag_flip_i,
    input  logic [1:0][L2_WAYS*(8+5)-1:0]          st_flip_i
);


  localparam int TAG_GRP_W = L2_TAG_W + 7;          // 每路 tag + ECC
  localparam int ST_GRP_W  = 8 + 5;                 // 每路 state + ECC
  localparam int TAGWORD_W = L2_WAYS * TAG_GRP_W;   // 496 @PA40
  localparam int STWORD_W  = L2_WAYS * ST_GRP_W;    // 208

  // ---- 请求打拍（TSETUP）与比较上下文对齐 --------------------------------
  logic [1:0]                    s1_valid_q;
  logic [1:0][L2_LSET_W-1:0]     s1_set_q;
  logic [1:0]                    s2_valid_q;
  logic [1:0]                    s3_valid_q;
  // tag 与阵列读数据对齐：读命令在 s1 拍发出（RDLAT=2），因此 tag 也要再延 2 拍，
  // 与 `tag_word_rd`（N+3 有效）落在同一拍，供 16 路比较使用。
  logic [1:0][L2_TAG_W-1:0]      s1_tag_q;
  logic [1:0][L2_TAG_W-1:0]      s2_tag_q;
  logic [1:0][L2_TAG_W-1:0]      s3_tag_q;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      s1_valid_q <= 2'b00;
      s1_set_q   <= '0;
      s2_valid_q <= 2'b00;
      s3_valid_q <= 2'b00;
      s1_tag_q   <= '0;
      s2_tag_q   <= '0;
      s3_tag_q   <= '0;
    end else begin
      s1_valid_q <= req_valid_i;
      s1_set_q   <= req_set_i;
      s2_valid_q <= s1_valid_q;
      s3_valid_q <= s2_valid_q;
      s1_tag_q   <= req_tag_i;
      s2_tag_q   <= s1_tag_q;
      s3_tag_q   <= s2_tag_q;
    end
  end

  // ---- 阵列实例与读出解析 ------------------------------------------------
  logic [1:0][TAGWORD_W-1:0] tag_word_rd;
  logic [1:0][STWORD_W-1:0]  st_word_rd;
  logic [1:0][TAGWORD_W-1:0] tag_word_wr;
  logic [1:0][STWORD_W-1:0]  st_word_wr;
  logic [1:0][TAGWORD_W-1:0] tag_strb;
  logic [1:0][STWORD_W-1:0]  st_strb;

  genvar gb;
  /* verilator lint_off PINCONNECTEMPTY */
  // 说明：`openpif_sram_model` 的校验口在本组织下不使用（校验位已并入宽字），
  // 空连接是有意的；ECC 编解码器按端口分组使用，本模块不消费 data 组。
  generate
    for (gb = 0; gb < 2; gb++) begin : g_bank
      openpif_sram_model #(
          .DEPTH    (512),
          .WIDTH    (TAGWORD_W),
          .RD_PORTS (1),
          .WR_PORTS (1),
          .RDLAT    (2),
          .MASK_GRAN(1),
          .CHK_MODE (0),
          .INIT_ZERO(1'b1)
      ) u_tag_ram (
          .clk_i       (clk_i),
          .rd_en_i     (s1_valid_q[gb]),
          .rd_addr_i   (s1_set_q[gb]),
          .rd_data_o   (tag_word_rd[gb]),
          .rd_data_pre_o(),   // 仅 BPU BTB 消费；L2 tag bank 直接例化模型，此输出不引出
          .rd_chk_o    (),
          .rd_chk_err_o(),
          .rd_chk_err_i(1'b0),
          .rd_flip_i   (tag_flip_i[gb]),
          .wr_en_i     (wr_en_i[gb]),
          .wr_addr_i   (wr_set_i[gb]),
          .wr_data_i   (tag_word_wr[gb]),
          .wr_strb_i   (tag_strb[gb]),
          .wr_chk_i    (1'b0)
      );

      openpif_sram_model #(
          .DEPTH    (512),
          .WIDTH    (STWORD_W),
          .RD_PORTS (1),
          .WR_PORTS (1),
          .RDLAT    (2),
          .MASK_GRAN(1),
          .CHK_MODE (0),
          .INIT_ZERO(1'b1)
      ) u_st_ram (
          .clk_i       (clk_i),
          .rd_en_i     (s1_valid_q[gb]),
          .rd_addr_i   (s1_set_q[gb]),
          .rd_data_o   (st_word_rd[gb]),
          .rd_data_pre_o(),   // 仅 BPU BTB 消费；L2 tag bank 直接例化模型，此输出不引出
          .rd_chk_o    (),
          .rd_chk_err_o(),
          .rd_chk_err_i(1'b0),
          .rd_flip_i   (st_flip_i[gb]),
          .wr_en_i     (wr_en_i[gb]),
          .wr_addr_i   (wr_set_i[gb]),
          .wr_data_i   (st_word_wr[gb]),
          .wr_strb_i   (st_strb[gb]),
          .wr_chk_i    (1'b0)
      );
    end
  endgenerate
  /* verilator lint_on PINCONNECTEMPTY */
  logic [1:0][L2_WAYS-1:0][L2_TAG_W-1:0] tag_dec;
  logic [1:0][L2_WAYS-1:0][7:0]          st_dec;
  logic [1:0][L2_WAYS-1:0]               tag_e1, tag_e2;
  logic [1:0][L2_WAYS-1:0]               st_e1, st_e2;

  // 逐路 ECC 解码（组合；编解码函数见 `openpif_l2_pkg`，叶子 IP 为 `openpif_l2_ecc`）
  always_comb begin
    tag_dec = '0;
    st_dec  = '0;
    tag_e1  = '0;
    tag_e2  = '0;
    st_e1   = '0;
    st_e2   = '0;
    for (int b = 0; b < 2; b++) begin
      for (int w = 0; w < L2_WAYS; w++) begin
        tag_dec[b][w] = l2_ecc24_dec(
            tag_word_rd[b][w*TAG_GRP_W +: L2_TAG_W],
            tag_word_rd[b][w*TAG_GRP_W + L2_TAG_W +: 7],
            tag_e1[b][w], tag_e2[b][w]);
        st_dec[b][w] = l2_ecc8_dec(
            st_word_rd[b][w*ST_GRP_W +: 8],
            st_word_rd[b][w*ST_GRP_W + 8 +: 5],
            st_e1[b][w], st_e2[b][w]);
      end
    end
  end

  // ECC_EN=0：不检查校验位，直接使用载荷（不写/不查，`l2_bus.md` §4）
  logic [1:0][L2_WAYS-1:0][L2_TAG_W-1:0] tag_use;
  logic [1:0][L2_WAYS-1:0][7:0]          st_use;
  logic [1:0][L2_WAYS-1:0]               w_e1, w_e2;
  always_comb begin
    for (int b = 0; b < 2; b++) begin
      for (int w = 0; w < L2_WAYS; w++) begin
        tag_use[b][w] = ECC_EN ? tag_dec[b][w]
                               : tag_word_rd[b][w*TAG_GRP_W +: L2_TAG_W];
        st_use[b][w]  = ECC_EN ? st_dec[b][w]
                               : st_word_rd[b][w*ST_GRP_W +: 8];
        w_e1[b][w]    = ECC_EN ? (tag_e1[b][w] | st_e1[b][w]) : 1'b0;
        w_e2[b][w]    = ECC_EN ? (tag_e2[b][w] | st_e2[b][w]) : 1'b0;
      end
    end
  end

  // 组合状态字：与 16 路比较同拍（**早一拍**于 states_o 的寄存输出），只供替换选择。
  assign states_now_o = st_use;

  // ---- 16 路比较（第 3 拍组合，第 4 拍寄存）------------------------------
  logic [1:0]              hit_comb;
  logic [1:0]              err_comb;
  logic [1:0][L2_WAY_W-1:0] way_comb;

  // T-06：原来「16 路逐路比较 + 后赋值覆盖」是一条 16 深度串行优先链（DC 展平后
  //   与状态读取同起点，是块级第二长锥）。改为**每路一个比较叶子 + 4 级平衡树**：
  //   并列（多路同时匹配）时低位路号胜，与原「由高到低遍历、最后赋值生效」逐位等价。
  logic [1:0][L2_WAYS-1:0]            hit_l;      // 每路匹配
  logic [1:0][L2_WAYS/2-1:0]          h1_f;
  logic [1:0][L2_WAYS/2-1:0][L2_WAY_W-1:0] h1_w;
  logic [1:0][L2_WAYS/4-1:0]          h2_f;
  logic [1:0][L2_WAYS/4-1:0][L2_WAY_W-1:0] h2_w;
  logic [1:0][L2_WAYS/8-1:0]          h3_f;
  logic [1:0][L2_WAYS/8-1:0][L2_WAY_W-1:0] h3_w;
  logic [1:0]                         h4_f;
  logic [1:0][L2_WAY_W-1:0]           h4_w;

  always_comb begin
    hit_comb = 2'b00;
    err_comb = 2'b00;
    way_comb = '0;
    for (int b = 0; b < 2; b++) begin
      for (int w = 0; w < L2_WAYS; w++) begin
        // 命中：状态非 I、tag 相等、且该路无不可纠校验错
        hit_l[b][w] = (st_use[b][w][1:0] != L2_ST_I) &&
                      (tag_use[b][w] == s3_tag_q[b]) && !w_e2[b][w];
      end
      // 2 bit 错：任意一路出现不可纠错即上报（归约 OR ⇒ 平衡树）
      err_comb[b] = |w_e2[b];
      // 4 级平衡树：低位匹配路号优先
      for (int i = 0; i < L2_WAYS/2; i++) begin
        h1_f[b][i] = hit_l[b][2*i] | hit_l[b][2*i+1];
        h1_w[b][i] = hit_l[b][2*i] ? L2_WAY_W'(2*i) : L2_WAY_W'(2*i+1);
      end
      for (int i = 0; i < L2_WAYS/4; i++) begin
        h2_f[b][i] = h1_f[b][2*i] | h1_f[b][2*i+1];
        h2_w[b][i] = h1_f[b][2*i] ? h1_w[b][2*i] : h1_w[b][2*i+1];
      end
      for (int i = 0; i < L2_WAYS/8; i++) begin
        h3_f[b][i] = h2_f[b][2*i] | h2_f[b][2*i+1];
        h3_w[b][i] = h2_f[b][2*i] ? h2_w[b][2*i] : h2_w[b][2*i+1];
      end
      h4_f[b]   = h3_f[b][0] | h3_f[b][1];
      h4_w[b]   = h3_f[b][0] ? h3_w[b][0] : h3_w[b][1];
      hit_comb[b] = h4_f[b];
      // 未命中时 way 必须为 0（与旧「后赋值覆盖」实现逐位一致：下游虽只在 hit
      // 时使用 cmp_way，但保持 0 可让等价性检查/波形完全对得上）
      way_comb[b] = h4_f[b] ? h4_w[b] : '0;
    end
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      cmp_valid_o  <= 2'b00;
      hit_o        <= 2'b00;
      way_o        <= '0;
      ecc_uncorr_o <= 2'b00;
      way_e1_o     <= '0;
      way_e2_o     <= '0;
      tags_o       <= '0;
      states_o     <= '0;
    end else begin
      cmp_valid_o  <= s3_valid_q;
      hit_o        <= hit_comb;
      way_o        <= way_comb;
      ecc_uncorr_o <= err_comb & s3_valid_q;
      way_e1_o     <= w_e1;
      way_e2_o     <= w_e2;
      for (int b = 0; b < 2; b++) begin
        for (int w = 0; w < L2_WAYS; w++) begin
          tags_o[b][w*L2_TAG_W +: L2_TAG_W] <= tag_use[b][w];
          states_o[b][w*8 +: 8]             <= st_use[b][w];
        end
      end
    end
  end

  // ---- 写侧：只写目标 way 的 31/13 bit ----------------------------------
  always_comb begin
    tag_word_wr = '0;
    st_word_wr  = '0;
    tag_strb    = '0;
    st_strb     = '0;
    for (int b = 0; b < 2; b++) begin
      tag_word_wr[b][wr_way_i[b]*TAG_GRP_W +: L2_TAG_W] = wr_tag_i[b];
      tag_word_wr[b][wr_way_i[b]*TAG_GRP_W + L2_TAG_W +: 7] =
          ECC_EN ? l2_ecc24_enc(wr_tag_i[b]) : 7'd0;
      st_word_wr[b][wr_way_i[b]*ST_GRP_W +: 8] = wr_state_i[b];
      st_word_wr[b][wr_way_i[b]*ST_GRP_W + 8 +: 5] =
          ECC_EN ? l2_ecc8_enc(wr_state_i[b]) : 5'd0;
      if (wr_en_i[b]) begin
        for (int i = 0; i < TAG_GRP_W; i++) begin
          tag_strb[b][wr_way_i[b]*TAG_GRP_W + i] = 1'b1;
        end
        for (int i = 0; i < ST_GRP_W; i++) begin
          st_strb[b][wr_way_i[b]*ST_GRP_W + i] = 1'b1;
        end
      end
    end
  end

endmodule
