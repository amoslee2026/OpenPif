// openpif_rob_retire.svh — ROB 分段：退休组形成（lane 判据 / free 预算 / group_scan）、
//   最老 CSR lane、异常明细选择（exc_*_sel）、退休输出 always_comb（ret_*/am_rat/epc）。
//   被 openpif_rob.sv `include`。

  // ---- 退休：组形成 -------------------------------------------------------
  logic [CORE_WIDTH-1:0] in_win;
  logic [CORE_WIDTH-1:0] kill_young;   // 本拍 flush 点之后的 lane：同拍不得提交
  logic [LANE_W-1:0] exc_lane;
  logic       exc_found;
  rob_word_t  rdw[CORE_WIDTH];
  logic       rdw_cmp[CORE_WIDTH], rdw_exc[CORE_WIDTH], rdw_ser[CORE_WIDTH];
  // 退休组形成的并行判据（见下面 always_comb 的注释）
  logic [CORE_WIDTH-1:0]                    lane_block, lane_trunc, lane_exc;
  logic [CORE_WIDTH-1:0][FREE_W-1:0]        free_w;
  logic [CORE_WIDTH-1:0]                    free_ok, commit_ok, pre_ok;
  // head_q − flush_tag 只算一次，6 条 lane 的 tag_younger 共用
  logic [7:0]                               head_minus_flush;
  assign head_minus_flush = head_q[7:0] - flush_tag_i;
  // DC 不解析 `type'(expr).field`（VER-294）：退休下一条 PC 用到的项先接住再取字段
  rob_word_t  epc_word;
  // 中断 epc 的「在飞 mispredict」判定（文件头「中断 epc」第 0 档）
  //   本拍提交后的下一个 ROB 项 = 阵列里最老的未退休指令，tag = head + commit_n
  //   （8 bit 环，在飞 ≤128 保证 `tag_younger` 单值）。若在飞**部分截断**的截断点比它
  //   更老，那一项已经/即将被判成错路径，arch next-PC 只能由 redirect 目标给出。
  logic       epc_from_flush;
  assign epc_from_flush = flush_br_valid_i &&
                          openpif_rename_pkg::tag_younger(head_q[7:0] + 8'(commit_n),
                                                          flush_tag_i);
  // 最高档「顺序型串行指令」：本组**最后一条提交 lane** 的 pc + len（文件头第 S 档）
  //   `epc_ser_lane` = commit_n-1（commit_n=0 时钳到 0，值不被消费）。串行项在组形成里
  //   「提交后截断」，故提交组内它必是最后一条；CSR/sfence/同步屏障/wfi 全为 32 bit 编码
  //   （`inst[1:0]==2'b11`），RVC 分支仍按 `inst[1:0]` 取 2 —— 与 decode 的
  //   `is_rvc = inst[1:0]!=2'b11` 同口径（`rob_word_t.inst` 保留原文，非展开式）。
  //   `is_branch`/`is_mret`/`is_sret` 排除：那三类的架构下一条 PC 不是顺序后继。
  logic [LANE_W-1:0] epc_ser_lane;
  assign epc_ser_lane = (commit_n == '0) ? '0 : (commit_n[LANE_W-1:0] - 1'b1);
  logic             epc_ser_ok;
  logic [VA_W-1:0]  epc_ser_pc;

  // 最近一次退休组的下一条 PC（末 lane 非 mret/sret 时有效）：
  //   顺序/串行指令取 pc+len；分支取 dispatch 暂存在 exc_tval 的预测下一条 PC。
  //   ROB 空且无 dispatch/redir 时，pcgen 的 empty_pc_i 可能已超前到下一 64B 行尾；
  //   用最后提交 lane 的架构下一条 PC 兜底，避免中断 mepc 取到未来取指 PC（跨行调用实测）。
  logic [VA_W-1:0]  arch_next_pc_q;
  logic             arch_next_v_q;
  logic             arch_seq_ok;
  logic [VA_W-1:0]  arch_last_pc;
  logic [VA_W-1:0]  arch_next_pc_eff;
  logic             arch_next_v_eff;
  assign arch_seq_ok = (commit_n != '0) &&
                       !rdw[epc_ser_lane].is_mret &&
                       !rdw[epc_ser_lane].is_sret;
  // 分支槽存预测下一条 PC（dispatch 写入 exc_tval）；顺序指令用 pc+len。
  assign arch_last_pc = rdw[epc_ser_lane].is_branch ? VA_W'(rdw[epc_ser_lane].exc_tval)
                                                     : epc_ser_pc;
  // 同拍中断与提交并发：commit_n!=0 时必须用本拍组合值，不能等寄存更新。
  assign arch_next_pc_eff = (commit_n != '0) ? arch_last_pc : arch_next_pc_q;
  assign arch_next_v_eff  = (commit_n != '0) ? arch_seq_ok : arch_next_v_q;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      arch_next_pc_q <= '0;
      arch_next_v_q  <= 1'b0;
    end else if (flush_valid_i) begin
      arch_next_v_q  <= 1'b0;
    end else if (commit_n != '0) begin
      arch_next_pc_q <= arch_last_pc;
      arch_next_v_q  <= arch_seq_ok;
    end
  end

  // 「最近一次 flush 的重定向目标仍是最老未退休指令」——ROB 已被 flush 清空、而前端
  // 还没把那个目标 dispatch 进来时的 arch next-PC（第 3 档）。
  //   为什么需要：pcgen 的 `empty_pc_i` 是**取指** PC，flush 后的下一拍它可能已越过
  //   redirect 目标（F1 在同拍被采走），也可能还停在错路径上（redirect 未落地）；
  //   两种都不是 epc。flush 目标 + 「此后还没有 dispatch」才是唯一确定的边界。
  logic [VA_W-1:0] redir_pc_q;
  logic            redir_v_q;
  logic            disp_any;
  assign disp_any = |disp_valid_i;

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      redir_pc_q <= '0;
      redir_v_q  <= 1'b0;
    end else if (flush_valid_i) begin
      redir_pc_q <= flush_pc_i;
      redir_v_q  <= 1'b1;
    end else if (disp_any) begin
      // 前端已经把正确路径的第一条送进 ROB ⇒ 第 1/2 档接管
      redir_v_q  <= 1'b0;
    end
  end

  always_comb begin
    for (int i = 0; i < CORE_WIDTH; i++) begin
      rdw[i]     = rob_word_t'(ret_word[i]);
      // 退休读的 tag 恒为 head+i（i = 常量 lane 号）⇒ 「在窗内」等价于 i < count。
      // 不需要 8 bit 减 + 9 bit 比较（旧写法是全块最深锥的起点，~10 级 × 每条 lane）。
      in_win[i]  = (9'(i) < count);
      rdw_cmp[i] = in_win[i] && r_pos_c[i];
      rdw_exc[i] = in_win[i] && r_pos_x[i];
      rdw_ser[i] = in_win[i] && r_pos_s[i];
      // 分支解析的 flush（kind=01）与本拍提交同拍：flush 下一拍才改指针，而组形成
      // 看的是当前 ROB 状态，不夹紧就会把错路径（比 flush 点年轻）的完成项退休掉，
      // 污染架构状态（实测 `c.jr` 解析同拍退休了两个顺序取到的错路径项）。
      // `tag_younger(head+i, flush_tag)` = (dp!=0 && !dp[7])，dp = (head-flush_tag)+i：
      // 减法只做**一次**（lane 间并行，不再每条 lane 各减一遍）。
      begin : kill_young_calc
        automatic logic [7:0] dp = head_minus_flush + 8'(i);
        kill_young[i] = flush_br_valid_i && in_win[i] && (dp != 8'd0) && !dp[7];
      end
    end

    // S2/M4：窗口内最老「serializing 且未完成」的项（lane 序 = 年龄序，取第一个）。
    // 完成判定与 lane_block 同源（rdw_cmp）。无串行项 ⇒ valid=0。
    begin : ser_pend_calc
      automatic logic found = 1'b0;
      automatic logic [7:0] tag = 8'd0;
      for (int i = 0; i < CORE_WIDTH; i++) begin
        if (!found && in_win[i] && rdw[i].serializing && !rdw_cmp[i]) begin
          found = 1'b1;
          tag   = 8'(head_q) + 8'(i);
        end
      end
      ser_pend_valid_o = found;
      ser_pend_tag_o   = tag;
    end

    commit_n  = '0;
    exc_lane  = '0;
    exc_found = 1'b0;
    // I-110：freelist 的释放口只有 6 个（每个 lane 一个，`openpif_freelist` 的
    // `free_en_i[5:0]`）。双目的条退休时要释放**两个** preg，若一组里有多条
    // 双目的、或 6 条都有目的，需求会超过 6 ⇒ 必须按需求截断退休组（否则要么
    // 丢释放 = preg 泄漏直到 freelist 见底死锁，要么重复压入同一 preg = 双分配）。
    // 需求计数与 `ret_free_en_o` 的判据逐位同源（有目的 + old_preg 非 0）。
    //
    // **并行化（旧实现是 6 级串行 `stop` 链，每级含一次 2 bit 加 + 五路比较）**：
    //   ① 每 lane 的"阻止提交"条件与释放需求都是 lane 局部量，先各自算完；
    //   ② 释放需求上界：lane 0..2 恒满足（2/4/6），只有 3/4/5 判（见 free_budget）；
    //   ③ `pre[i]` = "前 i 条都提交" = 0..i-1 都没有 stop（前缀 OR 树）；
    //   ④ `commit_n` = 第一个 stop 的下标（前缀编码，不是 popcount）。
    for (int i = 0; i < CORE_WIDTH; i++) begin
      automatic logic d0, d1;
      d0 = (((rdw[i].dst_arch[0] != 5'd0) || rdw[i].dst_is_fp) &&
            (rdw[i].old_preg[0] != 9'd0));
      d1 = ((rdw[i].dst_arch[1] != 5'd0) && (rdw[i].old_preg[1] != 9'd0));
      free_w[i]    = FREE_W'(d0) + FREE_W'(d1);
      lane_block[i] = kill_young[i] || !rdw_cmp[i] || rdw_exc[i] ||
                      (rdw[i].serializing && !rdw_ser[i]);
      lane_trunc[i] = rdw[i].is_store || rdw[i].serializing;
      lane_exc[i]   = !kill_young[i] && rdw_cmp[i] && rdw_exc[i];
    end
    begin : free_budget
      // 释放口只有 FREE_PORTS(=6) 个，每条 lane 至多释放 2 个 preg（双目 `th.ldd`）
      // ⇒ lane 0..2 的需求上界是 2/4/6，**永不可能越限**；只有 lane 3/4/5 需要判。
      // 旧写法是 6 项全前缀和（Kogge-Stone 3 级 3 bit 加 = ~9 级）；这里只算两个
      // 4 bit 和 + 3 个比较（~4 级），功能等价。
      automatic logic [3:0] s3, s45, s01, s23;
      s01 = 4'(free_w[0]) + 4'(free_w[1]);
      s23 = 4'(free_w[2]) + 4'(free_w[3]);
      s3  = s01 + s23;
      s45 = 4'(free_w[4]) + 4'(free_w[5]);
      free_ok[0] = 1'b1;
      free_ok[1] = 1'b1;
      free_ok[2] = 1'b1;
      free_ok[3] = (s3 <= 4'(FREE_PORTS));
      free_ok[4] = ((s3 + 4'(free_w[4])) <= 4'(FREE_PORTS));
      free_ok[5] = ((s3 + s45) <= 4'(FREE_PORTS));
    end
    for (int i = 0; i < CORE_WIDTH; i++) commit_ok[i] = !lane_block[i] && free_ok[i];
    begin : group_scan
      // 提交组恒是**前缀** ⇒ `commit_n` 不必做 popcount：它就是「第一个不再提交的
      // lane」的下标（全组都提交时 = CORE_WIDTH）。把旧写法（前缀 AND + 树形 6 位
      // 加法，~11 级）换成「前缀 OR + 3 位 OR 平面」（~6 级）。
      //   stop[i] = lane i 不提交，或 lane i-1 是截断型（store/serializing）
      //     ⇒ commit_n = 第一个 stop 的下标（无 stop 时 = CORE_WIDTH）
      //   stop2[i] = lane i 不提交，或是截断型 ⇒ pre_ok[i] = 0..i-1 都没有 stop2
      automatic logic [CORE_WIDTH-1:0] stop, stop2, so, so2, fz;
      for (int i = 0; i < CORE_WIDTH; i++) begin
        stop[i]  = !commit_ok[i] || ((i > 0) && lane_trunc[i-1]);
        stop2[i] = !commit_ok[i] || lane_trunc[i];
      end
      for (int i = 0; i < CORE_WIDTH; i++) begin
        so[i]  = stop[i];
        so2[i] = stop2[i];
      end
      for (int st = 1; st < CORE_WIDTH; st <<= 1) begin
        automatic logic [CORE_WIDTH-1:0] pv, pv2;
        for (int i = 0; i < CORE_WIDTH; i++) begin
          pv[i]  = so[i];
          pv2[i] = so2[i];
        end
        for (int i = 0; i < CORE_WIDTH; i++) if (i >= st) begin
          so[i]  = pv[i]  | pv[i-st];
          so2[i] = pv2[i] | pv2[i-st];
        end
      end
      for (int i = 0; i < CORE_WIDTH; i++) pre_ok[i] = (i == 0) ? 1'b1 : !so2[i-1];
      for (int i = 0; i < CORE_WIDTH; i++) fz[i] = stop[i] && ((i == 0) || !so[i-1]);
      for (int b = 0; b < NUM_W; b++) begin
        automatic logic acc = 1'b0;
        for (int i = 0; i < CORE_WIDTH; i++)
          acc = acc | (fz[i] && (((i >> b) & 1) != 0));
        commit_n[b] = acc;
      end
      if (!(|stop)) commit_n = NUM_W'(CORE_WIDTH);
      // 提交窗口内第一条异常（kill/未完成的不算）⇒ 本组截断到它之前。
      // 取最小 lane 号用降序赋值（DC 折成 3 级 mux），不要串 `!exc_found`。
      exc_found = |(pre_ok & lane_exc);
      for (int i = CORE_WIDTH - 1; i >= 0; i--)
        if (pre_ok[i] && lane_exc[i]) exc_lane = LANE_W'(i);
    end
    if (!ret_ready_i) begin
      commit_n  = '0;
      exc_found = 1'b0;
    end
  end

  // 组内最老的 CSR lane：组形成在串行项之后截断，故提交窗口内至多 1 条 CSR；
  // 但它是放在 lane 1..5 合法（例：`[I, CSR]`，lane0 先提交、CSR 提交并截断）。
  // 退休握手/写数据必须按这条 lane 选，用 lane0 会查错 tag（写回数据丢失）。
  logic [LANE_W-1:0] csr_lane;
  logic       csr_found;
  always_comb begin
    automatic logic [CORE_WIDTH-1:0] cmask, cfirst;
    csr_lane  = '0;
    for (int i = 0; i < CORE_WIDTH; i++) cmask[i] = (i < int'(commit_n)) && rdw[i].is_csr;
    csr_found = |cmask;
    // 最低置位的 lane 号：前缀 OR（Kogge-Stone，3 级）+ 3 位 OR 平面。
    // 旧写法是 `if (!csr_found && ...)` 的 6 级串行优先链。
    begin : csr_prio
      automatic logic [CORE_WIDTH-1:0] po;
      for (int i = 0; i < CORE_WIDTH; i++) po[i] = cmask[i];
      for (int st = 1; st < CORE_WIDTH; st <<= 1) begin
        automatic logic [CORE_WIDTH-1:0] pv = po;
        for (int i = 0; i < CORE_WIDTH; i++) if (i >= st) po[i] = pv[i] | pv[i-st];
      end
      for (int i = 0; i < CORE_WIDTH; i++) cfirst[i] = cmask[i] && ((i == 0) || !po[i-1]);
      for (int b = 0; b < LANE_W; b++) begin
        automatic logic acc = 1'b0;
        for (int i = 0; i < CORE_WIDTH; i++)
          acc = acc | (cfirst[i] && (((i >> b) & 1) != 0));
        csr_lane[b] = acc;
      end
    end
  end

  assign csr_rd_tag = rdw[csr_lane].rob_tag;

  // 异常明细（侧表校验）
  logic [4:0]  exc_cause_sel;
  logic [38:0] exc_tval_sel;
  logic [63-VA_W:0] exc_tval_hi_sel;
  logic             exc_epc_v_sel;
  always_comb begin
    exc_cause_sel = rdw[exc_lane].exc_cause;
    exc_tval_sel  = rdw[exc_lane].exc_tval;
    // I-206 P3：阵列字只有 VA_W 位（前端/译码异常）⇒ 高位按符号扩展；
    // WB 侧表的异常（分支非 canonical 目标）带精确高位，优先于阵列字。
    exc_tval_hi_sel = {(64-VA_W){rdw[exc_lane].exc_tval[VA_W-1]}};
    exc_epc_v_sel   = 1'b0;
    if (exc_det_v_q && (exc_det_tag_q == rdw[exc_lane].rob_tag) &&
        win_hit(exc_det_tag_q)) begin
      exc_cause_sel = exc_det_cause_q;
      exc_tval_sel  = exc_det_tval_q;
      exc_tval_hi_sel = exc_det_tval_hi_q;
      exc_epc_v_sel   = exc_det_epc_v_q;
    end
  end

  // 本拍真正提交的 CSR **写**（提交窗口内最老 CSR lane + 该 lane 有写意图 + 退休握手）。
  // 写意图 = CSR 全相联侧表里有它的项：侧表项只在 `wb_csr_en_i`（= `ex_sys.csr_write_o`，
  // 即"这次 CSR 访问会改 CSR"）的完成拍分配。`csrr` / `csrrs rd,csr,x0` 这类**只读**
  // 访问没有写意图 ⇒ 不分配 ⇒ 这里必须抑制提交：retire 的提交口固定用 `CSR_RW`
  // + `csr_wdata_i`，若对只读访问发提交，`openpif_csr` 会拿侧表未命中的 0 去**写**
  // 该 CSR（实测 m2_trap_su：handler 里 `csrr t6,mepc` 把 mepc 清 0、`csrr t3,mstatus`
  // 把 mstatus 清 0，随后 mret 跳到 0 → 非法指令死循环）。
  assign csr_commit_fire = csr_found && csr_hit && ret_ready_i;
  // 给 retire 的"本组有 CSR 写要提交"：只读访问不置位（同上）。
  assign ret_csr_req_o   = csr_found && csr_hit;

  always_comb begin
    ret_valid_o        = '0;
    ret_entry_o        = '0;
    ret_ftq_id_o       = '0;
    ret_free_en_o      = '0;
    ret_free_preg_o    = '0;
    ret_dst_is_fp_o    = '0;
    ret_store_commit_o = '0;
    for (int i = 0; i < CORE_WIDTH; i++) begin
      // 数据口不按 commit_n 门控：下游均以 ret_valid_o 判有效，省掉
      // commit_n → 输出 mux 的长锥（ret_ftq_id/old_preg 两个 field）。
      ret_ftq_id_o[i]    = rdw[i].ftq_id;
      ret_free_preg_o[i] = rdw[i].old_preg;
      if (i < int'(commit_n)) begin
        automatic rob_entry_t te;
        te = word_to_entry(rdw[i]);
        te.fflags          = r_pos_f[i];
        te.completed       = 1'b1;
        te.exception       = 1'b0;
        te.ser_done        = rdw_ser[i];
        te.store_committed = 1'b0;
        ret_valid_o[i]     = 1'b1;
        ret_entry_o[i]     = te;
        ret_dst_is_fp_o[i]    = {2'b00, rdw[i].dst_is_fp};
        for (int s = 0; s < 3; s++) begin
          // I-67：fp 目的（dst_is_fp）的 f0（arch 0）也要释放 old_preg，
          // 否则每次写 f0 都泄漏一个 fp preg（32..159 池，128 项）。
          ret_free_en_o[i][s] = ((rdw[i].dst_arch[s] != 5'd0) ||
                                 ((s == 0) && rdw[i].dst_is_fp)) &&
                                (rdw[i].old_preg[s] != 9'd0);
        end
        ret_store_commit_o[i] = rdw[i].is_store;
      end
    end
    // I-206 取指侧：不需要在这里释放异常 lane 的 old_preg —— trap 的 kind=10 全截断
    //   会触发 freelist 整体重建（free = ~am_rat 映射），更新后的 am_rat 已含该 lane 的
    //   链接目的，old_preg 自然回到 free 集（见 openpif_rename_top 的 fl_*_free_vec）。
    ret_num_o    = commit_n;
    instret_en_o = (commit_n != '0);

    // 中断 epc：本组提交后最老未退休指令的 PC（三档优先级见文件头）
    //   commit_n < CORE_WIDTH：下一条就是本组读出里未提交的那条（lane commit_n）；
    //   commit_n = CORE_WIDTH：用第 CORE_WIDTH+1 个读出（head+CORE_WIDTH）。
    epc_word      = ram_rd_data[epc_tag[2:0]][1];
    ret_next_pc_o = (commit_n < NUM_W'(CORE_WIDTH)) ? VA_W'(rdw[epc_lane].pc)
                                      : VA_W'(epc_word.pc);
    if (9'(commit_n) >= count) begin
      // 第 2/3 档：提交后 ROB 空 ⇒ 同拍 dispatch 项、flush 目标，最后用最后提交 lane 的
      // 顺序 pc+len；取指 PC（empty_pc_i）可能已超前到下一行尾，仅在无提交历史时兜底。
      ret_next_pc_o = disp_valid_i[0] ? VA_W'(disp_entry_i[0].pc)
                                      : (redir_v_q ? redir_pc_q
                                                   : (arch_next_v_eff ? arch_next_pc_eff : empty_pc_i));
    end
    // 在飞 mispredict：截断点在本拍提交后的下一个 ROB 项**之前** ⇒ 那一项（以及整窗）
    // 已被判死路径，arch next-PC 是 redirect 目标而不是阵列里的 PC（见文件头第 0 档）。
    if (epc_from_flush) begin
      ret_next_pc_o = flush_pc_i;
    end

    // 第 S 档（最高）：本组最后提交的是顺序型串行指令 ⇒ arch next-PC = 该 lane 的
    //   pc + len。它同时是"中断 epc"和"CSR/sfence 强制重取"两条通路的唯一来源，必须
    //   压过上面的在飞 mispredict 目标（那是更年轻分支的重定向，flush 仲裁里会被 W1
    //   丢弃）与 ROB 空时的 dispatch/flush 目标/取指 PC 三档猜测。
    epc_ser_ok   = (commit_n != '0) && rdw[epc_ser_lane].serializing &&
                   !rdw[epc_ser_lane].is_branch && !rdw[epc_ser_lane].is_mret &&
                   !rdw[epc_ser_lane].is_sret;
    epc_ser_pc   = VA_W'(rdw[epc_ser_lane].pc) +
                   VA_W'((rdw[epc_ser_lane].inst[1:0] == 2'b11) ? 4 : 2);
    if (epc_ser_ok) begin
      ret_next_pc_o = epc_ser_pc;
    end

    ret_csr_addr_o  = rdw[csr_lane].csr_addr;
    ret_csr_wdata_o = csr_data;    // 全相联侧表按 tag 命中（未命中时本拍不提交，见 csr_commit_fire）

    exc_commit_o = exc_found;
    exc_lane_o   = exc_lane;
    exc_pc_o     = rdw[exc_lane].pc;
    exc_cause_o  = exc_cause_sel;
    exc_tval_o   = exc_tval_sel;
    exc_tval_hi_o = exc_tval_hi_sel;
    exc_epc_from_tval_o = exc_epc_v_sel;

    retire_stall_o = (count != 9'd0) && !rdw_cmp[0];

    am_int_en_o = '0; am_int_arch_o = '0; am_int_preg_o = '0;
    am_fp_en_o  = '0; am_fp_arch_o  = '0; am_fp_preg_o  = '0;
    for (int i = 0; i < CORE_WIDTH; i++) begin
      if (i < int'(commit_n)) begin
        // I-67：fp 目的允许 arch 0（f0）；整数目的的 x0 仍然不更新 am_rat。
        if ((rdw[i].dst_arch[0] != 5'd0 || rdw[i].dst_is_fp) &&
            (rdw[i].dst_preg != 9'd0)) begin
          if (rdw[i].dst_is_fp) begin
            am_fp_en_o[i]   = 1'b1;
            am_fp_arch_o[i] = rdw[i].dst_arch[0];
            am_fp_preg_o[i] = rdw[i].dst_preg;
          end else begin
            am_int_en_o[i]   = 1'b1;
            am_int_arch_o[i] = rdw[i].dst_arch[0];
            am_int_preg_o[i] = rdw[i].dst_preg;
          end
        end
        // I-110：第二整数目的（写口 6+i）。**最年轻的写者赢**：本组内若有更年轻的
        // 已提交 lane 也写同一架构寄存器（主目的或第二目的），则本 lane 的第二个
        // 写不能放行 —— 阵列按端口号顺序落盘，6+i 恒大于 i，不抑制就会让老 lane
        // 的第二目的盖掉年轻 lane 的主目的。
        // 反方向（本 lane 的第二目的 vs 更老 lane 的主目的）无需处理：6+i > 老 lane
        // 的端口号，落点天然是更年轻的这一笔。
        if ((rdw[i].dst_arch[1] != 5'd0) && (rdw[i].dst_preg2 != 9'd0)) begin
          automatic logic sup = 1'b0;
          for (int j = i + 1; j < CORE_WIDTH; j++) begin
            if ((j < int'(commit_n)) &&
                (((rdw[j].dst_arch[0] == rdw[i].dst_arch[1]) && !rdw[j].dst_is_fp) ||
                 ((rdw[j].dst_arch[1] == rdw[i].dst_arch[1]) && (rdw[j].dst_preg2 != 9'd0))))
              sup = 1'b1;
          end
          if (!sup) begin
            am_int_en_o[CORE_WIDTH+i]   = 1'b1;
            am_int_arch_o[CORE_WIDTH+i] = rdw[i].dst_arch[1];
            am_int_preg_o[CORE_WIDTH+i] = rdw[i].dst_preg2;
          end
        end
      end
    end
    // I-206 取指侧：异常 lane 若"epc 取 tval"（跳转落到非 canonical 目标 ⇒ 参考模型
    //   把 fault 归到**目标取指**），则跳转指令本身已完成 ⇒ 它的主目的（链接寄存器）
    //   必须落进 RAT（ACT 的 fetch-fault 恢复路径 `csrw XEPC, ra` 依赖它）。
    //   例外项仍不进 commit 组（不计数、不写 ret_valid），由 trap 的 kind=10 flush 丢弃。
    if (exc_found && exc_epc_v_sel &&
        (rdw[exc_lane].dst_arch[0] != 5'd0) && (rdw[exc_lane].dst_preg != 9'd0)) begin
      am_int_en_o[4'(exc_lane)]   = 1'b1;
      am_int_arch_o[4'(exc_lane)] = rdw[exc_lane].dst_arch[0];
      am_int_preg_o[4'(exc_lane)] = rdw[exc_lane].dst_preg;
    end
  end
