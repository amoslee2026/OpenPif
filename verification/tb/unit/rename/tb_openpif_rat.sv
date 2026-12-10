// tb_openpif_rat.sv — RAT 单元 TB：初始化、源读、目的写、checkpoint 快照/恢复、am_rat 重建
`timescale 1ns/1ps
module tb_openpif_rat;
  import openpif_params_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic [CORE_WIDTH-1:0][1:0][4:0] src_int_arch;
  logic [CORE_WIDTH-1:0][2:0][4:0] src_fp_arch;      // fp 第 3 源 = FMA 的 rs3
  logic [CORE_WIDTH-1:0][1:0][8:0] src_int_preg;
  logic [CORE_WIDTH-1:0][2:0][8:0] src_fp_preg;
  logic [CORE_WIDTH-1:0]           dst_int_en, dst_fp_en;
  logic [CORE_WIDTH-1:0][4:0]      dst_int_arch, dst_fp_arch;
  logic [CORE_WIDTH-1:0][8:0]      dst_int_preg, dst_fp_preg;
  logic [31:0][8:0]     rat_int_all, rat_fp_all, am_int_map, am_fp_map;
  logic                 ck_alloc_en, ck_rel_en, ck_restore_en, ck_clear_all, ck_free;
  logic [1:0]           ck_alloc_id, ck_rel_id, ck_restore_id;
  logic [CORE_WIDTH-1:0]           ck_alloc_mask;
  logic [3:0]           ck_valid;
  logic [9:0]           fl_int_head, fl_int_head_o;
  logic [8:0]           fl_fp_head, fl_fp_head_o;
  logic [2:0]           ck_alloc_int_num, ck_alloc_fp_num;
  logic                 fl_restore;
  // am_rat 的 int 写口 = 2*CORE_WIDTH（每 lane 主目的 + 第二目的），fp 写口 = CORE_WIDTH
  logic [2*CORE_WIDTH-1:0]         am_int_en;
  logic [2*CORE_WIDTH-1:0][4:0]    am_int_arch;
  logic [2*CORE_WIDTH-1:0][8:0]    am_int_preg;
  logic [CORE_WIDTH-1:0]           am_fp_en;
  logic [CORE_WIDTH-1:0][4:0]      am_fp_arch;
  logic [CORE_WIDTH-1:0][8:0]      am_fp_preg;
  logic                 rebuild_en, rebuild_busy, init_busy;

  openpif_rat dut (
      .clk_i (clk), .rst_n (rst_n),
      .src_int_arch_i (src_int_arch), .src_int_preg_o (src_int_preg),
      .src_fp_arch_i (src_fp_arch),   .src_fp_preg_o (src_fp_preg),
      .dst_int_en_i (dst_int_en), .dst_int_arch_i (dst_int_arch), .dst_int_preg_i (dst_int_preg),
      .dst_fp_en_i (dst_fp_en),   .dst_fp_arch_i (dst_fp_arch),   .dst_fp_preg_i (dst_fp_preg),
      .rat_int_all_o (rat_int_all), .rat_fp_all_o (rat_fp_all),
      .ck_alloc_en_i (ck_alloc_en), .ck_alloc_id_i (ck_alloc_id),
      .ck_alloc_lane_mask_i (ck_alloc_mask),
      .ck_alloc_int_num_i (ck_alloc_int_num), .ck_alloc_fp_num_i (ck_alloc_fp_num),
      .ck_rel_en_i (ck_rel_en), .ck_rel_id_i (ck_rel_id),
      .ck_restore_en_i (ck_restore_en), .ck_restore_id_i (ck_restore_id),
      .ck_clear_all_i (ck_clear_all), .ck_valid_o (ck_valid), .ck_free_o (ck_free),
      .fl_int_head_i (fl_int_head),
      .fl_fp_head_i (fl_fp_head),
      .fl_int_head_o (fl_int_head_o), .fl_fp_head_o (fl_fp_head_o), .fl_restore_o (fl_restore),
      .am_int_en_i (am_int_en), .am_int_arch_i (am_int_arch), .am_int_preg_i (am_int_preg),
      .am_fp_en_i (am_fp_en),   .am_fp_arch_i (am_fp_arch),   .am_fp_preg_i (am_fp_preg),
      .am_int_map_o (am_int_map), .am_fp_map_o (am_fp_map),
      .rebuild_en_i (rebuild_en), .rebuild_busy_o (rebuild_busy), .init_busy_o (init_busy)
  );

  task automatic clear_all_inputs();
    src_int_arch = '0; src_fp_arch = '0;
    dst_int_en = '0; dst_fp_en = '0;
    dst_int_arch = '0; dst_fp_arch = '0; dst_int_preg = '0; dst_fp_preg = '0;
    ck_alloc_en = 1'b0; ck_rel_en = 1'b0; ck_restore_en = 1'b0; ck_clear_all = 1'b0;
    ck_alloc_id = '0; ck_rel_id = '0; ck_restore_id = '0; ck_alloc_mask = '0;
    ck_alloc_int_num = '0; ck_alloc_fp_num = '0;
    am_int_en = '0; am_fp_en = '0; am_int_arch = '0; am_fp_arch = '0;
    am_int_preg = '0; am_fp_preg = '0; rebuild_en = 1'b0;
  endtask

  initial begin
    clear_all_inputs();
    fl_int_head = 10'd0;
    fl_fp_head = 9'd0;

    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    chk(init_busy === 1'b1, "init busy after reset release");
    @(negedge clk);
    @(negedge clk);
    #0.1;
    chk(init_busy === 1'b0, "init done after 2 cycles");

    // ---- 恒等映射 ----------------------------------------------------
    src_int_arch[0][0] = 5'd5;
    src_int_arch[2][1] = 5'd31;
    src_fp_arch[3][0]  = 5'd7;
    #0.1;
    chk(src_int_preg[0][0] === 9'd5, "x5 -> p5 at reset");
    chk(src_int_preg[2][1] === 9'd31, "x31 -> p31 at reset");
    chk(src_fp_preg[3][0] === 9'd7, "f7 -> p7 at reset");
    chk(rat_int_all[5] === 9'd5, "all tap x5");

    // ---- 目的写 ------------------------------------------------------
    @(negedge clk);
    dst_int_en[0] = 1'b1; dst_int_arch[0] = 5'd5; dst_int_preg[0] = 9'd100;
    dst_fp_en[1] = 1'b1;  dst_fp_arch[1] = 5'd7;  dst_fp_preg[1] = 9'd140;
    @(negedge clk); #0.1;
    chk(src_int_preg[0][0] === 9'd100, "x5 renamed to p100");
    chk(src_fp_preg[3][0] === 9'd140, "f7 renamed to p140");
    chk(rat_int_all[5] === 9'd100, "all tap sees new mapping");

    // ---- checkpoint 快照（含 lane0 写）与恢复 ------------------------
    @(negedge clk);
    dst_int_en = '0; dst_fp_en = '0;
    ck_alloc_en = 1'b1; ck_alloc_id = 2'd0; ck_alloc_mask = 6'b000001;
    dst_int_en[0] = 1'b1; dst_int_arch[0] = 5'd6; dst_int_preg[0] = 9'd101;
    @(negedge clk); #0.1;
    chk(ck_valid[0] === 1'b1, "checkpoint 0 valid");
    chk(ck_free === 1'b1, "checkpoints still free");
    chk(src_int_preg[0][0] === 9'd100, "x6 snapshot taken with lane write");
    clear_all_inputs();

    // 改 RAT 后再恢复
    @(negedge clk);
    dst_int_en[0] = 1'b1; dst_int_arch[0] = 5'd6; dst_int_preg[0] = 9'd222;
    @(negedge clk); #0.1;
    src_int_arch[0][0] = 5'd6;
    #0.1;
    chk(src_int_preg[0][0] === 9'd222, "x6 overwritten to p222");
    clear_all_inputs();
    src_int_arch[0][0] = 5'd6;

    @(negedge clk);
    ck_restore_en = 1'b1; ck_restore_id = 2'd0;
    @(negedge clk); #0.1;
    chk(src_int_preg[0][0] === 9'd101, "restore brings back x6 -> p101 from checkpoint");
    chk(ck_valid[0] === 1'b0, "restored checkpoint released");
    chk(fl_restore === 1'b1, "fl_restore asserted with restore");
    clear_all_inputs();
    @(negedge clk); #0.1;
    chk(fl_restore === 1'b0, "fl_restore is a 1-cycle pulse");

    // ---- checkpoint 释放与全清 --------------------------------------
    @(negedge clk);
    ck_alloc_en = 1'b1; ck_alloc_id = 2'd1;
    @(negedge clk);
    ck_alloc_id = 2'd2;
    @(negedge clk); #0.1;
    chk(ck_valid[1] === 1'b1 && ck_valid[2] === 1'b1, "two checkpoints live");
    ck_alloc_en = 1'b0;
    @(negedge clk);
    ck_rel_en = 1'b1; ck_rel_id = 2'd1;
    @(negedge clk); #0.1;
    chk(ck_valid[1] === 1'b0 && ck_valid[2] === 1'b1, "release frees only that id");
    clear_all_inputs();
    @(negedge clk);
    ck_clear_all = 1'b1;
    @(negedge clk); #0.1;
    chk(ck_valid === 4'd0, "clear_all drops every checkpoint");
    clear_all_inputs();

    // ---- am_rat 与重建 ----------------------------------------------
    @(negedge clk);
    am_int_en[0] = 1'b1; am_int_arch[0] = 5'd9; am_int_preg[0] = 9'd150;
    @(negedge clk); #0.1;
    chk(am_int_map[9] === 9'd150, "am_rat x9 -> p150");
    rebuild_en = 1'b1;
    @(negedge clk); #0.1;
    rebuild_en = 1'b0;
    src_int_arch[0][0] = 5'd9;
    src_int_arch[1][0] = 5'd5;
    #0.1;
    chk(src_int_preg[0][0] === 9'd150, "rebuild copies am_rat into spec RAT");
    chk(src_int_preg[1][0] === 9'd5, "unmodified arch untouched by rebuild");
    chk(rebuild_busy === 1'b1, "rebuild busy for 1 cycle");
    @(negedge clk); #0.1;
    chk(rebuild_busy === 1'b0, "rebuild done");


    // ---- checkpoint 的 freelist 头快照：必须含同拍分配弹出 ----------------
    // head=100（int，扩展游标）、fp head=40；本组 lane ≤ 分支 lane 弹出 2 int + 1 fp
    begin : snap_pops
      logic [9:0] saved_int;
      logic [8:0] saved_fp;
      @(negedge clk);
      fl_int_head = 10'd100;
      fl_fp_head  = 9'd40;
      ck_alloc_en = 1'b1; ck_alloc_id = 2'd3;
      ck_alloc_mask = 6'b000111;
      ck_alloc_int_num = 3'd2;
      ck_alloc_fp_num  = 3'd1;
      @(negedge clk); #0.1;
      chk(ck_valid[3] === 1'b1, "snapshot: checkpoint 3 allocated");
      clear_all_inputs();
      // head 前进到 130（更年轻的分配），恢复必须回到 102（100 + 同拍 2 次弹出）
      fl_int_head = 10'd130;
      fl_fp_head  = 9'd55;
      @(negedge clk);
      ck_restore_en = 1'b1; ck_restore_id = 2'd3;
      @(negedge clk); #0.1;
      chk(fl_restore === 1'b1, "snapshot: restore strobe");
      chk(fl_int_head_o === 10'd102, "snapshot: int head rewound to head+same-cycle pops");
      chk(fl_fp_head_o === 9'd41, "snapshot: fp head rewound to head+same-cycle pops");
      saved_int = fl_int_head_o; saved_fp = fl_fp_head_o;
      chk(saved_int == 10'd102 && saved_fp == 9'd41, "snapshot: both domains consistent");
      clear_all_inputs();
    end

    // ---- 环绕游标：head 已越过 DEPTH（288）时必须存扩展值而非环形索引 ----
    begin : snap_wrap
      @(negedge clk);
      fl_int_head = 10'd400;          // 400 mod 288 = 112
      ck_alloc_en = 1'b1; ck_alloc_id = 2'd2;
      ck_alloc_mask = 6'b000001;
      ck_alloc_int_num = 3'd3;
      @(negedge clk); #0.1;
      clear_all_inputs();
      fl_int_head = 10'd450;
      @(negedge clk);
      ck_restore_en = 1'b1; ck_restore_id = 2'd2;
      @(negedge clk); #0.1;
      chk(fl_int_head_o === 10'd403, "snapshot: extended cursor stored (400+3, not ring index)");
      clear_all_inputs();
    end

    // =================================================================
    // I-53：checkpoint 判龄在"活 ck 之间隔着大量分配"时必须仍然正确
    //
    // 每个 d（16..40 次分配/释放）跑两组场景：
    //   A) 最老的 ck0 一直存活 → 其后 4 个 ck 各带快照标记 → 释放 1..3 → d 次
    //      分配/释放 → 再分配一个**更年轻**的 ck → mispredict 恢复该年轻 ck：
    //      ck0 必须存活，且之后恢复 ck0 时快照必须完好。
    //   B) 同样的历史（ck0 + d 次分配/释放 + 年轻 ck）→ mispredict 恢复**更老**
    //      的 ck0：更年轻的 ck 必须被一并清掉。
    //
    // 原 4-bit seq 实现在 A 的 d+4 ≡ 0 或 9..15 (mod 16) 时把 ck0 判成年轻并清掉
    // （ck0 存活检查失败 / 快照读回脏值）；B 方向在 d+1 ≡ 8..15 (mod 16) 时漏清
    // 年轻 ck（ck_valid 非 0）。d 扫过 16..40 覆盖 4-bit 的全部相位，故变异必被抓。
    // =================================================================
    begin : ck_age_wrap
      logic [8:0] exp_x7;
      for (int d = 16; d <= 40; d++) begin
        // ---------------- A) 恢复更年轻的 ck ----------------
        @(negedge clk);
        clear_all_inputs();
        dst_int_en[0] = 1'b1; dst_int_arch[0] = 5'd6; dst_int_preg[0] = 9'd101;
        ck_alloc_en = 1'b1; ck_alloc_id = 2'd0; ck_alloc_mask = 6'b000001;
        @(negedge clk);
        clear_all_inputs();
        src_int_arch[0][0] = 5'd6;
        src_int_arch[1][0] = 5'd7;
        #0.1;
        exp_x7 = src_int_preg[1][0];   // ck0 快照里 x7 的原值
        // 再分配 ck1..ck3，各自带一个快照标记（x7/x8/x9）
        for (int k = 1; k < 4; k++) begin
          dst_int_en[0] = 1'b1; dst_int_arch[0] = 5'(6 + k); dst_int_preg[0] = 9'(200 + k);
          ck_alloc_en = 1'b1; ck_alloc_id = 2'(k); ck_alloc_mask = 6'b000001;
          @(negedge clk);
          clear_all_inputs();
        end
        #0.1;
        chk(ck_valid === 4'b1111, $sformatf("ck age d=%0d: four cks live", d));
        // 只保留最老的 ck0
        for (int k = 1; k < 4; k++) begin
          ck_rel_en = 1'b1; ck_rel_id = 2'(k);
          @(negedge clk);
          ck_rel_en = 1'b0;
        end
        #0.1;
        chk(ck_valid === 4'b0001, $sformatf("ck age d=%0d: only oldest kept", d));
        // d 次分配 + 释放：ck0 全程存活
        for (int i = 0; i < d; i++) begin
          ck_alloc_en = 1'b1; ck_alloc_id = 2'd1;
          @(negedge clk);
          ck_alloc_en = 1'b0; ck_rel_en = 1'b1; ck_rel_id = 2'd1;
          @(negedge clk);
          ck_rel_en = 1'b0;
        end
        // 年轻 ck2：快照 x7 -> p102
        dst_int_en[0] = 1'b1; dst_int_arch[0] = 5'd7; dst_int_preg[0] = 9'd102;
        ck_alloc_en = 1'b1; ck_alloc_id = 2'd2; ck_alloc_mask = 6'b000001;
        @(negedge clk);
        clear_all_inputs();
        // 把 RAT 改脏：恢复必须回滚
        dst_int_en[0] = 1'b1; dst_int_arch[0] = 5'd6; dst_int_preg[0] = 9'd222;
        dst_int_en[1] = 1'b1; dst_int_arch[1] = 5'd7; dst_int_preg[1] = 9'd223;
        @(negedge clk);
        clear_all_inputs();
        @(negedge clk);
        ck_restore_en = 1'b1; ck_restore_id = 2'd2;
        @(negedge clk);
        clear_all_inputs();
        src_int_arch[0][0] = 5'd6;
        src_int_arch[1][0] = 5'd7;
        #0.1;
        chk(ck_valid[0] === 1'b1,
            $sformatf("ck age d=%0d: older ck survives younger restore", d));
        chk(ck_valid === 4'b0001,
            $sformatf("ck age d=%0d: only the restored ck dropped", d));
        chk(src_int_preg[0][0] === 9'd101,
            $sformatf("ck age d=%0d: younger restore rewinds x6", d));
        chk(src_int_preg[1][0] === 9'd102,
            $sformatf("ck age d=%0d: younger restore rewinds x7", d));
        // 恢复最老的 ck0：快照必须完好（x6 = p101，x7 = 分配时原值）
        @(negedge clk);
        ck_restore_en = 1'b1; ck_restore_id = 2'd0;
        @(negedge clk);
        clear_all_inputs();
        src_int_arch[0][0] = 5'd6;
        src_int_arch[1][0] = 5'd7;
        #0.1;
        chk(ck_valid === 4'b0000, $sformatf("ck age d=%0d: older restore clears all", d));
        chk(src_int_preg[0][0] === 9'd101,
            $sformatf("ck age d=%0d: older snapshot intact (x6)", d));
        chk(src_int_preg[1][0] === exp_x7,
            $sformatf("ck age d=%0d: older snapshot intact (x7)", d));

        // ---------------- B) 恢复更老的 ck：年轻 ck 必须被清 ----------------
        @(negedge clk);
        clear_all_inputs();
        dst_int_en[0] = 1'b1; dst_int_arch[0] = 5'd6; dst_int_preg[0] = 9'd101;
        ck_alloc_en = 1'b1; ck_alloc_id = 2'd0; ck_alloc_mask = 6'b000001;
        @(negedge clk);
        clear_all_inputs();
        src_int_arch[0][0] = 5'd6;
        src_int_arch[1][0] = 5'd7;
        #0.1;
        exp_x7 = src_int_preg[1][0];
        for (int i = 0; i < d; i++) begin
          ck_alloc_en = 1'b1; ck_alloc_id = 2'd1;
          @(negedge clk);
          ck_alloc_en = 1'b0; ck_rel_en = 1'b1; ck_rel_id = 2'd1;
          @(negedge clk);
          ck_rel_en = 1'b0;
        end
        dst_int_en[0] = 1'b1; dst_int_arch[0] = 5'd7; dst_int_preg[0] = 9'd103;
        ck_alloc_en = 1'b1; ck_alloc_id = 2'd3; ck_alloc_mask = 6'b000001;
        @(negedge clk);
        clear_all_inputs();
        dst_int_en[0] = 1'b1; dst_int_arch[0] = 5'd6; dst_int_preg[0] = 9'd222;
        dst_int_en[1] = 1'b1; dst_int_arch[1] = 5'd7; dst_int_preg[1] = 9'd223;
        @(negedge clk);
        clear_all_inputs();
        #0.1;
        chk(ck_valid[0] === 1'b1 && ck_valid[3] === 1'b1,
            $sformatf("ck age d=%0d: older+younger live before restore", d));
        @(negedge clk);
        ck_restore_en = 1'b1; ck_restore_id = 2'd0;
        @(negedge clk);
        clear_all_inputs();
        src_int_arch[0][0] = 5'd6;
        src_int_arch[1][0] = 5'd7;
        #0.1;
        chk(ck_valid === 4'b0000,
            $sformatf("ck age d=%0d: older restore also drops younger ck", d));
        chk(src_int_preg[0][0] === 9'd101,
            $sformatf("ck age d=%0d: older restore rewinds x6", d));
        chk(src_int_preg[1][0] === exp_x7,
            $sformatf("ck age d=%0d: older restore rewinds x7", d));
      end
    end

    $display("PASS %0d, FAIL %0d", checks, errors);
    if (errors == 0) $display("RESULT: PASS"); else $display("RESULT: FAIL");
    $finish;
  end

  initial begin
    #200000;
    $display("TIMEOUT");
    $display("PASS %0d, FAIL %0d", checks, errors + 1);
    $finish;
  end

endmodule
