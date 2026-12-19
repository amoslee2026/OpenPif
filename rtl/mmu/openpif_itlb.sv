// openpif_itlb.sv — 指令侧 uTLB（32 项全相联，命中 0 额外延迟）
//
// 职责
//   1) F2 当拍查找：valid + {VPN, ASID/global, Svnapot 屏蔽} 的 32 项 CAM，
//      命中同拍输出 `ppn/perm/fault/attr`（memory.md §12 层级表首行）；
//   2) 未命中挂起（每端口 1 笔），向 MMU 顶层发 `miss_*`，由 L2 TLB/PTW 填充后
//      用 `fill_*` 回应原请求（两级 TLB 填充路径）；
//   3) 权限检查在**查找拍**做：同一项可被不同特权级/访问类型复用，所以项里只存
//      PTE 的 {U,X,W,R}，S/U 与 SUM/MXR 在命中拍合成（memory.md §12/§13）；
//   4) `sfence.vma` 单拍清 valid（VA/ASID/global 三条件），复位清全部。
//
// 时钟 / 复位
//   单时钟 `clk_i`；`rst_n_i` 异步置位、同步释放。valid/pend/rr 全 flop。
//
// 关键不变量
//   I-1 一个端口最多一笔在途（`pend_q`）；`req_ready_o` 在途期间为 0，避免
//       请求方覆盖尚未回应的 VA。
//   I-2 命中拍响应不经过填充路径；填充拍响应直接用 `fill_entry_i` 组合合成，
//       因此不依赖阵列写后读（适配器无写透传）。
//   I-3 替换为轮转（FIFO 语义，与 cache_MMU §1.1 的 FIFO 一致）；失效由软件
//       `sfence.vma` 保证，硬件不做命中项之外的淘汰。
//   I-4 Bare/不支持模式：PA=VA 直通，PTE 权限检查不参与，只保留 PMP；不填入 TLB。
//   I-5 `i_stall_i` 期间不接受新请求（顶层在失效序列中拉高，避免用未清项的
//       陈旧命中回应）。
//   I-6（A-230）段属性随项缓存（fill 侧按页基址查一次）；GAP-A 的段 x 位命中拍
//       取项内缓存（bare 取 live PMA）。
//
// @spec-ref spec/design/microarch/memory.md §12（uTLB 32 项全相联、权限合成、Svnapot/PBMT）
// @spec-ref spec/design/microarch/memory.md §13（PMA/PMP 合成）
// @spec-invariant 命中拍不检查 A/D（memory.md §12：A/D 只在走查时置位，清 A/D 必须配
//   `sfence.vma` 后重新走查）；不缓存 Bare/非支持模式的翻译。
// @spec-ref spec/design/microarch/interface.md §6（F2 预算：tag + TLB 同拍）
// @agent-caution 项格式见 `openpif_mmu_pkg::mmu_entry_t`；改动位序必须同时改
//   `rtl/mem/openpif_sram_itlb`（MMU_ITLB 行格式，81=1+1+2+2+1+4+28+16+27），禁止只改一侧。
module openpif_itlb
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_mmu_pkg::*;
(
    input  logic                    clk_i,
    input  logic                    rst_n_i,
    // ---- 前端 F2 查找 ------------------------------------------------------
    input  logic                    req_valid_i,
    input  logic [VA_W-1:0]         req_va_i,
    output logic                    req_ready_o,
    output logic                    resp_valid_o,
    output logic [PPN_W-1:0]        resp_ppn_o,
    output logic [2:0]              resp_perm_o,
    output logic [1:0]              resp_fault_o,
    output logic [5:0]              resp_attr_o,
    output logic [4:0]              resp_cause_o,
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
    // ---- 填充（来自 L2 TLB 命中或 PTW 走查完成）-----------------------------
    input  logic                    fill_valid_i,
    input  mmu_entry_t              fill_entry_i,
    // ---- 走查失败（PTW page/access fault，按原请求回应）---------------------
    input  logic                    fault_valid_i,
    input  logic [1:0]              fault_kind_i,
    input  logic [4:0]              fault_cause_i,
    // ---- 失效（sfence.vma / 写 satp）--------------------------------------
    // I-330/I-325 护栏 1：sysmap 段 CSR 重写 → 1 拍清全部 uTLB 项（mmu_top 打一拍；
    // attr 仅驻留 uTLB，L2 行无 sysmap 派生态）。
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

  localparam int ENTRIES = ITLB_ENTRIES;
  localparam int IDX_W   = $clog2(ITLB_ENTRIES);

  // ---- 存储体 + 控制态 -----------------------------------------------------
  logic [ENTRIES-1:0]  valid_q;
  mmu_entry_t [ENTRIES-1:0] ent;
  logic [IDX_W-1:0]    rr_q;

  logic                pend_q;
  logic [VA_W-1:0]     pend_va_q;
  logic                miss_sent_q;

  // ---- CAM -----------------------------------------------------------------
  // 命中拍结构与 DTLB 同构（TS-40 结构重做）：sel_va mux(1) → {9,9,5,4} 共享等值
  // 子树(2) → size/napot 四选一(2) → valid/ASID 与(1) → 低编号优先 one-hot(3+1)
  // → 字段与或选择(3)。旧实现的「32 深优先链 + 5 bit 索引 + 81 bit 32:1 阵列读」
  // 在本拍串行 11 级以上（flat 实测 F2 侧同源）。
  logic [VA_W-1:0]     sel_va;
  logic [MMU_VPN_W-1:0] cam_vpn;
  logic [ENTRIES-1:0]  cam_hit;
  logic [ENTRIES-1:0]  cam_pri;
  logic                cam_any;
  // 逐项**最终输出**（A-230 后续刀）：项内字段是寄存器、其余是端口/CSR 寄存器，
  // 所以 ppn/perm/attr/fault/cause 全部与 CAM 比较并行算好，命中腿只做 one-hot 或。
  // 这比「先选字段、再逐级后处理」少 2~4 级（flat 实测 io 最差 `itlb_resp_ppn_o`）。
  logic [ENTRIES-1:0][MMU_PPN_W-1:0] ent_ppn;
  logic [ENTRIES-1:0][2:0]           ent_perm_o;
  logic [ENTRIES-1:0][5:0]           ent_attr_o;
  logic [ENTRIES-1:0][1:0]           ent_fault_o;
  logic [ENTRIES-1:0][4:0]           ent_cause_o;
  logic [MMU_PPN_W-1:0] hit_ppn_sel;
  logic [2:0]           hit_perm_sel;
  logic [5:0]           hit_attr_sel;
  logic [1:0]           hit_fault_sel;
  logic [4:0]           hit_cause_sel;

  // 最低编号的命中项（与旧实现 `for i=ENTRIES-1..0: if hit cam_idx=i` 同义）。
  // 4 叉倍宽的 inclusive 前缀或（3 级）代替 32 深串行链。
  function automatic logic [ENTRIES-1:0] mmu_prio_low(input logic [ENTRIES-1:0] hit);
    logic [ENTRIES-1:0] p;
    p = hit | (hit << 1) | (hit << 2) | (hit << 3);   // |hit[i-3..i]
    p = p | (p << 4) | (p << 8) | (p << 12);          // |hit[i-15..i]
    p = p | (p << 16) | (p << 32);                    // |hit[i-63..i]
    mmu_prio_low = hit & ~(p << 1);
  endfunction

  assign sel_va  = pend_q ? pend_va_q : req_va_i;
  // CAM 键只取当拍请求端口（与 DTLB 同源，A-230）：在途（pend=1）期间 CAM 的
  // 一切消费者都是 don't-care（`use_hit` 要求 `!pend`；`accept_miss` 要求
  // `req_ready=!pend`），fill/fault 响应的 PA 低位由 `resp_va`（= sel_va）给，
  // 因此命中腿不吃 pend 选择器 —— 最差 io 路径只剩「端口 → 比较 → 字段」。
  assign cam_vpn = req_va_i[VA_W-1:12];

  always_comb begin
    logic c9_hi, c9_mid, c5_lo, c4_lo, c18, c27, c_napot, size_hit;
    cam_hit = '0;
    for (int i = 0; i < ENTRIES; i = i + 1) begin
      // 只比 care 位（与 `mmu_va_match` 的双侧屏蔽等价），四个共享子树 + 四选一。
      c9_hi  = (cam_vpn[MMU_VPN_W-1:18] == ent[i].vpn[MMU_VPN_W-1:18]);
      c9_mid = (cam_vpn[17:9]           == ent[i].vpn[17:9]);
      c5_lo  = (cam_vpn[8:4]            == ent[i].vpn[8:4]);
      c4_lo  = (cam_vpn[3:0]            == ent[i].vpn[3:0]);
      c18     = c9_hi & c9_mid;
      c27     = c9_hi & c9_mid & c5_lo & c4_lo;
      c_napot = c9_hi & c9_mid & c5_lo;
      size_hit = ent[i].napot ? c_napot
                              : (ent[i].size == 2'd0 ? c27
                               : ent[i].size == 2'd1 ? c18 : c9_hi);
      cam_hit[i] = valid_q[i] &&
                   (ent[i].is_global || (ent[i].asid == i_satp_asid)) &&
                   size_hit;
    end
    cam_any = |cam_hit;
    cam_pri = mmu_prio_low(cam_hit);
  end

  // ---- 逐项最终输出 + one-hot 选择 ------------------------------------------
  // 项内字段（ppn/perm/pbmt/pma/size/napot）都是阵列寄存器，`req_va_i`/`i_priv`/
  // `i_pmp_perm`/`i_mstatus_*` 是端口或 CSR 寄存器 ⇒ 这一块与 CAM 比较并行、
  // 且**先算出最终输出**（不再「选字段 → 逐级后处理」）。等价性：`cam_pri` 是
  // one-hot ⇒ 或 == 选；fill 腿在下面的表达式里用 `fill_entry_i`（寄存器）重算。
  always_comb begin
    for (int i = 0; i < ENTRIES; i = i + 1) begin
      logic      pte_ok;
      logic [1:0] f;
      pma_attr_t pe;
      pe     = mmu_pma6_unpack(ent[i].pma);
      pte_ok = mmu_pte_ok(ent[i].perm, MMU_ACC_FETCH, i_priv,
                          i_mstatus_sum, i_mstatus_mxr);
      // 与原式的逐位等价：原 = perm_fault（!pte_ok⇒PAGE，!pmp⇒ACCESS，否则 OK）
      //              ＋「GAP-A：OK 且段 x=0 ⇒ ACCESS」
      // ⇒ !pte_ok ⇒ PAGE；否则 (pmp && x) ? OK : ACCESS。
      f = !pte_ok ? MMU_PAGE
        : ((i_pmp_perm[2] && ent[i].pma[5]) ? MMU_OK : MMU_ACCESS);
      ent_ppn[i]     = mmu_ppn(ent[i], req_va_i);
      ent_perm_o[i]  = mmu_perm_out(ent[i].perm, i_priv, i_pmp_perm);
      ent_attr_o[i]  = mmu_attr_out(pe, ent[i].pbmt);
      ent_fault_o[i] = f;
      ent_cause_o[i] = mmu_cause(MMU_ACC_FETCH, f);
    end
  end

  always_comb begin
    hit_ppn_sel   = '0;
    hit_perm_sel  = '0;
    hit_attr_sel  = '0;
    hit_fault_sel = '0;
    hit_cause_sel = '0;
    for (int i = 0; i < ENTRIES; i = i + 1) begin
      hit_ppn_sel   |= cam_pri[i] ? ent_ppn[i]     : '0;
      hit_perm_sel  |= cam_pri[i] ? ent_perm_o[i]  : '0;
      hit_attr_sel  |= cam_pri[i] ? ent_attr_o[i]  : '0;
      hit_fault_sel |= cam_pri[i] ? ent_fault_o[i] : '0;
      hit_cause_sel |= cam_pri[i] ? ent_cause_o[i] : '0;
    end
  end

  // ---- 模式 ---------------------------------------------------------------
  // 取指翻译只在 satp 使能**且**当前特权级非 M 时生效（priv spec §3.1.6.4：
  // M 态取指一律不翻译，satp 对 M 态无效）。漏判会让 M 态执行期间一写 satp
  // 就把取指推进 page walk（m2_mtval/m3_mprv 实测：代码页根本没建映射，M 态
  // 取指本该直通物理地址，却走进查并挂住）。
  logic translate_en;
  assign translate_en = (i_priv != MMU_PRIV_M) &&
                        ((i_satp_mode == MMU_MODE_SV39) ||
                         (MMU_SV48 && (i_satp_mode == MMU_MODE_SV48)));

  logic hit_ok;
  assign hit_ok = translate_en ? cam_any : 1'b1;

  // ---- 响应合成（命中腿 = 上面 one-hot 选的最终输出；fill/fault/bare 腿 = 寄存器）----
  logic        use_fill;
  logic        use_fault;
  logic        use_hit;
  logic [VA_W-1:0] resp_va;
  logic [PPN_W-1:0] resp_ppn;
  logic [1:0]      resp_fault;
  logic [PA_W-1:0] bare_pa_w;  // bare 直通 PA（func→wire）
  /* verilator lint_off UNUSEDSIGNAL */
  logic            unused_bare_lo;
  assign unused_bare_lo = ^bare_pa_w[PA_W-13:0];   // [11:0] 不进 PMA/PMA 消费面
  /* verilator lint_on UNUSEDSIGNAL */
  logic [PA_W-13:0] pma_in;    // PMA 实例输入（bare 直通；translate 腿不消费）
  pma_attr_t       pma_out;
  logic [5:0]      resp_attr;
  // fill 腿（全部寄存器输入 → 与 VA 无关，短锥）
  logic [1:0]      fill_fault;
  logic [4:0]      fill_cause;

  assign use_fill  = pend_q && fill_valid_i;
  assign use_fault = pend_q && fault_valid_i;
  assign use_hit   = !pend_q && !i_stall_i && req_valid_i &&
                     (translate_en ? cam_any : 1'b1);
  assign resp_va   = sel_va;

  // fill 腿：全部寄存器输入（fill_entry_i + PMP），与 VA 无关。
  assign fill_fault = !mmu_pte_ok(fill_entry_i.perm, MMU_ACC_FETCH, i_priv,
                                  i_mstatus_sum, i_mstatus_mxr) ? MMU_PAGE
                    : ((i_pmp_perm[2] && fill_entry_i.pma[5]) ? MMU_OK : MMU_ACCESS);
  assign fill_cause = mmu_cause(MMU_ACC_FETCH, fill_fault);

  assign resp_ppn = translate_en
                    ? (use_fill ? mmu_ppn(fill_entry_i, resp_va) : hit_ppn_sel)
                    : {{(PPN_W-(VA_W-12)){1'b0}}, resp_va[VA_W-1:12]};

  // ---- PMA（只服务 bare 腿）-------------------------------------------------
  // A-230：translate 腿的段属性随项缓存（逐项预算），命中拍无 PMA 锥。取指侧
  // GAP-A 的 live x 只在 bare 模式需要，实例输入 = `req_va_i` 直通（不经 CAM）。
  assign bare_pa_w = mmu_bare_pa(req_va_i);
  assign pma_in    = bare_pa_w[PA_W-1:12];

  openpif_mmu_pma u_pma (
      .pa_hi_i(pma_in),
      .base_i (i_sysmap_base),
      .mask_i (i_sysmap_mask),
      .attr_i (i_sysmap_attr),
      .attr_o (pma_out)
  );

  always_comb begin
    if (use_fault) begin
      resp_fault = fault_kind_i;
    end else if (!translate_en) begin
      // Bare：无 PTE 权限语义，只保留 PMP **和 PMA 的取指可执行位**（手册 §6.1：
      // 「从 Device/IO 段取指属非法访问」）。
      resp_fault = (i_pmp_perm[2] && pma_out.x) ? MMU_OK : MMU_ACCESS;
    end else begin
      resp_fault = use_fill ? fill_fault : hit_fault_sel;
    end
  end

  // attr：translate 腿用项内缓存段属性 ⊕ pbmt 覆盖（逐项预算）；bare 腿用 live PMA。
  assign resp_attr = translate_en
                     ? (use_fill ? mmu_attr_out(mmu_pma6_unpack(fill_entry_i.pma),
                                                fill_entry_i.pbmt)
                                 : hit_attr_sel)
                     : mmu_attr_out(pma_out, MMU_PBMT_PMA);

  // ---- 输出 ---------------------------------------------------------------
  assign req_ready_o   = !pend_q && !i_stall_i;
  assign resp_valid_o  = use_fill | use_fault | use_hit;
  assign resp_ppn_o    = resp_ppn;
  assign resp_perm_o   = translate_en
                         ? (use_fill ? mmu_perm_out(fill_entry_i.perm, i_priv, i_pmp_perm)
                                     : hit_perm_sel)
                         : i_pmp_perm;
  assign resp_fault_o  = resp_fault;
  assign resp_attr_o   = resp_attr;
  assign resp_cause_o  = use_fault ? fault_cause_i
                      : (translate_en ? (use_fill ? fill_cause : hit_cause_sel)
                                      : mmu_cause(MMU_ACC_FETCH, resp_fault));

  assign miss_valid_o  = pend_q && !miss_sent_q;
  assign miss_va_o     = pend_va_q;
  assign busy_o        = pend_q;

  logic accept_miss;
  assign accept_miss = req_valid_i && req_ready_o && !hit_ok;
  assign evt_miss_o  = accept_miss;

  // ---- 失效匹配 -----------------------------------------------------------
  // 比较结构与查找同构（{9,9,5,4} 四个共享等值子树 + size/napot 四选一），
  // 不用 `mmu_va_match` 的「现场算双侧屏蔽字再比 27 bit」：后者在失效锥上多
  // 2 级（mask 生成），而失效键来自 `u_inval/out_va_q`（扇出 80 项的弱驱动 flop，
  // clk-Q 就占 0.107）——flat 0.4 ns 实测它是**唯一超 0.33 的 reg2reg**
  // （0.3378 `out_va_q[12] → u_itlb/valid_q[7]`）。四子树后该锥 −2~3 级。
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
      // 与旧 `mmu_va_match` 逐位等价：(vpn&mask)==(evpn&mask) 的 care 位分解。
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
  // 项阵列：`rtl/mem` 生成的 32×81 flop 阵列（全项组合直通 tap + 单写口，RDLAT=0）。
  openpif_sram_itlb u_ent (
      .clk_i     (clk_i),
      .all_o     (ent),
      .wr_en_i   (fill_valid_i),
      .wr_addr_i (rr_q),
      .wr_data_i (fill_entry_i)
  );

  // ---- 时序 ---------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      valid_q     <= '0;
      rr_q        <= '0;
      pend_q      <= 1'b0;
      pend_va_q   <= '0;
      miss_sent_q <= 1'b0;
    end else begin
      if (fill_valid_i) begin
        valid_q[rr_q] <= 1'b1;
        rr_q          <= rr_q + 1'b1;
      end
      if (use_fill || use_fault) begin
        pend_q        <= 1'b0;
        miss_sent_q   <= 1'b0;
      end
      if (accept_miss) begin
        pend_q    <= 1'b1;
      end
      // 在途 VA 只在「无在途」时锁存（与原「受理拍锁存」逐拍等价；pend_q 期间
      // 不再写，且 pend_va_q 只在 pend_q=1 时被消费）⇒ 把 accept_miss（含 CAM 锥）
      // 从使能上摘掉（同 DTLB 的 reg2reg 刀）。
      if (!pend_q) begin
        pend_va_q <= req_va_i;
      end
      if (miss_valid_o && miss_ready_i) begin
        miss_sent_q <= 1'b1;
      end
      // 失效优先级最高（同一拍既有填充又有失效时以失效为准）。
      if (inval_valid_i || i_sysmap_flush_i) begin
        for (int i = 0; i < ENTRIES; i = i + 1) begin
          if ((inval_valid_i && inval_hit[i]) || i_sysmap_flush_i)
            valid_q[i] <= 1'b0;
        end
      end
    end
  end


`ifndef SYNTHESIS
  bit qydbg_itlb;
  int qycyc_itlb;
  initial qydbg_itlb = $test$plusargs("qy_debug");
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      qycyc_itlb <= 0;
    end else begin
      qycyc_itlb <= qycyc_itlb + 1;
      if (qydbg_itlb && ((qycyc_itlb % 200) == 0))
        $display("[QYITLB %0d] rqv=%b rdy=%b rspv=%b pend=%b hitok=%b trans=%b mode=%0d perm=%h fault=%h",
                 qycyc_itlb, req_valid_i, req_ready_o, resp_valid_o, pend_q, hit_ok, translate_en, i_satp_mode, i_pmp_perm, resp_fault_o);
    end
  end
`endif
endmodule
