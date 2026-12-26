// openpif_dtlb.sv — 数据侧 uTLB（48 项全相联，2 load + 1 store/AMO 三端口）
//
// 职责
//   1) 3 个查找端口（LSU 2 load + 1 store drain）当拍 CAM 命中：48 项全相联，
//      按 {VPN, ASID/global, Svnapot 屏蔽} 比较，命中同拍输出 PA/权限/属性
//      （memory.md §12，E2 与 L1D tag 并行）；
//   2) 每端口 1 笔在途：未命中挂起并汇总成 1 条 `miss_*` 请求（编号小的端口优先）
//      送 MMU 顶层，经 L2 TLB/PTW 填充或走查失败后用 `fill_*`/`fault_*` 回应；
//   3) 权限检查在查找拍完成（PTE {U,X,W,R} ∩ PMP，S/U + SUM/MXR），TLB 命中不再
//      检查 A/D（memory.md §12：清 A/D 须配 `sfence.vma`）；
//   4) `sfence.vma` 单拍清 valid，复位清全部。
//
// 时钟 / 复位
//   单时钟 `clk_i`；`rst_n_i` 异步置位、同步释放。valid/pend/rr 全 flop。
//
// 关键不变量
//   I-1 三个端口的 `resp_valid_o[l]` 与该端口的一次请求一一对应：命中拍、填充拍
//       或走查失败拍；`req_ready_o[l]` 在途期间为 0。
//   I-2 填充/失败按 `fill_lane_i`/`fault_lane_i` 定向回应，不会串到别的端口。
//   I-3 替换为轮转（FIFO 语义）；每拍最多 1 次填充写。
//   I-4 Bare/不支持模式：PA=VA 直通，不做 PTE 权限检查（只保留 PMP）。
//   I-5 **请求方（LSU）契约**：命中时 `resp_valid_o[l]` 与 `req_valid_i[l]` **同拍**
//       （纯组合，`req_ready_o[l]` 同拍为 1）；未命中时本模块在 `req_valid_i[l] &&
//       req_ready_o[l]` 那拍受理并置 `pend_valid_q[l]`，此后 `req_ready_o[l]=0`，
//       `resp_valid_o[l]` 在填充/走查失败拍单拍给出（与 `req_valid_i[l]` 无关）。
//       因此请求方可二选一：①按 valid/ready 握手（受理后即可撤 `req_valid`），
//       ②命中拍即得 PA；未命中则**保持 `req_valid_i[l]` 与 VA/ACC 不变**直到
//       `resp_valid_o[l]`，然后当拍撤掉（否则下一拍会以同一 VA 再发一次查找、
//       产生重复响应）。在途期间改变 VA/ACC 属非法（断言见文件末尾）。
//   I-6 响应不携带 age/tag：请求方被 flush 后到达的填充/失败响应必须由请求方按
//       端口号丢弃，本模块不提供取消。
//
// @spec-ref spec/design/microarch/memory.md §12（DTLB 48 项、权限合成、A/D 语义）
// @spec-ref spec/design/microarch/memory.md §13（PMA 属性、`nc`/`so` 消费）
// @spec-ref spec/design/microarch/interface.md §6（E2 预算）
// @spec-invariant 命中拍不检查 A/D；AMO 与 store 共用端口 2（不同时发起）；不做
//   Sv48 阵列宽度扩展（SV48 宏只在比较宽度上生效）。
// @agent-caution 3 个 48 路 CAM 在同一拍是比较器阵列的最大扇出点；若 E2 超预算，
//   先按 memory.md 的口径给 store 端口独立小 CAM，不得放宽周期。
module openpif_dtlb
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_mmu_pkg::*;
(
    input  logic                    clk_i,
    input  logic                    rst_n_i,
    // ---- LSU 查找端口（2 load + 1 store/AMO）-------------------------------
    input  logic [2:0]              req_valid_i,
    output logic [2:0]              req_ready_o,
    input  logic [2:0][VA_W-1:0]    req_va_i,
    input  logic [2:0][1:0]         req_acc_i,
    output logic [2:0]              resp_valid_o,
    output logic [2:0][PA_W-1:0]    resp_pa_o,
    output logic [2:0][2:0]         resp_perm_o,
    output logic [2:0][1:0]         resp_fault_o,
    output logic [2:0][4:0]         resp_cause_o,
    output logic [2:0][VA_W-1:0]    resp_tval_o,
    output logic [2:0][5:0]         resp_attr_o,
    // ---- 模式 / 特权 / PMP --------------------------------------------------
    input  logic [3:0]              i_satp_mode,
    input  logic [15:0]             i_satp_asid,
    input  logic [1:0]              i_priv,
    input  logic                    i_mstatus_sum,
    input  logic                    i_mstatus_mxr,
    input  logic [2:0]              i_pmp_perm,
    // ---- sysmap / PMA -------------------------------------------------------
    input  logic [7:0][PA_W-13:0]   i_sysmap_base,
    input  logic [7:0][PA_W-13:0]   i_sysmap_mask,
    input  pma_attr_t [7:0]         i_sysmap_attr,
    // ---- 缺失 -> L2 TLB / PTW ----------------------------------------------
    output logic                    miss_valid_o,
    input  logic                    miss_ready_i,
    output logic [VA_W-1:0]         miss_va_o,
    output logic [1:0]              miss_acc_o,
    output logic [1:0]              miss_lane_o,
    // ---- 填充 / 走查失败 ----------------------------------------------------
    input  logic                    fill_valid_i,
    input  logic [1:0]              fill_lane_i,
    input  mmu_entry_t              fill_entry_i,
    input  logic                    fault_valid_i,
    input  logic [1:0]              fault_lane_i,
    input  logic [1:0]              fault_kind_i,
    input  logic [4:0]              fault_cause_i,
    // ---- 失效 ---------------------------------------------------------------
    // I-330/I-325 护栏 1：sysmap 段 CSR 重写 → 1 拍清全部 uTLB 项（attr 仅驻留
    // uTLB；L2 行无 sysmap 派生态 ⇒ 不需要失效）。mmu_top 打一拍后送来（W+1 拍，
    // 此时 sysmap 寄存器已出新值，W 拍的填充项会被本拍清掉，不残留旧属性）。
    // 不拉 i_stall、不进失效队列、不扫 L2：空 TLB 时零周期影响。
    input  logic                    i_sysmap_flush_i,
    input  logic                    inval_valid_i,
    input  logic [VA_W-13:0]        inval_va_i,
    input  logic [15:0]             inval_asid_i,
    input  logic                    inval_all_va_i,
    input  logic                    inval_all_asid_i,
    // ---- 状态 ---------------------------------------------------------------
    input  logic                    i_stall_i,
    output logic                    busy_o,
    output logic                    evt_miss_o
);

  localparam int ENTRIES = DTLB_ENTRIES;
  localparam int IDX_W   = $clog2(DTLB_ENTRIES);
  localparam int LANES   = 3;

  // ---- 存储体 + 控制态 -----------------------------------------------------
  logic [ENTRIES-1:0]  valid_q;
  mmu_entry_t [ENTRIES-1:0] ent;
  logic [IDX_W-1:0]    rr_q;

  logic [LANES-1:0]              pend_valid_q;
  logic [LANES-1:0][VA_W-1:0]    pend_va_q;
  logic [LANES-1:0][1:0]         pend_acc_q;
  // I-XXX：在途请求的**执行时特权/SUM/MXR**。响应可能在 trap 进 M 态之后才到；
  // 若用 live CSR 合成，`translate_en` 会翻成 0 并把应 fault 的在途访问放行成
  // “物理直通 OK”。翻译语义必须在**受理拍**取定（与 pend_va/acc 同源）。
  logic [LANES-1:0][1:0]         pend_priv_q;
  logic [LANES-1:0]              pend_sum_q;
  logic [LANES-1:0]              pend_mxr_q;
  // 受理拍的翻译使能（live i_priv/satp_mode 取定）：fill/fault 响应到达时可能已
  // 陷入 M 态、satp 被清，必须按请求时语义合成 PA/attr/fault。
  logic [LANES-1:0]              pend_tr_q;
  logic [LANES-1:0]              miss_sent_q;

  // ---- 逐端口查找 ----------------------------------------------------------
  // 命中拍各级预算（TS-40 结构重做，flat 0.5 ns 口径；旧实现同口径 44 级/0.56 ns）：
  //   0 级  CAM 键 = req_va_i 直取（A-230：pend 选择器不进 CAM 键，见下方声明处）
  //   2 级  {9,9,5,4} 四个共享等值子树（各自 9/9/5/4 bit 与树）
  //   1 级  size/napot 四选一
  //   1 级  valid & (global | asid==) & size_hit
  //   3 级  低编号优先 one-hot（4 叉倍宽 inclusive 前缀或）
  //   1 级  one-hot 与（去掉自身位）
  //   3 级  字段与或选择（48 项 one-hot 与或树，只选响应需要的字段）
  //   2 级  PA 合成（mmu_pa：size/napot 选 + va 低位拼接）
  //   2 级  attr 合成（PBMT 选，源为项内缓存 6 bit 段属性）
  // PMA 8 段译码**不在命中拍**（A-230：fill 期按页基址查一次并随项缓存）；
  // 只有 bare 模式的 attr 用 live PMA，其输入是 `req_va_i` 直通（不经 CAM）。
  // 旧实现的「48 深优先链 → 6 bit 索引 → 81 bit 48:1 阵列读」在本拍串行 12 级以上，
  // 换成 one-hot 与或后不再有「索引编码 → 阵列读」两级，且不再搬 81 bit 全行。
  logic [LANES-1:0][VA_W-1:0]      sel_va;
  logic [LANES-1:0][1:0]           sel_acc;
  // CAM 键**只取当拍请求端口**（`req_va_i`），不吃 `pend_valid_q` 选出的 `sel_va`：
  // 在途（pend=1）期间 CAM 的所有消费者都是 don't-care —— 响应只可能来自
  // fill/fault（`use_hit` 要求 `!pend`），`accept_miss` 又要求 `req_ready=!pend`；
  // PA/low 位合成与 `resp_tval` 仍用 `sel_va`（fill 项 + 在途 VA）。把
  // `pend_valid_q` 从 CAM 键上摘掉后，命中腿不再是 `pend_valid_q → 39b mux →
  // 比较 → 优先 → 字段` 的「寄存器 → 输出」链（A-230 实测 0.38 io_out），
  // 而只剩端口 → 比较 → 字段（in→out，I-332 线 0.32）。断言见文件尾
  // 「A-230-io」：pend 期间响应只能是 fill/fault（该链不可达 ⇒ 同一事实的检查化）。
  logic [LANES-1:0][MMU_VPN_W-1:0] cam_vpn;
  logic [LANES-1:0][ENTRIES-1:0]   cam_hit;
  logic [LANES-1:0][ENTRIES-1:0]   cam_pri;
  logic [LANES-1:0]                cam_any;
  logic [LANES-1:0][MMU_PPN_W-1:0] hit_ppn;
  logic [LANES-1:0][3:0]           hit_perm;
  logic [LANES-1:0][1:0]           hit_pbmt;
  logic [LANES-1:0][1:0]           hit_size;
  logic [LANES-1:0]                hit_napot;
  logic [LANES-1:0][5:0]           hit_pma;     // A-230：项内缓存段属性直出
  logic [LANES-1:0][ENTRIES-1:0]   ent_pte_ok;  // 逐项 PTE 权限（与 CAM 并行）
  logic [LANES-1:0]                hit_pte_ok;  // 命中项 pte_ok（one-hot 或）
  logic [LANES-1:0][ENTRIES-1:0][PA_W-1:0] ent_pa;  // 逐项 PA（与 CAM 并行）
  logic [LANES-1:0][PA_W-1:0]      hit_pa;      // 命中项 PA（one-hot 或）
  logic [LANES-1:0]              hit_ok;
  logic [LANES-1:0]              accept_miss;

  // 最低编号的命中项（与旧实现 `for i=ENTRIES-1..0: if hit cam_idx=i` 同义；
  // 多项命中时编号小的胜，与 L2 阵列 I-3 一致）。用 4 叉倍宽的 inclusive 前缀或
  // （3 级）代替 48 深串行链，末尾与自身与非得到 exclusive 前缀（只看更高优先级）。
  function automatic logic [ENTRIES-1:0] mmu_prio_low(input logic [ENTRIES-1:0] hit);
    logic [ENTRIES-1:0] p;
    p = hit | (hit << 1) | (hit << 2) | (hit << 3);   // |hit[i-3..i]
    p = p | (p << 4) | (p << 8) | (p << 12);          // |hit[i-15..i]
    p = p | (p << 16) | (p << 32);                    // |hit[i-63..i]
    mmu_prio_low = hit & ~(p << 1);
  endfunction

  // ---- 模式 ---------------------------------------------------------------
  // 数据翻译只在 satp 使能**且**有效特权级非 M 时生效：`i_priv` 是 mmu_top 给的
  // **有效**特权（`MPRV ? MPP : prv`，见 openpif_mmu_top.eff_priv），所以
  // M 态 + MPRV=1 + MPP=S 时仍翻译（这正是 MPRV 的语义），而普通 M 态直通
  // 物理地址（m2_mtval 的 PMP 段依赖这一点）。
  logic translate_en;
  assign translate_en = (i_priv != MMU_PRIV_M) &&
                        ((i_satp_mode == MMU_MODE_SV39) ||
                         (MMU_SV48 && (i_satp_mode == MMU_MODE_SV48)));

  // ---- 响应合成（命中用 CAM 项，填充拍用 fill 项，失败拍用顶层 cause）------
  logic [LANES-1:0]              use_fill;
  logic [LANES-1:0]              use_fault;
  logic [LANES-1:0]              use_hit;
  mmu_entry_t [LANES-1:0]        cur_entry;
  logic [LANES-1:0][PA_W-1:0]    xlate_pa;
  logic [LANES-1:0][1:0]         xlate_fault;
  logic [LANES-1:0][2:0]         xlate_perm;
  logic [LANES-1:0][5:0]         xlate_attr;
  logic [LANES-1:0][PA_W-1:0]    bare_pa_w;    // bare 直通 PA（func→wire）
  logic [LANES-1:0][PA_W-13:0]   pma_in;       // PMA 实例输入（str beat2 / bare 直通）
  pma_attr_t [LANES-1:0]         pma_out;
  pma_attr_t [LANES-1:0]         pma_eff;      // 项内缓存属性解包（func→wire）

  always_comb begin
    for (int l = 0; l < LANES; l = l + 1) begin
      logic        pmp_ok, pte_ok;
      logic        c9_hi, c9_mid, c5_lo, c4_lo, c18, c27, c_napot, size_hit;
      logic [1:0]  eff_priv;
      logic        eff_sum, eff_mxr, eff_tr;
      sel_va[l]  = pend_valid_q[l] ? pend_va_q[l] : req_va_i[l];
      sel_acc[l] = pend_valid_q[l] ? pend_acc_q[l] : req_acc_i[l];
      // 受理拍取定的特权/SUM/MXR；在途响应一律按它翻译（见 pend_*_q 声明注释）。
      eff_priv = pend_valid_q[l] ? pend_priv_q[l] : i_priv;
      eff_sum  = pend_valid_q[l] ? pend_sum_q[l]  : i_mstatus_sum;
      eff_mxr  = pend_valid_q[l] ? pend_mxr_q[l]  : i_mstatus_mxr;
      eff_tr   = (eff_priv != MMU_PRIV_M) &&
                 ((i_satp_mode == MMU_MODE_SV39) ||
                  (MMU_SV48 && (i_satp_mode == MMU_MODE_SV48)));
      cam_vpn[l] = req_va_i[l][VA_W-1:12];

      cam_hit[l] = '0;
      for (int i = 0; i < ENTRIES; i = i + 1) begin
        // 页大小等值比较：只比「care 位」。这与 `mmu_va_match` 的双侧屏蔽完全
        // 等价（(a&m)==(b&m) ⇔ a[care]==b[care]），但把 27 bit 一份的比较拆成
        // {9,9,5,4} 四个共享子树（叶子各 2 级），再按 size/napot 四选一（2 级），
        // 省掉「现场生成 27 bit 屏蔽字」那 2 级。
        c9_hi  = (cam_vpn[l][MMU_VPN_W-1:18] == ent[i].vpn[MMU_VPN_W-1:18]);  // 4 MB 粒度
        c9_mid = (cam_vpn[l][17:9]           == ent[i].vpn[17:9]);           //  8 KB 粒度
        c5_lo  = (cam_vpn[l][8:4]            == ent[i].vpn[8:4]);            // 64 KB 段
        c4_lo  = (cam_vpn[l][3:0]            == ent[i].vpn[3:0]);
        c18     = c9_hi & c9_mid;                       // 2 MB 项：vpn[8:0] 无关
        c27     = c9_hi & c9_mid & c5_lo & c4_lo;       // 4 KB 项：全比较
        c_napot = c9_hi & c9_mid & c5_lo;               // Svnapot 64 KB：vpn[3:0] 无关
        size_hit = ent[i].napot ? c_napot
                                : (ent[i].size == 2'd0 ? c27
                                 : ent[i].size == 2'd1 ? c18 : c9_hi);
        cam_hit[l][i] = valid_q[i] &&
                        (ent[i].is_global || (ent[i].asid == i_satp_asid)) &&
                        size_hit;
      end
      cam_any[l] = |cam_hit[l];
      cam_pri[l] = mmu_prio_low(cam_hit[l]);

      // 字段与或选择（低编号 one-hot）：不再「编码 6 bit 索引 + 48:1 读 81 bit
      // 整行」，只搬响应链真正消费的字段（ppn/perm/pbmt/size/napot + I-330 的
      // 缓存属性/跨段位）。
      hit_ppn[l]   = '0;
      hit_perm[l]  = '0;
      hit_pbmt[l]  = '0;
      hit_size[l]  = '0;
      hit_napot[l] = 1'b0;
      hit_pma[l]   = '0;
      hit_pte_ok[l] = 1'b0;
      hit_pa[l]    = '0;
      for (int i = 0; i < ENTRIES; i = i + 1) begin
        hit_ppn[l]   |= cam_pri[l][i] ? ent[i].ppn   : '0;
        hit_perm[l]  |= cam_pri[l][i] ? ent[i].perm  : '0;
        hit_pbmt[l]  |= cam_pri[l][i] ? ent[i].pbmt  : '0;
        hit_size[l]  |= cam_pri[l][i] ? ent[i].size  : '0;
        hit_napot[l] |= cam_pri[l][i] ? ent[i].napot : 1'b0;
        hit_pma[l]   |= cam_pri[l][i] ? ent[i].pma   : '0;
        hit_pte_ok[l] = hit_pte_ok[l] | (cam_pri[l][i] & ent_pte_ok[l][i]);
        hit_pa[l]    |= cam_pri[l][i] ? ent_pa[l][i] : '0;
      end

      use_fill[l]  = pend_valid_q[l] && fill_valid_i && (fill_lane_i == l[1:0]);
      use_fault[l] = pend_valid_q[l] && fault_valid_i && (fault_lane_i == l[1:0]);
      // 直接展开 `req_ready_o` / `hit_ok`（本块内已算出 cam_any）：不跨组合块读
      // 这两个信号，避免工具把「CAM 块 -> hit_ok -> CAM 块」误判成组合环（UNOPTFLAT）。
      use_hit[l]   = !pend_valid_q[l] && !i_stall_i && req_valid_i[l] &&
                     (translate_en ? cam_any[l] : 1'b1);

      // 命中项 / 填充项只在本拍消费的字段上二选一（fill 项来自寄存器，不在命中路径）。
      cur_entry[l]       = '0;
      cur_entry[l].napot = use_fill[l] ? fill_entry_i.napot : hit_napot[l];
      cur_entry[l].size  = use_fill[l] ? fill_entry_i.size  : hit_size[l];
      cur_entry[l].pbmt  = use_fill[l] ? fill_entry_i.pbmt  : hit_pbmt[l];
      cur_entry[l].perm  = use_fill[l] ? fill_entry_i.perm  : hit_perm[l];
      cur_entry[l].ppn   = use_fill[l] ? fill_entry_i.ppn   : hit_ppn[l];
      // PA：低位的 size 拼接已**逐项**预算（`ent_pa`，与 CAM 并行），命中腿只剩
      // one-hot 或；fill 腿用 `fill_entry_i` + 在途 VA（寄存器）现算。原实现是
      // 「选完 ppn/size 再拼」，尾部多 2 级（flat 实测 io 最差 dtlb_resp_pa_o）。
      // **低位恒取 `sel_va[11:0]`**：所有页大小（4 KB / 2 MB / 1 GB / 64 KB NAPOT）
      // 下 `PA[11:0] == VA[11:0]`；无命中（页/访问故障）时 one-hot 或为 0，若直接输出
      // 0 就破坏这条不变量 —— LSU 的 SO_FASTPATH 别名检查器用 `pa[11:0]` 算 store
      // 的字节区间（`rtl/lsu/openpif_sq.sv` 的 EAD 机检），故障拍会误报
      // （实测：m3_cov 在 SO_FASTPATH=1 下触发 `sq: ead off=008 != pa[11:0]=000`）。
      xlate_pa[l]  = eff_tr
                     ? (use_fill[l] ? mmu_pa(fill_entry_i, sel_va[l])
                                    : {hit_pa[l][PA_W-1:12], sel_va[l][11:0]})
                     : mmu_bare_pa(sel_va[l]);
      // fault/perm：`pte_ok` 已**逐项预计算**（见下方 `ent_pte_ok` 块，与 CAM 并行，
      // 输入除 perm 外全早到），这里只做 one-hot 或后的选择 + 一级 cause 映射。
      // 逐位等价：`cam_pri` 是 one-hot ⇒ 或 == 选；fill 腿用 `fill_entry_i.perm`
      // （寄存器）且 acc 取在途 acc（`sel_acc`），与原实现同源。
      pte_ok  = use_fill[l] ? mmu_pte_ok(fill_entry_i.perm, mmu_acc_e'(sel_acc[l]),
                                         eff_priv, eff_sum, eff_mxr)
                            : hit_pte_ok[l];
      pmp_ok  = use_fill[l] ? ((sel_acc[l] == MMU_ACC_LOAD) ? i_pmp_perm[0]
                                                           : i_pmp_perm[1])
                            : ((req_acc_i[l] == MMU_ACC_LOAD) ? i_pmp_perm[0]
                                                              : i_pmp_perm[1]);
      if (!eff_tr) begin
        xlate_fault[l] = pmp_ok ? MMU_OK : MMU_ACCESS;
        xlate_perm[l]  = i_pmp_perm;
      end else begin
        xlate_fault[l] = !pte_ok ? MMU_PAGE : (pmp_ok ? MMU_OK : MMU_ACCESS);
        xlate_perm[l]  = mmu_perm_out(cur_entry[l].perm, eff_priv, i_pmp_perm);
      end
    end
  end

  // pte_ok 逐项预计算块：**与 CAM 比较并行**（项内 `perm` 是寄存器，acc/priv/sum/
  // mxr 都是早到信号）。放在独立组合块里，让工具把「键比较 → 优先」与「权限判决」
  // 当兄弟锥而不是串行锥；acc 取 `req_acc_i`（命中腿在 pend 期间是 don't-care，
  // 理由同 CAM 键只用 req_va_i）。
  always_comb begin
    for (int l = 0; l < LANES; l = l + 1) begin
      for (int i = 0; i < ENTRIES; i = i + 1) begin
        ent_pte_ok[l][i] = mmu_pte_ok(ent[i].perm, mmu_acc_e'(req_acc_i[l]),
                                      i_priv, i_mstatus_sum, i_mstatus_mxr);
        // 逐项 PA：`mmu_pa` 只吃项内寄存器字段（ppn/size/napot）+ VA 低位，
        // 因此与 CAM 比较并行；命中腿的 40 bit 选择与其它字段同深度。
        ent_pa[l][i]     = mmu_pa(ent[i], req_va_i[l]);
      end
    end
  end

  // pma_in 单独小块：只读寄存器/端口（str beat2 锁存 PA / bare req_va 直通），
  // 与 CAM/权限大块分组隔离，避免 UNOPTFLAT（同原代码 attr 块的规避手法）。
  always_comb begin
    for (int l = 0; l < LANES; l = l + 1) begin
      bare_pa_w[l] = mmu_bare_pa(req_va_i[l]);
      pma_in[l]    = bare_pa_w[l][PA_W-1:12];
    end
  end

  // attr 单独小块：命中/非跨段填充拍 = 项内缓存段属性（fill 侧查表）⊕ pbmt 覆盖；
  // **bare 模式不走 TLB 项**（hit_ok 恒 1，CAM 可能无命中 ⇒ hit_pma 无效），
  // 属性必须用 live PMA（pma_out = PMA(bare_pa(req_va))）。与 pma_in 生成块分开，
  // 避免 Verilator 把「PA -> PMA -> attr」与 PA 生成视为同一组合节点（UNOPTFLAT）。
  always_comb begin
    for (int l = 0; l < LANES; l = l + 1) begin
      pma_eff[l]    = mmu_pma6_unpack(use_fill[l] ? fill_entry_i.pma : hit_pma[l]);
      xlate_attr[l] = (pend_valid_q[l] ? pend_tr_q[l] : translate_en)
                      ? mmu_attr_out(pma_eff[l], cur_entry[l].pbmt)
                      : mmu_attr_out(pma_out[l], MMU_PBMT_PMA);
    end
  end

  always_comb begin
    for (int l = 0; l < LANES; l = l + 1) begin
      hit_ok[l] = translate_en ? cam_any[l] : 1'b1;
    end
  end

  // ---- PMA（每端口一个组合译码器，仅 bare 模式响应消费）------------------
  openpif_mmu_pma u_pma0 (
      .pa_hi_i (pma_in[0]), .base_i (i_sysmap_base),
      .mask_i (i_sysmap_mask), .attr_i (i_sysmap_attr), .attr_o (pma_out[0]));
  openpif_mmu_pma u_pma1 (
      .pa_hi_i (pma_in[1]), .base_i (i_sysmap_base),
      .mask_i (i_sysmap_mask), .attr_i (i_sysmap_attr), .attr_o (pma_out[1]));
  openpif_mmu_pma u_pma2 (
      .pa_hi_i (pma_in[2]), .base_i (i_sysmap_base),
      .mask_i (i_sysmap_mask), .attr_i (i_sysmap_attr), .attr_o (pma_out[2]));

  // ---- 输出 ---------------------------------------------------------------
  always_comb begin
    for (int l = 0; l < LANES; l = l + 1) begin
      req_ready_o[l] = !pend_valid_q[l] && !i_stall_i;
      resp_valid_o[l] = use_fill[l] | use_fault[l] | use_hit[l];
      resp_pa_o[l]    = xlate_pa[l];
      resp_perm_o[l]  = xlate_perm[l];
      resp_attr_o[l]  = xlate_attr[l];
      resp_tval_o[l]  = sel_va[l];
      if (use_fault[l]) begin
        resp_fault_o[l] = fault_kind_i;
        resp_cause_o[l] = fault_cause_i;
      end else begin
        resp_fault_o[l] = xlate_fault[l];
        resp_cause_o[l] = mmu_cause(mmu_acc_e'(sel_acc[l]), xlate_fault[l]);
      end
      accept_miss[l]  = req_valid_i[l] && req_ready_o[l] && !hit_ok[l];
    end
  end

  // ---- 缺失汇总（编号小的端口优先）---------------------------------------
  logic [LANES-1:0] miss_req;
  always_comb begin
    miss_req = pend_valid_q & ~miss_sent_q;
    miss_valid_o = 1'b0;
    miss_va_o    = '0;
    miss_acc_o   = '0;
    miss_lane_o  = '0;
    for (int l = LANES - 1; l >= 0; l = l - 1) begin
      if (miss_req[l]) begin
        miss_valid_o = 1'b1;
        miss_va_o    = pend_va_q[l];
        miss_acc_o   = pend_acc_q[l];
        miss_lane_o  = l[1:0];
      end
    end
  end

  assign busy_o     = |pend_valid_q;
  assign evt_miss_o = |accept_miss;

  // ---- 失效匹配 -----------------------------------------------------------
  // 比较结构与查找同构（{9,9,5,4} 共享等值子树 + size/napot 四选一），不用
  // `mmu_va_match` 的「现场算双侧屏蔽字」——后者在失效锥上多 2 级。失效键来自
  // `u_inval/out_*_q`（每份扇出 ~40 项），flat 0.4 ns 实测 dtlb 侧是 reg2reg 最差
  // （0.3380 `out_asid_b_q[6] → u_dtlb/valid_q[47]`）。ITLB 侧同结构见该文件。
  logic [ENTRIES-1:0] inval_hit;
  always_comb begin
    for (int i = 0; i < ENTRIES; i = i + 1) begin
      logic        asid_hit;
      logic        va_hit;
      logic        ci9h, ci9m, ci5, ci4;
      logic [MMU_VPN_W-1:0] inval_vpn;
      inval_vpn = inval_va_i;
      asid_hit  = inval_all_asid_i ||
                  (!ent[i].is_global && (ent[i].asid == inval_asid_i));
      // 按页大小比较（与查找同口径）：2 MB/1 GB 项覆盖的任意 VA 都必须清掉，
      // 否则 `sfence.vma(va)` 后同页内的访问会命中陈旧翻译（ISA 违规）。
      // 与旧 `mmu_va_match` 逐位等价（care 位分解）。
      ci9h = (inval_vpn[MMU_VPN_W-1:18] == ent[i].vpn[MMU_VPN_W-1:18]);
      ci9m = (inval_vpn[17:9]           == ent[i].vpn[17:9]);
      ci5  = (inval_vpn[8:4]            == ent[i].vpn[8:4]);
      ci4  = (inval_vpn[3:0]            == ent[i].vpn[3:0]);
      va_hit = ent[i].napot ? (ci9h & ci9m & ci5)
               : (ent[i].size == 2'd0 ? (ci9h & ci9m & ci5 & ci4)
                  : (ent[i].size == 2'd1 ? (ci9h & ci9m) : ci9h));
      va_hit    = inval_all_va_i || va_hit;
      inval_hit[i] = asid_hit && va_hit;
    end
  end

  // ---- 项阵列 -------------------------------------------------------------
  // 项阵列：`rtl/mem` 生成的 48×81 flop 阵列（全项组合直通 tap + 单写口，RDLAT=0）。
  openpif_sram_dtlb u_ent (
      .clk_i     (clk_i),
      .all_o     (ent),
      .wr_en_i   (fill_valid_i),
      .wr_addr_i (rr_q),
      .wr_data_i (fill_entry_i)
  );

  // ---- 时序 ---------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      valid_q      <= '0;
      rr_q         <= '0;
      pend_valid_q <= '0;
      pend_va_q    <= '0;
      pend_acc_q   <= '0;
      pend_priv_q  <= '0;
      pend_sum_q   <= '0;
      pend_mxr_q   <= '0;
      pend_tr_q    <= '0;
      miss_sent_q  <= '0;
    end else begin
      if (fill_valid_i) begin
        valid_q[rr_q] <= 1'b1;
        // 48 不是 2 的幂：必须显式回绕，否则第 49 次起写到越界下标（填充静默丢失）。
        rr_q <= (rr_q == IDX_W'(ENTRIES - 1)) ? '0 : (rr_q + 1'b1);
      end
      for (int l = 0; l < LANES; l = l + 1) begin
        if (use_fill[l] || use_fault[l]) begin
          pend_valid_q[l] <= 1'b0;
          miss_sent_q[l]  <= 1'b0;
        end else if (accept_miss[l]) begin
          pend_valid_q[l] <= 1'b1;
        end
        // 在途 VA/ACC 只在「无在途」时锁存当拍请求：与原「受理拍锁存」逐拍等价
        // （pend=1 期间不再写、且 pend_va_q 只在 pend=1 时被消费），但把
        // `accept_miss`（含 CAM 锥）从这两个寄存器的使能上摘掉 —— 原使能锥正是
        // flat 实测的 reg2reg 最差（0.3690：pend_valid_q → pend_va_q[34]）。
        if (!pend_valid_q[l]) begin
          pend_va_q[l]   <= req_va_i[l];
          pend_acc_q[l]  <= req_acc_i[l];
          pend_priv_q[l] <= i_priv;
          pend_sum_q[l]  <= i_mstatus_sum;
          pend_mxr_q[l]  <= i_mstatus_mxr;
          pend_tr_q[l]   <= translate_en;
        end
        if (miss_req[l] && miss_ready_i && (miss_lane_o == l[1:0])) begin
          miss_sent_q[l] <= 1'b1;
        end
      end
      if (inval_valid_i || i_sysmap_flush_i) begin
        for (int i = 0; i < ENTRIES; i = i + 1) begin
          // sysmap 重写清全部项（attr 在项里）；精确失效按命中清。同拍填充项
          // 若恰被清掉则由后续访问重新填充（良性）。
          if ((inval_valid_i && inval_hit[i]) || i_sysmap_flush_i)
            valid_q[i] <= 1'b0;
        end
      end
    end
  end

`ifndef SYNTHESIS
  // I-323：pend 保持腿与受理使能互斥——0.3738（pend_valid_q→pend_va_q 静态路径）
  // 判假的检查化：accept_miss 要求 req_ready=!pend_valid_q，故 pend 保持期间
  // accept 恒 0，该静态路径不可达。若此断言可触发，则 0.3738 是真路径。
  always_ff @(posedge clk_i) begin
    if (rst_n_i) begin
      for (int l = 0; l < LANES; l = l + 1) begin
        if (pend_valid_q[l] && accept_miss[l])
          $error("openpif_dtlb: I-323 lane%0d accept while pending (I-303 假路径判假失效)",
                 l);
        // A-230 flat DC 实测 io 最差 0.38（pend_valid_q → sel_va → CAM →
        // cur_entry 命中腿 → fault/cause → out）：pend=1 时 resp 只可能来自
        // fill/fault（use_hit 要求 !pend），命中腿数据对响应是 don't-care ⇒
        // 静态假路径（I-323 同类）。若此断言可触发，说明 0.38 是真路径。
        if (pend_valid_q[l] && resp_valid_o[l] && !use_fill[l] && !use_fault[l])
          $error("openpif_dtlb: A-230-io lane%0d resp not fill/fault while pending (假路径判假失效)",
                 l);
      end
    end
  end
  // I-5 的集成自查：受理后在途期间，请求方若仍拉高 req_valid，则 VA/ACC 必须保持
  // 不变；变化说明请求方把「保持到响应」与「重新发起」混用，会拿错 PA（或饿死）。
  // 命中拍之后请求方撤 valid 不受影响（pend_valid_q=0）。
  always_ff @(posedge clk_i) begin
    if (rst_n_i) begin
      for (int l = 0; l < LANES; l = l + 1) begin
        if (pend_valid_q[l] && req_valid_i[l] &&
            ((req_va_i[l] != pend_va_q[l]) || (req_acc_i[l] != pend_acc_q[l])))
          $error("openpif_dtlb: lane%0d req changed while pending (va %h->%h acc %0d->%0d)",
                 l, pend_va_q[l], req_va_i[l], pend_acc_q[l], req_acc_i[l]);
      end
    end
  end
`endif

endmodule
