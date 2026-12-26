// openpif_suq_kill.svh — openpif_suq.sv 的逻辑切片（`include 进同一模块体）。
//   功能：作废/保留前缀计算、出队呈现寄存器与训练抑制
//   时钟 / 复位：与父模块相同（clk_i / rst_n 由模块头给出，段内不自建时钟）。
//   延迟：纯组合/时序原样搬移，不含新增流水级；时序口径见父模块模块头。
//   @spec-ref spec/design/microarch/bpu.md §4、§6（SUQ 16 项、2 写 2 读、seq 程序序）
//   @agent-caution 纯结构切片：段内代码与父文件逐字一致。除注释外不要在此改动
//     任何一行；语义变更必须同时改父文件模块头与 spec。
  typedef struct packed {
    logic [3:0]              seq;
    logic [BR_ID_W-1:0]      br_id;
    logic [VA_W-1:0]         pc;
    logic                    taken;
    logic [VA_W-1:0]         target;
    logic [2:0]              btype;
    logic [PAYLOAD_W-1:0]    payload;   // 训练元数据（openpif_bpu_pkg::bpu_meta_t）
  } suq_entry_t;

  logic [SUQ_ENTRIES-1:0] valid_q;
  suq_entry_t             ent_q [SUQ_ENTRIES];
  logic [SUQ_IDX_W-1:0]   head_q;      // 最老项（下一拍训练）
  logic [4:0]             cnt_q;       // 在队项数 == popcount(valid_q)

  // ---------------------------------------------------------------------------
  // 作废（重定向 / flush）：更年轻的项 = 队尾连续段 ⇒ 逐槽并行比较 + 计数
  //   16 个 4 bit 模差比较全并行（无扫描链）；popcount 只用于"作废条数"。
  // ---------------------------------------------------------------------------
  logic [SUQ_ENTRIES-1:0] kill_now;    // 同拍组合判决（slot 位图）
  logic [SUQ_ENTRIES-1:0] kill_q;      // 判决打一拍（下一拍生效，驱动存储维护）
  logic [SUQ_ENTRIES-1:0] drop;        // 本拍要清掉的槽 = kill_q & valid_q
  logic [SUQ_ENTRIES-1:0] kill_any;    // 训练抑制用（本拍新判决 ∪ 上一拍判决）
`ifdef SIM
  logic [4:0]             kill_any_cnt;   // 仅断言用（A4/A8）
`endif
  logic [3:0]             ent_delta [SUQ_ENTRIES];
  logic [1:0]             enq_drop;    // 同拍入队项被重定向/flush 丢弃
`ifdef SIM
  logic [2:0]             k0, k1, k2, k3;
`endif

  always_comb begin
    for (int i = 0; i < SUQ_ENTRIES; i++)
      ent_delta[i] = ent_q[i].seq - redir_seq_i;

    // 组合判决：只挂在 1 bit 用途（入队过滤 / 训练抑制）与 kill_q 的 D 端
    for (int i = 0; i < SUQ_ENTRIES; i++)
      kill_now[i] = valid_q[i] && redir_valid_i &&
                    (ent_delta[i] != 4'd0) && (ent_delta[i] <= 4'd7);

    drop     = kill_q & valid_q;
    kill_any = kill_now | drop;

`ifdef SIM
    // kill_any_cnt：只给断言（A4/A8），不进任何时序路径
    k0 = '0; k1 = '0; k2 = '0; k3 = '0;
    for (int i = 0; i < 4; i++) begin
      k0 = k0 + {2'b0, kill_any[i]};
      k1 = k1 + {2'b0, kill_any[i + 4]};
      k2 = k2 + {2'b0, kill_any[i + 8]};
      k3 = k3 + {2'b0, kill_any[i + 12]};
    end
    kill_any_cnt = {2'b0, k0} + {2'b0, k1} + {2'b0, k2} + {2'b0, k3};
`endif

    enq_drop[0] = flush_all_i ||
                  (redir_valid_i && ((enq_seq_i[0] - redir_seq_i) != 4'd0) &&
                   ((enq_seq_i[0] - redir_seq_i) <= 4'd7));
    enq_drop[1] = flush_all_i ||
                  (redir_valid_i && ((enq_seq_i[1] - redir_seq_i) != 4'd0) &&
                   ((enq_seq_i[1] - redir_seq_i) <= 4'd7));
  end

  // ---------------------------------------------------------------------------
  // 活项前缀：从 head 起"连续未被作废"的项数（队内无空洞 ⇒ 下标连续）
  //   合法输入下被作废项就是队尾连续段 ⇒ live_prefix = cnt_q − 作废数；
  //   若输入违反 I-1'（中间项被判年轻），这里退化为"从第一个被作废项起全部丢弃"
  //   （保守：多丢样本，不产生错误训练，也不会让 head/tail/计数失去一致）。
  //   实现：drop 按 head 旋转到 head 原点 → 并行前缀 AND（4 级）→ popcount。
  //   **只吃寄存过的 drop（kill_q）**：输入端口 i_restore_seq 不在本链上。
  // ---------------------------------------------------------------------------
  logic [15:0] live_vec, live_rot;
  logic [15:0] alive;
  logic [15:0] pa1, pa2, pa3, pref;
  logic [15:0] kept;            // 保留的槽（head 起 live_prefix 个，旋转回绝对下标）
  logic [4:0]  live_prefix;
  logic [2:0]  r0, r1, r2, r3;
  logic        alive_a, alive_b;      // 训练抑制（含本拍新判决）
  // ---- 写基址的第二级（TS-10 第三刀）：上一拍的前缀视图 + 修正项 --------------
  logic [1:0]  trained_q, enq_cnt_q;  // 上一拍出队/入队条数（修正前缀数）
  logic [4:0]  pref_cnt_q;            // 上一拍 popcount(pref_q)（寄存，见下）
  logic [4:0]  drop_cnt;              // 本拍被清掉的条数 = popcount(drop)
  logic [4:0]  live_fast5;            // 快路径"活项前缀数"（只用寄存器 + 短加减）
  logic [3:0]  live_fast;             // 其低 4 位（写基址用；16 项满环 ⇒ 0，与 head+16≡head 一致）
  logic [2:0]  d0, d1, d2, d3;
  logic [SUQ_IDX_W-1:0] tail_live;   // 保留区间之后的第一个槽（= 写基址）

  always_comb begin
    live_vec = valid_q & ~drop;

    live_rot = live_vec;
    if (head_q[0]) live_rot = {live_rot[0],  live_rot[15:1]};
    if (head_q[1]) live_rot = {live_rot[1:0],  live_rot[15:2]};
    if (head_q[2]) live_rot = {live_rot[3:0],  live_rot[15:4]};
    if (head_q[3]) live_rot = {live_rot[7:0],  live_rot[15:8]};

    alive = live_rot;
    pa1 = alive & {alive[14:0], 1'b1};
    pa2 = pa1   & {pa1[13:0],  2'b11};
    pa3 = pa2   & {pa2[11:0],  4'hF};
    pref = pa3  & {pa3[7:0],   8'hFF};

    r0 = '0; r1 = '0; r2 = '0; r3 = '0;
    for (int i = 0; i < 4; i++) begin
      r0 = r0 + {2'b0, pref[i]};
      r1 = r1 + {2'b0, pref[i + 4]};
      r2 = r2 + {2'b0, pref[i + 8]};
      r3 = r3 + {2'b0, pref[i + 12]};
    end
    live_prefix = {2'b0, r0} + {2'b0, r1} + {2'b0, r2} + {2'b0, r3};

    // kept：把 pref 反向旋转回绝对下标
    kept = pref;
    if (head_q[0]) kept = {kept[14:0], kept[15]};
    if (head_q[1]) kept = {kept[13:0], kept[15:14]};
    if (head_q[2]) kept = {kept[11:0], kept[15:12]};
    if (head_q[3]) kept = {kept[7:0],  kept[15:8]};

    alive_a = valid_q[head_q] && !kill_any[head_q];
    alive_b = valid_q[head_q + 4'd1] && !kill_any[head_q + 4'd1];

    // drop 条数（只吃寄存过的 kill_q/valid_q）
    d0 = '0; d1 = '0; d2 = '0; d3 = '0;
    for (int i = 0; i < 4; i++) begin
      d0 = d0 + {2'b0, drop[i]};
      d1 = d1 + {2'b0, drop[i + 4]};
      d2 = d2 + {2'b0, drop[i + 8]};
      d3 = d3 + {2'b0, drop[i + 12]};
    end
    drop_cnt = {2'b0, d0} + {2'b0, d1} + {2'b0, d2} + {2'b0, d3};

    // 快速"活项前缀数"：上一拍的前缀数 − 上一拍出队 + 上一拍入队 − 本拍作废。
    // 与慢路径 `live_prefix`（rot→前缀 AND→popcount，当拍）在合法输入下恒等，
    // SIM 断言 A7 逐拍比对；写基址只用这条快路径 ⇒ 组合深度从 4+4+3 降到 3+3。
    live_fast5 = pref_cnt_q - {3'b0, trained_q} + {3'b0, enq_cnt_q} - drop_cnt;
    live_fast  = live_fast5[SUQ_IDX_W-1:0];
    tail_live  = head_q + live_fast;
  end

  // ---------------------------------------------------------------------------
  // 出队：队头两项（队内无空洞 ⇒ 只用计数判有效）
  // ---------------------------------------------------------------------------
`ifdef SIM
  logic [4:0]           live_cnt;      // 仅断言用：扣掉本拍作废后的在队项数
  assign live_cnt = cnt_q - kill_any_cnt;
`endif
  logic [1:0]           train_v;
  logic [SUQ_IDX_W-1:0] sel_a, sel_b;
  logic [1:0]           pop;           // 本拍真正出队（ready 握手成立）
  logic [1:0]           trained;       // 本拍实际训练条数（0..2）
  logic [SUQ_ENTRIES-1:0] consume;     // 本拍被训练的槽

  // train_valid 与 train_ready 无关（valid/ready 握手）：反压时输出保持不变。
  // **不再用 `live_cnt >= N` 判据**：`alive_x` 已含 `valid_q` 与 kill 两项，与之等价，
  // 但把 popcount 从 `train_v → trained → head_q/cnt_q` 这条 reg2reg 路径上摘掉
  // （0.5 ns 档 `head_q→head_q` 0.54 ns 的元凶是 3 级 FA 加法链）。
  assign train_v[0] = !flush_all_i && alive_a;
  assign train_v[1] = !flush_all_i && alive_b;
  assign pop[0]     = train_v[0] && train_ready_i;
  assign pop[1]     = train_v[1] && train_ready_i;
  assign trained    = {1'b0, pop[0]} + {1'b0, pop[1]};

  assign sel_a = head_q;
  assign sel_b = head_q + 4'd1;

  // ---- I-205：出队呈现寄存器（output register）声明 ----
  suq_entry_t             enq_ent [2];
  logic [SUQ_IDX_W-1:0]   nh0, nh1;
  suq_entry_t             out0_d, out1_d;
  suq_entry_t             out0_q, out1_q;
  // I-205b：出队**有效位**也随呈现寄存器携带，砍掉 head_q → train_vld → uBTB
  // 旁路选择 → o_f1_* 的最后一截选择锥。out_vld_d = 基线下一拍 alive 中**本拍
  // 可预计算**的部分（valid_next[nh] && !kill_now(τ)[nh]；drop(τ+1)=kill_now(τ)
  // 同折入）；同拍 kill_now(τ+1) 用 out_q.seq 与 redir_seq 的活比较补齐
  // （基线 kill_now[nh] 同源同值：ent_q[nh].seq == out_q.seq）。
  // train_v/pop/consume/head/cnt 仍走基线 alive（仅内部记账，无输出外延）；
  // out_vld_q && !live_kill 与基线 train_v 逐拍相等（A10 断言锁定）。
  logic [SUQ_ENTRIES-1:0] valid_next;
  logic [1:0]             out_vld_d, out_vld_q, out_kill_live;
  logic [1:0]             train_vld_eff;

  assign train_valid_o = train_vld_eff;

  always_comb begin
    consume = '0;
    if (pop[0]) consume[sel_a] = 1'b1;
    if (pop[1]) consume[sel_b] = 1'b1;
  end

  // ---------------------------------------------------------------------------
  // I-205（时序）：出队**呈现寄存器**（output register）
  //
  //   基线的出队载荷是 `ent_q[head_q]` 的 16:1 组合读：head_q → 阵列读 → 训练
  //   写口 → uBTB 写旁路比较/选择 → o_f1_target，一条单拍链，是 bpu 块 0.4 ns
  //   flat 最差端点 `u_suq/head_q_reg[0] → o_f1_target[1][13]`（0.4863 ns）的
  //   成员。这里把呈现数据打一拍：
  //     * 下一拍的呈现槽 `nh0/nh1 = head_q + trained (+1)` 本拍即可组合算出；
  //     * 数据源按槽二选一（按构造逐位等价，无任何时序假设）：
  //         - nh 落在本拍入队写槽（slot_l0/slot_l1）⇒ 取**入队口**数据——基线在
  //           下一拍经 16:1 组合读到的正是本拍末写入的这一份；
  //         - 否则读 ent_q[nh]——该槽本拍无写入 ⇒ 下一拍阵列值不变，与基线
  //           下一拍组合读逐位相同；
  //     * `train_v/pop/consume/head_q/cnt_q/valid_q/kill` 全部维持基线（出队
  //       有效性仍是 `valid_q[head]` + kill 活性门控，逐拍计算，不在寄存器里
  //       折叠 kill——重定向当拍抑制行为与基线完全一致）；
  //     * `train_*_o` 改由 out_q flop 直驱 ⇒ head_q 与阵列 16:1 读离开训练写口
  //       数据锥（写口数据与 uBTB 旁路数据源 = out_q flop）。
  //   flush_all 当拍清 out_q（基线下一拍呈现 ent_q[0] 的垃圾、被 train_v=0 压掉；
  //   两者的呈现数据都不可观察，功能等价）。
  // ---------------------------------------------------------------------------
  // 声明见上方 train_valid_o 之前（I-205/I-205b 块）。
  always_comb begin
    enq_ent[0] = '0;
    enq_ent[0].seq     = enq_seq_i[0];
    enq_ent[0].br_id   = enq_br_id_i[0];
    enq_ent[0].pc      = enq_pc_i[0];
    enq_ent[0].taken   = enq_taken_i[0];
    enq_ent[0].target  = enq_target_i[0];
    enq_ent[0].btype   = enq_btype_i[0];
    enq_ent[0].payload = enq_payload_i[0];
    enq_ent[1] = '0;
    enq_ent[1].seq     = enq_seq_i[1];
    enq_ent[1].br_id   = enq_br_id_i[1];
    enq_ent[1].pc      = enq_pc_i[1];
    enq_ent[1].taken   = enq_taken_i[1];
    enq_ent[1].target  = enq_target_i[1];
    enq_ent[1].btype   = enq_btype_i[1];
    enq_ent[1].payload = enq_payload_i[1];
  end

  assign nh0 = head_q + SUQ_IDX_W'(trained);
  assign nh1 = nh0 + SUQ_IDX_W'(4'd1);

  // I-205b 有效位：下一拍 valid 位图（基线 valid_q 的 D 端表达式）与 kill_now
  // 在 nh 槽上的取值，随 out_q 一起寄存（计算在下方入队槽之后）。


  // out0_d/out1_d 的选择逻辑在下方入队槽计算（slot_l0/slot_l1）之后；
  // out0_q/out1_q 的时钟沿更新亦然（都依赖 enq_fire/slot_l0/slot_l1）。

  // 出队载荷：由呈现寄存器直驱（不做有效位屏蔽；train_v 仍逐拍门控写口）。
  always_comb begin
    train_seq_o[0]      = out0_q.seq;
    train_br_id_o[0]    = out0_q.br_id;
    train_pc_o[0]       = out0_q.pc;
    train_taken_o[0]    = out0_q.taken;
    train_target_o[0]   = out0_q.target;
    train_btype_o[0]    = out0_q.btype;
    train_payload_o[0]  = out0_q.payload;

    train_seq_o[1]      = out1_q.seq;
    train_br_id_o[1]    = out1_q.br_id;
    train_pc_o[1]       = out1_q.pc;
    train_taken_o[1]    = out1_q.taken;
    train_target_o[1]   = out1_q.target;
    train_btype_o[1]    = out1_q.btype;
    train_payload_o[1]  = out1_q.payload;
  end
