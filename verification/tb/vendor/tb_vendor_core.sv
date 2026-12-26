// tb_vendor_core.sv — vendor_tb（厂商 SMART 用例语料）在 OPENPIF 上的 VCS/Verilator 顶层
//
// 按官方 TB 约定实现 pass/fail/print/看门狗协议，但不引用其层次名：
//   · pass：退休出现了 `crt0.s __exit` 写入的 magic 0x444333222（x3 → add x4,x0,x3），
//           或程序向厂商 NC 别名窗口 0xA000_0000 起写入低 32 bit magic（clib/vtimer.c
//           sim_end()：0x444333222 截断成 0x44333222）；
//   · fail：退休出现 `crt0.s __fail` 的 magic 0x2382348720；或超时（厂商
//           MAX_RUN_TIME=0x3000000）；或 LAST_CYCLE 内无退休；或同一指令连续退休
//           STUCK 次（厂商用例的 `TEST_FAIL: j .` 自环，加速判 FAIL）。
//   · print：程序写 0x01FF_FFF0 起的窗口，TB 按字节 $write（与厂商 tb.v 一致）。
//
// 镜像装载：不使用厂商 `.pat`（Srec2vmem 二进制未随仓分发），改为 ELF 直接展开成
// 稀疏字节 hex（verification/tb/vendor/elf2hex.py），由 vendor_axi_ram 的 $readmemh 预装。
// 镜像基址是 TB 的 plusarg（`+hex_base=`，与 elf2hex.py --base 同源）：
//   · 默认 0x8000_0000 —— 本仓 全量例的迁移链接（verification/tb/vendor/linker_hp.lcf，A-128）；
//   · 0            —— **厂商地址图**（tests/lib/linker.lcf 的 ORIGIN=0x0，.text 0x0 /
//                     .data 0x4_0000 / 栈 0xee000，见 verification/tb/vendor/linker_hp_low.lcf）。
//                     只对"自己造页表、按厂商绝对地址编写"的用例（`MMU`）使用：
//                     该例只写 root[0]（VPN2=0），镜像必须在它自己的映射里。
// 复位地址同理从 ELF entry 取（`+boot_pc=`；0 表示厂商复位向量 0x0）。
//
// @spec-ref spec/design/assumptions.md（A-127..A-131 厂商 TB 协议转写、A-128 镜像落位）
`timescale 1ns/1ps

module tb_vendor_core;
  import openpif_dm_pkg::*;

  // ---- 常量 ---------------------------------------------------------------
  localparam logic [63:0] DRAM_BASE   = 64'h0000_0000_8000_0000;
  localparam int unsigned MEM_BYTES   = 16 * 1024 * 1024;
  localparam logic [63:0] MAGIC_PASS  = 64'h0000_0004_4433_3222;   // crt0 __exit
  localparam logic [63:0] MAGIC_FAIL  = 64'h0000_0023_8234_8720;
  localparam int unsigned MAX_RUN_DEF = 32'h0300_0000;   // 厂商 MAX_RUN_TIME
  localparam int unsigned LAST_CYC_DEF = 50000;          // 厂商 LAST_CYCLE
  localparam int unsigned STUCK_DEF   = 8;
  localparam int          HALF_NS     = 5;               // 100 MHz
  localparam int unsigned RESET_CYCLES = 16;
  localparam int          HIST_N      = 64;

  // ---- 调试壳（openpif_dbg_top）JTAG 5 线 --------------------------------
  // tclk 与核时钟异步，1:4（与 verification/tb/unit/debug 的已验证口径一致：25 MHz : 100 MHz）。
  localparam int unsigned JTAG_HALF_NS = HALF_NS * 4;
  logic jtag_tclk   = 1'b0;
  logic jtag_trst_n = 1'b0;
  logic jtag_tms    = 1'b0;
  logic jtag_tdi    = 1'b0;
  wire  jtag_tdo;
  always #(JTAG_HALF_NS) jtag_tclk = ~jtag_tclk;

  // ---- 调试自检 ----------------------------------------------------------
  // `debug` 例的程序是 `c.j LOOP` 无限自环（不写 __exit magic），PASS 只能由
  // 调试序列（JTAG→DTM→DMI→DM→hart）自检得出。`+dbg_case` 是唯一开关：
  //   · 打开后：不判 `stuck self-loop`（自环正是用例主体）、调试期间不判 `idle_cycles`
  //     （JTAG 扫描每拍 ~10 clk，一次 DMI 访问数百拍）、PASS/FAIL 由 `dbg_pass` 决定；
  //   · 关闭时：全量例的其余 18 例行为与本改动前逐拍一致。
  bit  dbg_case   = 1'b0;     // +dbg_case
  bit  dbg_active = 1'b0;     // 调试序列进行中
  bit  dbg_pass   = 1'b0;     // 调试序列全部检查通过

  // ---- plusargs -----------------------------------------------------------
  string  case_name;
  string  report_path;
  string  hex_path;
  longint unsigned max_cycles;
  longint unsigned idle_cycles;
  longint unsigned plic_delay;
  int     plic_src_id;
  int     latency;
  int     require_claim;
  int unsigned max_cycles_u, idle_cycles_u;
  string  trace_path;
  int     trace_fd;
  string  fault_path;          // +fault_trace=：架构异常（含非法指令）逐条落盘
  int     fault_fd;
  string  print_path;
  int     print_fd;
  longint unsigned boot_pc;
  longint unsigned hex_base;      // DRAM 口径的基址（厂商地址图 = 0；本仓迁移 = 0x8000_0000）

  // ---- 时钟 / 复位 --------------------------------------------------------
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #(HALF_NS) clk = ~clk;

  // ---- DUT ↔ RAM ----------------------------------------------------------
  logic [3:0]   m_arid, m_awid, m_rid, m_bid;
  logic [63:0]  m_araddr, m_awaddr;       // 64 bit 视图（RAM 用）
  logic [39:0]  ct_araddr, ct_awaddr;     // core_top 的 PA_W=40
  logic [7:0]   m_arlen, m_awlen;
  logic [2:0]   m_arsize, m_awsize;
  logic [1:0]   m_arburst, m_awburst;
  logic         m_arvalid, m_arready, m_rvalid, m_rready, m_rlast;
  logic [127:0] m_rdata;
  logic [1:0]   m_rresp, m_bresp;
  logic         m_awvalid, m_awready, m_wvalid, m_wready, m_wlast, m_bvalid, m_bready;
  logic [127:0] m_wdata;
  logic [15:0]  m_wstrb;

  // ---- 退休观测 -----------------------------------------------------------
  logic [5:0]       retire_vec_valid;
  logic [5:0][38:0] retire_pc;            // VA_W=39
  logic [5:0][63:0] retire_pc64;
  logic [5:0][31:0] retire_inst;
  logic [5:0][4:0]  retire_rd;
  logic [5:0][63:0] retire_wdata;
  logic [1:0]       retire_priv;
  logic [63:0]      instret_o, mcause_o, pmu_evt_o;
  logic             halted_o;

  // ---- MMIO 侧带 ----------------------------------------------------------
  logic       print_we;
  logic [7:0] print_data;
  logic       uart_we;
  logic [7:0] uart_data;
  logic       mmio_magic_we;
  logic [63:0] mmio_magic_data;
  logic [31:1] plic_ext;
  logic        timer_irq_o, mtip_o, stip_o;
  logic       meip_o, seip_o;
  logic [15:0] claim_cnt;

  wire  [16:0] irq_src;
  logic [63:0] mtime_q;

  int unsigned retired_cnt;
  int unsigned print_chars;
  longint unsigned cycle_cnt;
  // ---- 周期心跳（+hb_period=N 覆盖，0=关闭）------------------------------
  // 只读 plusarg、不写文件 ⇒ Verilator/VCS 两套构建同一行为（长跑看进度用）。
  int          hb_period = 1000000;
  int unsigned hb_cnt;

  // ---- 结果 ---------------------------------------------------------------
  bit          done = 1'b0;
  bit          pass = 1'b0;
  string       reason;
  integer      fd;

  // 最近退休流水（失败回放）
  logic [63:0] hist_pc  [0:HIST_N-1];
  logic [31:0] hist_inst[0:HIST_N-1];
  logic [63:0] hist_wd  [0:HIST_N-1];
  bit          hist_v   [0:HIST_N-1];   // 4 态比较 `!= 'x` 恒为 x ⇒ 用有效位标记
  int unsigned hist_wp;

  // ---- 上一次退休（stuck 检测）-------------------------------------------
  logic [63:0] last_pc;
  logic [31:0] last_inst;
  int unsigned same_cnt;

  initial begin
    case_name   = "unknown";
    report_path = "run_case.report";
    hex_path    = "";
    max_cycles  = MAX_RUN_DEF;
    idle_cycles = LAST_CYC_DEF;
    plic_delay  = 200;
    require_claim = 0;
    trace_path  = "";
    trace_fd    = 0;
    fault_path  = "";
    fault_fd    = 0;
    print_path  = "";
    print_fd    = 0;
    latency     = 1;
    boot_pc     = DRAM_BASE;
    hex_base    = DRAM_BASE;
    void'($value$plusargs("case=%s", case_name));
    void'($value$plusargs("report=%s", report_path));
    void'($value$plusargs("hex=%s", hex_path));
    // VCS 的 $value$plusargs 不支持 %d → longint（会写 0），统一先读 32 bit 再扩宽
    void'($value$plusargs("max_cycles=%d", max_cycles_u));
    void'($value$plusargs("idle_cycles=%d", idle_cycles_u));
    if (max_cycles_u != 0) max_cycles = 64'(max_cycles_u);
    if (idle_cycles_u != 0) idle_cycles = 64'(idle_cycles_u);
    void'($value$plusargs("plic_delay=%d", plic_delay));
    // 心跳间隔（拍；0=关）：默认 1M，低频且不写文件。
    void'($value$plusargs("hb_period=%d", hb_period));
    void'($value$plusargs("plic_src=%d", plic_src_id));
    void'($value$plusargs("require_claim=%d", require_claim));
    void'($value$plusargs("trace=%s", trace_path));
    // 可选：架构异常逐条落盘（<epc> <tval> <cause>）。非法指令的 tval = 指令码，
    // 供 utils/isa_cov.py 统计"编码被显式判非法"的负向覆盖（退休 trace 不含未提交
    // 的异常指令）。默认不开，全量例行为逐拍不变。
    void'($value$plusargs("fault_trace=%s", fault_path));
    // printf 窗口的字节另落一份纯文本（台账探针的判据文件；不掺 TB 其它打印）
    void'($value$plusargs("print=%s", print_path));
    if (print_path != "") begin
      print_fd = $fopen(print_path, "w");
      if (!print_fd) $display("OFFICIAL_TB: WARN cannot open print log %0s", print_path);
    end
    if (trace_path != "") begin
      trace_fd = $fopen(trace_path, "w");
      if (!trace_fd) $display("OFFICIAL_TB: WARN cannot open trace %0s", trace_path);
    end
    if (fault_path != "") begin
      fault_fd = $fopen(fault_path, "w");
      if (!fault_fd) $display("OFFICIAL_TB: WARN cannot open fault trace %0s", fault_path);
    end
    void'($value$plusargs("latency=%d", latency));
    void'($value$plusargs("boot_pc=%h", boot_pc));
    // DRAM 窗口基址：与 elf2hex.py --base 同源（build/<case>.json 的 base）。
    //   0x8000_0000 = 本仓 全量例的迁移链接（A-128）；
    //   0           = 厂商地址图（tests/lib/linker.lcf 的 ORIGIN=0x0，MMU 例走这条）。
    void'($value$plusargs("hex_base=%h", hex_base));
    if (hex_path == "") begin
      $display("OFFICIAL_TB: FATAL no +hex=<file>");
      $finish;
    end
    $display("OFFICIAL_TB: case=%0s hex=%0s boot=%h dram_base=%h max_cycles=%0d plic_src=%0d delay=%0d",
             case_name, hex_path, boot_pc, hex_base, max_cycles, plic_src_id, plic_delay);
    retired_cnt  = 0;
    print_chars  = 0;
    hist_wp      = 0;
    last_pc      = 64'hx;
    last_inst    = 32'hx;
    same_cnt     = 0;
    plic_ext     = '0;
    repeat (RESET_CYCLES) @(posedge clk);
    rst_n <= 1'b1;
  end

  // ---- DUT：真核（直接例化 openpif_core_top；不经过 verification/tb/core wrapper 才能注入
  //      中断（MEIP/SEIP/MTIP/STIP）与 mtime —— wrapper 把 irq_src_i 接死 0）----
  logic [3:0]  ace_rid_unused;
  logic [3:0]  ct_rresp4;
  assign ct_rresp4 = {2'b00, m_rresp};
  assign m_araddr  = {24'd0, ct_araddr};
  assign m_awaddr  = {24'd0, ct_awaddr};

  // ---- 调试壳 ⇄ 核的 hook 连线（mas_debug.md §6 / §7.5 B）-----------------
  logic        d_halt_req, d_resume_req, d_resethaltreq, d_step_req;
  logic        d_reg_vld, d_reg_wr, d_reg_is_csr, d_reg_rsp_vld, d_reg_err;
  logic [15:0] d_reg_addr;
  logic [63:0] d_reg_wdata, d_reg_rdata;
  logic [1:0]  d_reg_size;
  logic        d_pb_vld, d_pb_itr, d_pb_done, d_pb_err;
  logic [31:0] d_pb_insn;
  logic [3:0]  d_pb_idx;
  logic        d_halted, d_mode, d_dcsr_step;
  logic [3:0]  d_halt_cause;
  logic [63:0] d_dpc;
  logic [1:0]  d_prv;
  logic [31:0] d_unmatched;
  logic        d_core_dbg_req, d_core_dbg_halt, d_core_dbg_resume;
  logic        d_ndmreset, d_hartreset;

  // 调试壳始终例化（不消耗仿真时间；非 debug 例 JTAG 停在 Run-Test/Idle，
  // DM 未 dmactive ⇒ 所有 o_hart_* 为 0，核侧 hook 等价于 tie 0）。
  openpif_dbg_top u_dbg (
      .tclk                (jtag_tclk),
      .trst_n              (jtag_trst_n),
      .tms                 (jtag_tms),
      .tdi                 (jtag_tdi),
      .tdo                 (jtag_tdo),
      .clk                 (clk),
      .rst_n               (rst_n),
      // 缺省 USE_SYSAPB=0，APB 端口不参与逻辑；tie 到 core 时钟复位保持环境一致。
      .sys_apb_clk_i       (clk),
      .sys_apb_rst_n_i     (rst_n),
      .o_hart_halt_req     (d_halt_req),
      .o_hart_resume_req   (d_resume_req),
      .o_hart_step         (d_step_req),
      .o_hart_resethaltreq (d_resethaltreq),
      .o_ndmreset          (d_ndmreset),
      .o_hartreset         (d_hartreset),
      .o_hart_reg_vld      (d_reg_vld),
      .o_hart_reg_wr       (d_reg_wr),
      .o_hart_reg_is_csr   (d_reg_is_csr),
      .o_hart_reg_addr     (d_reg_addr),
      .o_hart_reg_wdata    (d_reg_wdata),
      .o_hart_reg_size     (d_reg_size),
      .i_hart_reg_rsp_vld  (d_reg_rsp_vld),
      .i_hart_reg_err      (d_reg_err),
      .i_hart_reg_rdata    (d_reg_rdata),
      .o_hart_pb_vld       (d_pb_vld),
      .o_hart_pb_insn      (d_pb_insn),
      .o_hart_pb_itr       (d_pb_itr),
      .i_hart_pb_idx       (d_pb_idx),
      .i_hart_pb_done      (d_pb_done),
      .i_hart_pb_err       (d_pb_err),
      .i_hart_halted       (d_halted),
      .i_hart_dbg_mode     (d_mode),
      .i_hart_halt_cause   (d_halt_cause),
      .i_hart_dpc          (d_dpc),
      .i_hart_dcsr_prv     (d_prv),
      .i_hart_dcsr_step    (d_dcsr_step),
      .o_core_dbg_req      (d_core_dbg_req),
      .o_core_dbg_halt     (d_core_dbg_halt),
      .o_core_dbg_resume   (d_core_dbg_resume),
      .o_hart_halt_cause   (),
      .o_hart_dpc          (),
      .o_hart_prv          (),
      .o_hart_unmatched    (d_unmatched)
  );

  // `boot_pc_i` 为 0 时核内部回落到参数 BOOT_PC_DFLT（默认 RESET_VEC=0x8000_0000）。
  // 厂商地址图（MMU 例）需要复位地址 0x0，而 0 正是"引脚 tie 0"的哨兵：
  // TB 把该回落值显式配成 0，于是 `+boot_pc=0` 就是"从 PA 0 取指"（= 厂商核的
  // 复位向量）。其它用例都显式驱动非 0 的 boot_pc，行为不变。
  openpif_core_top #(.BOOT_PC_DFLT(64'd0)) u_dut (
      .clk_i             (clk),
      .sys_clk_i         (clk),
      .rst_n             (rst_n),
      .boot_pc_i         (boot_pc),
      .hartid_i          ('0),
      .lpmd_b_o           (),
      .l2_busy_o          (),
      .l2cache_flush_req_i (1'b0),
      .l2cache_flush_done_o (),
      .l2cache_init_disable_i (1'b0),
      .mdbgen_i           (1'b1),
      .zdbgen_i           (16'hFFFF),
      .zoneid_o           (),
      .par_violation_o    (),
      .irq_src_i         (irq_src),
      .mtime_i           (mtime_q),
      .dbg_req_i         (d_core_dbg_req),
      .dbg_halt_i        (d_core_dbg_halt),
      // ---- 调试 hook（phase 2 步骤 2）：全部由 openpif_dbg_top 驱动 --------
      .dbg_halt_req_i     (d_halt_req),
      .dbg_resume_req_i   (d_resume_req),
      .dbg_resethaltreq_i (d_resethaltreq),
      .dbg_step_i         (d_step_req),
      .dbg_reg_vld_i      (d_reg_vld),
      .dbg_reg_wr_i       (d_reg_wr),
      .dbg_reg_is_csr_i   (d_reg_is_csr),
      .dbg_reg_addr_i     (d_reg_addr),
      .dbg_reg_wdata_i    (d_reg_wdata),
      .dbg_reg_size_i     (d_reg_size),
      .dbg_reg_rsp_vld_o  (d_reg_rsp_vld),
      .dbg_reg_err_o      (d_reg_err),
      .dbg_reg_rdata_o    (d_reg_rdata),
      .dbg_pb_vld_i       (d_pb_vld),
      .dbg_pb_insn_i      (d_pb_insn),
      .dbg_pb_itr_i       (d_pb_itr),
      .dbg_pb_idx_o       (d_pb_idx),
      .dbg_pb_done_o      (d_pb_done),
      .dbg_pb_err_o       (d_pb_err),
      .dbg_halted_o       (d_halted),
      .dbg_mode_o         (d_mode),
      .dbg_halt_cause_o   (d_halt_cause),
      .dbg_dpc_o          (d_dpc),
      .dbg_dcsr_prv_o     (d_prv),
      .dbg_dcsr_step_o    (d_dcsr_step),

      .m_arid            (m_arid),
      .m_araddr          (ct_araddr),
      .m_arlen           (m_arlen),
      .m_arsize          (m_arsize),
      .m_arburst         (m_arburst),
      .m_arlock          (),
      .m_arcache         (),
      .m_arprot          (),
      .m_ardomain        (),
      .m_arsnoop         (),
      .m_arvalid         (m_arvalid),
      .m_arready         (m_arready),
      .m_rid             (m_rid),
      .m_rdata           (m_rdata),
      .m_rresp           (ct_rresp4),
      .m_rlast           (m_rlast),
      .m_rvalid          (m_rvalid),
      .m_rready          (m_rready),

      .m_awid            (m_awid),
      .m_awaddr          (ct_awaddr),
      .m_awlen           (m_awlen),
      .m_awsize          (m_awsize),
      .m_awburst         (m_awburst),
      .m_awlock          (),
      .m_awcache         (),
      .m_awprot          (),
      .m_awbar           (),
      .m_awdomain        (),
      .m_awsnoop         (),
      .m_awvalid         (m_awvalid),
      .m_awready         (m_awready),
      .m_wdata           (m_wdata),
      .m_wstrb           (m_wstrb),
      .m_wlast           (m_wlast),
      .m_wvalid          (m_wvalid),
      .m_wready          (m_wready),
      .m_bid             (m_bid),
      .m_bresp           (m_bresp),
      .m_bvalid          (m_bvalid),
      .m_bready          (m_bready),

      .retire_valid_o    (retire_vec_valid),
      .retire_pc_o       (retire_pc),
      .retire_inst_o     (retire_inst),
      .retire_rd_o       (retire_rd),
      .retire_wdata_o    (retire_wdata),
      .retire_priv_o     (retire_priv),
      .instret_o         (instret_o),
      .mcause_o          (mcause_o),
      .halted_o          (halted_o),
      .o_pmu_evt_pulse   (pmu_evt_o)
  );

  // 中断/计时桩（厂商 SoC：PLIC 外部中断 + CLINT 定时器 + APB 定时器经 PLIC 源 18）
  assign irq_src = (meip_o ? (17'd1 << 11) : 17'd0) |   // MEIP ← PLIC M context
                   (seip_o ? (17'd1 << 9)  : 17'd0) |   // SEIP ← PLIC S context
                   (mtip_o ? (17'd1 << 7)  : 17'd0) |   // MTIP ← mtime >= mtimecmp
                   (stip_o ? (17'd1 << 5)  : 17'd0);    // STIP ← mtime >= stimecmp

  // ---- 存储/外设模型 ------------------------------------------------------
  vendor_axi_ram #(.MEM_BYTES(MEM_BYTES)) u_ram (
      .clk_i           (clk),
      .rst_n           (rst_n),
      .latency_i       (16'(latency)),
      .base_i          (hex_base),
      .mtime_i         (mtime_q),
      .s_arid          (m_arid),
      .s_araddr        (m_araddr),
      .s_arlen         (m_arlen),
      .s_arsize        (m_arsize),
      .s_arburst       (m_arburst),
      .s_arvalid       (m_arvalid),
      .s_arready       (m_arready),
      .s_rid           (m_rid),
      .s_rdata         (m_rdata),
      .s_rresp         (m_rresp),
      .s_rlast         (m_rlast),
      .s_rvalid        (m_rvalid),
      .s_rready        (m_rready),
      .s_awid          (m_awid),
      .s_awaddr        (m_awaddr),
      .s_awlen         (m_awlen),
      .s_awsize        (m_awsize),
      .s_awburst       (m_awburst),
      .s_awvalid       (m_awvalid),
      .s_awready       (m_awready),
      .s_wdata         (m_wdata),
      .s_wstrb         (m_wstrb),
      .s_wlast         (m_wlast),
      .s_wvalid        (m_wvalid),
      .s_wready        (m_wready),
      .s_bid           (m_bid),
      .s_bresp         (m_bresp),
      .s_bvalid        (m_bvalid),
      .s_bready        (m_bready),
      .print_we        (print_we),
      .print_data      (print_data),
      .uart_we         (uart_we),
      .uart_data       (uart_data),
      .mmio_magic_we   (mmio_magic_we),
      .mmio_magic_data (mmio_magic_data),
      .plic_ext_i      (plic_ext),
      .meip_o          (meip_o),
      .seip_o          (seip_o),
      .timer_irq_o     (timer_irq_o),
      .mtip_o          (mtip_o),
      .stip_o          (stip_o),
      .claim_cnt_o     (claim_cnt)
  );

  // ---- 结果记录 -----------------------------------------------------------
  task automatic finish_case(input bit is_pass_in, input string why_in);
    bit    is_pass;
    string why;
    begin
      is_pass = is_pass_in;
      why     = why_in;
      // 中断类用例：没有出现 PLIC claim 读 ⇒ 中断从未被处理，不能算 PASS
      if (is_pass && (require_claim != 0) && (claim_cnt == 16'd0)) begin
        is_pass = 1'b0;
        why     = "irq_not_delivered (no PLIC claim read)";
      end
      if (!done) begin
        done = 1'b1;
        pass = is_pass;
        reason = why;
        $display("");
        $display("----------------------------------------------");
        if (is_pass) $display("*    simulation finished successfully        *");
        else         $display("*    simulation finished with error          *");
        $display("----------------------------------------------");
        $display("RESULT %0s %0s %0d", case_name, is_pass ? "PASS" : "FAIL", cycle_cnt);
        if (!is_pass) begin
          $display("REASON %0s", why);
          $display("HISTORY (last %0d retired, oldest first):", HIST_N);
          for (int k = 0; k < HIST_N; k++) begin
            if (hist_v[(hist_wp + k) % HIST_N])
              $display("  HIST pc=%h inst=%h wdata=%h",
                       hist_pc[(hist_wp + k) % HIST_N],
                       hist_inst[(hist_wp + k) % HIST_N],
                       hist_wd[(hist_wp + k) % HIST_N]);
          end
          $display("  mcause=%h instret=%0d halted=%0d", mcause_o, instret_o, halted_o);
        end
        $display("PRINT_CHARS %0d  PLIC_CLAIMS %0d", print_chars, claim_cnt);
        if (trace_fd != 0) $fclose(trace_fd);
        if (fault_fd != 0) $fclose(fault_fd);
        if (print_fd != 0) $fclose(print_fd);
        fd = $fopen(report_path, "w");
        if (fd) begin
          $fwrite(fd, "%0s", is_pass ? "TEST PASS" : "TEST FAIL");
          $fclose(fd);
        end
        #(HALF_NS*2);
        $finish;
      end
    end
  endtask

  // ---- 周期计数 / 看门狗 --------------------------------------------------
  longint unsigned idle_cnt;
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      cycle_cnt <= 0;
      idle_cnt  <= 0;
      hb_cnt    <= hb_period;
    end else begin
      cycle_cnt <= cycle_cnt + 1;
      // 周期心跳：默认每 1M 拍一行（+hb_period=N 覆盖，0=关闭）。
      if (hb_period > 0 && !done) begin
        if (hb_cnt == 0) begin
          $display("[tb] HB cycle=%0d retired=%0d pc=%016x", cycle_cnt, retired_cnt, last_pc);
          hb_cnt <= hb_period - 1;
        end else begin
          hb_cnt <= hb_cnt - 1;
        end
      end
    end
  end

  always @(posedge clk) begin
    if (rst_n && !done) begin
      if (cycle_cnt >= max_cycles) begin
        $display("OFFICIAL_TB: max simulation time (%0d cycles), stop", max_cycles);
        finish_case(1'b0, "max_cycles");
      end else if (idle_cnt >= idle_cycles) begin
        $display("OFFICIAL_TB: no retire in last %0d cycles", idle_cycles);
        finish_case(1'b0, "idle_cycles");
      end
    end
  end

  // ---- 退休监测 -----------------------------------------------------------
  int unsigned n_lane;
  int          hi_lane;
  // 零扩展到 64 bit（VCS 不支持对同一 packed 变量的多个 slice 连续赋值 → 用 always_comb）
  always_comb begin
    for (int l = 0; l < 6; l++) retire_pc64[l] = {25'd0, retire_pc[l]};
  end
  always @(posedge clk) begin
    if (rst_n && !done) begin
      n_lane  = 0;
      hi_lane = -1;
      for (int l = 0; l < 6; l++) begin
        if (retire_vec_valid[l]) begin
          n_lane  = n_lane + 1;
          hi_lane = l;                       // 取最年轻 lane 做自环判据
        end
      end
      // 调试序列期间核被 halted / JTAG 扫描耗时数百拍 ⇒ 不判 idle 超时
      // （调试序列自身每次轮询都有上界，失败由 dbg_check 判 FAIL）。
      if ((n_lane != 0) || dbg_active) idle_cnt <= 0;
      else                             idle_cnt <= idle_cnt + 1;

      begin
        bit pass_hit, fail_hit;
        pass_hit = 1'b0;
        fail_hit = 1'b0;
        for (int l = 0; l < 6; l++) begin
          if (retire_vec_valid[l] && !done) begin
            retired_cnt <= retired_cnt + 1;
            hist_pc[hist_wp]   = retire_pc64[l];
            hist_inst[hist_wp] = retire_inst[l];
            hist_wd[hist_wp]   = retire_wdata[l];
            hist_v[hist_wp]    = 1'b1;
          hist_wp = (hist_wp + 1) % HIST_N;
            if (trace_fd != 0) $fdisplay(trace_fd, "%h %h %h", retire_pc64[l], retire_inst[l], retire_wdata[l]);
            if (retire_wdata[l] == MAGIC_PASS) pass_hit = 1'b1;
            else if (retire_wdata[l] == MAGIC_FAIL) fail_hit = 1'b1;
          end
        end
        // 同拍可能同时出现 __exit 与（fall-through 的）__fail：PASS 优先
        if (pass_hit)      finish_case(1'b1, "crt0 __exit");
        else if (fail_hit) finish_case(1'b0, "crt0 __fail");
      end

      // ---- 可选异常 trace（+fault_trace=）-----------------------------------
      //  只记架构提交的异常（retire 口的 exc_*），不是 fe_trap_redirect 的电平：
      //  mret/fence 重定向 cause 可能仍残留旧值，不能用来统计。非法指令 tval=指令码，
      //  ecall/ebreak 的 tval 口径见 openpif_ex_sys（ecall=0 / ebreak=PC）。
      if (fault_fd != 0 && u_dut.retire_exc_valid)
        $fdisplay(fault_fd, "%h %h %h", u_dut.retire_exc_epc, u_dut.retire_exc_tval,
                  {59'd0, u_dut.retire_exc_cause});

  // 同一指令连续退休（厂商用例的 `TEST_FAIL: j .` 自环）→ 提前判 FAIL
      //   判据必须是「**本拍只退休这一条**、且与上一拍完全相同」：真正的 `j .` 自环
      //   每拍只带走 1 条。只比最年轻 lane（旧实现）会在 6-wide 机器的紧循环上误判——
      //   sleep 的延时循环 `0x1ee0 c.nop / 0x1ee2 addiw / 0x1ee4 bnez` 在 ALU 分区 E2
      //   唤醒后达到 3 条/拍，最年轻 lane 恒为同一条 bnez，8 拍即误报 `stuck self-loop`
      //   （厂商 tb.v 本身没有这条判据，只有 MAX_RUN_TIME 与 LAST_CYCLE 无退休两条）。
      // `debug` 例的程序主体就是 `c.j LOOP` 自环（厂商 tb.v 无此判据），
      // `+dbg_case` 时必须关闭，否则 8 拍即误判 FAIL。
      if (hi_lane >= 0 && !done && !dbg_case) begin
        if ((n_lane == 1) && (retire_pc64[hi_lane] == last_pc) &&
            (retire_inst[hi_lane] == last_inst)) begin
          if (same_cnt + 1 >= STUCK_DEF)
            finish_case(1'b0, "stuck self-loop");
          else
            same_cnt <= same_cnt + 1;
        end else begin
          same_cnt <= 0;
        end
        last_pc   <= retire_pc64[hi_lane];
        last_inst <= retire_inst[hi_lane];
      end
    end
  end

`ifndef SYNTHESIS
  // 陷入现场：目标 PC（fe_trap_redirect_pc）+ 陷入源 PC（csr mepc，下一拍稳定）+ cause。
  // 层次引用只读；Verilator/VCS 都支持。最多打印 8 次，避免陷入自环刷屏。
  logic [3:0] trap_pend;
  int         trap_exc_n;      // 真异常（cause≠0）打印计数
  int         trap_redir_n;    // 无害重定向（cause=0：xret/fence 等）打印计数
  initial begin trap_pend = 4'd0; trap_exc_n = 0; trap_redir_n = 0; end
  always @(posedge clk) begin
    if (!rst_n) trap_pend <= 4'd0;
    else if (done) trap_pend <= 4'd0;
    else if (u_dut.fe_trap_redirect_valid) trap_pend <= 4'd2;
    else if (trap_pend != 4'd0) begin
      if (trap_pend == 4'd1) begin
        // 异常（cause≠0）永远优先打印；cause=0 只是 xret/fence 重定向，最多打 3 条
        if (mcause_o != 64'd0 && trap_exc_n < 8) begin
          $display("OFFICIAL_TB: TRAP cycle=%0d target=%h fault_pc=%h cause=%h instret=%0d",
                   cycle_cnt, u_dut.fe_trap_redirect_pc, u_dut.csr_mepc, mcause_o, instret_o);
          trap_exc_n = trap_exc_n + 1;
        end else if (mcause_o == 64'd0 && trap_redir_n < 3) begin
          $display("OFFICIAL_TB: REDIR cycle=%0d target=%h instret=%0d",
                   cycle_cnt, u_dut.fe_trap_redirect_pc, instret_o);
          trap_redir_n = trap_redir_n + 1;
        end
      end
      trap_pend <= trap_pend - 4'd1;
    end
  end
`endif

  // 启动自检（+dbg_boot）：VCS/Verilator 行为差异排查用（前 130 拍，每 10 拍一行）
  bit dbg_boot;
  initial dbg_boot = $test$plusargs("dbg_boot");
  always @(posedge clk) begin
    if (dbg_boot && (cycle_cnt < 130) && ((cycle_cnt % 10) == 0))
      $display("BOOTDBG c=%0d rst=%b instret=%0d rv=%b halt=%b mem0=%h mem4=%h trap=%b",
               cycle_cnt, rst_n, instret_o, retire_vec_valid, halted_o,
               u_ram.mem[0], u_ram.mem[4], u_dut.fe_trap_redirect_valid);
  end

  // 中断到达观测（PLIC/CLINT）——排查"中断没被处理"用，逐次只打一行
  logic meip_q, mtip_q, stip_q;
  always @(posedge clk) begin
    meip_q <= meip_o; mtip_q <= mtip_o; stip_q <= stip_o;
    if (rst_n && !done) begin
      if (meip_o && !meip_q) $display("OFFICIAL_TB: MEIP rise cycle=%0d", cycle_cnt);
      if (mtip_o && !mtip_q) $display("OFFICIAL_TB: MTIP rise cycle=%0d", cycle_cnt);
      if (stip_o && !stip_q) $display("OFFICIAL_TB: STIP rise cycle=%0d", cycle_cnt);
    end
  end

  // ---- printf / UART ------------------------------------------------------
  always @(posedge clk) begin
    if (print_we) begin
      print_chars <= print_chars + 1;
      if (print_fd != 0) begin
        $fwrite(print_fd, "%c", print_data);
        $fflush(print_fd);
      end
    end
  end

  // ---- PLIC 激励（+plic_src=<id> 在 +plic_delay 拍后给一个单拍脉冲）---------
  initial begin
    if (plic_src_id > 0 && plic_src_id < 32) begin
      repeat (int'(plic_delay)) @(posedge clk);
      if (rst_n) begin
        plic_ext[plic_src_id] <= 1'b1;
        @(posedge clk);
        plic_ext[plic_src_id] <= 1'b0;
        $display("OFFICIAL_TB: PLIC pulse src=%0d at cycle=%0d", plic_src_id, cycle_cnt);
      end
    end
  end

  // ---- mtime（CLINT 计时器；只服务 rdtime，不产生中断）--------------------
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) mtime_q <= 64'd0;
    else        mtime_q <= mtime_q + 64'd1;
  end

  // ---- 超时兜底 ----------------------------------------------------------
  initial begin
    #(64'd2_000_000_000);
    if (!done) begin
      $display("OFFICIAL_TB: wall-clock guard hit");
      finish_case(1'b0, "wall_guard");
    end
  end

  // =========================================================================
  // 调试序列（`debug` 例）：JTAG TAP → DTM → DMI → DM → hart 全链路自检
  //
  // 驱动逐拍与 verification/tb/unit/debug/tb_openpif_debug.sv（65 checks 全绿）一致：
  //   · tclk 下降沿驱动 TMS/TDI、上升沿采样 TDO；
  //   · IR 5 bit LSB 先出；DMI DR 44 bit = {addr[9:0], data[31:0], op[1:0]}；
  //   · 一次 DMI 访问 = 1 次提交扫描 + NOP 轮询扫描（回 op≠BUSY 即完成）。
  // 用例序列对齐厂商 BFM（vendor_tb/tests/cases/debug/OpenPif_DEBUG_PATTERN.v）
  // 与 spec/design/mas_debug.md §7.1（FPU 段是厂商 `ifdef FPU`，§7.1 未列，跳过）。
  // 判据：`dbg_pass = (dbg_errors == 0)`，直接决定该例 RESULT PASS/FAIL；
  //       每次检查都有具名判据（不接受"只打印"）。
  // =========================================================================
  int dbg_checks = 0;
  int dbg_errors = 0;

  task automatic dbg_check(input string nm, input bit cond);
    dbg_checks = dbg_checks + 1;
    if (cond) begin
      $display("DBG  ok   %s", nm);
    end else begin
      dbg_errors = dbg_errors + 1;
      $display("DBG  FAIL %s", nm);
    end
  endtask

  // ---- TAP 引脚级驱动 -----------------------------------------------------
  task automatic tap_step(input logic t_v, input logic d_v, output logic q);
    @(negedge jtag_tclk);
    jtag_tms = t_v;
    jtag_tdi = d_v;
    @(posedge jtag_tclk);
    q = jtag_tdo;
  endtask

  task automatic jtag_write_ir(input logic [4:0] ir);
    logic q;
    tap_step(1'b1, 1'b0, q);   // Run-Test/Idle -> Select-DR
    tap_step(1'b1, 1'b0, q);   // Select-DR    -> Select-IR
    tap_step(1'b0, 1'b0, q);   // Select-IR    -> Capture-IR
    tap_step(1'b0, 1'b0, q);   // Capture-IR   -> Shift-IR
    for (int i = 0; i < 5; i++) begin
      tap_step((i == 4), ir[i], q);
    end
    tap_step(1'b1, 1'b0, q);   // Exit1-IR     -> Update-IR
  endtask

  task automatic jtag_shift_dr(input int len, input logic [63:0] din,
                               output logic [63:0] dout);
    logic q;
    logic [63:0] rv;
    rv = '0;
    tap_step(1'b1, 1'b0, q);   // Update-IR -> Select-DR
    tap_step(1'b0, 1'b0, q);   // Select-DR -> Capture-DR
    tap_step(1'b0, 1'b0, q);   // Capture-DR -> Shift-DR
    for (int i = 0; i < len; i++) begin
      tap_step((i == len - 1), din[i], q);
      rv[i] = q;
    end
    tap_step(1'b1, 1'b0, q);   // Exit1-DR -> Update-DR
    tap_step(1'b0, 1'b0, q);   // Update-DR -> Run-Test/Idle
    dout = rv;
  endtask

  task automatic dmi_scan(input logic [1:0] op, input logic [9:0] addr,
                          input logic [31:0] wdata,
                          output logic [31:0] rdata, output logic [1:0] rop);
    logic [63:0] dout;
    jtag_write_ir(IR_DMI);
    jtag_shift_dr(44, {addr, wdata, op}, dout);
    rop   = dout[1:0];
    rdata = dout[33:2];
  endtask

  // 一次 DMI 访问：提交 + NOP 轮询到非 BUSY（每个轮询有上界）
  task automatic dmi_cmd(input logic [1:0] op, input logic [9:0] addr,
                         input logic [31:0] wdata, output logic [31:0] rdata);
    logic [31:0] rd;
    logic [1:0]  rop;
    dmi_scan(op, addr, wdata, rd, rop);
    for (int i = 0; i < 16; i++) begin
      dmi_scan(DMI_OP_NOP, addr, 32'd0, rd, rop);
      if (rop != DMI_OP_BUSY) break;
    end
    if (rop == DMI_OP_BUSY) dbg_check($sformatf("dmi poll 未收敛 addr=%h", addr), 1'b0);
    rdata = rd;
  endtask

  task automatic dmi_write(input logic [9:0] addr, input logic [31:0] wdata);
    logic [31:0] d;
    dmi_cmd(DMI_OP_WRITE, addr, wdata, d);
  endtask

  task automatic dmi_read(input logic [9:0] addr, output logic [31:0] rdata);
    dmi_cmd(DMI_OP_READ, addr, 32'd0, rdata);
  endtask

  task automatic write_data(input int which, input logic [31:0] v);
    dmi_write(10'(DM_DATA0 + 8'(which)), v);
  endtask

  task automatic read_data(input int which, output logic [31:0] v);
    dmi_read(10'(DM_DATA0 + 8'(which)), v);
  endtask

  // abstract command：发 command 并轮询到 busy 落下
  task automatic abscmd(input logic [2:0] size, input logic postinc,
                        input logic postexec, input logic transfer,
                        input logic wr, input logic [15:0] regno);
    logic [31:0] cmd, acs;
    cmd        = 32'd0;
    cmd[31:24] = 8'd0;
    cmd[22:20] = size;
    cmd[19]    = postinc;
    cmd[18]    = postexec;
    cmd[17]    = transfer;
    cmd[16]    = wr;
    cmd[15:0]  = regno;
    dmi_write(10'(DM_COMMAND), cmd);
    acs = 32'hFFFF_FFFF;
    for (int i = 0; i < 32; i++) begin
      dmi_read(10'(DM_ABSTRACTCS), acs);
      if (acs[12] == 1'b0) break;
    end
    if (acs[12] == 1'b1) dbg_check($sformatf("abscmd busy 超时 regno=%h", regno), 1'b0);
  endtask

  task automatic read_cmderr(output logic [2:0] e);
    logic [31:0] acs;
    dmi_read(10'(DM_ABSTRACTCS), acs);
    e = acs[10:8];
  endtask

  task automatic read_gpr(input logic [4:0] idx, output logic [63:0] v);
    logic [31:0] lo, hi;
    abscmd(3'd3, 1'b0, 1'b0, 1'b1, 1'b0, 16'(16'h1000 + idx));
    read_data(0, lo);
    read_data(1, hi);
    v = {hi, lo};
  endtask

  task automatic write_gpr(input logic [4:0] idx, input logic [63:0] v);
    write_data(0, v[31:0]);
    write_data(1, v[63:32]);
    abscmd(3'd3, 1'b0, 1'b0, 1'b1, 1'b1, 16'(16'h1000 + idx));
  endtask

  // ITR：写 DM_ITR 后 DM 立刻执行（厂商 A 私有），轮询 abstractcs.busy 等完成
  task automatic exec_itr(input logic [31:0] insn);
    logic [31:0] acs;
    dmi_write(10'(DM_ITR), insn);
    acs = 32'hFFFF_FFFF;
    for (int i = 0; i < 32; i++) begin
      dmi_read(10'(DM_ABSTRACTCS), acs);
      if (acs[12] == 1'b0) break;
    end
    if (acs[12] == 1'b1) dbg_check($sformatf("ITR busy 超时 insn=%h", insn), 1'b0);
  endtask

  task automatic poll_halted();
    logic [31:0] v;
    for (int i = 0; i < 32; i++) begin
      dmi_read(10'(DM_HALTSUM0), v);
      if (v[0] == 1'b1) break;
    end
  endtask

  // 等程序跑到 `LOOP: c.j LOOP`（c.j offset=0 ⇒ 0xA001）：mstatus.MIE 已置、
  // I/D cache 已关，与厂商 BFM 的 `wait_mstatus()` 同义（且更严）。
  task automatic wait_loop(input int unsigned limit);
    bit seen;
    seen = 1'b0;
    for (int unsigned i = 0; (i < limit) && !seen; i = i + 1) begin
      @(posedge clk);
      for (int l = 0; l < 6; l++) begin
        if (retire_vec_valid[l] && (retire_inst[l] == 32'h0000_A001)) seen = 1'b1;
      end
    end
    dbg_check("程序到达 LOOP（c.j 自环退休）", seen);
  endtask

  // ---- 调试序列主体 -------------------------------------------------------
  task automatic dbg_run();
    logic [63:0] dout, v64;
    logic [31:0] rd, lo, hi;
    logic [2:0]  cerr;
    bit          resumed;
    int unsigned rc0;
    int          i;

    // 0) 等程序进入自环（mstatus.MIE=1 / cache 关）后 JTAG 复位收尾
    wait_loop(200000);
    jtag_trst_n = 1'b0;
    jtag_tms    = 1'b0;
    jtag_tdi    = 1'b0;
    repeat (4) @(negedge jtag_tclk);
    jtag_trst_n = 1'b1;
    repeat (3) @(negedge jtag_tclk);   // Test-Logic-Reset -> Run-Test/Idle

    // 1) DTM 复位值 / IR 通路
    jtag_write_ir(IR_DTMCS);
    jtag_shift_dr(32, 32'd0, dout);
    dbg_check("DTMCS.version=1",  dout[3:0]   == 4'd1);
    dbg_check("DTMCS.abits=10",   dout[9:4]   == 6'd10);
    dbg_check("DTMCS.idle=0",     dout[14:12] == 3'd0);
    dbg_check("DTMCS.dmistat=0",  dout[11:10] == 2'd0);
    jtag_write_ir(IR_IDCODE);
    jtag_shift_dr(32, 32'd0, dout);
    dbg_check("IDCODE=0x1C9206DB", dout[31:0] == 32'h1C92_06DB);
    jtag_write_ir(IR_BYPASS);
    jtag_shift_dr(32, 32'hFFFF_FFFF, dout);
    dbg_check("BYPASS 回 0", dout[31:0] == 32'd0);

    // 2) DM 复位值（与 BFM 逐条对齐）
    dmi_read(10'(DM_DMSTATUS), rd);
    dbg_check("dmstatus.version=2", rd[3:0] == 4'd2);
    dbg_check("dmstatus.anyhalted=0", rd[8] == 1'b0);
    dmi_read(10'(DM_DMCONTROL), rd);
    dbg_check("dmcontrol 复位值 0", rd == 32'd0);
    dmi_read(10'(DM_HARTINFO), rd);
    dbg_check("hartinfo.nscratch=2", rd[23:20] == 4'd2);
    dbg_check("hartinfo.dataaccess=0", rd[16] == 1'b0);
    dbg_check("hartinfo.datasize=0", rd[15:12] == 4'd0);
    dbg_check("hartinfo.dataaddr=0", rd[11:0] == 12'd0);
    dmi_read(10'(DM_HAWINDOWSEL), rd);
    dbg_check("hawindowsel=0", rd == 32'd0);
    dmi_read(10'(DM_ABSTRACTCS), rd);
    dbg_check("abstractcs.progbufsize=2", rd[28:24] == 5'd2);
    dbg_check("abstractcs.datacount=2", rd[3:0] == 4'd2);
    dbg_check("abstractcs.busy=0", rd[12] == 1'b0);
    dbg_check("abstractcs.cmderr=0", rd[10:8] == 3'd0);
    dmi_read(10'(DM_COMMAND), rd);
    dbg_check("command=0", rd == 32'd0);
    dmi_read(10'(DM_ABSTRACTAUTO), rd);
    dbg_check("abstractauto=0", rd == 32'd0);
    dmi_read(10'(DM_SBCS), rd);
    dbg_check("sbcs=0（无 SBA）", rd == 32'd0);
    dmi_read(10'(DM_COMPID), rd);
    dbg_check("compid=0xB6F00001", rd == 32'hB6F0_0001);

    // 3) dmactive → haltreq → 核进入 Debug Mode
    dmi_write(10'(DM_DMCONTROL), 32'h0000_0001);
    dmi_read(10'(DM_DMSTATUS), rd);
    dbg_check("dmactive 后仍 running", rd[8] == 1'b0);
    dmi_write(10'(DM_DMCONTROL), 32'h8000_0001);
    poll_halted();
    dmi_read(10'(DM_HALTSUM0), rd);
    dbg_check("haltsum0[0]=1", rd[0] == 1'b1);
    dmi_read(10'(DM_DMSTATUS), rd);
    dbg_check("dmstatus.anyhalted=1", rd[8] == 1'b1);
    dbg_check("dmstatus.allhalted=1", rd[9] == 1'b1);
    dbg_check("hart 侧 dbg_halted_o=1", d_halted == 1'b1);
    dbg_check("halt cause=3（同步 haltreq）", d_halt_cause == 4'd3);
    dmi_read(10'(DM_DMCONTROL), rd);
    dbg_check("dmcontrol.haltreq 自清", rd[31] == 1'b0);

    // 4) mepc 写/读（ITR csrw mepc,s0 → abscmd 读 0x341）
    write_data(0, 32'h5A5A_5A5A);
    abscmd(3'd3, 1'b0, 1'b0, 1'b1, 1'b1, 16'h1008);      // 写 x8(s0)
    read_cmderr(cerr);
    dbg_check("抽象写 x8 cmderr=0", cerr == 3'd0);
    exec_itr(32'h3414_1073);                              // csrw mepc, s0
    read_cmderr(cerr);
    dbg_check("ITR csrw mepc,s0 cmderr=0", cerr == 3'd0);
    abscmd(3'd3, 1'b0, 1'b0, 1'b1, 1'b0, 16'h0341);      // 读 mepc
    read_cmderr(cerr);
    dbg_check("抽象读 mepc cmderr=0", cerr == 3'd0);
    read_data(0, rd);
    dbg_check("mepc == 0x5A5A5A5A", rd == 32'h5A5A_5A5A);

    // 5) mepc 写（abscmd）→ ITR csrr s0,mepc → 抽象读 x8（低 32 bit 比对）
    write_data(0, 32'hA5A5_A5A5);
    abscmd(3'd3, 1'b0, 1'b0, 1'b1, 1'b1, 16'h0341);      // 写 mepc
    read_cmderr(cerr);
    dbg_check("抽象写 mepc cmderr=0", cerr == 3'd0);
    exec_itr(32'h3410_2473);                              // csrr s0, mepc
    read_cmderr(cerr);
    dbg_check("ITR csrr s0,mepc cmderr=0", cerr == 3'd0);
    abscmd(3'd3, 1'b0, 1'b0, 1'b1, 1'b0, 16'h1008);      // 读 x8
    read_cmderr(cerr);
    dbg_check("抽象读 x8 cmderr=0", cerr == 3'd0);
    read_data(0, rd);
    dbg_check("mepc→x8 == 0xA5A5A5A4", rd == 32'hA5A5_A5A4);

    // 6) ITR div 四连 → 64 bit 抽象读 x6（BFM 同款指令）
    exec_itr(32'hFFF0_011B);                              // addiw x2, x0, -1
    exec_itr(32'h03F1_1113);                              // slli  x2, x2, 0x3f
    exec_itr(32'hFFF0_0293);                              // li    x5, -1
    exec_itr(32'h0251_4333);                              // div   x6, x2, x5
    read_cmderr(cerr);
    dbg_check("ITR div 序列 cmderr=0", cerr == 3'd0);
    read_gpr(5'd6, v64);
    dbg_check("x6 == 0x8000000000000000（64bit）", v64 == 64'h8000_0000_0000_0000);

    // 7) PB 访存：sw/lw 到 0x1F00_5000（DM probe buffer，RAM 4 KB 别名）
    dmi_write(10'(DM_PROGBUF0), 32'h0073_2023);           // sw x7, 0(x6)
    dmi_write(10'(DM_PROGBUF1), 32'h0010_0073);           // ebreak
    write_gpr(5'd6, 64'h0000_0000_1F00_5000);
    write_gpr(5'd7, 64'h0000_0000_1234_5678);
    abscmd(3'd3, 1'b0, 1'b1, 1'b1, 1'b1, 16'h1007);      // 写 x7 + postexec
    read_cmderr(cerr);
    dbg_check("PB sw 启动 cmderr=0", cerr == 3'd0);
    dbg_check("sw 真落 RAM 别名 0x1F00_5000",
              {u_ram.pbmem[3], u_ram.pbmem[2], u_ram.pbmem[1], u_ram.pbmem[0]}
              == 32'h1234_5678);

    dmi_write(10'(DM_PROGBUF0), 32'h0003_2383);           // lw x7, 0(x6)
    dmi_write(10'(DM_PROGBUF1), 32'h0010_0073);           // ebreak
    write_gpr(5'd6, 64'h0000_0000_1F00_5000);
    abscmd(3'd3, 1'b0, 1'b1, 1'b1, 1'b1, 16'h1006);      // 写 x6 + postexec
    read_cmderr(cerr);
    dbg_check("PB lw 启动 cmderr=0", cerr == 3'd0);
    read_gpr(5'd7, v64);
    dbg_check("PB lw 回读 x7 == 0x12345678", v64 == 64'h0000_0000_1234_5678);

    // 8) resume：anyresumeack + 核真正退出 Debug Mode
    dmi_write(10'(DM_DMCONTROL), 32'h4000_0001);
    rc0 = retired_cnt;
    for (i = 0; i < 32; i++) begin
      dmi_read(10'(DM_DMSTATUS), rd);
      if ((rd[16] == 1'b1) || (rd[17] == 1'b1)) break;
    end
    dbg_check("dmstatus.anyresumeack=1", (rd[16] == 1'b1) || (rd[17] == 1'b1));
    dbg_check("核已退出 Debug Mode（dbg_halted_o=0）", d_halted == 1'b0);
    // 恢复后 I-cache 是关的（用例开头 csrci mhcr），重取指要几十拍；判据取
    // "retired_cnt 再增 8 条"（自环每 ~20 拍 1 条，留足余量），不接受"只打印"。
    $display("OFFICIAL_TB: DBG resume 前 retired_cnt=%0d instret=%0d dpc=%h state=%0d",
             retired_cnt, instret_o, d_dpc, u_dut.dbg_state_q);
    resumed = 1'b0;
    for (i = 0; (i < 4000) && !resumed; i++) begin
      @(posedge clk);
      if (retired_cnt >= (rc0 + 8)) resumed = 1'b1;
    end
    $display("OFFICIAL_TB: DBG resume 后 retired_cnt=%0d instret=%0d state=%0d front_stop=%b",
             retired_cnt, instret_o, u_dut.dbg_state_q, u_dut.dbg_front_stop);
    dbg_check($sformatf("resume 后继续退休（retired_cnt %0d→%0d, +%0d）",
                        rc0, retired_cnt, retired_cnt - rc0), resumed);
  endtask

  // ---- 调试序列入口（`+dbg_case`）----------------------------------------
  initial begin
    dbg_case = $test$plusargs("dbg_case");
    if (dbg_case) begin
      wait (rst_n == 1'b1);
      dbg_active = 1'b1;
      $display("OFFICIAL_TB: DBG 序列开始（case=%0s）", case_name);
      dbg_run();
      dbg_pass = (dbg_errors == 0);
      $display("OFFICIAL_TB: DBG 序列结束 checks=%0d errors=%0d => %0s",
               dbg_checks, dbg_errors, dbg_pass ? "PASS" : "FAIL");
      dbg_active = 1'b0;
      finish_case(dbg_pass, dbg_pass ? "debug sequence" : "debug sequence failed");
    end
  end

endmodule
