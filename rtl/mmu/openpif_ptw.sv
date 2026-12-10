// openpif_ptw.sv — Sv39 硬件页表走查器（3 级，4 KB / 2 MB / 1 GB，A/D 硬件置位）
//
// 职责
//   1) 从 satp.PPN 起逐级读 PTE：`pte_addr = ppn<<12 | vpn[level]<<3`，命中叶子
//      后合成 `mmu_entry_t`（PPN/权限/U/global/PBMT/Svnapot/size）返回给顶层填充
//      L2 TLB 与 uTLB（memory.md §12）；
//   2) 合法性：V=0、`R=0&W=1`（保留编码）、PTE 保留位、PPN 超 PA 宽度、超级页
//      未对齐（2 MB 页 `ppn[8:0]`、1 GB 页 `ppn[17:0]`）、非标准 Svnapot 编码、
//      PBMT=3（PBMTE=1 时）、PBMT!=0 但 PBMTE=0（Svpbmt 未实现，bits 62-61 保留）
//      均判 page fault；PTE 访存错误判 access fault
//      （cause 按访问类型映射为 1/5/7）；非叶子 PTE 上出现 U 位或 PBMT!=0
//      （非叶子保留位）、或走到 level 0 仍非叶子同样判 page fault；
//   3) A/D 硬件置位（`menvcfg.ADUE=1`）：叶子 PTE 的 `A=0`（任意访问）或 `D=0`
//      （写/AMO/SC）时先按 `AMO.OR` 原子置位（单原子操作避免丢位），成功后才返回
//      翻译；`ADUE=0` 时直接判 page fault（memory.md §12）；
//   4) 写缓冲：A/D 更新经 1 项写缓冲 `ad_pa_q/ad_mask_q` 串行化——走查器在 AMO
//      应答前不产生翻译结果，后级不会在 A/D 落盘前使用该页（原子读改写次序）。
//
// 时钟 / 复位
//   单时钟 `clk_i`；`rst_n_i` 异步置位、同步释放。FSM/PTE/更新寄存器全 flop。
//
// 关键不变量
//   I-1 同一时刻最多 1 笔 PTE 访存（读或 AMO）在途；`mem_req_valid_o` 只在
//       `*_REQ` 状态拉高，握手后进入等待态。
//   I-2 `done_*` 用 valid/ready 保持（L2 TLB 可能正被失效扫描占用）；`fault_*`
//       为单拍脉冲（顶层无背压）。
//   I-3 翻译结果只在 A/D 原子操作应答成功后才给出；失败按原请求类型报 5/7/1。
//   I-4 Bare/不支持模式：直接给出恒等项（PA=VA）+ 全权限，用于顶层误发请求时自保。
//
// @spec-ref spec/design/microarch/memory.md §12（PTW 单级延迟、A/D 硬件置位、Svnapot/PBMT）
// @spec-ref spec/design/microarch/memory.md §13（PTE 走查期 PMP 失败的 cause 口径）
// @spec-ref spec/design/microarch/interface.md §6（E1 发 + E2 tag + M1 data + 2 拍 FSM）
// @spec-invariant 不做页表预取/多级并行发起（单笔在途，容量由 L2 TLB 分摊）；
//   Svnapot 只支持 64 KB（其它编码判 page fault）；PBMT 仅在 menvcfg.PBMTE=1 生效。
// @agent-caution PTE 读/AMO 走 L1D 请求通路（`ptw_req_amo_o`），因此同一拍不能与
//   LSU 的 L1D 端口冲突；端口仲裁在 `openpif_mmu_top` 与 LSU 集成处完成。
module openpif_ptw
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_mmu_pkg::*;
(
    input  logic                    clk_i,
    input  logic                    rst_n_i,
    // ---- 走查请求（来自顶层引擎）-------------------------------------------
    input  logic                    req_valid_i,
    output logic                    req_ready_o,
    input  logic [VA_W-1:0]         req_va_i,
    input  logic [1:0]              req_acc_i,
    // ---- satp / menvcfg -----------------------------------------------------
    input  logic [3:0]              i_satp_mode,
    input  logic [15:0]             i_satp_asid,
    input  logic [MMU_PPN_W-1:0]    i_satp_ppn,
    input  logic                    i_menvcfg_adue,
    input  logic                    i_menvcfg_pbmte,
    // ---- 完成（填充 L2 TLB / uTLB）-----------------------------------------
    output logic                    done_valid_o,
    input  logic                    done_ready_i,
    output mmu_entry_t              done_entry_o,
    // ---- 走查失败 -----------------------------------------------------------
    output logic                    fault_valid_o,
    output logic [1:0]              fault_kind_o,
    output logic [4:0]              fault_cause_o,
    // ---- PTE 访存口（L1D 请求 / AMO 通路）----------------------------------
    output logic                    mem_req_valid_o,
    input  logic                    mem_req_ready_i,
    output logic [PA_W-1:0]         mem_req_pa_o,
    output logic                    mem_req_amo_o,
    output logic [63:0]             mem_req_wdata_o,
    input  logic                    mem_rsp_valid_i,
    input  logic [63:0]             mem_rsp_data_i,
    input  logic                    mem_rsp_err_i,
    // ---- 状态 ---------------------------------------------------------------
    output logic                    busy_o
);

  typedef enum logic [2:0] {
    ST_IDLE     = 3'd0,
    ST_PTE_REQ  = 3'd1,
    ST_PTE_WAIT = 3'd2,
    ST_AD_REQ   = 3'd3,
    ST_AD_WAIT  = 3'd4,
    ST_DONE     = 3'd5
  } ptw_state_e;

  ptw_state_e              st_q;
  logic [VA_W-1:0]         va_q;
  logic [1:0]              acc_q;
  logic [1:0]              level_q;
  logic [PA_W-1:0]         pte_addr_q;
  logic [63:0]             pte_q;
  logic [PA_W-1:0]         ad_pa_q;
  logic [63:0]             ad_mask_q;
  mmu_entry_t              done_entry_q;

  // ---- 模式 ---------------------------------------------------------------
  logic translate;
  assign translate = (i_satp_mode == MMU_MODE_SV39) ||
                     (MMU_SV48 && (i_satp_mode == MMU_MODE_SV48));

  // ---- 地址/掩码辅助 ------------------------------------------------------
  function automatic logic [8:0] lev_vpn(input logic [VA_W-1:0] va,
                                          input logic [1:0]     lev);
    logic [5:0] low;
    // 9*lev + 12（12/21/30/39），全部用定宽拼接避免宽度扩展告警。
    low = 6'd12 + {1'b0, lev, 3'b000} + {4'b0, lev};
    lev_vpn = va[low +: 9];
  endfunction

  function automatic logic [PA_W-1:0] pte_addr(input logic [MMU_PPN_W-1:0] ppn,
                                                input logic [8:0]         vpn_lev);
    pte_addr = {ppn, 12'b0} + {{(PA_W-12){1'b0}}, vpn_lev, 3'b000};
  endfunction

  function automatic logic [MMU_PPN_W-1:0] superpage_mask(input logic [1:0] lev);
    unique case (lev)
      2'd0:    superpage_mask = '0;
      2'd1:    superpage_mask = {{(MMU_PPN_W-9){1'b0}}, 9'h1FF};     // 2 MB
      2'd2:    superpage_mask = {{(MMU_PPN_W-18){1'b0}}, 18'h3FFFF};  // 1 GB
      default: superpage_mask = (MMU_PPN_W > 28)
                                ? {{(MMU_PPN_W-27){1'b0}}, 27'h7FFFFFF} : '0;
    endcase
  endfunction

  // lint 分类（guideline §9）：build_* 只消费 PTE/VA 的部分字段，未读取的位不是
  // 缺陷（工具把字段选择报成未用位），局部豁免且不影响功能。
  /* verilator lint_off UNUSEDSIGNAL */
  // `svade_no_d`：Svade（`menvcfg.ADUE=0`）且该 PTE 的 **D=0** 时为真 —— 此时把
  //   缓存项里的 **W 清掉**：DTLB 命中腿不存 A/D 字段（`dtlb.sv` 的 I-3），
  //   若照搬 W=1，后续对同一 VA 的 store 会命中并通过；清 W 后命中腿按
  //   `mmu_pte_ok` 判 store ⇒ `MMU_PAGE` ⇒ **cause 15**（tval = VA），与冷走查
  //   路径同口径（spec: Svade 与是否命中 TLB 无关）。load 只读 R，不受影响。
  //   硬件置 A/D 的路径（ADUE=1）传 0：那时 D 已由硬件写入内存。
  function automatic mmu_entry_t build_entry(input logic [63:0]      p,
                                             input logic [VA_W-1:0]  va,
                                             input logic [15:0]      asid,
                                             input logic [1:0]       lev,
                                             input logic             pbmte,
                                             input logic             svade_no_d);
    mmu_entry_t e;
    e.pma   = '0;   // A-230：段属性由 mmu_top 的 fill 侧 PMA 查表覆盖
    // A-220：`N` 只在 `PTE[62:60]==0` 时成立；XT 遗留 MT 编码（`_PAGE_IO_CUST`
    //   的 bit63 等）不参与 NAPOT，否则 64 KB 连续区语义会把相邻 4 KB 页拼错 PA。
    e.napot  = MMU_SVNAPOT && p[63] && (p[62:60] == 3'b000);
    e.is_global = p[5];
    e.size   = lev;
    e.pbmt   = pbmte ? p[62:61] : 2'b00;
    e.perm   = {p[4], p[3], p[2], p[1]};      // {U,X,W,R}
    if (svade_no_d) e.perm[1] = 1'b0;         // D=0（Svade）⇒ 缓存项 W 清零
    e.ppn    = p[10+:MMU_PPN_W];
    e.asid   = asid;
    e.vpn    = va[VA_W-1:12];
    build_entry = e;
  endfunction

  function automatic mmu_entry_t build_bare(input logic [VA_W-1:0] va,
                                            input logic [15:0]     asid);
    mmu_entry_t e;
    e.pma   = '0;   // A-230：bare 模式无属性语义；mmu_top fill 侧覆盖
    e.napot  = 1'b0;
    e.is_global = 1'b1;
    e.size   = 2'd0;
    e.pbmt   = 2'b00;
    e.perm   = 4'b1111;
    e.ppn    = MMU_PPN_W'(va[VA_W-1:12]);
    e.asid   = asid;
    e.vpn    = va[VA_W-1:12];
    build_bare = e;
  endfunction

  /* verilator lint_on UNUSEDSIGNAL */

  // ---- 请求接受 -----------------------------------------------------------
  assign req_ready_o = (st_q == ST_IDLE);

  logic [8:0]       start_vpn;
  assign start_vpn = lev_vpn(req_va_i, MMU_LEVELS[1:0] - 2'd1);

  // ---- 返回 PTE 的组合分类（只用本拍返回的数据）---------------------------
  logic [63:0]             r;
  logic                    r_v, r_r, r_w, r_x;
  logic                    r_leaf;
  logic                    r_reserved_err;
  logic                    r_xt_mt;
  logic                    r_pbmt_rsv;
  logic                    r_nonleaf_u, r_nonleaf_ad, r_nonleaf_n;
  logic                    r_misaligned;
  logic                    r_napot_err;
  logic                    r_page_fault;
  logic                    r_need_a, r_need_d, r_need_ad;
  logic                    r_is_write;
  logic [63:0]             r_ad_mask;
  logic [MMU_PPN_W-1:0]    r_ppn;

  assign r         = mem_rsp_data_i;
  assign r_v       = r[0];
  assign r_r       = r[1];
  assign r_w       = r[2];
  assign r_x       = r[3];
  assign r_leaf    = r_r | r_x;
  assign r_ppn     = r[MMU_PPN_W+9:10];
  assign r_is_write = (acc_q == MMU_ACC_STORE) || (acc_q == MMU_ACC_AMO);

  // ---- 保留位口径（两套判据**合并**，逐项独立便于取证/门控；I-260）----------
  // A-220 / A-216：厂商 A 遗留内存类型编码把 bit63/60 当 MT 位，与 Svnapot 的
  //   `N`(bit63)/保留位(bit60) **同位**。`_PAGE_IO_CUST=(1<<63)|(1<<60)`、
  //   `_PAGE_NOCACHE_CUST=(1<<61)|(1<<60)`、`_PAGE_PMA_CUST=(1<<62)|(1<<61)|(1<<60)`
  //   三者都带 bit60 ⇒ 判别式取 `r[60] & (r[63]|r[62]|r[61])`：XT 编码时 bit63/60
  //   按遗留位忽略；而 `PBMT=3`（bits62:61，**无** bit60）仍按保留编码报 fault，
  //   `m3_cov` C7 依赖这一点。
  assign r_xt_mt        = r[60] & (r[63] | r[62] | r[61]);
  assign r_reserved_err = (r[59:54] != 6'd0) || (r[60] & ~r_xt_mt) ||
                          (r[53:MMU_PPN_W+10] != '0);
  // `PBMT`（bits 62-61），独立一项（`r_pbmt_rsv`），**叶子/非叶分开**：
  //   · **非叶**：PBMT 描述的是叶子页的内存类型，非叶表项上该字段无意义 ⇒ 非零即
  //     保留编码 ⇒ page fault（PBMTE 无关；privileged spec §4.3.2 第 2 步）。
  //     ACT `Sv_sv39_nleaf_pte_reserved_S` test8/9/18/19（非叶 bit61/62）依赖。
  //   · **叶子**：`PBMTE=0` 时 `PBMT` 是保留字段（Priv spec Svpbmt："when PBMTE=0,
  //     PBMT is a reserved field"）⇒ 非零即保留编码 ⇒ page fault（X-01；cause 按
  //     访问类型 12/13/15）。`PBMTE=1` 时 PBMT=1/2 是合法内存类型，只有 `PBMT=3`
  //     （保留编码）⇒ page fault（A-59 / `m3_cov` C7）。
  //   · XT 遗留 MT 编码（bit60 同现，`_PAGE_NOCACHE_CUST` / `_PAGE_IO_CUST` /
  //     `_PAGE_PMA_CUST`）由 `r_xt_mt` 全豁免 —— A-216 的 boot 语义；否则
  //     `_PAGE_NOCACHE_CUST` 的 bit61 会被上面的叶子判据误杀。
  assign r_pbmt_rsv     = !r_xt_mt &&
                          ((!r_leaf && r[62:61] != 2'b00) ||
                           (r_leaf && !i_menvcfg_pbmte && (r[62] | r[61])) ||
                           (i_menvcfg_pbmte && r[62:61] == 2'b11));
  // 非叶三项**各自成项**（不要合并成一条，便于逐项门控与 ACT 取证）：
  //   · `U`：由 `MMU_NONLEAF_U_FAULT` 恒判（交付态 1，I-554）—— ACT
  //     `Sv_sv39_nleaf_pte_reserved_U` 与 `m6_mmu_nonleaf_ad2` T4/T5 都要求
  //     非叶 U=1 报 page fault；官方语料的中间级是 `0xc1`(U=0)，不受影响。
  //     注：`m3_smode_fetch` 的 root 是 `0xd1`(V|A|D|U) ⇒ 该用例走的是
  //     **根表项**（level=MMU_LEVELS-1 的第一个 PTE 由 walker 在 ST_PTE_WAIT 判
  //     `r_leaf`；非叶判定同样适用），实测它仍 PASS（见 I-554 证据表）。
  //   · `A/D`：由 `MMU_NONLEAF_AD_FAULT` 判（交付态 1）—— 特权规范把非叶 A/D
  //     列为保留位；vendor_tb 19/19 PASS 依赖厂商语料的非叶 PTE 补丁
  //     `verification/tb/vendor/patches/nonleaf-pte-ad.patch`（非叶 0xc1 → 0x1）。
  //   · `N`(bit63)：非叶 PTE 只有叶子才允许 NAPOT 编码，非叶 N=1 是保留编码 ⇒
  //     page fault（ACT `Sv_sv39_nleaf_pte_reserved_{S,U}` test10/20）。XT 遗留
  //     MT 编码（bit63|60 等）由 `r_xt_mt` 豁免。
  assign r_nonleaf_u    = !r_leaf && r[4] && MMU_NONLEAF_U_FAULT;
  assign r_nonleaf_ad   = !r_leaf && (r[6] | r[7]) && MMU_NONLEAF_AD_FAULT;
  assign r_nonleaf_n    = !r_leaf && r[63] && !r_xt_mt;
  assign r_misaligned   = r_leaf && ((r_ppn & superpage_mask(level_q)) != '0);
  // Svnapot：`MMU_SVNAPOT=0`（签核契约未声明该扩展）时叶子 PTE.N 一律按保留位报
  // page fault；置 1 时只接受标准的 64 KiB 编码（level 0 且 ppn[3:0]=1000）。
  // A-220：`N` 只在 `PTE[62:60]==0` 时成立（XT 遗留 MT 编码位非零 ⇒ bit63 是
  //   遗留内存类型位，不参与 NAPOT 判定）；`m3_pte_visibility` S12 依赖这一点。
  assign r_napot_err    = r_leaf && r[63] && (r[62:60] == 3'b000) &&
                          !(MMU_SVNAPOT && (level_q == 2'd0) &&
                            (r[13:10] == 4'b1000));
  assign r_page_fault   = !r_v || (!r_r && r_w) || r_reserved_err || r_pbmt_rsv ||
                          r_misaligned || r_napot_err ||
                          r_nonleaf_u || r_nonleaf_ad || r_nonleaf_n;
  assign r_need_a       = r_leaf && !r[6];
  assign r_need_d       = r_leaf && !r[7] && r_is_write;
  assign r_need_ad      = r_need_a || r_need_d;
  // 非叶子项走到最后一级：无处可指，按 page fault 处理（不能静默返回 IDLE）。
  logic                    r_dead_end;
  assign r_dead_end     = !r_leaf && (level_q == 2'd0);
  always_comb begin
    r_ad_mask    = '0;
    r_ad_mask[6] = r_need_a;
    r_ad_mask[7] = r_need_d;
  end

  // 走查失败：PTE 读错误 / 非法 PTE / ADUE=0 且需要置位；以及 AMO 应答错误。
  logic pte_fault_now;
  logic ad_fault_now;
  assign pte_fault_now = (st_q == ST_PTE_WAIT) && mem_rsp_valid_i &&
                         (mem_rsp_err_i || r_page_fault || r_dead_end ||
                          (r_need_ad && !i_menvcfg_adue));
  assign ad_fault_now  = (st_q == ST_AD_WAIT) && mem_rsp_valid_i && mem_rsp_err_i;

  // ---- PTE 访存口 ---------------------------------------------------------
  assign mem_req_valid_o = (st_q == ST_PTE_REQ) || (st_q == ST_AD_REQ);
  assign mem_req_amo_o   = (st_q == ST_AD_REQ);
  assign mem_req_pa_o    = (st_q == ST_AD_REQ) ? ad_pa_q : pte_addr_q;
  assign mem_req_wdata_o = ad_mask_q;

  // ---- 完成/失败 ----------------------------------------------------------
  assign done_valid_o   = (st_q == ST_DONE);
  assign done_entry_o   = done_entry_q;
  assign fault_valid_o  = pte_fault_now || ad_fault_now;
  assign fault_kind_o   = (ad_fault_now || (pte_fault_now && mem_rsp_err_i))
                          ? MMU_ACCESS : MMU_PAGE;
  assign fault_cause_o  = mmu_cause(mmu_acc_e'(acc_q), fault_kind_o);
  assign busy_o         = (st_q != ST_IDLE);

  // ---- 时序 ---------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      st_q         <= ST_IDLE;
      va_q         <= '0;
      acc_q        <= '0;
      level_q      <= '0;
      pte_addr_q   <= '0;
      pte_q        <= '0;
      ad_pa_q      <= '0;
      ad_mask_q    <= '0;
      done_entry_q <= '0;
    end else begin
      unique case (st_q)
        ST_IDLE: begin
          if (req_valid_i && req_ready_o) begin
            va_q  <= req_va_i;
            acc_q <= req_acc_i;
            if (!translate) begin
              done_entry_q <= build_bare(req_va_i, i_satp_asid);
              st_q         <= ST_DONE;
            end else begin
              level_q    <= MMU_LEVELS[1:0] - 2'd1;
              pte_addr_q <= pte_addr(i_satp_ppn, start_vpn);
              st_q       <= ST_PTE_REQ;
            end
          end
        end
        ST_PTE_REQ: begin
          if (mem_req_ready_i) st_q <= ST_PTE_WAIT;
        end
        ST_PTE_WAIT: begin
          if (mem_rsp_valid_i) begin
            pte_q <= mem_rsp_data_i;
            if (mem_rsp_err_i || r_page_fault) begin
              st_q <= ST_IDLE;
            end else if (r_leaf) begin
              if (r_need_ad) begin
                if (!i_menvcfg_adue) begin
                  st_q <= ST_IDLE;
                end else begin
                  ad_pa_q   <= pte_addr_q;
                  ad_mask_q <= r_ad_mask;
                  st_q      <= ST_AD_REQ;
                end
              end else begin
                done_entry_q <= build_entry(r, va_q, i_satp_asid, level_q,
                                            i_menvcfg_pbmte,
                                            !i_menvcfg_adue && !r[7]);
                st_q         <= ST_DONE;
              end
            end else if (level_q == 2'd0) begin   // 非叶子走到最后一级
              st_q <= ST_IDLE;
            end else begin
              level_q    <= level_q - 1'b1;
              pte_addr_q <= pte_addr(r[10+:MMU_PPN_W], lev_vpn(va_q, level_q - 1'b1));
              st_q       <= ST_PTE_REQ;
            end
          end
        end
        ST_AD_REQ: begin
          if (mem_req_ready_i) st_q <= ST_AD_WAIT;
        end
        ST_AD_WAIT: begin
          if (mem_rsp_valid_i) begin
            if (mem_rsp_err_i) begin
              st_q <= ST_IDLE;
            end else begin
              done_entry_q <= build_entry(pte_q, va_q, i_satp_asid, level_q,
                                          i_menvcfg_pbmte, 1'b0);
              st_q         <= ST_DONE;
            end
          end
        end
        ST_DONE: begin
          if (done_ready_i) st_q <= ST_IDLE;
        end
        default: begin
          st_q <= ST_IDLE;
        end
      endcase
    end
  end

endmodule
