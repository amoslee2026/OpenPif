// tb_openpif_core.sv — core 级 ELF 仿真顶层：DUT + AXI4 内存从端 + 计数器 + 退休 trace
//
// 结构
//   tb_openpif_core
//     ├─ u_dut        openpif_core_dut     （默认桩；真核用 --dut-src 换同名模块）
//     ├─ u_ram        openpif_core_axi_ram （DRAM + tohost/UART MMIO，读延迟可配）
//     └─ 计数/监视     cycle 计数、instret、tohost 命中、UART、trace 文件、result.json
//
// plusargs（由 C++ 驱动 verification/tb/core/core_sim_driver.cpp 解析）
//   +elf=FILE        必填，RV64 bare-metal ELF；PT_LOAD 装到各自 vaddr（须 >= 0x8000_0000）
//   +max_cycles=N    周期上限（默认 20_000_000），超限即判 fail
//   +mem_latency=N   AR→首拍 R（以及 WLAST→B）的周期数（默认 1）
//   +tohost=ADDR     tohost 监视地址覆盖（缺省取 ELF 的 `tohost` 符号，再缺省 0x8000_1000）
//   +tohost_expect=N 期望的 tohost 值（CoreMark 用 ITERS+1；缺省按 1=pass 解码）
//   +result=FILE     result.json 输出路径（默认 result.json）
//   +dut=NAME        result.json 里记录的 DUT 名字（stub / core_top）
//   +trace=FILE      退休 trace 输出路径（SV 用 $value$plusargs 取；缺省不产 trace）
//   +dump=FILE       结束时把非零 DRAM 字按 `addr data` 文本转储（可选，2M 字全扫）
//   +hb_period=N     周期心跳间隔（默认 1_000_000 拍；0 = 关闭）。只读 plusarg，
//                    不写文件 ⇒ Verilator/VCS 两种构建行为一致。
//   AXI 越界警告：检出与计数不变，仅打印限流（每类前 32 条原样 + 每万条一行汇总，
//   `$finish` 前再打总计数/最大地址/首次 cycle）；见下方 OOB_KEEP/OOB_PERIOD。
//   +oob_keep=N      覆盖每类原样打印条数；0 = 关闭限流（逐条全打，旧行为）。
//
// 结束条件（先到先得）
//   1) tohost 写命中 → reason="tohost"，pass/fail 由 tohost 值决定；
//   2) DUT halted（ECALL/EBREAK/非法指令）→ reason="halted"，fail；
//   3) cycle 超过 +max_cycles → reason="max_cycles"，fail。
//
// @spec-ref plan/ongoing/phase3_rtl_plan.md §4.3
// @spec-ref verification/tb/core/README.md（trace 格式、DUT 端口契约、result.json 字段）
`timescale 1ns/1ps

// `[loopcov]` 影子 fill pipe 的流水级数：必须与 rtl/frontend/openpif_fetch_top.sv
// 的 `OPENPIF_FILL_STG` 同值（两边都是 `ifndef ⇒ 默认 4；命令行 -D 时两边一起变）。
`ifndef OPENPIF_FILL_STG
`define OPENPIF_FILL_STG 4
`endif

module tb_openpif_core;

  // ---------------------------------------------------------------------------
  // C++ 驱动（ELF 装载 / plusarg 解析 / result.json）
  // ---------------------------------------------------------------------------
  import "DPI-C" function void    tb_core_init();
  import "DPI-C" function int     tb_core_init_status();
  import "DPI-C" function string  tb_core_init_error();
  import "DPI-C" function longint tb_core_entry();
  import "DPI-C" function longint tb_core_image_base();
  import "DPI-C" function longint tb_core_image_words();
  import "DPI-C" function longint tb_core_image_word(input longint idx);
  import "DPI-C" function longint tb_core_tohost_addr();
  import "DPI-C" function longint tb_core_max_cycles();
  import "DPI-C" function int     tb_core_mem_latency();
  import "DPI-C" function int     tb_core_finish(
      input int         reason_tohost,
      input longint     cycles,
      input longint     retired,
      input longint     retire_events,
      input longint     tohost,
      input int         tohost_written,
      input longint     tohost_cycle,
      input longint     mcause,
      input string      reason,
      input string      uart,
      input string      trace_path,
      input string      result_path);

  // ---------------------------------------------------------------------------
  // golden retire stream（+gold=FILE）：ISS `--trace-stream` 的 R 记录（程序序）
  //   每条 24 B：u64 pc | u32 inst | u8 rd | u8 rsvd | u16 rsvd | u64 wdata。
  //   用途：RTL ↔ ISS 逐条对拍（pc/inst/rd 全比，load 的写回值也比），
  //   首个分歧点即架构可见的第一处错误 —— 比事后全量 trace 更快更省。
  // ---------------------------------------------------------------------------
  import "DPI-C" function longint tb_gold_open(input string path);
  import "DPI-C" function longint tb_gold_pc(input longint idx);
  import "DPI-C" function longint tb_gold_inst(input longint idx);
  import "DPI-C" function longint tb_gold_rd(input longint idx);
  import "DPI-C" function longint tb_gold_wdata(input longint idx);
  import "DPI-C" function longint tb_gold_flags(input longint idx);

  // store golden（+sgold=FILE）：ISS S 记录，32 B/条（pc, addr, size, data）。
  import "DPI-C" function longint tb_sgold_open(input string path);
  import "DPI-C" function longint tb_sgold_pc(input longint idx);
  import "DPI-C" function longint tb_sgold_addr(input longint idx);
  import "DPI-C" function longint tb_sgold_size(input longint idx);
  import "DPI-C" function longint tb_sgold_data(input longint idx);
  import "DPI-C" function longint tb_sgold_flags(input longint idx);

  localparam int unsigned MEM_BYTES = 16 * 1024 * 1024;
  localparam int unsigned MEM_WORDS = MEM_BYTES / 8;
  localparam logic [63:0] RAM_BASE  = 64'h0000_0000_8000_0000;

  // ---------------------------------------------------------------------------
  // 时钟 / 复位
  // ---------------------------------------------------------------------------
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  // ---------------------------------------------------------------------------
  // DUT <-> TB
  // ---------------------------------------------------------------------------
  logic [63:0]  boot_pc;

  logic [3:0]   m_arid;
  logic [63:0]  m_araddr;
  logic [7:0]   m_arlen;
  logic [2:0]   m_arsize;
  logic [1:0]   m_arburst;
  logic         m_arvalid;
  logic         m_arready;
  logic [3:0]   m_rid;
  logic [127:0] m_rdata;
  logic [1:0]   m_rresp;
  logic         m_rlast;
  logic         m_rvalid;
  logic         m_rready;

  logic [3:0]   m_awid;
  logic [63:0]  m_awaddr;
  logic [7:0]   m_awlen;
  logic [2:0]   m_awsize;
  logic [1:0]   m_awburst;
  logic         m_awvalid;
  logic         m_awready;
  logic [127:0] m_wdata;
  logic [15:0]  m_wstrb;
  logic         m_wlast;
  logic         m_wvalid;
  logic         m_wready;
  logic [3:0]   m_bid;
  logic [1:0]   m_bresp;
  logic         m_bvalid;
  logic         m_bready;

  logic [5:0]        retire_vec_valid;
  logic [5:0][63:0]  retire_pc;
  logic [5:0][31:0]  retire_inst;
  logic [5:0][4:0]   retire_rd;
  logic [5:0][63:0]  retire_wdata;
  logic [1:0]        retire_priv;

  logic [63:0]  dut_instret;
  logic         dut_halted;
  logic [63:0]  dut_mcause;
  logic [63:0]  dut_pmu_evt;   // PMU 事件总线（bit[n] = 事件号 n 本拍发生一次）

  openpif_core_dut u_dut (
      .clk_i        (clk),
      .rst_n        (rst_n),
      .boot_pc_i    (boot_pc),
      .m_arid       (m_arid),
      .m_araddr     (m_araddr),
      .m_arlen      (m_arlen),
      .m_arsize     (m_arsize),
      .m_arburst    (m_arburst),
      .m_arvalid    (m_arvalid),
      .m_arready    (m_arready),
      .m_rid        (m_rid),
      .m_rdata      (m_rdata),
      .m_rresp      (m_rresp),
      .m_rlast      (m_rlast),
      .m_rvalid     (m_rvalid),
      .m_rready     (m_rready),
      .m_awid       (m_awid),
      .m_awaddr     (m_awaddr),
      .m_awlen      (m_awlen),
      .m_awsize     (m_awsize),
      .m_awburst    (m_awburst),
      .m_awvalid    (m_awvalid),
      .m_awready    (m_awready),
      .m_wdata      (m_wdata),
      .m_wstrb      (m_wstrb),
      .m_wlast      (m_wlast),
      .m_wvalid     (m_wvalid),
      .m_wready     (m_wready),
      .m_bid        (m_bid),
      .m_bresp      (m_bresp),
      .m_bvalid     (m_bvalid),
      .m_bready     (m_bready),
      .retire_vec_valid(retire_vec_valid),
      .retire_pc    (retire_pc),
      .retire_inst  (retire_inst),
      .retire_rd    (retire_rd),
      .retire_wdata (retire_wdata),
      .retire_priv  (retire_priv),
      .instret_o    (dut_instret),
      .halted_o     (dut_halted),
      .mcause_o     (dut_mcause),
      .pmu_evt_o    (dut_pmu_evt)
  );

  // ---------------------------------------------------------------------------
  // AXI4 从端内存模型
  // ---------------------------------------------------------------------------
  logic [15:0] mem_latency = 16'd1;
  logic [63:0] tohost_addr = 64'h0000_0000_8000_1000;
  logic        tohost_we;
  logic [63:0] tohost_data;
  logic        uart_we;
  logic [7:0]  uart_data;
  logic        ram_err;

  logic        pre_we;
  logic [63:0] pre_addr;
  logic [63:0] pre_data;

  logic [31:0] peek_idx;
  logic [63:0] peek_data;

  openpif_core_axi_ram #(
      .BASE     (RAM_BASE),
      .MEM_BYTES(MEM_BYTES)
  ) u_ram (
      .clk_i         (clk),
      .rst_n         (rst_n),
      .latency_i     (mem_latency),
      .tohost_addr_i (tohost_addr),
      .s_arid        (m_arid),
      .s_araddr      (m_araddr),
      .s_arlen       (m_arlen),
      .s_arsize      (m_arsize),
      .s_arburst     (m_arburst),
      .s_arvalid     (m_arvalid),
      .s_arready     (m_arready),
      .s_rid         (m_rid),
      .s_rdata       (m_rdata),
      .s_rresp       (m_rresp),
      .s_rlast       (m_rlast),
      .s_rvalid      (m_rvalid),
      .s_rready      (m_rready),
      .s_awid        (m_awid),
      .s_awaddr      (m_awaddr),
      .s_awlen       (m_awlen),
      .s_awsize      (m_awsize),
      .s_awburst     (m_awburst),
      .s_awvalid     (m_awvalid),
      .s_awready     (m_awready),
      .s_wdata       (m_wdata),
      .s_wstrb       (m_wstrb),
      .s_wlast       (m_wlast),
      .s_wvalid      (m_wvalid),
      .s_wready      (m_wready),
      .s_bid         (m_bid),
      .s_bresp       (m_bresp),
      .s_bvalid      (m_bvalid),
      .s_bready      (m_bready),
      .tohost_we     (tohost_we),
      .tohost_data   (tohost_data),
      .uart_we       (uart_we),
      .uart_data     (uart_data),
      .err_o         (ram_err),
      .peek_idx      (peek_idx),
      .peek_data     (peek_data),
      .pre_we        (pre_we),
      .pre_addr      (pre_addr),
      .pre_data      (pre_data)
  );

  // ---------------------------------------------------------------------------
  // 计数器 / 监视状态
  // ---------------------------------------------------------------------------
  longint unsigned cycle_q;
  longint unsigned retire_events_q;
  longint unsigned tohost_cycle_q;
  logic            tohost_hit_q;
  logic [63:0]     tohost_val_q;
  logic            fin_q;
  string           fin_reason;
  longint unsigned retired_q;     // 结束时刻的 instret 快照（与 trace 条数同源）
  // 死锁看门狗：退休数连续 stall_win 拍不涨 ⇒ 打印卡住的位置并以 $error 显式点名
  // （低 IPC 与死锁必须区分开）。窗口默认 20000 拍；`+stall_win=N` 可覆盖——
  // 小窗口（如 2000）用于快速判定"A/B 这次是否还卡"，大窗口用于长跑出分。
  int              stall_win = 20000;
  longint unsigned wd_ret_q;
  int              wd_cyc_q;
  bit              wd_hit_q;
  bit              wd_off;    // +no_wd：关闭看门狗（只做长跑测量时用）
  string           uart_q;
  int              trace_fd;
  int              lat;
  string           trace_path;
  // ---- trace 写缓冲 + 内存环形尾部（调试不必开全量 trace） --------------
  string           tr_buf;                      // 8 KB 分块 flush
  localparam int   TR_CHUNK = 8192;
  localparam int   TR_RING  = 2048;             // 最近退休项，供 watchdog 落盘
  int              tr_ring_idx;
  int              tr_ring_idx_w;            // 本拍写指针（按 lane 前进，见下）
  logic [63:0]     rr_pc   [TR_RING];
  logic [31:0]     rr_inst [TR_RING];
  logic [4:0]      rr_rd   [TR_RING];
  logic [1:0]      rr_priv [TR_RING];
  logic [31:0]     rr_cyc  [TR_RING];
  string           dump_path;
  // ---- golden retire 对拍（+gold=FILE）-----------------------------------
  string           gold_path;
  bit              gold_en;         // +gold=FILE 打开
  longint          gold_n;          // ISS 记录数
  longint          gold_i;          // 下一条待比记录的索引
  longint          gold_i_w;        // 本拍写回索引（阻塞临时量）
  // 计数器派生值经**内存**回读（rdcycle -> store -> load）时，ISS 的 gold 只给
  //   写侧记 taint（flags&1），load 侧没有 taint 传播；本表把这类「读计数器派生
  //   全局」的 load pc 列出来，值不比（控制流/目的寄存器照比）。命令形如
  //   `+gold_skip0=80001866`（最多 4 个）。
  longint          gold_skip_pc0, gold_skip_pc1, gold_skip_pc2, gold_skip_pc3;
  bit              gold_skip_v0, gold_skip_v1, gold_skip_v2, gold_skip_v3;
  // ---- 地址级 taint 传播（I-212 收口工具化；模块见 verification/tb/core/gold_taint_track.sv）----
  //   上面注释的 pc 白名单是手工兜底；这里做通用版：维护 tainted 地址集合（来自
  //   ISS 标记 taint 的 store），M1 的 load 命中即把其 rob_tag 记为 tainted，退休时
  //   跳过该条 load 的 wdata 比较并计数（控制流/目的寄存器照比）。
  logic         gt_st_v, gt_st_taint, gt_ld_v;
  logic [63:0]  gt_st_addr, gt_ld_addr;
  logic         gt_ld_taint;
  logic [31:0]  gt_hit_cnt;
  logic [255:0] tainted_ld_tag_q;
  longint unsigned gold_taint_skip;
  longint       gt_skip_pc_q, gt_skip_addr_q;

  gold_taint_track u_gold_taint (
    .clk_i      (clk),
    .rst_n_i    (rst_n),
    .st_v_i     (gt_st_v),
    .st_addr_i  (gt_st_addr),
    .st_taint_i (gt_st_taint),
    .ld_v_i     (gt_ld_v),
    .ld_addr_i  (gt_ld_addr),
    .ld_taint_o (gt_ld_taint),
    .hit_cnt_o  (gt_hit_cnt)
  );

  // M1 的两个 load lane：取 lane0 优先（低序号），把地址送 taint 集合查询。
  always_comb begin
    gt_ld_v    = 1'b0;
    gt_ld_addr = '0;
    for (int k = 1; k >= 0; k--) begin
      if (u_dut.u_core.u_lsu.m1_vld[k] && u_dut.u_core.u_lsu.op_m1[k].is_load) begin
        gt_ld_v    = 1'b1;
        gt_ld_addr = u_dut.u_core.u_lsu.op_m1[k].pa;
      end
    end
  end
  // ---- store golden 对拍（+sgold=FILE）-----------------------------------
  string           sgold_path;
  bit              sgold_en;
  longint          sgold_n;
  longint          sgold_i;
  longint          sgold_i_w;
  longint unsigned sgold_skip;      // pair/sc 等跳过项计数
  longint unsigned max_cycles_q;
  // ---- AXI 越界警告限流状态（只节流打印，越界检出/计数语义不变）-----------
  // 越界风暴（CoreMark-Pro 实测 24.9 万条/次）会把日志刷爆、仿真被拖到 ~660 cyc/s。
  // 类别 = araddr/awaddr 的 4 KB 页号低位异或（固定越界地址，如全 0，稳定落同一类）。
  localparam int   OOB_KEEP    = 32;        // 每类前 N 条原样打印（缺省；+oob_keep 覆盖）
  localparam int   OOB_PERIOD  = 10_000;    // 之后每 N 条一条 `client suppressed`
  localparam int   OOB_CLASSES = 16;        // 类别数（预算上限：16*32 条原样 + 每万条 16 行）
  int              oob_keep = OOB_KEEP;     // +oob_keep=N 覆盖；0 = 关闭限流（逐条全打，旧行为）
  longint unsigned oob_total_q;
  longint unsigned oob_cls_cnt_q [OOB_CLASSES];
  logic [63:0]     oob_max_addr_q;
  longint unsigned oob_first_cycle_q;
  // ---- 周期心跳（+hb_period=N 覆盖，0=关闭；低频，不写文件）----------------
  int              hb_period = 1_000_000;
  longint unsigned hb_cnt_q;
  // ---- 死锁诊断状态（watchdog + dut_state_dump 使用）--------------------
  logic [63:0]     first_ret_pc_q;   // 第一条退休 pc（静止/跑飞的首个锚点）
  logic [63:0]     last_ret_pc_q;    // 最近一条退休 pc（停滞点）
  bit              seen_ret_q;
  longint unsigned wd_from_q;        // 本轮"退休不涨"窗口的起始拍
`ifdef QY_REAL_DUT
  // ---- F-2 挂起现场探针（SIM-only，`+f2probe`；+f2_from=<cycle> 控制早拍 dump）--
  localparam int F2_HIST = 64;
  bit                 f2_en, f2_early_done;
  bit                 exsys_en;
  bit [7:0]           ifr_tag [64];
  bit                 ifr_v   [64];
  longint             f2_from;
  logic [F2_HIST-1:0]           f2_h_ret;
  logic [F2_HIST-1:0]           f2_h_flush;
  logic [F2_HIST-1:0][7:0]      f2_h_ftag;
  logic [F2_HIST-1:0][7:0]      f2_h_wb8v;
  logic [F2_HIST-1:0][7:0][7:0] f2_h_wb8t;
  logic [F2_HIST-1:0][7:0]      f2_h_iss;
  logic [F2_HIST-1:0][7:0]      f2_h_gr;
  logic [F2_HIST-1:0][7:0]      f2_h_rdy;
`endif
  // ---- PMU 累计（固定窗口口径；事件号定义见 rtl/core/openpif_pmu_evt.sv）----
  longint unsigned pmu_cnt [64];
  longint unsigned rg_hist [7];   // 每拍退休 lane 数（1..6）的组数
  longint unsigned img_base_q;
  longint          img_words_q;


  // ===========================================================================
  // LU：load-use 距离探针（SIM-only，`+lu` 打开，纯观测、不驱动 DUT）
  //   目的：把"load-use 停顿拍"拆成 命中/转发/miss/ECC/拆分/nc 各类，并直接量
  //   "E2 前递（M1 拍就广播）+ 同拍唤醒"能吃掉的拍数上界：
  //     - 每个源 preg 的生产者若是**整数 load**，记下它的发射拍、M1 拍与 M1 分类；
  //     - 消费者发射时按 gap = 发射拍 − load 发射拍 打直方图（按 load 分类分层）；
  //     - 每拍清点"被在飞 load 卡住"的 IQ 项数（blk）与"若本拍就用 M1 上的 load
  //       数据广播（E2）即可就绪"的项数（e2）；`e2 && 本拍零发射` = 直接可省拍数。
  //   分类口径（M1 该 lane 的实际结果）：
  //     1=hit 2=fwd（store 转发命中）3=miss/replay 4=split（跨页/成对第二遍）
  //     5=ECC/unc 6=nc 7=其它（异常/被 flush 等，不计入 E2 可省）
  // ===========================================================================
  localparam int LUP_N = 512;               // int PRF 物理号个数（PREG_W = 9）
  bit              lu_en;
  // ---- CK：checkpoint 占用探针（SIM-only，`+ck`）--------------------------
  bit              ck_en;
  longint unsigned ck_cyc, ck_pop_sum, ck_full_cyc, ck_full_br_cyc, ck_ge_cyc;
  logic [openpif_params_pkg::RAT_CHECKPOINTS-1:0] ck_v;
  logic            ck_br;
  integer          lu_ld_cyc [LUP_N];       // load 发射拍（0 = 该 preg 当前不是 load 生产）
  integer          lu_ld_m1  [LUP_N];       // load 的 M1 拍（数据可用拍）
  int              lu_ld_cls [LUP_N];       // 上面分类
  integer          lu_ld_lane [LUP_N];      // 生产 load 的 LSU lane（0/1；per-lane gap 用）
  longint unsigned lu_gap     [9];          // gap 直方图 1..8（8 = ≥8）
  longint unsigned lu_gap_cls [9][8];       // [gap][cls]
  longint unsigned lu_gap_lane [2][9];      // [lane][gap 1..8] per-lane gap 直方图
  longint unsigned lu_gap_lane_cls [2][9][8]; // [lane][gap][cls] per-lane×class
  // gap>=4 归因：消费者 dispatch 时刻（按 rob_tag）与 pre/post 拆分
  integer          lu_disp_cyc [256];       // rob_tag -> dispatch 拍（cycle+1；0=未派发）
  longint unsigned lu_late_n, lu_late_pre_n, lu_late_post_n;
  longint unsigned lu_late_pre_sum, lu_late_post_sum;
  longint unsigned lu_late_pre_sum_lane [2], lu_late_post_sum_lane [2];
  longint unsigned lu_late_n_lane [2], lu_late_pre_n_lane [2], lu_late_post_n_lane [2];
  // 每拍“有 gap>=4 的在飞 load 依赖者等待”的数量 × 当拍停顿原因
  longint unsigned lu_late_rsn [5];         // 0=fe_empty 1=iq_full 2=rename 3=redir 4=progress/other
  longint unsigned lu_rename_split [3];     // 0=FREELIST 1=CKPT 2=FSM
  int              lu_late_c;
  int              lu_late_p [5];            // 每分区的 age>=4 等待者数（alu/md/br/fp/mem）
  longint unsigned lu_m1_n, lu_m1_hit, lu_m1_fwd, lu_m1_miss, lu_m1_ecc, lu_m1_split, lu_m1_nc;
  longint unsigned lu_blk_cyc, lu_e2_cyc, lu_e2_noissue_cyc;
  longint unsigned lu_blk_ent_sum, lu_e2_ent_sum;
  longint unsigned lu_iss_load, lu_iss_dep, lu_iss_dep_ld;

  // ---- [perfmon] 的 TB 侧补充量（RTL 拿不到，见 perfmon.md §4.5）------------
  // ready_noissue_tb / fwd_tb / ibuf_occ_milli_tb：判据与 `+wh2` 的 so_*、`+lu` 的
  // m1 fwd 相同，但**常开**（不依赖那两个 plusarg），只用于 [perfmon] 终值行。
  longint unsigned pm_so_alu, pm_so_mem, pm_fwd, pm_ibuf_sum_q;
  function automatic longint unsigned pm_ibuf_milli(input longint unsigned cyc);
    pm_ibuf_milli = (cyc == 0) ? 0 : (pm_ibuf_sum_q * 1000) / cyc;
  endfunction

`ifdef QY_REAL_DUT
  // 常开：IQ 分区"存在三点全就绪项"（按分区计拍数）、M1 转发命中的 load 槽数、
  // ibuf 占用积分。判据与 +wh2/+lu/+fe3 相同，但这里不依赖它们的 plusarg。
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      pm_so_alu <= 0; pm_so_mem <= 0; pm_fwd <= 0; pm_ibuf_sum_q <= 0;
    end else if (!fin_q) begin
      automatic logic alu_rdy = 1'b0, mem_rdy = 1'b0;
      for (int i2 = 0; i2 < openpif_issue_pkg::IQ_ALU_N; i2++)
        if (u_dut.u_core.u_issue_top.u_iq.u_alu.valid_q[i2] &&
            u_dut.u_core.u_issue_top.u_iq.u_alu.rdy0_q[i2] &&
            u_dut.u_core.u_issue_top.u_iq.u_alu.rdy1_q[i2] &&
            u_dut.u_core.u_issue_top.u_iq.u_alu.rdy2_q[i2]) alu_rdy = 1'b1;
      for (int i2 = 0; i2 < openpif_issue_pkg::IQ_MEM_N; i2++)
        if (u_dut.u_core.u_issue_top.u_iq.u_mem.valid_q[i2] &&
            u_dut.u_core.u_issue_top.u_iq.u_mem.rdy0_q[i2] &&
            u_dut.u_core.u_issue_top.u_iq.u_mem.rdy1_q[i2] &&
            u_dut.u_core.u_issue_top.u_iq.u_mem.rdy2_q[i2]) mem_rdy = 1'b1;
      // 与 `+wh2` 的 w2_so_* 同判据：只在本拍零 grant 且非重定向时计入
      if (alu_rdy && (u_dut.u_core.issue_valid == '0) &&
          !u_dut.u_core.issue_redirect_valid && (u_dut.u_core.rob_count != 0))
        pm_so_alu <= pm_so_alu + 1;
      if (mem_rdy && (u_dut.u_core.issue_valid == '0) &&
          !u_dut.u_core.issue_redirect_valid && (u_dut.u_core.rob_count != 0))
        pm_so_mem <= pm_so_mem + 1;
      for (int l2 = 0; l2 < 2; l2++)
        if (u_dut.u_core.u_lsu.m1_vld[l2] && !u_dut.u_core.u_lsu.slot_dead_m1[l2] &&
            u_dut.u_core.u_lsu.op_m1[l2].is_load && !u_dut.u_core.u_lsu.op_m1[l2].is_fp &&
            !u_dut.u_core.u_lsu.op_m1[l2].amo_rd && u_dut.u_core.u_lsu.m1_wb[l2] &&
            u_dut.u_core.u_lsu.fwd_hit_m1[l2]) pm_fwd <= pm_fwd + 1;
      pm_ibuf_sum_q <= pm_ibuf_sum_q + longint'(u_dut.u_core.u_fetch_top.ibuf_entries);
    end
  end
`endif

`ifdef QY_REAL_DUT
  // ==== [soface] C1 STORE_ORDER 保守门的归因探针（`+soface`，只读、SIM-only）======
  // 回答一句话：保守门挡住的 ready 项里，多少是"更老 store 地址未知"（结构上只能保
  //   守挡）、多少是"更老 store 地址全已知"（SO_FASTPATH 交给 LSU 的 I1 精确别名判定）、
  //   多少是 AMO/LR/SC 的读旧值（结构性全保守）。按**拍**与**项**两种粒度计。
  //   口径与 rtl/issue/openpif_iq.sv 的判据逐字对齐：
  //     reader(i)   = !is_store_q[i] || is_amo_q[i]
  //     st_any(i)   = ∃j(valid_j ∧ store_j ∧ po_older(po_j, po_i))
  //     st_noead(i) = ∃j(… ∧ !has_ead_q_j)
  //   A 类 = reader ∧ st_any ∧ st_noead；B 类 = reader ∧ st_any ∧ !st_noead；
  //   AMO 类 = is_amo ∧ st_any（快路径仍全保守挡）。
  longint unsigned sf_cyc_any, sf_cyc_all, sf_cyc_all_A, sf_cyc_all_B, sf_cyc_amo;
  longint unsigned sf_it_A, sf_it_B, sf_it_amo, sf_it_gated;
  longint unsigned sf_rel;            // B 类实际离队（被快路径放行）的项数
  longint unsigned sf_cyc_rel;        // 有 B 类放行的拍数
  longint unsigned sf_alias_blk;      // LSU I1 别名检查挡住的道次（真重叠 / xpage）
  longint unsigned sf_alias_xpage;    // 其中"存在 xpage 影子项"的拍数
  longint unsigned sf_age_hist [5];   // A 类阻塞源（最老的无 EAD store）的年龄分布
  longint unsigned sf_st_disp;        // dispatch 的 store 条数
  longint unsigned sf_st_idx;         // 其中索引 store（不能早写地址）
  longint unsigned sf_st_base_nordy;  // 其中 base 操作数未就绪（地址真的未知）
  longint unsigned sf_pick, sf_read;  // EAD 早读：pick 拍 / 真的读 PRF 拍（差 = 组 7 被占）
  longint unsigned sf_ack;            // SQ 早期地址写确认拍数
  longint unsigned sf_ts [openpif_issue_pkg::IQ_MEM_N];  // 槽 → dispatch 拍
  function automatic logic sf_po_older(input logic [15:0] a, input logic [15:0] b);
    automatic logic [15:0] d = b - a;
    sf_po_older = (d != 16'd0) && !d[15];
  endfunction
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      sf_cyc_any <= 0; sf_cyc_all <= 0; sf_cyc_all_A <= 0; sf_cyc_all_B <= 0; sf_cyc_amo <= 0;
      sf_it_A <= 0; sf_it_B <= 0; sf_it_amo <= 0; sf_it_gated <= 0;
      sf_rel <= 0; sf_cyc_rel <= 0; sf_alias_blk <= 0; sf_alias_xpage <= 0;
      for (int k = 0; k < 5; k++) sf_age_hist[k] <= 0;
      sf_st_disp <= 0; sf_st_idx <= 0; sf_st_base_nordy <= 0;
      sf_pick <= 0; sf_read <= 0; sf_ack <= 0;
      for (int i2 = 0; i2 < openpif_issue_pkg::IQ_MEM_N; i2++) sf_ts[i2] <= 0;
    end else if (!fin_q) begin
      automatic logic [openpif_issue_pkg::IQ_MEM_N-1:0] gated, gA, gB, gAMO, rdy;
      automatic logic anyA, anyB, anyAMO, ungated;
      automatic int   oldest_j;
      automatic logic [15:0] oldest_po;
      rdy = '0; gated = '0; gA = '0; gB = '0; gAMO = '0;
      for (int i2 = 0; i2 < openpif_issue_pkg::IQ_MEM_N; i2++) begin
        automatic logic rdy_i, st_any, st_noead;
        rdy_i = u_dut.u_core.u_issue_top.u_iq.u_mem.valid_q[i2] &&
                u_dut.u_core.u_issue_top.u_iq.u_mem.rdy0_q[i2] &&
                u_dut.u_core.u_issue_top.u_iq.u_mem.rdy1_q[i2] &&
                u_dut.u_core.u_issue_top.u_iq.u_mem.rdy2_q[i2];
        rdy[i2] = rdy_i;
        st_any = 1'b0; st_noead = 1'b0;
        for (int j = 0; j < openpif_issue_pkg::IQ_MEM_N; j++) begin
          if (u_dut.u_core.u_issue_top.u_iq.u_mem.valid_q[j] &&
              u_dut.u_core.u_issue_top.u_iq.u_mem.is_store_q[j] &&
              sf_po_older(u_dut.u_core.u_issue_top.u_iq.u_mem.po_q[j],
                          u_dut.u_core.u_issue_top.u_iq.u_mem.po_q[i2])) begin
            st_any = 1'b1;
            if (!u_dut.u_core.u_issue_top.u_iq.u_mem.has_ead_q[j]) st_noead = 1'b1;
          end
        end
        if (rdy_i && st_any &&
            (!u_dut.u_core.u_issue_top.u_iq.u_mem.is_store_q[i2] ||
             u_dut.u_core.u_issue_top.u_iq.u_mem.is_amo_q[i2])) begin
          gated[i2] = 1'b1;
          if (st_noead) gA[i2] = 1'b1;
          else if (u_dut.u_core.u_issue_top.u_iq.u_mem.is_amo_q[i2]) gAMO[i2] = 1'b1;
          else gB[i2] = 1'b1;
        end
      end
      anyA = |gA; anyB = |gB; anyAMO = |gAMO;
      ungated = |(rdy & ~gated);
      if (|gated) sf_cyc_any <= sf_cyc_any + 1;
      if ((|gated) && !ungated) begin
        sf_cyc_all <= sf_cyc_all + 1;
        if (anyB) sf_cyc_all_B <= sf_cyc_all_B + 1;
        else if (anyA) sf_cyc_all_A <= sf_cyc_all_A + 1;
        else if (anyAMO) sf_cyc_amo <= sf_cyc_amo + 1;
      end
      for (int i2 = 0; i2 < openpif_issue_pkg::IQ_MEM_N; i2++) begin
        if (gated[i2]) sf_it_gated <= sf_it_gated + 1;
        if (gA[i2]) sf_it_A <= sf_it_A + 1;
        if (gB[i2]) sf_it_B <= sf_it_B + 1;
        if (gAMO[i2]) sf_it_amo <= sf_it_amo + 1;
        // A 类项的阻塞源年龄：本项之前最老的无 EAD store
        if (gA[i2]) begin
          oldest_j = -1; oldest_po = 16'hFFFF;
          for (int j = 0; j < openpif_issue_pkg::IQ_MEM_N; j++) begin
            if (u_dut.u_core.u_issue_top.u_iq.u_mem.valid_q[j] &&
                u_dut.u_core.u_issue_top.u_iq.u_mem.is_store_q[j] &&
                !u_dut.u_core.u_issue_top.u_iq.u_mem.has_ead_q[j] &&
                sf_po_older(u_dut.u_core.u_issue_top.u_iq.u_mem.po_q[j],
                            u_dut.u_core.u_issue_top.u_iq.u_mem.po_q[i2]) &&
                (oldest_j < 0 || sf_po_older(u_dut.u_core.u_issue_top.u_iq.u_mem.po_q[j], oldest_po))) begin
              oldest_j = j;
              oldest_po = u_dut.u_core.u_issue_top.u_iq.u_mem.po_q[j];
            end
          end
          if (oldest_j >= 0) begin
            automatic longint unsigned age = longint'(cycle_q) - sf_ts[oldest_j];
            automatic int bkt = (age <= 0) ? 0 : (age == 1) ? 1 : (age == 2) ? 2 :
                                (age <= 8) ? 3 : 4;
            sf_age_hist[bkt] <= sf_age_hist[bkt] + 1;
          end
        end
      end
      // 放行计数：B 类项真的离队（IQ 选中 + LSU ready）
      for (int p2 = 0; p2 < 2; p2++) begin
        automatic logic fire_p = u_dut.u_core.u_issue_top.u_iq.u_mem.issue_fire[p2];
        if (fire_p && gB[u_dut.u_core.u_issue_top.u_iq.u_mem.sel_idx[p2]]) begin
          sf_rel <= sf_rel + 1;
          sf_cyc_rel <= sf_cyc_rel + 1;
        end
      end
      // LSU I1 别名检查挡住的道次（真重叠 / xpage）
      for (int l2 = 0; l2 < 2; l2++) begin
        if (u_dut.u_core.u_lsu.issue_valid_i[l2] && u_dut.u_core.u_lsu.so_alias_blk[l2])
          sf_alias_blk <= sf_alias_blk + 1;
      end
      if (|u_dut.u_core.u_lsu.sq_ead_xpage) sf_alias_xpage <= sf_alias_xpage + 1;
      // EAD 成因：dispatch 的 store 为什么没有可用的早期地址
      for (int l2 = 0; l2 < 6; l2++) begin
        if (u_dut.u_core.back_disp_valid[l2] && u_dut.u_core.back_disp_uop[l2].is_store) begin
          sf_st_disp <= sf_st_disp + 1;
          if (openpif_lsu_pkg::lsu_is_idx_imm(u_dut.u_core.back_disp_uop[l2].imm))
            sf_st_idx <= sf_st_idx + 1;
          else if (!u_dut.u_core.back_disp_uop[l2].src_ready[0])
            sf_st_base_nordy <= sf_st_base_nordy + 1;
        end
      end
`ifdef QY_SO_FASTPATH
      if (u_dut.u_core.g_so_ead.a_v)     sf_pick <= sf_pick + 1;
      if (u_dut.u_core.so_rd_sel)        sf_read <= sf_read + 1;
      if (u_dut.u_core.u_lsu.so_ead_ack_valid_o) sf_ack <= sf_ack + 1;
`endif
      // 槽 dispatch 时间戳（wr_ok 见 openpif_iq_part 的分配扫描）
      for (int l2 = 0; l2 < 6; l2++) begin
        if (u_dut.u_core.u_issue_top.u_iq.u_mem.disp_valid_i[l2] &&
            u_dut.u_core.u_issue_top.u_iq.u_mem.wr_ok[l2])
          sf_ts[u_dut.u_core.u_issue_top.u_iq.u_mem.wr_idx[l2]] <= longint'(cycle_q);
      end
    end
  end
`endif

  // 本拍 M1 的"E2 可用"集合：整数 load、命中、非 ECC、非拆分/成对、非 store 转发、
  // 非 nc、槽未死、代未死。只有集合内的 preg 才能在**本拍**（M1）广播并同拍唤醒。
  logic [LUP_N-1:0] lu_e2_set;
  always_comb begin
    lu_e2_set = '0;
    for (int l = 0; l < 2; l++) begin
      if (u_dut.u_core.u_lsu.m1_vld[l] && u_dut.u_core.u_lsu.m1_wb[l] &&
          !u_dut.u_core.u_lsu.op_m1[l].is_fp &&
          !u_dut.u_core.u_lsu.op_m1[l].amo_rd &&
          !u_dut.u_core.u_lsu.op_m1[l].is_sc &&
          !u_dut.u_core.u_lsu.op_m1[l].is_store &&
          !u_dut.u_core.u_lsu.op_m1[l].nc &&
          !u_dut.u_core.u_lsu.op_m1[l].cross4k &&
          !u_dut.u_core.u_lsu.op_m1[l].is_pair &&
          !u_dut.u_core.u_lsu.fwd_hit_m1[l] &&
          u_dut.u_core.u_lsu.ld_rsp_hit[l] &&
          !u_dut.u_core.u_lsu.slot_dead_m1[l] &&
          !u_dut.u_core.u_lsu.wb_dead_now[l] &&
          (u_dut.u_core.u_lsu.op_m1[l].dst_preg != '0))
        lu_e2_set[u_dut.u_core.u_lsu.op_m1[l].dst_preg] = 1'b1;
    end
  end

  // IQ 侧清点：blk = 有源被在飞 load 卡住；e2 = 所有未就绪源都在上面的集合里。
  int lu_blk_c, lu_e2_c;
  // 与本拍消费者的“若现在发射则 gap”同一口径：now1 = cycle_q+1，lc = 生产者发射拍+1
  function automatic int lu_age(input logic blk, input logic ld, input logic [8:0] sp, input int now1);
    int lc;
    lu_age = 0;
    if (!(blk && ld) || (sp == '0)) return 0;
    lc = lu_ld_cyc[sp];
    if (lc == 0) return 0;
    lu_age = now1 - lc;
  endfunction
  always_comb begin
    lu_blk_c = 0;
    lu_e2_c  = 0;
    lu_late_c = 0;
    for (int p = 0; p < 5; p++) lu_late_p[p] = 0;
    for (int i = 0; i < openpif_issue_pkg::IQ_ALU_N; i++) begin
      automatic logic v   = u_dut.u_core.u_issue_top.u_iq.u_alu.valid_q[i];
      automatic logic b0  = u_dut.u_core.u_issue_top.u_iq.u_alu.rdy0_q[i];
      automatic logic b1  = u_dut.u_core.u_issue_top.u_iq.u_alu.rdy1_q[i];
      automatic logic l0  = u_dut.u_core.u_issue_top.u_iq.u_alu.ld0_q[i];
      automatic logic l1  = u_dut.u_core.u_issue_top.u_iq.u_alu.ld1_q[i];
      automatic logic anyld = v && ((!b0 && l0) || (!b1 && l1));
      automatic logic alle2 = v && (!b0 || !b1) &&
                              (b0 || lu_e2_set[u_dut.u_core.u_issue_top.u_iq.u_alu.sp0_q[i]]) &&
                              (b1 || lu_e2_set[u_dut.u_core.u_issue_top.u_iq.u_alu.sp1_q[i]]);
      automatic int a0 = lu_age(!b0, l0, u_dut.u_core.u_issue_top.u_iq.u_alu.sp0_q[i], int'(cycle_q) + 1);
      automatic int a1 = lu_age(!b1, l1, u_dut.u_core.u_issue_top.u_iq.u_alu.sp1_q[i], int'(cycle_q) + 1);
      if (anyld) begin
        lu_blk_c = lu_blk_c + 1;
        if (a0 >= 4 || a1 >= 4) begin
          lu_late_c = lu_late_c + 1;
          lu_late_p[0] = lu_late_p[0] + 1;
        end
      end
      if (alle2) lu_e2_c  = lu_e2_c  + 1;
    end
    for (int i = 0; i < openpif_issue_pkg::IQ_MULDIV_N; i++) begin
      automatic logic v   = u_dut.u_core.u_issue_top.u_iq.u_muldiv.valid_q[i];
      automatic logic b0  = u_dut.u_core.u_issue_top.u_iq.u_muldiv.rdy0_q[i];
      automatic logic b1  = u_dut.u_core.u_issue_top.u_iq.u_muldiv.rdy1_q[i];
      automatic logic l0  = u_dut.u_core.u_issue_top.u_iq.u_muldiv.ld0_q[i];
      automatic logic l1  = u_dut.u_core.u_issue_top.u_iq.u_muldiv.ld1_q[i];
      automatic logic anyld = v && ((!b0 && l0) || (!b1 && l1));
      automatic logic alle2 = v && (!b0 || !b1) &&
                              (b0 || lu_e2_set[u_dut.u_core.u_issue_top.u_iq.u_muldiv.sp0_q[i]]) &&
                              (b1 || lu_e2_set[u_dut.u_core.u_issue_top.u_iq.u_muldiv.sp1_q[i]]);
      automatic int a0 = lu_age(!b0, l0, u_dut.u_core.u_issue_top.u_iq.u_muldiv.sp0_q[i], int'(cycle_q) + 1);
      automatic int a1 = lu_age(!b1, l1, u_dut.u_core.u_issue_top.u_iq.u_muldiv.sp1_q[i], int'(cycle_q) + 1);
      if (anyld) begin
        lu_blk_c = lu_blk_c + 1;
        if (a0 >= 4 || a1 >= 4) begin
          lu_late_c = lu_late_c + 1;
          lu_late_p[1] = lu_late_p[1] + 1;
        end
      end
      if (alle2) lu_e2_c  = lu_e2_c  + 1;
    end
    for (int i = 0; i < openpif_issue_pkg::IQ_BR_N; i++) begin
      automatic logic v   = u_dut.u_core.u_issue_top.u_iq.u_br.valid_q[i];
      automatic logic b0  = u_dut.u_core.u_issue_top.u_iq.u_br.rdy0_q[i];
      automatic logic b1  = u_dut.u_core.u_issue_top.u_iq.u_br.rdy1_q[i];
      automatic logic l0  = u_dut.u_core.u_issue_top.u_iq.u_br.ld0_q[i];
      automatic logic l1  = u_dut.u_core.u_issue_top.u_iq.u_br.ld1_q[i];
      automatic logic anyld = v && ((!b0 && l0) || (!b1 && l1));
      automatic logic alle2 = v && (!b0 || !b1) &&
                              (b0 || lu_e2_set[u_dut.u_core.u_issue_top.u_iq.u_br.sp0_q[i]]) &&
                              (b1 || lu_e2_set[u_dut.u_core.u_issue_top.u_iq.u_br.sp1_q[i]]);
      automatic int a0 = lu_age(!b0, l0, u_dut.u_core.u_issue_top.u_iq.u_br.sp0_q[i], int'(cycle_q) + 1);
      automatic int a1 = lu_age(!b1, l1, u_dut.u_core.u_issue_top.u_iq.u_br.sp1_q[i], int'(cycle_q) + 1);
      if (anyld) begin
        lu_blk_c = lu_blk_c + 1;
        if (a0 >= 4 || a1 >= 4) begin
          lu_late_c = lu_late_c + 1;
          lu_late_p[2] = lu_late_p[2] + 1;
        end
      end
      if (alle2) lu_e2_c  = lu_e2_c  + 1;
    end
    for (int i = 0; i < openpif_issue_pkg::IQ_FP_N; i++) begin
      automatic logic v   = u_dut.u_core.u_issue_top.u_iq.u_fp.valid_q[i];
      automatic logic b0  = u_dut.u_core.u_issue_top.u_iq.u_fp.rdy0_q[i];
      automatic logic b1  = u_dut.u_core.u_issue_top.u_iq.u_fp.rdy1_q[i];
      automatic logic l0  = u_dut.u_core.u_issue_top.u_iq.u_fp.ld0_q[i];
      automatic logic l1  = u_dut.u_core.u_issue_top.u_iq.u_fp.ld1_q[i];
      automatic logic anyld = v && ((!b0 && l0) || (!b1 && l1));
      automatic logic alle2 = v && (!b0 || !b1) &&
                              (b0 || lu_e2_set[u_dut.u_core.u_issue_top.u_iq.u_fp.sp0_q[i]]) &&
                              (b1 || lu_e2_set[u_dut.u_core.u_issue_top.u_iq.u_fp.sp1_q[i]]);
      automatic int a0 = lu_age(!b0, l0, u_dut.u_core.u_issue_top.u_iq.u_fp.sp0_q[i], int'(cycle_q) + 1);
      automatic int a1 = lu_age(!b1, l1, u_dut.u_core.u_issue_top.u_iq.u_fp.sp1_q[i], int'(cycle_q) + 1);
      if (anyld) begin
        lu_blk_c = lu_blk_c + 1;
        if (a0 >= 4 || a1 >= 4) begin
          lu_late_c = lu_late_c + 1;
          lu_late_p[3] = lu_late_p[3] + 1;
        end
      end
      if (alle2) lu_e2_c  = lu_e2_c  + 1;
    end
    for (int i = 0; i < openpif_issue_pkg::IQ_MEM_N; i++) begin
      automatic logic v   = u_dut.u_core.u_issue_top.u_iq.u_mem.valid_q[i];
      automatic logic b0  = u_dut.u_core.u_issue_top.u_iq.u_mem.rdy0_q[i];
      automatic logic b1  = u_dut.u_core.u_issue_top.u_iq.u_mem.rdy1_q[i];
      automatic logic l0  = u_dut.u_core.u_issue_top.u_iq.u_mem.ld0_q[i];
      automatic logic l1  = u_dut.u_core.u_issue_top.u_iq.u_mem.ld1_q[i];
      automatic logic anyld = v && ((!b0 && l0) || (!b1 && l1));
      automatic logic alle2 = v && (!b0 || !b1) &&
                              (b0 || lu_e2_set[u_dut.u_core.u_issue_top.u_iq.u_mem.sp0_q[i]]) &&
                              (b1 || lu_e2_set[u_dut.u_core.u_issue_top.u_iq.u_mem.sp1_q[i]]);
      automatic int a0 = lu_age(!b0, l0, u_dut.u_core.u_issue_top.u_iq.u_mem.sp0_q[i], int'(cycle_q) + 1);
      automatic int a1 = lu_age(!b1, l1, u_dut.u_core.u_issue_top.u_iq.u_mem.sp1_q[i], int'(cycle_q) + 1);
      if (anyld) begin
        lu_blk_c = lu_blk_c + 1;
        if (a0 >= 4 || a1 >= 4) begin
          lu_late_c = lu_late_c + 1;
          lu_late_p[4] = lu_late_p[4] + 1;
        end
      end
      if (alle2) lu_e2_c  = lu_e2_c  + 1;
    end
  end

  // 每拍原因增量（组合）：多分区同桶时先合并，避免同一拍对同一计数器多次 NBA 丢事件
  longint unsigned lu_rsn_add [5];
  longint unsigned lu_rsn_split_add [3];
  always_comb begin
    for (int k = 0; k < 5; k++) lu_rsn_add[k] = '0;
    for (int k = 0; k < 3; k++) lu_rsn_split_add[k] = '0;
    for (int p = 0; p < 5; p++) begin
      if (lu_late_p[p] != 0) begin
        automatic logic full = (p < 4) ? (u_dut.u_core.iq_free[p] == '0)
                                       : (u_dut.u_core.iq_mem_free == '0);
        if (u_dut.u_core.exec_redirect_valid || u_dut.u_core.issue_flush_valid)
          lu_rsn_add[3] = lu_rsn_add[3] + longint'(lu_late_p[p]);
        else if (u_dut.u_core.back_disp_valid != 0)
          lu_rsn_add[4] = lu_rsn_add[4] + longint'(lu_late_p[p]);
        else if (u_dut.u_core.stall_cause != 0) begin
          lu_rsn_add[2] = lu_rsn_add[2] + longint'(lu_late_p[p]);
          if (u_dut.u_core.stall_cause == 3'd1)
            lu_rsn_split_add[0] = lu_rsn_split_add[0] + longint'(lu_late_p[p]);
          else if (u_dut.u_core.stall_cause == 3'd2)
            lu_rsn_split_add[1] = lu_rsn_split_add[1] + longint'(lu_late_p[p]);
          else if (u_dut.u_core.stall_cause == 3'd3)
            lu_rsn_split_add[2] = lu_rsn_split_add[2] + longint'(lu_late_p[p]);
        end
        else if (full)
          lu_rsn_add[1] = lu_rsn_add[1] + longint'(lu_late_p[p]);
        else
          lu_rsn_add[0] = lu_rsn_add[0] + longint'(lu_late_p[p]);
      end
    end
  end

  // ---- CK：checkpoint 占用（+ck）------------------------------------------
  //   ck_v = rename 的“本拍释放后”视图（与 S3 stall 判据同源）；ck_br = 本拍
  //   rename 组里是否有分支（S3 = 有分支且 8 槽全满 ⇒ 整组 stall）。
  always_comb begin
    ck_v  = u_dut.u_core.u_rename_top.ck_valid_alloc_view;
    ck_br = 1'b0;
    for (int l = 0; l < 6; l++)
      if (u_dut.u_core.du_valid_eff[l] && u_dut.u_core.du_uop[l].is_branch) ck_br = 1'b1;
  end
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ck_cyc <= 0; ck_pop_sum <= 0; ck_full_cyc <= 0;
      ck_full_br_cyc <= 0; ck_ge_cyc <= 0;
    end else if (!fin_q && ck_en) begin
      ck_cyc      <= ck_cyc + 1;
      ck_pop_sum  <= ck_pop_sum + longint'($countones(ck_v));
      if (&ck_v) begin
        ck_full_cyc <= ck_full_cyc + 1;
        if (ck_br) ck_full_br_cyc <= ck_full_br_cyc + 1;
      end
      if ($countones(ck_v) >= (openpif_params_pkg::RAT_CHECKPOINTS - 1))
        ck_ge_cyc <= ck_ge_cyc + 1;
    end
  end

  // ===== +fe3b：robempty 分桶（距上次重定向拍数）+ 供给原因 =====
  always_ff @(posedge clk) begin
    if (fe3b_en && rst_n) begin
      automatic logic rob_empty = (u_dut.u_core.rob_count == 0);
      automatic logic ibuf_ne   = (u_dut.u_core.u_fetch_top.ibuf_entries != '0);
      automatic logic ftq_iv    = u_dut.u_core.ftq_ibuf_valid;
      automatic logic l1i_req   = u_dut.u_core.u_fetch_top.l1i_req_valid_o;
      automatic logic l1i_rdy   = u_dut.u_core.u_fetch_top.l1i_req_ready_i;
      if (u_dut.u_core.exec_redirect_valid) begin
        fe3b_saw_redir <= 1'b1; fe3b_since <= 0;
      end else if (fe3b_since < 1000) begin
        fe3b_since <= fe3b_since + 1;
      end
      if (rob_empty) begin
        automatic int b = !fe3b_saw_redir ? 5 :
                          (fe3b_since <= 4)  ? 0 :
                          (fe3b_since <= 8)  ? 1 :
                          (fe3b_since <= 16) ? 2 :
                          (fe3b_since <= 32) ? 3 : 4;
        fe3b_rob[b] <= fe3b_rob[b] + 1;
        if (ibuf_ne && !ftq_iv)       fe3b_ib <= fe3b_ib + 1;
        else if (!ibuf_ne && l1i_req && !l1i_rdy) fe3b_fl <= fe3b_fl + 1;
        else                          fe3b_oth <= fe3b_oth + 1;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      lu_blk_cyc <= 0; lu_e2_cyc <= 0; lu_e2_noissue_cyc <= 0;
      lu_blk_ent_sum <= 0; lu_e2_ent_sum <= 0;
      lu_m1_n <= 0; lu_m1_hit <= 0; lu_m1_fwd <= 0; lu_m1_miss <= 0;
      lu_m1_ecc <= 0; lu_m1_split <= 0; lu_m1_nc <= 0;
      lu_iss_load <= 0; lu_iss_dep <= 0; lu_iss_dep_ld <= 0;
      lu_late_n <= 0; lu_late_pre_n <= 0; lu_late_post_n <= 0;
      lu_late_pre_sum <= 0; lu_late_post_sum <= 0;
      lu_late_rsn[0] <= 0; lu_late_rsn[1] <= 0; lu_late_rsn[2] <= 0;
      lu_late_rsn[3] <= 0; lu_late_rsn[4] <= 0;
      lu_rename_split[0] <= 0; lu_rename_split[1] <= 0; lu_rename_split[2] <= 0;
      for (int l = 0; l < 2; l++) begin
        lu_late_pre_sum_lane[l] <= 0; lu_late_post_sum_lane[l] <= 0;
        lu_late_n_lane[l] <= 0; lu_late_pre_n_lane[l] <= 0; lu_late_post_n_lane[l] <= 0;
      end
      for (int i = 0; i < 256; i++) lu_disp_cyc[i] <= 0;
      for (int g = 0; g < 9; g++) begin
        lu_gap[g] <= 0;
        for (int c = 0; c < 8; c++) lu_gap_cls[g][c] <= 0;
        for (int l = 0; l < 2; l++) begin
          lu_gap_lane[l][g] <= 0;
          for (int c = 0; c < 8; c++) lu_gap_lane_cls[l][g][c] <= 0;
        end
      end
      for (int i = 0; i < LUP_N; i++) begin
        lu_ld_cyc[i] <= 0; lu_ld_m1[i] <= 0; lu_ld_cls[i] <= 0;
        lu_ld_lane[i] <= 0;
      end
    end else if (!fin_q && lu_en) begin
      // ---- 0) 派发登记（按 rob_tag）+ gap>=4 等待者的每拍原因加权 --------
      for (int l = 0; l < 6; l++) begin
        if (u_dut.u_core.back_disp_valid[l])
          lu_disp_cyc[u_dut.u_core.back_disp_uop[l].rob_tag] <= int'(cycle_q) + 1;
      end
      for (int k = 0; k < 5; k++)
        if (lu_rsn_add[k] != 0) lu_late_rsn[k] <= lu_late_rsn[k] + lu_rsn_add[k];
      for (int k = 0; k < 3; k++)
        if (lu_rsn_split_add[k] != 0) lu_rename_split[k] <= lu_rename_split[k] + lu_rsn_split_add[k];
      // ---- 1) LSU M1：登记该 load 的完成拍与分类（按目的 preg）--------------
      for (int l = 0; l < 2; l++) begin
        automatic logic vld = u_dut.u_core.u_lsu.m1_vld[l] &&
                              !u_dut.u_core.u_lsu.slot_dead_m1[l];
        automatic logic load_l = vld && u_dut.u_core.u_lsu.op_m1[l].is_load &&
                                 !u_dut.u_core.u_lsu.op_m1[l].is_fp &&
                                 !u_dut.u_core.u_lsu.op_m1[l].amo_rd;
        automatic int cls = 0;
        if (load_l) begin
          lu_m1_n <= lu_m1_n + 1;
          if (u_dut.u_core.u_lsu.op_m1[l].nc) begin
            cls = 6;
            lu_m1_nc <= lu_m1_nc + 1;
          end else if (u_dut.u_core.u_lsu.m1_wb[l]) begin
            if (u_dut.u_core.u_lsu.fwd_hit_m1[l]) begin
              cls = 2; lu_m1_fwd <= lu_m1_fwd + 1;
            end else if (u_dut.u_core.u_lsu.op_m1[l].cross4k ||
                         u_dut.u_core.u_lsu.op_m1[l].is_pair) begin
              cls = 4; lu_m1_split <= lu_m1_split + 1;
            end else if (u_dut.u_core.u_lsu.ld_rsp_hit[l]) begin
              cls = 1; lu_m1_hit <= lu_m1_hit + 1;
            end else begin
              cls = 7;
            end
          end else if (u_dut.u_core.u_lsu.ld_rsp_miss[l]) begin
            if (u_dut.u_core.u_lsu.ld_rsp_hit[l]) begin
              cls = 5; lu_m1_ecc <= lu_m1_ecc + 1;
            end else begin
              cls = 3; lu_m1_miss <= lu_m1_miss + 1;
            end
          end
          if (u_dut.u_core.u_lsu.op_m1[l].dst_preg != '0) begin
            lu_ld_m1[u_dut.u_core.u_lsu.op_m1[l].dst_preg]  <= int'(cycle_q) + 1;
            lu_ld_cls[u_dut.u_core.u_lsu.op_m1[l].dst_preg] <= cls;
          end
        end
      end

      // ---- 2) 发射：登记 load 生产者；统计 load→消费者的距离 ---------------
      for (int p = 0; p < 8; p++) begin
        if (u_dut.u_core.issue_valid[p]) begin
          automatic logic is_ld = u_dut.u_core.issue_uop[p].is_load &&
                                  !u_dut.u_core.issue_uop[p].is_fp;
          if (is_ld) begin
            lu_iss_load <= lu_iss_load + 1;
            if (u_dut.u_core.issue_uop[p].dst_preg[0] != '0) begin
              lu_ld_cyc[u_dut.u_core.issue_uop[p].dst_preg[0]] <= int'(cycle_q) + 1;
              // LSU lane0/1 = issue port 6/7（core_top: u_lsu 接 issue_valid[7:6]）
              lu_ld_lane[u_dut.u_core.issue_uop[p].dst_preg[0]] <= (p == 7) ? 1 : 0;
            end
          end else if (u_dut.u_core.issue_uop[p].dst_preg[0] != '0) begin
            lu_ld_cyc[u_dut.u_core.issue_uop[p].dst_preg[0]] <= 0;
          end
          for (int s = 0; s < 3; s++) begin
            automatic int sp = int'(u_dut.u_core.issue_uop[p].src_preg[s]);
            automatic int lc = lu_ld_cyc[sp];
            if (sp != 0 && lc != 0) begin
              automatic int gap = int'(cycle_q) + 1 - lc;
              automatic int e1enc = lc + 1;   // load 的 E1 拍（cycle+1 编码）
              automatic int dcyc  = lu_disp_cyc[u_dut.u_core.issue_uop[p].rob_tag];
              automatic int pre   = (dcyc > e1enc) ? (dcyc - e1enc) : 0;
              automatic int base  = (dcyc > e1enc) ? dcyc : e1enc;
              automatic int ci    = int'(cycle_q) + 1;
              automatic int post  = (ci > base) ? (ci - base) : 0;
              lu_iss_dep <= lu_iss_dep + 1;
              if (gap >= 4) begin
                lu_late_n <= lu_late_n + 1;
                lu_late_pre_sum  <= lu_late_pre_sum + longint'(pre);
                lu_late_post_sum <= lu_late_post_sum + longint'(post);
                if (pre > 0)  lu_late_pre_n  <= lu_late_pre_n + 1;
                if (post > 0) lu_late_post_n <= lu_late_post_n + 1;
                lu_late_n_lane[lu_ld_lane[sp]] <= lu_late_n_lane[lu_ld_lane[sp]] + 1;
                lu_late_pre_sum_lane[lu_ld_lane[sp]] <=
                    lu_late_pre_sum_lane[lu_ld_lane[sp]] + longint'(pre);
                lu_late_post_sum_lane[lu_ld_lane[sp]] <=
                    lu_late_post_sum_lane[lu_ld_lane[sp]] + longint'(post);
                if (pre > 0) lu_late_pre_n_lane[lu_ld_lane[sp]] <=
                    lu_late_pre_n_lane[lu_ld_lane[sp]] + 1;
                if (post > 0) lu_late_post_n_lane[lu_ld_lane[sp]] <=
                    lu_late_post_n_lane[lu_ld_lane[sp]] + 1;
              end
              if (gap >= 8) begin
                lu_gap[8] <= lu_gap[8] + 1;
                lu_gap_lane[lu_ld_lane[sp]][8] <= lu_gap_lane[lu_ld_lane[sp]][8] + 1;
                lu_gap_lane_cls[lu_ld_lane[sp]][8][lu_ld_cls[sp]] <=
                    lu_gap_lane_cls[lu_ld_lane[sp]][8][lu_ld_cls[sp]] + 1;
                lu_iss_dep_ld <= lu_iss_dep_ld + 1;
              end else if (gap >= 1) begin
                lu_gap[gap] <= lu_gap[gap] + 1;
                lu_gap_cls[gap][lu_ld_cls[sp]] <= lu_gap_cls[gap][lu_ld_cls[sp]] + 1;
                lu_gap_lane[lu_ld_lane[sp]][gap] <= lu_gap_lane[lu_ld_lane[sp]][gap] + 1;
                lu_gap_lane_cls[lu_ld_lane[sp]][gap][lu_ld_cls[sp]] <=
                    lu_gap_lane_cls[lu_ld_lane[sp]][gap][lu_ld_cls[sp]] + 1;
                if (gap <= 4) lu_iss_dep_ld <= lu_iss_dep_ld + 1;
              end
            end
          end
        end
      end

      // ---- 3) 每拍清点 ------------------------------------------------------
      if (lu_blk_c != 0) begin
        lu_blk_cyc     <= lu_blk_cyc + 1;
        lu_blk_ent_sum <= lu_blk_ent_sum + longint'(lu_blk_c);
      end
      if (lu_e2_c != 0) begin
        lu_e2_cyc     <= lu_e2_cyc + 1;
        lu_e2_ent_sum <= lu_e2_ent_sum + longint'(lu_e2_c);
        if ($countones(u_dut.u_core.issue_valid) == 0)
          lu_e2_noissue_cyc <= lu_e2_noissue_cyc + 1;
      end
    end
  end



  // ===== +fe3：redirect → 首条 uop 落 ibuf / 首条 dispatch 的分段 =====
  // R1 = redirect → F1 有组；R2 = F1 → F3（L1I 访问/数据返回）；R3 = F3 → ibuf 写
  // 名义值：R1=1、R2=2、R3=1 ⇒ 合计 4 拍；超出部分才是可压缩的。
  always_ff @(posedge clk) begin
    if (fe3_en && rst_n) begin
      automatic logic f1v  = u_dut.u_core.u_fetch_top.f1_valid;
      automatic logic f2v  = u_dut.u_core.u_fetch_top.fe_f2_valid_o;
      automatic logic f3v  = u_dut.u_core.u_fetch_top.fe_f3_valid;
      automatic logic ibv  = u_dut.u_core.u_fetch_top.ibuf_wr_valid;
      automatic logic hld  = u_dut.u_core.u_fetch_top.f1_hold;
      automatic logic pnd3 = u_dut.u_core.u_fetch_top.u_fetch_pipe.f3_redir_pend_q;
      automatic logic dsp  = (u_dut.u_core.u_issue_top.disp_valid_i != '0);
      if (u_dut.u_core.exec_redirect_valid) begin
        if (u_dut.u_core.u_fetch_top.u_pc_gen.f1_hold_o) fe3_w_noid <= fe3_w_noid + 1;
        if (u_dut.u_core.u_ftq.flush_all_i) fe3_w_fa <= fe3_w_fa + 1;
        if (u_dut.u_core.u_ftq.flush_all_i && u_dut.u_core.u_fetch_top.u_pc_gen.f1_hold_o)
          fe3_w_hold_fa <= fe3_w_hold_fa + 1;
        if (!u_dut.u_core.u_ftq.flush_all_i && u_dut.u_core.u_fetch_top.u_pc_gen.f1_hold_o)
          fe3_w_hold_mp <= fe3_w_hold_mp + 1;
        if (!u_dut.u_core.u_ftq.alloc_ready_o) fe3_w_nordy <= fe3_w_nordy + 1;
        fe3_pend <= 1'b1; fe3_age <= 0; fe3_m1 <= 1'b0; fe3_m2 <= 1'b0; fe3_m3 <= 1'b0;
      end else if (fe3_pend) begin
        int unsigned a;
        a = fe3_age + 1;
        fe3_age <= a;
        if (hld)                fe3_w_hold    <= fe3_w_hold + 1;
        if (pnd3)               fe3_w_pend3   <= fe3_w_pend3 + 1;
        if (f1v && !f2v)        fe3_w_f2stall <= fe3_w_f2stall + 1;
        if (u_dut.u_core.u_fetch_top.u_pc_gen.redir_pend_q) fe3_w_rpend <= fe3_w_rpend + 1;
        if (!fe3_m1 && f1v) begin fe3_m1 <= 1'b1; fe3_t1 <= a; end
        if (!fe3_m2 && f3v) begin fe3_m2 <= 1'b1; fe3_t2 <= a; end
        if (!fe3_m3 && ibv) begin fe3_m3 <= 1'b1; fe3_t3 <= a; end
        if (dsp) begin
          automatic int unsigned r1 = fe3_m1 ? fe3_t1 : a;
          automatic int unsigned r2 = (fe3_m2 && fe3_m1) ? (fe3_t2 - fe3_t1) : 0;
          automatic int unsigned r3 = (fe3_m3 && fe3_m2) ? (fe3_t3 - fe3_t2) : 0;
          automatic int unsigned ib = fe3_m3 ? fe3_t3 : a;
          automatic int i1 = (r1 < FE3_H) ? int'(r1) : FE3_H-1;
          automatic int i2 = (r2 < FE3_H) ? int'(r2) : FE3_H-1;
          automatic int i3 = (r3 < FE3_H) ? int'(r3) : FE3_H-1;
          automatic int i4 = (ib < FE3_H) ? int'(ib) : FE3_H-1;
          automatic int i5 = (a  < FE3_H) ? int'(a)  : FE3_H-1;
          fe3_n <= fe3_n + 1;
          fe3_h_r1[i1] <= fe3_h_r1[i1] + 1;
          fe3_h_r2[i2] <= fe3_h_r2[i2] + 1;
          fe3_h_r3[i3] <= fe3_h_r3[i3] + 1;
          fe3_h_ib[i4] <= fe3_h_ib[i4] + 1;
          fe3_h_ds[i5] <= fe3_h_ds[i5] + 1;
          fe3_sum_r1 <= fe3_sum_r1 + longint'(r1);
          fe3_sum_r2 <= fe3_sum_r2 + longint'(r2);
          fe3_sum_r3 <= fe3_sum_r3 + longint'(r3);
          fe3_sum_ib <= fe3_sum_ib + longint'(ib);
          fe3_sum_ds <= fe3_sum_ds + longint'(a);
          fe3_pend <= 1'b0;
        end else if (a > 64) begin
          fe3_to <= fe3_to + 1; fe3_pend <= 1'b0;
        end
      end
    end
  end

  // ===== +wh2（SIM-only）：无发射拍里的 struct / iqempty_robne 归因 =====
  initial w2_en = $test$plusargs("wh2");
  initial fe3_en = $test$plusargs("fe3");
  initial begin fe3_sum_r1 = '0; fe3_sum_r2='0; fe3_sum_r3='0; fe3_sum_ib='0; fe3_sum_ds='0; end
  always_ff @(posedge clk) begin
    if (w2_en && rst_n) begin
      automatic logic gm     = |u_dut.u_core.u_issue_top.grant_masked; // 本拍有 grant（redirect 前）
      automatic logic iqe    = u_dut.u_core.u_issue_top.o_iq_empty_o;  // 五分区全空 && 无 grant
      automatic logic ie_alu = u_dut.u_core.u_issue_top.issue_empty_o[0];
      automatic logic ie_fp  = u_dut.u_core.u_issue_top.issue_empty_o[1];
      automatic logic ie_mem = u_dut.u_core.u_issue_top.issue_empty_o[2];
      automatic logic [7:0] rdy = u_dut.u_core.u_issue_top.issue_ready_i;
      if (!gm) begin
        w2_noissue <= w2_noissue + 1;
        if (u_dut.u_core.rob_count == 0) begin
          w2_robempty <= w2_robempty + 1;
        end else if (iqe) begin
          w2_ne <= w2_ne + 1;
          w2_ne_sum_rob <= w2_ne_sum_rob + longint'(u_dut.u_core.rob_count);
          if (u_dut.u_core.rob_count >= 200)      w2_ne_hi <= w2_ne_hi + 1;
          if (u_dut.u_core.rob_count <= 3)        w2_ne_lo <= w2_ne_lo + 1;
          else if (u_dut.u_core.rob_count <= 7)   w2_ne_b1 <= w2_ne_b1 + 1;
          else if (u_dut.u_core.rob_count <= 31)  w2_ne_b2 <= w2_ne_b2 + 1;
          else if (u_dut.u_core.rob_count <= 127) w2_ne_b3 <= w2_ne_b3 + 1;
          else                                    w2_ne_b4 <= w2_ne_b4 + 1;
          if (u_dut.u_core.u_issue_top.disp_valid_i != '0)      w2_ne_disp <= w2_ne_disp + 1;
          if (u_dut.u_core.u_issue_top.redirect_valid_i)        w2_ne_redir <= w2_ne_redir + 1;
        end else if (!u_dut.u_core.u_issue_top.redirect_valid_i) begin
          w2_struct <= w2_struct + 1;
          if (u_dut.u_core.u_issue_top.flush_valid_i) w2_st_flush <= w2_st_flush + 1;
          if (ie_alu) begin
            w2_p_alu <= w2_p_alu + 1; if (rdy[2:0] == 3'd0) w2_pr_alu <= w2_pr_alu + 1;
          end
          if (ie_fp) begin
            w2_p_fp <= w2_p_fp + 1; if (!rdy[5]) w2_pr_fp <= w2_pr_fp + 1;
          end
          if (ie_mem) begin
            w2_p_mem <= w2_p_mem + 1; if (rdy[7:6] == 2'd0) w2_pr_mem <= w2_pr_mem + 1;
          end
          // 真 struct vs 纯依赖：分区非空且本拍无 offer 时，是否**存在**全就绪项
          //   （存在 ⇒ 被 store-order/taken 挡；不存在 ⇒ 就是依赖未就绪）
          begin : w2_chk
            automatic logic alu_rdy = 1'b0, mem_rdy = 1'b0;
            for (int i = 0; i < openpif_issue_pkg::IQ_ALU_N; i++) begin
              if (u_dut.u_core.u_issue_top.u_iq.u_alu.valid_q[i] &&
                  u_dut.u_core.u_issue_top.u_iq.u_alu.rdy0_q[i] &&
                  u_dut.u_core.u_issue_top.u_iq.u_alu.rdy1_q[i] &&
                  u_dut.u_core.u_issue_top.u_iq.u_alu.rdy2_q[i]) alu_rdy = 1'b1;
            end
            for (int i = 0; i < openpif_issue_pkg::IQ_MEM_N; i++) begin
              if (u_dut.u_core.u_issue_top.u_iq.u_mem.valid_q[i] &&
                  u_dut.u_core.u_issue_top.u_iq.u_mem.rdy0_q[i] &&
                  u_dut.u_core.u_issue_top.u_iq.u_mem.rdy1_q[i] &&
                  u_dut.u_core.u_issue_top.u_iq.u_mem.rdy2_q[i]) mem_rdy = 1'b1;
            end
            if (ie_alu) begin if (alu_rdy) w2_so_alu <= w2_so_alu + 1; else w2_dp_alu <= w2_dp_alu + 1; end
            if (ie_mem) begin if (mem_rdy) w2_so_mem <= w2_so_mem + 1; else w2_dp_mem <= w2_dp_mem + 1; end
          end
          // BR/MD：用分区内部分量 sel_valid（"存在就绪项"）而不是"非空"
          if (u_dut.u_core.u_issue_top.u_iq.u_br.issue_valid_o && !gm) begin
            w2_p_br <= w2_p_br + 1; if (!rdy[3]) w2_pr_br <= w2_pr_br + 1;
          end
          if (u_dut.u_core.u_issue_top.u_iq.u_muldiv.issue_valid_o && !gm) begin
            w2_p_md <= w2_p_md + 1; if (!rdy[4]) w2_pr_md <= w2_pr_md + 1;
          end
          if (!ie_alu && !ie_fp && !ie_mem) w2_st_unk <= w2_st_unk + 1;
        end else begin
          w2_st_redir <= w2_st_redir + 1;
        end
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      cycle_q         <= 0;
      retire_events_q <= 0;
      tohost_hit_q    <= 1'b0;
      tohost_val_q    <= 64'd0;
      tohost_cycle_q  <= 0;
      fin_q           <= 1'b0;
      fin_reason      <= "";
      retired_q       <= 0;
      wd_ret_q        <= 0;
      wd_cyc_q        <= 0;
      wd_hit_q        <= 1'b0;
      uart_q          <= "";
      first_ret_pc_q  <= 64'd0;
      last_ret_pc_q   <= 64'd0;
      seen_ret_q      <= 1'b0;
      wd_from_q       <= 0;
      oob_total_q     <= 0;
      oob_max_addr_q  <= 64'd0;
      oob_first_cycle_q <= 0;
      hb_cnt_q        <= longint'(hb_period);
      for (int i = 0; i < OOB_CLASSES; i++) oob_cls_cnt_q[i] <= 0;
      for (int i = 0; i < 64; i++) pmu_cnt[i] <= 0;
      for (int i = 0; i < 7; i++)  rg_hist[i] <= 0;
      gold_taint_skip  <= 0;
      tainted_ld_tag_q <= '0;
      gt_st_v          <= 1'b0;
      gt_st_addr       <= '0;
      gt_st_taint      <= 1'b0;
    end else begin
      if (!fin_q) cycle_q <= cycle_q + 1;
      // 地址级 taint：默认本拍没有 store；sgold 段里遇到带 taint 标记的 store 再置 1
      gt_st_v     <= 1'b0;
      gt_st_addr  <= '0;
      gt_st_taint <= 1'b0;

      // ---- 周期心跳（低频；+hb_period=N 覆盖，0=关闭）------------------
      // 长跑时判断进度不再只能看 /proc utime。下行计数器避免每拍做 64 bit 取模。
      if (!fin_q && hb_period > 0) begin
        if (hb_cnt_q == 0) begin
          $display("[tb] HB cycle=%0d retired=%0d pc=%016x",
                   cycle_q, retire_events_q, last_ret_pc_q);
          hb_cnt_q <= longint'(hb_period) - 1;
        end else begin
          hb_cnt_q <= hb_cnt_q - 1;
        end
      end

      // ---- 地址级 taint：M1 load 命中 tainted 地址 ⇒ rob_tag 记 taint ----------
      //   （组合逻辑单独放在下面，这里只在时钟块里维护 tag 影子表）
      for (int l = 0; l < 6; l++)
        if (retire_vec_valid[l])
          tainted_ld_tag_q[u_dut.u_core.ret_entry[l].rob_tag] <= 1'b0;
      for (int k = 0; k < 2; k++)
        if (u_dut.u_core.u_lsu.m1_vld[k] && u_dut.u_core.u_lsu.op_m1[k].is_load &&
            gt_ld_taint && (u_dut.u_core.u_lsu.op_m1[k].pa == gt_ld_addr))
          tainted_ld_tag_q[u_dut.u_core.u_lsu.op_m1[k].rob_tag] <= 1'b1;

      // ---- 退休 trace / 计数 -------------------------------------------
      // 每拍按 lane 顺序（程序序）展开整组；retire_events 是每拍 popcount 的
      // 累加，因此与 instret(minstret) 应逐拍等价 —— trace_consistent 用它判定。
      // PMU 事件累计（与 csr 的 mhpmcounter 同一份事件总线，TB 侧旁路计数，
      // 不需要 ELF 去编程 mhpmevent；固定窗口口径下只看窗口内事件数）。
      if (!fin_q) begin
        for (int i = 0; i < 64; i++) if (dut_pmu_evt[i] === 1'b1) pmu_cnt[i] <= pmu_cnt[i] + 1;
        if ((retire_vec_valid != '0) && ($countones(retire_vec_valid) <= 6))
          rg_hist[$countones(retire_vec_valid)] <=
            rg_hist[$countones(retire_vec_valid)] + 1;
      end

      if (retire_vec_valid != '0 && !fin_q) begin
        retire_events_q <= retire_events_q + longint'($countones(retire_vec_valid));
        // 死锁诊断：首个 / 最近退休 pc（lane 0 是程序序最旧，最高有效 lane 是
        // 本拍最新一条）。二者与 cycle 一起构成"跑到哪、卡在哪"的最小证据集。
        if (!seen_ret_q) begin
          first_ret_pc_q <= retire_pc[0];
          seen_ret_q     <= 1'b1;
        end
        for (int l = 0; l < 6; l++)
          if (retire_vec_valid[l]) last_ret_pc_q <= retire_pc[l];
        // 环形索引必须按 **lane** 前进（同一拍最多 6 条各占一格）。用阻塞临时量，
        // 否则 6 条 lane 全写同一格、只有最后一条留下，watchdog 落盘的 tail 会
        // 退化成一格重复——排障时会被误读成"同一 pc 连刷 2048 次"。
        tr_ring_idx_w = tr_ring_idx;
        gold_i_w      = gold_i;
        for (int l = 0; l < 6; l++) begin
          if (retire_vec_valid[l]) begin
            // ---- golden retire 对拍（+gold=FILE；程序序逐条）---------------
            //   pc/inst/rd 全比 ⇒ 控制流/译码分歧；load 的写回值也比 ⇒ 第一个
            //   架构可见的数据错误（计数器派生值不在 load 口径内，无需 taint）。
            if (gold_en) begin
              automatic longint gp = tb_gold_pc(gold_i_w);
              automatic longint gi = tb_gold_inst(gold_i_w);
              automatic longint gr = tb_gold_rd(gold_i_w);
              automatic longint gw = tb_gold_wdata(gold_i_w);
              automatic longint gf = tb_gold_flags(gold_i_w);
              automatic bit     cmp_wd;
              // 地址级 taint：该条 load 的 M1 访问命中过 tainted 地址 ⇒ 不比 wdata
              automatic bit     taint_ld;
              taint_ld = tainted_ld_tag_q[u_dut.u_core.ret_entry[l].rob_tag];
              if (gold_i_w >= gold_n)
                $fatal(1, "[gold] RTL 退休数超过 ISS 记录数 %0d (cycle=%0d pc=%016x)",
                       gold_n, cycle_q, retire_pc[l]);
              // 写回值全比；只有 rd!=0 且值非计数器派生（ISS 的 mcycle 是指令数
              // 模型，与 RTL 真周期不同源）时才比 wdata。
              cmp_wd = (gr != 0) && (retire_rd[l] != 0) && ((gf & 1) == 0) &&
                       !taint_ld &&
                       !((gold_skip_v0 && (longint'(retire_pc[l]) == gold_skip_pc0)) ||
                         (gold_skip_v1 && (longint'(retire_pc[l]) == gold_skip_pc1)) ||
                         (gold_skip_v2 && (longint'(retire_pc[l]) == gold_skip_pc2)) ||
                         (gold_skip_v3 && (longint'(retire_pc[l]) == gold_skip_pc3)));
              if (taint_ld && (gr != 0) && (retire_rd[l] != 0)) begin
                gold_taint_skip  <= gold_taint_skip + 1;
                gt_skip_pc_q     <= longint'(retire_pc[l]);
              end
              if ((gp != longint'(retire_pc[l])) || (gi != longint'(retire_inst[l])) ||
                  (gr != longint'(retire_rd[l])))
                $fatal(1, "[gold] MISMATCH idx=%0d cycle=%0d lane=%0d pc=rtl:%016x/iss:%016x inst=rtl:%08x/iss:%08x rd=%0d/%0d",
                       gold_i_w, cycle_q, l, retire_pc[l], gp[63:0],
                       retire_inst[l], gi[31:0], retire_rd[l], gr);
              if (cmp_wd && (gw != longint'(retire_wdata[l])))
                $fatal(1, "[gold] VALUE MISMATCH idx=%0d cycle=%0d lane=%0d pc=%016x inst=%08x rd=%0d wdata=rtl:%016x/iss:%016x",
                       gold_i_w, cycle_q, l, retire_pc[l], retire_inst[l],
                       retire_rd[l], retire_wdata[l], gw[63:0]);
              gold_i_w = gold_i_w + 1;
            end
            // 内存环形尾部：即使不开全量 trace，watchdog/失败时也能看到最近流
            rr_pc[tr_ring_idx_w]   = retire_pc[l];
            rr_inst[tr_ring_idx_w] = retire_inst[l];
            rr_rd[tr_ring_idx_w]   = retire_rd[l];
            rr_priv[tr_ring_idx_w] = retire_priv;
            rr_cyc[tr_ring_idx_w]  = cycle_q[31:0];
            tr_ring_idx_w = (tr_ring_idx_w + 1) % TR_RING;
            if (trace_fd != 0) begin
              tr_buf = {tr_buf, $sformatf("pc=%016x inst=%08x rd=%02d wdata=%016x priv=%0d lane=%0d cyc=%0d\n",
                                          retire_pc[l], retire_inst[l], retire_rd[l], retire_wdata[l],
                                          retire_priv, l, cycle_q)};
              if (tr_buf.len() >= TR_CHUNK) begin
                $fwrite(trace_fd, "%s", tr_buf);
                tr_buf = "";
              end
            end
          end
        end
        tr_ring_idx <= tr_ring_idx_w;
        gold_i      <= gold_i_w;
      end

      // ---- store golden 对拍（+sgold=FILE；retire→LSU cmt 程序序）----------
      //   每条提交的 store 与 ISS 的 S 记录逐条比较 addr/size/data。store 提交
      //   即架构可见，因此这是**最早**能发现写路径数据错误的点（不必等消费者
      //   再 load 回来）。成对 store（pair）与 SC 的 data 口径不同 ⇒ 跳过。
      if (sgold_en && !fin_q) begin
        sgold_i_w = sgold_i;
        gt_st_v <= 1'b0;
        for (int l = 0; l < 4; l++) begin
          if (u_dut.u_core.u_lsu.cmt_valid_i[l]) begin
            automatic longint      sidx  = longint'(u_dut.u_core.u_lsu.cmt_sq_idx_i[l]);
            automatic logic        sv    = u_dut.u_core.u_lsu.u_sq.all_e[sidx].valid;
            automatic logic        sf    = u_dut.u_core.u_lsu.u_sq.all_e[sidx].fault;
            automatic logic        spair = u_dut.u_core.u_lsu.u_sq.all_e[sidx].pair;
            automatic logic        ssc   = u_dut.u_core.u_lsu.u_sq.all_e[sidx].is_sc;
            automatic logic [1:0]  ssz   = u_dut.u_core.u_lsu.u_sq.all_e[sidx].size;
            automatic logic [63:0] spa   = u_dut.u_core.u_lsu.u_sq.all_e[sidx].pa;
            automatic logic [63:0] sdt   = u_dut.u_core.u_lsu.u_sq.all_e[sidx].data;
            automatic int unsigned nb    = 1 << ssz;
            automatic longint      gp    = tb_sgold_pc(sgold_i_w);
            automatic longint      ga    = tb_sgold_addr(sgold_i_w);
            automatic longint      gz    = tb_sgold_size(sgold_i_w);
            automatic longint      gd    = tb_sgold_data(sgold_i_w);
            automatic longint      gsf   = tb_sgold_flags(sgold_i_w);
            automatic logic [63:0] dmask = (nb >= 8) ? 64'hFFFF_FFFF_FFFF_FFFF
                                                     : ((64'd1 << (8 * nb)) - 64'd1);
            // 地址级 taint：把 ISS 标记 taint 的 store 地址喂给集合（覆盖=出集）
            gt_st_v     <= 1'b1;
            gt_st_addr  <= spa;
            gt_st_taint <= gsf[0];
            if (sgold_i_w >= sgold_n)
              $fatal(1, "[sgold] RTL store 数超过 ISS 记录数 %0d (cycle=%0d sq=%0d)",
                     sgold_n, cycle_q, sidx);
            if (!sv)
              $fatal(1, "[sgold] cmt 指向无效 SQ 项 idx=%0d (cycle=%0d)", sidx, cycle_q);
            if (!sf && !spair && !ssc && ((gsf & 1) == 0)) begin
              if ((longint'(spa) != ga) || (longint'(gz) != longint'(nb)) ||
                  (((sdt ^ gd[63:0]) & dmask) != 64'd0))
                $fatal(1, "[sgold] STORE MISMATCH idx=%0d cycle=%0d pc=%016x sq=%0d addr=rtl:%016x/iss:%016x size=rtl:%0d/iss:%0d data=rtl:%016x/iss:%016x",
                       sgold_i_w, cycle_q, gp[63:0], sidx, spa, ga[63:0],
                       nb, gz, sdt, gd[63:0]);
            end else begin
              sgold_skip <= sgold_skip + 1;
            end
            sgold_i_w = sgold_i_w + 1;
          end
        end
        sgold_i <= sgold_i_w;
      end

      // ---- 死锁看门狗 ---------------------------------------------------
      // 连续 stall_win 拍退休数不涨 ⇒ 落盘"最后退休流 + 前端/后端状态快照"并以
      // $error 显式点名（低 IPC 与死锁必须区分开；CoreMark boot 期用 +stall_win=N
      // 可调）。之所以在**这里**就把诊断做全：`$error` 会直接中止仿真，
      // `do_report()` 不会执行 ⇒ 8 KB trace 写缓冲必须在本拍先 flush，否则
      // trace.log 会缺最后 ~60 条退休（I-85 首次定位就是被这点误导的）。
      if (!fin_q && !wd_off) begin
        // 活性指标必须是**硬件退休事件数**（每拍 retire_vec_valid 的 popcount 累加），
        // 不能用 `minstret`：`minstret` 是 guest 可见计数器，软件把
        // `mcountinhibit.MIR` 置 1 就合法地停掉它（m5_pmu 用例刻意全程
        // `mcountinhibit=0xFFFF_FFFD`）⇒ 用 instret 判活会把"正常执行"误报成
        // DEADLOCK（实测放宽到 20000 拍后 retire_events 已到 110 而 instret 仍是 15）。
        if (retire_events_q != wd_ret_q) begin
          wd_ret_q  <= retire_events_q;
          wd_from_q <= cycle_q;
          wd_cyc_q  <= 0;
        end else if (wd_cyc_q >= stall_win - 1) begin
          if (!wd_hit_q) begin
            int tfd;
            wd_hit_q <= 1'b1;
            if (trace_fd != 0 && tr_buf.len() != 0) begin
              $fwrite(trace_fd, "%s", tr_buf);
              tr_buf = "";
            end
            // 最近 TR_RING 条退休项落盘，未开全量 trace 也能定位最后流向。
            // 注意：`--no-trace` 时 trace_path 为空，绝不能拼成 ".tail" —— 那会在
            // 仓库根目录落一个 2048 行的垃圾文件（已发现过一次）。
            tfd = 0;
            if (trace_path != "") tfd = $fopen({trace_path, ".tail"}, "w");
            if (tfd == 0 && trace_path != "") tfd = $fopen("logs/rtl_core/latest/trace.tail", "w");
            if (tfd != 0) begin
              for (int k = 0; k < TR_RING; k++) begin
                // 循环体内的声明默认是 static：`int idx = ...` 只在时间 0 初始化
                // 一次，2048 行会全部读同一格（曾把 tail 退化成"同一 pc 连刷
                // 2048 次"）。索引必须显式 automatic。
                automatic int idx = (tr_ring_idx + k) % TR_RING;
                $fwrite(tfd, "pc=%016x inst=%08x rd=%02d priv=%0d cyc=%0d\n",
                        rr_pc[idx], rr_inst[idx], rr_rd[idx], rr_priv[idx], rr_cyc[idx]);
              end
              $fclose(tfd);
            end
            dut_state_dump(wd_from_q);
`ifdef QY_REAL_DUT
            if (f2_en) f2_state_dump(wd_from_q, "DEADLOCK");
            if (exsys_en)
              $display("[EXSYS] op_valid=%b rob_head=%b drain=%b fire=%b already=%b flush=%b csr_rd=%b illegal=%b tag=%0d addr=%03h",
                       u_dut.u_core.u_exec_top.u_ex_sys.op_valid_i,
                       u_dut.u_core.u_exec_top.u_ex_sys.is_rob_head_i,
                       u_dut.u_core.u_exec_top.u_ex_sys.drain_ok_c,
                       u_dut.u_core.u_exec_top.u_ex_sys.fire_c,
                       u_dut.u_core.u_exec_top.u_ex_sys.already_done_c,
                       u_dut.u_core.u_exec_top.u_ex_sys.flush_i,
                       u_dut.u_core.u_exec_top.u_ex_sys.csr_rd_c,
                       u_dut.u_core.u_exec_top.u_ex_sys.illegal_c,
                       u_dut.u_core.u_exec_top.u_ex_sys.rob_tag_i,
                       u_dut.u_core.u_exec_top.u_ex_sys.csr_addr_i);
            if (exsys_en) begin
              for (int qi = 0; qi < $size(u_dut.u_core.u_issue_top.u_iq.u_br.valid_q); qi++)
                if (u_dut.u_core.u_issue_top.u_iq.u_br.valid_q[qi])
                  $display("[IQ] i=%0d tag=%0d rdy=%b%b%b ser=%b store=%b",
                           qi, u_dut.u_core.u_issue_top.u_iq.u_br.rt_q[qi],
                           u_dut.u_core.u_issue_top.u_iq.u_br.rdy0_q[qi],
                           u_dut.u_core.u_issue_top.u_iq.u_br.rdy1_q[qi],
                           u_dut.u_core.u_issue_top.u_iq.u_br.rdy2_q[qi],
                           u_dut.u_core.u_issue_top.u_iq.u_br.sb_q[qi].serializing,
                           u_dut.u_core.u_issue_top.u_iq.u_br.is_store_q[qi]);
            end
`endif
            if (exsys_en)
              for (int k = 0; k < 64; k++)
                if (ifr_v[k]) $display("[IFR] back=%0d tag=%0d", k, ifr_tag[k]);
            $error("[tb] DEADLOCK: retire_events=%0d (minstret=%0d) 连续 %0d 拍不涨 (cycle=%0d, 停滞起点 cycle=%0d) —— tail 已写 %s.tail",
                   retire_events_q, dut_instret, stall_win, cycle_q, wd_from_q, trace_path);
          end else begin
            wd_cyc_q <= wd_cyc_q;   // 只报一次
          end
        end else begin
`ifdef QY_REAL_DUT
          // 停滞初期（最后退休后 64 拍）先落一份现场：比 DEADLOCK 时更接近事件拍。
          if (f2_en && !f2_early_done && (cycle_q >= f2_from) && (wd_cyc_q == 6'd63)) begin
            f2_early_done <= 1'b1;
            f2_state_dump(wd_from_q, "EARLY64");
          end
`endif
          wd_cyc_q <= wd_cyc_q + 1;
        end
      end

      // ---- MMIO --------------------------------------------------------
      // tohost 捕获是"首次写获胜"：bare-metal 约定里第一次写才是程序结果；之后
      //   的写只可能是收尾/失败路径（crt0 在 main 返回后补一个 0）。旧实现每拍
      //   无条件覆盖 ⇒ 第二次写若落在 do_report 前的 8 拍窗口内，已捕获的 0xb
      //   会被 0 覆盖，整轮误判 FAIL（asm10/h16：0x80002738 的 sw 在 cycle
      //   1,288,257 正常上总线，紧随的失败路径 0 在 1,288,260 覆盖捕获值；
      //   RTL 侧 store 从未丢失）。首写门控同时保住 tohost_cycle_q 的口径。
      if (tohost_we && !tohost_hit_q) begin
        tohost_hit_q   <= 1'b1;
        tohost_val_q   <= tohost_data;
        tohost_cycle_q <= cycle_q;
      end
      if (uart_we) begin
        $write("%c", uart_data);
        if (uart_q.len() < 4096) uart_q = {uart_q, $sformatf("%c", uart_data)};
      end
      // ---- AXI 越界：检出/计数不变，仅对打印限流 ----------------------
      // 同一类别的第 OOB_KEEP+1 条起不再逐条打印；每 OOB_PERIOD 条打一行
      // `client suppressed`（含该类累计数）。总计数/最大地址/首次 cycle 在
      // do_report() 结束前汇总，因此"越界发生过"这一证据不会因节流丢失。
      if (ram_err && !fin_q) begin : oob_warn
        automatic int unsigned cls;
        cls = int'(m_araddr[15:12]) ^ int'(m_awaddr[15:12]);
        oob_total_q       <= oob_total_q + 1;
        if (oob_total_q == 0) oob_first_cycle_q <= cycle_q;
        if (m_araddr > oob_max_addr_q) oob_max_addr_q <= m_araddr;
        if (m_awaddr > oob_max_addr_q) oob_max_addr_q <= m_awaddr;
        oob_cls_cnt_q[cls] <= oob_cls_cnt_q[cls] + 1;
        if (oob_keep <= 0 || oob_cls_cnt_q[cls] < longint'(oob_keep))
          $display("[tb] WARN: AXI 访问越界（cycle=%0d araddr=%0h awaddr=%0h）",
                   cycle_q, m_araddr, m_awaddr);
        else if (((oob_cls_cnt_q[cls] + 1) % longint'(OOB_PERIOD)) == 0)
          $display("[tb] WARN(client suppressed): cycle=%0d cls=%0d araddr=%0h awaddr=%0h total=%0d",
                   cycle_q, cls, m_araddr, m_awaddr, oob_cls_cnt_q[cls] + 1);
      end

      // ---- 结束判定（tohost 命中后留一拍取完整合并值）------------------
      // 冻结语义：fin_q 之后不再计 retire/trace，`retired_q` 是同一时刻的 instret
      // 快照，因此 result.json 的 retired / retire_events / trace 行数三者一致。
      // 冻结拍本拍仍在计数（`fin_q` 是旧值）⇒ instret 快照必须补上本拍的提交
      // 条数：`dut_instret` 是该沿之前的值（minstret 在本沿才加上本组的 ret_num）。
      // 少了这一项，trace_consistent 会按最后那一组的 lane 数系统性偏小。
      if (!fin_q) begin
        if (tohost_hit_q) begin
          fin_q      <= 1'b1;
          fin_reason <= "tohost";
          retired_q  <= dut_instret + longint'($countones(retire_vec_valid));
        end else if (dut_halted) begin
          fin_q      <= 1'b1;
          fin_reason <= "halted";
          retired_q  <= dut_instret + longint'($countones(retire_vec_valid));
        end else if (cycle_q >= max_cycles_q) begin
          fin_q      <= 1'b1;
          fin_reason <= "max_cycles";
          retired_q  <= dut_instret + longint'($countones(retire_vec_valid));
        end
      end
    end
  end

`ifndef SYNTHESIS
  // 首次写获胜不变量（SIM，可失败）：`tohost_val_q` 一旦捕获到第一次写，就不得
  //   被之后任何 tohost 写改变。影子只在**首次**写更新，与捕获寄存器独立；
  //   把上面 MMIO 捕获块的 `!tohost_hit_q` 门控去掉（模拟旧实现）⇒ 第二次写
  //   （收尾/失败路径的 0）落进 do_report 窗口时本断言立即打停。asm10/h16 的
  //   假 FAIL 就是这条不变量被破坏（不是 RTL 丢 store）。
  logic        tohost_first_seen_q;
  logic [63:0] tohost_first_val_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      tohost_first_seen_q <= 1'b0;
      tohost_first_val_q  <= 64'd0;
    end else if (tohost_we && !tohost_first_seen_q) begin
      tohost_first_seen_q <= 1'b1;
      tohost_first_val_q  <= tohost_data;
    end
  end
  always_ff @(posedge clk) begin
    if (rst_n && tohost_first_seen_q && (tohost_val_q !== tohost_first_val_q))
      $error("tb: tohost result overwritten after the first write (first=%016x now=%016x cycle=%0d) - first-write-wins capture gate missing",
             tohost_first_val_q, tohost_val_q, cycle_q);
  end
`endif

`ifdef QY_REAL_DUT
  // ===========================================================================
  // SIM-only：分支 mispredict / 分支数去重测量（测量口径实验，不改 RTL 行为）
  //
  // 背景：PMU 的 `0x36 Redirect events` 计的是 **exec_redirect_valid 的单拍脉冲**
  //   （每次 flush 广播 +1，含 SRC_MISP 与 trap/CSR/sfence/xret）；0x37 才是仅
  //   SRC_MISP 的架构误预测。BPU 的 0x06/0x08 计的是 E1 训练样本
  //   上的"预测不一致"（含未 taken 时的 target 比较、F1/F3 预测口径差异）。
  //   0x06/0x08 与 0x36 **都不是**"每个动态分支实例至多一次"的口径，因此与模型的
  //   mispredict/retired-branch 直接对比会偏高。
  //
  // 本块用 ROB tag 作为动态指令实例的身份（256 项环形空间，openpif_rob 的 tag
  //   随 ROB 项分配/退休），去重规则：
  //     * rename 接受（分配）该 tag → 清实例状态（squash 后 tag 立即被新实例复
  //       用，旧实例即使没退休也必须丢弃）；
  //     * 该 tag 退休 → 再清一次（正常生命周期结束）。
  //   因此同一 tag 上的两个实例不会互相污染。若真的发生"复用碰撞"（同一个 tag
  //   在解析间隔内被复用而没有退休），`tag_collision` 按 PC 不一致显式计数。
  //   分母取**退休分支**（ROB 项的 is_branch，另用指令编码独立复核一次）。
  // 纯观测：只读层次信号，不驱动 DUT（不改变时序、面积与时延）。
  // ===========================================================================
  import openpif_params_pkg::*;
  import openpif_issue_pkg::*;

  localparam int DD_N = 1 << ROB_W;

  logic [DD_N-1:0] dd_resolved;      // 该实例已在 E1 解析过
  logic [DD_N-1:0] dd_misp;          // 该实例已计过一次 mispredict
  logic [DD_N-1:0] dd_redir;         // 该实例已计过一次 redirect
  logic [VA_W-1:0] dd_pc[DD_N];      // 首次解析 PC（tag 复用碰撞复核）
  logic [31:0]     dd_last_cyc[DD_N];// 上一次 redirect 的周期（重复间隔直方图）

  longint unsigned dd_raw_res, dd_uniq_res, dd_dup_res, dd_collision;
  longint unsigned dd_raw_misp, dd_uniq_misp, dd_dup_misp;
  longint unsigned dd_raw_redir, dd_uniq_redir, dd_dup_redir;
  longint unsigned dd_ret_br, dd_ret_br_op, dd_ret_br_misp;
  longint unsigned dd_kill_res, dd_kill_misp, dd_kill_redir;
  longint unsigned dd_gap1, dd_gap2, dd_gap4, dd_gap8, dd_gapN;
  // 误预测口径分解（解释 BPU 0x06/0x08 与 E1 redirect 的差额）
  longint unsigned dd_bcast_misp;          // flush_ctrl 真正播出的 E1 mispredict 次数
  longint unsigned dd_f3_redir;            // F3 精预测改道次数（0x36 不计，前端改道）
  longint unsigned dd_dir_bad;             // 方向不一致（E1 lane）
  longint unsigned dd_tgt_any;             // 目标不一致（**不按 taken 门控**）
  longint unsigned dd_tgt_taken;           // taken 且目标不一致（真误预测的一部分）
  longint unsigned dd_tgt_spurious_nt;     // not-taken 但目标字段不一致（BPU 假阳性）
  longint unsigned dd_nt_br;               // not-taken 分支笔数
  longint unsigned dd_bpu_style;           // (dir_bad || tgt_any)，与 BPU 0x06/0x08 同口径
  longint unsigned dd_misp_dir, dd_misp_tgt_only; // E1 真误预测：方向错 / 仅目标错
  longint unsigned dd_br_superfluous, dd_br_missing; // is_branch 与指令编码复核的差额
  longint unsigned dd_ret_cond, dd_ret_jal, dd_ret_jalr; // 按编码分类的退休 CFI

  logic [DD_N-1:0] dd_ret_mask;      // 本拍退休的 tag（同拍复用不算 kill）

  // -------------------------------------------------------------------------
  // Task-1：误预测成因分类（SIM-only，纯观测）
  //   cat[0] cond 方向错（含 "该 taken 没预测 taken"）
  //   cat[1] cond 方向对、taken、目标错
  //   cat[2] JAL 目标错    cat[3] JALR(非 ret) 目标错    cat[4] RET 目标错
  //   冷/热：[0] = cycle < DD_COLD_CYC 或组号 < DD_COLD_GRP（冷启动），[1] = 稳态
  //   meta 覆盖：E1 样本是否拿到了 I-25 的 FTQ 预测快照（bpu_e1_meta[0].valid）
  // -------------------------------------------------------------------------
  localparam longint unsigned DD_COLD_CYC = 100_000;
  localparam longint unsigned DD_COLD_GRP = 8_192;
  localparam int DD_NCAT = 5;
  longint unsigned dd_cat_br   [2][DD_NCAT];
  longint unsigned dd_cat_misp [2][DD_NCAT];
  longint unsigned dd_meta_br   [2];       // [0]=无快照 [1]=有快照
  longint unsigned dd_meta_misp [2];
  longint unsigned dd_prov_br   [5];       // provider 0..4（快照口径）
  longint unsigned dd_prov_misp [5];
  // ---- +cdprobe:cond_dir 投递/供给分解(SIM-only,与 [cat] 同一 always_ff)----
  // 回答:cond_dir=64,043 到底来自哪——按 provider 档(T0..T4)×投递路径
  //   (uBTB 命中 taken / TAGE-only 改道 / 未命中)×方向真值拆分;
  //   另记 uBTB taken 却 TAGE 不认同(方向仲裁损失源)与 pred_taken 分布。
  longint unsigned cd_prov_misp [5];       // provider 档的 cond_dir 误预测
  longint unsigned cd_prov_dirbr[5];       // provider 档的 cond 分支解析总数(分母)
  longint unsigned cd_uh_dirbr [4];        // uBTB-hit:dirbr/misp(按 dir_bad,tgt_bad,both)
  longint unsigned cd_uh_misp  [4];        // 0=无 1=只dir 2=只tgt 3=both
  longint unsigned cd_to_dirbr [4];        // TAGE-only(无uBTB-hit):同上 4 类
  longint unsigned cd_to_misp  [4];
  longint unsigned cd_nh_dirbr [4];        // 未命中:同上 4 类
  longint unsigned cd_nh_misp  [4];
  longint unsigned cd_utaken;              // uBTB 命中 taken(dir_bad||tgt_bad)
  longint unsigned cd_utaken_bad;          // 其中 TAGE 方向不认同
  longint unsigned cd_pred_taken_misp;     // pred_taken=1 且 misp
  longint unsigned cd_dirbad;              // cond_dir 总数(=dd_cat_misp[0][0]+[1][0])
  // 弱 provider 场景（TAGE_ALT2 候选判据）
  longint unsigned cd_weak;               // prov!=0 && !prov_u && ctr in {3,4}
  longint unsigned cd_weak_t0;            // 其中 T0 也判 taken（weak_prov 完整条件）
  longint unsigned cd_weak_misp;          // 其中实际方向与预测不符
  longint unsigned cd_weak_t0_misp;       // 其中 T0 taken 且方向不符
  longint unsigned dd_grp_cnt;             // FTQ 组号（冷启动判定）
  longint unsigned dd_taken_br;            // taken 分支样本
  longint unsigned dd_taken_no_f1;         // taken 但 F1 没有 taken 预测（结构 miss）
  longint unsigned dd_nt_br2;              // not-taken 样本
  longint unsigned dd_nt_pred_taken;       // not-taken 却预测 taken
  // +fef（2026-12-09 前端 F1 预索引/taken-fallback 拆量）：taken_without_f1_pred
  //   按 F3 快照投递路径分解。0=无快照（redirect 首组/未回填），1=有快照且
  //   pred_taken（uBTB 命中取走），2=有快照 pred_taken=0（TAGE-only：F1 组被取走但
  //   该块方向未知/未投递——杠杆 B 的 F1 taken-fallback 候选池）。
  longint unsigned fef_tnf1 [3];
  longint unsigned fef_tnf1_t [3];
  longint unsigned fb_c [4];          // +fef:BPU_V2_F1_FB 命中/误报分解
  // F3 快照回填对齐的原因分解（pipe 内部信号，只读）
  longint unsigned dd_f3_grp_cyc;          // F3 里有组的拍数
  longint unsigned dd_f3_novalid;          // f3_pred_valid_i=0
  // uBTB 的项索引 = 16 B 块（bank=pc[5:4]、bank 内 idx=pc[11:6]）⇒ 影子模型的 key 必须
  // 是 pc[11:4]（8 bit / 256 桶）；用 pc[15:6]（64 B）会把同 64B 内不同 16B 块的
  // 同偏移分支混在一起（I-186 口径更正）。
  function automatic logic [7:0] qy_blk16(input logic [VA_W-1:0] pc);
    return pc[11:4];
  endfunction
  bit              dd_ubtb_seen [0:255];
  logic [2:0]      dd_st_off    [0:255];
  logic [7:0]      dd_toff_bits [0:255];
  longint unsigned dd_s2_n, dd_s2_u, dd_s3_n, dd_s3_u, dd_same_n, dd_same_u;
  // ---- +fe3：redirect → refill 链路分段（只读，SIM-only）----
  localparam int FE3_H = 16;
  logic          fe3_en;
  logic          fe3_pend;
  int unsigned   fe3_age;
  logic          fe3_m1, fe3_m2, fe3_m3;
  int unsigned   fe3_t1, fe3_t2, fe3_t3;
  longint unsigned fe3_h_r1 [FE3_H], fe3_h_r2 [FE3_H], fe3_h_r3 [FE3_H];
  longint unsigned fe3_h_ib [FE3_H], fe3_h_ds [FE3_H];
  longint unsigned fe3_n, fe3_sum_r1, fe3_sum_r2, fe3_sum_r3, fe3_sum_ib, fe3_sum_ds;
  longint unsigned fe3_w_fa, fe3_w_hold_fa, fe3_w_hold_mp, fe3_w_nordy;
  longint unsigned fe3_w_hold, fe3_w_pend3, fe3_w_f2stall, fe3_w_noid, fe3_w_rpend, fe3_to;
  // ---- +wh2：struct / iqempty_robne 归因（只读，SIM-only）----
  longint unsigned w2_noissue, w2_robempty, w2_ne, w2_ne_lo, w2_ne_b1, w2_ne_b2, w2_ne_b3, w2_ne_b4, w2_ne_hi, w2_ne_disp, w2_ne_redir;
  longint unsigned w2_ne_sum_rob;
  longint unsigned w2_struct, w2_st_redir, w2_st_flush, w2_st_unk;
  longint unsigned w2_p_alu, w2_p_md, w2_p_br, w2_p_fp, w2_p_mem;
  longint unsigned w2_pr_alu, w2_pr_md, w2_pr_br, w2_pr_fp, w2_pr_mem; // issue_ready 拉低（下游 stall）
  longint unsigned w2_dep, w2_so_alu, w2_dp_alu, w2_so_mem, w2_dp_mem;
  logic w2_en;
  longint unsigned dd_a1_n, dd_a1_u, dd_a2_n, dd_a2_u;
  longint unsigned dd_ca_n, dd_ca_u, dd_cb_n, dd_cb_u;
  longint unsigned dd_tgt_cond_n, dd_tgt_cond_u, dd_tgt_jal_n, dd_tgt_jal_u;
  longint unsigned dd_tgt_ret_n,  dd_tgt_ret_u,  dd_tgt_jalr_n, dd_tgt_jalr_u;
  longint unsigned dd_ubtb_del, dd_ubtb_softdel, dd_ubtb_wr;
  longint unsigned dd_pend_cyc, dd_pend_epi, dd_pend_sum, dd_pend_run;
  longint unsigned dd_pend_h [0:4];
  longint unsigned dd_f3_pcmis;            // 组基址不匹配（影子 ≠ F3 组）
  longint unsigned dd_f3_pcmis_own;        // pcmis && f3_snap_vld_q（无害）
  longint unsigned dd_f3_pcmis_loss;       // pcmis && !f3_snap_vld_q（真损失）
  longint unsigned dd_f3_pcmis_next;       // 真损失里"影子属于下一个 64B 行"
  longint unsigned dd_f3_latown;           // 本组决策已锁存
  longint unsigned dd_f3_fault;            // fault 组
  longint unsigned dd_f3_busy;             // BPU 扫描期间
  longint unsigned dd_f3_redirpend;        // 改道挂起
  longint unsigned dd_f3_ok;               // 全部条件满足（= 回填拍）
  // 结构覆盖 / 步进一致性诊断
  longint unsigned dd_f1_taken_cyc;        // uBTB/快跳对给出 taken 的 F1 拍数
  longint unsigned dd_meta_upd;            // 快照回填次数
  longint unsigned dd_ftq_alloc;           // FTQ 组分配数（= 取指组数）

  always_comb begin
    dd_ret_mask = '0;
    for (int l = 0; l < 6; l++)
      if (u_dut.u_core.ret_valid[l])
        dd_ret_mask[u_dut.u_core.ret_entry[l].rob_tag] = 1'b1;
  end

  // 退休指令编码复核：RV64GC 的控制流指令类别（与模型 `branches`/`jal`/`jalr`
  // 三个计数器一一对应）：
  //   0 = 非 CFI，1 = 条件分支（B 型 / C.BEQZ / C.BNEZ），
  //   2 = JAL（JAL / C.J），3 = JALR（JALR / C.JR / C.JALR）。
  function automatic logic [1:0] dd_br_class(input logic [31:0] inst);
    logic [1:0] q;
    logic [2:0] f3;
    begin
      q  = inst[1:0];
      f3 = inst[15:13];
      if (q == 2'b11) begin
        case (inst[6:0])
          7'b1100011:   return 2'd1;   // BRANCH
          7'b1101111:   return 2'd2;   // JAL
          7'b1100111:   return 2'd3;   // JALR
          default:      return 2'd0;
        endcase
      end
      if (q == 2'b01) begin          // RV64：C.J(101) / C.BEQZ(110) / C.BNEZ(111)
        if (f3 == 3'b101)                     return 2'd2;
        if ((f3 == 3'b110) || (f3 == 3'b111)) return 2'd1;
        return 2'd0;
      end
      if ((q == 2'b10) && (f3 == 3'b100)) begin   // C.JR / C.JALR（排除 C.MV/C.EBREAK）
        if (!inst[12])
          return ((inst[6:2] == 5'd0) && (inst[11:7] != 5'd0)) ? 2'd3 : 2'd0;
        return ((inst[6:2] != 5'd0) && (inst[11:7] != 5'd0)) ? 2'd3 : 2'd0;
      end
      return 2'd0;
    end
  endfunction

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      dd_resolved <= '0;
      dd_misp     <= '0;
      dd_redir    <= '0;
      for (int i = 0; i < DD_N; i++) begin
        dd_pc[i]       <= '0;
        dd_last_cyc[i] <= 32'd0;
      end
      dd_raw_res    <= 0; dd_uniq_res   <= 0; dd_dup_res   <= 0; dd_collision <= 0;
      dd_raw_misp   <= 0; dd_uniq_misp  <= 0; dd_dup_misp  <= 0;
      dd_raw_redir  <= 0; dd_uniq_redir <= 0; dd_dup_redir <= 0;
      dd_ret_br     <= 0; dd_ret_br_op  <= 0; dd_ret_br_misp <= 0;
      dd_kill_res   <= 0; dd_kill_misp  <= 0; dd_kill_redir <= 0;
      dd_gap1       <= 0; dd_gap2 <= 0; dd_gap4 <= 0; dd_gap8 <= 0; dd_gapN <= 0;
      dd_bcast_misp <= 0; dd_dir_bad <= 0; dd_tgt_any <= 0; dd_tgt_taken <= 0;
      dd_f3_redir   <= 0;
      dd_tgt_spurious_nt <= 0; dd_nt_br <= 0; dd_bpu_style <= 0;
      dd_misp_dir   <= 0; dd_misp_tgt_only <= 0;
      dd_br_superfluous <= 0; dd_br_missing <= 0;
      dd_ret_cond   <= 0; dd_ret_jal <= 0; dd_ret_jalr <= 0;
      for (int c = 0; c < 2; c++) begin
        for (int k = 0; k < DD_NCAT; k++) begin
          dd_cat_br[c][k]   <= 0;
          dd_cat_misp[c][k] <= 0;
        end
        dd_meta_br[c]   <= 0;
        dd_meta_misp[c] <= 0;
      end
      for (int p = 0; p < 5; p++) begin
        dd_prov_br[p] <= 0;
        dd_prov_misp[p] <= 0;
      end
      // cdprobe 复位
      for (int p = 0; p < 5; p++) begin
        cd_prov_misp[p] <= 0; cd_prov_dirbr[p] <= 0;
      end
      for (int k = 0; k < 4; k++) begin
        cd_uh_dirbr[k] <= 0; cd_uh_misp[k] <= 0;
        cd_to_dirbr[k] <= 0; cd_to_misp[k] <= 0;
        cd_nh_dirbr[k] <= 0; cd_nh_misp[k] <= 0;
      end
      cd_weak <= 0; cd_weak_t0 <= 0; cd_weak_misp <= 0; cd_weak_t0_misp <= 0;
      cd_utaken <= 0; cd_utaken_bad <= 0; cd_pred_taken_misp <= 0; cd_dirbad <= 0;
      dd_grp_cnt <= 0; dd_taken_br <= 0; dd_taken_no_f1 <= 0;
      dd_grp_cnt <= 0; dd_taken_br <= 0; dd_taken_no_f1 <= 0;
      dd_nt_br2 <= 0; dd_nt_pred_taken <= 0;
      for (int k = 0; k < 3; k++) begin
        fef_tnf1[k] <= 0; fef_tnf1_t[k] <= 0;
        for (int k = 0; k < 4; k++) fb_c[k] <= 0;
      end
      dd_f3_grp_cyc <= 0; dd_f3_novalid <= 0; dd_f3_pcmis <= 0;
      dd_f3_latown <= 0; dd_f3_fault <= 0; dd_f3_busy <= 0;
      dd_f3_redirpend <= 0; dd_f3_ok <= 0;
      dd_f1_taken_cyc <= 0;
      dd_ftq_alloc <= 0; dd_meta_upd <= 0;
    end else if (!fin_q) begin
      automatic logic [ROB_W-1:0] t;

      // (1) 退休：architectural 分母 + 释放实例状态
      //     同拍最多 6 lane：计数器必须按"每拍增量"累加（同一 always_ff 里对同一
      //     变量多次 `<= x+1` 只有最后一次生效，会漏计同拍多个 lane）。
      begin
        automatic int ret_br_d = 0, ret_op_d = 0, ret_misp_d = 0;
        automatic int sup_d = 0, mis_d = 0;
        automatic int cond_d = 0, jal_d = 0, jalr_d = 0;
        for (int l = 0; l < 6; l++) begin
          if (u_dut.u_core.ret_valid[l]) begin
            automatic logic [1:0] cls = dd_br_class(u_dut.u_core.ret_entry[l].inst);
            automatic logic op_br = (cls != 2'd0);
            t = u_dut.u_core.ret_entry[l].rob_tag;
            if (u_dut.u_core.ret_entry[l].is_branch) begin
              ret_br_d = ret_br_d + 1;
              if (dd_misp[t]) ret_misp_d = ret_misp_d + 1;
            end
            if (op_br) ret_op_d = ret_op_d + 1;
            if (cls == 2'd1) cond_d = cond_d + 1;
            if (cls == 2'd2) jal_d  = jal_d  + 1;
            if (cls == 2'd3) jalr_d = jalr_d + 1;
            if (u_dut.u_core.ret_entry[l].is_branch && !op_br) sup_d = sup_d + 1;
            if (!u_dut.u_core.ret_entry[l].is_branch && op_br) mis_d = mis_d + 1;
            dd_resolved[t] <= 1'b0;
            dd_misp[t]     <= 1'b0;
            dd_redir[t]    <= 1'b0;
          end
        end
        dd_ret_br         <= dd_ret_br + longint'(ret_br_d);
        dd_ret_br_op      <= dd_ret_br_op + longint'(ret_op_d);
        dd_ret_br_misp    <= dd_ret_br_misp + longint'(ret_misp_d);
        dd_br_superfluous <= dd_br_superfluous + longint'(sup_d);
        dd_br_missing     <= dd_br_missing + longint'(mis_d);
        dd_ret_cond       <= dd_ret_cond + longint'(cond_d);
        dd_ret_jal        <= dd_ret_jal  + longint'(jal_d);
        dd_ret_jalr       <= dd_ret_jalr + longint'(jalr_d);
      end

      // (2) 新分配（含 squash 后的 tag 复用）：清残留状态；残留者 = 被 flush 杀掉
      begin
        automatic int kres_d = 0, kmis_d = 0, krd_d = 0;
        for (int l = 0; l < 6; l++) begin
          if (u_dut.u_core.ren_valid[l]) begin
            t = u_dut.u_core.ren_uop[l].rob_tag;
            if (!dd_ret_mask[t]) begin
              if (dd_resolved[t]) kres_d = kres_d + 1;
              if (dd_misp[t])     kmis_d = kmis_d + 1;
              if (dd_redir[t])    krd_d  = krd_d + 1;
            end
            dd_resolved[t] <= 1'b0;
            dd_misp[t]     <= 1'b0;
            dd_redir[t]    <= 1'b0;
          end
        end
        dd_kill_res   <= dd_kill_res   + longint'(kres_d);
        dd_kill_misp  <= dd_kill_misp  + longint'(kmis_d);
        dd_kill_redir <= dd_kill_redir + longint'(krd_d);
      end

      // (3) E1 分支解析：raw（每拍/每 lane）vs uniq（每实例至多一次）
      //     同时按 BPU 的口径把"预测不一致"拆成方向/目标两项。
      for (int l = 0; l < 2; l++) begin
        if (u_dut.u_core.ebr_valid[l]) begin
          automatic logic dir_bad = (u_dut.u_core.ebr_pred_taken[l] !=
                                     u_dut.u_core.exec_br_taken[l]);
          automatic logic tgt_bad = (u_dut.u_core.ebr_pred_target[l] !=
                                     u_dut.u_core.exec_br_target[l]);
          t = u_dut.u_core.ebr_rob[l];
          dd_raw_res <= dd_raw_res + 1;
          if (dir_bad) dd_dir_bad <= dd_dir_bad + 1;
          if (tgt_bad) dd_tgt_any <= dd_tgt_any + 1;
          if (u_dut.u_core.exec_br_taken[l] && tgt_bad) dd_tgt_taken <= dd_tgt_taken + 1;
          if (dir_bad || tgt_bad) dd_bpu_style <= dd_bpu_style + 1;
          if (!u_dut.u_core.exec_br_taken[l]) begin
            dd_nt_br <= dd_nt_br + 1;
            if (tgt_bad) dd_tgt_spurious_nt <= dd_tgt_spurious_nt + 1;
          end
          if (dd_resolved[t]) begin
            dd_dup_res <= dd_dup_res + 1;
            if (dd_pc[t] != u_dut.u_core.ebr_pc[l]) dd_collision <= dd_collision + 1;
          end else begin
            dd_uniq_res   <= dd_uniq_res + 1;
            dd_resolved[t] <= 1'b1;
            dd_pc[t]       <= u_dut.u_core.ebr_pc[l];
          end
          if (u_dut.u_core.exec_br_misp[l]) begin
            dd_raw_misp <= dd_raw_misp + 1;
            if (dir_bad)            dd_misp_dir      <= dd_misp_dir + 1;
            else if (tgt_bad)       dd_misp_tgt_only <= dd_misp_tgt_only + 1;
            if (dd_misp[t]) begin
              dd_dup_misp <= dd_dup_misp + 1;
            end else begin
              dd_uniq_misp <= dd_uniq_misp + 1;
              dd_misp[t]   <= 1'b1;
            end
          end

          // ---- Task-1 分类（每个解析样本一条；port 只有一个分支 lane，故
          //      每拍至多一次自增，不会覆盖）--------------------------------
          begin
            automatic int cw = ((cycle_q < DD_COLD_CYC) &&
                                (dd_grp_cnt < DD_COLD_GRP)) ? 0 : 1;
            automatic logic [1:0] cls = dd_br_class(u_dut.u_core.issue_uop[3].inst);
            automatic logic is_cond = (cls == 2'd1);
            automatic logic is_jal  = (cls == 2'd2);
            automatic logic is_jalr = (cls == 2'd3);
            automatic logic is_ret  = u_dut.u_core.issue_uop[3].is_ret;
            automatic logic mvalid  = u_dut.u_core.bpu_e1_meta[0].valid;
            automatic logic [2:0] prov = u_dut.u_core.bpu_e1_meta[0].provider;
            automatic logic [2:0] cat;
            automatic logic       misp;
            cat  = 3'd0;
            misp = 1'b0;
            if (is_cond && dir_bad)                            begin cat = 3'd0; misp = 1'b1; end
            else if (is_cond && u_dut.u_core.exec_br_taken[l] && tgt_bad)
                                                               begin cat = 3'd1; misp = 1'b1; end
            else if (is_jal && tgt_bad)                        begin cat = 3'd2; misp = 1'b1; end
            else if (is_jalr && !is_ret && tgt_bad)            begin cat = 3'd3; misp = 1'b1; end
            else if (is_jalr && is_ret && tgt_bad)             begin cat = 3'd4; misp = 1'b1; end
            dd_cat_br[cw][cat] <= dd_cat_br[cw][cat] + longint'(1);
            if (misp) dd_cat_misp[cw][cat] <= dd_cat_misp[cw][cat] + longint'(1);
            dd_meta_br[mvalid ? 1 : 0] <= dd_meta_br[mvalid ? 1 : 0] + longint'(1);
            if (u_dut.u_core.exec_br_misp[l] && !dd_misp[t])
              dd_meta_misp[mvalid ? 1 : 0] <= dd_meta_misp[mvalid ? 1 : 0] + longint'(1);
            if (mvalid) begin
              dd_prov_br[prov] <= dd_prov_br[prov] + longint'(1);
              if (misp) dd_prov_misp[prov] <= dd_prov_misp[prov] + longint'(1);
            end
            if (u_dut.u_core.exec_br_taken[l]) begin
              dd_taken_br <= dd_taken_br + 1;
              if (!u_dut.u_core.ebr_pred_taken[l]) dd_taken_no_f1 <= dd_taken_no_f1 + 1;
            end else begin
              dd_nt_br2 <= dd_nt_br2 + 1;
              if (u_dut.u_core.ebr_pred_taken[l]) dd_nt_pred_taken <= dd_nt_pred_taken + 1;
            end
            // +fef：taken_without_f1_pred 按快照投递路径分解
            //   口径与 dd_taken_no_f1 完全同源：E1 分支端口（lane0 = issue lane3），
            //   exec_br_taken[0] && !ebr_pred_taken[0]。按 bpu_e1_meta[0] 路径分三支。
            if (l == 0 && u_dut.u_core.exec_br_taken[0] &&
                !u_dut.u_core.ebr_pred_taken[0]) begin
              automatic logic [1:0] fefk;
              if (!mvalid)    fefk = 2'd0;   // 无快照（redirect 首组/未回填）
              else if (u_dut.u_core.bpu_e1_meta[0].pred_taken)
                              fefk = 2'd1;   // uBTB 命中取走（meta 说 taken）
              else            fefk = 2'd2;   // TAGE-only：F1 未预测/未投递
              fef_tnf1[fefk]   <= fef_tnf1[fefk] + 1;
              fef_tnf1_t[fefk] <= fef_tnf1_t[fefk] + 1;
            end
            // +fef:BPU_V2_F1_FB 命中率分解（口径同上：E1 lane0 分支解析）
            //   fbc[0] = 解析 taken 且 pred_taken=0（F1 无候选；含 fallback 命中未救回）
            //   fbc[1] = 解析 not-taken 且 pred_taken=1（pred taken 但实测未取）
            //   两者都按 bpu_e1_meta[0].pred_taken（F1 原路）与 fallback 候选区分：
            //   fb_hit = meta.pred_taken 为 1（F1 原路已 taken）；fb_miss = 0 时无候选。
            if (u_dut.u_core.exec_br_taken[0] &&
                !u_dut.u_core.ebr_pred_taken[0]) begin
              if (u_dut.u_core.bpu_e1_meta[0].pred_taken)
                fb_c[0] <= fb_c[0] + 1;   // F1 原路 taken 却没带 pred_taken（罕见）
              else
                fb_c[1] <= fb_c[1] + 1;   // 纯无候选（fef 池本身）
            end
            if (!u_dut.u_core.exec_br_taken[0] &&
                u_dut.u_core.ebr_pred_taken[0]) begin
              if (u_dut.u_core.bpu_e1_meta[0].pred_taken)
                fb_c[2] <= fb_c[2] + 1;   // F1 原路 taken 却实测 not-taken
              else
                fb_c[3] <= fb_c[3] + 1;   // fallback 预测 taken 却实测 not-taken（误报）
            end
            // ---- +cdprobe:cond_dir 投递/供给分解(每解析样本一条)-------------
            if (is_cond) begin
              automatic logic pt  = u_dut.u_core.bpu_e1_meta[0].pred_taken;
              automatic logic mg  = u_dut.u_core.bpu_e1_meta[0].valid;
              automatic logic [1:0] cdpath;
              automatic logic [1:0] cdk;
              if (mg && pt)  cdpath = 2'd0;   // uBTB-hit taken
              else if (mg)   cdpath = 2'd1;   // TAGE-only
              else           cdpath = 2'd2;   // 未命中
              if (dir_bad && !tgt_bad)      cdk = 2'd0;  // 仅方向错
              else if (dir_bad && tgt_bad)  cdk = 2'd1;  // 方向+目标均错
              else if (!dir_bad && tgt_bad) cdk = 2'd2;  // 仅目标错
              else                           cdk = 2'd3;  // 都对(cond 解析样本)
              if (mvalid) begin
                cd_prov_dirbr[prov] <= cd_prov_dirbr[prov] + longint'(1);
                if (dir_bad) cd_prov_misp[prov] <= cd_prov_misp[prov] + longint'(1);
              end
              if (cdpath == 2'd0) begin
                cd_uh_dirbr[cdk] <= cd_uh_dirbr[cdk] + longint'(1);
                if (dir_bad) cd_uh_misp[cdk] <= cd_uh_misp[cdk] + longint'(1);
              end else if (cdpath == 2'd1) begin
                cd_to_dirbr[cdk] <= cd_to_dirbr[cdk] + longint'(1);
                if (dir_bad) cd_to_misp[cdk] <= cd_to_misp[cdk] + longint'(1);
              end else begin
                cd_nh_dirbr[cdk] <= cd_nh_dirbr[cdk] + longint'(1);
                if (dir_bad) cd_nh_misp[cdk] <= cd_nh_misp[cdk] + longint'(1);
              end
              if (pt && (dir_bad || tgt_bad)) cd_utaken <= cd_utaken + 1;
              if (pt && dir_bad) cd_utaken_bad <= cd_utaken_bad + 1;
              if (pt && (dir_bad || tgt_bad)) cd_pred_taken_misp <= cd_pred_taken_misp + 1;
              if (dir_bad) cd_dirbad <= cd_dirbad + 1;
              // 弱 provider 场景：prov!=0 && !prov_u && (prov_ctr==3||prov_ctr==4)
              begin
                automatic logic [2:0] wprov = u_dut.u_core.bpu_e1_meta[0].provider;
                automatic logic       wprov_u = u_dut.u_core.bpu_e1_meta[0].prov_u;
                automatic logic [2:0] wprov_ctr = u_dut.u_core.bpu_e1_meta[0].prov_ctr;
                automatic logic [1:0] wt0 = u_dut.u_core.bpu_e1_meta[0].t0_ctr;
                automatic logic       wt0_taken = (wt0 >= 2'd2);
                if (is_cond && mvalid && (wprov != 3'd0) && !wprov_u &&
                    ((wprov_ctr == 3'd3) || (wprov_ctr == 3'd4))) begin
                  cd_weak <= cd_weak + 1;
                  if (wt0_taken) cd_weak_t0 <= cd_weak_t0 + 1;
                  if (dir_bad) cd_weak_misp <= cd_weak_misp + 1;
                  if (wt0_taken && dir_bad) cd_weak_t0_misp <= cd_weak_t0_misp + 1;
                end
              end
            end
          end
        end
      end

      // (5) flush_ctrl 真正播出（未被更高优先源丢弃）的 E1 mispredict 次数
      if (u_dut.u_core.fc_ren_br_mispredict) dd_bcast_misp <= dd_bcast_misp + 1;
      // (6) F3 精预测改道（前端 FTQ 局部作废；**不经过 E1，所以 0x36 不计**）
      if (u_dut.u_core.fe_f3_redirect) dd_f3_redir <= dd_f3_redir + 1;

      // (4) redirect 事件（PMU 0x36 同源信号）：raw vs 按实例去重
      if (u_dut.u_core.exec_redirect_valid) begin
        t = u_dut.u_core.exec_redirect_rob;
        dd_raw_redir <= dd_raw_redir + 1;
        if (dd_redir[t]) begin
          automatic int unsigned gap = cycle_q[31:0] - dd_last_cyc[t];
          dd_dup_redir <= dd_dup_redir + 1;
          if (gap <= 1)       dd_gap1 <= dd_gap1 + 1;
          else if (gap <= 3)  dd_gap2 <= dd_gap2 + 1;
          else if (gap <= 7)  dd_gap4 <= dd_gap4 + 1;
          else if (gap <= 15) dd_gap8 <= dd_gap8 + 1;
          else                dd_gapN <= dd_gapN + 1;
        end else begin
          dd_uniq_redir <= dd_uniq_redir + 1;
          dd_redir[t]   <= 1'b1;
        end
        dd_last_cyc[t] <= cycle_q[31:0];
      end

      // (7) FTQ 组号（冷启动口径）
      if (u_dut.u_core.ftq_alloc_fire) dd_grp_cnt <= dd_grp_cnt + 1;

      // (7b) 结构覆盖
      if (u_dut.u_core.fe_f1_valid && (|u_dut.u_core.bpu_f1_taken))
        dd_f1_taken_cyc <= dd_f1_taken_cyc + 1;
      if (u_dut.u_core.ftq_alloc_fire) dd_ftq_alloc <= dd_ftq_alloc + 1;
      if (u_dut.u_core.ftq_meta_upd_valid) dd_meta_upd <= dd_meta_upd + 1;

      // (8d) I-182：目标类误预测的**按类冲销宽度**（只读）
      //   每类：事件数、被冲 uop 合计（= 更年轻于 flush 点的 ROB 项数）
      if (u_dut.u_core.exec_redirect_valid) begin
        automatic logic [7:0] hd = u_dut.u_core.u_rename_top.u_rob.head_q[7:0];
        automatic logic [7:0] tl = u_dut.u_core.u_rename_top.u_rob.tail_q[7:0];
        automatic logic [7:0] ft = u_dut.u_core.exec_redirect_rob;
        automatic int         n  = int'(8'(tl - ft)) - 1;
        automatic logic       is_ret = u_dut.u_core.issue_uop[3].is_ret;
        automatic logic [1:0] cls = dd_br_class(u_dut.u_core.issue_uop[3].inst);
        if (n < 0) n = 0;
        if (is_ret) begin
          dd_tgt_ret_n  <= dd_tgt_ret_n + 1;
          dd_tgt_ret_u  <= dd_tgt_ret_u + longint'(n);
        end else if (cls == 2'd2) begin
          dd_tgt_jal_n  <= dd_tgt_jal_n + 1;
          dd_tgt_jal_u  <= dd_tgt_jal_u + longint'(n);
        end else if (cls == 2'd3) begin
          dd_tgt_jalr_n <= dd_tgt_jalr_n + 1;
          dd_tgt_jalr_u <= dd_tgt_jalr_u + longint'(n);
        end else begin
          dd_tgt_cond_n <= dd_tgt_cond_n + 1;
          dd_tgt_cond_u <= dd_tgt_cond_u + longint'(n);
        end
      end
      // (8e) I-183：cond 目标/方向二分
      //   A = F1 预测 taken（uBTB/FTB 命中）但目标错；B = F1 预测 not-taken（无命中）
      if (u_dut.u_core.exec_redirect_valid) begin
        automatic logic [7:0] tl2 = u_dut.u_core.u_rename_top.u_rob.tail_q[7:0];
        automatic logic [7:0] ft2 = u_dut.u_core.exec_redirect_rob;
        automatic int         n2  = int'(8'(tl2 - ft2)) - 1;
        automatic logic [1:0] c2  = dd_br_class(u_dut.u_core.issue_uop[3].inst);
        automatic logic       pt  = u_dut.u_core.bpu_e1_meta[0].pred_taken;
        if (n2 < 0) n2 = 0;
        if (c2 == 2'd1) begin          // 条件分支
          if (pt) begin
            dd_ca_n <= dd_ca_n + 1; dd_ca_u <= dd_ca_u + longint'(n2);
          end else begin
            dd_cb_n <= dd_cb_n + 1; dd_cb_u <= dd_cb_u + longint'(n2);
          end
        end
      end
      // (8f) I-184：A 类（pred_taken 但目标错）再分解：A1 stale / A2 cold
      //   shadow「曾被训练过」位图：key = pc[15:6]（core 代码空间 ~18 KB ⇒ 1024 桶足够）
      //   uBTB 训练写（ubtb_wr_vld）置位；A 类 redirect 当拍读旧值：
      //     旧值=1 ⇒ A1（表里曾有此块 ⇒ 目标陈旧）；旧值=0 ⇒ A2（从未训练/被覆盖）
      for (int s2 = 0; s2 < 2; s2++)
        if (u_dut.u_core.u_bpu_top.ubtb_wr_vld[s2])
          dd_ubtb_seen[qy_blk16(u_dut.u_core.u_bpu_top.train_pc[s2])] <= 1'b1;
      if (u_dut.u_core.exec_redirect_valid) begin
        automatic logic [1:0] c3 = dd_br_class(u_dut.u_core.issue_uop[3].inst);
        automatic logic       pt3 = u_dut.u_core.bpu_e1_meta[0].pred_taken;
        automatic logic [7:0] k3  = qy_blk16(u_dut.u_core.issue_uop[3].pc);
        automatic logic [7:0] tl3 = u_dut.u_core.u_rename_top.u_rob.tail_q[7:0];
        automatic int         n3  = int'(8'(tl3 - u_dut.u_core.exec_redirect_rob)) - 1;
        if (n3 < 0) n3 = 0;
        if ((c3 == 2'd1) && pt3) begin
          if (dd_ubtb_seen[k3]) begin
            dd_a1_n <= dd_a1_n + 1; dd_a1_u <= dd_a1_u + longint'(n3);
          end else begin
            dd_a2_n <= dd_a2_n + 1; dd_a2_u <= dd_a2_u + longint'(n3);
          end
          dd_ubtb_seen[k3] <= 1'b1;
        end
      end
      // (8g) I-185：A 事件按"同块第 N 条 taken 分支"分类（2-slot 可行性）
      //   shadow 模型（键 = pc[15:6]）：
      //     st_off  = uBTB 训练时记录的 off（= 表项登记的那条分支）
      //     toff_bits = 该块**动态 actually-taken** 过的 off 集合（8 bit）
      //   A 事件当拍：actual_off = pc[3:1]
      //     other = (st_off != actual_off) ⇒ 表项登记的不是当前这条
      //     2-slot 可救 = other 且（该块 distinct taken off ≤ 2）
      //     3rd+       = other 且 distinct ≥ 3
      //     同 off 目标错 = !other（静态目标不该变，属写路径/陈旧写）
      for (int s3 = 0; s3 < 2; s3++)
        if (u_dut.u_core.u_bpu_top.ubtb_wr_vld[s3]) begin
          dd_st_off [qy_blk16(u_dut.u_core.u_bpu_top.train_pc[s3])]
              <= u_dut.u_core.u_bpu_top.train_pc[s3][3:1];
        end
      if (u_dut.u_core.exec_redirect_valid) begin
        automatic logic [1:0]  c4   = dd_br_class(u_dut.u_core.issue_uop[3].inst);
        automatic logic        pt4  = u_dut.u_core.bpu_e1_meta[0].pred_taken;
        automatic logic [7:0]  k4   = qy_blk16(u_dut.u_core.issue_uop[3].pc);
        automatic logic [2:0]  ao   = u_dut.u_core.issue_uop[3].pc[3:1];
        automatic logic [7:0]  prior= dd_toff_bits[k4];
        automatic logic [7:0]  after= prior | (8'b1 << ao);
        automatic int          nd   = $countones(after);
        automatic logic [7:0]  tl4  = u_dut.u_core.u_rename_top.u_rob.tail_q[7:0];
        automatic int          n4   = int'(8'(tl4 - u_dut.u_core.exec_redirect_rob)) - 1;
        if (n4 < 0) n4 = 0;
        if ((c4 == 2'd1) && pt4) begin
          if (dd_st_off[k4] != ao) begin
            if (nd <= 2) begin
              dd_s2_n <= dd_s2_n + 1; dd_s2_u <= dd_s2_u + longint'(n4);
            end else begin
              dd_s3_n <= dd_s3_n + 1; dd_s3_u <= dd_s3_u + longint'(n4);
            end
          end else begin
            dd_same_n <= dd_same_n + 1; dd_same_u <= dd_same_u + longint'(n4);
          end
        end
        // 无论是否 A 事件，都把"本拍 actual taken"记进该块的 taken-off 集合
        if ((c4 != 2'd0) && u_dut.u_core.exec_br_taken[0])
          dd_toff_bits[k4] <= after;
      end
      // (8c) uBTB 软删/训练抖动计数（taken_without_f1_pred 归因用；只读）
      if (u_dut.u_core.u_bpu_top.ubtb_del_vld_q[0]) dd_ubtb_del <= dd_ubtb_del + 1;
      for (int b = 0; b < 4; b++)
        if (u_dut.u_core.u_bpu_top.ubtb_del_vld_q[b] && u_dut.u_core.u_bpu_top.ubtb_del_soft_q[b])
          dd_ubtb_softdel <= dd_ubtb_softdel + 1;
      if (u_dut.u_core.u_bpu_top.ubtb_wr_vld != 0) dd_ubtb_wr <= dd_ubtb_wr + 1;
      // (8b) redirpend 持续期分布（I-181 度量：pend→ack 拍数；只读，不改 RTL）
      if (u_dut.u_core.u_fetch_top.u_fetch_pipe.f3_redir_pend_q) begin
        dd_pend_cyc <= dd_pend_cyc + 1;
        dd_pend_run <= dd_pend_run + 1;
      end else if (dd_pend_run != 0) begin
        dd_pend_epi <= dd_pend_epi + 1;
        dd_pend_sum <= dd_pend_sum + dd_pend_run;
        if (dd_pend_run == 1) dd_pend_h[0] <= dd_pend_h[0] + 1;
        else if (dd_pend_run == 2) dd_pend_h[1] <= dd_pend_h[1] + 1;
        else if (dd_pend_run <= 4) dd_pend_h[2] <= dd_pend_h[2] + 1;
        else if (dd_pend_run <= 8) dd_pend_h[3] <= dd_pend_h[3] + 1;
        else dd_pend_h[4] <= dd_pend_h[4] + 1;
        dd_pend_run <= 0;
      end
      // (8) I-25 快照回填对齐原因分解（fetch_pipe 内部信号，只读）
      if (u_dut.u_core.u_fetch_top.u_fetch_pipe.f3_valid_q) begin
        dd_f3_grp_cyc <= dd_f3_grp_cyc + 1;
        if (!u_dut.u_core.u_fetch_top.u_fetch_pipe.f3_pred_valid_i)
          dd_f3_novalid <= dd_f3_novalid + 1;
        else if (u_dut.u_core.u_fetch_top.u_fetch_pipe.f3_pred_pc_i[VA_W-1:6] !=
                 u_dut.u_core.u_fetch_top.u_fetch_pipe.f3_pc_q[VA_W-1:6]) begin
          dd_f3_pcmis <= dd_f3_pcmis + 1;
          if (u_dut.u_core.u_fetch_top.u_fetch_pipe.f3_snap_vld_q)
            dd_f3_pcmis_own <= dd_f3_pcmis_own + 1;
          else begin
            dd_f3_pcmis_loss <= dd_f3_pcmis_loss + 1;
            if (u_dut.u_core.u_fetch_top.u_fetch_pipe.f3_pred_pc_i[VA_W-1:6] ==
                (u_dut.u_core.u_fetch_top.u_fetch_pipe.f3_pc_q[VA_W-1:6] + 1'b1))
              dd_f3_pcmis_next <= dd_f3_pcmis_next + 1;
          end
        end
        else if (u_dut.u_core.u_fetch_top.u_fetch_pipe.f3_lat_own)
          dd_f3_latown <= dd_f3_latown + 1;
        else if (u_dut.u_core.u_fetch_top.u_fetch_pipe.f3_fault_q)
          dd_f3_fault <= dd_f3_fault + 1;
        else if (u_dut.u_core.u_fetch_top.u_fetch_pipe.f3_busy_i)
          dd_f3_busy <= dd_f3_busy + 1;
        else if (u_dut.u_core.u_fetch_top.u_fetch_pipe.f3_redir_pend_q)
          dd_f3_redirpend <= dd_f3_redirpend + 1;
        else if (u_dut.u_core.u_fetch_top.u_fetch_pipe.f3_align)
          dd_f3_ok <= dd_f3_ok + 1;
      end
    end
  end
`endif

  // ===========================================================================
  // +l2watch=PA（SIM-only）：把一条 64 B 行在 L1D↔L2 的写回/受理/合并写打全
  //   用途：脏 victim 写回"数据对了但 L2 里没有"这类静默丢写，LSU trace 只有
  //   地址没有写数据；这里补上 beat 数据与 L2 侧的实际受理/合并写。
  // ===========================================================================
  longint unsigned l2w_pa;
  bit              l2w_en;
  initial l2w_en = $value$plusargs("l2watch=%h", l2w_pa);
  always_ff @(posedge clk) begin
    if (l2w_en && rst_n) begin : l2w_blk
      automatic longint unsigned lo = l2w_pa & ~64'h3F;
      automatic longint unsigned hi = lo + 64;
      automatic longint unsigned ra = longint'(u_dut.u_core.u_lsu.u_l1d.l2_req_pa_o);
      automatic longint unsigned wa = longint'(u_dut.u_core.u_lsu.u_l1d.l2_wr_pa_o);
      automatic longint unsigned aa = longint'(u_dut.u_core.u_l2_top.u_l2.l1d_req_addr_i);
      if (u_dut.u_core.u_lsu.u_l1d.l2_req_valid_o && ra >= lo && ra < hi)
        $display("[l2w] cycle=%0d L1D_REQ pa=%016x rdy=%0b id=%0d",
                 cycle_q, u_dut.u_core.u_lsu.u_l1d.l2_req_pa_o,
                 u_dut.u_core.u_lsu.u_l1d.l2_req_ready_i,
                 u_dut.u_core.u_lsu.u_l1d.l2_req_id_o);
      if (u_dut.u_core.u_lsu.u_l1d.l2_wr_valid_o && wa >= lo && wa < hi)
        $display("[l2w] cycle=%0d WB_PA=%016x rdy=%0b data=%032x",
                 cycle_q, u_dut.u_core.u_lsu.u_l1d.l2_wr_pa_o,
                 u_dut.u_core.u_lsu.u_l1d.l2_wr_ready_i,
                 u_dut.u_core.u_lsu.u_l1d.l2_wr_data_o);
      if (u_dut.u_core.u_l2_top.u_l2.l1d_req_valid_i &&
          u_dut.u_core.u_l2_top.u_l2.l1d_req_ready_o && aa >= lo && aa < hi)
        $display("[l2w] cycle=%0d L2_ACC addr=%016x op=%0d id=%0d strb=%08x wdata=%032x",
                 cycle_q, u_dut.u_core.u_l2_top.u_l2.l1d_req_addr_i,
                 u_dut.u_core.u_l2_top.u_l2.l1d_req_op_i,
                 u_dut.u_core.u_l2_top.u_l2.l1d_req_id_i,
                 u_dut.u_core.u_l2_top.u_l2.l1d_req_wstrb_i,
                 u_dut.u_core.u_l2_top.u_l2.l1d_req_wdata_i);
      // L2 侧：写请求的 tag 比较 / 行读发起 / 行读数据（定位"合并写读到错行"）
      for (int b = 0; b < 2; b++) begin
        automatic longint unsigned ca = longint'(u_dut.u_core.u_l2_top.u_l2.c_addr[b]);
        if (u_dut.u_core.u_l2_top.u_l2.dec_rd_issue[b] &&
            u_dut.u_core.u_l2_top.u_l2.dec_is_wr[b] && ca >= lo && ca < hi)
          $display("[l2w] cycle=%0d RDISS b=%0d addr=%016x cmp_way=%0d c_way=%0d rd_set=%0d rd_way=%0d",
                   cycle_q, b, ca,
                   u_dut.u_core.u_l2_top.u_l2.cmp_way[b],
                   u_dut.u_core.u_l2_top.u_l2.c_way[b],
                   u_dut.u_core.u_l2_top.u_l2.dat_rd_set[b],
                   u_dut.u_core.u_l2_top.u_l2.dat_rd_way[b]);
        if (u_dut.u_core.u_l2_top.u_l2.dat_rd_en[b] &&
            (longint'(u_dut.u_core.u_l2_top.u_l2.dat_rd_set[b]) ==
             longint'((l2w_pa >> 7) & 63'h1FF)))
          $display("[l2w] cycle=%0d RDEN b=%0d set=%0d way=%0d",
                   cycle_q, b,
                   u_dut.u_core.u_l2_top.u_l2.dat_rd_set[b],
                   u_dut.u_core.u_l2_top.u_l2.dat_rd_way[b]);
        if (u_dut.u_core.u_l2_top.u_l2.dec_is_wr[b] && ca >= lo && ca < hi)
          $display("[l2w] cycle=%0d CMP b=%0d addr=%016x hit=%0d way=%0d wr_haz=%0d",
                   cycle_q, b, ca,
                   u_dut.u_core.u_l2_top.u_l2.cmp_hit[b],
                   u_dut.u_core.u_l2_top.u_l2.cmp_way[b],
                   u_dut.u_core.u_l2_top.u_l2.wr_hazard[b]);
        if (u_dut.u_core.u_l2_top.u_l2.merge_wr_gnt[b] && ca >= lo && ca < hi)
          $display("[l2w] cycle=%0d L2_MWR bank=%0d addr=%016x strb=%016x data=%0128x",
                   cycle_q, b, ca,
                   u_dut.u_core.u_l2_top.u_l2.dat_wr_strb[b],
                   u_dut.u_core.u_l2_top.u_l2.dat_wr_data[b]);
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 主流程：初始化 → 预装镜像 → 放复位 → 等结束 → 出报告
  // ---------------------------------------------------------------------------
  initial begin
    trace_path   = "";
    dump_path    = "";
    trace_fd     = 0;
    tohost_addr  = 64'h0;
    mem_latency  = 16'd1;
    max_cycles_q = 20_000_000;
    wd_off       = $test$plusargs("no_wd");
    void'($value$plusargs("stall_win=%d", stall_win));
    void'($value$plusargs("hb_period=%d", hb_period));
    void'($value$plusargs("oob_keep=%d", oob_keep));
    pre_we       = 1'b0;
    pre_addr     = 64'd0;
    pre_data     = 64'd0;
    peek_idx     = 32'd0;
    boot_pc      = 64'h8000_0000;

    tb_core_init();
    if (tb_core_init_status() != 0)
      $fatal(1, "[tb] 初始化失败: %s", tb_core_init_error());

    boot_pc      = tb_core_entry();
    tohost_addr  = tb_core_tohost_addr();
    lat          = tb_core_mem_latency();
    mem_latency  = lat[15:0];
    max_cycles_q = tb_core_max_cycles();
    img_base_q   = tb_core_image_base();
    img_words_q  = tb_core_image_words();

    if (!$value$plusargs("trace=%s", trace_path)) trace_path = "";
    if (!$value$plusargs("dump=%s", dump_path))   dump_path  = "";
    if (!$value$plusargs("gold=%s", gold_path))   gold_path  = "";
    gold_en = (gold_path != "");
    gold_i  = 0;
    gold_skip_v0 = $value$plusargs("gold_skip0=%h", gold_skip_pc0);
    gold_skip_v1 = $value$plusargs("gold_skip1=%h", gold_skip_pc1);
    gold_skip_v2 = $value$plusargs("gold_skip2=%h", gold_skip_pc2);
    gold_skip_v3 = $value$plusargs("gold_skip3=%h", gold_skip_pc3);
    if (gold_en) begin
      gold_n = tb_gold_open(gold_path);
      if (gold_n < 0) $fatal(1, "[tb] 无法打开 golden retire 文件: %s", gold_path);
      $display("[gold] %0d retire records <- %s", gold_n, gold_path);
    end
    if (!$value$plusargs("sgold=%s", sgold_path)) sgold_path = "";
    sgold_en = (sgold_path != "");
    sgold_i  = 0;
    sgold_skip = 0;
    if (sgold_en) begin
      sgold_n = tb_sgold_open(sgold_path);
      if (sgold_n < 0) $fatal(1, "[tb] 无法打开 store golden 文件: %s", sgold_path);
      $display("[sgold] %0d store records <- %s", sgold_n, sgold_path);
    end
    lu_en        = $test$plusargs("lu");
    ck_en        = $test$plusargs("ck");

    if (trace_path != "") begin
      trace_fd = $fopen(trace_path, "w");
      if (trace_fd == 0) $fatal(1, "[tb] 无法写 trace 文件: %s", trace_path);
    end

    // ---- 预装镜像（复位期间，每拍一个字）--------------------------------
    for (longint i = 0; i < img_words_q; i++) begin
      @(negedge clk);
      pre_we   = 1'b1;
      pre_addr = img_base_q + 8 * i;
      pre_data = tb_core_image_word(i);
    end
    @(negedge clk);
    pre_we = 1'b0;
    repeat (4) @(negedge clk);
    rst_n = 1'b1;

    // ---- 等结束 ---------------------------------------------------------
    @(posedge fin_q);
    repeat (8) @(posedge clk);
    do_report();
  end

  // ---------------------------------------------------------------------------
  // 收尾：dump（可选）→ result.json → 退出码
  // ---------------------------------------------------------------------------
  // ---- +fe3b：robempty 按"距上次重定向的拍数"分桶 + 供给原因分类（只读）----
  logic          fe3b_en;
  logic          fe3b_saw_redir;
  int unsigned   fe3b_since;
  longint unsigned fe3b_rob [6];         // 0:0-4 1:5-8 2:9-16 3:17-32 4:>32 5:无史
  longint unsigned fe3b_fl;              // fetch 空但 L1I 有未完成请求
  longint unsigned fe3b_ib;              // ibuf 非空但 rename 无 FTQ 组（ftq_ibuf_valid=0）
  longint unsigned fe3b_oth;             // 其它（真前端空转）
  longint unsigned fe3b_ibuf_nonempty, fe3b_none_reason;
  initial fe3b_en = $test$plusargs("fe3b");
  // ===========================================================================
  // SIM-only（I-184，`+i184`）：执行级重定向 → FTQ id 供给的**观测**（含接线回归护栏）
  //   覆盖"FTQ 满 + E1 误预测同拍"这一集成缺陷（单测覆盖不到 core_top 的接线）：
  //     ① 每次 E1 mispredict 广播（`fe_redirect_valid`）当拍 FTQ 必须可分配
  //        （`ftq_alloc_ready`）—— 未接线时满窗 → `f1_hold` ⇒ 立即报错；
  //     ② 若本次截断可回收 ≥1 组（`ftq_kill_cnt != 0`），目标组必须**这一拍**
  //        真的拿到 id（`ftq_alloc_fire`，id = kill_from）；
  //     ③ 该 id 的 uop 必须在 40 拍内被派发（目标组正常推进，不是拿了 id 却饿死）。
  //   任一违例：打印 `[i184] ERROR ...` 并让用例 FAIL（`fin_reason` 置 "i184"）。
  //   纯观测：只读层次信号，不驱动 DUT。
  // ===========================================================================
  logic i184_en;
  int   i184_redir, i184_noid, i184_miss, i184_full, i184_nodisp;
  logic [2:0] i184_tgt;
  logic i184_pend;
  int   i184_wait;
  initial begin
    i184_en = 1'b0; i184_redir = 0; i184_noid = 0; i184_miss = 0; i184_full = 0; i184_nodisp = 0;
    i184_pend = 1'b0; i184_wait = 0; i184_tgt = '0;
  end
  always @(posedge clk) begin
    if (rst_n && i184_en) begin
      if (u_dut.u_core.fe_redirect_valid) begin
        i184_redir <= i184_redir + 1;
        // 满窗但 FTQ 未 ready（= `f1_hold` 的来源）：正常背压下也会出现，只统计。
        if ((u_dut.u_core.ftq_count == 4'd8) && !u_dut.u_core.ftq_alloc_ready)
          i184_full <= i184_full + 1;
        if (!u_dut.u_core.ftq_alloc_ready)
          i184_noid <= i184_noid + 1;
        if (u_dut.u_core.fe_f1_valid && (u_dut.u_core.ftq_kill_cnt != 4'd0) &&
            !u_dut.u_core.ftq_alloc_fire) begin
          i184_miss <= i184_miss + 1;
          $display("[i184] ERROR t=%0t: %0d reclaimable groups but the target got no id",
                   $time, u_dut.u_core.ftq_kill_cnt);
        end
        if (u_dut.u_core.ftq_alloc_fire) begin
          i184_pend <= 1'b1;
          i184_tgt  <= u_dut.u_core.ftq_alloc_id;
          i184_wait <= 0;
        end
      end
      if (i184_pend) begin
        for (int l = 0; l < 6; l++)
          if (u_dut.u_core.u_rename_top.disp_fire[l] &&
              (u_dut.u_core.u_rename_top.iq_uop[l].ftq_id == i184_tgt))
            i184_pend <= 1'b0;
        // 目标组已离开窗口（被归还/作废，例如它自己又被后面的重定向判死）⇒ 不再要求它派发，
        // 否则会把"合法地被 squashed"误判成"拿了 id 却饿死"。
        if (u_dut.u_core.ftq_flush_all ||
            !(4'((i184_tgt - u_dut.u_core.ftq_oldest_id) & 3'h7) < u_dut.u_core.ftq_count) ||
            (u_dut.u_core.ftq_redir_valid &&
             (4'((i184_tgt - u_dut.u_core.ftq_redir_id) & 3'h7) <
              u_dut.u_core.ftq_kill_cnt)))
          i184_pend <= 1'b0;
        i184_wait <= i184_wait + 1;
        if (i184_wait >= 40) begin
          // 只统计不否决：目标组可能合法地不派发（它在窗口内但组内无 uop，或随后
          // 被归还/作废）。硬判据是 ①"作废了组就必须有 id"（见上）。
          i184_pend <= 1'b0;
          i184_nodisp <= i184_nodisp + 1;
        end
      end
    end
  end

`ifdef QY_REAL_DUT
  // =========================================================================
  // [loopcov] B′（redirect → loopbuf 供数）命中率探针（`+loopcov`，只观测）
  //
  // 口径（reports/experiment/fe-refill-B-feasibility.md §3）
  //   每个 `u_dut.u_core.fe_redirect_valid` 拍（= flush_ctrl 的 SRC_MISP 广播拍，
  //   与 `u_perfmon.redirect_misp_i` 同源），取 `fe_redirect_pc` 的 64 B 行号，
  //   与**该拍 loopbuf 体内**的 uop 行集合比对：
  //     pc_hit    目标指令本身在体内（bundle 的最必要条件）
  //     full_hit  整行都被体覆盖：[lstart, lstart+64) ⊆ [体首, 体末)
  //     tail_hit  从目标 pc 到行末的 uop 都在体内（= F2 该组真正需要的那段）
  //     partial   pc_hit && !full_hit（"半命中"：只有部分 uop 在体里）
  //   分型与 perfmon 同口径（E1 类别寄存一拍后与广播对齐）：
  //     cond(0) / jal(1) / ret(3) / other（jalr=2 或无 E1 类别）
  //
  // 为什么是"影子填充"：现网 `csr_mhint[0]=0` ⇒ `loopbuf.lpe_en_i=0` ⇒ `always_ff`
  //   的 `!lpe_en_i` 分支每拍清空体 ⇒ 体永不被写。B′ 的前提是**填充打开、稳态
  //   loop 命中不动**，所以 TB 复制一份"只填不命中"的 loopbuf：
  //     - `openpif_loop_fill_pipe`（与 fetch_top 同 STG、同输入）产出 fill 束；
  //     - 下面的寄存器逐条复制 `openpif_loopbuf` 的 fill/arm/失效/jump-disarm 语义
  //       （armed/overflow 反馈给影子 fill pipe），于是体内容 == 若 `lpe_en_i` 恒 1
  //       时该拍的体内容。
  //   影子只**读** DUT 信号、不驱动任何 DUT 端口 ⇒ 不改变 cycles/retired/crc。
  //
  // @agent-caution 影子跑在 LPE=0 那条执行流上（i10 现状）。B′ 只接管重定向拍，
  //   稳态取指仍是这条流 ⇒ 影子口径与 B′ 部署态一致。若把 LPE 稳态命中也打开，
  //   D1 流会变，h 必须重测。
  // =========================================================================
  localparam int LCV_ENT = openpif_params_pkg::LOOP_BUF_UOPS;    // 128
  localparam int LCV_VAW = openpif_params_pkg::VA_W;
  localparam int LCV_CW  = openpif_params_pkg::CORE_WIDTH;
  localparam int LCV_WR  = openpif_fe_types_pkg::LOOP_WR_PORTS;

  logic                            lcv_redir_v;
  logic [LCV_VAW-1:0]              lcv_redir_pc;
  logic                            lcv_inval, lcv_jump_v;
  logic [LCV_VAW-1:0]              lcv_jump_pc;
  logic                            lcv_fill_valid;
  logic [LCV_WR-1:0][LCV_VAW-1:0]  lcv_fill_pc;
  logic [LCV_WR-1:0][1:0]          lcv_fill_len;
  logic [2:0]                      lcv_fill_cnt;
  logic                            lcv_fill_last;
  logic [LCV_VAW-1:0]              lcv_fill_base;
  logic                            lcv_fill_abort;

  // 影子体状态（= openpif_loopbuf 的 entry_valid_q/body_len_q/body_base_pc_q/…）
  logic                            lcv_armed;
  logic                            lcv_active;
  logic                            lcv_ovf;
  logic [7:0]                      lcv_ptr;
  logic [7:0]                      lcv_blen;     // 体长（1..128，直接存 128 不编码 0）
  logic [LCV_VAW-1:0]              lcv_base;
  logic [LCV_ENT-1:0]              lcv_vld;
  logic [LCV_ENT-1:0][LCV_VAW-1:0] lcv_epc;
  logic [LCV_ENT-1:0][1:0]         lcv_elen;

  logic [7:0]                      lcv_fend;
  logic                            lcv_fen, lcv_fits, lcv_arm_now;

  assign lcv_redir_v  = u_dut.u_core.fe_redirect_valid;
  assign lcv_redir_pc = u_dut.u_core.fe_redirect_pc;
  assign lcv_inval    = u_dut.u_core.u_fetch_top.loop_invalidate;
  assign lcv_jump_v   = u_dut.u_core.u_fetch_top.bpu_pred_valid_i &
                        u_dut.u_core.u_fetch_top.bpu_pred_taken_i;
  assign lcv_jump_pc  = u_dut.u_core.u_fetch_top.bpu_pred_target_i;

  assign lcv_fen     = lcv_fill_valid && !lcv_armed;
  assign lcv_fend    = lcv_ptr + {5'd0, lcv_fill_cnt};
  assign lcv_fits    = (lcv_fend <= 8'(LCV_ENT));
  assign lcv_arm_now = lcv_fen && lcv_fill_last && lcv_fits &&
                       (lcv_fend != 8'd0) && !lcv_ovf;

  openpif_loop_fill_pipe #(
      .STG    (`OPENPIF_FILL_STG),
      .MUTANT (1'b0),          // 显式给值：空位会被读成 X 型默认
      .CORE_W (LCV_CW),
      .LOOP_WR(LCV_WR)
  ) u_lcv_fill_pipe (
      .clk_i               (clk),
      .rst_n_i             (rst_n),
      .ibuf_rd_valid_i     (u_dut.u_core.u_fetch_top.ibuf_rd_valid),
      .ibuf_rd_pc_i        (u_dut.u_core.u_fetch_top.ibuf_rd_pc),
      .ibuf_rd_inst_i      (u_dut.u_core.u_fetch_top.ibuf_rd_inst),
      .ibuf_rd_len_i       (u_dut.u_core.u_fetch_top.ibuf_rd_len),
      .ibuf_rd_pred_i      (u_dut.u_core.u_fetch_top.ibuf_rd_pred),
      .ibuf_rd_ptaken_i    (u_dut.u_core.u_fetch_top.ibuf_rd_ptaken),
      .ibuf_rd_exc_valid_i (u_dut.u_core.u_fetch_top.ibuf_rd_exc_valid),
      .dec_ready_i         (u_dut.u_core.u_fetch_top.dec_ready_i),
      .dec_acc_num_i       (u_dut.u_core.u_fetch_top.dec_acc_num_i),
      .flush_all_i         (u_dut.u_core.u_fetch_top.flush_all),
      .cand_valid_i        (u_dut.u_core.u_fetch_top.fill_cand_valid_q),
      .cand_target_i       (u_dut.u_core.u_fetch_top.fill_cand_target_q),
      .loop_armed_i        (lcv_armed),
      .loop_overflow_i     (lcv_ovf),
      .fill_valid_o        (lcv_fill_valid),
      .fill_pc_o           (lcv_fill_pc),
      .fill_inst_o         (),
      .fill_len_o          (lcv_fill_len),
      .fill_next_pc_o      (),
      .fill_is_branch_o    (),
      .fill_cnt_o          (lcv_fill_cnt),
      .fill_last_o         (lcv_fill_last),
      .fill_base_o         (lcv_fill_base),
      .fill_abort_o        (lcv_fill_abort),
      .win_active_o        (),
      .win_base_o          (),
      .win_next_o          (),
      .win_len_o           (),
      .win_prev_br_o       ()
  );

  // ---- 影子体：逐条复制 openpif_loopbuf 的 always_ff（顺序也照抄）---------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      lcv_armed  <= 1'b0;
      lcv_active <= 1'b0;
      lcv_ovf    <= 1'b0;
      lcv_ptr    <= 8'd0;
      lcv_blen   <= 8'd0;
      lcv_base   <= '0;
      lcv_vld    <= '0;
      lcv_epc    <= '0;
      lcv_elen   <= '0;
    end else if (lcv_inval) begin          // fence.i / trap / sfence（!lpe_en 恒假）
      lcv_armed  <= 1'b0;
      lcv_active <= 1'b0;
      lcv_ovf    <= 1'b0;
      lcv_ptr    <= 8'd0;
      lcv_blen   <= 8'd0;
      lcv_vld    <= '0;
    end else begin
      // 半填丢弃 / 未武装时的重定向：整个填充状态归零（不 arm）
      if ((lcv_fill_abort && !lcv_armed) || (lcv_redir_v && !lcv_armed)) begin
        lcv_active <= 1'b0;
        lcv_ptr    <= 8'd0;
        lcv_ovf    <= 1'b0;
        lcv_vld    <= '0;
      end else begin
        // 新一轮填充：清空 valid、写指针归零
        if (lcv_fen && !lcv_active) begin
          lcv_active <= 1'b1;
          lcv_ptr    <= 8'd0;
          lcv_ovf    <= 1'b0;
          lcv_vld    <= '0;
        end
        if (lcv_fen) begin
          for (int i = 0; i < LCV_WR; i++) begin
            automatic logic [7:0] widx = lcv_ptr + 8'(i);
            if ((i < int'(lcv_fill_cnt)) && (widx < 8'(LCV_ENT))) begin
              lcv_vld[widx[6:0]]  <= 1'b1;
              lcv_epc[widx[6:0]]  <= lcv_fill_pc[i];
              lcv_elen[widx[6:0]] <= lcv_fill_len[i];
            end
          end
          if (!lcv_fits) lcv_ovf <= 1'b1;
          else           lcv_ptr <= lcv_fend;
        end
        if (lcv_fen && lcv_fill_last) begin
          lcv_active <= 1'b0;
          lcv_ptr    <= 8'd0;
          lcv_armed  <= lcv_arm_now;
          if (lcv_arm_now) begin
            lcv_blen <= lcv_fend;
            lcv_base <= lcv_fill_base;
          end
        end
      end
      // 失效/重同步优先于读指针推进（读指针对覆盖率无影响，不复制）
      if (lcv_redir_v) begin
        if (lcv_armed && (lcv_redir_pc != lcv_base)) begin
          lcv_armed <= 1'b0;
          lcv_vld   <= '0;
        end
      end else if (lcv_jump_v && lcv_armed) begin
        if (lcv_jump_pc != lcv_base) begin
          lcv_armed <= 1'b0;
          lcv_vld   <= '0;
        end
      end
    end
  end

  // ---- 分型（与 perfmon 的 e1_cls_v_q/e1_cls_q 逐条件同构）----------------
  logic          lcv_e1v_q;
  logic [1:0]    lcv_e1c_q;

  // ---- 计数器 -------------------------------------------------------------
  longint unsigned lcv_redir_n, lcv_pc_n, lcv_full_n, lcv_tail_n, lcv_part_n;
  longint unsigned lcv_armed_cyc, lcv_armed_redir, lcv_arms;
  longint unsigned lcv_why_head, lcv_why_tail, lcv_why_nopc;
  longint unsigned lcv_badbase, lcv_mism;
  longint unsigned lcv_cls_n[4]   ;  // 0=cond 1=jal 2=ret 3=other
  longint unsigned lcv_cls_pc[4]  ;
  longint unsigned lcv_cls_full[4];
  longint unsigned lcv_cls_tail[4];

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      lcv_e1v_q <= 1'b0;  lcv_e1c_q <= 2'd0;
      lcv_redir_n <= 0; lcv_pc_n <= 0; lcv_full_n <= 0; lcv_tail_n <= 0;
      lcv_part_n <= 0; lcv_armed_cyc <= 0; lcv_armed_redir <= 0; lcv_arms <= 0;
      lcv_why_head <= 0; lcv_why_tail <= 0; lcv_why_nopc <= 0;
      lcv_badbase <= 0; lcv_mism <= 0;
      for (int k = 0; k < 4; k++) begin
        lcv_cls_n[k] <= 0; lcv_cls_pc[k] <= 0;
        lcv_cls_full[k] <= 0; lcv_cls_tail[k] <= 0;
      end
    end else begin
      lcv_e1v_q <= u_dut.u_core.exec_br_misp[0];
      if (u_dut.u_core.exec_br_misp[0]) lcv_e1c_q <= u_dut.u_core.perf_e1_cls;
      if (lcv_armed)       lcv_armed_cyc   <= lcv_armed_cyc + 1;
      if (lcv_arm_now)     lcv_arms        <= lcv_arms + 1;

      if (lcv_redir_v) begin
        automatic logic [LCV_VAW-1:0] lstart, llast, bend;
        automatic logic pc_hit, cov_head, cov_tail, line_any, full, full_rng;
        automatic int   bucket;
        lstart  = {lcv_redir_pc[LCV_VAW-1:6], 6'b0};
        llast   = lstart + LCV_VAW'(63);
        bend    = '0;
        pc_hit  = 1'b0; cov_head = 1'b0; cov_tail = 1'b0; line_any = 1'b0;
        for (int i = 0; i < LCV_ENT; i++) begin
          if (lcv_armed && lcv_vld[i]) begin
            automatic logic [LCV_VAW-1:0] p, e;
            p = lcv_epc[i];
            e = p + LCV_VAW'(lcv_elen[i]);
            if (p == lcv_redir_pc)                  pc_hit   = 1'b1;
            if ((p <= lstart) && (e > lstart))      cov_head = 1'b1;
            if ((p <= llast)  && (e > llast))       cov_tail = 1'b1;
            if ((p <= llast)  && (e > lstart))      line_any = 1'b1;
          end
        end
        if (lcv_armed && (lcv_blen != 8'd0) && (lcv_blen <= 8'(LCV_ENT)))
          bend = lcv_epc[int'(lcv_blen)-1] + LCV_VAW'(lcv_elen[int'(lcv_blen)-1]);
        full     = cov_head && cov_tail;
        // 交叉校验：体连续 ⇒ full 等价于"体首 <= 行首 && 体末 >= 行末"
        full_rng = lcv_armed && (lstart >= lcv_base) && (bend >= (lstart + LCV_VAW'(64)));
        if (full != full_rng) lcv_mism <= lcv_mism + 1;
        if (lcv_armed && lcv_vld[0] && (lcv_epc[0] != lcv_base))
          lcv_badbase <= lcv_badbase + 1;

        bucket = 3;
        if (lcv_e1v_q) begin
          if      (lcv_e1c_q == 2'd0) bucket = 0;   // cond
          else if (lcv_e1c_q == 2'd1) bucket = 1;   // jal
          else if (lcv_e1c_q == 2'd3) bucket = 2;   // ret
        end

        lcv_redir_n <= lcv_redir_n + 1;
        lcv_cls_n[bucket] <= lcv_cls_n[bucket] + 1;
        if (lcv_armed) lcv_armed_redir <= lcv_armed_redir + 1;
        if (pc_hit) begin
          lcv_pc_n <= lcv_pc_n + 1;
          lcv_cls_pc[bucket] <= lcv_cls_pc[bucket] + 1;
        end
        if (full) begin
          lcv_full_n <= lcv_full_n + 1;
          lcv_cls_full[bucket] <= lcv_cls_full[bucket] + 1;
        end
        if (pc_hit && cov_tail) begin
          lcv_tail_n <= lcv_tail_n + 1;
          lcv_cls_tail[bucket] <= lcv_cls_tail[bucket] + 1;
        end
        if (pc_hit && !full) lcv_part_n <= lcv_part_n + 1;
        // full 失败三因（仅诊断）：未武装 / 行首在体首之前 / 行末在体末之后
        if (!full) begin
          if (!lcv_armed)                              lcv_why_nopc <= lcv_why_nopc + 1;
          else if (lstart < lcv_base)                  lcv_why_head <= lcv_why_head + 1;
          else if (bend < (lstart + LCV_VAW'(64)))     lcv_why_tail <= lcv_why_tail + 1;
          else                                         lcv_why_nopc <= lcv_why_nopc + 1;
        end
      end
    end
  end

  // ---- 变体 A 的 disarm 归因（体为什么不在）-------------------------------
  longint unsigned lcv_dis_redir, lcv_dis_jump;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      lcv_dis_redir <= 0; lcv_dis_jump <= 0;
    end else begin
      if (lcv_redir_v && lcv_armed && (lcv_redir_pc != lcv_base)) lcv_dis_redir <= lcv_dis_redir + 1;
      if (!lcv_redir_v && lcv_jump_v && lcv_armed && (lcv_jump_pc != lcv_base)) lcv_dis_jump <= lcv_dis_jump + 1;
    end
  end

  // ---- 变体 B：**最宽松口径的上界**（不因 jump 而 disarm）-------------------
  // 为什么要它：变体 A 忠实复制 `openpif_loopbuf` 的 `jump_valid_i`（任一 BPU 预测 taken
  //   的分支，目标 ≠ 体首就 disarm）。在"填充开、稳态 loop 命中关"的 B′ 配置里那是**真实**
  //   行为，但读起来像"影子太脆"。这里再复制一份**只认重定向/失效**的极乐观 loopbuf：体一旦
  //   arm 就留到"重定向落到体外"或失效为止 ⇒ armed@redir / pc_hit 的**上界**。
  //   若这个上界也远低于 0.30，B′ 的 abort 就不依赖 A 的 disarm 细节。
  logic                            lcv2_armed, lcv2_active, lcv2_ovf;
  logic [7:0]                      lcv2_ptr, lcv2_blen;
  logic [LCV_VAW-1:0]              lcv2_base;
  logic [LCV_ENT-1:0]              lcv2_vld;
  logic [LCV_ENT-1:0][LCV_VAW-1:0] lcv2_epc;
  logic [LCV_ENT-1:0][1:0]         lcv2_elen;
  logic [7:0]                      lcv2_fend;
  logic                            lcv2_fen, lcv2_fits, lcv2_arm_now;
  logic                            lcv2_fill_valid, lcv2_fill_last, lcv2_fill_abort;
  logic [LCV_WR-1:0][LCV_VAW-1:0]  lcv2_fill_pc;
  logic [LCV_WR-1:0][1:0]          lcv2_fill_len;
  logic [2:0]                      lcv2_fill_cnt;
  logic [LCV_VAW-1:0]              lcv2_fill_base;

  assign lcv2_fen     = lcv2_fill_valid && !lcv2_armed;
  assign lcv2_fend    = lcv2_ptr + {5'd0, lcv2_fill_cnt};
  assign lcv2_fits    = (lcv2_fend <= 8'(LCV_ENT));
  assign lcv2_arm_now = lcv2_fen && lcv2_fill_last && lcv2_fits &&
                        (lcv2_fend != 8'd0) && !lcv2_ovf;

  openpif_loop_fill_pipe #(
      .STG    (`OPENPIF_FILL_STG),
      .MUTANT (1'b0),
      .CORE_W (LCV_CW),
      .LOOP_WR(LCV_WR)
  ) u_lcv2_fill_pipe (
      .clk_i               (clk),
      .rst_n_i             (rst_n),
      .ibuf_rd_valid_i     (u_dut.u_core.u_fetch_top.ibuf_rd_valid),
      .ibuf_rd_pc_i        (u_dut.u_core.u_fetch_top.ibuf_rd_pc),
      .ibuf_rd_inst_i      (u_dut.u_core.u_fetch_top.ibuf_rd_inst),
      .ibuf_rd_len_i       (u_dut.u_core.u_fetch_top.ibuf_rd_len),
      .ibuf_rd_pred_i      (u_dut.u_core.u_fetch_top.ibuf_rd_pred),
      .ibuf_rd_ptaken_i    (u_dut.u_core.u_fetch_top.ibuf_rd_ptaken),
      .ibuf_rd_exc_valid_i (u_dut.u_core.u_fetch_top.ibuf_rd_exc_valid),
      .dec_ready_i         (u_dut.u_core.u_fetch_top.dec_ready_i),
      .dec_acc_num_i       (u_dut.u_core.u_fetch_top.dec_acc_num_i),
      .flush_all_i         (u_dut.u_core.u_fetch_top.flush_all),
      .cand_valid_i        (u_dut.u_core.u_fetch_top.fill_cand_valid_q),
      .cand_target_i       (u_dut.u_core.u_fetch_top.fill_cand_target_q),
      .loop_armed_i        (lcv2_armed),
      .loop_overflow_i     (lcv2_ovf),
      .fill_valid_o        (lcv2_fill_valid),
      .fill_pc_o           (lcv2_fill_pc),
      .fill_inst_o         (),
      .fill_len_o          (lcv2_fill_len),
      .fill_next_pc_o      (),
      .fill_is_branch_o    (),
      .fill_cnt_o          (lcv2_fill_cnt),
      .fill_last_o         (lcv2_fill_last),
      .fill_base_o         (lcv2_fill_base),
      .fill_abort_o        (lcv2_fill_abort),
      .win_active_o        (),
      .win_base_o          (),
      .win_next_o          (),
      .win_len_o           (),
      .win_prev_br_o       ()
  );

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      lcv2_armed  <= 1'b0;
      lcv2_active <= 1'b0;
      lcv2_ovf    <= 1'b0;
      lcv2_ptr    <= 8'd0;
      lcv2_blen   <= 8'd0;
      lcv2_base   <= '0;
      lcv2_vld    <= '0;
      lcv2_epc    <= '0;
      lcv2_elen   <= '0;
    end else if (lcv_inval) begin
      lcv2_armed  <= 1'b0;
      lcv2_active <= 1'b0;
      lcv2_ovf    <= 1'b0;
      lcv2_ptr    <= 8'd0;
      lcv2_blen   <= 8'd0;
      lcv2_vld    <= '0;
    end else begin
      if ((lcv2_fill_abort && !lcv2_armed) || (lcv_redir_v && !lcv2_armed)) begin
        lcv2_active <= 1'b0;
        lcv2_ptr    <= 8'd0;
        lcv2_ovf    <= 1'b0;
        lcv2_vld    <= '0;
      end else begin
        if (lcv2_fen && !lcv2_active) begin
          lcv2_active <= 1'b1;
          lcv2_ptr    <= 8'd0;
          lcv2_ovf    <= 1'b0;
          lcv2_vld    <= '0;
        end
        if (lcv2_fen) begin
          for (int i = 0; i < LCV_WR; i++) begin
            automatic logic [7:0] widx = lcv2_ptr + 8'(i);
            if ((i < int'(lcv2_fill_cnt)) && (widx < 8'(LCV_ENT))) begin
              lcv2_vld[widx[6:0]]  <= 1'b1;
              lcv2_epc[widx[6:0]]  <= lcv2_fill_pc[i];
              lcv2_elen[widx[6:0]] <= lcv2_fill_len[i];
            end
          end
          if (!lcv2_fits) lcv2_ovf <= 1'b1;
          else            lcv2_ptr <= lcv2_fend;
        end
        if (lcv2_fen && lcv2_fill_last) begin
          lcv2_active <= 1'b0;
          lcv2_ptr    <= 8'd0;
          lcv2_armed  <= lcv2_arm_now;
          if (lcv2_arm_now) begin
            lcv2_blen <= lcv2_fend;
            lcv2_base <= lcv2_fill_base;
          end
        end
      end
      // 只认重定向（无 jump 分支 = 上界口径）
      if (lcv_redir_v) begin
        if (lcv2_armed && (lcv_redir_pc != lcv2_base)) begin
          lcv2_armed <= 1'b0;
          lcv2_vld   <= '0;
        end
      end
    end
  end

  longint unsigned lcv2_armed_cyc, lcv2_armed_redir, lcv2_arms;
  longint unsigned lcv2_pc_n, lcv2_full_n, lcv2_tail_n;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      lcv2_armed_cyc <= 0; lcv2_armed_redir <= 0; lcv2_arms <= 0;
      lcv2_pc_n <= 0; lcv2_full_n <= 0; lcv2_tail_n <= 0;
    end else begin
      if (lcv2_armed)   lcv2_armed_cyc <= lcv2_armed_cyc + 1;
      if (lcv2_arm_now) lcv2_arms      <= lcv2_arms + 1;
      if (lcv_redir_v) begin
        automatic logic [LCV_VAW-1:0] lstart, llast;
        automatic logic pc_hit, cov_head, cov_tail;
        lstart = {lcv_redir_pc[LCV_VAW-1:6], 6'b0};
        llast  = lstart + LCV_VAW'(63);
        pc_hit = 1'b0; cov_head = 1'b0; cov_tail = 1'b0;
        for (int i = 0; i < LCV_ENT; i++) begin
          if (lcv2_armed && lcv2_vld[i]) begin
            automatic logic [LCV_VAW-1:0] p, e;
            p = lcv2_epc[i];
            e = p + LCV_VAW'(lcv2_elen[i]);
            if (p == lcv_redir_pc)              pc_hit   = 1'b1;
            if ((p <= lstart) && (e > lstart))  cov_head = 1'b1;
            if ((p <= llast)  && (e > llast))   cov_tail = 1'b1;
          end
        end
        if (lcv2_armed)        lcv2_armed_redir <= lcv2_armed_redir + 1;
        if (pc_hit)            lcv2_pc_n        <= lcv2_pc_n + 1;
        if (cov_head && cov_tail) lcv2_full_n   <= lcv2_full_n + 1;
        if (pc_hit && cov_tail)   lcv2_tail_n   <= lcv2_tail_n + 1;
      end
    end
  end
`endif

  task automatic do_report();
    int    pass;
    string res_path;

    // ---- AXI 越界汇总（打印被限流，但计数完整）-----------------------
    $display("[tb] WARN total: AXI 越界总数=%0d 最大地址=%0h 首次 cycle=%0d",
             oob_total_q, oob_max_addr_q, oob_first_cycle_q);

    // ---- golden 对拍汇总（+gold/+sgold 时才有意义）--------------------
    if (gold_en)
      $display("[gold] retire records checked=%0d/%0d", gold_i, gold_n);
      $display("[gold] skip tainted-load count=%0d (addr-hits=%0d last_pc=%016x)",
               gold_taint_skip, gt_hit_cnt, gt_skip_pc_q);
    if (sgold_en)
      $display("[sgold] stores checked=%0d/%0d skipped=%0d", sgold_i, sgold_n, sgold_skip);

    if (trace_fd != 0) begin
      if (tr_buf.len() != 0) begin $fwrite(trace_fd, "%s", tr_buf); tr_buf = ""; end
      $fclose(trace_fd);
      trace_fd = 0;
    end

    // 无损性判据：trace 行数（每拍 popcount 累加，均写进 retire_events）必须等于
    // 冻结时刻的 minstret。二者不一致说明 DUT 的退休向量契约被破坏。
    // **例外**：软件把 `mcountinhibit.MIR` 置 1 后 minstret 合法冻结（m5_pmu 用例
    // 特意全程抑制），此交叉校验不成立 ⇒ 明确打印"跳过"而不是报不一致。
    $display("[tb] trace: retired(minstret)=%0d retire_events(lanes)=%0d consistent=%0d%s",
             retired_q, retire_events_q,
             (retired_q == retire_events_q) || u_dut.u_core.csr_mcountinhibit[2],
             u_dut.u_core.csr_mcountinhibit[2]
               ? " (minstret inhibited by mcountinhibit.MIR: cross-check skipped)" : "");

    // ---- PMU 摘要（固定窗口最后一拍的值；事件号见 openpif_pmu_evt.sv）----
    begin
      longint unsigned br = pmu_cnt[7] + pmu_cnt[9];      // 0x07 条件 + 0x09 间接
      longint unsigned mp = pmu_cnt[6] + pmu_cnt[8];      // 0x06 条件 + 0x08 间接
      longint unsigned fe = pmu_cnt[39];                  // 0x27 前端停顿拍
      longint unsigned be = pmu_cnt[40];                  // 0x28 后端停顿拍
        if ($test$plusargs("fe3b"))
        $display("[fe3b] robempty_by_since_redir: 0-4=%0d 5-8=%0d 9-16=%0d 17-32=%0d >32=%0d nohist=%0d | reason: ibuf_ne_ftq_idle=%0d l1i_inflight=%0d other=%0d",
                 fe3b_rob[0], fe3b_rob[1], fe3b_rob[2], fe3b_rob[3], fe3b_rob[4], fe3b_rob[5],
                 fe3b_ib, fe3b_fl, fe3b_oth);
      $display("[pmu] cycles=%0d retired=%0d ipc_milli=%0d",
               cycle_q, retired_q,
               (cycle_q == 0) ? 0 : (retired_q * 1000) / cycle_q);
      $display("[pmu] branches=%0d mispredicts=%0d mispred_permille=%0d redirects=%0d",
               br, mp, (br == 0) ? 0 : (mp * 1000) / br, pmu_cnt[54]);
      $display("[pmu] fetch_stall_cycles=%0d backend_stall_cycles=%0d iq_empty=%0d lduse=%0d",
               fe, be, pmu_cnt[51], pmu_cnt[53]);
      $display("[pmu] l1i_miss=%0d itlb_miss=%0d l1d_ld_miss=%0d l1d_st_miss=%0d lsu_replay=%0d lsu_stall=%0d",
               pmu_cnt[2], pmu_cnt[3], pmu_cnt[13], pmu_cnt[15], pmu_cnt[52], pmu_cnt[18]);
      $display("[pmu] bpu: cond=%0d cond_mispred=%0d ind=%0d ind_mispred=%0d tgt_mispred=%0d taken_pred=%0d longjump=%0d",
               pmu_cnt[7], pmu_cnt[6], pmu_cnt[9], pmu_cnt[8], pmu_cnt[27], pmu_cnt[28], pmu_cnt[38]);
      $display("[pmu] fe_stall_code: ibuf=%0d icache=%0d itlb=%0d way=%0d pagex=%0d redir=%0d decbp=%0d fault=%0d",
               pmu_cnt[43], pmu_cnt[44], pmu_cnt[45], pmu_cnt[46],
               pmu_cnt[47], pmu_cnt[48], pmu_cnt[49], pmu_cnt[50]);
      $display("[pmu] retire_groups 1=%0d 2=%0d 3=%0d 4=%0d 5=%0d 6=%0d",
               rg_hist[1], rg_hist[2], rg_hist[3], rg_hist[4], rg_hist[5], rg_hist[6]);
      $display("[pmu] evt_raw %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d",
               pmu_cnt[1], pmu_cnt[2], pmu_cnt[3], pmu_cnt[4], pmu_cnt[5], pmu_cnt[6],
               pmu_cnt[7], pmu_cnt[8], pmu_cnt[9], pmu_cnt[13], pmu_cnt[15], pmu_cnt[18],
               pmu_cnt[39], pmu_cnt[40], pmu_cnt[51], pmu_cnt[53]);
    end

    // ---- CK checkpoint 占用（+ck）-----------------------------------------
    if (ck_en) begin
      $display("[ck] cycles=%0d avg_pop_milli=%0d full=%0d full_permille=%0d full_br=%0d full_br_permille=%0d geN=%0d geN_permille=%0d",
               ck_cyc,
               (ck_cyc == 0) ? 0 : int'(ck_pop_sum * 1000 / ck_cyc),
               ck_full_cyc,
               (ck_cyc == 0) ? 0 : int'(ck_full_cyc * 1000 / ck_cyc),
               ck_full_br_cyc,
               (ck_cyc == 0) ? 0 : int'(ck_full_br_cyc * 1000 / ck_cyc),
               ck_ge_cyc,
               (ck_cyc == 0) ? 0 : int'(ck_ge_cyc * 1000 / ck_cyc));
    end
    if (lu_en) begin
      $display("[lu] cycles=%0d iss_load=%0d dep_pairs=%0d dep_ld=%0d",
               cycle_q, lu_iss_load, lu_iss_dep, lu_iss_dep_ld);
      $display("[lu] gap_hist 1=%0d 2=%0d 3=%0d 4=%0d 5=%0d 6=%0d 7=%0d ge8=%0d",
               lu_gap[1], lu_gap[2], lu_gap[3], lu_gap[4], lu_gap[5], lu_gap[6],
               lu_gap[7], lu_gap[8]);
      for (int g = 1; g <= 4; g++)
        $display("[lu] gap%0d_by_cls hit=%0d fwd=%0d miss=%0d split=%0d ecc=%0d nc=%0d oth=%0d inflight=%0d",
                 g, lu_gap_cls[g][1], lu_gap_cls[g][2], lu_gap_cls[g][3], lu_gap_cls[g][4],
                 lu_gap_cls[g][5], lu_gap_cls[g][6], lu_gap_cls[g][7], lu_gap_cls[g][0]);
      for (int l = 0; l < 2; l++) begin
        longint unsigned t;
        t = lu_gap_lane[l][1] + lu_gap_lane[l][2] + lu_gap_lane[l][3] + lu_gap_lane[l][4] +
            lu_gap_lane[l][5] + lu_gap_lane[l][6] + lu_gap_lane[l][7] + lu_gap_lane[l][8];
        $display("[lu] lane%0d gap 1=%0d 2=%0d 3=%0d 4=%0d 5=%0d 6=%0d 7=%0d ge8=%0d tot=%0d g1_pct=%0d g2_pct=%0d g3p_pct=%0d",
                 l, lu_gap_lane[l][1], lu_gap_lane[l][2], lu_gap_lane[l][3], lu_gap_lane[l][4],
                 lu_gap_lane[l][5], lu_gap_lane[l][6], lu_gap_lane[l][7], lu_gap_lane[l][8], t,
                 (t == 0) ? 0 : int'(lu_gap_lane[l][1] * 100 / t),
                 (t == 0) ? 0 : int'(lu_gap_lane[l][2] * 100 / t),
                 (t == 0) ? 0 : int'((lu_gap_lane[l][3] + lu_gap_lane[l][4] + lu_gap_lane[l][5] +
                                      lu_gap_lane[l][6] + lu_gap_lane[l][7] + lu_gap_lane[l][8]) * 100 / t));
        for (int g = 1; g <= 2; g++)
          $display("[lu] lane%0d gap%0d_by_cls hit=%0d fwd=%0d miss=%0d split=%0d ecc=%0d nc=%0d oth=%0d inflight=%0d",
                   l, g, lu_gap_lane_cls[l][g][1], lu_gap_lane_cls[l][g][2],
                   lu_gap_lane_cls[l][g][3], lu_gap_lane_cls[l][g][4],
                   lu_gap_lane_cls[l][g][5], lu_gap_lane_cls[l][g][6],
                   lu_gap_lane_cls[l][g][7], lu_gap_lane_cls[l][g][0]);
      end
      $display("[lu] late gap>=4 pairs=%0d pre_pairs=%0d post_pairs=%0d pre_sum=%0d post_sum=%0d",
               lu_late_n, lu_late_pre_n, lu_late_post_n, lu_late_pre_sum, lu_late_post_sum);
      for (int l = 0; l < 2; l++)
        $display("[lu] late lane%0d pairs=%0d pre_pairs=%0d post_pairs=%0d pre_sum=%0d post_sum=%0d",
                 l, lu_late_n_lane[l], lu_late_pre_n_lane[l], lu_late_post_n_lane[l],
                 lu_late_pre_sum_lane[l], lu_late_post_sum_lane[l]);
      $display("[lu] late_reason_cyc fe_empty=%0d iq_full=%0d rename=%0d redir=%0d progress=%0d",
               lu_late_rsn[0], lu_late_rsn[1], lu_late_rsn[2], lu_late_rsn[3], lu_late_rsn[4]);
      $display("[lu] rename_split freelist=%0d ckpt=%0d fsm=%0d",
               lu_rename_split[0], lu_rename_split[1], lu_rename_split[2]);
      $display("[lu] m1_loads=%0d hit=%0d fwd=%0d miss=%0d ecc=%0d split=%0d nc=%0d",
               lu_m1_n, lu_m1_hit, lu_m1_fwd, lu_m1_miss, lu_m1_ecc, lu_m1_split, lu_m1_nc);
      $display("[lu] blk_cycles=%0d blk_ent=%0d | e2_cycles=%0d e2_ent=%0d e2_noissue_cycles=%0d",
               lu_blk_cyc, lu_blk_ent_sum, lu_e2_cyc, lu_e2_ent_sum, lu_e2_noissue_cyc);
    end

    // ---- [perfmon] 终值（RTL 内 SIM-only 计数器，`+perfmon` 打印）----------
    // 计数器本身常开（一致性断言依赖它们）；这里只打一行终值，字段顺序与模块
    // 每 100k 拍的周期行完全一致（终值多两个广播侧条件/间接计数 + `tag=final`）。
    // 注意：格式串必须单个字面量（Verilator 5.054 不支持 `$display({..},{..})`）。
    // 与 [wh2]/[fe3]/[lu]/[pmu] 的逐项比对见 spec/design/microarch/perfmon.md §4.3。
`ifdef QY_REAL_DUT
    if ($test$plusargs("perfmon")) begin : pm_rep
      longint unsigned pm_c = longint'(u_dut.u_core.u_perfmon.cycles_q);
      longint unsigned pm_r = longint'(u_dut.u_core.u_perfmon.retired_q);
      $display("[perfmon] cycles=%0d retired=%0d ipc_x1000=%0d issue=%0d robempty=%0d robempty_bdry=%0d ne=%0d struct=%0d redir_cyc=%0d redirect=%0d e1_redirect=%0d iq_empty=%0d misp_cond=%0d misp_ind=%0d misp_jal=%0d misp_ret=%0d misp_other=%0d misp_redir=%0d misp_cond_redir=%0d misp_ind_redir=%0d squash_uops=%0d noid_redir=%0d disp=%0d iq_occ_milli=%0d l1i_miss=%0d l1d_ld_miss=%0d l1d_st_miss=%0d replay=%0d lduse=%0d fe_stall=%0d/%0d/%0d/%0d/%0d/%0d/%0d/%0d disp_gap=%0d/%0d/%0d/%0d/%0d/%0d/%0d/%0d/%0d ready_noissue_tb=%0d fwd_tb=%0d ibuf_occ_milli_tb=%0d tag=final tb_cycles=%0d tb_retired=%0d",
               pm_c, pm_r, (pm_c == 0) ? 0 : (pm_r * 1000) / pm_c,
               u_dut.u_core.u_perfmon.issue_cyc_q,
               u_dut.u_core.u_perfmon.robempty_q,
               u_dut.u_core.u_perfmon.robempty_bdry_q,
               u_dut.u_core.u_perfmon.ne_q,
               u_dut.u_core.u_perfmon.struct_q,
               u_dut.u_core.u_perfmon.redir_cyc_q,
               u_dut.u_core.u_perfmon.redirect_tot_q,
               u_dut.u_core.u_perfmon.e1_redir_tot_q,
               u_dut.u_core.u_perfmon.iq_empty_cyc_q,
               u_dut.u_core.u_perfmon.misp_cond_q,
               u_dut.u_core.u_perfmon.misp_ind_q,
               u_dut.u_core.u_perfmon.misp_jal_q,
               u_dut.u_core.u_perfmon.misp_ret_q,
               u_dut.u_core.u_perfmon.misp_other_q,
               u_dut.u_core.u_perfmon.misp_redir_cnt_q,
               u_dut.u_core.u_perfmon.misp_cond_redir_q,
               u_dut.u_core.u_perfmon.misp_ind_redir_q,
               u_dut.u_core.u_perfmon.squash_uops_q,
               u_dut.u_core.u_perfmon.noid_redir_q,
               u_dut.u_core.u_perfmon.disp_events_q,
               (pm_c == 0) ? 0 : (longint'(u_dut.u_core.u_perfmon.iq_occ_sum_q) * 1000) / pm_c,
               u_dut.u_core.u_perfmon.l1i_miss_q,
               u_dut.u_core.u_perfmon.l1d_ld_miss_q,
               u_dut.u_core.u_perfmon.l1d_st_miss_q,
               u_dut.u_core.u_perfmon.replay_q,
               u_dut.u_core.u_perfmon.lduse_q,
               u_dut.u_core.u_perfmon.fe_stall_hist_q[0],
               u_dut.u_core.u_perfmon.fe_stall_hist_q[1],
               u_dut.u_core.u_perfmon.fe_stall_hist_q[2],
               u_dut.u_core.u_perfmon.fe_stall_hist_q[3],
               u_dut.u_core.u_perfmon.fe_stall_hist_q[4],
               u_dut.u_core.u_perfmon.fe_stall_hist_q[5],
               u_dut.u_core.u_perfmon.fe_stall_hist_q[6],
               u_dut.u_core.u_perfmon.fe_stall_hist_q[7],
               u_dut.u_core.u_perfmon.disp_gap_hist_q[0],
               u_dut.u_core.u_perfmon.disp_gap_hist_q[1],
               u_dut.u_core.u_perfmon.disp_gap_hist_q[2],
               u_dut.u_core.u_perfmon.disp_gap_hist_q[3],
               u_dut.u_core.u_perfmon.disp_gap_hist_q[4],
               u_dut.u_core.u_perfmon.disp_gap_hist_q[5],
               u_dut.u_core.u_perfmon.disp_gap_hist_q[6],
               u_dut.u_core.u_perfmon.disp_gap_hist_q[7],
               u_dut.u_core.u_perfmon.disp_gap_hist_q[8],
               pm_so_alu + pm_so_mem, pm_fwd, pm_ibuf_milli(pm_c),
               longint'(cycle_q), longint'(retired_q));
    end

    // ---- [soface] C1 STORE_ORDER 门归因终值（`+soface`；机制见本文 `[soface]` 块）--
`ifdef QY_REAL_DUT
    if ($test$plusargs("soface")) begin : sf_rep
      $display("[soface] cyc_any_gated=%0d cyc_all_gated=%0d cyc_all_B=%0d cyc_all_A=%0d cyc_amo=%0d it_gated=%0d it_B=%0d it_A=%0d it_amo=%0d rel_items=%0d rel_cyc=%0d alias_blk=%0d alias_xpage_cyc=%0d age=%0d/%0d/%0d/%0d/%0d st_disp=%0d st_idx=%0d st_base_nordy=%0d ead_pick=%0d ead_read=%0d ead_ack=%0d cycles=%0d retired=%0d",
               sf_cyc_any, sf_cyc_all, sf_cyc_all_B, sf_cyc_all_A, sf_cyc_amo,
               sf_it_gated, sf_it_B, sf_it_A, sf_it_amo,
               sf_rel, sf_cyc_rel, sf_alias_blk, sf_alias_xpage,
               sf_age_hist[0], sf_age_hist[1], sf_age_hist[2], sf_age_hist[3], sf_age_hist[4],
               sf_st_disp, sf_st_idx, sf_st_base_nordy, sf_pick, sf_read, sf_ack,
               longint'(cycle_q), longint'(retired_q));
    end
`endif

    // ---- [loopcov] B′ 命中率终值（`+loopcov`；机制见本文件 `[loopcov]` 探针块）--
    if ($test$plusargs("loopcov")) begin : lcv_rep
      string lcv_jp;
      longint unsigned rd_n, fu_n, tl_n, pc_n, pa_n;
      int lcv_fd;
      rd_n = lcv_redir_n;
      fu_n = lcv_full_n;
      tl_n = lcv_tail_n;
      pc_n = lcv_pc_n;
      pa_n = lcv_part_n;
      $display("[loopcov] redir=%0d full_hit=%0d (h_full=%0d.%04d) partial=%0d by_type: cond=%0d/%0d ret=%0d/%0d jal=%0d/%0d other=%0d/%0d",
               rd_n, fu_n,
               (rd_n == 0) ? 0 : int'((fu_n * 10000) / rd_n) / 10000,
               (rd_n == 0) ? 0 : int'((fu_n * 10000) / rd_n) % 10000,
               pa_n,
               lcv_cls_full[0], lcv_cls_n[0], lcv_cls_full[2], lcv_cls_n[2],
               lcv_cls_full[1], lcv_cls_n[1], lcv_cls_full[3], lcv_cls_n[3]);
      $display("[loopcov] tail_hit=%0d (h_tail=%0d.%04d) pc_hit=%0d armed@redir=%0d armed_cyc=%0d arms=%0d lpe_real=%0b shadow=1 | why: not_armed=%0d head_missing=%0d tail_missing=%0d | selfcheck: bad_base=%0d range_mismatch=%0d",
               tl_n,
               (rd_n == 0) ? 0 : int'((tl_n * 10000) / rd_n) / 10000,
               (rd_n == 0) ? 0 : int'((tl_n * 10000) / rd_n) % 10000,
               pc_n, lcv_armed_redir, lcv_armed_cyc, lcv_arms,
               u_dut.u_core.csr_mhint[0],
               lcv_why_nopc, lcv_why_head, lcv_why_tail,
               lcv_badbase, lcv_mism);
      $display("[loopcov] by_type_tail: cond=%0d/%0d ret=%0d/%0d jal=%0d/%0d other=%0d/%0d | by_type_pc: cond=%0d ret=%0d jal=%0d other=%0d",
               lcv_cls_tail[0], lcv_cls_n[0], lcv_cls_tail[2], lcv_cls_n[2],
               lcv_cls_tail[1], lcv_cls_n[1], lcv_cls_tail[3], lcv_cls_n[3],
               lcv_cls_pc[0], lcv_cls_pc[2], lcv_cls_pc[1], lcv_cls_pc[3]);
      // 上界口径：关掉 jump-disarm 的极乐观 loopbuf（体一 arm 就留到重定向落到体外/失效）
      $display("[loopcov] ub_no_jump_disarm: armed@redir=%0d pc_hit=%0d full_hit=%0d (h_full=%0d.%04d) tail_hit=%0d (h_tail=%0d.%04d) armed_cyc=%0d arms=%0d | A_disarm: by_redir=%0d by_jump=%0d",
               lcv2_armed_redir, lcv2_pc_n, lcv2_full_n,
               (rd_n == 0) ? 0 : int'((lcv2_full_n * 10000) / rd_n) / 10000,
               (rd_n == 0) ? 0 : int'((lcv2_full_n * 10000) / rd_n) % 10000,
               lcv2_tail_n,
               (rd_n == 0) ? 0 : int'((lcv2_tail_n * 10000) / rd_n) / 10000,
               (rd_n == 0) ? 0 : int'((lcv2_tail_n * 10000) / rd_n) % 10000,
               lcv2_armed_cyc, lcv2_arms, lcv_dis_redir, lcv_dis_jump);
      if ($value$plusargs("loopcov_json=%s", lcv_jp)) begin
        lcv_fd = $fopen(lcv_jp, "w");
        if (lcv_fd != 0) begin
          $fdisplay(lcv_fd, "{"); 
          $fdisplay(lcv_fd, "  \"probe\": \"loopcov\",");
          $fdisplay(lcv_fd, "  \"shadow\": \"fill-on/hit-off (lpe_real=%0d; body = openpif_loopbuf semantics modeled in TB)\",", u_dut.u_core.csr_mhint[0]);
          $fdisplay(lcv_fd, "  \"cycles\": %0d,", longint'(cycle_q));
          $fdisplay(lcv_fd, "  \"retired\": %0d,", longint'(retired_q));
          $fdisplay(lcv_fd, "  \"redir\": %0d,", rd_n);
          $fdisplay(lcv_fd, "  \"pc_hit\": %0d,", pc_n);
          $fdisplay(lcv_fd, "  \"full_hit\": %0d,", fu_n);
          $fdisplay(lcv_fd, "  \"tail_hit\": %0d,", tl_n);
          $fdisplay(lcv_fd, "  \"partial_hit\": %0d,", pa_n);
          $fdisplay(lcv_fd, "  \"h_full\": %0d.%04d,", (rd_n == 0) ? 0 : int'((fu_n * 10000) / rd_n) / 10000, (rd_n == 0) ? 0 : int'((fu_n * 10000) / rd_n) % 10000);
          $fdisplay(lcv_fd, "  \"h_tail\": %0d.%04d,", (rd_n == 0) ? 0 : int'((tl_n * 10000) / rd_n) / 10000, (rd_n == 0) ? 0 : int'((tl_n * 10000) / rd_n) % 10000);
          $fdisplay(lcv_fd, "  \"armed_at_redir\": %0d,", lcv_armed_redir);
          $fdisplay(lcv_fd, "  \"armed_cycles\": %0d,", lcv_armed_cyc);
          $fdisplay(lcv_fd, "  \"arm_events\": %0d,", lcv_arms);
          $fdisplay(lcv_fd, "  \"why_not_full\": {\"not_armed\": %0d, \"head_missing\": %0d, \"tail_missing\": %0d},", lcv_why_nopc, lcv_why_head, lcv_why_tail);
          $fdisplay(lcv_fd, "  \"selfcheck\": {\"bad_base\": %0d, \"range_mismatch\": %0d},", lcv_badbase, lcv_mism);
          $fdisplay(lcv_fd, "  \"disarm\": {\"by_redirect\": %0d, \"by_jump\": %0d},", lcv_dis_redir, lcv_dis_jump);
          $fdisplay(lcv_fd, "  \"upper_bound_no_jump_disarm\": {\"armed_at_redir\": %0d, \"pc_hit\": %0d, \"full_hit\": %0d, \"tail_hit\": %0d, \"h_full\": %0d.%04d, \"h_tail\": %0d.%04d, \"armed_cycles\": %0d, \"arm_events\": %0d},",
                   lcv2_armed_redir, lcv2_pc_n, lcv2_full_n, lcv2_tail_n,
                   (rd_n == 0) ? 0 : int'((lcv2_full_n * 10000) / rd_n) / 10000,
                   (rd_n == 0) ? 0 : int'((lcv2_full_n * 10000) / rd_n) % 10000,
                   (rd_n == 0) ? 0 : int'((lcv2_tail_n * 10000) / rd_n) / 10000,
                   (rd_n == 0) ? 0 : int'((lcv2_tail_n * 10000) / rd_n) % 10000,
                   lcv2_armed_cyc, lcv2_arms);
          $fdisplay(lcv_fd, "  \"by_type\": {");
          $fdisplay(lcv_fd, "    \"cond\":  {\"n\": %0d, \"pc_hit\": %0d, \"full_hit\": %0d, \"tail_hit\": %0d},", lcv_cls_n[0], lcv_cls_pc[0], lcv_cls_full[0], lcv_cls_tail[0]);
          $fdisplay(lcv_fd, "    \"jal\":   {\"n\": %0d, \"pc_hit\": %0d, \"full_hit\": %0d, \"tail_hit\": %0d},", lcv_cls_n[1], lcv_cls_pc[1], lcv_cls_full[1], lcv_cls_tail[1]);
          $fdisplay(lcv_fd, "    \"ret\":   {\"n\": %0d, \"pc_hit\": %0d, \"full_hit\": %0d, \"tail_hit\": %0d},", lcv_cls_n[2], lcv_cls_pc[2], lcv_cls_full[2], lcv_cls_tail[2]);
          $fdisplay(lcv_fd, "    \"other\": {\"n\": %0d, \"pc_hit\": %0d, \"full_hit\": %0d, \"tail_hit\": %0d}",  lcv_cls_n[3], lcv_cls_pc[3], lcv_cls_full[3], lcv_cls_tail[3]);
          $fdisplay(lcv_fd, "  }");
          $fdisplay(lcv_fd, "}");
          $fclose(lcv_fd);
        end else begin
          $display("[loopcov] WARN: 无法写 %s", lcv_jp);
        end
      end
    end
`endif

`ifdef QY_REAL_DUT
    // ---- 分支测量口径：raw（每拍/每事件）vs dedup（每个动态分支实例一次）----
    // 口径说明见 tb_openpif_core.sv 里 DD_* 测量块的注释。
    begin
      longint unsigned bpu_br = pmu_cnt[7] + pmu_cnt[9];
      longint unsigned bpu_mp = pmu_cnt[6] + pmu_cnt[8];
      longint unsigned pend    = longint'($countones(dd_misp));
      $display("[pmu-dedup] raw: redirect=%0d e1_branch_lane=%0d e1_misp_lane=%0d bpu_branch=%0d bpu_misp=%0d",
               dd_raw_redir, dd_raw_res, dd_raw_misp, bpu_br, bpu_mp);
      $display("[pmu-dedup] unique: branch=%0d mispredict=%0d redirect=%0d | dup_resolve=%0d dup_misp=%0d dup_redirect=%0d tag_collision=%0d",
               dd_uniq_res, dd_uniq_misp, dd_uniq_redir,
               dd_dup_res, dd_dup_misp, dd_dup_redir, dd_collision);
      $display("[pmu-dedup] retired: br_is_branch=%0d br_cfi_inst=%0d(cond=%0d jal=%0d jalr=%0d) br_with_misp=%0d | killed_instance: resolve=%0d mispred=%0d redirect=%0d | pending_misp=%0d",
               dd_ret_br, dd_ret_br_op, dd_ret_cond, dd_ret_jal, dd_ret_jalr,
               dd_ret_br_misp, dd_kill_res, dd_kill_misp, dd_kill_redir, pend);
      $display("[pmu-dedup] denom_check: is_branch_but_not_cfi_inst=%0d cfi_inst_but_not_is_branch=%0d | misp_accounting: uniq=%0d = retired_with_misp+%0d + killed+%0d + pending+%0d + residual+%0d",
               dd_br_superfluous, dd_br_missing,
               dd_uniq_misp, dd_ret_br_misp, dd_kill_misp, pend,
               dd_uniq_misp - dd_ret_br_misp - dd_kill_misp - pend);
      $display("[pmu-dedup] e1_quality: taken=%0d not_taken=%0d | dir_bad=%0d tgt_bad(ungated)=%0d tgt_bad_taken=%0d tgt_bad_not_taken(spurious)=%0d | bpu_style(dir|tgt)=%0d bcast_misp=%0d",
               dd_raw_res - dd_nt_br, dd_nt_br,
               dd_dir_bad, dd_tgt_any, dd_tgt_taken, dd_tgt_spurious_nt,
               dd_bpu_style, dd_bcast_misp);
      $display("[pmu-dedup] e1_misp_split: dir=%0d target_only=%0d (target_only<=tgt_bad_taken)",
               dd_misp_dir, dd_misp_tgt_only);
      $display("[pmu-dedup] redirect_sources: e1_redirect=%0d e1_bcast=%0d f3_redirect(uncounted_by_0x36)=%0d dropped_e1(e1_nonbcast)=%0d",
               dd_raw_redir, dd_bcast_misp, dd_f3_redir, dd_raw_redir - dd_bcast_misp);
      $display("[pmu-dedup] dup_redirect_gap_cycles: 1=%0d 2-3=%0d 4-7=%0d 8-15=%0d >=16=%0d",
               dd_gap1, dd_gap2, dd_gap4, dd_gap8, dd_gapN);
      $display("[pmu-dedup] rate_permille: raw_redir/bpu_br=%0d raw_redir/e1_branch=%0d bpu_misp/bpu_br=%0d uniq_misp/uniq_branch=%0d uniq_misp/retired_cfi=%0d ret_br_with_misp/retired_cfi=%0d",
               (bpu_br == 0)        ? 0 : (dd_raw_redir * 1000) / bpu_br,
               (dd_raw_res == 0)    ? 0 : (dd_raw_redir * 1000) / dd_raw_res,
               (bpu_br == 0)        ? 0 : (bpu_mp * 1000) / bpu_br,
               (dd_uniq_res == 0)   ? 0 : (dd_uniq_misp * 1000) / dd_uniq_res,
               (dd_ret_br_op == 0)  ? 0 : (dd_uniq_misp * 1000) / dd_ret_br_op,
               (dd_ret_br_op == 0)  ? 0 : (dd_ret_br_misp * 1000) / dd_ret_br_op);
      // ---- Task-1：成因分类表（每实例口径 = 每个动态分支至多一次）----------
      begin
        string cn[DD_NCAT];
        longint unsigned tot_br, tot_misp;
        cn[0] = "cond_dir"; cn[1] = "cond_tgt_taken"; cn[2] = "jal_tgt";
        cn[3] = "jalr_tgt"; cn[4] = "ret_tgt";
        tot_br   = dd_cat_br[0][0] + dd_cat_br[0][1] + dd_cat_br[0][2] +
                   dd_cat_br[0][3] + dd_cat_br[0][4] +
                   dd_cat_br[1][0] + dd_cat_br[1][1] + dd_cat_br[1][2] +
                   dd_cat_br[1][3] + dd_cat_br[1][4];
        tot_misp = dd_cat_misp[0][0] + dd_cat_misp[0][1] + dd_cat_misp[0][2] +
                   dd_cat_misp[0][3] + dd_cat_misp[0][4] +
                   dd_cat_misp[1][0] + dd_cat_misp[1][1] + dd_cat_misp[1][2] +
                   dd_cat_misp[1][3] + dd_cat_misp[1][4];
        $display("[cat] samples=%0d mispredicts=%0d groups=%0d",
                 tot_br, tot_misp, dd_grp_cnt);
        for (int k = 0; k < DD_NCAT; k++) begin
          $display("[cat] %0s total_misp=%0d permille_of_cfi=%0d | cold=%0d/%0d hot=%0d/%0d",
                   cn[k], dd_cat_misp[0][k] + dd_cat_misp[1][k],
                   (dd_ret_br_op == 0) ? 0 :
                     ((dd_cat_misp[0][k] + dd_cat_misp[1][k]) * 1000) / dd_ret_br_op,
                   dd_cat_misp[0][k], dd_cat_br[0][k],
                   dd_cat_misp[1][k], dd_cat_br[1][k]);
        end
        $display("[cat] meta_snapshot: no_snap=%0d/%0d (misp=%0d) with_snap=%0d/%0d (misp=%0d)",
                 dd_meta_br[0], tot_br, dd_meta_misp[0],
                 dd_meta_br[1], tot_br, dd_meta_misp[1]);
        for (int p = 0; p < 5; p++) begin
          if (dd_prov_br[p] != 0)
            $display("[cat] provider T%0d: br=%0d misp=%0d permille=%0d",
                     p, dd_prov_br[p], dd_prov_misp[p],
                     (dd_prov_misp[p] * 1000) / dd_prov_br[p]);
        end
        $display("[cat] taken_br=%0d taken_without_f1_pred=%0d (permille=%0d) | nt_br=%0d nt_pred_taken=%0d",
                 dd_taken_br, dd_taken_no_f1,
                 (dd_taken_br == 0) ? 0 : (dd_taken_no_f1 * 1000) / dd_taken_br,
                 dd_nt_br2, dd_nt_pred_taken);
        // ---- +cdprobe:cond_dir 投递/供给分解表 ----
        begin
          string pn[5];
          longint unsigned cd_tot;
          pn[0] = "T0"; pn[1] = "T1"; pn[2] = "T2"; pn[3] = "T3"; pn[4] = "T4";
          cd_tot = 0;
          for (int p = 0; p < 5; p++) cd_tot = cd_tot + cd_prov_misp[p];
          $display("[cdprobe] cond_dir total=%0d", cd_tot);
          for (int p = 0; p < 5; p++) begin
            if (cd_prov_dirbr[p] != 0)
              $display("[cdprobe] prov %0s: dirbr=%0d conddir_misp=%0d permille=%d",
                       pn[p], cd_prov_dirbr[p], cd_prov_misp[p],
                       (cd_prov_misp[p] * 1000) / cd_prov_dirbr[p]);
          end
          $display("[cdprobe] path ubtb: do=%0d dt=%0d to=%0d ok=%0d | misp: do=%0d dt=%0d to=%0d ok=%0d",
                   cd_uh_dirbr[0], cd_uh_dirbr[1], cd_uh_dirbr[2], cd_uh_dirbr[3],
                   cd_uh_misp[0], cd_uh_misp[1], cd_uh_misp[2], cd_uh_misp[3]);
          $display("[cdprobe] path tage: do=%0d dt=%0d to=%0d ok=%0d | misp: do=%0d dt=%0d to=%0d ok=%0d",
                   cd_to_dirbr[0], cd_to_dirbr[1], cd_to_dirbr[2], cd_to_dirbr[3],
                   cd_to_misp[0], cd_to_misp[1], cd_to_misp[2], cd_to_misp[3]);
          $display("[cdprobe] path none: do=%0d dt=%0d to=%0d ok=%0d | misp: do=%0d dt=%0d to=%0d ok=%0d",
                   cd_nh_dirbr[0], cd_nh_dirbr[1], cd_nh_dirbr[2], cd_nh_dirbr[3],
                   cd_nh_misp[0], cd_nh_misp[1], cd_nh_misp[2], cd_nh_misp[3]);
          $display("[cdprobe] utaken=%0d utaken_bad=%0d pred_taken_misp=%0d",
                   cd_utaken, cd_utaken_bad, cd_pred_taken_misp);
          $display("[cdprobe] weak: total=%d t0taken=%d misp=%d t0taken_misp=%d",
                   cd_weak, cd_weak_t0, cd_weak_misp, cd_weak_t0_misp);
        end
        // +fef：taken_without_f1_pred 拆量（uBTB-miss vs 未投递）
        if ($test$plusargs("fef")) begin
          $display("[fef] tnf1 nosnap=%d ubtb_hit=%d tage_only=%d (total=%d)",
                   fef_tnf1[0], fef_tnf1[1], fef_tnf1[2],
                   fef_tnf1[0] + fef_tnf1[1] + fef_tnf1[2]);
          $display("[fef] tnf1 total=%d", dd_taken_no_f1);
          $display("[fb] fbc0=%d fbc1=%d fbc2=%d fbc3=%d",
                   fb_c[0], fb_c[1], fb_c[2], fb_c[3]);
        end
        if ($test$plusargs("fe3")) begin
          automatic int unsigned c1=0,c2=0,c3=0,c4=0,c5=0;
          automatic int unsigned p1=0,p2=0,p3=0,p4=0,p5=0;
          for (int i = 0; i < FE3_H; i++) begin
            c1 += int'(fe3_h_r1[i]); c2 += int'(fe3_h_r2[i]); c3 += int'(fe3_h_r3[i]);
            c4 += int'(fe3_h_ib[i]); c5 += int'(fe3_h_ds[i]);
            if (p1 < 1 && c1*2 >= fe3_n) p1 = i;
            if (p2 < 1 && c2*2 >= fe3_n) p2 = i;
            if (p3 < 1 && c3*2 >= fe3_n) p3 = i;
            if (p4 < 1 && c4*2 >= fe3_n) p4 = i;
            if (p5 < 1 && c5*2 >= fe3_n) p5 = i;
          end
          $display("[fe3] n=%0d timeout=%0d | mean: R1=%0d.%02d R2=%0d.%02d R3=%0d.%02d ibuf=%0d.%02d disp=%0d.%02d (milli)",
                   fe3_n, fe3_to,
                   (fe3_sum_r1*1000/fe3_n)/1000, ((fe3_sum_r1*1000/fe3_n)%1000)/10,
                   (fe3_sum_r2*1000/fe3_n)/1000, ((fe3_sum_r2*1000/fe3_n)%1000)/10,
                   (fe3_sum_r3*1000/fe3_n)/1000, ((fe3_sum_r3*1000/fe3_n)%1000)/10,
                   (fe3_sum_ib*1000/fe3_n)/1000, ((fe3_sum_ib*1000/fe3_n)%1000)/10,
                   (fe3_sum_ds*1000/fe3_n)/1000, ((fe3_sum_ds*1000/fe3_n)%1000)/10);
          $display("[fe3] p50: R1=%0d R2=%0d R3=%0d ibuf=%0d disp=%0d | win-cycles: f1_hold=%0d f3_pend=%0d f2stall=%0d noid@redir=%0d redir_pend=%0d | flushall=%0d hold_fa=%0d hold_misp=%0d nordy=%0d",
                   p1, p2, p3, p4, p5, fe3_w_hold, fe3_w_pend3, fe3_w_f2stall, fe3_w_noid, fe3_w_rpend, fe3_w_fa, fe3_w_hold_fa, fe3_w_hold_mp, fe3_w_nordy);
          $display("[fe3] hist R1=%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,16+",
                   fe3_h_r1[0],fe3_h_r1[1],fe3_h_r1[2],fe3_h_r1[3],fe3_h_r1[4],fe3_h_r1[5],fe3_h_r1[6],fe3_h_r1[7],
                   fe3_h_r1[8],fe3_h_r1[9],fe3_h_r1[10],fe3_h_r1[11],fe3_h_r1[12],fe3_h_r1[13],fe3_h_r1[14],fe3_h_r1[15]);
          $display("[fe3] hist ibuf=%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,16+",
                   fe3_h_ib[0],fe3_h_ib[1],fe3_h_ib[2],fe3_h_ib[3],fe3_h_ib[4],fe3_h_ib[5],fe3_h_ib[6],fe3_h_ib[7],
                   fe3_h_ib[8],fe3_h_ib[9],fe3_h_ib[10],fe3_h_ib[11],fe3_h_ib[12],fe3_h_ib[13],fe3_h_ib[14],fe3_h_ib[15]);
          $display("[fe3] hist disp=%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,16+",
                   fe3_h_ds[0],fe3_h_ds[1],fe3_h_ds[2],fe3_h_ds[3],fe3_h_ds[4],fe3_h_ds[5],fe3_h_ds[6],fe3_h_ds[7],
                   fe3_h_ds[8],fe3_h_ds[9],fe3_h_ds[10],fe3_h_ds[11],fe3_h_ds[12],fe3_h_ds[13],fe3_h_ds[14],fe3_h_ds[15]);
        end
        if ($test$plusargs("wh2"))
        $display("[wh2] noissue=%0d robempty=%0d ne=%0d (rob_avg_milli=%0d <=3=%0d 4-7=%0d 8-31=%0d 32-127=%0d 128+=%0d hi200=%0d disp=%0d redir=%0d) | struct=%0d redir_cyc=%0d flush=%0d unk=%0d\n[wh2]   part: alu=%0d(md-stall=%0d) md=%0d(%0d) br=%0d(%0d) fp=%0d(%0d) mem=%0d(%0d)  [ok=括号内为 issue_ready 拉低]\n[wh2]   split: alu 全就绪=%0d / 纯依赖=%0d ; mem 全就绪=%0d / 纯依赖=%0d",
                 w2_noissue, w2_robempty, w2_ne, (w2_ne == 0) ? 0 : int'(w2_ne_sum_rob / w2_ne * 1000),
                 w2_ne_lo, w2_ne_b1, w2_ne_b2, w2_ne_b3, w2_ne_b4, w2_ne_hi, w2_ne_disp, w2_ne_redir, w2_struct, w2_st_redir, w2_st_flush, w2_st_unk,
                 w2_p_alu, w2_pr_alu, w2_p_md, w2_pr_md, w2_p_br, w2_pr_br, w2_p_fp, w2_pr_fp, w2_p_mem, w2_pr_mem, w2_so_alu, w2_dp_alu, w2_so_mem, w2_dp_mem);
        if ($test$plusargs("fe_probe"))
        $display("[cat] a_slots: 2slot_ok n=%0d uops=%0d | 3rd+ n=%0d uops=%0d | same_off n=%0d uops=%0d",
                 dd_s2_n, dd_s2_u, dd_s3_n, dd_s3_u, dd_same_n, dd_same_u);
        if ($test$plusargs("fe_probe"))
        $display("[cat] cond_a12: A1_stale n=%0d uops=%0d | A2_cold n=%0d uops=%0d",
                 dd_a1_n, dd_a1_u, dd_a2_n, dd_a2_u);
        if ($test$plusargs("fe_probe"))
        $display("[cat] cond_ab: A(pred_taken,tgt_wrong) n=%0d uops=%0d | B(pred_nt) n=%0d uops=%0d",
                 dd_ca_n, dd_ca_u, dd_cb_n, dd_cb_u);
        if ($test$plusargs("fe_probe"))
        $display("[cat] tgt_split: cond n=%0d uops=%0d | jal n=%0d uops=%0d | jalr n=%0d uops=%0d | ret n=%0d uops=%0d",
                 dd_tgt_cond_n, dd_tgt_cond_u, dd_tgt_jal_n, dd_tgt_jal_u,
                 dd_tgt_jalr_n, dd_tgt_jalr_u, dd_tgt_ret_n, dd_tgt_ret_u);
        if ($test$plusargs("fe_probe"))
        $display("[cat] ubtb_churn: del_cyc=%0d soft_del=%0d train_wr_cyc=%0d",
                 dd_ubtb_del, dd_ubtb_softdel, dd_ubtb_wr);
        if ($test$plusargs("fe_probe"))
        $display("[cat] pend_dist: cyc=%0d episodes=%0d avg=%.2f hist(1/2/3-4/5-8/>8)=%0d/%0d/%0d/%0d/%0d",
                 dd_pend_cyc, dd_pend_epi,
                 (dd_pend_epi != 0) ? (1.0*dd_pend_sum/dd_pend_epi) : 0.0,
                 dd_pend_h[0], dd_pend_h[1], dd_pend_h[2], dd_pend_h[3], dd_pend_h[4]);
        if ($test$plusargs("fe_probe"))
        $display("[cat] f3_pcmis_split: own_snap=%0d real_loss=%0d (next_line=%0d)",
                 dd_f3_pcmis_own, dd_f3_pcmis_loss, dd_f3_pcmis_next);
        $display("[cat] f3_align: grp_cycles=%0d ok=%0d novalid=%0d pcmis=%0d latown=%0d fault=%0d busy=%0d redirpend=%0d",
                 dd_f3_grp_cyc, dd_f3_ok, dd_f3_novalid, dd_f3_pcmis,
                 dd_f3_latown, dd_f3_fault, dd_f3_busy, dd_f3_redirpend);
        $display("[cat] structure: ftq_groups=%0d f1_taken_cycles=%0d meta_upd=%0d | bpu_dbg ubtb_hit=%0d ftb_hit=%0d tage_misp=%0d ittage_misp=%0d",
                 dd_ftq_alloc, dd_f1_taken_cyc, dd_meta_upd,
                 u_dut.u_core.bpu_dbg_ubtb_hit, u_dut.u_core.bpu_dbg_ftb_hit,
                 u_dut.u_core.bpu_dbg_tage_mispred, u_dut.u_core.bpu_dbg_ittage_mispred);
      end
    end
`endif

    if (dump_path != "") begin
      int fd = $fopen(dump_path, "w");
      if (fd == 0) $display("[tb] WARN: 无法写 dump 文件 %s", dump_path);
      else begin
        // peek_idx 是 RAM 内的字下标（BASE 相对），从镜像首字开始扫到窗口末尾
        for (int unsigned i = int'((img_base_q - RAM_BASE) / 8); i < MEM_WORDS; i++) begin
          peek_idx = i;
          #1;
          if (peek_data != 64'd0)
            $fwrite(fd, "%016x %016x\n", RAM_BASE + 8 * longint'(i), peek_data);
        end
        $fclose(fd);
      end
    end

    if (!$value$plusargs("result=%s", res_path)) res_path = "result.json";

    pass = tb_core_finish(
        (fin_reason == "tohost") ? 1 : 0,
        longint'(cycle_q),
        longint'(retired_q),
        longint'(retire_events_q),
        longint'(tohost_val_q),
        (tohost_hit_q != 1'b0) ? 1 : 0,
        longint'(tohost_cycle_q),
        longint'(dut_mcause),
        fin_reason,
        uart_q,
        trace_path,
        res_path);

    if (pass != 0) begin
      if ($test$plusargs("trap_dbg")) begin
        automatic longint unsigned pm = u_ram.mem[(64'h800083c0 - 64'h80000000) >> 3];
        automatic longint unsigned pt = u_ram.mem[(64'h80010348 - 64'h80000000) >> 3];
        automatic longint unsigned fo = u_ram.mem[(64'h80010338 - 64'h80000000) >> 3];
        $display("[SIG] Mtrap_sig=0x%0h trap_sigptr=0x%0h delta=%0d final_off=%0d",
                 pm, pt, pm - pt, fo);
      end
      $fatal(1, "[tb] FAIL reason=%s tohost=%0d cycles=%0d retired=%0d",
             fin_reason, tohost_val_q, cycle_q, retired_q);
    end

    $finish;
  endtask

  // ---------------------------------------------------------------------------
  // 死锁状态快照（watchdog 调用）：一行一个子系统，进 sim.log，CI 可直接 grep
  //
  // 目的：a) 证明"卡住"不是低 IPC —— 停滞窗口内 f2/l1i/ibuf/ftq 全为静止态；
  //       b) 一眼区分 前端冻结（f1 不接收 / f2 不发 L1I 请求）与 后端堵死
  //          （rob_count 满、lsu barrier 未完成）；
  //       c) 给出 last_retire_pc：配合 `objdump -d` 就能定位卡在谁的下一拍。
  // 只在真核 wrapper（QY_REAL_DUT）下有 u_core 层次；stub 构建退化为通用信息。
  // ---------------------------------------------------------------------------
`ifdef QY_REAL_DUT
  // ---- F-2 探针：每拍环形记录（不改变 DUT；只读层次信号）------------------
  initial begin
    f2_en = $test$plusargs("f2probe");
    exsys_en = $test$plusargs("exsys_dbg");
    for (int k = 0; k < 64; k++) begin ifr_v[k] = 1'b0; ifr_tag[k] = 8'd0; end
    f2_from = 0;
    void'($value$plusargs("f2_from=%d", f2_from));
    f2_early_done = 1'b0;
  end
  always_ff @(posedge clk) begin
    if (rst_n && f2_en) begin
      f2_h_ret[cycle_q[5:0]]   <= |retire_vec_valid;
      f2_h_flush[cycle_q[5:0]] <= u_dut.u_core.flush_valid;
      f2_h_ftag[cycle_q[5:0]]  <= u_dut.u_core.flush_tag;
      f2_h_wb8v[cycle_q[5:0]]  <= u_dut.u_core.wb8_valid;
      for (int k = 0; k < 8; k++)
        f2_h_wb8t[cycle_q[5:0]][k] <= u_dut.u_core.wb8_tag[k];
      f2_h_iss[cycle_q[5:0]]   <= u_dut.u_core.issue_valid;
      f2_h_gr[cycle_q[5:0]]    <= u_dut.u_core.u_issue_top.grant_masked;
      f2_h_rdy[cycle_q[5:0]]   <= u_dut.u_core.issue_ready;
    end
  end
  always_ff @(posedge clk) begin
    if (rst_n && exsys_en) begin
      for (int p = 0; p < $size(u_dut.u_core.u_issue_top.u_iq.u_br.issue_fire); p++)
        if (u_dut.u_core.u_issue_top.u_iq.u_br.issue_fire[p]) begin
          for (int k = 63; k > 0; k--) begin
            ifr_v[k]   <= ifr_v[k-1];
            ifr_tag[k] <= ifr_tag[k-1];
          end
          ifr_v[0]   <= 1'b1;
          ifr_tag[0] <= u_dut.u_core.u_issue_top.u_iq.u_br.rt_q[
                          u_dut.u_core.u_issue_top.u_iq.u_br.sel_idx[p]];
        end
    end
  end

  // ---- DTLB 命中项权限（SIM-only，`+dtlb_dbg`）：只关心 U 页测试的两个 VA ----
  always_ff @(posedge clk) begin
    if (rst_n && $test$plusargs("dtlb_dbg")) begin
      for (int l = 0; l < 3; l++) begin
        automatic logic [VA_W-1:0] va = u_dut.u_core.u_mmu_top.u_dtlb.req_va_i[l];
        if (u_dut.u_core.u_mmu_top.u_dtlb.req_valid_i[l] &&
            ((va[VA_W-1:12] == 28'h140009) || (va[VA_W-1:12] == 28'h140809)))
          $display("[DTLBHIT] cyc=%0d lane=%0d va=0x%0h perm=%b hitperm=%b fault=%0d cause=%0d acc=%b priv=%0d sum=%b",
                   cycle_q, l, va,
                   u_dut.u_core.u_mmu_top.u_dtlb.resp_perm_o[l],
                   u_dut.u_core.u_mmu_top.u_dtlb.hit_perm[l],
                   u_dut.u_core.u_mmu_top.u_dtlb.resp_fault_o[l],
                   u_dut.u_core.u_mmu_top.u_dtlb.resp_cause_o[l],
                   u_dut.u_core.u_mmu_top.u_dtlb.req_acc_i[l],
                   u_dut.u_core.u_mmu_top.u_dtlb.i_priv,
                   u_dut.u_core.u_mmu_top.u_dtlb.i_mstatus_sum);
      end
    end
  end

  // ---- DTLB/存储权限监视（SIM-only，`+dtlb_dbg`）---------------------------
  always_ff @(posedge clk) begin
    if (rst_n && $test$plusargs("dtlb_dbg")) begin
      for (int l = 0; l < 2; l++) begin
        if (u_dut.u_core.u_lsu.issue_valid_i[l] &&
            u_dut.u_core.u_lsu.issue_uop_i[l].pc == 32'h800020f8)
          $display("[DTLBQ] cyc=%0d lane=%0d st=%b nc=%b localf=%b blkf=%b pmpf=%b need=%b ok=%b flt=%b cause=%0d",
                   cycle_q, l, u_dut.u_core.u_lsu.issue_uop_i[l].is_store,
                   u_dut.u_core.u_lsu.cand_nc_va[l],
                   u_dut.u_core.u_lsu.cand_local_fault[l],
                   u_dut.u_core.u_lsu.cand_nc_blk_f[l],
                   u_dut.u_core.u_lsu.cand_pmp_f[l],
                   u_dut.u_core.u_lsu.tlb_need[l],
                   u_dut.u_core.u_lsu.tlb_ok[l],
                   u_dut.u_core.u_lsu.tlb_fault[l],
                   u_dut.u_core.u_lsu.tlb_cause[l]);
      end
      if (u_dut.u_core.mmu_dtlb_resp_valid[2] &&
          ((u_dut.u_core.mmu_dtlb_resp_tval[2][VA_W-1:12] == 28'h140009) ||
           (u_dut.u_core.mmu_dtlb_resp_tval[2][VA_W-1:12] == 28'h140809)))
        $display("[DRESP2] cyc=%0d tval=0x%0h usefill=%b usehit=%b useflt=%b fperm=%b hitperm=%b selacc=%b reqacc=%b sum=%b pteok=%b xfault=%0d fault=%0d cause=%0d",
                 cycle_q, u_dut.u_core.mmu_dtlb_resp_tval[2],
                 u_dut.u_core.u_mmu_top.u_dtlb.use_fill[2],
                 u_dut.u_core.u_mmu_top.u_dtlb.use_hit[2],
                 u_dut.u_core.u_mmu_top.u_dtlb.use_fault[2],
                 u_dut.u_core.u_mmu_top.u_dtlb.fill_entry_i.perm,
                 u_dut.u_core.u_mmu_top.u_dtlb.hit_perm[2],
                 u_dut.u_core.u_mmu_top.u_dtlb.sel_acc[2],
                 u_dut.u_core.u_mmu_top.u_dtlb.req_acc_i[2],
                 u_dut.u_core.u_mmu_top.u_dtlb.i_mstatus_sum,
                 u_dut.u_core.u_mmu_top.u_dtlb.hit_pte_ok[2],
                 u_dut.u_core.u_mmu_top.u_dtlb.xlate_fault[2],
                 u_dut.u_core.mmu_dtlb_resp_fault[2], u_dut.u_core.mmu_dtlb_resp_cause[2]);
      for (int l = 0; l < 2; l++)
        if (u_dut.u_core.mmu_dtlb_resp_valid[l])
          $display("[DTLBR] cyc=%0d lane=%0d pa=0x%0h perm=%b fault=%0d cause=%0d",
                   cycle_q, l, u_dut.u_core.mmu_dtlb_resp_pa[l],
                   u_dut.u_core.mmu_dtlb_resp_perm[l],
                   u_dut.u_core.mmu_dtlb_resp_fault[l],
                   u_dut.u_core.mmu_dtlb_resp_cause[l]);
    end
  end

  // ---------------------------------------------------------------------------
  // PV probe（SIM-only，`+pvprobe`）：m3_pte_visibility S7d 红点的定向探针。
  //   跟踪 NC store 的完整错误链：SQ drain（dr_nc/dr_nc_done_own）→ LSU nc_path
  //   （req/done/err）→ L2 NC 引擎（NC_AR/NC_AW/NC_B/NC_RSP）→ AXI B 响应
  //   （awaddr/bresp）→ LSU 注入（ncs_err_q → cause 7）。
  bit pvprobe_en;
  initial pvprobe_en = $test$plusargs("pvprobe");
  always_ff @(posedge clk) begin
    if (rst_n && pvprobe_en && cycle_q > 3000 && cycle_q < 5400) begin
      // LSU SQ drain / nc store 选择
      if (u_dut.u_core.u_lsu.dr_v)
        $display("[PV] cyc=%0d dr_v idx=%0d nc=%b pair=%b part=%b fault=%b pa=0x%0h",
                 cycle_q, u_dut.u_core.u_lsu.sq_dr_i, u_dut.u_core.u_lsu.dr_nc,
                 u_dut.u_core.u_lsu.dr_pair, u_dut.u_core.u_lsu.dr_part,
                 u_dut.u_core.u_lsu.sq_dr_entry.fault,
                 u_dut.u_core.u_lsu.dr_pa);
      // LSU nc_path 状态机（u_nc）
      if (u_dut.u_core.u_lsu.u_nc.req_valid_i ||
          u_dut.u_core.u_lsu.u_nc.st_q != 3'd0)
        $display("[PV] cyc=%0d ncpath st=%0d store=%b pa=0x%0h off=%0d nb=%0d l2v=%b l2rdy=%b type=%0d id=%0d wdata=0x%0h",
                 cycle_q, u_dut.u_core.u_lsu.u_nc.st_q,
                 u_dut.u_core.u_lsu.u_nc.is_store_q,
                 u_dut.u_core.u_lsu.u_nc.addr_q,
                 u_dut.u_core.u_lsu.u_nc.off_q,
                 u_dut.u_core.u_lsu.u_nc.nbytes_q,
                 u_dut.u_core.u_lsu.u_nc.l2_req_valid_o,
                 u_dut.u_core.u_lsu.u_nc.l2_req_ready_i,
                 u_dut.u_core.u_lsu.u_nc.l2_req_type_o,
                 u_dut.u_core.u_lsu.u_nc.l2_req_id_o,
                 u_dut.u_core.u_lsu.u_nc.wdata_q);
      // L2 NC 引擎（openpif_l2.sv 内 u_nc）
      if (u_dut.u_core.u_l2_top.u_l2.u_nc.st_q != 3'd0 ||
          u_dut.u_core.u_l2_top.u_l2.u_nc.req_valid_i)
        $display("[PV] cyc=%0d l2nc st=%0d addr=0x%0h id=%0d strb=%02h wdata=0x%0h",
                 cycle_q, u_dut.u_core.u_l2_top.u_l2.u_nc.st_q,
                 u_dut.u_core.u_l2_top.u_l2.u_nc.addr_q,
                 u_dut.u_core.u_l2_top.u_l2.u_nc.id_q,
                 u_dut.u_core.u_l2_top.u_l2.u_nc.wstrb_q,
                 u_dut.u_core.u_l2_top.u_l2.u_nc.wdata_q);
      // AXI B 通道（awaddr / resp）
      if (m_bvalid || (m_awvalid && m_awaddr[63:24] != 0))
        $display("[PV] cyc=%0d B id=%0d resp=%0d awid=%0d awaddr=0x%0h awlen=%0d wlast=%b",
                 cycle_q, m_bid, m_bresp, m_awid, m_awaddr, m_awlen, m_wlast);
      // LSU 完成 / 注入
      if (u_dut.u_core.u_lsu.nc_done_v || u_dut.u_core.u_lsu.ncs_v_q ||
          u_dut.u_core.u_lsu.dr_nc_done_own)
        $display("[PV] cyc=%0d done v=%b store=%b err=%b idx=%0d tag=%0d dr_own=%b ncs_v=%b ncs_err=%b",
                 cycle_q, u_dut.u_core.u_lsu.nc_done_v,
                 u_dut.u_core.u_lsu.nc_done_store,
                 u_dut.u_core.u_lsu.nc_done_err,
                 u_dut.u_core.u_lsu.nc_done_idx,
                 u_dut.u_core.u_lsu.nc_done_tag,
                 u_dut.u_core.u_lsu.dr_nc_done_own,
                 u_dut.u_core.u_lsu.ncs_v_q,
                 u_dut.u_core.u_lsu.ncs_err_q);
      // 异常注入（cause 7 路径）
      if (u_dut.u_core.u_lsu.exc_valid_o[0] || u_dut.u_core.u_lsu.exc_valid_o[1])
        $display("[PV] cyc=%0d EXC l0=%b c0=%0d t0=0x%0h l1=%b c1=%0d t1=0x%0h",
                 cycle_q, u_dut.u_core.u_lsu.exc_valid_o[0],
                 u_dut.u_core.u_lsu.exc_cause_o[0], u_dut.u_core.u_lsu.exc_tval_o[0],
                 u_dut.u_core.u_lsu.exc_valid_o[1],
                 u_dut.u_core.u_lsu.exc_cause_o[1], u_dut.u_core.u_lsu.exc_tval_o[1]);
      // ---- PTW 走查（u_ptw_d = DTLB walker；u_ptw_i = ITLB walker）----
      if (u_dut.u_core.u_mmu_top.u_ptw_d.st_q != 3'd0 ||
          u_dut.u_core.u_mmu_top.u_ptw_i.st_q != 3'd0)
        $display("[PV] cyc=%0d PTWd st=%0d lvl=%0d va=0x%0h pteaddr=0x%0h pte=0x%0h | PTWi st=%0d lvl=%0d",
                 cycle_q, u_dut.u_core.u_mmu_top.u_ptw_d.st_q,
                 u_dut.u_core.u_mmu_top.u_ptw_d.level_q,
                 u_dut.u_core.u_mmu_top.u_ptw_d.va_q,
                 u_dut.u_core.u_mmu_top.u_ptw_d.pte_addr_q,
                 u_dut.u_core.u_mmu_top.u_ptw_d.pte_q,
                 u_dut.u_core.u_mmu_top.u_ptw_i.st_q,
                 u_dut.u_core.u_mmu_top.u_ptw_i.level_q);
      // PTW 的 PTE 访存口（req/rsp）
      if (u_dut.u_core.u_mmu_top.u_ptw_d.mem_req_valid_o ||
          u_dut.u_core.u_mmu_top.dw_mem_rsp_valid ||
          u_dut.u_core.u_mmu_top.iw_mem_rsp_valid)
        $display("[PV] cyc=%0d PTWire dv=%b pa=0x%0h amo=%b | rspv_d=%b rspv_i=%b rspe_d=%b rspe_i=%b",
                 cycle_q, u_dut.u_core.u_mmu_top.u_ptw_d.mem_req_valid_o,
                 u_dut.u_core.u_mmu_top.u_ptw_d.mem_req_pa_o,
                 u_dut.u_core.u_mmu_top.u_ptw_d.mem_req_amo_o,
                 u_dut.u_core.u_mmu_top.dw_mem_rsp_valid,
                 u_dut.u_core.u_mmu_top.iw_mem_rsp_valid,
                 u_dut.u_core.u_mmu_top.ptw_rsp_err_i || u_dut.u_core.u_mmu_top.dw_mem_rsp_valid,
                 u_dut.u_core.u_mmu_top.iw_mem_rsp_valid);
      // DTLB 翻译结果（lane0/1）+ L2 TLB 命中
      if (u_dut.u_core.mmu_dtlb_resp_valid[0] || u_dut.u_core.mmu_dtlb_resp_valid[1])
        $display("[PV] cyc=%0d DTRESP l0v=%b l1v=%b pa0=0x%0h fa0=%0d c0=%0d pa1=0x%0h fa1=%0d c1=%0d",
                 cycle_q, u_dut.u_core.mmu_dtlb_resp_valid[0],
                 u_dut.u_core.mmu_dtlb_resp_valid[1],
                 u_dut.u_core.mmu_dtlb_resp_pa[0],
                 u_dut.u_core.mmu_dtlb_resp_fault[0],
                 u_dut.u_core.mmu_dtlb_resp_cause[0],
                 u_dut.u_core.mmu_dtlb_resp_pa[1],
                 u_dut.u_core.mmu_dtlb_resp_fault[1],
                 u_dut.u_core.mmu_dtlb_resp_cause[1]);
      // menvcfg.PBMTE / ADUE（PTW 叶子 PBMT 判定的门控）
      if (u_dut.u_core.u_mmu_top.u_ptw_d.st_q != 3'd0)
        $display("[PV] cyc=%0d CFG pbmte=%b adue=%b", cycle_q,
                 u_dut.u_core.u_mmu_top.u_ptw_d.i_menvcfg_pbmte,
                 u_dut.u_core.u_mmu_top.u_ptw_d.i_menvcfg_adue);
      // DTLB miss（引擎受理）
      if (u_dut.u_core.u_mmu_top.dtlb_miss_valid || u_dut.u_core.u_mmu_top.itlb_miss_valid)
        $display("[PV] cyc=%0d MISS d=%b va=0x%0h i=%b va=0x%0h eng=%0d",
                 cycle_q, u_dut.u_core.u_mmu_top.dtlb_miss_valid,
                 u_dut.u_core.u_mmu_top.dtlb_miss_va,
                 u_dut.u_core.u_mmu_top.itlb_miss_valid,
                 u_dut.u_core.u_mmu_top.itlb_miss_va,
                 u_dut.u_core.u_mmu_top.eng_state_q);
    end
  end

  // ---- 冲刷源监视（SIM-only，`+flush_dbg`）---------------------------------
  int unsigned flush_seen = 0;
  always_ff @(posedge clk) begin
    if (rst_n && $test$plusargs("flush_dbg") &&
        (u_dut.u_core.exec_redirect_valid || u_dut.u_core.issue_flush_valid) &&
        cycle_q > 2000 && flush_seen < 40) begin
      $display("[FLSH] cyc=%0d exec=%b pc=0x%0h iflush=%b tag=%0d",
               cycle_q, u_dut.u_core.exec_redirect_valid,
               u_dut.u_core.exec_redirect_pc, u_dut.u_core.issue_flush_valid,
               u_dut.u_core.issue_flush_tag);
      flush_seen <= flush_seen + 1;
    end
  end

  // ---- ITLB 取指故障监视（SIM-only，`+itlb_dbg`）--------------------------
  always_ff @(posedge clk) begin
    if (rst_n && $test$plusargs("itlb_dbg") &&
        u_dut.u_core.u_fetch_top.itlb_resp_fault_i != 2'd0)
      $display("[ITLB] cyc=%0d va=0x%0h perm=%b fperm=%b fault=%0d cause=%0d walk_fault=%b fill_v=%b miss_v=%b satp=%0h prv=%0d sum=%b",
               cycle_q, u_dut.u_core.u_fetch_top.itlb_req_va_o,
               u_dut.u_core.u_fetch_top.itlb_resp_perm_i,
               u_dut.u_core.u_mmu_top.u_itlb.fill_entry_i.perm,
               u_dut.u_core.u_fetch_top.itlb_resp_fault_i,
               u_dut.u_core.itlb_resp_cause,
               u_dut.u_core.u_mmu_top.u_itlb.fault_valid_i,
               u_dut.u_core.u_mmu_top.u_itlb.fill_valid_i,
               u_dut.u_core.u_mmu_top.u_itlb.miss_valid_o,
               u_dut.u_core.csr_satp, u_dut.u_core.trap_prv,
               u_dut.u_core.csr_mstatus[18]);
  end

  // ---- LSU 异常传播（SIM-only，`+dtlb_dbg`）--------------------------------
  always_ff @(posedge clk) begin
    if (rst_n && $test$plusargs("dtlb_dbg")) begin
      for (int l = 0; l < 2; l++)
        if (u_dut.u_core.u_lsu.exc_valid_o[l] &&
            ((u_dut.u_core.u_lsu.exc_tval_o[l][VA_W-1:12] == 28'h140009) ||
             (u_dut.u_core.u_lsu.exc_tval_o[l][VA_W-1:12] == 28'h140809)))
          $display("[LEXC] cyc=%0d lane=%0d cause=%0d tval=0x%0h m1v=%b m1f=%b",
                   cycle_q, l, u_dut.u_core.u_lsu.exc_cause_o[l],
                   u_dut.u_core.u_lsu.exc_tval_o[l],
                   u_dut.u_core.u_lsu.m1_vld[l],
                   u_dut.u_core.u_lsu.m1_exc[l]);
      if (u_dut.u_core.retire_exc_valid &&
          ((u_dut.u_core.retire_exc_tval[VA_W-1:12] == 28'h140009) ||
           (u_dut.u_core.retire_exc_tval[VA_W-1:12] == 28'h140809)))
        $display("[REXC] cyc=%0d cause=%0d tval=0x%0h epc=0x%0h rob_v=%b rob_tag=%0d",
                 cycle_q, u_dut.u_core.retire_exc_cause,
                 u_dut.u_core.retire_exc_tval, u_dut.u_core.retire_exc_epc,
                 u_dut.u_core.u_rename_top.u_rob.exc_det_v_q,
                 u_dut.u_core.u_rename_top.u_rob.exc_det_tag_q);
    end
  end

  // ---- trap signature 写监视（SIM-only，`+sig_watch`）----------------------
  always_ff @(posedge clk) begin
    if (rst_n && $test$plusargs("sig_watch") &&
        u_dut.u_core.u_lsu.u_l1d.st_valid_i && u_dut.u_core.u_lsu.u_l1d.st_ready_o &&
        u_dut.u_core.u_lsu.u_l1d.st_pa_i[63:8] == 56'h0_0000_0000_800083)
      $display("[SIGW] cyc=%0d pa=0x%0h be=0x%04h data=0x%032h",
               cycle_q, u_dut.u_core.u_lsu.u_l1d.st_pa_i,
               u_dut.u_core.u_lsu.u_l1d.st_be_i, u_dut.u_core.u_lsu.u_l1d.st_data_i);
  end

  // ---- 通用 trap 追踪（SIM-only，`+trap_dbg`）------------------------------
  int trap_dly = 0;
  always_ff @(posedge clk) begin
    if (rst_n && $test$plusargs("trap_dbg")) begin
      if (u_dut.u_core.trap_valid) begin
        $display("[TRAP] cyc=%0d epc=0x%0h cause=%0d intr=%b vec=0x%0h prv=%0d satp=0x%0h mstatus=0x%0h",
                 cycle_q, u_dut.u_core.trap_epc, u_dut.u_core.trap_cause,
                 u_dut.u_core.trap_intr, u_dut.u_core.trap_vector64,
                 u_dut.u_core.trap_prv, u_dut.u_core.csr_satp, u_dut.u_core.csr_mstatus);
        trap_dly <= 3;
      end else if (trap_dly > 0) begin
        $display("[TRAP+] cyc=%0d mepc=0x%0h sepc=0x%0h mcause=0x%0h scause=0x%0h mstatus=0x%0h",
                 cycle_q, u_dut.u_core.csr_mepc, u_dut.u_core.csr_sepc,
                 u_dut.u_core.csr_mcause, u_dut.u_core.csr_scause, u_dut.u_core.csr_mstatus);
        trap_dly <= trap_dly - 1;
      end
    end
  end

  // ---- I-212 定向探针（SIM-only，`+stprobe=<hex pa>`）----------------------
  //   跟踪指定 16 B 字在 L1D 里的"血统"：LSU drain 数据/BE、tag 比较与 RMW 发射、
  //   实际写阵列的合并字、fill 写入、以及 8 个 way 该 dword 的内容变化。
  //   目的：确认 8B store 后紧跟的 1B store（data=0）是否真的写进了阵列，以及
  //   后续 fill/eviction/refill 是否把旧值写回。
  longint unsigned stp_pa;
  bit              stp_en, stp_init;
  logic [8:0]      stp_dwa;          // {set[6:0], word[1:0]}
  logic [155:0]    stp_last [8];
  initial begin
    stp_en   = $test$plusargs("stprobe") && $value$plusargs("stprobe=%h", stp_pa);
    stp_init = 1'b0;
    stp_dwa  = {stp_pa[12:6], stp_pa[5:4]};
  end
  function automatic logic [155:0] stp_mem_rd(input int way);
    case (way)
      0: stp_mem_rd = u_dut.u_core.u_lsu.u_l1d.u_data.g_way[0].u_way.mem[stp_dwa];
      1: stp_mem_rd = u_dut.u_core.u_lsu.u_l1d.u_data.g_way[1].u_way.mem[stp_dwa];
      2: stp_mem_rd = u_dut.u_core.u_lsu.u_l1d.u_data.g_way[2].u_way.mem[stp_dwa];
      3: stp_mem_rd = u_dut.u_core.u_lsu.u_l1d.u_data.g_way[3].u_way.mem[stp_dwa];
      4: stp_mem_rd = u_dut.u_core.u_lsu.u_l1d.u_data.g_way[4].u_way.mem[stp_dwa];
      5: stp_mem_rd = u_dut.u_core.u_lsu.u_l1d.u_data.g_way[5].u_way.mem[stp_dwa];
      6: stp_mem_rd = u_dut.u_core.u_lsu.u_l1d.u_data.g_way[6].u_way.mem[stp_dwa];
      7: stp_mem_rd = u_dut.u_core.u_lsu.u_l1d.u_data.g_way[7].u_way.mem[stp_dwa];
      default: stp_mem_rd = '0;
    endcase
  endfunction
  always @(posedge clk) begin
    logic [155:0] stp_cur;
    if (rst_n && stp_en && !fin_q) begin
      if (u_dut.u_core.u_lsu.dr_v &&
          ((u_dut.u_core.u_lsu.dr_pa >> 4) == (stp_pa >> 4)))
        $display("[stp] DR   c=%0d pa=%016x data=%016x be=%04x l1d=%0b if_q=%0b v=%0b r=%0b done=%0b miss=%0b",
                 cycle_q, u_dut.u_core.u_lsu.dr_pa, u_dut.u_core.u_lsu.dr_data,
                 u_dut.u_core.u_lsu.dr_bemask[15:0], u_dut.u_core.u_lsu.dr_l1d,
                 u_dut.u_core.u_lsu.st_if_q, u_dut.u_core.u_lsu.l1d_st_v,
                 u_dut.u_core.u_lsu.l1d_st_r, u_dut.u_core.u_lsu.l1d_st_done,
                 u_dut.u_core.u_lsu.l1d_st_miss);
      for (int l = 0; l < 2; l++) begin
        if (u_dut.u_core.u_lsu.m1_vld[l] && u_dut.u_core.u_lsu.op_m1[l].is_store &&
            ((u_dut.u_core.u_lsu.op_m1[l].va >> 4) == (stp_pa >> 4)))
          $display("[stp] M1S  c=%0d l=%0d va=%016x pa=%016x nb=%0d sd=%016x nc=%0b fault=%0b tag=%0d",
                   cycle_q, l, u_dut.u_core.u_lsu.op_m1[l].va,
                   u_dut.u_core.u_lsu.op_m1[l].pa,
                   u_dut.u_core.u_lsu.op_m1[l].nbytes,
                   u_dut.u_core.u_lsu.op_m1[l].sdata,
                   u_dut.u_core.u_lsu.op_m1[l].nc,
                   u_dut.u_core.u_lsu.op_m1[l].fault,
                   u_dut.u_core.u_lsu.op_m1[l].rob_tag);
      end
      if (0) ;
      if (u_dut.u_core.u_lsu.u_l1d.cmp_st_q &&
          ((u_dut.u_core.u_lsu.u_l1d.cmp_st_pa_q >> 4) == (stp_pa >> 4)))
        $display("[stp] CMP  c=%0d way=%0d hit=%0b need=%0b go=%0b p1used=%0b ren1=%0b raddr=%0d wayb1=%0d pend=%0b fill=%0b wb=%0b hst=%0b",
                 cycle_q, u_dut.u_core.u_lsu.u_l1d.way_st,
                 u_dut.u_core.u_lsu.u_l1d.hit_st,
                 u_dut.u_core.u_lsu.u_l1d.st_rmw_need,
                 u_dut.u_core.u_lsu.u_l1d.st_rmw_go,
                 u_dut.u_core.u_lsu.u_l1d.port1_used,
                 u_dut.u_core.u_lsu.u_l1d.dat_rd_ren[1],
                 u_dut.u_core.u_lsu.u_l1d.dat_rd_raddr[1],
                 u_dut.u_core.u_lsu.u_l1d.dat_rd_way_b1,
                 u_dut.u_core.u_lsu.u_l1d.st_pend_q,
                 u_dut.u_core.u_lsu.u_l1d.fill_busy_q,
                 u_dut.u_core.u_lsu.u_l1d.wb_busy,
                 u_dut.u_core.u_lsu.u_l1d.st_hit_wr);
      if (u_dut.u_core.u_lsu.u_l1d.st_pend_wr &&
          (u_dut.u_core.u_lsu.u_l1d.st_pend_set_q == stp_pa[12:6]) &&
          (u_dut.u_core.u_lsu.u_l1d.st_pend_word_q == stp_pa[5:4]) &&
          (u_dut.u_core.u_lsu.u_l1d.st_pend_tag_q == 28'(stp_pa >> 12)))
        $display("[stp] PEND c=%0d set=%0d word=%0d way=%0d tag=%07x be=%04x data=%032x merge=%032x oldport=%032x drv=%0b drpa=%016x stpa=%016x",
                 cycle_q, u_dut.u_core.u_lsu.u_l1d.st_pend_set_q,
                 u_dut.u_core.u_lsu.u_l1d.st_pend_word_q,
                 u_dut.u_core.u_lsu.u_l1d.st_pend_way_q,
                 u_dut.u_core.u_lsu.u_l1d.st_pend_tag_q,
                 u_dut.u_core.u_lsu.u_l1d.st_pend_be_q,
                 u_dut.u_core.u_lsu.u_l1d.st_pend_data_q,
                 u_dut.u_core.u_lsu.u_l1d.st_merge,
                 u_dut.u_core.u_lsu.u_l1d.dat_rd_corr_w[1],
                 u_dut.u_core.u_lsu.dr_v, u_dut.u_core.u_lsu.dr_pa,
                 stp_pa);
      if (u_dut.u_core.u_lsu.u_l1d.l2_wr_valid_o &&
          u_dut.u_core.u_lsu.u_l1d.l2_wr_ready_i &&
          ((u_dut.u_core.u_lsu.u_l1d.l2_wr_pa_o >> 6) == (stp_pa >> 6)))
        $display("[stp] L2WR c=%0d pa=%016x data=%032x",
                 cycle_q, u_dut.u_core.u_lsu.u_l1d.l2_wr_pa_o,
                 u_dut.u_core.u_lsu.u_l1d.l2_wr_data_o);
      if (u_dut.u_core.u_lsu.u_l1d.l2_req_valid_o &&
          u_dut.u_core.u_lsu.u_l1d.l2_req_ready_i &&
          ((u_dut.u_core.u_lsu.u_l1d.l2_req_pa_o >> 6) == (stp_pa >> 6)))
        $display("[stp] L2RD c=%0d pa=%016x", cycle_q,
                 u_dut.u_core.u_lsu.u_l1d.l2_req_pa_o);
      if (u_dut.u_core.u_lsu.u_l1d.miss_any &&
          (u_dut.u_core.u_lsu.u_l1d.miss_set_sel == stp_pa[12:6]))
        $display("[stp] ALLOC c=%0d tag=%07x way=%0d vdirty=%0b tagword=%04x dq=%0b",
                 cycle_q, u_dut.u_core.u_lsu.u_l1d.miss_tag_sel,
                 u_dut.u_core.u_lsu.u_l1d.miss_way_sel,
                 u_dut.u_core.u_lsu.u_l1d.victim_dirty,
                 u_dut.u_core.u_lsu.u_l1d.tag_corr_data
                   [u_dut.u_core.u_lsu.u_l1d.miss_way_sel][3:0],
                 u_dut.u_core.u_lsu.u_l1d.dirty_q
                   [stp_pa[12:6]][u_dut.u_core.u_lsu.u_l1d.miss_way_sel]);
      if (u_dut.u_core.u_lsu.u_l1d.tag_wr_valid &&
          (u_dut.u_core.u_lsu.u_l1d.tag_wr_set == stp_pa[12:6]))
        $display("[stp] TAGWR c=%0d way=%0d word=%07x",
                 cycle_q, u_dut.u_core.u_lsu.u_l1d.tag_wr_way,
                 u_dut.u_core.u_lsu.u_l1d.tag_wr_word);
      if (u_dut.u_core.u_lsu.u_l1d.st_wr_valid_q &&
          (u_dut.u_core.u_lsu.u_l1d.st_wr_addr_q[11:5] == stp_pa[12:6]) &&
          (u_dut.u_core.u_lsu.u_l1d.st_wr_addr_q[1:0]  == stp_pa[5:4]))
        $display("[stp] WR   c=%0d addr=%03x data=%032x",
                 cycle_q, u_dut.u_core.u_lsu.u_l1d.st_wr_addr_q,
                 u_dut.u_core.u_lsu.u_l1d.st_wr_data_q);
      if (u_dut.u_core.u_lsu.u_l1d.fill_busy_q &&
          (u_dut.u_core.u_lsu.u_l1d.ms_set_q[0] == stp_pa[12:6]) &&
          (u_dut.u_core.u_lsu.u_l1d.fill_cnt_q == stp_pa[5:4]))
        $display("[stp] FILL c=%0d way=%0d tag=%06x data=%032x",
                 cycle_q, u_dut.u_core.u_lsu.u_l1d.ms_way_q[0],
                 u_dut.u_core.u_lsu.u_l1d.ms_tag_q[0],
                 u_dut.u_core.u_lsu.u_l1d.fill_buf_q
                   [u_dut.u_core.u_lsu.u_l1d.fill_cnt_q*128 +: 128]);
      for (int w = 0; w < 8; w++) begin
        stp_cur = stp_mem_rd(w);
        if (stp_init && (stp_cur != stp_last[w]))
          $display("[stp] MEM  c=%0d way=%0d data=%032x chk=%028x",
                   cycle_q, w, stp_cur[127:0], stp_cur[155:128]);
        stp_last[w] = stp_cur;
      end
      stp_init = 1'b1;
    end
  end

  task automatic f2_state_dump(input longint unsigned from, input string tag);
    automatic int hd;
    automatic logic [7:0] ht;
    $display("[tb] ===== F2 %s: cycle=%0d stall_from=%0d retire_events=%0d instret=%0d =====",
             tag, cycle_q, from, retire_events_q, dut_instret);
    hd = int'(u_dut.u_core.u_rename_top.u_rob.head_q);
    ht = u_dut.u_core.u_rename_top.u_rob.head_q[7:0];
    $display("[tb] F2 RET: ret_ready=%0b w1_hold=%0b ldq_cnt=%0d ldq_pop=%0b ldq_room=%0b ret_valid=%b ret_num=%0d retire_stall=%0b flush=%0b ftag=%0d",
             u_dut.u_core.ret_ready,
             u_dut.u_core.u_retire.w1_hold_q,
             u_dut.u_core.u_retire.ldq_cnt_q,
             u_dut.u_core.u_retire.ldq_pop,
             u_dut.u_core.u_retire.ldq_room,
             u_dut.u_core.ret_valid,
             u_dut.u_core.ret_num,
             u_dut.u_core.retire_stall,
             u_dut.u_core.flush_valid,
             u_dut.u_core.flush_tag);
    $display("[tb] F2 ROB: head=%0d tail=%0d count_q=%0d count=%0d",
             hd, u_dut.u_core.u_rename_top.u_rob.tail_q,
             u_dut.u_core.u_rename_top.u_rob.count_q,
             u_dut.u_core.u_rename_top.u_rob.count);
    for (int l = 0; l < 6; l++) begin
      automatic logic [7:0] t = ht + 8'(l);
      automatic logic [38:0] pcw = u_dut.u_core.u_rename_top.u_rob.pw_q[l].pc;
      $display("[tb] F2 ROBL%0d: tag=%0d pc=%016x inst=%08x cmp=%0b exc=%0b pnd=%0b ser=%0b lz=%0b st=%0b ld=%0b dst=%0d/%0d old=%0d/%0d",
               l, t, {25'd0, pcw},
               u_dut.u_core.u_rename_top.u_rob.pw_q[l].inst,
               u_dut.u_core.u_rename_top.u_rob.completed_q[t],
               u_dut.u_core.u_rename_top.u_rob.exception_q[t],
               u_dut.u_core.u_rename_top.u_rob.wb_pend_q[t],
               u_dut.u_core.u_rename_top.u_rob.ser_done_q[t],
               u_dut.u_core.u_rename_top.u_rob.pw_q[l].serializing,
               u_dut.u_core.u_rename_top.u_rob.pw_q[l].is_store,
               u_dut.u_core.u_rename_top.u_rob.pw_q[l].is_load,
               u_dut.u_core.u_rename_top.u_rob.pw_q[l].dst_arch[0],
               u_dut.u_core.u_rename_top.u_rob.pw_q[l].dst_arch[1],
               u_dut.u_core.u_rename_top.u_rob.pw_q[l].old_preg[0],
               u_dut.u_core.u_rename_top.u_rob.pw_q[l].old_preg[1]);
    end
    $display("[tb] F2 HDR: tag=%0d dead=%0b preg_shadow=%0d/%0d",
             ht, u_dut.u_core.wb_dead_tag_q[ht],
             u_dut.u_core.wb_tag_preg_q[ht][8:0],
             u_dut.u_core.wb_tag_preg_q[ht][17:9]);
    for (int k = -4; k < 12; k++) begin
      automatic logic [7:0] tk = ht + 8'(k);
      if (u_dut.u_core.wb_dead_tag_q[tk])
        $display("[tb] F2 DEADWIN t=%0d (head%0d) dead=1", tk, k);
    end
    $display("[tb] F2 LSUB: i1_vld=%b e1_vld=%b m1_vld=%b own_ok=%b slot_dead=%b fl_kill=%b wb_dead_now=%b",
             u_dut.u_core.u_lsu.i1_vld, u_dut.u_core.u_lsu.e1_vld,
             u_dut.u_core.u_lsu.m1_vld, u_dut.u_core.u_lsu.lq_own_chk_ok,
             u_dut.u_core.u_lsu.slot_dead_m1, u_dut.u_core.u_lsu.fl_kill_m1,
             u_dut.u_core.u_lsu.wb_dead_now);
    for (int l = 0; l < 2; l++) begin
      if (u_dut.u_core.u_lsu.i1_vld[l])
        $display("[tb] F2 LSU i1.%0d tag=%0d ld=%0b rpl=%0b lq=%0d dst=%0d",
                 l, u_dut.u_core.u_lsu.i1_op[l].rob_tag,
                 u_dut.u_core.u_lsu.i1_op[l].is_load,
                 u_dut.u_core.u_lsu.i1_op[l].is_replay,
                 u_dut.u_core.u_lsu.i1_op[l].lq_idx,
                 u_dut.u_core.u_lsu.i1_op[l].dst_preg);
      if (u_dut.u_core.u_lsu.e1_vld[l])
        $display("[tb] F2 LSU e1.%0d tag=%0d ld=%0b rpl=%0b lq=%0d dst=%0d",
                 l, u_dut.u_core.u_lsu.op_e1[l].rob_tag,
                 u_dut.u_core.u_lsu.op_e1[l].is_load,
                 u_dut.u_core.u_lsu.op_e1[l].is_replay,
                 u_dut.u_core.u_lsu.op_e1[l].lq_idx,
                 u_dut.u_core.u_lsu.op_e1[l].dst_preg);
      if (u_dut.u_core.u_lsu.m1_vld[l])
        $display("[tb] F2 LSU m1.%0d tag=%0d ld=%0b rpl=%0b lq=%0d dst=%0d",
                 l, u_dut.u_core.u_lsu.op_m1[l].rob_tag,
                 u_dut.u_core.u_lsu.op_m1[l].is_load,
                 u_dut.u_core.u_lsu.op_m1[l].is_replay,
                 u_dut.u_core.u_lsu.op_m1[l].lq_idx,
                 u_dut.u_core.u_lsu.op_m1[l].dst_preg);
    end
    $display("[tb] F2 LQREP: sel_v=%0b sel_idx=%0d sel_seq=%0d req_v=%0b req_idx=%0d blk=%0b",
             u_dut.u_core.u_lsu.u_lq.rpl_sel_vld,
             u_dut.u_core.u_lsu.u_lq.rpl_sel_idx,
             u_dut.u_core.u_lsu.u_lq.seqq_q[u_dut.u_core.u_lsu.u_lq.rpl_sel_idx],
             u_dut.u_core.u_lsu.u_lq.rpl_req_valid_o,
             u_dut.u_core.u_lsu.u_lq.rpl_req_idx_o,
             u_dut.u_core.u_lsu.u_lq.blk_c);
    $display("[tb] F2 WBARB: eff=%b int_dup=%0b wb8v=%b wb8t=%p fmasks=%b",
             u_dut.u_core.u_wb_arb.eff, u_dut.u_core.u_wb_arb.int_dup,
             u_dut.u_core.wb8_valid, u_dut.u_core.wb8_tag,
             u_dut.u_core.wb8_flush_mask);
    $display("[tb] F2 LSUWB: fifo_cnt=%0d f0_v=%0b f0_valid=%0b f0_tag=%0d f0_preg=%0d head_v=%0b head_ok=%0b head_tag=%0d take_fpu=%0b deadtag=%0b",
             u_dut.u_core.lsu_fifo_cnt_q, u_dut.u_core.lsu_fifo_v_q[0],
             u_dut.u_core.lsu_fifo_q[0].valid,
             u_dut.u_core.lsu_fifo_q[0].rob_tag,
             u_dut.u_core.lsu_fifo_q[0].dst_preg,
             u_dut.u_core.lsu_wb_head.valid,
             u_dut.u_core.lsu_wb_head_preg_ok,
             u_dut.u_core.lsu_wb_pkt.rob_tag,
             u_dut.u_core.lsu_take_fpu_int,
             u_dut.u_core.wb_dead_tag_q[u_dut.u_core.lsu_fifo_q[0].rob_tag]);
    $display("[tb] F2 ISSUE: issue_valid=%b issue_ready=%b iq_empty=%0b grant=%b ready_m=%b pcgen=%016x",
             u_dut.u_core.issue_valid, u_dut.u_core.issue_ready,
             u_dut.u_core.u_issue_top.o_iq_empty_o,
             u_dut.u_core.u_issue_top.grant_masked,
             u_dut.u_core.u_issue_top.ready_masked,
             {25'd0, u_dut.u_core.u_fetch_top.u_pc_gen.pc_q});
    $display("[tb] F2 L1D: ms_v=%0b ms_sent=%0b fill_busy=%0b fill_cnt=%0d st_pend=%0b wb_state=%0d mstag=%0h msset=%0d l2req=%0b/%0b",
             u_dut.u_core.u_lsu.u_l1d.ms_any,
             u_dut.u_core.u_lsu.u_l1d.ms_sent_q[0],
             u_dut.u_core.u_lsu.u_l1d.fill_busy_q,
             u_dut.u_core.u_lsu.u_l1d.fill_cnt_q,
             u_dut.u_core.u_lsu.u_l1d.st_pend_q,
             u_dut.u_core.u_lsu.u_l1d.wb_state_q,
             u_dut.u_core.u_lsu.u_l1d.ms_tag_q[0],
             u_dut.u_core.u_lsu.u_l1d.ms_set_q[0],
             u_dut.u_core.u_lsu.u_l1d.l2_req_valid_o,
             u_dut.u_core.u_lsu.u_l1d.l2_req_ready_i);
    $display("[tb] F2 LSU: issue_ready=%b blk=%0b bar_pending=%0b",
             u_dut.u_core.u_lsu.issue_ready_o,
             u_dut.u_core.u_lsu.blk_o,
             u_dut.u_core.u_lsu.bar_pending_q);
    $display("[tb] F2 SQDR: dr_v=%0b dr_idx=%0d dr_fault=%0b dr_cross=%0b dr_skip=%0b st_if_q=%0b st_if_idx=%0d st_if_part=%0b mshr_full=%0b l1d_st_v=%0b l1d_st_r=%0b",
             u_dut.u_core.u_lsu.sq_dr_v, u_dut.u_core.u_lsu.sq_dr_i,
             u_dut.u_core.u_lsu.sq_dr_entry.fault,
             u_dut.u_core.u_lsu.dr_cross, u_dut.u_core.u_lsu.dr_skip,
             u_dut.u_core.u_lsu.st_if_q, u_dut.u_core.u_lsu.st_if_idx_q,
             u_dut.u_core.u_lsu.st_if_part_q,
             u_dut.u_core.u_lsu.l1d_mshr_full,
             u_dut.u_core.u_lsu.l1d_st_v, u_dut.u_core.u_lsu.l1d_st_r);
    $display("[tb] F2 GUARD: i172_guard=%0b sq_age=%0d sq_bar_ok=%0b nc_gate=%0b amo_busy=%0b ldgnt=%b",
             u_dut.u_core.u_lsu.i172_guard, u_dut.u_core.u_lsu.i172_sq_age,
             u_dut.u_core.u_lsu.sq_bar_ok, u_dut.u_core.u_lsu.nc_gate,
             u_dut.u_core.u_lsu.amo_busy, u_dut.u_core.u_lsu.ld_gnt_ok);
    $display("[tb] F2 DTLB: ok=%b need=%b lanev=%b os_v=%b osva0=%016x osva1=%016x drive=%b store_busy=%0b",
             u_dut.u_core.u_lsu.tlb_ok, u_dut.u_core.u_lsu.tlb_need,
             u_dut.u_core.u_lsu.tlb_lane_v,
             u_dut.u_core.u_lsu.u_dtlb_ports.os_v_q,
             u_dut.u_core.u_lsu.u_dtlb_ports.os_va_q[0],
             u_dut.u_core.u_lsu.u_dtlb_ports.os_va_q[1],
             u_dut.u_core.u_lsu.u_dtlb_ports.drive,
             u_dut.u_core.u_lsu.tlb_store_busy);
    $display("[tb] F2 ARB: new_ok=%b pre_ok=%b room=%b e1_free=%b e1_vld=%b lq_ar=%b sq_ar=%b rpl_cand=%0b rpl_go=%0b",
             u_dut.u_core.u_lsu.new_ok, u_dut.u_core.u_lsu.pre_ok,
             u_dut.u_core.u_lsu.room, u_dut.u_core.u_lsu.e1_free,
             u_dut.u_core.u_lsu.e1_vld, u_dut.u_core.u_lsu.lq_ar,
             u_dut.u_core.u_lsu.sq_ar, u_dut.u_core.u_lsu.rpl_cand,
             u_dut.u_core.u_lsu.rpl_go);
    $display("[tb] F2 L1DTAG: wb_busy=%0b b_need_port0=%0b cmo_blk=%0b gnt_nv0=%0b gnt_nv1=%0b st_valid=%0b st_ready=%0b",
             u_dut.u_core.u_lsu.u_l1d.wb_busy,
             u_dut.u_core.u_lsu.u_l1d.b_need_port0,
             u_dut.u_core.u_lsu.u_l1d.cmo_blk,
             u_dut.u_core.u_lsu.u_l1d.gnt_nv0,
             u_dut.u_core.u_lsu.u_l1d.gnt_nv1,
             u_dut.u_core.u_lsu.u_l1d.st_valid_i,
             u_dut.u_core.u_lsu.u_l1d.st_ready_o);
    for (int i = 0; i < openpif_params_pkg::LQ_ENTRIES; i++) begin
      if (u_dut.u_core.u_lsu.u_lq.vld_q[i]) begin
        automatic openpif_lsu_pkg::lsu_lq_entry_t le =
            openpif_lsu_pkg::lsu_lq_entry_t'(u_dut.u_core.u_lsu.u_lq.u_mem.mem[i]);
        $display("[tb] F2 LQ i=%0d tag=%0d cmp=%0b cmt=%0b rpp=%0b rpw=%0b wms=%0b wid=%0d wsq=%0d seq=%0d lr=%0b fp=%0b pc=%016x va=%016x pa=%016x sz=%0d dstp=%0d/%0d upden=%0b",
                 i, u_dut.u_core.u_lsu.u_lq.robt_q[i],
                 u_dut.u_core.u_lsu.u_lq.cmpl_q[i],
                 u_dut.u_core.u_lsu.u_lq.cmt_q[i],
                 u_dut.u_core.u_lsu.u_lq.rpp_q[i],
                 u_dut.u_core.u_lsu.u_lq.rpw_q[i],
                 u_dut.u_core.u_lsu.u_lq.wms_q[i],
                 u_dut.u_core.u_lsu.u_lq.wid_q[i],
                 u_dut.u_core.u_lsu.u_lq.wsq_q[i],
                 u_dut.u_core.u_lsu.u_lq.seqq_q[i],
                 u_dut.u_core.u_lsu.u_lq.lr_q[i],
                 u_dut.u_core.u_lsu.u_lq.fp_q[i],
                 {25'd0, le.pc}, le.va, le.pa, le.size,
                 u_dut.u_core.u_lsu.u_lq.dstp_q[i],
                 u_dut.u_core.u_lsu.u_lq.dstp2_q[i],
                 u_dut.u_core.u_lsu.u_lq.upd_q[i][9]);
      end
    end
    $display("[tb] F2 SQ: empty=%0b count=%0d vld=%b cmt=%b ack=%b",
             u_dut.u_core.u_lsu.u_sq.empty_o,
             u_dut.u_core.u_lsu.u_sq.count_o,
             u_dut.u_core.u_lsu.u_sq.vld_q,
             u_dut.u_core.u_lsu.u_sq.cmt_q,
             u_dut.u_core.u_lsu.u_sq.ack_q);
    // ---- IQ 全项：谁在等（valid 项逐条）-----------------------------------
    for (int i = 0; i < openpif_issue_pkg::IQ_ALU_N; i++)
      if (u_dut.u_core.u_issue_top.u_iq.u_alu.valid_q[i])
        $display("[tb] F2 IQ alu i=%0d tag=%0d rdy=%b%b%b sp=%0d/%0d/%0d fp=%b%b%b sel=%0d st=%0b",
                 i, u_dut.u_core.u_issue_top.u_iq.u_alu.rt_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_alu.rdy0_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_alu.rdy1_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_alu.rdy2_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_alu.sp0_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_alu.sp1_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_alu.sp2_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_alu.fp0_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_alu.fp1_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_alu.fp2_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_alu.sel_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_alu.is_store_q[i]);
    for (int i = 0; i < openpif_issue_pkg::IQ_MULDIV_N; i++)
      if (u_dut.u_core.u_issue_top.u_iq.u_muldiv.valid_q[i])
        $display("[tb] F2 IQ md  i=%0d tag=%0d rdy=%b%b%b sp=%0d/%0d/%0d fp=%b%b%b sel=%0d st=%0b",
                 i, u_dut.u_core.u_issue_top.u_iq.u_muldiv.rt_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_muldiv.rdy0_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_muldiv.rdy1_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_muldiv.rdy2_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_muldiv.sp0_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_muldiv.sp1_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_muldiv.sp2_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_muldiv.fp0_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_muldiv.fp1_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_muldiv.fp2_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_muldiv.sel_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_muldiv.is_store_q[i]);
    for (int i = 0; i < openpif_issue_pkg::IQ_BR_N; i++)
      if (u_dut.u_core.u_issue_top.u_iq.u_br.valid_q[i])
        $display("[tb] F2 IQ br  i=%0d tag=%0d rdy=%b%b%b sp=%0d/%0d/%0d fp=%b%b%b sel=%0d st=%0b",
                 i, u_dut.u_core.u_issue_top.u_iq.u_br.rt_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_br.rdy0_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_br.rdy1_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_br.rdy2_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_br.sp0_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_br.sp1_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_br.sp2_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_br.fp0_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_br.fp1_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_br.fp2_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_br.sel_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_br.is_store_q[i]);
    for (int i = 0; i < openpif_issue_pkg::IQ_FP_N; i++)
      if (u_dut.u_core.u_issue_top.u_iq.u_fp.valid_q[i])
        $display("[tb] F2 IQ fp  i=%0d tag=%0d rdy=%b%b%b sp=%0d/%0d/%0d fp=%b%b%b sel=%0d st=%0b",
                 i, u_dut.u_core.u_issue_top.u_iq.u_fp.rt_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_fp.rdy0_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_fp.rdy1_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_fp.rdy2_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_fp.sp0_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_fp.sp1_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_fp.sp2_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_fp.fp0_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_fp.fp1_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_fp.fp2_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_fp.sel_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_fp.is_store_q[i]);
    for (int i = 0; i < openpif_issue_pkg::IQ_MEM_N; i++)
      if (u_dut.u_core.u_issue_top.u_iq.u_mem.valid_q[i])
        $display("[tb] F2 IQ mem i=%0d tag=%0d rdy=%b%b%b sp=%0d/%0d/%0d fp=%b%b%b sel=%0d st=%0b",
                 i, u_dut.u_core.u_issue_top.u_iq.u_mem.rt_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_mem.rdy0_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_mem.rdy1_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_mem.rdy2_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_mem.sp0_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_mem.sp1_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_mem.sp2_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_mem.fp0_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_mem.fp1_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_mem.fp2_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_mem.sel_q[i],
                 u_dut.u_core.u_issue_top.u_iq.u_mem.is_store_q[i]);
    // ---- 最近 64 拍事件环（时间序）-----------------------------------------
    $display("[tb] F2 HIST (c ret fl ftag wb8v iss grant rdy):");
    for (int k = F2_HIST-1; k >= 0; k--) begin
      automatic int ci = int'((cycle_q - longint'(k)) & 63);
      $display("[tb] F2H c=%0d ret=%0b fl=%0b ft=%0d wb=%b iss=%b gr=%b rdy=%b",
               cycle_q - longint'(k), f2_h_ret[ci], f2_h_flush[ci],
               f2_h_ftag[ci], f2_h_wb8v[ci], f2_h_iss[ci],
               f2_h_gr[ci], f2_h_rdy[ci]);
    end
  endtask

`endif

  task automatic dut_state_dump(input longint unsigned stall_from);
    $display("[tb] STATE: retired=%0d retire_events=%0d cycle=%0d stall_from=%0d window=%0d",
             dut_instret, retire_events_q, cycle_q, stall_from, stall_win);
    $display("[tb] STATE: entry=%016x image_base=%016x image_words=%0d image_bytes=%0d",
             boot_pc, img_base_q, img_words_q, img_words_q * 8);
    $display("[tb] STATE: first_retire_pc=%016x last_retire_pc=%016x halted=%0b mcause=%0d tohost_hit=%0b",
             first_ret_pc_q, last_ret_pc_q, dut_halted, dut_mcause, tohost_hit_q);
`ifdef QY_REAL_DUT
    // 只探"任一树都存在"的层次信号：A/B 会拿本 TB 去编不同 revision 的 rtl/，
    // 树内局部信号（如后加的 l1i_inval_busy / f2_eval_ok）会让老树直接编译失败。
    // 清扫态可由 f1_ready_o 反推（f2 空时 f1_ready_o == ~l1i_inval_busy）。
    $display("[tb] FE.FLUSH: fence_i_flush=%0b fe_redirect=%0b trap_redirect=%0b",
             u_dut.u_core.fe_fence_i_flush,
             u_dut.u_core.fe_redirect_valid,
             u_dut.u_core.fe_trap_redirect_valid);
    $display("[tb] FE.F1: pcgen_pc=%016x f1_valid=%0b f1_hold=%0b loop_hit=%0b loop_wait=%0b pipe_f1_ready=%0b any_redirect=%0b",
             u_dut.u_core.u_fetch_top.u_pc_gen.pc_q,
             u_dut.u_core.u_fetch_top.f1_valid,
             u_dut.u_core.u_fetch_top.f1_hold,
             u_dut.u_core.u_fetch_top.f1_loop_hit,
             u_dut.u_core.u_fetch_top.loop_wait,
             u_dut.u_core.u_fetch_top.u_fetch_pipe.f1_ready_o,
             u_dut.u_core.u_fetch_top.u_pc_gen.any_redirect);
    $display("[tb] FE.F2: valid=%0b pc=%016x miss=%0b req_sent=%0b resolved=%0b itlb_rsp=%0b l1i_req_v=%0b l1i_req_r=%0b",
             u_dut.u_core.u_fetch_top.u_fetch_pipe.f2_valid_q,
             u_dut.u_core.u_fetch_top.u_fetch_pipe.f2_pc_q,
             u_dut.u_core.u_fetch_top.u_fetch_pipe.f2_miss_q,
             u_dut.u_core.u_fetch_top.u_fetch_pipe.f2_req_sent_q,
             u_dut.u_core.u_fetch_top.u_fetch_pipe.f2_resolved,
             u_dut.u_core.u_fetch_top.u_fetch_pipe.itlb_resp_valid_i,
             u_dut.u_core.u_fetch_top.u_fetch_pipe.l1i_req_valid_o,
             u_dut.u_core.u_fetch_top.u_fetch_pipe.l1i_req_ready_i);
    $display("[tb] FE.PIPE: ibuf_entries=%0d ibuf_credit=%0d ibuf_wr_ready=%0b stall=%0b stall_code=%0d ftq_alloc_v=%0b ftq_alloc_r=%0b ftq_head=%0d ftq_count=%0d",
             u_dut.u_core.u_fetch_top.ibuf_entries,
             u_dut.u_core.u_fetch_top.ibuf_credit,
             u_dut.u_core.u_fetch_top.ibuf_wr_ready,
             u_dut.u_core.u_fetch_top.pipe_stall,
             u_dut.u_core.u_fetch_top.pipe_stall_code,
             u_dut.u_core.u_fetch_top.u_pc_gen.ftq_alloc_valid_o,
             u_dut.u_core.u_fetch_top.u_pc_gen.ftq_alloc_ready_i,
             u_dut.u_core.u_ftq.head_q,
             u_dut.u_core.u_ftq.count_q);
    $display("[tb] BE: rob_count=%0d retire_vec_valid=%b instret=%0d lsu_bar_pending=%0b",
             u_dut.u_core.rob_count, retire_vec_valid, dut_instret,
             u_dut.u_core.u_lsu.bar_pending_q);
    // ---- ROB head 项（活锁时"谁卡住了"的第一现场）-------------------------
    //   pw_q[0] 恒等于 rob[head]。pc/inst 直接可查；is_load/store/fence/csr/
    //   serializing + completed/exception 决定它该走哪条完成路径。
    $display("[tb] BE.HEAD: tag=%0d pc=%016x inst=%08x vld=%0b cmpl=%0b exc=%0b ld=%0b st=%0b br=%0b ser=%0b fence=%0b csr=%0b old_preg=%0d",
             u_dut.u_core.u_rename_top.u_rob.pw_q[0].rob_tag,
             u_dut.u_core.u_rename_top.u_rob.pw_q[0].pc,
             u_dut.u_core.u_rename_top.u_rob.pw_q[0].inst,
             u_dut.u_core.u_rename_top.u_rob.pw_q[0].valid,
             u_dut.u_core.u_rename_top.u_rob.pw_q[0].completed,
             u_dut.u_core.u_rename_top.u_rob.pw_q[0].exception,
             u_dut.u_core.u_rename_top.u_rob.pw_q[0].is_load,
             u_dut.u_core.u_rename_top.u_rob.pw_q[0].is_store,
             u_dut.u_core.u_rename_top.u_rob.pw_q[0].is_branch,
             u_dut.u_core.u_rename_top.u_rob.pw_q[0].serializing,
             u_dut.u_core.u_rename_top.u_rob.pw_q[0].is_fence,
             u_dut.u_core.u_rename_top.u_rob.pw_q[0].is_csr,
             u_dut.u_core.u_rename_top.u_rob.pw_q[0].old_preg);
    // ---- IQ 发射候选/就绪（head 在不在 IQ、卡在哪个源）--------------------
    //   issue_tag 是各分区的**最老项** tag；若 BE.HEAD.tag 不在其中，则 head
    //   要么已进执行流水/在 LSU，要么**根本没进 IQ**（丢项，账本域）。
    $display("[tb] IQ: issue_tag=%p valid=%b ready=%b grant=%b iq_empty=%0b free=%p mem_free=%0d",
             u_dut.u_core.u_issue_top.issue_tag_o,
             u_dut.u_core.u_issue_top.issue_valid_o,
             u_dut.u_core.u_issue_top.issue_ready_i,
             u_dut.u_core.u_issue_top.grant_masked,
             u_dut.u_core.u_issue_top.o_iq_empty_o,
             u_dut.u_core.u_issue_top.free_o,
             u_dut.u_core.u_issue_top.mem_free_o);
    $display("[tb] LSUQ: lq_free=%0d sq_free=%0d lq_count=%0d sq_count=%0d",
             u_dut.u_core.lsu_lq_free, u_dut.u_core.lsu_sq_free,
             u_dut.u_core.u_lsu.u_lq.count_c, u_dut.u_core.u_lsu.u_sq.count_c);
    // ---- L1D/L2 握手（区分"前端冻结"与"脏 victim 写回 / fill 挂死"）------
    // I-86 的挂死面：wb_state 非 IDLE 且 l2_wr_ready 恒 0 ⇒ 写回请求发出但 L2
    // 不接。本行把整条握手链一次打全，5 分钟内可判归属。
    $display("[tb] L1D: wb_state=%0d wb_busy=%0b wb_cnt=%0d l2_wr_v=%0b l2_wr_r=%0b",
             u_dut.u_core.u_lsu.u_l1d.wb_state_q,
             u_dut.u_core.u_lsu.u_l1d.wb_busy,
             u_dut.u_core.u_lsu.u_l1d.wb_cnt_q,
             u_dut.u_core.u_lsu.u_l1d.l2_wr_valid_o,
             u_dut.u_core.u_lsu.u_l1d.l2_wr_ready_i);
    $display("[tb] L1D: mshr(ms_v=%0b ms_sent=%0b fill_busy=%0b st_pend=%0b mshr_full=%0b) l2_req_v=%0b l2_req_r=%0b l2_rsp_v=%0b",
             u_dut.u_core.u_lsu.u_l1d.ms_any,
             u_dut.u_core.u_lsu.u_l1d.ms_sent_q[0],
             u_dut.u_core.u_lsu.u_l1d.fill_busy_q,
             u_dut.u_core.u_lsu.u_l1d.st_pend_q,
             u_dut.u_core.u_lsu.u_l1d.mshr_full_o,
             u_dut.u_core.u_lsu.u_l1d.l2_req_valid_o,
             u_dut.u_core.u_lsu.u_l1d.l2_req_ready_i,
             u_dut.u_core.u_lsu.u_l1d.l2_rsp_valid_i);
    // ---- FTQ 组回收状态（rename ↔ FTQ 握手；I-85 的挂死面）----------------
    // `ftq_ready`（rename_top:760）要求 `ftq_seen_q[g]`；da27efb7e（I-58）把
    // `ftq_flush_seen_set` 收窄到"窗口内 && 不比重定向组更老"，未派发又不落在
    // 该区间的组永远 seen=0 ⇒ 不可回收 ⇒ FTQ 涨满 8/8 ⇒ pc_gen 拿不到 id。
    // I-103：`ftq_yng_q`（3 bit 最近派发 id）已删除——它跨代不区分，是"在飞组被
    // 提前归还"的来源；换指窗口内的准确证据 `ftq_young_seen`。
    $display("[tb] FTQ: seen=%p cnt=%p tag_lo=%p idle_ok=%0b young_seen=%0b",
             u_dut.u_core.u_rename_top.ftq_seen_q,
             u_dut.u_core.u_rename_top.ftq_cnt_q,
             u_dut.u_core.u_rename_top.ftq_tag_lo_q,
             u_dut.u_core.u_rename_top.ftq_idle_ok,
             u_dut.u_core.u_rename_top.ftq_young_seen);
`endif
  endtask

  // ---- F-2 定向生命周期 trace（SIM；+f2tr_pc=<hex> +f2tr_from=<cycle>）--------
  //   冻结现场只剩"LQ 项 vld=1/cmp=0/rpp=0 + LSU 全空"，静态 dump 看不到头部
  //   load 在 I1→E1→M1→LQ 完成/重放链上哪一拍消失。本 trace 只看**指定 PC**
  //   的 load：分配、受理、E1、M1（含 wb/rset/comp/dead/flush/guard/rsp）、
  //   LQ 完成/重放登记、重放派发、冲刷，全部逐拍打印，用来锁死丢弃拍。
  longint f2tr_pc_q;
  longint f2tr_from_q;
  bit     f2tr_en;
  initial begin
    f2tr_en = $value$plusargs("f2tr_pc=%h", f2tr_pc_q);
    void'($value$plusargs("f2tr_from=%d", f2tr_from_q));
  end
  always @(posedge clk) begin
    if (f2tr_en && (cycle_q >= f2tr_from_q) && !fin_q) begin
      for (int l = 0; l < 2; l++) begin
        if (u_dut.u_core.u_lsu.lq_av[l] &&
            (u_dut.u_core.u_lsu.u_lq.alloc_pc_i[l] == f2tr_pc_q))
          $display("[f2tr] ALLOC  c=%0d l=%0d idx=%0d tag=%0d",
                   cycle_q, l, u_dut.u_core.u_lsu.u_lq.alloc_idx_i[l],
                   u_dut.u_core.u_lsu.u_lq.alloc_rob_tag_i[l]);
        if (u_dut.u_core.u_lsu.accept_new[l] &&
            (u_dut.u_core.u_lsu.i1_op[l].pc == f2tr_pc_q))
          $display("[f2tr] ACCEPT c=%0d l=%0d tag=%0d lq=%0d rpl=%0b gnt=%0b",
                   cycle_q, l, u_dut.u_core.u_lsu.i1_op[l].rob_tag,
                   u_dut.u_core.u_lsu.i1_op[l].lq_idx,
                   u_dut.u_core.u_lsu.i1_op[l].is_replay,
                   u_dut.u_core.u_lsu.ld_gnt_ok[l]);
        if (u_dut.u_core.u_lsu.e1_vld[l] &&
            (u_dut.u_core.u_lsu.op_e1[l].pc == f2tr_pc_q))
          $display("[f2tr] E1     c=%0d l=%0d tag=%0d lq=%0d rpl=%0b",
                   cycle_q, l, u_dut.u_core.u_lsu.op_e1[l].rob_tag,
                   u_dut.u_core.u_lsu.op_e1[l].lq_idx,
                   u_dut.u_core.u_lsu.op_e1[l].is_replay);
        if (u_dut.u_core.u_lsu.m1_vld[l] &&
            (u_dut.u_core.u_lsu.op_m1[l].pc == f2tr_pc_q))
          $display("[f2tr] M1     c=%0d l=%0d tag=%0d lq=%0d wb=%0b rs=%0b cp=%0b dead=%0b flk=%0b grd=%0b rsp=%0b/%0b/%0b",
                   cycle_q, l, u_dut.u_core.u_lsu.op_m1[l].rob_tag,
                   u_dut.u_core.u_lsu.op_m1[l].lq_idx,
                   u_dut.u_core.u_lsu.m1_wb[l], u_dut.u_core.u_lsu.m1_rset[l],
                   u_dut.u_core.u_lsu.m1_comp[l], u_dut.u_core.u_lsu.slot_dead_m1[l],
                   u_dut.u_core.u_lsu.fl_kill_m1[l], u_dut.u_core.u_lsu.i172_guard,
                   u_dut.u_core.u_lsu.ld_rsp_v[l], u_dut.u_core.u_lsu.ld_rsp_hit[l],
                   u_dut.u_core.u_lsu.ld_rsp_miss[l]);
        if (u_dut.u_core.u_lsu.lq_comp_v[l] &&
            (openpif_lsu_pkg::lsu_lq_entry_t'(
                u_dut.u_core.u_lsu.u_lq.u_mem.mem[u_dut.u_core.u_lsu.lq_comp_i[l]]).pc == f2tr_pc_q))
          $display("[f2tr] COMP   c=%0d l=%0d idx=%0d tag=%0d",
                   cycle_q, l, u_dut.u_core.u_lsu.lq_comp_i[l],
                   u_dut.u_core.u_lsu.u_lq.robt_q[u_dut.u_core.u_lsu.lq_comp_i[l]]);
        if (u_dut.u_core.u_lsu.lq_rset_v[l] &&
            (openpif_lsu_pkg::lsu_lq_entry_t'(
                u_dut.u_core.u_lsu.u_lq.u_mem.mem[u_dut.u_core.u_lsu.lq_rset_i[l]]).pc == f2tr_pc_q))
          $display("[f2tr] RSET   c=%0d l=%0d idx=%0d tag=%0d",
                   cycle_q, l, u_dut.u_core.u_lsu.lq_rset_i[l],
                   u_dut.u_core.u_lsu.u_lq.robt_q[u_dut.u_core.u_lsu.lq_rset_i[l]]);
      end
      if (u_dut.u_core.u_lsu.lq_disp_v &&
          (openpif_lsu_pkg::lsu_lq_entry_t'(
              u_dut.u_core.u_lsu.u_lq.u_mem.mem[u_dut.u_core.u_lsu.lq_disp_i]).pc == f2tr_pc_q))
        $display("[f2tr] DISP   c=%0d idx=%0d tag=%0d", cycle_q,
                 u_dut.u_core.u_lsu.lq_disp_i,
                 u_dut.u_core.u_lsu.u_lq.robt_q[u_dut.u_core.u_lsu.lq_disp_i]);
      if (u_dut.u_core.flush_valid)
        $display("[f2tr] FLUSH  c=%0d tag=%0d", cycle_q, u_dut.u_core.flush_tag);
    end
  end

  // ---- par-ver load-use 定向 trace（SIM；+f2pv_pc1=load +f2pv_pc2=consumer +f2pv_from）----
  //   抓 par-ver 首个真实分歧（`sext.w a4,a3` 读到旧 preg 0x45，而 lbu 的
  //   retire 值正确 0x3c）的现场：load 的 M1/写回、消费者 ALU 的 a 操作数、
  //   同拍 w5（lsu_wb_pkt）与 E2 广播的 preg/data。
  longint f2pv_pc1_q, f2pv_pc2_q, f2pv_from_q;
  bit     f2pv_en;
  initial begin
    f2pv_en = $value$plusargs("f2pv_pc1=%h", f2pv_pc1_q) &&
              $value$plusargs("f2pv_pc2=%h", f2pv_pc2_q);
    void'($value$plusargs("f2pv_from=%d", f2pv_from_q));
  end
  always @(posedge clk) begin
    if (f2pv_en && (cycle_q >= f2pv_from_q) && !fin_q) begin
      for (int l = 0; l < 2; l++)
        if (u_dut.u_core.u_lsu.m1_vld[l] &&
            (u_dut.u_core.u_lsu.op_m1[l].pc == f2pv_pc1_q))
          $display("[f2pv] M1   c=%0d l=%0d tag=%0d dstp=%0d wb=%0b rspv=%0b hit=%0b",
                   cycle_q, l, u_dut.u_core.u_lsu.op_m1[l].rob_tag,
                   u_dut.u_core.u_lsu.op_m1[l].dst_preg,
                   u_dut.u_core.u_lsu.m1_wb[l], u_dut.u_core.u_lsu.ld_rsp_v[l],
                   u_dut.u_core.u_lsu.ld_rsp_hit[l]);
      for (int g = 0; g < 4; g++)
        if (u_dut.u_core.alu_valid[g] &&
            (u_dut.u_core.alu_pc[g] == f2pv_pc2_q))
          $display("[f2pv] ALU  c=%0d g=%0d tag=%0d a=%h b=%h dstp=%0d alu=d%0d",
                   cycle_q, g, u_dut.u_core.alu_rob[g],
                   u_dut.u_core.alu_a[g], u_dut.u_core.alu_b[g],
                   u_dut.u_core.alu_dst[g], u_dut.u_core.alu_op[g]);
      for (int l = 0; l < 2; l++)
        if (u_dut.u_core.u_exec_top.int_wr_en[5] &&
            (u_dut.u_core.u_exec_top.int_wr_addr[5] != '0))
          $display("[f2pv] W5   c=%0d w5_en=1 preg=%0d data=%h tag=%0d",
                   cycle_q, u_dut.u_core.u_exec_top.int_wr_addr[5],
                   u_dut.u_core.u_exec_top.int_wr_data[5],
                   u_dut.u_core.u_exec_top.shadow_int_tag[5]);
      for (int k = 0; k < 2; k++)
        if (u_dut.u_core.lsu_e2_wb_valid[k])
          $display("[f2pv] E2   c=%0d k=%0d preg=%0d data=%h",
                   cycle_q, k, u_dut.u_core.lsu_e2_wb_preg[k],
                   u_dut.u_core.lsu_e2_wb_data[k]);
    end
  end

endmodule


