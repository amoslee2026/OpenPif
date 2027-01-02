// =============================================================================
// tb_openpif_pic_top — PIC（PLIC + CLINT + AXI4 从口）单元测试
//
// 覆盖（spec/ip/interrupt_bus.md §4.2 I-01…I-11，加本波 AXI/端口约定）:
//   T1  复位值：PRIO/IP/IE/TH/CLAIM=0、S_PER=0、CMP=全 1、irq_o=0、par=0
//   T2  优先级与阈值门控：prio>TH 才请求；TH=0 全放行
//   T3  仲裁：高优先级先胜；同优先级 ID 小者胜；prio=0 永不参与
//   T4  claim/complete：claim 清 pending + 屏蔽；claim→complete 幂等回读同一 ID；complete 后
//       电平源重新挂起；撤电平后回落
//   T5  脉冲源：上升沿锁存、claim 清锁存、无新沿不重触发
//   T6  PLIC_IP 双语义：写 1 置软件 pending；写 0 清软件 pending；写 1 同时
//       W1C 清脉冲锁存（两条路径可分别观测）
//   T7  每目标独立 IE/TH：S 目标使能不影响 M；S claim 独立 offset 0x201004
//   T8  多 hart：同源只允许第一个 claim 者拿 ID；complete 后另一 hart 可 claim
//   T9  CLINT：MSIP/SSIP bit0 与高位读 0、CLINTEE 门控、MTIMECMP 比较与撤销、
//       MTIME 只读且随 sys_cnt 单调、STIMECMP 的 CLINTEE & ~STCE 双重门控
//   T10 路由：irq_o 每核 6 位 {st,ss,se,mt,ms,me} 不串扰
//   T11 AXI/权限：窗口外 DECERR、非字对齐/非 4 B SLVERR、S_PER=0 时 S 拒
//       PRIO/IP/IE、CTRL 恒拒 S、U 全拒；读 TH 不产生 claim（精确偏移）
//   T12 负向自检：比较器必须能判失配
//   T13 高源号（跨 IP/IE 字，N_SRC=1024 全宽）
//   T14 TEE secure 分组：secure 源不得下到 S 目标（写被吞 + CFG_VIOL + W1C）
//   T15 TEE 目标 hart 过滤：SRC_HMASK 把源只送到指定 hart
//   T16 TEE 安全寄存器奇偶失败：失效关闭（中断被屏蔽）+ 粘滞指示 + W1C
//
// 运行: bash verification/tb/unit/pic/run.sh
// @spec-ref spec/ip/interrupt_bus.md §1.4 §1.5 §3.1 §4.2
// @spec-ref spec/design/assumptions.md#A-19 #A-175
// @agent-caution: 源输入在 PLIC 内做 2FF 同步，置电平后至少等 3 拍再看 pending；
//   寄存器写在时钟沿提交，读为组合读 + 1 拍响应。
// =============================================================================

`timescale 1ns/1ps

module tb_openpif_pic_top;

  localparam int  N_CORES = 2;
  localparam int  N_SRC   = 1024;
  localparam logic [31:0] PLIC_BASE  = 32'h0C00_0000;
  localparam logic [31:0] CLINT_BASE = 32'h0200_0000;

  localparam logic [1:0] M = 2'b11;
  localparam logic [1:0] S = 2'b01;
  localparam logic [1:0] U = 2'b00;

  localparam logic [1:0]  R_SLVERR = 2'b10;
  localparam logic [1:0]  R_DECERR = 2'b11;

  // PLIC 窗口内偏移
  localparam logic [31:0] O_IP     = 32'h0000_1000;
  localparam logic [31:0] O_EN     = 32'h0000_2000;
  localparam logic [31:0] O_EN_S   = 32'h0000_2080;
  localparam logic [31:0] O_EN_H1  = 32'h0000_2100;
  localparam logic [31:0] O_CTRL   = 32'h001F_FFFC;
  localparam logic [31:0] O_MTH    = 32'h0020_0000;
  localparam logic [31:0] O_MCLAIM = 32'h0020_0004;
  localparam logic [31:0] O_STH    = 32'h0020_1000;
  localparam logic [31:0] O_SCLAIM = 32'h0020_1004;
  localparam logic [31:0] O_H1MTH  = 32'h0020_2000;
  localparam logic [31:0] O_H1MCLM = 32'h0020_2004;
  // TEE 扩展块（`TEE_EXT=1`）
  localparam logic [31:0] O_TEE_SEC  = 32'h0018_0000;
  localparam logic [31:0] O_TEE_HM   = 32'h0018_1000;
  localparam logic [31:0] O_TEE_CTRL = 32'h0018_2000;
  localparam logic [31:0] O_TEE_STAT = 32'h0018_2004;

  integer errors;
  integer n_check;
  bit     quiet_chk = 1'b0;

  // ---------------------------------------------------------------------------
  // DUT / AXI
  // ---------------------------------------------------------------------------
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  logic [3:0]  awid,  arid;
  logic [31:0] awaddr, araddr;
  logic [7:0]  awlen, arlen;
  logic [2:0]  awsize, arsize;
  logic [1:0]  awburst, arburst;
  logic [2:0]  awprot, arprot;
  logic [1:0]  awuser, aruser;
  logic        awvalid, arvalid, wvalid, bready, rready;
  logic [31:0] wdata;
  logic [3:0]  wstrb;
  logic        wlast;
  logic [3:0]  bid, rid;
  logic [1:0]  bresp, rresp;
  logic        bvalid, rvalid, rlast;
  logic [31:0] rdata;
  logic        awready, arready, wready;

  logic [N_SRC-1:0] src, src_pulse;
  logic [63:0]      sys_cnt;
  logic [N_CORES-1:0] clint_ee, stce;
  logic [6*N_CORES-1:0] irq_o;
  logic             par_violation;

  always_ff @(posedge clk) begin
    if (!rst_n) sys_cnt <= 64'd0;
    else        sys_cnt <= sys_cnt + 64'd1;
  end

  openpif_pic_top #(
    .N_CORES        (N_CORES),
    .N_SRC          (N_SRC),
    .ADDR_W         (32),
    .ID_W           (4),
    .PLIC_BASE      (PLIC_BASE),
    .CLINT_BASE     (CLINT_BASE),
    .MTIME_INTERNAL (1'b0),
    .USE_AXUSER     (1'b1),
    .TEE_EXT        (1'b1)
  ) dut (
    .clk (clk), .rst_n (rst_n),
    .s_axi_awid (awid), .s_axi_awaddr (awaddr), .s_axi_awlen (awlen),
    .s_axi_awsize (awsize), .s_axi_awburst (awburst), .s_axi_awprot (awprot),
    .s_axi_awuser (awuser), .s_axi_awvalid (awvalid), .s_axi_awready (awready),
    .s_axi_wdata (wdata), .s_axi_wstrb (wstrb), .s_axi_wlast (wlast),
    .s_axi_wvalid (wvalid), .s_axi_wready (wready),
    .s_axi_bid (bid), .s_axi_bresp (bresp), .s_axi_bvalid (bvalid),
    .s_axi_bready (bready),
    .s_axi_arid (arid), .s_axi_araddr (araddr), .s_axi_arlen (arlen),
    .s_axi_arsize (arsize), .s_axi_arburst (arburst), .s_axi_arprot (arprot),
    .s_axi_aruser (aruser), .s_axi_arvalid (arvalid), .s_axi_arready (arready),
    .s_axi_rid (rid), .s_axi_rdata (rdata), .s_axi_rresp (rresp),
    .s_axi_rlast (rlast), .s_axi_rvalid (rvalid), .s_axi_rready (rready),
    .src_i (src), .src_pulse_i (src_pulse), .sys_cnt_i (sys_cnt),
    .clint_ee_i (clint_ee), .stce_i (stce),
    .irq_o (irq_o), .par_violation_o (par_violation)
  );

  // ---------------------------------------------------------------------------
  // 检查器
  // ---------------------------------------------------------------------------
  task automatic chk(input logic cond, input string msg);
    n_check = n_check + 1;
    if (cond !== 1'b1) begin
      errors = errors + 1;
      $display("  [FAIL] %s (t=%0t)", msg, $time);
    end
  endtask

  task automatic chk_eq(input logic [31:0] got, input logic [31:0] exp,
                        input string msg);
    n_check = n_check + 1;
    if (got !== exp) begin
      errors = errors + 1;
      if (!quiet_chk)
        $display("  [FAIL] %s: got=0x%08x exp=0x%08x (t=%0t)",
                 msg, got, exp, $time);
    end
  endtask

  task automatic wait_n(input int n);
    repeat (n) @(negedge clk);
  endtask

  // AXI 单拍 BFM / 寄存器封装（见同目录 pic_axi_bfm.svh）
  `include "pic_axi_bfm.svh"

  // ---------------------------------------------------------------------------
  // 主流程
  // ---------------------------------------------------------------------------
  logic [31:0] d, d2;
  logic [63:0] cnt0;
  logic [1:0]  rs;
  integer      saved;

  initial begin
    errors = 0;
    n_check = 0;
    do_reset;

    // =======================================================================
    // T1 复位值
    // =======================================================================
    $display("[T1] reset values");
    rd_exp(plic(O_IP),         32'h0, "T1 IP reset 0");
    rd_exp(plic(o_prio(1)),    32'h0, "T1 PRIO1 reset 0");
    rd_exp(plic(O_EN),         32'h0, "T1 IE M reset 0");
    rd_exp(plic(O_EN_S),       32'h0, "T1 IE S reset 0");
    rd_exp(plic(O_MTH),        32'h0, "T1 MTH reset 0");
    rd_exp(plic(O_MCLAIM),     32'h0, "T1 MCLAIM reset 0");
    rd_exp(plic(O_CTRL),       32'h0, "T1 S_PER reset 0");
    rd_exp(clint(32'h0),       32'h0, "T1 MSIP0 reset 0");
    rd_exp(clint(32'h4000),    32'hFFFF_FFFF, "T1 MTIMECMP0L reset all-1");
    rd_exp(clint(32'h4004),    32'hFFFF_FFFF, "T1 MTIMECMP0H reset all-1");
    rd_exp(clint(32'hD000),    32'hFFFF_FFFF, "T1 STIMECMP0L reset all-1");
    chk(irq_o === '0, "T1 irq_o low after reset");
    chk(par_violation === 1'b0, "T1 par_violation tied 0");

    // =======================================================================
    // T2 优先级 / 阈值门控
    // =======================================================================
    $display("[T2] priority > threshold gating");
    wr32(plic(o_prio(1)), 32'd5);
    wr32(plic(O_EN), 32'h0000_0002);
    wr32(plic(O_MTH), 32'd5);
    wr32(plic(O_IP), 32'h0000_0002);
    wait_n(2);
    chk(irq_o[0] === 1'b0, "T2 prio == TH must not request");
    wr32(plic(O_MTH), 32'd4);
    wait_n(2);
    chk(irq_o[0] === 1'b1, "T2 prio > TH requests");
    rd32(plic(O_MCLAIM), d);
    chk_eq(d, 32'd1, "T2 claim returns source 1");
    wr32(plic(O_MCLAIM), 32'd1);
    wr32(plic(O_MTH), 32'd0);

    // =======================================================================
    // T3 仲裁顺序
    // =======================================================================
    $display("[T3] arbitration: prio then ID");
    do_reset;
    wr32(plic(o_prio(1)), 32'd5);
    wr32(plic(o_prio(2)), 32'd9);
    wr32(plic(O_EN), 32'h0000_0006);
    wr32(plic(O_IP), 32'h0000_0006);
    wait_n(2);
    rd32(plic(O_MCLAIM), d);
    chk_eq(d, 32'd2, "T3 higher priority wins");
    wr32(plic(O_MCLAIM), 32'd2);
    wait_n(2);
    rd32(plic(O_MCLAIM), d);
    chk_eq(d, 32'd1, "T3 remaining source becomes claimable after complete");

    do_reset;
    wr32(plic(o_prio(3)), 32'd7);
    wr32(plic(o_prio(5)), 32'd7);
    wr32(plic(o_prio(4)), 32'd0);          // prio=0 永不参与
    wr32(plic(O_EN), 32'h0000_0038);
    wr32(plic(O_IP), 32'h0000_0038);
    wait_n(2);
    rd32(plic(O_MCLAIM), d);
    chk_eq(d, 32'd3, "T3 equal priority -> lowest ID; prio=0 excluded");

    // =======================================================================
    // T4 claim/complete 与电平源
    // =======================================================================
    $display("[T4] claim/complete with a level source");
    do_reset;
    wr32(plic(o_prio(4)), 32'd5);
    wr32(plic(O_EN), 32'h0000_0010);
    src[4] = 1'b1;
    wait_n(4);
    rd_exp(plic(O_IP), 32'h0000_0010, "T4 level source sets pending");
    rd32(plic(O_MCLAIM), d);
    chk_eq(d, 32'd4, "T4 claim returns level source");
    rd_exp(plic(O_IP), 32'h0, "T4 claim clears pending");
    chk(irq_o[0] === 1'b0, "T4 irq masked after claim");
    rd32(plic(O_MCLAIM), d);
    chk_eq(d, 32'd4, "T4 re-claim before complete returns same ID (idempotent window)");
    wr32(plic(O_MCLAIM), 32'd4);
    wait_n(2);
    rd_exp(plic(O_IP), 32'h0000_0010, "T4 complete re-arms the still-high level");
    chk(irq_o[0] === 1'b1, "T4 level re-raises irq after complete");
    src[4] = 1'b0;
    wait_n(4);
    chk(irq_o[0] === 1'b0, "T4 irq drops after level removed");

    // =======================================================================
    // T5 脉冲源
    // =======================================================================
    $display("[T5] pulse source latches and clears on claim");
    do_reset;
    src_pulse[6] = 1'b1;
    wr32(plic(o_prio(6)), 32'd3);
    wr32(plic(O_EN), 32'h0000_0040);
    src[6] = 1'b1;
    wait_n(2);
    src[6] = 1'b0;
    wait_n(4);
    rd_exp(plic(O_IP), 32'h0000_0040, "T5 pulse edge latched");
    rd32(plic(O_MCLAIM), d);
    chk_eq(d, 32'd6, "T5 claim returns pulse source");
    wr32(plic(O_MCLAIM), 32'd6);
    wait_n(4);
    rd_exp(plic(O_IP), 32'h0, "T5 no re-latch without a new edge");
    src[6] = 1'b1;
    wait_n(2);
    src[6] = 1'b0;
    wait_n(4);
    rd_exp(plic(O_IP), 32'h0000_0040, "T5 new edge re-latches");

    // =======================================================================
    // T6 PLIC_IP：写 1 置位 + W1C
    // =======================================================================
    $display("[T6] PLIC_IP write-1-set and W1C");
    do_reset;
    wr32(plic(O_IP), 32'h0000_0080);                 // bit7 = 1 -> set
    rd_exp(plic(O_IP), 32'h0000_0080, "T6 store 1 sets software pending");
    wr32(plic(O_IP), 32'h0000_0000);                 // 0 -> clear
    rd_exp(plic(O_IP), 32'h0, "T6 store 0 clears software pending");

    // 脉冲锁存后写 1：W1C 清锁存，同时置软件位；再写 0 归零
    src_pulse[8] = 1'b1;
    src[8] = 1'b1;
    wait_n(2);
    src[8] = 1'b0;
    wait_n(4);
    rd_exp(plic(O_IP), 32'h0000_0100, "T6 pulse pending before IP write");
    wr32(plic(O_IP), 32'h0000_0100);                 // W1C 锁存 + 置软件位
    rd_exp(plic(O_IP), 32'h0000_0100, "T6 write 1 keeps pending (software set)");
    wr32(plic(O_IP), 32'h0000_0000);                 // 清软件位
    rd_exp(plic(O_IP), 32'h0, "T6 write 0 clears it (W1C path proven)");
    wr32(plic(O_IP), 32'hFFFF_FFFF);                 // IP0 bit0 保留
    rd_exp(plic(O_IP), 32'hFFFF_FFFE, "T6 IP0 bit0 tied 0");
    wr32(plic(O_IP), 32'h0);

    // =======================================================================
    // T7 每目标独立 IE/TH（S 目标独立 offset）
    // =======================================================================
    $display("[T7] per-context IE/TH and S claim offset");
    do_reset;
    src[9] = 1'b1;                                   // 电平源
    wr32(plic(o_prio(9)), 32'd6);
    wr32(plic(O_EN_S), 32'h0000_0200);               // 仅 hart0 S 目标使能
    wr32(plic(O_STH), 32'd0);
    wait_n(4);
    chk(irq_o[0] === 1'b0, "T7 M target not enabled");
    chk(irq_o[3] === 1'b1, "T7 S target enabled raises se");
    rd32(plic(O_STH), d);
    chk_eq(d, 32'd0, "T7 STH readback");
    rd32(plic(O_SCLAIM), d);
    chk_eq(d, 32'd9, "T7 S claim at 0x201004 returns 9");
    rd32(plic(O_MCLAIM), d);
    chk_eq(d, 32'd0, "T7 M claim sees the global mask");
    wr32(plic(O_SCLAIM), 32'd9);
    src[9] = 1'b0;
    wait_n(4);
    chk(irq_o[3] === 1'b0, "T7 se drops after source removal");

    // =======================================================================
    // T8 多 hart：第一个 claim 者拿 ID
    // =======================================================================
    $display("[T8] multi-hart: only the first claimer gets the ID");
    do_reset;
    src[10] = 1'b1;
    wr32(plic(o_prio(10)), 32'd4);
    wr32(plic(O_EN), 32'h0000_0400);                 // hart0 M
    wr32(plic(O_EN_H1), 32'h0000_0400);              // hart1 M (ctx2)
    wait_n(4);
    chk(irq_o[0] === 1'b1 && irq_o[6] === 1'b1, "T8 both harts see the request");
    rd32(plic(O_MCLAIM), d);
    chk_eq(d, 32'd10, "T8 hart0 claim returns 10");
    rd32(plic(O_H1MCLM), d);
    chk_eq(d, 32'd0, "T8 hart1 claim blocked while hart0 owns it");
    wr32(plic(O_MCLAIM), 32'd10);
    wait_n(2);
    rd32(plic(O_H1MCLM), d);
    chk_eq(d, 32'd10, "T8 hart1 claims after hart0 completes");
    wr32(plic(O_H1MCLM), 32'd10);
    src[10] = 1'b0;
    wait_n(4);

    // =======================================================================
    // T9 CLINT
    // =======================================================================
    $display("[T9] CLINT msip/ssip/mtimecmp/stimecmp");
    do_reset;
    wr32(clint(32'h0), 32'h1);                       // MSIP hart0
    wr32(clint(32'h4), 32'h1);                       // MSIP hart1
    wait_n(1);
    chk(irq_o[1] === 1'b1, "T9 MSIP0 drives ms int");
    chk(irq_o[7] === 1'b1, "T9 MSIP1 drives hart1 ms int");
    rd_exp(clint(32'h0), 32'h1, "T9 MSIP0 bit0 readback");
    wr32(clint(32'h0), 32'hFFFF_FFFE);
    rd_exp(clint(32'h0), 32'h0, "T9 MSIP0 high bits tied 0, bit0 cleared");
    wr32(clint(32'h4), 32'h0);

    // SSIP + CLINTEE 门控
    wr32(clint(32'hC000), 32'h1);
    wait_n(2);
    chk(irq_o[4] === 1'b1, "T9 SSIP0 with CLINTEE=1 drives ss");
    clint_ee[0] = 1'b0;
    wait_n(3);
    chk(irq_o[4] === 1'b0, "T9 SSIP0 gated by CLINTEE");
    clint_ee[0] = 1'b1;
    wait_n(3);
    chk(irq_o[4] === 1'b1, "T9 CLINTEE=1 restores ss");
    wr32(clint(32'hC000), 32'h0);
    wait_n(2);

    // MTIME 只读 + 单调
    cnt0 = sys_cnt;
    rd32(clint(32'hBFF8), d);
    chk((d >= cnt0[31:0]) && (d <= (cnt0[31:0] + 32'd32)),
        "T9 MTIME low tracks sys_cnt");
    rd32(clint(32'hBFF8), d);
    wait_n(4);
    rd32(clint(32'hBFF8), d2);
    chk(d2 >= d, "T9 MTIME monotonic");
    cnt0 = sys_cnt;
    wr32(clint(32'hBFF8), 32'h1234_5678);
    rd32(clint(32'hBFF8), d);
    chk((d >= cnt0[31:0]) && (d <= (cnt0[31:0] + 32'd64)),
        "T9 MTIME write ignored");

    // MTIMECMP：已过期 -> MTIP；写更大值 -> 撤销
    rd32(clint(32'hBFF8), d);
    wr32(clint(32'h4000), d - 32'd4);                // 已经 <= mtime
    wr32(clint(32'h4004), 32'd0);
    wait_n(2);
    chk(irq_o[2] === 1'b1, "T9 mtime >= cmp raises mt");
    wr32(clint(32'h4000), d + 32'd100000);
    wait_n(2);
    chk(irq_o[2] === 1'b0, "T9 larger mtimecmp withdraws mt");
    rd_exp(clint(32'h4004), 32'h0, "T9 MTIMECMP0H readback");

    // STIMECMP：CLINTEE & ~STCE
    rd32(clint(32'hBFF8), d);
    wr32(clint(32'hD000), d - 32'd4);
    wr32(clint(32'hD004), 32'd0);
    wait_n(2);
    chk(irq_o[5] === 1'b1, "T9 stimecmp raises st when CLINTEE=1, STCE=0");
    stce[0] = 1'b1;
    wait_n(3);
    chk(irq_o[5] === 1'b0, "T9 STCE=1 masks st");
    stce[0] = 1'b0;
    wait_n(3);
    chk(irq_o[5] === 1'b1, "T9 STCE=0 restores st");

    // =======================================================================
    // T10 路由（每核 6 位不串扰；位序契约 {st,ss,se,mt,ms,me}）
    //   bit0=me bit1=ms bit2=mt bit3=se bit4=ss bit5=st
    // =======================================================================
    $display("[T10] irq_o packing {st,ss,se,mt,ms,me}");
    do_reset;

    // ---- ms (bit1) ----
    wr32(clint(32'h0), 32'h1);
    wait_n(1);
    chk(irq_o[5:0] === 6'b000010, "T10 core0 ms is bit1");
    chk(irq_o[11:6] === 6'b000000, "T10 core1 unaffected by core0 ms");
    wr32(clint(32'h0), 32'h0);
    wait_n(1);

    // ---- mt (bit2) ----
    rd32(clint(32'hBFF8), d);
    wr32(clint(32'h4000), d - 32'd4);
    wr32(clint(32'h4004), 32'd0);
    wait_n(1);
    chk(irq_o[5:0] === 6'b000100, "T10 mt is bit2 only");
    wr32(clint(32'h4000), 32'hFFFF_FFFF);
    wr32(clint(32'h4004), 32'hFFFF_FFFF);
    wait_n(1);

    // ---- ss (bit4)，CLINTEE=1 ----
    wr32(clint(32'hC000), 32'h1);
    wait_n(1);
    chk(irq_o[5:0] === 6'b010000, "T10 ss is bit4 only");
    wr32(clint(32'hC000), 32'h0);
    wait_n(1);

    // ---- st (bit5)，CLINTEE=1 & STCE=0 ----
    rd32(clint(32'hBFF8), d);
    wr32(clint(32'hD000), d - 32'd4);
    wr32(clint(32'hD004), 32'd0);
    wait_n(1);
    chk(irq_o[5:0] === 6'b100000, "T10 st is bit5 only");
    stce[0] = 1'b1;
    wait_n(2);
    chk(irq_o[5:0] === 6'b000000, "T10 STCE masks st bit");
    stce[0] = 1'b0;
    wr32(clint(32'hD000), 32'hFFFF_FFFF);
    wr32(clint(32'hD004), 32'hFFFF_FFFF);
    wait_n(1);

    // ---- me (bit0)：PLIC hart0 M 目标 ----
    wr32(plic(o_prio(1)), 32'd3);
    wr32(plic(O_EN), 32'h0000_0002);
    wr32(plic(O_IP), 32'h0000_0002);
    wait_n(1);
    chk(irq_o[5:0] === 6'b000001, "T10 me is bit0 only");
    rd32(plic(O_MCLAIM), d);
    chk_eq(d, 32'd1, "T10 me claim id");
    wr32(plic(O_MCLAIM), 32'd1);
    wait_n(1);

    // ---- se (bit3)：PLIC hart0 S 目标 ----
    wr32(plic(O_EN), 32'h0);                         // 关 M 目标，保证只剩 se
    wr32(plic(O_EN_S), 32'h0000_0002);
    wr32(plic(O_IP), 32'h0000_0002);
    wait_n(1);
    chk(irq_o[5:0] === 6'b001000, "T10 se is bit3 only");
    rd32(plic(O_SCLAIM), d);
    chk_eq(d, 32'd1, "T10 se claim id");
    wr32(plic(O_SCLAIM), 32'd1);
    wr32(plic(O_IP), 32'h0);
    wait_n(1);
    chk(irq_o[5:0] === 6'b000000, "T10 all interrupt bits low after cleanup");

    // =======================================================================
    // T11 AXI 响应与权限
    // =======================================================================
    $display("[T11] AXI errors and privilege");
    do_reset;
    axi_rd(32'h3000_0000, M, d, rs);
    chk(rs === R_DECERR, "T11 read outside windows -> DECERR");
    axi_wr(32'h3000_0000, 32'h1, 4'hF, M, rs);
    chk(rs === R_DECERR, "T11 write outside windows -> DECERR");
    axi_rd(plic(O_IP) + 32'h2, M, d, rs);
    chk(rs === R_SLVERR, "T11 misaligned read -> SLVERR");
    axi_wr(plic(O_IP) + 32'h2, 32'h1, 4'hF, M, rs);
    chk(rs === R_SLVERR, "T11 misaligned write -> SLVERR");

    // 读 TH 不得顺手 claim：CLAIM 只在 +0x0020_0004 命中
    wr32(plic(o_prio(11)), 32'd5);
    wr32(plic(O_EN), 32'h0000_0800);
    wr32(plic(O_IP), 32'h0000_0800);
    wait_n(2);
    rd32(plic(O_MTH), d);
    chk_eq(d, 32'd0, "T11 read TH returns threshold");
    rd_exp(plic(O_IP), 32'h0000_0800, "T11 reading TH does not claim");
    rd32(plic(O_MCLAIM), d);
    chk_eq(d, 32'd11, "T11 claim still available at exact CLAIM offset");
    wr32(plic(O_MCLAIM), 32'd11);

    // S_PER=0：S 态不能访问 PRIO/IP/IE；STH/SCLAIM 可以
    axi_rd(plic(o_prio(1)), S, d, rs);
    chk(rs === R_SLVERR, "T11 S_PER=0 denies S PRIO");
    axi_rd(plic(O_IP), S, d, rs);
    chk(rs === R_SLVERR, "T11 S_PER=0 denies S IP");
    axi_rd(plic(O_EN), S, d, rs);
    chk(rs === R_SLVERR, "T11 S_PER=0 denies S IE");
    axi_rd(plic(O_STH), S, d, rs);
    chk(rs === 2'b00, "T11 S_PER=0 allows S STH");
    axi_rd(plic(O_CTRL), S, d, rs);
    chk(rs === R_SLVERR, "T11 S always denied PLIC_CTRL");
    wr32(plic(O_CTRL), 32'h1);                       // M 放开 S
    rd_exp(plic(O_CTRL), 32'h1, "T11 S_PER write 1 readback");
    axi_rd(plic(O_IP), S, d, rs);
    chk(rs === 2'b00, "T11 S_PER=1 allows S IP");
    axi_rd(plic(O_EN), S, d, rs);
    chk(rs === 2'b00, "T11 S_PER=1 allows S IE");
    axi_rd(plic(O_CTRL), S, d, rs);
    chk(rs === R_SLVERR, "T11 S_PER=1 still denies S CTRL");
    wr32(plic(O_CTRL), 32'h0);
    // U 态全拒
    axi_rd(plic(O_STH), U, d, rs);
    chk(rs === R_SLVERR, "T11 U denied PLIC");
    axi_rd(clint(32'h0), U, d, rs);
    chk(rs === R_SLVERR, "T11 U denied CLINT");
    // S 态 CLINT：仅 SSIP/STIMECMP
    axi_rd(clint(32'h0), S, d, rs);
    chk(rs === R_SLVERR, "T11 S denied MSIP");
    axi_rd(clint(32'hC000), S, d, rs);
    chk(rs === 2'b00, "T11 S allowed SSIP");
    axi_rd(clint(32'hFFF8), S, d, rs);
    chk(rs === R_SLVERR, "T11 S denied STIME");

    // =======================================================================
    // T14 TEE secure 分组：secure 源不得下到 S 目标
    // =======================================================================
    $display("[T14] TEE secure grouping");
    do_reset;
    wr32(plic(O_TEE_SEC), 32'h0000_0020);            // source 5 = secure
    rd_exp(plic(O_TEE_SEC), 32'h0000_0020, "T14 secure bitmap readback");
    wr32(plic(O_TEE_CTRL), 32'h1);                   // TEE_EN
    wr32(plic(o_prio(5)), 32'd4);
    wr32(plic(O_EN_S), 32'h0000_0020);               // S 目标写 secure 源
    rd_exp(plic(O_EN_S), 32'h0, "T14 secure source blocked on S target");
    rd32(plic(O_TEE_STAT), d);
    chk(d[1] === 1'b1, "T14 CFG_VIOL recorded for secure S enable attempt");
    wr32(plic(O_TEE_STAT), 32'h2);                   // W1C
    rd_exp(plic(O_TEE_STAT), 32'h0, "T14 CFG_VIOL W1C clears");

    wr32(plic(O_EN), 32'h0000_0020);                 // M 目标允许
    src[5] = 1'b1;
    wait_n(4);
    chk(irq_o[0] === 1'b1, "T14 secure source reaches M target");
    chk(irq_o[3] === 1'b0, "T14 secure source never reaches S target");
    rd32(plic(O_SCLAIM), d);
    chk_eq(d, 32'd0, "T14 S claim cannot see the secure source");
    rd32(plic(O_MCLAIM), d);
    chk_eq(d, 32'd5, "T14 M claim returns the secure source");
    wr32(plic(O_MCLAIM), 32'd5);
    src[5] = 1'b0;
    wait_n(4);
    chk(par_violation === 1'b0, "T14 no parity violation for config attempts");

    // =======================================================================
    // T15 TEE 目标 hart 过滤
    // =======================================================================
    $display("[T15] TEE target-hart filter");
    do_reset;
    wr32(plic(O_TEE_CTRL), 32'h1);
    wr32(plic(O_TEE_HM + 4*6), 32'h0000_0002);        // source 6 -> hart1 only
    wr32(plic(o_prio(6)), 32'd5);
    wr32(plic(O_EN), 32'h0000_0040);                  // hart0 M
    wr32(plic(O_EN_H1), 32'h0000_0040);               // hart1 M
    src[6] = 1'b1;
    wait_n(4);
    chk(irq_o[0] === 1'b0, "T15 filtered source does not reach hart0");
    chk(irq_o[6] === 1'b1, "T15 assigned source reaches hart1");
    rd32(plic(O_MCLAIM), d);
    chk_eq(d, 32'd0, "T15 hart0 claim gets nothing");
    rd32(plic(O_H1MCLM), d);
    chk_eq(d, 32'd6, "T15 hart1 claim gets the source");
    wr32(plic(O_H1MCLM), 32'd6);
    src[6] = 1'b0;
    wait_n(4);

    // =======================================================================
    // T16 安全寄存器奇偶失败：失效关闭 + 粘滞指示
    // =======================================================================
    $display("[T16] TEE parity fail-closed and sticky violation");
    do_reset;
    wr32(plic(O_TEE_CTRL), 32'h3);                   // TEE_EN + PAR_EN
    wr32(plic(o_prio(7)), 32'd6);
    wr32(plic(O_EN), 32'h0000_0080);
    src[7] = 1'b1;
    wait_n(4);
    chk(irq_o[0] === 1'b1, "T16 baseline interrupt present");
    wr32(plic(O_TEE_CTRL), 32'h7);                   // + PAR_INJ（注入校验失败）
    wait_n(2);
    chk(par_violation === 1'b1, "T16 parity violation asserted");
    chk(irq_o[0] === 1'b0, "T16 enable word fail-closed on parity error");
    wr32(plic(O_TEE_CTRL), 32'h3);                   // 撤注入
    wait_n(2);
    chk(par_violation === 1'b1, "T16 violation is sticky after inject removed");
    chk(irq_o[0] === 1'b1, "T16 interrupts recover with good parity");
    wr32(plic(O_TEE_STAT), 32'h1);                   // W1C
    wait_n(2);
    chk(par_violation === 1'b0, "T16 W1C clears the sticky violation");
    src[7] = 1'b0;
    wait_n(4);

    // =======================================================================
    // T13 高源号（跨 IP/IE 字，验证 N_SRC=1024 全宽）
    // =======================================================================
    $display("[T13] high source IDs across pending/enable words");
    do_reset;
    wr32(plic(o_prio(700)),  32'd5);
    wr32(plic(o_prio(1023)), 32'd6);
    wr32(plic(32'h2054), 32'h1000_0000);             // IE ctx0 word21 bit28 = 700
    wr32(plic(32'h207C), 32'h8000_0000);             // IE ctx0 word31 bit31 = 1023
    wr32(plic(32'h1054), 32'h1000_0000);             // IP word21 bit28
    wr32(plic(32'h107C), 32'h8000_0000);             // IP word31 bit31
    wait_n(2);
    rd_exp(plic(32'h1054), 32'h1000_0000, "T13 IP word21 bit28 set");
    rd_exp(plic(32'h107C), 32'h8000_0000, "T13 IP word31 bit31 set");
    rd32(plic(O_MCLAIM), d);
    chk_eq(d, 32'd1023, "T13 highest-priority high ID wins");
    wr32(plic(O_MCLAIM), 32'd1023);
    wait_n(2);
    rd32(plic(O_MCLAIM), d);
    chk_eq(d, 32'd700, "T13 next high ID claimable");

    // =======================================================================
    // T12 负向自检
    // =======================================================================
    $display("[T12] negative self-check");
    saved = errors;
    quiet_chk = 1'b1;
    chk_eq(32'd1, 32'd2, "negative self-check");
    quiet_chk = 1'b0;
    if (errors != saved + 1) begin
      $display("  [FAIL] negative self-check: comparator accepted a mismatch");
      errors = errors + 1;
    end else begin
      errors = saved;
    end

    $display("[pic] checks=%0d errors=%0d", n_check, errors);
    if (errors == 0) $display("RESULT tb_openpif_pic_top PASS");
    else             $display("RESULT tb_openpif_pic_top FAIL errors=%0d", errors);
    $finish;
  end

  // 超时保护
  initial begin
    #2_000_000;
    $display("RESULT tb_openpif_pic_top FAIL timeout");
    $finish;
  end

endmodule
