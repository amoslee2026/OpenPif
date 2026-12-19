// openpif_rob_decl.svh — ROB 分段声明：localparam、8-bank SRAM 阵列绑定（u_rob）、
//   head/tail/count/tail_plus 指针声明与 disp_cnt/count 计数组合块、
//   commit_n/epc_lane 前置声明。被 openpif_rob.sv `include`（模块体顶部，先于使用处）。

  localparam int EW   = 9;   // 2*256 == 512
  localparam int WB_N = WB_N_P;   // 完成 lane 数（wb_arb 8 条 + 可选 VU lane）
  localparam int CSR_N = 8;  // CSR 写数据全相联表项数

  // ---- 阵列（8 bank 的 bank 端口）----------------------------------------
  logic [7:0][1:0]        ram_rd_en;
  logic [7:0][1:0][4:0]   ram_rd_addr;
  logic [7:0][1:0][233:0] ram_rd_data;
  logic [7:0][1:0]        ram_wr_en;
  logic [7:0][1:0][4:0]   ram_wr_addr;
  logic [7:0][1:0][233:0] ram_wr_data;

  openpif_sram_rob u_rob (
      .clk_i (clk_i),
      .rd_en_i (ram_rd_en), .rd_addr_i (ram_rd_addr), .rd_data_o (ram_rd_data),
      .bit_flip_i ('0),
      .wr_en_i (ram_wr_en), .wr_addr_i (ram_wr_addr), .wr_data_i (ram_wr_data)
  );

  // ---- 指针 / 计数 --------------------------------------------------------
  logic [EW-1:0] head_q, tail_q;
  // `tail_plus_q[l] ≡ tail_q + 8'(l)`（整数意义下取 8 位回卷）：dispatch 的
  //   `rob_tag = tail + lane` 与 `tag_block_i[tail + lane]` 都改成读这份寄存器。
  //   下一拍值在**本拍**算好：`tail_plus_d[l] = tail_next + l`，而
  //   `tail_q(T+1) = tail_next(T)` ⇒ 恒等（含 flush 回退，因为 tail_next 已经
  //   吸收了 flush_tail）。
  logic [CORE_WIDTH-1:0][7:0] tail_plus_q, tail_plus_d;
  logic [8:0]    count;
  // `count` 寄存器化（**零拍**重编码，行为逐位不变）：
  //   旧写法 `count = tail_q − head_q` 是两条寄存器的 9 位减法，它的每一个消费者
  //   （`win_hit`、`in_win`、`rob_free_o`→派发前缀仲裁→`ck_alloc_int_num`→
  //   `rat.int_head_snap`→`ck_int_head_q`）都被迫串上这 5 级。r6i/rnstruct-D 的
  //   最差径正是 `head_q/tail_q → … → rat/ck_int_head_q`。
  //   新增 `count_q` = 上一拍算出的 `tail_next − head_next`，**与当拍 `tail_q−head_q`
  //   恒等**（head/tail 在同一沿更新），消费者改读寄存器 ⇒ 减法只剩在生产侧一次。
  logic [8:0]    count_q, count_next;
  logic [3:0]    disp_cnt;

  always_comb begin
    automatic logic [CORE_WIDTH-1:0][3:0] ps;
    for (int l = 0; l < CORE_WIDTH; l++) ps[l] = 4'(disp_valid_i[l]);
    for (int st = 1; st < CORE_WIDTH; st <<= 1) begin
      automatic logic [CORE_WIDTH-1:0][3:0] pv;
      pv = ps;
      for (int l = 0; l < CORE_WIDTH; l++)
        if (l >= st) ps[l] = pv[l] + pv[l-st];
    end
    disp_cnt = ps[CORE_WIDTH-1];
    count    = count_q;
  end
