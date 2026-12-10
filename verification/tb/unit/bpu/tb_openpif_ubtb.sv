// tb_openpif_ubtb.sv — uBTB 单元 TB：同拍命中（零气泡）、标签失配、使能、双槽写、无效化
`timescale 1ns/1ps
module tb_openpif_ubtb;
  import openpif_params_pkg::*;
  import openpif_bpu_pkg::*;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic                            i_l0btb_en;
  logic [BPU_FETCH_BLOCKS-1:0]     i_f1_valid;
  logic [BPU_FETCH_BLOCKS-1:0][BPU_UBTB_IDX_W-1:0]  i_rd_idx;
  logic [BPU_FETCH_BLOCKS-1:0][BPU_UBTB_TAG_W-1:0] i_rd_tag;
  logic [1:0]                                      i_rd_base;   // I-178
  logic [BPU_FETCH_BLOCKS-1:0]     o_hit;
  logic [BPU_FETCH_BLOCKS-1:0][VA_W-2:0] o_target;
  logic [BPU_FETCH_BLOCKS-1:0][1:0] o_btype, o_ctr;
  logic [BPU_FETCH_BLOCKS-1:0][2:0] o_off;
  logic [BPU_FETCH_BLOCKS-1:0]      o_rvc;
  logic [1:0]                      i_wr_valid;
  logic [1:0][VA_W-1:0]            i_wr_pc;
  logic [1:0][VA_W-2:0]            i_wr_target;
  logic [1:0][1:0]                 i_wr_btype;
  logic [1:0][2:0]                 i_wr_off;
  logic [1:0]                      i_wr_rvc;
  logic [BPU_FETCH_BLOCKS-1:0]      i_del_valid;
  logic [BPU_FETCH_BLOCKS-1:0]      i_del_soft;
  logic [BPU_FETCH_BLOCKS-1:0][VA_W-1:0] i_del_pc;
  logic [BPU_FETCH_BLOCKS-1:0][2:0] i_del_off;   // S3：删除精确到槽（F1 预测的 off）
  logic [1:0]                      i_dir_valid;  // S3：已解析条件分支（含 not-taken）
  logic [1:0]                      i_dir_taken;
  // S3：条目格式 v2 观察口
  logic [BPU_FETCH_BLOCKS-1:0][BPU_UBTB_SLOTS-1:0]     o_slot_hit, o_slot_taken;
  logic [BPU_FETCH_BLOCKS-1:0][BPU_UBTB_SLOTS-1:0][2:0] o_slot_off;
  logic [BPU_FETCH_BLOCKS-1:0][BPU_UBTB_SLOTS-1:0][1:0] o_slot_dir;
  logic                            i_inval, o_busy;

  openpif_ubtb dut (
      .clk_i (clk), .rst_n (rst_n), .i_l0btb_en (i_l0btb_en),
      .i_f1_valid (i_f1_valid), .i_rd_idx (i_rd_idx), .i_rd_tag (i_rd_tag),
      .i_rd_base  (i_rd_base),
      .o_hit (o_hit), .o_target (o_target), .o_btype (o_btype),
      .o_ctr (o_ctr), .o_off (o_off), .o_rvc (o_rvc),
      .i_wr_valid (i_wr_valid), .i_wr_pc (i_wr_pc),
      .i_wr_target (i_wr_target), .i_wr_btype (i_wr_btype), .i_wr_off (i_wr_off),
      .i_wr_rvc (i_wr_rvc),
      .i_dir_valid (i_dir_valid), .i_dir_taken (i_dir_taken),
      .i_del_valid (i_del_valid), .i_del_pc (i_del_pc), .i_del_off (i_del_off),
      .i_del_soft (i_del_soft),
      .i_inval (i_inval), .o_busy (o_busy),
      .o_slot_hit (o_slot_hit), .o_slot_taken (o_slot_taken),
      .o_slot_off (o_slot_off), .o_slot_dir (o_slot_dir)
  );

  localparam logic [VA_W-1:0] PCA = 39'h0000_0000_1240;   // bank0, idx 0x49
  localparam logic [VA_W-1:0] PCB = 39'h0000_0000_1650;   // bank1, idx 0x59
  localparam logic [VA_W-1:0] TA  = 39'h0000_0000_0004;
  localparam logic [VA_W-1:0] TB  = 39'h0000_0000_0008;
  // O-02 用例：PCC/PCE 同 bank0（idx 0x31/0x32），PCD 在 bank2（idx 0x31）
  localparam logic [VA_W-1:0] PCC = 39'h0000_0000_0C40;
  localparam logic [VA_W-1:0] PCE = 39'h0000_0000_0C80;
  localparam logic [VA_W-1:0] PCD = 39'h0000_0000_0C60;
  localparam logic [VA_W-1:0] PCF = 39'h0000_0000_0D00;   // bank0，另一 idx
  localparam logic [VA_W-1:0] TF  = 39'h0000_0000_0F00;
  localparam logic [VA_W-1:0] TC  = 39'h0000_0000_2000;
  localparam logic [VA_W-1:0] TE  = 39'h0000_0000_3000;
  localparam logic [VA_W-1:0] TD  = 39'h0000_0000_4000;
  // S3：同块 2 槽用例的块地址（bank0；组索引由 pkg 常量派生，避免写死位宽）
  localparam logic [VA_W-1:0] PCG = 39'h0000_0000_1440;

  task automatic write_one(input int slot, input logic [VA_W-1:0] pc,
                           input logic [VA_W-1:0] tgt,
                           input logic [1:0] bt, input logic [2:0] off);
    @(negedge clk);
    i_wr_valid[slot] = 1'b1;
    i_wr_pc[slot]    = pc;
    i_wr_target[slot] = tgt[VA_W-1:1];
    i_wr_btype[slot] = bt;
    i_wr_off[slot]   = off;
  endtask

  task automatic read_blk(input int b, input logic [VA_W-1:0] pc);
    i_f1_valid = '0;
    i_f1_valid[b] = 1'b1;
    i_rd_idx[b] = pc[BPU_UBTB_TAG_LSB-1:BPU_UBTB_IDX_LSB];
    i_rd_tag[b] = pc[VA_W-1:BPU_UBTB_TAG_LSB];
    #0.2;
  endtask

  initial begin
    i_l0btb_en = 1'b1;
    i_f1_valid = '0;
    i_rd_idx = '0;
    i_rd_tag = '0;
    i_rd_base = 2'd0;
    i_wr_valid = '0;
    i_wr_pc = '0;
    i_wr_target = '0;
    i_wr_btype = '0;
    i_wr_off = '0;
    i_wr_rvc = '0;
    i_del_valid = '0;
    i_del_pc = '0;
    i_del_off = '0;
    i_del_soft = '0;
    i_dir_valid = '0;
    i_dir_taken = '0;
    i_inval = 1'b0;

    repeat (2) @(posedge clk);
    rst_n = 1'b1;

    // --- W1：写 A 到 block0 的 bank ---------------------------------------
    write_one(0, PCA, TA, 2'd0, 3'd2);
    @(negedge clk);
    i_wr_valid = '0;
    @(negedge clk);

    // --- R1：同拍命中（零气泡，不等时钟）----------------------------------
    read_blk(0, PCA);
    chk(o_hit[0] == 1'b1, "R1 zero-bubble hit in same cycle");
    chk(o_target[0] == TA[VA_W-1:1], "R1 target");
    chk(o_off[0] == 3'd2, "R1 off");
    // ctr[1] 恒 1，ctr[0] 存 RVC（见 o_rvc 端口说明）
    chk(o_ctr[0][1] == 1'b1, "R1 ctr high bit saturated");
    chk(o_rvc[0] == 1'b0, "R1 rvc default 0");

    // --- R2：换 pc 同拍重查另一项（证明无额外寄存级）-----------------------
    read_blk(0, PCB);
    chk(o_hit[0] == 1'b0, "R2 different block misses");

    // --- R3：标签失配（同 bank/idx、不同 tag）------------------------------
    read_blk(0, PCA ^ 39'h0000_0000_8000);
    chk(o_hit[0] == 1'b0, "R3 tag mismatch");

    // --- W8：同 off 重写必须落回**同一槽**（I-8 断言自检用例）-------------
    //   真实场景：同一分支再次训练（PCA/off=2 已在 W1 写入）。`run_mutation.sh i8dup`
    //   把 fn_pick 的"同 off → 同一槽"变异成"另一槽" ⇒ 本用例的同 off 重写会造出
    //   **真重复**，posedge 采样的 I-8 断言必须报 ⇒ 证明改采样口径后仍能抓真重复。
    write_one(0, PCA, TA, 2'd0, 3'd2);
    @(negedge clk);
    i_wr_valid = '0;
    @(negedge clk);
    read_blk(0, PCA);
    chk(o_hit[0] == 1'b1, "W8 same-off rewrite keeps hit");
    chk(o_off[0] == 3'd2, "W8 same-off rewrite keeps off");

    // --- I178：读侧按 blk_pc[5:4] 选 bank（组基址相位 r≠0）-----------------
    //   旧实现"端口 b 读 bank b"，与写侧 bank=pc[5:4] 只在 r=0 时一致；r≠0 时
    //   会命中同 64 B 行邻块项。本用例：r=1、块的 pc[5:4]=2 ⇒ 它应出现在
    //   端口 b=(2-1)&3=1 上（读 bank 2）。
    begin
      localparam logic [VA_W-1:0] PIB = 39'h0000_0000_1A60;   // pc[5:4]=0b10=2
      localparam logic [VA_W-1:0] TIB = 39'h0000_0000_7000;
      i_rd_base = 2'd1;
      write_one(0, PIB, TIB, 2'd1, 3'd3);
      @(negedge clk);
      i_wr_valid = '0;
      @(negedge clk);
      read_blk(1, PIB);
      chk(o_hit[1] == 1'b1, "I178: port1 (pc[5:4]=2, base=1) hits bank2");
      chk(o_off[1] == 3'd3, "I178: off preserved");
      chk(o_target[1] == TIB[VA_W-1:1], "I178: target preserved");
      // 反证：同一 pc 从端口 0 读（它对应 bank (1+0)&3=1）必须 miss
      read_blk(0, PIB);
      chk(o_hit[0] == 1'b0, "I178: same pc on wrong port misses");
      i_rd_base = 2'd0;
    end

    // --- R4：双槽写两个 bank（A→bank0，B→bank1）并同时读 -------------------
    write_one(0, PCA, TA, 2'd1, 3'd1);
    write_one(1, PCB, TB, 2'd2, 3'd3);
    @(negedge clk);
    i_wr_valid = '0;
    @(negedge clk);
    i_f1_valid = '0;
    i_f1_valid[0] = 1'b1; i_f1_valid[1] = 1'b1;
    i_rd_idx[0] = PCA[BPU_UBTB_TAG_LSB-1:BPU_UBTB_IDX_LSB]; i_rd_tag[0] = PCA[VA_W-1:BPU_UBTB_TAG_LSB];
    i_rd_idx[1] = PCB[BPU_UBTB_TAG_LSB-1:BPU_UBTB_IDX_LSB]; i_rd_tag[1] = PCB[VA_W-1:BPU_UBTB_TAG_LSB];
    #0.2;
    chk(o_hit[0] && o_hit[1], "R4 two banks hit simultaneously");
    chk(o_btype[0] == 2'd1 && o_btype[1] == 2'd2, "R4 btype per bank");

    // --- R5：使能关闭 ⇒ 全部不命中 ----------------------------------------
    i_l0btb_en = 1'b0;
    #0.2;
    chk(o_hit[0] == 1'b0 && o_hit[1] == 1'b0, "R5 disabled -> no hit");
    i_l0btb_en = 1'b1;

    // --- R6：无效化扫掠 DEPTH 拍后清空（深度参数化，I-178）----------------
    @(negedge clk);
    i_inval = 1'b1;
    @(negedge clk);
    i_inval = 1'b0;
    chk(o_busy == 1'b1, "R6 inval busy");
    repeat (BPU_UBTB_DEPTH + 8) @(posedge clk);
    chk(o_busy == 1'b0, "R6 inval done");
    #0.2;
    chk(o_hit[0] == 1'b0 && o_hit[1] == 1'b0, "R6 invalidated entries miss");

    // =======================================================================
    // O-02：写旁路（I-5）与逐项删除（I-6）
    //   表此时已清空。PCC/PCE 同 bank0 不同 idx（证明删除是逐项而非整 bank/扫掠），
    //   PCD 在 bank2（证明删一项不影响其它 bank）。
    // =======================================================================

    // --- W2：同拍写→读（写旁路）：新项必须当拍可见，且目标取自写数据 ---------
    @(negedge clk);
    i_f1_valid    = '0;
    i_wr_valid    = '0;
    i_wr_valid[0] = 1'b1;
    i_wr_pc[0]     = PCC;
    i_wr_target[0] = TC[VA_W-1:1];
    i_wr_btype[0]  = 2'd0;
    i_wr_off[0]    = 3'd1;
    i_wr_rvc[0]    = 1'b1;
    i_f1_valid[0]  = 1'b1;
    i_rd_idx[0]    = PCC[BPU_UBTB_TAG_LSB-1:BPU_UBTB_IDX_LSB];
    i_rd_tag[0]    = PCC[VA_W-1:BPU_UBTB_TAG_LSB];
    #0.2;
    chk(o_hit[0] == 1'b1, "W2 same-cycle write->read bypass hit");
    chk(o_target[0] == TC[VA_W-1:1], "W2 bypass target = newly written target");
    chk(o_off[0] == 3'd1, "W2 bypass off = newly written off");
    chk(o_rvc[0] == 1'b1, "W2 bypass rvc = newly written rvc");
    // 同拍写另一个 bank（PCD→bank2），读 bank0：不得被旁路串扰
    i_wr_valid[1] = 1'b1;
    i_wr_pc[1]    = PCD;
    i_wr_target[1] = TD[VA_W-1:1];
    i_wr_btype[1] = 2'd1;
    i_wr_off[1]   = 3'd2;
    i_wr_rvc[1]   = 1'b0;
    #0.2;
    chk(o_hit[0] == 1'b1 && o_target[0] == TC[VA_W-1:1],
        "W2 write to bank2 does not disturb bank0 bypass");
    @(posedge clk);                       // PCC / PCD 落项
    @(negedge clk);
    i_wr_valid = '0;
    #0.2;
    chk(o_hit[0] == 1'b1 && o_target[0] == TC[VA_W-1:1],
        "W2 entry persists after the write commits");

    // --- W3：落项后换 pc 同拍重查（无额外寄存级）---------------------------
    i_rd_idx[0] = PCD[BPU_UBTB_TAG_LSB-1:BPU_UBTB_IDX_LSB];
    i_rd_tag[0] = PCD[VA_W-1:BPU_UBTB_TAG_LSB];
    i_f1_valid[0] = 1'b0;
    i_f1_valid[2] = 1'b1;
    i_rd_idx[2] = PCD[BPU_UBTB_TAG_LSB-1:BPU_UBTB_IDX_LSB];
    i_rd_tag[2] = PCD[VA_W-1:BPU_UBTB_TAG_LSB];
    #0.2;
    chk(o_hit[2] == 1'b1 && o_target[2] == TD[VA_W-1:1], "W3 bank2 entry hit");

    // --- D1：软失效（I-65B）-------------------------------------------------
    //   一次不一致只把信任度 2'b11 饱和减到 2'b10 ⇒ **仍命中**（这正是软失效的
    //   意义：硬删会让"删项→F1 miss→E1 解→再训练"每轮多吃 ~10 拍，且一次 F3
    //   误判就永久丢项）。
    @(negedge clk);
    i_del_valid    = '0;
    i_del_valid[0] = 1'b1;
    i_del_soft[0]  = 1'b1;
    i_del_pc[0]    = PCC;
    i_del_off[0]   = 3'd1;               // S3：删除精确到槽（= F1 预测的 off）
    i_f1_valid     = '0;
    i_f1_valid[0]  = 1'b1;
    i_rd_idx[0]    = PCC[BPU_UBTB_TAG_LSB-1:BPU_UBTB_IDX_LSB];
    i_rd_tag[0]    = PCC[VA_W-1:BPU_UBTB_TAG_LSB];
    #0.2;
    chk(o_hit[0] == 1'b1, "D1 one disagreement keeps the entry (conf 11->10)");
    @(posedge clk);                       // 软失效落项
    @(negedge clk);
    i_del_valid = '0;
    #0.2;
    chk(o_hit[0] == 1'b1, "D1 entry still hits at conf=10");
    // 删除 bank0 的项不得影响 bank2（PCD 在 W2 落项，此刻应仍命中）
    i_f1_valid    = '0;
    i_f1_valid[2] = 1'b1;
    i_rd_idx[2]   = PCD[BPU_UBTB_TAG_LSB-1:BPU_UBTB_IDX_LSB];
    i_rd_tag[2]   = PCD[VA_W-1:BPU_UBTB_TAG_LSB];
    #0.2;
    chk(o_hit[2] == 1'b1 && o_target[2] == TD[VA_W-1:1],
        "D1 delete of bank0 leaves bank2 entry intact");
    i_f1_valid = '0;

    // --- D2：同 bank 两项（不同 idx），删一项、另一项保留 -------------------
    // 先写 PCE（bank0，idx 0x32）
    @(negedge clk);
    i_wr_valid    = '0;
    i_wr_valid[0] = 1'b1;
    i_wr_pc[0]     = PCE;
    i_wr_target[0] = TE[VA_W-1:1];
    i_wr_btype[0]  = 2'd0;
    i_wr_off[0]    = 3'd3;
    i_wr_rvc[0]    = 1'b0;
    i_f1_valid    = '0;
    @(posedge clk);
    @(negedge clk);
    i_wr_valid = '0;
    #0.2;
    i_f1_valid    = '0;
    i_f1_valid[0] = 1'b1;
    i_rd_idx[0]   = PCE[BPU_UBTB_TAG_LSB-1:BPU_UBTB_IDX_LSB];
    i_rd_tag[0]   = PCE[VA_W-1:BPU_UBTB_TAG_LSB];
    #0.2;
    chk(o_hit[0] == 1'b1 && o_target[0] == TE[VA_W-1:1], "D2 PCE allocated");

    // 重写 PCC（上一步被删）后同时删 PCC，检查 PCE 仍命中（同 bank 逐项）
    @(negedge clk);
    i_wr_valid    = '0;
    i_wr_valid[0] = 1'b1;
    i_wr_pc[0]     = PCC;
    i_wr_target[0] = TC[VA_W-1:1];
    i_wr_btype[0]  = 2'd0;
    i_wr_off[0]    = 3'd1;
    i_wr_rvc[0]    = 1'b0;
    @(posedge clk);
    @(negedge clk);
    i_wr_valid    = '0;
    i_del_valid   = '0;
    i_del_valid[0] = 1'b1;
    i_del_soft[0]  = 1'b1;
    i_del_pc[0]    = PCC;
    i_del_off[0]   = 3'd1;
    @(posedge clk);
    @(negedge clk);
    i_del_valid = '0;
    i_f1_valid  = '0;
    i_f1_valid[0] = 1'b1;
    i_rd_idx[0] = PCC[BPU_UBTB_TAG_LSB-1:BPU_UBTB_IDX_LSB];
    i_rd_tag[0] = PCC[VA_W-1:BPU_UBTB_TAG_LSB];
    #0.2;
    // I-65B + 软失效滞回（本次改动）：不一致事件要**累计 2 次**才扣 1 档 conf
    //   （每项 1 bit "上次也 override" 记忆）。因此 11→10→01→00 需要 6 次不一致：
    //   事件 1 只置记忆位；2 扣档；3 置位；4 扣档；5 置位；6 扣档 → 00 软失效。
    //   滞后一拍只看 conf 仍为 11 ⇒ 仍命中。
    chk(o_hit[0] == 1'b1, "D2 PCC still hits after 1 disagreement (hysteresis)");
    $display("DBG D2a: hit=%0d off=%0d slot_hit=%b slot_taken=%b", o_hit[0], o_off[0], o_slot_hit[0], o_slot_taken[0]);
    for (int k = 0; k < 5; k++) begin
      @(negedge clk);
      i_del_valid    = '0;
      i_del_valid[0] = 1'b1;
      i_del_soft[0]  = 1'b1;
      i_del_pc[0]    = PCC;
      i_del_off[0]   = 3'd1;
      @(posedge clk);
      @(negedge clk);
      i_del_valid = '0;
    end
    chk(o_hit[0] == 1'b0, "D2 after 6 disagreements the entry is soft-invalid (hit=0)");
    // 训练写把它原地复活（不需要重新分配；表体项一直保留）
    @(negedge clk);
    i_wr_valid    = '0;
    i_wr_valid[0] = 1'b1;
    i_wr_pc[0]     = PCC;
    i_wr_target[0] = TC[VA_W-1:1];
    i_wr_btype[0]  = 2'd0;
    i_wr_off[0]    = 3'd1;
    i_wr_rvc[0]    = 1'b0;
    @(posedge clk);
    @(negedge clk);
    i_wr_valid = '0;
    chk(o_hit[0] == 1'b1 && o_target[0] == TC[VA_W-1:1],
        "D2 training write re-arms the soft-invalid entry");
    i_rd_idx[0] = PCE[BPU_UBTB_TAG_LSB-1:BPU_UBTB_IDX_LSB];
    i_rd_tag[0] = PCE[VA_W-1:BPU_UBTB_TAG_LSB];
    #0.2;
    chk(o_hit[0] == 1'b1 && o_target[0] == TE[VA_W-1:1],
        "D2 same-bank other entry intact after delete");

    // --- D3：删除请求的 bank 选择（i_del_valid[1] 携带 bank0 的 pc 被忽略）--
    @(negedge clk);
    i_del_valid    = '0;
    i_del_valid[1] = 1'b1;
    i_del_pc[1]    = PCE;
    @(posedge clk);
    @(negedge clk);
    i_del_valid = '0;
    #0.2;
    chk(o_hit[0] == 1'b1 && o_target[0] == TE[VA_W-1:1],
        "D3 mismatched delete bank selector is ignored");

    // --- D4：硬失效档（i_del_soft=0）仍是一次即失效 -------------------------
    //   非条件分支（JAL/JALR/RET）走硬失效：整项清零，下一次训练写重建。
    @(negedge clk);
    i_wr_valid    = '0;
    i_wr_valid[0] = 1'b1;
    i_wr_pc[0]     = PCF;
    i_wr_target[0] = TF[VA_W-1:1];
    i_wr_btype[0]  = 2'd2;              // JAL
    i_wr_off[0]    = 3'd2;
    i_wr_rvc[0]    = 1'b0;
    @(posedge clk);
    @(negedge clk);
    i_wr_valid = '0;
    i_f1_valid    = '0;
    i_f1_valid[0] = 1'b1;
    i_rd_idx[0]   = PCF[BPU_UBTB_TAG_LSB-1:BPU_UBTB_IDX_LSB];
    i_rd_tag[0]   = PCF[VA_W-1:BPU_UBTB_TAG_LSB];
    #0.2;
    chk(o_hit[0] == 1'b1, "D4 JAL entry allocated");
    @(negedge clk);
    i_del_valid    = '0;
    i_del_valid[0] = 1'b1;
    i_del_soft[0]  = 1'b0;              // 硬失效
    i_del_pc[0]    = PCF;
    i_del_off[0]   = 3'd2;
    @(posedge clk);
    @(negedge clk);
    i_del_valid = '0;
    i_del_soft  = '0;
    i_f1_valid  = '0;
    i_f1_valid[0] = 1'b1;
    #0.2;
    chk(o_hit[0] == 1'b0, "D4 hard path invalidates the entry in one shot");
    $display("DBG D4: hit=%0d off=%0d slot_hit=%b", o_hit[0], o_off[0], o_slot_hit[0]);
    i_f1_valid = '0;

    // =======================================================================
    // S3（每块 2 槽 + 每槽方向计数）
    //   同一 16 B 块写入两条 taken（off=1 / off=5）：第二次写**不得覆盖**第一次；
    //   F1 默认选 off 较小者（程序序更早）；把 off=1 的方向计数扣到 0 后必须改选
    //   后面那条 —— 这正是旧结构（1 槽 / 命中即 taken）拿不到预测的场景。
    // =======================================================================
    // --- S1：同块两条 taken 各占一槽 ---------------------------------------
    @(negedge clk);
    i_f1_valid    = '0;
    i_wr_valid    = '0;
    i_wr_valid[0] = 1'b1;
    i_wr_pc[0]    = PCG;
    i_wr_target[0]= TC[VA_W-1:1];
    i_wr_btype[0] = 2'd0;
    i_wr_off[0]   = 3'd1;
    @(posedge clk);
    @(negedge clk);
    i_wr_off[0]   = 3'd5;
    i_wr_target[0]= TE[VA_W-1:1];
    @(posedge clk);
    @(negedge clk);
    i_wr_valid = '0;
    #0.2;
    read_blk(0, PCG);
    chk(o_hit[0] == 1'b1 && o_off[0] == 3'd1 && o_target[0] == TC[VA_W-1:1],
        "S1 both slots kept; F1 picks the earlier off");
    $display("DBG S1: hit=%0d off=%0d slot_hit=%b slot_taken=%b slot_off=%b/%b", o_hit[0], o_off[0], o_slot_hit[0], o_slot_taken[0], o_slot_off[0][0], o_slot_off[0][1]);
    chk(o_ctr[0] == 2'd2, "S1 freshly allocated slot dir = 2 (weakly taken)");
    // 观察口（条目格式 v2）：两槽都命中、都判 taken，off 分别 1 / 5
    chk(o_slot_hit[0] == 2'b11, "S1 slot view: both slots hit");
    chk(o_slot_taken[0] == 2'b11, "S1 slot view: both slots dir>=2");
    chk(o_slot_off[0][0] == 3'd1 && o_slot_off[0][1] == 3'd5, "S1 slot view: off per slot");

    // --- S2：把 off=1 的方向计数扣到 0 ⇒ 改选后面那条 ----------------------
    i_f1_valid = '0;
    for (int k = 0; k < 2; k++) begin
      @(negedge clk);
      i_dir_valid[0] = 1'b1;
      i_dir_taken[0] = 1'b0;
      i_wr_off[0]    = 3'd1;
      i_wr_pc[0]     = PCG;
      @(posedge clk);
      @(negedge clk);
      i_dir_valid = '0;
    end
    read_blk(0, PCG);
    chk(o_hit[0] == 1'b1 && o_off[0] == 3'd5 && o_target[0] == TE[VA_W-1:1],
        "S2 earlier slot dir<2 -> F1 predicts the later branch");
    chk(o_slot_taken[0] == 2'b10, "S2 slot view: earlier slot dropped out of taken");

    // --- S3：第三条 taken（off=3）替换 off 较大的槽 ------------------------
    @(negedge clk);
    i_f1_valid    = '0;
    i_wr_valid    = '0;
    i_wr_valid[0] = 1'b1;
    i_wr_pc[0]    = PCG;
    i_wr_target[0]= TD[VA_W-1:1];
    i_wr_btype[0] = 2'd0;
    i_wr_off[0]   = 3'd3;
    @(posedge clk);
    @(negedge clk);
    i_wr_valid = '0;
    #0.2;
    read_blk(0, PCG);
    chk(o_hit[0] == 1'b1 && o_off[0] == 3'd3,
        "S3 third off replaces the larger-off slot (keeps the earlier one)");

    // --- S4：off=1 原地复活（槽一直保留，重新训练把 dir 拉回 2）------------
    for (int k = 0; k < 2; k++) begin
      @(negedge clk);
      i_wr_valid    = '0;
      i_wr_valid[0] = 1'b1;
      i_wr_pc[0]    = PCG;
      i_wr_target[0]= TC[VA_W-1:1];
      i_wr_btype[0] = 2'd0;
      i_wr_off[0]   = 3'd1;
      @(posedge clk);
      @(negedge clk);
      i_wr_valid = '0;
    end
    read_blk(0, PCG);
    chk(o_hit[0] == 1'b1 && o_off[0] == 3'd1 && o_target[0] == TC[VA_W-1:1],
        "S4 earlier slot re-armed by training write (no reallocation)");
    i_f1_valid = '0;

    $display("TB ubtb: checks=%0d errors=%0d", checks, errors);
    if (errors == 0) $display("PASS tb_openpif_ubtb");
    else             $display("FAILED tb_openpif_ubtb");
    $finish;
  end

endmodule
