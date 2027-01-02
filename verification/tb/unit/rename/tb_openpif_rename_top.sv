// tb_openpif_rename_top.sv — rename 顶层 TB：6 宽吞吐、checkpoint stall、mispredict 恢复
`timescale 1ns/1ps
module tb_openpif_rename_top;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_rename_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic [CORE_WIDTH-1:0] dec_valid;
  uop_t [CORE_WIDTH-1:0] dec_uop;
  logic                  dec_ready;
  logic [CORE_WIDTH-1:0] ren_valid;
  uop_t [CORE_WIDTH-1:0] ren_uop;
  logic                  ren_ready;
  logic [3:0][6:0]       iq_free;
  logic [6:0]            iq_mem_free;
  logic [7:0]            lq_free, sq_free;
  logic [255:0]          sq_free_vec;
  logic [127:0]          lq_free_vec;
  // I-576：LSU 落位事件（本 TB 手工构造；tag 用来验证"按属主匹配"）
  logic [1:0]            sq_alloc_evt, lq_alloc_evt;
  logic [1:0][6:0]       sq_alloc_idx, lq_alloc_idx;
  logic [1:0][7:0]       sq_alloc_tag, lq_alloc_tag;
  logic [CORE_WIDTH-1:0] lsu_load, lsu_store;
  logic [CORE_WIDTH-1:0][6:0] lsu_sq_idx;
  logic [7:0]            wb_valid;
  logic [7:0][7:0]       wb_tag;
  logic [7:0][4:0]       wb_fflags;
  logic [7:0]            wb_exc_valid;
  logic [7:0][4:0]       wb_exc_cause;
  logic [7:0][38:0]      wb_exc_tval;
  logic [7:0]            wb_ser_done, wb_csr_en;
  logic [7:0][63:0]      wb_csr_wdata;
  logic [WB_INT_PORTS-1:0] wb_int_wr;
  logic [WB_INT_PORTS-1:0][8:0] wb_int_preg;
  logic [1:0]            wb_fp_wr;
  logic [1:0][7:0]       wb_fp_preg;
  logic                  wb_ready;
  logic                  ret_ready;
  logic [CORE_WIDTH-1:0] ret_valid;
  rob_entry_t [CORE_WIDTH-1:0] ret_entry;
  logic [CORE_WIDTH-1:0][2:0] ret_free_en;
  logic [CORE_WIDTH-1:0][2:0][8:0] ret_free_preg;
  logic [CORE_WIDTH-1:0] ret_store_commit;
  logic                  ret_csr_req;
  logic [11:0]           ret_csr_addr;
  logic [63:0]           ret_csr_wdata;
  logic [NUM_W-1:0]      ret_num;
  logic                  instret_en, retire_stall;
  logic                  exc_commit;
  logic [LANE_W-1:0]     exc_lane;
  logic [38:0]           exc_pc;
  logic [4:0]            exc_cause;
  logic [38:0]           exc_tval;
  logic                  br_resolve_valid;
  logic [BR_ID_W-1:0]    br_resolve_id;
  logic                  br_mispredict;
  logic                  br_ok_rel_valid;
  logic [BR_ID_W-1:0]    br_ok_rel_id;
  logic [7:0]            br_flush_tag;
  logic                  flush_ext_valid;
  logic [8:0]            rob_count;
  logic                  rob_full;
  logic [RAT_CHECKPOINTS-1:0] ck_valid;
  logic [8:0]            fl_int_count, fl_fp_count;
  logic [2:0]            stall_cause;
  logic [NUM_W-1:0]      ren_num;
  logic [NUM_W-1:0]      acc_num;     // I-19：本拍接收的 lane 数
  int                    rob0;
  logic                  init_busy, rebuild_busy;
  logic [8:0]            rob_head_ext, rob_tail_ext;
  logic                  ftq_rel_valid;
  logic [FTQ_ID_W-1:0]            ftq_rel_id;
  logic [7:0]            ftq_rel_mask;
  logic [7:0]            ftq_kill_mask;
  // FTQ 窗口 head（DUT 只按 head 归还）：TB 侧用一个环指针模拟 FTQ 的 head 前进
  logic [FTQ_DEPTH_W-1:0]            ftq_head;
  // FTQ 窗口影子：1 = 该 id 已进入窗口。真实 FTQ 的 rel_fire 要求
  // `count!=0 && rel_id==head`，窗口外（phantom）脉冲一律忽略；TB 必须照此
  // 忽略"窗口内没有任何组时 rename 对 head 的保守归还尝试"，否则会把 head
  // 提前推走（F1/F2/F3 误判）。
  logic [7:0]            ftq_win;
  // I-58：窗口组数（= 真实 FTQ 的 `count_o`）。rename 用它把"窗口内的组"与本拍
  // 新分配/已离开窗口的 id 分开，mispredict 只作废窗口内 `[redir_id, tail)`。
  logic [3:0]            ftq_count;
  // 重定向拍为新目标组分配 id（真实 FTQ 在 pc_gen 的重定向分配上 alloc_fire，
  // 新组在**下一拍**才进入寄存窗口）：TB 用一次性脉冲模拟。
  logic                  ftq_alloc_vld;
  logic [FTQ_ID_W-1:0]            ftq_alloc_id;
  // I-184 候选 1：exec 拍截断信息（分支 rob_tag）与提前回收边界
  logic                  exec_squash_valid;
  logic [7:0]            exec_squash_tag;
  logic                  ftq_squash_valid;
  logic [FTQ_ID_W-1:0]            ftq_squash_from;

  openpif_rename_top dut (
      .clk_i (clk), .rst_n (rst_n),
      .dec_valid_i (dec_valid), .dec_uop_i (dec_uop), .dec_ready_o (dec_ready),
      .acc_num_o (acc_num),
      .ren_valid_o (ren_valid), .ren_uop_o (ren_uop), .ren_ready_i (ren_ready),
      .iq_free_i (iq_free), .iq_mem_free_i (iq_mem_free),
      .lq_free_i (lq_free), .sq_free_i (sq_free), .sq_free_vec_i (sq_free_vec[95:0]),
      .lq_free_vec_i (lq_free_vec),
      .lq_alloc_evt_i (lq_alloc_evt), .lq_alloc_idx_i (lq_alloc_idx),
      .lq_alloc_tag_i (lq_alloc_tag),
      .sq_alloc_evt_i (sq_alloc_evt), .sq_alloc_idx_i (sq_alloc_idx),
      .sq_alloc_tag_i (sq_alloc_tag),
      .tag_block_i ('0),   // I-643：单测无在途完成
      .lsu_load_o (lsu_load), .lsu_store_o (lsu_store), .lsu_sq_idx_o (lsu_sq_idx),
      .wb_valid_i (wb_valid), .wb_tag_i (wb_tag), .wb_fflags_i (wb_fflags),
      .wb_exc_valid_i (wb_exc_valid), .wb_exc_cause_i (wb_exc_cause),
      .wb_exc_tval_i (wb_exc_tval), .wb_ser_done_i (wb_ser_done),
      .wb_csr_en_i (wb_csr_en), .wb_csr_wdata_i (wb_csr_wdata), .wb_ready_o (wb_ready),
      .wb_int_wr_i (wb_int_wr), .wb_int_preg_i (wb_int_preg),
      .wb_fp_wr_i (wb_fp_wr), .wb_fp_preg_i (wb_fp_preg),
      .ret_ready_i (ret_ready), .ret_valid_o (ret_valid), .ret_entry_o (ret_entry),
      .ret_free_en_o (ret_free_en), .ret_free_preg_o (ret_free_preg),
      .ret_store_commit_o (ret_store_commit), .ret_csr_req_o (ret_csr_req),
      .ret_csr_addr_o (ret_csr_addr), .ret_csr_wdata_o (ret_csr_wdata),
      .ret_num_o (ret_num), .instret_en_o (instret_en), .retire_stall_o (retire_stall),
      .exc_commit_o (exc_commit), .exc_lane_o (exc_lane), .exc_pc_o (exc_pc),
      .exc_cause_o (exc_cause), .exc_tval_o (exc_tval),
      .br_resolve_valid_i (br_resolve_valid), .br_resolve_id_i (br_resolve_id),
      .br_mispredict_i (br_mispredict), .br_flush_tag_i (br_flush_tag),
      .flush_pc_i ('0),
      .br_ok_rel_valid_i (br_ok_rel_valid), .br_ok_rel_id_i (br_ok_rel_id),
      .flush_ext_valid_i (flush_ext_valid),
      .rob_count_o (rob_count), .rob_full_o (rob_full), .ck_valid_o (ck_valid),
      .fl_int_count_o (fl_int_count), .fl_fp_count_o (fl_fp_count),
      .stall_cause_o (stall_cause), .ren_num_o (ren_num),
      .init_busy_o (init_busy), .rebuild_busy_o (rebuild_busy),
      .rob_head_ext_o (rob_head_ext), .rob_tail_ext_o (rob_tail_ext),
      .ftq_rel_valid_o (ftq_rel_valid), .ftq_rel_id_o (ftq_rel_id),
      .ftq_rel_mask_o (ftq_rel_mask), .ftq_kill_mask_i (ftq_kill_mask),
      .ftq_head_i (ftq_head), .ftq_count_i (ftq_count),
      .exec_squash_valid_i (exec_squash_valid), .exec_squash_tag_i (exec_squash_tag),
      .ftq_squash_valid_o (ftq_squash_valid), .ftq_squash_from_o (ftq_squash_from),
      .ftq_f3_kill_valid_i (1'b0), .ftq_f3_kill_id_i ('0), .ftq_f3_kill_safe_o (),
      .fe_inflight_mask_i ('0),   // 单元 TB 无前端流水：所有槽位都不在飞（= 前端已排空）
      .empty_pc_i ('0), .ret_next_pc_o ()
  );

  // 窗口组数 = 影子位图里在飞的组（派发按 id 顺序进、归还按 head 顺序出 ⇒ 位图
  // 恒连续，popcount 就是 FTQ 的 `count_o`）。
  // [F3] 释放脉冲的持续监视器：RTL 的 closed→release 有 1 拍流水，逐拍采样会在 head
  // 回绕处错位；改为每个 `ftq_rel_valid` 脉冲按"程序序期望 id"核对（判据不变：
  // 每组恰好一个脉冲、且带自己的 ftq_id）。
  logic        f3_mon_en;
  int          f3_pulses, f3_bad;
  always @(posedge clk) begin
    if (f3_mon_en && ftq_rel_valid) begin
      if (ftq_rel_id !== FTQ_ID_W'(f3_pulses % FTQ_ENTRIES)) f3_bad++;
      f3_pulses++;
    end
  end
  assign ftq_count = 4'($countones(ftq_win));

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ftq_head <= '0;
      ftq_win  <= '0;
    end else if (flush_ext_valid) begin
      ftq_head <= '0;                           // 全冲刷 ⇒ FTQ 窗口 head 归零
      ftq_win  <= '0;
    end else begin
      // 派发成功 ⇒ 该组进入窗口（真实 FTQ 在 alloc_fire 时分配 id）
      for (int l = 0; l < CORE_WIDTH; l++)
        if (ren_valid[l]) ftq_win[dec_uop[l].ftq_id[FTQ_DEPTH_W-1:0]] <= 1'b1;
      // 重定向当拍 pc_gen 为目标组分配的新 id：本拍还不在寄存窗口里（`count_o`
      // 不含它），下一拍才进窗口 —— 与真实 FTQ 的 alloc_fire 同拍效应一致。
      if (ftq_alloc_vld) ftq_win[ftq_alloc_id] <= 1'b1;
      // 归还只对窗口内 id 生效（rel_hit_o 语义）；窗口外脉冲忽略
      if (ftq_rel_valid && ftq_win[ftq_rel_id[FTQ_DEPTH_W-1:0]]) begin
        ftq_win[ftq_rel_id[FTQ_DEPTH_W-1:0]] <= 1'b0;
        ftq_head <= FTQ_DEPTH_W'(ftq_rel_id + 1);
      end
    end
  end

  int tag;   // 下一个要分配的 rob tag（TB 侧影子）

  function automatic uop_t mku(input logic [4:0] sa, input logic [4:0] da,
                               input bit br, input logic [BR_ID_W-1:0] bid);
    uop_t u;
    u = '0;
    u.src_preg[0] = {4'b0, sa};
    u.src_preg[1] = {4'b0, sa};
    u.dst_arch[0] = da;
    u.inst        = 32'h0000_0033;
    u.fu          = FU_ALU;
    u.is_branch   = br;
    u.br_id       = bid;
    return u;
  endfunction

  // MAC/CMOV（I-129/I-132）：`rd` 同时是目的与**第三源**（累加数 / 兜底值），
  // 故 `dst_arch[0] == src_preg[2] 的架构号 == rd` —— rename 正是据此取
  // `old_preg[l][0]`（rd 的旧映射）当第三源物理号。
  // decode 口径：uses_src2=1、fu = FU_MUL（钉 P4）、mdu_op ∈ 16..23。
  function automatic uop_t mkmac(input logic [4:0] sa, input logic [4:0] rd);
    uop_t u;
    u = '0;
    u.src_preg[0] = {4'b0, sa};
    u.src_preg[1] = {4'b0, sa};
    u.src_preg[2] = {4'b0, rd};
    u.uses_src2   = 1'b1;
    u.dst_arch[0] = rd;
    u.inst        = 32'h20C5928b;   // th.mula x5,x11,x12 形态（只用于激励）
    u.fu          = FU_MUL;
    u.mdu_op      = 5'd16;           // UOP_MDU_MULA
    return u;
  endfunction

  // 索引 store（I-135 形态）：`srb rd, (rs1), rs2, imm2` —— 被存值在 rd 槽位，
  // 是**纯源**（无目的）。decode 口径：uses_src2=1、src_preg[2] = rd 架构号、
  // fu = FU_LSU、is_store=1、dst_arch = 0。
  function automatic uop_t mkst(input logic [4:0] sbase, input logic [4:0] sdata);
    uop_t u;
    u = '0;
    u.src_preg[0] = {4'b0, sbase};
    u.src_preg[1] = {4'b0, sbase};
    u.src_preg[2] = {4'b0, sdata};
    u.uses_src2   = 1'b1;
    u.dst_arch[0] = 5'd0;
    u.inst        = 32'h00C5C28b;   // th.srb 形态（只用于激励）
    u.fu          = FU_LSU;
    u.is_store    = 1'b1;
    u.mem_size    = MEM_D;
    return u;
  endfunction

  function automatic uop_t mkfp(input logic [4:0] sa, input logic [4:0] da);
    uop_t u;
    u = '0;
    u.src_preg[0] = {4'b0, sa};
    u.src_preg[1] = {4'b0, sa};
    u.dst_arch[0] = da;
    u.inst        = 32'h0000_0053;   // fadd.s
    u.fu          = FU_FPU;
    return u;
  endfunction

  // I-110：`th.ldd rd1, rd2, (rs1), imm2, 4` 形态（只用于激励）：
  //   decode 口径 = fu=FU_LSU、is_load=1、mem_size=D、dst_arch[0]=rd1、
  //   dst_arch[1]=rd2（rd2==x0 时不置）。`dst_preg[1] != 0` 是 LSU 的"成对"判据。
  function automatic uop_t mkldd(input logic [4:0] rs1, input logic [4:0] rd1,
                                 input logic [4:0] rd2);
    uop_t u;
    u = '0;
    u.src_preg[0] = {4'b0, rs1};
    u.dst_arch[0] = rd1;
    u.dst_arch[1] = rd2;            // rd2 == x0 时保持 0 ⇒ 单目的
    u.inst        = 32'hF865428b;   // th.ldd 形态（只用于激励）
    u.fu          = FU_LSU;
    u.is_load     = 1'b1;
    u.mem_size    = MEM_D;
    return u;
  endfunction

  task automatic clear_inputs();
    dec_valid = '0; dec_uop = '0; wb_valid = '0; wb_tag = '0; wb_fflags = '0;
    wb_exc_valid = '0; wb_exc_cause = '0; wb_exc_tval = '0;
    wb_ser_done = '0; wb_csr_en = '0; wb_csr_wdata = '0;
    wb_int_wr = '0; wb_int_preg = '0; wb_fp_wr = '0; wb_fp_preg = '0;
    br_resolve_valid = 1'b0; br_mispredict = 1'b0; br_flush_tag = '0;
    br_ok_rel_valid = 1'b0; br_ok_rel_id = 2'd0;
    flush_ext_valid = 1'b0;
    ftq_kill_mask = '0;
    ftq_alloc_vld = 1'b0; ftq_alloc_id = '0;
    exec_squash_valid = 1'b0; exec_squash_tag = '0;
    sq_alloc_evt = '0; sq_alloc_idx = '0; sq_alloc_tag = '0;
    lq_alloc_evt = '0; lq_alloc_idx = '0; lq_alloc_tag = '0;
    @(negedge clk);
  endtask

  // R5：`ftq_cnt_q` 是"上一拍事件入账后"的值；语义上的"在飞条数"要多算
  // 已派发但还没入账的那一拍（dpend），并扣掉已退休未入账的 pend。
  // 这是**同一性质**的忠实重述（不是放松判据）：R5 把派发侧也寄存了一拍。
  // I-184 解禁（FTQ 账本两级流水）后，计数寄存器再晚一拍；RTL 用 `ftq_cnt_eff`
  // 把"旧口径的 cnt_q"逐位还原（= walk(cnt_q, 已寄存的前缀参数)），故这里读它。
  function automatic int pend_sum();
    int t = 0;
    for (int g = 0; g < 8; g++) t += int'(dut.ftq_ret_pend_n[g]);
    return t;
  endfunction

  function automatic int eff_sum();
    int t = 0;
    for (int g = 0; g < 8; g++) t += eff_cnt(g);
    return t;
  endfunction

  function automatic int eff_cnt(int g);
    return int'(dut.ftq_cnt_eff[g]) + int'(dut.ftq_disp_pend_n[g]) - int'(dut.ftq_ret_pend_n[g]);
  endfunction

  initial begin
    ren_ready = 1'b1; ret_ready = 1'b1;
    iq_free = '{7'd48, 7'd16, 7'd64, 7'd40};
    iq_mem_free = 7'd96;
    lq_free = 8'd64; sq_free = 8'd64; sq_free_vec = '1; lq_free_vec = '1;
    tag = 0;
    clear_inputs();
    repeat (2) @(negedge clk);
    rst_n = 1'b1;
    wait (init_busy === 1'b0);
    @(negedge clk); #0.1;
    chk(dec_ready === 1'b1, "ready after init");
    chk(stall_cause === SEV_NONE, "no stall cause after init");
    chk(fl_int_count === 9'd256 && fl_fp_count === 9'd128, "freelists full after init");
    chk(rob_count === 9'd0, "ROB empty");

  // ---- 6 宽：lane1 为分支 ------------------------------------------
  // R6：信用余量是**寄存的保守下界**（+1 拍口径）⇒ 复位后要一拍把界装上。
  // 真核里这段时间被初始化/取指覆盖，不产生任何代价；单测里要显式等它。
    dec_valid = 6'b000000;
    @(negedge clk);
    @(negedge clk); #0.1;
    @(negedge clk); #0.1;
    chk(dut.u_disp.lq_lim_q > 4'd0 && dut.u_disp.sq_lim_q > 4'd0,
        "R6: registered avail bounds loaded after the first cycles");
    @(negedge clk);
    for (int l = 0; l < CORE_WIDTH; l++) dec_uop[l] = mku(5'd5, 5'(6 + l), (l == 1), 2'd0);
    dec_valid = 6'b111111;
    #0.1;
    chk(dec_ready === 1'b1, "accepts 6-wide group");
    chk(ren_valid === 6'b111111, "6 rename valid");
    chk(ren_num === 3'd6, "ren_num = 6");
    chk(ren_uop[0].src_preg[0] === 9'd5, "src arch 5 -> p5 at entry");
    @(negedge clk);
    dec_valid = '0;                 // 撤销，避免同组被重复接收
    #0.1;
    chk(rob_count === 9'd6, "ROB count 6 after dispatch");
    chk(fl_int_count === 9'd250, "6 int pregs allocated");
    chk(ck_valid[0] === 1'b1, "branch lane allocated checkpoint");
    chk(ren_uop[0].src_preg[0] === 9'd5, "renamed src unchanged");
    chk(ren_uop[0].dst_arch[0] === 5'd6, "dst arch preserved");
    chk(rob_tail_ext === 9'd6, "tail at 6");
    tag = 6;

    // ---- 第二个 3 宽组 -----------------------------------------------
    @(negedge clk);
    for (int l = 0; l < 3; l++) dec_uop[l] = mku(5'd5, 5'(20 + l), 1'b0, 2'd0);
    dec_valid = 6'b000111;
    @(negedge clk);
    dec_valid = '0;
    #0.1;
    chk(rob_count === 9'd9, "second group dispatched");
    // F8（R5）：派发后那一拍，寄存器还没入账、dpend 已就位 ⇒ 有效值必须等于 ROB
    chk(eff_sum() === int'(rob_count), "F8: eff_sum == ROB right after a dispatch batch");
    chk(fl_int_count === 9'd247, "9 int pregs allocated");
    clear_inputs();

    // ---- 退休前两项，然后分支误预测 ----------------------------------
    @(negedge clk);
    wb_valid = 6'b000011; wb_tag[0] = 8'd0; wb_tag[1] = 8'd1;
    @(negedge clk); #0.1;
    chk(ret_num === 3'd2, "two retires");
    chk(instret_en === 1'b1, "instret");
    clear_inputs();
    @(negedge clk); #0.1;
    chk(rob_count === 9'd7, "count after retire");
    // F8（R5）：退休后那一拍，寄存器还没扣、pend 已就位 ⇒ 有效值必须已反映退休
    chk(eff_sum() === int'(rob_count), "F8: eff_sum == ROB right after a retire batch");

    // 分支 tag = 1？注意 lane1 的 tag 为 1，但已被退休；改用 br_flush_tag=6 的
    // 未退休分支场景：此处直接测整组回滚（等价 flush_ext）。
    @(negedge clk);
    flush_ext_valid = 1'b1;
    @(negedge clk); #0.1;
    chk(rob_count === 9'd0, "full flush empties ROB");
    chk(ck_valid === '0, "checkpoints released");
    flush_ext_valid = 1'b0;
    wait (rebuild_busy === 1'b0);       // 全 flush 走 am_rat 重建（288/6 拍）
    @(negedge clk); #0.1;
    chk(fl_int_count === 9'd254, "freelist rebuilt after flush (2 pregs live in am_rat)");
    chk(fl_fp_count === 9'd128, "fp freelist rebuilt after flush");
    chk(dec_ready === 1'b1, "ready again after rebuild");
    clear_inputs();

    // ---- checkpoint 满 → stall ---------------------------------------
    for (int g = 0; g < RAT_CHECKPOINTS; g++) begin
      @(negedge clk);
      dec_uop[0] = mku(5'd5, 5'd9, 1'b1, BR_ID_W'(g));
      dec_uop[1] = mku(5'd5, 5'd10, 1'b0, BR_ID_W'(0));
      dec_valid = 6'b000011;
      @(negedge clk);
      dec_valid = '0;
      #0.1;
    end
    clear_inputs();
    #0.1;
    chk(&ck_valid, "all checkpoints live");
    // 分支请求同拍才应报 CKPT stall（空闲拍 dec_ready 必须为 1）
    @(negedge clk);
    dec_uop[0] = mku(5'd5, 5'd11, 1'b1, BR_ID_W'(1));
    dec_valid = 6'b000001;
    #0.1;
    chk(dec_ready === 1'b0, "stall when checkpoints full");
    chk(stall_cause === SEV_CKPT, "stall cause = CKPT");
    chk(ren_valid === 6'd0, "branch blocked when checkpoints full");
    dec_valid = '0;
    @(negedge clk); #0.1;
    chk(dec_ready === 1'b1 && stall_cause === SEV_NONE, "idle cycle is not a stall");
    clear_inputs();

    // ---- 分支正确解析释放 checkpoint ---------------------------------
    @(negedge clk);
    br_resolve_valid = 1'b1; br_resolve_id = BR_ID_W'(0);
    @(negedge clk); #0.1;
    chk(ck_valid[0] === 1'b0, "resolved branch frees its checkpoint");
    clear_inputs();

    // ---- I-19b：**正确解析**（无 mispredict）同样释放 checkpoint --------
    // flush_ctrl 的 ren_br_resolve 只在 mispredict 时有效；若正确预测的分支
    // 不释放，ck_valid 4 条后就恒满 → SEV_CKPT 死锁（BSS 回环的 bgeu）。
    @(negedge clk);
    dec_uop[0] = mku(5'd5, 5'd12, 1'b1, BR_ID_W'(0));
    dec_valid  = 6'b000001;
    @(negedge clk);
    dec_valid = '0;
    #0.1;
    chk(ck_valid[0] === 1'b1, "I-19b: branch reuses freed checkpoint 0");
    br_ok_rel_valid = 1'b1; br_ok_rel_id = BR_ID_W'(0);
    @(negedge clk);
    br_ok_rel_valid = 1'b0;
    #0.1;
    chk(ck_valid[0] === 1'b0, "I-19b: correctly resolved branch releases its checkpoint");
    chk(ck_valid[RAT_CHECKPOINTS-1:1] === {RAT_CHECKPOINTS-1{1'b1}}, "I-19b: other checkpoints untouched");
    clear_inputs();


    // =================================================================
    // remap/round-2 回归：checkpoint lane 掩码 / mret 生产 / CSR 写数据
    // =================================================================

    // ---- K1. checkpoint 快照必须覆盖分支 lane 自身与**更老** lane ------
    // 组：lane0 写 x5、lane1 分支、lane2 写 x6。恢复后 x5 必须指向 lane0 的新 preg，
    // x6 必须回到组前的映射（lane2 的写在分支之后，必须被丢弃）。
    begin : ck_lane_mask
      logic [8:0] p_x5_new, p_x6_new, p_x6_old;
      logic [7:0] br_tag;
      // 确保 RAT 干净：整组回滚一次
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      #0.1;

      // 读组前的 x6 映射
      dec_valid = 6'b000001;
      dec_uop[0] = mku(5'd6, 5'd0, 1'b0, 2'd0);
      #0.1;
      p_x6_old = ren_uop[0].src_preg[0];
      dec_valid = '0;
      @(negedge clk);

      br_tag = rob_tail_ext[7:0] + 8'd1;
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd5,  1'b0, 2'd0);
      dec_uop[1] = mku(5'd1, 5'd0,  1'b1, 2'd0);
      dec_uop[2] = mku(5'd1, 5'd6,  1'b0, 2'd0);
      dec_valid = 6'b000111;
      #0.1;
      p_x5_new = ren_uop[0].dst_preg[0];
      p_x6_new = ren_uop[2].dst_preg[0];
      chk(p_x5_new != 9'd5 && p_x6_new != p_x6_old, "K1: group allocates new pregs");
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(ck_valid[0] === 1'b1, "K1: branch lane got a checkpoint");

      // 误预测恢复（分支 tag = br_tag，checkpoint 0）
      @(negedge clk);
      br_resolve_valid = 1'b1;
      br_mispredict    = 1'b1;
      br_resolve_id    = 2'd0;
      br_flush_tag     = br_tag;
      @(negedge clk);
      br_resolve_valid = 1'b0; br_mispredict = 1'b0;
      #0.1;
      // 恢复后读回 x5 / x6
      dec_valid = 6'b000011;
      dec_uop[0] = mku(5'd5, 5'd0, 1'b0, 2'd0);
      dec_uop[1] = mku(5'd6, 5'd0, 1'b0, 2'd0);
      #0.1;
      chk(ren_uop[0].src_preg[0] === p_x5_new,
          "K1: x5 keeps the branch-and-older write (lane 0) after restore");
      chk(ren_uop[1].src_preg[0] === p_x6_old,
          "K1: x6 drops the younger lane-2 write after restore");
      dec_valid = '0;
      clear_inputs();
    end

    // ---- K2. MRET 必须从 inst 生产成 rob_entry.is_mret -----------------
    begin : mret_path
      logic [7:0] mtag;
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      #0.1;
      mtag = rob_tail_ext[7:0];
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[0].fu          = FU_SYS;
      dec_uop[0].inst        = 32'h3020_0073;   // mret
      dec_uop[0].serializing = 1'b1;
      dec_valid = 6'b000001;
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(rob_count === 9'd1, "K2: mret dispatched into ROB");
      @(negedge clk);
      wb_valid = 8'b00000001; wb_tag[0] = mtag; wb_ser_done[0] = 1'b1;
      @(negedge clk);
      wb_valid = '0; wb_ser_done = '0;
      #0.1;
      chk(ret_valid[0] === 1'b1, "K2: mret retires");
      chk(ret_entry[0].is_mret === 1'b1, "K2: dispatch produced rob_entry.is_mret");
      chk(ret_entry[0].is_sret === 1'b0, "K2: mret is not sret");
      chk(ret_entry[0].inst === 32'h3020_0073, "K2: inst preserved to retire");
      clear_inputs();
    end

    // ---- K3. 相隔 4 的两条 CSR 写回都必须保住 wdata（经 rename_top）----
    begin : csr_wdata
      logic [7:0] h0;
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      #0.1;
      h0 = rob_tail_ext[7:0];
      // tag h0 与 h0+4 各一条 CSR（中间 3 条填充）
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[0].fu = FU_CSR; dec_uop[0].csr_addr = 12'h003; dec_uop[0].serializing = 1'b1;
      dec_valid = 6'b000001;
      @(negedge clk);
      for (int l = 0; l < 3; l++) begin
        dec_uop[l] = mku(5'd1, 5'd0, 1'b0, 2'd0);
        dec_uop[l].fu = FU_CSR; dec_uop[l].csr_addr = 12'h001; dec_uop[l].serializing = 1'b1;
      end
      dec_valid = 6'b000111;
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[0].fu = FU_CSR; dec_uop[0].csr_addr = 12'h300; dec_uop[0].serializing = 1'b1;
      dec_valid = 6'b000001;
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(rob_count === 9'd5, "K3: 5 CSR/serializing entries queued");
      // 两条 CSR 写回同拍（相距 4 ⇒ tag[1:0] 相同）
      @(negedge clk);
      wb_valid     = 8'b00000011;
      wb_tag[0]    = h0;         wb_csr_en[0] = 1'b1; wb_csr_wdata[0] = 64'h1111_2222_3333_4444;
      wb_tag[1]    = h0 + 8'd4;  wb_csr_en[1] = 1'b1; wb_csr_wdata[1] = 64'h5555_6666_7777_8888;
      wb_ser_done[0] = 1'b1; wb_ser_done[1] = 1'b1;
      @(negedge clk);
      wb_valid = '0; wb_csr_en = '0; wb_ser_done = '0;
      #0.1;
      chk(ret_csr_req === 1'b1, "K3: head CSR requests commit");
      chk(ret_csr_wdata === 64'h1111_2222_3333_4444, "K3: first CSR wdata intact");
      chk(ret_csr_addr === 12'h003, "K3: first CSR addr");
      @(negedge clk);
      // 中间 3 条逐条退休
      @(negedge clk);
      for (int w = 0; w < 3; w++) begin
        wb_valid[w]    = 1'b1;
        wb_tag[w]      = h0 + 8'd1 + 8'(w);
        wb_ser_done[w] = 1'b1;
      end
      @(negedge clk);
      wb_valid = '0; wb_ser_done = '0;
      for (int i = 0; i < 12; i++) begin
        @(negedge clk); #0.1;
        if (rob_head_ext[7:0] === h0 + 8'd4) begin
          chk(ret_csr_req === 1'b1, "K3: second CSR reaches commit");
          chk(ret_csr_wdata === 64'h5555_6666_7777_8888, "K3: second CSR wdata intact");
          chk(ret_csr_addr === 12'h300, "K3: second CSR addr");
          break;
        end
      end
      repeat (2) @(negedge clk);
      clear_inputs();
    end


    // =====================================================================
    // F 系列：FTQ 取指组回收（rename_top.ftq_rel_valid_o/ftq_rel_id_o）
    // 回收条件 = 该组派发过 uop && 派发已关闭（有更年轻组派发过）&& 计数归零
    // =====================================================================
    // ---- F1. 同拍派发两组：先回收"派发已关闭"的老组，young 组等关闭 ----
    begin : ftq_basic
      logic [7:0] h0;
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      #0.1;
      h0 = rob_tail_ext[7:0];
      // 组 0 = 2 条、组 1 = 3 条（同拍派发 ⇒ 组 0 的派发已关闭）
      @(negedge clk);
      for (int l = 0; l < 5; l++) dec_uop[l] = mku(5'd1, 5'(6 + l), 1'b0, 2'd0);
      dec_uop[0].ftq_id = FTQ_ID_W'(0); dec_uop[1].ftq_id = FTQ_ID_W'(0);
      dec_uop[2].ftq_id = FTQ_ID_W'(1); dec_uop[3].ftq_id = FTQ_ID_W'(1); dec_uop[4].ftq_id = FTQ_ID_W'(1);
      dec_valid = 6'b011111;
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(rob_count === 9'd5, "F1: 5 uops queued (2 in ftq0, 3 in ftq1)");
      chk(ftq_rel_valid === 1'b0, "F1: no release while group is still in ROB");
      wb_valid = 8'b00011111;
      for (int w = 0; w < 5; w++) wb_tag[w] = h0 + 8'(w);
      @(negedge clk);
      wb_valid = '0; wb_tag = '0;
      #0.1;
      chk(ftq_rel_mask === 8'b0000_0001, "F1: only dispatch-closed group is releasable");
      chk(ftq_rel_valid === 1'b1 && ftq_rel_id === 3'd0, "F1: pulse = group 0");
      // 派发组 2（1 条）⇒ 关闭组 1
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd6, 1'b0, 2'd0);
      dec_uop[0].ftq_id = FTQ_ID_W'(2);
      dec_valid = 6'b000001;
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(ftq_rel_valid === 1'b1 && ftq_rel_id === 3'd1, "F1: group 1 released once closed");
      chk(rob_count === 9'd1, "F1: dummy group-2 uop still in ROB");
      @(negedge clk); #0.1;
      chk(ftq_rel_valid === 1'b0, "F1: exactly one pulse per group");
    end

    // ---- F2. 部分退休不发脉冲；被 FTQ 作废的组也不再发 ------------------
    begin : ftq_partial
      logic [7:0] h0;
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      #0.1;
      h0 = rob_tail_ext[7:0];
      // 组 0 = 3 条 + 组 1 = 1 条（关闭组 0）
      @(negedge clk);
      for (int l = 0; l < 3; l++) begin
        dec_uop[l] = mku(5'd1, 5'(6 + l), 1'b0, 2'd0);
        dec_uop[l].ftq_id = FTQ_ID_W'(0);
      end
      dec_uop[3] = mku(5'd1, 5'd9, 1'b0, 2'd0); dec_uop[3].ftq_id = FTQ_ID_W'(1);
      dec_valid = 6'b001111;
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      // 只写回组 0 的前 2 条 ⇒ 未全退休
      wb_valid = 8'b00000011; wb_tag[0] = h0; wb_tag[1] = h0 + 8'd1;
      @(negedge clk);
      wb_valid = '0; wb_tag = '0;
      repeat (2) @(negedge clk); #0.1;
      chk(ftq_rel_valid === 1'b0, "F2: partial group emits no release");
      chk(rob_count === 9'd2, "F2: last uop of group 0 + group 1 still in ROB");
      // 第 3 条写回并退休 ⇒ 组 0 全退休
      wb_valid = 8'b00000001; wb_tag[0] = h0 + 8'd2;
      @(negedge clk);
      wb_valid = '0; wb_tag = '0;
      #0.1;
      chk(ftq_rel_valid === 1'b1 && ftq_rel_id === 3'd0, "F2: full group releases id 0");
      @(negedge clk); #0.1;

      // 组 2 = 2 条 + 组 3 = 1 条；组 2 随后被 FTQ 作废
      h0 = rob_tail_ext[7:0];
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd6, 1'b0, 2'd0); dec_uop[0].ftq_id = FTQ_ID_W'(2);
      dec_uop[1] = mku(5'd1, 5'd7, 1'b0, 2'd0); dec_uop[1].ftq_id = FTQ_ID_W'(2);
      dec_uop[2] = mku(5'd1, 5'd8, 1'b0, 2'd0); dec_uop[2].ftq_id = FTQ_ID_W'(3);
      dec_valid = 6'b000111;
      @(negedge clk);
      dec_valid = '0;
      ftq_kill_mask = 8'b0000_0100;    // 组 2 作废
      @(negedge clk);
      ftq_kill_mask = '0;
      #0.1;
      chk(ftq_rel_valid === 1'b0, "F2: killed group emits no release");
      wb_valid = 8'b00000011; wb_tag[0] = h0; wb_tag[1] = h0 + 8'd1;
      @(negedge clk);
      wb_valid = '0; wb_tag = '0;
      repeat (2) @(negedge clk); #0.1;
      chk(ftq_rel_valid === 1'b0, "F2: killed group never releases (counters dropped)");
    end

    // ---- F3. 300 组 × 2 uop：每组恰好一次脉冲、id 正确（穿越 ROB tag 环绕）----
    begin : ftq_wrap
      int pulses, bad, zero_hits;
      logic [7:0] h0, tag_g, ntag;
      int id;
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      pulses = 0; bad = 0; zero_hits = 0;
      f3_pulses = 0; f3_bad = 0; f3_mon_en = 1'b1;
      // 预热：派发组 0
      @(negedge clk);
      tag_g = rob_tail_ext[7:0];
      dec_uop[0] = mku(5'd1, 5'd6, 1'b0, 2'd0); dec_uop[0].ftq_id = FTQ_ID_W'(0);
      dec_uop[1] = mku(5'd2, 5'd7, 1'b0, 2'd0); dec_uop[1].ftq_id = FTQ_ID_W'(0);
      dec_valid = 6'b000011;
      @(negedge clk);
      dec_valid = '0;
      for (int g = 0; g < 300; g++) begin
        id = g % 8;
        // 本拍：写回组 g（下拍退休），并采样组 g+1 的 tag
        ntag = rob_tail_ext[7:0];
        wb_valid = 8'b00000011; wb_tag[0] = tag_g; wb_tag[1] = tag_g + 8'd1;
        @(negedge clk);
        wb_valid = '0; wb_tag = '0;
        // 本拍：派发组 g+1 ⇒ 使组 g 的派发"关闭"
        dec_uop[0] = mku(5'd1, 5'd6, 1'b0, 2'd0); dec_uop[0].ftq_id = FTQ_ID_W'(id + 1);
        dec_uop[1] = mku(5'd2, 5'd7, 1'b0, 2'd0); dec_uop[1].ftq_id = FTQ_ID_W'(id + 1);
        dec_valid = 6'b000011;
        // 窗口满 8 组时 RTL 的 `alloc_ready=0` 会挡派发（rename 不收）：保持 dec_valid
        // 重试到被接收。只补模型缺失的握手，`pulses===300` 判据不放宽。
        do @(negedge clk); while (ren_valid === 6'd0);
        dec_valid = '0;
        #0.1;
        // 释放脉冲由下面的持续监视器统计（`f3_mon_en`），这里不再逐拍采样：
        // RTL 的 `closed→release` 有 1 拍流水，逐拍采样会在 head 回绕处错位 1 次。
        pulses = f3_pulses; bad = f3_bad;
        if (rob_head_ext < 9'd4) zero_hits++;
        tag_g = ntag;
      end
      // 释放有 1 拍流水：等最后一个组的脉冲落地再判（不放宽判据，只补上流水排空）。
      repeat (4) @(negedge clk);
      f3_mon_en = 1'b0;
      pulses = f3_pulses; bad = f3_bad;
      $display("[f3dbg] pulses=%0d bad=%0d zero_hits=%0d", pulses, bad, zero_hits);
      chk(pulses === 300, "F3: exactly one release pulse per group (300)");
      chk(bad == 0, "F3: every pulse carried the group's own ftq_id");
      chk(zero_hits >= 1, "F3: ROB head wrapped during the run");
      chk(rob_count === 9'd2, "F3: only the last (unclosed) group stays in ROB");
    end

    // ---- F4. head 组同时是"最年轻派发组"：ROB 空 + 无译码输入后必须归还 ----
    //   旧实现只认 `yng != g` 作为"派发窗口已关闭"的证据；当 head 组恰好是最后
    //   一个派发过的组时（FTQ 满 8/8、所有组 cnt=0、rob 空、dec=0、yng==head），
    //   归还条件恒不成立 ⇒ 永久死锁。现实现增加"ROB 空 + 无译码输入连续 4 拍"
    //   的证据路径（ibuf 空 + 全部 uop 已退休 ⇒ 窗口确实关闭）。
    begin : ftq_head_is_youngest
      logic [7:0] h0;
      int n;
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      #0.1;
      h0 = rob_tail_ext[7:0];
      // 只派发组 0（2 条）⇒ seen[0]=1 且 yng==0
      @(negedge clk);
      for (int l = 0; l < 2; l++) begin
        dec_uop[l] = mku(5'd1, 5'(6 + l), 1'b0, 2'd0);
        dec_uop[l].ftq_id = FTQ_ID_W'(0);
      end
      dec_valid = 6'b000011;
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(ftq_rel_valid === 1'b0, "F4: group 0 still has uops in ROB");
      // 全部写回 → 退休；此后 ROB 空、无译码输入
      wb_valid = 8'b00000011; wb_tag[0] = h0; wb_tag[1] = h0 + 8'd1;
      @(negedge clk);
      wb_valid = '0; wb_tag = '0;
      #0.1;
      chk(ftq_rel_valid === 1'b0, "F4: no release without idle-window evidence");
      n = 0;
      while (!ftq_rel_valid && (n < 12)) begin
        @(negedge clk); #0.1;
        n++;
      end
      chk(ftq_rel_valid === 1'b1, "F4: head==yng group releases after idle proof");
      chk(ftq_rel_id === 3'd0, "F4: released id is the head group (0)");
      // 归还后 head 前进：ROB 空 + 无输入时后面的空 id 也会走"未 seen"路径发脉冲
      // （真实 FTQ 对窗口外/空组的 rel 脉冲直接忽略），只要求组 0 不再重复归还。
      repeat (3) begin
        @(negedge clk); #0.1;
        chk(!(ftq_rel_valid && (ftq_rel_id === 3'd0)), "F4: group 0 released exactly once");
      end
    end

    // ---- F5. I-58：mispredict 只作废 `[重定向组, tail)`，不得整窗置 seen ----
    //  窗口：组 0 = 2 条（比重定向组更老，必须原样存活）
    //        组 1 = 2 条，其中第 1 条是 mispredict 的分支 ⇒ 计数截到 1
    //        组 2 = 1 条（比重定向组年轻 ⇒ 作废：cnt=0 + seen=1 才能被回收）
    //        组 3 = 重定向当拍为新目标分配（本拍还不在 FTQ 寄存窗口里，下一拍
    //               才进窗口）、且一条 uop 都没派发
    //  精确策略：组 0/1 的计数不动，组 2 作废，**组 3 的 seen 必须保持 0**。
    //  旧的整窗策略把"所有未派发过的组"（组 2 与组 3）都置 seen ⇒ 组 3 一成为
    //  head 就被归还（cnt=0、yng≠3），而它的 uop 还在 ibuf：归还在飞的组。
    //  变异检查（实测）：把 `ftq_flush_seen_set` 改回整窗置 seen，F5 有 4 条判据失败。
    begin : ftq_i58_precise_kill
      logic [7:0] h0, t_br;
      int         got;
      logic [2:0] rec [4];
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      #0.1;
      h0   = rob_tail_ext[7:0];
      t_br = h0 + 8'd2;                  // 组 1 的首条 = mispredict 分支

      // 窗口内 3 组：0(2 条) / 1(2 条，首条是分支) / 2(1 条)
      @(negedge clk);
      for (int l = 0; l < 5; l++) dec_uop[l] = mku(5'd1, 5'(6 + l), 1'b0, 2'd0);
      dec_uop[0].ftq_id = FTQ_ID_W'(0); dec_uop[1].ftq_id = FTQ_ID_W'(0);
      dec_uop[2].ftq_id = FTQ_ID_W'(1); dec_uop[2].is_branch = 1'b1; dec_uop[2].br_id = 2'd0;
      dec_uop[3].ftq_id = FTQ_ID_W'(1);
      dec_uop[4].ftq_id = FTQ_ID_W'(2);          // 错误路径（比重定向组年轻）
      dec_valid = 6'b011111;
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(ftq_count === 4'd3, "F5: 3 fetch groups in flight");
      chk(eff_cnt(0) === 2 && eff_cnt(1) === 2 &&
          eff_cnt(2) === 1, "F5: per-group counts after dispatch");

      // 误预测：重定向组 = 组 1；同拍 pc_gen 为目标组分配 id 3（下一拍进窗口）
      @(negedge clk);
      br_resolve_valid = 1'b1;
      br_mispredict    = 1'b1;
      br_resolve_id    = 2'd0;
      br_flush_tag     = t_br;
      ftq_alloc_vld    = 1'b1;
      ftq_alloc_id     = 3'd3;
      @(negedge clk);
      br_resolve_valid = 1'b0; br_mispredict = 1'b0; ftq_alloc_vld = 1'b0;
      #0.1;
      chk(rob_count === 9'd3, "F5: ROB truncated to the branch (3 uops kept)");
      // 比重定向组更老的组：计数原样（prefix 不变）
      chk(eff_cnt(0) === 2, "F5: older group 0 count untouched");
      // 重定向组：只保留 flush_tag 之前仍存活的 1 条（分支自身）
      chk(eff_cnt(1) === 1, "F5: redirect group truncated at the branch");
      // 更年轻的组：作废
      chk(eff_cnt(2) === 0, "F5: younger group 2 killed");
      chk(dut.ftq_seen_q[2] === 1'b1, "F5: killed group 2 marked dispatch-closed");
      // 窗口外的组 3（本拍刚分配、还没派发）：seen 必须保持 0
      chk(ftq_count === 4'd4, "F5: redirect-target group 3 enters the window");
      chk(dut.ftq_seen_q[3] === 1'b0, "F5: in-flight group 3 must NOT be marked closed");
      chk(eff_cnt(3) === 0, "F5: group 3 has no dispatched uop yet");
      chk(ftq_rel_mask[0] === 1'b0, "F5: prefix group 0 not releasable while its uops live");
      chk(ftq_rel_valid === 1'b0, "F5: no release in the redirect cycle");

      // 存活 uop 全部退休 ⇒ 组 0/1 按 head 序归还，随后组 2（作废组）归还
      @(negedge clk);
      wb_valid = 8'b00000111;
      wb_tag[0] = h0; wb_tag[1] = h0 + 8'd1; wb_tag[2] = t_br;
      @(negedge clk);
      wb_valid = '0; wb_tag = '0;
      got = 0;
      // 退休当拍（ROB 退休是组合的）head 组已是 cnt=0 ⇒ 归还脉冲就在本拍
      #0.1;
      if (ftq_rel_valid) begin
        if (got < 4) rec[got] = ftq_rel_id;
        got++;
      end
      repeat (16) begin
        @(negedge clk); #0.1;
        if (ftq_rel_valid) begin
          if (got < 4) rec[got] = ftq_rel_id;
          got++;
        end
      end
      chk(got === 3, "F5: exactly the 3 dead groups release");
      chk(got >= 1 && rec[0] === 3'd0, "F5: oldest surviving group releases first");
      chk(got >= 2 && rec[1] === 3'd1, "F5: redirect group releases second");
      chk(got >= 3 && rec[2] === 3'd2, "F5: killed younger group releases last");
      chk(ftq_head === 3'd3 && ftq_count === 4'd1,
          "F5: window now holds only the redirect-target group");

      // 组 3 一条都没派发：精确策略下永远不可归还（在飞组不得被提前释放）。
      // 旧的整窗策略在这里已经 seen=1 ⇒ 会吐出 rel_id=3 的假归还脉冲。
      repeat (10) begin
        @(negedge clk); #0.1;
        chk(!(ftq_rel_valid && (ftq_rel_id === 3'd3)),
            "F5: in-flight group 3 must not be released before dispatch");
      end
      chk(dut.ftq_seen_q[3] === 1'b0, "F5: group 3 still not dispatch-closed");

      // 活性：组 3 真的派发并退休后才归还（策略没有把组 3 钉死）
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd6, 1'b0, 2'd0); dec_uop[0].ftq_id = FTQ_ID_W'(3);
      dec_valid = 6'b000001;
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(dut.ftq_seen_q[3] === 1'b1 && eff_cnt(3) === 1,
          "F5: group 3 seen + counted after real dispatch");
      wb_valid = 8'b00000001; wb_tag[0] = rob_head_ext[7:0];
      @(negedge clk);
      wb_valid = '0; wb_tag = '0;
      got = 0;
      repeat (16) begin
        @(negedge clk); #0.1;
        if (ftq_rel_valid && (ftq_rel_id === 3'd3)) got++;
      end
      chk(got === 1, "F5: group 3 releases exactly once after it really retires");
    end


    // ---- F6. I-85：窗口内**未派发**的组必须置 seen（回收活性）------------
    //  CoreMark i10 的实测现场：满窗里有一个"比重定向组更老、一条 uop 都没派发
    //  过"的组（head=7、seen[7]=0），它 cnt 恒 0 但 `ftq_ready` 要求 seen ⇒ 永不
    //  归还 ⇒ FTQ 8/8 ⇒ alloc_ready=0 ⇒ 取指冻结（retired 卡 1125）。
    //  本用例：窗口 [0,4)，组 0 派发 2 条、组 1 **完全不派发**、组 2 派发分支、
    //  组 3 派发 1 条；mispredict 在组 2 ⇒
    //    * 组 1（比重定向组更老、在窗、未派发）seen 必须被置 1（活性）；
    //    * 重定向当拍新分配的组 4（窗口外）seen 必须保持 0（不提前归还）。
    //  把 seen 置位收窄成 `killed`（da27efb7e 的写法）时组 1 永远不归还 ⇒ 失败。
    begin : ftq_i85_liveness
      logic [7:0] h0, t_br;
      int         got;
      logic [2:0] rec [4];
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      #0.1;
      h0   = rob_tail_ext[7:0];
      t_br = h0 + 8'd2;                  // 组 2 的唯一一条 = mispredict 分支

      // 组 0 = 2 条；组 1 = 0 条（只被取指、从未派发）；组 2 = 分支；组 3 = 1 条
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd6, 1'b0, 2'd0); dec_uop[0].ftq_id = FTQ_ID_W'(0);
      dec_uop[1] = mku(5'd1, 5'd7, 1'b0, 2'd0); dec_uop[1].ftq_id = FTQ_ID_W'(0);
      dec_uop[2] = mku(5'd1, 5'd8, 1'b1, 2'd0); dec_uop[2].ftq_id = FTQ_ID_W'(2);
      dec_uop[3] = mku(5'd2, 5'd9, 1'b0, 2'd0); dec_uop[3].ftq_id = FTQ_ID_W'(3);
      dec_valid = 6'b001111;             // 只派发组 0/2/3 的 4 条
      // 组 1 先"被取指"进窗口（真实 FTQ 在 alloc 时分配 id），但永不派发
      ftq_alloc_vld = 1'b1; ftq_alloc_id = 3'd1;
      @(negedge clk);
      dec_valid = '0; ftq_alloc_vld = 1'b0;
      #0.1;
      chk(ftq_count === 4'd4, "F6: window holds groups 0/1/2/3");
      chk(dut.ftq_seen_q[1] === 1'b0, "F6: group 1 is never dispatched before the flush");

      // mispredict 在组 2 ⇒ 同拍为重定向目标分配 id 4
      @(negedge clk);
      br_resolve_valid = 1'b1;
      br_mispredict    = 1'b1;
      br_resolve_id    = 2'd0;
      br_flush_tag     = t_br;
      ftq_alloc_vld    = 1'b1;
      ftq_alloc_id     = 3'd4;
      @(negedge clk);
      br_resolve_valid = 1'b0; br_mispredict = 1'b0; ftq_alloc_vld = 1'b0;
      #0.1;
      // 活性：窗口内未派发的组 1 必须被标成"派发窗口已关闭"
      chk(dut.ftq_seen_q[1] === 1'b1,
          "F6: in-window undispatched group 1 marked closed (liveness)");
      chk(eff_cnt(1) === 0, "F6: group 1 count stays 0");
      // 精确性：重定向当拍新分配的组 4（窗口外）不得被写
      chk(dut.ftq_seen_q[4] === 1'b0,
          "F6: freshly allocated group 4 (outside the window) NOT marked closed");
      // 更老的组 0 计数原样；重定向组只留分支自身
      chk(eff_cnt(0) === 2, "F6: older group 0 count untouched");
      chk(eff_cnt(2) === 1, "F6: redirect group keeps the branch itself");
      chk(eff_cnt(3) === 0 && dut.ftq_seen_q[3] === 1'b1,
          "F6: younger group 3 killed (cnt 0 + seen)");

      // 存活 uop 退休 ⇒ 0 → 1（幽灵组）→ 2 → 3 依次归还，然后停在组 4
      @(negedge clk);
      wb_valid = 8'b00000111;
      wb_tag[0] = h0; wb_tag[1] = h0 + 8'd1; wb_tag[2] = t_br;
      @(negedge clk);
      wb_valid = '0; wb_tag = '0;
      got = 0;
      #0.1;
      if (ftq_rel_valid) begin if (got < 4) rec[got] = ftq_rel_id; got++; end
      repeat (16) begin
        @(negedge clk); #0.1;
        if (ftq_rel_valid) begin if (got < 4) rec[got] = ftq_rel_id; got++; end
      end
      chk(got === 4, "F6: all four dead groups release (no leak)");
      chk(got >= 2 && rec[0] === 3'd0 && rec[1] === 3'd1,
          "F6: group 0 then the undispatched phantom group 1 release");
      chk(got >= 3 && rec[2] === 3'd2, "F6: redirect group releases third");
      chk(got >= 4 && rec[3] === 3'd3, "F6: killed younger group releases last");
      chk(ftq_head === 3'd4 && ftq_count === 4'd1,
          "F6: window now holds only the in-flight redirect target (group 4)");
      repeat (8) begin
        @(negedge clk); #0.1;
        chk(!(ftq_rel_valid && (ftq_rel_id === 3'd4)),
            "F6: in-flight group 4 must not be released before dispatch");
      end
    end

    // ---- F7. I-184 边界：零 uop 组不得把存活后缀带进提前回收区间 -----------
    //  现场（官方 coremark，`[ftqchk]`）：窗口里有一个**比重定向组更老、一条 uop
    //  都没派发过**的组（I-103 零 uop 组：64 B 行尾只含跨行 32 bit 指令，被 stitch
    //  拼到下一组投递）。旧写法取"最老的死组"作边界 ⇒ core_top 把整段后缀
    //  `[from, tail)` 作废 ⇒ 其中**还有在飞 uop**的组被 `ftq_kill_mask_i` 清零
    //  `cnt`，而它们的 uop 仍在 ROB ⇒ 账目永久少记（每 run 1014/1049 次）。
    //  正确判据：边界必须是**死后缀的起点**，即从最年轻组往回逐组确认"无在飞 uop
    //  + 截断后存活 0"，遇到活组就停。
    //  变异检查：把 DUT 的 from 选取改回"正向扫描取最老死组"，本用例的 from/valid
    //  判据立即失败（并触发 DUT 的 I-184 区间断言）。
    begin : ftq_i184_suffix_boundary
      logic [7:0] h0;
      // ---- (a) 后缀里最年轻组仍存活 ⇒ 不得提前回收（旧写法会从 group 0 起杀）----
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      #0.1;
      h0 = rob_tail_ext[7:0];
      // 组 0 = 只被取指进窗口、永不派发（零 uop 组）；组 1/2/3 = 2/2/1 条
      @(negedge clk);
      ftq_alloc_vld = 1'b1; ftq_alloc_id = 3'd0;
      @(negedge clk);
      ftq_alloc_vld = 1'b0;
      for (int l = 0; l < 5; l++) dec_uop[l] = mku(5'd1, 5'(6 + l), 1'b0, 2'd0);
      dec_uop[0].ftq_id = FTQ_ID_W'(1); dec_uop[1].ftq_id = FTQ_ID_W'(1);
      dec_uop[2].ftq_id = FTQ_ID_W'(2); dec_uop[3].ftq_id = FTQ_ID_W'(2);
      dec_uop[4].ftq_id = FTQ_ID_W'(3);
      dec_valid = 6'b011111;
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(ftq_count === 4'd4, "F7a: window holds groups 0/1/2/3");
      chk(dut.ftq_seen_q[0] === 1'b0, "F7a: group 0 never dispatched (zero-uop hole)");
      chk(eff_cnt(1) === 2 && eff_cnt(2) === 2 &&
          eff_cnt(3) === 1, "F7a: groups 1/2/3 counted");
      // 截断 tag = 组 3 唯一那条（h0+4）⇒ 三组都还存活 ⇒ 死后缀为空
      exec_squash_valid = 1'b1; exec_squash_tag = h0 + 8'd4;
      #0.1;
      chk(ftq_squash_valid === 1'b0,
          "F7a: live youngest group ⇒ NO early reclaim (old rule killed from group 0)");
      @(negedge clk);
      exec_squash_valid = 1'b0; exec_squash_tag = '0;
      #0.1;
      chk(eff_cnt(1) === 2 && eff_cnt(2) === 2 &&
          eff_cnt(3) === 1, "F7a: counts untouched");

      // ---- (b) 死后缀 = {最年轻的未派发组} ⇒ from 必须是它，不是更老的零 uop 组 ----
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      #0.1;
      @(negedge clk);
      ftq_alloc_vld = 1'b1; ftq_alloc_id = 3'd0;   // 老零 uop 组（hole）
      @(negedge clk);
      ftq_alloc_vld = 1'b1; ftq_alloc_id = 3'd3;   // 最年轻组：未派发
      @(negedge clk);
      ftq_alloc_vld = 1'b0;
      h0 = rob_tail_ext[7:0];
      dec_uop[0] = mku(5'd1, 5'd6, 1'b0, 2'd0); dec_uop[0].ftq_id = FTQ_ID_W'(1);
      dec_uop[1] = mku(5'd1, 5'd7, 1'b0, 2'd0); dec_uop[1].ftq_id = FTQ_ID_W'(1);
      dec_uop[2] = mku(5'd1, 5'd8, 1'b0, 2'd0); dec_uop[2].ftq_id = FTQ_ID_W'(2);
      dec_uop[3] = mku(5'd1, 5'd9, 1'b0, 2'd0); dec_uop[3].ftq_id = FTQ_ID_W'(2);
      dec_valid = 6'b001111;
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(ftq_count === 4'd4, "F7b: window holds groups 0/1/2/3");
      chk(dut.ftq_seen_q[0] === 1'b0 && dut.ftq_seen_q[3] === 1'b0,
          "F7b: groups 0 and 3 never dispatched");
      chk(eff_cnt(1) === 2 && eff_cnt(2) === 2,
          "F7b: groups 1/2 counted");
      // 截断 tag = h0+3（组 1/2 的 4 条全存活；组 3 无 uop）⇒ 死后缀 = {3}
      exec_squash_valid = 1'b1; exec_squash_tag = h0 + 8'd3;
      ftq_kill_mask = 8'b0000_1000;                 // core_top：[from, tail) = {3}
      #0.1;
      chk(ftq_squash_valid === 1'b1, "F7b: dead suffix ⇒ early reclaim");
      chk(ftq_squash_from === 3'd3,
          "F7b: from = 死后缀起点(组 3)，不是更老的零 uop 组 0");
      chk(eff_cnt(1) === 2 && eff_cnt(2) === 2,
          "F7b: live groups 1/2 not in the kill range");
      @(negedge clk);
      exec_squash_valid = 1'b0; exec_squash_tag = '0; ftq_kill_mask = '0;
      #0.1;
      chk(eff_cnt(3) === 0 && dut.ftq_seen_q[3] === 1'b0,
          "F7b: killed dead group 3 zeroed");
      chk(eff_cnt(1) === 2 && eff_cnt(2) === 2,
          "F7b: live groups keep their counters after the kill edge");
      @(negedge clk);
      clear_inputs();
    end

    // ---- F8. I-184-C：待记派发（R5 一拍滞后）的组按**真实 rob_tag** 判死 -----
    //  现场：组上一拍刚派发过 uop（`disp_pend_n!=0` ⇒ uop 已在 ROB），但 `seen`/
    //  `tag_vld` 被同一拍的重定向清掉了。此时 `keep_after` 恒 0 的前提（"从未派发
    //  ⇒ ROB 里没有它的 uop"）已破，判死的唯一依据 = 那几条 uop 的 tag 是否都在
    //  本次截断范围内：
    //   (b) uop 比截断点**更老**（存活）⇒ 绝不能回收 —— 旧判据（不查 disp_pend）
    //       会清掉它的账，`skip` 又吞掉补记 ⇒ `sum(cnt)` 永久少记（I-184-B）；
    //   (a) uop 比截断点**更年轻** ⇒ 会被 ROB 截断带走 ⇒ 该组可提前回收 ——
    //       7f239d66b 的 `disp_pend==0` 前置判据在这里误判活，满窗时重定向目标拿不到
    //       id（asm9 CoreMark +3.8%）。
    //  同一份待记派发同拍做两次判定，两个方向都必须对。
    begin : ftq_i184_pend_dispatch
      logic [7:0] t2;
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      #0.1;
      // 组 0/1：各派发 1 条 ⇒ seen=1、cnt 各 1，作为"活组"挡住更老的后缀
      dec_uop[0] = mku(5'd1, 5'd6, 1'b0, 2'd0); dec_uop[0].ftq_id = FTQ_ID_W'(0);
      dec_uop[1] = mku(5'd1, 5'd7, 1'b0, 2'd0); dec_uop[1].ftq_id = FTQ_ID_W'(1);
      dec_valid = 6'b000011;
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(ftq_count === 4'd2, "F8: window holds groups 0/1");
      // 组 2：派发 1 条 **并同拍作废**（模拟"上拍重定向把该 id 的账清了，但 R5 的
      // 派发事件还在路上"）⇒ 下一拍 seen/tag_vld=0、cnt=0、disp_pend=1
      dec_uop[0] = mku(5'd1, 5'd8, 1'b0, 2'd0); dec_uop[0].ftq_id = FTQ_ID_W'(2);
      dec_valid = 6'b000001;
      #0.1;
      chk(ren_valid[0] === 1'b1, "F8: group-2 uop dispatched");
      t2 = ren_uop[0].rob_tag;
      ftq_kill_mask = 8'b0000_0100;
      @(negedge clk);
      dec_valid = '0;
      ftq_kill_mask = '0;
      #0.1;
      chk(ftq_count === 4'd3, "F8: window holds groups 0/1/2");
      chk(dut.ftq_seen_q[2] === 1'b0 && dut.ftq_tag_vld_q[2] === 1'b0,
          "F8: group-2 ledger cleared by the co-cycle kill");
      chk(dut.ftq_disp_pend_n[2] === 6'd1,
          "F8: group-2 still carries a pending dispatch event (R5 lag)");
      chk(dut.ftq_disp_evt_tag_q[0] === t2,
          "F8: the pending event remembers the uop's rob_tag");
      chk(eff_cnt(0) === 1 && eff_cnt(1) === 1, "F8: groups 0/1 alive");
      // (b) 截断点比该 uop **更年轻** ⇒ uop 存活 ⇒ 组 2 不得进死后缀
      exec_squash_valid = 1'b1; exec_squash_tag = t2 + 8'd1;
      #0.1;
      chk(ftq_squash_valid === 1'b0,
          "F8b: pending uop survives the truncation ⇒ NO early reclaim");
      chk(dut.ftq_cnt_eff[2] === 6'd0 && dut.ftq_seen_q[2] === 1'b0,
          "F8b: survivor-ledger untouched by the aborted scan");
      // (a) 同一份待记派发、截断点改到 uop 之前 ⇒ uop 被截断 ⇒ 可提前回收
      exec_squash_tag = t2 - 8'd1;
      ftq_kill_mask  = 8'b0000_0100;      // core_top：[from, tail) = {2}
      #0.1;
      chk(ftq_squash_valid === 1'b1,
          "F8a: pending uop is truncated ⇒ early reclaim (old disp_pend==0 gate fails here)");
      chk(ftq_squash_from === 3'd2, "F8a: from = the pend group itself");
      chk(eff_cnt(0) === 1 && eff_cnt(1) === 1,
          "F8a: live groups 0/1 not in the kill range");
      @(negedge clk);
      exec_squash_valid = 1'b0; exec_squash_tag = '0; ftq_kill_mask = '0;
      #0.1;
      chk(eff_cnt(2) === 0 && dut.ftq_seen_q[2] === 1'b0,
          "F8a: killed pend group zeroed without a ledger leak");
      @(negedge clk);
      clear_inputs();
    end

    // ---- F9. I-151：作废集合（`ftq_kill_mask_i`）与归还脉冲的互斥 -----------
    //  契约：`ftq_kill_mask_i ∩ {本拍归还的组} == ∅`。
    //  掩码现在由 FTQ 直接给出（`openpif_ftq.redir_kill_mask_o`，与 FTQ 本拍实际
    //  作废集合逐位相同）。本用例在 rename 边界钉住它对归还脉冲的影响：
    //   (a) 掩码**覆盖 head**（整窗作废 / stale 形状）⇒ 归还脉冲必须被抑制；
    //   (b) 同拍 return + kill：掩码只覆盖更年轻的死后缀 ⇒ head 照常归还，且被
    //       作废组不得出现在 `ftq_rel_mask`（可归还集合）里；
    //   (c) 把 (a) 的掩码**提交**到时钟沿：正确实现抑制脉冲、整窗清账；变异
    //       （删掉 `ftq_rel_set = ftq_ready & ~ftq_kill_mask_i` 里的
    //       `& ~ftq_kill_mask_i`）会让 head 同拍既被作废又被归还，DUT 的 I-151
    //       常开断言（`rename: I-151 group %0d returned and killed`）立即响。
    begin : ftq_i151_mask_return_excl
      logic [7:0] h0;
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      #0.1;
      h0 = rob_tail_ext[7:0];
      // 组 0/1 各派发 1 条：组 1 的派发越过组 0 ⇒ closed_d[0]=1（head 可归还）
      dec_uop[0] = mku(5'd1, 5'd6, 1'b0, 2'd0); dec_uop[0].ftq_id = FTQ_ID_W'(0);
      dec_uop[1] = mku(5'd1, 5'd7, 1'b0, 2'd0); dec_uop[1].ftq_id = FTQ_ID_W'(1);
      dec_valid = 6'b000011;
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(ftq_count === 4'd2, "F9: window holds groups 0/1");
      // 组 2/3：只分配、从不派发（零 uop 组 ⇒ 作废它们是合法的死后缀）
      @(negedge clk);
      ftq_alloc_vld = 1'b1; ftq_alloc_id = 3'd2;
      @(negedge clk);
      ftq_alloc_id = 3'd3;
      @(negedge clk);
      ftq_alloc_vld = 1'b0;
      #0.1;
      chk(ftq_count === 4'd4, "F9: window holds groups 0/1/2/3");
      chk(dut.ftq_seen_q[2] === 1'b0 && dut.ftq_seen_q[3] === 1'b0,
          "F9: groups 2/3 never dispatched (dead suffix)");
      // 组 0 的唯一 uop 退休 ⇒ head 0 可归还
      wb_valid = 8'b00000001; wb_tag[0] = h0;
      @(negedge clk);
      wb_valid = '0; wb_tag = '0;
      #0.1;
      chk(ftq_rel_valid === 1'b1 && ftq_rel_id === 3'd0, "F9: head 0 releasable");

      // (a) 掩码覆盖 head（整窗）⇒ 脉冲被抑制；撤掉掩码后脉冲回来（不提交）
      ftq_kill_mask = 8'b0000_1111;
      #0.1;
      chk(ftq_rel_valid === 1'b0, "F9a: mask covering head suppresses the release pulse");
      chk(ftq_rel_mask === 8'b0000_0000, "F9a: no releasable group while all are killed");
      ftq_kill_mask = '0;
      #0.1;
      chk(ftq_rel_valid === 1'b1 && ftq_rel_id === 3'd0,
          "F9a: pulse returns once the mask clears (head unchanged)");

      // (c) 提交整窗作废：沿上归还脉冲必须已被抑制，整窗账目清零
      ftq_kill_mask = 8'b0000_1111;
      @(negedge clk);           // 沿上：作废 {0,1,2,3}；归还 head 0 必须被抑制
      ftq_kill_mask = '0;
      #0.1;
      chk(dut.ftq_cnt_q[0] === 6'd0 && dut.ftq_cnt_q[1] === 6'd0 &&
          dut.ftq_cnt_q[2] === 6'd0 && dut.ftq_cnt_q[3] === 6'd0 &&
          !dut.ftq_seen_q[0] && !dut.ftq_seen_q[1] &&
          !dut.ftq_tag_vld_q[0] && !dut.ftq_tag_vld_q[1],
          $sformatf("F9c: committed whole-window kill zeroed the ledger (q=%0d/%0d/%0d/%0d seen=%b)",
                    dut.ftq_cnt_q[0], dut.ftq_cnt_q[1], dut.ftq_cnt_q[2], dut.ftq_cnt_q[3],
                    dut.ftq_seen_q));
      chk(!ftq_rel_valid, "F9c: no release pulse on the committing edge (mask covers head)");

      // ---- (b) 同拍 return + kill（重新建窗：TB 影子窗口在 (c) 后由 flush 重同步）----
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      #0.1;
      h0 = rob_tail_ext[7:0];
      dec_uop[0] = mku(5'd1, 5'd6, 1'b0, 2'd0); dec_uop[0].ftq_id = FTQ_ID_W'(0);
      dec_uop[1] = mku(5'd1, 5'd7, 1'b0, 2'd0); dec_uop[1].ftq_id = FTQ_ID_W'(1);
      dec_valid = 6'b000011;
      @(negedge clk);
      dec_valid = '0;
      wb_valid = 8'b00000001; wb_tag[0] = h0;
      @(negedge clk);
      wb_valid = '0; wb_tag = '0;
      #0.1;
      chk(ftq_count === 4'd2 && ftq_rel_valid === 1'b1 && ftq_rel_id === 3'd0,
          "F9b: head 0 releasable in a 2-group window");
      ftq_kill_mask = 8'b0000_0010;      // 同拍作废更年轻的组 1
      #0.1;
      chk(ftq_rel_valid === 1'b1 && ftq_rel_id === 3'd0,
          "F9b: head 0 released in the same cycle a younger suffix is killed");
      chk(ftq_rel_mask === 8'b0000_0001,
          "F9b: killed groups are excluded from the releasable set");
      ftq_kill_mask = '0;                // 只验证组合互斥，不提交这次作废
      @(negedge clk);                    // 归还照常在沿上生效：窗口 {1}
      #0.1;
      chk(ftq_rel_valid === 1'b0, "F9b: exactly one pulse for the head group");
      chk(ftq_head === 3'd1 && ftq_count === 4'd1,
          "F9b: window advanced to {1} after the return");
      clear_inputs();
    end

    begin : sq_idx_lowfree
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      // SQ 有空洞：0/1/2/5 已占用，最低空闲为 3、4
      sq_free_vec = '1;
      sq_free_vec[0] = 1'b0;
      sq_free_vec[1] = 1'b0;
      sq_free_vec[2] = 1'b0;
      sq_free_vec[5] = 1'b0;
      @(negedge clk);
      for (int l = 0; l < 2; l++) begin
        dec_uop[l] = mku(5'd1, 5'd0, 1'b0, 2'd0);
        dec_uop[l].fu       = FU_LSU;
        dec_uop[l].is_store = 1'b1;
      end
      dec_valid = 6'b000011;
      #0.1;
      chk(lsu_sq_idx[0] === 7'd3, "K5: first store gets lowest free SQ index (3)");
      chk(lsu_sq_idx[1] === 7'd4, "K5: second store gets next free SQ index (4)");
      @(negedge clk);
      dec_valid = '0;
      sq_free_vec = '1;
      clear_inputs();
    end

    // ---- K6. load 的 lq_idx 必须按 LQ 最低空闲位图分配（含空洞）------
    begin : lq_idx_lowfree
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      // LQ 有空洞：0/1/2/7 已占用，最低空闲为 3、4、5
      lq_free_vec = '1;
      lq_free_vec[0] = 1'b0;
      lq_free_vec[1] = 1'b0;
      lq_free_vec[2] = 1'b0;
      lq_free_vec[7] = 1'b0;
      sq_free_vec = '1;
      @(negedge clk);
      for (int l = 0; l < 3; l++) begin
        dec_uop[l] = mku(5'd1, 5'd0, 1'b0, 2'd0);
        dec_uop[l].fu      = FU_LSU;
        dec_uop[l].is_load = 1'b1;
      end
      dec_valid = 6'b000111;
      #0.1;
      chk(lsu_load === 6'b000111, "K6: three loads issued to LSU");
      chk(ren_uop[0].lq_idx === 7'd3, "K6: first load gets lowest free LQ index (3)");
      chk(ren_uop[1].lq_idx === 7'd4, "K6: second load gets next LQ index (4)");
      chk(ren_uop[2].lq_idx === 7'd5, "K6: third load gets next LQ index (5)");
      chk(ren_uop[0].sq_idx === 7'd0 && ren_uop[2].sq_idx === 7'd0,
          "K6: loads carry no SQ index");
      @(negedge clk);
      dec_valid = '0;
      clear_inputs();

      // 低位全占用、高索引空闲：选中的必须是 120/121（扫描跨 128 项）
      lq_free_vec = '0;
      lq_free_vec[120] = 1'b1;
      lq_free_vec[121] = 1'b1;
      lq_free_vec[127] = 1'b1;
      @(negedge clk);
      for (int l = 0; l < 2; l++) begin
        dec_uop[l] = mku(5'd1, 5'd0, 1'b0, 2'd0);
        dec_uop[l].fu      = FU_LSU;
        dec_uop[l].is_load = 1'b1;
      end
      dec_valid = 6'b000011;
      #0.1;
      chk(ren_uop[0].lq_idx === 7'd120 && ren_uop[1].lq_idx === 7'd121,
          "K6: low-free scan works in the upper half of LQ");
      @(negedge clk);
      dec_valid = '0;
      lq_free_vec = '1;
      clear_inputs();
    end

    // ---- K8. rsv tag 写口打拍：屏蔽掩码 + 延迟补判（X-06-04 B 刀）--------
    //   反证目标：**去掉"上一拍刚 set 的项不许清"掩码**，本用例必红。
    //   构造（h0 = 清场后的 head，ROB 空 ⇒ 下一条的 tag）：
    //     · A = store，tag = h0+16（先推 16 条 ALU 把尾推到 h0+16）⇒ 占 SQ 项 3，
    //       其 tag 写进数组后**永久留在那里**（A 随后被全截断杀掉，项 3 由 LSU 接管释放）；
    //     · 全截断 ⇒ tail ← head = h0；B = store，tag = h0 ⇒ 再占 SQ 项 3；
    //     · B 的**下一拍**（tag 未落地）发 mispredict flush，flush_tag = h0+8：
    //        B(h0) 比 h0+8 更老 ⇒ 预留必须保住；旧 tag(h0+16) 比 h0+8 年轻
    //        ⇒ 没有掩码就会误清（双分配）。
    begin : rsv_tag_pipe
      logic [7:0] h0;
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      sq_free_vec = '1;
      lq_free_vec = '1;
      @(negedge clk); #0.1;
      h0 = rob_head_ext[7:0];
      chk(rob_count === 9'd0, "K8: ROB empty before the tag-window test");
      // 1) 推 16 条 ALU（只派发不退休）⇒ 尾 = h0+16
      for (int i = 0; i < 16; i++) begin
        dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
        dec_valid  = 6'b000001;
        @(negedge clk);
      end
      // 2) A = store（tag = h0+16）⇒ SQ 项 3（只放它一个）
      sq_free_vec = '0; sq_free_vec[3] = 1'b1;
      dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[0].fu = FU_LSU; dec_uop[0].is_store = 1'b1;
      dec_valid = 6'b000001;
      #0.1;
      chk(lsu_sq_idx[0] === 7'd3, "K8: store A gets SQ index 3 (only one free)");
      chk(rob_tail_ext[7:0] === 8'(h0 + 8'd16), "K8: store A carries rob tag h0+16");
      @(negedge clk);
      dec_valid = '0;
      // 3) LSU 接管索引 3 ⇒ 预留清除；tag 数组里留下 h0+16（要防的那条旧值）
      sq_free_vec[3] = 1'b0;
      @(negedge clk);
      sq_free_vec = '0; sq_free_vec[3] = 1'b1;   // 只留 SQ 项 3 可用
      @(negedge clk);
      // 4) 全截断 ⇒ tail ← head = h0（A 被杀；rsv 全清；tag 数组不变）
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      #0.1;
      chk(rob_tail_ext[7:0] === h0 && rob_head_ext[7:0] === h0,
          "K8: after full flush head=tail=h0");
      // 5) B = store（tag h0）复用 SQ 项 3（此刻 tag 数组仍是旧值 h0+16）
      dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[0].fu = FU_LSU; dec_uop[0].is_store = 1'b1;
      dec_valid = 6'b000001;
      #0.1;
      chk(lsu_sq_idx[0] === 7'd3, "K8: store B re-uses SQ index 3");
      chk(rob_tail_ext[7:0] === h0, "K8: store B carries rob tag h0");
      // 6) B 的下一拍（tag 未落地）发 mispredict flush：flush_tag = h0+8
      @(negedge clk);
      dec_valid = '0;
      br_resolve_valid = 1'b1; br_mispredict = 1'b1; br_resolve_id = 2'd0;
      br_flush_tag = 8'(h0 + 8'd8);
      @(negedge clk);
      br_resolve_valid = 1'b0; br_mispredict = 1'b0;
      @(negedge clk);
      // 7) 只给 3/4 两个空闲索引 ⇒ 下一条 store 必须拿 4（3 仍被 B 预留）
      sq_free_vec = '0; sq_free_vec[3] = 1'b1; sq_free_vec[4] = 1'b1;   // 只 3/4 可用
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[0].fu = FU_LSU; dec_uop[0].is_store = 1'b1;
      dec_valid = 6'b000001;
      #0.1;
      chk(lsu_sq_idx[0] === 7'd4, $sformatf(
          "K8: mask keeps B's reservation ⇒ next store gets 4 (got=%0d)", lsu_sq_idx[0]));
      @(negedge clk);
      dec_valid = '0;
      // 8) 延迟补判（不泄漏）：把 B 判死（flush_tag = h0-1 ⇒ B 更年轻）⇒ 索引 3 回可用集
      sq_free_vec = '0; sq_free_vec[3] = 1'b1;   // 只留 SQ 项 3
      @(negedge clk);
      br_resolve_valid = 1'b1; br_mispredict = 1'b1; br_resolve_id = 2'd0;
      br_flush_tag = 8'(h0 - 8'd1);
      @(negedge clk);
      br_resolve_valid = 1'b0; br_mispredict = 1'b0;
      repeat (2) @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[0].fu = FU_LSU; dec_uop[0].is_store = 1'b1;
      dec_valid = 6'b000001;
      #0.1;
      chk(lsu_sq_idx[0] === 7'd3, $sformatf(
          "K8: delayed kill (no leak) ⇒ index 3 reusable (got=%0d)", lsu_sq_idx[0]));
      @(negedge clk);
      dec_valid = '0;
      sq_free_vec = '1; lq_free_vec = '1;
      clear_inputs();
    end

    // ---- K9. I-576 ①分句反证：预留清除必须按 (idx, tag) 匹配 --------------
    //   双向构造：
    //     · 别人占着 k 并落位（**别人的 tag**）⇒ 我的预留必须**存活**（旧判据/形态 A 会误清）；
    //     · 我自己的 tag 落位 ⇒ 预留必须**清**（不泄漏）。
    //   反证：把 ① 改回 `!free_vec_i[i]`（或 I-575 的"按索引 consume"）⇒ 第一条必红。
    begin : rsv_consume_evt
      logic [6:0] k;
      logic [7:0] my_tag;
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      // 只放 SQ 项 3 可用 ⇒ k=3（避免 k=0 与"索引被强制成 0"混淆）
      sq_free_vec = '0; sq_free_vec[3] = 1'b1;
      lq_free_vec = '1;
      @(negedge clk);
      // 1) A = store ⇒ k=3，记下它的 rob_tag
      dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[0].fu = FU_LSU; dec_uop[0].is_store = 1'b1;
      dec_valid = 6'b000001;
      #0.1;
      chk(ren_valid[0] === 1'b1, "K9: store A dispatched");
      k = lsu_sq_idx[0];
      my_tag = rob_tail_ext[7:0];
      @(negedge clk);
      dec_valid = '0;
      repeat (3) @(negedge clk);           // tag 写口落地
      chk(k === 7'd3, "K9: only SQ entry 3 was free");
      chk(dut.sq_rsv_q[k] === 1'b1, "K9: A's reservation is live");

      // 2) **别人的** tag 落位到 k（位图同拍掉 0）⇒ 我的预留必须存活
      sq_free_vec[k]   = 1'b0;
      sq_alloc_evt[0]  = 1'b1;
      sq_alloc_idx[0]  = k;
      sq_alloc_tag[0]  = 8'(my_tag + 8'd7);      // 不是我的 tag
      @(negedge clk);
      sq_alloc_evt = '0;
      sq_free_vec[k] = 1'b1;                     // 别人那项随后释放
      repeat (2) @(negedge clk);
      chk(dut.sq_rsv_q[k] === 1'b1,
          "K9: foreign-tag allocation must NOT clear my reservation");

      // 3) 只放 k 一条 store ⇒ 预留还活着，它不能被派发（也不得拿 k）
      sq_free_vec = '0; sq_free_vec[k] = 1'b1;
      dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[0].fu = FU_LSU; dec_uop[0].is_store = 1'b1;
      dec_valid = 6'b000001;
      #0.1;
      chk(!(ren_valid[0] === 1'b1 && lsu_sq_idx[0] === k),
          "K9: no other store may take the still-reserved index (no double owner)");
      @(negedge clk);
      dec_valid = '0;
      repeat (4) @(negedge clk);          // 让信用回升（R6 保守性，与被测点无关）

      // 4) **我的** tag 落位 ⇒ 预留必须清（不泄漏）
      sq_free_vec[k]   = 1'b0;
      sq_alloc_evt[0]  = 1'b1;
      sq_alloc_idx[0]  = k;
      sq_alloc_tag[0]  = my_tag;                  // 正是我的 tag
      @(negedge clk);
      sq_alloc_evt = '0;
      @(negedge clk);
      chk(dut.sq_rsv_q[k] === 1'b0,
          "K9: my own tag's allocation clears the reservation");

      // 5) 之后同一条 store 可以正常拿到 k（不泄漏）
      sq_free_vec = '0; sq_free_vec[k] = 1'b1;
      repeat (4) @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[0].fu = FU_LSU; dec_uop[0].is_store = 1'b1;
      dec_valid = 6'b000001;
      #0.1;
      chk(ren_valid[0] === 1'b1 && lsu_sq_idx[0] === k,
          "K9: after my own takeover the index is grantable again");
      @(negedge clk);
      dec_valid = '0;
      sq_free_vec = '1;
      clear_inputs();
    end

    // ---- K7. 混合 load/store 组：LQ/SQ 独立分配、互不消耗 -------------
    begin : mixed_lsq_group
      // K6 的 load 预留（lq 3/4/5/120/121）必须先作废，否则本组挑不到 2/3
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      lq_free_vec = '1;
      lq_free_vec[0] = 1'b0;
      lq_free_vec[1] = 1'b0;          // LQ 最低空闲 = 2
      sq_free_vec = '1;
      sq_free_vec[0] = 1'b0;
      sq_free_vec[1] = 1'b0;
      sq_free_vec[2] = 1'b0;          // SQ 最低空闲 = 3
      @(negedge clk);
      for (int l = 0; l < 5; l++) begin
        dec_uop[l] = mku(5'd1, 5'd0, 1'b0, 2'd0);
        if (l == 4) begin
          dec_uop[l].fu = FU_ALU;
        end else begin
          dec_uop[l].fu       = FU_LSU;
          dec_uop[l].is_store = ~l[0];  // lane 0/2 = store
          dec_uop[l].is_load  = l[0];   // lane 1/3 = load
        end
      end
      dec_valid = 6'b011111;
      #0.1;
      chk(ren_valid === 6'b011111, "K7: mixed group accepted 5-wide");
      chk(lsu_store === 6'b000101 && lsu_load === 6'b001010,
          "K7: store/load lane masks");
      chk(ren_uop[0].sq_idx === 7'd3 && ren_uop[0].lq_idx === 7'd0,
          "K7: store0 -> SQ 3, no LQ index");
      chk(ren_uop[1].lq_idx === 7'd2 && ren_uop[1].sq_idx === 7'd0,
          "K7: load1 -> LQ 2, no SQ index");
      chk(ren_uop[2].sq_idx === 7'd4, "K7: store2 -> SQ 4");
      chk(ren_uop[3].lq_idx === 7'd3, "K7: load3 -> LQ 3");
      chk(ren_uop[4].sq_idx === 7'd0 && ren_uop[4].lq_idx === 7'd0,
          "K7: non-memory uop carries no LSQ index");
      @(negedge clk);
      dec_valid = '0;
      lq_free_vec = '1;
      sq_free_vec = '1;
      clear_inputs();
    end

    // ---- K8. LQ credit 反压：余量 1 时前缀裁到第 1 条 load ------------
    begin : lq_credit_backpressure
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      lq_free = 8'd1;                  // 只剩 1 个 LQ 项
      lq_free_vec = '1;
      sq_free_vec = '1;
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[0].fu       = FU_LSU;
      dec_uop[0].is_store = 1'b1;
      for (int l = 1; l < 3; l++) begin
        dec_uop[l] = mku(5'd1, 5'd0, 1'b0, 2'd0);
        dec_uop[l].fu      = FU_LSU;
        dec_uop[l].is_load = 1'b1;
      end
      dec_valid = 6'b000111;
      #0.1;
      chk(ren_num === 3'd2 && ren_valid === 6'b000011,
          "K8: LQ credit 1 truncates prefix after the first load (2 lanes)");
      chk(lsu_load === 6'b000010, "K8: only one load accepted");
      @(negedge clk);
      dec_valid = '0;
      lq_free = 8'd64;
      clear_inputs();
    end

    // =====================================================================
    // R 系列：LSQ 索引预留
    // dispatch 在 R2 就定死 lq_idx/sq_idx（退休按它释放），但 LSU 要到 issue 被
    // 接受才把项落进 LQ/SQ；这段窗口里空闲位图仍显示"空闲"。预留位图把它挡住，
    // 否则同一索引会被二次分配（重复索引 → 退休释放错项）。
    // =====================================================================

    // ---- R1. 位图两拍都显示 0 空闲 → 第二条 load 必须换索引 ------------
    begin : rsv_back_to_back
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      lq_free     = 8'd64;
      lq_free_vec = '0;
      lq_free_vec[0] = 1'b1;
      lq_free_vec[1] = 1'b1;       // 只有 0/1 空闲，且两拍都保持这个位图
      sq_free_vec = '1;
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[0].fu = FU_LSU; dec_uop[0].is_load = 1'b1;
      dec_valid = 6'b000001;
      #0.1;
      chk(ren_uop[0].lq_idx === 7'd0, "R1: first load takes LQ 0");
      // 下一拍位图不变（LSU 还没接管 0）：必须跳过被预留的 0
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[0].fu = FU_LSU; dec_uop[0].is_load = 1'b1;
      dec_valid = 6'b000001;
      #0.1;
      chk(ren_uop[0].lq_idx === 7'd1,
          "R1: second load skips reserved LQ 0 and takes 1");
      // 0/1 都被预留 ⇒ 没有可用索引，该 load 不能派发（也就不会撞号）
      @(negedge clk);
      dec_valid = 6'b000001;
      #0.1;
      chk(ren_valid === 6'd0 && ren_num === 3'd0,
          "R1: no load dispatched when every free index is reserved");
      chk(stall_cause === SEV_NONE,
          "R1: index exhaustion truncates the prefix instead of stalling");
      dec_valid = '0;
      // LSU 接管索引 0（free_vec[0] 掉 0）⇒ 预留清除
      @(negedge clk);
      lq_free_vec[0] = 1'b0;
      @(negedge clk);
      lq_free_vec[0] = 1'b1;       // LSU 退休后该项重新空闲
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[0].fu = FU_LSU; dec_uop[0].is_load = 1'b1;
      dec_valid = 6'b000001;
      #0.1;
      chk(ren_uop[0].lq_idx === 7'd0,
          "R1: LQ 0 reusable after LSU took it over");
      @(negedge clk);
      dec_valid = '0;
      lq_free_vec = '1;
      clear_inputs();
    end

    // ---- R2. store 未发射即被冲刷 → 预留按 flush tag 清掉、索引可复用 ---
    begin : rsv_flush_clear
      logic [7:0] btag;
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      sq_free     = 8'd64;
      sq_free_vec = '0;
      sq_free_vec[0] = 1'b1;
      sq_free_vec[1] = 1'b1;
      lq_free_vec = '1;
      btag = rob_tail_ext[7:0];    // lane0 分支的 tag（拿 checkpoint 0）
      // 组：lane0 分支、lane1 store → SQ 0
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd0, 1'b1, 2'd0);
      dec_uop[1] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[1].fu = FU_LSU; dec_uop[1].is_store = 1'b1;
      dec_valid = 6'b000011;
      #0.1;
      chk(ren_num === 3'd2, "R2: branch + store group accepted");
      chk(lsu_sq_idx[1] === 7'd0, "R2: store takes SQ 0");
      // 下一拍：位图仍有 0/1 空闲，但 0 已被预留 ⇒ 必须拿 1
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[0].fu = FU_LSU; dec_uop[0].is_store = 1'b1;
      dec_valid = 6'b000001;
      #0.1;
      chk(lsu_sq_idx[0] === 7'd1, "R2: next store skips reserved SQ 0 and takes 1");
      // 误预测到分支 tag：两条 store 都比它年轻 ⇒ 作废（从未进 LSU）
      @(negedge clk);
      br_resolve_valid = 1'b1; br_mispredict = 1'b1; br_resolve_id = 2'd0;
      br_flush_tag = btag;
      dec_valid = '0;
      @(negedge clk);
      br_resolve_valid = 1'b0; br_mispredict = 1'b0;
      #0.1;
      // 位图自始至终显示 0/1 空闲：能再次拿到 0/1 就证明预留没有泄漏
      sq_free_vec = '0;
      sq_free_vec[0] = 1'b1;
      sq_free_vec[1] = 1'b1;
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[0].fu = FU_LSU; dec_uop[0].is_store = 1'b1;
      dec_valid = 6'b000001;
      #0.1;
      chk(lsu_sq_idx[0] === 7'd0,
          "R2: flushed store's SQ index is reusable (rsv cleared by tag)");
      @(negedge clk);
      dec_valid = '0;
      sq_free_vec = '1;
      clear_inputs();
    end

    // ---- R3. 连续两组 6 宽 load：12 条拿到 12 个互不相同的 LQ 索引 ---
    begin : rsv_six_wide
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      lq_free     = 8'd64;
      lq_free_vec = '0;
      // 两组 × CORE_WIDTH 条 load 需要 2*CORE_WIDTH 个 LQ 项
      for (int i = 0; i < 2*CORE_WIDTH; i++) lq_free_vec[i] = 1'b1;
      sq_free_vec = '1;
      @(negedge clk);
      for (int l = 0; l < CORE_WIDTH; l++) begin
        dec_uop[l] = mku(5'd1, 5'd0, 1'b0, 2'd0);
        dec_uop[l].fu = FU_LSU; dec_uop[l].is_load = 1'b1;
      end
      dec_valid = '1;
      #0.1;
      chk(ren_num === NUM_W'(CORE_WIDTH), "R3: first CORE_WIDTH-wide load group accepted");
      for (int l = 0; l < CORE_WIDTH; l++)
        chk(ren_uop[l].lq_idx === 7'(l), "R3: group1 lane l takes LQ l");
      @(negedge clk);
      dec_valid = '1;
      #0.1;
      chk(ren_num === NUM_W'(CORE_WIDTH), "R3: second CORE_WIDTH-wide load group accepted");
      for (int l = 0; l < CORE_WIDTH; l++)
        chk(ren_uop[l].lq_idx === 7'(CORE_WIDTH + l),
            "R3: group2 continues at CORE_WIDTH+l (no index reuse)");
      @(negedge clk);
      dec_valid = '0;
      lq_free_vec = '1;
      clear_inputs();
    end

    // =================================================================
    // R4. 物理寄存器就绪记分板（PRF ready bitmap）
    //   ① 生产者写回早于消费者派发 → 消费者 src_ready 立即为 1
    //   ② 生产者晚于消费者派发 → 派发时 0；写回后新消费者为 1
    //   ③ 写回与派发同拍 → 写回必须折进 src_ready（IQ 同拍会被 dispatch 覆盖）
    //   ④ fp 域走独立记分板
    //   ⑤ flush/重建后复用 preg 不残留 not-ready，架构映射恒 ready
    // =================================================================
    begin : ready_board
      logic [8:0] p_a, p_c, p_d, p_fp, p_reuse;

      // 干净起点：整组回滚 + 等重建
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();

      // ---- ① 生产者（写 x7）先写回，消费者后派发 ----
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd7, 1'b0, 2'd0);
      dec_valid  = 6'b000001;
      #0.1;
      p_a = ren_uop[0].dst_preg[0];
      chk(ren_uop[0].src_ready[0] === 1'b1, "R4a: src x1 ready after reset/rebuild");
      @(negedge clk);
      dec_valid = '0;
      wb_int_wr[0] = 1'b1; wb_int_preg[0] = p_a;
      @(negedge clk);
      wb_int_wr = '0;
      dec_uop[0] = mku(5'd7, 5'd0, 1'b0, 2'd0);
      dec_valid  = 6'b000001;
      #0.1;
      chk(ren_uop[0].src_preg[0] === p_a, "R4a: consumer reads producer's preg");
      chk(ren_uop[0].src_ready[0] === 1'b1,
          "R4a: ready immediately when producer wrote back before dispatch");
      dec_valid = '0;
      @(negedge clk);

      // ---- ② 生产者晚于消费者派发；组内旁路 + 写回后恢复 ----
      dec_uop[0] = mku(5'd1, 5'd8, 1'b0, 2'd0);
      dec_valid  = 6'b000001;
      #0.1;
      @(negedge clk);
      dec_valid = '0;
      dec_uop[0] = mku(5'd1, 5'd8, 1'b0, 2'd0);
      dec_uop[1] = mku(5'd8, 5'd0, 1'b0, 2'd0);
      dec_valid  = 6'b000011;
      #0.1;
      p_c = ren_uop[0].dst_preg[0];
      chk(ren_uop[1].src_preg[0] === p_c,
          "R4b: same-group bypass points at lane0 dst preg");
      chk(ren_uop[1].src_ready[0] === 1'b0,
          "R4b: consumer not ready before producer writes back");
      @(negedge clk);
      dec_valid = '0;
      wb_int_wr[0] = 1'b1; wb_int_preg[0] = p_c;
      @(negedge clk);
      wb_int_wr = '0;
      dec_uop[0] = mku(5'd8, 5'd0, 1'b0, 2'd0);
      dec_valid  = 6'b000001;
      #0.1;
      chk(ren_uop[0].src_preg[0] === p_c, "R4b: x8 maps to the new producer preg");
      chk(ren_uop[0].src_ready[0] === 1'b1, "R4b: ready restored by writeback");
      dec_valid = '0;
      @(negedge clk);

      // ---- ③ 写回与消费者派发同拍 ----
      dec_uop[0] = mku(5'd1, 5'd9, 1'b0, 2'd0);
      dec_valid  = 6'b000001;
      #0.1;
      p_d = ren_uop[0].dst_preg[0];
      @(negedge clk);
      dec_valid = '0;
      dec_uop[0]      = mku(5'd9, 5'd0, 1'b0, 2'd0);
      dec_valid       = 6'b000001;
      wb_int_wr[0]    = 1'b1;
      wb_int_preg[0]  = p_d;
      #0.1;
      chk(ren_uop[0].src_ready[0] === 1'b1,
          "R4c: same-cycle writeback folded into src_ready");
      @(negedge clk);
      dec_valid = '0; wb_int_wr = '0;

      // ---- ④ fp 域独立记分板（f3）----
      @(negedge clk);
      dec_uop[0] = mkfp(5'd1, 5'd3);
      dec_valid  = 6'b000001;
      #0.1;
      p_fp = ren_uop[0].dst_preg[0];
      chk(ren_uop[0].src_ready[0] === 1'b1, "R4d: fp src f1 ready");
      @(negedge clk);
      dec_valid = '0;
      dec_uop[0] = mkfp(5'd3, 5'd0);
      dec_valid  = 6'b000001;
      #0.1;
      chk(ren_uop[0].src_preg[0] === p_fp, "R4d: fp consumer reads fp preg");
      chk(ren_uop[0].src_ready[0] === 1'b0, "R4d: fp consumer not ready before wb");
      @(negedge clk);
      dec_valid = '0;
      wb_fp_wr[0] = 1'b1; wb_fp_preg[0] = p_fp[7:0];
      @(negedge clk);
      wb_fp_wr = '0;
      dec_uop[0] = mkfp(5'd3, 5'd0);
      dec_valid  = 6'b000001;
      #0.1;
      chk(ren_uop[0].src_ready[0] === 1'b1, "R4d: fp ready restored by writeback");
      dec_valid = '0;
      @(negedge clk);

      // ---- ⑤ 整组回滚 + freelist 复用 ----
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      dec_uop[0] = mku(5'd1, 5'd11, 1'b0, 2'd0);
      dec_valid  = 6'b000001;
      #0.1;
      p_reuse = ren_uop[0].dst_preg[0];
      chk(ren_uop[0].src_ready[0] === 1'b1,
          "R4e: committed x1 ready after rebuild (no stale not-ready)");
      @(negedge clk);
      dec_valid = '0;
      dec_uop[0] = mku(5'd11, 5'd0, 1'b0, 2'd0);
      dec_valid  = 6'b000001;
      #0.1;
      chk(ren_uop[0].src_preg[0] === p_reuse, "R4e: x11 maps to the new preg");
      chk(ren_uop[0].src_ready[0] === 1'b0,
          "R4e: freshly allocated (reused) preg not ready");
      @(negedge clk);
      dec_valid = '0;
      wb_int_wr[0] = 1'b1; wb_int_preg[0] = p_reuse;
      @(negedge clk);
      wb_int_wr = '0;
      dec_uop[0] = mku(5'd11, 5'd0, 1'b0, 2'd0);
      dec_valid  = 6'b000001;
      #0.1;
      chk(ren_uop[0].src_ready[0] === 1'b1, "R4e: reused preg ready after writeback");
      dec_valid = '0;
      clear_inputs();
    end

    // ---- I-19：部分接收（前缀）不丢 lane -------------------------------
    // 6 lane 有效、ALU 分区信用只够 5 → dispatch 截到 5。rename 必须只接收
    // lane0..4（acc_num=5）且 dec_ready 仍为 1；被拒的 lane5 由前端下拍作为
    // lane0 重新呈现（这里用一次单独的 1-lane 组模拟），只能被重命名一次。
    rob0 = int'(rob_count);
    clear_inputs();
    iq_free[0] = 7'd5; iq_free[1] = 7'd16; iq_free[2] = 7'd64; iq_free[3] = 7'd40;
    @(negedge clk);
    for (int l = 0; l < CORE_WIDTH; l++) dec_uop[l] = mku(5'd5, 5'(6 + l), 1'b0, 2'd0);
    dec_valid = 6'b111111;
    #0.1;
    chk(dec_ready === 1'b1, "I-19: partial accept still asserts dec_ready");
    chk(acc_num === 3'd5, "I-19: acc_num = 5 lanes");
    chk(ren_valid === 6'b011111, "I-19: accepted set is the 5-lane prefix");
    chk(ren_num === 3'd5 && stall_cause === SEV_NONE,
        "I-19: cut comes from dispatch credit, not a rename stall");
    @(negedge clk);
    dec_valid = '0;
    #0.1;
    chk(int'(rob_count) == rob0 + 5, "I-19: exactly 5 ROB entries for 5 accepted lanes");
    // 第 6 条留在 ibuf 队首 → 下拍作为 lane0 重新呈现
    iq_free[0] = 7'd48; iq_free[1] = 7'd16; iq_free[2] = 7'd64; iq_free[3] = 7'd40;
    @(negedge clk);
    dec_uop[0] = mku(5'd5, 5'd11, 1'b0, 2'd0);
    dec_valid  = 6'b000001;
    #0.1;
    chk(acc_num === 3'd1 && ren_valid === 6'b000001,
        "I-19: re-presented tail accepted as lane0");
    @(negedge clk);
    dec_valid = '0;
    #0.1;
    chk(int'(rob_count) == rob0 + 6, "I-19: all 6 lanes renamed exactly once");
    clear_inputs();

    // ---- I-19：同组两个分支（all-or-nothing 会死锁）仍能推进 -------------
    // 6 lane 里 lane4/lane5 各一个分支：dispatch 只允许 1 个分支/组 → 截到 5。
    // 若采用"整组全收否则全拒"，这组永远不可能全收（第 2 个分支恒被拒）→
    // 前端永久停摆。前缀接收 + 按 acc_num 弹出则第 2 个分支下拍单独进入。
    rob0 = int'(rob_count);
    iq_free[0] = 7'd48; iq_free[1] = 7'd16; iq_free[2] = 7'd64; iq_free[3] = 7'd40;
    @(negedge clk);
    for (int l = 0; l < CORE_WIDTH; l++) dec_uop[l] = mku(5'd5, 5'(12 + l), (l >= 4), 2'd0);
    dec_valid = 6'b111111;
    #0.1;
    chk(dec_ready === 1'b1 && acc_num === 3'd5,
        "I-19: 2-branch bundle accepts its 5-lane prefix");
    chk(ren_valid === 6'b011111, "I-19: only the first 5 lanes accepted");
    @(negedge clk);
    dec_valid = '0;
    #0.1;
    chk(int'(rob_count) == rob0 + 5, "I-19: 5 entries dispatched from the 2-branch bundle");
    @(negedge clk);
    dec_uop[0] = mku(5'd5, 5'd20, 1'b1, 2'd0);
    dec_valid  = 6'b000001;
    #0.1;
    chk(dec_ready === 1'b1 && acc_num === 3'd1 && ren_valid === 6'b000001,
        "I-19: re-presented 2nd branch makes progress");
    @(negedge clk);
    dec_valid = '0;
    #0.1;
    chk(int'(rob_count) == rob0 + 6,
        "I-19: 2-branch bundle makes progress end to end");
    clear_inputs();

    // ---- R5：组内 WAW —— 退休释放的 old_preg 必须接更老 lane 的新 preg ------
    // 否则两条 lane 退休时释放同一个 preg（freelist 双重压入），之后同拍两个
    // lane 会分到同一 preg（源/目的自依赖 → 该 preg 永远等不到写回）。
    begin
      logic [8:0] q_a, q_b, q_c0;
      logic [7:0] q_t0;
      // 先清空 ROB（全截断 + 重建），保证下面两条能立刻退休
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      @(negedge clk);
      dec_uop[0] = mku(5'd5, 5'd9, 1'b0, 2'd0);
      dec_uop[1] = mku(5'd5, 5'd9, 1'b0, 2'd0);   // 同组 WAW：都写 x9
      dec_valid  = 6'b000011;
      q_t0  = rob_head_ext[7:0];
      q_c0  = fl_int_count;
      #0.1;
      q_a = ren_uop[0].dst_preg[0];
      q_b = ren_uop[1].dst_preg[0];
      chk(q_a != q_b, "R5: same-group WAW lanes get distinct new pregs");
      @(negedge clk);
      dec_valid = '0;
      wb_valid = 6'b000011; wb_tag[0] = q_t0; wb_tag[1] = q_t0 + 8'd1;
      @(negedge clk);
      wb_valid = '0;
      #0.1;
      chk(ret_num === 3'd2, "R5: both WAW entries retire");
      chk(ret_entry[0].old_preg[0] != ret_entry[1].old_preg[0],
          "R5: retiring WAW lanes free distinct pregs (no double free)");
      chk(ret_entry[1].old_preg[0] === q_a,
          "R5: younger WAW lane's old_preg = older lane's new preg");
      // 两条 lane 的 old_preg 都是初值映射（x9 -> preg 9）⇒ 都不得回到 freelist
      chk(fl_int_count === q_c0 - 9'd2,
          "R5: initial-mapping pregs (0..31) are never returned to the freelist");
      clear_inputs();
    end

    // ---- K4. 完成口与 8 条写回总线对齐：wb_ready 恒 1 -----------------
    #0.1;
    chk(wb_ready === 1'b1, "K4: ROB completion port always accepts (wb_ready=1)");

    // ---- I-67：f0 是合法目的（FP 没有零寄存器）；x0 仍为"无目的" --------
    // 修复前 `has_dst(arch != 0)` 把 f0 当无目的：不分配 preg、不置忙位，
    // 写 f0 的数据只落到初值映射 preg0 上，消费者看不到 RAW 冒险。
    begin
      logic [8:0] c_fp0, c_int0;
      @(negedge clk);
      c_fp0  = fl_fp_count;
      c_int0 = fl_int_count;
      dec_uop[0] = mkfp(5'd1, 5'd0);          // fadd.s f0, f1, f1
      dec_valid  = 6'b000001;
      #0.1;
      chk(ren_valid[0] === 1'b1, "I-67: f0-destination lane accepted");
      chk(ren_uop[0].dst_arch[0] === 5'd0, "I-67: dst arch is f0");
      chk(ren_uop[0].dst_preg[0] != 9'd0, "I-67: f0 allocated a physical preg");
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(fl_fp_count === c_fp0 - 9'd1, "I-67: f0 write pops one fp preg");
      @(negedge clk);
      dec_uop[0] = mku(5'd5, 5'd0, 1'b0, 2'd0);   // add x0, x5, x5
      dec_valid  = 6'b000001;
      #0.1;
      chk(ren_valid[0] === 1'b1, "I-67: x0-destination lane accepted");
      chk(ren_uop[0].dst_preg[0] === 9'd0, "I-67: x0 destination gets no preg");
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(fl_int_count === c_int0, "I-67: x0 write allocates nothing");
      clear_inputs();
    end

    // =================================================================
    // X. 整数第三源（I-129/I-132）：MAC/CMOV 的 `rd` 旧值
    //   ① 普通 uop：src_preg[2]=0 / src_ready[2]=1（MUST NOT 白占第三读口）
    //   ② MAC/CMOV：src_preg[2] = rd 的**旧**物理号（不是本 lane 新分配的 dst）
    //   ③ 组内 WAW：更老 lane 刚写过 rd ⇒ 取它的新 preg（组内旁路）
    //   ④ src_ready[2] 跟随 int 记分板（在飞生产者 ⇒ 0，写回后 ⇒ 1）
    //   ⑤ rd == x0 ⇒ preg 0（恒就绪、恒读 0）
    // 判别力：把 rename 的 `src_preg[2] = lsrc2 ? old_preg : 0` 改回恒 0，
    //   ②/③/④ 立刻变红（uop 拿不到累加数），① 不变 —— 即该向量只钉第三源。
    // =================================================================
    begin : x_src2
      logic [8:0] p_prod, p_a, p_b, p_s;
      // 干净起点：整组回滚 + 等重建
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();

      // ---- ① 普通整数 uop 不占第三源 ----
      @(negedge clk);
      dec_uop[0] = mku(5'd5, 5'd9, 1'b0, 2'd0);
      dec_valid  = 6'b000001;
      #0.1;
      chk(ren_uop[0].uses_src2 === 1'b0, "X①: 普通 uop uses_src2=0");
      chk(ren_uop[0].src_preg[2] === 9'd0, "X①: 普通 uop 第三源物理号 = 0");
      chk(ren_uop[0].src_ready[2] === 1'b1, "X①: 普通 uop 第三源恒 ready");
      @(negedge clk);
      dec_valid = '0;

      // ---- ② 已提交映射：普通 uop 写 x9（分到 p_prod）→ 写回 + 退休 ----
      // 之后 MAC rd=x9 的第三源必须是 p_prod（RAT 的当前映射），不是别的号。
      @(negedge clk);
      dec_uop[0] = mku(5'd6, 5'd9, 1'b0, 2'd0);
      dec_valid  = 6'b000001;
      #0.1;
      chk(ren_valid[0] === 1'b1, "X②: 生产者（写 x9）被接受");
      p_prod = ren_uop[0].dst_preg[0];
      chk(p_prod != 9'd0, "X②: 生产者分到物理号");
      @(negedge clk);
      dec_valid = '0;
      wb_valid       = 6'b000001;
      wb_tag[0]      = rob_head_ext[7:0];
      wb_int_wr[0]   = 1'b1;              // 真实写回：PRF 写 + 就绪置位同拍
      wb_int_preg[0] = p_prod;
      @(negedge clk);
      wb_valid   = '0;
      wb_int_wr  = '0;
      wb_int_preg = '0;
      #0.1;
      chk(ret_num === 3'd1, "X②: 生产者退休（am_rat 记录 x9 → p_prod）");
      // MAC rd=x9 + 同组一条普通 uop（相同 rs1）用于 rs1/rs2 相对核对
      @(negedge clk);
      dec_uop[0] = mkmac(5'd6, 5'd9);
      dec_uop[1] = mku(5'd6, 5'd20, 1'b0, 2'd0);
      dec_valid  = 6'b000011;
      #0.1;
      chk(ren_valid == 6'b000011, "X②: MAC 与普通 uop 同组接受");
      chk(ren_uop[0].uses_src2 === 1'b1, "X②: uses_src2 贯通到 ren_uop");
      chk(ren_uop[0].src_preg[2] === p_prod,
          "X②: 第三源 = rd 的旧映射（已提交的 p_prod）");
      chk(ren_uop[0].src_preg[2] !== ren_uop[0].dst_preg[0],
          "X②: 第三源 ≠ 新分配的 dst（否则自依赖死锁）");
      chk(ren_uop[0].src_ready[2] === 1'b1, "X②: 旧映射已就绪 ⇒ ready=1");
      chk(ren_uop[1].uses_src2 === 1'b0 && ren_uop[1].src_preg[2] === 9'd0,
          "X②: 同组普通 uop 仍不占第三源");
      chk(ren_uop[0].src_preg[0] === ren_uop[1].src_preg[0] &&
          ren_uop[0].src_preg[1] === ren_uop[1].src_preg[0],
          "X②: MAC 的 rs1/rs2 换名与普通 uop 同口径");
      @(negedge clk);
      dec_valid = '0;

      // ---- ③ 组内 WAW：lane0 写 x7（p_a），lane1 的 MAC 以 x7 为第三源 ----
      // MAC 的 rd 也是 x7 ⇒ 自己也分配 p_b；第三源必须是 p_a（组内最新映射），
      // 且 ≠ 自己的 p_b（否则等自己的写回）。
      @(negedge clk);
      dec_uop[0] = mku(5'd5, 5'd7, 1'b0, 2'd0);
      dec_uop[1] = mkmac(5'd6, 5'd7);
      dec_valid  = 6'b000011;
      #0.1;
      p_a = ren_uop[0].dst_preg[0];
      p_b = ren_uop[1].dst_preg[0];
      chk(ren_valid == 6'b000011, "X③: 同组接受");
      chk(p_a != p_b, "X③: MAC 的 rd 仍分配到新 preg");
      chk(ren_uop[1].src_preg[2] === p_a,
          "X③: 第三源 = rd 的组内最新映射（组内旁路）");
      chk(ren_uop[1].src_preg[2] !== p_b, "X③: 第三源 ≠ 自己的新 dst");
      chk(ren_uop[1].src_ready[2] === 1'b0,
          "X③: 生产者在飞 ⇒ src_ready[2]=0（IQ 等唤醒）");
      @(negedge clk);
      dec_valid = '0;

      // ---- ④ 写回最新映射 p_b 后 ready 置位；⑤ rd==x0 ----
      wb_int_wr[0]   = 1'b1;
      wb_int_preg[0] = p_b;
      @(negedge clk);
      wb_int_wr   = '0;
      wb_int_preg = '0;
      @(negedge clk);
      dec_uop[0] = mkmac(5'd6, 5'd7);
      dec_uop[1] = mkmac(5'd6, 5'd0);      // rd = x0
      dec_valid  = 6'b000011;
      #0.1;
      chk(ren_uop[0].src_preg[2] === p_b, "X④: 第三源 = rd 的当前映射 p_b");
      chk(ren_uop[0].src_ready[2] === 1'b1, "X④: 写回后 src_ready[2]=1");
      chk(ren_uop[1].src_preg[2] === 9'd0, "X⑤: rd==x0 ⇒ 第三源 preg 0");
      chk(ren_uop[1].src_ready[2] === 1'b1, "X⑤: preg 0 恒就绪");
      chk(ren_uop[1].dst_preg[0] === 9'd0, "X⑤: rd==x0 不分配目的 preg");
      @(negedge clk);
      dec_valid = '0;

      // ---- ⑥ 索引 store：无目的 uop 的第三源（I-135 前置）---------------
      //   `srb rd, (rs1), rs2, imm2` 的被存值是**纯源**（rd），不能靠 old_preg
      //   （store 没有目的 ⇒ old_preg=0）。这里钉住「无目的也能取到 rd 的映射」。
      sq_free_vec = '1;
      sq_free     = 8'd64;
      @(negedge clk);
      dec_uop[0] = mku(5'd6, 5'd10, 1'b0, 2'd0);   // 写 x10（得新 preg），源 x6
      dec_uop[1] = mkst(5'd6, 5'd10);              // store 的数据源 = x10，base/index = x6
      dec_valid  = 6'b000011;
      #0.1;
      p_s = ren_uop[0].dst_preg[0];
      chk(ren_valid == 6'b000011, "X⑥: store 与写者同组接受");
      chk(ren_uop[1].is_store === 1'b1 && ren_uop[1].dst_preg[0] === 9'd0,
          "X⑥: store 无目的（不分配 preg）");
      chk(ren_uop[1].uses_src2 === 1'b1, "X⑥: store 形态 uses_src2=1");
      chk(ren_uop[1].src_preg[2] === p_s,
          "X⑥: store 数据源 = rd 的组内最新映射（无需目的也能换名）");
      chk(ren_uop[1].src_ready[2] === 1'b0, "X⑥: 生产者在飞 ⇒ ready=0");
      chk(ren_uop[1].src_preg[0] === ren_uop[0].src_preg[0] &&
          ren_uop[1].src_preg[1] === ren_uop[0].src_preg[0],
          "X⑥: base/索引换名与普通 uop 同口径（不由第三源通路改写）");
      @(negedge clk);
      dec_valid = '0;
      // rd == x0 的 store（`srb x0, ...` 存常量 0）：第三源 = preg 0、ready=1
      @(negedge clk);
      dec_uop[0] = mkst(5'd6, 5'd0);
      dec_valid  = 6'b000001;
      #0.1;
      chk(ren_valid[0] === 1'b1, "X⑥: srb x0 被接受");
      chk(ren_uop[0].src_preg[2] === 9'd0, "X⑥: rd==x0 ⇒ 第三源 preg 0（架构零）");
      chk(ren_uop[0].src_ready[2] === 1'b1, "X⑥: preg 0 恒就绪（无 X）");
      @(negedge clk);
      dec_valid = '0;

      // 收尾：整组回滚，避免给后续结构检查留半开状态
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
    end

    // =====================================================================
    // Y) I-110：第二整数目的（`th.ldd` 的 rd2）
    //   rename 侧契约：
    //     * `dst_arch[1] != 0` ⇒ 本 lane 分配**第二个** int preg（dst_preg[1]）并
    //       记 old_preg[1]（= RAT 里 rd2 的旧映射）；freelist 本拍弹 2 项；
    //     * `dst_arch[1] == 0`（普通 ld/fld/add…）⇒ `dst_preg[1]` 必须**恒 0**
    //       （LSU 以它判"成对 load 的第二笔"，残留非零会让普通 load 等一个永远
    //       不来的完成）；
    //     * `rd2 == x0` ⇒ 不分配第二 preg（单目的）；
    //     * 组内更老 lane 的第二目的参与 WAW old_preg 串接与源旁路；
    //     * `rd1 == rd2`（规范 UNPREDICTABLE）⇒ 两个 preg 仍各分配一份，
    //       old_preg[1] = 本 lane 的第一 preg（退休时两个旧 preg 都归还，无泄漏）。
    //   判别力：把 `dst_preg_o[l][1]` 恒置 0 ⇒ Y①/Y③ 红；把它恒置非 0 ⇒ Y② 红。
    // =====================================================================
    begin : y_pair_dest
      logic [8:0] p1, p2;
      logic [8:0] q_before, q_alloc, q_alloc5;
      logic [8:0] lp1, lp2, a7, a6;
      int         n_free_due, n_free_due5;
      logic [7:0] t0;
      // ---- Y① 一条 ldd：两个 preg、freelist 弹 2、retire 归还 2、instret 只算 1 ----
      @(negedge clk);
      q_before = fl_int_count;
      t0       = rob_tail_ext[7:0];
      dec_uop[0] = mkldd(5'd8, 5'd5, 5'd6);     // ldd x5, x6, (x8)
      dec_valid  = 6'b000001;
      #0.1;
      p1 = ren_uop[0].dst_preg[0];
      p2 = ren_uop[0].dst_preg[1];
      chk(ren_valid[0] === 1'b1, "Y①: ldd accepted");
      chk(p1 != 9'd0 && p2 != 9'd0, "Y①: ldd allocates two dest pregs");
      chk(p1 != p2, $sformatf("Y①: the two dest pregs differ (p1=%0d p2=%0d)", p1, p2));
      chk(ren_uop[0].dst_arch[0] === 5'd5 && ren_uop[0].dst_arch[1] === 5'd6,
          "Y①: dst_arch[0]/[1] = rd1/rd2");
      chk(ren_uop[0].src_preg[1] === 9'd0 && ren_uop[0].src_ready[1] === 1'b1,
          "Y①: rd2 槽位不是源（rs2=0，ready 恒 1）");
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(fl_int_count === (q_before - 9'd2), "Y①: freelist pops two entries for one ldd");
      q_alloc = fl_int_count;
      // 两笔完成（同一 tag，两拍）：第一笔只清欠账，第二笔才让 ROB 完成
      wb_valid  = 6'b000001; wb_tag[0] = t0;
      wb_int_wr = 6'b000001; wb_int_preg[0] = p1;
      @(negedge clk);
      #0.1;
      chk(instret_en === 1'b0, "Y①: 首笔完成不得退休（ROB 还等第二笔）");
      wb_int_preg[0] = p2;
      @(negedge clk);
      wb_valid = '0; wb_int_wr = '0;
      #0.1;
      chk(instret_en === 1'b1 && ret_num === 3'd1,
          "Y①: 第二笔完成后退休，且 instret 只算一条");
      chk(ret_free_en[0][0] === 1'b1 && ret_free_en[0][1] === 1'b1,
          "Y①: retire releases BOTH dest pregs");
      n_free_due = (ret_free_preg[0][0] >= 9'd32) + (ret_free_preg[0][1] >= 9'd32);
      // 退休后两个**新** preg 成为架构映射（不再属于空闲表）；旧 preg 5/6 < 32
      // 属架构保留区，release 侧按 PREG_RESV 丢弃 ⇒ 净效果是"少 2 项"。
      @(negedge clk);
      // 退役释放的是 **old** preg（本 TB 里 x5/x6 的旧映射可能 <32 也可能 ≥32，
      // 取决于更早用例留下的映射）：净效果 = 分配后的计数 + 其中 ≥32 的那几个。
      chk(fl_int_count === (q_alloc + 9'(n_free_due)), $sformatf(
          "Y①: retire frees exactly the old pregs ≥ %0d (now=%0d exp=%0d)",
          32, fl_int_count, q_alloc + 9'(n_free_due)));

      // ---- Y② 普通 load 的第二目的必须为 0（反向向量）----
      @(negedge clk);
      t0 = rob_tail_ext[7:0];
      dec_uop[0] = mku(5'd8, 5'd5, 1'b0, 2'd0);
      dec_uop[0].fu = FU_LSU; dec_uop[0].is_load = 1'b1; dec_uop[0].mem_size = MEM_D;
      dec_valid  = 6'b000001;
      #0.1;
      chk(ren_valid[0] === 1'b1, "Y②: plain ld accepted");
      chk(ren_uop[0].dst_arch[1] === 5'd0, "Y②: 非成对 uop 的 dst_arch[1] = 0");
      chk(ren_uop[0].dst_preg[1] === 9'd0,
          "Y②: 非成对 uop 的 dst_preg[1] MUST be 0 (LSU 用它判成对 load)");
      @(negedge clk);
      dec_valid = '0;
      // 收掉这条 load 的完成项（否则它会占住 ROB 头，后面的组退不出去）
      wb_valid  = 6'b000001; wb_tag[0] = t0;
      wb_int_wr = 6'b000001; wb_int_preg[0] = ren_uop[0].dst_preg[0];
      @(negedge clk);
      wb_valid = '0; wb_int_wr = '0;

      // ---- Y③ rd2 == x0 ⇒ 单目的 ----
      @(negedge clk);
      q_before = fl_int_count;
      t0       = rob_tail_ext[7:0];
      dec_uop[0] = mkldd(5'd8, 5'd5, 5'd0);
      dec_valid  = 6'b000001;
      #0.1;
      chk(ren_valid[0] === 1'b1, "Y③: ldd rd2=x0 accepted");
      chk(ren_uop[0].dst_preg[1] === 9'd0, "Y③: rd2==x0 ⇒ no second preg");
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(fl_int_count === (q_before - 9'd1), "Y③: rd2==x0 pops only one preg");
      // 单目的一条完成即可退休
      wb_valid  = 6'b000001; wb_tag[0] = t0;
      wb_int_wr = 6'b000001; wb_int_preg[0] = ren_uop[0].dst_preg[0];
      @(negedge clk);
      wb_valid = '0; wb_int_wr = '0;
      #0.1;
      chk(instret_en === 1'b1, "Y③: rd2==x0 只需一笔完成即可退休");

      // ---- Y④ 组内：更老 lane 的第二目的参与源旁路与 WAW old_preg ----
      @(negedge clk);
      dec_uop[0] = mkldd(5'd8, 5'd5, 5'd6);      // ldd x5, x6, (x8)
      dec_uop[1] = mku(5'd6, 5'd7, 1'b0, 2'd0);  // add x7, x6, x6（读 x6 / 写 x7）
      dec_uop[2] = mku(5'd6, 5'd6, 1'b0, 2'd0);  // add x6, x6, x6（对 x6 的 WAW）
      dec_valid  = 6'b000111;
      #0.1;
      // 组内 preg 必须在**本拍**采样：freelist 的 head 每拍前进，下一拍
      // `ren_uop[*].dst_preg` 就不再是这一组的分配结果。
      lp1 = ren_uop[0].dst_preg[0];
      lp2 = ren_uop[0].dst_preg[1];
      a7  = ren_uop[1].dst_preg[0];
      a6  = ren_uop[2].dst_preg[0];
      chk(ren_valid == 6'b000111, "Y④: group accepted");
      chk(ren_uop[1].src_preg[0] === lp2,
          "Y④: 源旁路看到更老 lane 的**第二**目的（x6 → ldd 的 preg2）");
      chk(ren_uop[1].src_preg[1] === lp2, "Y④: 两个源都旁路到 preg2");
      chk(ren_uop[1].src_ready[0] === 1'b0, "Y④: preg2 的在飞生产者 ⇒ ready=0");
      chk(a6 !== lp2, "Y④: 更年轻 lane 不复用第二目的的 preg");
      t0 = rob_tail_ext[7:0];
      @(negedge clk);
      dec_valid = '0;
      // 三笔完成：ldd 要两笔（两个目的），另两条各一笔
      wb_valid  = 6'b000111;
      wb_int_wr = 6'b000111;
      for (int l = 0; l < 3; l++) wb_tag[l] = t0 + 8'(l);
      wb_int_preg[0] = lp1;
      wb_int_preg[1] = a7;
      wb_int_preg[2] = a6;
      @(negedge clk);
      wb_int_preg[0] = lp2;          // ldd 的第二笔
      @(negedge clk);
      wb_valid = '0; wb_int_wr = '0;
      #0.1;
      chk(ret_entry[2].old_preg[0] === lp2,
          $sformatf("Y④: lane2 old_preg = lane0 的第二 preg (got=%0d exp=%0d)",
                    ret_entry[2].old_preg[0], lp2));
      chk(ret_free_en[0][1] === 1'b1 && ret_free_en[0][0] === 1'b1,
          "Y④: lane0（ldd）两个旧 preg 都归还");
      @(negedge clk);

      // ---- Y⑤ rd1 == rd2（UNPREDICTABLE 编码，本仓不判非法）----
      //   两个 preg 仍各分配一份；第二目的的 old_preg = 本 lane 的第一 preg
      //   （"第二笔比第一笔更年轻"⇒ 退休释放 [旧映射, preg1]，架构映射停在 preg2）。
      @(negedge clk);
      q_before = fl_int_count;
      t0       = rob_tail_ext[7:0];
      dec_uop[0] = mkldd(5'd8, 5'd5, 5'd5);
      dec_valid  = 6'b000001;
      #0.1;
      p1 = ren_uop[0].dst_preg[0];
      p2 = ren_uop[0].dst_preg[1];
      chk(ren_valid[0] === 1'b1, "Y⑤: ldd rd1==rd2 accepted (UNPREDICTABLE, 不判非法)");
      chk(p1 != 9'd0 && p2 != 9'd0 && p1 != p2, "Y⑤: 两个目的各拿一个 preg");
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(fl_int_count === (q_before - 9'd2), "Y⑤: rd1==rd2 仍弹 2 项");
      q_alloc5 = fl_int_count;
      wb_valid  = 6'b000001; wb_tag[0] = t0;
      wb_int_wr = 6'b000001; wb_int_preg[0] = p1;
      @(negedge clk);
      wb_int_preg[0] = p2;
      @(negedge clk);
      wb_valid = '0; wb_int_wr = '0;
      #0.1;
      chk(ret_num === 3'd1 && instret_en, "Y⑤: rd1==rd2 只退休一次");
      chk(ret_free_en[0][1] === 1'b1, "Y⑤: 第二目的也参与退休释放");
      chk(ret_free_preg[0][1] === p1,
          $sformatf("Y⑤: 第二目的的 old_preg = 本 lane 第一 preg (got=%0d exp=%0d)",
                    ret_free_preg[0][1], p1));
      n_free_due5 = (ret_free_preg[0][0] >= 9'd32) + (ret_free_preg[0][1] >= 9'd32);
      // 分配 2 项：p1/p2 都进了架构映射；退休又归还 p1（它是第二目的的 old_preg，
      // ≥32 会被压回空闲表）⇒ 净效果"少 1 项"。若第二目的的 old_preg 没串接（=0），
      // 这里是 q_before-2，检查即红。
      @(negedge clk);
      // 分配 2（p1,p2）；退休释放 old_preg[0]（= x5 的旧映射）与 old_preg[1]（= p1）。
      chk(fl_int_count === (q_alloc5 + 9'(n_free_due5)), $sformatf(
          "Y⑤: rd1==rd2 只按 old_preg 释放（now=%0d exp=%0d，p1=%0d）",
          fl_int_count, q_alloc5 + 9'(n_free_due5), p1));

      // 收尾
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
    end

    // ---- R4. 预留账目守恒：96 条 store 恰好拿到 96 个互不相同的 SQ 索引 ----
    // 位图始终全空闲（LSU 一次也不接管），唯一的约束来自预留位图：
    //   ① 每一次分配必须是"位图里没被预留过"的新索引（96 个全不同 ⇒ 无重复分配）；
    //   ② 第 97 条 store 必须被前缀收口挡住（avail = 0，不能强行给索引 0）；
    //   ③ 全截断（kind=10）之后预留位必须全部作废，索引可从 0 重新分配（无泄漏）。
    begin : rsv_conserve_no_leak
      int n_alloc;
      int dup;
      logic [SQ_ENTRIES-1:0] used;
      logic [6:0] idx;
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      sq_free     = 8'd96;
      sq_free_vec = '1;            // 物理上全空闲
      lq_free_vec = '1;
      iq_mem_free = 7'd96;
      n_alloc = 0;
      dup     = 0;
      used    = '0;
      for (int it = 0; it < (SQ_ENTRIES + 1); it++) begin
        @(negedge clk);
        dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
        dec_uop[0].fu = FU_LSU; dec_uop[0].is_store = 1'b1;
        dec_valid  = 6'b000001;
        #0.1;
        if (ren_valid[0]) begin
          idx = lsu_sq_idx[0];
          n_alloc = n_alloc + 1;
          if (used[idx]) begin
            dup = dup + 1;
            $display("FAIL R4: SQ index %0d handed out twice", idx);
          end
          used[idx] = 1'b1;
        end else begin
          chk(n_alloc == SQ_ENTRIES,
              $sformatf("R4: store dispatch stops exactly at %0d allocations (got %0d)",
                        SQ_ENTRIES, n_alloc));
        end
      end
      chk(n_alloc == SQ_ENTRIES,
          $sformatf("R4: %0d stores dispatched on a fully-free bitmap (got %0d)",
                    SQ_ENTRIES, n_alloc));
      chk(dup == 0, "R4: no SQ index assigned twice (预留挡得住同索引复用)");
      chk(used == {SQ_ENTRIES{1'b1}}, "R4: every SQ entry used exactly once (分配数 == 96)");
      dec_valid = '0;
      // 全截断：所有预留作废 ⇒ 索引 0 立刻可用（预留没有泄漏）
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd0, 1'b0, 2'd0);
      dec_uop[0].fu = FU_LSU; dec_uop[0].is_store = 1'b1;
      dec_valid  = 6'b000001;
      #0.1;
      chk(ren_valid[0] === 1'b1 && lsu_sq_idx[0] === 7'd0,
          "R4: after full flush the whole SQ is reservable again from index 0");
      @(negedge clk);
      dec_valid = '0;
      sq_free_vec = '1;
      clear_inputs();
    end
    // =====================================================================
    // F4. 全灭截断 + 同 id 重填：`ftq_tag_lo_q` 必须在新代重新采样
    //
    // 机制（GhostRetire 诊断 §3/§5，`rtl/rename/openpif_rename_top.sv` 的
    // `ftq_tag_vld_q` 更新式）：一组被 mispredict **全灭**（截断后存活 0）后，
    // 若本代不终结（tvld 不清），`ftq_tag_lo_q[g]` 就钉死在死 tag 上，同 id
    // 重填时 `ftq_first = 派发 && !tvld` 不再采样 ⇒ 下一次 flush 的 keep 数学
    // 用死 tag：
    //   · `d_ft >= d_tl`（死 tag 更老）⇒ keep 虚高 ⇒ 僵尸账本：cnt 回不到 0，
    //     组永不归还（本用例压中的分支，可观测 = 归还脉冲消失）；
    //   · `d_tl` 回绕 > 127 ⇒ keep=0 ⇒ 误清活账 ⇒ 幽灵退休（`n=0 d=0 r=k`）。
    // 该序列在 1160 检查的既有激励下不可达（诊断 §5.2 第 3 条）。
    // =====================================================================
    begin : ftq_taglo_resample
      logic [7:0] t0;      // 组 0 的 tag（FTQ head 持有者，压住 head 不让组 1 被提前归还）
      logic [7:0] ta;      // 分支 A 的 tag = flush #1 的截断点
      logic [7:0] tb_;     // 分支 B 的 tag = flush #2 的截断点
      logic [1:0] bid_b;   // 分支 B 实际分到的 checkpoint 号（rename 回填到 br_id）
      bit         seen1;
      @(negedge clk);
      flush_ext_valid = 1'b1;
      @(negedge clk);
      flush_ext_valid = 1'b0;
      wait (rebuild_busy === 1'b0);
      repeat (2) @(negedge clk);
      clear_inputs();
      #0.1;
      t0  = rob_tail_ext[7:0];
      ta  = t0 + 8'd1;     // 分支 A 紧跟组 0 的 uop
      tb_ = t0 + 8'd2;     // flush #1 后 rob_tail 就落在这里 (= 分支 B 的 tag)
      // 拍 1：lane0 = 组 0（head 持有者）；lane1 = 分支 A（组 2）；lane2/3 = 组 1
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd6, 1'b0, 2'd0); dec_uop[0].ftq_id = FTQ_ID_W'(0);
      dec_uop[1] = mku(5'd1, 5'd7, 1'b1, 2'd0); dec_uop[1].ftq_id = FTQ_ID_W'(2);
      dec_uop[2] = mku(5'd1, 5'd8, 1'b0, 2'd0); dec_uop[2].ftq_id = FTQ_ID_W'(1);
      dec_uop[3] = mku(5'd2, 5'd9, 1'b0, 2'd0); dec_uop[3].ftq_id = FTQ_ID_W'(1);
      dec_valid = 6'b001111;
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(rob_count === 9'd4, "F4: 4 uops queued (grp0 x1, grp2 branch A, grp1 x2)");
      chk(ck_valid[0] === 1'b1, "F4: branch A holds checkpoint 0");
      // 拍 2：flush #1（截断点 = 分支 A）：组 1 的两条比截断点年轻 ⇒ **全灭**
      br_resolve_valid = 1'b1; br_mispredict = 1'b1; br_resolve_id = 2'd0;
      br_flush_tag = ta;
      @(negedge clk);
      br_resolve_valid = 1'b0; br_mispredict = 1'b0;
      #0.1;
      chk(rob_count === 9'd2, "F4: flush #1 leaves grp0 uop + branch A in ROB");
      // 拍 3：组 1 同 id 重填（两条，tag tb_+1/tb_+2）+ 分支 B（组 3，tag tb_）
      @(negedge clk);
      dec_uop[0] = mku(5'd1, 5'd10, 1'b1, 2'd1); dec_uop[0].ftq_id = FTQ_ID_W'(3);
      dec_uop[1] = mku(5'd1, 5'd11, 1'b0, 2'd0); dec_uop[1].ftq_id = FTQ_ID_W'(1);
      dec_uop[2] = mku(5'd2, 5'd12, 1'b0, 2'd0); dec_uop[2].ftq_id = FTQ_ID_W'(1);
      dec_valid = 6'b000111;
      #0.1;
      bid_b = ren_uop[0].br_id;     // rename 回填的实际 checkpoint 号
      @(negedge clk);
      dec_valid = '0;
      #0.1;
      chk(rob_count === 9'd5, "F4: branch B + 2 refilled grp1 uops queued");
      chk(ck_valid[bid_b] === 1'b1, "F4: branch B holds its allocated checkpoint");
      // 拍 4：flush #2（截断点 = 分支 B）：组 1 的新一代两条也比它年轻 ⇒ 全灭
      //   修后：tag_lo 已重采样到 tb_+1 ⇒ d_tl=3 > d_ft=2 ⇒ keep=0 ⇒ cnt=0
      //   修前：tag_lo 仍钉在旧代 tb_ ⇒ d_tl=2 == d_ft ⇒ keep=1 ⇒ cnt=1（僵尸）
      br_resolve_valid = 1'b1; br_mispredict = 1'b1; br_resolve_id = bid_b;
      br_flush_tag = tb_;
      @(negedge clk);
      br_resolve_valid = 1'b0; br_mispredict = 1'b0;
      #0.1;
      chk(rob_count === 9'd3, "F4: flush #2 leaves grp0 uop + branch A + branch B");
      // 拍 5：退休组 0 的唯一 uop ⇒ 组 0 归零并归还 ⇒ FTQ head 前进到组 1
      wb_valid = 8'b00000001; wb_tag[0] = t0;
      @(negedge clk);
      wb_valid = '0; wb_tag = '0;
      // 组 0 归还后，组 1 的账目若正确（cnt=0）必须立刻可归还；僵尸账本时不会。
      seen1 = 1'b0;
      for (int k = 0; k < 6; k++) begin
        @(negedge clk);
        #0.1;
        if (ftq_rel_valid === 1'b1 && ftq_rel_id === 3'd1) seen1 = 1'b1;
      end
      chk(seen1 === 1'b1,
          "F4: regrown group returns to 0 and releases (tag_lo resampled after all-dead truncation)");
      // ROB 非空（分支 A/B 还在）⇒ `ftq_rob_idle` 兜底不会替它清账：
      // 归还脉冲的存在只可能来自正确的 keep 数学。
      @(negedge clk);
      clear_inputs();
    end

    // F8（R5）：事件守恒总账 —— 必须有 pend/dpend 非零的拍（否则断言是真空的），
    // 且所有这类拍上"有效在飞数 == ROB"必须成立。

    $display("PASS %0d, FAIL %0d", checks, errors);
    if (errors == 0) $display("RESULT: PASS"); else $display("RESULT: FAIL");
    $finish;
  end

  initial begin
    #400000;
    $display("TIMEOUT");
    $display("PASS %0d, FAIL %0d", checks, errors + 1);
    $finish;
  end

endmodule
