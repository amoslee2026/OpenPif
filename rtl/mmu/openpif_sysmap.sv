// openpif_sysmap.sv — sysmap 8 段物理属性表的 CSR 存储（memory.md §13）
//
// 职责
//   1) 保存 sysmap 的 8 个段（base / size / attr），供 `openpif_mmu_pma` 译码；
//   2) 以 M 态 CSR 认领 0x7C8..0x7CF（每段一个 64 bit 读写寄存器，WARL=直接存储），
//      非法/低特权访问由外部 CSR 按 `i_ext_hit/i_ext_illegal` 口径报 cause=2；
//      **例外（I-245）**：`0x7C9` 已让给 PMU 的 `mcounterwen`（手册 R3S1 表 4.6 /
//      §15.3.4 把它定址在 0x7C9，见 spec/ip/pmu.md §3.3），因此本模块的 `hit`/
//      `wr_en` 都排除 0x7C9 ⇒ **段 1 不可由 CSR 读写**（段 1 的默认值 UART 64 KB
//      Device 仍按复位值生效，固件从不通过 CSR 改它；官方 `crt0_hp.s` 只写 0x7CC）。
//      遗留冲突见 I-248：`mcer`(ECC) 文档在 0x7C8、段 0 的 tohost 窗口也在 0x7C8，
//      同一个银行与 ECC 域仍重叠（本轮不修，待选址裁决）；
//   3) 复位即给出可启动的默认映射（见下），因此裸核（M 态 bare）无需任何软件配置
//      就能区分 cacheable DRAM 与 Device（tohost/UART/CLINT/PLIC）。
//
// 寄存器格式（每段，M 态 rw）
//   [8:0]   attr  `pma_attr_t` = {c, so, shareable, idempotent, r, w, x, wa, io}
//   [14:9]  size  段长的 2 的幂指数（0 = 4 KB；11 = 8 MB）；> 28 按 28 收敛
//   [42:15] base  段首 PA[PA_W-1:12]（低 size 位被硬件屏蔽，无需软件对齐）
//   [63:43] 只读 0
//
// 默认映射（段号小者优先，与 `openpif_mmu_pma` 的优先级一致）
//   0 tohost  0x8000_1000 4 KB   IO/uncached（so=1, c=0, io=1）
//   1 UART    0x1000_0000 64 KB  IO/uncached
//   2 CLINT   0x0200_0000 64 KB  IO/uncached
//   3 PLIC    0x0C00_0000 4 MB   IO/uncached
//   4 BOOTROM 0x0000_0000 64 KB  uncached + idempotent（NC，非 Device）
//   5 DRAM    0x8000_0000 128 MB cacheable（c=1, so=0, shareable=1, idempotent=1）
//   6/7 备用 IO 窗口 0x4000_0000 / 0x5000_0000 各 64 KB：与"区间外默认 Device"
//       完全同属性，留给软件重定义；未配置时行为与默认一致（不会把 DRAM 变成 Device）。
//
// 关键不变量
//   I-1 写只在本拍有效（`i_csr_valid && i_csr_we && i_prv==M`）；同拍读回旧值。
//   I-2 `o_mask = 2^size - 1`（size>=28 全 1），`o_base` 不做对齐改写——比较用
//       `pa & ~mask == base & ~mask`，低 size 位天然 don't care（`openpif_mmu_pma`）。
//   I-3 段 0 优先级最高：tohost 必须排在 DRAM 段之前，否则会被 DRAM 的 cacheable
//       属性吞掉（Device 写永远不到总线）。
//
// @spec-ref spec/design/microarch/memory.md §13（PMA/sysmap、默认 Device）
// @spec-ref spec/ip/memory_model.md §1.1–§1.4（sysmap.h 的段语义）
// @agent-caution 手册的 sysmap.h 用"段上界（不含）+ FLG 编码"；本实现用等价的
//   base+size（NAPOT）形式配合 `openpif_mmu_pma` 的 base/mask 契约。软件/固件侧的
//   sysmap 生成器必须按 base=段首、size=log2(段长) 转换，不能直接照抄上界。
module openpif_sysmap
  import openpif_params_pkg::*;
  import openpif_mmu_pkg::*;
(
    input  logic                    clk_i,
    input  logic                    rst_n_i,
    // ---- CSR 从口（M 态；特权判定在 CSR 侧）--------------------------------
    input  logic                    i_csr_valid,
    input  logic [11:0]             i_csr_addr,
    input  logic                    i_csr_we,
    input  logic [63:0]             i_csr_wdata,
    input  logic [1:0]              i_prv,
    output logic [63:0]             o_csr_rdata,
    output logic                    o_csr_hit,
    output logic                    o_csr_illegal,
    // ---- 属性表（送 MMU/DTLB/ITLB 与 LSU 的 PMA 译码）----------------------
    output logic [7:0][PA_W-13:0]   o_base,
    output logic [7:0][PA_W-13:0]   o_mask,
    output pma_attr_t               [7:0] o_attr,
    // I-325/I-330 护栏 1：段 CSR 重写脉冲（M 态写 0x7C8..0x7CF 受理拍 = 1）。
    // core_top 把它送 mmu_top `i_sysmap_wr` 触发全 TLB flush——attr 已随项缓存。
    output logic                    o_wr
);

  /* verilator lint_off UNUSEDSIGNAL */
  // [63:43] 是保留位（读 0、写忽略）；显式消费一次，避免 UNUSEDSIGNAL 噪声
  logic unused_csr_hi;
  assign unused_csr_hi = &{1'b0, i_csr_wdata[63:43]};
  /* verilator lint_on UNUSEDSIGNAL */

  localparam logic [11:0] CSR_SYSMAP0 = 12'h7C8;
  localparam int unsigned SEGS       = 8;
  localparam int unsigned BW         = PA_W - 12;   // base/mask 位宽（PA[PA_W-1:12]）
  localparam int unsigned SW         = 6;           // size 指数宽度
  localparam int unsigned AW         = 9;           // pma_attr_t 宽度

  // 默认属性字，按 `pma_attr_t` 位序 {c, so, shareable, idempotent, r, w, x, wa, io}
  // 写成 9 bit 常量（packed struct 与同宽向量可直接赋值；DC 不需要位流 cast）。
  //   IO  = 010011001：c=0 so=1 sh=0 idem=0 r=1 w=1 x=0 wa=0 io=1
  //   NC  = 000110100：c=0 so=0 sh=0 idem=1 r=1 w=0 x=1 wa=0 io=0
  //   MEM = 101111110：c=1 so=0 sh=1 idem=1 r=1 w=1 x=1 wa=1 io=0
  localparam logic [AW-1:0] ATTR_IO  = 9'b010_011_001;
  // 段 0（tohost 4 KB carve-out，0x8000_1000..0x8000_1FFF）：官方 TB 的 crt0 把
  // trap 向量/启动尾巴放在这一页里，取指必须允许 ⇒ 在 IO 属性上置 x=1（仍不可缓存、
  // 强序），否则 GAP-A 的“Device 段不可取指”会把合法取指判成 instruction access
  // fault（实测 hello_world 在 0x8000_18ca 起报 cause 1）。
  localparam logic [AW-1:0] ATTR_IOX = 9'b010_011_101;
  localparam logic [AW-1:0] ATTR_NC  = 9'b000_110_100;
  localparam logic [AW-1:0] ATTR_MEM = 9'b101_111_110;

  logic [BW-1:0]  base_q [SEGS];
  logic [SW-1:0]  size_q [SEGS];
  pma_attr_t      attr_q [SEGS];

  // ---- CSR 地址解码（0x7C8..0x7CF，M 态）--------------------------------
  logic        hit;
  logic [2:0]  seg_sel;
  logic        wr_en;

  // 0x7C8..0x7CF 是本核的 sysmap 银行，但 **0x7C9 已让给 PMU 的 `mcounterwen`**
  //   （手册 R3S1 表 4.6 把"处理器控制和状态扩展"整组放在 0x7C0–0x7C9、§15.3.4 把
  //   mcounterwen 定在 0x7C9；spec/ip/pmu.md §3.3 同）。扩展 claim 在 core_top 里
  //   优先于 csr 内部（`csr_ext_hit`），若不排除，0x7C9 的读写会打到段 1 的
  //   {base,size,attr} 上 ⇒ `mcounterwen` 读回垃圾。代价：段 1（UART）不可由 CSR 改，
  //   复位值照旧生效（固件不需要改它；遗留的 0x7C8/`mcer` 冲突见 I-248）。
  assign hit     = (i_csr_addr >= CSR_SYSMAP0) &&
                   (i_csr_addr <= (CSR_SYSMAP0 + 12'(SEGS - 1))) &&
                   (i_csr_addr != 12'h7C9);
  assign seg_sel = 3'(i_csr_addr[2:0]);
  assign wr_en   = i_csr_valid && i_csr_we && hit && (i_prv == MMU_PRIV_M);

  assign o_csr_hit     = hit;
  assign o_csr_illegal = i_csr_valid && hit && (i_prv != MMU_PRIV_M);
  assign o_wr          = wr_en;

  always_comb begin
    o_csr_rdata = 64'd0;
    o_csr_rdata[AW-1:0]              = attr_q[seg_sel];
    o_csr_rdata[AW+SW-1:AW]          = size_q[seg_sel];
    o_csr_rdata[AW+SW+BW-1:AW+SW]    = base_q[seg_sel];
  end

  // ---- 存储 --------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      base_q[0] <= BW'(40'h00_8000_1000 >> 12);     // tohost 0x8000_1000（PA[39:12]）
      size_q[0] <= 6'd0;                            // 4 KB
      attr_q[0] <= ATTR_IOX;
      base_q[1] <= BW'(40'h00_1000_0000 >> 12);     // UART 0x1000_0000
      size_q[1] <= 6'd4;                            // 64 KB
      attr_q[1] <= ATTR_IO;
      base_q[2] <= BW'(40'h00_0200_0000 >> 12);     // CLINT 0x0200_0000
      size_q[2] <= 6'd4;
      attr_q[2] <= ATTR_IO;
      base_q[3] <= BW'(40'h00_0C00_0000 >> 12);     // PLIC 0x0C00_0000
      size_q[3] <= 6'd10;                           // 4 MB
      attr_q[3] <= ATTR_IO;
      base_q[4] <= BW'(40'h00_0000_0000 >> 12);     // BOOTROM 0x0000_0000
      size_q[4] <= 6'd4;                            // 64 KB
      attr_q[4] <= ATTR_NC;
      base_q[5] <= BW'(40'h00_8000_0000 >> 12);     // DRAM 0x8000_0000
      // 2^15 x 4 KB = 128 MB（0x8000_0000..0x87FF_FFFF）：与平台实际 DRAM（DTB
      // /memory 128 MB）和 R3S1 §6.1.3 参考配置（段 3 可高缓区 0x8000_0000..
      // 0xB000_0000）一致。原复位值 2^11（8 MB）小于 Linux Image（27.5 MB），
      // 内核在 ≥0x8080_0000 取指时落入「区间外 Device」→ mcause=1（I-BOOT-KERNEL）。
      size_q[5] <= 6'd15;                           // 128 MB
      attr_q[5] <= ATTR_MEM;
      base_q[6] <= BW'(40'h00_4000_0000 >> 12);     // 备用 IO 窗口
      size_q[6] <= 6'd4;
      attr_q[6] <= ATTR_IO;
      base_q[7] <= BW'(40'h00_5000_0000 >> 12);     // 备用 IO 窗口
      size_q[7] <= 6'd4;
      attr_q[7] <= ATTR_IO;
    end else if (wr_en) begin
      base_q[seg_sel] <= BW'(i_csr_wdata[AW+SW +: BW]);
      // size 上限 BW：> BW 的编码按 BW 收敛（整地址空间一段，不会产生悬空位）
      size_q[seg_sel] <= (i_csr_wdata[AW +: SW] > SW'(BW)) ? SW'(BW)
                                                          : i_csr_wdata[AW +: SW];
      // 逐字段赋值（DC 对"向量→packed struct"的位流 cast 支持不一致）
      attr_q[seg_sel].c          <= i_csr_wdata[8];
      attr_q[seg_sel].so         <= i_csr_wdata[7];
      attr_q[seg_sel].shareable  <= i_csr_wdata[6];
      attr_q[seg_sel].idempotent <= i_csr_wdata[5];
      attr_q[seg_sel].r          <= i_csr_wdata[4];
      attr_q[seg_sel].w          <= i_csr_wdata[3];
      attr_q[seg_sel].x          <= i_csr_wdata[2];
      attr_q[seg_sel].wa         <= i_csr_wdata[1];
      attr_q[seg_sel].io         <= i_csr_wdata[0];
    end
  end

  // ---- 组合导出：mask = 2^size - 1 ---------------------------------------
  always_comb begin
    for (int s = 0; s < SEGS; s++) begin
      o_base[s] = base_q[s];
      o_attr[s] = attr_q[s];
      if (size_q[s] >= SW'(BW)) begin
        o_mask[s] = '1;
      end else begin
        o_mask[s] = (BW'(64'd1) << size_q[s]) - BW'(64'd1);
      end
    end
  end

endmodule
