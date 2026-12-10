// openpif_mmu_pkg.sv — MMU/TLB 内部类型、项格式与纯组合辅助函数
//
// 职责
//   为 rtl/mmu/** 提供唯一的项格式（`mmu_entry_t`）、访问类型、权限/PMA 属性编码，
//   以及 PA 合成 / CAM 匹配 / 权限检查 / cause 映射等可综合函数。跨 block 契约
//   （`uop_t`/`lsq_entry_t`/`exc_cause_e`）仍取自 `openpif_types_pkg`。
//
// 关键不变量
//   I-1 `mmu_entry_t` 是 TLB 的存储行格式；L2 TLB 使用 `rtl/mem` 的
//       `openpif_sram_l2tlb`（80 bit，无 size 字段），因此 size 单独存放，
//       由 `mmu_entry_to_l2` / `mmu_entry_from_l2` 做映射，禁止依赖字段对齐。
//   I-2 `perm[3:0]` = {U, X, W, R}；对外端口 `perm[2:0]` = {X, W, R}（与
//       frontend 的 `itlb_resp_perm_i[2]`=X 约定一致）。
//   I-3 `size[1:0]`：0=4 KB、1=2 MB、2=1 GB；Svnapot 项另由 `napot` 标记，
//       其 PA 合成屏蔽 `vpn[3:0]`（64 KB 连续区）。
//   I-4 PBMT 编码：0=PMA、1=NC、2=IO、3=保留（走查期判 page fault）。
//
// @spec-ref spec/design/microarch/memory.md §12（MMU/Sv39/Svnapot/Svpbmt/命中延时）
// @spec-ref spec/design/microarch/memory.md §13（PMA 属性与 LSU 行为）
// @spec-ref spec/design/microarch/interface.md §1（命名）、§3（模块划分）
// @spec-ref rtl/mem/sram_inventory.json L2_TLB（80 bit 行格式）
// @agent-caution Sv48（`OPENPIF_SV48`）需要 36 bit VPN 与四级走查；现有
//   `openpif_sram_l2tlb` 的 vpn 字段只有 27 bit，Sv48 构建必须换阵列（已在
//   arrays_needed 上报）。本包按 VA_W 推导，L2 TLB 仅覆盖 Sv39。
package openpif_mmu_pkg;

  import openpif_params_pkg::*;
  import openpif_types_pkg::*;

  // ---- 几何 ---------------------------------------------------------------
  localparam int MMU_ASID_W  = 16;
  localparam int MMU_PPN_W   = PPN_W;                 // 28（PA40）/ 36（PA48）
  localparam int MMU_VPN_W   = VPN_W;                 // 27（Sv39）/ 36（Sv48）
  localparam int MMU_LEVELS  = (MMU_VPN_W + 8) / 9;   // 3 / 4
  localparam bit MMU_SV48    = (MMU_VPN_W > 27);      // Sv48 构建（阵列需加宽）
  localparam int MMU_VPN_LEV_W = 9;                   // 每级 VPN 位宽
  localparam int MMU_PTE_BITS = 64;

  localparam int MMU_L2_SETS   = 128;                 // 1024 项 / 8 way
  localparam int MMU_L2_WAYS   = 8;
  localparam int MMU_L2_WAY_W  = 3;
  localparam int MMU_L2_SET_W  = 7;

  localparam int MMU_ENTRY_W   = 87;                  // 见 mmu_entry_t（A-230：81+attr6）
  localparam int MMU_L2_ENTRY_W = 80;                 // 阵列行宽（不含 size/attr/straddle）

  // ---- ISA 扩展门控 -------------------------------------------------------
  // Svnapot（64 KiB / napot_bits=1）：用户 2026-11-30 裁决 `X-03-02`（票 `I-550`）
  // 转为 **in-scope 实现**，签核契约 `config/act/cores/openpif/openpif/openpif.yaml`
  // 的 `implemented_extensions` 同步声明。口径（见 `spec/ip/scope.md`）：
  //   · 只有「叶子 + level-0 + ppn[3:0]=1000b（64 KiB 对齐）」是合法编码，
  //     `PA[15:0] = {vpn[3:0], va[11:0]}`（`va[15:12] == vpn[3:0]`）、高位取 ppn[27:4]；
  //   · **其它 NAPOT 编码（ppn[3:0]≠1000b 或非零级）仍按保留位报 page fault 13**
  //     （Svnapot 规范的其它 napot_bits 取值本实现不支持）；
  //   · 区内 16 个 4 KiB 页共享该 PTE 的 perm/attr/pbmt；A/D 与 4 KiB 同口径
  //     （交付态 `menvcfg.ADUE=0` = Svade ⇒ A/D 缺失报 13/15）。
  // 置 0 只用于历史对照（`m6_mmu_napot_off` 的旧口径），交付配置恒为 1。
  localparam bit MMU_SVNAPOT = 1'b1;
  // 非叶子 PTE 的 A/D 报 page fault（交付态 = 1）：
  //   ① 特权规范 1.12 §4.3.2 把非叶表项的 D/A/U 列为「软件 MUST 清零」的保留位，
  //      保留位置位必须 page fault；ACT/Sail 的 `nleaf_pte_DAU_{S,U}` 依赖；
  //   ② 反向门禁（I-554 记录的厂商中间级 `0xc1`）用**语料补丁**消解：厂商建表宏
  //      的非叶 `0xc1`(V|A|D) 改 `0x1`（`verification/tb/vendor/patches/nonleaf-pte-ad.patch`），
  //      之后 `run_vendor_tb.sh --local` 19/19 PASS（smoke_bus 18,487 拍）。
  // 置 0 只用于历史 A/B 对照（旧口径，见 I-554 记录）。
  localparam bit MMU_NONLEAF_AD_FAULT = 1'b1;
  // 非叶 **U=1** 单独一个门（I-554）：特权规范 1.12 §4.3.2 把非叶的 A/D/U 都列为
  // 「软件 MUST 清零」的保留编码，本核按规范逐项判 page fault：
  //   · 非叶 `U=1` 在本核定向用例（`m6_mmu_nonleaf_ad2` T4/T5）与 ACT
  //     `Sv_sv39_nleaf_pte_reserved_U` 里都要求 **page fault 13**；
  //   · 官方用例的中间级 PTE 写 `0xc1`（V|A|D，U=0）⇒ 与 U 门无关；A/D 门在
  //     2026-12-04 置 1 后 vendor_tb 仍 19/19 PASS（见 MMU_NONLEAF_AD_FAULT 注释）。
  localparam bit MMU_NONLEAF_U_FAULT = 1'b1;

  // ---- 访问类型 -----------------------------------------------------------
  typedef enum logic [1:0] {
    MMU_ACC_LOAD  = 2'd0,
    MMU_ACC_STORE = 2'd1,
    MMU_ACC_AMO   = 2'd2,
    MMU_ACC_FETCH = 2'd3
  } mmu_acc_e;

  // ---- 故障类别 -----------------------------------------------------------
  // fault_kind 与 frontend 的 `itlb_resp_fault_i` 对齐：0=无、1=access、2=page。
  localparam logic [1:0] MMU_OK      = 2'd0;
  localparam logic [1:0] MMU_ACCESS  = 2'd1;
  localparam logic [1:0] MMU_PAGE    = 2'd2;

  // ---- 特权级 -------------------------------------------------------------
  localparam logic [1:0] MMU_PRIV_U = 2'd0;
  localparam logic [1:0] MMU_PRIV_S = 2'd1;
  localparam logic [1:0] MMU_PRIV_M = 2'd3;

  // ---- satp 模式 ----------------------------------------------------------
  localparam logic [3:0] MMU_MODE_BARE = 4'd0;
  localparam logic [3:0] MMU_MODE_SV39 = 4'd8;
  localparam logic [3:0] MMU_MODE_SV48 = 4'd9;

  // ---- Svpbmt 编码 --------------------------------------------------------
  localparam logic [1:0] MMU_PBMT_PMA = 2'd0;
  localparam logic [1:0] MMU_PBMT_NC  = 2'd1;
  localparam logic [1:0] MMU_PBMT_IO  = 2'd2;

  // ---- TLB 项（存储行）---------------------------------------------------
  // 位序（MSB→LSB）：pma | napot | is_global | size | pbmt | perm | ppn | asid | vpn
  // `pma[5:0]`（A-230/X-02）：**fill 时**按页基址查到的 sysmap 段属性缓存
  //   {x, wa, shareable, idempotent, io, c}——命中拍不再做 8 段 PMA 比较
  //   （io_out 0.51→≤0.35）。pbmt **不在其中**：hit 拍由 `mmu_attr_out` 做 pbmt
  //   覆盖（同页不同 pbmt 不得互相污染，I-325 护栏 2）。
  // **跨段超级页语义（A-230，用户 2026-11-27 裁定 X-02）**：超级页统一取**页基址
  //   所在段**的属性（fill 时查一次基址），页内各 PA 不再逐个查段；跨段页两个
  //   VA 同取基址段属性是**期望行为**。`sysmap` 段 CSR（0x7C8..0x7CF）运行时
  //   重写 MUST 清 uTLB（mmu_top `i_sysmap_wr` → 1 拍专用清除，I-325 护栏 1；
  //   attr 只驻留 uTLB，L2 行无 sysmap 派生态）。
  // 注：字段名不用 `global`——`global` 是 IEEE 1800-2009 关键字，DC 的 SV 前端会
  //     直接报 VER-294（"SV keyword new in 2009"）而拒绝整个 mmu_pkg。
  typedef struct packed {
    logic [5:0]              pma;      // [86:80] fill 时缓存的页基址段属性 {x,wa,share,idem,io,c}
    logic                    napot;   // [80] Svnapot 64 KB 连续区
    logic                    is_global; // [79] G 位：CAM 忽略 ASID
    logic [1:0]              size;    // [78:77] 0=4K/1=2M/2=1G
    logic [1:0]              pbmt;    // [76:75]
    logic [3:0]              perm;    // [74:71] {U,X,W,R}
    logic [MMU_PPN_W-1:0]    ppn;     // [70:43]
    logic [MMU_ASID_W-1:0]   asid;    // [42:27]
    logic [MMU_VPN_W-1:0]    vpn;     // [26:0]
  } mmu_entry_t;

  // ---- 单次查找结果 -------------------------------------------------------
  typedef struct packed {
    logic [PA_W-1:0]  pa;
    logic [2:0]       perm;   // {X,W,R}（PTE ∩ PMP）
    logic [1:0]       fault;  // 0/1/2，见 MMU_OK/MMU_ACCESS/MMU_PAGE
    logic [4:0]       cause;
    logic [5:0]       attr;   // {cacheable,uncached,io,idempotent,shareable,wa}
  } mmu_xlate_t;

  // ---- PMA 属性（sysmap 段）-----------------------------------------------
  // 位序（MSB→LSB）：c | so | shareable | idempotent | r | w | x | wa | io
  typedef struct packed {
    logic c;
    logic so;
    logic shareable;
    logic idempotent;
    logic r;
    logic w;
    logic x;
    logic wa;
    logic io;
  } pma_attr_t;

  // ---------------------------------------------------------------------------
  // 纯组合辅助
  //
  // lint 分类（guideline §9）：下列函数只消费 packed struct / 向量的部分字段，
  // 工具的 UNUSEDSIGNAL 会把「函数实参里未被读取的位」报为未用位——属工具
  // 误报（字段选择本就是函数的契约），按实例局部豁免，不改变任何功能。
  // ---------------------------------------------------------------------------
  /* verilator lint_off UNUSEDSIGNAL */

  // VPN 第 level 级（Sv39：2/1/0）。
  function automatic logic [MMU_VPN_LEV_W-1:0] mmu_vpn_level(
      input logic [MMU_VPN_W-1:0] vpn,
      input int                   level);
    mmu_vpn_level = vpn[level*MMU_VPN_LEV_W +: MMU_VPN_LEV_W];
  endfunction

  // 大页 PA 合成：低 offset 位取自 VA，其余取自 PPN。
  // 前置条件：entry.ppn 的低 (size) 位为 0（走查期检查超级页对齐）。
  function automatic logic [PA_W-1:0] mmu_pa(input mmu_entry_t      e,
                                             input logic [VA_W-1:0] va);
    logic [PA_W-1:0] pa;
    pa = '0;
    if (e.napot) begin
      // 64 KB 连续区：ppn[3:0]=1000 为基址标记，低 4 位由 VA 提供。
      pa = {e.ppn[MMU_PPN_W-1:4], va[15:12], va[11:0]};
    end else begin
      unique case (e.size)
        2'd0:    pa = {e.ppn, va[11:0]};
        2'd1:    pa = {e.ppn[MMU_PPN_W-1:9], va[20:0]};
        default: pa = {e.ppn[MMU_PPN_W-1:18], va[29:0]};
      endcase
    end
    mmu_pa = pa;
  endfunction

  // PPN 版（= PA[PA_W-1:12]）：uTLB 只输出 PPN + PMA 高段，避免低位悬空。
  function automatic logic [MMU_PPN_W-1:0] mmu_ppn(input mmu_entry_t      e,
                                                   input logic [VA_W-1:0] va);
    logic [MMU_PPN_W-1:0] ppn;
    ppn = '0;
    if (e.napot) begin
      ppn = {e.ppn[MMU_PPN_W-1:4], va[15:12]};
    end else begin
      unique case (e.size)
        2'd0:    ppn = e.ppn;
        2'd1:    ppn = {e.ppn[MMU_PPN_W-1:9], va[20:12]};
        default: ppn = {e.ppn[MMU_PPN_W-1:18], va[29:12]};
      endcase
    end
    mmu_ppn = ppn;
  endfunction

  // VA 覆盖判定（项是否覆盖 `vpn` 所在页）：超级页按 `size` 屏蔽 VPN 低位，
  // Svnapot 项再屏蔽低 4 位（64 KB 连续区）。
  // **口径落点（2026-11-29）**：原 `mmu_vpn_mask` / `mmu_va_match` / `mmu_match`
  // 三个函数已删除（无调用方，且「现场算双侧屏蔽字再比 27 bit」在 0.4 ns 的
  // 失效/查找锥上比 care 位分解多 2 级）。等价实现现在**内联在 4 处**，都按
  //   napot ⇒ vpn[26:4]、size=0 ⇒ vpn[26:0]、size=1 ⇒ vpn[26:9]、size=2 ⇒ vpn[26:18]
  // 的 {9,9,5,4} 共享子树 + 四选一写出：
  //   `openpif_dtlb` 的查找 CAM / 失效匹配、`openpif_itlb` 的查找 CAM / 失效匹配。
  // 改口径必须四处同改（单测 `tb_tlb` 的 B-18 大页失效用例会同时覆盖）。

  // ---- sysmap（PMA）段命中判定 -------------------------------------------
  // 契约与 `openpif_mmu_pma` 一致：`mask` 的 1 表示该位不参与比较（段大小 =
  // 2^popcount(mask)*4 KB）。单一真源：`openpif_mmu_pma` 逐段比较用它。
  function automatic logic mmu_pma_seg_hit(input logic [PA_W-13:0] pa_hi,
                                           input logic [PA_W-13:0] base,
                                           input logic [PA_W-13:0] mask);
    mmu_pma_seg_hit = ((pa_hi & ~mask) == (base & ~mask));
  endfunction

  // Bare 模式：PA = 零扩展 VA（PA_W > VA_W）。
  function automatic logic [PA_W-1:0] mmu_bare_pa(input logic [VA_W-1:0] va);
    mmu_bare_pa = {{(PA_W-VA_W){1'b0}}, va};
  endfunction

  // PTE 一侧的权限判决（不含 PMP 与 cause 映射）。单独成函数的原因：
  // `reg2reg/io` 预算下，命中拍的 `fault/cause` 输出曾等于「字段选择 + 本函数 +
  // cause 映射」三级串行；本函数的输入除 `perm` 外全是早到信号（`acc`=端口、
  // `priv/sum/mxr`=CSR 寄存器），因此 uTLB 把**逐项 pte_ok 与 CAM 比较并行**算好
  // （项内 `perm` 是寄存器，锥与 VA 无关），命中腿只剩 one-hot 或 + 一级映射。
  // 逐位等价：`cam_pri` 是 one-hot ⇒ 或 == 选。（A-230 后续刀）
  function automatic logic mmu_pte_ok(input logic [3:0] perm,  // {U,X,W,R}
                                      input mmu_acc_e   acc,
                                      input logic [1:0] priv,
                                      input logic       sum,
                                      input logic       mxr);
    logic pte_ok;
    logic is_x, is_w;
    logic pte_r, pte_w, pte_x, pte_u;
    pte_r  = perm[0];
    pte_w  = perm[1];
    pte_x  = perm[2];
    pte_u  = perm[3];
    is_x   = (acc == MMU_ACC_FETCH);
    is_w   = (acc == MMU_ACC_STORE) || (acc == MMU_ACC_AMO);
    pte_ok = 1'b1;
    if (priv != MMU_PRIV_M) begin
      if (is_x)      pte_ok = pte_x;
      else if (is_w) pte_ok = pte_w;
      else           pte_ok = pte_r | (mxr & pte_x);
      if (priv == MMU_PRIV_U) begin
        pte_ok = pte_ok & pte_u;                       // U 态只能访问 U 页
      end else if (pte_u) begin
        pte_ok = pte_ok & sum;                         // S 态访问 U 页需 SUM
        if (is_x) pte_ok = 1'b0;                       // SUM 不放开取指
      end
    end
    mmu_pte_ok = pte_ok;
  endfunction

  // 权限检查的组合口径（原 `mmu_perm_fault` 函数已**删除**：uTLB 改为逐项预算
  // `mmu_pte_ok` + one-hot 或，两条腿都只剩一级映射，函数本身没有调用方）：
  //   `!pte_ok ⇒ PAGE`；`pte_ok && !pmp_ok ⇒ ACCESS`；否则 OK
  //   （pte_ok 见 `mmu_pte_ok`；pmp_ok = 取指 ? PMP.X : 写类 ? PMP.W : PMP.R）。
  // 取指侧另有 RTL-GAP-A：`pte_ok && pmp_ok && 段 x=0 ⇒ ACCESS`（见 openpif_itlb）。

  // 合成后的权限 {X,W,R}（M 态只用 PMP）。
  function automatic logic [2:0] mmu_perm_out(input logic [3:0] perm,
                                              input logic [1:0] priv,
                                              input logic [2:0] pmp_perm);
    if (priv == MMU_PRIV_M) mmu_perm_out = pmp_perm;
    else                    mmu_perm_out = perm[2:0] & pmp_perm;
  endfunction

  // fault_kind → 架构 cause。
  function automatic logic [4:0] mmu_cause(input mmu_acc_e acc,
                                           input logic [1:0] kind);
    logic [4:0] c;
    unique case (acc)
      MMU_ACC_FETCH: c = (kind == MMU_PAGE) ? 5'(EXC_INST_PAGE_FAULT) : 5'(EXC_INST_ACCESS);
      MMU_ACC_LOAD:  c = (kind == MMU_PAGE) ? 5'(EXC_LOAD_PAGE_FAULT) : 5'(EXC_LOAD_ACCESS);
      default:       c = (kind == MMU_PAGE) ? 5'(EXC_STORE_PAGE_FAULT) : 5'(EXC_STORE_ACCESS);
    endcase
    mmu_cause = c;
  endfunction

  // PMA + PBMT 合成对外 attr（6 bit，frontend/LSU 共用）。
  // {cacheable, uncached, io, idempotent, shareable, wa}
  function automatic logic [5:0] mmu_attr_out(input pma_attr_t pma,
                                              input logic [1:0] pbmt);
    logic [5:0] a;
    unique case (pbmt)
      MMU_PBMT_NC: a = 6'b0_1_0_1_0_0;   // NC：不缓存、幂等、弱序
      MMU_PBMT_IO: a = 6'b0_1_1_0_0_0;   // IO：不缓存、非幂等、强序
      default:     a = {pma.c, ~pma.c, pma.io, pma.idempotent, pma.shareable, pma.wa};
    endcase
    mmu_attr_out = a;
  endfunction

  // ---- I-330：pma_attr_t ↔ 项内 6 bit 缓存格式 ----------------------------
  // 项内只存 `mmu_attr_out`（PMA 腿）与 ITLB GAP-A 实际消费的 6 个属性位
  // {x, wa, shareable, idempotent, io, c}；r/w/so 不进项（命中拍权限走 PTE∩PMP，
  // so/idempotent 的访问语义由 attr 覆盖）。
  function automatic logic [5:0] mmu_pma6_pack(input pma_attr_t p);
    mmu_pma6_pack = {p.x, p.wa, p.shareable, p.idempotent, p.io, p.c};
  endfunction

  function automatic pma_attr_t mmu_pma6_unpack(input logic [5:0] d);
    pma_attr_t p;
    p = '{default: 1'b0};
    p.x          = d[5];
    p.wa         = d[4];
    p.shareable  = d[3];
    p.idempotent = d[2];
    p.io         = d[1];
    p.c          = d[0];
    mmu_pma6_unpack = p;
  endfunction

  // ---- L2 TLB 行映射（阵列 80 bit，无 size）--------------------------------
  function automatic logic [MMU_L2_ENTRY_W-1:0] mmu_entry_to_l2(input mmu_entry_t e);
    mmu_entry_to_l2 = {1'b1, e.is_global, e.pbmt, e.napot, e.perm, e.ppn, e.asid, e.vpn};
  endfunction

  function automatic mmu_entry_t mmu_entry_from_l2(input logic [MMU_L2_ENTRY_W-1:0] raw,
                                                   input logic [1:0] size);
    mmu_entry_t e;
    e.pma   = '0;   // L2 行无属性字段；L2 命中回填时由 mmu_top 的 fill 侧 PMA 查表覆盖
    e.napot  = raw[75];
    e.is_global = raw[78];
    e.size   = size;
    e.pbmt   = raw[77:76];
    e.perm   = raw[74:71];
    e.ppn    = raw[70:43];
    e.asid   = raw[42:27];
    e.vpn    = raw[26:0];
    mmu_entry_from_l2 = e;
  endfunction

  // L2 TLB 行奇偶位（80 bit / 32 bit 分组 = 3 位偶校验，与阵列 CHK_GRAN=32 一致）。
  function automatic logic [2:0] mmu_l2_parity(input logic [MMU_L2_ENTRY_W-1:0] d);
    mmu_l2_parity = {^d[79:64], ^d[63:32], ^d[31:0]};
  endfunction

  /* verilator lint_on UNUSEDSIGNAL */

endpackage
