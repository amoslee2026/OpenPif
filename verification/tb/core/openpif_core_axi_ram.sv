// openpif_core_axi_ram.sv — core 级 ELF 仿真的 AXI4 从端内存模型（DRAM + tohost/UART MMIO）
//
// 职责
//   1) 一片连续 DRAM（默认基址 0x8000_0000，16 MiB），以 64-bit 字存储；
//      AXI4 读/写各一条 FSM，支持 INCR 突发（ARSIZE 0..4 = 1/2/4/8/16 字节）
//      与窄传输的 lane 语义（读数据放在地址对应的 lane 上，写用 WSTRB 选字节）；
//   2) 读延迟可配（`latency_i` = AR 握手到首拍 R 的周期数，也是每拍之间的间隔）；
//      写延迟同源（WLAST 到 B 的周期数）；
//   3) tohost 写监视：命中 `tohost_addr_i` 的 8 字节窗口时按字节合并出完整的
//      64-bit 值，在突发末拍给出 `tohost_we` 脉冲 + `tohost_data`（写本身照常
//      落在 DRAM 里，读回仍然是内存值，与 models/model_v2/mem 的行为一致）；
//   4) UART TX（0x1000_0000）写监视：`uart_we/uart_data` 单拍脉冲；
//   5) `err_o`：访问落在 DRAM 之外（UART 与 RTL sysmap 声明的平台段除外）时给出
//      单拍错误脉冲（RRESP/BRESP 仍然 OKAY，只做统计，便于早期发现地址错误）。
//   6) **平台声明段**（`plat_declared`）：RTL `openpif_sysmap` 复位地图里声明、
//      但本模型没有存储实体的地址（BOOTROM 0x0..0xFFFF、CLINT、PLIC、备用 IO、
//      UART 64 KiB 窗口）。它们读回 0、写吸收、恒 OKAY —— 与 `ERR_ON_OOB` 无关。
//      理由：RTL 侧这些地址是**合法**存储/外设（BOOTROM 段还带 x=1，允许取指）；
//      把它们当越界回 SLVERR 会让"投机取指走到 BOOTROM"变成架构 access fault，
//      即用测试平台的内存缺口制造不合法激励（见 I-CMP-SHA-MAIN 定位）。
//
// 时序 / 复位
//   单时钟 `clk_i`，异步置位、同步释放的低有效复位 `rst_n`。复位只清 FSM，
//   DRAM 内容复位后为 X/0（由 TB 用 $readmemh 预装镜像）。
//
// 关键不变量
//   I-1 同一时刻最多一个读突发和一个写突发在飞（ARREADY/AWREADY 只在空闲拍为 1），
//       TB 侧无需处理多 ID 乱序。
//   I-2 读数据在 RVALID 拍由 DRAM 组合读出，握手边沿采样；与同拍写不冲突
//      （TB 采样的是边沿前的值）。
//   I-3 WSTRB 的 bit n 对应 `(beat_addr & ~15) + n` 字节，窄传输也不例外。
//   I-4 tohost 值按字节合并，`tohost_we` 在该突发 WLAST 拍给出，因此一次突发内
//      分多拍写 8 字节也能拿到完整值。
//
// @spec-ref spec/design/microarch/l2_bus.md §6（AXI/ACE 主口行为，本模块是它的从端对偶）
// @spec-ref models/model_v2/README.md（内存映射：RAM 0x8000_0000、UART 0x1000_0000、tohost 写即停）
`timescale 1ns/1ps
module openpif_core_axi_ram #(
    parameter logic [63:0] BASE      = 64'h0000_0000_8000_0000,
    parameter int unsigned MEM_BYTES = 16 * 1024 * 1024,
    parameter logic [63:0] UART_ADDR = 64'h0000_0000_1000_0000,
    // 越界访问的总线响应：1 = RRESP/BRESP 回 SLVERR（RTL 的 access fault 通路据此
    // 产生 cause 5/7）；0 = 保持历史行为（响应 OKAY、只统计 `err_o`）。
    // **口径**：只有"本模型没实现、且 RTL sysmap 也没声明"的地址才算越界
    //   （`plat_declared` 声明的平台段不算，见文件头 6)）。
    parameter bit ERR_ON_OOB = 1'b1
) (
    input  logic          clk_i,
    input  logic          rst_n,

    // ---- 时延 / 地址配置（TB 从 plusarg 与 ELF 符号驱动）-------------------
    input  logic [15:0]   latency_i,      // 读/写响应延迟（周期）
    input  logic [63:0]   tohost_addr_i,  // tohost 监视地址（ELF 符号，缺省 0x8000_1000）

    // ---- AXI4 从端：读地址 -------------------------------------------------
    input  logic [3:0]    s_arid,
    input  logic [63:0]   s_araddr,
    input  logic [7:0]    s_arlen,
    input  logic [2:0]    s_arsize,
    input  logic [1:0]    s_arburst,
    input  logic          s_arvalid,
    output logic          s_arready,
    output logic [3:0]    s_rid,
    output logic [127:0]  s_rdata,
    output logic [1:0]    s_rresp,
    output logic          s_rlast,
    output logic          s_rvalid,
    input  logic          s_rready,

    // ---- AXI4 从端：写地址 / 写数据 / 写响应 -------------------------------
    input  logic [3:0]    s_awid,
    input  logic [63:0]   s_awaddr,
    input  logic [7:0]    s_awlen,
    input  logic [2:0]    s_awsize,
    input  logic [1:0]    s_awburst,
    input  logic          s_awvalid,
    output logic          s_awready,
    input  logic [127:0]  s_wdata,
    input  logic [15:0]   s_wstrb,
    input  logic          s_wlast,
    input  logic          s_wvalid,
    output logic          s_wready,
    output logic [3:0]    s_bid,
    output logic [1:0]    s_bresp,
    output logic          s_bvalid,
    input  logic          s_bready,

    // ---- MMIO / 统计侧带 ---------------------------------------------------
    output logic          tohost_we,
    output logic [63:0]   tohost_data,
    output logic          uart_we,
    output logic [7:0]    uart_data,
    output logic          err_o,

    // ---- 镜像预装口（TB 在复位期间逐字写入；ELF 由 C++ 驱动解析）-----------
    input  logic          pre_we,
    input  logic [63:0]   pre_addr,
    input  logic [63:0]   pre_data,

    // ---- DRAM 窥视口（TB 的 +dump= 用：组合读出任意字）---------------------
    input  logic [31:0]   peek_idx,
    output logic [63:0]   peek_data
);

  localparam int unsigned WORDS = MEM_BYTES / 8;
  localparam int unsigned LANES = 16;          // 128-bit 数据总线
  localparam int unsigned BLK   = 16;          // 一个总线字 = 16 字节

  logic [63:0] mem [0:WORDS-1];

  // ---------------------------------------------------------------------------
  // DRAM 字节访问（越界读返回 0，越界写丢弃并报 err）
  // ---------------------------------------------------------------------------
  function automatic logic [7:0] mem_rd8(input logic [63:0] a);
    int unsigned idx;
    if (a < BASE) return 8'h00;
    if ((a - BASE) >= 64'(MEM_BYTES)) return 8'h00;
    idx = int'(a - BASE);
    return mem[idx >> 3][idx[2:0]*8 +: 8];
  endfunction

  function automatic logic mem_in_range(input logic [63:0] a);
    return (a >= BASE) && ((a - BASE) < 64'(MEM_BYTES));
  endfunction

  // UART TX 窗口（0x1000_0000..+3）是唯一的低区「合法」地址：写吸收、读回 0。
  function automatic logic uart_in_range(input logic [63:0] a);
    return (a >= UART_ADDR) && ((a - UART_ADDR) < 64'd4);
  endfunction

  function automatic logic in_win(input logic [63:0] a, input logic [63:0] base,
                                   input logic [63:0] len);
    return (a >= base) && ((a - base) < len);
  endfunction

  // RTL sysmap（`rtl/mmu/openpif_sysmap.sv` 复位值）声明、但本模型没有存储实体的段：
  //   段 4 BOOTROM  0x0000_0000..0x0000_FFFF（NC：c=0、r=1、w=0、**x=1**）
  //   段 1 UART     0x1000_0000..0x1000_FFFF（IO；+0..3 由 uart_in_range 建模）
  //   段 2 CLINT    0x0200_0000..0x0200_FFFF（IO）
  //   段 3 PLIC     0x0C00_0000..0x0C3F_FFFF（IO，4 MiB）
  //   段 6/7 备用 IO 0x4000_0000 / 0x5000_0000 各 64 KiB
  // 语义：读回 0、写吸收、响应 OKAY；**不计入越界、不回 SLVERR**。RTL 侧这些地址
  //   是合法存储/外设（BOOTROM 段可取指），把它们当越界回 SLVERR 会把"投机取指
  //   走到 BOOTROM"变成架构 access fault —— 用 TB 的内存缺口制造不合法激励。
  function automatic logic plat_declared(input logic [63:0] a);
    return (a < 64'h0000_0000_0001_0000) ||
           in_win(a, 64'h0000_0000_1000_0000, 64'h0001_0000) ||
           in_win(a, 64'h0000_0000_0200_0000, 64'h0001_0000) ||
           in_win(a, 64'h0000_0000_0C00_0000, 64'h0040_0000) ||
           in_win(a, 64'h0000_0000_4000_0000, 64'h0001_0000) ||
           in_win(a, 64'h0000_0000_5000_0000, 64'h0001_0000);
  endfunction

  // A-150（2026-11-13）「强序段判 NC、不 cache、不 fault」的平台侧吸收面。
  //   RTL `openpif_mmu_pma` 把**区间外**（不落任何 sysmap 段）的 PA 一律译成默认
  //   Device（`so=1`、`io=1`）；这类访问经 SO/NC 旁路真发到总线，平台互连按设备
  //   响应（读 0、写吸收、OKAY）。ISS 的 `MMU.Load/Store` 同步成「读 0 / 写忽略」。
  //   `plat_declared` 只覆盖了 sysmap 复位段的**具体窗口**；平台真正的默认 Device
  //   空间是 DRAM 基址以下的整个低区（UART/CLINT/PLIC 窗口之外还有 `m3_mem` 的
  //   `0x0B00_0020`、`m3_smmio`/`m3_pte_visibility` 的 `0x1001_e000`、`0x4004_0000`
  //   等任意默认 Device 地址）。这些地址不落任何段 → RTL 译成 Device → 发总线，
  //   但若 TB 只按 `plat_declared` 判越界就会回 SLVERR，被 RTL 收成 access fault 7
  //   （`m3_pte_visibility` S8d / `m3_mem` T10-T11 / `m3_smmio` 的红点）。
  //   `plat_device` 把 DRAM 基址以下的整个设备区判为「平台默认 Device」：读 0、
  //   写吸收、OKAY，与 ISS 白名单吸收同源。DRAM 段内（`>= BASE`）未实现的地址仍由
  //   `ERR_ON_OOB` 收口（真正的越界读/写）。
  function automatic logic plat_device(input logic [63:0] a);
    return (a < BASE);
  endfunction

  // 一个总线字的 16 字节（地址必须 16 字节对齐）
  function automatic logic [127:0] mem_rd_beat(input logic [63:0] a_aligned);
    logic [127:0] d;
    for (int unsigned i = 0; i < LANES; i++) d[i*8 +: 8] = mem_rd8(a_aligned + 64'(i));
    return d;
  endfunction

  // 窄传输下一拍地址：按 size 递增，跨 16 字节边界时回卷到下一个总线字起点
  function automatic logic [63:0] beat_next(input logic [63:0] a, input logic [2:0] size);
    logic [63:0] nxt;
    logic [63:0] nbytes;
    nbytes = 64'(1) << size;
    nxt = a + nbytes;
    if ((nxt[3:0] != 4'h0) && (({4'h0, a[3:0]} + {4'h0, nbytes[3:0]}) >= 8'(BLK))) begin
      nxt = (a & ~64'hF) + 64'(BLK);
    end
    return nxt;
  endfunction

  assign peek_data = mem[peek_idx & (WORDS-1)];

  logic rsp_oob;   // 本拍读数据拍是否落在"未实现且未声明"的地址

  // ---------------------------------------------------------------------------
  // 读 FSM
  // ---------------------------------------------------------------------------
  typedef enum logic [1:0] {R_IDLE, R_DELAY, R_VALID} r_state_e;
  r_state_e r_state;
  logic [63:0] r_addr;
  logic [7:0]  r_len, r_beat;
  logic [2:0]  r_size;
  logic [3:0]  r_id;
  logic [15:0] r_cnt;

  assign s_arready = (r_state == R_IDLE);
  assign s_rvalid  = (r_state == R_VALID);
  assign s_rid     = r_id;
  assign s_rdata   = mem_rd_beat(r_addr & ~64'hF);
  // 越界读回 SLVERR（`ERR_ON_OOB`；UART 窗口读回 0 且正常响应）。RTL 侧把该错误
  // 变成 load/LR 的 access fault（cause 5）或取指的 instruction access fault（cause 1）。
  // 越界 = 本模型没实现 **且** RTL sysmap 也没声明（`plat_declared` 除外）。
  assign rsp_oob = !mem_in_range(r_addr) && !uart_in_range(r_addr) &&
                   !plat_declared(r_addr) && !plat_device(r_addr);
  always_comb begin
    s_rresp = 2'b00;
    if (ERR_ON_OOB && rsp_oob)
      s_rresp = 2'b10;
  end
  assign s_rlast   = (r_beat == r_len);

  always_ff @(posedge clk_i) begin
    if (!rst_n) begin
      r_state <= R_IDLE;
      r_addr  <= '0;
      r_len   <= '0;
      r_beat  <= '0;
      r_size  <= '0;
      r_id    <= '0;
      r_cnt   <= '0;
    end else begin
      case (r_state)
        R_IDLE: if (s_arvalid) begin
          r_addr  <= s_araddr;
          r_len   <= s_arlen;
          r_size  <= s_arsize;
          r_id    <= s_arid;
          r_beat  <= 8'd0;
          r_cnt   <= (latency_i == 16'd0) ? 16'd0 : (latency_i - 16'd1);
          r_state <= (latency_i == 16'd0) ? R_VALID : R_DELAY;
        end
        R_DELAY: begin
          if (r_cnt == 16'd0) r_state <= R_VALID;
          else r_cnt <= r_cnt - 16'd1;
        end
        R_VALID: if (s_rready) begin
          if (s_rlast) begin
            r_state <= R_IDLE;
          end else begin
            r_beat  <= r_beat + 8'd1;
            r_addr  <= beat_next(r_addr, r_size);
            r_cnt   <= (latency_i == 16'd0) ? 16'd0 : (latency_i - 16'd1);
            r_state <= (latency_i == 16'd0) ? R_VALID : R_DELAY;
          end
        end
        default: r_state <= R_IDLE;
      endcase
    end
  end

  // ---------------------------------------------------------------------------
  // 写 FSM
  // ---------------------------------------------------------------------------
  typedef enum logic [1:0] {W_IDLE, W_DATA, W_RESP} w_state_e;
  w_state_e w_state;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] w_addr;
  logic [7:0]  w_len, w_beat;   // 仅用于调试观察：本从端按 WLAST 收拍
  /* verilator lint_on UNUSEDSIGNAL */
  logic [2:0]  w_size;
  logic [3:0]  w_id;
  logic [15:0] w_cnt;
  logic        w_err_q;    // 本 burst 出现过越界写 ⇒ BRESP = SLVERR

  logic [63:0] tohost_q;
  logic        wr_touch_tohost;
  logic [63:0] tohost_merge;
  logic        beat_touch_tohost;
  logic        tohost_we_q;

  assign s_awready = (w_state == W_IDLE);
  assign s_wready  = (w_state == W_DATA);
  assign s_bid     = w_id;
  // 越界写回 SLVERR（整个 burst 只要有一个字节越界，就整笔报错）。RTL 侧把它变成
  // store/AMO/SC 的 access fault（cause 7）。
  assign s_bresp   = (ERR_ON_OOB && w_err_q) ? 2'b10 : 2'b00;
  assign s_bvalid  = (w_state == W_RESP) && (w_cnt == 16'd0);

  // tohost/QART 字节合并在组合域完成，寄存器在 WLAST 拍更新后于**下一拍**给出脉冲，
  // 这样 TB 采到的 `tohost_data` 一定是包含末拍字节的完整值。
  assign tohost_data = tohost_q;
  assign tohost_we   = tohost_we_q;

  always_comb begin
    tohost_merge      = tohost_q;
    beat_touch_tohost = 1'b0;
    for (int unsigned i = 0; i < LANES; i++) begin
      logic [63:0] ba;
      logic [5:0]  sh;
      ba = (w_addr & ~64'hF) + 64'(i);
      sh = 6'((ba - tohost_addr_i) * 8);
      if (s_wvalid && s_wready && s_wstrb[i]) begin
        if ((ba >= tohost_addr_i) && (ba < tohost_addr_i + 64'd8)) begin
          tohost_merge[sh +: 8] = s_wdata[i*8 +: 8];
          beat_touch_tohost = 1'b1;
        end
      end
    end
  end

  logic wr_err;
  always_comb begin
    wr_err = 1'b0;
    for (int unsigned i = 0; i < LANES; i++) begin
      if (s_wvalid && s_wready && s_wstrb[i] &&
          !mem_in_range((w_addr & ~64'hF) + 64'(i)) &&
          !plat_declared((w_addr & ~64'hF) + 64'(i)) &&
          !plat_device((w_addr & ~64'hF) + 64'(i)) &&
          (((w_addr & ~64'hF) + 64'(i)) - UART_ADDR) >= 64'd4) wr_err = 1'b1;
    end
  end
  assign err_o = wr_err ||
                 (s_rvalid && !mem_in_range(r_addr) && !plat_declared(r_addr) &&
                  !plat_device(r_addr));

  // UART 字节（取 0x1000_0000..+3 中被写的字节）
  logic [7:0] uart_byte;
  logic       uart_hit;
  always_comb begin
    uart_byte = 8'h00;
    uart_hit  = 1'b0;
    for (int unsigned i = 0; i < LANES; i++) begin
      if (s_wvalid && s_wready && s_wstrb[i] &&
          (((w_addr & ~64'hF) + 64'(i)) - UART_ADDR) < 64'd4) begin
        uart_byte = s_wdata[i*8 +: 8];
        uart_hit  = 1'b1;
      end
    end
  end
  assign uart_we   = uart_hit;
  assign uart_data = uart_byte;

  always_ff @(posedge clk_i) begin
    // 镜像预装：复位期间也可写（TB 在放复位之前逐字装入 ELF）
    if (pre_we && mem_in_range(pre_addr)) begin
      mem[int'(pre_addr - BASE) >> 3] <= pre_data;
    end
    if (!rst_n) begin
      w_state          <= W_IDLE;
      w_addr           <= '0;
      w_len            <= '0;
      w_beat           <= '0;
      w_size           <= '0;
      w_id             <= '0;
      w_cnt            <= '0;
      w_err_q          <= 1'b0;
      tohost_q         <= '0;
      tohost_we_q      <= 1'b0;
      wr_touch_tohost  <= 1'b0;
    end else begin
      tohost_we_q <= 1'b0;
      case (w_state)
        W_IDLE: if (s_awvalid) begin
          w_addr          <= s_awaddr;
          w_len           <= s_awlen;
          w_size          <= s_awsize;
          w_id            <= s_awid;
          w_beat          <= 8'd0;
          w_err_q         <= 1'b0;
          wr_touch_tohost <= 1'b0;
          w_state         <= W_DATA;
        end
        W_DATA: if (s_wvalid) begin
          w_err_q <= w_err_q | wr_err;
          for (int unsigned i = 0; i < LANES; i++) begin
            if (s_wstrb[i]) begin
              logic [63:0] ba;
              ba = (w_addr & ~64'hF) + 64'(i);
              if (mem_in_range(ba)) begin
                mem[int'(ba - BASE) >> 3][(int'(ba - BASE) & 7) * 8 +: 8] <= s_wdata[i*8 +: 8];
              end
            end
          end
          tohost_q        <= tohost_merge;
          wr_touch_tohost <= wr_touch_tohost | beat_touch_tohost;
          if (s_wlast) begin
            tohost_we_q <= wr_touch_tohost | beat_touch_tohost;
            w_cnt       <= (latency_i == 16'd0) ? 16'd0 : (latency_i - 16'd1);
            w_state     <= W_RESP;
          end else begin
            w_addr <= beat_next(w_addr, w_size);
            w_beat <= w_beat + 8'd1;
          end
        end
        W_RESP: begin
          if (w_cnt == 16'd0) begin
            if (s_bready) w_state <= W_IDLE;
          end else begin
            w_cnt <= w_cnt - 16'd1;
          end
        end
        default: w_state <= W_IDLE;
      endcase
    end
  end


endmodule
