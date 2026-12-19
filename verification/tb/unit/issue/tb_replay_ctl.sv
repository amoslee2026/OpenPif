// tb_replay_ctl.sv — BE-03：三级 replay 的**产生源**单元 TB（openpif_replay_ctl）
//
// 覆盖（与 `openpif_replay_ctl.sv` 文件头的规范条款一一对应）：
//   S1  复位后两对广播恒 0（死端口不再复现）
//   S2  VAR-LD 命中（E2 早写回）⇒ 不发 cancel、不发 pulse
//   S3  VAR-LD 命中（w5 写回）  ⇒ 不发 cancel、不发 pulse
//   S4  VAR-LD 超期（L1D miss 形态）⇒ deadline 拍 cancel；数据返回拍 pulse；
//       每项各一次，pulse 后清项
//   S5  VAR-DIV 超期（固定 36 拍核 > pred_lat=15）⇒ cancel + pulse
//   S6  同拍两条到点：rob_tag 最老先拿 cancel 口，另一条下一拍补发
//   S7  同拍两条完成：只有最老的拿 pulse 口，两条都出表（落地不再补发）
//   S8  flush 杀掉年轻项 ⇒ 永不 cancel
//   S9  flush 不动更老项 ⇒ cancel 照发
//   S10 dst_preg==0（x0）不入表（tag 0 会误撤恒就绪源）
//   S11 固定延迟类（ALU/MUL）不入表
//   S12 pred_lat==0（派发没给 deadline）不入表
//   S13 表满（PEND_D=16）后新项顶掉提示而不是顶掉活项（evt_ovf 亮）
//   S14 观测口与广播口一致（evt_cancel≡cxl_ok、evt_replay≡pulse_ok）
//   S15 完成广播**恰在 deadline 拍** ⇒ 不得 cancel（否则会出现"撤了就绪又等不到
//       晚 wake"的死锁窗口；这是 RTL 里 `!cmpl` 项的守门用例）
//
// 变异检查（证明用例有鉴别力）：
//   - 把 `DL_MARGIN` 传到 -1 等效的 0（deadline 提前）⇒ S2/S3 报 FAIL（命中被判超期）
//   - 把仲裁的比较序改成"最新优先" ⇒ S6/S7 报 FAIL
//
// 口径：本 TB 直接驱动/采样 DUT 的**组合输出**（发射拍 = 驱动 `fire` 的那个沿）。
// deadline 循环数 = `pred_lat + DL_MARGIN - 1`（`now_q` 在分配沿即 +1，见 RTL）。
`timescale 1ns/1ps
module tb_replay_ctl;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;

  localparam int DL_MARGIN = 3;   // 与 DUT 默认值一致（见 openpif_replay_ctl 参数）
  localparam int PL_LOAD   = 4;   // decode_pkg::PL_LOAD
  localparam int PL_DIV    = 15;  // decode_pkg::PL_DIV
  localparam int PEND_D    = 16;  // DUT 默认

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", nm);
    end
  endtask

  logic [7:0]      fire;
  uop_t [7:0]      fire_uop;
  logic            lsu_wb_v, mdu_wb_v;
  logic [8:0]      lsu_wb_tag, mdu_wb_tag;
  logic            flush_v;
  logic [7:0]      flush_tag;
  logic            pulse_v, cxl_v;
  logic [8:0]      pulse_tag, cxl_tag;
  logic            evt_cancel, evt_replay, evt_drop, evt_ovf;

  openpif_replay_ctl dut (
      .clk_i (clk), .rst_n (rst_n),
      .fire_i (fire), .fire_uop_i (fire_uop),
      .lsu_wb_valid_i (lsu_wb_v), .lsu_wb_tag_i (lsu_wb_tag),
      .mdu_wb_valid_i (mdu_wb_v), .mdu_wb_tag_i (mdu_wb_tag),
      .flush_valid_i (flush_v), .flush_tag_i (flush_tag),
      .pulse_ok_o (pulse_v), .pulse_tag_o (pulse_tag),
      .cxl_ok_o (cxl_v), .cxl_tag_o (cxl_tag),
      .evt_cancel_o (evt_cancel), .evt_replay_o (evt_replay),
      .evt_drop_o (evt_drop), .evt_ovf_o (evt_ovf)
  );

  // ---- 激励构造 ----------------------------------------------------------
  function automatic uop_t mk_load(input logic [8:0] dst, input logic [7:0] rt,
                                   input logic [3:0] plat = 4'(PL_LOAD));
    uop_t u;
    u = '0;
    u.valid      = 1'b1;
    u.fu         = FU_LSU;
    u.is_load    = 1'b1;
    u.rob_tag    = rt;
    u.dst_preg[0] = dst;
    u.pred_lat   = plat;
    return u;
  endfunction

  function automatic uop_t mk_alu(input logic [8:0] dst, input logic [7:0] rt);
    uop_t u;
    u = '0;
    u.valid      = 1'b1;
    u.fu         = FU_ALU;
    u.rob_tag    = rt;
    u.dst_preg[0] = dst;
    u.pred_lat   = 4'd1;
    return u;
  endfunction

  function automatic uop_t mk_div(input logic [8:0] dst, input logic [7:0] rt);
    uop_t u;
    u = '0;
    u.valid      = 1'b1;
    u.fu         = FU_DIV;
    u.rob_tag    = rt;
    u.dst_preg[0] = dst;
    u.pred_lat   = 4'(PL_DIV);
    return u;
  endfunction

  task automatic idle();
    fire = '0; fire_uop = '0;
    lsu_wb_v = 1'b0; lsu_wb_tag = '0;
    mdu_wb_v = 1'b0; mdu_wb_tag = '0;
    flush_v = 1'b0; flush_tag = '0;
  endtask

  // 推进 n 拍（在 negedge 采样，组合已稳定）
  task automatic step(input int n = 1);
    repeat (n) @(negedge clk);
    #0.1;
  endtask

  // 清空跟踪表（flush_tag=255 ⇒ 全部项被判"不更老"而丢弃）
  task automatic flush_all();
    idle();
    @(negedge clk);
    flush_v = 1'b1; flush_tag = 8'hFF;
    @(negedge clk);
    flush_v = 1'b0;
    #0.1;
  endtask

  // 一拍内发一条 fire（低有效脉冲：驱动后过一个 posedge 就撤）
  task automatic fire_one(input int port, input uop_t u, input bit hold = 1'b0);
    fire[port] = 1'b1;
    fire_uop[port] = u;
    @(negedge clk);
    if (!hold) begin
      fire[port] = 1'b0;
      fire_uop[port] = '0;
    end
    #0.1;
  endtask

  // 完成广播（E2 lane 或 wb lane）
  task automatic wb_lsu(input logic [8:0] tag);
    lsu_wb_v = 1'b1; lsu_wb_tag = tag;
    @(negedge clk);
    lsu_wb_v = 1'b0; lsu_wb_tag = '0;
    #0.1;
  endtask

  task automatic wb_mdu(input logic [8:0] tag);
    mdu_wb_v = 1'b1; mdu_wb_tag = tag;
    @(negedge clk);
    mdu_wb_v = 1'b0; mdu_wb_tag = '0;
    #0.1;
  endtask

  // 从"fire 沿"起数到 cancel 出现：返回 cancel 距 fire 的拍数（0 = 从未出现）
  task automatic watch_cxl(output int dly, output logic [8:0] tag);
    dly = 0;
    tag  = '0;
    for (int k = 1; k <= 40 && dly == 0; k++) begin
      step(1);
      if (cxl_v) begin
        dly = k;
        tag = cxl_tag;
      end
    end
  endtask

  // ---- S13 后台监视器：每个 negedge 采一次 cxl 广播 -----------------------
  bit     mon_en = 1'b0;
  int     mon_cnt = 0;
  bit     mon_mask [256];
  always @(negedge clk) begin
    if (mon_en && rst_n && cxl_v) begin
      mon_cnt = mon_cnt + 1;
      mon_mask[cxl_tag] = 1'b1;
    end
  end

  initial begin
    idle();
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    #0.1;

    // ---- S1：复位后两对广播恒 0 ----------------------------------------
    chk(cxl_v === 1'b0 && pulse_v === 1'b0, "S1: reset 后无 cancel/pulse");
    chk(evt_cancel === 1'b0 && evt_replay === 1'b0, "S1: 观测口同步为 0");
    chk(evt_drop === 1'b0 && evt_ovf === 1'b0, "S1: 无淘汰/无溢出");

    // ---- S2：VAR-LD 命中（w5 写回早于 deadline，发射后第 3 拍）----------
    flush_all();
    fire_one(6, mk_load(9'h21, 8'd10));
    step(2);
    wb_lsu(9'h21);                          // fire 后第 3 拍完成（< deadline 6）
    begin
      bit cxl_seen = 1'b0;
      bit pls_seen = 1'b0;
      for (int k = 0; k < 16; k++) begin
        step(1);
        if (cxl_v) cxl_seen = 1'b1;
        if (pulse_v) pls_seen = 1'b1;
      end
      chk(!cxl_seen, "S2: 命中项不得被 cancel");
      chk(!pls_seen, "S2: 命中项不得发 pulse（无 replay 时 pulse=0）");
    end

    // ---- S3：VAR-LD 命中（w5 写回，发射后第 4 拍）-----------------------
    flush_all();
    fire_one(7, mk_load(9'h22, 8'd11));
    step(3);
    wb_lsu(9'h22);
    begin
      bit cxl_seen = 1'b0;
      bit pls_seen = 1'b0;
      for (int k = 0; k < 16; k++) begin
        step(1);
        if (cxl_v) cxl_seen = 1'b1;
        if (pulse_v) pls_seen = 1'b1;
      end
      chk(!cxl_seen, "S3: w5 命中项不得被 cancel");
      chk(!pls_seen, "S3: w5 命中项不得发 pulse");
    end

    // ---- S4：VAR-LD 超期（miss 形态）-----------------------------------
    flush_all();
    begin
      int         dly;
      logic [8:0] ctag;
      int         exp_dist = PL_LOAD + DL_MARGIN - 1;   // = 6
      fire_one(6, mk_load(9'h23, 8'd12));
      watch_cxl(dly, ctag);
      chk(dly == exp_dist, $sformatf("S4: cancel 拍数=%0d（期望 %0d）", dly, exp_dist));
      chk(ctag == 9'h23, $sformatf("S4: cancel tag=%0h（期望 23）", ctag));
      chk(evt_cancel === cxl_v, "S14: evt_cancel ≡ cxl_ok");
      // 数据返回拍（cancel 已记入 cxl_q，见 RTL 的 3c 段）⇒ 同一拍出 pulse
      step(1);
      lsu_wb_v = 1'b1; lsu_wb_tag = 9'h23;
      #0.1;
      chk(pulse_v === 1'b1, "S4: 晚到数据拍必须发 pulse");
      chk(pulse_tag === 9'h23, "S4: pulse tag 必须是该目的 preg");
      chk(cxl_v === 1'b0, "S4: 同一项不得同拍再 cancel");
      chk(evt_replay === pulse_v, "S14: evt_replay ≡ pulse_ok");
      @(negedge clk);
      lsu_wb_v = 1'b0; lsu_wb_tag = '0;
      #0.1;
      chk(pulse_v === 1'b0, "S4: pulse 只有一拍");
      // 之后 16 拍内不得再有任何 event（项已出表）
      begin
        bit again = 1'b0;
        for (int k = 0; k < 16; k++) begin
          step(1);
          if (pulse_v || cxl_v) again = 1'b1;
        end
        chk(!again, "S4: 出表后不得重复发广播");
      end
    end

    // ---- S5：VAR-DIV 超期（固定 36 拍 > pred_lat=15）-------------------
    flush_all();
    begin
      int         dly;
      logic [8:0] ctag;
      int         exp_dist = PL_DIV + DL_MARGIN - 1;    // = 17
      fire_one(4, mk_div(9'h33, 8'd20));
      watch_cxl(dly, ctag);
      chk(dly == exp_dist, $sformatf("S5: DIV cancel 拍数=%0d（期望 %0d）", dly, exp_dist));
      chk(ctag == 9'h33, "S5: DIV cancel tag");
      step(1);                                // cancel 先记入 cxl_q
      // wb lane4（MDU）晚到 ⇒ pulse；lane5（LSU）不得命中 DIV 项
      lsu_wb_v = 1'b1; lsu_wb_tag = 9'h33;
      #0.1;
      chk(pulse_v === 1'b0, "S5: DIV 项不得被 w5 命中");
      lsu_wb_v = 1'b0; lsu_wb_tag = '0;
      mdu_wb_v = 1'b1; mdu_wb_tag = 9'h33;
      #0.1;
      chk(pulse_v === 1'b1 && pulse_tag === 9'h33, "S5: DIV 写回拍 pulse");
      @(negedge clk);
      mdu_wb_v = 1'b0; mdu_wb_tag = '0;
      #0.1;
    end

    // ---- S6：同拍到点，rob_tag 最老先拿 cancel 口 ----------------------
    flush_all();
    begin
      int         d1, d2;
      logic [8:0] t1, t2;
      fire[6] = 1'b1; fire_uop[6] = mk_load(9'h41, 8'd30);   // 年轻
      fire[7] = 1'b1; fire_uop[7] = mk_load(9'h42, 8'd18);   // 更老
      @(negedge clk);
      fire = '0; fire_uop = '0;
      #0.1;
      watch_cxl(d1, t1);
      chk(t1 == 9'h42, $sformatf("S6: 首条 cancel 应给最老项（tag=%0h）", t1));
      // 落选项下一拍补发
      watch_cxl(d2, t2);
      chk(t2 == 9'h41, $sformatf("S6: 次条 cancel 应给落选项（tag=%0h）", t2));
      // 清场
      step(1);
    end

    // ---- S7：同拍两条完成（w5 + w4 两条口），只有最老的拿 pulse 口 -----
    flush_all();
    begin
      fire[6] = 1'b1; fire_uop[6] = mk_load(9'h51, 8'd26);   // 年轻（VAR-LD）
      fire[4] = 1'b1; fire_uop[4] = mk_div (9'h52, 8'd24);   // 更老（VAR-DIV）
      @(negedge clk);
      fire = '0; fire_uop = '0;
      #0.1;
      step(PL_DIV + DL_MARGIN + 2);       // 两条都已 cancel
      // 同拍完成：w5 顶上 load，w4 顶上 DIV
      lsu_wb_v = 1'b1; lsu_wb_tag = 9'h51;
      mdu_wb_v = 1'b1; mdu_wb_tag = 9'h52;
      #0.1;
      chk(pulse_v === 1'b1, "S7: 同拍完成必须发 pulse");
      chk(pulse_tag === 9'h52, $sformatf("S7: pulse 应给最老项（tag=%0h）", pulse_tag));
      @(negedge clk);
      lsu_wb_v = 1'b0; lsu_wb_tag = '0;
      mdu_wb_v = 1'b0; mdu_wb_tag = '0;
      #0.1;
      chk(pulse_v === 1'b0, "S7: 落选项不补发 pulse（已出表，唤醒由完成广播负责）");
      step(4);
    end

    // ---- S8：flush 杀掉年轻项 ⇒ 永不 cancel -----------------------------
    flush_all();
    fire_one(6, mk_load(9'h61, 8'd40));
    step(1);
    flush_v = 1'b1; flush_tag = 8'd30;      // 项(rt=40)比 flush 点年轻 ⇒ 被杀
    @(negedge clk);
    flush_v = 1'b0;
    #0.1;
    begin
      bit seen = 1'b0;
      for (int k = 0; k < 16; k++) begin
        step(1);
        if (cxl_v) seen = 1'b1;
      end
      chk(!seen, "S8: 被 flush 的项不得 cancel");
    end

    // ---- S9：flush 不动更老项 ⇒ cancel 照发 -----------------------------
    flush_all();
    fire_one(6, mk_load(9'h62, 8'd12));
    step(1);
    flush_v = 1'b1; flush_tag = 8'd30;      // 项(rt=12)比 flush 点老 ⇒ 保留
    @(negedge clk);
    flush_v = 1'b0;
    #0.1;
    begin
      bit seen = 1'b0;
      logic [8:0] tg = '0;
      for (int k = 0; k < 16; k++) begin
        step(1);
        if (cxl_v) begin seen = 1'b1; tg = cxl_tag; end
      end
      chk(seen && tg == 9'h62, "S9: 更老项 flush 后仍须 cancel");
    end

    // ---- S10：x0 目的不入表 --------------------------------------------
    flush_all();
    fire_one(6, mk_load(9'd0, 8'd50));
    begin
      bit seen = 1'b0;
      for (int k = 0; k < 16; k++) begin
        step(1);
        if (cxl_v || pulse_v) seen = 1'b1;
      end
      chk(!seen, "S10: dst_preg=0 不得入表/发广播");
    end

    // ---- S11：固定延迟类不入表 -----------------------------------------
    flush_all();
    fire_one(0, mk_alu(9'h71, 8'd52));
    begin
      bit seen = 1'b0;
      for (int k = 0; k < 16; k++) begin
        step(1);
        if (cxl_v) seen = 1'b1;
      end
      chk(!seen, "S11: ALU 项不得入表");
    end

    // ---- S12：pred_lat==0 不入表 ---------------------------------------
    flush_all();
    fire_one(6, mk_load(9'h72, 8'd54, 4'd0));
    begin
      bit seen = 1'b0;
      for (int k = 0; k < 16; k++) begin
        step(1);
        if (cxl_v) seen = 1'b1;
      end
      chk(!seen, "S12: 无 deadline 的项不得入表");
    end

    // ---- S13：表满后只丢提示（evt_ovf），活项不被顶掉 -------------------
    // 用后台监视器逐拍记账（改激励的时序不会漏采样；见下方 `mon_en`）。
    flush_all();
    begin
      bit ovf_seen = 1'b0;
      for (int i = 0; i < 256; i++) mon_mask[i] = 1'b0;
      mon_cnt  = 0;
      mon_en   = 1'b1;
      // 9 拍 × 2 lane = 18 条：前 16 条入表，后 2 条只能丢提示。
      for (int c = 0; c < 9; c++) begin
        fire[6] = 1'b1; fire_uop[6] = mk_load(9'h80 + 9'(2*c), 8'(60 + 2*c));
        fire[7] = 1'b1; fire_uop[7] = mk_load(9'h81 + 9'(2*c), 8'(61 + 2*c));
        #0.1;                                 // ovf 是组合输出，本拍内采样
        if (evt_ovf) ovf_seen = 1'b1;
        @(negedge clk);                       // 本拍的分配沿已过
        fire = '0; fire_uop = '0;
      end
      step(40);                               // 收齐剩余 cancel（一项只 cancel 一次）
      mon_en = 1'b0;
      chk(ovf_seen, "S13: 表满必须报 evt_ovf");
      chk(mon_cnt == PEND_D, $sformatf("S13: cancel 条数=%0d（期望 %0d=PEND_D）", mon_cnt, PEND_D));
      begin
        int covered = 0;
        for (int i = 0; i < 18; i++) if (mon_mask[9'h80 + 9'(i)]) covered++;
        chk(covered == PEND_D, $sformatf("S13: 被 cancel 的不同 tag=%0d（期望 %0d）", covered, PEND_D));
      end
    end

    // ---- S15：完成与 deadline 同拍 ⇒ 不得 cancel ------------------------
    flush_all();
    begin
      int exp_dly = PL_LOAD + DL_MARGIN - 1;   // = 6（与 S4 的 cancel 拍同口径）
      fire_one(6, mk_load(9'h24, 8'd13));
      step(exp_dly);
      lsu_wb_v = 1'b1; lsu_wb_tag = 9'h24;     // 本拍既是 deadline 又是完成拍
      #0.1;
      chk(cxl_v === 1'b0, "S15: 完成与 deadline 同拍 ⇒ 不得 cancel");
      chk(pulse_v === 1'b0, "S15: 未 cancel 过的项不得 pulse");
      @(negedge clk);
      lsu_wb_v = 1'b0; lsu_wb_tag = '0;
      #0.1;
      begin
        bit again = 1'b0;
        for (int k = 0; k < 12; k++) begin
          step(1);
          if (cxl_v || pulse_v) again = 1'b1;
        end
        chk(!again, "S15: 该项之后不得再出 cancel/pulse");
      end
    end

    // ---- 收尾 ----------------------------------------------------------
    flush_all();
    step(2);
    $display("PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors != 0) $display("tb_replay_ctl: %0d check(s) failed", errors);
    $finish;
  end

  initial begin
    #200000;
    $display("tb_replay_ctl: TIMEOUT");
    $display("PASS %0d, FAIL %0d", checks - errors, errors + 1);
    $finish;
  end

endmodule
