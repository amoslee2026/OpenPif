// openpif_rob_flush.svh — ROB 分段：CSR 侧表释放、完成口空闲指示（wb_ready）、
//   指针更新与 flush（head/tail/count/win_lim D 端 + 寄存块）、状态窗重锚、
//   SIM 不变量断言（p1-mirror/win-lim/I-180/retire-stuck）。
//   被 openpif_rob.sv `include`。

  // ---- CSR 侧表释放 -------------------------------------------------------
  // 释放**必须**在本拍（退休拍）算出：`wb_ready_o = csr_alloc_ok && ~&csr_v_q`
  // 的语义被 `tb_openpif_rob` R7 钉死（「一次提交后一拍内 ready 回升」），寄存
  // 一拍会迟到一拍 ⇒ R7 FAIL。锥深由组扫描侧负责（见 group_scan），这里不加拍。
  always_comb begin
    csr_rel_v = '0;
    for (int e = 0; e < CSR_N; e++) begin
      // 退休提交（该 tag 的写数据已在本拍组合输出）
      if (csr_commit_fire && csr_v_q[e] && (csr_tag_q[e] == rdw[csr_lane].rob_tag)) csr_rel_v[e] = 1'b1;
      // 全截断：窗口整体作废
      if (flush_valid_i && (flush_kind_i == 2'b10)) csr_rel_v[e] = 1'b1;
      // 出窗项（部分截断后残留）：其 tag 再也不会被退休匹配，必须回收，
      // 否则侧表会被陈旧项占满（表满时 wb_ready_o=0）。
      if (csr_v_q[e] && !win_hit(csr_tag_q[e])) csr_rel_v[e] = 1'b1;
    end
  end

  // ---- 完成口空闲指示（结构上恒 1，见文件头）------------------------------
  always_comb begin
    // ready 的真实语义：本拍到达的写回能全部落表（csr_alloc_ok）**且**下拍还有
    // 空槽。只用**寄存的**占用位（与分配器同一份判据）：本拍释放的槽下一拍才
    // 复用，所以这里不必、也不能看 `csr_rel_v`（它要等退休组形成）。
    wb_ready_o = csr_alloc_ok && ~&csr_v_q;
  end

  // ---- 指针更新与 flush ---------------------------------------------------
  // （`flush_tail/tail_next/head_next` 声明已前置到 r_win 影子重填之前。）
  logic [7:0]    win_lim_d;
  logic          flush_apply;

  always_comb begin
    automatic logic [7:0] d8 = flush_tag_i - head_q[7:0];
    flush_apply = flush_valid_i &&
                  (((9'(d8) < count) && (flush_kind_i == 2'b01)) || (flush_kind_i == 2'b10));
    head_next   = head_q + 9'(commit_n);
    // kind=01：保留到 flush_tag（含）；kind=10：本拍提交的 commit_n 条留下，其余全作废
    if (flush_kind_i == 2'b10) begin
      flush_tail = head_next;
    end else begin
      flush_tail = head_q + 9'(d8) + 9'd1;
      // 部分截断点比本拍提交还老 ⇒ 不能把 tail 退到 head 之前（count 会回绕）
      if (9'(d8) + 9'd1 < 9'(commit_n)) flush_tail = head_next;
    end
    tail_next   = flush_apply ? flush_tail : (tail_q + 9'(disp_cnt));
    // `count_q` 的下一拍值 = 下一拍指针差。非 flush 拍把它改写成「本拍计数 + 窄 delta」：
    //   (tail_q + disp_cnt) − (head_q + commit_n)
    // = count_q + disp_cnt − commit_n      （R4：count_q ≡ tail_q − head_q，整数意义）
    // 目的是**去掉 count 锥上的两个 10 位加**（head_next/tail_next 先算再相减）：
    // 多 Vt 下 `u_rob/head_q → u_rob/count_q[8]` 是 0.51 ns 并列最差锥之一，
    // 其尾段正是这两级宽加 + 减法。值逐位不变，零拍。
    // flush 拍（罕见，且锥起点不是组形成）保留原式，避免改写引入边界差。
    // 3 输入 CSA + 单个 9 bit CPA：count_q + disp_cnt − commit_n 用 ~commit_n+1
    //   折叠进位，尾段只留一级进位链（v4 的 pw_q/dec_uop → count_q 锥尾段是
    //   两级宽加；CSA 信用 +1 折进第二操作数最低位，逐位等价）。
    begin
      automatic logic [8:0] ca, cb, cc, cs, cp;
      ca = count_q;
      cb = 9'(disp_cnt);
      cc = ~9'(commit_n);
      cs = ca ^ cb ^ cc;
      cp = (ca & cb) | (ca & cc) | (cb & cc);
      count_next = flush_apply ? (tail_next - head_next)
                               : (cs + {cp[7:0], 1'b1});
    end
    // 窗上限寄存器 `win_lim_q = head + count`（见 `win_hit`）。非 flush 拍
    // head += commit_n、count += disp_cnt − commit_n ⇒ **lim += disp_cnt**：
    // 与 count_q 用同一个"窄 delta"技巧，避免 commit_n → head_next → +count 的
    // 两级宽加落到 lim 的 D 上（flush 拍直接取 tail_next，与 count_next 同源）。
    win_lim_d = flush_apply ? tail_next[7:0] : (win_lim_q + 8'(disp_cnt));
    // 下一拍的「tail + lane」：`tail_next` 已经是下一拍的 `tail_q`（含 flush 回退），
    // 再加常量 lane。只在本模块的寄存器 D 端出现，不在任何输出锥上。
    for (int l = 0; l < CORE_WIDTH; l++) tail_plus_d[l] = tail_next[7:0] + 8'(l);
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      head_q    <= '0;
      tail_q    <= '0;
      count_q   <= '0;
      win_lim_q <= '0;
      // 复位后第一拍的 `tail_q + l` = `0 + l`（tail_next 在复位拍不可用）
      for (int l = 0; l < CORE_WIDTH; l++) tail_plus_q[l] <= 8'(l);
    end else begin
      head_q    <= head_next;
      tail_q    <= tail_next;
      count_q   <= count_next;
      win_lim_q <= win_lim_d;
      tail_plus_q <= tail_plus_d;
    end
  end

  // ---- 状态窗重锚（12 位位置索引；设计与等价性见声明处）-----------------
  // B1/B2（I-608）保留：`wb_off_q[w] = wb_tag_i[w] − head_q`、
  //   `disp_off_q[l] = disp_tag[l] − head_q` 只依赖寄存器 head_q 与端口 tag（早到）；
  //   位置比较 `off == commit_n + j` 中只有 `commit_n` 来自组形成锥 ⇒ 覆盖项对它的
  //   依赖只剩 1 级比较（旧式是 8 位加 + 12 路地址译码）。
  logic [WB_N-1:0][7:0]              wb_off_q;
  logic [CORE_WIDTH-1:0][7:0]        disp_off_q;
  always_comb begin
    for (int w = 0; w < WB_N; w++) wb_off_q[w] = wb_tag_i[w] - head_q[7:0];
    for (int l = 0; l < CORE_WIDTH; l++) disp_off_q[l] = disp_tag[l] - head_q[7:0];
  end
  // 窗外基值的补项读：地址 = head_q + 12 + r（只含寄存器 head_q）⇒ 与组形成锥并行。
  // 权威表在这里仍是**上一拍沿后**的值（NBA），与旧 `r_*_d` 的 `completed_q[t2]`
  // 同一份；本拍 WB/dispatch 覆盖在下面统一套。
  always_comb begin
    for (int r = 0; r < 6; r++) begin
      automatic logic [7:0] t = head_q[7:0] + 8'(2*CORE_WIDTH + r);
      rf_c[r]   = completed_q[t];
      rf_x[r]   = exception_q[t];
      rf_s[r]   = ser_done_q[t];
      rf_f[r]   = fflags_q[t];
      rf_pn[r]  = wb_pend_q[t];
    end
  end
  always_comb begin
    for (int j = 0; j < 2*CORE_WIDTH; j++) begin
      automatic int         idx  = int'(commit_n) + j;   // 该位置 tag 在 head_q 偏移系里的偏移
      automatic logic [3:0] pidx = (idx < 2*CORE_WIDTH) ? 4'(idx) : 4'd0;
      automatic logic [2:0] ridx = (idx >= 2*CORE_WIDTH) ? 3'(idx - 2*CORE_WIDTH) : 3'd0;
      automatic logic [7:0] off  = 8'(idx);
      automatic logic       c, x, s_, pn;
      automatic logic [4:0] f;
      // ① 基值：窗内（idx < 12）⇒ 上一拍的位置值；窗外 ⇒ 补项读。两者都是
      //    上一拍末尾的权威状态 A_prev(head_q + idx)。
      c  = (idx < 2*CORE_WIDTH) ? r_pos_c[pidx]  : rf_c[ridx];
      x  = (idx < 2*CORE_WIDTH) ? r_pos_x[pidx]  : rf_x[ridx];
      s_ = (idx < 2*CORE_WIDTH) ? r_pos_s[pidx]  : rf_s[ridx];
      f  = (idx < 2*CORE_WIDTH) ? r_pos_f[pidx]  : rf_f[ridx];
      pn = (idx < 2*CORE_WIDTH) ? r_pos_pn[pidx] : rf_pn[ridx];
      // ② 本拍 WB（优先级与 `completed_q/...` 触发器块逐条同源）
      for (int w = 0; w < WB_N; w++) begin
        if (wb_valid_i[w] && (wb_off_q[w] == off)) begin
          if (wb_exc_valid_i[w]) begin c = 1'b1; x = 1'b1; pn = 1'b0; end
          else if (pn)             pn = 1'b0;
          else                     c  = 1'b1;
          s_ = s_ | wb_ser_done_i[w];
          f  = f  | wb_fflags_i[w];
        end
      end
      // ③ dispatch 复用同 tag ⇒ 清（最后写，以新项为准）；派发期异常（`exc_cause`）
      //    直接置完成+异常且不留欠账（与触发器块第 4 步逐条同源，I-15/I-110）
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (disp_valid_i[l] && (disp_off_q[l] == off)) begin
          c = 1'b0; x = 1'b0; s_ = 1'b0; f = '0;
          pn = (disp_entry_i[l].dst_arch[1] != 5'd0) && (disp_entry_i[l].dst_preg2 != 9'd0);
          if (disp_entry_i[l].exc_cause != EXC_NONE) begin
            c  = 1'b1;
            x  = 1'b1;
            pn = 1'b0;
          end
        end
      end
      r_pos_c_d[j]  = c;
      r_pos_x_d[j]  = x;
      r_pos_s_d[j]  = s_;
      r_pos_f_d[j]  = f;
      r_pos_pn_d[j] = pn;
    end
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      r_pos_c <= '0;  r_pos_x <= '0;  r_pos_s <= '0;  r_pos_f <= '0;  r_pos_pn <= '0;
    end else begin
      r_pos_c  <= r_pos_c_d;
      r_pos_x  <= r_pos_x_d;
      r_pos_s  <= r_pos_s_d;
      r_pos_f  <= r_pos_f_d;
      r_pos_pn <= r_pos_pn_d;
    end
  end

  // ---- P1：retire payload 镜像不变量（SIM-only，常开）--------------------
  //   `pw_q[l].rob_tag == head_q[7:0] + l`（l < min(6, count)）——镜像即"阵列的
  //   head 视图"；任何移位/补项/旁路错误都会在这里第一拍暴露。
  //   必须包在 `ifndef SYNTHESIS`：DC 会报 ELAB-300（`rst_n` 不在事件表达式里的
  //   测试），并把整块 elaborate 判错 ⇒ 网表退化成部分设计（实测 cells 126k、无 pw_q）。
`ifndef SYNTHESIS
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (rst_n) begin
      for (int l = 0; l < CORE_WIDTH; l++)
        if (9'(l) < count && (pw_q[l].rob_tag != (head_q[7:0] + 8'(l))))
          $error("rob: [p1-mirror] lane %0d holds tag %0d, expected %0d (head=%0d count=%0d)",
                 l, pw_q[l].rob_tag, head_q[7:0] + 8'(l), head_q[7:0], count);
    end
  end

  // ---- 窗上限寄存器不变量（W1Rob，SIM-only）-------------------------------
  //   `win_lim_q` 必须恒等于 `head_q + count_q`：`win_hit` 用它替代
  //   `(tag − head) < count`（两次 8 bit 序比较，见 win_hit 注释）。delta 更新
  //   （`lim += disp_cnt`，flush 拍取 `tail_next`）一旦与 head/count 脱钩，判窗会
  //   静默错位 ⇒ 完成项被当作出窗丢弃（ROB 头部卡死）或旁路进陈旧项。
  always_ff @(posedge clk_i) begin
    if (rst_n && (win_lim_q !== (head_q[7:0] + count_q[7:0])))
      $error("rob: [win-lim] win_lim_q=%0d != head+count=%0d (head=%0d count=%0d)",
             win_lim_q, head_q[7:0] + count_q[7:0], head_q[7:0], count_q);
  end
`endif

  // I-51 死锁根因（2026-11-19）：rob tag 只有 ROB_W=8 位，而**所有**冲刷/写回
  // 门控都用 8 位有符号年龄比较（`rob_younger`/`tag_younger` = `$signed(a-b)>0`），
  // 在飞 uop 数一旦 ≥128，同一个 8 位差值既可能是"更年轻"也可能是"更老"——
  // 于是出现"写回被 flush 门控杀掉、但该 uop 没被 ROB 的 tag 冲刷真正移除"，
  // 完成位永远为 0 ⇒ ROB 头部卡死（hp10 实测 rob=141、head tag 完成位=0）。
  // 设计参数注释（PRF_FP_ENTRIES = 128 in-flight + 32 arch）本来就假定在飞 ≤128，
  // 这里把派发上限对齐到该假定：最多在飞 128 条，年龄比较重新变成单值。
  // 结构上限仍是 256 项（head/tail 9 位），只是派发窗口收窄。
  always_comb begin
    rob_count_o    = count;
    rob_empty_o    = (count == 9'd0);
    rob_full_o     = (count > 9'(ROB_INFLIGHT_MAX - CORE_WIDTH));
    rob_head_ext_o = head_q;
    rob_tail_ext_o = tail_q;
    rob_tail_plus_o = tail_plus_q;
  end

`ifndef SYNTHESIS
  // I-180（常开）：中断 epc 不得取到被在飞 mispredict 判死的 ROB 项。
  //   规则见文件头第 0 档：截断点比 `head+commit_n` 更老时，arch next-PC 只能是
  //   redirect 目标。这条断言把规则钉死在这里，防止后续改动把档位优先级调回去。
  //   例外（第 S 档）：本组最后提交的是顺序型串行指令时，arch next-PC = 该 lane 的
  //   pc+len，它既不是 ROB 里的死路径项、也不是更年轻分支的 redirect 目标 ——
  //   两种用途（中断 epc / CSR·sfence 重取）都要求 pc+len，故 S 档优先不算违规。
  always_ff @(posedge clk_i) begin
    if (rst_n && epc_from_flush && !epc_ser_ok && (ret_next_pc_o !== flush_pc_i))
      $error("rob I-180: epc %016x is a dead-path PC (redirect pc %016x, head=%0d flush_tag=%0d nxt=%0d)",
             ret_next_pc_o, flush_pc_i, head_q[7:0], flush_tag_i,
             head_q[7:0] + 8'(commit_n));
  end

  // 结构性活性断言（SIM）：**已完成的 ROB 头项必须在 N 拍内退休**。
  //   判据只看"头项已就绪"（已完成、非异常、串行项已 ser_done、下游 ret_ready），
  //   不看"退休数不涨" —— 后者会把低 IPC / 长延迟停顿误判成死锁。
  //   动机：m2_amo 的停摆形状是"ROB 头 `bne a0,t3` 两操作数已相等、LQ 无等待、
  //   blk_o 从未拉起、MSHR 空闲"，即**完成项在，却永远退不出去**；根因不在 ROB，
  //   而是更老的 misaligned AMO 被塞进 `amo_q` 后自陷 flush 不清自身，`amo_busy`
  //   永久挡住发射口（见 rtl/lsu/openpif_lsu.sv `amo_push`）。这条断言把"完成
  //   但退不出"在任何来源下都钉死成一条可复现的报错，而不是靠 TB 的 20K 拍看门狗。
  localparam int RETIRE_STUCK_MAX = 4096;
  integer rob_head_stuck_cnt;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      rob_head_stuck_cnt <= 0;
    end else if ((count == 9'd0) || (commit_n != '0) || !ret_ready_i ||
                 !rdw_cmp[0] || kill_young[0] || rdw_exc[0] ||
                 (rdw[0].serializing && !rdw_ser[0])) begin
      rob_head_stuck_cnt <= 0;
    end else begin
      rob_head_stuck_cnt <= rob_head_stuck_cnt + 1;
      if (rob_head_stuck_cnt == RETIRE_STUCK_MAX)
        $error("rob: head-ready uop not retired for %0d cycles (head=%0d tag=%0d pc=%016x inst=%08x serial=%0b comp=%0b)",
               RETIRE_STUCK_MAX, head_q[7:0], head_q[7:0], rdw[0].pc, rdw[0].inst,
               rdw[0].serializing, completed_q[head_q[7:0]]);
    end
  end
`endif
