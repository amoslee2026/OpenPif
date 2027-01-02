// openpif_mmu_pma.sv — sysmap 8 段物理属性译码（memory.md §13）
//
// 职责
//   按 sysmap 的 8 个 4 KB 对齐段（base/mask/attr）译码一个物理地址的 PMA 属性，
//   供 uTLB 的属性合成使用。区间外默认 Device（`so=1`，手册 §6.1.1/§6.1.3）。
//
// 时钟 / 复位
//   纯组合，无时钟无复位。
//
// 参数/端口语义
//   `mask_i` 的 1 表示该地址位不参与比较（段大小 = 2^popcount(mask)*4 KB）；
//   `attr_i` 为 9 bit `pma_attr_t`；编号小的段优先（软件按重叠段从具体到一般排）。
//
// 关键不变量
//   I-1 单段命中 -> 该段属性；无命中 -> Device 默认属性（`io=1`、`x=0`）。
//       注意：本模块**只译码属性**；取指若落到 `x=0` 的段/默认区间，由 ITLB 的
//       GAP-A 判据报 instruction access fault（见 `openpif_itlb.sv`）。
//       `openpif_mmu_pkg::mmu_pma_hit` 把「无命中」显式送出，供数据侧按 access
//       fault 处理（见 `openpif_mmu_top.sv` 的 DTLB 响应后判：PA 不落任何段 =
//       该 PA 没有存储/外设实现）。
//   I-2 只做属性译码，不做权限判决：PTE/PMP 的合成在 TLB 侧完成。
//   I-3 `hit_o = |seg_hit` 与 `attr_o` 的 Device 默认值**语义不同**：前者表示
//       「PA 明确落在某个已配置段」，后者在无命中时给 Device 默认。判「PTE 落在
//       Device 段」必须用 `hit_o && attr_o.so`（见 I-553）。
//
// @spec-ref spec/design/microarch/memory.md §13（PMA 表与默认 Device）
// @spec-ref spec/design/microarch/memory.md §12（`attr` 与 `nc`/`so` 的消费方）
// @agent-caution 这是 8 段的组合比较，插在 uTLB 命中路径上；段数增加到 >8 时
//   需改树形比较，否则 E2/F2 预算会超（见 timing_budget.d/mmu.json）。
module openpif_mmu_pma
  import openpif_params_pkg::*;
  import openpif_mmu_pkg::*;
(
    input  logic [PA_W-13:0]                       pa_hi_i,
    input  logic [7:0][PA_W-13:0]                  base_i,   // PA[PA_W-1:12]
    input  logic [7:0][PA_W-13:0]                  mask_i,   // 1 = don't care
    input  pma_attr_t               [7:0]          attr_i,
    output pma_attr_t                              attr_o,
    // `hit_o`：本次 PA **明确命中**某个已配置段（`|seg_hit`）。与 `attr_o` 在
    //   无命中时给的 Device 默认值语义不同 —— 消费方判「PTE 落在 Device 段」
    //   必须用 `hit_o && attr_o.so`（I-553 / PTW-PMA-DEFAULT-HIT）。
    output logic                                   hit_o
);

  localparam int HI_W = PA_W - 12;

  // 预比较形式（`base_i`/`mask_i` 来自 sysmap 配置寄存器，这一级不在命中路径上）：
  //   段命中 ⟺ (pa_hi & care) == val，care = ~mask，val = base & ~mask
  // 逐 bit `u_i = ~((pa_hi_i ^ val_i) & care_i)`（1 级 XOR + 1 级与非），再 `&u`
  // （3 级 28 bit 与树，反相门交替）⇒ 5 级。旧写法先现场算 `pa & ~mask` 再比较，
  // 多 1 级，且把 `~mask` 的扇出摊在 28 bit 上。
  logic [7:0][HI_W-1:0] care;
  logic [7:0][HI_W-1:0] val;
  logic [7:0]           seg_hit;

  always_comb begin
    for (int s = 0; s < 8; s = s + 1) begin
      care[s] = ~mask_i[s];
      val[s]  = base_i[s] & ~mask_i[s];
    end
  end

  always_comb begin
    for (int s = 0; s < 8; s = s + 1) begin
      logic [HI_W-1:0] u;
      u = ~((pa_hi_i ^ val[s]) & care[s]);
      seg_hit[s] = &u;
    end
  end

  // 编号小的段优先；无命中走 Device 默认。
  always_comb begin
    attr_o = '{c: 1'b0, so: 1'b1, shareable: 1'b0, idempotent: 1'b0,
               r: 1'b1, w: 1'b1, x: 1'b0, wa: 1'b0, io: 1'b1};
    for (int s = 7; s >= 0; s = s - 1) begin
      if (seg_hit[s]) begin
        attr_o = attr_i[s];
      end
    end
    hit_o = |seg_hit;
  end

endmodule

/* verilator lint_off DECLFILENAME */
