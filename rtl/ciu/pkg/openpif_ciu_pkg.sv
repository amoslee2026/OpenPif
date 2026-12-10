// openpif_ciu_pkg.sv — CIU（簇内一致性单元）Phase-2 类型/常量（唯一出处）
//
// 职责
//   冻结 `openpif_ciu_*` 的目录状态编码、snoop 操作编码与事务种类编码。端口级拍语义
//   见 `spec/design/ace_if.md`；协议/状态机/死锁论证见 `spec/ip/ace.md` §4–§6。
//
// 口径
//   * 目录三态 I/S/M：MESI 的 M/S/I 子集（E 与 MOESI 的 O 本阶段不实现，理由见
//     `spec/ip/ace.md` §4.1）。M 蕴含"唯一持有者可能为脏"，脏数据只经 L2 汇聚，
//     不做 cache-to-cache 转发（CD 通道恒空，U-ACE-3 允许）。
//   * snoop 操作是三值语义（失效/清并保留/清后失效），与 ACE ACSNOOP 的映射在
//     `openpif_ciu_top` 的 AC 译码处；MSI 消息层（下一阶段）直接复用这三个操作。
//
// @spec-ref spec/ip/ace.md §4（状态机/目录）、§5（消息分类）、§6（死锁）
// @spec-ref spec/design/ace_if.md §2（类型）
package openpif_ciu_pkg;
  import openpif_params_pkg::*;
  import openpif_bus_pkg::*;

  // 目录几何：256 组 × 4 路 = 1024 行（64 B 行 ⇒ 跟踪 64 KiB 足迹）。
  localparam int CIU_DIR_SETS = 256;
  localparam int CIU_DIR_WAYS = 4;
  // 共享者位图宽度（1–4 hart，与 BUS_COH_MAX_HARTS 同源）。
  localparam int CIU_HART_N   = BUS_COH_MAX_HARTS;
  // 目录索引位宽：index = PA[IDX_W+5:6]（64 B 行）。
  localparam int CIU_IDX_W    = $clog2(CIU_DIR_SETS);

  // ---- 目录行状态 ---------------------------------------------------------
  typedef enum logic [1:0] {
    CIU_ST_I = 2'd0,   // Invalid：无 L1D 副本
    CIU_ST_S = 2'd1,   // Shared：1..N 个 clean 副本
    CIU_ST_M = 2'd2    // Modified：恰 1 个副本，可能脏（写独占已授予）
  } ciu_state_e;

  // ---- L1D snoop 操作（冻结给 AceMsi 复用）--------------------------------
  //   INVAL       ：行失效，不写回（只能用于目录确认该副本为 clean 的场合）
  //   CLEAN       ：脏行写回 L2，行保留（→ Shared）
  //   CLEAN_INVAL ：脏行写回 L2，随后失效
  //   2'd3 保留（Phase-3 可扩 PROBE/EVICT 语义）
  typedef enum logic [1:0] {
    CIU_SNP_INVAL       = 2'd0,
    CIU_SNP_CLEAN       = 2'd1,
    CIU_SNP_CLEAN_INVAL = 2'd2
  } ciu_snp_op_e;

  // ---- CIU 事务种类 -------------------------------------------------------
  typedef enum logic [1:0] {
    CIU_TXN_FILL = 2'd0,   // RN 读填充：分配/加共享者 + L2 读
    CIU_TXN_OWN  = 2'd1,   // RN 写独占：snoop 其余共享者 → 授予行独占
    CIU_TXN_AC   = 2'd2,   // 外部 AC snoop（ACE 互连）
    CIU_TXN_DVM  = 2'd3    // 本地 DVM 广播（sfence.vma；无目录/无 L2 访问）
  } ciu_txn_e;

  // ---- DVM 消息（sfence.vma 广播的最小集）----------------------------------
  //   Phase-2 第二步只做"让本簇 L1D 丢弃可能受地址翻译变化影响的副本"：
  //     ALL  ：sfence.vma x0, x0（整地址空间）
  //     ASID ：sfence.vma x0, rs2（按 ASID；rs2≠x0）
  //     VA   ：sfence.vma rs1, rs2（按 VA；rs1≠x0）
  //   L1D 的 tag 行没有 ASID/VA 字段（I-1 VIPT、tag={PA[39:12],state,dirty,lock}），
  //   因此三种粒度都落成**整表 clean+invalidate**（保守超集，见 ace.md §6.4）。
  typedef enum logic [1:0] {
    CIU_DVM_ALL  = 2'd0,
    CIU_DVM_ASID = 2'd1,
    CIU_DVM_VA   = 2'd2
  } ciu_dvm_op_e;

  // 目录三态 → 对外 E/S/M 口径（PMU/调试用；与 openpif_bus_pkg 同义）。
  function automatic logic [1:0] ciu_state_to_esm(input ciu_state_e s);
    unique case (s)
      CIU_ST_S: return 2'd1;   // S
      CIU_ST_M: return 2'd3;   // M
      default:  return 2'd0;   // I
    endcase
  endfunction

endpackage
