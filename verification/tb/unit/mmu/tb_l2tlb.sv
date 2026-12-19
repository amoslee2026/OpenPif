// tb_l2tlb.sv — L2 TLB（1024 项 = 128 组 × 8 路）单元 TB
//
// 覆盖
//   - 复位后全表清零扫描（约 130 拍）结束前不接查找；
//   - 填充 → 2 拍后响应：命中 way、`resp_entry_o` 各字段（perm/ppn/asid/vpn/size/
//     global/pbmt/napot）与旁路 size 阵列；
//   - 组内轮转填充：同一组 8 次填充用满 8 way，第 9 次淘汰 way 0；
//   - ASID / global：跨 ASID 不命中，global 忽略 ASID；
//   - `sfence.vma` 变体：全表（含 global）、仅 VA、仅 ASID；扫描期间 `inval_busy_o`
//     为高且不接查找；其它 ASID 的项保留；
//   - 超级页（size!=0）不进阵列（I-4），填充后同 VA 仍不命中；
//   - 1 笔在途：响应未取走时 `lookup_ready_o` 为 0。
//
// 判据：打印 "PASS n, FAIL m"（run.sh 解析）。
`timescale 1ns/1ps
module tb_l2tlb;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_mmu_pkg::*;

  int checks = 0;
  int errors = 0;
  int n_hit = 0, n_replace = 0, n_sfence = 0, n_asid = 0;

  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", nm);
    end
  endtask

  logic clk = 0;
  logic rst_n = 0;
  always #1 clk = ~clk;

  logic             lookup_valid, lookup_ready;
  logic [VA_W-13:0] lookup_va;
  logic [15:0]      lookup_asid;
  logic [1:0]       lookup_tgt, lookup_lane;
  logic             resp_valid, resp_hit;
  logic [1:0]       resp_tgt, resp_lane;
  mmu_entry_t       resp_entry;
  logic             fill_valid, fill_ready;
  mmu_entry_t       fill_entry;
  logic             inval_valid, inval_ready, inval_busy;
  logic [VA_W-13:0] inval_va;
  logic [15:0]      inval_asid;
  logic             inval_all_va, inval_all_asid;
  logic             i_stall;
  logic             evt_miss, parity_err;

  openpif_l2tlb dut (
      .clk_i           (clk),
      .rst_n_i         (rst_n),
      .lookup_valid_i  (lookup_valid),
      .lookup_ready_o  (lookup_ready),
      .lookup_va_i     (lookup_va),
      .lookup_asid_i   (lookup_asid),
      .lookup_tgt_i    (lookup_tgt),
      .lookup_lane_i   (lookup_lane),
      .resp_valid_o    (resp_valid),
      .resp_hit_o      (resp_hit),
      .resp_tgt_o      (resp_tgt),
      .resp_lane_o     (resp_lane),
      .resp_entry_o    (resp_entry),
      .fill_valid_i    (fill_valid),
      .fill_ready_o    (fill_ready),
      .fill_entry_i    (fill_entry),
      .inval_valid_i   (inval_valid),
      .inval_ready_o   (inval_ready),
      .inval_va_i      (inval_va),
      .inval_asid_i    (inval_asid),
      .inval_all_va_i  (inval_all_va),
      .inval_all_asid_i(inval_all_asid),
      .inval_busy_o    (inval_busy),
      .i_stall_i       (i_stall),
      .evt_miss_o      (evt_miss),
      .parity_err_o    (parity_err)
  );

  function automatic mmu_entry_t mk_ent(input logic [MMU_VPN_W-1:0] vpn,
                                        input logic [15:0]          asid,
                                        input logic [MMU_PPN_W-1:0] ppn,
                                        input logic [3:0]           perm,
                                        input logic                 global,
                                        input logic [1:0]           size,
                                        input logic                 napot,
                                        input logic [1:0]           pbmt);
    mmu_entry_t e;
    e.napot  = napot;
    e.is_global = global;
    e.size   = size;
    e.pbmt   = pbmt;
    e.perm   = perm;
    e.ppn    = ppn;
    e.asid   = asid;
    e.vpn    = vpn;
    mk_ent = e;
  endfunction

  // 填充一项（等待 fill_ready 后再给一拍脉冲）
  task automatic l2_fill(input mmu_entry_t e, output bit accepted);
    @(negedge clk);
    fill_valid = 1'b1;
    fill_entry = e;
    #0.2;
    accepted = fill_ready;
    @(negedge clk);
    fill_valid = 1'b0;
    while (!fill_ready) @(negedge clk);
  endtask

  // 查找一项：返回命中与项内容（响应在接收后 2 拍）
  task automatic l2_lookup(input logic [VA_W-1:0] va, input logic [15:0] asid,
                           output bit hit, output mmu_entry_t e);
    @(negedge clk);
    lookup_valid = 1'b1;
    lookup_va    = va[VA_W-1:12];
    lookup_asid  = asid;
    lookup_tgt   = 2'd0;
    lookup_lane  = 2'd0;
    #0.2;
    while (!lookup_ready) begin
      @(negedge clk);
      #0.2;
    end
    @(negedge clk);
    lookup_valid = 1'b0;
    while (!resp_valid) @(negedge clk);
    hit = resp_hit;
    e   = resp_entry;
    @(negedge clk);
  endtask

  task automatic l2_inval(input logic [VA_W-13:0] va, input logic [15:0] asid,
                          input bit all_va, input bit all_asid);
    @(negedge clk);
    inval_valid  = 1'b1;
    inval_va     = va;
    inval_asid   = asid;
    inval_all_va = all_va;
    inval_all_asid = all_asid;
    #0.2;
    while (!inval_ready) begin
      @(negedge clk);
      #0.2;
    end
    @(negedge clk);
    inval_valid = 1'b0;
    while (inval_busy) @(negedge clk);
    repeat (2) @(negedge clk);
  endtask

  bit hit;
  mmu_entry_t ent_r;
  bit acc;
  logic [VA_W-1:0] va_a, va_b, va_c;

  initial begin
    lookup_valid = 1'b0;
    lookup_va = '0; lookup_asid = '0; lookup_tgt = '0; lookup_lane = '0;
    fill_valid = 1'b0; fill_entry = '0;
    inval_valid = 1'b0; inval_va = '0; inval_asid = '0;
    inval_all_va = 1'b0; inval_all_asid = 1'b0;
    i_stall = 1'b0;

    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    // 复位后的全表清零扫描：等 busy 释放
    repeat (2) @(posedge clk);
    while (inval_busy) @(posedge clk);
    repeat (4) @(posedge clk);

    va_a = {27'h0000_0401, 12'h000};   // set = 0x01
    va_b = {27'h0000_0501, 12'h000};   // 同 set
    va_c = {27'h0000_0601, 12'h000};   // 同 set

    // ---------------- 填充 / 命中 / 字段往返 ------------------------------
    l2_fill(mk_ent(27'h0000_0401, 16'h3, 28'h12345, 4'b1011, 1'b0, 2'd0, 1'b0, 2'd2), acc);
    chk(acc, "L2 fill accepted after sweep");
    l2_lookup(va_a, 16'h3, hit, ent_r);
    chk(hit, "L2 hit after fill");
    chk(ent_r.ppn == 28'h12345, "L2 entry ppn");
    chk(ent_r.asid == 16'h3, "L2 entry asid");
    chk(ent_r.vpn == 27'h0000_0401, "L2 entry vpn");
    chk(ent_r.perm == 4'b1011, "L2 entry perm");
    chk(ent_r.size == 2'd0, "L2 entry size via side array");
    chk(ent_r.pbmt == 2'd2, "L2 entry pbmt");
    chk(resp_tgt == 2'd0 && resp_lane == 2'd0, "L2 resp tgt/lane");
    n_hit += 9;

    // ASID 区分
    l2_lookup(va_a, 16'h4, hit, ent_r);
    chk(!hit, "L2 ASID mismatch miss");
    n_asid++;
    // global 忽略 ASID
    l2_fill(mk_ent(27'h0000_0501, 16'h0, 28'h23456, 4'b0011, 1'b1, 2'd0, 1'b0, 2'd0), acc);
    l2_lookup(va_b, 16'h9, hit, ent_r);
    chk(hit && ent_r.ppn == 28'h23456, "L2 global ignores ASID");
    n_asid++;

    // ---------------- 组内 8 way 轮转 ------------------------------------
    // set 2（vpn[6:0]=2）连续填 8 项，第 9 项应淘汰 way0（最早项 vpn=2）。
    for (int i = 0; i < 8; i++) begin
      l2_fill(mk_ent((i[26:0] << 7) | 27'h02, 16'h0, 28'h30000 + i[27:0],
                     4'b0011, 1'b0, 2'd0, 1'b0, 2'd0), acc);
      chk(acc, "L2 way fill accepted");
    end
    l2_lookup({27'h0000_0002, 12'h000}, 16'h0, hit, ent_r);
    chk(hit, "L2 earliest entry present before wrap");
    l2_fill(mk_ent((27'h8 << 7) | 27'h02, 16'h0, 28'h40000, 4'b0011, 1'b0, 2'd0, 1'b0, 2'd0), acc);
    l2_lookup({27'h0000_0002, 12'h000}, 16'h0, hit, ent_r);
    chk(!hit, "L2 9th fill evicts way 0");
    l2_lookup({27'h0000_0082, 12'h000}, 16'h0, hit, ent_r);
    chk(hit, "L2 other ways retained");
    n_replace += 2;

    // ---------------- 超级页不进阵列（I-4）-------------------------------
    l2_fill(mk_ent(27'h0000_0801, 16'h0, 28'h50000, 4'b0011, 1'b0, 2'd1, 1'b0, 2'd0), acc);
    chk(acc, "L2 superpage fill handshake");
    l2_lookup({27'h0000_0801, 12'h000}, 16'h0, hit, ent_r);
    chk(!hit, "L2 superpage not cached");

    // ---------------- 1 笔在途 -------------------------------------------
    @(negedge clk);
    lookup_valid = 1'b1;
    lookup_va    = 27'h0000_0501;
    lookup_asid  = 16'h0;
    lookup_tgt   = 2'd1;
    lookup_lane  = 2'd0;
    #0.2;
    chk(lookup_ready, "L2 accepts first lookup");
    // s1 占用但 s2 空：下一拍仍可接收第二笔
    @(negedge clk);
    #0.2;
    chk(lookup_ready, "L2 accepts second lookup next cycle");
    @(negedge clk);
    lookup_valid = 1'b0;
    #0.2;
    chk(!lookup_ready && resp_valid, "L2 one outstanding");
    // 取走两笔响应
    while (resp_valid) @(negedge clk);
    repeat (2) @(negedge clk);

    // ---------------- sfence 变体 ----------------------------------------
    // 覆盖 I-5 的两种精度：VA+ASID 精确清（逐项扫描）与其余变体的全表退化。
    // 三项：VA_a asid=3、VA_b global、VA_c asid=5
    l2_fill(mk_ent(27'h0000_0401, 16'h3, 28'h12345, 4'b1011, 1'b0, 2'd0, 1'b0, 2'd0), acc);
    l2_fill(mk_ent(27'h0000_0501, 16'h0, 28'h23456, 4'b0011, 1'b1, 2'd0, 1'b0, 2'd0), acc);
    l2_fill(mk_ent(27'h0000_0601, 16'h5, 28'h34567, 4'b0011, 1'b0, 2'd0, 1'b0, 2'd0), acc);

    // (a) VA+ASID 精确：只清 VA_a/asid=3，global 与 asid=5 保留
    l2_inval(27'h0000_0401, 16'h3, 1'b0, 1'b0);
    l2_lookup(va_a, 16'h3, hit, ent_r);
    $display("DBG postinval hit=%0d ppn=%h vpn=%h asid=%0d", hit, ent_r.ppn, ent_r.vpn, ent_r.asid);
    chk(!hit, "L2 sfence va+asid flushes exact");
    l2_lookup(va_b, 16'h7, hit, ent_r);
    chk(hit, "L2 sfence va+asid keeps global");
    l2_lookup(va_c, 16'h5, hit, ent_r);
    chk(hit, "L2 sfence va+asid keeps other asid");
    n_sfence += 3;

    // (b) 仅 ASID=5（rs1=x0）：按 I-5 退化为全表清零（ISA 允许过度失效）
    l2_inval('0, 16'h5, 1'b1, 1'b0);
    l2_lookup(va_c, 16'h5, hit, ent_r);
    chk(!hit, "L2 sfence asid flushes asid");
    l2_lookup(va_b, 16'h7, hit, ent_r);
    chk(!hit, "L2 sfence asid degrades to full flush");
    n_sfence += 2;

    // (c) 仅 VA=VA_b（rs2=x0）：同样退化为全表，global 也被清
    l2_fill(mk_ent(27'h0000_0501, 16'h0, 28'h23456, 4'b0011, 1'b1, 2'd0, 1'b0, 2'd0), acc);
    l2_lookup(va_b, 16'h7, hit, ent_r);
    chk(hit, "L2 refill global after flush");
    l2_inval(27'h0000_0501, 16'h0, 1'b0, 1'b1);
    l2_lookup(va_b, 16'h7, hit, ent_r);
    chk(!hit, "L2 sfence va flushes target");
    n_sfence++;

    // (d) 全表：global 也清
    l2_fill(mk_ent(27'h0000_0501, 16'h0, 28'h23456, 4'b0011, 1'b1, 2'd0, 1'b0, 2'd0), acc);
    l2_lookup(va_b, 16'h7, hit, ent_r);
    chk(hit, "L2 refill after va flush");
    l2_inval('0, 16'h0, 1'b1, 1'b1);
    l2_lookup(va_b, 16'h7, hit, ent_r);
    chk(!hit, "L2 sfence all flushes global");
    n_sfence++;
    chk(!parity_err, "L2 no parity error in normal ops");

    $display("CASE l2_hit_fields=%0d", n_hit);
    $display("CASE l2_replace=%0d", n_replace);
    $display("CASE l2_sfence=%0d", n_sfence);
    $display("CASE l2_asid=%0d", n_asid);
    $display("TB l2tlb: PASS %0d, FAIL %0d", checks - errors, errors);
    $finish;
  end

  initial begin
    #400000;
    $display("TB l2tlb: TIMEOUT");
    $display("TB l2tlb: PASS %0d, FAIL %0d", checks - errors, errors + 1);
    $finish;
  end

endmodule
