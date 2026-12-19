// tb_iq_store_order.sv — MEM IQ 保守内存序（STORE_ORDER）单元 TB
//
// 覆盖：更老 store 未发射时 load 不被放行；store 被唤醒后仍压住 load；store 发射后
//       load 立即放行；flush 清掉更老 store 后新的 load 不被旧状态卡住；
//       **AMO/LR/SC 的读旧值同样算"读者"**（I-82：AMO 在 decode 里 is_store=1，若门
//       只挡 !is_store，amoswap 的读旧值会越过尚未进 SQ 的更老 store，读到 0）。
//
// 变异检查：`MUT=no-store-order bash verification/tb/unit/issue/run.sh tb_iq_store_order` 用
// `-DTB_IQ_MUT_NO_GATE` 把 DUT 的 STORE_ORDER 置 0，本 TB 必须 FAIL（否则用例无鉴别力）。
//
// 背景：本设计没有 MDP，store 的地址/数据要等 LSU 发射后才进 SQ。若 load 越过更老
// 的 store，它会读不到该 store 的数据（I-30 实测 0x800034c0 的 load 越过
// 0x800034c4 的 store，读到 0x4b8a 而非 0x4bac）。STORE_ORDER 是 memory.md §4
// 的 conservative 回退：用 dispatch 顺序键（程序序）阻塞 load。
`timescale 1ns/1ps
module tb_iq_store_order;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_issue_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic [5:0]            disp_valid;
  iq_entry_t [5:0]       disp_entry;
  iq_sb_t [5:0]          disp_sb;
  logic [5:0][0:0]       disp_sel;
  logic [5:0][0:0]       disp_pred;
  logic [7:0][8:0]       wake_tag;
  logic [7:0]            wake_ok;
  logic                  flush_valid;
  logic [7:0]            flush_tag;
  logic [6:0]            free_o;
  logic [1:0]            issue_valid;
  logic [1:0]            issue_ready;
  logic [1:0][7:0]       issue_tag;
  iq_entry_t [1:0]       issue_entry;
  logic [1:0][0:0]       issue_sel;
  logic [1:0][0:0]       issue_pred;

`ifdef TB_IQ_MUT_NO_GATE
  localparam bit STORE_ORDER_PAR = 1'b0;   // 变异体：门控关闭，用例必须 FAIL
`else
  localparam bit STORE_ORDER_PAR = 1'b1;
`endif

  openpif_iq_part #(.DEPTH(96), .AW(7), .RP(2),
                    .SEL_W(1), .SEL_EN(1'b0),
                    .STORE_ORDER(STORE_ORDER_PAR)) dut (
      .clk_i          (clk),
      .rst_n          (rst_n),
      .disp_valid_i   (disp_valid),
      .disp_entry_i   (disp_entry),
      .disp_sb_i      (disp_sb),
      .disp_sel_i     (disp_sel),
      .disp_pred_i    (disp_pred),
      .wake_tag_i     (wake_tag),
      .wake_ok_i      (wake_ok),
      .wake_early_i   (1'b0), .wake_e2_ok_i (2'd0), .wake_e2_tag_i ('0),
      .flush_valid_i  (flush_valid),
      .flush_tag_i    (flush_tag),
      .free_o         (free_o),
      .issue_valid_o  (issue_valid),
      .issue_ready_i  (issue_ready),
      .issue_tag_o    (issue_tag),
      .issue_entry_o  (issue_entry),
      .issue_sel_o    (issue_sel),
      .issue_pred_o   (issue_pred)
  );

  function automatic iq_entry_t mk(input logic [7:0] tag, input logic is_store,
                                   input logic rdy,
                                   input amo_op_e amo = AMO_NONE);
    iq_entry_t e;
    e = '0;
    e.valid       = 1'b1;
    e.rob_tag     = tag;
    e.is_store    = is_store;
    // AMO 在 decode 里同时 is_load=1（读旧值）与 is_store=1（写回）
    e.is_load     = !is_store || (amo != AMO_NONE);
    e.amo_op      = amo;
    // 三个源同 preg：一次 wake 广播即把该 store 变就绪（与 IQ 的广播语义一致）
    e.src_ready   = rdy ? 3'b111 : 3'b110;
    e.src_preg[0] = 9'd5;
    e.src_preg[1] = 9'd5;
    e.src_preg[2] = 9'd5;
    return e;
  endfunction

  task automatic idle();
    disp_valid  = '0;
    disp_entry  = '0;
    wake_ok     = '0;
    wake_tag    = '0;
    flush_valid = 1'b0;
    flush_tag   = '0;
    issue_ready = 2'b11;
    @(negedge clk);
  endtask

  task automatic flush_all();
    disp_valid = '0; issue_ready = 2'b00; wake_ok = '0;
    flush_valid = 1'b1; flush_tag = 8'd255;
    @(negedge clk);
    flush_valid = 1'b0;
    @(negedge clk);
  endtask

  initial begin
    disp_valid  = '0;
    disp_entry  = '0;
    disp_sb     = '0;
    disp_sel    = '0;
    disp_pred   = '0;
    wake_tag    = '0;
    wake_ok     = '0;
    flush_valid = 1'b0;
    flush_tag   = '0;
    issue_ready = 2'b00;

    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // ---- 1) 更老 store（未就绪）+ 更年轻 load（就绪）：load 不得放行 ----------
    flush_all();
    disp_valid[0] = 1'b1;
    disp_entry[0] = mk(8'd10, 1'b1, 1'b0);   // store, 源未就绪
    disp_valid[1] = 1'b1;
    disp_entry[1] = mk(8'd11, 1'b0, 1'b1);   // load, 就绪
    issue_ready   = 2'b00;
    @(negedge clk);
    disp_valid = '0;
    chk(issue_valid == 2'b00, "younger load not granted behind unissued older store");

    // ---- 2) 唤醒 store：store 被选中，load 仍被压住 ---------------------------
    wake_ok[0]  = 1'b1;
    wake_tag[0] = 9'd5;
    @(negedge clk);
    wake_ok = '0;
    chk(issue_valid[0] && issue_tag[0] == 8'd10, "older store selected once ready");
    chk(!issue_valid[1], "load still blocked while older store unissued");

    // ---- 3) 放行 store：下一拍 load 立即可以发射 -----------------------------
    issue_ready = 2'b11;
    @(negedge clk);
    issue_ready = 2'b00;
    @(negedge clk);
    chk(issue_valid[0] && issue_tag[0] == 8'd11, "load issues once older store issued");

    // ---- 4) flush 清掉更老 store 后，新 load 不被旧状态卡住 -------------------
    flush_all();
    disp_valid[0] = 1'b1;
    disp_entry[0] = mk(8'd40, 1'b1, 1'b0);   // 更老 store（未就绪）
    @(negedge clk);
    disp_valid = '0;
    chk(issue_valid == 2'b00, "store unissued blocks any load");
    flush_valid = 1'b1;
    flush_tag   = 8'd39;                     // 清掉 tag40（更年轻的都清）
    @(negedge clk);
    flush_valid = 1'b0;
    @(negedge clk);
    disp_valid[0] = 1'b1;
    disp_entry[0] = mk(8'd41, 1'b0, 1'b1);   // 新的 load
    issue_ready   = 2'b01;
    @(negedge clk);
    disp_valid  = '0;
    issue_ready = 2'b00;
    chk(issue_valid[0] && issue_tag[0] == 8'd41, "flushed older store does not wedge the gate");

    // ---- 5) I-82：更老 store（未就绪）+ 更年轻 AMO（就绪）→ AMO 的读不得放行 ----
    // AMO 在 decode 里 is_store=1；旧门只挡 !is_store，这里 AMO 会立刻被放行，
    // 越过尚未进 SQ 的 store 读 L1D 旧值（实测 amoswap.w 读到 0）。
    flush_all();
    disp_valid[0] = 1'b1;
    disp_entry[0] = mk(8'd50, 1'b1, 1'b0, AMO_NONE);   // 更老 sd，源未就绪
    disp_valid[1] = 1'b1;
    disp_entry[1] = mk(8'd51, 1'b1, 1'b1, AMO_ADD);    // 更年轻 amoadd.w（读旧值）
    issue_ready   = 2'b00;
    @(negedge clk);
    disp_valid = '0;
    chk(issue_valid == 2'b00, "younger AMO read not granted behind unissued older store");

    // 唤醒 store：store 被选中，AMO 仍被压住
    wake_ok[0]  = 1'b1;
    wake_tag[0] = 9'd5;
    @(negedge clk);
    wake_ok = '0;
    chk(issue_valid[0] && issue_tag[0] == 8'd50, "older store selected once ready (AMO case)");
    chk(!issue_valid[1], "AMO still blocked while older store unissued");

    // 放行 store：下一拍 AMO 才可发射（此时 store 已进 SQ，转发 CAM 可见）
    issue_ready = 2'b11;
    @(negedge clk);
    issue_ready = 2'b00;
    @(negedge clk);
    chk(issue_valid[0] && issue_tag[0] == 8'd51, "AMO issues once older store entered SQ");

    // ---- 6) 只有更年轻的 store 在 IQ 时，AMO 不受影响（不过度阻塞） ----------
    flush_all();
    disp_valid[0] = 1'b1;
    disp_entry[0] = mk(8'd60, 1'b1, 1'b1, AMO_SWAP);   // AMO，就绪
    disp_valid[1] = 1'b1;
    disp_entry[1] = mk(8'd61, 1'b1, 1'b0, AMO_NONE);   // 更年轻 store，未就绪
    issue_ready   = 2'b00;
    @(negedge clk);
    disp_valid = '0;
    chk(issue_valid[0] && issue_tag[0] == 8'd60,
        "AMO issues when only younger stores are in IQ");

    $display("PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors != 0) $fatal(1, "tb_iq_store_order failed");
    $finish;
  end

endmodule
