// openpif_rob.sv — 256 项重排序缓冲：6-wide dispatch、6-wide 按序退休、精确 flush 与 CSR/store 提交
//
// 阵列绑定
//   `openpif_sram_rob`：8 bank × 32 项 × 234 b，每 bank 2R/2W，bank = tag[2:0]、word = tag[7:3]。
//   本模块用 bank 的 wr0 = dispatch（6 条 dispatch 的 tag 连续 ⇒ 6 个不同 bank）、
//   rd0 = 退休读（组内 6 条也连续 ⇒ 6 个不同 bank）；wr1/rd1 留给后续 RMW（当前未用）。
//
// 为什么完成状态在触发器里
//   WB 是**广播式**更新：8 条完成项的 tag 任意，最多可全落同一个 bank，2W/bank 的阵列
//   结构上无法承受。故 `completed_q`/`exception_q`/`ser_done_q`/`fflags_q` 作为权威副本
//   留在本模块的触发器向量（与 `valid_q` 同类：flush 需 1 拍清 256 项），阵列里的
//   对应字段只是 dispatch 快照。
//
// 完成口（8 条）与 writeback 侧缓冲
//   `wb_arb` 每拍最多交 8 条完成项（w0–w5 整数 + fw0/fw1 浮点），本模块的完成口就是
//   8 条：不截断、不合并，任何一条都不会因为"口不够"被丢掉。`wb_arb` 是纯组合广播，
//   固定延迟流水不能重放，所以本模块的完成路径**必须无条件接收**：
//   异常明细与 CSR 写数据不能再用「按 tag 低位索引、冲突即反压」的小表（那会把两条
//   相隔 4 的 CSR 写回踩到同一个槽，退休提交错误的 CSR 数据），改为：
//     - CSR 写数据：8 项**全相联**表（全 8 位 tag 比较）。CSR/SYS 是串行指令，
//       IQ 保证上一条未退休前不发射下一条，故同时在飞 ≤2 条；8 项永不耗尽。
//     - 异常明细：**只保留最老的异常**（组形成遇异常即截断并全截断，因此任一时刻
//       只有最老那条的 cause/tval 会被退休消费）。按「离 head 的距离」择优，永不丢。
//   `wb_ready_o` = 「本拍写回能全部落表 且 下拍仍有空槽」。CSR 写数据表被 8 条
//   同拍写回填满时它拉低（真实反压，TB 用例 R7 覆盖）。注意 `openpif_wb_arb`
//   的信号源是固定延迟流水、无 skid，**不消费**本信号（见该模块文件头
//   @agent-caution）：它的意义是给集成断言/未来完成缓冲留的真实反压口。
//   本模块**不会**因为 preg/异常/CSR 冲突而静默丢弃完成项（无损侧表）。
//   dispatch 复用同 tag 时清掉该 tag 的完成状态与侧表项；WB 更新写在 dispatch 之前，
//   dispatch 覆盖写在最后（同槽同拍以新项为准，避免把上一代的完成位带进来）。
//
// 指针与 flush
//   head/tail 为 9 位扩展计数器（2×256 = 512），项有效 = 在 [head, tail) 窗口内。
//   「按 rob_tag 截断」= tail ← flush_tag+1（kind=01）/ head+commit_n（kind=10，本拍先
//   退休 commit_n 条，剩下的全部作废）；后者不能写 `head_q`，否则 tail < head、count
//   回绕成 512-k，`in_win` 于是接受已清空项的完成。
//   窗口外的状态位由 dispatch 复用同 tag 时清零，退休侧用 in_win 屏蔽。
//
// 退休组形成（W1，spec §6）
//   从 head 顺序取至多 6 项，按序遇以下任一即截断：未完成、更老 lane 已 store/serializing、
//   异常 lane（异常指令本身不提交）、串行项 `ser_done=0`。`ret_ready_i=0` 时整组不前进（A8）。
//
// 中断 epc（W1，`ret_next_pc_o`）
//   本组提交后「最老未退休指令」的 PC，与 `ret_num_o`/`exc_commit_o` 同拍有效，retire 可在
//   组形成的同一拍直接写 `mepc`（retire 无法从 6-lane 组内推出它：第 k 条的 PC 不在
//   `ret_entry_o` 的有效窗口里）。五档优先级，按本拍提交后的 ROB 状态选（高 → 低）：
//     S) 本组最后提交的是**顺序型串行指令**（`serializing` 且非分支、非 mret/sret：
//        CSR / sfence.vma / 同步屏障 / wfi 等）→ 该 lane 的 `pc + len`。串行项在组形成里
//        「提交后截断」，故它必是本组最后一条；它的架构下一条 PC 就是 pc+len，既不需要
//        分支目标、也不依赖前端走到哪。W1 flush（CSR 强制重取 / sfence 重取）的
//        **重取 PC 取的就是 `ret_next_pc_o`**（retire `csr_flush_pc_o`/`sfence_pc_o` =
//        `next_pc_i` → flush_ctrl 寄存播出 → 前端 redirect），退回 pcgen 的取指 PC 会把
//        「flush 点之后、下一次 dispatch 之前」整段指令跳过（实测 `csrw pmpcfg0` 之后
//        11 条从未退休、签名错位）。该档压过下面的第 0 档：同拍在飞的 mispredict 属于
//        **更年轻**的分支，flush 仲裁里 W1 赢、mispredict 被丢弃，它的 redirect 目标
//        不是本次 flush 的重取点。
//     0) **在飞 mispredict 且截断点比候选更老**（`epc_from_flush`）→ `flush_pc_i`
//        （= flush_ctrl kind=01 广播的 redirect 目标）。此时 `rob[head+commit_n]` 是
//        被判死的错路径项（典型：本拍刚提交的 ret/jalr 是 flush 点，阵列里下一项是它的
//        顺序后继），拿它当 epc 会让 `mret` 跳到错路径（I-180）。优先级最高。
//     1) `commit_n < count`        → `rob[head + commit_n].pc`；
//     2) 提交后 ROB 空、同拍有 dispatch → `disp_entry_i[0].pc`（本拍刚入 ROB 的最老项才是重放点，
//        pcgen 当前 PC 已经越过它）；
//     3) 提交后 ROB 空、无 dispatch → flush 之后**还没有 dispatch** 过 ⇒ `redir_pc_q`
//        （最近一次 flush 的重定向目标）；否则 `empty_pc_i`（pcgen 当前 PC）。
//        为什么：flush 把 ROB 清空后，pcgen 的取指 PC 要么已越过 redirect 目标（F1 同拍被
//        采走），要么还停在错路径上（redirect 未落地），两者都不是 epc；`redir_pc_q` +
//        「此后无 dispatch」才是唯一确定的边界（I-180 的第二个逃逸窗口）。
//   阵列访问：组内 6 个连续 tag 只占 6 个 bank，`head + commit_n` 用同一 rd0 端口补第 7 个访问
//   （`commit_n < 6` 时与 lane `commit_n` 同 bank 同址，重复驱动同值；`commit_n = 6` 时落在
//   6 个连续 tag 之外的空 bank）；RDLAT=0，当拍出数。
//
// @spec-ref spec/design/microarch/rename_dispatch.md §5/§6/§7
// @spec-ref spec/design/microarch/interface.md §5

module openpif_rob
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_rename_pkg::*;
#(
    // S2/M4：完成 lane 数。默认 8（= wb_arb 的 8 条总线）；向量执行面加第 9 条
    // （lane 8 = VU 完成项：无 PRF 写/无唤醒，仅 ROB 完成 + 异常 + fflags）。
    parameter int WB_N_P = 8
) (
    input  logic                        clk_i,
    input  logic                        rst_n,
    // ---- dispatch（6 项/拍，前缀有效）-------------------------------------
    input  logic [CORE_WIDTH-1:0]       disp_valid_i,
    input  openpif_rename_pkg::rob_word_t [CORE_WIDTH-1:0] disp_entry_i,
    output logic [8:0]                  rob_count_o,
    output logic                        rob_full_o,
    // ---- 写回（乱序完成，WB_N 项/拍 = wb_arb 8 条 + 可选 VU lane 8）---------
    input  logic [WB_N_P-1:0]                  wb_valid_i,
    input  logic [WB_N_P-1:0][7:0]             wb_tag_i,
    input  logic [WB_N_P-1:0][4:0]             wb_fflags_i,
    input  logic [WB_N_P-1:0]                  wb_exc_valid_i,
    input  logic [WB_N_P-1:0][4:0]             wb_exc_cause_i,
    input  logic [WB_N_P-1:0][38:0]            wb_exc_tval_i,
    input  logic [WB_N_P-1:0][63-VA_W:0]       wb_exc_tval_hi_i,   // I-206 P3：tval 高位（仅分支会给出精确值）
    input  logic [WB_N_P-1:0]                  wb_exc_epc_v_i,     // I-206 P3：epc 取 tval（分支非 canonical）
    input  logic [WB_N_P-1:0]                  wb_ser_done_i,
    input  logic [WB_N_P-1:0]                  wb_csr_en_i,
    input  logic [WB_N_P-1:0][63:0]            wb_csr_wdata_i,
    output logic                        wb_ready_o,
    // ---- 退休（W1）---------------------------------------------------------
    input  logic                        ret_ready_i,
    output logic [CORE_WIDTH-1:0]       ret_valid_o,
    output openpif_types_pkg::rob_entry_t [CORE_WIDTH-1:0] ret_entry_o,
    output logic [CORE_WIDTH-1:0][2:0]  ret_free_en_o,
    output logic [CORE_WIDTH-1:0][2:0][8:0] ret_free_preg_o,
    output logic [CORE_WIDTH-1:0][2:0]  ret_dst_is_fp_o,
    output logic [CORE_WIDTH-1:0]       ret_store_commit_o,
    output logic                        ret_csr_req_o,
    output logic [11:0]                 ret_csr_addr_o,
    output logic [63:0]                 ret_csr_wdata_o,
    output logic [NUM_W-1:0]            ret_num_o,
    // 本拍提交 lane 的取指组 id（与 ret_valid_o 同拍有效；rename_top 的 FTQ 回收计数用）
    output logic [CORE_WIDTH-1:0][FTQ_ID_W-1:0] ret_ftq_id_o,
    output logic                        instret_en_o,
    output logic                        retire_stall_o,
    // 中断 epc / W1 flush 重取 PC：本组提交后最老未退休指令的 PC（与 ret_num_o 同拍
    // 有效，见文件头）。retire 直接把它当 `csr_flush_pc_o`/`sfence_pc_o`（flush_ctrl
    // 寄存一拍后驱动前端 redirect）——故 CSR/sfence 提交拍必须给出「该指令的 pc+len」。
    input  logic [openpif_params_pkg::VA_W-1:0] empty_pc_i,     // ROB 空时的下一条 PC（pcgen 当前 PC）
    // 本次 flush 的 arch next-PC（与 `flush_valid_i` 同拍有效）= flush_ctrl 广播的
    // `redirect_pc`：kind=01 是分支的真实下一条 PC，kind=10 是 trap/xret/CSR/sfence 的
    // 重取 PC。两种都必须能当 epc（见文件头「中断 epc」第 0 档与第 3 档）。
    input  logic [openpif_params_pkg::VA_W-1:0] flush_pc_i,
    output logic [openpif_params_pkg::VA_W-1:0] ret_next_pc_o,
    // ---- 异常提交 ----------------------------------------------------------
    output logic                        exc_commit_o,
    output logic [LANE_W-1:0]           exc_lane_o,
    output logic [38:0]                 exc_pc_o,
    output logic [4:0]                  exc_cause_o,
    output logic [38:0]                 exc_tval_o,
    output logic [63-VA_W:0]            exc_tval_hi_o,
    output logic                        exc_epc_from_tval_o,
    // ---- 架构映射更新（am_rat 写，6/拍）------------------------------------
    // I-110：int 侧 12 个写口 —— 0..5 = 各提交 lane 主目的，6..11 = 第二目的
    // （`th.ldd` 的 rd2）。同一架构寄存器在一个退休组内只放行最年轻的那个写者。
    output logic [2*CORE_WIDTH-1:0]     am_int_en_o,
    output logic [2*CORE_WIDTH-1:0][4:0] am_int_arch_o,
    output logic [2*CORE_WIDTH-1:0][8:0] am_int_preg_o,
    output logic [CORE_WIDTH-1:0]       am_fp_en_o,
    output logic [CORE_WIDTH-1:0][4:0]  am_fp_arch_o,
    output logic [CORE_WIDTH-1:0][8:0]  am_fp_preg_o,
    // ---- flush（按 rob_tag 截断）------------------------------------------
    // `flush_br_valid_i`：E1 分支解析的部分截断（不含 W1 陷阱源）。组形成用它把
    // **本拍提交**夹紧到 flush 点（见 `kill_young`），故它必须是纯外部信号——
    // `flush_valid_i` 里的 `exc_commit_o` 项是本模块自己的输出，用它做夹紧会形成
    // 组合环（Verilator UNOPTFLAT）。同拍陷阱 + mispredict 时该信号可以是 1：
    // 陷阱指令比 E1 分支更老，夹紧对已停在异常 lane 的提交组是空操作。
    input  logic                        flush_br_valid_i,
    input  logic                        flush_valid_i,
    input  logic [1:0]                  flush_kind_i,   // 01 = 部分截断，10 = 全截断
    input  logic [7:0]                  flush_tag_i,
    output logic                        rob_empty_o,
    output logic [8:0]                  rob_head_ext_o,
    output logic [8:0]                  rob_tail_ext_o,
    // 每 lane「本拍分配的 ROB tag」= 当拍 `tail_q + lane` 的**寄存器**副本。
    //   旧写法让消费者自己做 8 位加（`tail_q + 8'(l)`）：0.400 ns 块级实测的最差锥
    //   正是 `u_rob/tail_q_reg[3] → u_disp/tag_block 索引 → plan_num → alloc_en →
    //   ren_uop_o`（35 级）。加法搬到本模块寄存器的 D 端（`tail_next + l`，与
    //   `tail_q` 同沿更新、同式回卷），消费者只剩「寄存器 → 表查找」，语义逐位不变。
    output logic [CORE_WIDTH-1:0][7:0]  rob_tail_plus_o,
    // ---- S2/M4：最老未完成串行项（向量分区的程序序发射门消费）--------------
    // valid=1 ⇔ ROB 窗口内存在「serializing 且未写回完成」的项，tag = 其中最老者。
    // 向量 uop 执行时读 vtype/vl/vstart 快照，必须不得越过更老的 vset/CSR 写。
    output logic                        ser_pend_valid_o,
    output logic [7:0]                  ser_pend_tag_o
);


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
    disp_cnt = 4'd0;
    for (int l = 0; l < CORE_WIDTH; l++) if (disp_valid_i[l]) disp_cnt = disp_cnt + 4'd1;
    count    = count_q;
  end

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

  // ---- P1：payload 镜像重填（移位 n + 补项，带 dispatch 写旁路）------------
  //   pw_d[l] = rob[head_next + l] = rob[head + n + l]：
  //     · l+n < 6   ⇒ 上一拍镜像的 lane l+n（同一 tag，位置左移）
  //     · 否则      ⇒ 本拍补项读 refill_word[l+n-6] = rob[head+6+(l+n-6)]
  //   补项读**当拍**取阵列（地址只依赖 head 寄存器）⇒ tag 已写则新值；
  //   tag 恰在本拍被 dispatch 写 ⇒ 同拍阵列读到旧值，用写口数据旁路。
  //   正确性：tag 进入镜像通道只有三条——dispatch 写（写入时落在 lane 0..5 就旁路）、
  //   补项读（进入时读当前阵列，已写则新值）、移位（同一 tag 的上一拍镜像，已被
  //   前两条保证）。不变量见 `[p1-mirror]` 断言。
  always_comb begin
    for (int l = 0; l < CORE_WIDTH; l++) begin
      automatic logic [233:0] rw = ram_rd_data[refill_tag[l][2:0]][0];
      for (int j = 0; j < CORE_WIDTH; j++)
        if (disp_valid_i[j] && (disp_tag[j] == refill_tag[l]))
          rw = disp_entry_i[j];
      refill_word[l] = openpif_rename_pkg::rob_word_t'(rw);
    end
  end

  always_comb begin
    for (int l = 0; l < CORE_WIDTH; l++) begin
      automatic logic [7:0] ntag = head_q[7:0] + 8'(int'(commit_n) + l);
      automatic openpif_rename_pkg::rob_word_t w;
      if ((l + int'(commit_n)) < CORE_WIDTH) w = pw_q[l + int'(commit_n)];
      else                                   w = refill_word[l + int'(commit_n) - CORE_WIDTH];
      for (int j = 0; j < CORE_WIDTH; j++)
        if (disp_valid_i[j] && (disp_tag[j] == ntag)) w = disp_entry_i[j];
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

  // ---- 完成状态（触发器权威副本）----------------------------------------
  logic [255:0]      completed_q, exception_q, ser_done_q;
  logic [255:0][4:0] fflags_q;
  // I-110：一条 uop 可能有两个目的（`th.ldd` 的 rd1/rd2），它们由 LSU 在**两拍**
  // 分别完成（LSU→w5 的完成 FIFO 天然串行化，同一 tag 每拍至多一个完成项）。
  // `wb_pend_q[tag] = 1` ⇔ 本条还欠一次完成：首个完成项只清该位、不置 `completed`。
  // 判据（何时置位）在 dispatch：`dst_arch[1] != 0 && dst_preg2 != 0`。
  // 异常完成（任一笔 fault）**立即**置 completed 并清 pend：另一笔作废（该指令不会
  // 提交，rd1 的投机写随 flush 消失，preg 由全截断重建回收）。
  logic [255:0]      wb_pend_q;
  // ---------------------------------------------------------------------
  // Fix C（v6：`head_q → hw_cmp_q`，-50.5 ps / 39 级）：镜像重填的基值原来在
  //   本拍组合读宽表（`completed_q[t]` 等 256:1 mux，t = head_next + i），使
  //   `head_next`（= head_q + commit_n，组形成锥的产物）既要做加法又要做基址。
  //   改法：窗外基值直接取**补项读** `refill_word[i]`（refill_tag[i] = head_q + 6 + i
  //   = head_next + i 的字，dispatch 旁路后与宽表同拍同值），地址只含寄存器 head_q
  //   ⇒ 基值段与 commit_n 并行，不再被其穿过。`in_win_t` 同样寄存化为 `r_win_q`
  //   （win_hit(head_next + l)）加 `r_win_race_q`（win_hit(refill_tag[l])）门控的
  //   当拍补判 ⇒ 与旧 `win_hit(t)` 逐位等价。竞态：base 被消费仅当 p ≥ 6（窗外），
  //   该 tag 必被补项读命中且 refill_word 已旁路本拍 dispatch 写 ⇒ 正确。
  logic [CORE_WIDTH-1:0] r_win_q, r_win_race_q;
  logic [255:0]      r_c_q, r_x_q, r_s_q;
  logic [255:0][4:0] r_f_q;
  logic [255:0]      r_pn_q;
  logic [2*CORE_WIDTH-1:0]      r_c_d, r_x_d, r_s_d, r_pn_d;
  logic [2*CORE_WIDTH-1:0][4:0] r_f_d;

  always_comb begin
    for (int l = 0; l < CORE_WIDTH; l++) begin
      r_win_q[l]      = win_hit(head_next[7:0] + 8'(l));
      r_win_race_q[l] = win_hit(refill_tag[l]);
    end
  end

  // ---- 头窗镜像（0 拍影子，2026-11-28）-----------------------------------
  // 退休读的 4 条宽读（`completed/exception/ser_done/fflags` 的 256:1 mux）是
  // `lane_block → commit_n → 指针/计数/ckpt 快照` 这条锥的起点段。这里把它们换成
  // 「6 位头窗镜像寄存器 + 每拍重填」：
  //   · 重填基值：该 tag 若已在窗内（位置 i+commit_n < 6）就平移取值，否则读宽表；
  //   · 然后按**与触发器完全相同的优先级**套用本拍 WB 与本拍 dispatch 复用清零；
  //   ⇒ 镜像的下一拍值 == 触发器下一拍值（同一组输入、同一优先级），退休读只读寄存器。
  //   代价：窗寄存器 6×(1+1+1+5+1) bit + 6 位 × (8 WB 比较 + 6 dispatch 比较)，宽读
  //   次数不变（只是被挪到重填侧、不在退休锥上）。
  logic [CORE_WIDTH-1:0]      hw_cmp_q, hw_exc_q, hw_ser_q, hw_pnd_q;
  logic [CORE_WIDTH-1:0][4:0] hw_flg_q;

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

  // ---- CSR 写数据侧表：8 项全相联（全 tag 比较）--------------------------
  logic [CSR_N-1:0]  csr_v_q;
  logic [CSR_N-1:0][7:0]  csr_tag_q;
  logic [CSR_N-1:0][63:0] csr_wdata_q;

  // WB 侧分配/释放（组合）
  logic [WB_N-1:0]        csr_alloc_v;
  logic [WB_N-1:0][2:0]   csr_alloc_idx;
  logic                   csr_alloc_ok;
  logic [CSR_N-1:0]       csr_rel_v;      // 本拍释放的表项（退休/全截断/出窗）

  // 退休 CSR（lane0）：本拍真正提交的那条
  logic csr_commit_fire;

  // 分配器：**无串行链**。旧实现是「逐 lane kn += 1」+「每 lane 8 项 rank==kn 比较」
  // 的 8 级串行锥（r6i 实测 `head_q → csr_wdata_q` 58 级的最深段）。本实现把两条
  // 前缀和都写成并行 Kogge-Stone 树，两边在 `rank==wrank` 处合流：
  //   ① 槽秩表 `frank[e]` = 槽 e 之前的空闲槽数（只依赖寄存的 csr_v_q，与本拍
  //      分配无关，可整拍提前算）；`fcnt` = 空闲总数。
  //   ② lane 秩 `wrank[w]` = 本 lane 之前有几个 lane 也要落表（并行前缀和）。
  //   ③ 取号 = 第一个 `frank==wrank` 的空闲槽（OR 平面，不是串行找首位）。
  // 语义与"第 k 个空闲槽"逐位等价；只是把 8 级串行折成 log 深度。
  always_comb begin
    automatic logic [CSR_N-1:0]      fmask;
    automatic logic [CSR_N-1:0][2:0] frank;
    automatic logic [3:0]            fcnt;
    automatic logic [WB_N-1:0]       want;
    automatic logic [WB_N-1:0][2:0]  wrank;
    automatic logic [WB_N-1:0]       have;
    csr_alloc_v   = '0;
    csr_alloc_idx = '0;
    csr_alloc_ok  = 1'b1;
    // **只读寄存的占用位**（csr_v_q），不减本拍释放：释放判据要等退休组形成
    // （`head_q` → 组扫描）才能算，并进"分配哪个槽"会把整条退休判据压到写使能上。
    // 代价：本拍释放的槽下一拍才复用，多占 1 项；表 8 项、在飞 ≤2 条，不会撞满。
    fmask = ~csr_v_q;
    begin : csr_slot_rank
      automatic logic [CSR_N-1:0][2:0] t1;
      for (int e = 0; e < CSR_N; e++) t1[e] = (e == 0) ? 3'd0 : 3'(fmask[e-1]);
      for (int e = 0; e < CSR_N; e++) frank[e] = t1[e];
      for (int st = 1; st < CSR_N; st <<= 1) begin
        automatic logic [CSR_N-1:0][2:0] prev;
        for (int e = 0; e < CSR_N; e++) prev[e] = frank[e];
        for (int e = 0; e < CSR_N; e++) if (e >= st) frank[e] = prev[e] + prev[e-st];
      end
      // 空闲总数 = 最后一个槽的秩 + 它自己是否空闲（e 恒为最高位槽时成立）
      fcnt = 4'(frank[CSR_N-1]) + 4'(fmask[CSR_N-1]);
    end
    // 本拍要落表的 lane：**不看窗**（窗只决定"有效位"，见 always_ff 2b）。
    // 陈旧 tag（出窗）只占一个秩、不置 v ⇒ 读侧不可能命中，语义不变。
    for (int w = 0; w < WB_N; w++) want[w] = wb_valid_i[w] && wb_csr_en_i[w];
    begin : csr_lane_rank
      automatic logic [WB_N-1:0][2:0] t1;
      for (int w = 0; w < WB_N; w++) t1[w] = (w == 0) ? 3'd0 : 3'(want[w-1]);
      for (int w = 0; w < WB_N; w++) wrank[w] = t1[w];
      for (int st = 1; st < WB_N; st <<= 1) begin
        automatic logic [WB_N-1:0][2:0] prev;
        for (int w = 0; w < WB_N; w++) prev[w] = wrank[w];
        for (int w = 0; w < WB_N; w++) if (w >= st) wrank[w] = prev[w] + prev[w-st];
      end
    end
    for (int w = 0; w < WB_N; w++) begin
      automatic logic [2:0] idx = 3'd0;
      for (int e = 0; e < CSR_N; e++)
        idx = idx | (3'(e) & {3{fmask[e] && (frank[e] == wrank[w])}});
      csr_alloc_idx[w] = idx;
      have[w]          = (4'(wrank[w]) < fcnt);
    end
    for (int w = 0; w < WB_N; w++) csr_alloc_v[w] = want[w] && have[w];
    csr_alloc_ok = &(have | ~want);
  end

  // 退休读侧：按 tag 匹配
  logic        csr_hit;
  logic [63:0] csr_data;
  logic [7:0]  csr_rd_tag;   // = rdw[0].rob_tag（在组形成之后可用）
  always_comb begin
    csr_hit  = 1'b0;
    csr_data = 64'd0;
    for (int e = 0; e < CSR_N; e++) begin
      if (!csr_hit && csr_v_q[e] && (csr_tag_q[e] == csr_rd_tag) && win_hit(csr_tag_q[e])) begin
        csr_hit  = 1'b1;
        csr_data = csr_wdata_q[e];
      end
    end
  end

  // ---- 异常明细侧表：只保留「最老的那条」（W1Rob 时序重构）----------------
  // 组形成遇异常即截断 + 全截断 ⇒ 任一时刻只有最老异常的 cause/tval 会被消费，
  // 因此单槽即可无损保存（按 ROB 环年龄择优，年轻的不覆盖更老的）。
  //
  // 旧实现在 400 ps 档是 `head_q[1] → exc_det_tval_q[12]`、43 级 / gap 81.5 ps：
  // 8 条 lane 各自「减 head 得距离 + 判窗」串成归并树（3 级），再串
  // 「已存项距离 ≤ 候选距离」进 39 bit 数据口的使能 ⇒ head 落在数据通路上。
  // 三条等价改法：
  //   1) 最老判据用**环年龄**取代距离：`tag_older(a,b) = $signed(a−b) < 0`。
  //      窗内 ≤ ROB_INFLIGHT_MAX = 128 ⇒ 8 位差单值（与 `tag_younger` 同一假设）。
  //   2) 归并改成**两两年龄矩阵**：每个 b<w 只做一次 8 bit 减，同时给出
  //      「b 更老（d<0）」「w 更老（d>0）」「同 tag（d=0）」；每条 lane 的
  //      「存在更老候选」是 8 输入 OR ⇒ 深 3 级减 + 3 级 OR，与 head 无关。
  //      同 tag 时**低索引胜**（旧归并树在等距时的规则）。
  //   3) 「已存项仍在窗内」保留在 keep 判据里（只有 1 bit 参与），39 bit 数据口
  //      的 D 只依赖 `exc_det_*_q` 与 WB 寄存器 ⇒ `head_q → exc_det_tval_q` 锥消失。
  logic        exc_det_v_q;
  logic [7:0]  exc_det_tag_q;
  logic [4:0]  exc_det_cause_q;
  logic [38:0] exc_det_tval_q;
  // I-206 P3：tval 高位（25 b）与 39 位 tval 一起存放/择优，只走侧表
  // （分支异常的 WB 通道），阵列字不变（阵列里的 exc_tval 只有前端/译码异常）。
  logic [63-VA_W:0] exc_det_tval_hi_q;
  // I-206 P3：epc 取 tval 的标志（同样只走侧表；阵列字不变）。
  logic             exc_det_epc_v_q;

  logic        exc_cand_v;
  logic [7:0]  exc_cand_tag;
  logic [4:0]  exc_cand_cause;
  logic [38:0] exc_cand_tval;
  logic [63-VA_W:0] exc_cand_tval_hi;
  logic             exc_cand_epc_v;
  logic        exc_det_we;

  always_comb begin
    automatic logic [WB_N-1:0]        cv;
    automatic logic [WB_N-1:0]        older [WB_N];  // older[b][w] = tag b 比 tag w 老
    automatic logic [WB_N-1:0]        same  [WB_N];  // same[b][w]  = 两条完成项同 tag
    automatic logic [WB_N-1:0]        win;           // 最老候选的 one-hot
    for (int b = 0; b < WB_N; b++) begin
      older[b] = '0;
      same[b]  = '0;
    end
    for (int w = 0; w < WB_N; w++)
      cv[w] = wb_valid_i[w] && wb_exc_valid_i[w] && win_hit(wb_tag_i[w]);
    // 两两年龄：一次 8 bit 减给出三种关系（b<w 遍历，两个方向共用同一份减法）
    for (int b = 0; b < WB_N; b++) begin
      for (int w = b + 1; w < WB_N; w++) begin
        automatic logic [7:0] dd = wb_tag_i[b] - wb_tag_i[w];
        automatic logic       b_older = ($signed(dd) < 0);
        automatic logic       w_older = ($signed(dd) > 0);
        automatic logic       eq      = (dd == 8'd0);
        older[b][w] = b_older;
        older[w][b] = w_older;
        same[b][w]  = eq;
        same[w][b]  = eq;
      end
    end
    // 「被更老（或同 tag 但更小 lane 号）的候选压过」= 8 输入 OR
    for (int w = 0; w < WB_N; w++) begin
      automatic logic [WB_N-1:0] beat;
      for (int b = 0; b < WB_N; b++)
        beat[b] = cv[b] && (older[b][w] || (same[b][w] && (b < w)));
      win[w] = cv[w] && !(|beat);
    end
    // one-hot 选择（逐位 OR，深度 2 级）。win 恒 one-hot：最老候选唯一。
    exc_cand_tag   = '0;
    exc_cand_cause = '0;
    exc_cand_tval  = '0;
    exc_cand_tval_hi = '0;
    exc_cand_epc_v = 1'b0;
    for (int w = 0; w < WB_N; w++) begin
      exc_cand_tag   = exc_cand_tag   | (wb_tag_i[w]       & {8{win[w]}});
      exc_cand_cause = exc_cand_cause | (wb_exc_cause_i[w] & {5{win[w]}});
      exc_cand_tval  = exc_cand_tval  | (wb_exc_tval_i[w]  & {39{win[w]}});
      exc_cand_tval_hi = exc_cand_tval_hi |
                         (wb_exc_tval_hi_i[w] & {(64-VA_W){win[w]}});
      exc_cand_epc_v = exc_cand_epc_v | (wb_exc_epc_v_i[w] & win[w]);
    end
    exc_cand_v = |cv;
    // 覆盖判据：已存项仍在窗内、且候选不比它老 ⇒ 保留。三项全部与 head 同源但
    // 互相并行（win_hit ~6 级、tag_older ~6 级），且只有 1 bit 进 39 bit 口的选择。
    // 注意用 `tag_older` 而不是 `!tag_younger`：两者只差"同 tag"（等距时旧归并
    // 规则是**保留已存项**，`tag_older(cand,q)` 在相等时也为 0 ⇒ keep 成立）。
    exc_det_we = exc_cand_v &&
                 !(exc_det_v_q && win_hit(exc_det_tag_q) &&
                   !openpif_rename_pkg::tag_older(exc_cand_tag, exc_det_tag_q));
  end

  // dispatch 复用 tag 时逐项清 CSR 侧表（函数化便于在 always_ff 里读）
  function automatic logic disp_valid_reset_csr(input int e);
    logic r;
    r = 1'b0;
    for (int l = 0; l < CORE_WIDTH; l++)
      if (disp_valid_i[l] && (disp_tag[l] == csr_tag_q[e])) r = 1'b1;
    return r;
  endfunction

`ifndef SYNTHESIS
  // ---- 契约断言：一条 ROB tag 只被分配一次 --------------------------------
  // 若某 tag 仍在窗口内时又被 dispatch，说明 rename→IQ 通道重复派发（会把
  // `completed_q` 清掉，等价于丢掉一条已完成项的完成位）。SIM 断言，不改行为。
  always_ff @(posedge clk_i) begin
    if (rst_n) begin
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (disp_valid_i[l] && win_hit(disp_entry_i[l].rob_tag) &&
            completed_q[disp_entry_i[l].rob_tag])
          $error("OPENPIF_ROB: DUP-DISP tag=%0d head=%0d count=%0d pc=%016x inst=%08x (comp cleared)",
                 disp_entry_i[l].rob_tag, head_q[7:0], count,
                 disp_entry_i[l].pc, disp_entry_i[l].inst);
        if (disp_valid_i[l] && win_hit(disp_entry_i[l].rob_tag))
          $error("OPENPIF_ROB: DUP-DISP-LIVE tag=%0d head=%0d count=%0d pc=%016x inst=%08x",
                 disp_entry_i[l].rob_tag, head_q[7:0], count,
                 disp_entry_i[l].pc, disp_entry_i[l].inst);
      end
    end
  end
`endif

  // ---- 写回：置完成位 / 合并 fflags / 侧表入表 ---------------------------
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      completed_q   <= '0;
      exception_q   <= '0;
      ser_done_q    <= '0;
      fflags_q      <= '0;
      wb_pend_q     <= '0;
      exc_det_v_q   <= 1'b0;
      exc_det_tag_q <= '0;
      exc_det_cause_q <= '0;
      exc_det_tval_q  <= '0;
      exc_det_tval_hi_q <= '0;
      exc_det_epc_v_q <= 1'b0;
      csr_v_q       <= '0;
      csr_tag_q     <= '0;
      csr_wdata_q   <= '0;
    end else begin
      // 1) 释放：退休提交的 CSR 项、全截断、以及 dispatch 复用同 tag 的陈旧项
      for (int e = 0; e < CSR_N; e++) begin
        if (csr_rel_v[e]) csr_v_q[e] <= 1'b0;
        if (disp_valid_reset_csr(e)) csr_v_q[e] <= 1'b0;
        // 同一 tag 的重复写回：新槽写入时清掉旧槽（旧实现是"复用旧槽"，那要一条
        // 8 项串行比较链放在写使能上）。清旧槽后表内同 tag 恒唯一，读侧取唯一
        // 匹配即可，语义与"复用"等价。
        for (int w = 0; w < WB_N; w++)
          if (csr_alloc_v[w] && csr_v_q[e] && (csr_tag_q[e] == wb_tag_i[w]) &&
              (csr_alloc_idx[w] != 3'(e)))
            csr_v_q[e] <= 1'b0;
      end
      // 2) WB 更新（8 lane）
      for (int w = 0; w < WB_N; w++) begin
        if (wb_valid_i[w] && win_hit(wb_tag_i[w])) begin
          ser_done_q[wb_tag_i[w]]  <= ser_done_q[wb_tag_i[w]] | wb_ser_done_i[w];
          fflags_q[wb_tag_i[w]]    <= fflags_q[wb_tag_i[w]] | wb_fflags_i[w];
          // I-110：双目的条的完成分两拍到达。规则：
          //   * 带异常的完成 ⇒ 立即完成（异常项不提交，另一笔作废）；
          //   * 否则若本条还欠一笔（wb_pend）⇒ 只清欠账、不置 completed；
          //   * 否则（单目的条，或双目的条的第二笔）⇒ 置 completed。
          if (wb_exc_valid_i[w]) begin
            exception_q[wb_tag_i[w]] <= 1'b1;
            completed_q[wb_tag_i[w]] <= 1'b1;
            wb_pend_q[wb_tag_i[w]]   <= 1'b0;
          end else if (wb_pend_q[wb_tag_i[w]]) begin
            wb_pend_q[wb_tag_i[w]]   <= 1'b0;
          end else begin
            completed_q[wb_tag_i[w]] <= 1'b1;
          end
        end
      end
      // 2b) CSR 侧表落表：**标签/数据不看窗**，只有有效位看窗。
      //   `win_hit` = 8 bit 减 + 9 bit 比较（~10 级）；把它串进 64 b 数据口的
      //   使能就是 r6i 的 58 级最差径（`csr_wdata_q`）。现在数据口的使能只有
      //   `wb_valid & 分配成功 & 3 bit 译码`，`win_hit` 只落在 1 bit 有效位上。
      //   陈旧 tag（出窗）只写标签/数据、不置 v ⇒ 读侧不可能命中，语义等价。
      for (int w = 0; w < WB_N; w++) begin
        if (wb_valid_i[w] && csr_alloc_v[w]) begin
          csr_tag_q[csr_alloc_idx[w]]   <= wb_tag_i[w];
          csr_wdata_q[csr_alloc_idx[w]] <= wb_csr_wdata_i[w];
          csr_v_q[csr_alloc_idx[w]]     <= win_hit(wb_tag_i[w]);
        end
      end
      // 3) 异常明细（`exc_det_we` 已含 cand_v；39 bit 数据口与使能全部与 head 无关）
      if (exc_det_we) begin
        exc_det_v_q     <= 1'b1;
        exc_det_tag_q   <= exc_cand_tag;
        exc_det_cause_q <= exc_cand_cause;
        exc_det_tval_q  <= exc_cand_tval;
        exc_det_tval_hi_q <= exc_cand_tval_hi;
        exc_det_epc_v_q <= exc_cand_epc_v;
      end
      // 3b) 出窗清位（**必须**：见下）。只写 1 bit 有效位 ⇒ 39 bit 数据口的 D 仍
      //     不含 head（`we ? cand : q`）。payload 留着无害：读侧（消费/keep）都先看 v。
      //     为什么不能只靠读侧的 `win_hit` 屏蔽：flush（kind=10 陷阱）把 tail 退回到
      //     head，**同一个 tag 立刻被重新派发**（tag 环只 256，窗口 ≤128）⇒ 陈旧项的
      //     tag 会重新"进窗"并被 3) 的第 4 步 dispatch 复用清位吃掉新一代的真实异常
      //     （实测：PMP_S/U_csr_access 的 EXC_NONE 提交）。出窗即清位使侧表状态与
      //     旧实现逐位一致。
      else if (exc_det_v_q && !win_hit(exc_det_tag_q)) begin
        exc_det_v_q     <= 1'b0;
      end
      // 4) dispatch 复用同 tag：清掉上一代的完成/异常/fflags 与侧表项（最后写，以新项为准）
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (disp_valid_i[l]) begin
          completed_q[disp_tag[l]] <= 1'b0;
          exception_q[disp_tag[l]] <= 1'b0;
          ser_done_q[disp_tag[l]]  <= 1'b0;
          fflags_q[disp_tag[l]]    <= '0;
          // I-110：本条要等几个完成。双目的（`th.ldd` 的 rd2 且真分配了 preg2）
          // ⇒ 欠一笔；单目的 ⇒ 0（第一笔到达即完成）。
          wb_pend_q[disp_tag[l]]   <= (disp_entry_i[l].dst_arch[1] != 5'd0) &&
                                      (disp_entry_i[l].dst_preg2 != 9'd0);
          if (exc_det_v_q && (exc_det_tag_q == disp_tag[l])) exc_det_v_q <= 1'b0;
          // 派发期异常（非法指令 / 取指异常，fu=FU_NOP）：没有任何执行单元会产生
          // 完成项，若不在此直接置完成，该 ROB 项永不完成 ⇒ head 卡死、ROB 填满、
          // 整核停摆（I-15）。cause/tval 已在阵列字里（dispatch 写 `exc_cause`/
          // `exc_tval`），退休侧 `exc_cause_sel` 的默认档就是读阵列字，无需侧表。
          if (disp_entry_i[l].exc_cause != EXC_NONE) begin
            completed_q[disp_tag[l]] <= 1'b1;
            exception_q[disp_tag[l]] <= 1'b1;
            // I-110：派发期异常直接完成，不留欠账（执行单元不会发完成项）。
            wb_pend_q[disp_tag[l]]   <= 1'b0;
          end
        end
      end
    end
  end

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
      rdw_cmp[i] = in_win[i] && hw_cmp_q[i];
      rdw_exc[i] = in_win[i] && hw_exc_q[i];
      rdw_ser[i] = in_win[i] && hw_ser_q[i];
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
      automatic logic [3:0] s3, s45;
      s3  = 4'(free_w[0]) + 4'(free_w[1]) + 4'(free_w[2]) + 4'(free_w[3]);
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
      if (i < int'(commit_n)) begin
        automatic rob_entry_t te;
        te = word_to_entry(rdw[i]);
        te.fflags          = hw_flg_q[i];
        te.completed       = 1'b1;
        te.exception       = 1'b0;
        te.ser_done        = rdw_ser[i];
        te.store_committed = 1'b0;
        ret_valid_o[i]     = 1'b1;
        ret_entry_o[i]     = te;
        ret_ftq_id_o[i]    = rdw[i].ftq_id;
        ret_free_preg_o[i]    = rdw[i].old_preg;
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
      // 第 2/3 档：提交后 ROB 空 ⇒ 同拍 dispatch 项，或 flush 目标（前端还没送出它），
      // 最后才退回 pcgen 当前 PC。
      ret_next_pc_o = disp_valid_i[0] ? VA_W'(disp_entry_i[0].pc)
                                      : (redir_v_q ? redir_pc_q : empty_pc_i);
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
  logic [EW-1:0] flush_tail, tail_next, head_next;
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
    count_next  = flush_apply ? (tail_next - head_next)
                              : (count_q + 9'(disp_cnt) - 9'(commit_n));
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

  // ---- 头窗镜像重填（0 拍影子；`hw_*_q` 的语义见声明处）-----------------
  logic [CORE_WIDTH-1:0]      hw_cmp_d, hw_exc_d, hw_ser_d, hw_pnd_d;
  logic [CORE_WIDTH-1:0][4:0] hw_flg_d;
  // B1（I-608）：`tag == head_next + i` ⇒ `(tag − head_next) == i`。减法在 lane
  //   之外共享一次（WB 口 / dispatch lane 各 8 位减），lane 侧只与常量 i 比较。
  //   原写法每条 lane 各做一次 8 位加 + 8 位比较（48 份），是 `head_q→hw_cmp_q` 锥的末段。
  logic [WB_N-1:0][7:0]              wb_off_q;
  logic [CORE_WIDTH-1:0][7:0]        disp_off_q;
  // B2：`head_next` 不进这组减法。等值改写（8 位回卷）：
  //     `(tag − head_next) == i  ⇔  (tag − head_q) == commit_n + i`。
  //   左侧只依赖寄存器 `head_q` 与端口 tag（早到），右侧是 3 位 + 常量的小加；
  //   `head_next` 因此不再驱动 9+6 组 8 位减法 —— 实测该网在 `pw_q → hw_cmp_q`
  //   锥上挂了一个 `BUFFSKFD6`（单级 28.6 ps），是那条 38 级路径的中段。
  always_comb begin
    for (int w = 0; w < WB_N; w++) wb_off_q[w] = wb_tag_i[w] - head_q[7:0];
    for (int l = 0; l < CORE_WIDTH; l++) disp_off_q[l] = disp_tag[l] - head_q[7:0];
  end
  always_comb begin
    for (int i = 0; i < CORE_WIDTH; i++) begin
      automatic int         p    = i + int'(commit_n);       // 该 tag 在当前窗内的位置
      automatic logic [7:0] t    = head_next[7:0] + 8'(i);   // 下一拍窗内的 tag
      automatic logic [7:0] hoff = 8'(commit_n) + 8'(i);     // 本 lane 在「head_q 偏移系」里的位置
      automatic logic [2:0] pidx = (p < CORE_WIDTH) ? 3'(p) : 3'd0;
      automatic logic       c, x, s_, pn, in_win_t;
      automatic logic [4:0] f;
      // ① 基值：窗内（p < CORE_WIDTH）⇒ 平移取镜像；窗外 ⇒ 取**按 refill_tag 寄存**
      //    的基值 `r_*_q[t]`（t = head_next + i = refill_tag[i] 次拍值；见 Fix C
      //    声明处）。基值地址只含寄存器 head_q ⇒ 不再被 commit_n 穿过。
      //    `in_win_t` 同样寄存化：`r_win_q[i]` 覆盖 tag < head_next 的全部情形，
      //    `r_win_race_q[i]` 命中 refill_tag 时用当拍 win_hit(t) 补判 ⇒ 逐位等价。
      c  = (p < CORE_WIDTH) ? hw_cmp_q[pidx] : r_c_q[t];
      x  = (p < CORE_WIDTH) ? hw_exc_q[pidx] : r_x_q[t];
      s_ = (p < CORE_WIDTH) ? hw_ser_q[pidx] : r_s_q[t];
      f  = (p < CORE_WIDTH) ? hw_flg_q[pidx] : r_f_q[t];
      pn = (p < CORE_WIDTH) ? hw_pnd_q[pidx] : r_pn_q[t];
      in_win_t = r_win_q[i] || (r_win_race_q[i] && win_hit(t));
      // ② 本拍 WB（优先级与 `completed_q/...` 触发器块逐条同源）
      for (int w = 0; w < WB_N; w++) begin
        if (wb_valid_i[w] && in_win_t && (wb_off_q[w] == hoff)) begin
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
        if (disp_valid_i[l] && (disp_off_q[l] == hoff)) begin
          c = 1'b0; x = 1'b0; s_ = 1'b0; f = '0;
          pn = (disp_entry_i[l].dst_arch[1] != 5'd0) && (disp_entry_i[l].dst_preg2 != 9'd0);
          if (disp_entry_i[l].exc_cause != EXC_NONE) begin
            c  = 1'b1;
            x  = 1'b1;
            pn = 1'b0;
          end
        end
      end
      hw_cmp_d[i] = c;
      hw_exc_d[i] = x;
      hw_ser_d[i] = s_;
      hw_flg_d[i] = f;
      hw_pnd_d[i] = pn;
    end
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      hw_cmp_q <= '0;
      hw_exc_q <= '0;
      hw_ser_q <= '0;
      hw_flg_q <= '0;
      hw_pnd_q <= '0;
    end else begin
      hw_cmp_q <= hw_cmp_d;
      hw_exc_q <= hw_exc_d;
      hw_ser_q <= hw_ser_d;
      hw_flg_q <= hw_flg_d;
      hw_pnd_q <= hw_pnd_d;
    end
  end

  // ---- Fix C：基值寄存（r_* 通道）----------------------------------------
  //   D 端 = 权威触发器副本在 head_next+i 处的值 + **本拍 WB/dispatch 覆盖**；
  //   写址 head_next + i 与 hw_* 块的读址 `r_c_q[head_next + i]` **同址** ⇒ 每拍
  //   刷新的就是当拍要读的 slot。地址只含寄存器 head_q + commit_n（不穿 base mux），
  //   ⇒ v6 路径的基值 mux 挪到上一拍 D 端（head_q/commit_n 都已在上一拍寄存）。
  //   写 2*CORE_WIDTH 个 slot：次拍读窗最多前进 commit_n ≤ 6，[head_next,
  //   head_next+12) 必覆盖次拍要读的 [head_next', head_next'+6)。
  //   覆盖在本拍做（NBA 之下 r_c_q 锁写前值）：slot i 的 tag = head_next+i，本拍
  //   WB 命中它 ⇔ wb_off_q[w] == commit_n+i；dispatch 命中 ⇔ disp_off_q[l] ==
  //   commit_n+i。优先级与 hw_* 重填块逐条同源（WB 先、dispatch 后、异常最后）。
  always_comb begin
    for (int i = 0; i < 2*CORE_WIDTH; i++) begin
      automatic int         p2 = i + int'(commit_n);
      automatic logic [2:0] p2idx = (p2 < CORE_WIDTH) ? 3'(p2) : 3'd0;
      automatic logic [7:0] t2 = head_next[7:0] + 8'(i);   // 读/写同址
      automatic logic [7:0] soff = 8'(int'(commit_n) + i); // slot i 在 head_q 偏移系里的位置
      automatic logic       c2, x2, s2, pn2;
      automatic logic [4:0] f2;
      // i < CORE_WIDTH 且窗内 ⇒ 镜像已存；i ≥ CORE_WIDTH 必为窗外 ⇒ 直接读权威副本。
      // 窗外覆盖必须含本拍 WB/dispatch（NBA 之下 r_c_q 锁的是写前值）。
      c2 = (p2 < CORE_WIDTH) ? hw_cmp_q[p2idx] : completed_q[t2];
      x2 = (p2 < CORE_WIDTH) ? hw_exc_q[p2idx] : exception_q[t2];
      s2 = (p2 < CORE_WIDTH) ? hw_ser_q[p2idx] : ser_done_q[t2];
      f2 = (p2 < CORE_WIDTH) ? hw_flg_q[p2idx] : fflags_q[t2];
      pn2 = (p2 < CORE_WIDTH) ? hw_pnd_q[p2idx] : wb_pend_q[t2];
      for (int w = 0; w < WB_N; w++) begin
        if (wb_valid_i[w] && (wb_off_q[w] == soff)) begin
          if (wb_exc_valid_i[w]) begin c2 = 1'b1; x2 = 1'b1; pn2 = 1'b0; end
          else if (pn2)           pn2 = 1'b0;
          else                    c2 = 1'b1;
          s2 = s2 | wb_ser_done_i[w];
          f2 = f2 | wb_fflags_i[w];
        end
      end
      for (int l = 0; l < CORE_WIDTH; l++) begin
        if (disp_valid_i[l] && (disp_off_q[l] == soff)) begin
          c2 = 1'b0; x2 = 1'b0; s2 = 1'b0; f2 = '0;
          pn2 = (disp_entry_i[l].dst_arch[1] != 5'd0) && (disp_entry_i[l].dst_preg2 != 9'd0);
          if (disp_entry_i[l].exc_cause != EXC_NONE) begin
            c2 = 1'b1; x2 = 1'b1; pn2 = 1'b0;
          end
        end
      end
      r_c_d[i]  = c2;
      r_x_d[i]  = x2;
      r_s_d[i]  = s2;
      r_f_d[i]  = f2;
      r_pn_d[i] = pn2;
    end
  end

  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      r_c_q <= '0;  r_x_q <= '0;  r_s_q <= '0;  r_f_q <= '0;  r_pn_q <= '0;
    end else begin
      // 写 2*CORE_WIDTH 个 slot（head_next .. head_next+11）：次拍读窗最多前进
      // commit_n ≤ 6，故 [head_next, head_next+12) 必覆盖次拍要读的 [head_next',
      // head_next'+6)。读址仍是 head_next + i（hw_* 块，i < CORE_WIDTH）。
      for (int i = 0; i < 2*CORE_WIDTH; i++) begin
        automatic logic [7:0] wt = head_next[7:0] + 8'(i);
        r_c_q[wt]  <= r_c_d[i];
        r_x_q[wt]  <= r_x_d[i];
        r_s_q[wt]  <= r_s_d[i];
        r_f_q[wt]  <= r_f_d[i];
        r_pn_q[wt] <= r_pn_d[i];
      end
    end
  end

  // ---- Fix C：窗命中寄存（r_win_q / r_win_race_q）------------------------
  //   `win_hit(head_next + l)` 与 `win_hit(refill_tag[l])` 都只依赖 head_next / head_q，
  //   与组形成锥并行；hw 重填块把它们当寄存器读，`in_win_t` 不再穿过 win_hit 的
  //   两次 8 bit 序比较。（基值见 hw 重填块的 `refill_word[i]` 取法。）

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

endmodule
