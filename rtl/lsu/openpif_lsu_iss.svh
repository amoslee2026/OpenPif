// =============================================================================
// openpif_lsu_iss.svh — 发射序号/类型译码/replay 候选/AGU 输入
//
// 本文件是 openpif_lsu.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：程序序号分配、发射类型译码、replay 候选、AGU 输入与 VA 侧 PMA 译码
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §3 §7
// @agent-caution seq 必须是程序序（见文件头 I-30）；改序会破坏 store 转发与 drain 顺序
// =============================================================================
  // =====================================================================
  // 序号分配（单调；lane1 = lane0+1）
  // =====================================================================
  // 程序序号 = {头回卷计数, ROB 头扩展} + (本 op 的 rob_tag 相对 head 的前向距离)。
  // 发射拍 op 一定还在 ROB 里（执行早于退休），该距离落在 [0, ROB_ENTRIES)；
  // 但 LSU 内真正的比较距离**不是** ROB 深度：committed 未 drain 的 SQ 项带着
  // 冻结的 seq 滞留，而 head 继续前进（见 openpif_lsu_pkg::SEQ_W 的 @spec-invariant
  // (I-172)，实测滞留距离 569）。半窗取 2^(SEQ_W-1) = 32768，覆盖该结构上界。
  logic [SEQ_W-1:0] po0, po1;
  localparam int PO_EP_W = SEQ_W - 9;   // epoch 位宽（覆盖 head 9 bit 之外的进位）
  logic [PO_EP_W-1:0] po_ep_q;     // ROB head 9 bit 计数的回卷次数（=> SEQ_W 位程序序）
  logic [PO_EP_W-1:0] po_ep_c;     // 与"当前 head"同拍的组合回卷计数（见下）
  logic [8:0]       po_head_prev_q;
  // 先做 **8 bit** 取模减法（距离 0..255），再零扩展加到头上。若把减法直接放进
  // 9 bit 上下文，差值会按 mod 512 计算（tag=30、head=200 得 342 而非 86），
  // seq 排序随即出错（I-30 第二处）。差式已并入 `lsu_po_seq()`（包内先做 8 bit
  // 取模差，等价口径），po0/po1/ead_wr_seq/flush_seq 四处统一调用。
  // 头计数只有 9 bit（mod 512），跨过 512 边界的两个 seq 会相差约 500 而判反方向
  // （I-30 第三处）。在本模块观测头回卷并累计 epoch，得到 SEQ_W 位（mod 2^SEQ_W）
  // 的程序序；epoch 必须足够宽，使「SQ 项滞留距离」（I-172）落在半窗内。
  // 回卷判据只对**真回卷**成立：`rob_head_ext_i` 单调（openpif_rob 的 head_q 只做
  // head_q+commit_n，flush 只改 tail_q，head 仅在复位清零），因此"变小"只可能是
  // 9 bit 回卷；mispredict/full-flush 不会把 head 回退 ⇒ 不会误加 epoch。
  // 回卷计数必须与**当前 head** 同拍生效：若用寄存器版（晚一拍）组合进 po_base，
  // head 刚回卷的那一拍会出现 base 比真实值小 512，恰好使该拍发射的 store/load
  // 的 seq 相差 512（I-30 实测：store tag7 seq=519、load tag16 seq=16，转发判反）。
  // 因此 po_base 用组合计数 `po_ep_c`，寄存器只负责跨拍累积。
  assign po_ep_c  = po_ep_q + PO_EP_W'(rob_head_ext_i < po_head_prev_q);
  assign po_base  = {po_ep_c, rob_head_ext_i};
  // D-1：与 `po0/po1` **同一个** po_base 与同一个差式（`lsu_po_seq`，唯一公式）——
  //   单一真源，机检见 core 断言
  assign ead_wr_seq = lsu_po_seq(po_base, rob_head_ext_i[ROB_W-1:0], ead_wr_rt_i);
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      po_ep_q       <= '0;
      po_head_prev_q <= '0;
    end else begin
      po_head_prev_q <= rob_head_ext_i;
      po_ep_q        <= po_ep_c;
    end
  end
  // ---------------------------------------------------------------------------
  // I-172 年龄护栏（结构性上界；与 lsu_pkg 的 @spec-invariant 同源）
  //   老化比较 `lsu_is_older(sq_seq, ld_seq)` 只在真实程序序距离 < 2^(SEQ_W-1) 时正确。
  //   SQ 项一旦 committed 但未 drain（MMIO/慢写/写在 miss 后面），其 seq 冻结、head
  //   继续前进 ⇒ 距离（= po_base − oldest_sq_seq + 本 op 相对 head 的偏移）**没有
  //   ROB 深度上界**。仅加宽 SEQ_W 只是把阈值推远，不是有界。
  //   护栏：当最老 committed 未 drain 的 SQ 项（drain 保序 ⇒ 就是 drain 候选
  //   `sq_dr_entry`）落后 head 超过 3/4 半窗时，禁止任何 load 在 M1 完成/转发（改为
  //   重发等该 store），并禁止注入 AMO。于是任何被**采信**的比较都满足
  //     distance <= 3/4·Half + ROB_INFLIGHT_MAX = 24576+128 = 24704 < 32768 = Half
  //   （@SEQ_W=16），模差不跨半窗界。释放条件：该 store drain 完成（sq_dr_v 指向
  //   下一项且年龄回落）或它被 flush 清掉 —— 两种情况都会让年龄自动回落。
  // ---------------------------------------------------------------------------
  localparam int I172_HALF  = 1 << (SEQ_W - 1);        // 半窗 32768
  localparam int I172_GUARD = (I172_HALF * 3) / 4;     // 3/4 半窗 24576
  logic [SEQ_W-1:0] i172_sq_age;
  logic             i172_guard_q, i172_zone;
  logic             i172_guard;
  // drain 候选 = 最老 committed 且未 wb_ack 的项（SQ 的 dr_valid/dr_entry）
  assign i172_sq_age = po_base - sq_dr_entry.seq;
  // 危险区：该滞留项"确实落在 head 之后 3/4~1 半窗"（模差 < 半窗才可能真是"更老"；
  // 模差 >= 半窗在真核里不可能出现 —— 已提交项的分配位置必在 head 之前）。
  assign i172_zone   = sq_dr_v && (i172_sq_age >= SEQ_W'(I172_GUARD)) &&
                                   (i172_sq_age <  SEQ_W'(I172_HALF));
  // 粘住：进入危险区后一直保持，直到该 store drain 完成（sq_dr_v 撤）或换到更年轻的
  // 候选（年龄回落到 3/4 半窗以下）。这样即使年龄继续长过半窗也不会"解除"护栏。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i)                    i172_guard_q <= 1'b0;
    else if (!sq_dr_v)               i172_guard_q <= 1'b0;
    else if (i172_zone)              i172_guard_q <= 1'b1;
    else if (i172_sq_age < SEQ_W'(I172_GUARD)) i172_guard_q <= 1'b0;
  end
  assign i172_guard = i172_guard_q || i172_zone;   // 组合口径，进入当拍即生效

  // D-1：程序序键全部走 `lsu_pkg.lsu_po_seq()`（唯一公式）；`po_d0/po_d1` 已并入
  //   函数实参，包外不再出现手写差式。
  assign po0     = lsu_po_seq(po_base, rob_head_ext_i[ROB_W-1:0], issue_uop_i[0].rob_tag);
  assign po1     = lsu_po_seq(po_base, rob_head_ext_i[ROB_W-1:0], issue_uop_i[1].rob_tag);
  assign seq0 = po0;
  assign seq1 = po1;
  // D-1 观测口：core_top 的同源审计拷贝对账用（见 `g_so_ead` 的逐拍断言）
  assign po_base_o = po_base;
  assign ead_seq_o = ead_wr_seq;


  // =====================================================================
  // 发射类型译码（AMO 按 store 类处理；见模块头 @agent-caution）
  // =====================================================================
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      u_is_amo[l]   = (issue_uop_i[l].amo_op != AMO_NONE);
      u_is_sc[l]    = (issue_uop_i[l].amo_op == AMO_SC);
      u_is_lr[l]    = (issue_uop_i[l].amo_op == AMO_LR);
      u_is_rmw[l]   = u_is_amo[l] && !u_is_lr[l] && !u_is_sc[l];
      // LOAD-FP / STORE-FP 的 opcode 判定（`uop_t` 无 is_fp 字段，与 rename 的
      // `dst_is_fp` 同口径）；宽度仍由 decode 保证（flw=W、fld=D）
      u_is_fp[l]    = issue_uop_i[l].is_fp;   // decode 打标（I-10c）
      // LR 走 load 通路（返回值 + LQ/replay），AMO/SC 走 store 通路（SQ + 独占）
      u_is_store[l] = issue_uop_i[l].is_store || u_is_rmw[l] || u_is_sc[l];
      // 索引形态由 imm marker 识别（与 `agu_idx_en[l]` **同源**，见 lsu_pkg
      //   `lsu_is_idx_imm`：imm[63]=1 且 imm[61:2]=0；imm[62]=索引 zext.w 标记，
      //   I-156 的 UR 族）。AMO/SC 不带该 marker。
      u_is_idx[l]       = lsu_is_idx_imm(issue_uop_i[l].imm);
      u_is_idx_store[l] = u_is_idx[l] && issue_uop_i[l].is_store;
      u_is_idx_store_fp[l] = u_is_idx_store[l] && u_is_fp[l];
      u_is_load[l]  = (issue_uop_i[l].is_load || u_is_lr[l]) &&
                      !u_is_rmw[l] && !u_is_sc[l];
      // I-131：MemIdx IA/IB（基址自增）—— marker 与增量都在 imm 里（见 lsu_pkg）。
      //   必须先算：它的第二目的也是 `dst_preg[1]`，但**不是**成对 load 的两个元素，
      //   不能被下面的成对两遍机制吃掉（否则会被当 16 B 对齐/拆两遍）。
      u_is_upd[l]      = lsu_is_upd_imm(issue_uop_i[l].imm);
      u_upd_ia[l]      = lsu_upd_is_ia(issue_uop_i[l].imm);
      u_upd_inc[l]     = lsu_upd_inc(issue_uop_i[l].imm);
      // I-110：成对 load（`ldd/lwd/lwud`）。判据 = rename 给了第二目的 preg（rd2 != x0）
      //   且**不是** IA/IB 基址回写形态（后者只有一个元素，第二目的是基址）。
      u_is_pair_ld[l]  = u_is_load[l] && !u_is_fp[l] && !u_is_upd[l] &&
                         (issue_uop_i[l].dst_preg[1] != '0);
      // I-110：成对 store（`sdd/swd`）。判据 = decode 的 `imm[62]` marker。
      u_is_pair_st[l]  = issue_uop_i[l].is_store &&
                         lsu_is_pair_store_imm(issue_uop_i[l].imm);
      u_is_pair[l]     = u_is_pair_ld[l] || u_is_pair_st[l];
      u_pair_bytes[l]  = (issue_uop_i[l].mem_size == MEM_D) ? 4'd8 : 4'd4;
    end
  end

  // =====================================================================
  // replay 候选（lane0 优先于 new issue）
  // =====================================================================
  always_comb begin
    rpl_op           = '0;
    rpl_op.valid     = 1'b1;
    rpl_op.is_replay = 1'b1;
    rpl_op.is_fp     = lq_rd_is_fp;
    rpl_op.is_load   = 1'b1;
    rpl_op.pc        = lq_rd_entry.pc;
    rpl_op.rob_tag   = lq_rd_entry.rob_tag;
    rpl_op.dst_preg  = lq_rd_dst_preg;
    rpl_op.va        = lq_rd_entry.va;
    rpl_op.pa        = lq_rd_entry.pa;
    rpl_op.size      = lq_rd_entry.size;
    rpl_op.uns       = lq_rd_entry.uns;
    rpl_op.nbytes    = lsu_size_bytes(lq_rd_entry.size);
    rpl_op.off       = lq_rd_entry.pa[3:0];
    rpl_op.nc        = lq_rd_entry.nc;
    rpl_op.mmio      = lq_rd_entry.mmio;
    rpl_op.is_lr     = lq_rd_is_lr;
    // I-110：成对 load 的第二目的随 LQ 影子还原（`dst_preg2 != 0` ⇒ 两遍）。
    //   I-131：IA/IB 的第二目的是**基址回写**（不是第二个元素），必须排除在
    //   两遍机制之外，否则重放会去读 va+elem 并写坏 preg2。
    rpl_op.dst_preg2 = lq_rd_dst_preg2;
    rpl_op.is_pair   = (lq_rd_dst_preg2 != '0) && !lq_rd_upd[9];
    rpl_op.seq       = lq_rd_entry.seq;
    rpl_op.lq_idx    = lq_rpl_i;
    // I-131：基址回写值按 LQ 影子重建（`{en, ia, inc}`）——
    //   IB 的新基址 = LQ 里存的**访问地址**；IA = 访问地址 + inc。
    rpl_op.upd_en    = lq_rd_upd[9] && (lq_rd_dst_preg2 != '0);
    rpl_op.upd_val   = VA_W'(lq_rd_upd[8] ? (lq_rd_entry.va + {{(VA_W-8){lq_rd_upd[7]}},
                                                               lq_rd_upd[7:0]})
                                          : lq_rd_entry.va);
  end

  // 重放候选是否是成对 load 的**第二遍**（低半已读回；cacheable 与 nc 通路都适用）
  assign rpl_pair_hi = rpl_cand && rpl_op.is_pair && !rpl_op.amo_rd &&
                       pair_hi_q[rpl_op.lq_idx];

  // ---- AMO 队列：接受时入队，读旧值完成后出队 -------------------------
  logic amo_push_l0;
  // 只有真正的 RMW（>= AMO_SWAP）才需要读旧值；LR 走 load 通路、SC 只做检查。
  // **异常的 AMO 不得入队**：非对齐/跨 4 KB 在 AGU 当拍就判定（`cand.fault`），
  //   这条指令的架构效果是"陷阱"，绝不能再做读-改-写。旧实现无条件入队，陷阱
  //   flush 又与该项同 tag（`lsu_tag_younger` 是严格小于 ⇒ 不清自身），该项带着
  //   `wait_sq` 永久重放，`amo_busy` 从此挡住所有新访存发射 ⇒ ROB 头的 load 发不
  //   出去、退休停摆（实测 m2_amo：pc=0x80000f4c 的 misaligned `amoswap.d` 陷阱后
  //   `amo_q` 卡死，retired 冻结 955，最后 drain 也不再有新 store）。
  // I-171：SC 也进 AMO 队列。两条理由：
  //   ① 只有这样才能把 SC 的判成败推迟到"更老的 LR 完成之后"（LR 在 M1 才置保留，
  //      更老的 LR 还在 miss 重放时，SC 会先执行并伪失败 —— 实测 T20/T6）；
  //   ② 非缓存 SC 的 rd 要等 slave 独占写的响应，队列的"注入-等待-再注入"正好承载。
  //   队列项从接受存活到完成，期间 `amo_busy` 挡住新访存发射 ⇒ 没有更年轻的
  //   LR 覆盖保留位。
  assign amo_push_l0 = accept_new[0] && !cand[0].fault && (u_is_rmw[0] || u_is_sc[0]);
  assign amo_push    = !amo_q_v && (amo_push_l0 || (accept_new[1] && u_is_rmw[1] && !cand[1].fault));

  always_comb begin
    amo_rd_op           = amo_q_op;
    amo_rd_op.valid     = 1'b1;
    amo_rd_op.is_replay = 1'b1;
    if (!amo_q_op.is_sc) begin
      // AMO 的读旧值拍：做成 load
      amo_rd_op.is_load   = 1'b1;
      amo_rd_op.is_store  = 1'b0;
      amo_rd_op.is_sc     = 1'b0;
      amo_rd_op.is_lr     = 1'b0;
      amo_rd_op.amo_rd    = 1'b1;
      amo_rd_op.fault     = 1'b0;
      // I-170：非缓存页的 AMO 读旧值必须走 NC 通路（旧实现强制 0，等于把 nc 地址
      //   当可缓存读，L1D 把该行留下 ⇒ 后续 AMO 一直读到 0，且 RMW 的写又走 nc
      //   → 两核各写 1，终值 1）。保留 `amo_q_op.nc` 即可。
    end
    // SC 保持原样（is_sc/is_store/nc 都沿用），注入后由 SC 的 M1 分支判成败。
  end

  // rl：本 op 前等更老 store 写回（wb_ack）与所有 load 完成（memory.md §9）
  always_comb begin
    amo_older_st_pend = 1'b0;
    for (int i = 0; i < SQ_ENTRIES; i++) begin
      if (sq_cam_v[i] && lsu_is_older(sq_cam_seq[i], amo_q_op.seq)) begin
        amo_older_st_pend = 1'b1;
      end
    end
  end

  assign amo_rl_wait = amo_q_op.amo_rl && (amo_older_st_pend || !lq_all_done);
  // AMO 读旧值拍在途时**不得再注入**：`amo_q_v` 要到该拍走到 M1 才清，
  //   若不看 `amo_any_pipe`，同一条 AMO 会在 E1 空的每拍各注入一份副本，
  //   3 拍后同一条 ROB 项收到 3 次完成/写回（实测 m2_amo 的 amoswap.d：
  //   `LW tag=49` 连打 3 拍）。这会污染 ROB 完成计数与写回仲裁。
  // I-14：`amo_pre` = 除 L1D 授权外的全部注入条件（预仲裁用，供 I1 发请求）；
  //   `amo_go` 再与授权相与。分开是为了不给 `rpl_cand → agu → tlb_ok → rpl_go`
  //   之外再引入一条 `请求 → 授权 → 注入 → 请求` 的组合环。
  assign amo_pre     = amo_q_v && e1_free[0] && !flush_valid_i &&
                       !amo_wait_fill_q && !amo_wait_sq_q && !amo_rl_wait &&
                       !amo_any_pipe && !i172_guard;   // I-172 护栏期内不注入 AMO
  assign amo_go      = amo_pre && ld_gnt_ok[0] && !vec_blk;

  // I-104：重放候选先发 DTLB 请求（VA 来自 LQ 表项），拿到翻译结果才真正 `rpl_go`。
  //   重放高半（跨 4 KiB 拆分的 pass2）的 VA 要换成下一页页首，见 `x4k_hi_of`。
  // I-14：`rpl_cand`（= 占用 lane0、驱动 AGU/DTLB）不含授权；`rpl_go`（= 真的注入）
  //   才与 L1D 授权相与，且该授权依赖 `rpl_cand` 驱动的请求，故不能在候选里看授权。
  assign rpl_cand   = lq_rpl_v && e1_free[0] && !flush_valid_i && !amo_pre;
  assign rpl_x4k_hi = rpl_cand && x4k_hi_of(rpl_op);
  assign rpl_go     = rpl_cand && tlb_ok[0] && ld_gnt_ok[0] && !vec_blk;

  // =====================================================================
  // AGU 输入（lane0 = replay 或 issue0；lane1 = issue1）
  // =====================================================================
  // AGU 的索引值来源：普通 CustMemIdx（索引 load / 整数索引 store，I-135）取第二源
  //   `issue_sdata_i`；**FMemIdx store**（浮点索引 store）取第三读口 `issue_sidx_i`
  //   —— 它的 rs2 槽位留给了被存的 FPR（`fp_st_data_i` 的来源）。
  assign lsu_idx_val0 = u_is_idx_store_fp[0] ? issue_sidx_i[0] : issue_sdata_i[0];
  assign lsu_idx_val1 = u_is_idx_store_fp[1] ? issue_sidx_i[1] : issue_sdata_i[1];

  always_comb begin
    agu_base   = '0;
    agu_imm    = '0;
    agu_size   = '0;
    agu_amo    = '0;
    agu_fp     = '0;
    agu_idx    = '0;
    agu_idx_sh = '0;
    agu_idx_en = '0;
    // 选择依据用 `rpl_cand`（"重放候选占住 lane0"）而不是 `rpl_go`（"本拍真的要发"）：
    //   `rpl_go = rpl_cand && tlb_ok[0]`，而 `tlb_ok` 又依赖 lane0 的候选 VA/本地故障
    //   （`lane_va ← agu_va ← agu_base`）——若这里看 `rpl_go`，就构成
    //   `rpl_go → agu_base → agu_va → tlb_ok → rpl_go` 的组合环（Verilator 报在
    //   `lq_disp_v = rpl_go` 上）。`rpl_cand` 不含 `tlb_ok`，且在 rpl_go 那一拍同样
    //   为 1（`rpl_go = rpl_cand && …`），因此 AGU 的输入与命中/未命中无关、行为不变：
    //   未命中等待期间 `accept_new[0]=0`，cand[0] 不被任何路径消费。
    if (rpl_cand) begin
      // 重放项的地址已经在 LQ 表项里（`va`），索引形式的重放不需要再算一次
      // I-110：成对 load 的第二遍把基址 +8（高半），AGU 因此给出高半的 off/nbytes
      //   与对齐判定（本地故障重算块用 `agu_misalign`）。
      agu_base[0] = rpl_pair_hi
                    ? (lq_rd_entry.va + VA_W'(lsu_size_bytes(lq_rd_entry.size)))
                    : lq_rd_entry.va;
      agu_imm[0]  = 64'd0;
      agu_size[0] = lq_rd_entry.size;
      agu_fp[0]   = lq_rd_is_fp;
    end else begin
      agu_base[0]   = issue_base_i[0];
      agu_imm[0]    = issue_uop_i[0].imm;
      agu_size[0]   = 2'(issue_uop_i[0].mem_size);
      agu_amo[0]    = u_is_amo[0];
      agu_fp[0]     = u_is_fp[0];
      // CustMemIdx：索引 = 第二源（load 的 rs2）；imm 的图案见 lsu_pkg。
      // UR 族（`lur*/sur*`，I-156）：索引按 **zext.w** 参与地址计算（零扩展在这里
      // 完成，AGU 本身不区分口径 —— 判据仍只来自 `imm[62]`，与 `lsu_is_idx_imm`
      // 同一字段）。
      agu_idx[0]    = lsu_idx_zx(issue_uop_i[0].imm)
                      ? {32'd0, lsu_idx_val0[31:0]} : lsu_idx_val0;
      agu_idx_sh[0] = issue_uop_i[0].imm[1:0];
      agu_idx_en[0] = lsu_is_idx_imm(issue_uop_i[0].imm);
    end
    agu_base[1]   = issue_base_i[1];
    agu_imm[1]    = issue_uop_i[1].imm;
    agu_size[1]   = 2'(issue_uop_i[1].mem_size);
    agu_amo[1]    = u_is_amo[1];
    agu_fp[1]     = u_is_fp[1];
    agu_idx[1]    = lsu_idx_zx(issue_uop_i[1].imm)
                    ? {32'd0, lsu_idx_val1[31:0]} : lsu_idx_val1;
    agu_idx_sh[1] = issue_uop_i[1].imm[1:0];
    agu_idx_en[1] = lsu_is_idx_imm(issue_uop_i[1].imm);
  end

  // =====================================================================
  // VA 侧 PMA 译码（sysmap 8 段）：**只**用于跨 4 KiB 拆分资格的保守判定
  //   I-104 之后 nc/mmio 的真实来源是 DTLB 的**翻译后** attr（分页时 VA 所在段
  //   与 PA 所在段可以不同）。但“nc/Device 访问不可拆两拍”这条判定在 I1 就要
  //   定下来（且要在翻译结果到达之前就能算），所以这里仍按 VA 页号查同一张
  //   sysmap 表，作为「可拆与否」的保守口径：判成 nc 就 trap（不拆），绝不冒险拆。
  //   属性口径与 MMU 的 `openpif_mmu_pma` 完全一致（同一份 base/mask/attr 表）。
  // =====================================================================
  logic [1:0][PA_W-1:0]  cand_pa;      // VA 零扩展（PMA 只比页号）
  pma_attr_t [1:0]       lane_pma;

  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      cand_pa[l] = {{(PA_W-VA_W){1'b0}}, agu_va[l]};
    end
  end

  openpif_mmu_pma u_pma_l0 (
      .pa_hi_i (cand_pa[0][PA_W-1:12]),
      .base_i  (sysmap_base_i),
      .mask_i  (sysmap_mask_i),
      .attr_i  (sysmap_attr_i),
      .attr_o  (lane_pma[0])
  );
  openpif_mmu_pma u_pma_l1 (
      .pa_hi_i (cand_pa[1][PA_W-1:12]),
      .base_i  (sysmap_base_i),
      .mask_i  (sysmap_mask_i),
      .attr_i  (sysmap_attr_i),
      .attr_o  (lane_pma[1])
  );

  // =====================================================================
  // PA 侧 PMA 复核（`I-ACT-SV39-OBS`）：把「译码后的 PA」再查一次同一张 sysmap
  //   背景（A-230 / X-02）：uTLB 在 **fill 时按页基址**缓存 6 bit 属性，跨段超级页
  //   统一取基址段属性。1 GB/2 MB 叶页覆盖 sysmap 的 4 KB carve-out 时（例如段 0
  //   tohost `0x8000_1000` 落在基址段 = DRAM 的 1 GB 页内），页内真正落在 Device
  //   段的 PA 会拿到基址段的 cacheable 属性 ⇒ store 被当可缓存写进 L1D、永不排空
  //   到总线（`m6_trap_nc_store` 实测：sq drain 走 `W`、AXI 无 AW，tohost 收不到）。
  //   PMA 本质是**物理地址**属性，与 VA 所在段无关 ⇒ 这里按 `cand.pa` 同源的 PA
  //   （分页 = DTLB 翻译后；bare = 零扩展 VA）复核：判成 nc/io 就**强制**旁路。
  //   口径是**单向加强**：只会把「缓存属性判成可缓存」的 PA 拉回 nc，绝不把 nc
  //   判成可缓存；4 KB 页与非跨段超级页的结论与 fill 侧逐位相同（同一 PA 页号）。
  //   为什么不在 DTLB 里修：A-230 是用户裁定（命中零拍不做 PMA 锥），且
  //   `verification/tb/unit/mmu/tb_dtlb_lsu` T10 把「跨段取基址段属性」钉成期望行为；本复核
  //   只加在 LSU 发射侧，不改 DTLB 输出。
  //   组合依赖：`cand_pa_eff` 取自 `tlb_pa`/`agu_va`，**不依赖** `cand`；本段
  //   结果只进 `cand.nc/mmio`（→ SQ/LQ 落位与 drain 选择），不回灌 `tlb_need`
  //   ⇒ 与 iss.svh 里 VA 侧 `lane_pma`（服务于 x4k 拆分资格，必须早于翻译结果）
  //   互不相干，不会形成 `fault → tlb_need → attr → nc → fault` 的组合环。
  //   原子（AMO/LR/SC）**不参与**：Device 上的 AMO 尚无 RMW 语义（模块头
  //   @agent-caution），本复核不改其既有路径，只覆盖普通 load/store。
  // =====================================================================
  logic [1:0][PA_W-1:0]  cand_pa_eff;  // 复核用 PA（与 `cand[l].pa` 同源）
  pma_attr_t [1:0]       pa_pma;
  logic [1:0]            pa_pma_nc, pa_pma_mmio;
  logic [1:0]            pa_pma_en;    // 普通 load / 普通 store

  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      cand_pa_eff[l] = tlb_need[l] ? tlb_pa[l] : {{(PA_W-VA_W){1'b0}}, agu_va[l]};
      pa_pma_en[l]   = (u_is_load[l] && !u_is_lr[l]) || issue_uop_i[l].is_store;
    end
  end

  openpif_mmu_pma u_pma_pa0 (
      .pa_hi_i (cand_pa_eff[0][PA_W-1:12]),
      .base_i  (sysmap_base_i),
      .mask_i  (sysmap_mask_i),
      .attr_i  (sysmap_attr_i),
      .attr_o  (pa_pma[0])
  );
  openpif_mmu_pma u_pma_pa1 (
      .pa_hi_i (cand_pa_eff[1][PA_W-1:12]),
      .base_i  (sysmap_base_i),
      .mask_i  (sysmap_mask_i),
      .attr_i  (sysmap_attr_i),
      .attr_o  (pa_pma[1])
  );

  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      // 与 `cand_nc_va` 同口径（`openpif_mmu_pma` 的 so=1 / c=0 都不可缓存）
      pa_pma_nc[l]   = pa_pma_en[l] & (~pa_pma[l].c | pa_pma[l].so);
      // 与 DTLB attr 的 mmio 口径同构：io，或「不可缓存且不幂等」
      pa_pma_mmio[l] = pa_pma_en[l] &
                       (pa_pma[l].io | (~pa_pma[l].c & ~pa_pma[l].idempotent));
    end
  end

  // 本地故障（地址/页边界层面，**早于** TLB）：与旧实现同口径，只是 nc 项改用
  // 上面的 VA 侧译码（避免与 attr 形成组合环）。本地故障优先于 TLB 故障。
  // I-110：成对访存（`ldd/lwd/lwud/sdd/swd`）的起始地址必须**按元素自然对齐**
  //   （D 对 8 B、W 对 4 B），与 `mxstatus.MM` 无关：
  //   · 规范/AC-MEM-08 的口径是「只判起始地址对齐」——成对访问拆成两笔元素访问，
  //     元素自然对齐 ⇒ 两笔内部都不再需要非对齐支持；
  //   · 与 ISS 一致：`xtMemPairLoad/Store` 逐笔调 `loadMem/storeMem`，非对齐直接
  //     报 cause 4/6；
  //   · 结构上必要：对齐后**两笔都不跨 4 KiB 页**（8 B 对齐的 8 B 访问、
  //     4 B 对齐的 4 B 访问都不可能跨页），所以成对访问不需要拆页，两遍机制
  //     （load 的两遍 / store 的两拍 drain）各自只做一次窗口内访问，不会与
  //     I-100b 的拆页改写冲突。
  //   非对齐 ⇒ cause 4（load）/ 6（store），mtval = 起始 VA（与两条独立访问的
  //   第一笔出错形态一致）。
  // I-206 数据侧：合格性收窄。`agu_canon_fault_i` 来自 exec 的 `openpif_agu`，
  //   它的输入是 **IQ 本拍发射口**（rs1 / imm），因此只有"本 lane 的候选恰好就是
  //   这条新发射的 op"时才与 `cand[].va` 同源：
  //   · lane0 在 `rpl_cand`（LQ 重放候选占住 lane0）或 `amo_pre`（AMO 读旧值）拍上，
  //     候选不是新发射的 op ⇒ 判据必须为 0（否则会把发射口的地址错挂到重放项上）；
  //   · 与 DTLB 前端的选择条件逐字同源（`if (rpl_cand) … else if (issue_valid_i[0]
  //     && !amo_pre)`），保证"发到 DTLB 的那个 VA"与"被判 canonical 的那个 VA"一致。
  assign canon_fault[0] = agu_canon_fault_i[0] && issue_valid_i[0] &&
                          !rpl_cand && !amo_pre;
  assign canon_fault[1] = agu_canon_fault_i[1] && issue_valid_i[1];

  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      // I-100b：跨 4 KiB 拆分的 VA 侧 PMA 资格。**只在 bare 下有意义**：分页时
      //   `agu_va` 不是物理地址，落不进 sysmap（默认 Device）⇒ 会把每个跨页访问
      //   都判成不可拆（MPRV 定向用例实测：S 态 VA 的 8 B 跨页 load 报 cause 4）。
      //   分页生效时改用翻译后 PA 的属性（`pa_pma_*` 复核 + DTLB attr）。
      cand_nc_va[l]       = issue_unc_i[l] |
                            (~translate_en_i & (~lane_pma[l].c | lane_pma[l].so));
      // I-206 数据侧：非 canonical VA 并进 `cand_local_fault`（⇒ `tlb_need=0`，
      //   **不发 DTLB 请求**：非 canonical 地址根本不该进 PTW，它的截断值还可能
      //   白白占一个 DTLB 项）。cause/tval 在 cand 里按 canonical 优先单独取 13/15。
      cand_local_fault[l] = canon_fault[l] ||
                            agu_misalign[l] ||
                            (u_is_pair[l] &&
                             ((agu_va[l][2:0] &
                               (u_pair_bytes[l][2:0] - 3'd1)) != 3'd0)) ||
                            (agu_x4k[l] &&
                             (!mm_i || u_is_amo[l] || u_is_fp[l] || cand_nc_va[l]));
    end
  end

  // =====================================================================
  // I-216：PMP 准入检查（I1 候选 → CSR 侧 matcher → deny 回灌）
  //   源只读 `tlb_pa`/`tlb_need`/`agu_va` 与 `issue_uop_i` 的类别位：**不得引用
  //   `cand`/`i1_op`**，否则 deny 经 `cand.fault` 形成组合环（Verilator 按变量
  //   粒度判环）。宽度取**原始访问宽度** `mem_size`（不是跨 4 KiB 拆分后的
  //   半宽），因此「区间整体落在同一 PMP 项内」的判定与 Sail `pmpCheck` 同口径：
  //   跨区域边界的非对齐访问会在这一拍直接判 partial match ⇒ 拒绝（Zca 用例）。
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      logic [3:0] nb;
      logic [PA_W-1:0] pa;
      nb = 4'(lsu_size_bytes(issue_uop_i[l].mem_size));
      // 与 `cand[l].pa` 同源（本地故障的 op 不访存，PA 只是占位）
      pa = tlb_need[l] ? tlb_pa[l] : {{(PA_W-VA_W){1'b0}}, agu_va[l]};
      pmp_ld_chk_req_o[l]    = issue_valid_i[l] && (u_is_load[l] || u_is_rmw[l]);
      pmp_ld_chk_pa_o[l]     = pa;
      pmp_ld_chk_nbytes_o[l] = nb;
      // RMW（AMO）既要读也要写 ⇒ 两个端口都查（Sail Atomic 需 R&W）
      pmp_st_chk_req_o[l]    = issue_valid_i[l] && u_is_store[l];
      pmp_st_chk_pa_o[l]     = pa;
      pmp_st_chk_nbytes_o[l] = nb;
    end
  end

  // 本 lane 候选的 PMP 拒绝（只对真的会发生的访问类别生效）
  logic [1:0] cand_pmp_f;
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      cand_pmp_f[l] = ((u_is_load[l] || u_is_rmw[l]) && pmp_ld_deny_i[l]) ||
                      (u_is_store[l] && pmp_st_deny_i[l]);
    end
  end


