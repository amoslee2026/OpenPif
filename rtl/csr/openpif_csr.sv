// openpif_csr.sv — CSR 存储/译码/WARL 与计数器
//
// 职责
//   M/S/U 三模式 CSR 文件、WARL 规则、非法访问判决、mip/mie 合并与中断优先级仲裁。
//   计数器 mcycle/minstret/mhpmcounter3..10 的自增、抑制与溢出。
//
// 时钟 / 复位
//   单时钟 `clk`，异步置位、同步释放的低有效复位 `rst_n`，所有寄存器显式复位。
//
// 关键不变量
//   - CSR 写只在 W1 提交口生效；trap/xret 事件与提交同拍时 trap/xret 优先，
//     提交写被丢弃（system.md §11：CSR 写与 trap 同拍，trap 优先）。
//   - 非法访问不改变任何 CSR 状态；misa 写无效且不报异常。
//   - `mepc/sepc` bit0 恒 0；`mtvec/stvec.MODE` 只存 0/1（2/3 WARL 收敛到 0）。
//   - `satp`：MODE 只存 0/8（Sv39）或 0/9（Sv48 构建）；写入不支持的 MODE 时
//     整笔写无效果（priv 1.10 §4.1.11 p88），已存 MODE/ASID/PPN 全部保留。
//   - `medeleg` 可写位 = 异常 0..9、12、13、15；bit10/14（保留码）与 bit11
//     （M ecall）只读 0，bit3 按 system.md §5 固定不可委托。
//   - 实现集外地址（且无外部 claim）读写都非法（A-217）；PMP/PMU/ECC/触发器的
//     CSR 由 `i_ext_hit` 认领，本模块不存储。
//   - `mstatus`：UXL/SXL 只读 2、XS=0、VS=0（ENABLE_RVV=0）、SD=(FS==Dirty)。
//     本单**不改** FS 状态机口径：FS 仍由软件经掩码写、由 `i_fp_dirty` 置 Dirty
//     （该口在 core_top 取 **FPU 真实写回**，不是 dispatch 级 fs_dirty —— 后者
//     会让错误路径上被取消的 FP 项也置脏；无 FS=Off 的 FP 指令拦截，FD 状态机
//     属 FPU/core_top 侧后续接线）。
//   - 计数器自增与同拍 CSR 写冲突时写优先；`mcountinhibit` 逐位停止自增。
//   - mip 软件可写位仅 SSIP/STIP/SEIP；MSIP/MTIP/MEIP/MCIP 由硬件源驱动。
//
// @spec-ref spec/design/microarch/system.md §3/§4/§6
// @spec-ref spec/ip/csr.md §2.1–§2.4、§3.1–§3.4
// @spec-ref spec/ip/pmu.md §2、§3.1、§5、§6
// @spec-ref spec/ip/exceptions.md §1.2、§1.4、§3.2
// @spec-invariant `fflags(0x001)/frm(0x002)/fcsr(0x003)` 由**本模块**持有（I-143；
//   `fcsr` 是唯一权威存储，csr.md §3.4）：`fflags` = fcsr[4:0] 存上次 FP 操作的
//   异常累积标志，除软件写外还由 `i_fp_flags_we/i_fp_flags` **按位或累积**（FPU →
//   退役口，本模块只建口，接线属 core_top 的 I-143 patch）；`frm` = fcsr[7:5] 是
//   **纯存储**（不 WARL 收敛）：保留编码 5/6/7 也原样存住
//   （I-149 裁定，F §11.2）——「保留 frm」只在 `rm=DYN` 的指令上违法，判在
//   `openpif_fpu_top`（`rm_eff = (rm==DYN)?frm:rm` + `fp_rm_legal`，`illegal_o`
//   打 rob_tag）；存储面若掩成 0..4 会让这条语义永远不可达。
//   三者 U/S/M 均可访问（F 扩展 CSR 不是 M-only）。写任一者，另两者读回同源。
//   `fxcr`(0x800) 的 RM[26:24]/fflags[4:0] 是这三笔的映射视图（读视图 + 写穿），
//   FE(5) 是 |fflags 的派生只读位。`mstatus.FS` 位域见模块头。
// @spec-invariant HPM 11..31 架构存在（priv 1.12）但硬连 0：读 0/写忽略/不陷入；
//   `mcountinhibit[1]`(TM) 与 [31:11] 为只读 0（system.md §3 / 表 15.2）。
// @spec-invariant `menvcfg`(M) 与 `senvcfg`(S) 是两份独立存储；STCE/PBMTE/ADUE
//   仅 menvcfg 可写（senvcfg 无这三位）。`menvcfg.ADUE` 经 `o_menvcfg[61]`
//   送 MMU/PTW 作为硬件 A/D 置位使能（memory.md §A/D）。
// @spec-invariant 中断响应按目标特权模式判定：进 M 需 `cur != M || MIE`、
//   进 S 需 `cur == U || (cur == S && SIE)`；M 态不响应已委托中断。
// @spec-invariant `mstatus.MPRV` 只由 **xRET 在目标特权 != M 时**清 0；trap 入口
//   （含进 M，含 MPRV 生效期间）不改 MPRV。依据：Priv 1.12 §3.1.6.1 / Sail
//   `trap_handler_inner`（`spec/ip/exceptions.md` §3.4 U-E11、`I-226`）。
// @spec-invariant mxstatus.PM 是当前特权的只读派生，不存储；存储复位 0x0080_8000
//   在 M 态读回 0xC080_8000（system.md §3 口径）。
// @spec-invariant 厂商扩展 `mhcr/mcor/mccr2`（0x7C1–0x7C3，M-RW）与 `fxcr`
//   （0x800，U-RW）在实现集内，读写都不陷入。只做**寄存器面**：mhcr 存
//   IE/DE/WA/RS/BPE/BTB/IBPE/L0BTB（WB/WBR 固定 1、SCK 固定 0）；mcor 是
//   **操作位自清**：写 1 只在 `o_mcor_pulse` 上产生单拍脉冲、寄存器不留值
//   （读恒 0，写 0 无脉冲），符合图 19.30「写时置高、操作完成时清 0」。脉冲在
//   core_top 接到 BPU 的 BHT/BTB/IBP 清表（I-118）；CACHESEL/INV/CLR（L1D/L2
//   整表维护）仍无消费者，本核走 th.*cache.* 指令通道。
//   mccr2 存 A-210 的可写位（RFE 只读 1，ECCEN/TSETUP/DSETUP 只读 0）；
//   fxcr 自有存储只留 BP16(31)/QNANCH(23)/BF16(6)，RM[26:24] 与 fflags[4:0]/FE(5)
//   改为 fcsr 的映射视图（见上一条）——不再有两份 RM/fflags 存储。mcor 的
//   BHT/BTB/IBP 清表已由 core_top 接线；其余仍无副作用：不关 cache、不关 L2、不切 bf16。
// @spec-invariant 调试触发器组 `tselect/tdata1-3/tinfo/tcontrol`（0x7A0–0x7A3/
//   0x7A4/0x7A5）与 `mcontext(0x7A8)/scontext(0x5A8)`、Cache 访问组
//   `mcins/mcindex/mcdata0-1`（0x7D2–0x7D5）在实现集内。触发组 tselect/tdata*/
//   tcontrol/mcontext 为 M-only，scontext 为 S-RW，tinfo 为 M-RO（写 ⇒ cause 2）。
//   只做寄存器面：tselect 存 SELECT[4:0]、tdata1-3/tcontrol/mcins/mcindex 全宽存储
//   （图 OCR 不唯一，见 pkg 注释），scontext/mcontext 全宽存储，mcdata0/1 按手册
//   只读、读 0；tinfo 按手册字面值报 0x100 / 0x111000（tselect≥4 读 0）。
//   无触发器引擎、无 Cache 读引擎 ⇒ 不产生断点/触发/缓存操作副作用。
// @spec-invariant 调试模式 CSR 组 `dcsr(0x7B0)/dpc(0x7B1)/dscratch0(0x7B2)/
//   dscratch1(0x7B3)` 由内部例化的 `openpif_dbg_csr u_dbg_csr` 持有（phase 2 并入，
//   见 spec/design/mas_debug.md §7.5 A）：本模块把同一个 W1 提交口并联过去，并在
//   读值/写使能/合法性三处并入片的判决：
//     - 四笔**只在 Debug Mode 可访问**（Debug 0.13.2 §4.1）；非调试模式读写一律
//       ILL_PRIV（不静默读 0），且不改变任何状态；
//     - `u_dbg_hit` 的合法性判决**先于** `ILL_UNIMPL`（地址已进 `f_csr_exists`，
//       但特权/RO 判定由片自己做，不允许落进通用 M-only 分支）；
//     - `wr_en` 门控 `!u_dbg_hit`：四笔的写只由片生效，本模块的写 `unique case`
//       不会走到它们。
//   Debug Mode 下本模块不响应任何中断（`o_irq_valid=0`，`o_irq_code/to_s` 清零，
//   `o_irq_pending` 仍如实反映挂起位），对应 Debug 0.13.2 §4.1 与 spec/debug.md §5.2。
//   状态导出（`o_dpc/o_ebreak_en/o_dbg_*`）是 core_top halt/resume 通路的接口；
//   本单**不接线**，core_top 侧的最小改动集见 §7.5 B。

module openpif_csr
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;
(
    input  logic             clk,
    input  logic             rst_n,
    // W1 提交口
    input  logic             i_commit_valid,
    input  logic [11:0]      i_commit_addr,
    input  csr_op_e          i_commit_op,
    input  logic [63:0]      i_commit_wdata,
    input  logic             i_commit_rd_is_x0,
    input  logic [1:0]       i_prv,
    // hart 身份引脚（pad_core(x)_hartid）：mhartid(0xF14) 的只读镜像；
    // 写/非 M 访问仍按只读 CSR 判非法（f_csr_ro / f_csr_min_prv）。
    input  logic [HART_ID_W-1:0] i_hart_id,
    // 调试模式控制/事件（phase 2 由 core_top 的 halt FSM 驱动；接线见
    // spec/design/mas_debug.md §7.5 B）。i_mstatus 是只读视图，仅用于派生
    // 调试模式访存特权（dcsr.mprven & MPRV ⇒ MPP），不回写 mstatus。
    input  logic             i_dbg_mode,
    input  logic             i_dbg_entry,
    input  logic [3:0]       i_dbg_entry_cause,
    input  logic [VA_W-1:0]  i_dbg_entry_pc,
    input  logic [1:0]       i_dbg_entry_prv,
    input  logic [63:0]      i_mstatus,
    // 外部 claim（PMP / PMU / ECC / 触发器 / FPU）
    input  logic             i_ext_hit,
    input  logic [63:0]      i_ext_rdata,
    input  logic             i_ext_illegal,
    // trap / xret 事件
    input  logic             i_trap_valid,
    input  logic             i_trap_intr,
    input  logic             i_trap_to_s,
    input  logic [4:0]       i_trap_cause,
    input  logic [63:0]      i_trap_tval,
    // I-206：epc 通路是 64 位（非 canonical 取指目标要原样写 mepc/sepc）。
    input  logic [63:0]      i_trap_pc,
    input  logic             i_xret_valid,
    input  logic             i_xret_sret,
    // 中断源 / 计时 / 事件 / 计数
    input  logic [16:0]      i_irq_src,
    input  logic [63:0]      i_mtime,
    input  logic [63:0]      i_evt_pulse,
    input  logic             i_retire_valid,
    input  logic [2:0]       i_retire_num,
    input  logic [VA_W-1:0]  i_retire_pc,
    input  logic             i_pmu_stop,
    input  logic             i_fp_dirty,
    // 向量状态脏脉冲（S1/M4，fpu_vector.md §5.1 + rvv.md 附录 A-4）：vset 族执行
    //   或 VR 写回（core_top 接 `vec_set_dirty | 向量写脉冲`）⇒ mstatus.VS=Dirty(11)。
    //   与 i_fp_dirty 同款：脉冲在 commit 边界可见。ENABLE_RVV=0 时上游无脉冲、
    //   本模块的视图恒 Off(00)，逐位与 P1 行为相同。
    input  logic             i_vec_dirty,
    // FP 异常标志累积写口（I-143）：FPU 退役结果 → fcsr.fflags 按位或。
    // 本模块只建口与存储；core_top 的接线见 I-143 patch 草案。
    // 端口**不带默认值**（DC 的 SV parser 报 VER-721，见
    //   spec/design/rtl_coding_constraints.md）；core_top 已显式接 `fp_flags_we/fp_flags`，
    //   tb_csr 接自己的寄存器。
    input  logic             i_fp_flags_we,
    input  logic [4:0]       i_fp_flags,
    // 读口 / 判决
    output logic [63:0]      o_rdata,
    output logic             o_csr_hit,
    output logic             o_illegal,
    output csr_ill_e         o_ill_kind,
    // 调试状态导出（u_dbg_csr）：core_top 的 halt/resume/抽象访问通路消费；
    // 本单不接线（§7.5 B），dcsr 复位值使这些导出恒为"未进入调试"态。
    output logic [63:0]      o_dcsr,
    output logic [63:0]      o_dpc,
    output logic [63:0]      o_dscratch0,
    output logic [63:0]      o_dscratch1,
    output logic             o_ebreak_en,     // 当前 i_prv 下 ebreak 进调试？
    output logic [1:0]       o_dbg_prv,       // dcsr.prv（退出调试后的特权）
    output logic             o_dbg_step,      // dcsr.step
    output logic             o_dbg_stepie,    // dcsr.stepie
    output logic             o_dbg_stopcount, // dcsr.stopcount（→ i_pmu_stop）
    output logic             o_dbg_mprven,    // dcsr.mprven
    output logic [1:0]       o_dbg_mem_prv,   // 调试模式访存的有效特权
    // 状态输出
    output csr_state_t       o_state,
    output logic [63:0]      o_mstatus,
    output logic [63:0]      o_misa,
    output logic [63:0]      o_mtvec,
    output logic [63:0]      o_mepc,
    output logic [63:0]      o_mcause,
    output logic [63:0]      o_mtval,
    output logic [63:0]      o_medeleg,
    output logic [63:0]      o_mideleg,
    output logic [63:0]      o_mie,
    output logic [63:0]      o_mip,
    output logic [63:0]      o_mcounteren,
    output logic [63:0]      o_scounteren,
    output logic [63:0]      o_menvcfg,
    output logic [63:0]      o_satp,
    output logic [63:0]      o_mxstatus,
    output logic             o_mcper_sper,   // = MCPER(0x7D9).SPER(bit0)；A-169 门控用
    output logic [63:0]      o_mhint,
    output logic [63:0]      o_stvec,
    output logic [63:0]      o_sepc,
    output logic [63:0]      o_scause,
    output logic [63:0]      o_stval,
    output logic [63:0]      o_mcycle,
    output logic [63:0]      o_minstret,
    output logic [63:0]      o_mcountinhibit,
    // fcsr 家族视图（I-143）：o_fflags=fflags[4:0]、o_frm=frm[2:0]；
    // 供 ex_sys 的 i_fflags/i_frm（csrrs/csrrc 合并）与 fpu_top.frm_i（DYN 舍入）
    output logic [4:0]       o_fflags,
    output logic [2:0]       o_frm,
    // fxcr 的 BP16(bit31)：16 bit 浮点按 bfloat16 解释（I-109 切片 A / A-145）。
    // 只报存储位本身（不含 RM/fflags 映射），由 core_top 接到 fpu_top.fmt_bf16_i。
    output logic             o_fxcr_bp16,
    // mcor 操作位脉冲（写 1 → 单拍高；寄存器不自留，读恒 0）
    output logic [63:0]      o_mcor_pulse,
    // 中断仲裁
    output logic             o_irq_valid,
    output logic [4:0]       o_irq_code,
    output logic             o_irq_to_s,
    output logic             o_irq_pending,
    output logic             o_lcofi
);

  localparam logic [63:0] MSTATUS_FIXED = (64'd2 << MS_UXL_L) | (64'd2 << MS_SXL_L);
  localparam logic [31:0] COUNTEREN_WMASK = 32'h7 | (32'h0000_00FF << 3);
  // mcountinhibit：MCY(0)/MIR(2)/MHPM3..10(10:3)；bit1(TM) 与 [31:11] 读 0
  localparam logic [10:0] MCOUNTINHIBIT_WMASK = 11'h7FD;

  // ---- 存储 -------------------------------------------------------------
  logic [63:0] mstatus_q, mstatus_nxt;
  logic [16:0] medeleg_q, mideleg_q, mie_q, mip_sw_q;
  logic [63:0] mtvec_q, mcounteren_q, scounteren_q, menvcfg_q, senvcfg_q;
  logic [63:0] mscratch_q, mepc_q, mcause_q, mtval_q, satp_q;
  logic [63:0] mxstatus_q, mhint_q;
  logic [63:0] mhcr_q, mccr2_q, fxcr_q;
  logic [4:0]  fflags_q, fflags_nxt;
  logic [2:0]  frm_q, frm_nxt;
  logic [63:0] mcor_pulse_q;
  // 扩展存储面（@spec-ref spec/ip/csr.md:311 / :313）
  //   MCOR 是**操作位自清**（无存储面：写 1 只出单拍 `o_mcor_pulse`，读回恒 0）；
  //   其余为普通存储 + 掩码。
  logic [63:0] mbeaddr_q, mzoneid_q, mllcpid_q, mllwp_q, mcontext_q;
  logic        mcper_q;
  logic [63:0] tselect_q, tdata1_q, tdata2_q, tdata3_q, tcontrol_q;
  logic [63:0] scontext_q;   // 0x5A8（S 态 trigger context，全宽存储）
  logic [63:0] mcins_q, mcindex_q;
  logic [63:0] stvec_q, sscratch_q, sepc_q, scause_q, stval_q;
  logic [63:0] mcycle_q, minstret_q;
  logic [10:0] mcountinhibit_q;
  // PMU 控制面（spec/pmu.md §3.2–§3.7）：mcounterwen 是**自有存储**
  // （原先把 `i_mcounterwen` 端口硬连 0 ⇒ 0x7C9 未实现、访问落非法指令）。
  logic [31:0] mcounterwen_q;
  logic [63:0] mhpmcr_q, mhpmsr_q, mhpmer_q;
  // stimecmp（0x14D，SRW；pmu.md §3.6 / §15.3.8）：复位全 1；STCE=0 时访问
  // 非法；S/U 另受 mcounteren.TM 门控。**stip 的产生源仍是 CLINT/内存映射**
  // （官方 didt_wfi_novec 的 handler 走 `sw` 写 CLINT 的 stimecmp 再 `csrr sip`，
  // 见 rtl/exec/openpif_ex_sys.sv 的说明）⇒ 本模块只做寄存器面与访问判决，
  // 不把 `mtime >= stimecmp` 并进 mip，避免与外部 irq_src 的 STIP 双源。
  logic [63:0] stimecmp_q;
  logic [63:0] hpm_q [PMU_COUNTERS];
  // mhpmevent 全宽存储的位段（表 15.8）：[63]=OF（独立存储 hpm_of_q，写 mhpmevent
  // 即重布防/重禁止溢出上报）、[62:60]=MINH/SINH/UINH、[7:0]=事件号。
  logic [63:0] mhpmevent_q [PMU_COUNTERS];
  logic [PMU_COUNTERS-1:0] hpm_of_q;
  // cycle/instret 事件选择器（0x7E0/0x7E1，pmu.md §3.9）：OFINT 门控存储，
  // 事件号固定（软件写事件号无效）⇒ 单独存 INH/OF 字段即可。
  logic [63:0] mhpmevent0_q, mhpmevent2_q;
  // shint/shint2（0x5C6/0x5C7，csr.md U-4 位域未知）：全宽存储的寄存器面。
  logic [63:0] shint_q, shint2_q;
  logic        lcofi_sticky_q;

  // ---- 组合 -------------------------------------------------------------
  logic [63:0] mstatus_read, sstatus_view, mip_now, fxcr_view;
  logic [16:0] mip_comb;
  logic        wr_en, wr_is_write, illegal_c, tvm_hit_c;
  logic [63:0] wdata_eff, rdata_c;
  logic [1:0]  csr_min_prv_c;
  logic        ro_c, csr_exists_c;
  csr_ill_e    ill_kind_c;
  // 调试 CSR 片（u_dbg_csr）的判决与读值
  logic        u_dbg_hit, u_dbg_illegal;
  csr_ill_e    u_dbg_ill_kind;
  logic [63:0] u_dbg_rdata;
  logic        m_take_ok, s_take_ok;
  logic        mcycle_inc, minstret_inc;
  logic [PMU_COUNTERS-1:0] hpm_inc;
  logic [PMU_COUNTERS-1:0] hpm_ovf;
  logic        cyc_ovf, ins_ovf;
  logic        mcycle_wr, minstret_wr;
  logic        cyc_wr, ins_wr;
  logic [PMU_COUNTERS-1:0] hpm_wr;
  // PMU 门控（pmu.md §5）：TME/TS/PMD/INH 组合判决与 mhpmsr/mhpmer 区间比较
  // （区间里的退休 PC = core_top 送来的本组最后一条已提交项 PC，见 i_retire_pc）。
  logic [1:0]  pm_tme;
  logic        pm_trig_active;
  logic        pm_pmd_m, pm_pmd_s, pm_pmd_u;
  logic [63:0] pm_retire_pc;

  // ======================================================================
  // 地址属性
  // ======================================================================
  function automatic logic f_csr_exists(input logic [11:0] a);
    logic e;
    e = 1'b0;
    unique case (a)
      // fcsr 家族（I-143）：U/S/M 均可访问，读写都不陷入
      CSR_FFLAGS, CSR_FRM, CSR_FCSR,
      CSR_MSTATUS, CSR_MISA, CSR_MEDELEG, CSR_MIDELEG, CSR_MIE, CSR_MTVEC,
      CSR_MCOUNTEREN, CSR_MENVCFG, CSR_MSCRATCH, CSR_MEPC, CSR_MCAUSE,
      CSR_MTVAL, CSR_MIP, CSR_MCOUNTINHIBIT, CSR_MCYCLE, CSR_MINSTRET,
      CSR_MXSTATUS, CSR_MHINT, CSR_MSCRATCH2,
      CSR_MHCR, CSR_MCOR, CSR_MCCR2, CSR_FXCR,
      CSR_MRVBR,
      // 扩展存储面（@spec-ref spec/ip/csr.md:311；触发器上下文 0x7A8 见 :306 组）
      CSR_MCONTEXT, CSR_MBEADDR, CSR_MCPER, CSR_MZONEID,
      CSR_MLLCPID, CSR_MLLWP,
      // PMU 控制面（§15.3.3/§15.3.4/§15.3.9/§15.5）：mhpmcr/mhpmsr/mhpmer/
      // mcounterwen 为 M-RW，scountovf 为 S 级只读视图（按 mcounteren 逐位门控）
      CSR_MCOUNTERWEN, CSR_MHPMCR, CSR_MHPMSR, CSR_MHPMER, CSR_SCOUNTOVF,
      // cycle/instret 事件选择器（pmu.md §3.9，OFINT 门控）与 S 视图 PMU 族
      // （pmu.md §3.4–§3.5/§3.11；SCE 门控在合法判决段里做，不在这里）
      CSR_MHPMEVENT0, CSR_MHPMEVENT2,
      CSR_SHINT, CSR_SHINT2, CSR_SCOUNTINHIBIT, CSR_SHPMCR, CSR_SHPMSR,
      CSR_SHPMER,
      CSR_TSELECT, CSR_TDATA1, CSR_TDATA2, CSR_TDATA3, CSR_TINFO, CSR_TCONTROL,
      CSR_MCINS, CSR_MCINDEX, CSR_MCDATA0, CSR_MCDATA1,
      CSR_MVENDORID, CSR_MARCHID, CSR_MIMPID, CSR_MHARTID, CSR_MCONFIGPTR,
      CSR_MCPUID, CSR_MAPBADDR, CSR_MAPBADDR2, CSR_MHALTCAUSE,
      CSR_MDBGINFO, CSR_MPCFIFO, CSR_MDBGINFO2,
      CSR_SSTATUS, CSR_SIE, CSR_STVEC, CSR_SCOUNTEREN, CSR_SENVCFG,
      CSR_SSCRATCH, CSR_SEPC, CSR_SCAUSE, CSR_STVAL, CSR_SIP, CSR_SATP,
      CSR_SCONTEXT,
      CSR_STIMECMP,
      CSR_CYCLE, CSR_TIME, CSR_INSTRET, CSR_SCYCLE, CSR_SINSTRET: e = 1'b1;
      // 调试模式 CSR（0x7B0–0x7B3）：认领但**不进通用 M-only 判定**——合法性由
      // `u_dbg_csr` 按"是否 Debug Mode"独判（见 always_comb 的首个分支）
      CSR_DCSR, CSR_DPC, CSR_DSCRATCH0, CSR_DSCRATCH1: e = 1'b1;
      default: e = 1'b0;
    endcase
    // HPM：3..10 真实存储（PMU_COUNTERS=8）；11..31 架构存在但硬连 0
    // （priv 1.12 允许把 counter/selector 固定为 0），读 0、写忽略、不陷入
    if ((a >= CSR_MHPMCOUNTER3) && (a <= CSR_MHPMCOUNTER_ARCH_LAST)) e = 1'b1;
    if ((a >= CSR_MHPMEVENT3)   && (a <= CSR_MHPMEVENT_ARCH_LAST))   e = 1'b1;
    if ((a >= CSR_HPMCOUNTER3)  && (a <= CSR_HPMCOUNTER_ARCH_LAST))  e = 1'b1;
    if ((a >= CSR_SHPMCOUNTER3) && (a <= CSR_SHPMCOUNTER_ARCH_LAST)) e = 1'b1;
    return e;
  endfunction

  function automatic logic [1:0] f_csr_min_prv(input logic [11:8] a_hi);
    logic [1:0] p;
    p = PRV_U;
    unique case (a_hi)
      4'h3, 4'h7, 4'hF, 4'hB: p = PRV_M;
      4'h1, 4'h5:             p = PRV_S;
      // 0xD_xx = S 级只读 CSR（标准 priv §2.1 编码；本核只有 scountovf 一笔）
      4'hD:                   p = PRV_S;
      default:                p = PRV_U;
    endcase
    return p;
  endfunction

  // 只读判定统一走 pkg 的 `csr_ro_addr`（I-111）：E1 写拦截与模块级判决必须
  // 用同一份地址表，否则 01 编码的只读地址（mcdata0/1、mrvbr）会漏判。
  function automatic logic f_csr_ro(input logic [11:0] a);
    f_csr_ro = csr_ro_addr(a);
  endfunction

  // frm **不做 WARL 收敛**（I-149 裁定，F §11.2）：字段持有写进来的全部 3 bit
  // （含保留编码 5/6/7）。理由：规范把「保留 frm」的违法性绑在**用它的指令**上——
  //   ① 不使用动态舍入（rm != DYN）的 FP 指令，frm=5..7 时照常执行、不 trap；
  //   ② rm=DYN 的指令取到 frm=5..7 必须投递非法指令异常。
  // 若在存储面把 5..7 掩成合法值，②就永远不成立（`m3_csr_cov` D.3 / `m3_fcsr_rm` ②）。
  // ②的判定不在本模块：`openpif_fpu_top` 用 `rm_eff = (rm==DYN) ? frm_i : rm`
  // 与 `fp_rm_legal()` 判（fpu_top.sv §「rm 解析与合法性」，`illegal_o` 打 rob_tag）。

  function automatic logic [4:0] f_cnt_idx(input logic [11:0] a);
    logic [4:0] idx;
    idx = 5'h1F;
    unique case (a)
      CSR_CYCLE, CSR_MCYCLE, CSR_SCYCLE:       idx = 5'd0;
      CSR_TIME:                                idx = 5'd1;
      CSR_INSTRET, CSR_MINSTRET, CSR_SINSTRET: idx = 5'd2;
      default:                                 idx = 5'h1F;
    endcase
    if ((a >= CSR_MHPMCOUNTER3) && (a <= CSR_MHPMCOUNTER_LAST))
      idx = 5'(a - CSR_MHPMCOUNTER3) + 5'd3;
    if ((a >= CSR_HPMCOUNTER3) && (a <= CSR_HPMCOUNTER_LAST))
      idx = 5'(a - CSR_HPMCOUNTER3) + 5'd3;
    if ((a >= CSR_SHPMCOUNTER3) && (a <= CSR_SHPMCOUNTER_LAST))
      idx = 5'(a - CSR_SHPMCOUNTER3) + 5'd3;
    return idx;
  endfunction

  function automatic logic f_cnt_read_ok(input logic [1:0] prv,
                                         input logic [4:0] idx,
                                         input logic [63:0] mcen,
                                         input logic [63:0] scen);
    logic ok;
    ok = 1'b1;
    if (idx != 5'h1F) begin
      if (prv == PRV_S) ok = mcen[6'(idx)];
      if (prv == PRV_U) ok = mcen[6'(idx)] && scen[6'(idx)];
    end
    return ok;
  endfunction

  function automatic logic f_cnt_write_ok(input logic [1:0] prv,
                                          input logic [11:8] a_hi,
                                          input logic [4:0] idx,
                                          input logic [63:0] mcen,
                                          input logic [31:0] mwen);
    logic ok;
    ok = 1'b1;
    if (prv == PRV_M) begin
      ok = 1'b1;
    end else if (a_hi == 4'h5) begin
      ok = (idx != 5'h1F) && mcen[6'(idx)] && mwen[idx];
    end else begin
      ok = 1'b0;
    end
    return ok;
  endfunction

  // ======================================================================
  // PMU 计数门控（spec/pmu.md §5 公式：evt_hit && !inhibit && !PMD && trig && !INH）
  //   TME 译码（表 15.3）：00 正常、01 Trigger/Stop（看 TS 位）、10 Start/End
  //   （看退休 PC 是否在 [mhpmsr, mhpmer] 闭区间，两者同址时停止优先恒 0 由
  //   区间式覆盖）、11 保留恒 0。PMD/INH 按当前特权选模式位；cycle/instret 的
  //   INH 取 mhpmevent0/2（仅 OFINT=1 时生效，§15.3.11）。
  // ======================================================================
  function automatic logic f_pmu_evt_hit(input logic [7:0] evt,
                                         input logic [63:0] pulse);
    // 事件号 0 不使能；≥ 总线宽度（64 位 ⇒ 事件号 [7:6] 任意为 1 即越界）
    // 不计数（pmu.md §4.1 注入接口）。
    f_pmu_evt_hit = (evt != 8'd0) && (evt[7:6] == 2'd0) && pulse[evt[5:0]];
  endfunction

  function automatic logic f_pmu_inhibit_ok(input logic [1:0] prv,
                                            input logic inh_m,
                                            input logic inh_s,
                                            input logic inh_u);
    f_pmu_inhibit_ok = ~( (prv == PRV_M && inh_m) ||
                          (prv == PRV_S && inh_s) ||
                          (prv == PRV_U && inh_u) );
  endfunction

  // Start/End 区间：闭区间 [mhpmsr, mhpmer]；两者同址（mhpmsr == mhpmer）时
  // 只有 PC 恰等于该地址才在区间内——停止优先由区间式自然覆盖（表 15.13）。
  function automatic logic f_pmu_trig_active(input logic [1:0] tme,
                                             input logic ts,
                                             input logic [63:0] msr,
                                             input logic [63:0] mer,
                                             input logic [63:0] pc);
    unique case (tme)
      2'b00:   f_pmu_trig_active = 1'b1;
      2'b01:   f_pmu_trig_active = ts;
      2'b10:   f_pmu_trig_active = (pc >= msr) && (pc <= mer);
      default: f_pmu_trig_active = 1'b0;   // 2'b11 保留：不计数
    endcase
  endfunction

  // 注：表 15.13「两者都命中（mhpmsr == mhpmer）时停止优先」在区间式下自然成立：
  // msr == mer 时闭区间退化为单点，Start/End 模式下只有 PC 恰等于该地址才计数。

  // ======================================================================
  // 调试模式 CSR 片（dcsr/dpc/dscratch0-1，0x7B0–0x7B3）
  //
  // 同一 W1 提交口并联：片自己判"地址是否认领 + 是否处于 Debug Mode + 是否合法"，
  // 本模块只在读值/合法性/写使能三处并入它的判决（见上文的 u_dbg_hit 用法）。
  // `i_prv` 同时给片用于选 ebreakm/ebreaks/ebreaku（o_ebreak_en）。
  // 调试模式的访存特权 `o_dbg_mem_prv` 由片的 i_mstatus 视图派生，本模块不回写
  // mstatus（mprven/MPRV 的消费点属 core_top 的 LSU 接线）。
  // ======================================================================
  openpif_dbg_csr u_dbg_csr (
      .clk               (clk),
      .rst_n             (rst_n),
      .i_commit_valid    (i_commit_valid),
      .i_commit_addr     (i_commit_addr),
      .i_commit_op       (i_commit_op),
      .i_commit_wdata    (i_commit_wdata),
      .i_commit_rd_is_x0 (i_commit_rd_is_x0),
      .i_prv             (i_prv),
      .i_dbg_mode        (i_dbg_mode),
      .i_dbg_entry       (i_dbg_entry),
      .i_dbg_entry_cause (i_dbg_entry_cause),
      .i_dbg_entry_pc    (i_dbg_entry_pc),
      .i_dbg_entry_prv   (i_dbg_entry_prv),
      .i_mstatus         (i_mstatus),
      .o_hit             (u_dbg_hit),
      .o_rdata           (u_dbg_rdata),
      .o_illegal         (u_dbg_illegal),
      .o_ill_kind        (u_dbg_ill_kind),
      .o_dcsr            (o_dcsr),
      .o_dpc             (o_dpc),
      .o_dscratch0       (o_dscratch0),
      .o_dscratch1       (o_dscratch1),
      .o_ebreak_en       (o_ebreak_en),
      .o_prv             (o_dbg_prv),
      .o_step            (o_dbg_step),
      .o_stepie          (o_dbg_stepie),
      .o_stopcount       (o_dbg_stopcount),
      .o_mprven          (o_dbg_mprven),
      .o_mem_prv         (o_dbg_mem_prv)
  );

  // ======================================================================
  // 读值合成与合法性
  // ======================================================================
  // VS 脏触发器（S1）：只在 ENABLE_RVV=1 时有脉冲进来，复位 0、脉冲置 1。
  //   VS 是状态视图（写不被本模块记录：软件写 mstatus.VS 的位段进 mstatus_q，
  //   但读视图由本触发器覆盖，等价 WARL——A-202：VS=Off 不门控向量指令）。
  logic vec_dirty_q;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)          vec_dirty_q <= 1'b0;
    else if (i_vec_dirty) vec_dirty_q <= 1'b1;
  end

  always_comb begin
    mstatus_read = (mstatus_q & MSTATUS_WMASK) | MSTATUS_FIXED;
    mstatus_read[MS_SD] = (mstatus_q[MS_FS_L+:2] == 2'b11) ||
                          (ENABLE_RVV && vec_dirty_q);
    mstatus_read[MS_VS_L+:2] = (ENABLE_RVV && vec_dirty_q) ? 2'b11 : 2'b00;

    sstatus_view = mstatus_read & SSTATUS_RMASK;
    sstatus_view[MS_UXL_L+:2] = 2'b10;

    mip_comb = (i_irq_src & ~MIP_SW_WMASK) |
               ((i_irq_src | mip_sw_q) & MIP_SW_WMASK);
    mip_comb[IRQ_LCOFI] = i_irq_src[IRQ_LCOFI] | lcofi_sticky_q;
    // Sstc（I-BOOT-KERNEL）：menvcfg.STCE=1 时 `mtime >= stimecmp` 置 STIP。
    // 原实现有意不并入（避免与外部 irq_src 的 STIP 双源），但 OpenSBI 检测到
    // stimecmp 可用后会用 **CSR 路径** arm 定时器（不再写 CLINT mtimecmp），
    // 于是 STIP 永不置起、Linux 进 idle 后永远等不到 tick（实测：1.31M 拍
    // OpenSBI 只做 CLINT disarm，2.72M 拍 SBI ecall 后无任何 CLINT 写，PC 冻结在
    // 0x7f80_b8a298）。这里按 Sstc 规范 OR 进 mip[STIP]（STCE=0 时保持原行为）。
    mip_comb[IRQ_STI] = mip_comb[IRQ_STI] |
                        (menvcfg_q[ME_STCE] && (i_mtime >= stimecmp_q));
    mip_now = {{(64-17){1'b0}}, mip_comb};

    // fxcr 视图（I-143）：自有存储 + fcsr 的 RM/fflags 映射 + FE=|fflags 派生
    fxcr_view = (fxcr_q & FXCR_STORE_WMASK) |
                {{(64-5){1'b0}}, fflags_q} |
                ({61'd0, frm_q} << FX_RM_L);
    fxcr_view[FX_FE] = |fflags_q;
  end

  // BP16 是 fxcr 自有存储位（FXCR_STORE_WMASK 已含 bit31），与 fcsr 的映射视图无关：
  // 直接取存储，避免走 `fxcr_view`（那里 RM/fflags 来自 fcsr，读视图语义不同）。
  assign o_fxcr_bp16 = fxcr_q[FX_BP16];

  always_comb begin
    wr_is_write   = (i_commit_op != CSR_NOP);
    csr_exists_c  = f_csr_exists(i_commit_addr);
    csr_min_prv_c = f_csr_min_prv(i_commit_addr[11:8]);
    ro_c          = f_csr_ro(i_commit_addr);
    tvm_hit_c     = (i_commit_addr == CSR_SATP) && (i_prv == PRV_S) &&
                    mstatus_q[MS_TVM];
    illegal_c     = 1'b0;
    ill_kind_c    = ILL_NONE;
    if (i_commit_valid) begin
      // 调试 CSR（0x7B0–0x7B3）优先：合法性只由 `u_dbg_csr` 按 Debug Mode 判定，
      // 不能被下面的 ILL_UNIMPL / M-only 特权分支截走（Debug 0.13.2 §4.1）。
      if (u_dbg_hit) begin
        illegal_c  = u_dbg_illegal;
        ill_kind_c = u_dbg_ill_kind;
      end else if (!csr_exists_c && !i_ext_hit) begin
        illegal_c  = 1'b1;
        ill_kind_c = ILL_UNIMPL;
      end else if (i_ext_hit && i_ext_illegal) begin
        illegal_c  = 1'b1;
        ill_kind_c = ILL_PRIV;
      end else if (i_prv < csr_min_prv_c) begin
        illegal_c  = 1'b1;
        ill_kind_c = ILL_PRIV;
      end else if (tvm_hit_c) begin
        illegal_c  = 1'b1;
        ill_kind_c = ILL_TVM;
      end else if ((i_commit_addr == CSR_STIMECMP) &&
                   (!menvcfg_q[ME_STCE] ||
                    ((i_prv != PRV_M) && !mcounteren_q[1]))) begin
        // pmu.md §3.6（VERIFIED）：menvcfg.STCE=0 时 stimecmp 访问即非法；
        // mcounteren.TM=0 时 S/U 访问非法（M 态不受 mcounteren 约束）。
        illegal_c  = 1'b1;
        ill_kind_c = ILL_MISC;
      end else if (((i_commit_addr == CSR_SHPMCR) || (i_commit_addr == CSR_SHPMSR) ||
                    (i_commit_addr == CSR_SHPMER) || (i_commit_addr == CSR_SCOUNTINHIBIT)) &&
                   (i_prv != PRV_M) && !mhpmcr_q[PM_SCE]) begin
        // pmu.md §3.4/§3.5/§3.11：S 视图 PMU 族受 mhpmcr.SCE 门控——SCE=0 时
        // S 访问 shpmcr/shpmsr/shpmer/scountinhibit 触发非法指令（M 恒可）。
        illegal_c  = 1'b1;
        ill_kind_c = ILL_MISC;
      end else if (wr_is_write && ro_c) begin
        illegal_c  = 1'b1;
        ill_kind_c = ILL_RO;
      end else if (wr_is_write && (i_commit_addr == CSR_TIME)) begin
        illegal_c  = 1'b1;
        ill_kind_c = ILL_RO;
      end else if (f_cnt_idx(i_commit_addr) != 5'h1F) begin
        if (!wr_is_write &&
            !f_cnt_read_ok(i_prv, f_cnt_idx(i_commit_addr), mcounteren_q, scounteren_q)) begin
          illegal_c  = 1'b1;
          ill_kind_c = ILL_COUNTER;
        end else if (wr_is_write &&
                     !f_cnt_write_ok(i_prv, i_commit_addr[11:8], f_cnt_idx(i_commit_addr),
                                     mcounteren_q, mcounterwen_q)) begin
          illegal_c  = 1'b1;
          ill_kind_c = ILL_COUNTER;
        end
      end
    end
    o_illegal  = illegal_c;
    o_ill_kind = ill_kind_c;
    o_csr_hit  = csr_exists_c || i_ext_hit || u_dbg_hit;
  end

  always_comb begin
    unique case (i_commit_op)
      CSR_RS:  wdata_eff = rdata_c | i_commit_wdata;
      CSR_RC:  wdata_eff = rdata_c & ~i_commit_wdata;
      default: wdata_eff = i_commit_wdata;
    endcase
  end

  // 计数器视图读值
  function automatic logic [63:0] f_hpm_rdata(input logic [11:0] a);
    logic [63:0] v;
    v = 64'd0;
    for (int i = 0; i < PMU_COUNTERS; i++) begin
      if (((a >= CSR_MHPMCOUNTER3) && (a <= CSR_MHPMCOUNTER_LAST) &&
           (a == (CSR_MHPMCOUNTER3 + 12'(i)))) ||
          ((a >= CSR_HPMCOUNTER3) && (a <= CSR_HPMCOUNTER_LAST) &&
           (a == (CSR_HPMCOUNTER3 + 12'(i)))) ||
          ((a >= CSR_SHPMCOUNTER3) && (a <= CSR_SHPMCOUNTER_LAST) &&
           (a == (CSR_SHPMCOUNTER3 + 12'(i)))))
        v = hpm_q[i];
      // mhpmevent_n 读回 {OF, INH[2:0], 52'b0, evt[7:0]}；OF 由溢出置位、写清零
      if ((a >= CSR_MHPMEVENT3) && (a <= CSR_MHPMEVENT_LAST) &&
          (a == (CSR_MHPMEVENT3 + 12'(i))))
        v = {hpm_of_q[i], mhpmevent_q[i][62:0]};
    end
    return v;
  endfunction

  // scountovf 视图（spec/pmu.md §3.7 / 表 15.7）：bit[3+i] = mhpmcounter i 的 OF
  // （本核 OF 存在 `hpm_of_q[i]`），bit2(IR) = sinstret 的 OF（`mhpmevent2` 存
  // {OF,INH,...} 的 OF 位），bit0(CY) = scycle 的 OF（`mhpmevent0` 同理）；均按
  // `mcounteren[n]` **逐位**门控（「mcounteren[i]=0 ⇒ 该位读 0」）。
  // bit1 保留读 0。
  function automatic logic [63:0] f_scountovf(input logic [63:0] mcen);
    logic [63:0] v;
    v = 64'd0;
    for (int i = 0; i < PMU_COUNTERS; i++) begin
      if (mcen[6'(3 + i)]) v[6'(3 + i)] = hpm_of_q[i];
    end
    if (mcen[6'd0]) v[0] = mhpmevent0_q[63];
    if (mcen[6'd2]) v[2] = mhpmevent2_q[63];
    return v;
  endfunction

  always_comb begin
    rdata_c = 64'd0;
    if (i_ext_hit) begin
      rdata_c = i_ext_rdata;
    end else begin
      unique case (i_commit_addr)
        CSR_MSTATUS:      rdata_c = mstatus_read;
        CSR_SSTATUS:      rdata_c = sstatus_view;
        // fcsr 家族（I-143）：三笔同源，`fcsr = {frm[2:0], fflags[4:0]}`
        CSR_FFLAGS:       rdata_c = {{(64-5){1'b0}}, fflags_q};
        CSR_FRM:          rdata_c = {{(64-3){1'b0}}, frm_q};
        CSR_FCSR:         rdata_c = {{(64-8){1'b0}}, frm_q, fflags_q};
        CSR_MISA:         rdata_c = MISA;
        CSR_MEDELEG:      rdata_c = {{(64-17){1'b0}}, medeleg_q};
        CSR_MIDELEG:      rdata_c = {{(64-17){1'b0}}, mideleg_q};
        CSR_MIE:          rdata_c = {{(64-17){1'b0}}, mie_q};
        CSR_SIE:          rdata_c = {{(64-17){1'b0}}, mie_q & mideleg_q};
        CSR_MTVEC:        rdata_c = mtvec_q;
        CSR_STVEC:        rdata_c = stvec_q;
        CSR_MCOUNTEREN:   rdata_c = mcounteren_q;
        CSR_SCOUNTEREN:   rdata_c = scounteren_q;
        CSR_MENVCFG:      rdata_c = menvcfg_q;
        CSR_SENVCFG:      rdata_c = senvcfg_q;
        CSR_MSCRATCH:     rdata_c = mscratch_q;
        CSR_SSCRATCH:     rdata_c = sscratch_q;
        CSR_MEPC:         rdata_c = mepc_q;
        CSR_SEPC:         rdata_c = sepc_q;
        CSR_MCAUSE:       rdata_c = mcause_q;
        CSR_SCAUSE:       rdata_c = scause_q;
        CSR_MTVAL:        rdata_c = mtval_q;
        CSR_STVAL:        rdata_c = stval_q;
        CSR_MIP:          rdata_c = mip_now;
        CSR_SIP:          rdata_c = mip_now & {{(64-17){1'b0}}, mideleg_q};
        CSR_MCOUNTINHIBIT: rdata_c = {{(64-11){1'b0}}, mcountinhibit_q};
        // PMU 控制面（§15.3.3/§15.3.4/§15.3.9/§15.5）
        CSR_MCOUNTERWEN:  rdata_c = {{32{1'b0}}, mcounterwen_q};
        CSR_MHPMCR:       rdata_c = mhpmcr_q & MHPMCR_WMASK;
        CSR_MHPMSR:       rdata_c = mhpmsr_q;
        CSR_MHPMER:       rdata_c = mhpmer_q;
        CSR_SCOUNTOVF:    rdata_c = f_scountovf(mcounteren_q);
        CSR_STIMECMP:     rdata_c = stimecmp_q;
        // S 视图 PMU 族（pmu.md §3.4–§3.5/§3.11）：scountinhibit 读
        // mcountinhibit 同一存储（S 视图不做 mcounterwen 读门控，与 M 同值）；
        // shpmcr 读回 {TS, PMDM, PMDS, PMDU, TME}（SCE 位读 0，§3.5）；
        // shpmsr/shpmer 是 mhpmsr/mhpmer 的同一存储；shint/shint2 全宽存储。
        CSR_SCOUNTINHIBIT: rdata_c = {{(64-11){1'b0}}, mcountinhibit_q};
        CSR_SHPMCR:       rdata_c = mhpmcr_q & SHPMCR_WMASK;
        CSR_SHPMSR:       rdata_c = mhpmsr_q;
        CSR_SHPMER:       rdata_c = mhpmer_q;
        CSR_SHINT:        rdata_c = shint_q;
        CSR_SHINT2:       rdata_c = shint2_q;
        // cycle/instret 事件选择器（pmu.md §3.9）：OFINT=0 时读 0；读回
        // {OF, INH[2:0], 52'b0}（事件号固定、不回读）。
        CSR_MHPMEVENT0:   rdata_c = mxstatus_q[MX_OFINT] ? mhpmevent0_q : 64'd0;
        CSR_MHPMEVENT2:   rdata_c = mxstatus_q[MX_OFINT] ? mhpmevent2_q : 64'd0;
        CSR_SATP:         rdata_c = satp_q;
        CSR_MXSTATUS:     rdata_c = o_mxstatus;
        CSR_MHINT:        rdata_c = mhint_q;
        CSR_MHCR:         rdata_c = (mhcr_q & MHCR_WMASK) | MHCR_RO;
        // mcor：操作位写 1 即完成（硬件清 0）⇒ 读恒 0；脉冲见 o_mcor_pulse
        // mcor：操作位**自清 + 单拍脉冲**（图 19.30「写时置高、操作完成时清 0」；
        //   @spec-ref iss_matrix_csr.md:81）⇒ 没有存储面，读恒 0；写值从
        //   `o_mcor_pulse` 输出给 core_top 的消费者（BPU 清表）。
        CSR_MCOR:         rdata_c = 64'd0;
        CSR_MCCR2:        rdata_c = (mccr2_q & MCCR2_WMASK) | MCCR2_RO;
        // ECC 上报（L2）与复位向量：本核无 L2 ECC 事件源 ⇒ MCER2/SCER2 恒 0
        // （软件「写 0 清除」语义对 0 幂等）；MRVBR = RESET_PC[39:0] 只读镜像。
        CSR_MRVBR:        rdata_c = 64'h0000_0000_8000_0000;   // RESET_PC = 0x8000_0000
        // 扩展存储面（@spec-ref spec/ip/csr.md:311）：MCOR 是自清操作位（读 0），
        // 其余按 A-203 的 WARL 掩码读回。
        CSR_MCONTEXT:     rdata_c = mcontext_q;
        CSR_MBEADDR:      rdata_c = mbeaddr_q;
        CSR_MCPER:        rdata_c = {63'd0, mcper_q} & MCPER_WMASK;
        CSR_MZONEID:      rdata_c = mzoneid_q & MZONEID_WMASK;
        CSR_MLLCPID:      rdata_c = mllcpid_q & MLLCPID_WMASK;
        CSR_MLLWP:        rdata_c = mllwp_q;
        CSR_FXCR:         rdata_c = fxcr_view;
        CSR_TSELECT:      rdata_c = tselect_q & TSELECT_WMASK;
        CSR_TDATA1:       rdata_c = tdata1_q & TDATA_WMASK;
        CSR_TDATA2:       rdata_c = tdata2_q & TDATA_WMASK;
        CSR_TDATA3:       rdata_c = tdata3_q & TDATA_WMASK;
        // tinfo：只读能力位图（图 19.13）。引擎只实现 mcontrol（type=2），
        // 所有 N_TRIG 个单元均报 0x0000_0100；tselect ≥ N_TRIG 读 0。
        CSR_TINFO:        rdata_c = (tselect_q >= TSELECT_N_TRIG) ? 64'd0 :
                                      {32'd0, TINFO_MCONTROL_V};
        CSR_TCONTROL:     rdata_c = tcontrol_q & TCONTROL_WMASK;
        CSR_SCONTEXT:     rdata_c = scontext_q;
        CSR_MCINS:        rdata_c = mcins_q & MCINS_WMASK;
        CSR_MCINDEX:      rdata_c = mcindex_q & MCINDEX_WMASK;
        CSR_MCDATA0, CSR_MCDATA1: rdata_c = 64'd0;   // 无 Cache 访问引擎
        CSR_MSCRATCH2:    rdata_c = 64'd0;
        // 调试模式 CSR（0x7B0–0x7B3）：读值由片给出（含 csrrw rd=x0 的读抑制，
        // 本块末尾的抑制对 0 幂等）；非调试模式下 o_illegal=1，此值不被消费。
        CSR_DCSR, CSR_DPC, CSR_DSCRATCH0, CSR_DSCRATCH1: rdata_c = u_dbg_rdata;
        CSR_MVENDORID:    rdata_c = 64'h0000_0000_0000_05B7;
        CSR_MHARTID:      rdata_c = {{(64-HART_ID_W){1'b0}}, i_hart_id};
        CSR_MARCHID, CSR_MIMPID, CSR_MCONFIGPTR: rdata_c = 64'd0;
        // 厂商平台 ID / 调试信息只读组（@spec-ref spec/ip/csr.md:306）：读 0
        CSR_MCPUID, CSR_MAPBADDR, CSR_MAPBADDR2, CSR_MHALTCAUSE,
        CSR_MDBGINFO, CSR_MPCFIFO, CSR_MDBGINFO2: rdata_c = 64'd0;
        CSR_MCYCLE, CSR_SCYCLE, CSR_CYCLE: rdata_c = mcycle_q;
        CSR_MINSTRET, CSR_SINSTRET, CSR_INSTRET: rdata_c = minstret_q;
        CSR_TIME:         rdata_c = i_mtime;
        default:          rdata_c = f_hpm_rdata(i_commit_addr);
      endcase
    end
    // csrrw rd=x0 抑制读（PRF 侧同时忽略写口）
    if (i_commit_valid && i_commit_rd_is_x0 && (i_commit_op == CSR_RW))
      o_rdata = 64'd0;
    else
      o_rdata = rdata_c;
  end

  // ======================================================================
  // 中断仲裁（ISA priv §3.1.9 响应条件 + system.md §6 固定优先级）
  //
  // 能否响应取决于**目标特权模式**，而不是当前模式下的单一使能位：
  //   进 M：`cur != M` 恒可（S/U 态与 MIE 无关）或 `cur == M && MIE=1`；
  //         同一项还要求 `mideleg[i]=0`（已委托项不进 M）。
  //   进 S：`cur == U` 恒可（与 SIE 无关）或 `cur == S && SIE=1`；
  //         要求 `mideleg[i]=1`；`cur == M` 时已委托中断一律不响应
  //         （M 态不取 S 中断，system.md §5）。
  // 优先级：M 目标项全部先于 S 目标项；组内按 §6 次序
  //   L1ECC(16) → MEI(11) → MSI(3) → MTI(7) → SEI(9) → SSI(1) → STI(5) → LCOFI(13)。
  // ======================================================================
  always_comb begin
    logic p_ecc, p_mei, p_msi, p_mti, p_sei, p_ssi, p_sti, p_lcofi;
    logic n_ecc, n_mei, n_msi, n_mti, n_sei, n_ssi, n_sti, n_lcofi;
    logic d_ecc, d_sei, d_ssi, d_sti, d_lcofi;
    p_ecc   = mip_comb[IRQ_MCIP]  & mie_q[IRQ_MCIP];
    p_mei   = mip_comb[IRQ_MEI]   & mie_q[IRQ_MEI];
    p_msi   = mip_comb[IRQ_MSI]   & mie_q[IRQ_MSI];
    p_mti   = mip_comb[IRQ_MTI]   & mie_q[IRQ_MTI];
    p_sei   = mip_comb[IRQ_SEI]   & mie_q[IRQ_SEI];
    p_ssi   = mip_comb[IRQ_SSI]   & mie_q[IRQ_SSI];
    p_sti   = mip_comb[IRQ_STI]   & mie_q[IRQ_STI];
    p_lcofi = mip_comb[IRQ_LCOFI] & mie_q[IRQ_LCOFI];
    // 未委托（M 目标）；MSI/MTI/MEI 的 mideleg 位硬连 0，恒为 M 目标
    n_ecc   = p_ecc   & ~mideleg_q[IRQ_MCIP];
    n_mei   = p_mei;
    n_msi   = p_msi;
    n_mti   = p_mti;
    n_sei   = p_sei   & ~mideleg_q[IRQ_SEI];
    n_ssi   = p_ssi   & ~mideleg_q[IRQ_SSI];
    n_sti   = p_sti   & ~mideleg_q[IRQ_STI];
    n_lcofi = p_lcofi & ~mideleg_q[IRQ_LCOFI];
    // 已委托（S 目标）：M 态不响应
    d_ecc   = p_ecc   & mideleg_q[IRQ_MCIP]  & (i_prv != PRV_M);
    d_sei   = p_sei   & mideleg_q[IRQ_SEI]   & (i_prv != PRV_M);
    d_ssi   = p_ssi   & mideleg_q[IRQ_SSI]   & (i_prv != PRV_M);
    d_sti   = p_sti   & mideleg_q[IRQ_STI]   & (i_prv != PRV_M);
    d_lcofi = p_lcofi & mideleg_q[IRQ_LCOFI] & (i_prv != PRV_M);

    m_take_ok = (i_prv != PRV_M) || mstatus_q[MS_MIE];
    s_take_ok = (i_prv == PRV_U) ||
                ((i_prv == PRV_S) && mstatus_q[MS_SIE]);

    o_irq_valid   = 1'b0;
    o_irq_code    = 5'd0;
    o_irq_to_s    = 1'b0;
    o_irq_pending = |(mip_comb & mie_q & IRQ_MASK);

    if (m_take_ok && n_ecc)        begin o_irq_valid = 1'b1; o_irq_code = 5'(IRQ_MCIP);  end
    else if (m_take_ok && n_mei)   begin o_irq_valid = 1'b1; o_irq_code = 5'(IRQ_MEI);   end
    else if (m_take_ok && n_msi)   begin o_irq_valid = 1'b1; o_irq_code = 5'(IRQ_MSI);   end
    else if (m_take_ok && n_mti)   begin o_irq_valid = 1'b1; o_irq_code = 5'(IRQ_MTI);   end
    else if (m_take_ok && n_sei)   begin o_irq_valid = 1'b1; o_irq_code = 5'(IRQ_SEI);   end
    else if (m_take_ok && n_ssi)   begin o_irq_valid = 1'b1; o_irq_code = 5'(IRQ_SSI);   end
    else if (m_take_ok && n_sti)   begin o_irq_valid = 1'b1; o_irq_code = 5'(IRQ_STI);   end
    else if (m_take_ok && n_lcofi) begin o_irq_valid = 1'b1; o_irq_code = 5'(IRQ_LCOFI); end
    else if (s_take_ok && d_ecc)   begin o_irq_valid = 1'b1; o_irq_code = 5'(IRQ_MCIP);  o_irq_to_s = 1'b1; end
    else if (s_take_ok && d_sei)   begin o_irq_valid = 1'b1; o_irq_code = 5'(IRQ_SEI);   o_irq_to_s = 1'b1; end
    else if (s_take_ok && d_ssi)   begin o_irq_valid = 1'b1; o_irq_code = 5'(IRQ_SSI);   o_irq_to_s = 1'b1; end
    else if (s_take_ok && d_sti)   begin o_irq_valid = 1'b1; o_irq_code = 5'(IRQ_STI);   o_irq_to_s = 1'b1; end
    else if (s_take_ok && d_lcofi) begin o_irq_valid = 1'b1; o_irq_code = 5'(IRQ_LCOFI); o_irq_to_s = 1'b1; end

    // Debug Mode 不响应任何中断（Debug 0.13.2 §4.1 / spec/debug.md §5.2）：
    // 挂起位照旧上报（o_irq_pending），但不下发响应。dcsr.stepie 的单步屏蔽
    // 属 core_top 的 `o_dbg_step & ~o_dbg_stepie` 门控（§7.5 B），不在这里做。
    if (i_dbg_mode) begin
      o_irq_valid = 1'b0;
      o_irq_code  = 5'd0;
      o_irq_to_s  = 1'b0;
    end
  end

  // ======================================================================
  // 写使能与计数器自增条件
  // ======================================================================
  always_comb begin
    // 调试 CSR（0x7B0–0x7B3）的写只由 u_dbg_csr 生效：这里必须排除，否则会落到
    // 本模块写 case 的 `default:`（hpm 视图分支）而成为"无害但错误的多驱动点"。
    wr_en = i_commit_valid && !i_trap_valid && !i_xret_valid &&
            !i_ext_hit && !u_dbg_hit && !illegal_c && (i_commit_op != CSR_NOP);

    mcycle_wr   = wr_en && (i_commit_addr == CSR_MCYCLE);
    minstret_wr = wr_en && (i_commit_addr == CSR_MINSTRET);
    cyc_wr      = mcycle_wr   || (wr_en && (i_commit_addr == CSR_SCYCLE));
    ins_wr      = minstret_wr || (wr_en && (i_commit_addr == CSR_SINSTRET));
    hpm_wr      = '0;
    for (int i = 0; i < PMU_COUNTERS; i++) begin
      if (wr_en &&
          (((i_commit_addr >= CSR_MHPMCOUNTER3) && (i_commit_addr <= CSR_MHPMCOUNTER_LAST) &&
            (i_commit_addr == (CSR_MHPMCOUNTER3 + 12'(i)))) ||
           ((i_commit_addr >= CSR_SHPMCOUNTER3) && (i_commit_addr <= CSR_SHPMCOUNTER_LAST) &&
            (i_commit_addr == (CSR_SHPMCOUNTER3 + 12'(i))))))
        hpm_wr[i] = 1'b1;
    end

    // ---- PMU 门控面（pmu.md §5）----------------------------------------
    // TME/TS/PMD 取 mhpmcr 存储（TS=63 软件可写，§3.2）；PMD 取 mhpmcr 的
    // PMDM/PMDS/PMDU（mxstatus.PMDM/PMDS/PMDU 是同一映射，表 15.3）；
    // 区间比较用的退休 PC = 本组最后一条已提交项的 PC（i_retire_pc）。
    pm_tme         = mhpmcr_q[1:0];
    pm_retire_pc   = {{(64-VA_W){1'b0}}, i_retire_pc};
    pm_trig_active = f_pmu_trig_active(pm_tme, mhpmcr_q[PM_TS],
                                       mhpmsr_q, mhpmer_q, pm_retire_pc);
    // PMD 使能位 = PMD<mode> 置 1 且当前特权命中；三处计数路径共用这一组。
    pm_pmd_m = mhpmcr_q[PM_PMDM] && (i_prv == PRV_M);
    pm_pmd_s = mhpmcr_q[PM_PMDS] && (i_prv == PRV_S);
    pm_pmd_u = mhpmcr_q[PM_PMDU] && (i_prv == PRV_U);

    // INH 取 mhpmevent0/2[62:60] 且只在 OFINT=1 时生效（§15.3.11）。
    mcycle_inc   = !mcountinhibit_q[0] && !i_pmu_stop && !cyc_wr &&
                   !pm_pmd_m && !pm_pmd_s && !pm_pmd_u && pm_trig_active &&
                   !(mxstatus_q[MX_OFINT] && mhpmevent0_q[62] && (i_prv == PRV_M)) &&
                   !(mxstatus_q[MX_OFINT] && mhpmevent0_q[61] && (i_prv == PRV_S)) &&
                   !(mxstatus_q[MX_OFINT] && mhpmevent0_q[60] && (i_prv == PRV_U));
    minstret_inc = i_retire_valid && !mcountinhibit_q[2] && !i_pmu_stop &&
                   !ins_wr && (i_retire_num != 3'd0) &&
                   !pm_pmd_m && !pm_pmd_s && !pm_pmd_u && pm_trig_active &&
                   !(mxstatus_q[MX_OFINT] && mhpmevent2_q[62] && (i_prv == PRV_M)) &&
                   !(mxstatus_q[MX_OFINT] && mhpmevent2_q[61] && (i_prv == PRV_S)) &&
                   !(mxstatus_q[MX_OFINT] && mhpmevent2_q[60] && (i_prv == PRV_U));
    for (int i = 0; i < PMU_COUNTERS; i++) begin
      // 事件号取 [7:0]（[7:6] 任意为 1 即超总线宽度不计数），INH 取 [62:60]
      // 按当前特权选模式位；OF 是独立存储（见时序段），不参与门控——OF=1
      // 只表示「溢出已上报过」，不禁止后续计数。
      hpm_inc[i] = !mcountinhibit_q[3+i] && !i_pmu_stop && !hpm_wr[i] &&
                   !pm_pmd_m && !pm_pmd_s && !pm_pmd_u && pm_trig_active &&
                   f_pmu_inhibit_ok(i_prv, mhpmevent_q[i][62],
                                           mhpmevent_q[i][61],
                                           mhpmevent_q[i][60]) &&
                   f_pmu_evt_hit(mhpmevent_q[i][7:0], i_evt_pulse);
      // OF 已置位时只回绕、不重复上报（PMU 规格 §6）
      hpm_ovf[i] = hpm_inc[i] && (hpm_q[i] == 64'hFFFF_FFFF_FFFF_FFFF) &&
                   !hpm_of_q[i];
    end
    // 溢出脉冲（o_lcofi 源）：该拍确实 +1 且计到全 1。cycle/instret 只在
    // OFINT=1 时成立（§15.3.11/p393）且 OF 未置位（已置位 = 上次已上报）。
    cyc_ovf = mcycle_inc && (mcycle_q == 64'hFFFF_FFFF_FFFF_FFFF) &&
              mxstatus_q[MX_OFINT] && !mhpmevent0_q[63];
    ins_ovf = minstret_inc && (minstret_q == 64'hFFFF_FFFF_FFFF_FFFF) &&
              mxstatus_q[MX_OFINT] && !mhpmevent2_q[63];
    o_lcofi = (|hpm_ovf) || cyc_ovf || ins_ovf;
  end

  // mstatus 次态：软件写 → FP dirty → trap → xret（trap/xret 优先）
  always_comb begin
    mstatus_nxt = mstatus_q;
    if (wr_en && (i_commit_addr == CSR_MSTATUS)) begin
      mstatus_nxt = (mstatus_q & ~MSTATUS_WMASK) | (wdata_eff & MSTATUS_WMASK);
      if (mstatus_nxt[MS_MPP_L+:2] == 2'b10) mstatus_nxt[MS_MPP_L+:2] = 2'b11;
      mstatus_nxt[MS_VS_L+:2] = 2'b00;
    end else if (wr_en && (i_commit_addr == CSR_SSTATUS)) begin
      mstatus_nxt = (mstatus_q & ~SSTATUS_WMASK) | (wdata_eff & SSTATUS_WMASK);
      mstatus_nxt[MS_MPP_L+:2] = mstatus_q[MS_MPP_L+:2];
      mstatus_nxt[MS_VS_L+:2] = 2'b00;
    end
    if (i_fp_dirty) mstatus_nxt[MS_FS_L+:2] = 2'b11;
    if (i_trap_valid) begin
      if (i_trap_to_s) begin
        mstatus_nxt[MS_SPIE] = mstatus_q[MS_SIE];
        mstatus_nxt[MS_SIE]  = 1'b0;
        mstatus_nxt[MS_SPP]  = (i_prv == PRV_S);
      end else begin
        mstatus_nxt[MS_MPIE] = mstatus_q[MS_MIE];
        mstatus_nxt[MS_MIE]  = 1'b0;
        mstatus_nxt[MS_MPP_L+:2] = i_prv;
        // I-226：进 M 的 trap **不改** MPRV（Priv 1.12 §3.1.6.1 的 trap entry
        // 只写 MPV/MPP/GVA/MPIE/MIE；MPRV 仅由 xRET 在目标特权 != M 时清 0，
        // 见下方 i_xret_valid 分支）。旧实现此处清 0，ACT
        // `PMP_{S,U}_mprv_check-01` / `Sv_Sm_sv39_upage_mprv_set_sum_unset_Smode`
        // 的 handler 内 MPRV 读回值因此与参考模型不符（trap sig word0 bit30）。
      end
    end else if (i_xret_valid) begin
      if (i_xret_sret) begin
        mstatus_nxt[MS_SIE]  = mstatus_q[MS_SPIE];
        mstatus_nxt[MS_SPIE] = 1'b1;
        mstatus_nxt[MS_SPP]  = 1'b0;
      end else begin
        mstatus_nxt[MS_MIE]  = mstatus_q[MS_MPIE];
        mstatus_nxt[MS_MPIE] = 1'b1;
        // I-226：xRET 只在**目标特权 y != M** 时清 MPRV（"If y≠M, xRET also
        // sets MPRV=0"）。MPP==M 的 mret 回 M 态必须保留 MPRV，否则
        // 「mret 到 M + MPRV=1」的复合场景（ACT `Sv_ExceptionsSm_*_mprv_*_Mmode`）
        // 在返回后丢掉 MPRV，后续 mstatus 读回与参考模型不符。
        if (mstatus_q[MS_MPP_L+:2] != PRV_M) mstatus_nxt[MS_MPRV] = 1'b0;
        mstatus_nxt[MS_MPP_L+:2] = PRV_U;
      end
    end
  end

  // fcsr 家族次态（I-143）
  //   软件写（W1 提交口，已过权限/RO 判决）→ FPU 异常标志累积（按位或，后施加）。
  //   先写后或：csrwi fflags,0 与同拍退役的 FP 结果并存时，结果标志不丢（ISA 语义
  //   要求 fflags 累积，丢弃硬件标志会让软件永远看不到该次异常）。
  //   frm **原样 3 bit 存储**（I-149：保留编码 5/6/7 必须能存住，其违法性由使用
  //   它的指令在 FPU 侧判——见 `f_rm_legal` 位置的注释）。fcsr 写是逐字段的：
  //   frm 取 [7:5]、fflags 取 [4:0]，两者互不影响（写入值高位全 1 也只落这两段）。
  always_comb begin
    fflags_nxt = fflags_q;
    frm_nxt    = frm_q;
    if (wr_en) begin
      unique case (i_commit_addr)
        CSR_FFLAGS: fflags_nxt = wdata_eff[FCSR_FFLAGS_L+:5] & FFLAGS_WMASK;
        // FRM 是 3 bit CSR 本体：值在 wdata[2:0]（不是 fcsr 的 [7:5]）
        CSR_FRM:    frm_nxt    = wdata_eff[2:0];
        CSR_FCSR: begin
          fflags_nxt = wdata_eff[FCSR_FFLAGS_L+:5] & FFLAGS_WMASK;
          frm_nxt    = wdata_eff[FCSR_FRM_L+:3];
        end
        // fxcr 的 RM[26:24]/fflags[4:0] 是 fcsr 的映射视图（写穿）；FE(5) 派生只读
        CSR_FXCR: begin
          fflags_nxt = wdata_eff[FX_FFLAGS_L+:5] & FFLAGS_WMASK;
          frm_nxt    = wdata_eff[FX_RM_L+:3];
        end
        default: ;
      endcase
    end
    if (i_fp_flags_we) fflags_nxt = fflags_nxt | (i_fp_flags & FFLAGS_WMASK);
  end

  // ======================================================================
  // 时序
  // ======================================================================
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mstatus_q       <= MSTATUS_RESET;
      medeleg_q       <= '0;
      mideleg_q       <= '0;
      mie_q           <= '0;
      mip_sw_q        <= '0;
      mtvec_q         <= '0;
      mcounteren_q    <= '0;
      scounteren_q    <= '0;
      menvcfg_q       <= '0;
      senvcfg_q       <= '0;
      mscratch_q      <= '0;
      mepc_q          <= '0;
      mcause_q        <= '0;
      mtval_q         <= '0;
      satp_q          <= '0;
      mxstatus_q      <= MXSTATUS_RESET;
      mhint_q         <= '0;
      mhcr_q          <= MHCR_RESET;
      mcor_pulse_q    <= '0;
      mcontext_q      <= '0;
      mbeaddr_q       <= '0;
      mllwp_q         <= '0;
      mzoneid_q       <= '0;
      mllcpid_q       <= '0;
      mcper_q         <= 1'b1;   // @spec-ref spec/ip/csr.md:311（MCPER.SPER 复位 1）
      mccr2_q         <= MCCR2_RESET;
      fxcr_q          <= FXCR_RESET;
      fflags_q        <= FFLAGS_RESET;
      frm_q           <= FRM_RESET;
      tselect_q       <= '0;
      tdata1_q        <= '0;
      tdata2_q        <= '0;
      tdata3_q        <= '0;
      tcontrol_q      <= '0;
      scontext_q      <= '0;
      mcins_q         <= '0;
      mcindex_q       <= '0;
      stvec_q         <= '0;
      sscratch_q      <= '0;
      sepc_q          <= '0;
      scause_q        <= '0;
      stval_q         <= '0;
      mcycle_q        <= '0;
      minstret_q      <= '0;
      mcountinhibit_q <= '0;
      mcounterwen_q   <= '0;
      mhpmcr_q        <= '0;
      mhpmsr_q        <= '0;
      mhpmer_q        <= '0;
      stimecmp_q      <= '1;   // §15.3.8：复位 64'hFFFF_FFFF_FFFF_FFFF
      shint_q         <= '0;
      shint2_q        <= '0;
      mhpmevent0_q    <= '0;
      mhpmevent2_q    <= '0;
      hpm_of_q        <= '0;
      lcofi_sticky_q  <= 1'b0;
      for (int i = 0; i < PMU_COUNTERS; i++) begin
        hpm_q[i]       <= '0;
        mhpmevent_q[i] <= '0;
      end
    end else begin
      mstatus_q <= mstatus_nxt;
      // fcsr 家族（I-143）：软件写与 FPU 标志累积在 fflags_nxt/frm_nxt 里合成
      fflags_q  <= fflags_nxt;
      frm_q     <= frm_nxt;
      // mcor 操作脉冲默认单拍：只在下面的提交写分支里被重新置起
      mcor_pulse_q <= '0;

      // ---- 提交写 ------------------------------------------------------
      if (wr_en) begin
        unique case (i_commit_addr)
          CSR_MSTATUS, CSR_SSTATUS: ;   // 见 mstatus_nxt
          CSR_MISA: ;
          // fcsr 家族（I-143）：见 fflags_nxt/frm_nxt
          CSR_FFLAGS, CSR_FRM, CSR_FCSR: ;
          CSR_MEDELEG: medeleg_q <= 17'(wdata_eff) & MEDELEG_WMASK[16:0];
          CSR_MIDELEG: mideleg_q <= 17'(wdata_eff) & MIDELEG_WMASK;
          // mie：WARL，只存实现了中断源的位（MIE_WMASK = 1/3/5/7/9/11/13/16，I-158）；
          // 写非法位被丢弃，读回恒为合法值；写 mie 不动 mip（pending 来自 i_irq_src /
          // mip_sw_q，不由 mie 派生）。
          CSR_MIE:     mie_q     <= 17'(wdata_eff) & MIE_WMASK;
          // sie 是 mie 的映射：只改 mideleg=1 的位，其余保持
          CSR_SIE:     mie_q     <= (mie_q & ~mideleg_q) |
                                    (17'(wdata_eff) & mideleg_q & MIE_WMASK);
          CSR_MIP:     mip_sw_q  <= 17'(wdata_eff) & MIP_SW_WMASK;
          CSR_SIP:     mip_sw_q  <= (mip_sw_q & ~mideleg_q) |
                                    (17'(wdata_eff) & mideleg_q & MIP_SW_WMASK);
          CSR_MTVEC:   mtvec_q   <= {wdata_eff[63:2], 1'b0, (wdata_eff[1:0] == 2'b01)};
          CSR_STVEC:   stvec_q   <= {wdata_eff[63:2], 1'b0, (wdata_eff[1:0] == 2'b01)};
          CSR_MCOUNTEREN: mcounteren_q <= wdata_eff & {{32{1'b0}}, COUNTEREN_WMASK};
          CSR_SCOUNTEREN: scounteren_q <= wdata_eff & {{32{1'b0}}, COUNTEREN_WMASK};
          CSR_MENVCFG: menvcfg_q <= wdata_eff & MENVCFG_WMASK;
          CSR_SENVCFG: senvcfg_q <= wdata_eff & SENVCFG_WMASK;
          CSR_MSCRATCH: mscratch_q <= wdata_eff;
          CSR_SSCRATCH: sscratch_q <= wdata_eff;
          CSR_MEPC:     mepc_q     <= {wdata_eff[63:1], 1'b0};
          CSR_SEPC:     sepc_q     <= {wdata_eff[63:1], 1'b0};
          CSR_MCAUSE:   mcause_q   <= wdata_eff;
          CSR_SCAUSE:   scause_q   <= wdata_eff;
          CSR_MTVAL:    mtval_q    <= wdata_eff;
          CSR_STVAL:    stval_q    <= wdata_eff;
          CSR_MCOUNTINHIBIT: mcountinhibit_q <= 11'(wdata_eff) & MCOUNTINHIBIT_WMASK;
          // S 视图 scountinhibit：mcountinhibit 同一存储（未授权位读 0、写只改
          // 授权位；未授权位的写不报异常，§3.4）⇒ 授权位写穿、未授权位保持。
          CSR_SCOUNTINHIBIT: mcountinhibit_q <= (11'(wdata_eff) &
                                   11'(MCOUNTINHIBIT_MWEN_MASK[10:0])) |
                                   (mcountinhibit_q & ~MCOUNTINHIBIT_MWEN_MASK[10:0]);
          // PMU 控制面（spec/pmu.md §3.2–§3.5）：mcounterwen bit1 保留（读 0）；
          // mhpmcr 只存 TS/SCE/PMDM/PMDS/PMDU/TME；mhpmsr/mhpmer 全宽存储；
          // scountovf 只读（写被 ro_c 拦成非法指令）。
          CSR_MCOUNTERWEN: mcounterwen_q <= 32'(wdata_eff) & MCOUNTERWEN_WMASK;
          CSR_MHPMCR:      mhpmcr_q      <= wdata_eff & MHPMCR_WMASK;
          CSR_MHPMSR:      mhpmsr_q      <= wdata_eff;
          CSR_MHPMER:      mhpmer_q      <= wdata_eff;
          CSR_SCOUNTOVF:   ;
          // S 视图 PMU 族（§3.4–§3.5/§3.11）：shpmcr 只改 TS/PMDM/PMDS/PMDU/TME
          // （不含 SCE）；shpmsr/shpmer 是同一存储的 S 视图；shint/shint2 全宽。
          CSR_SHPMCR:      mhpmcr_q <= (wdata_eff & SHPMCR_WMASK) |
                                       (mhpmcr_q & ~SHPMCR_WMASK);
          CSR_SHPMSR:      mhpmsr_q <= wdata_eff;
          CSR_SHPMER:      mhpmer_q <= wdata_eff;
          CSR_SHINT:       shint_q  <= wdata_eff;
          CSR_SHINT2:      shint2_q <= wdata_eff;
          // cycle/instret 事件选择器（§3.9）：存 {OF, INH[2:0], 52'b0}，事件号
          // 固定（软件写事件号无效）。OFINT=0 时读 0、写无效 ⇒ 写侧同门控。
          // 写入即重布防：OF 位随写入值落存（写 1 只 wrap 不重报，写 0 重新布防）。
          CSR_MHPMEVENT0:  if (mxstatus_q[MX_OFINT])
                             mhpmevent0_q <= wdata_eff;
          CSR_MHPMEVENT2:  if (mxstatus_q[MX_OFINT])
                             mhpmevent2_q <= wdata_eff;
          CSR_STIMECMP:    stimecmp_q    <= wdata_eff;
          CSR_SATP: begin
            logic [3:0] md;
            md = wdata_eff[SATP_MODE_L+:4];
            // WARL（priv 1.10 §4.1.11 p88）：写入不支持的 MODE 时整笔写无效果，
            // 已存的 MODE/ASID/PPN 全部保留（不做清零）。
            if ((md == SATP_MODE_BARE) || (md == SATP_MODE_SV))
              satp_q <= {md, wdata_eff[SATP_ASID_L+:16], wdata_eff[43:0]};
          end
          CSR_MXSTATUS: begin
            logic [63:0] v;
            v = (mxstatus_q & ~MXSTATUS_WMASK) | (wdata_eff & MXSTATUS_WMASK);
            if (wdata_eff[MX_COPINSTEE] && wdata_eff[MX_CUST_ISA_EE]) begin
              v[MX_COPINSTEE] = mxstatus_q[MX_COPINSTEE];
              v[MX_CUST_ISA_EE]   = mxstatus_q[MX_CUST_ISA_EE];
            end
            v[MX_ZKTE] = 1'b1;
            mxstatus_q <= v;
          end
          CSR_MHINT:    mhint_q <= wdata_eff & MHINT_WMASK;
          // mhcr：只有 IE/DE/WA/RS/BPE/BTB/IBPE/L0BTB 可存储；WB/WBR 固定 1、
          // SCK 固定 0、其余保留位写忽略（无副作用：不真的开关 cache/预测）
          CSR_MHCR:     mhcr_q  <= wdata_eff & MHCR_WMASK;
          // mcor：操作位**写 1 启动、同拍完成并硬件清 0**（图 19.30「写的时候
          // 置高，操作完成时清 0」）⇒ 不存储，写入值以单拍脉冲从 o_mcor_pulse
          // 输出（操作瞬时完成，故脉冲在写提交后的一拍；写 0 不产生脉冲）。
          // 全宽透传：已确认位见 pkg 的 MCOR_* 常量，TLB_INV/L0BTB_INV/RAS_INV
          // 位号待原厂位图（图 19.30 错行）补录，届时只改消费者取位，不改本处。
          CSR_MCOR:     begin
                          // 操作位**写 1 启动、同拍完成并硬件清 0**（图 19.30）⇒
                          // 不存储；写入值以单拍脉冲从 o_mcor_pulse 输出。
                          mcor_pulse_q  <= wdata_eff;
                        end
          // 扩展存储面（@spec-ref spec/ip/csr.md:311；A-203 掩码）
          CSR_MCONTEXT: mcontext_q <= wdata_eff;
          CSR_MBEADDR:  mbeaddr_q  <= wdata_eff;
          CSR_MLLWP:    mllwp_q    <= wdata_eff;
          CSR_MCPER:    mcper_q    <= wdata_eff[0];
          CSR_MZONEID:  mzoneid_q  <= wdata_eff & MZONEID_WMASK;
          CSR_MLLCPID:  mllcpid_q  <= wdata_eff & MLLCPID_WMASK;
          // mccr2：只有 A-210 的可写位存储；RFE/ECCEN/TSETUP/DSETUP 由 MCCR2_RO
          // 与 L2 参数给出，写入无效
          CSR_MCCR2:    mccr2_q <= wdata_eff & MCCR2_WMASK;
          // fxcr：自有存储只留 BP16/QNANCH/BF16；RM/fflags 写穿到 fcsr 存储
          // （见 fflags_nxt/frm_nxt），FE 派生只读
          CSR_FXCR:     fxcr_q  <= wdata_eff & FXCR_STORE_WMASK;
          // 触发器组：tselect 只存 SELECT[4:0]；tdata1-3/tcontrol 全宽存储
          CSR_TSELECT:  tselect_q  <= wdata_eff & TSELECT_WMASK;
          CSR_TDATA1:   tdata1_q   <= wdata_eff & TDATA_WMASK;
          CSR_TDATA2:   tdata2_q   <= wdata_eff & TDATA_WMASK;
          CSR_TDATA3:   tdata3_q   <= wdata_eff & TDATA_WMASK;
          CSR_TCONTROL: tcontrol_q <= wdata_eff & TCONTROL_WMASK;
          CSR_SCONTEXT: scontext_q <= wdata_eff;
          // tinfo 是只读（写由 ro_c 拦下，模块级非法）
          // Cache 访问组：mcins/mcindex 全宽存储；mcdata0/1 只读（写被 ro_c 拦下）
          CSR_MCINS:    mcins_q    <= wdata_eff & MCINS_WMASK;
          CSR_MCINDEX:  mcindex_q  <= wdata_eff & MCINDEX_WMASK;
          CSR_MCDATA0, CSR_MCDATA1: ;
          CSR_MSCRATCH2: ;
          CSR_MCYCLE, CSR_SCYCLE:   mcycle_q   <= wdata_eff;
          CSR_MINSTRET, CSR_SINSTRET: minstret_q <= wdata_eff;
          default: begin
            // mhpmcounter 视图与 mhpmevent_n（[63]=OF 存独立位 hpm_of_q：
            // 写入即按写入值重布防，写 1 只 wrap 不重报、写 0 重新布防，§6）
            for (int i = 0; i < PMU_COUNTERS; i++) begin
              if ((i_commit_addr == (CSR_MHPMCOUNTER3 + 12'(i))) ||
                  (i_commit_addr == (CSR_SHPMCOUNTER3 + 12'(i))))
                hpm_q[i] <= wdata_eff;
              if (i_commit_addr == (CSR_MHPMEVENT3 + 12'(i))) begin
                mhpmevent_q[i] <= {1'b0, wdata_eff[62:60], 52'd0, wdata_eff[7:0]};
                hpm_of_q[i]    <= wdata_eff[63];
              end
            end
          end
        endcase
      end

      // ---- 计数器自增 / 溢出 ------------------------------------------
      if (mcycle_inc) mcycle_q <= mcycle_q + 64'd1;
      if (minstret_inc) minstret_q <= minstret_q + {{61{1'b0}}, i_retire_num};
      for (int i = 0; i < PMU_COUNTERS; i++) begin
        if (hpm_inc[i]) hpm_q[i] <= hpm_q[i] + 64'd1;
        if (hpm_ovf[i]) hpm_of_q[i] <= 1'b1;
      end
      // cycle/instret 溢出：OF 存 mhpmevent0_q/2_q[63]（表 15.7 映射到 scountovf）
      if (cyc_ovf) mhpmevent0_q[63] <= 1'b1;
      if (ins_ovf) mhpmevent2_q[63] <= 1'b1;
      // LCOFI 清除顺序（§6）：先清 OF（写 mhpmevent_n）再清 mip ⇒ 任一枚 mhpmevent
      // 写（0x323..0x32A 或 0x7E0/0x7E1）都清 sticky。
      if (o_lcofi) lcofi_sticky_q <= 1'b1;
      if (wr_en && (((i_commit_addr >= CSR_MHPMEVENT3) &&
                     (i_commit_addr <= CSR_MHPMEVENT_LAST)) ||
                    (i_commit_addr == CSR_MHPMEVENT0) ||
                    (i_commit_addr == CSR_MHPMEVENT2)))
        lcofi_sticky_q <= 1'b0;

      // ---- trap 进入：mepc/scause/stval 或 sepc/mcause/mtval -----------
      if (i_trap_valid) begin
        if (i_trap_to_s) begin
          // I-206：高半区 canonical VA 必须符号扩展（零扩展会把 0xFFFF_FF.. 显示成 0x0000_007F_..）。
          sepc_q   <= i_trap_pc & ~64'd1;
          scause_q <= {i_trap_intr, 58'd0, i_trap_cause};
          stval_q  <= i_trap_tval;
        end else begin
          // I-206：同 sepc，符号扩展。
          mepc_q   <= i_trap_pc & ~64'd1;
          mcause_q <= {i_trap_intr, 58'd0, i_trap_cause};
          mtval_q  <= i_trap_tval;
        end
      end
    end
  end

`ifndef SYNTHESIS
  // EXC_NONE 是哨兵值，架构上不得写入 mcause/scause。
  always_ff @(posedge clk or negedge rst_n) begin
    if (rst_n && i_trap_valid)
      assert (i_trap_cause != openpif_types_pkg::EXC_NONE)
        else $error("openpif_csr: EXC_NONE written into mcause/scause");
  end
`endif

  // ======================================================================
  // 输出
  // ======================================================================
  assign o_misa          = MISA;
  assign o_mstatus       = mstatus_read;
  assign o_mtvec         = mtvec_q;
  assign o_mepc          = mepc_q;
  assign o_mcause        = mcause_q;
  assign o_mtval         = mtval_q;
  assign o_medeleg       = {{(64-17){1'b0}}, medeleg_q};
  assign o_mideleg       = {{(64-17){1'b0}}, mideleg_q};
  assign o_mie           = {{(64-17){1'b0}}, mie_q};
  assign o_mip           = mip_now;
  assign o_mcounteren    = mcounteren_q;
  assign o_scounteren    = scounteren_q;
  // menvcfg（含 ADUE/PBMTE 供 MMU/PTW，CBZE/CBCFE/CBIE 供 CMO）
  assign o_menvcfg       = menvcfg_q;
  assign o_satp          = satp_q;
  assign o_mxstatus      = (mxstatus_q & MXSTATUS_WMASK) | MXSTATUS_RO |
                           ({{(64-2){1'b0}}, i_prv} << MX_PM_L);
  // MCPER.SPER：S 态 cache 维护指令权限位（复位 1；A-169 / spec/csr.md:309）
  assign o_mcper_sper    = mcper_q;
  assign o_mhint         = mhint_q;
  assign o_stvec         = stvec_q;
  assign o_sepc          = sepc_q;
  assign o_scause        = scause_q;
  assign o_stval         = stval_q;
  assign o_mcycle        = mcycle_q;
  assign o_minstret      = minstret_q;
  assign o_mcountinhibit = {{(64-11){1'b0}}, mcountinhibit_q};
  // fcsr 家族视图（I-143）：fcsr = {frm, fflags} 同一存储的两个投影
  assign o_fflags        = fflags_q;
  assign o_frm           = frm_q;
  // mcor 操作脉冲：写 1 后单拍高，供 BPU 清表 / L2 清（接线在 core_top，不在本模块）
  assign o_mcor_pulse    = mcor_pulse_q;

  always_comb begin
    o_state.mstatus  = mstatus_read;
    o_state.misa     = MISA;
    o_state.mtvec    = mtvec_q;
    o_state.mepc     = mepc_q;
    o_state.mcause   = mcause_q;
    o_state.mtval    = mtval_q;
    o_state.satp     = satp_q;
    o_state.mxstatus = o_mxstatus;
    o_state.mhint    = mhint_q;
  end

  // synopsys translate_off
`ifndef SYNTHESIS
  // ---- A3（I-198 常开断言）：trap 入口的 mstatus 迁移必须符合 priv spec -----------
  //   trap commit 次拍检查（M 目标陷阱；`i_trap_to_s=0`）：
  //     mstatus.MIE  == 0
  //     mstatus.MPIE == trap 前的 MIE
  //     mstatus.MPP  == trap 前的 prv（架构特权）
  //   目的：若 trap 入口没清 MIE，level 中断（`meip` 仍高）会在 handler 里被反复采信
  //   ⇒ nesting storm；那种情况是**真 RTL 缺陷**，优先级高于所有性能项。
  logic        a3_pend_q, a3_to_s_q, a3_mie_q;
  logic [1:0]  a3_prv_q;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      a3_pend_q <= 1'b0;
      a3_to_s_q <= 1'b0;
      a3_mie_q  <= 1'b0;
      a3_prv_q  <= 2'b11;
    end else begin
      a3_pend_q <= i_trap_valid;
      a3_to_s_q <= i_trap_to_s;
      a3_mie_q  <= mstatus_q[MS_MIE];
      a3_prv_q  <= i_prv;
      if (a3_pend_q && !a3_to_s_q) begin
        if (mstatus_q[MS_MIE] !== 1'b0)
          $error("[A3-mstatus] trap 次拍 MIE 未清 0（mstatus=0x%0h）", mstatus_q);
        if (mstatus_q[MS_MPIE] !== a3_mie_q)
          $error("[A3-mstatus] trap 次拍 MPIE=%b != trap 前 MIE=%b（mstatus=0x%0h）",
                 mstatus_q[MS_MPIE], a3_mie_q, mstatus_q);
        if (mstatus_q[MS_MPP_L+:2] !== a3_prv_q)
          $error("[A3-mstatus] trap 次拍 MPP=%b != trap 前 prv=%b（mstatus=0x%0h）",
                 mstatus_q[MS_MPP_L+:2], a3_prv_q, mstatus_q);
      end
    end
  end
`endif
  // synopsys translate_on

endmodule
