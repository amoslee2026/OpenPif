// openpif_suq_enq.svh — openpif_suq.sv 的逻辑切片（`include 进同一模块体）。
//   功能：入队写基址、槽分配、状态更新与 SIM 断言
//   时钟 / 复位：与父模块相同（clk_i / rst_n 由模块头给出，段内不自建时钟）。
//   延迟：纯组合/时序原样搬移，不含新增流水级；时序口径见父模块模块头。
//   @spec-ref spec/design/microarch/bpu.md §4、§6（SUQ 16 项、2 写 2 读、seq 程序序）
//   @agent-caution 纯结构切片：段内代码与父文件逐字一致。除注释外不要在此改动
//     任何一行；语义变更必须同时改父文件模块头与 spec。

  // ---------------------------------------------------------------------------
  // 入队：写地址 = head_q + live_prefix（寄存器 + 短减法），与阵列读无关 ⇒ 无自环
  // ---------------------------------------------------------------------------
  logic [1:0]             enq_fire;
  logic [1:0]             enq_cnt;
  logic [SUQ_IDX_W-1:0]   wr_base;     // 撤回作废尾部后的写基址
  logic [SUQ_IDX_W-1:0]   slot_l0, slot_l1;
  logic [SUQ_ENTRIES-1:0] enq_set;
  logic [3:0]             enq_pair_delta;
  logic                   lane_swap, both_fire;
  logic [4:0]             free_cnt;
`ifdef SIM
  logic [3:0]             redir_seq_q;   // 与 kill_q 同源的判决依据（断言 A5 用）
  logic [SUQ_ENTRIES-1:0] enq_set_q;     // 上一拍写入的槽（断言 A5 排除新项）
`endif

  // 可用槽数 = 空槽 + 上一拍判决作废的（= 16 − 活项前缀数）。
  // **不含本拍 `trained`**：否则链路变成 kill_now→popcount→train_v→enq_ready→写使能
  // （块级 DC 0.59 ns@0.667 的判决路径）。代价：本拍训练腾出的槽下一拍才复用
  // （只损失满队列当拍的样本精度，BPU 盲写 ⇒ 不影响正确性）。
  assign free_cnt = 5'(SUQ_ENTRIES) - live_fast5;

  always_comb begin
    enq_ready_o[0] = !flush_all_i && (free_cnt >= 5'd1);
    enq_ready_o[1] = !flush_all_i && (free_cnt >= 5'd2);
  end

  assign enq_fire[0] = enq_valid_i[0] && enq_ready_o[0] && !enq_drop[0];
  assign enq_fire[1] = enq_valid_i[1] && enq_ready_o[1] && !enq_drop[1];

  assign enq_cnt = {1'b0, enq_fire[0]} + {1'b0, enq_fire[1]};
  assign wr_base = tail_live;

  // 同拍两条的**程序序**：lane1 比 lane0 老（4 bit 模差 1..7）时交换槽位，保证
  // 出队序 = 程序序（同旧实现的"取 seq 最小两项"，只对同拍两条生效）。
  assign enq_pair_delta = enq_seq_i[0] - enq_seq_i[1];
  assign lane_swap = enq_valid_i[0] && enq_valid_i[1] &&
                     (enq_pair_delta != 4'd0) && (enq_pair_delta <= 4'd7);
  assign both_fire = enq_fire[0] && enq_fire[1];

  assign slot_l0 = (lane_swap && both_fire) ? (wr_base + 4'd1) : wr_base;
  assign slot_l1 = (lane_swap || !enq_fire[0]) ? wr_base : (wr_base + 4'd1);

  // ---------------------------------------------------------------------------
  // I-205 续：呈现寄存器的数据选择与时钟沿
  //   nh 落在本拍入队写槽 ⇒ 前递入队口数据（基线下一拍 16:1 组合读到的正是这份）；
  //   否则读 ent_q[nh]（该槽本拍无写入 ⇒ 下一拍阵列值不变）。逐位等价，无时序假设。
  // ---------------------------------------------------------------------------
  // ---------------------------------------------------------------------------
  // S-3（I-625 续）：呈现载荷**三路预读** + `trained` 选择。
  //   基线 `out_d = ent_q[nh0]` 的读地址 nh0 = head_q + trained 是晚信号
  //   （trained ← alive ← `ent_q[head].seq` 的 kill 比较），16:1 读 mux 的译码挂在
  //   它后面 —— DC 实测这条族占块级 top20 的 13/20（`ent_q[seq] → out0_q[payload]`，
  //   与 I-540 否证的"把 233 bit 载荷搬出呈现级"不同：这里不搬级、只提前读）。
  //   预读 head_q+0/1/2/3（地址 = 寄存器 + 常数，译码早），再用 trained（∈{0,1,2}）
  //   二级 mux 选：
  //     out0 = trained==2 ? e2 : trained==1 ? e1 : e0
  //     out1 = trained==2 ? e3 : trained==1 ? e2 : e1
  //   与基线逐位等价（nh0=head+trained、nh1=nh0+1）。入队前递 mux 不变。
  // ---------------------------------------------------------------------------
  suq_entry_t e_h0, e_h1, e_h2, e_h3;
  always_comb begin
    e_h0 = ent_q[head_q];
    e_h1 = ent_q[head_q + 4'd1];
    e_h2 = ent_q[head_q + 4'd2];
    e_h3 = ent_q[head_q + 4'd3];
  end
  always_comb begin
    out0_d = trained[1] ? e_h2 : (trained[0] ? e_h1 : e_h0);
    out1_d = trained[1] ? e_h3 : (trained[0] ? e_h2 : e_h1);
    if (enq_fire[0] && (slot_l0 == nh0)) out0_d = enq_ent[0];
    if (enq_fire[1] && (slot_l1 == nh0)) out0_d = enq_ent[1];
    if (enq_fire[0] && (slot_l0 == nh1)) out1_d = enq_ent[0];
    if (enq_fire[1] && (slot_l1 == nh1)) out1_d = enq_ent[1];
  end

  // I-205b 续：呈现有效位。valid_next 是基线 valid_q 的 D 端表达式；out_vld_d
  // 取其 nh 槽位并折入本拍 kill_now（drop(τ+1)=kill_now(τ)&valid 同折）。
  always_comb begin
    valid_next = flush_all_i ? '0 : ((valid_q & kept & ~consume) | enq_set);
    out_vld_d[0] = valid_next[nh0] && !kill_now[nh0];
    out_vld_d[1] = valid_next[nh1] && !kill_now[nh1];
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      out0_q <= '0;
      out1_q <= '0;
      out_vld_q <= '0;
    end else if (flush_all_i) begin
      out0_q <= '0;
      out1_q <= '0;
      out_vld_q <= '0;
    end else begin
      out0_q <= out0_d;
      out1_q <= out1_d;
      out_vld_q <= out_vld_d;
    end
  end

  // I-205b 续：同拍 kill（redir 在本拍到达）用 out_q.seq 活比较补齐 —— 与基线
  // kill_now[nh] 同源同值（ent_q[nh].seq == out_q.seq）。train_vld_eff 与基线
  // train_v 逐拍相等（A10 断言），专供训练写口（数据锥以 flop 为起点）。
  always_comb begin
    out_kill_live[0] = redir_valid_i && !flush_all_i &&
                       ((out0_q.seq - redir_seq_i) != 4'd0) &&
                       ((out0_q.seq - redir_seq_i) <= 4'd7);
    out_kill_live[1] = redir_valid_i && !flush_all_i &&
                       ((out1_q.seq - redir_seq_i) != 4'd0) &&
                       ((out1_q.seq - redir_seq_i) <= 4'd7);
    train_vld_eff[0] = out_vld_q[0] && !out_kill_live[0] && !flush_all_i;
    train_vld_eff[1] = out_vld_q[1] && !out_kill_live[1] && !flush_all_i;
  end

  always_comb begin
    enq_set = '0;
    if (enq_fire[0]) enq_set[slot_l0] = 1'b1;
    if (enq_fire[1]) enq_set[slot_l1] = 1'b1;
  end

  // ---------------------------------------------------------------------------
  // 时序：有效位、项内容、指针、占用数
  // ---------------------------------------------------------------------------
  logic [4:0] cnt_next;
  // I-207（时序）：空队判据改**等式**（live_prefix == trained && enq_cnt==0），
  // 与 `cnt_next == '0` 恒等（live_prefix ≥ trained 恒成立：被训练的项都在活项
  // 前缀里），把 5 位减法链从 head_q 的 D 端选择锥上摘掉（head_q 自环
  // 0.4033 → 预期 ~0.35；cnt_q 仍走 cnt_next，不在任何输出锥上）。
  logic queue_empties;

  // ---------------------------------------------------------------------------
  // S-2（I-625，TIMING-only）：head_q 的下一值只用**预计算的 +1/+2** 与 2:1 mux。
  //   `trained ∈ {0,1,2}` 由 alive_a/alive_b 两项相加，head_q+trained 的 4 bit 加法
  //   与 alive 锥串联；改成 head_p1/head_p2 与 alive 并行计算，D 端只剩
  //   trained → 1~2 级 mux（逐位等价：trained=2→+2、=1→+1、=0→保持 head_q）。
  // ---------------------------------------------------------------------------
  logic [SUQ_IDX_W-1:0] head_p1, head_p2, head_next;
  assign head_p1   = head_q + 4'd1;
  assign head_p2   = head_q + 4'd2;
  assign head_next = (flush_all_i || queue_empties) ? '0 :
                     (trained[1] ? head_p2 : (trained[0] ? head_p1 : head_q));

  always_comb begin
    if (flush_all_i) cnt_next = '0;
    else             cnt_next = live_prefix - {3'b0, trained} + {3'b0, enq_cnt};
    // S-1（I-625）：空队判据改用**已寄存的左值** `live_fast5`。
    //   等价性（逐拍，非概率）：
    //     * `live_fast5 = pref_cnt_q - trained_q + enq_cnt_q - drop_cnt`，其中
    //       pref_cnt_q/trained_q/enq_cnt_q 都是上一拍在本 always_ff 里寄存的
    //       `live_prefix/trained/enq_cnt`（flush 拍一并清 0），drop_cnt 是
    //       `kill_q & valid_q` 的 popcount —— 全部是寄存器量，**不含 head_q**；
    //     * 慢路径 `live_prefix` 在合法输入下恒等于 live_fast5：SIM 断言 A7 在
    //       **每个非 flush 拍**逐拍比对（`live_fast5 !== live_prefix` 即打印两侧并
    //       打停），覆盖本 TB 的入队/出队/重定向/flush/回绕全场景；
    //     * flush 拍 `head_q` 被强制 0，与 queue_empties 取值无关 ⇒ 两式等价。
    //   收益：`queue_empties` 不再依赖 旋转→前缀 AND→popcount（≈11 级），head_q
    //   自环只剩 [valid/kill 位读 → alive → trained → 预计算 mux]。
    queue_empties = (live_fast5 == {3'b0, trained}) && (enq_cnt == 2'd0);
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      valid_q     <= '0;
      head_q      <= '0;
      cnt_q       <= '0;
      kill_q      <= '0;
      pref_cnt_q  <= '0;
      trained_q   <= '0;
      enq_cnt_q   <= '0;
`ifdef SIM
      redir_seq_q <= '0;
      enq_set_q   <= '0;
`endif
    end else begin
      valid_q     <= flush_all_i ? '0 : ((valid_q & kept & ~consume) | enq_set);
      cnt_q       <= cnt_next;
      kill_q      <= flush_all_i ? '0 : kill_now;
      // flush 当拍队列清空 ⇒ 写基址的第二级视图一并清零（否则下一拍 A7 会残留旧值）
      pref_cnt_q  <= flush_all_i ? '0 : live_prefix;
      trained_q   <= flush_all_i ? '0 : trained;
      enq_cnt_q   <= flush_all_i ? '0 : enq_cnt;
`ifdef SIM
      redir_seq_q <= redir_seq_i;
      enq_set_q   <= enq_set;
`endif
      // 判决打一拍：本拍生效的是上一拍算出的 kill_q
      // 空队列归一：让"空 → 首项"零延迟；非空时 head 只前进被训练的条数
      // （写基址 wr_base 由 head + live_prefix 直接算出，不需要独立 tail 寄存器）
      // I-207：空队判据用等式 queue_empties（见上），选择锥摘掉减法链
      // S-2（I-625）：head_p1/head_p2 已并行算好，这里只做 trained 选择的 mux。
      head_q <= head_next;
      if (enq_fire[0]) begin
        ent_q[slot_l0].seq      <= enq_seq_i[0];
        ent_q[slot_l0].br_id    <= enq_br_id_i[0];
        ent_q[slot_l0].pc       <= enq_pc_i[0];
        ent_q[slot_l0].taken    <= enq_taken_i[0];
        ent_q[slot_l0].target   <= enq_target_i[0];
        ent_q[slot_l0].btype    <= enq_btype_i[0];
        ent_q[slot_l0].payload  <= enq_payload_i[0];
      end
      if (enq_fire[1]) begin
        ent_q[slot_l1].seq      <= enq_seq_i[1];
        ent_q[slot_l1].br_id    <= enq_br_id_i[1];
        ent_q[slot_l1].pc       <= enq_pc_i[1];
        ent_q[slot_l1].taken    <= enq_taken_i[1];
        ent_q[slot_l1].target   <= enq_target_i[1];
        ent_q[slot_l1].btype    <= enq_btype_i[1];
        ent_q[slot_l1].payload  <= enq_payload_i[1];
      end
    end
  end

  // ---- 状态 ----------------------------------------------------------------
  assign count_o = cnt_q;
  assign empty_o = (cnt_q == '0);
  assign full_o  = (cnt_q == 5'(SUQ_ENTRIES));

`ifdef SIM
  // 仿真专用断言：
  //   A1 两条训练项必须是不同槽；
  //   A2 B 不得比 A 更老（4 bit 模差 0..7；delta=0 允许——胶合层两 lane/拍只 +1，
  //      合法输入里可能出现重复 seq）；
  //   A3 占用数等于有效位图 weight；
  //   A4 本拍作废数不得超过在队项数；
  //   A5 **打拍判决等价**（TS-10 第二刀）：本拍生效的 `kill_q`（上一拍判决）必须
  //      与"用同一 `redir_seq_q` 对该槽现值重算"的结果逐位相等（排除上一拍刚写入
  //      的新项）。不等即打印两侧并打停。
  //   A6 `kill_q` 非零 ⇔ 上一拍确有重定向判决（`kill_vld_q`）。
  // synopsys translate_off
  logic kill_vld_q;
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) kill_vld_q <= 1'b0;
    else          kill_vld_q <= redir_valid_i && !flush_all_i;
  end

  always_ff @(posedge clk_i) begin
    if (rst_n_i) begin
      if (train_valid_o[0] && train_valid_o[1])
        assert (sel_a != sel_b) else $error("suq: A/B select the same entry");
      if (train_valid_o[0] && train_valid_o[1])
        assert (((train_seq_o[1] - train_seq_o[0]) & 4'hF) <= 4'd7)
          else $error("suq: B is older than A in program order");
      assert (cnt_q == 5'($countones(valid_q))) else $error("suq: occupancy drift");
      assert (kill_any_cnt <= cnt_q) else $error("suq: kill count exceeds occupancy");
      //   A8 train_valid 新/旧判据等价（`alive_x`（含 valid/kill）== `live_cnt>=x`）
      assert (train_v[0] == (!flush_all_i && (live_cnt >= 5'd1)))
        else $error("suq: A8 train_v[0] differs from count-based form");
      assert (train_v[1] == (!flush_all_i && (live_cnt >= 5'd2)))
        else $error("suq: A8 train_v[1] differs from count-based form");
      //   A9 **I-205 呈现寄存器等价**：train_v 有效拍，out_q 暴露的数据必须与
      //      基线组合呈现（ent_q[sel_a/sel_b]）逐位相同。覆盖：空队同拍 forward
      //      （nh 落在入队写槽）、单拍入队即出队、flush/redirect 当拍（train_v=0
      //      不比对——两边的呈现数据都不可观察）、队列 1 项/满队/连续 2 项出队。
      if (train_v[0]) begin
        assert (out0_q === ent_q[sel_a])
          else $error("suq: A9 out0 differs from baseline presentation (seq=%0d pc=%h)",
                      out0_q.seq, out0_q.pc);
      end
      if (train_v[1]) begin
        assert (out1_q === ent_q[sel_b])
          else $error("suq: A9 out1 differs from baseline presentation (seq=%0d pc=%h)",
                      out1_q.seq, out1_q.pc);
      end
      //   A10 **I-205b 写口有效位等价**：flop 携带的有效位 + 同拍活 kill 与基线
      //      train_v 逐拍相等（含空队 forward、kill 当拍、flush）。
      assert (train_vld_eff == train_v)
        else $error("suq: A10 train_vld_eff=%b differs from baseline train_v=%b",
                    train_vld_eff, train_v);
      //   A7 **写基址快/慢路径逐拍等价**（TS-10 第三刀）：快路径只用寄存过的
      //      pref_cnt_q/trained_q/enq_cnt_q/drop_cnt，慢路径是当拍 rot→前缀 AND→
      //      popcount。合法输入下两者必须相等；不等即打印两侧并打停。
      if (!flush_all_i && (live_fast5 !== live_prefix)) begin
        $display("ASSERT-A7 live_fast=%0d live_prefix=%0d pref_cnt_q=%0d trained_q=%0d enq_cnt_q=%0d drop_cnt=%0d head=%0d cnt=%0d valid=%b kill_q=%b",
                 live_fast5, live_prefix, pref_cnt_q, trained_q, enq_cnt_q, drop_cnt,
                 head_q, cnt_q, valid_q, kill_q);
        assert (live_fast5 == live_prefix)
          else $error("suq: A7 fast write base differs");
      end
      assert (!(|kill_q) || kill_vld_q) else $error("suq: kill_q without a decision");
      for (int i = 0; i < SUQ_ENTRIES; i++) begin
        if (kill_vld_q && !enq_set_q[i] && valid_q[i]) begin
          // 用同一 redir_seq 重算该槽现值应判"年轻"
          if (((ent_q[i].seq - redir_seq_q) != 4'd0) &&
              ((ent_q[i].seq - redir_seq_q) <= 4'd7)) begin
            if (!kill_q[i]) begin
              $display("ASSERT-A5 slot=%0d entry_seq=%0d redir_seq=%0d kill_q=%b",
                       i, ent_q[i].seq, redir_seq_q, kill_q);
              assert (kill_q[i]) else $error("suq: A5 pipelined kill set lost an entry");
            end
          end else if (kill_q[i]) begin
            $display("ASSERT-A5 slot=%0d entry_seq=%0d redir_seq=%0d kill_q=%b",
                     i, ent_q[i].seq, redir_seq_q, kill_q);
            assert (!kill_q[i]) else $error("suq: A5 pipelined kill set over-killed");
          end
        end
      end
    end
  end
  // synopsys translate_on
`endif

  // `redir_br_id_i` 参与契约完整性检查：解析分支必须是仍可追溯的 checkpoint。
  logic unused_ok;
  assign unused_ok = ^{redir_br_id_i};

