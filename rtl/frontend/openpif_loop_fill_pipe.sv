// openpif_loop_fill_pipe.sv — loop buffer 填充窗口的**流水化**实现（2-01 深度化实验）
//
// 职责
//   与 openpif_loop_fill_win(.IMPL(1)) **逐拍等价**，但把原来一条 ~94 级的组合锥
//   按 3 个切点拆成 2/3/4 级，用于测「每加一级流水能把 levels/arrival 压多少、
//   CPI 付多少」的 Pareto 曲线。模块**自带**窗口态寄存器（与最后一级 state 相关
//   级同拍读写），调用方只提供 lane 流与锚点。
//
// 切点（`STG`）
//   STG=2：cut ① —— walk（相邻连续性 / 前缀）之后，窗口态相关部分之前。
//   STG=3：cut ② —— 在 cut ① 之外，再把 tail（压实落槽 / 写口数据 / 使能）前移一级。
//   STG=4：cut ③ —— 再把 fill→loopbuf 边界整束打拍（~700 flop bundle）。
//
// 结构性约束（为什么只能这样切 —— TS-27 已用实测证伪过错误切法）
//   填充窗口是**每 lane 批一次的状态递推**：`state_n = f(state_{n-1}, batch_n)`，
//   `state` = {active, base, next, len, prev_br}。递推环必须在**同一拍内闭合**：
//   若 state 相关逻辑与 lane 流分处不同级，state 就会落后 lane 批若干拍，
//   出现过同一批 lane 被反复重扫、窗口永不推进（TS-27：fill depth=10 uop、
//   hit cycles=0 ⇒ loop 永不 arm）。因此本实现的分级原则是：
//     - **S 级（state 相关）读 state、写 state，不可再切**；
//     - S 之前的 A 级只做**与窗口态无关**的预计算（相邻 lane 连续、合法、后继 PC）；
//     - S 之后的 C/D 级只产出 fill 写口，不回喂 state。
//   lane 批与其"上一批之后的状态"**同拍**进入 S（state 寄存器由 S 的输出直接写），
//   于是每拍仍处理 1 批 lane —— 填充速率与功能完全不变，只多 L 拍延迟。
//
// flush / kill（每级一束，同拍作废）
//   `flush_all_i` 是单拍脉冲，而 lane 批要经过 L 级才落到 loopbuf 写口：
//   每一级都带一条 flush 移位链（`flush_d[]`），任一级看到链上有 flush 就
//   **同拍**（a）清窗口态、（b）压住 `fill_valid/fill_abort/fill_last`。
//   这保证「已作废的 fill 绝不会写进 loopbuf」——包括 E1 mispredict
//   （`fe_redirect_valid_i` 在 flush_all 里）与 fence.i/trap。
//
// @spec-ref spec/design/microarch/frontend.md §6（loop buffer 体识别/闭合）
// @spec-invariant 与 openpif_loop_fill_win(.IMPL(1)) 逐位等价（延迟 STG-1 拍）；
//   verification/tb/unit/frontend/tb_loop_fill_pipe.sv 用 1e6 向量逐拍对拍全部 fill 输出与窗口态。
// @agent-caution STG 只允许 2..4：再深就没有可切的"与 state 无关"段了，硬切会
//   重现 TS-27 的错拍；要更深必须改递推率（放慢填充）或换算法。
// @spec-invariant **本模块的输入是"同一拍握手"的，禁止单侧打拍**（T-48 负结果）：
//   `ibuf_rd_valid/pc/inst/len/pred/ptaken/exc_valid` 与 `dec_ready/dec_acc_num` 描述的是
//   **同一拍**被 rename 接收的那批 lane。把任一侧（哪怕是"输入斜寄存器"）打一拍，都会让
//   "被接收的 lane"与"算出的前驱/前缀"错批 ⇒ 假 `fill_abort`、假 arm、窗口错位
//   （`tb_loop_fill_pipe` 1e6 向量直接红）。要加深流水，只能寄存**握手之后**的量
//   （`ok/anc_hit/前缀秩`），并且必须重推 arm/abort 的相位 —— 那需要本 TB 的对拍模型一起改。
//   块级 flat 的"fill 链太深"应优先在**零延迟**方向解决（T-48 两笔：连续性判据用已算好的
//   后继 PC、前缀秩改两两归并），而不是加拍。
module openpif_loop_fill_pipe
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fe_types_pkg::*;
#(
    parameter int  STG      = 2,      // 流水级数 2..4（见上）
    // 变异体钩子（**仅**供等价 TB 自校验：证明比较逻辑能抓错）：丢掉 prevbr 判据。
    // 综合与正常仿真恒 0（常量折叠后无逻辑）。
    parameter bit  MUTANT   = 1'b0,
    parameter int  CORE_W   = CORE_WIDTH,
    parameter int  LOOP_WR  = LOOP_WR_PORTS
) (
    input  logic                          clk_i,
    input  logic                          rst_n_i,

    // ---- ibuf 读口本拍呈现的 lane（组合，当拍被 rename 消费的那批）---------
    input  logic [CORE_W-1:0]             ibuf_rd_valid_i,
    input  logic [CORE_W-1:0][VA_W-1:0]   ibuf_rd_pc_i,
    // 零拍锥分解（2026-11-28）：上面 `ibuf_rd_pc_i` 若来自写→读直通，则它挂在
    // "F3 对齐加法 → 写口 → 直通 mux"这条长锥上；而连续性判据
    // `pc[i] == pc[pidx] + len[pidx]` 里**组基址在两边相消**，故直通拍改用
    // `ibuf_rd_ofs_i`（写组每 lane 的 pc 相对组基址的 8 bit 偏移）+ 8 bit 加法。
    // `ibuf_rd_pc_arr_i` 是阵列侧 pc（不经直通 mux），只在非直通拍用。
    input  logic [CORE_W-1:0][VA_W-1:0]   ibuf_rd_pc_arr_i,
    input  logic [CORE_W-1:0][7:0]        ibuf_rd_ofs_i,
    input  logic                          ibuf_rd_ofs_vld_i,
    input  logic [CORE_W-1:0][31:0]       ibuf_rd_inst_i,
    input  logic [CORE_W-1:0][1:0]        ibuf_rd_len_i,
    input  logic [CORE_W-1:0][5:0]        ibuf_rd_pred_i,
    input  logic [CORE_W-1:0]             ibuf_rd_ptaken_i,
    input  logic [CORE_W-1:0]             ibuf_rd_exc_valid_i,
    input  logic                          dec_ready_i,
    input  logic [2:0]                    dec_acc_num_i,

    // ---- flush（redirect/trap/fence.i 的单拍脉冲）--------------------------
    input  logic                          flush_all_i,

    // ---- 锚点（BPU taken 目标寄存器）与应用门控 ----------------------------
    input  logic                          cand_valid_i,
    input  logic [VA_W-1:0]               cand_target_i,
    input  logic                          loop_armed_i,
    input  logic                          loop_overflow_i,

    // ---- 本拍写入 loopbuf 的 lane 组（延迟 STG-1 拍）-----------------------
    output logic                          fill_valid_o,
    output logic [LOOP_WR-1:0][VA_W-1:0]  fill_pc_o,
    output logic [LOOP_WR-1:0][31:0]      fill_inst_o,
    output logic [LOOP_WR-1:0][1:0]       fill_len_o,
    output logic [LOOP_WR-1:0][VA_W-1:0]  fill_next_pc_o,
    output logic [LOOP_WR-1:0]            fill_is_branch_o,
    output logic [2:0]                    fill_cnt_o,
    output logic                          fill_last_o,
    output logic [VA_W-1:0]               fill_base_o,
    output logic                          fill_abort_o,

    // ---- 观测（等价 TB / 断言；fetch_top 里接空）--------------------------
    output logic                          win_active_o,
    output logic [VA_W-1:0]               win_base_o,
    output logic [VA_W-1:0]               win_next_o,
    output logic [7:0]                    win_len_o,
    output logic                          win_prev_br_o
);

  // =========================================================================
  // 窗口态（S 级读写；本模块拥有）
  // =========================================================================
  logic                win_active_q;
  logic [VA_W-1:0]     win_base_q;
  logic [VA_W-1:0]     win_next_q;
  logic [7:0]          win_len_q;
  logic                win_prev_br_q;

  assign win_active_o  = win_active_q;
  assign win_base_o    = win_base_q;
  assign win_next_o    = win_next_q;
  assign win_len_o     = win_len_q;
  assign win_prev_br_o = win_prev_br_q;

  // flush 延迟一拍：每一级的 kill 束 = 当拍 flush | 上一拍 flush
  // （批在 A 级捕获，S 级同拍读写的窗口态必须连"捕获拍的那次 flush"一起作废）
  logic flush_d1;
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) flush_d1 <= 1'b0;
    else          flush_d1 <= flush_all_i;
  end

  // 单条 lane 合法性：预译码位 + opcode 兜住 SYSTEM/MISC-MEM（与 IMPL=1 同一实现）
  /* verilator lint_off UNUSEDSIGNAL */  // 形参按字段切片使用
  function automatic logic loop_lane_legal(input logic [31:0] inst, input logic [5:0] pred);
    logic [6:0] opc;
    opc = inst[6:0];
    loop_lane_legal = !pred[4] && !pred[1] && !pred[0] &&
                      (opc != 7'h0f) && (opc != 7'h73);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // =========================================================================
  // A 级：**与窗口态无关**的 lane 预计算
  //   ok[]        ：本拍真正被 rename 接收的 lane（I-19：只看 dec_acc_num 前缀）
  //   anc_hit/l   ：锚点（cand）在本批 lane 里的落点（最低位匹配；armed/overflow 门控）
  //   pidx_ok[]   ：假设"窗口已开"（part == ok）时的前一条参与 lane
  //   pidx_st[]   ：假设"窗口未开"（part == ok && i >= anc_l）时的前一条参与 lane
  //   注意：两套假设都不含窗口态，所以可以安全地放在 S 之前打拍。
  // =========================================================================
  logic [CORE_W-1:0] ok;
  always_comb begin
    for (int i = 0; i < CORE_W; i++)
      ok[i] = ibuf_rd_valid_i[i] && dec_ready_i && (i < int'(dec_acc_num_i)) &&
              !ibuf_rd_exc_valid_i[i];
  end

  logic        anc_hit;
  logic [2:0]  anc_l;
  always_comb begin
    anc_hit = 1'b0;
    anc_l   = 3'd0;
    if (cand_valid_i && !loop_armed_i && !loop_overflow_i && (|ok)) begin
      for (int i = CORE_W-1; i >= 0; i--)
        if (ok[i] && (ibuf_rd_pc_i[i] == cand_target_i)) begin
          anc_hit = 1'b1;
          anc_l   = 3'(i);
        end
    end
  end

  // ---- T-48：前缀秩由 6×6 **串行扫描**（~10 级）改成"两两归并 + 3→1 选择"（~4 级）----
  //   语义逐位相同：`pex[i]` = ∃j<i `sel[j]`；`pidx[i]` = 其中**最大**的 j（空则 3'd7 = don't-care）。
  //   全部**平面声明**（不要在 always_comb 的循环体里声明临时量：那是静态变量，
  //   多轮迭代会 last-write-wins —— 实测会得出错误的 pidx）。
  //   等价性：verification/tb/pfx 穷举 64 种 ok × 6 种 anc_l × 6 lane，与串行扫描 0 mismatch。
  //   2026-12-06（I-FETCH-400）：**未开窗链（st）不再另建一套 pair 归并**。
  //   旧实现把 `ok` 先用锚点掩成 `ok_anc[j] = ok[j] && (j >= anc_l)`，再跑一遍
  //   3→1 归并 —— 两套归并串在 `dec_acc_num → ok → … → pidx_st` 这条块级 −0.10
  //   的锥上。因为掩码关于 j 单调，`max{j<i | ok[j] && j>=anc_l}` 就等于
  //   `(pmax_ok[i] >= anc_l) ? pmax_ok[i] : 空`，其中 pmax_ok = ok 链的 pidx。
  //   ⇒ st 链 = ok 链 + 一次 3 bit 比较 + 选择，判定逐位相同（见 tb_loop_fill_equiv
  //   1e6 向量；ok/anc_l 的 64×6×6 组合在 verification/tb/pfx 内穷举）。
  logic [CORE_W-1:0] pex_ok;
  logic [CORE_W-1:0] pex_st;
  logic [2:0]        pidx_ok [CORE_W];
  logic [2:0]        pidx_st [CORE_W];
  logic [2:0]        po [3*CORE_W];   // [lane*3 + pair]：ok 链的 pair 胜者
  assign po[0] = (ok[1] && (1 < 0)) ? 3'd1 : ((ok[0] && (0 < 0)) ? 3'd0 : 3'd7);
  assign po[1] = (ok[3] && (3 < 0)) ? 3'd3 : ((ok[2] && (2 < 0)) ? 3'd2 : 3'd7);
  assign po[2] = (ok[5] && (5 < 0)) ? 3'd5 : ((ok[4] && (4 < 0)) ? 3'd4 : 3'd7);
  assign po[3] = (ok[1] && (1 < 1)) ? 3'd1 : ((ok[0] && (0 < 1)) ? 3'd0 : 3'd7);
  assign po[4] = (ok[3] && (3 < 1)) ? 3'd3 : ((ok[2] && (2 < 1)) ? 3'd2 : 3'd7);
  assign po[5] = (ok[5] && (5 < 1)) ? 3'd5 : ((ok[4] && (4 < 1)) ? 3'd4 : 3'd7);
  assign po[6] = (ok[1] && (1 < 2)) ? 3'd1 : ((ok[0] && (0 < 2)) ? 3'd0 : 3'd7);
  assign po[7] = (ok[3] && (3 < 2)) ? 3'd3 : ((ok[2] && (2 < 2)) ? 3'd2 : 3'd7);
  assign po[8] = (ok[5] && (5 < 2)) ? 3'd5 : ((ok[4] && (4 < 2)) ? 3'd4 : 3'd7);
  assign po[9] = (ok[1] && (1 < 3)) ? 3'd1 : ((ok[0] && (0 < 3)) ? 3'd0 : 3'd7);
  assign po[10] = (ok[3] && (3 < 3)) ? 3'd3 : ((ok[2] && (2 < 3)) ? 3'd2 : 3'd7);
  assign po[11] = (ok[5] && (5 < 3)) ? 3'd5 : ((ok[4] && (4 < 3)) ? 3'd4 : 3'd7);
  assign po[12] = (ok[1] && (1 < 4)) ? 3'd1 : ((ok[0] && (0 < 4)) ? 3'd0 : 3'd7);
  assign po[13] = (ok[3] && (3 < 4)) ? 3'd3 : ((ok[2] && (2 < 4)) ? 3'd2 : 3'd7);
  assign po[14] = (ok[5] && (5 < 4)) ? 3'd5 : ((ok[4] && (4 < 4)) ? 3'd4 : 3'd7);
  assign po[15] = (ok[1] && (1 < 5)) ? 3'd1 : ((ok[0] && (0 < 5)) ? 3'd0 : 3'd7);
  assign po[16] = (ok[3] && (3 < 5)) ? 3'd3 : ((ok[2] && (2 < 5)) ? 3'd2 : 3'd7);
  assign po[17] = (ok[5] && (5 < 5)) ? 3'd5 : ((ok[4] && (4 < 5)) ? 3'd4 : 3'd7);
  assign pex_ok[0] = (po[2] != 3'd7) || (po[1] != 3'd7) || (po[0] != 3'd7);
  assign pidx_ok[0] = (po[2] != 3'd7) ? po[2] : ((po[1] != 3'd7) ? po[1] : po[0]);
  assign pex_ok[1] = (po[5] != 3'd7) || (po[4] != 3'd7) || (po[3] != 3'd7);
  assign pidx_ok[1] = (po[5] != 3'd7) ? po[5] : ((po[4] != 3'd7) ? po[4] : po[3]);
  assign pex_ok[2] = (po[8] != 3'd7) || (po[7] != 3'd7) || (po[6] != 3'd7);
  assign pidx_ok[2] = (po[8] != 3'd7) ? po[8] : ((po[7] != 3'd7) ? po[7] : po[6]);
  assign pex_ok[3] = (po[11] != 3'd7) || (po[10] != 3'd7) || (po[9] != 3'd7);
  assign pidx_ok[3] = (po[11] != 3'd7) ? po[11] : ((po[10] != 3'd7) ? po[10] : po[9]);
  assign pex_ok[4] = (po[14] != 3'd7) || (po[13] != 3'd7) || (po[12] != 3'd7);
  assign pidx_ok[4] = (po[14] != 3'd7) ? po[14] : ((po[13] != 3'd7) ? po[13] : po[12]);
  assign pex_ok[5] = (po[17] != 3'd7) || (po[16] != 3'd7) || (po[15] != 3'd7);
  assign pidx_ok[5] = (po[17] != 3'd7) ? po[17] : ((po[16] != 3'd7) ? po[16] : po[15]);
  // st 链：`ok` 链 ∩ [anc_l, i)。pidx_ok=7 是空哨兵（7 > 任何 lane 下标），
  // 必须先用 pex_ok 挡住，否则 `7 >= anc_l` 恒真。
  always_comb begin
    for (int i = 0; i < CORE_W; i++) begin
      pex_st[i]  = pex_ok[i] && (pidx_ok[i] >= anc_l);
      pidx_st[i] = pex_st[i] ? pidx_ok[i] : 3'd7;
    end
  end

  // ---- A 级：后继 PC / 连续性 / 前一条是否 predicted-taken 分支 / 合法 ----
  logic [CORE_W-1:0][VA_W-1:0] take_nx;
  // 阵列腿的连续性判据改在**低字节（mod 256）域**做（见下），不再需要
  // `pc_arr + len` 的 38 bit 加法结果 ⇒ `take_nx_arr` 整体删除。
  //
  // @spec-why `pidx_ok/pidx_st` 的哨兵值就是 **3'd7**（= 本 lane 没有前驱），它是
  //   3 位指针的全 1，而不是 CORE_W=6 的合法下标。凡"以 pidx 索引"的表 MUST 含
  //   第 7 项且该槽恒 0：把表声明成 `[CORE_W:0]`（= 7 项，只到下标 6）后读
  //   `tbl[3'd7]` 是**越过末项一格**的越界读 —— SV 对越界数组读是未定义（4 态
  //   仿真取 X、综合取 don't-care，2 态仿真器的取值是实现相关的），不得依赖。
  //   ⇒ 本块所有 pidx 索引表统一扩到 PICK_N=8 项（3 位全值域），槽 CORE_W..7 写 0，
  //   使"无前驱"的哨兵值有一个**定义好的**槽（0），与仿真器/综合工具无关。
  //   取值不泄漏到功能：`pidx == 3'd7` ⟺ `pex == 0`，该 lane 的连续性/前驱分支
  //   判据在 S 级被 `b1_pex_*` 选掉（改用窗口态），故槽值 0 与任何值等价。
  localparam int PICK_N = 8;               // ≥ 2^3：覆盖 3 位 pidx 的值域
  logic [PICK_N-1:0][7:0]      pc_arr_lo;  // 阵列 pc 的低字节（bit 7:0）
  logic [PICK_N-1:0][VA_W-9:0] pc_arr_hi;  // 阵列 pc 的高段（bit VA_W-1:8）
  logic [PICK_N-1:0][7:0]      len_arr8;   // len_bytes(len) 的 8 bit 形式
  // 偏移域（直通拍）与阵列腿（非直通拍）各一套；`pidx == 3'd7` 落在哨兵槽（0）。
  logic [PICK_N-1:0][7:0]      off_nx;
  logic [7:0]                  ofs_x  [CORE_W];
  logic [5:0]                  tn_lo [PICK_N];   // pc[5:0] + len（mod 64）
  // `pc[5:0] + len ≥ 64` 的进位（= 原 tn_lo[6]）：写成对 pc[5:1] 的幅度比较，
  // 避免 DC 把它映射成 7 级串联 AND（块级 `fif_len_q → b1_take_nx` 的锥）。
  //   len==4（2'd0）⇒ pc[5:0] ≥ 60 ⇔ pc[5:1] ≥ 30；len==2 ⇒ ≥ 62 ⇔ pc[5:1] == 31。
  logic [CORE_W-1:0]           tn_lo_cy;
  logic [VA_W-7:0]             tn_hi [PICK_N];
  logic [VA_W-7:0]             tn_hi_p1 [PICK_N];
  // `tn_hi_p1 = pc[VA-1:6] + 1` 的进位 = 低位全 1 的 AND 前缀。原式让 DC 在面积
  // 压力下选了 ripple（块级实测 14 级 HA 串联、0.19 ns，`fif_pc_q → b1_take_nx`
  // 的锥尾）；这里显式写成 Hillis-Steele 前缀（log 深度），与 ripple 逐位同值。
  logic [VA_W-7:0]             hipfx [CORE_W];
  // `ibuf_rd_ptaken_i/_pred_i` 是 CORE_W=6 项的**端口**（宽度/端口数不改，DoD-0）
  // ⇒ 模块内做哨兵补齐副本，槽 6/7 同样恒 0，供 `pbr_*` 用 pidx 索引。
  logic [PICK_N-1:0]           ptaken_x;
  logic [PICK_N-1:0][5:0]      pred_x;
  logic [CORE_W-1:0]           contig_ok, pbr_ok, contig_st, pbr_st, legal;
  logic [CORE_W-1:0]           contig_ok_arr, contig_st_arr;
  // 阵列腿（非直通拍）改「选择性后算」：每个前驱 j 的后继 PC（低字节 + 进位 +
  // 高段）**先并行算好**，6×8 个 (lane i, 前驱 j) 相等位也并行出；pidx 只在最后
  // 做 8:1 选择。旧的"pidx → mux pc_arr → 8 bit 减 → 29 bit 加进位 → 相等"把
  // 6 级进位链和 29 bit 加法都放在 pidx 之后（块级 −0.10 的锥尖）。
  // 逐位等价：`pc_i == pc_j + len_j` ⇔ 低字节 `pc_i[7:0] == (pc_j[7:0]+len_j) mod 256`
  // 且高段 `pc_i[VA-1:8] == pc_j[VA-1:8] + carry`（与旧式的减法比较同值）。
  logic [PICK_N-1:0][7:0]         succ_lo;   // 前驱 j 的后继低字节
  logic [PICK_N-1:0]              succ_cy;   // 低字节进位
  logic [PICK_N-1:0][VA_W-9:0]    succ_hi;   // 前驱 j 的后继高段
  logic [PICK_N-1:0]              arr_eq [CORE_W];  // [lane][前驱 j]
  always_comb begin
    for (int i = 0; i < PICK_N; i++) begin
      off_nx[i]      = 8'd0;
      ptaken_x[i]    = 1'b0;
      pred_x[i]      = '0;
      tn_lo[i]       = 6'd0;
      tn_hi[i]       = '0;
      tn_hi_p1[i]    = '0;
      pc_arr_lo[i]   = 8'd0;
      pc_arr_hi[i]   = '0;
      len_arr8[i]    = 8'd0;
    end
    // 零拍锥尾拆分：`pc + len`（len ∈ {2,4}，偶数）的 38 bit 进位链改成
    // "低位 6 bit 加 + 行 +1 并行预算 + 末级 1 级 2:1"，逐位等价。
    for (int i = 0; i < CORE_W; i++) begin
      tn_hi[i]     = ibuf_rd_pc_i[i][VA_W-1:6];
      hipfx[i]     = tn_hi[i];
      tn_lo[i]     = ibuf_rd_pc_i[i][5:0] + 6'(fe_len_bytes(ibuf_rd_len_i[i]));
      tn_lo_cy[i]  = (ibuf_rd_len_i[i] == 2'd0) ? (ibuf_rd_pc_i[i][5:1] >= 5'd30)
                                                : (ibuf_rd_pc_i[i][5:1] == 5'd31);
      pc_arr_lo[i] = ibuf_rd_pc_arr_i[i][7:0];
      pc_arr_hi[i] = ibuf_rd_pc_arr_i[i][VA_W-1:8];
      len_arr8[i]  = 8'(fe_len_bytes(ibuf_rd_len_i[i]));
      ptaken_x[i]  = ibuf_rd_ptaken_i[i];
      pred_x[i]    = ibuf_rd_pred_i[i];
    end
    for (int i = 0; i < CORE_W; i++)
      ofs_x[i] = ibuf_rd_ofs_i[i];
    // ---- `hi + 1` 的进位：低位全 1 的 AND 前缀（Hillis-Steele，6 轮）-------
    // sum[j] = hi[j] ^ (&hi[j-1:0])，逐位等于 hi+1（与 ripple 同值）。
    for (int s = 0; (1 << s) < (VA_W-6); s++)
      for (int i = 0; i < CORE_W; i++)
        hipfx[i] = hipfx[i] &
                   ((hipfx[i] << (1 << s)) | ~({(VA_W-6){1'b1}} << (1 << s)));
    for (int i = 0; i < CORE_W; i++)
      tn_hi_p1[i] = tn_hi[i] ^ ((hipfx[i] << 1) | {{(VA_W-7){1'b0}}, 1'b1});
    // ---- 每个前驱 j 的后继 PC（低字节 + 进位 + 高段）一次算好 --------------
    // 槽 6/7（哨兵）恒 0 + 0 ⇒ succ=0，与旧式"pc_arr[7]=0 / len[7]=0"同值。
    for (int j = 0; j < PICK_N; j++) begin
      {succ_cy[j], succ_lo[j]} = {1'b0, pc_arr_lo[j]} + {1'b0, len_arr8[j]};
      succ_hi[j] = pc_arr_hi[j] + {{(VA_W-9){1'b0}}, succ_cy[j]};
    end
    for (int i = 0; i < CORE_W; i++) begin
      take_nx[i]   = {tn_lo_cy[i] ? tn_hi_p1[i] : tn_hi[i], tn_lo[i]};
      // 偏移域后继：`ofs[pidx] + len_bytes(len[pidx])`，mod 256。组基址相消，
      // 因此与 `pc[i] == pc[pidx] + len[pidx]` 逐位等价（同一组内两 lane 的
      // 偏移差 ∈ [-64, 64]，不会绕 256 产生假等）。
      off_nx[i]    = ofs_x[i] + 8'(fe_len_bytes(ibuf_rd_len_i[i]));
      // 阵列腿：先算好每个前驱 j 的后继（低字节进位 + 高段 +1），再算
      // 6×8 个相等位；pidx 只做末级选择（见上方声明处）。
      arr_eq[i][0] = (pc_arr_lo[i] == succ_lo[0]) && (pc_arr_hi[i] == succ_hi[0]);
      arr_eq[i][1] = (pc_arr_lo[i] == succ_lo[1]) && (pc_arr_hi[i] == succ_hi[1]);
      arr_eq[i][2] = (pc_arr_lo[i] == succ_lo[2]) && (pc_arr_hi[i] == succ_hi[2]);
      arr_eq[i][3] = (pc_arr_lo[i] == succ_lo[3]) && (pc_arr_hi[i] == succ_hi[3]);
      arr_eq[i][4] = (pc_arr_lo[i] == succ_lo[4]) && (pc_arr_hi[i] == succ_hi[4]);
      arr_eq[i][5] = (pc_arr_lo[i] == succ_lo[5]) && (pc_arr_hi[i] == succ_hi[5]);
      arr_eq[i][6] = (pc_arr_lo[i] == succ_lo[6]) && (pc_arr_hi[i] == succ_hi[6]);
      arr_eq[i][7] = (pc_arr_lo[i] == succ_lo[7]) && (pc_arr_hi[i] == succ_hi[7]);
      contig_ok_arr[i] = arr_eq[i][pidx_ok[i]];
      contig_st_arr[i] = arr_eq[i][pidx_st[i]];
      // T-48：连续性判据不再**现算**前驱的后继 PC（38 bit 加法），改用同一拍
      // 已经算好的 `take_nx[pidx]`（`pc[pidx] + len_bytes(len[pidx])`，逐位同式）。
      // 38 bit 加法从"pidx → mux → 加法 → 比较"这条锥上摘掉，只剩 mux + 比较。
      contig_ok[i] = ibuf_rd_ofs_vld_i ? (ofs_x[i] == off_nx[pidx_ok[i]])
                                       : contig_ok_arr[i];
      contig_st[i] = ibuf_rd_ofs_vld_i ? (ofs_x[i] == off_nx[pidx_st[i]])
                                       : contig_st_arr[i];
      pbr_ok[i]    = ptaken_x[pidx_ok[i]] && !pred_x[pidx_ok[i]][4];
      pbr_st[i]    = ptaken_x[pidx_st[i]] && !pred_x[pidx_st[i]][4];
      legal[i]     = loop_lane_legal(ibuf_rd_inst_i[i], ibuf_rd_pred_i[i]);
    end
  end

  // =========================================================================
  // b1：A/S 边界（cut ①）
  // =========================================================================
  logic [CORE_W-1:0]           b1_ok;
  logic [CORE_W-1:0][VA_W-1:0] b1_pc;
  logic [CORE_W-1:0][31:0]     b1_inst;
  logic [CORE_W-1:0][1:0]      b1_len;
  logic [CORE_W-1:0]           b1_ptaken;
  logic [CORE_W-1:0]           b1_isbr;
  logic [CORE_W-1:0]           b1_jalr;
  logic [CORE_W-1:0][VA_W-1:0] b1_take_nx;
  logic [CORE_W-1:0]           b1_legal;
  logic [CORE_W-1:0]           b1_pex_ok, b1_pbr_ok, b1_contig_ok;
  logic [CORE_W-1:0]           b1_pex_st, b1_pbr_st, b1_contig_st;
  logic                        b1_anc_hit;
  logic [2:0]                  b1_anc_l;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      b1_ok       <= '0;
      b1_anc_hit  <= 1'b0;
      b1_anc_l    <= '0;
      b1_legal    <= '0;
      b1_pex_ok   <= '0;
      b1_pbr_ok   <= '0;
      b1_contig_ok<= '0;
      b1_pex_st   <= '0;
      b1_pbr_st   <= '0;
      b1_contig_st<= '0;
    end else begin
      // flush 当拍不得把已作废的 lane 继续带下去（kill 链之外的二重保险）
      b1_ok        <= flush_all_i ? '0 : ok;
      b1_anc_hit   <= flush_all_i ? 1'b0 : anc_hit;
      b1_anc_l     <= anc_l;
      b1_pc        <= ibuf_rd_pc_i;
      b1_inst      <= ibuf_rd_inst_i;
      b1_len       <= ibuf_rd_len_i;
      b1_ptaken    <= ibuf_rd_ptaken_i;
      for (int i = 0; i < CORE_W; i++) begin
        b1_isbr[i] <= ibuf_rd_pred_i[i][5];
        b1_jalr[i] <= ibuf_rd_pred_i[i][4];
      end
      b1_take_nx   <= take_nx;
      b1_legal     <= legal;
      b1_pex_ok    <= pex_ok;
      b1_pbr_ok    <= pbr_ok;
      b1_contig_ok <= contig_ok;
      b1_pex_st    <= pex_st;
      b1_pbr_st    <= pbr_st;
      b1_contig_st <= contig_st;
    end
  end

  // =========================================================================
  // S 级：state 相关（窗口推进 + 入体判定）。**读 state、写 state，同一拍闭合**
  // =========================================================================
  logic                kill_s;
  assign kill_s = flush_all_i | flush_d1;

  // 窗口起点：已开窗 ⇒ lane 0 起；未开 ⇒ 锚点 lane 起
  logic [VA_W-1:0] b1_pc_anc;
  always_comb begin
    b1_pc_anc = b1_pc[b1_anc_l];
  end

  logic [CORE_W-1:0] part;
  logic [VA_W-1:0] base_used;
  logic [CORE_W-1:0][7:0] take_b4;
  logic [CORE_W-1:0][7:0] len_b4;
  // take_b4 的平衡前缀临时（3 bit 够：≤5）与长度阈值（128 − 已填长度）
  logic [CORE_W-1:0][2:0] tb_cur, tb_nxt;
  logic [7:0]             base_len, thr_take;
  logic [CORE_W-1:0] contig_s, pbr_s, cnd;
  logic [CORE_W-1:0] term, take, f1st;
  logic [CORE_W-1:0] start_v_lane;
  logic              close_hit;
  /* verilator lint_off UNUSEDSIGNAL */  // close_l 仅调试/断言用
  logic [2:0]        close_l;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [2:0]        cnt;
  logic              any_take;
  logic              last_v;
  logic [2:0]        last_l;

  always_comb begin
    for (int i = 0; i < CORE_W; i++) begin
      part[i]      = b1_ok[i] && (win_active_q || (b1_anc_hit && (i >= int'(b1_anc_l))));
      start_v_lane[i] = part[i];
    end
    // `take_b4[i]` = Σ_{j<i} part[j]：两两归并 + 3 轮 3 bit 前缀（3 级），
    // 替代原来"j<i 逐个 +1"的 5 个串联 8 bit 加（块级 −0.08 的锥尖之一）。
    for (int i = 0; i < CORE_W; i++) tb_cur[i] = {2'b0, part[i]};
    for (int s = 0; s < 3; s++) begin
      for (int i = 0; i < CORE_W; i++)
        tb_nxt[i] = (i >= (1 << s)) ? 3'(tb_cur[i] + tb_cur[i - (1 << s)]) : tb_cur[i];
      for (int i = 0; i < CORE_W; i++) tb_cur[i] = tb_nxt[i];
    end
    // `len_b4[i] >= 128` ⇔ `take_b4[i] >= 128 − base_len`：把 8 bit 加从
    // "anc_l → 计数 → 加 → 比较"这条锥上摘掉（阈值只依赖 reg 的 win_len）。
    base_len = win_active_q ? win_len_q : 8'd0;
    thr_take = 8'(8'd128 - base_len);
    for (int i = 0; i < CORE_W; i++) begin
      take_b4[i]   = (i == 0) ? 8'd0 : {5'b0, tb_cur[i-1]};
      len_b4[i]    = base_len + take_b4[i];
      // ---- 连续性 / 前一条分支（窗口态在这里进入，且只影响 lane 0 或缺前驱的 lane）
      if (win_active_q) begin
        contig_s[i] = b1_pex_ok[i] ? b1_contig_ok[i] : (b1_pc[i] == win_next_q);
        pbr_s[i]    = b1_pex_ok[i] ? b1_pbr_ok[i]    : win_prev_br_q;
      end else begin
        contig_s[i] = b1_pex_st[i] ? b1_contig_st[i] : (b1_pc[i] == b1_pc_anc);
        pbr_s[i]    = b1_pex_st[i] ? b1_pbr_st[i]    : 1'b0;
      end
      if (MUTANT && win_active_q && b1_pex_ok[i]) pbr_s[i] = 1'b0;
      cnd[i]       = part[i] && (!contig_s[i] || pbr_s[i] || !b1_legal[i] ||
                                 ({5'b0, take_b4[i][2:0]} >= thr_take));
    end
    // 终止前缀 OR（4 轮并行前缀，与 IMPL=1 同构）
    begin
      automatic logic [CORE_W-1:0] inc;
      for (int i = 0; i < CORE_W; i++) inc[i] = cnd[i];
      for (int s = 0; s < 3; s++)
        for (int i = CORE_W-1; i >= (1 << s); i--)
          inc[i] = inc[i] | inc[i - (1 << s)];
      term[0] = 1'b0;
      for (int i = 1; i < CORE_W; i++) term[i] = inc[i-1];
    end

    for (int i = 0; i < CORE_W; i++) begin
      take[i] = part[i] && !cnd[i] && !term[i];
      f1st[i] = cnd[i] && !term[i];
    end
    close_hit = 1'b0;
    close_l   = 3'd0;
    for (int i = 0; i < CORE_W; i++)
      if (f1st[i] && !contig_s[i] && (b1_pc[i] == base_used) && pbr_s[i] &&
          (len_b4[i] != 8'd0)) begin
        close_hit = 1'b1;
        close_l   = 3'(i);
      end
    cnt      = 3'd0;
    for (int i = 0; i < CORE_W; i++) if (take[i]) cnt = cnt + 3'd1;
    any_take = (|take);
    last_v   = 1'b0;
    last_l   = 3'd0;
    for (int i = 0; i < CORE_W; i++)
      if (take[i]) begin last_v = 1'b1; last_l = 3'(i); end
  end

  always_comb begin
    base_used = win_active_q ? win_base_q : b1_pc_anc;
  end

  // ---- 窗口态下一拍值（与 IMPL=1 逐条对应）----
  logic              s_act_nxt;
  logic [VA_W-1:0]   s_base_nxt;
  logic [VA_W-1:0]   s_next_nxt;
  logic [7:0]        s_len_nxt;
  logic              s_pbr_nxt;
  logic              start_v;

  assign start_v = win_active_q || b1_anc_hit;

  always_comb begin
    s_act_nxt  = win_active_q;
    s_base_nxt = win_base_q;
    s_next_nxt = win_next_q;
    s_len_nxt  = win_len_q;
    s_pbr_nxt  = win_prev_br_q;
    if (kill_s) begin
      s_act_nxt = 1'b0;
      s_len_nxt = 8'd0;
      s_pbr_nxt = 1'b0;
    end else if (start_v) begin
      if (close_hit) begin
        s_act_nxt = 1'b0;
        s_len_nxt = 8'd0;
        s_pbr_nxt = 1'b0;
      end else if (any_take) begin
        s_act_nxt  = 1'b1;
        s_base_nxt = base_used;
        s_next_nxt = b1_take_nx[last_l];
        s_len_nxt  = (win_active_q ? win_len_q : 8'd0) + {5'd0, cnt};
        s_pbr_nxt  = b1_ptaken[last_l] && !b1_jalr[last_l];
      end else if (!win_active_q) begin
        s_act_nxt = 1'b0;
        s_len_nxt = 8'd0;
        s_pbr_nxt = 1'b0;
      end
      // 终止（非回边闭合）⇒ 窗口态整体清零（与 IMPL=1 的 `|f1st && !close_hit` 同）
      if ((|f1st) && !close_hit) begin
        s_act_nxt = 1'b0;
        s_len_nxt = 8'd0;
        s_pbr_nxt = 1'b0;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      win_active_q  <= 1'b0;
      win_base_q    <= '0;
      win_next_q    <= '0;
      win_len_q     <= '0;
      win_prev_br_q <= 1'b0;
    end else begin
      win_active_q  <= s_act_nxt;
      win_base_q    <= s_base_nxt;
      win_next_q    <= s_next_nxt;
      win_len_q     <= s_len_nxt;
      win_prev_br_q <= s_pbr_nxt;
    end
  end

  // =========================================================================
  // C 级（STG>=3）：tail —— 压实落槽 + 写口数据 + 使能
  // D 级（STG>=4）：fill→loopbuf 边界整束打拍
  // =========================================================================
  // 先在 S 级算出「本批要写什么」（与 IMPL=1 的 fill_* 一一对应），再决定是否打拍。
  logic                        s_valid;
  logic [2:0]                  s_cnt;
  logic                        s_last;
  logic [VA_W-1:0]             s_base;
  logic                        s_abort;
  logic [2:0]                  slot [CORE_W];

  always_comb begin
    // slot = 本 lane 之前的 take 数（压实槽位）
    for (int i = 0; i < CORE_W; i++) begin
      slot[i] = 3'd0;
      for (int j = 0; j < CORE_W; j++)
        if (take[j] && (j < i)) slot[i] = slot[i] + 3'd1;
    end
  end

  always_comb begin
    s_valid = 1'b0;
    s_cnt   = 3'd0;
    s_last  = 1'b0;
    s_base  = win_base_q;
    s_abort = 1'b0;
    if (kill_s) begin
      // 同拍作废：不写、不 arm、不 abort
    end else if (start_v) begin
      s_valid = any_take;
      s_cnt   = cnt;
      s_base  = (any_take || close_hit) ? base_used : win_base_q;
      if (close_hit) begin
        s_valid = 1'b1;
        s_last  = 1'b1;
        s_base  = base_used;
      end else if (!any_take && !win_active_q) begin
        s_abort = 1'b1;      // 锚点存在但一条都没入体
      end
      if ((|f1st) && !close_hit) s_abort = 1'b1;
    end
  end

  // 本批要写进 loopbuf 的数据（未压实 → 用 slot 压实）
  logic [LOOP_WR-1:0][VA_W-1:0] s_pc;
  logic [LOOP_WR-1:0][31:0]     s_inst;
  logic [LOOP_WR-1:0][1:0]      s_len;
  logic [LOOP_WR-1:0][VA_W-1:0] s_next_pc;
  logic [LOOP_WR-1:0]           s_isbr;

  always_comb begin
    s_pc      = '0;
    s_inst    = '0;
    s_len     = '0;
    s_next_pc = '0;
    s_isbr    = '0;
    for (int i = 0; i < CORE_W; i++)
      if (take[i]) begin
        s_pc[slot[i]]      = b1_pc[i];
        s_inst[slot[i]]    = b1_inst[i];
        s_len[slot[i]]     = b1_len[i];
        s_isbr[slot[i]]    = b1_isbr[i];
        // 体尾分支的后继 = 回边目标（乐观值；下拍若没出现回边，窗口在跳变检查里被丢弃）
        s_next_pc[slot[i]] = b1_isbr[i] ? base_used : b1_take_nx[i];
      end
  end

  generate
  if (STG <= 2) begin : g_c_inline
    // cut ① 档：tail 与 S 同拍（只有 A/S 一级寄存器）
    assign fill_valid_o     = s_valid;
    assign fill_cnt_o       = s_cnt;
    assign fill_last_o      = s_last;
    assign fill_base_o      = s_base;
    assign fill_abort_o     = s_abort;
    assign fill_pc_o        = s_pc;
    assign fill_inst_o      = s_inst;
    assign fill_len_o       = s_len;
    assign fill_next_pc_o   = s_next_pc;
    assign fill_is_branch_o = s_isbr;
  end else begin : g_c_stage
    // =====================================================================
    // b2：S/C 边界（cut ②）
    // =====================================================================
    logic                        kill_c;
    logic [LOOP_WR-1:0][VA_W-1:0] c_pc;
    logic [LOOP_WR-1:0][31:0]     c_inst;
    logic [LOOP_WR-1:0][1:0]      c_len;
    logic [LOOP_WR-1:0][VA_W-1:0] c_next_pc;
    logic [LOOP_WR-1:0]           c_isbr;
    logic [2:0]                   c_cnt;
    logic                         c_valid, c_last, c_abort;
    logic [VA_W-1:0]              c_base;

    // 只在**本级的锁存时刻**覆盖与本批有关的 flush：flush(m)=捕获拍（由 kill_s 处理）、
    // flush(m+1)=当前拍。多带一个历史位会把「捕获前就已作废」的批次误杀
    // （实测：STG=4 因此丢掉 1% 的合法写口束）。
    assign kill_c = flush_all_i | flush_d1;

    always_ff @(posedge clk_i or negedge rst_n_i) begin
      if (!rst_n_i) begin
        c_valid <= 1'b0;
        c_last  <= 1'b0;
        c_abort <= 1'b0;
        c_cnt   <= 3'd0;
        c_base  <= '0;
      end else begin
        c_valid <= s_valid & ~kill_c;
        c_last  <= s_last  & ~kill_c;
        c_abort <= s_abort & ~kill_c;
        c_cnt   <= s_cnt;
        c_base  <= s_base;
        c_pc    <= s_pc;
        c_inst  <= s_inst;
        c_len   <= s_len;
        c_next_pc <= s_next_pc;
        c_isbr  <= s_isbr;
      end
    end

    if (STG <= 3) begin : g_d_inline
      assign fill_valid_o     = c_valid;
      assign fill_cnt_o       = c_cnt;
      assign fill_last_o      = c_last;
      assign fill_base_o      = c_base;
      assign fill_abort_o     = c_abort;
      assign fill_pc_o        = c_pc;
      assign fill_inst_o      = c_inst;
      assign fill_len_o       = c_len;
      assign fill_next_pc_o   = c_next_pc;
      assign fill_is_branch_o = c_isbr;
    end else begin : g_d_stage
      // =====================================================================
      // b3：fill→loopbuf 边界（cut ③，~700 flop 整束打拍）
      // =====================================================================
      logic                        kill_l;
      logic                        d_valid, d_last, d_abort;
      logic [2:0]                  d_cnt;
      logic [VA_W-1:0]             d_base;

      assign kill_l = flush_all_i | flush_d1;

      always_ff @(posedge clk_i or negedge rst_n_i) begin
        if (!rst_n_i) begin
          d_valid <= 1'b0;
          d_last  <= 1'b0;
          d_abort <= 1'b0;
          d_cnt   <= 3'd0;
          d_base  <= '0;
        end else begin
          d_valid <= c_valid & ~kill_l;
          d_last  <= c_last  & ~kill_l;
          d_abort <= c_abort & ~kill_l;
          d_cnt   <= c_cnt;
          d_base  <= c_base;
          fill_pc_o        <= c_pc;
          fill_inst_o      <= c_inst;
          fill_len_o       <= c_len;
          fill_next_pc_o   <= c_next_pc;
          fill_is_branch_o <= c_isbr;
        end
      end

      assign fill_valid_o = d_valid;
      assign fill_cnt_o   = d_cnt;
      assign fill_last_o  = d_last;
      assign fill_base_o  = d_base;
      assign fill_abort_o = d_abort;
    end
  end
  endgenerate

  // ---- 仅观测（避免 lint 未用告警；有功能语义的信号都有真实消费方）--------
  /* verilator lint_off UNUSEDSIGNAL */
  logic obs_unused;
  assign obs_unused = ^{last_v, start_v_lane, close_l, pidx_ok[0], pidx_st[0]};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule
