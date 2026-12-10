// tb_l2_tag_bank.sv — openpif_l2_tag_bank 单元 TB
//
// 覆盖：16 路同组写入后命中/未命中；最低路号优先；tag ECC 单 bit 纠正（仍命中）与
//       双 bit 检出（ecc_uncorr，不命中）；请求到比较结果的固定延迟（文档 4 拍）。
`timescale 1ns/1ps

module tb_l2_tag_bank;

  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;

  localparam int TAG_GRP_W = L2_TAG_W + 7;
  localparam int ST_GRP_W  = 8 + 5;

  logic                        clk = 1'b0;
  logic                        rst_n = 1'b0;
  logic [1:0]                  req_valid;
  logic [1:0][L2_LSET_W-1:0]   req_set;
  logic [1:0][L2_TAG_W-1:0]    req_tag;
  logic [1:0]                  cmp_valid;
  logic [1:0]                  hit;
  logic [1:0][L2_WAY_W-1:0]    way;
  logic [1:0]                  ecc_uncorr;
  logic [1:0][L2_WAYS-1:0]     way_e1, way_e2;
  logic [1:0][L2_WAYS*L2_TAG_W-1:0] tags;
  logic [1:0][L2_WAYS*8-1:0]   states;
  logic [1:0]                  wr_en;
  logic [1:0][L2_LSET_W-1:0]   wr_set;
  logic [1:0][L2_WAY_W-1:0]    wr_way;
  logic [1:0][L2_TAG_W-1:0]    wr_tag;
  logic [1:0][7:0]             wr_state;
  logic [1:0][L2_WAYS*TAG_GRP_W-1:0] tag_flip;
  logic [1:0][L2_WAYS*ST_GRP_W-1:0]  st_flip;

  int pass = 0;
  int fail = 0;

  openpif_l2_tag_bank u_dut (
      .clk_i       (clk),
      .rst_n_i     (rst_n),
      .req_valid_i (req_valid),
      .req_set_i   (req_set),
      .req_tag_i   (req_tag),
      .cmp_valid_o (cmp_valid),
      .hit_o       (hit),
      .way_o       (way),
      .ecc_uncorr_o(ecc_uncorr),
      .way_e1_o    (way_e1),
      .way_e2_o    (way_e2),
      .tags_o      (tags),
      .states_o    (states),
      .wr_en_i     (wr_en),
      .wr_set_i    (wr_set),
      .wr_way_i    (wr_way),
      .wr_tag_i    (wr_tag),
      .wr_state_i  (wr_state),
      .tag_flip_i  (tag_flip),
      .st_flip_i   (st_flip)
  );

  always #0.333 clk = ~clk;   // ~1.5 GHz

  task automatic chk(input bit cond, input string msg);
    if (cond) begin
      pass++;
    end else begin
      fail++;
      $display("FAIL: %s", msg);
    end
  endtask

  task automatic wr_one(input int bank, input int set_i, input int way_i,
                        input logic [L2_TAG_W-1:0] tag_v, input logic [7:0] st_v);
    @(negedge clk);
    wr_en[bank]    = 1'b1;
    wr_set[bank]   = L2_LSET_W'(set_i);
    wr_way[bank]   = L2_WAY_W'(way_i);
    wr_tag[bank]   = tag_v;
    wr_state[bank] = st_v;
    @(negedge clk);
    wr_en[bank]    = 1'b0;
  endtask

  // 发一次读请求并等到 cmp_valid[bank]，返回等待拍数
  task automatic rd_req(input int bank, input int set_i,
                        input logic [L2_TAG_W-1:0] tag_v, output int lat);
    int n;
    @(negedge clk);
    req_valid[bank] = 1'b1;
    req_set[bank]   = L2_LSET_W'(set_i);
    req_tag[bank]   = tag_v;
    @(negedge clk);
    req_valid[bank] = 1'b0;
    n = 1;
    while (!cmp_valid[bank] && n < 12) begin
      @(negedge clk);
      n++;
    end
    lat = n;
  endtask

  initial begin
    req_valid = '0;
    req_set   = '0;
    req_tag   = '0;
    wr_en     = '0;
    wr_set    = '0;
    wr_way    = '0;
    wr_tag    = '0;
    wr_state  = '0;
    tag_flip  = '0;
    st_flip   = '0;

    repeat (4) @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);

    // ---- 1. 全部 16 路写无效（bank0/bank1 同组 5）-----------------------
    for (int w = 0; w < L2_WAYS; w++) begin
      wr_one(0, 5, w, '0, 8'h03);
      wr_one(1, 5, w, '0, 8'h03);
    end
    repeat (2) @(negedge clk);

    // ---- 2. 命中最低路号（way0, tag 0）---------------------------------
    begin
      int lat;
      rd_req(0, 5, '0, lat);
      chk(hit[0] === 1'b1, "hit way0 tag0");
      chk(way[0] == 4'd0, "hit reports way0");
      chk(lat == 4, $sformatf("cmp latency %0d (expect 4)", lat));
      chk(states[0][0*8+:8] == 8'h03, "state[0] visible");
    end

    // ---- 3. 指定路命中（way7, tag 0xABCD）------------------------------
    wr_one(0, 5, 7, 24'h00ABCD, 8'h03);   // state=E(3)
    repeat (2) @(negedge clk);
    begin
      int lat;
      rd_req(0, 5, 24'h00ABCD, lat);
      chk(hit[0] === 1'b1, "hit way7 tag");
      chk(way[0] == 4'd7, "hit reports way7");
      chk(tags[0][7*L2_TAG_W+:L2_TAG_W] == 24'h00ABCD, "tag readback way7");
      chk(states[0][7*8+:8] == 8'h03, "state readback way7");
    end

    // ---- 4. 未命中 -----------------------------------------------------
    begin
      int lat;
      rd_req(0, 5, 24'h001234, lat);
      chk(hit[0] === 1'b0, "miss tag 0x1234");
      chk(!way_e2[0], "no double error on miss");
    end

    // ---- 5. tag 单 bit 翻转：纠正后仍命中 way7 -------------------------
    tag_flip[0] = '0;
    tag_flip[0][7*TAG_GRP_W + 3] = 1'b1;   // 翻转 way7 tag 的第 3 位
    begin
      int lat;
      rd_req(0, 5, 24'h00ABCD, lat);
      chk(hit[0] === 1'b1, "single-bit corrected hit way7");
      chk(way[0] == 4'd7, "single-bit corrected way7");
      chk(way_e1[0][7], "way_e1 for way7");
      chk(!way_e2[0][7], "no way_e2 for way7");
    end
    @(negedge clk);
    tag_flip[0] = '0;

    // ---- 6. tag 双 bit 翻转：不可纠正 ---------------------------------
    tag_flip[0] = '0;
    tag_flip[0][7*TAG_GRP_W + 3] = 1'b1;
    tag_flip[0][7*TAG_GRP_W + 5] = 1'b1;
    begin
      int lat;
      rd_req(0, 5, 24'h00ABCD, lat);
      chk(way_e2[0][7], "way_e2 for double bit");
      chk(ecc_uncorr[0] === 1'b1, "ecc_uncorr on double bit");
      chk(hit[0] === 1'b0, "double bit must not hit");
    end
    @(negedge clk);
    tag_flip[0] = '0;

    // ---- 7. 另一 bank 独立工作 ----------------------------------------
    wr_one(1, 9, 2, 24'h005555, 8'h03);
    repeat (2) @(negedge clk);
    begin
      int lat;
      rd_req(1, 9, 24'h005555, lat);
      chk(hit[1] === 1'b1, "bank1 hit");
      chk(way[1] == 4'd2, "bank1 way2");
      chk(!cmp_valid[0], "bank0 quiet while bank1 reads");
    end

    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

endmodule
