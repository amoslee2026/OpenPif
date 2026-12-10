// =============================================================================
// tb_boot — Linux boot TB（OpenSBI -> kernel），DUT = openpif_core_top（当前 main）
//
// 结构
//   DUT   openpif_core_top：核 + L2，AXI4 主口直连 TB 的 slave
//   RAM   boot_axi_ram：40 MiB DRAM @0x8000_0000 + 16550 @0x1000_0000
//         + CLINT 最小语义（msip / mtimecmp / mtime）+ PLIC 窗口吸收
//   计时  mtime_q 每拍 +1 送 mtime_i；MTIP = (mtime >= mtimecmp)
//   装载  boot_driver.cpp（DPI-C）拼镜像；默认在 initial 里**零仿真时间**直写 RAM
//         模型（32 MiB = 4.2M 拍，逐拍装 = ~236 s/轮，实测）。`+slow_preload=1`
//         退回逐字逐拍装入口（真实装载时序）。**默认档不建模装载延迟**：任何
//         与"装载耗时 / 复位期间总线行为"相关的时序结论都不得基于默认档。
//   判据  +stage_num=1|2|3：1=OpenSBI banner、2=Linux version、3=Run /init
//
// 用法（由 utils/run_boot_verilator.sh 驱动）：
//   boot_sim +fw=... +kernel=... +dtb=... +stub=... +info=... +initrd=... \
//            +stage_num=1 +max_cycles=12000000 +uart_log=/path/uart.log
//
// 诊断口（默认全关，长跑只在需要时开）
//   +prog_div=<N>      每 N 拍打一行 progress（含 instret/mcause/scause/sepc/stval/satp）
//   +trace_n=<K>       打印前 K 条退休（默认 24）
//   +trace_lo/+trace_hi=<cyc>  按拍窗打印全部退休与前端逐拍状态（定位 trap 自循环）
//   +mk0..+mk7=<pc>    39 位截断 PC 打点，每槽命中一次（内核 VA 形如 0x7F80_xxxx_x）
//   +dump_lo/+dump_hi=<addr>   退出前逐字打印 DRAM（十进制；页表/PTE 核对）
//   +slow_preload=1    逐拍装镜像（见上）
//
// @spec-ref plan/boot_kernel_smoke.md
// =============================================================================
`timescale 1ns/1ps

module tb_boot (
    input logic        clk,       // 由 boot_main.cpp 驱动（--cc --no-timing）
    input logic        rst_n_i,   // 复位：C++ 在预装完成后释放
    // 镜像预装（仅 +slow_preload=1 时由 C++ 逐拍驱动；默认零时间直写 RAM 模型）
    input logic        pre_we_i,
    input logic [63:0] pre_addr_i,
    input logic [63:0] pre_data_i
);
  import openpif_params_pkg::*;

  import "DPI-C" function void    tb_boot_init(input string fw, input string kernel,
                                               input string dtb, input string stub,
                                               input string info, input string initrd,
                                               input string uart_log,
                                               input longint kernel_addr, input longint dtb_addr,
                                               input longint stub_addr, input longint info_addr,
                                               input longint initrd_addr,
                                               input longint max_cycles, input int stage_num);
  import "DPI-C" function int     tb_boot_init_status();
  import "DPI-C" function longint tb_boot_image_base();
  import "DPI-C" function longint tb_boot_image_words();
  import "DPI-C" function longint tb_boot_image_word(input longint idx);
  import "DPI-C" function int     tb_boot_uart(input int ch);
  import "DPI-C" function void    tb_boot_done(input int pass_, input int stage_,
                                               input longint cycles_,
                                               input longint instret_,
                                               input int mcause_,
                                               input int halted_);

  localparam int unsigned RESET_CYCLES = 32;

  logic rst_n;
  assign rst_n = rst_n_i;

  // ---- 复位向量 / hartid ---------------------------------------------------
  logic [63:0]          boot_pc = 64'h0000_0000_8010_0000;   // boot stub
  logic [HART_ID_W-1:0] hartid = '0;

  // ---- 中断 / 计时 ---------------------------------------------------------
  logic [16:0] irq_src = '0;
  logic [63:0] mtime_q = 64'd0;

  // ---- AXI（核主口 -> RAM 从口）-------------------------------------------
  logic [BUS_ID_W-1:0] m_arid, m_rid, m_awid, m_bid;
  logic [PA_W-1:0]     m_araddr, m_awaddr;
  logic [7:0]          m_arlen, m_awlen;
  logic [2:0]          m_arsize, m_awsize, m_arprot, m_awprot, m_awbar;
  logic [1:0]          m_arburst, m_awburst, m_ardomain, m_awdomain;
  logic [3:0]          m_arcache, m_arsnoop, m_awcache, m_awsnoop;
  logic                m_arlock, m_awlock, m_arvalid, m_arready, m_awvalid, m_awready;
  logic [127:0]        m_rdata, m_wdata;
  logic [15:0]         m_wstrb;
  logic                m_rlast, m_rvalid, m_rready, m_wlast, m_wvalid, m_wready;
  logic                m_bvalid, m_bready;
  logic [3:0]          m_rresp;
  logic [1:0]          m_bresp, ram_rresp;

  assign m_rresp = {2'b00, ram_rresp};

  logic [63:0] instret_q, mcause_q;
  logic [5:0]        ret_valid;
  logic [5:0][38:0]  ret_pc;
  logic [5:0][31:0]  ret_inst;
  int unsigned       n_trace = 0;
  // 末态环形缓冲：最后 64 条退休（定位 trap 循环）
  logic [63:0] ring_pc [0:63];
  logic [31:0] ring_insn [0:63];
  int unsigned ring_n = 0;
  logic [63:0] mcause_prev = 64'hFFFF_FFFF_FFFF_FFFF;
  logic        halted_q;

  // ===========================================================================
  // DUT
  // ===========================================================================
  openpif_core_top u_core (
    .clk_i (clk),
    .sys_clk_i (clk),
    .rst_n (rst_n),

    .boot_pc_i (boot_pc),
    .hartid_i  (hartid),

    .lpmd_b_o (),
    .l2_busy_o (),
    .l2cache_flush_req_i (1'b0),
    .l2cache_flush_done_o (),
    .l2cache_init_disable_i (1'b0),
    .mdbgen_i (1'b1),
    .zdbgen_i (16'hFFFF),
    .zoneid_o (),
    .par_violation_o (),

    .irq_src_i (irq_src),
    .mtime_i   (mtime_q),
    .dbg_req_i (1'b0),
    .dbg_halt_i (1'b0),

    .dbg_halt_req_i (1'b0),
    .dbg_resume_req_i (1'b0),
    .dbg_resethaltreq_i (1'b0),
    .dbg_step_i (1'b0),
    .dbg_reg_vld_i (1'b0),
    .dbg_reg_wr_i (1'b0),
    .dbg_reg_is_csr_i (1'b0),
    .dbg_reg_addr_i (16'd0),
    .dbg_reg_wdata_i (64'd0),
    .dbg_reg_size_i (2'd0),
    .dbg_reg_rsp_vld_o (),
    .dbg_reg_err_o (),
    .dbg_reg_rdata_o (),
    .dbg_pb_vld_i (1'b0),
    .dbg_pb_insn_i (32'd0),
    .dbg_pb_itr_i (1'b0),
    .dbg_pb_idx_o (),
    .dbg_pb_done_o (),
    .dbg_pb_err_o (),
    .dbg_halted_o (),
    .dbg_mode_o (),
    .dbg_halt_cause_o (),
    .dbg_dpc_o (),
    .dbg_dcsr_prv_o (),
    .dbg_dcsr_step_o (),

    .m_arid (m_arid), .m_araddr (m_araddr), .m_arlen (m_arlen),
    .m_arsize (m_arsize), .m_arburst (m_arburst), .m_arlock (m_arlock),
    .m_arcache (m_arcache), .m_arprot (m_arprot), .m_ardomain (m_ardomain),
    .m_arsnoop (m_arsnoop), .m_arvalid (m_arvalid), .m_arready (m_arready),
    .m_rid (m_rid), .m_rdata (m_rdata), .m_rresp (m_rresp),
    .m_rlast (m_rlast), .m_rvalid (m_rvalid), .m_rready (m_rready),

    .m_awid (m_awid), .m_awaddr (m_awaddr), .m_awlen (m_awlen),
    .m_awsize (m_awsize), .m_awburst (m_awburst), .m_awlock (m_awlock),
    .m_awcache (m_awcache), .m_awprot (m_awprot), .m_awbar (m_awbar),
    .m_awdomain (m_awdomain), .m_awsnoop (m_awsnoop),
    .m_awvalid (m_awvalid), .m_awready (m_awready),
    .m_wdata (m_wdata), .m_wstrb (m_wstrb), .m_wlast (m_wlast),
    .m_wvalid (m_wvalid), .m_wready (m_wready),
    .m_bid (m_bid), .m_bresp (m_bresp), .m_bvalid (m_bvalid), .m_bready (m_bready),

    .pad_biu_csysreq (1'b0), .biu_pad_csysack (), .biu_pad_cactive (),

    .slvif_clk_en (1'b0),
    .pad_slvif_araddr (40'd0), .pad_slvif_arburst (2'd0), .pad_slvif_arcache (4'd0),
    .pad_slvif_arid ({DCP_ID_W{1'b0}}), .pad_slvif_arlen (8'd0),
    .pad_slvif_arlock (1'b0), .pad_slvif_arprot (3'd0), .pad_slvif_arsize (3'd0),
    .pad_slvif_aruser (1'b0), .pad_slvif_arvalid (1'b0),
    .slvif_pad_arready (), .slvif_pad_rdata (), .slvif_pad_rid (),
    .slvif_pad_rresp (), .slvif_pad_rlast (), .slvif_pad_rvalid (),
    .pad_slvif_rready (1'b0),
    .pad_slvif_awaddr (40'd0), .pad_slvif_awburst (2'd0), .pad_slvif_awcache (4'd0),
    .pad_slvif_awid ({DCP_ID_W{1'b0}}), .pad_slvif_awlen (8'd0),
    .pad_slvif_awlock (1'b0), .pad_slvif_awprot (3'd0), .pad_slvif_awsize (3'd0),
    .pad_slvif_awuser (1'b0), .pad_slvif_awvalid (1'b0),
    .slvif_pad_awready (), .slvif_pad_wready (), .slvif_pad_bid (),
    .slvif_pad_bresp (), .slvif_pad_bvalid (), .pad_slvif_bready (1'b0),
    .pad_slvif_wdata ({DCP_DATA_W{1'b0}}), .pad_slvif_wstrb ({(DCP_DATA_W/8){1'b0}}),
    .pad_slvif_wlast (1'b0), .pad_slvif_wvalid (1'b0),

    .retire_valid_o (ret_valid), .retire_pc_o (ret_pc), .retire_inst_o (ret_inst),
    .retire_rd_o (), .retire_wdata_o (), .retire_priv_o (),
    .instret_o (instret_q), .mcause_o (mcause_q),
    .halted_o (halted_q), .o_pmu_evt_pulse ()
  );

  // ===========================================================================
  // RAM + 平台设备
  // ===========================================================================
  logic        uart_we;
  logic [7:0]  uart_data;
  logic        ram_err;
  logic        toh_we;
  logic [63:0] toh_data;
  logic        msip_o, mtip_o;
  logic        pre_we;
  logic [63:0] pre_addr;
  logic [63:0] pre_data;
  assign pre_we   = pre_we_i;
  assign pre_addr = pre_addr_i;
  assign pre_data = pre_data_i;
  logic [63:0] win_lo = 64'd0, win_hi = 64'd0;   // +win_lo/+win_hi：AXI 调试窗口（默认关）

  boot_axi_ram #(
    .BASE       (64'h0000_0000_8000_0000),
    .MEM_BYTES  (40 * 1024 * 1024),
    .UART_ADDR  (64'h0000_0000_1000_0000),
    .CLINT_ADDR (64'h0000_0000_0200_0000),
    .PLIC_ADDR  (64'h0000_0000_0C00_0000)
  ) u_ram (
    .clk_i (clk), .rst_n (rst_n),
    .s_arid (m_arid), .s_araddr (m_araddr), .s_arlen (m_arlen),
    .s_arsize (m_arsize), .s_arburst (m_arburst),
    .s_arvalid (m_arvalid), .s_arready (m_arready),
    .s_rid (m_rid), .s_rdata (m_rdata), .s_rresp (ram_rresp),
    .s_rlast (m_rlast), .s_rvalid (m_rvalid), .s_rready (m_rready),
    .s_awid (m_awid), .s_awaddr (m_awaddr), .s_awlen (m_awlen),
    .s_awsize (m_awsize), .s_awburst (m_awburst),
    .s_awvalid (m_awvalid), .s_awready (m_awready),
    .s_wdata (m_wdata), .s_wstrb (m_wstrb), .s_wlast (m_wlast),
    .s_wvalid (m_wvalid), .s_wready (m_wready),
    .s_bid (m_bid), .s_bresp (m_bresp), .s_bvalid (m_bvalid),
    .s_bready (m_bready),
    .tohost_we (toh_we), .tohost_data (toh_data),
    .uart_we (uart_we), .uart_data (uart_data),
    .err_o (ram_err),
    .cyc_i (cyc), .dbg_lo_i (longint'(win_lo)), .dbg_hi_i (longint'(win_hi)),
    .mtime_i (mtime_q), .msip_o (msip_o), .mtip_o (mtip_o),
    .pre_we (pre_we), .pre_addr (pre_addr), .pre_data (pre_data),
    .peek_idx (32'd0), .peek_data ()
  );

  // mtime 每拍 +1；MTIP = mtime >= mtimecmp、MSIP = CLINT msip
  // guest 时间压缩：每 mtime_div 拍 mtime +1（DTB timebase = 1 MHz 时，100 Hz tick
  // = 10 ms = 1e4 个 mtime 单位 = mtime_div*1e4 拍；默认 1000 => 1e7 拍/tick 降到 1e4）。
  int unsigned mtime_div = 1;
  int unsigned mtime_cnt = 0;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mtime_q   <= 64'd0;
      mtime_cnt <= 0;
    end else if (mtime_cnt + 1 >= mtime_div) begin
      mtime_cnt <= 0;
      mtime_q   <= mtime_q + 64'd1;
    end else begin
      mtime_cnt <= mtime_cnt + 1;
    end
  end
  always_comb begin
    irq_src    = '0;
    irq_src[7] = mtip_o;
    irq_src[3] = msip_o;
  end

  // ===========================================================================
  // 主流程
  // ===========================================================================
  longint unsigned max_cycles = 40000000;
  longint unsigned prog_div   = 2000000;   // 进度打印周期（+prog_div=，0 = 关）
  int  unsigned     trace_n   = 24;        // 早期退休跟踪条数（+trace_n=）
  // PC 打点：+mk0..+mk7=<pc>，每个槽命中一次（39 位截断 PC；内核 VA 形如 0x7F80_xxxx_x）
  longint unsigned  mk_pc [0:7];
  bit               mk_hit [0:7];
  bit               slow_preload = 1'b0;
  logic [63:0]      scause_prev  = 64'h0;
  logic [63:0]      sepc_prev    = 64'h0;
  longint unsigned  dump_lo = 64'h0, dump_hi = 64'h0;
  int  unsigned     n_scause     = 0;
  int  unsigned     n_ptw        = 0;
  int  unsigned     n_ifill      = 0;
  int  unsigned     n_dtlbf      = 0;
  int  unsigned     n_ptwf       = 0;
  int  unsigned     n_ptwd       = 0;
  longint unsigned  trace_lo = 64'h0, trace_hi = 64'h0;   // +trace_lo/+trace_hi：按拍窗打印退休
  int  unsigned     n_win        = 0;
  longint unsigned cyc = 0;
  int              stage_want = 1;
  int              stage_seen = 0;
  int              n_uart = 0;
  bit              done = 1'b0;
  bit              mk_kernel = 1'b0;
  bit              mk_virt   = 1'b0;
  int              finish_rc = 1;

  always_ff @(posedge clk) begin
    int uart_ch;
    int st_hit;
    if (rst_n) cyc <= cyc + 1;
    // 每 2M 拍打一次进度（长跑判活：instret 不增 = 挂死，不是慢）
    if (rst_n && prog_div != 0 && (cyc % prog_div) == 0) begin
      $display("[boot] progress cyc=%0d instret=%0d pc=0x%0h mcause=0x%0h uart=%0d scause=0x%0h sepc=0x%0h stval=0x%0h satp=0x%0h",
               cyc, instret_q, ring_pc[(ring_n - 1) & 63], mcause_q, n_uart,
               u_core.csr_scause, u_core.csr_sepc, u_core.csr_stval, u_core.csr_satp);
      $display("[boot] irq mstatus=0x%0h mie=0x%0h mip=0x%0h menvcfg=0x%0h stimecmp=0x%0h mtime=%0d",
               u_core.csr_mstatus, u_core.csr_mie, u_core.csr_mip, u_core.csr_menvcfg,
               u_core.u_csr.stimecmp_q, mtime_q);
      $fflush();
    end
    // 前端逐拍取证（窗口内）：F2/F4 与 ITLB 归属/故障判定
    if (rst_n && trace_hi != 0 && cyc >= trace_lo && cyc <= trace_hi) begin
      $display("[fe] cyc=%0d f2v=%0b f2pc=0x%0h rv=%0b rdy=%0b own=%0b perm=%b fault=%0b fc=%0d f4v=%0b f4pc=0x%0h f4flt=%0b f4c=%0d f4tv=0x%0h",
               cyc, u_core.u_fetch_top.u_fetch_pipe.f2_valid_q, u_core.u_fetch_top.u_fetch_pipe.f2_pc_q,
               u_core.u_fetch_top.u_fetch_pipe.itlb_resp_valid_i, u_core.u_fetch_top.u_fetch_pipe.itlb_req_ready_i,
               u_core.u_fetch_top.u_fetch_pipe.itlb_resp_own, u_core.u_fetch_top.u_fetch_pipe.itlb_resp_perm_i,
               u_core.u_fetch_top.u_fetch_pipe.itlb_fault, u_core.u_fetch_top.u_fetch_pipe.itlb_fault_cause,
               u_core.u_fetch_top.u_fetch_pipe.f4_valid_q, u_core.u_fetch_top.u_fetch_pipe.f4_base_pc_q,
               u_core.u_fetch_top.u_fetch_pipe.f4_fault_q, u_core.u_fetch_top.u_fetch_pipe.f4_exc_cause_q,
               u_core.u_fetch_top.u_fetch_pipe.f4_exc_tval_q);
      $fflush();
    end
    // ITLB 填充（任何时刻，前 48 次）：条目内容决定后续命中腿的 perm
    if (rst_n && u_core.u_mmu_top.u_itlb.fill_valid_i && n_ifill < 48) begin
      n_ifill <= n_ifill + 1;
      $display("[ifill] cyc=%0d entry=0x%0h", cyc,
               u_core.u_mmu_top.u_itlb.fill_entry_i);
      $fflush();
    end
    // ITLB 取证（trace 窗口内每次响应）：hit/miss 与 fault 种类
    if (rst_n && trace_hi != 0 && cyc >= trace_lo && cyc <= trace_hi &&
        u_core.u_mmu_top.u_itlb.resp_valid_o) begin
      $display("[itlb] cyc=%0d va=0x%0h fault=%0d cause=%0d perm=%b pa=0x%0h hit_ok=%0b pend=%0b",
               cyc, u_core.u_mmu_top.u_itlb.req_va_i,
               u_core.u_mmu_top.u_itlb.resp_fault_o,
               u_core.u_mmu_top.u_itlb.resp_cause_o,
               u_core.u_mmu_top.u_itlb.resp_perm_o,
               u_core.u_mmu_top.u_itlb.resp_ppn_o,
               u_core.u_mmu_top.u_itlb.hit_ok,
               u_core.u_mmu_top.u_itlb.pend_q);
      $fflush();
    end
    // 数据侧 PTE 走查（u_ptw_d）：late 窗口内每次 PTE 返回
    if (rst_n && u_core.u_mmu_top.u_ptw_d.mem_rsp_valid_i && cyc >= 6700000 && n_ptwd < 200) begin
      n_ptwd <= n_ptwd + 1;
      $display("[ptwd] cyc=%0d va=0x%0h level=%0d pa=0x%0h pte=0x%016h fault=%0b err=%0b satp_ppn=0x%0h",
               cyc, u_core.u_mmu_top.u_ptw_d.va_q, u_core.u_mmu_top.u_ptw_d.level_q,
               u_core.u_mmu_top.u_ptw_d.pte_addr_q, u_core.u_mmu_top.u_ptw_d.mem_rsp_data_i,
               u_core.u_mmu_top.u_ptw_d.pte_fault_now, u_core.u_mmu_top.u_ptw_d.mem_rsp_err_i,
               u_core.u_mmu_top.u_ptw_d.i_satp_ppn);
      $fflush();
    end
    // DTLB 取证（窗口内每次响应）：命中/走查与 fault 种类、PA、perm
    if (rst_n) begin
      for (int l = 0; l < 3; l++) begin
        if (u_core.u_mmu_top.u_dtlb.resp_valid_o[l] &&
            u_core.u_mmu_top.u_dtlb.resp_fault_o[l] != 2'd0 && cyc >= 6700000 && n_dtlbf < 200) begin
          n_dtlbf <= n_dtlbf + 1;
          $display("[dtlb] cyc=%0d l=%0d va=0x%0h pa=0x%0h fault=%0d cause=%0d perm=%b tval=0x%0h",
                   cyc, l, u_core.u_mmu_top.u_dtlb.req_va_i[l], u_core.u_mmu_top.u_dtlb.resp_pa_o[l],
                   u_core.u_mmu_top.u_dtlb.resp_fault_o[l], u_core.u_mmu_top.u_dtlb.resp_cause_o[l],
                   u_core.u_mmu_top.u_dtlb.resp_perm_o[l], u_core.u_mmu_top.u_dtlb.resp_tval_o[l]);
          $fflush();
        end
      end
    end
    // PTE 走查取证（直接读 DUT 内部 PTW 状态）：每次 PTE 返回打印地址/级别/数据/判定
    if (rst_n && u_core.u_mmu_top.u_ptw_i.mem_rsp_valid_i) begin
      if (cyc >= 6700000 && n_ptwf < 200) begin
        n_ptwf <= n_ptwf + 1;
        n_ptw <= n_ptw + 1;
        $display("[ptw] cyc=%0d va=0x%0h level=%0d pa=0x%0h pte=0x%016h fault=%0b err=%0b satp_ppn=0x%0h",
                 cyc, u_core.u_mmu_top.u_ptw_i.va_q,
                 u_core.u_mmu_top.u_ptw_i.level_q,
                 u_core.u_mmu_top.u_ptw_i.pte_addr_q,
                 u_core.u_mmu_top.u_ptw_i.mem_rsp_data_i,
                 u_core.u_mmu_top.u_ptw_i.pte_fault_now,
                 u_core.u_mmu_top.u_ptw_i.mem_rsp_err_i,
                 u_core.u_mmu_top.u_ptw_i.i_satp_ppn);
        $fflush();
      end
    end
    // S 态陷阱取证：scause 变化即打（前 24 次）。M 态 mcause 看不到被委派给 S 的陷阱，
    // 命中陷阱自循环时这是唯一可见的证据源。
    if (rst_n && (u_core.csr_scause != scause_prev || u_core.csr_sepc != sepc_prev)) begin
      scause_prev <= u_core.csr_scause;
      sepc_prev   <= u_core.csr_sepc;
      if (n_scause < 24) begin
        n_scause <= n_scause + 1;
        $display("[st] cyc=%0d scause=0x%0h sepc=0x%0h stval=0x%0h priv=%0d tp_seen_pc=0x%0h",
                 cyc, u_core.csr_scause, u_core.csr_sepc, u_core.csr_stval,
                 u_core.trap_prv, ring_pc[(ring_n - 1) & 63]);
        $fflush();
      end
    end
    if (rst_n && (ret_valid != 6'd0)) begin
      for (int l = 0; l < 6; l++) begin
        if (ret_valid[l]) begin
          if (longint'(n_trace) < longint'(trace_n) ||
              (cyc >= trace_lo && cyc <= trace_hi && longint'(n_win) < 4096)) begin
            if (cyc >= trace_lo && cyc <= trace_hi) n_win <= n_win + 1;
            n_trace <= n_trace + 1;
            $display("[ret] cyc=%0d pc=0x%0h insn=0x%08h", cyc, {25'd0, ret_pc[l]}, ret_inst[l]);
          end
          // +mk0..+mk7 通用 PC 打点（每槽命中一次）
          for (int k = 0; k < 8; k++) begin
            if (!mk_hit[k] && mk_pc[k] != 0 && longint'(ret_pc[l]) == mk_pc[k]) begin
              mk_hit[k] <= 1'b1;
              $display("[mark] mk%0d hit cyc=%0d pc=0x%0h instret=%0d",
                       k, cyc, {25'd0, ret_pc[l]}, instret_q);
              $fflush();
            end
          end
          // 里程碑：内核物理入口 / 首次进入内核虚拟地址（VA 截断到 39 位后
          // 高 7 位为全 1，即 0x7F80_0000_00 以上）——判 relocate/satp 是否成功
          if (!mk_kernel && ret_pc[l] == 39'h0000_0000_8020_0000) begin
            mk_kernel <= 1'b1;
            $display("[mark] kernel phys entry cyc=%0d instret=%0d", cyc, instret_q);
            $fflush();
          end
          if (!mk_virt && ret_pc[l][38:32] == 7'h7F) begin
            mk_virt <= 1'b1;
            $display("[mark] first kernel VA retire cyc=%0d pc=0x%0h", cyc, {25'd0, ret_pc[l]});
            $fflush();
          end
          ring_pc[ring_n[5:0]]   <= {25'd0, ret_pc[l]};
          ring_insn[ring_n[5:0]] <= ret_inst[l];
          ring_n <= ring_n + 1;
        end
      end
      if (mcause_q != mcause_prev) begin
        mcause_prev <= mcause_q;
        $display("[trap] cyc=%0d mcause=0x%0h instret=%0d last_pc=0x%0h",
                 cyc, mcause_q, instret_q, ring_pc[(ring_n - 1) & 63]);
        $fflush();
      end
    end
    if (uart_we) begin
      n_uart <= n_uart + 1;
      uart_ch = int'(uart_data);
      st_hit  = tb_boot_uart(uart_ch);
      if (st_hit > stage_seen) stage_seen <= st_hit;
      if (st_hit >= stage_want && !done) begin
        done      <= 1'b1;
        finish_rc <= 0;
        $display("\n[boot] STAGE %0d hit at cyc=%0d", st_hit, cyc);
      end
    end
  end

  initial begin
    string s_fw, s_kernel, s_dtb, s_stub, s_info, s_initrd, s_uartlog;
    longint ka = 64'h0000_0000_8020_0000, da = 64'h0000_0000_8018_1000;
    longint sa = 64'h0000_0000_8010_0000, ia = 64'h0000_0000_8018_0000;
    longint ra = 64'h0000_0000_81d0_0000;
    if (!$value$plusargs("fw=%s", s_fw))         s_fw = "";
    if (!$value$plusargs("kernel=%s", s_kernel)) s_kernel = "";
    if (!$value$plusargs("dtb=%s", s_dtb))       s_dtb = "";
    if (!$value$plusargs("stub=%s", s_stub))     s_stub = "";
    if (!$value$plusargs("info=%s", s_info))     s_info = "";
    if (!$value$plusargs("initrd=%s", s_initrd)) s_initrd = "";
    if (!$value$plusargs("uart_log=%s", s_uartlog)) s_uartlog = "";
    if (!$value$plusargs("max_cycles=%d", max_cycles)) max_cycles = 40000000;
    if (!$value$plusargs("prog_div=%d", prog_div)) prog_div = 2000000;
    if (!$value$plusargs("slow_preload=%d", slow_preload)) slow_preload = 1'b0;
    if (!$value$plusargs("dump_lo=%d", dump_lo)) dump_lo = 0;
    if (!$value$plusargs("trace_lo=%d", trace_lo)) trace_lo = 0;
    if (!$value$plusargs("trace_hi=%d", trace_hi)) trace_hi = 0;
    if (!$value$plusargs("dump_hi=%d", dump_hi)) dump_hi = 0;
    if (!$value$plusargs("trace_n=%d", trace_n)) trace_n = 24;
    for (int k = 0; k < 8; k++) mk_hit[k] = 1'b0;
    void'($value$plusargs("mk0=%d", mk_pc[0]));
    void'($value$plusargs("mk1=%d", mk_pc[1]));
    void'($value$plusargs("mk2=%d", mk_pc[2]));
    void'($value$plusargs("mk3=%d", mk_pc[3]));
    void'($value$plusargs("mk4=%d", mk_pc[4]));
    void'($value$plusargs("mk5=%d", mk_pc[5]));
    void'($value$plusargs("mk6=%d", mk_pc[6]));
    void'($value$plusargs("mk7=%d", mk_pc[7]));
    if (!$value$plusargs("stage_num=%d", stage_want))  stage_want = 1;
    if (!$value$plusargs("win_lo=%d", win_lo)) win_lo = 0;
    if (!$value$plusargs("win_hi=%d", win_hi)) win_hi = 0;
    if (!$value$plusargs("mtime_div=%d", mtime_div)) mtime_div = 1;
    if (mtime_div == 0) mtime_div = 1;
    tb_boot_init(s_fw, s_kernel, s_dtb, s_stub, s_info, s_initrd, s_uartlog,
                 ka, da, sa, ia, ra, longint'(max_cycles), stage_want);
    $display("[tb] tb_boot(core, --cc): stage=%0d max_cycles=%0d boot_pc=0x%0h",
             stage_want, max_cycles, boot_pc);
    // 镜像预装
    //   默认：直接写 RAM 模型数组（零仿真时间）。**不建模装载延迟**——任何
    //   与"装载耗时/复位期间总线行为"相关的时序结论都不得基于默认档。
    //   +slow_preload=1：退回经 pre_we 口每字一拍（32 MiB = 4.2M 拍，实测 ~236 s），
    //   供需要真实装载时序的核对使用（此时 C++ 侧同步走逐拍装入口）。
    if (slow_preload) begin
      $display("[tb] preload slow mode (per-word, ticked by C++)");
    end else begin
      for (longint unsigned i = 0; i < longint'(tb_boot_image_words()); i++)
        u_ram.mem[int'((tb_boot_image_base() - 64'h0000_0000_8000_0000) >> 3) + int'(i)]
            = tb_boot_image_word(longint'(i));
      $display("[tb] preload %0d words (%.1f MiB) zero-time",
               tb_boot_image_words(), tb_boot_image_words() * 8.0 / 1048576.0);
    end
    $fflush();
  end

  // DRAM 取证：+dump_lo=<addr> +dump_hi=<addr>，退出前逐字打印（页表/PTE 核对）
  task automatic dump_dram();
    if (dump_hi > dump_lo) begin
      $display("[dump] 0x%0h..0x%0h", dump_lo, dump_hi);
      for (longint unsigned a = dump_lo; a < dump_hi; a += 64'd8)
        $display("[dump] 0x%0h = 0x%016h", a,
                 u_ram.mem[int'((a - 64'h0000_0000_8000_0000) >> 3)]);
      $fflush();
    end
  endtask

  always @(posedge clk) begin
    if (rst_n && !done && cyc >= max_cycles) begin
      done <= 1'b1;
      finish_rc = 1;
      $display("\n[boot] max_cycles reached (%0d), uart_bytes=%0d", cyc, n_uart);
      tb_boot_done(0, stage_seen, longint'(cyc), longint'(instret_q),
                   int'(mcause_q), int'(halted_q));
      $display("[boot] cycles=%0d instret=%0d mcause=0x%0h halted=%0b uart_bytes=%0d",
               cyc, instret_q, mcause_q, halted_q, n_uart);
      $display("--- last 64 retires (oldest first) ---");
      for (int k = 0; k < 64; k++) begin
        int unsigned idx;
        idx = (ring_n + k) & 63;
        $display("[tail] pc=0x%0h insn=0x%08h", ring_pc[idx], ring_insn[idx]);
      end
      dump_dram();
      $display("RESULT boot FAIL %0d", cyc);
      $finish;
    end
    if (done) begin
      tb_boot_done((finish_rc == 0), stage_seen, longint'(cyc), longint'(instret_q),
                   int'(mcause_q), int'(halted_q));
      $display("[boot] cycles=%0d instret=%0d mcause=0x%0h halted=%0b uart_bytes=%0d",
               cyc, instret_q, mcause_q, halted_q, n_uart);
      dump_dram();
      if (finish_rc == 0) $display("RESULT boot PASS %0d", cyc);
      else                $display("RESULT boot FAIL %0d", cyc);
      $finish;
    end
  end
endmodule
