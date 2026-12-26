// tb_mac_fwd.sv — MAC 累加数读口（读组 7）的 **w4 同拍前递** 定向 TB（I-639）
//
// 背景（P0）：XTheadMac 的累加数（第三源）在读**组 7**（`core_top` 的
// `.issue_c_i(rd_data[7][1])`）。`exec_top` 的 w4 同拍前递原先只做读组 0..2
// （`rd_mul_hit` 的 `g < 3`，那只是"早唤醒只开 ALU 分区"的负载优化）。
// 累加数早唤醒（`MUL_ACC_WAKE=1`）让 MAC 可以在生产者**发射后 3 拍**发射 ——
// 那一拍 w4 正在写、PRF 阵列还是旧值，读组 7 不给前递 ⇒ **静默读旧值**
// （CoreMark 带 `th.mac`：crc 0x26ef、retired 分叉 +2,367）。
//
// 本 TB 钉住的属性（最小、可变异）：
//   准备：经 **w4**（`mdu_wb_*`，本层唯一能驱动的写口）把 preg P 写成 OLD；
//   P4  读组 7 在**没有** w4 写时 ⇒ 阵列值（不误前递）；
//   P1  读组 7 src1 与 w4 写**同拍**命中同一 preg ⇒ 必须等于 **w4 新值**（本修）；
//   P2  读组 0（`g<3`，原本就前递）同拍命中 ⇒ 同上（防回归）；
//   P3  读组 5 同拍命中 ⇒ 仍是**阵列旧值**（证明只放开组 7，没有全放开）；
//   P5  w4 写**别的** preg ⇒ 读组 7 不得前递（tag 必须匹配）。
//
// 变异（必须红）：把 `rd_mul_hit` 的组掩码改回 `g < 3` ⇒ P1 得阵列旧值 ⇒ FAIL。
//
// 判据：TB mac_fwd: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_mac_fwd;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_exec_pkg::*;

  int checks = 0;
  int errors = 0;

  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      if (errors < 20) $display("FAIL %s", nm);
    end
  endtask

  logic clk = 1'b0;
  always #1 clk = ~clk;

  logic rst_n;

  logic [PRF_RD_GROUPS-1:0]                     rd_en;
  logic [PRF_RD_GROUPS-1:0][1:0][PREG_W-1:0]    rd_addr;
  logic [PRF_RD_GROUPS-1:0][1:0][63:0]          rd_data;

  logic              flush;
  logic [ROB_W-1:0]  flush_tag;
  logic [255:0]      wb_dead_tag;
  logic              mdu_wb_valid;
  wb_pkt_t           mdu_wb;

  // 只接本 TB 用到的口；其余输入悬空（2 态 = 0）
  openpif_exec_top dut (
      .clk_i          (clk),
      .rst_n_i        (rst_n),
      .rd_en_i        (rd_en),
      .rd_addr_i      (rd_addr),
      .rd_data_o      (rd_data),
      .flush_i        (flush),
      .flush_tag_i    (flush_tag),
      .wb_dead_tag_i  (wb_dead_tag),
      .mdu_wb_valid_i (mdu_wb_valid),
      .mdu_wb_i       (mdu_wb)
  );

  localparam logic [PREG_W-1:0] P   = PREG_W'(37);
  localparam logic [PREG_W-1:0] Q   = PREG_W'(38);
  localparam logic [63:0]       OLD = 64'hAAAA_0000_0000_000A;
  localparam logic [63:0]       NEW = 64'hBBBB_0000_0000_000B;

  task automatic end_cycle();
    @(posedge clk);
    #1;
  endtask

  task automatic clear_all();
    rd_en            = '0;
    rd_addr          = '0;
    flush            = 1'b0;
    flush_tag        = '0;
    wb_dead_tag      = '0;
    mdu_wb_valid     = 1'b0;
    mdu_wb           = '0;
    mdu_wb.valid     = 1'b0;
    mdu_wb.is_fp     = 1'b0;
    mdu_wb.fflags    = '0;
    mdu_wb.exception = 1'b0;
    mdu_wb.exc_cause = EXC_NONE;
  endtask

  // 经 w4 写一笔（dst, data, rob_tag）
  task automatic w4_write(input logic [PREG_W-1:0] dst, input logic [63:0] dat,
                          input logic [ROB_W-1:0] tag);
    mdu_wb_valid    = 1'b1;
    mdu_wb.valid    = 1'b1;
    mdu_wb.dst_preg = dst;
    mdu_wb.data     = dat;
    mdu_wb.rob_tag  = tag;
  endtask

  initial begin
    rst_n = 1'b0;
    clear_all();
    repeat (3) @(posedge clk);
    #1 rst_n = 1'b1;
    end_cycle();

    // ---- 准备：w4 把 P 写成 OLD（无读）------------------------------------
    w4_write(P, OLD, ROB_W'(10));
    end_cycle();
    clear_all();
    end_cycle();

    // =====================================================================
    // P4：没有 w4 写时，读组 7 读到阵列值 OLD（不误前递）
    // =====================================================================
    rd_en[7] = 1'b1;  rd_addr[7][1] = P;
    #0.1;
    chk(rd_data[7][1] === OLD, "P4: g7 without w4 write reads the array (no false forward)");
    $display("[mac_fwd] t=%0t P4 read=%016x array_old=%016x", $time, rd_data[7][1], OLD);
    end_cycle();
    clear_all();
    end_cycle();

    // =====================================================================
    // P1/P2/P3：同一拍 w4 写 P=NEW，同时读 P（g7 src1 / g0 src0 / g5 src0）
    // =====================================================================
    w4_write(P, NEW, ROB_W'(11));
    rd_en[7] = 1'b1;  rd_addr[7][1] = P;
    rd_en[0] = 1'b1;  rd_addr[0][0] = P;
    rd_en[5] = 1'b1;  rd_addr[5][0] = P;
    #0.1;
    chk(rd_data[7][1] === NEW, "P1: g7 src1 must forward w4 (MAC accum read port)");
    $display("[mac_fwd] t=%0t P1 read=%016x array_old=%016x w4_new=%016x", $time, rd_data[7][1], OLD, NEW);
    chk(rd_data[0][0] === NEW, "P2: g0 src0 (g<3) forwards w4 (no regression)");
    $display("[mac_fwd] t=%0t P2 g0s0 read=%016x w4_new=%016x", $time, rd_data[0][0], NEW);
    // P3 判据（只许变强）：组 5 不是 (7,1) 前递范围 ⇒ 必须是阵列旧值
    chk(rd_data[5][0] === OLD, "P3: g5 must stay the array old value (only (7,1) opened)");
    $display("[mac_fwd] t=%0t P3 g5s0 read=%016x array_old=%016x", $time, rd_data[5][0], OLD);
    if (rd_data[5][0] !== OLD)
      $display("[mac_fwd] NOTE: g5 read %016x (expected OLD=%016x: only group 7 opened)",
               rd_data[5][0], OLD);
    end_cycle();
    clear_all();
    end_cycle();

    // =====================================================================
    // P5：w4 写**别的** preg（Q）时，读组 7 读 P 不得前递
    // =====================================================================
    w4_write(Q, OLD, ROB_W'(12));
    rd_en[7] = 1'b1;  rd_addr[7][1] = P;
    #0.1;
    chk(rd_data[7][1] === NEW, "P5: g7 must not forward when w4 writes another preg");
    $display("[mac_fwd] t=%0t P5 read=%016x prf_value=%016x (w4 wrote Q)", $time, rd_data[7][1], NEW);
    end_cycle();
    clear_all();

    chk(1'b1, "done");
    $display("TB mac_fwd: PASS %0d, FAIL %0d", checks, errors);
    if (errors != 0) $fatal(1, "tb_mac_fwd failed");
    $finish;
  end

endmodule
