// openpif_l1i_inval.sv — fence.i 触发的 L1I tag 阵列失效清扫 + fill epoch 闸门
//
// 职责
//   `fence.i` 必须在后续取指看到本 hart 之前的 store。L1D 的脏行由 LSU 在
//   `fence_done` 之前写回并排空（rtl/lsu/openpif_lsu.sv 的 `l1d_clean_req/done`），
//   但 L1I 里的旧行仍在：tag 阵列没有 clear 端口（openpif_sram_l1i_tagw 的写口
//   一次只写一个 way lane 的 `{tag, valid}`），只能逐 lane 写 `valid=0`。
//   本模块就是这条清扫序列的定序器：
//     * `inval_req_i`（fence.i 单拍脉冲）后的下一拍起，每拍向 tag 写口发一个
//       `{tag=0, valid=0}` lane 写，索引 `{way, set}` 从 0 递增到 1023：
//       **1024 拍写完 128 set × 8 way**，`busy_o` 恰好高 1024 拍。
//     * 清扫期间 `busy_o=1`：`openpif_fetch_pipe` 据此停取指（`f1_ready_o=0`）
//       并冻结 tag/data 读口。停取指是正确性要求，不只是省功耗：任何在清扫期间
//       取到的组都可能命中**还没轮到**的旧行。
//     * 清扫与 fill **时分复用同一个 tag 写口**（`rtl/mem/**` 不改）：`busy_o=1`
//       的拍写口归清扫，fill 的 tag/data 写被丢弃。
//
// epoch 闸门（3 行原理）
//   1. 清扫开始的那一拍把 `stale_q` 置 1；此后到达的 fill 一定来自**清扫之前**
//      发出的行请求（清扫期间前端停取指、不发新请求），写进去就是复活旧行。
//   2. `stale_q=1` 期间一律丢弃 fill 写（`fill_drop_o`），直到前端在清扫结束后
//      真正发出**一笔新的**行请求（`req_fire_i`）才清 0 —— 这一笔的 fill 数据
//      是 fence.i 之后从 L2/存储器读的，可以安全落盘。
//   3. 正确性依赖 L1I 只有**一个**在飞 fill（core_top 的 `l1i_out_v_q`：
//      `l1i_req_ready = l2_l1i_req_ready && !l1i_out_v_q`）——旧 fill 未返回时
//      新请求不可能被接收，所以"新请求已发出"等价于"旧 epoch 的 fill 已经过去"。
//
// 时钟 / 复位
//   单时钟 `clk_i`；`rst_n_i` 异步置位、同步释放。复位清 `busy_q`/`stale_q`。
//
// 关键不变量
//   I-1 一次 `inval_req_i` 产生**恰好** 1024 个写脉冲（`wr_en_o` 高 1024 拍），
//       覆盖 `{way,set}` 的全部 1024 个组合，每个只写一次。
//   I-2 `busy_o=1` 期间不接受新的 `inval_req_i`（背靠背 fence.i 的第二条脉冲
//       不重启序列：正在进行的清扫本来就覆盖全部 lane，重启只会延长停取指）。
//   I-3 `fill_drop_o` 在 `inval_req_i` 当拍、整个 `busy_o` 期间以及 `stale_q`
//       为 1 时恒为 1；`stale_q` 只由 `req_fire_i` 清除。
//   I-4 `wr_data_o` 恒 0 = `{tag[26:0], valid}` 的 `valid=0` 编码；parity 由
//       `openpif_sram_model` 在写后按整字重算（MASK_GRAN=28，每 way 一个 strobe）。
//
// @spec-ref spec/design/microarch/frontend.md §3（L1I 失效清扫）、§9.2（fence.i 时序）
// @spec-ref spec/ip/sram_list.md §2.1 SRAM-01（L1 I-Cache TAG RAM 无 clear 口）
// @agent-caution 清扫时长是 fence.i 的**新增固定开销**：1024 拍停取指。若以后要
//   缩短，只能改 `rtl/mem/openpif_sram_l1i_tagw` 的写掩码（一次写 4 lane）并同步
//   sram_inventory.json —— 不能在本模块里"跳着写"，未写的 lane 仍是旧行。
module openpif_l1i_inval
  import openpif_params_pkg::*;
(
    input  logic  clk_i,
    input  logic  rst_n_i,

    // fence.i 单拍脉冲（来自 flush_ctrl 的 `fe_fence_i_flush_o`，行类 icache CMO
    // 已被 core_top 抑制，见 fetch_top 的 sweep_req）
    input  logic  inval_req_i,
    // 清扫结束后前端发出的第一笔 L1I 行请求握手（`l1i_req_valid && ready`）
    input  logic  req_fire_i,

    // ---- I-593：CustCmo icache CMO cacheop（电平握手，req 保持到 done）----
    // op：2'b01 = 整表（icache.iall/ialls 等价 fence.i sweep）
    //     2'b10 = 单行（icache.ipa/iva：完整 PA tag 比较，只失效命中 way）
    // pa：单行操作的**物理地址**。M8（2026-12-12）：VA 类 `icache.iva` 在分页生效
    //     （satp.MODE!=Bare 且当前特权!=M）时由 `openpif_ex_sys` 判成非法指令，
    //     根本到不了本端口 ⇒ 这里拿到的值**已经是 PA**（Bare/M 态 VA==PA；
    //     `icache.ipa` 的 rs1 本来就是 PA）。**不要**在此补 TLB/翻译：判据在单
    //     一出处 `openpif_ex_sys` 的 `cmo_va_class_c/cmo_paging_c`，
    //     见 spec/design/microarch/frontend.md §3.2 与 spec/ip/cmo.md §2.1。
    input  logic  cmo_req_i,
    input  logic [1:0]  cmo_op_i,
    input  logic [63:0] cmo_va_i,
    output logic  cmo_done_o,          // 电平，仅 cmo_req_i 期间为 1

    // 单行段的 tag 读口借用（busy 期间 fetch_pipe 把读口让给本模块，F1 已停）
    output logic  cmo_rd_en_o,
    output logic  [L1I_IDX_W-1:0] cmo_rd_set_o,
    input  logic  [L1I_WAYS*(L1I_TAG_W+2)-1:0] cmo_tag_rd_data_i,

    output logic  busy_o,        // 维护进行中：前端必须停取指
    output logic  wr_en_o,       // tag 写口：维护 lane 写
    output logic  [L1I_IDX_W+$clog2(L1I_WAYS)-1:0] wr_addr_o,   // {way, set}
    output logic  fill_drop_o    // 本拍 fill 属于旧 epoch：丢弃 tag/data 写
);

  localparam int SET_W  = L1I_IDX_W;              // 7
  localparam int WAY_W  = $clog2(L1I_WAYS);       // 3
  localparam int IDX_W  = SET_W + WAY_W;          // 10
  localparam int LANE_W = L1I_TAG_W + 2;          // {parity, valid, tag}
  localparam logic [IDX_W-1:0] IDX_LAST = '1;     // 1023

  logic              busy_q;
  logic              stale_q;
  logic [IDX_W-1:0]  idx_q;

  // ---- I-593 cacheop 状态 -------------------------------------------------
  //   三类序列共用 busy_q（fetch 冻结 / fill 闸门 / f2 重读恢复全部挂在它上）：
  //     * fence.i 脉冲或 cmo op=01 ⇒ 整表 sweep（idx 0..1023 逐 lane 写）；
  //     * cmo op=10 ⇒ 单行：L_RD（借读口读 set）→ L_CMP（8 lane tag 比较）→
  //       L_WR（只对命中 way 写 INVALID，一 way 一拍）→ L_HOLD（busy 保持、
  //       done 电平，直到调用方撤销 req）。
  //   `pend_*`：cmo_req 到来时 sweep 还在跑（背靠背 fence.i → icache CMO）⇒
  //   锁存请求，sweep 结束当拍无缝接续，调用方只看到 done 变晚（不死锁）。
  localparam logic [2:0] L_IDLE = 3'd0, L_RD = 3'd1, L_CMP = 3'd2,
                         L_WR = 3'd3, L_HOLD = 3'd4;
  logic [2:0]              line_st_q;
  logic                    line_q;      // 本次 busy 是单行序列
  logic                    cmo_q;       // 本次 busy 来自 cmo_req（区别于 fence.i 脉冲）
  logic [SET_W-1:0]        cset_q;
  logic [L1I_TAG_W-1:0]    ctag_q;
  logic [L1I_WAYS-1:0]     hit_q;
  logic [WAY_W-1:0]        wcnt_q;
  logic                    pend_q;
  logic [1:0]              pend_op_q;
  logic [63:0]             pend_va_q;

  // lane 布局：{parity, valid, tag[26:0]}（tagw 阵列与 tb_l1i_tagw 的 lane_exp 同口径）
  logic [L1I_WAYS-1:0] cmp_valid, cmp_tag_hit;
  always_comb begin
    for (int w = 0; w < L1I_WAYS; w++) begin
      cmp_valid[w] = cmo_tag_rd_data_i[w*LANE_W + L1I_TAG_W];
      cmp_tag_hit[w] = cmp_valid[w] &&
        (cmo_tag_rd_data_i[w*LANE_W +: L1I_TAG_W] == ctag_q);
    end
  end

  logic cmo_accept;
  logic done_hold;         // L_HOLD：done 电平段
  logic sweep_last;        // sweep 走到最后一个 lane

  assign busy_o      = busy_q;
  assign done_hold   = (line_st_q == L_HOLD);
  assign sweep_last  = !line_q && (idx_q == IDX_LAST);
  assign cmo_done_o  = cmo_req_i && done_hold;
  assign cmo_rd_en_o = line_q && (line_st_q == L_RD);
  assign cmo_rd_set_o = cset_q;
  assign line_start  = cmo_accept && (pend_op_q == 2'b10);
  assign cmo_accept  = pend_q && !busy_q;
  assign fill_drop_o = busy_q | inval_req_i | stale_q;

  // 写口：整表段逐 lane 连续写；单行段只在 L_WR 对命中 way 写；HOLD 段不写。
  assign wr_en_o   = done_hold ? 1'b0
                   : line_q   ? ((line_st_q == L_WR) && hit_q[wcnt_q])
                   : busy_q;                       // fence.i 脉冲的整表 sweep
  assign wr_addr_o = line_q ? {WAY_W'(wcnt_q), cset_q} : idx_q;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      busy_q  <= 1'b0;
      stale_q <= 1'b0;
      idx_q   <= '0;
      line_q  <= 1'b0;
      cmo_q   <= 1'b0;
      line_st_q <= L_IDLE;
      cset_q  <= '0;
      ctag_q  <= '0;
      hit_q   <= '0;
      wcnt_q  <= '0;
      pend_q  <= 1'b0;
      pend_op_q <= 2'b00;
      pend_va_q <= 64'd0;
    end else begin
      // 请求受理：fence.i 脉冲（未被 I-2 吞掉）或锁存的 cmo 请求
      if (inval_req_i && !busy_q) begin
        // I-1/I-2：从 {way=0,set=0} 起逐 lane 写；已在清扫中则忽略新脉冲。
        busy_q  <= 1'b1;
        stale_q <= 1'b1;
        idx_q   <= '0;
        line_q  <= 1'b0;
        cmo_q   <= 1'b0;
        line_st_q <= L_IDLE;
      end else if (cmo_req_i && !busy_q && !pend_q) begin
        // cmo 请求直接受理（空闲）
        busy_q  <= 1'b1;
        stale_q <= 1'b1;
        idx_q   <= '0;
        cmo_q   <= 1'b1;
        if (cmo_op_i == 2'b10) begin
          line_q    <= 1'b1;
          line_st_q <= L_RD;
          cset_q    <= cmo_va_i[BLK_W +: SET_W];
          ctag_q    <= cmo_va_i[BLK_W + SET_W +: L1I_TAG_W];
        end else begin
          line_q    <= 1'b0;
          line_st_q <= L_IDLE;      // 整表：沿用 idx 走查
        end
      end else if (cmo_accept) begin
        // sweep 结束当拍接续锁存的 cmo 请求
        busy_q    <= 1'b1;
        stale_q   <= 1'b1;
        idx_q     <= '0;
        cmo_q     <= 1'b1;
        line_q    <= (pend_op_q == 2'b10);
        line_st_q <= (pend_op_q == 2'b10) ? L_RD : L_IDLE;
        if (pend_op_q == 2'b10) begin
          cset_q <= pend_va_q[BLK_W +: SET_W];
          ctag_q <= pend_va_q[BLK_W + SET_W +: L1I_TAG_W];
        end
        pend_q    <= 1'b0;
      end else if (busy_q) begin
        if (line_q) begin
          case (line_st_q)
            L_RD:   line_st_q <= L_CMP;                 // 读口 RDLAT=1，下拍比较
            L_CMP: begin
              hit_q     <= cmp_tag_hit;
              wcnt_q    <= '0;
              line_st_q <= L_WR;
            end
            L_WR: begin
              // 命中 way 已在本拍写 INVALID（wr_en_o/wr_addr_o）
              if (wcnt_q == WAY_W'(L1I_WAYS - 1)) line_st_q <= L_HOLD;
              else                                 wcnt_q <= wcnt_q + WAY_W'(1);
            end
            default: begin // L_HOLD：done 已抬，等调用方撤销 req
              if (!cmo_req_i) begin
                busy_q    <= 1'b0;
                line_q    <= 1'b0;
                line_st_q <= L_IDLE;
              end
            end
          endcase
        end else begin
          // 整表走查（fence.i 脉冲：走完即撤 busy；cmo 整表：走完进 HOLD）
          if (done_hold) begin
            // HOLD：done 已抬（电平），等调用方撤销 req
            if (!cmo_req_i) begin
              busy_q    <= 1'b0;
              cmo_q     <= 1'b0;
              line_st_q <= L_IDLE;
            end
          end else if (sweep_last) begin
            if (cmo_q) line_st_q <= L_HOLD;
            else       busy_q <= 1'b0;
            idx_q <= '0;
          end else begin
            idx_q <= idx_q + 1'b1;
          end
        end
        // 请求在 busy 期间到来（且不属于本序列）：锁存，结束后接续（不死锁）
        if (cmo_req_i && !cmo_q && !line_q && !pend_q && !done_hold) begin
          pend_q    <= 1'b1;
          pend_op_q <= cmo_op_i;
          pend_va_q <= cmo_va_i;
        end
      end
      // I-3：只有"维护之后新发出的一笔行请求"才解除 fill 闸门。
      if (req_fire_i) stale_q <= 1'b0;
    end
  end

`ifndef SYNTHESIS
  // 清扫期间前端不得发新行请求（否则该请求的 fill 会被 fill_drop 丢掉而前端
  // 还在等它）：fetch_pipe 的 `l1i_req_valid_o` 已用 `busy_o` 门控。
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i && busy_q && req_fire_i)
      $error("l1i_inval: row request fired during the tag sweep");
  end
  // I-593：单行段不得写未命中的 way；HOLD 段不得写。
  always_ff @(posedge clk_i) begin
    if (rst_n_i && line_q && (line_st_q == L_WR) && wr_en_o && !hit_q[wcnt_q])
      $error("l1i_inval: line cacheop wrote a non-hit way");
    if (rst_n_i && done_hold && wr_en_o)
      $error("l1i_inval: write during done-hold");
  end
`endif

endmodule
