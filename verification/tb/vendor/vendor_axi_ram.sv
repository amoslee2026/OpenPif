// vendor_axi_ram.sv — 厂商 SMART 用例（vendor_tb）在 OPENPIF 上的存储/外设模型
//
// 目的：给 `openpif_core_top` 提供厂商 `logical/tb/tb.v` + SoC BFM 所建模的那套
// 地址空间语义（DRAM / printf 窗口 / 驻留 MMIO 窗口 / PLIC / APB 定时器 / CLINT），
// 但不复用其层次引用。协议与地址映射按厂商 TB 的行为转写
// （见 spec/design/assumptions.md A-127..A-131、A-138），本文件不含厂商代码。
//
// 地址映射（PA）：
//   base_i + 16 MiB         DRAM（.text/.data/.bss/栈；$readmemh 从 +hex= 预装）
//                           `base_i` 是平台地址图参数（TB 的 +hex_base=，与
//                           elf2hex.py --base 同源），两种取法：
//                             · 0x8000_0000：本仓 全量例的迁移链接（A-128）；
//                             · 0x0        ：**厂商地址图**——厂商 TB 的平坦 RAM 从
//                                            PA 0 起（tests/lib/linker.lcf ORIGIN=0x0、
//                                            logical/tb/tb.v 把 inst.pat 装到 mem[0]），
//                                            因此 .text/.data/栈（0xee000）以及用例的
//                                            一级页表区（MMU 例 PPN=0x40 → PA 0x4_0000）
//                                            都落在这块真实存储里。
//   0x01ff_fff0 + 16 B     printf 窗口：写字节 → print_we/print_data（不落存储）
//   0x1000_0000 + 128 KiB  UART：写 +0 / +0x15000 → uart_we；LSR(+0x14)/USR(+0x1f) 恒"空"
//   0x1001_1000 + 256 B    APB 定时器 1..4（sleep 用例）：到期拉 PLIC 源 18
//   0x0b00_0000 + 4 MiB    PLIC（厂商 APB 别名）：prio/pending/enable/threshold/claim
//   0x0b40_0000 + 64 KiB   CLINT（厂商 core-local 别名）：mtime / mtimecmp / stimecmp / ssip
//   0xa000_0000 + 16 MiB   厂商"非缓存别名"窗口：读 0、写吸收（低 32 bit 命中
//                          __exit magic 时置 mmio_magic_we）
//   0x0800_0000 + 16 MiB   厂商平台可写哑区：读 0、写吸收
//   0x0100_0000 + 64 KiB   厂商 DDR 后备窗口（ISA_FP 做 64 bit 存取往返）：真实存储
//   0x0        + 1 MiB     **厂商低区 RAM**（只在 `base_i` 不是低地址时启用，见下）：
//                          厂商 TB 的 RAM 从 PA 0 起（`tests/lib/linker.lcf:3-6` 把
//                          .text 放 0x0/.data 0x40000/栈 0xee000，`logical/tb/tb.v:
//                          122-172` 把 inst.pat 装到 mem[0]、data.pat 装到 mem[0x40000]）。
//                          用例里有**写死的绝对低地址 scratch**——`ISA_FP` 的
//                          `ct_fpu_smoke.s:1495/1503/2235/2243` 用 `li x3,0x2000` 做
//                          fsh/lh、sd/flh 往返。把镜像迁到 0x8000_0000（A-128）后这些
//                          地址在本模型里没有存储，store 被吸收、load 读回 0 ⇒ 用例
//                          在"写-读往返"上失败（不是核缺陷）。这里补一块真实存储。
//                          这张窗口与主 DRAM 阵列**物理独立**（不是 0x8000_2000 的别名，
//                          否则会踩镜像）；`base_i == 0`（厂商地址图，MMU 例）时主阵列
//                          本身就在低区，窗口关闭以免双重映射。
//   其余地址                读 0、写吸收（不产生错误响应）
//
// 约定：所有访问都不返回错误（RRESP/BRESP = OKAY）。厂商用例会访问"厂商 SoC 有、
// 本核没有"的外设页，返回错误会让核陷入 load/store fault，断言源头在用例而不是
// 被测核；按哑设备吸收是厂商 TB 的等价语义。

`timescale 1ns/1ps

module vendor_axi_ram #(
    parameter int unsigned MEM_BYTES = 16 * 1024 * 1024,
    // 厂商低区 RAM 窗口（PA [0, LOW_BYTES)）。2 MiB 覆盖：
    //   · 厂商镜像足迹：inst 0..0x40000、data 0x40000..0x80000（tb.v 的装载范围）、栈 0xee000；
    //   · `smoke_bus` 的 S 段数据 VA 0x100000..0x107fff（1 MiB 窗口刚好差一页，见
    //     verification/tb/vendor/TRIAGE.md 的地址图说明）。
    parameter int unsigned LOW_BYTES = 2 * 1024 * 1024
) (
    input  logic          clk_i,
    input  logic          rst_n,

    input  logic [15:0]   latency_i,        // 读/写响应延迟（周期）
    input  logic [63:0]   base_i,           // DRAM 基址（TB 与镜像同源）
    input  logic [63:0]   mtime_i,          // 平台 mtime（TB 自由计数器）

    // ---- AXI4 从端 ---------------------------------------------------------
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

    // ---- MMIO 侧带 ---------------------------------------------------------
    output logic          print_we,
    output logic [7:0]    print_data,
    output logic          uart_we,
    output logic [7:0]    uart_data,
    output logic          mmio_magic_we,     // 哑窗口写命中 __exit magic（低 32 bit）
    output logic [63:0]   mmio_magic_data,

    // ---- PLIC / 平台中断源 -------------------------------------------------
    input  logic [31:1]   plic_ext_i,        // TB 注入的中断源（单拍脉冲，锁存为 pending）
    output logic          meip_o,            // PLIC M context（源 1..31）
    output logic          seip_o,            // PLIC S context
    output logic          timer_irq_o,       // APB timer 1..4 → PLIC 源 18
    output logic          mtip_o,            // mtime >= mtimecmp
    output logic          stip_o,            // mtime >= stimecmp
    output logic [15:0]   claim_cnt_o        // claim 读次数（TB 判中断是否真被处理）
);

  localparam int unsigned LANES = 16;
  localparam int unsigned BLK   = 16;

  localparam logic [63:0] PRINT_LO  = 64'h0000_0000_01ff_fff0;
  localparam logic [63:0] PRINT_HI  = 64'h0000_0000_0200_0000;
  localparam logic [63:0] UART_LO   = 64'h0000_0000_1000_0000;
  localparam logic [63:0] UART_HI   = 64'h0000_0000_1002_0000;
  localparam logic [63:0] TMR_LO    = 64'h0000_0000_1001_1000;   // APB timer 1..4
  localparam logic [63:0] TMR_HI    = 64'h0000_0000_1001_1200;
  localparam logic [63:0] PLIC_LO   = 64'h0000_0000_b000_0000;   // 0xb000_0000（厂商 APB 别名）
  localparam logic [63:0] PLIC_HI   = 64'h0000_0000_b040_0000;
  localparam logic [63:0] CLNT_LO   = 64'h0000_0000_b400_0000;   // CLINT（0xb400_0000）
  localparam logic [63:0] CLNT_HI   = 64'h0000_0000_b401_0000;
  localparam logic [63:0] ABS_LO    = 64'h0000_0000_a000_0000;   // 厂商 NC 别名窗口
  localparam logic [63:0] ABS_HI    = 64'h0000_0000_a100_0000;
  localparam logic [63:0] DUM_LO    = 64'h0000_0000_0800_0000;   // 厂商平台哑区
  localparam logic [63:0] DUM_HI    = 64'h0000_0000_0900_0000;
  // DM probe buffer（厂商 debug 例的 PB 访存地址 0x1F00_5000，4 KB 页）：
  // `debug` 例的 progbuf `sw/lw` 走这里。只在 `+dbg_pb_mem` 时开启，其余 18 例
  // 的地址译码与本改动前完全一致（该页此前落到"未映射 = 读 0 / 写丢弃"）。
  localparam logic [63:0] PBM_LO    = 64'h0000_0000_1f00_5000;
  localparam int unsigned PBM_BYTES = 4096;
  bit pb_mem_en;
  initial pb_mem_en = $test$plusargs("dbg_pb_mem");
  bit dbg_plic, dbg_axiw, dbg_ddr;
  initial begin
    dbg_plic = $test$plusargs("dbg_plic");
    dbg_axiw = $test$plusargs("dbg_axiw");
    dbg_ddr  = $test$plusargs("dbg_ddr");
  end

  localparam logic [63:0] DDR_LO    = 64'h0000_0000_0100_0000;   // 厂商 DDR 后备窗口
  localparam int unsigned DDR_SIZE  = 32'h0001_0000;

  // ==========================================================================
  // 存储体（字节寻址；$readmemh 从 +hex= 预装，格式见 verification/tb/vendor/elf2hex.py）
  // ==========================================================================
  logic [7:0] mem [0:MEM_BYTES-1];
  logic [7:0] ddr [0:DDR_SIZE-1];
  logic [7:0] lmem [0:LOW_BYTES-1];      // 厂商低区 RAM（与 mem 物理独立）
  logic [7:0] pbmem [0:PBM_BYTES-1];     // DM probe buffer 页（+dbg_pb_mem）

  // 低区窗口只在主阵列本身不是低地址时启用：`base_i == 0` 时主阵列已覆盖
  // [0, MEM_BYTES)，再开低区就是同一份地址的双重映射。
  logic low_win_en;
  assign low_win_en = (base_i >= 64'(LOW_BYTES));

  initial begin
    string hf;
    // 厂商 TB 在装载前把 RTL 存储整幅清零（tb.v PART 1.1）；这里等价处理，
    // 否则未装载字节在 Verilator/VCS 里是 x，.bss 读取会带 x。
    for (int unsigned k = 0; k < MEM_BYTES; k++) mem[k] = 8'h00;
    for (int unsigned k = 0; k < DDR_SIZE; k++) ddr[k] = 8'h00;
    for (int unsigned k = 0; k < LOW_BYTES; k++) lmem[k] = 8'h00;
    for (int unsigned k = 0; k < PBM_BYTES; k++) pbmem[k] = 8'h00;
    if ($value$plusargs("hex=%s", hf)) begin
      $display("OFFICIAL_RAM: preload hex=%0s", hf);
      $readmemh(hf, mem);
    end else begin
      $display("OFFICIAL_RAM: WARNING no +hex= ; DRAM all zero");
    end
  end

  // 地址图摘要：TB 的 plusarg 在 time 0 的 initial 里才落地，这里延后 1 拍再打印
  // （否则 base_i 仍为初值 0，窗口状态会打反）。
  initial begin
    #1;
    $display("OFFICIAL_RAM: dram=[%h,+%0d) low_window=[0,%0d) (%0d MiB) %0s",
             base_i, MEM_BYTES, LOW_BYTES, LOW_BYTES / (1024 * 1024),
             low_win_en ? "enabled (vendor map)" : "disabled (image already low)");
  end

  // ---- 区间判定 ------------------------------------------------------------
  function automatic logic in_dram(input logic [63:0] a);
    return (a >= base_i) && ((a - base_i) < 64'(MEM_BYTES));
  endfunction

  function automatic logic in_range(input logic [63:0] a, input logic [63:0] lo,
                                     input logic [63:0] hi);
    return (a >= lo) && (a < hi);
  endfunction

  // 厂商低区 RAM 窗口（PA [0, LOW_BYTES)），`base_i` 已在低区时关闭
  function automatic logic in_low_mem(input logic [63:0] a);
    return low_win_en && (a < 64'(LOW_BYTES));
  endfunction

  // DM probe buffer 窗口（+dbg_pb_mem）：`debug` 例的 PB `sw/lw` 落点
  function automatic logic in_pb_mem(input logic [63:0] a);
    return pb_mem_en && in_range(a, PBM_LO, PBM_LO + 64'(PBM_BYTES));
  endfunction

  // ==========================================================================
  // APB 定时器 1..4（0x1001_1000 起，sleep 用例）
  //   0x00 load / 0x04 cur / 0x08 ctrl / 0x0c clear / 0x10 int_status
  //   0x14/0x28/0x3c 为 timer 2/3/4 的 load（各自 +4/+8/+0xc/+0x10 同构）
  //   ctrl: [2] int_mask  [1] mode(reload)  [0] enable（0→1 重装）
  //   到期：int_status 置位，timer_irq_o 电平保持到 clear/disable。
  // ==========================================================================
  localparam int unsigned NTMR = 4;
  logic [31:0] tmr_load [0:NTMR-1];
  logic [31:0] tmr_cur  [0:NTMR-1];
  logic [31:0] tmr_ctrl [0:NTMR-1];
  logic [31:0] tmr_stat [0:NTMR-1];
  assign timer_irq_o = ((tmr_stat[0] | tmr_stat[1] | tmr_stat[2] | tmr_stat[3]) != 32'd0);
  logic timer_irq_q;
  always @(posedge clk_i) begin
    timer_irq_q <= timer_irq_o;
    if (dbg_plic && timer_irq_o && !timer_irq_q)
      $display("TMR irq rise stat=%h cur0=%0d ctrl0=%h", tmr_stat[0], tmr_cur[0], tmr_ctrl[0]);
  end

  always @(posedge clk_i) begin
    if (!rst_n) begin
      for (int k = 0; k < NTMR; k++) begin
        tmr_load[k] <= 32'd0;
        tmr_cur[k]  <= 32'd0;
        tmr_ctrl[k] <= 32'd2;      // 复位 disable（mode=1, enable=0）
        tmr_stat[k] <= 32'd0;
      end
    end else begin
      for (int k = 0; k < NTMR; k++) begin
        if (!tmr_ctrl[k][0]) begin
          tmr_stat[k] <= 32'd0;
        end else if (tmr_ctrl[k][2]) begin
          // int_mask=1：计数但不上报
          if (tmr_cur[k] != 32'd0) tmr_cur[k] <= tmr_cur[k] - 32'd1;
          else tmr_cur[k] <= tmr_load[k];
        end else if (tmr_cur[k] != 32'd0) begin
          tmr_cur[k] <= tmr_cur[k] - 32'd1;
        end else begin
          tmr_stat[k] <= 32'h1;
          tmr_cur[k]  <= tmr_load[k];
        end
      end
    end
  end

  // ==========================================================================
  // CLINT：mtime / mtimecmp / stimecmp / ssip（0x0b40_0000 起）
  // ==========================================================================
  logic [63:0] mtimecmp_q;
  logic [63:0] stimecmp_q;
  logic        ssip_q;

  assign mtip_o = (mtime_i >= mtimecmp_q) && (mtimecmp_q != 64'hFFFF_FFFF_FFFF_FFFF);
  assign stip_o = (mtime_i >= stimecmp_q) && (stimecmp_q != 64'hFFFF_FFFF_FFFF_FFFF);

  // ==========================================================================
  // PLIC 寄存器（1 hart，M context @0x2000/0x200000，S @0x2080/0x201000）
  // ==========================================================================
  logic [31:0] prio_q [0:31];
  logic [63:0] en_m_q, en_s_q;
  logic [31:0] thr_m_q, thr_s_q;
  logic [31:0] pend_q;
  // PLIC gateway「服务中」位图（I-180 复现暴露的模型缺项）：claim 置位、complete 清零。
  //   PLIC 规范：电平源 claim 后 gateway 进入 in-service，在 complete 之前不再上报；
  //   缺这一层时，claim 当拍电平源就被重新锁存 ⇒ 正确的 `mret`（MIE 恢复）之后立刻
  //   风暴式重入 handler（sleep 用例实测每 ~2 k 拍重入一次，永不结束）。
  logic [31:0] in_service_q;

  logic [31:0] plic_best_m, plic_best_s;
  always_comb begin
    logic [31:0] bp_m, bp_s, bi_m, bi_s;
    bp_m = 32'd0; bp_s = 32'd0; bi_m = 32'd0; bi_s = 32'd0;
    for (int i = 1; i < 32; i++) begin
      if (pend_q[i] && (prio_q[i] > thr_m_q) && (prio_q[i] >= bp_m)) begin
        bp_m = prio_q[i]; bi_m = 32'(i);
      end
      if (pend_q[i] && (prio_q[i] > thr_s_q) && (prio_q[i] >= bp_s)) begin
        bp_s = prio_q[i]; bi_s = 32'(i);
      end
    end
    plic_best_m = (bi_m != 32'd0 && en_m_q[bi_m]) ? bi_m : 32'd0;
    plic_best_s = (bi_s != 32'd0 && en_s_q[bi_s]) ? bi_s : 32'd0;
  end
  assign meip_o = (plic_best_m != 32'd0);
  assign seip_o = (plic_best_s != 32'd0);

  // PLIC 读（32 bit 粒度；调用方按字节位置截取）
  function automatic logic [31:0] plic_rd32(input logic [63:0] a);
    logic [31:0] off;
    logic [4:0]  id;
    off = 32'(a - PLIC_LO);
    plic_rd32 = 32'd0;
    if (off < 32'h0000_0100) begin                  // priority 0x0000 + 4*id
      id = 5'(off >> 2);
      plic_rd32 = prio_q[id];
    end else if (off >= 32'h0000_1000 && off < 32'h0000_1080) begin   // pending
      case (off & 32'h7C)
        32'h00: plic_rd32 = pend_q;
        default: plic_rd32 = 32'd0;
      endcase
    end else if (off >= 32'h0000_2000 && off < 32'h0000_2080) begin   // M enable
      case (off & 32'h7C)
        32'h00: plic_rd32 = 32'(en_m_q[31:0]);
        32'h04: plic_rd32 = 32'(en_m_q[63:32]);
        default: plic_rd32 = 32'd0;
      endcase
    end else if (off >= 32'h0000_2080 && off < 32'h0000_2100) begin   // S enable
      case (off & 32'h7C)
        32'h00: plic_rd32 = 32'(en_s_q[31:0]);
        32'h04: plic_rd32 = 32'(en_s_q[63:32]);
        default: plic_rd32 = 32'd0;
      endcase
    end else case (off)
      32'h0020_0000: plic_rd32 = thr_m_q;
      32'h0020_0004: plic_rd32 = plic_best_m;       // claim
      32'h0020_1000: plic_rd32 = thr_s_q;
      32'h0020_1004: plic_rd32 = plic_best_s;       // claim (S)
      default:       plic_rd32 = 32'd0;
    endcase
  endfunction

  // CLINT 读（32 bit 粒度）
  function automatic logic [31:0] clint_rd32(input logic [63:0] a);
    logic [15:0] off;
    off = 16'(a - CLNT_LO);
    clint_rd32 = 32'd0;
    case (off[15:2])
      14'h0FFE: clint_rd32 = 32'(mtime_i[31:0]);              // 0xbff8
      14'h0FFF: clint_rd32 = 32'(mtime_i[63:32]);             // 0xbffc
      14'h1000: clint_rd32 = 32'(mtimecmp_q[31:0]);           // 0x4000
      14'h1001: clint_rd32 = 32'(mtimecmp_q[63:32]);          // 0x4004
      14'h3000: clint_rd32 = 32'(stimecmp_q[31:0]);           // 0xd000
      14'h3001: clint_rd32 = 32'(stimecmp_q[63:32]);          // 0xd004
      14'h3002: clint_rd32 = 32'(stimecmp_q[63:32]);          // 0xd008（core1 镜像）
      14'h3003: clint_rd32 = 32'(stimecmp_q[63:32]);
      14'h3004: clint_rd32 = 32'(ssip_q);
      default:  clint_rd32 = 32'd0;
    endcase
  endfunction

  // ---- 读字节（组合）------------------------------------------------------
  function automatic logic [7:0] rd8(input logic [63:0] a_in);
    logic [63:0] a;
    logic [31:0] v32;
    // 厂商 SoC（soc.v / tb.v）的地址译码只用 mem_addr[31:0]；32-bit 绝对常量
    // 经 `li` 符号扩展后高 32 位是 1（例：0xb0000000 → 0xffffffffb0000000），
    // 这里同样按低 32 位归一，才能与 PLIC/CLINT/printf 的命中行为一致。
    a = {32'd0, a_in[31:0]};
    rd8 = 8'h00;
    if (in_dram(a)) begin
      rd8 = mem[int'(a - base_i)];
    end else if (in_low_mem(a)) begin
      rd8 = lmem[int'(a)];
    end else if (in_pb_mem(a)) begin
      rd8 = pbmem[int'(a - PBM_LO)];
    end else if (in_range(a, DDR_LO, DDR_LO + 64'(DDR_SIZE))) begin
      rd8 = ddr[int'(a - DDR_LO)];
    end else if (in_range(a, PLIC_LO, PLIC_HI)) begin
      v32 = plic_rd32(a & ~64'h3);
      rd8 = v32[int'(a[1:0])*8 +: 8];
    end else if (in_range(a, CLNT_LO, CLNT_HI)) begin
      v32 = clint_rd32(a & ~64'h3);
      rd8 = v32[int'(a[1:0])*8 +: 8];
    end else if (in_range(a, TMR_LO, TMR_HI)) begin
      // timer 寄存器读回（load/cur/ctrl/stat），按 32 bit 对齐截取
      case (32'(a - TMR_LO) & 32'hFC)
        32'h00: v32 = tmr_load[0];
        32'h04: v32 = tmr_cur[0];
        32'h08: v32 = tmr_ctrl[0];
        32'h0c: v32 = 32'd0;                 // clear（读清由写路径/下面的副作用处理）
        32'h10: v32 = tmr_stat[0];
        32'h14: v32 = tmr_load[1];
        32'h18: v32 = tmr_cur[1];
        32'h1c: v32 = tmr_ctrl[1];
        32'h28: v32 = tmr_load[2];
        32'h2c: v32 = tmr_cur[2];
        32'h30: v32 = tmr_ctrl[2];
        32'h3c: v32 = tmr_load[3];
        32'h40: v32 = tmr_cur[3];
        32'h44: v32 = tmr_ctrl[3];
        default: v32 = 32'd0;
      endcase
      rd8 = v32[int'(a[1:0])*8 +: 8];
    end else if (in_range(a, UART_LO, UART_HI)) begin
      if ((a & 64'hFFFF) == 64'h14)      rd8 = 8'h60;   // LSR: THRE|TEMT
      else if ((a & 64'hFFFF) == 64'h1f) rd8 = 8'h06;   // USR
      else                               rd8 = 8'h00;
    end
  endfunction

  function automatic logic [127:0] rd_beat(input logic [63:0] a_al);
    logic [127:0] d;
    for (int unsigned i = 0; i < LANES; i++) d[i*8 +: 8] = rd8(a_al + 64'(i));
    return d;
  endfunction

  function automatic logic [63:0] beat_next(input logic [63:0] a, input logic [2:0] size);
    logic [63:0] nxt, nbytes;
    nbytes = 64'(1) << size;
    nxt = a + nbytes;
    if ((nxt[3:0] != 4'h0) && (({4'h0, a[3:0]} + {4'h0, nbytes[3:0]}) >= 8'(BLK)))
      nxt = (a & ~64'hF) + 64'(BLK);
    return nxt;
  endfunction

  // ==========================================================================
  // 读 FSM
  // ==========================================================================
  typedef enum logic [1:0] {R_IDLE, R_DELAY, R_VALID} r_state_e;
  r_state_e r_state;
  logic [63:0] r_addr;
  logic [7:0]  r_len, r_beat;
  logic [2:0]  r_size;
  logic [3:0]  r_id;
  logic [15:0] r_cnt;
  logic        r_claim_m, r_claim_s;
  logic [15:0] claim_cnt_q;
  logic        r_tmr_clear, r_tmr_clear_all;

  assign claim_cnt_o = claim_cnt_q;
  assign s_arready = (r_state == R_IDLE);
  assign s_rvalid  = (r_state == R_VALID);
  assign s_rid     = r_id;
  logic [63:0] ar32;
  assign ar32    = {32'd0, s_araddr[31:0]};
  // 读数据**寄存**输出：`s_rdata` 若用组合函数，VCS 里 `r_addr` 的 NBA 更新与 master 采样
  // 同 delta，master 可能采到上一拍（上一地址）的数据。R_DELAY→R_VALID 与每拍 R 握手时
  // 预先算出下一拍数据，保证 RVALID 期间数据已稳定且与当前拍地址一致。
  logic [127:0] r_data_q;
  assign s_rdata = r_data_q;
  assign s_rresp   = 2'b00;
  assign s_rlast   = (r_beat == r_len);

  always @(posedge clk_i) begin
    logic [63:0] nxt_r;          // 下一拍读地址（VCS 要求声明先于使用）
    if (!rst_n) begin
      r_state     <= R_IDLE;
      r_data_q    <= '0;
      r_addr      <= '0;
      r_len       <= '0;
      r_beat      <= '0;
      r_size      <= '0;
      r_id        <= '0;
      r_cnt       <= '0;
      r_claim_m   <= 1'b0;
      r_claim_s   <= 1'b0;
      claim_cnt_q <= 16'd0;
      r_tmr_clear <= 1'b0;
      r_tmr_clear_all <= 1'b0;
    end else begin
      // I-202：读副作用标志必须是**单拍脉冲**（下面各分支只在本拍置位，默认每拍清 0）。
      //   旧实现只在 AR 当拍赋值、此后一直保持 ⇒ 副作用每拍重复生效：`r_tmr_clear`
      //   会把 `tmr_stat` 永久按 0（定时器再无上升沿），`r_claim_m` 会把已 claim 的
      //   pending 位永久屏蔽。lat=2 + 该相位实测：claim AR 之后紧跟 timer-clear AR ⇒
      //   1 次 irq rise / 1 次 claim、跑满 max_cycles。
      r_claim_m       <= 1'b0;
      r_claim_s       <= 1'b0;
      r_tmr_clear     <= 1'b0;
      r_tmr_clear_all <= 1'b0;
      case (r_state)
        R_IDLE: if (s_arvalid) begin
          r_addr    <= s_araddr;
          r_len     <= s_arlen;
          r_size    <= s_arsize;
          r_id      <= s_arid;
          r_beat    <= 8'd0;
          r_cnt     <= (latency_i == 16'd0) ? 16'd0 : (latency_i - 16'd1);
          r_state   <= (latency_i == 16'd0) ? R_VALID : R_DELAY;
          r_data_q  <= rd_beat({32'd0, s_araddr[31:0]} & ~64'hF);
          r_claim_m <= in_range(ar32, PLIC_LO, PLIC_HI) &&
                       (32'(ar32 - PLIC_LO) == 32'h0020_0004) && (plic_best_m != 0);
          r_claim_s <= in_range(ar32, PLIC_LO, PLIC_HI) &&
                       (32'(ar32 - PLIC_LO) == 32'h0020_1004) && (plic_best_s != 0);
          if (in_range(ar32, PLIC_LO, PLIC_HI) &&
              ((32'(ar32 - PLIC_LO) == 32'h0020_0004) ||
               (32'(ar32 - PLIC_LO) == 32'h0020_1004)))
            claim_cnt_q <= claim_cnt_q + 16'd1;
          // timer clear（读 0x??_0c）与 clear_all（读 0xa4）的读副作用
          r_tmr_clear     <= in_range(ar32, TMR_LO, TMR_HI) &&
                             ((32'(ar32 - TMR_LO) & 32'hFC) == 32'h0C);
          r_tmr_clear_all <= in_range(ar32, TMR_LO, TMR_HI) &&
                             ((32'(ar32 - TMR_LO) & 32'hFC) == 32'hA4);
        end
        R_DELAY: begin
          if (r_cnt == 16'd0) begin
            r_state  <= R_VALID;
            // I-202：**不再**在此重算 `r_data_q`。数据必须在 AR 当拍（请求时刻）采样，
            //   与真实从端一致；在延迟末尾重算会让"读即有副作用"的寄存器（PLIC claim
            //   / timer int_status）读到副作用之后的值（claim 返回 0）。AR 当拍已寄存
            //   的 `r_data_q` 与 `r_addr` 同沿更新，RVALID 期间稳定，重算对纯存储器
            //   是冗余，对副作用寄存器则是有害的二次求值。
          end else begin
            r_cnt <= r_cnt - 16'd1;
          end
        end
        R_VALID: if (s_rready) begin
          if (dbg_ddr && in_range({32'd0, r_addr[31:0]}, DDR_LO, DDR_LO + 64'(DDR_SIZE)))
            $display("DDRR9 t=%0t ad=%h d=%032h arr0=%h arr1=%h rd8b0=%h dram=%0b low=%0b ddrw=%0b last=%0b",
                     $time, r_addr, s_rdata,
                     ddr[int'(r_addr[15:0] - DDR_LO[15:0])],
                     ddr[int'(r_addr[15:0] - DDR_LO[15:0] + 1)],
                     rd8({32'd0, r_addr[31:0]}), in_dram({32'd0, r_addr[31:0]}),
                     in_low_mem({32'd0, r_addr[31:0]}),
                     in_range({32'd0, r_addr[31:0]}, DDR_LO, DDR_LO + 64'(DDR_SIZE)), s_rlast);
          if (s_rlast) r_state <= R_IDLE;
          else begin
            nxt_r    = beat_next(r_addr, r_size);
            r_beat  <= r_beat + 8'd1;
            r_addr  <= nxt_r;
            r_data_q <= rd_beat({32'd0, nxt_r[31:0]} & ~64'hF);
            r_cnt  <= (latency_i == 16'd0) ? 16'd0 : (latency_i - 16'd1);
            r_state <= (latency_i == 16'd0) ? R_VALID : R_DELAY;
          end
        end
        default: r_state <= R_IDLE;
      endcase
    end
  end

  // ==========================================================================
  // 写 FSM
  // ==========================================================================
  typedef enum logic [1:0] {W_IDLE, W_DATA, W_RESP} w_state_e;
  w_state_e w_state;
  logic        ddr_chk_pend;
  logic [63:0] ddr_chk_ad;
  always @(posedge clk_i) begin
    if (ddr_chk_pend) begin
      ddr_chk_pend <= 1'b0;
      if (dbg_ddr)
        $display("DDRCHK t=%0t ad=%h b0=%h b1=%h b7=%h", $time, ddr_chk_ad,
                 ddr[int'(ddr_chk_ad[15:0] - DDR_LO[15:0])],
                 ddr[int'(ddr_chk_ad[15:0] - DDR_LO[15:0] + 1)],
                 ddr[int'(ddr_chk_ad[15:0] - DDR_LO[15:0] + 7)]);
    end
  end
  logic [63:0] w_addr;
  logic [7:0]  w_len, w_beat;
  logic [2:0]  w_size;
  logic [3:0]  w_id;
  logic [15:0] w_cnt;

  assign s_awready = (w_state == W_IDLE);
  assign s_wready  = (w_state == W_DATA);
  assign s_bid     = w_id;
  assign s_bresp   = 2'b00;
  assign s_bvalid  = (w_state == W_RESP) && (w_cnt == 16'd0);

  // timer 写地址译码（字节精确）
  function automatic logic [2:0] tmr_index(input logic [63:0] a);
    logic [9:0] off;
    off = 10'(a - TMR_LO);
    tmr_index = 3'((off >> 2) / 5);       // 每 5 个 4B 寄存器一组
  endfunction

  function automatic logic [1:0] tmr_field(input logic [63:0] a);
    logic [9:0] off;
    off = 10'(a - TMR_LO);
    tmr_field = 2'((off >> 2) % 5);       // 0=load 1=cur 2=ctrl 3=clear 4=stat
  endfunction

  always @(posedge clk_i) begin
    logic [63:0] ba, ba_raw;
    logic [7:0]  byte_v;
    logic        print_hit_beat, uart_hit_beat;
    logic [31:0] off;
    logic [31:0] v32;
    logic [2:0]  ti;
    logic [1:0]  tf;
    if (!rst_n) begin
      w_state      <= W_IDLE;
      w_addr       <= '0;
      w_len        <= '0;
      w_beat       <= '0;
      w_size       <= '0;
      w_id         <= '0;
      w_cnt        <= '0;
      print_we     <= 1'b0;
      print_data   <= 8'h00;
      uart_we      <= 1'b0;
      uart_data    <= 8'h00;
      mmio_magic_we   <= 1'b0;
      mmio_magic_data <= 64'h0;
      en_m_q       <= 64'd0;
      en_s_q       <= 64'd0;
      thr_m_q      <= 32'd0;
      thr_s_q      <= 32'd0;
      pend_q       <= 32'd0;
      in_service_q <= 32'd0;
      mtimecmp_q   <= 64'hFFFF_FFFF_FFFF_FFFF;
      stimecmp_q   <= 64'hFFFF_FFFF_FFFF_FFFF;
      ssip_q       <= 1'b0;
      for (int k = 0; k < 32; k++) prio_q[k] <= 32'd0;
    end else begin
      print_we      <= 1'b0;
      uart_we       <= 1'b0;
      mmio_magic_we <= 1'b0;

      // timer 读副作用：clear / clear_all
      if (r_tmr_clear) begin
        tf = tmr_field(r_addr);
        if (tf == 2'd3) tmr_stat[tmr_index(r_addr)] <= 32'd0;
      end
      if (r_tmr_clear_all) begin
        for (int k = 0; k < NTMR; k++) tmr_stat[k] <= 32'd0;
      end

      // pending：电平源（bit1..31）锁存 + claim 清除
      //   **服务中的源不重报**（claim 置位 / complete 清零，见 `in_service_q`）：否则
      //   claim 当拍电平源立刻重新锁存，correct-mret 之后会风暴式重入 handler。
      //   注意 `plic_best_m/s` 是**源号**（不是 one-hot），清除必须移位：
      //   旧实现直接拿源号当掩码（claim 16 → 清 bit4），claim 从不清 pending；
      //   历史 sleep/plic_int PASS 全靠"mret 没恢复 MIE"这个 DUT 缺陷把风暴压住。
      pend_q <= (pend_q |
                 (({plic_ext_i, 1'b0} | (timer_irq_o ? (32'd1 << 18) : 32'd0)) &
                  ~in_service_q)) &
                ~((r_claim_m ? (32'd1 << plic_best_m) : 32'd0) |
                  (r_claim_s ? (32'd1 << plic_best_s) : 32'd0));
      if (r_claim_m && (plic_best_m != 32'd0)) in_service_q[5'(plic_best_m)] <= 1'b1;
      if (r_claim_s && (plic_best_s != 32'd0)) in_service_q[5'(plic_best_s)] <= 1'b1;
      // 电平撤销 ⇒ gateway 回 idle（in-service 只用于压住「同一个仍为高的电平」的重复上报）。
      //   必要性：核可能把 nc 的 claim 读**发两次**（第一笔被 flush 作废、第二笔才退休），
      //   第一笔就把 pending 吃掉了；若 in-service 只靠 complete 清，而 handler 拿到的是
      //   第二笔的返回值 0（complete 0 不会解 18 的锁）⇒ 该源被永久屏蔽、后续中断丢失
      //   （`+latency=5` 的 sleep 实测此形状）。电平落下即满足条件可自愈，且不改变正常流程。
      for (int i = 1; i < 32; i++) begin
        if (!plic_ext_i[i] && !((i == 18) && timer_irq_o))
          in_service_q[i] <= 1'b0;
      end

      case (w_state)
        W_IDLE: if (s_awvalid) begin
          w_addr  <= s_awaddr;
          w_len   <= s_awlen;
          w_size  <= s_awsize;
          w_id    <= s_awid;
          w_beat  <= 8'd0;
          w_state <= W_DATA;
        end
        W_DATA: if (s_wvalid) begin
          print_hit_beat = 1'b0;
          uart_hit_beat  = 1'b0;
          for (int unsigned i = 0; i < LANES; i++) begin
            ba_raw = (w_addr & ~64'hF) + 64'(i);
            ba     = {32'd0, ba_raw[31:0]};
            byte_v = s_wdata[i*8 +: 8];
            if (s_wstrb[i] && dbg_axiw) $display("AXIW %h <= %h", ba, byte_v);
            if (s_wstrb[i]) begin
              if (in_dram(ba)) begin
                mem[int'(ba - base_i)] <= byte_v;
              end else if (in_low_mem(ba)) begin
                lmem[int'(ba)] <= byte_v;
              end else if (in_pb_mem(ba)) begin
                pbmem[int'(ba - PBM_LO)] <= byte_v;
              end else if (in_range(ba, DDR_LO, DDR_LO + 64'(DDR_SIZE))) begin
                if (dbg_ddr)
                  $display("DDRLANE t=%0t ba=%h idx=%0d byte=%h waddr=%h wstate=%0d",
                           $time, ba, int'(ba - DDR_LO), byte_v, w_addr, w_state);
                ddr[int'(ba - DDR_LO)] <= byte_v;
              end else if (in_range(ba, PRINT_LO, PRINT_HI)) begin
                if (!print_hit_beat) begin
                  print_we       <= 1'b1;
                  print_data     <= byte_v;
                  print_hit_beat = 1'b1;
                  $write("%c", byte_v);
                end
              end else if (in_range(ba, UART_LO, UART_HI) &&
                           !in_range(ba, TMR_LO, TMR_HI)) begin   // APB timer 窗口嵌在 UART 内，窄窗优先
                if (((ba == UART_LO) || (ba == UART_LO + 64'h15000)) && !uart_hit_beat) begin
                  uart_we        <= 1'b1;
                  uart_data      <= byte_v;
                  uart_hit_beat  = 1'b1;
                end
              end else if (in_range(ba, TMR_LO, TMR_HI)) begin
                ti = tmr_index(ba);
                tf = tmr_field(ba);
                case (tf)
                  2'd0: begin
                    tmr_load[ti][int'(ba[1:0])*8 +: 8] <= byte_v;
                  end
                  2'd2: begin
                    if (dbg_plic && ba[1:0] == 2'd0)
                      $display("TMR ctrl[%0d] <= %h (old=%h cur=%0d load=%0d)", ti, byte_v,
                               tmr_ctrl[ti], tmr_cur[ti], tmr_load[ti]);
                    // enable 是整字的 bit0（32-bit `sw` 把它放在 **lane0**，不是 lane3）：
                    // 只在写 lane0 时判定 0→1 重装 / 写 0 清状态（lane0 在循环里先到，
                    // 读到的是本拍写入前的 tmr_ctrl，故 0→1 边沿判定成立）。
                    if (ba[1:0] == 2'd0) begin
                      if (byte_v[0] && !tmr_ctrl[ti][0]) begin
                        tmr_cur[ti]  <= tmr_load[ti];
                        tmr_stat[ti] <= 32'd0;
                      end
                      if (!byte_v[0]) tmr_stat[ti] <= 32'd0;
                    end
                    tmr_ctrl[ti][int'(ba[1:0])*8 +: 8] <= byte_v;
                  end
                  2'd3: tmr_stat[ti] <= 32'd0;         // clear（写清）
                  default: ;
                endcase
              end else if (in_range(ba, CLNT_LO, CLNT_HI)) begin
                off = 32'(ba - CLNT_LO);
                case (off[15:3])
                  13'h0800: mtimecmp_q[int'(off[2:0])*8 +: 8] <= byte_v;   // 0x4000
                  13'h0801: mtimecmp_q[32 + int'(off[2:0])*8 +: 8] <= byte_v;
                  13'h1A00: stimecmp_q[int'(off[2:0])*8 +: 8] <= byte_v;   // 0xd000
                  13'h1A01: stimecmp_q[32 + int'(off[2:0])*8 +: 8] <= byte_v;
                  13'h1800: ssip_q <= byte_v[0];                            // 0xc000
                  default: ;
                endcase
              end else if (in_range(ba, PLIC_LO, PLIC_HI)) begin
                off = 32'(ba - PLIC_LO);
                if (dbg_plic) $display("PLICW %h <= %h", off, byte_v);
                if (off < 32'h0000_0100) begin
                  if ((off >> 2) != 0) prio_q[5'(off >> 2)][int'(off[1:0])*8 +: 8] <= byte_v;
                end else if (off >= 32'h0000_2000 && off < 32'h0000_2040) begin
                  en_m_q[int'(off - 32'h0000_2000)*8 +: 8] <= byte_v;
                end else if (off >= 32'h0000_2080 && off < 32'h0000_20C0) begin
                  en_s_q[int'(off - 32'h0000_2080)*8 +: 8] <= byte_v;
                end else if (off == 32'h0020_0000) begin
                  thr_m_q[int'(off[1:0])*8 +: 8] <= byte_v;
                end else if (off >= 32'h0020_0004 && off < 32'h0020_0008) begin
                  // complete（M context 0x200004）：清该源的 in-service，允许它再次上报。
                  // 写按字节下发，ID 在 lane0（源号 < 256），其余 lane 的 0 无关紧要。
                  in_service_q[5'(byte_v)] <= 1'b0;
                  if (dbg_plic) $display("PLIC complete src=%0d", byte_v);
                end else if (off >= 32'h0020_1004 && off < 32'h0020_1008) begin
                  in_service_q[5'(byte_v)] <= 1'b0;
                end else if (off == 32'h0020_1000) begin
                  thr_s_q[int'(off[1:0])*8 +: 8] <= byte_v;
                end
              end else if (in_range(ba, ABS_LO, ABS_HI) || in_range(ba, DUM_LO, DUM_HI)) begin
                if ((i % 4) == 0) begin
                  v32 = s_wdata[i*8 +: 32];
                  if (v32 == 32'h4433_3222) begin
                    mmio_magic_we   <= 1'b1;
                    mmio_magic_data <= {32'h0, v32};
                  end
                end
              end
            end
          end
          if (dbg_ddr && in_range({32'd0, w_addr[31:0]} & ~64'hF, DDR_LO, DDR_LO + 64'(DDR_SIZE))) begin
            $display("DDRW9 t=%0t ad=%h d=%032h strb=%h last=%0b",
                     $time, {32'd0, w_addr[31:0]} & ~64'hF, s_wdata, s_wstrb, s_wlast);
            ddr_chk_pend <= 1'b1;
            ddr_chk_ad   <= {32'd0, w_addr[31:0]} & ~64'hF;
          end
          w_beat <= w_beat + 8'd1;
          if (s_wlast) begin
            w_cnt   <= (latency_i == 16'd0) ? 16'd0 : (latency_i - 16'd1);
            w_state <= W_RESP;
          end else begin
            // W 通道不携带地址：从端必须自己按 AWADDR/AWLEN/AWSIZE/AWBURST 推出每拍
            // 的字节地址。旧实现漏了这一步，一次 4 拍写回把**同一** 16 B 窗口写了
            // 4 遍（最后一拍的数据获胜）⇒ L2 脏行写回只剩 16 B、其余字节保留旧值
            // （I-L2-EVICT-LOSS：同 set 第 17 行淘汰 way0 写回后，回读该行得到 0）。
            w_addr <= beat_next(w_addr, w_size);
          end
        end
        W_RESP: begin
          if (dbg_ddr && s_bvalid)
            $display("BRESP9 t=%0t ad=%h", $time, w_addr & ~64'hF);
          if (s_bready) begin
            if (w_cnt == 16'd0) w_state <= W_IDLE;
            else w_cnt <= w_cnt - 16'd1;
          end
        end
        default: w_state <= W_IDLE;
      endcase
    end
  end

endmodule
