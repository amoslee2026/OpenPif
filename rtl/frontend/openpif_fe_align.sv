// openpif_fe_align.sv — F3/F4 顺序对齐扫描（I-189：从 fetch_pipe 抽取，可切实现）
//
// 职责
//   把 64 B 行数据按组起始偏移切成 ≤FETCH_INST 条指令，产出 ibuf 写 bundle 的
//   全部 lane 字段（inst/pc/len/uop_cnt/pred/ptaken/ptgt/ftq）、组是否还有后半
//   （w_more/w_next_off）、行尾跨行拼接寄存器（w_stitch_*），以及两个统计位
//   （page_cross / rvc_stitch）。fault 组不扫描，只产出一个携带异常的条目。
//
// 参数
//   FE_BR_OFF6      行内偏移域截断判据（6 bit 比较，见 fetch_pipe 同名参数注释）
//   ALIGN_IMPL_PREFIX  0 = legacy（串行 12 级扫描，逐字搬移自 fetch_pipe，默认）
//                      1 = 两遍分解（只读 2 bit 头部串偏移 + 并行尾段；等价性由
//                          verification/tb/unit/frontend/tb_align_equiv.sv 的 1e6 向量证明）
//                      reachability+rank/select 实现（I-189 第二步，尚未落地）
//
// 时钟/复位
//   纯组合（无时钟）。调用方（fetch_pipe）负责寄存，**必须保持单拍**：本模块
//   结果直接喂 F3 定案/改道挂起链（I-51/I-55 的 keep-set 论证依赖它同拍可用）。
//
// @spec-ref spec/design/microarch/frontend.md §5（F4 对齐/拼接/ibuf 记账）
// @spec-invariant 跨行拼接的 32 bit 指令，其 `uop.ftq_id` 取**低半所在组**的
//   `stitch_ftq_q`（I-103），否则会出现"零 uop 组"⇒ FTQ 永不归还 ⇒ 取指冻结。
// @agent-caution 搬移自 openpif_fetch_pipe（2026-11-25，I-189 抽取）：语义**逐字**
//   未改；改动此处必须同时跑 `verification/tb/unit/frontend`(18) + CoreMark i10（应 1,836,547）
//   与 `tb_align_equiv.sv`（legacy vs prefix 逐拍比对）。
module openpif_fe_align
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fe_types_pkg::*;
#(
    parameter bit FE_BR_OFF6         = 1'b0,
    parameter bit ALIGN_IMPL_PREFIX  = 1'b0,
    // 变异体钩子（**仅** 供 tb_align_equiv 证明"等价 TB 真能抓错"）：把行尾钳位
    // 从 64 改成 63。综合与正常仿真恒为 0（常量折叠后无逻辑）。
    parameter bit ALIGN_MUTANT       = 1'b0
) (
    // ---- 本拍对齐块的输入（fetch_pipe 的 al_* 选择结果）-------------------
    input  logic                al_valid,
    input  logic [VA_W-1:0]     al_pc,
    input  logic [511:0]        al_data,
    input  logic [6:0]          al_bytes,
    input  logic                al_bt,
    input  logic [VA_W-1:0]     al_branch_pc,
    input  logic [VA_W-1:0]     al_btgt,
    input  logic                al_fault,
    input  logic [FTQ_ID_W-1:0] al_ftq,
    input  logic [VA_W-1:0]     al_line_base,      // {al_pc[..:6],6'b0}（调用方也算）
    // 组后半（grp）与 stitched 指令前半（寄存器，来自 fetch_pipe）
    input  logic                grp_valid_q,
    input  logic [5:0]          grp_off_q,
    input  logic [5:0]          f3_pc_lo,        // 只需 F3 组的行内偏移
    input  logic                stitch_valid_q,
    input  logic [VA_W-1:0]     stitch_pc_q,
    input  logic [15:0]         stitch_hi_q,
    input  logic [FTQ_ID_W-1:0] stitch_ftq_q,
    input  logic                stitch_page_q,

    // ---- 结果（全部组合）--------------------------------------------------
    output logic [FETCH_INST-1:0][31:0]     w_inst,
    output logic [FETCH_INST-1:0][VA_W-1:0] w_pc,
    // 零拍锥分解：pc 相对 `al_line_base` 的 8 bit 偏移（mod 256），见 fe_emit.
    output logic [FETCH_INST-1:0][7:0]      w_ofs,
    output logic [FETCH_INST-1:0][1:0]      w_len,
    output logic [FETCH_INST-1:0][1:0]      w_uop,
    output logic [FETCH_INST-1:0][5:0]      w_pred,
    output logic [FETCH_INST-1:0]           w_ptaken,
    output logic [FETCH_INST-1:0][VA_W-1:0] w_ptgt,
    output logic [FETCH_INST-1:0][FTQ_ID_W-1:0] w_ftq,
    output logic [3:0]                      w_cnt,
    output logic                            w_more,
    output logic [5:0]                      w_next_off,
    output logic                            w_stitch_valid,
    output logic [VA_W-1:0]                 w_stitch_pc,
    output logic [15:0]                     w_stitch_hi,
    output logic                            w_stitch_page,
    output logic                            w_page_cross_hit,
    output logic                            w_rvc_stitch_hit
);

  // 预译码 / uop 信用：唯一实现在 openpif_fe_types_pkg（loop buffer 命中侧用同一份）
  function automatic fe_pred_t predecode(input logic [31:0] inst, input logic [1:0] len);
    predecode = fe_predecode(inst, len);
  endfunction

  function automatic logic [1:0] uop_count(input logic [31:0] inst, input logic [1:0] len);
    uop_count = fe_uop_count(inst, len);
  endfunction

  // 两套实现互斥（generate-if）：二者对**同一组输入**给出逐位相同的 w_*。
  // 换实现只改 ALIGN_IMPL_PREFIX；两分支都在本文件内，禁止把 legacy 分支删掉。

  // ---- 顺序对齐扫描 ------------------------------------------------------

  /* verilator lint_off UNUSEDSIGNAL */  // 仅用低 6 bit
  logic [6:0]  al_start_off;
  assign al_start_off = (grp_valid_q ? {1'b0, grp_off_q} : {1'b0, f3_pc_lo});
  /* verilator lint_on UNUSEDSIGNAL */

  // 组合结果
  // 每条 lane 的 `uop.ftq_id`：该指令**低半所在的取指组**（= 本组的 `al_ftq`），
  // 唯独跨 64 B/跨行拼接的那一条取 `stitch_ftq_q`（见下方 I-103 注释）。

  // I-189：行内偏移域截断判据（两个实现共用；FE_BR_OFF6 用）
  logic            al_br_same_line;
  logic [6:0]      al_br_off6;
  assign al_br_same_line = (al_branch_pc[VA_W-1:6] == al_line_base[VA_W-1:6]);
  assign al_br_off6      = {1'b0, al_branch_pc[5:0]};

  generate
  if (!ALIGN_IMPL_PREFIX) begin : g_legacy
  // 对齐扫描的组合临时量（模块作用域，always_comb 顶部统一赋默认值，避免 latch）
  // I-189：行内偏移域截断判据（FE_BR_OFF6 用）。`al_br_same_line=1` 时才走 6 bit 比较。
  logic            al_past_br6;      // 当前 lane 起始偏移已越过分支
  logic            al_at_br6;        // 当前 lane 就是预测-taken 分支
  // 注意：`al_past_br6`/`al_at_br6` 依赖循环内的 `al_off`（always_comb 过程变量），
  // 必须在 always_comb 内部按拍求值，不能用 continuous assign（会形成自反馈）。
  logic [6:0]      al_off;
  logic [6:0]      al_end_off;
  logic            al_done;
  fe_pred_t        al_pd;
  logic [15:0]     al_hw;
  logic [1:0]      al_ilen;
  logic [2:0]      al_lenb;      // 字节长度（2/4），用于偏移算术
  logic [31:0]     al_iinst;
  logic [VA_W-1:0] al_ipc;
  logic [8:0]      al_boff;      // 字节偏移（bit 索引），避免 7 bit 乘法溢出

  always_comb begin
    w_inst          = '0;
    w_pc            = '0;
    w_len           = '0;
    w_uop           = '0;
    w_pred          = '0;
    w_ptaken        = '0;
    w_ptgt          = '0;
    w_ftq           = '0;
    w_cnt           = 4'd0;
    w_more          = 1'b0;
    w_next_off      = 6'd0;
    w_stitch_valid  = 1'b0;
    w_stitch_pc     = '0;
    w_stitch_hi     = '0;
    w_stitch_page   = 1'b0;
    w_page_cross_hit= 1'b0;
    w_rvc_stitch_hit= 1'b0;
    al_off     = al_start_off;
    al_boff    = {al_start_off[5:0], 3'b000};
    al_end_off = al_start_off + al_bytes;
    al_done    = 1'b1;
    al_pd      = '0;
    al_hw      = '0;
    al_ilen    = 2'd2;
    al_lenb    = 3'd2;
    al_iinst   = '0;
    al_ipc     = '0;
    al_past_br6 = 1'b0;
    al_at_br6   = 1'b0;

    if (al_valid && !al_fault) begin
      al_done = 1'b0;
      if (al_end_off > (ALIGN_MUTANT ? 7'd63 : 7'd64))
        al_end_off = ALIGN_MUTANT ? 7'd63 : 7'd64;

      for (int i = 0; i < FETCH_INST; i++) begin
        if (!al_done && (al_off < al_end_off)) begin
          al_boff = {al_off[5:0], 3'b000};
          al_hw   = al_data[al_boff +: 16];
          al_lenb = (al_hw[1:0] == 2'b11) ? 3'd4 : 3'd2;
          al_ilen = (al_hw[1:0] == 2'b11) ? 2'd0 : 2'd2;   // 0 表示 4 字节
          al_ipc  = al_line_base + {{(VA_W-7){1'b0}}, al_off};
          // I-189：本 lane 的行内偏移域比较（6 bit），替代 38 bit `al_ipc` 比较
          al_past_br6 = al_bt && al_br_same_line && (al_off > al_br_off6);
          al_at_br6   = al_bt && al_br_same_line && (al_off == al_br_off6);

          // 上一拍留下的 32 bit 指令前半：与本项的低半合并。
          if (stitch_valid_q && (al_off == 7'd0) &&
              (al_pc == (stitch_pc_q + {{(VA_W-2){1'b0}}, 2'd2}))) begin
            al_iinst         = {al_hw, stitch_hi_q};
            al_ipc           = stitch_pc_q;
            al_ilen          = 2'd0;
            // 本行内实际占用字节 = (stitch_pc + 4) - line_base。跨行指令只会从行内
            // 最后半字起跳（2 字节对齐），故恒为 2。旧实现按整条 4 字节推进，把
            // 新行偏移 2 处的指令当成已消费（组内 PC 序列整体后移 2 → 取到半条
            // 指令、整条流水线错位；CoreMark 0x8000353e 处首次触发）。
            al_lenb          = 3'(al_ipc[5:0] + 3'd4);
            w_rvc_stitch_hit = 1'b1;
            if (stitch_page_q) w_page_cross_hit = 1'b1;
          end else begin
            if (al_off + {4'd0, al_lenb} > 7'd64) begin
              // 32 bit 指令跨 64 B 行/页边界：保存前半，本组结束。
              w_stitch_valid = 1'b1;
              w_stitch_pc    = al_ipc;
              w_stitch_hi    = al_hw;
              w_stitch_page  = (al_ipc[11:0] == 12'hffe);
              al_done        = 1'b1;
            end else begin
              if (al_ilen == 2'd0) al_iinst = al_data[al_boff +: 32];
              else                 al_iinst = {16'b0, al_hw};
            end
          end

          if (!al_done) begin
            // 截断点必须落在**本组自己的指令边界**上：本 lane 的起始 PC 已越过
            // 截断点（分支 PC 落在半条指令里、或本 lane 是被拼接指令的后半）时，
            // 本 lane 及其后一律不交付，组到此结束。旧实现只在 `al_ipc ==
            // al_branch_pc` 处截断，匹配不上就整行交付：错误路径指令进 ibuf，
            // 而 F1 的 PC 已按预测跳到目标 → 同一段指令被交付两次、行尾拼接
            // 指令被挤掉（I-54 的 0x36e0 重复 / 0x367e 丢失）。
            if (FE_BR_OFF6 ? (al_past_br6 || (al_bt && !al_br_same_line && (al_ipc > al_branch_pc)))
                           : (al_bt && (al_ipc > al_branch_pc))) begin
              al_done = 1'b1;
            end else if ((al_off + {4'd0, al_lenb}) <= al_end_off) begin
              al_pd            = predecode(al_iinst, al_ilen);
              w_inst[w_cnt]    = al_iinst;
              w_pc[w_cnt]      = al_ipc;
              w_ofs[w_cnt]     = al_ipc[7:0] - al_line_base[7:0];
              w_len[w_cnt]     = al_ilen;
              w_uop[w_cnt]     = uop_count(al_iinst, al_ilen);
              w_pred[w_cnt]    = {al_pd.is_branch, al_pd.is_jalr, al_pd.is_call,
                                  al_pd.is_ret, al_pd.is_csr, al_pd.is_fence_i};
              // I-103：跨 64 B/跨页拼接的 32 bit 指令，低半在本组行尾（本组自己
              // 的 `al_ftq`），高半在下一行。它的 `ftq_id` 必须记**低半所在的
              // 组**（`stitch_ftq_q`），否则本组会成为一个"零 uop 组"：FTQ 分到
              // 了 slot，却没有任何 uop 带它的 id 进 rename ⇒ seen 永远不置位、
              // 永远不归还 ⇒ FTQ 满 8/8 → f1_hold → 取指冻结（I-103 死锁）。
              // 顺带修正 BPU 元数据归属：E1 用 `uop.ftq_id` 取本组的预测快照，
              // 行尾指令的快照属于**它自己的行**，不属于下一行。
              w_ftq[w_cnt]     = w_rvc_stitch_hit ? stitch_ftq_q : al_ftq;
              // I-18：本组预测 taken 的那条指令携带方向与目标
              w_ptaken[w_cnt]  = FE_BR_OFF6
                                 ? (al_at_br6 || (al_bt && !al_br_same_line && (al_ipc == al_branch_pc)))
                                 : (al_bt && (al_ipc == al_branch_pc));
              w_ptgt[w_cnt]    = w_ptaken[w_cnt] ? al_btgt : '0;
              w_cnt            = w_cnt + 4'd1;
              al_off           = al_off + {4'd0, al_lenb};
              // 组内预测 taken 的分支是本组最后一条
              if (FE_BR_OFF6 ? (al_at_br6 || (al_bt && !al_br_same_line && (al_ipc == al_branch_pc)))
                             : (al_bt && (al_ipc == al_branch_pc))) al_done = 1'b1;
              // 12 条上限：还有剩余就留给 group_q
              if ((w_cnt == 4'(FETCH_INST)) && !al_done && (al_off < al_end_off)) begin
                w_more     = 1'b1;
                w_next_off = al_off[5:0];
                al_done    = 1'b1;
              end
            end else begin
              al_done = 1'b1;   // 窗口被截断（例如 fault 后的组）
            end
          end
        end
      end
    end else if (al_valid) begin
      // 取指 fault 组：正常对齐被跳过（没有可信数据），但必须产生**一个** ibuf
      // 条目把异常带进指令流（frontend.md §11：异常随 uop 进 R1、在 W1 提交；
      // 前端不自行 flush）。条目 pc = 组起始 PC，inst 置 0，扣 1 个 uop 信用。
      w_cnt    = 4'd1;
      w_pc[0]  = al_pc;
      w_ofs[0] = al_pc[7:0] - al_line_base[7:0];
      w_inst[0]= 32'h0000_0000;
      w_len[0] = 2'd2;
      w_uop[0] = 2'd1;
    end
  end
  end else begin : g_prefix

  // =========================================================================
  // ALIGN_IMPL_PREFIX=1：两遍分解（I-189）
  // =========================================================================
  // 为什么是这个形状：指令边界本质数据相关（下一条的起点取决于本条长度），
  // 教科书式"半字 reachability + rank/select"前缀深度约 15~17 级小门，并不明显
  // 优于这里的两遍分解；而两遍分解**算法完全等价**，风险最低。
  //   遍 1：只用每 lane 的 **2 bit** 头部（`al_lo2`）串出 13 个偏移 ——
  //         关键路径每级 = 2 bit 选择 + 2/4 判定 + 3 bit 加法，比旧实现每级
  //         少掉 16 bit 数据选择与 38 bit `al_ipc` 加法/比较。
  //   遍 2：13 个偏移已知后，12 条 lane 的 16/32 bit 取指、预译码、截断判定、
  //         12 条上限、stitch 产生 **全部并行**（旧实现里这些都在串行链上）。
  // 逐位等价由 tb_align_equiv（1e6 随机向量 + 变异体自校验）保证。
  logic [6:0]      p_ofs   [13];     // 每条指令的起始偏移（p_ofs[12] = 组尾）
  logic [2:0]      p_lenb  [12];
  logic            p_valid [12];
  logic            p_atbr  [12];
  logic            p_past  [12];
  logic [8:0]      boff;
  logic [15:0]     hw;
  logic [31:0]     iinst;
  logic [1:0]      ilen;
  logic [VA_W-1:0] ipc;
  fe_pred_t        pd;
  logic            p_strad [12];     // 该 lane 的 32 bit 指令跨行尾
  logic [6:0]      p_end_off;
  logic            p_stitch_c;
  logic [2:0]      p_stitch_lenb;

  /* verilator lint_off ALWCOMBORDER */  // 两遍法在同一 always_comb 内"先算偏移数组、
  // 再并行判定"，数组按程序序先写后读（合法 SV 写法；Verilator 的启发式会提示）。
  always_comb begin
    // ---- 遍 1：偏移链（只读 2 bit）----------------------------------------
    p_stitch_c    = stitch_valid_q && (al_start_off[5:0] == 6'd0) &&
                    (al_pc == (stitch_pc_q + {{(VA_W-2){1'b0}}, 2'd2}));
    // stitch 消费时：本条 = 跨行 32 bit，行内占用 = (ipc[5:0]+4) 的 3 bit 截断
    p_stitch_lenb = 3'(stitch_pc_q[5:0] + 3'd4);   // legacy 用的是 stitch_pc 的偏移

    begin : g_pass1
      logic [6:0] cur;
      cur = {1'b0, al_start_off[5:0]};
      p_ofs[0] = cur;
      for (int i = 0; i < 12; i++) begin
        logic [1:0] lo2;
        logic [2:0] lb;
        lo2 = al_data[{cur[5:0], 3'b000} +: 2];
        lb  = (lo2 == 2'b11) ? 3'd4 : 3'd2;
        if (i == 0 && p_stitch_c) lb = p_stitch_lenb;
        p_lenb[i] = lb;
        cur = cur + {4'd0, lb};
        p_ofs[i+1] = cur;
      end
    end
  end

  // ---- 遍 2：并行逐 lane 判定 + 输出 -------------------------------------
  always_comb begin
    // 输出循环用的临时量（块内声明会被判 latch ⇒ 提到块首统一赋默认值）
    boff  = 9'd0;
    hw    = 16'd0;
    iinst = 32'd0;
    ilen  = 2'd2;
    ipc   = '0;
    pd    = '0;

    // ---- 遍 2：并行逐 lane 判定（全部用已算好的偏移）----------------------
    p_end_off = al_bytes + {1'b0, al_start_off[5:0]};
    if (p_end_off > (ALIGN_MUTANT ? 7'd63 : 7'd64))
      p_end_off = ALIGN_MUTANT ? 7'd63 : 7'd64;

    begin : g_pass2
      bit term;      // 前面的 lane 已经终止本组（越分支 / 分支 lane / 跨行）
      term = 1'b0;
      for (int i = 0; i < 12; i++) begin
        logic [VA_W-1:0] vpc;
        vpc = al_line_base + {{(VA_W-7){1'b0}}, p_ofs[i]};
        p_atbr[i]  = al_bt && (al_br_same_line ? (p_ofs[i] == al_br_off6) : (vpc == al_branch_pc));
        p_past[i]  = al_bt && (al_br_same_line ? (p_ofs[i] >  al_br_off6) : (vpc >  al_branch_pc));
        // 跨行 32 bit：legacy 里这一支在"截断检查"**之前**判 ⇒ 本 lane 不受自己的
        // p_past 影响，只看前面的 lane 是否已终止本组
        p_strad[i] = !term && (p_ofs[i] < p_end_off) &&
                     (p_ofs[i] + {4'd0, p_lenb[i]} > 7'd64) && (p_ofs[i] < 7'd64);
        // 有效 = 起点在窗口内 && 未越分支 && 前面没终止 && 本条整条放得下（窗口尾）
        p_valid[i] = (p_ofs[i] < p_end_off) && !p_past[i] && !term && !p_strad[i] &&
                     (p_ofs[i] + {4'd0, p_lenb[i]} <= p_end_off);
        // 终止传播：越分支 / 本条就是分支 / 本条跨行 ⇒ 其后 lane 不可达
        term = term || p_past[i] || p_atbr[i] || p_strad[i];
      end
    end

    // ---- 输出 ------------------------------------------------------------
    w_inst = '0; w_pc = '0; w_ofs = '0; w_len = '0; w_uop = '0; w_pred = '0;
    w_ptaken = '0; w_ptgt = '0; w_ftq = '0;
    w_cnt = 4'd0; w_more = 1'b0; w_next_off = 6'd0;
    w_stitch_valid = 1'b0; w_stitch_pc = '0; w_stitch_hi = '0; w_stitch_page = 1'b0;
    w_page_cross_hit = 1'b0; w_rvc_stitch_hit = 1'b0;

    if (al_valid && !al_fault) begin
      // legacy：stitch 消费的**统计位**在"能进入本 lane"时就置（不要求该 lane 最终
      // 被 emit）——例如 al_bytes 太短、本条放不下时 cnt 仍为 0，但 rv/pg 已置。
      if (p_stitch_c && (p_ofs[0] < p_end_off)) begin
        w_rvc_stitch_hit = 1'b1;
        if (stitch_page_q) w_page_cross_hit = 1'b1;
      end
      for (int i = 0; i < 12; i++) begin
        // 先给默认值，避免组合块内条件赋值推断 latch
        boff  = {p_ofs[i][5:0], 3'b000};
        hw    = 16'd0;
        iinst = 32'd0;
        ilen  = 2'd2;
        ipc   = '0;
        pd    = '0;
        if (p_valid[i]) begin
          boff = {p_ofs[i][5:0], 3'b000};
          hw   = al_data[boff +: 16];
          ipc  = al_line_base + {{(VA_W-7){1'b0}}, p_ofs[i]};
          if (i == 0 && p_stitch_c) begin
            iinst = {hw, stitch_hi_q};
            ipc   = stitch_pc_q;
            ilen  = 2'd0;
            w_rvc_stitch_hit = 1'b1;
            if (stitch_page_q) w_page_cross_hit = 1'b1;
          end else begin
            ilen  = (hw[1:0] == 2'b11) ? 2'd0 : 2'd2;
            iinst = (ilen == 2'd0) ? al_data[boff +: 32] : {16'b0, hw};
          end
          pd = predecode(iinst, ilen);
          w_inst[i]  = iinst;
          w_pc[i]    = ipc;
          w_ofs[i]   = (i == 0 && p_stitch_c)
                       ? (stitch_pc_q[7:0] - al_line_base[7:0])
                       : {1'b0, p_ofs[i]};
          w_len[i]   = ilen;
          w_uop[i]   = uop_count(iinst, ilen);
          w_pred[i]  = {pd.is_branch, pd.is_jalr, pd.is_call, pd.is_ret, pd.is_csr, pd.is_fence_i};
          // 注意：legacy 里 `w_rvc_stitch_hit` 是**组内粘滞**的（消费 stitch 后同一
          // 组的所有 lane 都取 `stitch_ftq_q`）。这里逐位复现该行为（等价优先）；
          // 该粘滞是否本意见 I-103 的注释（"唯独那一条"）—— 已在报告里提请复核。
          w_ftq[i]   = p_stitch_c ? stitch_ftq_q : al_ftq;
          w_ptaken[i]= p_atbr[i];
          w_ptgt[i]  = p_atbr[i] ? al_btgt : '0;
          w_cnt      = w_cnt + 4'd1;
          if (p_atbr[i]) w_more = 1'b0;   // 组尾收在分支：无后半
        end
      end
      // 组尾（>12 条）：第 12 条之后还有指令、且第 12 条不是分支
      if (w_cnt == 4'd12 && !p_atbr[11] && (p_ofs[12] < p_end_off)) begin
        w_more     = 1'b1;
        w_next_off = p_ofs[12][5:0];
      end
      // 行尾跨行拼接：本组内第一条"跨行 32 bit"（且之前的 lane 都合法）产生 stitch
      for (int i = 11; i >= 0; i--)
        if (p_strad[i]) begin
          w_stitch_valid   = 1'b1;
          // 用命名 9 bit 变量做基址（与 legacy 的 `al_boff` 同形）：行尾 ofs=63 时
          // `504+:16` 越界，工具对"命名变量基址"与"拼接表达式基址"的补零行为不同，
          // 高 8 bit 本身是 don't-care（拼接指令的高半来自下一行），但等价 TB 要求
          // 逐位相等，故这里保持与 legacy 同形。
          boff             = {p_ofs[i][5:0], 3'b000};
          w_stitch_hi      = al_data[boff +: 16];
          w_stitch_pc      = al_line_base + {{(VA_W-7){1'b0}}, p_ofs[i]};
          w_stitch_page    = (w_stitch_pc[11:0] == 12'hffe);
        end
    end else if (al_valid) begin
      // fault 组：一个携带异常的条目（组起始 PC）
      w_inst[0] = 32'h0000_0000;
      w_pc[0]   = al_pc;
      w_ofs[0]  = al_pc[7:0] - al_line_base[7:0];
      w_len[0]  = 2'd2;
      w_uop[0]  = 2'd1;
      w_cnt     = 4'd1;
    end
  end

  end
  endgenerate
endmodule
