// cluster_axi_ram.sv — 多 hart 可行性验证用的共享存储模型（2 个 AXI4 从端 → 同一份字节阵列）
//
// 目的
//   给 `verification/tb/integration/cluster/tb_cluster_2hart.sv` 提供"两个核看到同一份内存"的最小平台：
//   每个 hart 的 `openpif_core_top` 照常挂在自己的 ACE-lite/AXI4 主口上，本模块把两个主口的
//   读写落到**同一个字节阵列**。这样，"一个核写、另一个核读"的可见性就只取决于两颗核
//   （各自的 L1D/L2）之间有没有一致性机制，而不是取决于 TB 的存储模型。
//
// 地址映射（与 `rtl/mmu/openpif_sysmap.sv` 复位地图一致，见该文件 §reset）
//   0x8000_0000 + DRAM_BYTES   可缓存 DRAM（sysmap seg5 = ATTR_MEM：c=1、so=0）——核内 L1D/L2 会缓存它
//   0x0000_0000 + LOW_BYTES    非缓存窗口（sysmap seg4 = ATTR_NC：c=0）——核内 LSU 走 nc 旁路，
//                              请求直接到本模型（= 两颗核的共同一致性点）
//   0x8000_1000 + 4 KiB        tohost 魔法窗（sysmap seg0 = ATTR_IO）：写即记录（不落存储），
//                              读回最后写入值；TB 用它判"该 hart 程序结束"
//   其余地址                    读 0、写吸收（与本仓 vendor_axi_ram 的哑设备口径一致）
//
// 协议约定（与 `rtl/bus/openpif_bus_axi_master.sv` 的 as-built 一致）
//   · 只出现 INCR burst（master 把 ARBURST/AWBURST 恒接 2'b01）；ARLOCK/AWLOCK 只在
//     非缓存 LR/SC/AMO 的独占访问里为 1（I-170/I-171 的 slave 端 exclusive monitor）；
//   · 读回一拍 16 B 窗口（`addr & ~15`），RLAST 在最后一拍；
//   · 写按 WSTRB 逐字节落盘；
//   · 普通传输响应 OKAY；独占读/写按 monitor 状态回 EXOKAY/OKAY；
//   · exclusive monitor（AXI 语义：**每端口一个**监视器）：
//       - 独占读（ARLOCK=1）给该端口授予其 16 B 粒度地址的监视器并回 EXOKAY；
//       - 任意端口的**写**（普通或独占）到某粒度 ⇒ 使其它端口在该粒度上的监视器失效
//         （读不影响别人的监视器，否则两核对称跑 AMO 会锁步互抢、谁都不前进）；
//       - 独占写（AWLOCK=1）仅在"本端口仍持有该粒度监视器"时落盘并回 EXOKAY，
//         否则**不落盘**回 OKAY（AXI 语义：失败的独占写不得改动存储）；
//       - 成功的独占写消费自己的监视器；
//       - 冲突注入（验证重试路径）：普通写 PA=0x8F8 的值 N ⇒ 接下来 N 次独占写
//         强制失败（回 OKAY、不落盘），监视器同时失效。
//
// 端口用分组向量（下标 0 = hart0），避免两套 30 根信号把 TB 写成流水账。
//
// @spec-ref spec/design/microarch/l2_bus.md §9（ACE/AXI 主口）、§9.6（NC 旁路地址）
// @spec-ref spec/design/microarch/memory.md §13（PMA 属性：c/so 决定 L1D 旁路）
`timescale 1ns/1ps

module cluster_axi_ram #(
    parameter int unsigned PORTS      = 2,
    parameter int unsigned DRAM_BYTES = 16 * 1024 * 1024,
    parameter int unsigned LOW_BYTES  = 64 * 1024,
    parameter logic [39:0] DRAM_BASE  = 40'h00_8000_0000,
    parameter logic [39:0] TOHOST_LO  = 40'h00_8000_1000,
    parameter int unsigned TOHOST_BYTES = 4 * 1024,
    parameter int unsigned LAT        = 2
) (
    input  logic                     clk_i,
    input  logic                     rst_n,

    // ---- 每 hart 一个 AXI4 从端 -------------------------------------------
    input  logic [PORTS-1:0][3:0]    s_arid,
    input  logic [PORTS-1:0][39:0]   s_araddr,
    input  logic [PORTS-1:0][7:0]    s_arlen,
    input  logic [PORTS-1:0][2:0]    s_arsize,
    input  logic [PORTS-1:0][1:0]    s_arburst,
    input  logic [PORTS-1:0]         s_arvalid,
    input  logic [PORTS-1:0]         s_arlock,     // 独占读（LR/AMO 读段）
    output logic [PORTS-1:0]         s_arready,
    output logic [PORTS-1:0][3:0]    s_rid,
    output logic [PORTS-1:0][127:0]  s_rdata,
    output logic [PORTS-1:0][1:0]    s_rresp,
    output logic [PORTS-1:0]         s_rlast,
    output logic [PORTS-1:0]         s_rvalid,
    input  logic [PORTS-1:0]         s_rready,

    input  logic [PORTS-1:0][3:0]    s_awid,
    input  logic [PORTS-1:0][39:0]   s_awaddr,
    input  logic [PORTS-1:0][7:0]    s_awlen,
    input  logic [PORTS-1:0][2:0]    s_awsize,
    input  logic [PORTS-1:0][1:0]    s_awburst,
    input  logic [PORTS-1:0]         s_awvalid,
    input  logic [PORTS-1:0]         s_awlock,     // 独占写（SC/AMO 写段）
    output logic [PORTS-1:0]         s_awready,
    input  logic [PORTS-1:0][127:0]  s_wdata,
    input  logic [PORTS-1:0][15:0]   s_wstrb,
    input  logic [PORTS-1:0]         s_wlast,
    input  logic [PORTS-1:0]         s_wvalid,
    output logic [PORTS-1:0]         s_wready,
    output logic [PORTS-1:0][3:0]    s_bid,
    output logic [PORTS-1:0][1:0]    s_bresp,
    output logic [PORTS-1:0]         s_bvalid,
    input  logic [PORTS-1:0]         s_bready,

    // ---- 观测 -------------------------------------------------------------
    output logic [PORTS-1:0]         tohost_hit_o,   // 单拍脉冲：该 hart 写了 tohost 窗
    output logic [PORTS-1:0][63:0]   tohost_data_o,
    // 测试挂钩：PA 0x8E0 写 1 ⇒ 单拍脉冲（TB 据此拉起该 hart 的 mt_int）
    output logic [PORTS-1:0]         irq_req_o,
    // one-shot arming per port (TB hook)

    // ---- TB 回读口（组合；不受 AXI 时序影响）------------------------------
    input  logic [39:0]              dbg_pa0,
    input  logic [39:0]              dbg_pa1,
    output logic [63:0]              dbg_data0,
    output logic [63:0]              dbg_data1
);

  // ---------------------------------------------------------------------------
  // 存储阵列
  // ---------------------------------------------------------------------------
  logic [7:0] dram [0:DRAM_BYTES-1];   // 可缓存 DRAM（PA = DRAM_BASE + i）
  logic [7:0] lmem [0:LOW_BYTES-1];
  logic [PORTS-1:0]              irq_fired;   // T25 hook one-shot: only the first 0x8E0 write raises IRQ
  // 非缓存低区（PA = i）
  logic [PORTS-1:0][63:0] tohost_q;

  // 预装（ELF 展开的稀疏 hex，相对 DRAM_BASE 的字节偏移；格式见 verification/tb/vendor/elf2hex.py）
  string hex_path;
  initial begin
    for (int unsigned i = 0; i < DRAM_BYTES; i++) dram[i] = 8'h00;
    for (int unsigned i = 0; i < LOW_BYTES; i++)  lmem[i] = 8'h00;
    if ($value$plusargs("hex=%s", hex_path)) begin
      $readmemh(hex_path, dram);
      $display("CLUSTER_RAM: preload %0s (%0d B)", hex_path, DRAM_BYTES);
    end else begin
      $display("CLUSTER_RAM: no +hex=, DRAM starts zeroed");
    end
  end

  // ---------------------------------------------------------------------------
  // 地址译码
  // ---------------------------------------------------------------------------
  function automatic logic in_dram(input logic [39:0] a);
    in_dram = (a >= DRAM_BASE) && (a < DRAM_BASE + 40'(DRAM_BYTES));
  endfunction
  function automatic logic in_low(input logic [39:0] a);
    in_low = (a < 40'(LOW_BYTES));
  endfunction
  function automatic logic in_tohost(input logic [39:0] a);
    in_tohost = (a >= TOHOST_LO) && (a < TOHOST_LO + 40'(TOHOST_BYTES));
  endfunction

  // 组合读一个字节（tohost 窗由每 hart 的寄存器提供）
  function automatic logic [7:0] rd8(input logic [39:0] a, input int unsigned p);
    logic [39:0] ah;
    rd8 = 8'h00;
    ah  = {4'h0, a[35:0]};
    if (in_dram(a))        rd8 = dram[int'(a - DRAM_BASE)];
    else if (in_low(a))    rd8 = lmem[int'(a)];
    else if (in_tohost(a)) rd8 = tohost_q[p][int'(a[2:0]) * 8 +: 8];
  endfunction

  function automatic logic [127:0] rd_beat(input logic [39:0] a, input int unsigned p);
    logic [39:0] a16;
    a16 = {a[39:4], 4'h0};
    for (int unsigned i = 0; i < 16; i++) rd_beat[i*8 +: 8] = rd8(a16 + 40'(i), p);
  endfunction

  // ---------------------------------------------------------------------------
  // 每从端 FSM（读状态 / 写状态各一份，读写可并行）
  // ---------------------------------------------------------------------------
  typedef enum logic [1:0] {R_IDLE, R_DELAY, R_VALID} r_state_e;
  typedef enum logic [1:0] {W_IDLE, W_DATA, W_RESP}  w_state_e;

  r_state_e             r_state [PORTS];
  w_state_e             w_state [PORTS];
  logic [39:0]          r_addr [PORTS];
  logic [7:0]           r_len  [PORTS];
  logic [7:0]           r_beat [PORTS];
  logic [2:0]           r_size [PORTS];
  logic [3:0]           r_id   [PORTS];
  logic [15:0]          r_cnt  [PORTS];
  logic [127:0]         r_data [PORTS];

  logic [39:0]          w_addr [PORTS];
  logic [7:0]           w_len  [PORTS];
  logic [7:0]           w_beat [PORTS];
  logic [3:0]           w_id   [PORTS];
  logic [15:0]          w_cnt  [PORTS];

  // ---- exclusive monitor（I-170/I-171）----------------------------------
  logic [PORTS-1:0] ex_v_q;         // 每端口监视器有效
  logic [PORTS-1:0][39:0] ex_addr_q;// 每端口监视器的 16 B 粒度地址
  logic [15:0]      ex_fail_q;      // 注入的独占写失败次数
  longint unsigned  ex_ok_cnt, ex_fail_cnt;   // 观测：独占写成功/失败计数
  logic [PORTS-1:0] r_excl;         // 本笔读是独占读（回 EXOKAY）
  logic [PORTS-1:0] w_excl_q;       // 本笔写是独占写
  logic [PORTS-1:0] w_resp_excl;    // 本笔写的响应是 EXOKAY
  logic             wr_ok_v;        // 本拍 W beat 是否允许落盘（独占写）

  // 过程内临时量（在 always_ff 的 for 循环里逐端口使用；SV 不允许在过程块中就地
  // 声明"循环内局部变量"在多工具上一致工作，故提到模块作用域）
  logic [39:0]          fsm_nxt;
  logic [39:0]          fsm_beat;

  for (genvar g = 0; g < PORTS; g++) begin : g_port_view
    assign s_arready[g] = (r_state[g] == R_IDLE);
    assign s_rvalid[g]  = (r_state[g] == R_VALID);
    assign s_rid[g]     = r_id[g];
    assign s_rdata[g]   = r_data[g];
    assign s_rresp[g]   = r_excl[g] ? 2'b01 : 2'b00;   // 01 = EXOKAY
    assign s_rlast[g]   = (r_beat[g] == r_len[g]);

    assign s_awready[g] = (w_state[g] == W_IDLE);
    assign s_wready[g]  = (w_state[g] == W_DATA);
    assign s_bvalid[g]  = (w_state[g] == W_RESP) && (w_cnt[g] == 16'd0);
    assign s_bid[g]     = w_id[g];
    assign s_bresp[g]   = w_resp_excl[g] ? 2'b01 : 2'b00;   // 01 = EXOKAY
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ex_v_q <= '0; ex_addr_q <= '0; ex_fail_q <= '0;
      ex_ok_cnt <= 0; ex_fail_cnt <= 0;
      for (int unsigned p = 0; p < PORTS; p++) begin
        r_state[p] <= R_IDLE; r_addr[p] <= '0; r_len[p] <= '0; r_beat[p] <= '0;
        r_size[p]  <= '0;     r_id[p]   <= '0; r_cnt[p] <= '0; r_data[p] <= '0;
        w_state[p] <= W_IDLE; w_addr[p] <= '0; w_len[p] <= '0; w_beat[p] <= '0;
        w_id[p]    <= '0;     w_cnt[p]  <= '0;
        tohost_q[p] <= '0;    tohost_hit_o[p] <= 1'b0;
        r_excl[p] <= 1'b0; w_excl_q[p] <= 1'b0; w_resp_excl[p] <= 1'b0;
        irq_req_o[p] <= 1'b0;
        irq_fired[p] <= 1'b0;
      end
    end else begin
      for (int unsigned p = 0; p < PORTS; p++) begin
        tohost_hit_o[p] <= 1'b0;

        // ---- 读 ----------------------------------------------------------
        case (r_state[p])
          R_IDLE: if (s_arvalid[p]) begin
            r_excl[p] <= s_arlock[p];
            if (s_arlock[p]) begin
              // 独占读：只给**本端口**授予监视器（不影响其它端口的监视器）
              ex_v_q[p]    <= 1'b1;
              ex_addr_q[p] <= {s_araddr[p][39:4], 4'h0};
            end
            r_addr[p] <= s_araddr[p];
            r_len[p]  <= s_arlen[p];
            r_size[p] <= s_arsize[p];
            r_id[p]   <= s_arid[p];
            r_beat[p] <= 8'd0;
            r_cnt[p]  <= (LAT == 0) ? 16'd0 : 16'(LAT - 1);
            r_data[p] <= rd_beat(s_araddr[p], p);
            r_state[p] <= (LAT == 0) ? R_VALID : R_DELAY;
          end
          R_DELAY: begin
            if (r_cnt[p] == 16'd0) begin
              r_data[p]  <= rd_beat(r_addr[p], p);
              r_state[p] <= R_VALID;
            end else begin
              r_cnt[p] <= r_cnt[p] - 16'd1;
            end
          end
          R_VALID: if (s_rready[p]) begin
            if (s_rlast[p]) begin
              r_state[p] <= R_IDLE;
            end else begin
              fsm_nxt = r_addr[p] + (40'(1) << r_size[p]);
              r_addr[p] <= fsm_nxt;
              r_beat[p] <= r_beat[p] + 8'd1;
              r_cnt[p]  <= (LAT == 0) ? 16'd0 : 16'(LAT - 1);
              r_data[p] <= rd_beat(fsm_nxt, p);
              r_state[p] <= (LAT == 0) ? R_VALID : R_DELAY;
            end
          end
          default: r_state[p] <= R_IDLE;
        endcase

        // ---- 写 ----------------------------------------------------------
        case (w_state[p])
          W_IDLE: if (s_awvalid[p]) begin
            w_excl_q[p] <= s_awlock[p];
            w_addr[p] <= s_awaddr[p];
            w_len[p]  <= s_awlen[p];
            w_id[p]   <= s_awid[p];
            w_beat[p] <= 8'd0;
            w_state[p] <= W_DATA;
          end
          W_DATA: if (s_wvalid[p]) begin
            fsm_beat = {w_addr[p] [39:4], 4'h0};
            // 独占写：只有"本端口仍持有该 16 B 粒度监视器且未被注入失败"才落盘
            if (w_excl_q[p]) begin
              wr_ok_v = ex_v_q[p] && (ex_addr_q[p] == {w_addr[p][39:4], 4'h0}) &&
                        (ex_fail_q == 16'd0);
            end else begin
              wr_ok_v = 1'b1;
            end
            // 逐字节落盘（tohost 窗写吸收并记录）
            for (int unsigned b = 0; b < 16; b++) begin
              if (s_wstrb[p][b] && wr_ok_v) begin
                if (in_dram(fsm_beat + 40'(b)))
                  dram[int'(fsm_beat + 40'(b) - DRAM_BASE)] <= s_wdata[p][b*8 +: 8];
                else if (in_low(fsm_beat + 40'(b)))
                  lmem[int'(fsm_beat + 40'(b))] <= s_wdata[p][b*8 +: 8];
              end
            end
            // 冲突注入（验证 AMO/SC 的重试路径）：普通写 0x8F0 = N ⇒ 下 N 次独占写失败
            if (!w_excl_q[p] && (fsm_beat == 40'h8F0) && wr_ok_v) begin
              ex_fail_q <= s_wdata[p][15:0];
              $display("CLUSTER_EXCL inject_fail=%0d t=%0t", s_wdata[p][15:0], $time);
            end
            // 任何写都使**其它端口**在同粒度上的监视器失效；本端口的独占写无论
            //   成败都消费自己的监视器（普通写也清自己的）。
            for (int unsigned q = 0; q < PORTS; q++) begin
              if (ex_v_q[q] && (ex_addr_q[q] == fsm_beat) &&
                  ((q != p) || !wr_ok_v)) begin
                ex_v_q[q] <= 1'b0;
              end
            end
            if (w_excl_q[p]) begin
              if (wr_ok_v) begin
                ex_ok_cnt <= ex_ok_cnt + 1;
                ex_v_q[p] <= 1'b0;          // 成功的独占写消费监视器
              end else begin
                ex_fail_cnt <= ex_fail_cnt + 1;
                if (ex_fail_q != 16'd0) ex_fail_q <= ex_fail_q - 16'd1;
                ex_v_q[p] <= 1'b0;
              end
              w_resp_excl[p] <= wr_ok_v;
            end else begin
              w_resp_excl[p] <= 1'b0;
            end
            // 中断触发挂钩（T25）：普通写 0x8E0 = 1 ⇒ 单拍脉冲
            irq_req_o[p] <= 1'b0;
            if (!w_excl_q[p] && (fsm_beat == 40'h8E0) && wr_ok_v &&
                (s_wdata[p][0] == 1'b1) && !irq_fired[p]) begin
              irq_req_o[p] <= 1'b1;
              irq_fired[p] <= 1'b1;
            end
            if (wr_ok_v && in_tohost(fsm_beat)) begin
              tohost_q[p]     <= s_wdata[p];
              tohost_hit_o[p] <= 1'b1;
              $display("CLUSTER_TOHOST hart%0d value=%h t=%0t", p, s_wdata[p], $time);
            end
            if ((w_beat[p] == w_len[p]) || s_wlast[p]) begin
              w_cnt[p]   <= (LAT == 0) ? 16'd0 : 16'(LAT - 1);
              w_state[p] <= W_RESP;
            end else begin
              w_addr[p] <= w_addr[p] + (40'(1) << s_awsize[p]);
              w_beat[p] <= w_beat[p] + 8'd1;
            end
          end
          W_RESP: begin
            if (w_cnt[p] == 16'd0) begin
              if (s_bready[p]) w_state[p] <= W_IDLE;
            end else begin
              w_cnt[p] <= w_cnt[p] - 16'd1;
            end
          end
          default: w_state[p] <= W_IDLE;
        endcase
      end
    end
  end

  // ---- 观测输出 -----------------------------------------------------------
  always_comb begin
    for (int unsigned p = 0; p < PORTS; p++) tohost_data_o[p] = tohost_q[p];
  end

  // 供 TB 直接回读（层次引用不可移植；给一份显式回读口）：
  //   `dbg_word(pa)` = 该 PA 起 8 B 小端值；未映射返回 0。
  function automatic logic [63:0] dbg_word(input logic [39:0] pa);
    logic [63:0] v;
    v = '0;
    for (int unsigned i = 0; i < 8; i++) begin
      if (in_dram(pa + 40'(i)))       v[i*8 +: 8] = dram[int'(pa + 40'(i) - DRAM_BASE)];
      else if (in_low(pa + 40'(i)))   v[i*8 +: 8] = lmem[int'(pa + 40'(i))];
    end
    return v;
  endfunction

  assign dbg_data0 = dbg_word(dbg_pa0);
  assign dbg_data1 = dbg_word(dbg_pa1);

endmodule
