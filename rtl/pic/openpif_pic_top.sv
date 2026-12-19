// =============================================================================
// 文件: rtl/pic/openpif_pic_top.sv
// 模块: openpif_pic_top — 中断控制器顶层（PLIC + CLINT + AXI4 从口 + 每核 6 路）
//
// 功能（spec/ip/interrupt_bus.md §1/§3，集成手册 §7）:
//   * 一个 AXI4 从口（32 bit 数据面）承载 PLIC 与 CLINT 的寄存器窗口。SoC 把
//     PLIC / CLINT 窗口路由到本从口；模块用参数 `PLIC_BASE` / `CLINT_BASE`
//     （缺省 = 本仓 sysmap 复位地图的 0x0C00_0000 / 0x0200_0000）判定命中，
//     子模块只译码窗口内字节偏移（不硬编码窗口基址）。
//   * 每核 6 路中断输出 `irq_o[6*N_CORES-1:0]`，每组内位序
//     `{st, ss, se, mt, ms, me}`（bit0 = me … bit5 = st），PIC 域高有效电平；
//     集成层按 `irq_src_i` 的 mip 位号映射并做跨时钟同步（见 assumptions）。
//   * 外部中断源 `src_i` / `src_pulse_i`（1 = 脉冲，0 = 电平）经 PLIC 内部 2FF
//     同步；`sys_cnt_i` 为 SoC 预同步的系统计数器（CLINT mtime）；`clint_ee_i`
//     / `stce_i` 先经本模块 2FF 同步到 PIC 域。
//
// AXI4 从口约定:
//   * 支持单拍（AWLEN=0）且 AxSIZE=3'b010（4 B）的字访问；不支持突发（过长
//     突发回 SLVERR 并按拍数排空）、非字对齐/非 4 B 回 SLVERR；窗口外回
//     DECERR（U-10 的 AXI 等价物）。
//   * 读/写互斥（一笔完成后再接受下一笔），寄存器路径无并发歧义。
//   * 特权：`USE_AXUSER=1` 时取 `AxUSER[1:0]`（2'b11=M / 2'b01=S / 其余=U，
//     与手册 `pprot` 编码一致）；`USE_AXUSER=0` 时一律按 M 处理（本仓 core
//     的 AXI 主口没有 user 位；见 assumptions A-PIC-1）。
//
// 差异（与手册 APB 主口）: 手册的 `ciu_pic_*` APB 主口在本实现中由 AXI4 从口
// 替代（SoC 侧 AXI→APB 桥或直接 AXI 从口；spec `interrupt_bus.md` §2.4 P-1
// 方案 A 的简化版）。
//
// TEE 扩展（`TEE_EXT=1`；用户手册 §9.3.2、集成手册 §7.3 表 7.3）:
//   PLIC 侧实现 secure 中断分组（每源 secure 属性 + 目标 hart 过滤 + 安全寄存
//   器奇偶），`par_violation_o` = PLIC 安全寄存器奇偶校验/篡改的粘滞指示。
//   `TEE_EXT=0`（默认）时新寄存器不认领、`par_violation_o` 恒 0，与既有行为
//   逐位等价。
//
// 时钟/复位: clk（PIC 域）/ rst_n（异步置位低有效）。
//
// @spec-ref spec/ip/interrupt_bus.md §1.4 §1.5 §3.1 §4.2
// @spec-ref spec/design/assumptions.md#A-19（按寄存器偏移建模）
// @agent-caution:
//   `src_pulse_i` 视为准静态配置（手册要求接常值或先同步），本模块不做同步；
//   `sys_cnt_i` MUST 已由 SoC 同步到 PIC 域（集成手册 §7.5），本模块不再同步，
//   否则计时器会多 2 拍抖动。
// =============================================================================

module openpif_pic_top #(
  parameter int unsigned N_CORES   = 1,
  parameter int unsigned N_SRC     = 1024,
  parameter int unsigned ADDR_W    = 32,
  parameter int unsigned ID_W      = 4,
  parameter logic [ADDR_W-1:0] PLIC_BASE  = ADDR_W'(32'h0C00_0000),
  parameter logic [ADDR_W-1:0] CLINT_BASE = ADDR_W'(32'h0200_0000),
  parameter int unsigned PLIC_SIZE  = 4 * 1024 * 1024,
  parameter int unsigned CLINT_SIZE = 64 * 1024,
  parameter bit          MTIME_INTERNAL = 1'b0,
  parameter bit          USE_AXUSER     = 1'b0,
  // 1 = 实现 TEE 安全中断分组（PLIC secure 属性/ hart 过滤 / 篡改指示）
  parameter bit          TEE_EXT        = 1'b0
) (
  input  logic              clk,
  input  logic              rst_n,

  // ---- AXI4 从口（PLIC / CLINT 寄存器窗口）----
  input  logic [ID_W-1:0]   s_axi_awid,
  input  logic [ADDR_W-1:0] s_axi_awaddr,
  input  logic [7:0]        s_axi_awlen,
  input  logic [2:0]        s_axi_awsize,
  input  logic [1:0]        s_axi_awburst,
  input  logic [2:0]        s_axi_awprot,
  input  logic [1:0]        s_axi_awuser,
  input  logic              s_axi_awvalid,
  output logic              s_axi_awready,

  input  logic [31:0]       s_axi_wdata,
  input  logic [3:0]        s_axi_wstrb,
  input  logic              s_axi_wlast,
  input  logic              s_axi_wvalid,
  output logic              s_axi_wready,

  output logic [ID_W-1:0]   s_axi_bid,
  output logic [1:0]        s_axi_bresp,
  output logic              s_axi_bvalid,
  input  logic              s_axi_bready,

  input  logic [ID_W-1:0]   s_axi_arid,
  input  logic [ADDR_W-1:0] s_axi_araddr,
  input  logic [7:0]        s_axi_arlen,
  input  logic [2:0]        s_axi_arsize,
  input  logic [1:0]        s_axi_arburst,
  input  logic [2:0]        s_axi_arprot,
  input  logic [1:0]        s_axi_aruser,
  input  logic              s_axi_arvalid,
  output logic              s_axi_arready,

  output logic [ID_W-1:0]   s_axi_rid,
  output logic [31:0]       s_axi_rdata,
  output logic [1:0]        s_axi_rresp,
  output logic              s_axi_rlast,
  output logic              s_axi_rvalid,
  input  logic              s_axi_rready,

  // ---- 中断源 / 计时 / 门控 ----
  input  logic [N_SRC-1:0]  src_i,
  input  logic [N_SRC-1:0]  src_pulse_i,
  input  logic [63:0]       sys_cnt_i,
  input  logic [N_CORES-1:0] clint_ee_i,
  input  logic [N_CORES-1:0] stce_i,

  // ---- 每核 6 路中断：{st, ss, se, mt, ms, me} ----
  output logic [6*N_CORES-1:0] irq_o,

  // ---- TEE 篡改指示（本波恒 0）----
  output logic              par_violation_o
);

  localparam logic [1:0] RESP_OKAY   = 2'b00;
  localparam logic [1:0] RESP_SLVERR = 2'b10;
  localparam logic [1:0] RESP_DECERR = 2'b11;

  localparam logic [63:0] PLIC_LO  = 64'(PLIC_BASE);
  localparam logic [63:0] PLIC_HI  = PLIC_LO  + 64'(PLIC_SIZE);
  localparam logic [63:0] CLINT_LO = 64'(CLINT_BASE);
  localparam logic [63:0] CLINT_HI = CLINT_LO + 64'(CLINT_SIZE);

  // ===========================================================================
  // 窗口译码（64 bit 比较，避免 base+size 回绕）
  // ===========================================================================
  function automatic logic in_plic_win(input logic [ADDR_W-1:0] a);
    logic [63:0] e;
    e = 64'(a);
    in_plic_win = (e >= PLIC_LO) && (e < PLIC_HI);
  endfunction

  function automatic logic in_clint_win(input logic [ADDR_W-1:0] a);
    logic [63:0] e;
    e = 64'(a);
    in_clint_win = (e >= CLINT_LO) && (e < CLINT_HI);
  endfunction

  // ===========================================================================
  // 写通道 FSM
  // ===========================================================================
  typedef enum logic [1:0] {W_IDLE, W_BODY, W_RESP} wst_e;
  wst_e                wst_q;
  logic                aw_have_q;
  logic [ADDR_W-1:0]   aw_addr_q;
  logic [ID_W-1:0]     aw_id_q;
  logic [7:0]          aw_len_q;
  logic [2:0]          aw_size_q;
  logic [1:0]          aw_priv_q;
  logic [7:0]          w_beat_q;
  logic [1:0]          b_resp_q;
  logic                bvalid_q;

  // ===========================================================================
  // 读通道 FSM
  // ===========================================================================
  typedef enum logic [1:0] {R_IDLE, R_ACC, R_RESP} rst_e;
  rst_e                rst_q;
  logic                ar_have_q;
  logic [ADDR_W-1:0]   ar_addr_q;
  logic [ID_W-1:0]     ar_id_q;
  logic [7:0]          ar_len_q;
  logic [1:0]          ar_priv_q;
  logic [7:0]          r_beat_q;
  logic [31:0]         r_data_q;
  logic [1:0]          r_resp_q;
  logic                rvalid_q;

  logic bus_free;
  assign bus_free = (rst_q == R_IDLE) && (wst_q == W_IDLE) && !aw_have_q;

  assign s_axi_awready = bus_free;
  // AW 优先：同一拍只接受一笔（避免读/写 FSM 同时启动造成寄存器总线冲突）
  assign s_axi_arready = bus_free && !s_axi_awvalid;
  assign s_axi_wready  = (wst_q == W_IDLE) && aw_have_q;

  // ===========================================================================
  // 寄存器总线（读/写互斥；同一拍只有一笔动作）
  // ===========================================================================
  logic               bus_rd, bus_wr;
  logic [ADDR_W-1:0]  bus_addr;
  logic [1:0]         bus_priv;
  logic [26:0]        plic_woff, plic_roff;
  logic [15:0]        clint_woff, clint_roff;
  logic               bus_in_plic, bus_in_clint;
  logic [31:0]        bus_wdata;
  logic [3:0]         bus_wstrb;

  logic               plic_sel, clint_sel;
  logic [31:0]        plic_rdata, clint_rdata;
  logic               plic_err, clint_err;

  logic               wr_first;      // 本拍提交写
  logic               wr_supp;       // 单拍 + 4 B + 字对齐 + 窗口命中
  logic               bus_hold_err;

  assign bus_wr     = (wst_q == W_IDLE) && aw_have_q && s_axi_wvalid;
  assign bus_rd     = (rst_q == R_ACC);
  assign bus_addr   = bus_rd ? ar_addr_q : aw_addr_q;
  assign bus_priv   = bus_rd ? ar_priv_q : aw_priv_q;
  assign bus_wdata  = s_axi_wdata;
  assign bus_wstrb  = s_axi_wstrb;
  assign bus_in_plic  = in_plic_win(bus_addr);
  assign bus_in_clint = in_clint_win(bus_addr);

  always_comb begin
    plic_woff  = 27'd0;
    plic_roff  = 27'd0;
    clint_woff = 16'd0;
    clint_roff = 16'd0;
    if (bus_in_plic) begin
      plic_woff = 27'(64'(bus_addr) - PLIC_LO);
      plic_roff = plic_woff;
    end
    if (bus_in_clint) begin
      clint_woff = 16'(64'(bus_addr) - CLINT_LO);
      clint_roff = clint_woff;
    end
  end

  // 写提交条件：首拍 W、AWLEN=0、AxSIZE=4 B、字对齐、窗口命中。
  assign wr_first = bus_wr;
  assign wr_supp  = wr_first && (aw_len_q == 8'd0) && (aw_size_q == 3'b010) &&
                    (aw_addr_q[1:0] == 2'b00) &&
                    (bus_in_plic || bus_in_clint);

  assign plic_sel  = bus_in_plic;
  assign clint_sel = bus_in_clint;

  // 组合错误（子模块的权限/对齐判据；窗口外由本层判）
  assign bus_hold_err = (plic_sel && plic_err) || (clint_sel && clint_err);

  // ===========================================================================
  // 子模块例化
  // ===========================================================================
  logic [N_CORES-1:0] irq_me, irq_se, irq_ms, irq_mt, irq_ss, irq_st;

  openpif_pic_plic #(
    .N_SRC   (N_SRC),
    .N_CORES (N_CORES),
    .TEE_EXT (TEE_EXT)
  ) u_plic (
    .clk       (clk),
    .rst_n     (rst_n),
    .i_wr      (bus_wr && plic_sel && wr_supp),
    .i_rd      (bus_rd && plic_sel),
    .i_off     (bus_rd ? plic_roff : plic_woff),
    .i_priv    (bus_priv),
    .i_wdata   (bus_wdata),
    .i_wstrb   (bus_wstrb),
    .o_rdata   (plic_rdata),
    .o_err     (plic_err),
    .i_src     (src_i),
    .i_src_cfg (src_pulse_i),
    .o_irq_me  (irq_me),
    .o_irq_se  (irq_se),
    .o_par_violation (par_violation_o)
  );

  // clint_ee / stce 从 core 域同步到 PIC 域（准静态电平）
  logic [N_CORES-1:0] ee_s1, ee_s2, stce_s1, stce_s2;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ee_s1   <= '0;
      ee_s2   <= '0;
      stce_s1 <= '0;
      stce_s2 <= '0;
    end else begin
      ee_s1   <= clint_ee_i;
      ee_s2   <= ee_s1;
      stce_s1 <= stce_i;
      stce_s2 <= stce_s1;
    end
  end

  openpif_pic_clint #(
    .N_CORES        (N_CORES),
    .MTIME_INTERNAL (MTIME_INTERNAL)
  ) u_clint (
    .clk       (clk),
    .rst_n     (rst_n),
    .i_wr      (bus_wr && clint_sel && wr_supp),
    .i_off     (bus_rd ? clint_roff : clint_woff),
    .i_priv    (bus_priv),
    .i_wdata   (bus_wdata),
    .i_wstrb   (bus_wstrb),
    .o_rdata   (clint_rdata),
    .o_err     (clint_err),
    .i_sys_cnt (sys_cnt_i),
    .i_clint_ee(ee_s2),
    .i_stce    (stce_s2),
    .o_irq_ms  (irq_ms),
    .o_irq_mt  (irq_mt),
    .o_irq_ss  (irq_ss),
    .o_irq_st  (irq_st)
  );

  // ===========================================================================
  // 每核 6 路中断打包：{st, ss, se, mt, ms, me}
  // ===========================================================================
  always_comb begin
    irq_o = '0;
    for (int c = 0; c < int'(N_CORES); c++) begin
      irq_o[6*c + 0] = irq_me[c];
      irq_o[6*c + 1] = irq_ms[c];
      irq_o[6*c + 2] = irq_mt[c];
      irq_o[6*c + 3] = irq_se[c];
      irq_o[6*c + 4] = irq_ss[c];
      irq_o[6*c + 5] = irq_st[c];
    end
  end

  // `par_violation_o` 由 PLIC 的 TEE 安全寄存器奇偶/篡改指示驱动（表 7.3）：
  // `TEE_EXT=0` 时 PLIC 恒输出 0，与既有 tie-0 行为一致。

  // ===========================================================================
  // 写通道时序
  // ===========================================================================
  logic [1:0] wr_resp;
  assign wr_resp = !(bus_in_plic || bus_in_clint) ? RESP_DECERR :
                   (!wr_supp ? RESP_SLVERR :
                    (bus_hold_err ? RESP_SLVERR : RESP_OKAY));

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      wst_q     <= W_IDLE;
      aw_have_q <= 1'b0;
      aw_addr_q <= '0;
      aw_id_q   <= '0;
      aw_len_q  <= 8'd0;
      aw_size_q <= 3'd0;
      aw_priv_q <= 2'b11;
      w_beat_q  <= 8'd0;
      b_resp_q  <= RESP_OKAY;
      bvalid_q  <= 1'b0;
    end else begin
      case (wst_q)
        W_IDLE: begin
          if (!aw_have_q && s_axi_awvalid && s_axi_awready) begin
            aw_have_q <= 1'b1;
            aw_addr_q <= s_axi_awaddr;
            aw_id_q   <= s_axi_awid;
            aw_len_q  <= s_axi_awlen;
            aw_size_q <= s_axi_awsize;
            aw_priv_q <= USE_AXUSER ? s_axi_awuser : 2'b11;
          end
          if (aw_have_q && s_axi_wvalid && s_axi_wready) begin
            b_resp_q <= wr_resp;
            if (aw_len_q == 8'd0) begin
              wst_q    <= W_RESP;
              bvalid_q <= 1'b1;
            end else begin
              // 突发写不支持：只排空 W 拍，回 SLVERR
              w_beat_q <= 8'd1;
              wst_q    <= W_BODY;
            end
          end
        end
        W_BODY: begin
          if (s_axi_wvalid && s_axi_wready) begin
            if (s_axi_wlast || (w_beat_q == aw_len_q)) begin
              bvalid_q <= 1'b1;
              wst_q    <= W_RESP;
            end else begin
              w_beat_q <= w_beat_q + 8'd1;
            end
          end
        end
        W_RESP: begin
          if (bvalid_q && s_axi_bready) begin
            bvalid_q  <= 1'b0;
            aw_have_q <= 1'b0;
            wst_q     <= W_IDLE;
          end
        end
        default: wst_q <= W_IDLE;
      endcase
    end
  end

  assign s_axi_bid    = aw_id_q;
  assign s_axi_bresp  = b_resp_q;
  assign s_axi_bvalid = bvalid_q;

  // ===========================================================================
  // 读通道时序
  // ===========================================================================
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rst_q     <= R_IDLE;
      ar_have_q <= 1'b0;
      ar_addr_q <= '0;
      ar_id_q   <= '0;
      ar_len_q  <= 8'd0;
      ar_priv_q <= 2'b11;
      r_beat_q  <= 8'd0;
      r_data_q  <= 32'd0;
      r_resp_q  <= RESP_OKAY;
      rvalid_q  <= 1'b0;
    end else begin
      case (rst_q)
        R_IDLE: begin
          if (s_axi_arvalid && s_axi_arready) begin
            ar_have_q <= 1'b1;
            ar_addr_q <= s_axi_araddr;
            ar_id_q   <= s_axi_arid;
            ar_len_q  <= s_axi_arlen;
            ar_priv_q <= USE_AXUSER ? s_axi_aruser : 2'b11;
            r_beat_q  <= 8'd0;
            if ((s_axi_arlen == 8'd0) && (s_axi_arsize == 3'b010) &&
                (s_axi_araddr[1:0] == 2'b00) &&
                (in_plic_win(s_axi_araddr) || in_clint_win(s_axi_araddr))) begin
              rst_q <= R_ACC;
            end else begin
              r_data_q  <= 32'd0;
              r_resp_q  <= !(in_plic_win(s_axi_araddr) || in_clint_win(s_axi_araddr)) ?
                           RESP_DECERR : RESP_SLVERR;
              rvalid_q  <= 1'b1;
              rst_q     <= R_RESP;
            end
          end
        end
        R_ACC: begin
          r_data_q <= plic_sel ? plic_rdata : clint_rdata;
          r_resp_q <= bus_hold_err ? RESP_SLVERR : RESP_OKAY;
          rvalid_q <= 1'b1;
          rst_q    <= R_RESP;
        end
        R_RESP: begin
          if (rvalid_q && s_axi_rready) begin
            if (r_beat_q == ar_len_q) begin
              rvalid_q  <= 1'b0;
              ar_have_q <= 1'b0;
              rst_q     <= R_IDLE;
            end else begin
              r_beat_q <= r_beat_q + 8'd1;
              r_data_q <= 32'd0;
            end
          end
        end
        default: rst_q <= R_IDLE;
      endcase
    end
  end

  assign s_axi_rid    = ar_id_q;
  assign s_axi_rdata  = r_data_q;
  assign s_axi_rresp  = r_resp_q;
  assign s_axi_rlast  = (r_beat_q == ar_len_q);
  assign s_axi_rvalid = rvalid_q;

  // 未使用输入（协议字段不在本窗口语义内）显式消费，避免 lint 噪声
  logic unused_ok;
  assign unused_ok = &{1'b0, s_axi_awprot, s_axi_arprot,
                       s_axi_awburst, s_axi_arburst,
                       (USE_AXUSER ? 2'b00 : s_axi_awuser),
                       (USE_AXUSER ? 2'b00 : s_axi_aruser),
                       ar_have_q};

endmodule
