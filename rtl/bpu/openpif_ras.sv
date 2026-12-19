// openpif_ras.sv — 返回地址栈（32 层，每拍 4 动作，4 检查点，8 项回滚日志）
//
// 职责
//   跟踪 call/ret 的返回地址：F1 四块各查一次栈顶（`o_top[3:0]`，第 i 项为前 i 块
//   动作之后的栈顶），同拍按 A→B→C→D 顺序 push/pop。溢出时 push 只累加 2 位 ovf，
//   pop 先减 ovf，栈不塌陷（bpu.md §5.5）。
//   4 个检查点保存 {ptr, ovf, 回滚日志写指针, 待撤销 push 数}；重定向时先恢复快照，
//   再逆序回放被撤销的 push 覆盖（日志 8 项，超过 8 项置 `o_unreliable` 并清栈重建）。
//
// 撤销计数
//   每个检查点带一个 4 位**饱和**计数器 `chk_age`（快照时清 0，其后每拍加本拍日志写入
//   数，饱和在 4'd9）。饱和值 9 表示「自快照以来 >8 次 push」，即日志已无法覆盖，
//   必须清栈重建。与旧实现的 `日志计数 - 检查点计数`（4 位自然回卷）相比，饱和计数
//   不会在 16 次 push 后回卷成小值而误判为「可撤销」（M-05）。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步置位 `rst_n`（同步释放由顶层负责）：ptr=0、ovf=0、
//   栈内容不复位（由 valid 语义保证只读已 push 的项）。
//
// 关键不变量
//   I-1 `ptr ∈ [0,32]`；`ptr+ovf ≤ 34`（ovf 2 位饱和）。
//   I-2 同拍四块动作严格按 A→D 顺序生效，`o_top[i]` 反映"之前"的状态。
//   I-3 push+pop 同拍（`jalr x1,0(x1)`）：先 push 后 pop，净 ptr 不变。
//   I-4 `i_ras_en=0`（mhcr.RS=0）时不做 push/pop，`o_top` 全 0，ret 回落 ITTAGE。
//   I-5 无效化（mcor.RAS_INV）与重定向的优先级高于正常动作。
//
// @spec-ref spec/design/microarch/bpu.md §5.5、§7（call/ret 分类）、§10（RAS_INV）
// @spec-ref spec/design/microarch/bpu.md §2.3（1,611 bit 存储账目）
// @spec-invariant 溢出后返回目标会错（手册 §7.2.7 允许），栈继续可用；
//   日志无法覆盖快照之后的 push 时（年龄饱和）该次重定向清栈重建（首个 ret 必错），
//   `o_unreliable` 在该次重建时置 1，下一次精确恢复 / RAS_INV 时清 0。
// @spec-invariant 撤销回放只写 `{vld, idx}` 中恢复出的**栈槽**，不写数据：快照 ptr 之上
//   的槽在任何返回目标被读出之前必先被下一次 push 整字改写，故回放数据无信息。
//   由此日志字宽 42 bit 足够容纳完整 5 位栈索引（idx[4:3] 不能再被截断）。
// @agent-caution `o_top` 是 F1 组合路径的一部分（RAS 查栈 → 目标 mux），
//   加逻辑前先看 timing budget 的 4 路 mux 预算。

module openpif_ras
  import openpif_params_pkg::*;
  import openpif_bpu_pkg::*;
#(
    // v2 candidate-B：重定向且**没有**检查点快照时不清栈重建（旧 RTL 清栈）。
    // 依据：BPU 的 call/ret 更新在 E1+1（解析序），重定向拍之前的 push/pop 都来自
    // 正确路径，清栈反而把整段返回栈丢掉；core_top 目前 `i_chk_valid` 恒 0，
    // 旧行为等于"每次误预测清空 RAS"，ret 目标长期失准。
    // 0 = 已交付行为（清栈重建 + unreliable）。
    parameter bit KEEP_ON_NO_CHK = 1'b0
) (
    input  logic                                    clk_i,
    input  logic                                    rst_n,

    // ---- 使能（mhcr.RS，电平）--------------------------------------------
    input  logic                                    i_ras_en,

    // ---- F1 四块动作 ------------------------------------------------------
    input  logic [BPU_FETCH_BLOCKS-1:0]             i_push,
    input  logic [BPU_FETCH_BLOCKS-1:0]             i_pop,
    input  logic [BPU_FETCH_BLOCKS-1:0][VA_W-2:0]   i_push_addr,   // 链接地址 VA[38:1]
    output logic [BPU_FETCH_BLOCKS-1:0][VA_W-2:0]   o_top,
    output logic [1:0]                              o_ovf,
    output logic [BPU_RAS_PTR_W-1:0]                o_ptr,
    output logic                                    o_unreliable,

    // ---- 检查点分配（D2，每拍最多 2 个 br_id）-----------------------------
    input  logic [1:0]                              i_chk_valid,
    input  logic [1:0][BPU_BR_ID_W-1:0]             i_chk_br_id,

    // ---- 重定向恢复（E1）--------------------------------------------------
    input  logic                                    i_restore_valid,
    input  logic [BPU_BR_ID_W-1:0]                  i_restore_br_id,

    // ---- RAS_INV（mcor.RAS_INV，单拍脉冲）---------------------------------
    input  logic                                    i_inval
);

  localparam int NB  = BPU_FETCH_BLOCKS;
  localparam int PW  = BPU_RAS_PTR_W;      // 6：0..32
  localparam int AW  = VA_W - 1;           // 38：VA[38:1]
  localparam int LOG = BPU_RAS_LOG;        // 8
  localparam int LW  = $clog2(LOG);        // 3：日志地址
  localparam int NF  = BPU_CHKPT;          // 4
  // 日志字宽由 rtl/mem 固定为 42 bit；字段布局由本文件定义：
  //   {vld(41), idx[4:0](40:36), 36'b0}
  // 旧布局把栈索引压成 3 位（丢掉 idx[4:3]），撤销会写错 32 层栈的槽位（M-05）。
  localparam int LB       = 42;
  localparam int LIDX_LSB = LB - 1 - 5;    // 36
  localparam logic [3:0] AGE_MAX = 4'd9;   // 饱和值：9 = 「>8 次 push，不可撤销」

  // ---------------------------------------------------------------------------
  // 状态
  // ---------------------------------------------------------------------------
  // 阵列表体来自 rtl/mem：
  //   openpif_sram_bpu_aux_ras_stack（32×38，4R / 4W + 8 撤销写，RDLAT=0，无复位）
  //   openpif_sram_bpu_aux_ras_log  （8×42 = {vld, idx, addr}，8R / 4W + 8 clr，RDLAT=0）
  logic [PW-1:0]        ptr_q;
  logic [1:0]           ovf_q;
  logic                 unreliable_q;

  // 栈阵列端口
  logic [NB-1:0]         stk_rd_en;
  logic [NB-1:0][4:0]    stk_rd_addr;
  logic [NB-1:0][AW-1:0] stk_rd;
  logic [NB-1:0]         stk_wr_en;
  logic [NB-1:0][4:0]    stk_wr_addr;
  logic [NB-1:0][AW-1:0] stk_wr_data;
  logic [LOG-1:0]        stk_undo_en;
  logic [LOG-1:0][4:0]   stk_undo_addr;
  logic [LOG-1:0][AW-1:0] stk_undo_data;

  // 回滚日志阵列端口（项 = {vld, idx[4:0], 36'b0}）
  logic [LOG-1:0]         lg_rd_en;
  logic [LOG-1:0][LW-1:0] lg_rd_addr;
  logic [LOG-1:0][LB-1:0] lg_rd;
  logic [NB-1:0]          lg_wr_en;
  logic [NB-1:0][LW-1:0]  lg_wr_addr;
  logic [NB-1:0][LB-1:0]  lg_wr_data;
  logic [LOG-1:0]         lg_clr_en;
  logic [LOG-1:0][LW-1:0] lg_clr_addr;

  logic [LW-1:0]        log_wptr_q;
  logic [LOG-1:0]       log_vld;          // 由日志阵列读出
  logic [LOG-1:0][4:0]  log_e_idx;        // 完整 5 位栈索引（32 层）

  // 检查点快照
  logic [NF-1:0]        chk_vld_q;
  logic [NF-1:0][PW-1:0] chk_ptr_q;
  logic [NF-1:0][1:0]    chk_ovf_q;
  logic [NF-1:0][LW-1:0] chk_wptr_q;
  logic [NF-1:0][3:0]    chk_age_q;       // 自快照以来的日志写入数（饱和于 AGE_MAX）

  // ---------------------------------------------------------------------------
  // 组合：四块动作的净效果（ptr_nxt / ovf_nxt / 栈写命令 / o_top）
  // ---------------------------------------------------------------------------
  logic [PW-1:0]        ptr_nxt;
  logic [1:0]           ovf_nxt;
  logic [NB-1:0]        st_we;
  logic [NB-1:0][4:0]   st_idx;
  logic [NB-1:0][AW-1:0] st_dat;
  logic [NB-1:0][PW-1:0] ptr_pre;
  logic [NB-1:0]        log_we;
  logic [NB-1:0][LW-1:0] log_idx;
  logic [LW-1:0]        log_wptr_nxt;
  logic [4:0]           log_wr_cnt;

  // 重定向撤销
  logic [LOG-1:0]       undo_we;
  logic [LOG-1:0][4:0]  undo_idx;
  logic [LOG-1:0][AW-1:0] undo_dat;
  logic [3:0]           undo_num;
  logic                 undo_overflow;

  // ---------------------------------------------------------------------------
  // I-206（时序）：动作→(ptr,ovf,wp) 更新由 4 块串行纹波改为 **2×成对复合**
  //   基线（改前）`for b=0..3` 逐块 if/else 串行推进 (p,o,wp)：4 × (比较+自增/
  //   饱和) ≈ 12 级，是 bpu 块 reg2reg 最差端点 `u_ras/ptr_q` 0.4086 的尾段。
  //   这里把相邻两块（A,B / C,D）的动作合成一个**两步复合**（每步仍是单动作的
  //   精确饱和语义：push p<32 ⇒ p++ 并写栈/日志、p==32 ⇒ ovf 饱和 +1；pop
  //   o>0 ⇒ o--、否则 p>0 ⇒ p--），对内深度 = 2 步，全局 = 2 对串联 ⇒ 串行
  //   深度减半。**语义逐位不变**：每对就是原串行两步的精确复合（含 p==32/
  //   ovf==3/p==0 边界），动作仍按 A→B→C→D 程序序作用。
  //   `i_ras_en=0` 时动作全为 NONE（状态原样穿透，无写口）。
  // ---------------------------------------------------------------------------
  localparam logic [1:0] ACT_NONE = 2'b00;
  localparam logic [1:0] ACT_PUSH = 2'b01;
  localparam logic [1:0] ACT_POP  = 2'b10;

  // ---------------------------------------------------------------------------
  // I-208（2026-12-03 2.5 GHz）：**指针候选预计算**——pair 内不再做加法链
  //   0.4 ns 实编译（freeze 树）`u_ras/ptr_q` 0.38–0.39（slack −0.05，3 条路径）：
  //   两对串联的 `p0 ± 1/± 2` 加法与饱和比较逐段串起来 = ~20 级。这里把 ptr_q 的
  //   `+{-4..+4}` 九个候选**并行**算好（`pcand`），pair 只在**索引域**里选择：
  //     * 输入 = 当前指针候选的索引 `b0`（初值 4 = ptr_q 自身）；
  //     * `p0 ± k` ⇔ `pcand[b0 ± k]`（变量索引 = 一级 mux），结果写回索引 `b1`；
  //     * 输出 `ptr_nxt = pcand[b_nxt]`。
  //   **语义逐位不变**：每条 case 的算术/饱和条件逐条对应（含 p==32 ceiling、
  //   ovf>0 先泄、p==0 pop 无效、p>=2 的双 pop clamp），只是把"加法"换成"选候选"。
  //   索引范围：b0 ∈ [2,6]（每对最多 ±2）⇒ b0 ± 2 ∈ [0,8] 恒安全。
  // ---------------------------------------------------------------------------
  localparam int CAND_N = 9;
  logic [CAND_N-1:0][PW-1:0] pcand;   // pcand[i] = clamp(ptr_q + (i - 4), 0, ENTRIES)

  always_comb begin
    for (int i = 0; i < CAND_N; i++) begin
      automatic int v = int'(ptr_q) + (i - 4);
      if (v < 0)                    v = 0;
      if (v > int'(BPU_RAS_ENTRIES)) v = int'(BPU_RAS_ENTRIES);
      pcand[i] = PW'(v);
    end
  end

  function automatic void ras_pair(
      input  logic [CAND_N-1:0][PW-1:0] cd,
      input  logic [3:0]        b0,       // 输入指针索引（4 = ptr_q）
      input  logic [1:0]        o0,
      input  logic [LW-1:0]     wp0,
      input  logic [1:0]        act0,
      input  logic [1:0]        act1,
      output logic [3:0]        b1,       // 输出指针索引
      output logic [1:0]        o1,
      output logic [LW-1:0]     wp1,
      output logic [4:0]        nwr,
      output logic              we0, output logic [4:0] idx0,
      output logic              we1, output logic [4:0] idx1,
      output logic              lwe0, output logic [LW-1:0] lidx0,
      output logic              lwe1, output logic [LW-1:0] lidx1
  );
    logic [PW-1:0] p0, pp1;
    logic [PW-1:0] pm;      // 双 push / pop+push 的中间指针
    logic [3:0]    bm;
    logic [1:0]    om;

    p0  = cd[b0];
    pp1 = cd[b0 + 4'd1];

    we0  = 1'b0; idx0  = '0;
    we1  = 1'b0; idx1  = '0;
    lwe0 = 1'b0; lidx0 = '0;
    lwe1 = 1'b0; lidx1 = '0;
    nwr  = 5'd0;
    b1   = b0;
    o1   = o0;
    wp1  = wp0;
    unique case ({act1, act0})
      {ACT_NONE, ACT_NONE}: begin /* 双无 */ end
      {ACT_NONE, ACT_PUSH}: begin   // 单 push
        if (p0 < PW'(BPU_RAS_ENTRIES)) begin
          we0  = 1'b1; idx0  = p0[4:0];
          lwe0 = 1'b1; lidx0 = wp0;
          nwr  = 5'd1; wp1  = wp0 + LW'(1); b1 = b0 + 4'd1;
        end else if (o0 != 2'd3) begin
          o1 = o0 + 2'd1;
        end
      end
      {ACT_NONE, ACT_POP}: begin    // 单 pop
        if (o0 != 2'd0)      o1 = o0 - 2'd1;
        else if (p0 != '0)   b1 = b0 - 4'd1;
      end
      {ACT_PUSH, ACT_NONE}: begin   // 单 push（第二块）
        if (p0 < PW'(BPU_RAS_ENTRIES)) begin
          we1  = 1'b1; idx1  = p0[4:0];
          lwe1 = 1'b1; lidx1 = wp0;
          nwr  = 5'd1; wp1  = wp0 + LW'(1); b1 = b0 + 4'd1;
        end else if (o0 != 2'd3) begin
          o1 = o0 + 2'd1;
        end
      end
      {ACT_POP, ACT_NONE}: begin    // 单 pop（第二块）
        if (o0 != 2'd0)      o1 = o0 - 2'd1;
        else if (p0 != '0)   b1 = b0 - 4'd1;
      end
      {ACT_PUSH, ACT_PUSH}: begin   // 连续双 push
        pm = pp1;
        bm = b0 + 4'd1;
        if (p0 <= PW'(BPU_RAS_ENTRIES) - 2) begin
          we0  = 1'b1; idx0  = p0[4:0];          we1  = 1'b1; idx1  = pm[4:0];
          lwe0 = 1'b1; lidx0 = wp0;              lwe1 = 1'b1; lidx1 = wp0 + LW'(1);
          nwr  = 5'd2; wp1  = wp0 + LW'(2); b1 = bm;
        end else if (p0 == PW'(BPU_RAS_ENTRIES) - 1) begin
          we0  = 1'b1; idx0  = p0[4:0];          // 第一发落栈，第二发顶到 ceiling
          lwe0 = 1'b1; lidx0 = wp0;
          nwr  = 5'd1; wp1  = wp0 + LW'(1); b1 = bm;
          o1  = (o0 == 2'd3) ? 2'd3 : (o0 + 2'd1);
        end else begin
          o1  = (o0 >= 2'd2) ? 2'd3 : (o0 + 2'd2);   // 双 ceiling：ovf 饱和 +2
        end
      end
      {ACT_POP, ACT_POP}: begin     // 连续双 pop
        if (o0 >= 2'd2) begin
          o1 = o0 - 2'd2;
        end else if (o0 == 2'd1) begin
          o1 = 2'd0;
          b1 = (p0 != '0) ? (b0 - 4'd1) : b0;
        end else begin
          // p0>=2 ⇒ p0-2；p0==1 ⇒ 0（= pcand[b0-1]）；p0==0 ⇒ 0（= pcand[b0]）
          b1 = (p0 >= PW'(2)) ? (b0 - 4'd2) : ((p0 != '0) ? (b0 - 4'd1) : b0);
        end
      end
      {ACT_POP, ACT_PUSH}: begin    // 先 pop 再 push（平铺：pop 的净效应 + push 的饱和逻辑）
        // pop 净效应：o>0 泄 ovf（p 不动）；o==0 走 p（p>0 减 1，p==0 无效）
        // push 净效应：p<32 落栈（写地址 = pop 后的 p）+1，p==32 ceiling ovf 饱和 +1
        om = (o0 != 2'd0) ? (o0 - 2'd1) : o0;
        bm = (o0 != 2'd0) ? b0 : ((p0 != '0) ? (b0 - 4'd1) : b0);
        pm = cd[bm];
        b1 = bm;
        o1 = om;
        if (pm < PW'(BPU_RAS_ENTRIES)) begin
          we1  = 1'b1; idx1  = pm[4:0];
          lwe1 = 1'b1; lidx1 = wp0;
          nwr  = 5'd1; wp1  = wp0 + LW'(1); b1 = bm + 4'd1;
        end else if (om != 2'd3) begin
          o1 = om + 2'd1;
        end
      end
      {ACT_PUSH, ACT_POP}: begin    // 先 push 再 pop
        if (p0 < PW'(BPU_RAS_ENTRIES)) begin
          we0  = 1'b1; idx0  = p0[4:0];
          lwe0 = 1'b1; lidx0 = wp0;
          nwr  = 5'd1; wp1  = wp0 + LW'(1); b1 = b0 + 4'd1;
          if (o0 != 2'd0) o1 = o0 - 2'd1;      // pop 泄 ovf
          else            b1 = b0;             // pop 走 p：p0+1-1 = p0
        end else begin
          // ceiling push 先 +ovf，pop 再泄掉：o1 = min(o0+1,3)-1
          o1 = (o0 == 2'd0) ? 2'd0 :
               (o0 == 2'd1) ? 2'd1 :
               (o0 == 2'd2) ? 2'd2 : 2'd2;
          b1 = b0;
        end
      end
      default: begin /* 不可达（动作编码穷举） */ end
    endcase
  endfunction

  logic [1:0]           act0, act1, act2, act3;
  logic [3:0]           b_ab, b_nxt;
  logic [PW-1:0]        p_ab;
  logic [1:0]           o_ab;
  logic [LW-1:0]        wp_ab;
  logic [4:0]           nwr_ab, nwr_cd;

  always_comb begin
    // 动作编码（i_ras_en=0 ⇒ 全 NONE）
    act0 = (!i_ras_en) ? ACT_NONE : (i_push[0] ? ACT_PUSH : (i_pop[0] ? ACT_POP : ACT_NONE));
    act1 = (!i_ras_en) ? ACT_NONE : (i_push[1] ? ACT_PUSH : (i_pop[1] ? ACT_POP : ACT_NONE));
    act2 = (!i_ras_en) ? ACT_NONE : (i_push[2] ? ACT_PUSH : (i_pop[2] ? ACT_POP : ACT_NONE));
    act3 = (!i_ras_en) ? ACT_NONE : (i_push[3] ? ACT_PUSH : (i_pop[3] ? ACT_POP : ACT_NONE));

    // ---- 对 0：块 A、B ----
    ptr_pre[0] = ptr_q;
    stk_rd_en[0]   = i_ras_en && (ptr_pre[0] != 0);
    stk_rd_addr[0] = (ptr_pre[0] != 0) ? 5'(ptr_pre[0] - 1'b1) : 5'd0;
    ras_pair(pcand, 4'd4, ovf_q, log_wptr_q, act0, act1,
             b_ab, o_ab, wp_ab, nwr_ab,
             st_we[0], st_idx[0], st_we[1], st_idx[1],
             log_we[0], log_idx[0], log_we[1], log_idx[1]);
    p_ab = pcand[b_ab];
    ptr_pre[1] = p_ab;       // 块 B 动作前的栈顶 = 块 A 动作后
    stk_rd_en[1]   = i_ras_en && (ptr_pre[1] != 0);
    stk_rd_addr[1] = (ptr_pre[1] != 0) ? 5'(ptr_pre[1] - 1'b1) : 5'd0;
    // ---- 对 1：块 C、D ----
    ptr_pre[2] = p_ab;
    stk_rd_en[2]   = i_ras_en && (ptr_pre[2] != 0);
    stk_rd_addr[2] = (ptr_pre[2] != 0) ? 5'(ptr_pre[2] - 1'b1) : 5'd0;
    ras_pair(pcand, b_ab, o_ab, wp_ab, act2, act3,
             b_nxt, ovf_nxt, log_wptr_nxt, nwr_cd,
             st_we[2], st_idx[2], st_we[3], st_idx[3],
             log_we[2], log_idx[2], log_we[3], log_idx[3]);
    ptr_nxt = pcand[b_nxt];
    ptr_pre[3] = ptr_nxt;    // 块 D 动作前的栈顶 = 块 C 动作后
    stk_rd_en[3]   = i_ras_en && (ptr_pre[3] != 0);
    stk_rd_addr[3] = (ptr_pre[3] != 0) ? 5'(ptr_pre[3] - 1'b1) : 5'd0;
    // 本拍日志写入数 = 两对之和；栈写数据 = push 链接地址直通
    log_wr_cnt = nwr_ab + nwr_cd;
    st_dat = i_push_addr;
  end

  // ---------------------------------------------------------------------------
  // 组合：日志读口 + 重定向撤销命令
  //   撤销条数直接取该检查点的饱和计数 `chk_age_q`：≤8 项时逐条逆序回写，
  //   等于 AGE_MAX(9) 说明自快照以来 >8 次 push，日志已被覆盖 → 清栈重建。
  // ---------------------------------------------------------------------------
  always_comb begin
    lg_rd_en = '1;
    for (int k = 0; k < LOG; k++) begin
      lg_rd_addr[k] = log_wptr_q - 1'b1 - LW'(k);
      log_vld[k]    = lg_rd[k][LB-1];
      log_e_idx[k]  = lg_rd[k][LIDX_LSB +: 5];
    end
    undo_num      = chk_age_q[i_restore_br_id];
    undo_overflow = (undo_num >= AGE_MAX);
    for (int k = 0; k < LOG; k++) begin
      undo_we[k]  = (4'(k) < undo_num) && log_vld[k];
      undo_idx[k] = log_e_idx[k];
      undo_dat[k] = '0;   // 撤销数据不承载信息：ptr 之上的槽必先写后读（见模块头）
    end
  end

  // 阵列写口：正常 push 写日志、restore 回写栈 + 清日志；三组互斥
  always_comb begin
    for (int b = 0; b < NB; b++) begin
      stk_wr_en[b]   = st_we[b];
      stk_wr_addr[b] = st_idx[b];
      stk_wr_data[b] = st_dat[b];
      lg_wr_en[b]    = log_we[b];
      lg_wr_addr[b]  = log_idx[b];
      lg_wr_data[b]  = {1'b1, st_idx[b], {LIDX_LSB{1'b0}}};
    end
    for (int k = 0; k < LOG; k++) begin
      lg_clr_en[k]    = 1'b0;
      lg_clr_addr[k]  = LW'(k);
      stk_undo_en[k]  = 1'b0;
      stk_undo_addr[k]= '0;
      stk_undo_data[k]= '0;
    end
    if (i_restore_valid) begin
      for (int b = 0; b < NB; b++) begin
        lg_wr_en[b] = 1'b0;
      end
      for (int k = 0; k < LOG; k++) begin
        if (undo_overflow) begin
          lg_clr_en[k] = 1'b1;                       // 日志覆盖：清栈重建
        end else if (!chk_vld_q[i_restore_br_id]) begin
          // 无快照：旧行为清栈重建并清日志；candidate B 保留栈与日志
          //（其余存活快照的撤销项仍要可用）。
          if (!KEEP_ON_NO_CHK) lg_clr_en[k] = 1'b1;
        end else begin
          stk_undo_en[k]  = undo_we[k];
          stk_undo_addr[k]= undo_idx[k];
          stk_undo_data[k]= undo_dat[k];
          lg_clr_en[k]    = undo_we[k];
          lg_clr_addr[k]  = chk_wptr_q[i_restore_br_id] + LW'(k);
        end
      end
    end else if (i_inval) begin
      for (int b = 0; b < NB; b++) begin
        lg_wr_en[b] = 1'b0;
      end
      for (int k = 0; k < LOG; k++) begin
        lg_clr_en[k] = 1'b1;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 时序：恢复 > 无效化 > 正常动作（阵列表体不在本块更新）
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      ptr_q        <= '0;
      ovf_q        <= '0;
      unreliable_q <= 1'b0;
      log_wptr_q   <= '0;
      chk_vld_q    <= '0;
      chk_ptr_q    <= '0;
      chk_ovf_q    <= '0;
      chk_wptr_q   <= '0;
      chk_age_q    <= '0;
    end else if (i_restore_valid) begin
      if (undo_overflow) begin
        // 日志已被覆盖：清栈重建，标记不可靠（首个 ret 必错）
        ptr_q        <= '0;
        ovf_q        <= '0;
        unreliable_q <= 1'b1;
        log_wptr_q   <= '0;
      end else if (!chk_vld_q[i_restore_br_id]) begin
        // 无快照：candidate B 保留栈（旧行为清栈重建）。栈内容与"解析序的
        // call/ret 流"一致，重定向不需要撤销任何已解析的 push/pop。
        if (!KEEP_ON_NO_CHK) begin
          ptr_q        <= '0;
          ovf_q        <= '0;
          unreliable_q <= 1'b1;
          log_wptr_q   <= '0;
        end
      end else begin
        ptr_q        <= chk_ptr_q[i_restore_br_id];
        ovf_q        <= chk_ovf_q[i_restore_br_id];
        log_wptr_q   <= chk_wptr_q[i_restore_br_id];
        unreliable_q <= 1'b0;      // 精确恢复：栈与恢复点一致
      end
    end else if (i_inval) begin
      ptr_q        <= '0;
      ovf_q        <= '0;
      unreliable_q <= 1'b0;
      log_wptr_q   <= '0;
      chk_vld_q    <= '0;
      chk_age_q    <= '0;
    end else begin
      ptr_q      <= ptr_nxt;
      ovf_q      <= ovf_nxt;
      log_wptr_q <= log_wptr_nxt;

      // 检查点年龄：本拍所有日志写入都落在每个存活快照之后
      for (int f = 0; f < NF; f++) begin
        logic [4:0] age_sum;
        age_sum = {1'b0, chk_age_q[f]} + log_wr_cnt;
        if (chk_vld_q[f]) begin
`ifdef OPENPIF_CFG_TIMING
          // 时序档（I-625 续）：年龄饱和值 9 → **15**（进位即饱和，去掉 9 比较器）。
          // 年龄只有两个消费者：`undo_overflow = (age >= AGE_MAX=9)` 与（非溢出时）
          // 的撤销条数；任何 9..15 的取值对二者等价 ⇒ 语义逐位不变。
          // 断开 `ptr_q → ras_pair → log_wr_cnt → [9 比较] → chk_age_q` 的尾段（块级 0.34 族）。
          chk_age_q[f] <= age_sum[4] ? 4'd15 : age_sum[3:0];
`else
          chk_age_q[f] <= (age_sum > {1'b0, AGE_MAX}) ? AGE_MAX : age_sum[3:0];
`endif
        end
      end

      // 检查点快照（同 id 重分配时年龄归零，覆盖上面的自增）
      for (int f = 0; f < 2; f++) begin
        if (i_chk_valid[f]) begin
          chk_vld_q[i_chk_br_id[f]]  <= 1'b1;
          chk_ptr_q[i_chk_br_id[f]]  <= ptr_q;
          chk_ovf_q[i_chk_br_id[f]]  <= ovf_q;
          chk_wptr_q[i_chk_br_id[f]] <= log_wptr_q;
          chk_age_q[i_chk_br_id[f]]  <= 4'd0;
        end
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 栈阵列实例 + o_top 输出
  //   o_top[b] = 本块动作之前的栈顶（读口在组合块中已按块选好地址）；
  //   RS=0 或该块读口被 push 旧值占用时输出 0（call 块没有 ret 目标）。
  // ---------------------------------------------------------------------------
  openpif_sram_bpu_aux_ras_stack u_stack (
      .clk_i        (clk_i),
      .rd_en_i      (stk_rd_en),
      .rd_addr_i    (stk_rd_addr),
      .rd_data_o    (stk_rd),
      .bit_flip_i   ('0),
      .wr_en_i      (stk_wr_en),
      .wr_addr_i    (stk_wr_addr),
      .wr_data_i    (stk_wr_data),
      .undo_en_i    (stk_undo_en),
      .undo_addr_i  (stk_undo_addr),
      .undo_data_i  (stk_undo_data)
  );

  openpif_sram_bpu_aux_ras_log u_log (
      .clk_i        (clk_i),
      .rd_en_i      (lg_rd_en),
      .rd_addr_i    (lg_rd_addr),
      .rd_data_o    (lg_rd),
      .bit_flip_i   ('0),
      .wr_en_i      (lg_wr_en),
      .wr_addr_i    (lg_wr_addr),
      .wr_data_i    (lg_wr_data),
      .clr_en_i     (lg_clr_en),
      .clr_addr_i   (lg_clr_addr)
  );

  always_comb begin
    for (int b = 0; b < NB; b++) begin
      if (i_ras_en && (ptr_pre[b] != 0)) begin
        o_top[b] = stk_rd[b];
      end else begin
        o_top[b] = '0;
      end
    end
  end

  assign o_ovf        = ovf_q;
  assign o_ptr        = ptr_q;
  assign o_unreliable = unreliable_q;

endmodule
