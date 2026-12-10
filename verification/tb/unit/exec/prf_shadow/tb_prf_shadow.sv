// tb_prf_shadow.sv — openpif_prf_shadow 的定向单元（I-633 回归）
//
// 验证 `fwd_ok` 的 `g != 3` 例外（与 exec_top 的 rd_fwd_hit 同口径），以及
// 第三源读口（rp7.s1）仍在检查范围内：
//   +case=0  g=3 读旧值时 w5 写同 preg      → 必须**不报**（合法旧读者）
//   +case=1  g=0 读到旧值而 w5 写同 preg    → 必须**报** BYPASS-MISMATCH（真 stale）
//   +case=2  g=7 s1（第三源）读到 w5 新值   → 必须**不报**（前递正确）
//   +case=3  g=7 s1 读到旧值而 w5 写同 preg → 必须**报**（第三源口未被放过）
//
// 判据由 tests/cust_ext 之外的本目录 run.sh 执行：case 0/2 退出码 0；case 1/3 非 0。
`timescale 1ns/1ps
module tb_prf_shadow;
  import openpif_params_pkg::*;
  import openpif_exec_pkg::*;

  logic clk = 1'b0;
  always #1 clk = ~clk;

  logic rst_n;
  logic [PRF_INT_WR_PORTS-1:0]              int_wr_en;
  logic [PRF_INT_WR_PORTS-1:0][PREG_W-1:0]  int_wr_addr;
  logic [PRF_INT_WR_PORTS-1:0][63:0]        int_wr_data;
  logic [PRF_INT_WR_PORTS-1:0][ROB_W-1:0]   int_wr_tag;

  logic [PRF_RD_GROUPS-1:0]                 rd_en;
  logic [PRF_RD_GROUPS-1:0][1:0][PREG_W-1:0] rd_addr;
  logic [PRF_RD_GROUPS-1:0][1:0][63:0]      rd_data;

  logic [1:0]                               e2_wb_valid;
  logic [1:0][PREG_W-1:0]                   e2_wb_preg;
  logic [1:0][63:0]                         e2_wb_data;

  logic [PRF_FP_WR_PORTS-1:0]               fp_wr_en;
  logic [PRF_FP_WR_PORTS-1:0][FP_PREG_W-1:0] fp_wr_addr;
  logic [PRF_FP_WR_PORTS-1:0][63:0]         fp_wr_data;
  logic [PRF_FP_WR_PORTS-1:0][ROB_W-1:0]    fp_wr_tag;
  logic [PRF_FP_RD_PORTS-1:0]               fp_rd_en;
  logic [PRF_FP_RD_PORTS-1:0][FP_PREG_W-1:0] fp_rd_addr;
  logic [PRF_FP_RD_PORTS-1:0][63:0]         fp_rd_data;

  openpif_prf_shadow #(
      .LD_USE_BYPASS (1'b1),
      .MUL_W4_FWD    (1'b0)
  ) dut (
      .clk_i          (clk),
      .rst_n_i        (rst_n),
      .int_wr_en_i    (int_wr_en),
      .int_wr_addr_i  (int_wr_addr),
      .int_wr_data_i  (int_wr_data),
      .int_wr_tag_i   (int_wr_tag),
      .rd_en_i        (rd_en),
      .rd_addr_i      (rd_addr),
      .rd_data_i      (rd_data),
      .e2_wb_valid_i  (e2_wb_valid),
      .e2_wb_preg_i   (e2_wb_preg),
      .e2_wb_data_i   (e2_wb_data),
      .fp_wr_en_i     (fp_wr_en),
      .fp_wr_addr_i   (fp_wr_addr),
      .fp_wr_data_i   (fp_wr_data),
      .fp_wr_tag_i    (fp_wr_tag),
      .fp_rd_en_i     (fp_rd_en),
      .fp_rd_addr_i   (fp_rd_addr),
      .fp_rd_data_i   (fp_rd_data)
  );

  int caseid;
  initial if (!$value$plusargs("case=%d", caseid)) caseid = 0;

  logic [PREG_W-1:0] P;
  initial P = PREG_W'(5);

  task automatic clr();
    int_wr_en = '0; int_wr_addr = '0; int_wr_data = '0; int_wr_tag = '0;
    rd_en = '0; rd_addr = '0; rd_data = '0;
    e2_wb_valid = '0; e2_wb_preg = '0; e2_wb_data = '0;
    fp_wr_en = '0; fp_wr_addr = '0; fp_wr_data = '0; fp_wr_tag = '0;
    fp_rd_en = '0; fp_rd_addr = '0; fp_rd_data = '0;
  endtask

  initial begin
    rst_n = 1'b0;
    clr();
    repeat (2) @(posedge clk);
    #1 rst_n = 1'b1;

    // 预写 preg 5 = 0x1111（影子从此有"最近写值"）
    int_wr_en[5] = 1'b1; int_wr_addr[5] = P; int_wr_data[5] = 64'h1111;
    #1 @(posedge clk);
    clr();

    // 被测拍：w5 写 preg 5 = 0xAAAA，同时一个读口读 preg 5
    int_wr_en[5] = 1'b1; int_wr_addr[5] = P; int_wr_data[5] = 64'hAAAA;
    case (caseid)
      0: begin  // g=3 旧读者（合法，不得报）
        rd_en[3] = 1'b1; rd_addr[3][0] = P; rd_data[3][0] = 64'h1111;
      end
      1: begin  // g=0 旧值 + w5 同拍写（必须报 BYPASS-MISMATCH）
        rd_en[0] = 1'b1; rd_addr[0][0] = P; rd_data[0][0] = 64'h1111;
      end
      2: begin  // g=7 s1 第三源口，读到前递新值（不得报）
        rd_en[7] = 1'b1; rd_addr[7][1] = P; rd_data[7][1] = 64'hAAAA;
      end
      3: begin  // g=7 s1 第三源口，读到旧值（必须报）
        rd_en[7] = 1'b1; rd_addr[7][1] = P; rd_data[7][1] = 64'h1111;
      end
      default: ;
    endcase
    #1 @(posedge clk);
    clr();
    repeat (2) @(posedge clk);
    $display("TB prf_shadow case=%0d: done (no assertion)", caseid);
    $finish;
  end
endmodule
