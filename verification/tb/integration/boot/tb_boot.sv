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
//   +panic_stop=1      UART 出现 "Kernel panic" 后 +panic_delay= 拍（默认 60000）停跑，
//                      打印 sp/CSR/末 64 条退休 + [sp-0x200, sp+stk_len) 的 DRAM
//                      （canary/越界写取证；失败时省掉剩余几十 M 拍空转）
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
  logic [5:0][4:0]   ret_rd;
  logic [5:0][63:0]  ret_wdata;
  logic [63:0]       chk_a4, chk_a5;
  logic [63:0]       can_ld_pa, can_ld_cyc;
  int unsigned       n_trace = 0;
  // 末态环形缓冲：最后 64 条退休（定位 trap 循环）
  logic [63:0] ring_pc [0:63];
  logic [31:0] ring_insn [0:63];
  int unsigned ring_n = 0;
  logic [63:0] mcause_prev = 64'hFFFF_FFFF_FFFF_FFFF;
  logic        halted_q;
  // AXI 写 beat 环形缓冲（最近 256 拍）：panic 取证时回放，定位"谁写了这一段内存"
  logic [63:0]  wr_ring_addr [0:255];
  logic [127:0] wr_ring_data [0:255];
  logic [15:0]  wr_ring_strb [0:255];
  int unsigned  wr_ring_n = 0;
  logic [63:0]  wr_base_q = 64'h0;   // 当前 AW 突发的基址
  logic [7:0]   wr_idx_q  = 8'd0;    // 已传 W beat 数
  logic [2:0]   wr_size_q = 3'd0;
  // panic 时刻快照（串口 panic 串到来的下一拍）
  bit               snap_done = 1'b0;
  logic [63:0]      snap_sp = 64'h0;
  logic [63:0]      snap_pc   [0:63];
  logic [31:0]      snap_insn [0:63];
  logic [63:0]      snap_waddr [0:255];
  logic [127:0]     snap_wdata [0:255];
  logic [15:0]      snap_wstrb [0:255];
  int unsigned      snap_wr_n = 0;
  // L1D store 写口环形缓冲（最近 512 个被接受的 store）：直接看"谁写了栈"
  logic [63:0]  st_ring_pa   [0:511];
  logic [127:0] st_ring_data [0:511];
  logic [15:0]  st_ring_be   [0:511];
  logic [63:0]  st_ring_ra   [0:511];
  logic [63:0]  st_ring_cyc  [0:511];
  logic [63:0]  st_ring_pc   [0:511];
  logic [63:0]  sq_pc_shadow [0:95];
  logic [63:0]  ld_ring_pa [0:255];
  logic [63:0]  ld_ring_cyc[0:255];
  int unsigned  ld_ring_n = 0;
  int unsigned  can_l2_age_q = 32'hFFFF;
  logic [63:0]  ldi_pa [0:255];
  logic [63:0]  ldi_pc [0:255];
  int unsigned  ldi_n = 0;
  logic         sim_tv   [0:127][0:7];
  logic [27:0]  sim_tag  [0:127][0:7];
  initial for (int st = 0; st < 128; st++) for (int w = 0; w < 8; w++) begin
    sim_tv[st][w] = 1'b0; sim_tag[st][w] = 28'd0;
  end
  int unsigned  st_ring_n = 0;
  logic [63:0]  snap_st_pa   [0:511];
  logic [127:0] snap_st_data [0:511];
  logic [15:0]  snap_st_be   [0:511];
  logic [63:0]  snap_st_ra   [0:511];
  logic [63:0]  snap_st_cyc  [0:511];
  logic [63:0]  snap_st_pc   [0:511];
  int unsigned  snap_st_n = 0;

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
    .retire_rd_o (ret_rd), .retire_wdata_o (ret_wdata), .retire_priv_o (),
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
  // +mmu_patch：诊断用后门——内核使能 MMU 前把恒等叶（1GiB，PA 0x8000_0000）写进
  // 它的 early_pg_dir 根表 index 2，验证“补上该叶即可越过 0x80201048 的 IPF”。
  // 不改变任何 RTL，仅用于确认 boot 卡点的因果。
  logic        bd_we = 1'b0;
  logic [63:0] bd_addr = 64'h0, bd_data = 64'h0;
  assign pre_we   = pre_we_i | bd_we;
  assign pre_addr = bd_we ? bd_addr : pre_addr_i;
  assign pre_data = bd_we ? bd_data : pre_data_i;
  logic [63:0] win_lo = 64'd0, win_hi = 64'd0;   // +win_lo/+win_hi：AXI 调试窗口（默认关）

  boot_axi_ram #(
    .BASE       (64'h0000_0000_8000_0000),
    // 与 boot.dts 的 memory@80000000（128 MiB）一致：模型小于 DTB 时，内核对
    // 高地址页的访问会落进 ERR_ON_OOB ⇒ SLVERR，制造非架构的 access fault。
    .MEM_BYTES  (128 * 1024 * 1024),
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
  // +boot_dbg_pc=<39 bit 零扩展 pc>：跟踪该 PC 的 ibuf 写/读与退休（0 = 关）
  longint unsigned  dbg_pc   = 64'h0;
  bit               fill_chk = 1'b0;   // +fill_chk=1：L1I fill 数据 vs RAM 期望
  longint unsigned  beat_lo  = 0, beat_hi = 0;   // +beat_lo/+beat_hi：AXI R beat 打印窗
  longint unsigned  aw_lo    = 0, aw_hi   = 0;   // +aw_lo/+aw_hi：AXI AW 突发打印窗
  int  unsigned     aw_prints = 0;
  bit               fence_dbg = 1'b0;            // +fence_dbg=1：打印每次 fence.i 退休
  // AW 写地址范围 / 字节数汇总（定位 memset 等长写流的目标区间）
  longint unsigned  aw_min = 64'hFFFF_FFFF_FFFF_FFFF, aw_max = 0, aw_bytes = 0;
  logic [63:0]      last_ra_q = 64'h0;           // 最近一次 rd=x1 的退休写值（调用者返回地址）
  logic             dbgw_act_q = 1'b0;
  logic             dbgw_any;
  int  unsigned     n_scause     = 0;
  int  unsigned     n_ptw        = 0;
  int  unsigned     n_ifill      = 0;
  int  unsigned     n_dtlbf      = 0;
  int  unsigned     n_ptwf       = 0;
  int  unsigned     n_tw         = 0;
  int  unsigned     n_twnz       = 0;   // +ptw_dbg：页表区 store 计数
  int  unsigned     n_ptwd       = 0;
  logic             ptw_miss_lat = 1'b0;   // 锁存 PTW probe 的 L1D miss（响应拍打印）
  logic             ptw_cache_lat = 1'b0;  // 锁存 PTW probe 的回退路由（1=L2 可缓存读）
  int  unsigned     trace_lo = 64'h0, trace_hi = 64'h0;   // +trace_lo/+trace_hi：按拍窗打印退休
  int  unsigned     n_win        = 0;
  // ---- +panic_stop：UART 出现 "Kernel panic" 后停跑并做末态取证 -------------
  //   内核 panic 后 40M 拍的空转没有信息量；此档在 panic 串口串到达后固定延迟
  //   （+panic_delay=，默认 60000 拍，等 panic 全文出串口）停跑，打印 sp/CSR/
  //   末 64 条退休 + [sp-0x200, sp+stk_len) 的 DRAM（找 canary 与越界写证据）。
  bit               panic_stop  = 1'b0;
  bit               panic_hit_q = 1'b0;
  bit               stk_dump_done = 1'b0;
  longint unsigned  panic_cyc_q = 0;
  longint unsigned  panic_delay = 60000;
  longint unsigned  stk_dump_len = 64'h4000;
  logic [95:0]      uart_hist_q = '0;    // 最近 12 个串口字符（"Kernel panic"）
  logic [63:0]      sp_q = 64'h0;        // 最近一次退休写 x2 的值（架构 sp）
  // +canary_pc=<39 位 pc>：在该 PC 退休时立刻取证（= __stack_chk_fail 入口，
  // 比串口 "Kernel panic" 早数千拍，store 环才覆盖得到越界写/坏 store）
  longint unsigned  canary_pc = 64'h0;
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
      $display("[boot] wr aw_min=0x%0h aw_max=0x%0h aw_bytes=%0d last_ra=0x%0h",
               aw_min, aw_max, aw_bytes, last_ra_q);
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
    if (rst_n && $test$plusargs("ptw_dbg") &&
        u_core.u_mmu_top.u_ptw_i.mem_rsp_valid_i) begin
      if (cyc >= 2900000 && n_ptwf < 400) begin
        n_ptwf <= n_ptwf + 1;
        n_ptw <= n_ptw + 1;
        ptw_miss_lat  <= u_core.u_lsu.ptw_l1d_miss;
        ptw_cache_lat <= u_core.u_lsu.ptw_cacheable_q;
        $display("[ptw] cyc=%0d va=0x%0h level=%0d pa=0x%0h pte=0x%016h fault=%0b err=%0b satp_ppn=0x%0h st=%0d l1dmiss=%0b cache=%0b",
                cyc, u_core.u_mmu_top.u_ptw_i.va_q,
                u_core.u_mmu_top.u_ptw_i.level_q,
                u_core.u_mmu_top.u_ptw_i.pte_addr_q,
                u_core.u_mmu_top.u_ptw_i.mem_rsp_data_i,
                u_core.u_mmu_top.u_ptw_i.pte_fault_now,
                u_core.u_mmu_top.u_ptw_i.mem_rsp_err_i,
                u_core.u_mmu_top.u_ptw_i.i_satp_ppn,
                u_core.u_mmu_top.u_ptw_i.st_q,
                ptw_miss_lat, ptw_cache_lat);
        // 根表取证：走查在根级失败时，从 TB 的 DRAM 数组直接读根表 8 项 +
        // 失败地址本身，区分「kernel 真没写 root[2]」与「PTW 读了陈旧 DRAM」
        if (u_core.u_mmu_top.u_ptw_i.pte_fault_now &&
            u_core.u_mmu_top.u_ptw_i.level_q == 2'd2) begin
          $display("[ptw-root] cyc=%0d satp_ppn=0x%0h root=0x%0h dump:",
                   cyc, u_core.u_mmu_top.u_ptw_i.i_satp_ppn,
                   {u_core.u_mmu_top.u_ptw_i.i_satp_ppn, 12'b0});
          for (int k = 0; k < 8; k += 1) begin
            $display("  [%0d] @0x%0h = 0x%016h", k,
                     {u_core.u_mmu_top.u_ptw_i.i_satp_ppn, 12'b0} + k*8,
                     u_ram.mem[(({u_core.u_mmu_top.u_ptw_i.i_satp_ppn, 12'b0} + k*8) - 64'h80000000) >>> 3]);
          end
          $fflush();
        end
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
        // 指令/镜像取证：scause=0xc 时从 TB 镜像数组读 sepc 所在 8 B 字与
        // 前后各一字，定位「跳转槽被 4 B store 抹掉高半」
        if (u_core.csr_scause == 64'hC && $test$plusargs("ptw_dbg")) begin
          $display("  [ring] satp=0x%0h stvec=0x%0h mepc=0x%0h mstatus=0x%0h",
                   u_core.csr_satp, u_core.csr_stvec, u_core.csr_mepc, u_core.csr_mstatus);
          for (int k = 16; k >= 1; k -= 1) begin
            if (ring_n >= k)
              $display("  [ring-%0d] pc=0x%0h", k, ring_pc[(ring_n - k) & 63]);
          end
          for (int k = -1; k <= 1; k += 1) begin
            $display("  [ins] @0x%0h = 0x%016h",
                     (u_core.csr_sepc & ~64'h7) + 8*k,
                     u_ram.mem[(((u_core.csr_sepc & ~64'h7) + 8*k) - 64'h80000000) >>> 3]);
          end
          $fflush();
        end
        $fflush();
      end
    end
    if (rst_n && (ret_valid != 6'd0)) begin
      for (int l = 0; l < 6; l++) if (ret_valid[l]) begin
        if (ret_pc[l] == 39'h7f8008d9cc) chk_a4 <= ret_wdata[l];
        if (ret_pc[l] == 39'h7f8008d9d0) chk_a5 <= ret_wdata[l];
      end
      for (int l = 0; l < 6; l++) begin
        if (ret_valid[l]) begin
          if (longint'(n_trace) < longint'(trace_n) ||
              (cyc >= trace_lo && cyc <= trace_hi && longint'(n_win) < 4096)) begin
            if (cyc >= trace_lo && cyc <= trace_hi) n_win <= n_win + 1;
            n_trace <= n_trace + 1;
            $display("[ret] cyc=%0d pc=0x%0h insn=0x%08h", cyc, {25'd0, ret_pc[l]}, ret_inst[l]);
          end
          // +canary_pc：命中即取证（__stack_chk_fail 入口退休 = canary 检查失败）
          if (canary_pc != 0 && !panic_hit_q && {25'd0, ret_pc[l]} == canary_pc) begin
            panic_hit_q <= 1'b1;
            panic_cyc_q <= cyc;
            $display("[panic] canary-fail pc retire at cyc=%0d sp=0x%016h pc=0x%0h",
                     cyc, sp_q, {25'd0, ret_pc[l]});
            $fflush();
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
        $display("[trap] cyc=%0d mcause=0x%0h instret=%0d last_pc=0x%0h mepc=0x%0h mtval=0x%0h mstatus=0x%0h sp=0x%0h",
                 cyc, mcause_q, instret_q, ring_pc[(ring_n - 1) & 63], u_core.csr_mepc, u_core.csr_mtval, u_core.csr_mstatus, sp_q);
        $fflush();
      end
    end
    // +boot_dbg_pc：同一条 PC 的 ibuf 写入 / 读出 / 退休逐次取证（上升沿打印，去重背压）
    if (rst_n && dbg_pc != 0) begin
      dbgw_any = 1'b0;
      for (int i = 0; i < CORE_WIDTH; i++) begin
        if (u_core.u_fetch_top.ibuf_wr_valid && (i < int'(u_core.u_fetch_top.ibuf_wr_cnt)) &&
            (longint'(u_core.u_fetch_top.ibuf_wr_pc[i]) == dbg_pc)) begin
          dbgw_any = 1'b1;
          if (!dbgw_act_q) begin
          $display("[dbgw] cyc=%0d lane=%0d inst=0x%08h pipe=%0b loop=%0b ftq=0x%0h ptk=%0b ptgt=0x%0h w_inst=0x%08h f4byp=%0b alpc=0x%0h alw14=0x%08h f2pc=0x%0h hit=%0b way=%0d dwy=%0d",
                   cyc, i, u_core.u_fetch_top.ibuf_wr_inst[i],
                   u_core.u_fetch_top.pipe_wr_valid, u_core.u_fetch_top.loop_wr_fire,
                   u_core.u_fetch_top.ibuf_wr_ftq_id[i],
                   u_core.u_fetch_top.u_fetch_pipe.f4_ptaken_q[i],
                   u_core.u_fetch_top.u_fetch_pipe.f4_ptgt_q[i],
                   u_core.u_fetch_top.u_fetch_pipe.w_inst[i],
                   u_core.u_fetch_top.u_fetch_pipe.f4_bypass,
                   u_core.u_fetch_top.u_fetch_pipe.al_pc,
                   u_core.u_fetch_top.u_fetch_pipe.al_data[160 +: 32],
                   u_core.u_fetch_top.u_fetch_pipe.f2_pc_q,
                   u_core.u_fetch_top.u_fetch_pipe.f2_hit,
                   u_core.u_fetch_top.u_fetch_pipe.hit_way,
                   u_core.u_fetch_top.u_fetch_pipe.f2_data_way_q);
          $fflush();
          end
        end
        if (u_core.u_fetch_top.u_ibuf.rd_valid_o[i] &&
            (longint'(u_core.u_fetch_top.u_ibuf.rd_pc_o[i]) == dbg_pc)) begin
          $display("[dbgr] cyc=%0d lane=%0d inst=0x%08h byp=%0b avail=%0d head=%0d cnt=%0d",
                   cyc, i, u_core.u_fetch_top.u_ibuf.rd_inst_o[i],
                   u_core.u_fetch_top.u_ibuf.rd_byp_o, u_core.u_fetch_top.u_ibuf.avail,
                   u_core.u_fetch_top.u_ibuf.head_q, u_core.u_fetch_top.u_ibuf.count_q);
          $fflush();
        end
      end
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (ret_valid[l] && (longint'({25'd0, ret_pc[l]}) == dbg_pc)) begin
          $display("[dbgx] cyc=%0d lane=%0d inst=0x%08h pc=0x%0h",
                   cyc, l, ret_inst[l], {25'd0, ret_pc[l]});
          $fflush();
        end
      end
      dbgw_act_q <= dbgw_any;
    end else begin
      dbgw_act_q <= 1'b0;
    end
    // +fill_chk：L1I 对 0x8028_4180 行的每次 fill 与 TB RAM 期望逐字节比对
    // （数据被 L2 以错误行回填 ⇒ 后续 hit 到的 inst 会是别的行的内容）
    if (rst_n && fill_chk &&
        u_core.u_fetch_top.u_l1i_mshr.fill_data_we_o &&
        (u_core.u_fetch_top.u_l1i_mshr.fill_pa_o == 40'h0000_0000_8028_4180)) begin
      automatic logic [511:0] want;
      automatic int unsigned bi;
      bi = int'((64'h0000_0000_8028_4180 - 64'h0000_0000_8000_0000) >> 3);
      for (int w = 0; w < 8; w++) want[w*64 +: 64] = u_ram.mem[bi + w];
      if (u_core.u_fetch_top.u_l1i_mshr.fill_data_o !== want) begin
        $display("[fillbad] cyc=%0d pa=0x%0h id=%0d",
                 cyc, u_core.u_fetch_top.u_l1i_mshr.fill_pa_o,
                 u_core.u_fetch_top.u_l1i_mshr.l2_rsp_id_i);
        for (int w = 0; w < 8; w++)
          if (u_core.u_fetch_top.u_l1i_mshr.fill_data_o[w*64 +: 64] !==
              want[w*64 +: 64])
            $display("[fillbad]  w=%0d got=0x%016h want=0x%016h",
                     w, u_core.u_fetch_top.u_l1i_mshr.fill_data_o[w*64 +: 64],
                     want[w*64 +: 64]);
        $fflush();
      end else begin
        $display("[fillok] cyc=%0d pa=0x%0h id=%0d",
                 cyc, u_core.u_fetch_top.u_l1i_mshr.fill_pa_o,
                 u_core.u_fetch_top.u_l1i_mshr.l2_rsp_id_i);
        $fflush();
      end
    end
    // fence.i 退休拍 + BPU 对目标 PC 的 F1 预测（定位 stale prediction）
    if (rst_n && fence_dbg && u_core.retire_fence_i_valid) begin
      $display("[fence] cyc=%0d pc=0x%0h tag=%0d", cyc,
               u_core.retire_fence_i_pc, u_core.retire_fence_i_tag);
      $fflush();
    end
    if (rst_n && dbg_pc != 0 && u_core.fe_bpu_pred_valid && u_core.fe_bpu_pred_taken &&
        (longint'(u_core.fe_bpu_pred_pc) == dbg_pc)) begin
      $display("[bpu] cyc=%0d pred_pc=0x%0h tgt=0x%0h", cyc,
               u_core.fe_bpu_pred_pc, u_core.fe_bpu_pred_target);
      $fflush();
    end
    // +beat_lo/+beat_hi：AXI R beat 打印窗（核对 L2 refill 的 4 拍数据/顺序）
    if (rst_n && beat_hi != 0 && cyc >= beat_lo && cyc <= beat_hi &&
        m_rvalid && m_rready) begin
      $display("[rbeat] cyc=%0d id=%0d last=%0b data=0x%032h",
               cyc, m_rid, m_rlast, m_rdata);
      $fflush();
    end
    // AW 写突发汇总 + 最近 x1 写（memset 期间调用者的 RA 仍留在 x1）
    if (rst_n && aw_hi != 0 && cyc >= aw_lo && cyc <= aw_hi &&
        m_awvalid && m_awready && aw_prints < 64) begin
      aw_prints <= aw_prints + 1;
      $display("[aw] cyc=%0d addr=0x%0h len=%0d size=%0d", cyc, m_awaddr, m_awlen, m_awsize);
      $fflush();
    end
    if (rst_n && m_awvalid && m_awready) begin
      if (longint'(m_awaddr) < aw_min) aw_min <= longint'(m_awaddr);
      if (longint'(m_awaddr) > aw_max) aw_max <= longint'(m_awaddr);
      aw_bytes <= aw_bytes + longint'((64'(m_awlen) + 64'd1) << m_awsize);
      wr_base_q <= m_awaddr;
      wr_idx_q  <= 8'd0;
      wr_size_q <= m_awsize;
    end
    if (rst_n && m_wvalid && m_wready) begin
      wr_ring_addr[wr_ring_n[7:0]] <= wr_base_q + (64'(wr_idx_q) << wr_size_q);
      wr_ring_data[wr_ring_n[7:0]] <= m_wdata;
      wr_ring_strb[wr_ring_n[7:0]] <= m_wstrb;
      wr_ring_n <= wr_ring_n + 1;
      wr_idx_q  <= wr_idx_q + 8'd1;
    end
    for (int l = 0; l < 2; l++)
      if (rst_n && u_core.u_lsu.i1_vld[l] && u_core.u_lsu.i1_op[l].is_load &&
          u_core.u_lsu.i1_op[l].pc[38:0] == 39'h7f8008d9cc) begin
        can_ld_pa  <= 64'(u_core.u_lsu.i1_op[l].pa);
        can_ld_cyc <= cyc;
      end
    // +mmu_patch：在 [2.80M, 3.00M] 窗口内每 8 拍重写一次恒等叶到 DRAM（后门经 u_ram
    // 的 pre 写口），覆盖 L1D/L2 可能残留的旧行；窗口外停止。
    bd_we <= 1'b0;
    if (rst_n && $test$plusargs("mmu_patch") &&
        cyc >= 64'd2800000 && cyc <= 64'd3000000 && (cyc % 8) == 0) begin
      bd_we   <= 1'b1;
      bd_addr <= 64'h0000_0000_81c50010;
      bd_data <= 64'h0000_0000_2000_00cf;
    end
    // 长跑进度心跳（每 1M 拍）：区分“在跑/卡死”，并供 MT 等价比对
    if (rst_n && (cyc % 1_000_000) == 0)
      $display("PROG cyc=%0d", cyc);
    // canary PA 的 L2 请求/响应窗：确认零写回是否进了 L2、后续 refill 读到什么
    if (rst_n && u_core.l2_l1d_req_valid &&
        u_core.l2_l1d_req_addr[PA_W-1:4] == (64'h0000_0000_81a037f0 >> 4)) begin
      $display("[L2REQ] cyc=%0d op=%0d addr=%0h wdata=%032h wstrb=%08h",
               cyc, u_core.l2_l1d_req_op, u_core.l2_l1d_req_addr,
               u_core.l2_l1d_req_wdata, u_core.l2_l1d_req_wstrb);
      can_l2_age_q <= 0;
    end else if (can_l2_age_q < 32'd400) begin
      can_l2_age_q <= can_l2_age_q + 32'd1;
    end
    if (rst_n && can_l2_age_q < 32'd400 && u_core.lsu_l2_rsp_valid) begin
      $display("[L2RSP] cyc=%0d id=%0d d0=%032h d1=%032h",
               cyc, u_core.lsu_l2_rsp_id,
               u_core.lsu_l2_rsp_data[255:0], u_core.lsu_l2_rsp_data[511:256]);
    end
    for (int l = 0; l < 2; l++)
      if (rst_n && u_core.u_lsu.u_l1d.cmp_vld_q[l] &&
          u_core.u_lsu.u_l1d.cmp_pa_q[l][PA_W-1:4] == (64'h0000_0000_81a037f0 >> 4))
        $display("[LHIT] cyc=%0d lane=%0d pa=%0h e1_hit=%b vec0=%b vec1=%b vecst=%b e1_off=%0h e1_win=%032h",
                 cyc, l, u_core.u_lsu.u_l1d.cmp_pa_q[l],
                 u_core.u_lsu.u_l1d.ld_e1_hit_o[l],
                 u_core.u_lsu.u_l1d.hit_vec0, u_core.u_lsu.u_l1d.hit_vec1,
                 u_core.u_lsu.u_l1d.hit_vec_st,
                 u_core.u_lsu.u_l1d.ld_e1_off_o[l],
                 u_core.u_lsu.u_l1d.ld_e1_win_o[l][127:0]);
      // canary set（=31）的 tag/data 写口追踪：定位 0x81a03 如何挪到 way1
      if (rst_n && $test$plusargs("l1d_way_dbg") &&
          u_core.u_lsu.u_l1d.tag_wr_valid &&
          u_core.u_lsu.u_l1d.tag_wr_set == 7'h5F)
        $display("[TWR] cyc=%0d way=%0d word=%08h tag=%07h",
                 cyc, u_core.u_lsu.u_l1d.tag_wr_way,
                 u_core.u_lsu.u_l1d.tag_wr_word,
                 u_core.u_lsu.u_l1d.tag_wr_word[31:4]);
      if (rst_n && $test$plusargs("l1d_way_dbg") &&
          u_core.u_lsu.u_l1d.dat_wr_en &&
          u_core.u_lsu.u_l1d.dat_wr_addr[11:5] == 7'h5F)
        $display("[DWR] cyc=%0d set=%0d way=%0d word=%0d data=%032h",
                 cyc, u_core.u_lsu.u_l1d.dat_wr_addr[11:5],
                 u_core.u_lsu.u_l1d.dat_wr_addr[4:2],
                 u_core.u_lsu.u_l1d.dat_wr_addr[1:0],
                 u_core.u_lsu.u_l1d.dat_wr_data);
      // 双 way 诊断：同 set 内哪些 way 的 tag 与本次相同、状态为何
      for (int l = 0; l < 2; l++)
      if ($test$plusargs("l1d_way_dbg") && u_core.u_lsu.u_l1d.cmp_vld_q[l])
        $display("[WSET] cyc=%0d set=%0d cmp=0x%07h t0=%0h/%0d t1=%0h/%0d t2=%0h/%0d t3=%0h/%0d t4=%0h/%0d t5=%0h/%0d t6=%0h/%0d t7=%0h/%0d",
                 cyc, u_core.u_lsu.u_l1d.cmp_pa_q[l][12:6],
                 u_core.u_lsu.u_l1d.tag_cmp0,
                 u_core.u_lsu.u_l1d.tag_corr_data[0][31:4], u_core.u_lsu.u_l1d.tag_corr_data[0][3:2],
                 u_core.u_lsu.u_l1d.tag_corr_data[1][31:4], u_core.u_lsu.u_l1d.tag_corr_data[1][3:2],
                 u_core.u_lsu.u_l1d.tag_corr_data[2][31:4], u_core.u_lsu.u_l1d.tag_corr_data[2][3:2],
                 u_core.u_lsu.u_l1d.tag_corr_data[3][31:4], u_core.u_lsu.u_l1d.tag_corr_data[3][3:2],
                 u_core.u_lsu.u_l1d.tag_corr_data[4][31:4], u_core.u_lsu.u_l1d.tag_corr_data[4][3:2],
                 u_core.u_lsu.u_l1d.tag_corr_data[5][31:4], u_core.u_lsu.u_l1d.tag_corr_data[5][3:2],
                 u_core.u_lsu.u_l1d.tag_corr_data[6][31:4], u_core.u_lsu.u_l1d.tag_corr_data[6][3:2],
                 u_core.u_lsu.u_l1d.tag_corr_data[7][31:4], u_core.u_lsu.u_l1d.tag_corr_data[7][3:2]);
      if ($test$plusargs("l1d_way_dbg"))
      $display("[TAGS] cyc=%0d cmp=%0h t0=%0h t1=%0h t2=%0h t3=%0h t4=%0h t5=%0h t6=%0h t7=%0h",
               cyc, u_core.u_lsu.u_l1d.tag_cmp0,
               u_core.u_lsu.u_l1d.tag_corr_data[0][31:4], u_core.u_lsu.u_l1d.tag_corr_data[1][31:4],
               u_core.u_lsu.u_l1d.tag_corr_data[2][31:4], u_core.u_lsu.u_l1d.tag_corr_data[3][31:4],
               u_core.u_lsu.u_l1d.tag_corr_data[4][31:4], u_core.u_lsu.u_l1d.tag_corr_data[5][31:4],
               u_core.u_lsu.u_l1d.tag_corr_data[6][31:4], u_core.u_lsu.u_l1d.tag_corr_data[7][31:4]);
    for (int l = 0; l < 2; l++)
      if (rst_n && u_core.u_lsu.i1_vld[l] && u_core.u_lsu.i1_op[l].is_load) begin
        ldi_pa[ldi_n[7:0]] <= 64'(u_core.u_lsu.i1_op[l].pa);
        ldi_pc[ldi_n[7:0]] <= 64'(u_core.u_lsu.i1_op[l].pc);
        ldi_n <= ldi_n + 1;
      end
    for (int l = 0; l < 2; l++)
      if (rst_n && u_core.u_lsu.u_l1d.ld_req_valid_i[l]) begin
        ld_ring_pa[ld_ring_n[7:0]]  <= 64'(u_core.u_lsu.u_l1d.ld_req_pa_i[l]);
        ld_ring_cyc[ld_ring_n[7:0]] <= cyc;
        ld_ring_n <= ld_ring_n + 1;
      end
    for (int l = 0; l < 2; l++)
      if (rst_n && u_core.u_lsu.i1_vld[l] && u_core.u_lsu.i1_op[l].is_store)
        sq_pc_shadow[u_core.u_lsu.i1_op[l].sq_idx] <= 64'(u_core.u_lsu.i1_op[l].pc);
    if (rst_n && $test$plusargs("lsu_lane_chk") &&
        u_core.u_lsu.u_l1d.st_valid_i && u_core.u_lsu.u_l1d.st_ready_o) begin
      automatic logic [255:0] ew = openpif_lsu_pkg::lsu_store_win(
          64'(u_core.u_lsu.dr_data), u_core.u_lsu.dr_pa[3:0]);
      automatic logic [31:0] eb = openpif_lsu_pkg::lsu_byte_mask(
          u_core.u_lsu.dr_pa[3:0], 4'(u_core.u_lsu.lsu_size_bytes(u_core.u_lsu.sq_dr_entry.size)));
      automatic logic [127:0] ed = (u_core.u_lsu.dr_part && !u_core.u_lsu.sq_dr_entry.pair)
                                    ? ew[255:128] : ew[127:0];
      automatic logic [15:0]  eb2 = (u_core.u_lsu.dr_part && !u_core.u_lsu.sq_dr_entry.pair)
                                    ? eb[31:16] : eb[15:0];
      if (u_core.u_lsu.l1d_st_data !== ed ||
          u_core.u_lsu.l1d_st_be !== eb2) begin
        $display("[LANE] cyc=%0d pa=%0h off=%0d size=%0d dr_data=%016h exp=%032h got_d=%032h exp_be=%04h got_be=%04h pc=%0h",
                 cyc, u_core.u_lsu.dr_pa, u_core.u_lsu.dr_pa[3:0],
                 u_core.u_lsu.sq_dr_entry.size, u_core.u_lsu.dr_data,
                 {96'd0, ed[127:0]}, u_core.u_lsu.u_l1d.st_data_i, eb2, u_core.u_lsu.u_l1d.st_be_i,
                 u_core.u_lsu.i1_op[0].pc);
        $finish;
      end
    end
    if (rst_n && u_core.u_lsu.u_l1d.st_valid_i && u_core.u_lsu.u_l1d.st_ready_o &&
      (u_core.u_lsu.u_l1d.st_pa_i[PA_W-1:4] == (64'h0000_0000_81a037f0 >> 4) ||
       u_core.u_lsu.u_l1d.st_pa_i[PA_W-1:4] == (64'h0000_0000_81c440b0 >> 4) ||
       u_core.u_lsu.u_l1d.st_pa_i[PA_W-1:4] == (64'h0000_0000_81a440b0 >> 4) ||
       u_core.u_lsu.u_l1d.st_pa_i[PA_W-1:4] == (64'h0000_0000_81c50010 >> 4) ||
       u_core.u_lsu.u_l1d.st_pa_i[PA_W-1:4] == (64'h0000_0000_81c50000 >> 4) ||
       u_core.u_lsu.u_l1d.st_pa_i[PA_W-1:6] == (64'h0000_0000_81006000 >> 6)))
      $display("[WATCH] cyc=%0d pa=0x%0h be=0x%04h data=0x%032h pc=0x%0h",
               cyc, u_core.u_lsu.u_l1d.st_pa_i, u_core.u_lsu.u_l1d.st_be_i,
               u_core.u_lsu.u_l1d.st_data_i, sq_pc_shadow[u_core.u_lsu.sq_dr_i]);
    // +ptw_dbg：两张根表所在 4K 页里**非零**数据的 store（建叶/建表），
    // 零值批量清零不打印；用于判定「kernel 从没建恒等叶」还是「建了但没落地」。
    if (rst_n && $test$plusargs("ptw_dbg") &&
        u_core.u_lsu.u_l1d.st_valid_i && u_core.u_lsu.u_l1d.st_ready_o &&
        ((u_core.u_lsu.u_l1d.st_data_i[31:0] == 32'h2000_00CF) ||
         (u_core.u_lsu.u_l1d.st_data_i[31:0] == 32'h2000_000F) ||
         (u_core.u_lsu.u_l1d.st_data_i[63:32] == 32'h2000_00CF) ||
         (u_core.u_lsu.u_l1d.st_data_i[63:32] == 32'h2000_000F)) && n_twnz < 5000) begin
      n_twnz <= n_twnz + 1;
      $display("[TWnz] cyc=%0d pa=0x%0h be=0x%04h data=0x%032h pc=0x%0h",
               cyc, u_core.u_lsu.u_l1d.st_pa_i, u_core.u_lsu.u_l1d.st_be_i,
               u_core.u_lsu.u_l1d.st_data_i, sq_pc_shadow[u_core.u_lsu.sq_dr_i]);
    end
    // +ptw_dbg：页表区（0x8100_0000-0x81FF_FFFF）的每一笔被接受的 store，
    // 用于判定「kernel 写了 root[2] 但没落到 L2/DRAM」还是「根本没写」。
    if (rst_n && $test$plusargs("ptw_dbg") &&
        u_core.u_lsu.u_l1d.st_valid_i && u_core.u_lsu.u_l1d.st_ready_o &&
        (u_core.u_lsu.u_l1d.st_pa_i[31:20] >= 12'h810) &&
        (u_core.u_lsu.u_l1d.st_pa_i[31:20] <= 12'h81F) && n_tw < 4000) begin
      n_tw <= n_tw + 1;
      $display("[TW] cyc=%0d pa=0x%0h be=0x%04h data=0x%032h pc=0x%0h",
               cyc, u_core.u_lsu.u_l1d.st_pa_i, u_core.u_lsu.u_l1d.st_be_i,
               u_core.u_lsu.u_l1d.st_data_i, sq_pc_shadow[u_core.u_lsu.sq_dr_i]);
    end
    if (cyc >= 64'd7186000 && cyc <= 64'd7186300 &&
        (u_core.u_lsu.u_l1d.st_pend_wr || u_core.u_lsu.u_l1d.st_pend_q ||
         u_core.u_lsu.l1d_st_v || u_core.u_lsu.l1d_st_done || u_core.u_lsu.l1d_st_miss) &&
        u_core.u_lsu.l1d_st_pa[PA_W-1:4] == (64'h0000_0000_81a037f0 >> 4)) begin
      $display("[VIS] st_vec=%b st_pa=%0h e1_off=%0h e1_win=%032h",
               u_core.u_lsu.u_l1d.hit_vec_st, u_core.u_lsu.u_l1d.cmp_st_pa_q,
               u_core.u_lsu.u_l1d.ld_e1_off_o[0], u_core.u_lsu.u_l1d.ld_e1_win_o[0][127:0]);
      $display("[VIS] set=%0d way=%0d word=%0d tag=%0h tagwr_v=%b tagwr_w=%0h datwr=%b pend_wr=%b",
               u_core.u_lsu.u_l1d.st_pend_set_q, u_core.u_lsu.u_l1d.st_pend_way_q,
               u_core.u_lsu.u_l1d.st_pend_word_q, u_core.u_lsu.u_l1d.st_pend_tag_q,
               u_core.u_lsu.u_l1d.tag_wr_valid, u_core.u_lsu.u_l1d.tag_wr_word,
               u_core.u_lsu.u_l1d.dat_wr_en, u_core.u_lsu.u_l1d.st_pend_wr);
      $display("[VIS] pend=%b wr=%b merge=%032h rdcorr=%032h pbe=%04h pdata=%032h dadr=%0h ddata=%032h",
               u_core.u_lsu.u_l1d.st_pend_q, u_core.u_lsu.u_l1d.st_pend_wr,
               u_core.u_lsu.u_l1d.st_merge, u_core.u_lsu.u_l1d.dat_rd_corr_w[1],
               u_core.u_lsu.u_l1d.st_pend_be_q, u_core.u_lsu.u_l1d.st_pend_data_q,
               u_core.u_lsu.u_l1d.dat_wr_addr, u_core.u_lsu.u_l1d.dat_wr_data);
      $display("[VIS] cyc=%0d v=%b r=%b done=%b miss=%b if_q=%b dr_v=%b pa=%0h be=%04h data=%032h",
               cyc, u_core.u_lsu.l1d_st_v, u_core.u_lsu.l1d_st_r,
               u_core.u_lsu.l1d_st_done, u_core.u_lsu.l1d_st_miss,
               u_core.u_lsu.st_if_q, u_core.u_lsu.dr_v,
               u_core.u_lsu.l1d_st_pa, u_core.u_lsu.l1d_st_be,
               u_core.u_lsu.l1d_st_data);
    end
    if (cyc >= 64'd7186220 && cyc <= 64'd7186265 &&
        (u_core.u_lsu.u_l1d.ld_rsp_valid_o[0] || u_core.u_lsu.u_l1d.ld_rsp_valid_o[1]))
      $display("[LRSP] cyc=%0d v=%b off=%0h n=%0h win_lo=%032h win_hi=%032h hit=%b",
               cyc, u_core.u_lsu.u_l1d.ld_rsp_valid_o[0],
               u_core.u_lsu.u_l1d.ld_rsp_off_o[3:0],
               u_core.u_lsu.u_l1d.ld_rsp_nbytes_o[3:0],
               u_core.u_lsu.u_l1d.ld_rsp_win_o[0][127:0],
               u_core.u_lsu.u_l1d.ld_rsp_win_o[0][255:128],
               u_core.u_lsu.u_l1d.ld_rsp_hit_o[0]);
    if (rst_n && u_core.u_lsu.u_l1d.cmp_st_q &&
        u_core.u_lsu.u_l1d.cmp_st_pa_q[PA_W-1:4] == (64'h0000_0000_81a037f0 >> 4))
      $display("[SCMP] cyc=%0d pa=%0h vec=%b way=%0d miss_req=%b rmw_go=%b hit_wr=%b",
               cyc, u_core.u_lsu.u_l1d.cmp_st_pa_q, u_core.u_lsu.u_l1d.hit_vec_st,
               u_core.u_lsu.u_l1d.way_st, u_core.u_lsu.u_l1d.miss_req_st,
               u_core.u_lsu.u_l1d.st_rmw_go, u_core.u_lsu.u_l1d.st_hit_wr);
    if (cyc >= 64'd7186000 && cyc <= 64'd7186300 && $test$plusargs("l1d_way_dbg") &&
        u_core.u_lsu.u_l1d.wb_state_q != 0 && u_core.u_lsu.u_l1d.vb_any &&
        u_core.u_lsu.u_l1d.vb_set == 7'd95)
      $display("[WB] cyc=%0d st=%0d idx=%0d way=%0d tag=%0h wdata=%032h",
               cyc, u_core.u_lsu.u_l1d.wb_state_q, u_core.u_lsu.u_l1d.vb_idx,
               u_core.u_lsu.u_l1d.vb_way, u_core.u_lsu.u_l1d.vb_tag,
               u_core.u_lsu.u_l1d.vb_buf[127:0]);
    if (rst_n && u_core.u_lsu.u_l1d.tag_wr_valid) begin
      automatic int st = int'(u_core.u_lsu.u_l1d.tag_wr_set);
      automatic int wy = int'(u_core.u_lsu.u_l1d.tag_wr_way);
      automatic logic [27:0] tg = u_core.u_lsu.u_l1d.tag_wr_word[31:4];
      automatic logic        tv = (u_core.u_lsu.u_l1d.tag_wr_word[3:2] != 2'd0);
      if (tv)
        for (int w2 = 0; w2 < 8; w2++)
          if (w2 != wy && sim_tv[st][w2] && sim_tag[st][w2] == tg)
            $display("[DUP] cyc=%0d set=%0d nw=%0d ow=%0d tag=%0h", cyc, st, wy, w2, tg);
      sim_tv[st][wy]  <= tv;
      sim_tag[st][wy] <= tg;
    end
    if (rst_n && cyc >= 64'd7185500 && cyc <= 64'd7186300 &&
        u_core.u_lsu.u_l1d.fill_busy_q &&
        u_core.u_lsu.u_l1d.ms_set_q[u_core.u_lsu.u_l1d.ms_fill_idx] == 7'd95 &&
        u_core.u_lsu.u_l1d.ms_tag_q[u_core.u_lsu.u_l1d.ms_fill_idx] == 28'h81a03)
      $display("[FILL] cyc=%0d idx=%0d cnt=%0d way=%0d rsp_v=%b rsp=%032h",
               cyc, u_core.u_lsu.u_l1d.ms_fill_idx, u_core.u_lsu.u_l1d.fill_cnt_q,
               u_core.u_lsu.u_l1d.ms_way_q[u_core.u_lsu.u_l1d.ms_fill_idx],
               u_core.u_lsu.u_l1d.l2_rsp_valid_i,
               u_core.u_lsu.u_l1d.l2_rsp_data_i[127:0]);
    // L1D store 写口：每个被接受的请求记一行（PA/data/byte-enable）
    if (rst_n && $test$plusargs("lsu_lane_chk") &&
        u_core.u_lsu.u_l1d.st_valid_i && u_core.u_lsu.u_l1d.st_ready_o) begin
      st_ring_pa[st_ring_n[8:0]]   <= 64'(u_core.u_lsu.u_l1d.st_pa_i);
      st_ring_data[st_ring_n[8:0]] <= u_core.u_lsu.u_l1d.st_data_i;
      st_ring_be[st_ring_n[8:0]]   <= u_core.u_lsu.u_l1d.st_be_i;
      st_ring_ra[st_ring_n[8:0]]   <= last_ra_q;
      st_ring_cyc[st_ring_n[8:0]]  <= cyc;
      st_ring_pc[st_ring_n[8:0]]   <= sq_pc_shadow[u_core.u_lsu.sq_dr_i];
      st_ring_n <= st_ring_n + 1;
    end
    if (rst_n && ret_valid != 6'd0) begin
      for (int l = 0; l < 6; l++)
        if (ret_valid[l] && (ret_rd[l] == 5'd1)) last_ra_q <= ret_wdata[l];
      for (int l = 0; l < 6; l++)
        if (ret_valid[l] && !u_core.ret_entry[l].exception && (ret_rd[l] == 5'd2))
          sp_q <= ret_wdata[l];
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
      // +panic_stop：串口流里出现 "Kernel panic"（96 b 滑窗）即记录拍点
      uart_hist_q <= {uart_hist_q[87:0], uart_data};
      if (panic_stop && !panic_hit_q &&
          {uart_hist_q[87:0], uart_data} == 96'h4b65_726e_656c_2070_616e_6963) begin
        panic_hit_q  <= 1'b1;
        panic_cyc_q  <= cyc;
        $display("[panic] uart panic string at cyc=%0d sp=0x%016h", cyc, sp_q);
        $fflush();
      end
    end
    // +panic_stop：panic 串出现后的下一拍快照（环缓冲 + sp）
    if (panic_hit_q && !snap_done) begin
      snap_done <= 1'b1;
      snap_sp   <= sp_q;
      snap_wr_n <= wr_ring_n;
      for (int k = 0; k < 64; k++) begin
        snap_pc[k]   <= ring_pc[(ring_n + k) & 63];
        snap_insn[k] <= ring_insn[(ring_n + k) & 63];
      end
      for (int k = 0; k < 256; k++) begin
        snap_waddr[k] <= wr_ring_addr[k];
        snap_wdata[k] <= wr_ring_data[k];
        snap_wstrb[k] <= wr_ring_strb[k];
      end
      snap_st_n <= st_ring_n;
      for (int k = 0; k < 512; k++) begin
        snap_st_pa[k]   <= st_ring_pa[k];
        snap_st_data[k] <= st_ring_data[k];
        snap_st_be[k]   <= st_ring_be[k];
        snap_st_ra[k]   <= st_ring_ra[k];
        snap_st_cyc[k]  <= st_ring_cyc[k];
        snap_st_pc[k]   <= st_ring_pc[k];
      end
    end
    // +panic_stop：panic 后固定延迟停跑并取证（默认延迟 = panic_delay 拍）
    if (rst_n && panic_hit_q && !stk_dump_done && (cyc > panic_cyc_q + panic_delay)) begin
      automatic logic [63:0] spa;
      automatic int unsigned idx;
      stk_dump_done <= 1'b1;
      // 内核镜像映射：VA = PA + 0xfffffffe_ffe0_0000（_start VA ...8000_0000 ↔ PA 0x8020_0000）
      if (snap_sp[63:32] == 32'hffff_ffff)
        spa = snap_sp - 64'hffff_fffe_ffe0_0000;
      else if (snap_sp[63:32] == 32'hffff_ffd8)
        spa = snap_sp - 64'hffff_ffd8_0000_0000 + 64'h0000_0000_8000_0000;
      else
        spa = snap_sp;
      $display("[pdump] hit cyc=%0d panic_cyc=%0d instret=%0d mcause=0x%0h",
               cyc, panic_cyc_q, instret_q, mcause_q);
      $display("[pdump] sp=0x%016h sp_pa=0x%0h sepc=0x%016h scause=0x%0h stval=0x%016h satp=0x%0h priv=%0d",
               snap_sp, spa, u_core.csr_sepc, u_core.csr_scause, u_core.csr_stval,
               u_core.csr_satp, u_core.trap_prv);
      $display("[pdump] chkload a4=0x%016h a5=0x%016h can_pa=0x%0h cyc=%0d",
               chk_a4, chk_a5, can_ld_pa, can_ld_cyc);
      for (int k = 0; k < 64; k++) begin
        automatic int ii = (ldi_n + k) & 255;
        $display("[pdump] ldi pc=0x%0h pa=0x%0h", ldi_pc[ii], ldi_pa[ii]);
      end
      for (int k = 0; k < 96; k++) begin
        automatic openpif_lsu_pkg::lsu_sq_entry_t se =
            openpif_lsu_pkg::lsu_sq_entry_t'(u_core.u_lsu.u_sq.mem_all[k]);
        if (u_core.u_lsu.u_sq.vld_q[k])
          $display("[pdump] sq idx=%0d tag=%0d pa=0x%0h data=0x%016h size=%0d seq=%0d",
                   k, se.rob_tag, se.pa, se.data, se.size, se.seq);
      end
      for (int k = 0; k < 256; k++) begin
        automatic int idx = (ld_ring_n + k) & 255;
        if (ld_ring_cyc[idx] != 0)
          $display("[pdump] ld pa=0x%0h cyc=%0d", ld_ring_pa[idx], ld_ring_cyc[idx]);
      end
      $display("[pdump] guard_ram=0x%016h canary_slot_ram=0x%016h",
               u_ram.mem[int'((64'h0000_0000_81a440b8 - 64'h0000_0000_8000_0000) >> 3)],
               u_ram.mem[int'((64'h0000_0000_81a037e8 - 64'h0000_0000_8000_0000) >> 3)]);
      begin
        automatic int ca = int'((64'h81a037e8 >> 6) & 7'h7f) << 2 | int'((64'h81a037e8 >> 4) & 3);
        automatic int ga = int'((64'h81c440b8 >> 6) & 7'h7f) << 2 | int'((64'h81c440b8 >> 4) & 3);
        $display("[pdump] l1d w0 c=0x%032h g=0x%032h", u_core.u_lsu.u_l1d.u_data.g_way[0].u_way.mem[ca], u_core.u_lsu.u_l1d.u_data.g_way[0].u_way.mem[ga]);
        $display("[pdump] l1d w1 c=0x%032h g=0x%032h", u_core.u_lsu.u_l1d.u_data.g_way[1].u_way.mem[ca], u_core.u_lsu.u_l1d.u_data.g_way[1].u_way.mem[ga]);
        $display("[pdump] l1d w2 c=0x%032h g=0x%032h", u_core.u_lsu.u_l1d.u_data.g_way[2].u_way.mem[ca], u_core.u_lsu.u_l1d.u_data.g_way[2].u_way.mem[ga]);
        $display("[pdump] l1d w3 c=0x%032h g=0x%032h", u_core.u_lsu.u_l1d.u_data.g_way[3].u_way.mem[ca], u_core.u_lsu.u_l1d.u_data.g_way[3].u_way.mem[ga]);
        $display("[pdump] l1d w4 c=0x%032h g=0x%032h", u_core.u_lsu.u_l1d.u_data.g_way[4].u_way.mem[ca], u_core.u_lsu.u_l1d.u_data.g_way[4].u_way.mem[ga]);
        $display("[pdump] l1d w5 c=0x%032h g=0x%032h", u_core.u_lsu.u_l1d.u_data.g_way[5].u_way.mem[ca], u_core.u_lsu.u_l1d.u_data.g_way[5].u_way.mem[ga]);
        $display("[pdump] l1d w6 c=0x%032h g=0x%032h", u_core.u_lsu.u_l1d.u_data.g_way[6].u_way.mem[ca], u_core.u_lsu.u_l1d.u_data.g_way[6].u_way.mem[ga]);
        $display("[pdump] l1d w7 c=0x%032h g=0x%032h", u_core.u_lsu.u_l1d.u_data.g_way[7].u_way.mem[ca], u_core.u_lsu.u_l1d.u_data.g_way[7].u_way.mem[ga]);
      end
      $display("--- last 64 retires at panic (oldest first) ---");
      for (int k = 0; k < 64; k++)
        $display("[pdump] tail pc=0x%0h insn=0x%08h", snap_pc[k], snap_insn[k]);
      $display("--- last 256 AXI write beats (oldest first, n=%0d) ---", snap_wr_n);
      for (int k = 0; k < 256; k++) begin
        idx = (snap_wr_n + k) & 255;
        $display("[pdump] wr addr=0x%0h strb=0x%04h data=0x%032h",
                 snap_waddr[idx], snap_wstrb[idx], snap_wdata[idx]);
      end
      $display("--- last 512 L1D accepted stores (oldest first, n=%0d) ---", snap_st_n);
      for (int k = 0; k < 512; k++) begin
        idx = (snap_st_n + k) & 511;
        $display("[pdump] st pa=0x%0h be=0x%04h data=0x%032h ra=0x%0h cyc=%0d pc=0x%0h",
                 snap_st_pa[idx], snap_st_be[idx], snap_st_data[idx],
                 snap_st_ra[idx], snap_st_cyc[idx], snap_st_pc[idx]);
      end
      if (spa >= 64'h0000_0000_8000_0000 && spa < 64'h0000_0000_8800_0000) begin
        $display("[pdump] stack region 0x%0h..0x%0h", spa - 64'h200, spa + stk_dump_len);
        for (longint unsigned a = (spa - 64'h200) & ~64'h7; a < spa + stk_dump_len; a += 64'd8)
          $display("[pdump] mem 0x%0h = 0x%016h", a,
                   u_ram.mem[int'((a - 64'h0000_0000_8000_0000) >> 3)]);
      end else begin
        $display("[pdump] sp_pa=0x%0h outside DRAM model, no dump", spa);
      end
      $display("RESULT boot FAIL %0d", cyc);
      $fflush();
      $finish;
    end
  end

  initial begin
    string s_fw, s_kernel, s_dtb, s_stub, s_info, s_initrd, s_uartlog;
    longint ka = 64'h0000_0000_8020_0000, da = 64'h0000_0000_8018_1000;
    longint sa = 64'h0000_0000_8010_0000, ia = 64'h0000_0000_8018_0000;
    longint ra = 64'h0000_0000_8240_0000;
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
    if (!$value$plusargs("boot_dbg_pc=%d", dbg_pc)) dbg_pc = 0;
    if (!$value$plusargs("fill_chk=%d", fill_chk)) fill_chk = 1'b0;
    if (!$value$plusargs("beat_lo=%d", beat_lo)) beat_lo = 0;
    if (!$value$plusargs("beat_hi=%d", beat_hi)) beat_hi = 0;
    if (!$value$plusargs("aw_lo=%d", aw_lo)) aw_lo = 0;
    if (!$value$plusargs("aw_hi=%d", aw_hi)) aw_hi = 0;
    if (!$value$plusargs("fence_dbg=%d", fence_dbg)) fence_dbg = 1'b0;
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
    if (!$value$plusargs("panic_stop=%d", panic_stop)) panic_stop = 1'b0;
    if (!$value$plusargs("panic_delay=%d", panic_delay)) panic_delay = 60000;
    if (!$value$plusargs("stk_len=%d", stk_dump_len)) stk_dump_len = 64'h4000;
    if (!$value$plusargs("canary_pc=%d", canary_pc)) canary_pc = 64'h0;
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
      // 兜底：panic_stop 未命中时也在 max_cycles 处打印栈窗口（panic 后栈不被回收）
      begin
        logic [63:0] spx;
        spx = (sp_q[63:32] == 32'hffff_ffff) ? (sp_q - 64'hffff_fffe_ffe0_0000) : sp_q;
        $display("[pdump] maxcyc sp=0x%016h sp_pa=0x%0h (panic_stop=%0b hit=%0b)",
                 sp_q, spx, panic_stop, panic_hit_q);
        if (spx >= 64'h0000_0000_8000_0000 && spx < 64'h0000_0000_8800_0000)
          for (longint unsigned a = (spx - 64'h200) & ~64'h7; a < spx + stk_dump_len; a += 64'd8)
            $display("[pdump] mem 0x%0h = 0x%016h", a,
                     u_ram.mem[int'((a - 64'h0000_0000_8000_0000) >> 3)]);
      end
      $fflush();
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
