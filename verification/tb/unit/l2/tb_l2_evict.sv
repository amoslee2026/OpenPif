// tb_l2_evict.sv — openpif_l2_evict 单元 TB（每组环形 age 的 FIFO 语义）
//
// 覆盖（M-10「4-bit 环形 age 失效」）
//   1) 空组优先选最低无效路；
//   2) 16 路填满后 victim 顺序必须是插入顺序（FIFO），且新行 age 单调递增；
//   3) 跨 31→0 回绕后仍然 FIFO（纯 4 bit age 在这两种情况下都会退化成
//      「一直换最新那一行」）；
//   4) dirty 位随 victim 一起给出，I 路的残留 age 不参与排序。
`timescale 1ns/1ps

module tb_l2_evict;

  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;

  logic [L2_WAYS-1:0][7:0] states;
  logic [L2_WAY_W-1:0]     victim_way;
  logic                    victim_dirty;
  logic [1:0]              victim_state;
  logic [4:0]              next_age;
  logic                    has_invalid;

  int pass = 0;
  int fail = 0;

  openpif_l2_evict u_dut (
      .states_i       (states),
      .victim_way_o   (victim_way),
      .victim_dirty_o (victim_dirty),
      .victim_state_o (victim_state),
      .next_age_o     (next_age),
      .has_invalid_o  (has_invalid)
  );

  task automatic chk(input bit cond, input string msg);
    if (cond) pass++;
    else begin
      fail++;
      $display("FAIL: %s", msg);
    end
  endtask

  function automatic logic [7:0] st_word(input logic [4:0] age,
                                         input logic       dirty,
                                         input logic [1:0] st);
    st_word = {age, dirty, st};
  endfunction

  // 把 victim 路填成有效行（E 态），age 用 DUT 给出的 next_age
  task automatic fill_victim(output int way);
    #1;
    way = int'(victim_way);
    states[way] = st_word(next_age, 1'b0, L2_ST_E);
  endtask

  initial begin
    // ---- 1. 全 I：victim = 最低路号，age 从 1 开始 ----------------------
    for (int w = 0; w < L2_WAYS; w++) states[w] = st_word(5'd0, 1'b0, L2_ST_I);
    #1;
    chk(has_invalid === 1'b1, "all-invalid set reports invalid way");
    chk(victim_way == 4'd0, "first victim is way0");
    chk(next_age == 5'd1, "first age is 1");

    // ---- 2. 顺序填满 16 路：victim 顺序 = 0..15 -------------------------
    for (int i = 0; i < L2_WAYS; i++) begin
      int w;
      fill_victim(w);
      chk(w == i, $sformatf("fill %0d picks way%0d", i, w));
    end
    #1;
    chk(has_invalid === 1'b0, "no invalid way after 16 fills");

    // ---- 3. 满组后 FIFO：victim 依次 0,1,2,... 且跨 31→0 回绕 ----------
    for (int i = 0; i < 40; i++) begin
      int          w;
      logic [4:0]  old_age;
      #1;
      w = int'(victim_way);
      chk(w == (i % L2_WAYS),
          $sformatf("evict #%0d picks way%0d (expect %0d)", i, w, i % L2_WAYS));
      old_age = states[w][7:3];
      fill_victim(w);
      // 新 age 必须比被替换的 age 更新（模 32 的 1..15 步内）
      begin
        logic [4:0] d;
        d = next_age - old_age;
        // 新 age 与被替换行相差 1..16（16 路、模 32；16 表示恰好落后半圈）
        chk((d != 5'd0) && (d <= 5'd16),
            $sformatf("evict #%0d age advances by %0d", i, d));
      end
    end

    // ---- 4. dirty 跟随 victim；I 路残留 age 不参与排序 ------------------
    begin
      int          w;
      // 重新填满一组，保证 victim 顺序从 way0 开始
      for (int w2 = 0; w2 < L2_WAYS; w2++) states[w2] = st_word(5'd0, 1'b0, L2_ST_I);
      for (int i = 0; i < L2_WAYS; i++) begin
        int ww;
        fill_victim(ww);
      end
      #1;
      // way0 是插入最早的一路：标脏后必须仍是 victim，且 dirty 位跟随
      states[0][2] = 1'b1;
      for (int k = 0; k < L2_WAYS; k++) begin
        if (states[k][1:0] == L2_ST_I) states[k][7:3] = 5'd31;
      end
      #1;
      w = int'(victim_way);
      chk(w == 0, $sformatf("oldest way selected after dirty mark (%0d)", w));
      chk(victim_dirty === 1'b1, "victim_dirty follows victim way");
      chk(victim_state == L2_ST_E, "victim_state follows victim way");
      // 无效路优先：把 way5 置 I，victim 必须立刻变成 way5（忽略残留 age）
      states[5] = st_word(5'd31, 1'b0, L2_ST_I);
      #1;
      chk(victim_way == 4'd5, "invalid way wins over age");
      chk(has_invalid === 1'b1, "invalid reported");
    end

    $display("PASS %0d, FAIL %0d", pass, fail);
    $finish;
  end

endmodule
