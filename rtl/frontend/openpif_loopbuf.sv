// openpif_loopbuf.sv — 循环缓冲（128 uop / 512 B 体，8 uop/拍读出）
//
// 职责
//   在 D1 影子填充分支闭合的小循环体，命中时按 8 uop/拍供数，使 F1..F3 关闭
//   L1I data / ITLB / BTB·TAGE 访问（frontend.md §6）。
//   条目存 {pc, inst, len, 后继 PC, is_branch}；另存体首 PC 与体长。
//
// 时钟 / 复位
//   单时钟 `clk_i`；`rst_n_i` 异步置位、同步释放。复位后 `armed=0`。
//   条目体不复位，由 `entry_valid_q` + `armed_q` 保证首拍行为有定义。
//
// 关键不变量
//   - 读口固定 8 uop/拍；读指针只在 `hit_o && rd_advance_i` 时前进。
//   - `hit_o` = 已 arm && LPE 打开 && 未失效 && `fetch_pc_i` == 读指针项 PC。
//   - 重定向目标 == 体首 → 读指针归零继续命中；目标在体内 → 按目标项重同步
//     （"F1 second-jump"，体内第二个后向分支/内层重入）；目标在体外 → 立即 disarm。
//   - 失效优先于填充与读出：`invalidate_i` 当拍即 `armed=0`、`hit_o=0`。
//   - 填充是影子写口，不阻塞译码；溢出（>128 项）拒绝 arm 并置 `overflow_o`。
//   - `fill_abort_i` 丢弃半填体（写指针归零、清 valid、不 arm）：填充侧在检出
//     路径断裂 / 候选失效时必须拉高，否则下一次填充从旧指针继续写（体错位）。
//   - 未 arm 的体遇到 `redirect_valid_i` 同样丢弃半填状态（错误路径不入体）。
//
// @spec-ref spec/design/microarch/frontend.md §6（容量/填充条件/命中旁路/失效）
// @spec-ref spec/design/microarch/frontend.md §13（LPE 收益待实测）
// @spec-invariant 填充资格（taken 且向后、体内无 CSR 写/fence.i/sfence.vma/SYNC、
//   无 JALR、回边唯一）由 D1 控制器判定；本模块只接受/拒绝，不重复判定。
// @spec-why 128 项 × 113 bit 的多端口阵列用触发器实现而非 `rtl/mem` SRAM：需要
//   6 写口 + 8 读口同拍随机访问，1R1W 宏无法提供；面积换端口，已登记 timing budget。
// @agent-caution 读指针重同步依赖条目 PC 按程序序递增；若支持非连续多点填充，
//   必须改为按 PC 查找表，否则 second-jump 会同步到错误项。
module openpif_loopbuf
  import openpif_params_pkg::*;
  import openpif_fe_types_pkg::*;
(
    input  logic                        clk_i,
    input  logic                        rst_n_i,

    // ---- 影子填充（D1 侧，6 uop/拍）--------------------------------------
    input  logic                        fill_valid_i,
    input  logic [LOOP_WR_PORTS-1:0][VA_W-1:0] fill_pc_i,
    input  logic [LOOP_WR_PORTS-1:0][31:0]     fill_inst_i,
    input  logic [LOOP_WR_PORTS-1:0][1:0]      fill_len_i,
    input  logic [LOOP_WR_PORTS-1:0][VA_W-1:0] fill_next_pc_i,
    input  logic [LOOP_WR_PORTS-1:0]           fill_is_branch_i,
    input  logic [2:0]                  fill_cnt_i,
    input  logic                        fill_last_i,
    input  logic [VA_W-1:0]             fill_base_pc_i,
    // 丢弃半填的体（填充侧检出路径断裂 / 候选失效）：指针归零、清 valid，
    // 不 arm。没有这个口，半填状态会残留，下一次填充从旧指针继续写 → 体错位。
    input  logic                        fill_abort_i,

    // ---- 使能 / 失效 -------------------------------------------------------
    input  logic                        lpe_en_i,
    input  logic                        invalidate_i,      // fence.i / trap / 调试进入
    input  logic                        redirect_valid_i,
    input  logic [VA_W-1:0]             redirect_pc_i,
    input  logic                        jump_valid_i,      // 体内二级后向跳转（F1 预测）
    input  logic [VA_W-1:0]             jump_pc_i,

    // ---- 取指侧 ------------------------------------------------------------
    input  logic [VA_W-1:0]             fetch_pc_i,
    input  logic                        rd_advance_i,
    output logic                        hit_o,
    output logic [LOOP_RD_PORTS-1:0]    hit_valid_o,
    output logic [3:0]                  hit_cnt_o,
    output logic [LOOP_RD_PORTS-1:0][VA_W-1:0] hit_pc_o,
    output logic [LOOP_RD_PORTS-1:0][31:0]     hit_inst_o,
    output logic [LOOP_RD_PORTS-1:0][1:0]      hit_len_o,
    // 预译码位 / uop 数的**影子寄存器**（填充时算一次，读口直接给出）：
    // 去掉 `rd_ptr → 阵列 inst → fe_predecode → ibuf 写口` 那段组合锥（2 GHz 重做）。
    output logic [LOOP_RD_PORTS-1:0][5:0]      hit_dec_o,
    output logic [LOOP_RD_PORTS-1:0][1:0]      hit_uopc_o,
    // 每 lane 是否为"窗口内最后一条有效 uop"（= 回边分支所在 lane）。
    // 用后缀 OR 直接给出，替代 `hit_cnt_o` 的 popcount → 比较 `i == cnt-1`
    // （后者在 `rd_ptr → ibuf pred-taken` 路径上多出 4~6 级）。
    output logic [LOOP_RD_PORTS-1:0]           hit_lastlane_o,
    output logic [LOOP_RD_PORTS-1:0][VA_W-1:0] hit_next_pc_o,
    output logic                        hit_last_o,        // 本拍读到体尾（回边闭环）
    output logic [VA_W-1:0]             backedge_pc_o,     // 回边目标 = 体首
    output logic                        armed_o,
    output logic [7:0]                  body_len_o,
    output logic [VA_W-1:0]             body_base_pc_o,
    output logic                        overflow_o
);

  localparam int LOOP_ENTRIES = LOOP_BUF_UOPS;              // 128
  localparam int LOOP_IDX_W   = $clog2(LOOP_ENTRIES);       // 7
  localparam int LOOP_CNT_W   = LOOP_IDX_W + 1;             // 8：容纳 128 与溢出判定

  // =========================================================================
  // 体存储（唯一实例点）
  // TODO(rtl-mem FE_LOOPBUF): swap to generated wrapper (128 x 113, 6W/8R, RDLAT 0)
  //   替换范围仅限本块：6 组写口 {wr_en, wr_addr, wr_data}、8 组读口
  //   {rd_addr -> rd_data}；entry_valid_q（128 b 控制）保持 flop。
  // =========================================================================
  logic [LOOP_ENTRIES-1:0] entry_valid_q;   // 条目有效位（控制，flop）
  // 预译码位（6 bit）/ uop 数（2 bit）的影子控制寄存器，与 entry_valid_q 同索引、
  // 同写使能、同生命周期。只由填充侧写，读侧按 rd_ptr 直出。
  logic [LOOP_ENTRIES-1:0][5:0] dec_q;
  logic [LOOP_ENTRIES-1:0][1:0] uopc_q;
  fe_loop_uop_t            wr_entry [LOOP_WR_PORTS];
  fe_loop_uop_t            rd_entry [LOOP_RD_PORTS];

  // 阵列：openpif_sram_fe_loopbuf（128 x 113，6W/8R，RDLAT 0）
  logic [LOOP_WR_PORTS-1:0]             sram_wr_en;
  logic [LOOP_WR_PORTS-1:0][LOOP_IDX_W-1:0] sram_wr_addr;
  logic [LOOP_WR_PORTS-1:0][112:0]      sram_wr_data;
  logic [LOOP_RD_PORTS-1:0]             sram_rd_en;
  logic [LOOP_RD_PORTS-1:0][LOOP_IDX_W-1:0] sram_rd_addr;
  logic [LOOP_RD_PORTS-1:0][112:0]      sram_rd_data;

  openpif_sram_fe_loopbuf u_array (
      .clk_i     (clk_i),
      .rd_en_i   (sram_rd_en),
      .rd_addr_i (sram_rd_addr),
      .rd_data_o (sram_rd_data),
      .bit_flip_i('0),
      .wr_en_i   (sram_wr_en),
      .wr_addr_i (sram_wr_addr),
      .wr_data_i (sram_wr_data)
  );

  logic                    armed_q;
  logic [LOOP_IDX_W-1:0]   body_len_q;      // 1..128（128 编码为 0，用 armed 区分）
  logic [VA_W-1:0]         body_base_pc_q;
  logic [LOOP_IDX_W-1:0]   rd_ptr_q;
  logic [LOOP_IDX_W-1:0]   fill_ptr_q;
  logic                    fill_active_q;
  logic                    overflow_q;

  assign armed_o        = armed_q;
  // body_len_q=0 且 armed 表示 128 项（7 bit 无法直接表示 128）
  assign body_len_o     = (body_len_q == '0) ? 8'd128 : {1'b0, body_len_q};
  assign body_base_pc_o = body_base_pc_q;
  assign overflow_o     = overflow_q;
  assign backedge_pc_o  = body_base_pc_q;

  // 条目比较用的统一宽度计数（0..128）
  logic [LOOP_CNT_W-1:0] body_len_ext;
  logic [LOOP_CNT_W-1:0] fill_end;
  logic [LOOP_CNT_W-1:0] rd_end;

  assign body_len_ext = (body_len_q == '0) ? LOOP_CNT_W'(LOOP_ENTRIES)
                                             : {1'b0, body_len_q};
  assign fill_end     = {1'b0, fill_ptr_q} + {{(LOOP_CNT_W-3){1'b0}}, fill_cnt_i};
  assign rd_end       = {1'b0, rd_ptr_q} + LOOP_CNT_W'(LOOP_RD_PORTS);

  // 阵列读写口（RDLAT 0）：读地址 = 读指针 + i（7 bit 自然回卷）
  always_comb begin
    for (int i = 0; i < LOOP_RD_PORTS; i++) begin
      sram_rd_en[i]   = 1'b1;
      sram_rd_addr[i] = rd_ptr_q + LOOP_IDX_W'(i);
      rd_entry[i]     = fe_loop_uop_t'(sram_rd_data[i]);
    end
  end

  // ---- 读出：8 项定长窗口，不跨体尾回卷（回边由 pc_gen 用 hit_last 闭环）----
  always_comb begin
    hit_valid_o   = '0;
    hit_cnt_o     = 4'd0;
    hit_pc_o      = '0;
    hit_inst_o    = '0;
    hit_len_o     = '0;
    hit_next_pc_o = '0;
    hit_dec_o     = '0;
    hit_uopc_o    = '0;
    for (int i = 0; i < LOOP_RD_PORTS; i++) begin
      logic [LOOP_CNT_W-1:0] idx;
      idx = {1'b0, rd_ptr_q} + LOOP_CNT_W'(i);
      if (idx < body_len_ext) begin
        hit_valid_o[i]   = entry_valid_q[idx[LOOP_IDX_W-1:0]] && armed_q;
        hit_pc_o[i]      = rd_entry[i].pc;
        hit_inst_o[i]    = rd_entry[i].inst;
        hit_len_o[i]     = rd_entry[i].len;
        hit_next_pc_o[i] = rd_entry[i].next_pc;
        hit_dec_o[i]     = dec_q[idx[LOOP_IDX_W-1:0]];
        hit_uopc_o[i]    = uopc_q[idx[LOOP_IDX_W-1:0]];
        // 计数必须按**窗口内的绝对项号** idx 判有效；用 ii 会在 rd_ptr≠0 时
        // 数到体首附近的项（N-03 里被 XOR 掩盖的 loop 统计之一）。
        if (entry_valid_q[idx[LOOP_IDX_W-1:0]] && armed_q) hit_cnt_o = hit_cnt_o + 4'd1;
      end
    end
    hit_last_o = armed_q && (rd_end >= body_len_ext);
    // 每 lane 的"最后一条有效"：`valid[i] && 后面没有任何有效 lane`。
    // 用 3 级后缀 OR（8 lane ⇒ log2(8)）而不是 popcount + `i == cnt-1`：
    // 后者要从 `rd_ptr` 经 6 项加法再比较，正好落在 `ibuf pred-taken` 的路径上。
    for (int i = 0; i < LOOP_RD_PORTS; i++) begin
      logic v1, v2, v4;
      v1 = ((i + 1 < LOOP_RD_PORTS) ? hit_valid_o[i+1] : 1'b0);
      v2 = (v1 | ((i + 2 < LOOP_RD_PORTS) ? hit_valid_o[i+2] : 1'b0));
      v4 = (v2 | ((i + 3 < LOOP_RD_PORTS) ? hit_valid_o[i+3] : 1'b0));
      hit_lastlane_o[i] = hit_valid_o[i] & armed_q &
                          ~(v4 | ((i + 4 < LOOP_RD_PORTS) ? hit_valid_o[i+4] : 1'b0) |
                            ((i + 5 < LOOP_RD_PORTS) ? hit_valid_o[i+5] : 1'b0) |
                            ((i + 6 < LOOP_RD_PORTS) ? hit_valid_o[i+6] : 1'b0) |
                            ((i + 7 < LOOP_RD_PORTS) ? hit_valid_o[i+7] : 1'b0));
    end
  end

  // 命中判据：流水同步（PC == 当前读指针项）+ 使能/失效条件。
  assign hit_o = armed_q && lpe_en_i && !invalidate_i && hit_valid_o[0] &&
                 (fetch_pc_i == rd_entry[0].pc);

  // ---- 体内重入判定（second-jump）----------------------------------------
  // 阵列在 rtl/mem 侧只有 8 个读口，无法单拍比较全部 128 项，因此重入只支持
  // 回到体首（回边闭环，覆盖绝大多数循环）；体中部重入时 disarm，让普通取指重填，
  // 保证不会把错位的 uop 当命中送出。单拍中部重同步需要 rtl/mem 提供按 PC 的
  // 偏移表（已报 Main），接口不变时可直接替换本段。
  logic redirect_in_body;
  logic jump_in_body;
  assign redirect_in_body = (redirect_pc_i == body_base_pc_q);
  assign jump_in_body     = (jump_pc_i == body_base_pc_q);

  // 填充闸门（唯一定义点）：武装期间忽略**一切**填充侧信号（I-175 / I-232）。
  logic fill_fits;
  logic arm_now;
  logic fill_en;
  assign fill_en   = fill_valid_i && !armed_q;
  assign fill_fits = (fill_end <= LOOP_CNT_W'(LOOP_ENTRIES));
  assign arm_now   = fill_en && fill_last_i && fill_fits &&
                     (fill_end != '0) && !overflow_q;

  // 写口：6 个整字写，地址 = 填充指针 + i，只在填充拍使能（整字写，无掩码）
  always_comb begin
    for (int i = 0; i < LOOP_WR_PORTS; i++) begin
      logic [LOOP_CNT_W-1:0] widx;
      widx = {1'b0, fill_ptr_q} + LOOP_CNT_W'(i);
      // I-232：必须与 entry_valid_q/fill_ptr_q 用**同一个**闸门 `fill_en`。
      // 旧写法只看 fill_valid_i（= 填充侧"我要写"），武装期间 fill_en=0 而本使能
      // 仍为 1 ⇒ 在飞行中的填充束会把刚 arm 好的体数据**悄悄改写**（entry_valid
      // 仍是 1，读出的却已是别的指令）。单拍填充下不可达（arm 同拍关窗），
      // 但填充侧一旦有流水/延迟就必然踩到（FeDepth 实测：arm 后 2 拍内到达的
      // 束把 entry 0..1 覆盖 ⇒ `hit_o` 的 PC 比较恒假 ⇒ loop 永不命中）。
      sram_wr_en[i]   = fill_en && (i < int'(fill_cnt_i)) &&
                        (widx < LOOP_CNT_W'(LOOP_ENTRIES));
      sram_wr_addr[i] = widx[LOOP_IDX_W-1:0];
      sram_wr_data[i] = wr_entry[i];
    end
  end

  // 写数据打包（84/113 bit 内的字段排布由前端定义，见 fe_types_pkg）
  always_comb begin
    for (int i = 0; i < LOOP_WR_PORTS; i++) begin
      wr_entry[i].pc        = fill_pc_i[i];
      wr_entry[i].inst      = fill_inst_i[i];
      wr_entry[i].len       = fill_len_i[i];
      wr_entry[i].next_pc   = fill_next_pc_i[i];
      wr_entry[i].is_branch = fill_is_branch_i[i];
    end
  end

  // ---- 填充 / arm --------------------------------------------------------
  // I-175：**武装期间禁止填充**。旧实现只靠 fetch_top 的"`!loop_armed` 才开新窗口"，
  // 但一个在武装**之前**就已打开的窗口会继续逐拍 `fill_valid_i`，而新一轮填充的第一拍
  // 会 `entry_valid_q <= '0` ⇒ **把刚 arm 好的体清掉**（`armed=1` 但 `hit_valid_o[0]=0`
  // ⇒ `hit_o=0` ⇒ 命中凭空消失、F1 顺序走掉一个组；实测 LPE=1 在 cycle 65 出现
  // `f1-group` 空洞，LPE=0 不可达）。用单点条件 `fill_en` 统一闸住填充全过程。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      armed_q        <= 1'b0;
      body_len_q     <= '0;
      body_base_pc_q <= '0;
      rd_ptr_q       <= '0;
      fill_ptr_q     <= '0;
      fill_active_q  <= 1'b0;
      overflow_q     <= 1'b0;
      entry_valid_q  <= '0;
    end else if (invalidate_i || !lpe_en_i) begin
      armed_q        <= 1'b0;
      entry_valid_q  <= '0;
      rd_ptr_q       <= '0;
      fill_ptr_q     <= '0;
      fill_active_q  <= 1'b0;
      overflow_q     <= 1'b0;
      body_len_q     <= '0;
    end else begin
      // 半填丢弃优先：填充侧检出路径断裂时，整个填充状态归零（不 arm）。
      // 未 arm 时的重定向同样丢弃半填体——否则错误路径的指令会残留在体里。
      // I-232：abort 语义 = 丢弃**半填**体。武装后到达的 abort 来自已经死掉的
      // 半填窗口（填充侧有流水时会晚到），执行它会把刚 arm 好的 entry_valid 清掉
      // 而 armed_q 仍为 1 ⇒ armed 但 hit_valid_o 全 0 的死缓冲。
      if ((fill_abort_i && !armed_q) || (redirect_valid_i && !armed_q)) begin
        fill_active_q <= 1'b0;
        fill_ptr_q    <= '0;
        overflow_q    <= 1'b0;
        entry_valid_q <= '0;
      end else begin
        // 新一轮填充：清空 valid，写指针归零。
        if (fill_en && !fill_active_q) begin
          fill_active_q <= 1'b1;
          fill_ptr_q    <= '0;
          overflow_q    <= 1'b0;
          entry_valid_q <= '0;
        end

        if (fill_en) begin
          for (int i = 0; i < LOOP_WR_PORTS; i++) begin
            logic [LOOP_CNT_W-1:0] widx;
            widx = {1'b0, fill_ptr_q} + LOOP_CNT_W'(i);
            if ((i < int'(fill_cnt_i)) && (widx < LOOP_CNT_W'(LOOP_ENTRIES))) begin
              entry_valid_q[widx[LOOP_IDX_W-1:0]] <= 1'b1;
              // 预译码/uop 数在这里算一次（填充侧是寄存器到寄存器，有整拍预算）
              dec_q[widx[LOOP_IDX_W-1:0]]  <= fe_predecode_bits(fill_inst_i[i], fill_len_i[i]);
              uopc_q[widx[LOOP_IDX_W-1:0]] <= fe_uop_count(fill_inst_i[i], fill_len_i[i]);
            end
          end
          if (!fill_fits) begin
            overflow_q <= 1'b1;                 // 指针饱和，后续写全部丢弃
          end else begin
            fill_ptr_q <= fill_end[LOOP_IDX_W-1:0];
          end
        end

        if (fill_en && fill_last_i) begin
          fill_active_q  <= 1'b0;
          fill_ptr_q     <= '0;
          armed_q        <= arm_now;
          if (arm_now) begin
            body_len_q     <= fill_end[LOOP_IDX_W-1:0];
            body_base_pc_q <= fill_base_pc_i;
            rd_ptr_q       <= '0;
          end
          if (!fill_fits) overflow_q <= 1'b1;
        end
      end

      // --- 失效/重同步优先于读指针推进 ---
      if (redirect_valid_i) begin
        if (armed_q) begin
          if (redirect_in_body) begin
            rd_ptr_q <= '0;
          end else begin
            armed_q       <= 1'b0;
            entry_valid_q <= '0;
            rd_ptr_q      <= '0;
          end
        end
      end else if (jump_valid_i && armed_q) begin
        if (jump_in_body) begin
          rd_ptr_q <= '0;                  // 回边目标 = 体首：保持在缓冲内闭环
        end else begin
          armed_q       <= 1'b0;           // 体内其它目标：安全 disarm
          entry_valid_q <= '0;
          rd_ptr_q      <= '0;
        end
      end else if (hit_o && rd_advance_i) begin
        rd_ptr_q <= (rd_end >= body_len_ext) ? '0
                                             : (rd_ptr_q + LOOP_IDX_W'(LOOP_RD_PORTS));
      end
    end
  end

endmodule
