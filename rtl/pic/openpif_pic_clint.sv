// =============================================================================
// 文件: rtl/pic/openpif_pic_clint.sv
// 模块: openpif_pic_clint — CLINT 核局部中断控制器（R3S1 §10.1，PDF p113–p119）
//
// 功能（spec/ip/interrupt_bus.md §1.1–§1.2）:
//   * 每 hart 一组 MSIP / SSIP（仅 bit0 有效，高位读 0）与 MTIMECMP / STIMECMP
//     （64 bit，复位 0xFFFF_FFFF_FFFF_FFFF）。
//   * 计时器：CLINT_MTIME / CLINT_STIME 读同一个 64 bit 系统计数器
//     `i_sys_cnt`（A-25：SoC 预同步到 PIC 域），**只读**；比较规则
//     `{CMPH,CMPL} <= mtime`（等价 `mtime >= cmp`）产生计时器中断。
//   * 门控：`ss_int = SSIP & CLINTEE`；`st_int = (mtime >= STIMECMP) & CLINTEE
//     & ~STCE`（§1.2「S 模式计时器中断的双重条件」）。
//   * `MTIME_INTERNAL=1` 时用模块内自由运行计数器（自包含 TB 用）；默认 0 取
//     `i_sys_cnt`（SoC 统一计时器，A-25）。
//
// 寄存器映射（窗口内偏移；与手册低 16 位偏移一致，A-19）:
//   0x0000 + 4*h   MSIP[h]        R/W  bit0 有效
//   0x4000 + 8*h   MTIMECMP[h]    R/W  +0 低字，+4 高字
//   0xBFF8/BFFC    MTIME 低/高    只读（写忽略）
//   0xC000 + 4*h   SSIP[h]        R/W  bit0 有效
//   0xD000 + 8*h   STIMECMP[h]    R/W  +0 低字，+4 高字
//   0xFFF8/FFFC    STIME 低/高    只读
//
// 权限（§1.1，越权按总线错误处理，U-12）：M 全部；S 仅 SSIP/STIMECMP；U 全部
// 拒绝。窗口内未实现的偏移读 0 / 写忽略、不报错。
//
// 时钟/复位: clk（PIC 域）/ rst_n（异步置位低有效）。
// 时序: 组合读、时钟沿提交写（1 拍）。
//
// @spec-ref spec/ip/interrupt_bus.md §1.1 §1.2 §4.2（I-01…I-05）
// @spec-ref spec/design/assumptions.md#A-25（系统计时器由 SoC 提供）、#A-28
// @agent-caution:
//   1) MTIME 只读、默认由 `i_sys_cnt` 直接给出。软件写 MTIME/STIME 无副作用。
//   2) MTIMECMP/STIMECMP 高低字分两次写入不保证原子（A-28），软件先写高字。
//   3) 本模块不判「S 态只能访问自己的 hart」：AXI 从口是多核共享的一条，没有
//      唯一 requester hart。S 态可访问任一 hart 的 SSIP/STIMECMP（差异登记在
//      TB 与 assumptions）。
// =============================================================================

module openpif_pic_clint #(
  parameter int unsigned N_CORES       = 1,
  parameter bit          MTIME_INTERNAL = 1'b0
) (
  input  logic              clk,
  input  logic              rst_n,

  // ---- 内部寄存器总线（由 openpif_pic_top 的 AXI 从口驱动）----
  input  logic              i_wr,
  input  logic [15:0]       i_off,       // 64 KiB 窗口内字节偏移
  input  logic [1:0]        i_priv,      // 2'b11=M, 2'b01=S, 其余=U
  input  logic [31:0]       i_wdata,
  input  logic [3:0]        i_wstrb,
  output logic [31:0]       o_rdata,
  output logic              o_err,

  // ---- 系统计时器与门控 ----
  input  logic [63:0]       i_sys_cnt,   // 已同步到 PIC 时钟域的系统计数器
  input  logic [N_CORES-1:0] i_clint_ee, // mxstatus.CLINTEE
  input  logic [N_CORES-1:0] i_stce,     // menvcfg.STCE

  // ---- 中断输出（PIC 域电平）----
  output logic [N_CORES-1:0] o_irq_ms,
  output logic [N_CORES-1:0] o_irq_mt,
  output logic [N_CORES-1:0] o_irq_ss,
  output logic [N_CORES-1:0] o_irq_st
);

  localparam logic [15:0] OFF_MSIP     = 16'h0000;
  localparam logic [15:0] OFF_MTIMECMP = 16'h4000;
  localparam logic [15:0] OFF_MTIME    = 16'hBFF8;
  localparam logic [15:0] OFF_SSIP     = 16'hC000;
  localparam logic [15:0] OFF_STIMECMP = 16'hD000;
  localparam logic [15:0] OFF_STIME    = 16'hFFF8;
  localparam logic [15:0] OFF_MSIP_TOP = 16'h0400;   // 256 个 hart 的字阵列
  localparam logic [15:0] OFF_MCMP_TOP = 16'h4800;
  localparam logic [15:0] OFF_SSIP_TOP = 16'hC400;
  localparam logic [15:0] OFF_SCMP_TOP = 16'hD800;

  localparam int unsigned HIDXW = (N_CORES < 2) ? 1 : $clog2(N_CORES);

  // ===========================================================================
  // 状态
  // ===========================================================================
  logic [N_CORES-1:0]  msip_q;
  logic [N_CORES-1:0]  ssip_q;
  logic [63:0]         mtimecmp_q [N_CORES];
  logic [63:0]         stimecmp_q [N_CORES];
  logic [63:0]         mtime_int_q;

  logic [63:0] mtime;
  assign mtime = MTIME_INTERNAL ? mtime_int_q : i_sys_cnt;

  // ===========================================================================
  // 地址译码
  // ===========================================================================
  logic        sel_msip, sel_ssip, sel_mcmp, sel_scmp;
  logic [7:0]  h_msip, h_ssip, h_mcmp, h_scmp;
  logic        v_msip, v_ssip, v_mcmp, v_scmp, v_mtime, v_stime;

  assign sel_msip  = (i_off < OFF_MSIP_TOP);   // OFF_MSIP = 0
  assign sel_ssip  = (i_off >= OFF_SSIP)     && (i_off < OFF_SSIP_TOP);
  assign sel_mcmp  = (i_off >= OFF_MTIMECMP) && (i_off < OFF_MCMP_TOP);
  assign sel_scmp  = (i_off >= OFF_STIMECMP) && (i_off < OFF_SCMP_TOP);

  assign h_msip = 8'((i_off - OFF_MSIP)     >> 2);
  assign h_ssip = 8'((i_off - OFF_SSIP)     >> 2);
  assign h_mcmp = 8'((i_off - OFF_MTIMECMP) >> 3);
  assign h_scmp = 8'((i_off - OFF_STIMECMP) >> 3);

  assign v_msip = sel_msip && (int'(h_msip) < N_CORES);
  assign v_ssip = sel_ssip && (int'(h_ssip) < N_CORES);
  assign v_mcmp = sel_mcmp && (int'(h_mcmp) < N_CORES);
  assign v_scmp = sel_scmp && (int'(h_scmp) < N_CORES);
  assign v_mtime = (i_off == 16'hBFF8) || (i_off == 16'hBFFC);
  assign v_stime = (i_off == 16'hFFF8) || (i_off == 16'hFFFC);

  // ===========================================================================
  // 组合读 + 权限/对齐错误
  // ===========================================================================
  always_comb begin
    o_rdata = 32'd0;
    o_err   = 1'b0;
    if ((i_priv != 2'b11) && (i_priv != 2'b01)) begin
      o_err = 1'b1;                                     // U 态无权限
    end else if (i_off[1:0] != 2'b00) begin
      o_err = 1'b1;                                     // 仅字对齐（§1.1）
    end else if (i_priv == 2'b01 && (sel_msip || sel_mcmp || v_mtime)) begin
      o_err = 1'b1;                                     // S 态仅 SSIP/STIMECMP
    end else if (i_priv == 2'b01 && v_stime) begin
      o_err = 1'b1;                                     // STIME 是 M 级只读寄存器
    end else if (v_mtime) begin
      o_rdata = i_off[2] ? mtime[63:32] : mtime[31:0];
    end else if (v_msip) begin
      o_rdata = {31'd0, msip_q[HIDXW'(h_msip)]};
    end else if (v_mcmp) begin
      o_rdata = i_off[2] ? mtimecmp_q[HIDXW'(h_mcmp)][63:32]
                         : mtimecmp_q[HIDXW'(h_mcmp)][31:0];
    end else if (v_stime) begin
      o_rdata = i_off[2] ? mtime[63:32] : mtime[31:0];
    end else if (v_ssip) begin
      o_rdata = {31'd0, ssip_q[HIDXW'(h_ssip)]};
    end else if (v_scmp) begin
      o_rdata = i_off[2] ? stimecmp_q[HIDXW'(h_scmp)][63:32]
                         : stimecmp_q[HIDXW'(h_scmp)][31:0];
    end
  end

  // ===========================================================================
  // 中断输出
  // ===========================================================================
  always_comb begin
    for (int h = 0; h < int'(N_CORES); h++) begin
      o_irq_ms[h] = msip_q[h];
      o_irq_mt[h] = (mtime >= mtimecmp_q[h]);
      o_irq_ss[h] = ssip_q[h] & i_clint_ee[h];
      o_irq_st[h] = (mtime >= stimecmp_q[h]) & i_clint_ee[h] & ~i_stce[h];
    end
  end

  // ===========================================================================
  // 计时器自增（仅 MTIME_INTERNAL=1 时使用）
  // ===========================================================================
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) mtime_int_q <= 64'd0;
    else        mtime_int_q <= mtime_int_q + 64'd1;
  end

  // ===========================================================================
  // 写
  // ===========================================================================
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      msip_q <= '0;
      ssip_q <= '0;
      for (int h = 0; h < int'(N_CORES); h++) begin
        mtimecmp_q[h] <= 64'hFFFF_FFFF_FFFF_FFFF;
        stimecmp_q[h] <= 64'hFFFF_FFFF_FFFF_FFFF;
      end
    end else if (i_wr && !o_err) begin
      if (v_msip && i_wstrb[0]) msip_q[HIDXW'(h_msip)] <= i_wdata[0];
      if (v_ssip && i_wstrb[0]) ssip_q[HIDXW'(h_ssip)] <= i_wdata[0];
      if (v_mcmp) begin
        if (i_off[2]) begin
          for (int b = 0; b < 4; b++)
            if (i_wstrb[b]) mtimecmp_q[HIDXW'(h_mcmp)][32 + 8*b +: 8] <= i_wdata[8*b +: 8];
        end else begin
          for (int b = 0; b < 4; b++)
            if (i_wstrb[b]) mtimecmp_q[HIDXW'(h_mcmp)][8*b +: 8] <= i_wdata[8*b +: 8];
        end
      end
      if (v_scmp) begin
        if (i_off[2]) begin
          for (int b = 0; b < 4; b++)
            if (i_wstrb[b]) stimecmp_q[HIDXW'(h_scmp)][32 + 8*b +: 8] <= i_wdata[8*b +: 8];
        end else begin
          for (int b = 0; b < 4; b++)
            if (i_wstrb[b]) stimecmp_q[HIDXW'(h_scmp)][8*b +: 8] <= i_wdata[8*b +: 8];
        end
      end
      // MTIME/STIME/未实现偏移：只读或保留，写忽略
    end
  end

endmodule
