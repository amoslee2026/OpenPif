// tb_amo.sv — openpif_amo 定向单元 TB
//
// 覆盖：9 个 RMW 操作 × .W/.D（含 32/64 bit 有符号与无符号 min/max、溢出回绕、
//       符号扩展）、swap/and/or/xor、reservation 的置位/8 B 粒度命中/尺寸不匹配/
//       不同粒度不命中/同粒度 store 清除/异粒度保持/显式清除、
//       同粒度 store 的**年龄门**（更老不清/更年轻清/同拍 set 边界）。
`timescale 1ns/1ps

module tb_amo;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_lsu_pkg::*;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  int pass_cnt = 0;
  int fail_cnt = 0;

  task automatic check(input bit cond, input string msg);
    if (cond) pass_cnt++;
    else begin fail_cnt++; $display("FAIL: %s", msg); end
  endtask

  amo_op_e     rmw_op = AMO_NONE;
  logic [1:0]  rmw_size = 2'd3;
  logic [63:0] rmw_old = '0;
  logic [63:0] rmw_operand = '0;
  logic [63:0] rmw_new;

  logic         resv_set_valid = 1'b0;
  logic [PA_W-1:0] resv_set_pa = '0;
  logic [1:0]   resv_set_size = 2'd3;
  logic         resv_chk_valid = 1'b0;
  logic [PA_W-1:0] resv_chk_pa = '0;
  logic [1:0]   resv_chk_size = 2'd3;
  logic         resv_hit;
  logic         resv_clear = 1'b0;
  logic         st_wr_valid = 1'b0;
  logic [PA_W-1:0] st_wr_pa = '0;
  logic [SEQ_W-1:0] resv_set_seq = '0;
  logic [SEQ_W-1:0] st_wr_seq    = '0;
  // 程序序序号发生器：每次"发射一条指令"递增（LR/SC/store 都用它）
  logic [SEQ_W-1:0] seq_ctr = 11'd16;
  logic         resv_valid;
  logic         resv_global;

  openpif_amo dut (
      .clk_i            (clk),
      .rst_n_i          (rst_n),
      .rmw_op_i         (rmw_op),
      .rmw_size_i       (rmw_size),
      .rmw_old_i        (rmw_old),
      .rmw_operand_i    (rmw_operand),
      .rmw_new_o        (rmw_new),
      .resv_set_valid_i (resv_set_valid),
      .resv_set_pa_i    (resv_set_pa),
      .resv_set_size_i  (resv_set_size),
      .resv_chk_valid_i (resv_chk_valid),
      .resv_chk_pa_i    (resv_chk_pa),
      .resv_chk_size_i  (resv_chk_size),
      .resv_hit_o       (resv_hit),
      .resv_clear_i     (resv_clear),
      .st_wr_valid_i    (st_wr_valid),
      .st_wr_pa_i       (st_wr_pa),
      .resv_set_global_i(1'b0),
      .resv_global_o     (resv_global),
      .resv_set_seq_i   (resv_set_seq),
      .st_wr_seq_i      (st_wr_seq),
      .resv_valid_o     (resv_valid)
  );

  task automatic do_set(input logic [PA_W-1:0] pa, input logic [1:0] sz);
    @(negedge clk);
    seq_ctr        = seq_ctr + 1'b1;
    resv_set_seq   = seq_ctr;
    resv_set_valid = 1'b1;
    resv_set_pa    = pa;
    resv_set_size  = sz;
    @(posedge clk);
    #0.1;
    resv_set_valid = 1'b0;
    @(negedge clk);
  endtask

  task automatic do_store_wr(input logic [PA_W-1:0] pa);
    @(negedge clk);
    seq_ctr    = seq_ctr + 1'b1;      // 默认"更年轻"的 store（会清位）
    st_wr_seq  = seq_ctr;
    st_wr_valid = 1'b1;
    st_wr_pa    = pa;
    @(posedge clk);
    #0.1;
    st_wr_valid = 1'b0;
    @(negedge clk);
  endtask

  // 指定 seq 的 store 实际写（年龄门用例用）；seq 由调用方按"程序序"给
  task automatic do_store_wr_at(input logic [PA_W-1:0] pa, input logic [SEQ_W-1:0] sq);
    @(negedge clk);
    st_wr_seq   = sq;
    st_wr_valid = 1'b1;
    st_wr_pa    = pa;
    @(posedge clk);
    #0.1;
    st_wr_valid = 1'b0;
    @(negedge clk);
  endtask

  task automatic do_clear();
    @(negedge clk);
    resv_clear = 1'b1;
    @(posedge clk);
    #0.1;
    resv_clear = 1'b0;
    @(negedge clk);
  endtask

  task automatic rmw(input amo_op_e op, input logic [1:0] sz,
                     input logic [63:0] old, input logic [63:0] oper);
    rmw_op      = op;
    rmw_size    = sz;
    rmw_old     = old;
    rmw_operand = oper;
    #1;
  endtask

  initial begin
    rst_n = 1'b0;
    repeat (2) @(negedge clk);
    rst_n = 1'b1;
    repeat (1) @(negedge clk);

    // ---- RMW .D 全操作 ----------------------------------------------------
    rmw(AMO_ADD,  2'd3, 64'h0000_0000_0000_0010, 64'h0000_0000_0000_0020);
    check(rmw_new == 64'h30, "AMO.ADD.D 0x10+0x20");
    rmw(AMO_ADD,  2'd3, 64'hFFFF_FFFF_FFFF_FFFF, 64'h1);
    check(rmw_new == 64'h0, "AMO.ADD.D wrap");
    rmw(AMO_SWAP, 2'd3, 64'h1111_2222_3333_4444, 64'hAAAA_BBBB_CCCC_DDDD);
    check(rmw_new == 64'hAAAA_BBBB_CCCC_DDDD, "AMO.SWAP.D");
    rmw(AMO_XOR,  2'd3, 64'hFF00_FF00_FF00_FF00, 64'h0F0F_0F0F_0F0F_0F0F);
    check(rmw_new == 64'hF00F_F00F_F00F_F00F, "AMO.XOR.D");
    rmw(AMO_AND,  2'd3, 64'hFF00_FF00_FF00_FF00, 64'h0F0F_0F0F_0F0F_0F0F);
    check(rmw_new == 64'h0F00_0F00_0F00_0F00, "AMO.AND.D");
    rmw(AMO_OR,   2'd3, 64'hFF00_FF00_FF00_FF00, 64'h0F0F_0F0F_0F0F_0F0F);
    check(rmw_new == 64'hFF0F_FF0F_FF0F_FF0F, "AMO.OR.D");
    rmw(AMO_MIN,  2'd3, 64'hFFFF_FFFF_FFFF_FFFF, 64'h1);           // -1 vs 1
    check(rmw_new == 64'hFFFF_FFFF_FFFF_FFFF, "AMO.MIN.D signed picks -1");
    rmw(AMO_MAX,  2'd3, 64'h8000_0000_0000_0000, 64'h7FFF_FFFF_FFFF_FFFF);
    check(rmw_new == 64'h7FFF_FFFF_FFFF_FFFF, "AMO.MAX.D signed picks +max");
    rmw(AMO_MINU, 2'd3, 64'hFFFF_FFFF_FFFF_FFFF, 64'h1);
    check(rmw_new == 64'h1, "AMO.MINU.D picks unsigned min");
    rmw(AMO_MAXU, 2'd3, 64'hFFFF_FFFF_FFFF_FFFF, 64'h1);
    check(rmw_new == 64'hFFFF_FFFF_FFFF_FFFF, "AMO.MAXU.D picks unsigned max");
    rmw(AMO_MINU, 2'd3, 64'h8000_0000_0000_0000, 64'h7FFF_FFFF_FFFF_FFFF);
    check(rmw_new == 64'h7FFF_FFFF_FFFF_FFFF, "AMO.MINU.D 0x7FFF.. < 0x8000..");
    rmw(AMO_MAX,  2'd3, 64'h0000_0000_0000_0005, 64'hFFFF_FFFF_FFFF_FFFF);
    check(rmw_new == 64'h5, "AMO.MAX.D 5 vs -1");

    // ---- RMW .W：32 bit 运算 + 符号扩展 -----------------------------------
    rmw(AMO_ADD,  2'd2, 64'hDEAD_BEEF_FFFF_FFFF, 64'h1);
    check(rmw_new == 64'h0000_0000_0000_0000, "AMO.ADD.W 0xFFFFFFFF+1 -> 0");
    rmw(AMO_ADD,  2'd2, 64'hDEAD_BEEF_7FFF_FFFF, 64'h1);
    check(rmw_new == 64'hFFFF_FFFF_8000_0000, "AMO.ADD.W overflow sign-extends");
    rmw(AMO_ADD,  2'd2, 64'h0000_0000_0000_0001, 64'h2);
    check(rmw_new == 64'h0000_0000_0000_0003, "AMO.ADD.W small");
    rmw(AMO_SWAP, 2'd2, 64'h1111_1111_2222_2222, 64'hAAAA_AAAA_BBBB_BBBB);
    check(rmw_new == 64'hFFFF_FFFF_BBBB_BBBB, "AMO.SWAP.W low32 sign-extends");
    rmw(AMO_SWAP, 2'd2, 64'h0, 64'h0000_0000_7FFF_FFFF);
    check(rmw_new == 64'h0000_0000_7FFF_FFFF, "AMO.SWAP.W positive");
    rmw(AMO_MIN,  2'd2, 64'h0000_0000_FFFF_FFFE, 64'h0000_0000_0000_0003);
    check(rmw_new == 64'hFFFF_FFFF_FFFF_FFFE, "AMO.MIN.W signed -2 < 3");
    rmw(AMO_MAX,  2'd2, 64'h0000_0000_FFFF_FFFE, 64'h0000_0000_0000_0003);
    check(rmw_new == 64'h0000_0000_0000_0003, "AMO.MAX.W signed max");
    rmw(AMO_MINU, 2'd2, 64'h0000_0000_FFFF_FFF0, 64'h0000_0000_0000_0003);
    check(rmw_new == 64'h0000_0000_0000_0003, "AMO.MINU.W unsigned min");
    rmw(AMO_MAXU, 2'd2, 64'h0000_0000_FFFF_FFF0, 64'h0000_0000_0000_0003);
    check(rmw_new == 64'hFFFF_FFFF_FFFF_FFF0, "AMO.MAXU.W max sign-extends");
    rmw(AMO_XOR,  2'd2, 64'hFFFF_FFFF_FFFF_FFFF, 64'h0000_0000_FFFF_FFFF);
    check(rmw_new == 64'h0000_0000_0000_0000, "AMO.XOR.W 32-bit only");

    // ---- I-156（ISA_IMAC check_amomaxu_w 域）：.W 的**有/无符号**判别力 -------
    //   32 bit 上唯一的分歧点是 bit31=1 的值：把它当无符号是"最大"、当有符号是
    //   "最负"。下面每对同址反例只要比较方向或符号性写错就必红。
    //   （`old`/`oper` 的高 32 bit 故意填非零垃圾，验证 .W 只看低 32 bit。）
    rmw(AMO_MAXU, 2'd2, 64'hA5A5_A5A5_A6A7_A4A5, 64'h0000_0000_4000_0000);
    check(rmw_new == 64'hFFFF_FFFF_A6A7_A4A5,
          "AMO.MAXU.W unsigned keeps 0xA6A7A4A5 (signed MAX would pick 0x40000000)");
    rmw(AMO_MAXU, 2'd2, 64'h0000_0000_4000_0000, 64'hA5A5_A5A5_A6A7_A4A5);
    check(rmw_new == 64'hFFFF_FFFF_A6A7_A4A5,
          "AMO.MAXU.W unsigned picks op 0xA6A7A4A5 (signed would keep 0x40000000)");
    rmw(AMO_MINU, 2'd2, 64'hA5A5_A5A5_A6A7_A4A5, 64'h0000_0000_4000_0000);
    check(rmw_new == 64'h0000_0000_4000_0000,
          "AMO.MINU.W unsigned picks 0x40000000 (signed MIN would keep 0xA6A7A4A5)");
    rmw(AMO_MINU, 2'd2, 64'h0000_0000_4000_0000, 64'hA5A5_A5A5_A6A7_A4A5);
    check(rmw_new == 64'h0000_0000_4000_0000,
          "AMO.MINU.W unsigned keeps 0x40000000 (signed would pick 0xA6A7A4A5)");
    // 对称的符号对照：MAX/MIN 写错成无符号也必红
    rmw(AMO_MAX,  2'd2, 64'hA5A5_A5A5_A6A7_A4A5, 64'h0000_0000_4000_0000);
    check(rmw_new == 64'h0000_0000_4000_0000,
          "AMO.MAX.W signed picks +0x40000000 (unsigned would keep 0xA6A7A4A5)");
    rmw(AMO_MIN,  2'd2, 64'hA5A5_A5A5_A6A7_A4A5, 64'h0000_0000_4000_0000);
    check(rmw_new == 64'hFFFF_FFFF_A6A7_A4A5,
          "AMO.MIN.W signed keeps 0xA6A7A4A5 = -2^31-ish (unsigned would pick 0x40000000)");
    // 官方 ISA_IMAC `check_amomaxu_w` 的现场值（同号，两种解释一致，作回归钉）
    rmw(AMO_MAXU, 2'd2, 64'h0000_0000_7391_BD71, 64'h0000_0000_48EC_BBF1);
    check(rmw_new == 64'h0000_0000_7391_BD71, "AMO.MAXU.W ISA_IMAC 现场 old=0x7391bd71 胜出");
    rmw(AMO_MINU, 2'd2, 64'h0000_0000_7391_BD71, 64'h0000_0000_48EC_BBF1);
    check(rmw_new == 64'h0000_0000_48EC_BBF1, "AMO.MINU.W ISA_IMAC 现场取 0x48ecbbf1");

    // ---- reservation ------------------------------------------------------
    check(!resv_valid, "reservation invalid after reset");
    check(!resv_hit, "no hit without reservation");

    do_set(PA_W'(40'h1000), 2'd3);
    check(resv_valid, "LR sets reservation");
    check(resv_hit == 1'b0, "hit needs resv_chk_valid");
    resv_chk_valid = 1'b1;
    resv_chk_pa    = PA_W'(40'h1000);
    resv_chk_size  = 2'd3;
    #1;
    check(resv_hit, "same address+size hits");
    // ---- LSU-05：保留是**字节集合**，不是宽度 ------------------------------
    // ① LR.D(8 B) 之后的同地址 SC.W(4 B) 是子集 ⇒ 命中
    resv_chk_pa   = PA_W'(40'h1000);
    resv_chk_size = 2'd2;
    #1;
    check(resv_hit, "lr.d 8B -> sc.w @+0 (4B subset) hits");
    // ② LR.D 之后的 sc.w @+4：仍在 8 B 粒度内且是子集 ⇒ 命中
    resv_chk_pa = PA_W'(40'h1004);
    #1;
    check(resv_hit, "lr.d 8B -> sc.w @+4 (4B subset) hits");
    // ③ sc.d @+4 越过粒度 ⇒ 不命中（且本身是非对齐原子访问）
    resv_chk_size = 2'd3;
    #1;
    check(!resv_hit, "lr.d 8B -> sc.d @+4 (crosses granule) misses");
    // ④ 不同 8 B 粒度 ⇒ 不命中
    resv_chk_pa = PA_W'(40'h1008);
    #1;
    check(!resv_hit, "different 8B granule misses");

    // ⑤ LR.W(4 B) 之后的同地址 SC.D(8 B) 不是子集 ⇒ 不命中（ISA 强制失败）
    do_set(PA_W'(40'h1000), 2'd2);
    resv_chk_valid = 1'b1;
    resv_chk_pa    = PA_W'(40'h1000);
    resv_chk_size  = 2'd3;
    #1;
    check(!resv_hit, "lr.w 4B -> sc.d @+0 (8B superset) misses");
    // ⑥ LR.W @+0 -> SC.W @+4：不同地址，字节集合不相交 ⇒ 不命中
    resv_chk_size = 2'd2;
    resv_chk_pa   = PA_W'(40'h1004);
    #1;
    check(!resv_hit, "lr.w @+0 -> sc.w @+4 (disjoint bytes) misses");
    // ⑦ LR.W @+4 -> SC.W @+4 ⇒ 命中；跨到 +8 之外的组合不命中
    do_set(PA_W'(40'h1004), 2'd2);
    resv_chk_pa   = PA_W'(40'h1004);
    resv_chk_size = 2'd2;
    #1;
    check(resv_hit, "lr.w @+4 -> sc.w @+4 hits");
    resv_chk_pa = PA_W'(40'h1008);
    #1;
    check(!resv_hit, "lr.w @+4 -> sc.w @+8 (other granule) misses");
    // 回到 LR.D @+0 的命中态，供后续 store 清除用例使用
    do_set(PA_W'(40'h1000), 2'd3);
    resv_chk_valid = 1'b1;
    resv_chk_pa    = PA_W'(40'h1000);
    resv_chk_size  = 2'd3;
    #1;
    check(resv_hit, "re-set LR.D hits before store-clear tests");

    // 不同粒度的 store 不清除
    do_store_wr(PA_W'(40'h1008));
    check(resv_valid, "store to other granule keeps reservation");
    check(resv_hit, "reservation still hits");
    // 同粒度的 store 清除
    do_store_wr(PA_W'(40'h1002));
    check(!resv_valid, "store to same granule clears reservation");
    check(!resv_hit, "hit deasserts after clear");

    // 重新置位后 flush 清除
    do_set(PA_W'(40'h2000), 2'd3);
    check(resv_valid, "re-set reservation");
    do_clear();
    check(!resv_valid, "explicit clear (SC/trap/sfence) invalidates");

    // 再次置位后同拍 set/clear 竞争：clear 优先（复位路径之外）
    do_set(PA_W'(40'h3000), 2'd2);
    check(resv_valid, "set with size W");
    resv_chk_valid = 1'b1;
    resv_chk_pa    = PA_W'(40'h3000);
    resv_chk_size  = 2'd2;
    #1;
    check(resv_hit, "size W reservation hits size W");

    // =================================================================
    // I-83 保留位的**年龄门**：只有比 LR 更年轻的 store 才能清掉它的保留
    //   RISC-V：`sd(老) ; lr.d ; sc.d` 合法 ⇒ 更老 store 的 drain 晚到（提交后才写）
    //   不得把年轻 LR 的保留清掉（否则 SC 必失败，m2_amo L1 序列即此）。
    // =================================================================
    begin : t_age
      logic [SEQ_W-1:0] lr_seq;
      // ① 更老 store（同 8 B 粒度）不得清位
      do_set(PA_W'(40'h4000), 2'd3);
      lr_seq = resv_set_seq;
      check(resv_valid, "T-age LR sets reservation");
      do_store_wr_at(PA_W'(40'h4000), lr_seq - 11'd1);   // 更老（seq 差 1）
      check(resv_valid, "T-age older store (same granule) must NOT clear");
      resv_chk_valid = 1'b1;
      resv_chk_pa    = PA_W'(40'h4000);
      resv_chk_size  = 2'd3;
      #1;
      check(resv_hit, "T-age SC would still succeed after an older store");
      // ② 更年轻的 store（同地址）必须清位
      do_store_wr_at(PA_W'(40'h4000), lr_seq + 11'd1);
      check(!resv_valid, "T-age younger store (same granule) clears");
      check(!resv_hit, "T-age hit deasserts");
      // ③ 更年轻但不同粒度：不清
      do_set(PA_W'(40'h5000), 2'd3);
      lr_seq = resv_set_seq;
      do_store_wr_at(PA_W'(40'h5008), lr_seq + 11'd1);
      check(resv_valid, "T-age younger store to another granule keeps the reservation");
      // ④ 边界：同拍 set + 更老 store 写 → 新保留必须存活
      @(negedge clk);
      seq_ctr        = seq_ctr + 1'b1;
      resv_set_seq   = seq_ctr;
      resv_set_valid = 1'b1;
      resv_set_pa    = PA_W'(40'h6000);
      resv_set_size  = 2'd3;
      st_wr_seq      = lr_seq;          // 比新 LR 更老的 store
      st_wr_valid    = 1'b1;
      st_wr_pa       = PA_W'(40'h6000);
      @(posedge clk);
      #0.1;
      resv_set_valid = 1'b0;
      st_wr_valid    = 1'b0;
      repeat (2) @(negedge clk);
      check(resv_valid, "T-age same-cycle set + older store keeps the new reservation");
    end

    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    $finish;
  end

  initial begin
    #200000;
    $display("TIMEOUT");
    $finish;
  end

endmodule
