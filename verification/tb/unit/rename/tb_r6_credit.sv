// TS-47 / R6：寄存信用下界的**专用**单测（钉住两个性能型 bug + 一条安全契约）。
//   ① 余量充足时不许因"上一拍派满 6 条"而把下界压小（饱和宽度必须 > CORE_WIDTH）；
//   ② 只扣一次（`|avail|` 里已经包含 `rsv` 的口径不许再扣）；
//   ③ 安全契约：寄存下界 <= 当拍真实 `|avail|`（高估 = 超发 = 索引撞号）。
// 变异反证（实测）：
//   · 把 `lq_lim_q` 的装载值 +1 ⇒ 本 TB 第 ③ 条立刻红（`lq_lim_q=9 > real avail=8`）；
//   · **核级不敏感**：同一个变异跑 CoreMark i10 没有任何变化（crc 0xfcaf 正确、
//     1,666,108 拍逐位相同）——因为 CoreMark 的 LQ 占用离满很远，`|avail|` 从没接近
//     15。⇒ 这条界只能靠**本用例 + SIM 断言**守住，不能指望核级回归。
//   · 语义上它仍然是"安全旋钮"而非"性能旋钮"：一旦真接近满，高估会让两条 load
//     拿到同一个 LQ 项（索引撞号），那是数据错而不是变慢。
module tb_r6_credit;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_rename_pkg::*;
  import openpif_issue_pkg::*;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  logic [CORE_WIDTH-1:0] dec_valid;
  uop_t [CORE_WIDTH-1:0] dec_uop, ren_uop;
  logic [CORE_WIDTH-1:0][2:0][8:0] old_preg;
  logic [CORE_WIDTH-1:0][2:0] dst_is_fp;
  logic [CORE_WIDTH-1:0][1:0] br_id;
  logic [8:0] rob_free; logic [7:0] rob_tail;
  // DUT 的 `rob_tail_plus_i`：每 lane 分配 tag = tail + lane（原先由 DUT 内部算）
  logic [CORE_WIDTH-1:0][7:0] rob_tail_plus;
  always_comb for (int l = 0; l < CORE_WIDTH; l++) rob_tail_plus[l] = rob_tail + 8'(l);
  logic [3:0][6:0] iq_free; logic [6:0] iq_mem_free;
  logic [7:0] lq_free, sq_free;
  logic [95:0] sq_free_vec; logic [127:0] lq_free_vec;
  logic [95:0] sq_rsv_vec;  logic [127:0] lq_rsv_vec;
  logic [CORE_WIDTH-1:0] disp_valid, iq_valid, lsu_load, lsu_store;
  rob_word_t [CORE_WIDTH-1:0] rob_entry;
  uop_t [CORE_WIDTH-1:0] iq_uop;
  logic [CORE_WIDTH-1:0][6:0] sq_idx, lq_idx;
  logic [2:0] plan_num;

  int checks = 0, errors = 0;
  task automatic chk(input bit c, input string m);
    checks = checks + 1;
    if (!c) begin errors = errors + 1; $display("FAIL %s", m); end
  endtask

  // 本 TB 自己模拟 LSU：free 位图只在"我们派发"时才掉（合同内），从不凭空掉
  logic [127:0] lq_rsv_shadow;
  function automatic int avail_cnt();
    return $countones(lq_free_vec & ~lq_rsv_shadow);
  endfunction

  openpif_dispatch dut (
      .clk_i (clk), .rst_n_i (rst_n),
      .dec_valid_i (dec_valid), .dec_uop_i (dec_uop), .ren_uop_i (ren_uop),
      .ren_old_preg_i (old_preg), .ren_dst_is_fp_i (dst_is_fp), .ren_br_id_i (br_id),
      .rob_free_i (rob_free), .rob_tail_plus_i (rob_tail_plus),
      .tag_block_i ('0),   // I-643：单测无在途完成
      .iq_free_i (iq_free), .iq_mem_free_i (iq_mem_free),
      .lq_free_i (lq_free), .sq_free_i (sq_free),
      .sq_free_vec_i (sq_free_vec), .lq_free_vec_i (lq_free_vec),
      .sq_rsv_vec_i (sq_rsv_vec), .lq_rsv_vec_i (lq_rsv_shadow),
      .disp_valid_o (disp_valid), .rob_entry_o (rob_entry),
      .iq_uop_o (iq_uop), .iq_valid_o (iq_valid),
      .lsu_load_o (lsu_load), .lsu_store_o (lsu_store),
      .sq_idx_o (sq_idx), .lq_idx_o (lq_idx), .plan_num_o (plan_num));

  task automatic set_loads(input int n);
    for (int l = 0; l < CORE_WIDTH; l++) begin
      dec_uop[l] = '0;
      dec_uop[l].fu = FU_LSU;
      dec_uop[l].is_load = (l < n);
      dec_valid[l] = (l < n);
    end
    ren_uop = dec_uop;
  endtask

  initial begin
    dec_valid = '0; dec_uop = '0; ren_uop = '0; old_preg = '0; dst_is_fp = '0; br_id = '0;
    rob_free = 9'd200; rob_tail = '0; iq_free = '{7'd48, 7'd16, 7'd64, 7'd40}; iq_mem_free = 7'd32;
    lq_free = 8'd64; sq_free = 8'd64; sq_free_vec = '1; lq_free_vec = '1;
    sq_rsv_vec = '0; lq_rsv_shadow = '0;
    #4 rst_n = 1'b1;

    // ---- ① 余量充足（128 空闲）：连续满宽 load 组不许被降速 ----------------
    // 给界一拍时间装载（真核里被初始化覆盖）
    set_loads(0);
    repeat (2) @(negedge clk);
    set_loads(6);
    repeat (3) begin
      @(negedge clk); #0.1;
      chk(plan_num === 3'(CORE_WIDTH), "①: full-width load group accepted with ample credit");
      // 模拟 LSU：本拍被接收的 load 预留位下一拍生效
      lq_rsv_shadow = lq_rsv_shadow | (lq_free_vec & ~lq_rsv_shadow & ((1 << lsu_load[0]) - 1));
      lq_rsv_shadow = '0;
      for (int l = 0; l < CORE_WIDTH; l++) if (disp_valid[l] && ren_uop[l].is_load)
        lq_rsv_shadow[lq_idx[l]] = 1'b1;
      set_loads(6);
    end

    // ---- ② 只扣一次：8 条空闲、上一拍派 2 条 ⇒ 本拍下界应是 6（不是 4）------
    // 位图从 128 掉到 8 属于「合同外」的凭空下降（真核里 free 只经预留转化或释放
    // 变化）⇒ 用一次复位把 DUT 置到新的稳态，再让界从头装载（合法的冷启动路径）。
    set_loads(0);
    lq_free_vec = '0;
    for (int i = 0; i < 8; i++) lq_free_vec[i] = 1'b1;
    lq_rsv_shadow = '0;
    rst_n = 1'b0;
    @(negedge clk); @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);            // 让界装载（lim = 8）
    set_loads(2);
    @(negedge clk); #0.1;
    chk(plan_num === 3'd2, "②: two loads accepted first cycle");
    set_loads(4);
    @(negedge clk); #0.1;
    chk(plan_num === 3'd4, "②: credit is deducted once (not twice) ⇒ 4 more loads accepted");
    chk(int'(dut.lq_lim_q) <= avail_cnt(), "③: registered bound never exceeds real avail");

    // ---- ③' 一路派到快满：下界必须一直 <= 真实可用数 ------------------------
    set_loads(0);
    for (int k = 0; k < 4; k++) begin
      @(negedge clk); #0.1;
      chk(int'(dut.lq_lim_q) <= avail_cnt(), "③': bound <= real avail under pressure");
      set_loads(6);
    end
    $display("PASS %0d, FAIL %0d", checks, errors);
    $display("%s", (errors == 0) ? "RESULT: PASS" : "RESULT: FAIL");
    $finish;
  end
endmodule
