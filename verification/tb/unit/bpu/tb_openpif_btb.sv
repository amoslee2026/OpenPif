// tb_openpif_btb.sv — FTB/BTB 单元 TB：双槽命中、双路命中、miss、LRU 路预测、无效化
`timescale 1ns/1ps
module tb_openpif_btb;
  import openpif_params_pkg::*;
  import openpif_bpu_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic                              i_btb_en, i_f2_valid, o_f3_valid;
  logic [BPU_FETCH_BLOCKS-1:0][VA_W-1:0] i_f2_pc;
  logic [BPU_FETCH_BLOCKS-1:0][1:0]  o_f3_way_hit, o_f3_slot_vld, o_f3_slot_cond;
  logic [BPU_FETCH_BLOCKS-1:0][1:0][2:0] o_f3_slot_off;
  logic [BPU_FETCH_BLOCKS-1:0][1:0][VA_W-2:0] o_f3_slot_target;
  logic [BPU_FETCH_BLOCKS-1:0][1:0][1:0] o_f3_slot_btype;
  logic [BPU_FETCH_BLOCKS-1:0]       o_f3_lru_way;
  logic [1:0]                        i_wr_valid;
  logic [1:0][VA_W-1:0]              i_wr_pc;
  logic [1:0]                        i_wr_way;
  logic [1:0][BPU_FTB_W-1:0]         i_wr_data;
  logic                              i_inval, o_busy;

  openpif_btb dut (
      .clk_i (clk), .rst_n (rst_n), .i_btb_en (i_btb_en),
      .i_f2_valid (i_f2_valid), .i_f2_pc (i_f2_pc),
      .o_f3_valid (o_f3_valid), .o_f3_way_hit (o_f3_way_hit),
      .o_f3_slot_vld (o_f3_slot_vld), .o_f3_slot_off (o_f3_slot_off),
      .o_f3_slot_target (o_f3_slot_target), .o_f3_slot_cond (o_f3_slot_cond),
      .o_f3_slot_btype (o_f3_slot_btype), .o_f3_lru_way (o_f3_lru_way),
      .i_wr_valid (i_wr_valid), .i_wr_pc (i_wr_pc), .i_wr_way (i_wr_way),
      .i_wr_data (i_wr_data), .i_inval (i_inval), .o_busy (o_busy)
  );

  // 同一组（pc[14:6] 相同）内的三个块地址：A=tag1, B=tag2, C=tag3
  localparam logic [VA_W-1:0] PCA = 39'h0000_0000_0040;
  localparam logic [VA_W-1:0] PCB = 39'h0000_0000_8040;
  localparam logic [VA_W-1:0] PCC = 39'h0000_0000_4040;
  localparam logic [VA_W-1:0] T1  = 39'h0000_0000_0200;
  localparam logic [VA_W-1:0] T2  = 39'h0000_0000_0400;

  function automatic logic [BPU_FTB_W-1:0] mk_entry(
      input logic [VA_W-1:0] pc, input logic [VA_W-1:0] tgt,
      input logic [2:0] off, input logic [VA_W-1:0] tgt1,
      input logic [2:0] off1, input bit two_slots);
    return bpu_ftb_entry(pc[VA_W-1:15],
             bpu_ftb_slot(1'b1, off, tgt[VA_W-1:1], 1'b1, 2'd0),
             two_slots ? bpu_ftb_slot(1'b1, off1, tgt1[VA_W-1:1], 1'b0, 2'd1)
                       : {BPU_FTB_SLOT_W{1'b0}});
  endfunction

  task automatic write_entry(input int slot, input logic [VA_W-1:0] pc,
                             input int way, input logic [BPU_FTB_W-1:0] data);
    @(negedge clk);
    i_wr_valid[slot] = 1'b1;
    i_wr_pc[slot]    = pc;
    i_wr_way[slot]   = way[0];
    i_wr_data[slot]  = data;
  endtask

  task automatic read_blk0(input logic [VA_W-1:0] pc);
    @(negedge clk);
    i_f2_pc = '0;
    i_f2_pc[0] = pc;
    i_f2_valid = 1'b1;
    @(negedge clk);          // 一拍后 F3 有效
  endtask

  initial begin
    i_btb_en = 1'b1; i_f2_valid = 1'b0; i_f2_pc = '0;
    i_wr_valid = '0; i_wr_pc = '0; i_wr_way = '0; i_wr_data = '0;
    i_inval = 1'b0;

    repeat (2) @(posedge clk);
    rst_n = 1'b1;

    // --- W1：way0 = PCA，含两个 taken 槽 ----------------------------------
    write_entry(0, PCA, 0, mk_entry(PCA, T1, 3'd2, T2, 3'd5, 1'b1));
    @(negedge clk);
    i_wr_valid = '0;
    @(negedge clk);

    // --- R1：命中 way0，两槽字段正确 --------------------------------------
    read_blk0(PCA);
    chk(o_f3_valid, "R1 f3_valid");
    chk(o_f3_way_hit[0] == 2'b01, "R1 way0 hit");
    chk(o_f3_slot_vld[0] == 2'b11, "R1 both slots valid");
    chk(o_f3_slot_off[0][0] == 3'd2, "R1 slot0 off");
    chk(o_f3_slot_off[0][1] == 3'd5, "R1 slot1 off");
    chk(o_f3_slot_target[0][0] == T1[VA_W-1:1], "R1 slot0 target");
    chk(o_f3_slot_target[0][1] == T2[VA_W-1:1], "R1 slot1 target");
    chk(o_f3_slot_cond[0][0] == 1'b1, "R1 slot0 cond");
    chk(o_f3_slot_btype[0][1] == 2'd1, "R1 slot1 btype");

    // --- R2：miss（同组不同 tag，且 way1 尚未写）--------------------------
    read_blk0(PCB);
    chk(o_f3_way_hit[0] == 2'b00, "R2 miss");
    chk(o_f3_slot_vld[0] == 2'b00, "R2 no slots on miss");
    chk(o_f3_lru_way[0] == 1'b1, "R2 LRU prefers way1 after way0 hit");

    // --- W2：way1 = PCB ---------------------------------------------------
    write_entry(0, PCB, 1, mk_entry(PCB, T1, 3'd1, '0, 3'd0, 1'b0));
    @(negedge clk);
    i_wr_valid = '0;
    @(negedge clk);
    read_blk0(PCB);
    chk(o_f3_way_hit[0] == 2'b10, "R3 way1 hit");
    chk(o_f3_slot_vld[0][0] == 1'b1, "R3 way1 slot0 valid");
    chk(o_f3_lru_way[0] == 1'b0, "R3 LRU prefers way0 after way1 hit");

    // --- R4：同组第三个 tag 仍 miss（4 KB 组内 2 路容量）------------------
    read_blk0(PCC);
    chk(o_f3_way_hit[0] == 2'b00, "R4 third tag misses in 2-way set");

    // --- R5：使能关闭 ⇒ 不做目标预测 --------------------------------------
    i_btb_en = 1'b0;
    read_blk0(PCA);
    chk(o_f3_slot_vld[0] == 2'b00, "R5 disabled -> no slot");
    i_btb_en = 1'b1;

    // --- R6：BTB_INV 512 拍扫掠后全部 miss --------------------------------
    @(negedge clk);
    i_inval = 1'b1;
    @(negedge clk);
    i_inval = 1'b0;
    chk(o_busy == 1'b1, "R6 inval busy");
    repeat (520) @(posedge clk);
    chk(o_busy == 1'b0, "R6 inval done");
    read_blk0(PCA);
    chk(o_f3_way_hit[0] == 2'b00, "R6 invalidated -> miss");

    $display("TB btb: checks=%0d errors=%0d", checks, errors);
    if (errors == 0) $display("PASS tb_openpif_btb");
    else             $display("FAILED tb_openpif_btb");
    $finish;
  end

endmodule
