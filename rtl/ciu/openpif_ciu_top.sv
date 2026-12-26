// openpif_ciu_top.sv — 簇内一致性单元（CIU）：目录 + snoop 引擎 + RN/L2/AC 端口
//
// 职责
//   把 N 个 RN（各核 L1D）的 L2 侧流量汇聚到一个共享一致性点：
//     1) RN 读填充（`rn_fill_*`）   ：查目录 → 必要时 snoop 旧副本（脏行先写回 L2）
//                                     → 读 L2 → 更新目录 → 回填充数据；
//     2) RN 写独占（`rn_own_*`）    ：snoop 其余共享者 → 目录置 M → 授予独占；
//     3) RN 写回（`rn_wb_*`）       ：独立通道直通 L2，**不反标目录**（见 I-3）；
//     4) 外部 AC snoop（`ac_*`）    ：ACE 互连探针，按 ACSNOOP 译成 snoop 组，回 CR；
//     5) 目录溢出置换               ：淘汰 way 里的共享者先被失效/写回，再分配。
//
// 关键不变量
//   I-1 串行化：任一时刻只有一笔"目录事务"在飞（FILL/OWN/AC/置换），无重排、无并发
//       目录写。这是 Phase-2 第一步的排序口径（吞吐优化属后续步骤，见 ace.md §5.3）。
//   I-2 写回通道独立：`rn_wb_*` 不等待目录事务 FSM，只与 L2 写口握手；任何 snoop
//       需要 L1D 写回时，写回不会因在飞事务被阻塞（死锁证明的 R1，ace.md §6）。
//   I-3 目录不反标写回：条目可能多记已经写回/静默驱逐的副本。多记只产生多余探针；
//       漏记不可能（副本只能经本单元的 fill 产生、经本单元的 snoop 消失）。因此
//       写回路径零耦合，慵懒自愈（ace.md §4.3）。
//   I-4 本单元不做 cache-to-cache 转发：CD 恒 0，脏数据只经 L2 汇聚（U-ACE-3）。
//   I-5 FILL 的 L2 读必须晚于全部 snoop 完成 + 写回静默窗口（`wb_recent`），保证
//       读到的行已包含被探针 owner 写回的脏数据。
//
// @spec-ref spec/ip/ace.md §4（状态机/目录）、§5（消息/排序）、§6（死锁）
// @spec-ref spec/design/ace_if.md §2–§5（冻结接口）
module openpif_ciu_top
  import openpif_params_pkg::*;
  import openpif_bus_pkg::*;
  import openpif_ciu_pkg::*;
#(
    parameter int HART_N   = CIU_HART_N,
    parameter int DIR_SETS = CIU_DIR_SETS,
    parameter int DIR_WAYS = CIU_DIR_WAYS,
    parameter int HART_W   = (HART_N > 1) ? $clog2(HART_N) : 1,
    parameter int WAY_W    = (DIR_WAYS > 1) ? $clog2(DIR_WAYS) : 1
) (
    input  logic                       clk_i,
    input  logic                       rst_n_i,
    // ---- RN 读填充请求（← L1D `l2_req_*`）--------------------------------
    input  logic [HART_N-1:0]          rn_fill_req_valid_i,
    output logic [HART_N-1:0]          rn_fill_req_ready_o,
    input  logic [HART_N-1:0][PA_W-1:0] rn_fill_req_addr_i,
    // ---- RN 读填充响应（→ L1D `l2_rsp_*`；无 ready，1 拍脉冲）------------
    output logic [HART_N-1:0]          rn_fill_rsp_valid_o,
    output logic [HART_N-1:0][511:0]   rn_fill_rsp_data_o,
    output logic [HART_N-1:0][1:0]     rn_fill_rsp_err_o,
    // ---- RN 写回（← L1D `l2_wr_*`；4 × 128 bit，地址含 beat 偏移）--------
    input  logic [HART_N-1:0]          rn_wb_valid_i,
    output logic [HART_N-1:0]          rn_wb_ready_o,
    input  logic [HART_N-1:0][PA_W-1:0] rn_wb_addr_i,
    input  logic [HART_N-1:0][127:0]   rn_wb_data_i,
    // ---- RN 写独占申请（← L1D `coh_own_*`）-------------------------------
    input  logic [HART_N-1:0]          rn_own_valid_i,
    input  logic [HART_N-1:0][PA_W-1:0] rn_own_addr_i,
    output logic [HART_N-1:0]          rn_own_gnt_o,
    // ---- RN snoop 探针（→ L1D `snp_*`）-----------------------------------
    output logic [HART_N-1:0]          rn_snp_valid_o,
    input  logic [HART_N-1:0]          rn_snp_ready_i,
    output logic [PA_W-1:0]            rn_snp_addr_o,
    output logic [1:0]                 rn_snp_op_o,
    input  logic [HART_N-1:0]          rn_snp_done_i,
    input  logic [HART_N-1:0]          rn_snp_hit_i,
    output logic [HART_N-1:0]          snp_hit_o,      // 最近一组探针的命中聚合
    // ---- 本地 DVM 广播（← `openpif_ciu_dvm`；sfence.vma）------------------
    //   端口契约（v1.1.0，见 `spec/design/ace_if.md` §10）：
    //   * `dvm_req_valid_i` 电平保持到 `dvm_req_ready_o`（CIU 空闲拍受理）；
    //   * 受理后 CIU 对**全部** RN 并行广播 `rn_dvm_*`（valid 保持到 ready），
    //     各 L1D 完成后给单拍 `rn_dvm_done_i`；
    //   * 全部 done 后 CIU 回单拍 `dvm_done_o`（编码器据此释放 sfence）；
    //   * DVM 是独立目录事务种类（`CIU_TXN_DVM`）：不查目录、不访问 L2、不写目录，
    //     与 FILL/OWN/AC 共用"单事务在飞"不变量（ace.md §5.2 O-1/O-8）。
    input  logic                       dvm_req_valid_i,
    output logic                       dvm_req_ready_o,
    input  logic [1:0]                 dvm_op_i,
    input  logic [15:0]                dvm_asid_i,
    input  logic [PA_W-1:0]            dvm_va_i,
    output logic                       dvm_done_o,
    output logic [HART_N-1:0]          rn_dvm_valid_o,
    input  logic [HART_N-1:0]          rn_dvm_ready_i,
    output logic [1:0]                 rn_dvm_op_o,
    output logic [15:0]                rn_dvm_asid_o,
    output logic [PA_W-1:0]            rn_dvm_va_o,
    input  logic [HART_N-1:0]          rn_dvm_done_i,
    // ---- CD 通道（数据转发；本阶段恒空，仅接线，见 ace_if.md §7）----------
    output logic                       cd_valid_o,
    input  logic                       cd_ready_i,
    output logic [127:0]               cd_data_o,
    output logic                       cd_last_o,
    // ---- MSI 消息观测（当前事务的私有消息编码；断言/PMU 用）---------------
    output logic [3:0]                 msi_msg_o,
    // ---- L2 读口 ----------------------------------------------------------
    output logic                       mem_rd_valid_o,
    input  logic                       mem_rd_ready_i,
    output logic [PA_W-1:0]            mem_rd_addr_o,
    // ---- L2 读响应 --------------------------------------------------------
    input  logic                       mem_rsp_valid_i,
    input  logic [511:0]               mem_rsp_data_i,
    input  logic [1:0]                 mem_rsp_err_i,
    // ---- L2 写口（写回 beats）--------------------------------------------
    output logic                       mem_wr_valid_o,
    input  logic                       mem_wr_ready_i,
    output logic [PA_W-1:0]            mem_wr_addr_o,
    output logic [127:0]               mem_wr_data_o,
    // ---- 外部 AC snoop（ACE 互连 → 本簇）---------------------------------
    input  logic                       ac_valid_i,
    output logic                       ac_ready_o,
    input  logic [PA_W-1:0]            ac_addr_i,
    input  logic [3:0]                 ac_snoop_i,
    // ---- 外部 CR 响应（本簇 → 互连；CD 本阶段恒空）------------------------
    output logic                       cr_valid_o,
    input  logic                       cr_ready_i,
    output logic [BUS_ACE_RESP_W-1:0]  cr_resp_o,
    // ---- 观测/事件 --------------------------------------------------------
    output logic                       busy_o,        // 有目录事务在飞
    output logic                       dir_evict_o,   // 单拍：发生了目录置换
    output logic                       ac_unsup_o     // 单拍：收到不支持的 ACSNOOP
);

  // ---- 事务 FSM ------------------------------------------------------------
  typedef enum logic [3:0] {
    C_IDLE      = 4'd0,
    C_LOOK      = 4'd1,
    C_SNP_START = 4'd2,
    C_SNP_WAIT  = 4'd3,
    C_SETTLE    = 4'd4,
    C_MEM_REQ   = 4'd5,
    C_MEM_WAIT  = 4'd6,
    C_DIR_WR    = 4'd7,
    C_RESP      = 4'd8,
    C_DVM       = 4'd9,   // DVM 广播：对全部 RN 并行发 rn_dvm_*，等各自 done
    C_DVM_ACK   = 4'd10   // 单拍回 dvm_done_o（→ 编码器释放 sfence）
  } ciu_fsm_e;

  ciu_fsm_e          st_q;
  ciu_txn_e          kind_q;
  logic [HART_W-1:0] hart_q;
  logic [PA_W-1:0]   addr_q;
  logic [3:0]        ac_snoop_q;

  // ---- DVM 广播寄存器（CIU_TXN_DVM）---------------------------------------
  logic [1:0]        dvm_op_q;
  logic [15:0]       dvm_asid_q;
  logic [PA_W-1:0]   dvm_va_q;
  logic [HART_N-1:0] dvm_send_q;    // 尚未被 L1D 受理
  logic [HART_N-1:0] dvm_wait_q;    // 已受理、等 done
  logic [HART_N-1:0] dvm_send_d;
  logic [HART_N-1:0] dvm_wait_d;
  logic              dvm_all_done;

  // 请求仲裁（RN 优先于 AC；RN 内 round-robin）
  logic [HART_N-1:0] pend_vec;
  logic              pick_valid;
  logic [HART_W-1:0] pick_idx;
  logic              pick_is_fill;
  logic [HART_W-1:0] rr_hart_q;

  // 目录查表（组合）
  logic [PA_W-1:0]   dir_lk_addr;
  logic              dir_lk_hit;
  logic [WAY_W-1:0]  dir_lk_way;
  logic [1:0]        dir_lk_state;
  logic [HART_N-1:0] dir_lk_sharers;
  logic [WAY_W-1:0]  dir_victim_way;
  logic              dir_victim_valid;
  logic [1:0]        dir_victim_state;
  logic [HART_N-1:0] dir_victim_sharers;
  logic [PA_W-1:0]   dir_victim_addr;

  // 目录写口
  logic              dir_wr_en_o;
  logic [PA_W-1:0]   dir_wr_addr_o;
  logic [WAY_W-1:0]  dir_wr_way_o;
  logic              dir_wr_valid_o;
  logic [1:0]        dir_wr_state_o;
  logic [HART_N-1:0] dir_wr_sharers_o;

  // 决策（C_LOOK 组合）
  logic [HART_N-1:0] main_mask;
  logic [1:0]        main_op;
  logic [HART_N-1:0] vic_mask;
  logic [1:0]        vic_op;
  logic              need_victim;
  logic [HART_N-1:0] snp_mask_lat;
  logic [1:0]        snp_op_lat;
  logic [PA_W-1:0]   snp_addr_lat;

  logic              dir_we_dec;
  logic              dir_valid_dec;
  logic [1:0]        dir_state_dec;
  logic [HART_N-1:0] dir_sharers_dec;
  logic [WAY_W-1:0]  dir_way_dec;
  logic [BUS_ACE_RESP_W-1:0] cr_resp_dec;
  logic [3:0]        msi_msg_cur;   // 当前事务的 MSI 消息（coh_msg_e）

  logic              dir_we_lat;
  logic              dir_valid_lat;
  logic [1:0]        dir_state_lat;
  logic [HART_N-1:0] dir_sharers_lat;
  logic [WAY_W-1:0]  dir_way_lat;
  logic [PA_W-1:0]   dir_addr_lat;
  logic [BUS_ACE_RESP_W-1:0] cr_resp_lat;

  logic              victim_pend_q;
  logic              route_after_snp_q;   // 0 = 回 C_LOOK（victim 阶段）；1 = C_SETTLE
  logic [1:0]        settle_q;
  logic [2:0]        wb_recent_q;

  logic [511:0]      rsp_data_q;
  logic [1:0]        rsp_err_q;

  // snoop 序列器
  logic              snp_start;
  logic              snp_done;
  logic [HART_N-1:0] snp_hit;

  // 写回仲裁
  logic [HART_W-1:0] wb_sel;
  logic [HART_W-1:0] wb_rr_q;

  /* verilator lint_off UNUSEDSIGNAL */
  int idx_a;
  int idx_b;
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- 请求仲裁 ------------------------------------------------------------
  always_comb begin
    pend_vec = '0;
    for (int i = 0; i < HART_N; i++)
      pend_vec[i] = rn_fill_req_valid_i[i] | rn_own_valid_i[i];

    pick_valid   = 1'b0;
    pick_idx     = '0;
    pick_is_fill = 1'b0;
    for (int k = 0; k < HART_N; k++) begin
      idx_a = (int'(rr_hart_q) + k) % HART_N;
      if (!pick_valid && pend_vec[idx_a]) begin
        pick_valid   = 1'b1;
        pick_idx     = HART_W'(idx_a);
        pick_is_fill = rn_fill_req_valid_i[idx_a];
      end
    end
  end

  always_comb begin
    rn_fill_req_ready_o = '0;
    if ((st_q == C_IDLE) && pick_valid && pick_is_fill && !dvm_req_valid_i)
      rn_fill_req_ready_o[pick_idx] = 1'b1;
  end

  // DVM 优先于 RN/AC（sfence 是屏障，迟一拍会拖住整条流水）；同一拍不会再有别的
  // 事务被受理：fill ready 与 ac_ready 都被 `dvm_req_valid_i` 门掉。
  assign dvm_req_ready_o = (st_q == C_IDLE);
  assign ac_ready_o  = (st_q == C_IDLE) && !pick_valid && !dvm_req_valid_i;
  assign dir_lk_addr = addr_q;

  // ---- C_LOOK 决策（MSI 消息层）--------------------------------------------
  //   每个事务先被译成一条**内部 MSI 消息**（`openpif_bus_pkg::coh_msg_e`，本仓私有
  //   编码），再由消息决定"探针打谁、发什么 snoop op"；目录下一状态与 CR 响应仍由
  //   事务种类给出（目录三态见 ace.md §4.1）。
  //
  //   写策略 = **写无效（Write-Invalidate）**：任何写类事件（RN 的 OWN 升级、AC 的
  //   MakeUnique / MakeInvalid / CleanUnique / Evict）都只让其它副本失效，或"先清回
  //   L2 再失效/保留"。写更新（Write-Update 广播新数据）本阶段**不做**：它需要 CD
  //   数据通道与"谁的副本被更新"的责任位，而 §6.3 已定转发抑制（PassDirty=0、
  //   CD 恒空）；等价效果由 `CLEAN`/`CLEAN_INVAL` 经 L2 汇聚达成
  //   （脏数据只走 L1D→L2→读者，读者见 L2 的新值）。
  //
  //   AC 的 ReadUnique 在本簇按"失效类"处理（PassDirty=0、数据不回传）：外部副本的
  //   数据由互连从 L2 取，本簇只保证失效后不再有副本（ace_if.md §7 冻结表）。
  always_comb begin
    logic [HART_N-1:0] req_bit;
    logic [HART_N-1:0] sh_wo_req;
    logic [HART_N-1:0] snp_target;
    logic              hit_m;

    req_bit = '0;
    req_bit[hart_q] = (kind_q != CIU_TXN_AC);
    sh_wo_req = dir_lk_sharers & ~req_bit;
    hit_m     = dir_lk_hit && (dir_lk_state == 2'(CIU_ST_M));
    // 探针目标：RN 事件去掉发起者自己（ace.md §6 R7 禁自探针）；AC 无发起者。
    snp_target = (kind_q == CIU_TXN_AC) ? dir_lk_sharers : sh_wo_req;

    main_mask       = '0;
    main_op         = 2'(CIU_SNP_INVAL);
    vic_mask        = '0;
    vic_op          = 2'(CIU_SNP_INVAL);
    need_victim     = 1'b0;
    dir_we_dec      = 1'b0;
    dir_valid_dec   = 1'b1;
    dir_state_dec   = 2'(CIU_ST_I);
    dir_sharers_dec = '0;
    dir_way_dec     = dir_lk_way;
    cr_resp_dec     = '0;
    msi_msg_cur     = 4'(COH_MSG_PROBE);

    // ---- 1) 事务 → MSI 消息 ----
    unique case (kind_q)
      CIU_TXN_FILL: begin
        // 读填充遇到脏 owner：按 ace.md §4.1 转移表 "CLEAN_INVAL → S{req}"——脏数据
        // 清回 L2 后 owner **失去副本**（目录随后只记 req）。若改用 CLEAN（保留
        // owner 的副本），目录就会漏记该副本，违反"多记安全、漏记不可能"不变量。
        msi_msg_cur = (hit_m && (sh_wo_req != '0))
                      ? 4'(COH_MSG_CLEAN_UNIQUE) : 4'(COH_MSG_REQ_SHARED);
      end
      CIU_TXN_OWN: begin
        if (hit_m && (sh_wo_req != '0))           msi_msg_cur = 4'(COH_MSG_CLEAN_UNIQUE);
        else if (dir_lk_hit && (sh_wo_req != '0)) msi_msg_cur = 4'(COH_MSG_MAKE_UNIQUE);
        else                                      msi_msg_cur = 4'(COH_MSG_REQ_UNIQUE);
      end
      CIU_TXN_DVM: msi_msg_cur = 4'(COH_MSG_DVM);
      default: begin  // CIU_TXN_AC
        unique case (ac_snoop_q)
          ACE_SNOOP_MAKE_INVALID,
          ACE_SNOOP_CLEAN_INVALID,
          ACE_SNOOP_READ_UNIQUE:   msi_msg_cur = 4'(COH_MSG_MAKE_INVALID);
          ACE_SNOOP_MAKE_UNIQUE:   msi_msg_cur = 4'(COH_MSG_MAKE_UNIQUE);
          ACE_SNOOP_CLEAN_UNIQUE:  msi_msg_cur = 4'(COH_MSG_CLEAN_UNIQUE);
          ACE_SNOOP_EVICT:         msi_msg_cur = 4'(COH_MSG_EVICT);
          ACE_SNOOP_READ_SHARED,
          ACE_SNOOP_READ_NOT_SHDIRTY,
          ACE_SNOOP_READ_CLEAN,
          ACE_SNOOP_READ_ONCE,
          ACE_SNOOP_CLEAN_SHARED:  msi_msg_cur = 4'(COH_MSG_CLEAN_SHARED);
          default:                 msi_msg_cur = 4'(COH_MSG_PROBE);  // DVM/未编码
        endcase
      end
    endcase

    // ---- 2) 消息 → 探针组 ----
    unique case (msi_msg_cur)
      COH_MSG_CLEAN_SHARED: begin       // 读共享 / 写更新到 L2：脏副本清回、行保留
        if (hit_m) begin
          main_mask = snp_target;
          main_op   = 2'(CIU_SNP_CLEAN);
        end
      end
      COH_MSG_MAKE_UNIQUE: begin        // 升级独占：其它 clean 副本直接失效
        if (dir_lk_hit) begin
          main_mask = snp_target;
          main_op   = hit_m ? 2'(CIU_SNP_CLEAN_INVAL) : 2'(CIU_SNP_INVAL);
        end
      end
      COH_MSG_CLEAN_UNIQUE: begin       // 取走独占：脏 owner 先清回再失效
        if (dir_lk_hit) begin
          main_mask = snp_target;
          main_op   = hit_m ? 2'(CIU_SNP_CLEAN_INVAL) : 2'(CIU_SNP_INVAL);
        end
      end
      COH_MSG_MAKE_INVALID,
      COH_MSG_EVICT: begin              // 无数据失效（脏行仍需先写回 L2）
        if (dir_lk_hit) begin
          main_mask = snp_target;
          main_op   = hit_m ? 2'(CIU_SNP_CLEAN_INVAL) : 2'(CIU_SNP_INVAL);
        end
      end
      default: ;                        // REQ_SHARED / REQ_UNIQUE / DVM：无需探针
    endcase

    // ---- 3) 目录下一状态 / CR 响应 ----
    case (kind_q)
      CIU_TXN_FILL: begin
        need_victim = !dir_lk_hit && dir_victim_valid &&
                      (dir_victim_sharers != '0);
        vic_mask    = dir_victim_sharers;
        vic_op      = (dir_victim_state == 2'(CIU_ST_M))
                      ? 2'(CIU_SNP_CLEAN_INVAL) : 2'(CIU_SNP_INVAL);
        dir_we_dec      = 1'b1;
        dir_valid_dec   = 1'b1;
        dir_state_dec   = 2'(CIU_ST_S);
        dir_sharers_dec = dir_lk_hit
                          ? ((dir_lk_state == 2'(CIU_ST_M))
                             ? req_bit : (dir_lk_sharers | req_bit))
                          : req_bit;
        dir_way_dec     = dir_lk_hit ? dir_lk_way : dir_victim_way;
      end
      CIU_TXN_OWN: begin
        need_victim = !dir_lk_hit && dir_victim_valid &&
                      (dir_victim_sharers != '0);
        vic_mask    = dir_victim_sharers;
        vic_op      = (dir_victim_state == 2'(CIU_ST_M))
                      ? 2'(CIU_SNP_CLEAN_INVAL) : 2'(CIU_SNP_INVAL);
        dir_we_dec      = 1'b1;
        dir_valid_dec   = 1'b1;
        dir_state_dec   = 2'(CIU_ST_M);
        dir_sharers_dec = req_bit;
        dir_way_dec     = dir_lk_hit ? dir_lk_way : dir_victim_way;
      end
      CIU_TXN_AC: begin
        case (msi_msg_cur)
          COH_MSG_MAKE_INVALID,
          COH_MSG_EVICT,
          COH_MSG_MAKE_UNIQUE,
          COH_MSG_CLEAN_UNIQUE: begin
            cr_resp_dec = {1'b0, 1'b0, 1'b0, 1'b0, 1'b0};   // shared=0
            if (dir_lk_hit) begin
              dir_we_dec    = 1'b1;
              dir_valid_dec = 1'b0;
              dir_way_dec   = dir_lk_way;
            end
          end
          COH_MSG_CLEAN_SHARED: begin
            cr_resp_dec = {1'b0, 1'b0, 1'b0, 1'b0, 1'b1};   // shared=1
            if (dir_lk_hit && hit_m) begin
              dir_we_dec      = 1'b1;
              dir_valid_dec   = 1'b1;
              dir_state_dec   = 2'(CIU_ST_S);
              dir_sharers_dec = dir_lk_sharers;
              dir_way_dec     = dir_lk_way;
            end
          end
          default: cr_resp_dec = {1'b0, 1'b0, 1'b1, 1'b0, 1'b0}; // DVM/未编码
        endcase
      end
      default: ;  // CIU_TXN_DVM：不查/不写目录
    endcase
  end

  // ---- 状态机 --------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      st_q              <= C_IDLE;
      kind_q            <= CIU_TXN_FILL;
      hart_q            <= '0;
      addr_q            <= '0;
      ac_snoop_q        <= '0;
      rr_hart_q         <= '0;
      victim_pend_q     <= 1'b0;
      route_after_snp_q <= 1'b1;
      settle_q          <= '0;
      wb_recent_q       <= '0;
      rsp_data_q        <= '0;
      rsp_err_q         <= '0;
      snp_mask_lat      <= '0;
      snp_op_lat        <= 2'(CIU_SNP_INVAL);
      snp_addr_lat      <= '0;
      dir_we_lat        <= 1'b0;
      dir_valid_lat     <= 1'b0;
      dir_state_lat     <= 2'(CIU_ST_I);
      dir_sharers_lat   <= '0;
      dir_way_lat       <= '0;
      dir_addr_lat      <= '0;
      cr_resp_lat       <= '0;
      dvm_op_q          <= 2'(CIU_DVM_ALL);
      dvm_asid_q        <= '0;
      dvm_va_q          <= '0;
      dvm_send_q        <= '0;
      dvm_wait_q        <= '0;
    end else begin
      // 写回静默窗口：任一写回 beat 被 L2 接收后 4 拍内不允许发 FILL 读。
      if (mem_wr_valid_o && mem_wr_ready_i) wb_recent_q <= 3'd4;
      else if (wb_recent_q != 3'd0)          wb_recent_q <= wb_recent_q - 3'd1;

      case (st_q)
        C_IDLE: begin
          if (dvm_req_valid_i) begin
            // DVM 优先：不查目录、不访问 L2；广播给全部 RN 后回 done。
            kind_q     <= CIU_TXN_DVM;
            hart_q     <= '0;
            addr_q     <= '0;
            ac_snoop_q <= '0;
            dvm_op_q   <= dvm_op_i;
            dvm_asid_q <= dvm_asid_i;
            dvm_va_q   <= dvm_va_i;
            dvm_send_q <= {HART_N{1'b1}};
            dvm_wait_q <= '0;
            st_q       <= C_DVM;
          end else if (pick_valid) begin
            kind_q     <= pick_is_fill ? CIU_TXN_FILL : CIU_TXN_OWN;
            hart_q     <= pick_idx;
            addr_q     <= pick_is_fill ? rn_fill_req_addr_i[pick_idx]
                                       : rn_own_addr_i[pick_idx];
            victim_pend_q <= 1'b0;
            rr_hart_q  <= (pick_idx == HART_W'(HART_N - 1)) ? '0
                                                            : (pick_idx + HART_W'(1));
            st_q       <= C_LOOK;
          end else if (ac_valid_i) begin
            kind_q     <= CIU_TXN_AC;
            hart_q     <= '0;
            addr_q     <= ac_addr_i;
            ac_snoop_q <= ac_snoop_i;
            victim_pend_q <= 1'b0;
            st_q       <= C_LOOK;
          end
        end

        C_LOOK: begin
          if (need_victim && !victim_pend_q) begin
            // 置换候选先探针失效/写回，完成后回本状态处理主线。
            victim_pend_q     <= 1'b1;
            snp_mask_lat      <= vic_mask;
            snp_op_lat        <= vic_op;
            snp_addr_lat      <= dir_victim_addr;
            route_after_snp_q <= 1'b0;
            st_q              <= C_SNP_START;
          end else if (main_mask != '0) begin
            snp_mask_lat      <= main_mask;
            snp_op_lat        <= main_op;
            snp_addr_lat      <= addr_q;
            route_after_snp_q <= 1'b1;
            st_q              <= C_SNP_START;
          end else begin
            settle_q        <= 2'd2;
            dir_we_lat      <= dir_we_dec;
            dir_valid_lat   <= dir_valid_dec;
            dir_state_lat   <= dir_state_dec;
            dir_sharers_lat <= dir_sharers_dec;
            dir_way_lat     <= dir_way_dec;
            dir_addr_lat    <= addr_q;
            cr_resp_lat     <= cr_resp_dec;
            st_q            <= C_SETTLE;
          end
        end

        C_SNP_START: begin
          st_q <= C_SNP_WAIT;
        end

        C_SNP_WAIT: begin
          if (snp_done) begin
            st_q <= route_after_snp_q ? C_SETTLE : C_LOOK;
            settle_q        <= 2'd2;
            dir_we_lat      <= dir_we_dec;
            dir_valid_lat   <= dir_valid_dec;
            dir_state_lat   <= dir_state_dec;
            dir_sharers_lat <= dir_sharers_dec;
            dir_way_lat     <= dir_way_dec;
            dir_addr_lat    <= addr_q;
            cr_resp_lat     <= cr_resp_dec;
          end
        end

        C_SETTLE: begin
          if ((settle_q != 2'd0) || (wb_recent_q != 3'd0)) begin
            if (settle_q != 2'd0) settle_q <= settle_q - 2'd1;
          end else if (kind_q == CIU_TXN_FILL) begin
            st_q <= C_MEM_REQ;
          end else begin
            st_q <= C_DIR_WR;
          end
        end

        C_MEM_REQ: begin
          if (mem_rd_ready_i) st_q <= C_MEM_WAIT;
        end

        C_MEM_WAIT: begin
          if (mem_rsp_valid_i) begin
            rsp_data_q <= mem_rsp_data_i;
            rsp_err_q  <= mem_rsp_err_i;
            st_q       <= C_DIR_WR;
          end
        end

        C_DIR_WR: begin
          st_q <= C_RESP;
        end

        C_RESP: begin
          if ((kind_q == CIU_TXN_AC) && !cr_ready_i) begin
            st_q <= C_RESP;
          end else begin
            st_q <= C_IDLE;
          end
        end

        C_DVM: begin
          dvm_send_q <= dvm_send_d;
          dvm_wait_q <= dvm_wait_d;
          if (dvm_all_done) st_q <= C_DVM_ACK;
        end

        C_DVM_ACK: begin
          // 单拍完成回执：编码器据此释放 sfence；QUIET 由编码器负责。
          st_q <= C_IDLE;
        end

        default: st_q <= C_IDLE;
      endcase
    end
  end

  // ---- 组合输出 ------------------------------------------------------------
  assign snp_start = (st_q == C_SNP_START);

  // ---- DVM 广播跟踪（C_DVM）------------------------------------------------
  //   与 snoop 序列器同口径：`rn_dvm_valid_o` 保持到 ready；握手后该 hart 进入
  //   "等 done"；全部 hart 完成 ⇒ `dvm_all_done` ⇒ C_DVM_ACK 单拍回执。
  always_comb begin
    dvm_send_d = dvm_send_q & ~rn_dvm_ready_i;
    dvm_wait_d = (dvm_wait_q | (dvm_send_q & rn_dvm_ready_i)) & ~rn_dvm_done_i;
    dvm_all_done = (dvm_send_d == '0) && (dvm_wait_d == '0);
  end

  assign rn_dvm_valid_o = dvm_send_q;
  assign rn_dvm_op_o    = dvm_op_q;
  assign rn_dvm_asid_o  = dvm_asid_q;
  assign rn_dvm_va_o    = dvm_va_q;
  assign dvm_done_o     = (st_q == C_DVM_ACK);

  // CD 通道本阶段恒空（不做 cache-to-cache 转发；ace.md §6.3 转发抑制）。
  assign cd_valid_o = 1'b0;
  assign cd_data_o  = '0;
  assign cd_last_o  = 1'b0;
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_cd_ready;
  assign unused_cd_ready = cd_ready_i;
  /* verilator lint_on UNUSEDSIGNAL */

  assign msi_msg_o = msi_msg_cur;

  assign mem_rd_valid_o = (st_q == C_MEM_REQ);
  assign mem_rd_addr_o  = {addr_q[PA_W-1:6], 6'd0};

  assign dir_evict_o = (st_q == C_LOOK) && need_victim && !victim_pend_q;

  assign dir_wr_en_o      = (st_q == C_DIR_WR) && dir_we_lat;
  assign dir_wr_addr_o    = dir_addr_lat;
  assign dir_wr_way_o     = dir_way_lat;
  assign dir_wr_valid_o   = dir_valid_lat;
  assign dir_wr_state_o   = dir_state_lat;
  assign dir_wr_sharers_o = dir_sharers_lat;

  always_comb begin
    rn_fill_rsp_valid_o = '0;
    rn_fill_rsp_data_o  = '0;
    rn_fill_rsp_err_o   = '0;
    rn_own_gnt_o        = '0;
    cr_valid_o          = 1'b0;
    cr_resp_o           = '0;
    ac_unsup_o          = 1'b0;
    if (st_q == C_RESP) begin
      if (kind_q == CIU_TXN_FILL) begin
        rn_fill_rsp_valid_o[hart_q] = 1'b1;
        rn_fill_rsp_data_o[hart_q]  = rsp_data_q;
        rn_fill_rsp_err_o[hart_q]   = rsp_err_q;
      end else if (kind_q == CIU_TXN_OWN) begin
        rn_own_gnt_o[hart_q] = 1'b1;
      end else begin
        cr_valid_o = 1'b1;
        cr_resp_o  = cr_resp_lat;
        ac_unsup_o = cr_resp_lat[2];
      end
    end
  end

  assign busy_o    = (st_q != C_IDLE);
  assign snp_hit_o = snp_hit;

`ifndef SYNTHESIS
  // DVM 事务不查目录、不访问 L2（ace.md §6.4：DVM 只碰 L1D）
  /* verilator lint_off SYNCASYNCNET */
  always_ff @(posedge clk_i) begin
    if (rst_n_i && (st_q == C_DVM) && (mem_rd_valid_o || dir_wr_en_o))
      $error("ciu: DVM transaction touched L2/directory");
  end
  /* verilator lint_on SYNCASYNCNET */
`endif


  // ---- 写回通道（独立于事务 FSM）-------------------------------------------
  always_comb begin
    wb_sel         = '0;
    mem_wr_valid_o = 1'b0;
    for (int k = 0; k < HART_N; k++) begin
      idx_b = (int'(wb_rr_q) + k) % HART_N;
      if (!mem_wr_valid_o && rn_wb_valid_i[idx_b]) begin
        mem_wr_valid_o = 1'b1;
        wb_sel         = HART_W'(idx_b);
      end
    end
    mem_wr_addr_o = rn_wb_addr_i[wb_sel];
    mem_wr_data_o = rn_wb_data_i[wb_sel];
    for (int i = 0; i < HART_N; i++)
      rn_wb_ready_o[i] = mem_wr_ready_i && mem_wr_valid_o &&
                         (wb_sel == HART_W'(i));
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      wb_rr_q <= '0;
    end else if (mem_wr_valid_o && mem_wr_ready_i) begin
      wb_rr_q <= (wb_sel == HART_W'(HART_N - 1)) ? '0 : (wb_sel + HART_W'(1));
    end
  end

  // ---- 子模块 --------------------------------------------------------------
  openpif_ciu_dir #(
      .HART_N (HART_N),
      .SETS   (DIR_SETS),
      .WAYS   (DIR_WAYS)
  ) u_dir (
      .clk_i            (clk_i),
      .rst_n_i          (rst_n_i),
      .lk_addr_i        (dir_lk_addr),
      .lk_hit_o         (dir_lk_hit),
      .lk_way_o         (dir_lk_way),
      .lk_state_o       (dir_lk_state),
      .lk_sharers_o     (dir_lk_sharers),
      .victim_way_o     (dir_victim_way),
      .victim_valid_o   (dir_victim_valid),
      .victim_state_o   (dir_victim_state),
      .victim_sharers_o (dir_victim_sharers),
      .victim_addr_o    (dir_victim_addr),
      .wr_en_i          (dir_wr_en_o),
      .wr_addr_i        (dir_wr_addr_o),
      .wr_way_i         (dir_wr_way_o),
      .wr_valid_i       (dir_wr_valid_o),
      .wr_state_i       (dir_wr_state_o),
      .wr_sharers_i     (dir_wr_sharers_o)
  );

  openpif_ciu_snoop #(
      .HART_N (HART_N)
  ) u_snoop (
      .clk_i       (clk_i),
      .rst_n_i     (rst_n_i),
      .start_i     (snp_start),
      .addr_i      (snp_addr_lat),
      .op_i        (snp_op_lat),
      .mask_i      (snp_mask_lat),
      .snp_valid_o (rn_snp_valid_o),
      .snp_ready_i (rn_snp_ready_i),
      .snp_addr_o  (rn_snp_addr_o),
      .snp_op_o    (rn_snp_op_o),
      .snp_done_i  (rn_snp_done_i),
      .snp_hit_i   (rn_snp_hit_i),
      .busy_o      (),
      .done_o      (snp_done),
      .hit_o       (snp_hit)
  );

endmodule
