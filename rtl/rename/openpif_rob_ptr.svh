// openpif_rob_ptr.svh — ROB 分段：head/tail/count/win_lim 指针窗（win_hit）、
//   dispatch 写 / 退休补项读的 bank 布线（disp_tag/refill_tag）、P1 退休 payload 镜像
//   （refill_word/pw_q 移位 + 补项 + dispatch 旁路）。被 openpif_rob.sv `include`。


  // 本拍提交条数（值在下方「退休：组形成」块里计算；此处提前声明供阵列读地址使用）
  logic [NUM_W-1:0] commit_n;
  // epc 用的 lane 索引：NUM_W 比 LANE_W 宽 1 bit（8 宽时 4 vs 3），直接用 commit_n
  // 索引 rdw 会越界（值不被消费，但会误导 lint/综合）——先钳到合法 lane 范围。
  logic [LANE_W-1:0] epc_lane;
  assign epc_lane = (commit_n < NUM_W'(CORE_WIDTH)) ? commit_n[LANE_W-1:0] : '0;

  // ---- dispatch 写 / 退休读的 bank 布线 ----------------------------------
  logic [CORE_WIDTH-1:0][7:0] disp_tag;
  // P1（retire 流水重排）：退休 payload 镜像 + 补项读。
  //   `pw_q[l]` 恒等于 `rob[head_q+l]`（l = lane 号），每拍由「移位 n + 补项 n」重填，
  //   组形成只读它 ⇒ 退休锥不再含阵列读。补项读 head+CORE_WIDTH+l 的阵列字（地址
  //   只依赖 head 寄存器），并在同拍 dispatch 写该 tag 时用写口数据旁路。
  logic [CORE_WIDTH-1:0][7:0]   refill_tag;
  openpif_rename_pkg::rob_word_t [CORE_WIDTH-1:0] refill_word;
  openpif_rename_pkg::rob_word_t pw_q [CORE_WIDTH], pw_d [CORE_WIDTH];
  // 「下一条未退休项」的阵列 tag：read 地址必须是常量偏移（head + CORE_WIDTH），
  // 不能含 commit_n，否则 rd0 的读址与「回写退休读址」形成组合回环。
  // commit_n < CORE_WIDTH 时直接用 retire lane 的读出（lane commit_n 就是下一条），
  // 只有整组 CORE_WIDTH 条全提交时才需要这第 CORE_WIDTH+1 个读出。
  logic [7:0]      epc_tag;
  assign epc_tag = head_q[7:0] + 8'(CORE_WIDTH);

  always_comb begin
    for (int l = 0; l < CORE_WIDTH; l++) begin
      disp_tag[l] = tail_plus_q[l];   // ≡ tail_q[7:0] + 8'(l)，加法已寄存（见声明处）
      refill_tag[l] = head_q[7:0] + 8'(CORE_WIDTH + l);
    end

    for (int b = 0; b < 8; b++) begin
      ram_rd_en[b]   = '0;
      ram_rd_addr[b] = '0;
      ram_wr_en[b]   = '0;
      ram_wr_addr[b] = '0;
      ram_wr_data[b] = '0;
    end

    for (int l = 0; l < CORE_WIDTH; l++) begin
      // P1（retire 流水重排）：退休侧不再按 head+l 读阵列——组形成只读 payload 镜像
      // 寄存器（见下方 `pw_q`）。rd0 改为**补项读**：读 head+CORE_WIDTH+l 的阵列字，
      // 供下一拍镜像的尾 n 项使用。地址只依赖 head（寄存器）+ 常量 ⇒ 不含 commit_n，
      // 不形成「读址 → 组形成 → 读址」回环。
      ram_rd_en[refill_tag[l][2:0]][0]   = 1'b1;
      ram_rd_addr[refill_tag[l][2:0]][0] = refill_tag[l][7:3];
      // dispatch 写：同样天然分散到 CORE_WIDTH 个 bank
      ram_wr_en[disp_tag[l][2:0]][0]   = disp_valid_i[l];
      ram_wr_addr[disp_tag[l][2:0]][0] = disp_tag[l][7:3];
      ram_wr_data[disp_tag[l][2:0]][0] = disp_entry_i[l];
    end

    // 第 CORE_WIDTH+1 个退休侧读：rob[head+commit_n]（中断 epc）。走 bank 的第 2 个读口 rd1，
    // 与 CORE_WIDTH 条退休读（rd0）地址互不覆盖 ⇒ 读地址不含组合回环（next_tag 依赖 commit_n，
    // 而 commit_n 依赖 rd0 的读出）。
    ram_rd_en[epc_tag[2:0]][1]   = 1'b1;
    ram_rd_addr[epc_tag[2:0]][1] = epc_tag[7:3];
  end

  // 退休 lanes 的读出：**payload 镜像寄存器**（P1）。`pw_q[l]` 恒 = `rob[head+l]`。
  openpif_rename_pkg::rob_word_t [CORE_WIDTH-1:0] ret_word;
  always_comb begin
    for (int l = 0; l < CORE_WIDTH; l++) ret_word[l] = pw_q[l];
  end

  // ---- P1：payload 镜像重填（移位 n + 补项）--------------------------------
  //   pw_d[l] = rob[head_next + l] = rob[head + n + l]：
  //     · l+n < 6   ⇒ 上一拍镜像的 lane l+n（同一 tag，位置左移）
  //     · 否则      ⇒ 本拍补项读 refill_word[l+n-6] = rob[head+6+(l+n-6)]
  //   补项读**当拍**取阵列（地址只依赖 head 寄存器）。
  //
  //   **dispatch 写旁路只做一次**（2026-12-12 Rename30b）：旧实现在 `refill_word`
  //   与 `pw_d` 里各做一次 6 选 1 的 tag 比较 + 数据 mux —— 两条旁路用的是**同一个
  //   tag**（补项读的 tag = head+6+(l+n−6) = head+n+l = `ntag`），所以串两级与一级
  //   逐 bit 相同（`bypass(bypass(x)) == bypass(x)`）。旧写法让 `sq_idx` 的数据通路
  //   多穿一级 mux（400 ps 实测 6 级 / −43 ps 的最差锥尾部）。这里只保留 `pw_d`
  //   里那一级：补项读**原样**读阵列（同拍被 dispatch 写的 tag 读到旧值），
  //   随后本拍的 `ntag` 旁路无条件覆盖成写口数据。
  //   正确性：tag 进入镜像通道只有三条——dispatch 写（本拍 `ntag` 旁路）、
  //   补项读（读当前阵列 + 同一 tag 的旁路 = 写口数据）、移位（同一 tag 的上一拍
  //   镜像，已被前两条保证）。不变量见 `[p1-mirror]` 断言。
  always_comb begin
    for (int l = 0; l < CORE_WIDTH; l++)
      refill_word[l] = openpif_rename_pkg::rob_word_t'(ram_rd_data[refill_tag[l][2:0]][0]);
  end

  always_comb begin
    for (int l = 0; l < CORE_WIDTH; l++) begin
      automatic logic [7:0] want = 8'(commit_n);
      automatic logic [CORE_WIDTH-1:0] bhit;
      automatic openpif_rename_pkg::rob_word_t w;
      automatic openpif_rename_pkg::rob_word_t orv [CORE_WIDTH];
      if ((l + int'(commit_n)) < CORE_WIDTH) w = pw_q[l + int'(commit_n)];
      else                                   w = refill_word[l + int'(commit_n) - CORE_WIDTH];
      // disp_tag[j] == head+commit_n+l，而 disp_tag[j] = tail_plus_q[j] =
      // tail_q+j、tail_q-head_q = count_q ⇒ 等价于 count_q+j-l == commit_n（模 256）。
      // 省掉 8 bit head+commit_n+l 加法，compare 直接吃寄存器 count_q。
      for (int j = 0; j < CORE_WIDTH; j++) begin
        automatic logic [7:0] delta = count_q[7:0] + 8'(j) - 8'(l);
        bhit[j] = disp_valid_i[j] && (delta == want);
        orv[j]  = bhit[j] ? disp_entry_i[j] : '0;
      end
      for (int st = 1; st < CORE_WIDTH; st <<= 1) begin
        automatic openpif_rename_pkg::rob_word_t pv [CORE_WIDTH];
        for (int j = 0; j < CORE_WIDTH; j++) pv[j] = orv[j];
        for (int j = 0; j < CORE_WIDTH; j++)
          if (j >= st) orv[j] = pv[j] | pv[j-st];
      end
      if (|bhit) w = orv[CORE_WIDTH-1];
      pw_d[l] = w;
    end
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      for (int l = 0; l < CORE_WIDTH; l++) pw_q[l] <= '0;
    end else begin
      for (int l = 0; l < CORE_WIDTH; l++) pw_q[l] <= pw_d[l];
    end
  end



  // ---- 窗判定（W1Rob：两次 8 bit 序比较，取代 8 bit 减 + 9 bit 比较）------
  //   窗 = [head, head+count)（ROB 环）。`win_lim_q` 是**寄存的**窗上限
  //   = head + count = 最年轻 tag + 1（见指针更新块），故判窗只剩两次并行的
  //   「环序比较」：
  //       win_hit(tag) = !tag_older(tag, head) && tag_older(tag, lim)
  //   两次减法并行 ⇒ ~6 级；旧写法 `tag − head`（8 bit）再和 count 做 9 bit
  //   比较 ~12 级，它是 `head_q → exc_det_tval_q` / `head_q → csr_wdata_q` /
  //   `head_q → hw_cmp_q` 三条锥的共同首段。
  //   正确性：派发窗被 `rob_full_o`（count > ROB_INFLIGHT_MAX − CORE_WIDTH = 122）
  //   收窄 ⇒ count ≤ ROB_INFLIGHT_MAX = 128，8 位环差单值；旧式的
  //   `|| (count == 9'd256)` 特例（满窗）在收窄后不可能成立，已删。
  logic [7:0] win_lim_q;   // = head_q[7:0] + count_q[7:0]

  function automatic logic win_hit(input logic [7:0] tag);
    return !openpif_rename_pkg::tag_older(tag, head_q[7:0]) &&
           openpif_rename_pkg::tag_older(tag, win_lim_q);
  endfunction
