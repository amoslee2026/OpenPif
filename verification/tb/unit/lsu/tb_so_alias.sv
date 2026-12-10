// tb_so_alias.sv — D-1 别名检查器的 directed TB（`openpif_so_alias`，纯组合）
//
// 覆盖（每条都带**判别力**：期望值由独立算式在 TB 里算，不复制 DUT 的表达式）
//   T1  同 8 B 块内重叠 ⇒ 挡
//   T2  完全不重叠 ⇒ 放行
//   T3  边界相接（store [8,11] / load [12,15]）⇒ 放行；[8,11]/[11,14] ⇒ 挡
//   T4  **恰好不跨页**：off+nbytes == 4096（off=4088,nb=8）⇒ 参与偏移比较（xpage=0）
//   T5  **跨 4 KiB store**（off=4092,nb=8 ⇒ 4092+8=4100 > 4096）：SQ 侧会把它
//       `ead_valid=0` + `ead_xpage=1`；本用例喂这两种组合，断言：
//         a) xpage=1 ⇒ 对**任何**更年轻的读者 block=1（页首偏移 0 也一样）
//         b) 若把 xpage 错误清零（变异体）⇒ block=0 ⇒ **用例变红**（T5b 显式跑变异体
//            并断言"变异体必须是 0"，从而证明 T5a 的 1 不是永真）
//   T6  更年轻的 store（seq 更大）⇒ 不挡
//   T7  MODE=1（8 B 块粒度）必须**不遗漏**：MODE=1 判 0 ⇒ MODE=0 必判 0（随机 2000 组）
//   T8..T13 I-463 四类对抗用例（同址 / 部分重叠前后向 / 宽度不等 / 跨 4 KiB 页）
//        —— 每类都配"必须放行"的对照，卡住"多挡/少挡"两个方向
//   T14 **load 跨 4 KiB**（页内偏移绕回）：单段比较会漏判下一页页首的 store
//   T15 pair load（`th.lwd` 16 B）：宽度必须按 16 传，否则上半 8 B 的别名漏判
//
// 时钟/复位：纯组合，无时钟；`#1` 后采样。

`timescale 1ns/1ps

module tb_so_alias
  import openpif_params_pkg::*;
  import openpif_lsu_pkg::*;
();

  localparam int ENT = SQ_ENTRIES;

  logic [ENT-1:0]            ead_valid;
  logic [ENT-1:0][11:0]      ead_off;
  logic [ENT-1:0][4:0]       ead_nbytes;
  logic [ENT-1:0][SEQ_W-1:0] ead_seq;
  logic [ENT-1:0]            ead_xpage;
  logic                      ld_v;
  logic [SEQ_W-1:0]          ld_seq;
  logic [11:0]               ld_off;
  logic [4:0]                ld_nbytes;
  logic                      blk_m0, blk_m1;

  openpif_so_alias #(.MODE(1'b0)) u_m0 (
      .ead_valid_i(ead_valid), .ead_off_i(ead_off), .ead_nbytes_i(ead_nbytes),
      .ead_seq_i(ead_seq), .ead_xpage_i(ead_xpage),
      .ld_v_i(ld_v), .ld_seq_i(ld_seq), .ld_off_i(ld_off), .ld_nbytes_i(ld_nbytes),
      .block_o(blk_m0)
  );
  openpif_so_alias #(.MODE(1'b1)) u_m1 (
      .ead_valid_i(ead_valid), .ead_off_i(ead_off), .ead_nbytes_i(ead_nbytes),
      .ead_seq_i(ead_seq), .ead_xpage_i(ead_xpage),
      .ld_v_i(ld_v), .ld_seq_i(ld_seq), .ld_off_i(ld_off), .ld_nbytes_i(ld_nbytes),
      .block_o(blk_m1)
  );

  int n_pass = 0, n_fail = 0;

  task automatic chk(input bit ok, input string msg);
    if (ok) begin n_pass = n_pass + 1; end
    else begin n_fail = n_fail + 1; $display("FAIL: %s", msg); end
  endtask

  // 清空视图
  task automatic clr();
    ead_valid = '0; ead_off = '0; ead_nbytes = '0; ead_seq = '0; ead_xpage = '0;
    ld_v = 1'b0; ld_seq = '0; ld_off = '0; ld_nbytes = '0;
  endtask

  // 放一项（idx 固定 0；其余全 0）并给一条 load
  task automatic set1(input logic [11:0] s_off, input logic [4:0] s_nb,
                      input logic [SEQ_W-1:0] s_seq, input bit s_xp,
                      input logic [11:0] l_off, input logic [4:0] l_nb,
                      input logic [SEQ_W-1:0] l_seq);
    clr();
    ead_valid[0] = ~s_xp;              // 跨页项由 SQ 置 valid=0（T5 的契约）
    ead_xpage[0] = s_xp;
    ead_off[0]   = s_off;
    ead_nbytes[0]= s_nb;
    ead_seq[0]   = s_seq;
    ld_v = 1'b1; ld_off = l_off; ld_nbytes = l_nb; ld_seq = l_seq;
    #1;
  endtask

  initial begin
    // ---------------- T1 同 8 B 块重叠 ----------------
    set1(12'd16, 5'd8, 16'd100, 1'b0, 12'd20, 4'd4, 16'd200);
    chk(blk_m0, "T1a store[16,23] vs load[20,23] 必须挡");

    // ---------------- T2 不重叠 ----------------
    set1(12'd16, 5'd8, 16'd100, 1'b0, 12'd64, 4'd8, 16'd200);
    chk(!blk_m0, "T2 store[16,23] vs load[64,71] 必须放行");

    // ---------------- T3 边界 ----------------
    set1(12'd8, 5'd4, 16'd100, 1'b0, 12'd12, 4'd4, 16'd200);
    chk(!blk_m0, "T3a store[8,11] vs load[12,15] 相接不重叠 ⇒ 放行");
    set1(12'd8, 5'd4, 16'd100, 1'b0, 12'd11, 4'd4, 16'd200);
    chk(blk_m0, "T3b store[8,11] vs load[11,14] 重叠 1 字节 ⇒ 挡");

    // ---------------- T4 恰好不跨页（off+nbytes == 4096）----------------
    set1(12'd4088, 5'd8, 16'd100, 1'b0, 12'd4092, 4'd4, 16'd200);
    chk(blk_m0, "T4a 不跨页 store[4088,4095] vs load[4092,4095] ⇒ 参与偏移比较、挡");
    set1(12'd4088, 5'd8, 16'd100, 1'b0, 12'd8, 4'd8, 16'd200);
    chk(!blk_m0, "T4b 不跨页 store[4088,4095] vs load[8,15] ⇒ 放行（不误挡）");

    // ---------------- T5 跨 4 KiB store ----------------
    // 变异体 A：xpage 正确置 1 ⇒ 页首偏移 0 的读者也必须被挡
    set1(12'd4092, 5'd8, 16'd100, 1'b1, 12'd0, 4'd8, 16'd200);
    chk(blk_m0, "T5a 跨页 store(off=4092,nb=8) ⇒ 下一页页首 load(off=0) 必须挡");
    // 变异体 B：把该 store 当成**不跨页**（nb 4，off 4092 ⇒ 恰好到页尾），xpage=0、valid=1
    //   ⇒ 对下一页页首的读者必须放行。证明 T5a 的 1 来自"跨页知识"，不是永真。
    //   （新版 `range_hit` 即使 EAD 视图漏了 xpage，也会用"页内两段"兜住跨页 store；
    //    这条变异体把跨页事实本身去掉，两条冗余防线都不成立 ⇒ 必须 0。）
    set1(12'd4092, 5'd4, 16'd100, 1'b0, 12'd0, 4'd8, 16'd200);
    chk(!blk_m0, "T5b 变异体（store 当不跨页 nb=4）⇒ 放行 ⇒ T5a 的 1 有判别力");

    // ---------------- T6 更年轻的 store ----------------
    set1(12'd16, 5'd8, 16'd300, 1'b0, 12'd20, 4'd4, 16'd200);
    chk(!blk_m0, "T6 更年轻的 store 不挡");

    // =========================================================================
    // I-463 四类对抗用例（每类都配"必须放行"的对照，卡住"多挡/少挡"两个方向）
    // =========================================================================
    // ---------------- T8 同地址、等宽 ----------------
    set1(12'd16, 5'd8, 16'd100, 1'b0, 12'd16, 4'd8, 16'd200);
    chk(blk_m0 && blk_m1, "T8a 同地址同宽 store[16,23] vs load[16,23] ⇒ 挡");
    set1(12'd16, 5'd8, 16'd100, 1'b0, 12'd16, 4'd8, 16'd100);   // 同一 seq ⇒ 不是"更老"
    chk(!blk_m0, "T8b 同地址但同 seq（自己）⇒ 不挡（不得自锁）");

    // ---------------- T9 部分重叠·后向（store 落在 load 之内）----------------
    set1(12'd16, 5'd4, 16'd100, 1'b0, 12'd12, 4'd8, 16'd200);
    chk(blk_m0 && blk_m1, "T9a store[16,19] ⊂ load[12,19] ⇒ 挡（后向部分重叠）");
    set1(12'd16, 5'd4, 16'd100, 1'b0, 12'd20, 4'd8, 16'd200);
    chk(!blk_m0, "T9b store[16,19] vs load[20,27] 相接 ⇒ 放行");

    // ---------------- T10 宽度不等 a：store 1 B 覆盖 load 4 B 的一个字节 ------
    set1(12'd16, 5'd1, 16'd100, 1'b0, 12'd16, 4'd4, 16'd200);
    chk(blk_m0 && blk_m1, "T10a store 1B[16] vs load 4B[16,19] ⇒ 挡（单字节覆盖）");
    set1(12'd16, 5'd1, 16'd100, 1'b0, 12'd17, 4'd4, 16'd200);
    chk(!blk_m0, "T10b store 1B[16] vs load 4B[17,20] ⇒ 放行（差 1 字节）");

    // ---------------- T11 宽度不等 b：store 8 B 覆盖 load 2 B ----------------
    set1(12'd16, 5'd8, 16'd100, 1'b0, 12'd20, 4'd2, 16'd200);
    chk(blk_m0 && blk_m1, "T11a store 8B[16,23] vs load 2B[20,21] ⇒ 挡");
    set1(12'd16, 5'd8, 16'd100, 1'b0, 12'd24, 4'd2, 16'd200);
    chk(!blk_m0, "T11b store 8B[16,23] vs load 2B[24,25] ⇒ 放行");

    // ---------------- T12 跨 4 KiB 页：边界两侧 + 非对齐 ----------------
    // (a) 跨页 store（off=4090,nb=8 ⇒ 4098 > 4096）⇒ xpage ⇒ 下一页读者一律挡
    set1(12'd4090, 5'd8, 16'd100, 1'b1, 12'd0, 4'd8, 16'd200);
    chk(blk_m0 && blk_m1, "T12a 跨页 store(4090,nb=8) ⇒ 下一页 off=0 读者必须挡");
    // (b) 恰好不跨页（off=4088,nb=8 ⇒ 4096 == 4096）⇒ 走偏移比较（两侧各一条）
    set1(12'd4088, 5'd8, 16'd100, 1'b0, 12'd4092, 4'd4, 16'd200);
    chk(blk_m0 && blk_m1, "T12b 恰好不跨页 ⇒ 页内重叠必须挡");
    set1(12'd4088, 5'd8, 16'd100, 1'b0, 12'd0, 4'd4, 16'd200);
    chk(!blk_m0, "T12c 恰好不跨页 ⇒ 下一页 off=0 读者必须放行（不误挡）");
    // (d) 非对齐且跨页（off=4093,nb=4 ⇒ 4097 > 4096）⇒ xpage ⇒ 挡
    set1(12'd4093, 5'd4, 16'd100, 1'b1, 12'd0, 4'd1, 16'd200);
    chk(blk_m0 && blk_m1, "T12d 非对齐跨页 store(4093,nb=4) ⇒ 下一页 1B 读者必须挡");

    // ---------------- T13 页内非对齐、不跨页 ----------------
    set1(12'd4093, 5'd2, 16'd100, 1'b0, 12'd4094, 4'd2, 16'd200);
    chk(blk_m0 && blk_m1, "T13a store[4093,4094] vs load[4094,4095] 非对齐重叠 ⇒ 挡");
    set1(12'd4093, 5'd2, 16'd100, 1'b0, 12'd4095, 4'd1, 16'd200);
    chk(!blk_m0, "T13b store[4093,4094] vs load[4095] ⇒ 放行（页尾 1 字节相邻）");

    // ---------------- T14 **load 跨 4 KiB**（低 12 位绕回页首）----------------
    // 单段比较会漏判"落在下一页页首"的更老 store ⇒ 必须按两段比。
    set1(12'd0, 5'd8, 16'd100, 1'b0, 12'd4092, 5'd8, 16'd200);
    chk(blk_m0 && blk_m1, "T14a store[0,7] vs load 8B@4092（跨页绕回页首）⇒ 挡");
    set1(12'd4088, 5'd8, 16'd100, 1'b0, 12'd4092, 5'd8, 16'd200);
    chk(blk_m0 && blk_m1, "T14b store[4088,4095] vs load 8B@4092 ⇒ 挡（页尾段）");
    set1(12'd1024, 5'd8, 16'd100, 1'b0, 12'd4092, 5'd8, 16'd200);
    chk(!blk_m0, "T14c store[1024,1031] vs load 8B@4092 ⇒ 放行（两段都不相交）");
    set1(12'd0, 5'd1, 16'd100, 1'b0, 12'd4093, 5'd4, 16'd200);
    chk(blk_m0 && blk_m1, "T14d store 1B[0] vs 非对齐跨页 load 4B@4093 ⇒ 挡");

    // ---------------- T15 pair load（th.lwd）16 B ----------------
    set1(12'd8, 5'd8, 16'd100, 1'b0, 12'd0, 5'd16, 16'd200);
    chk(blk_m0 && blk_m1, "T15a store[8,15] vs pair load 16B@0 ⇒ 挡（上半 8B 别名）");
    set1(12'd16, 5'd8, 16'd100, 1'b0, 12'd0, 5'd16, 16'd200);
    chk(!blk_m0, "T15b store[16,23] vs pair load 16B@0 ⇒ 放行（刚好不重叠）");

    // ---------------- T7 MODE=1 不遗漏 MODE=0 的命中 ----------------
    for (int k = 0; k < 2000; k++) begin
      clr();
      for (int e = 0; e < 4; e++) begin
        ead_valid[e]  = 1'b1;
        ead_off[e]    = 12'($urandom);
        ead_nbytes[e] = 5'(1 + ($urandom % 16));
        ead_seq[e]    = 16'($urandom);
      end
      ld_v = 1'b1; ld_off = 12'($urandom); ld_nbytes = 4'(1 + ($urandom % 8));
      ld_seq = 16'($urandom);
      #1;
      // MODE=1 判"不挡" ⇒ MODE=0 必须也不挡（否则块粒度漏判）
      if (!blk_m1) chk(!blk_m0, "T7 MODE=1 放行但 MODE=0 命中（块粒度漏判）");
      else n_pass = n_pass + 1;
    end

    $display("PASS %0d, FAIL %0d", n_pass, n_fail);
    if (n_fail != 0) $fatal(1, "tb_so_alias: failures");
    $finish;
  end

endmodule
