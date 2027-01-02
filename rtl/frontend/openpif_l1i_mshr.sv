// openpif_l1i_mshr.sv — L1I 行缺失 MSHR（MSHR_I 项）：同 line 合并 / id 回显 / 失效清空
//
// 职责
//   前端只产生一条窄接口（`req_valid/req_pa/req_ready`，fetch_pipe 的「本行缺失」
//   上报），本模块把它扩展成 **N 笔可同时在飞** 的 L1I↔L2 行事务：
//     * 分配：请求到来时按 PA[PA_W-1:6] 查在飞项，同 line 直接**合并**（不再发
//       L2 请求，等同一笔 fill）；否则取最低空闲项（见「项占用」）。
//     * 发送：每个未发送项按**最低项号优先**向 L2 发一笔行读，请求 id = 项号。
//       L2 的 `l1i_req_id_i` 只有 3 bit，故 N ≤ 8（`N > 8` 时下面的 SIM 断言报警）。
//     * 回填：L2 响应带 **id 回显**（`l2_rsp_id`）；按 id 定位项，用该项**在分配
//       时刻锁存的 PA 与 way** 驱动 tag/data 宏写口。响应可以乱序到达（L2 两个
//       bank 各自出队，见 openpif_l2 的 rsp_gnt_l1i），因此「fill 顺序」由
//       per-id 的 PA/way 决定，不依赖到达顺序；一笔响应最多写一行，不存在同一行
//       被两笔响应写两次（同 line 合并保证一项一线）。
//     * 失效：整表 flush（fence.i / icache 整表 CMO）清掉全部**等待前端**的项；
//       单行 CMO（icache.ipa/iva）只清 PA 相同的项。清掉的项若 L2 事务仍在飞，
//       响应到达时只回收项（不写阵列）——旧数据因此不会在清扫后复活。
//
// 项占用（`v` / `out` 两位的状态编码，是"多 miss 不互踩"的核心）
//   `v`   ：项在等前端可见的 fill（fetch_pipe 的某组在 ICACHE_MISS 上等它）。
//   `out` ：该 id 的 L2 事务未回。
//   分配要求 `!v && !out`（**空闲**）。失效只清 `v`，保留 `out` —— 这样"失效
//   之后新分配的同一项号"不可能被失效前那笔响应的数据填上（旧响应到达时
//   `out=1 && v=0`，只回收不写阵列）。这是旧单笔实现（core_top 的 `l1i_out_v_q`）
//   在失效后靠 epoch 闸门 + "单笔在飞"隐式保证的性质；多笔在飞时必须在项上显式
//   表达，否则会拿到 fence.i 之前的旧行。
//   代价：L2 若丢响应，该项号永久不可再分配（与旧实现的"单笔卡死"同性质）。
//
// 替换 way
//   way 在**分配**时刻从轮转指针取，并随项携带。并发项因此必然拿到不同的 way
//   （同 set 的两笔 miss 不会互相覆盖）；旧实现在**响应**时刻才递增指针，多笔在飞
//   时同 set 的两笔会拿到同一 way。这是本模块相对旧 core_top 适配层的行为改进。
//
// 两种回填来源（迁移期并存，二者互斥）
//   1. `l2_rsp_*`（id 回显）：本模块自己算 fill 地址并驱动宏写口。core_top 接线
//      改为直通后端只走这条。
//   2. 外部 fill 口（`fill_tag_we_i/tag_addr/tag_data/fill_err_*`）：core_top 目前的
//      单笔适配层自己算地址、直接把 fill 写进 fetch_pipe。本模块把这类事件当作
//      "按 PA 匹配的完成"用来回收项（否则项永不释放）。该路径在 core_top 改为
//      id 直通后被恒 0 掉（综合时整段消失），保留它是为了"前端先落地、core_top
//      接线后置"的过渡期里 lint/回归仍然可跑（见报告里的 core_top hunk）。
//
// 时钟 / 复位
//   单时钟 `clk_i`；`rst_n_i` 异步置位、同步释放。
//
// @spec-ref spec/design/microarch/frontend.md §3（L1I 几何 / refill / 失效清扫）
// @spec-ref spec/design/microarch/memory.md §7（L1I↔L2 通道、id 回显、fence.i 次序）
// @spec-invariant 同一 line（PA[PA_W-1:6]）最多一个 `v=1` 的项；并发 fill 各自
//   写自己分配时锁存的 {way, set}，不会互相覆盖。
// @agent-caution `out` 不可在失效时一起清：那会让失效前发出的响应落到失效后
//   重新分配的同一项号上，把 fence.i 之前的旧行写回阵列。
module openpif_l1i_mshr
  import openpif_params_pkg::*;
#(
    parameter int N = MSHR_I      // 在飞行事务上限（L2 的 L1I id 只有 3 bit ⇒ N ≤ 8）
)(
    input  logic                clk_i,
    input  logic                rst_n_i,

    // ---- 前端行请求（fetch_pipe：valid/ready，pa = 行基址）-----------------
    input  logic                req_valid_i,
    input  logic [PA_W-1:0]     req_pa_i,
    output logic                req_ready_o,     // 同 line 合并或分配成功
    output logic                req_merge_o,     // 本拍受理的是同 line 合并（观测）
    output logic                full_o,          // 无空闲项（req 只能靠合并受理）

    // ---- 至 L2（core_top 直通）：id = 项号，响应原样回显 -------------------
    output logic                l2_req_valid_o,
    output logic [PA_W-1:0]     l2_req_pa_o,
    output logic [2:0]          l2_req_id_o,
    input  logic                l2_req_ready_i,

    // ---- L2 回填响应（单拍整行，可乱序）-----------------------------------
    input  logic                l2_rsp_valid_i,
    input  logic [511:0]        l2_rsp_data_i,
    input  logic                l2_rsp_err_i,
    input  logic [2:0]          l2_rsp_id_i,

    // ---- fill 写口（至 fetch_pipe 的 tag/data 宏写口）----------------------
    output logic                fill_tag_we_o,
    output logic [L1I_IDX_W+$clog2(L1I_WAYS)-1:0] fill_tag_addr_o,   // {way, set}
    output logic [L1I_TAG_W:0]  fill_tag_data_o,                     // {tag, valid}
    output logic                fill_data_we_o,
    output logic [L1I_IDX_W+$clog2(L1I_WAYS)-1:0] fill_data_addr_o,
    output logic [511:0]        fill_data_o,
    output logic [63:0]         fill_data_strb_o,
    output logic                fill_err_o,       // 本行取指 access fault
    output logic [PA_W-7:0]     fill_err_pa_o,
    output logic [PA_W-1:0]     fill_pa_o,        // 本拍 fill 的行基址（观测口）

    // ---- 迁移期：外部（core_top 旧单笔适配层）直接下发的 fill 事件 ---------
    //   仅用于回收项；fill 本身由该路径自己写进 fetch_pipe（见文件头）。
    input  logic                ext_fill_tag_we_i,
    input  logic [L1I_IDX_W+$clog2(L1I_WAYS)-1:0] ext_fill_tag_addr_i,
    input  logic [L1I_TAG_W:0]  ext_fill_tag_data_i,
    input  logic                ext_fill_err_i,
    input  logic [PA_W-7:0]     ext_fill_err_pa_i,

    // ---- 失效 --------------------------------------------------------------
    input  logic                inval_i,          // 整表 flush：清全部等待项
    input  logic                inval_line_i,     // 单行 CMO（icache.ipa/iva）
    input  logic [PA_W-1:0]     inval_line_pa_i,

    // ---- 状态（观测 / SIM 断言）-------------------------------------------
    output logic                busy_o,           // 有项在等 fill（前端可见的在飞 miss）
    output logic [N-1:0]        valid_o
);

  localparam int ID_W  = (N <= 1) ? 1 : $clog2(N);
  localparam int SET_W = L1I_IDX_W;                    // 7
  localparam int WAY_W = $clog2(L1I_WAYS);             // 3
  localparam int TAW   = SET_W + WAY_W;                // 10 = {way, set}
  localparam int PAW   = PA_W - BLK_W;                 // 34 = PA[PA_W-1:6]
  localparam int TAG_W = L1I_TAG_W;                    // 27

  // ---- 项状态 -------------------------------------------------------------
  logic [N-1:0]              v_q;      // 等 fill（前端可见）
  logic [N-1:0]              out_q;    // L2 事务未回
  logic [N-1:0][PAW-1:0]     pa_q;     // 行基址 PA[PA_W-1:6]
  logic [N-1:0][WAY_W-1:0]   way_q;    // 分配时锁存的 fill way
  logic [WAY_W-1:0]          wptr_q;   // 轮转替换指针（分配时递增）

  // ---- 请求受理：同 line 合并 / 最低空闲项 --------------------------------
  logic                      mer_any;
  logic                      free_any;
  logic [ID_W-1:0]           free_idx;
  logic                      alloc;
  logic [ID_W-1:0]           alloc_idx;

  assign full_o      = !free_any;
  assign req_ready_o = mer_any | free_any;
  assign req_merge_o = req_valid_i && mer_any;
  assign alloc       = req_valid_i && !mer_any && free_any;
  assign alloc_idx   = free_idx;

  always_comb begin
    mer_any  = 1'b0;
    free_any = 1'b0;
    free_idx = '0;
    // 高 → 低遍历 + 无条件赋值 ⇒ 落在**最低项号**上（固定优先级，省仲裁树）
    for (int e = N - 1; e >= 0; e--) begin
      if (v_q[e] && (pa_q[e] == req_pa_i[PA_W-1:BLK_W])) mer_any = 1'b1;
      if (!v_q[e] && !out_q[e]) begin
        free_any = 1'b1;
        free_idx = ID_W'(e);
      end
    end
  end

  // ---- 发送：最低项号优先，一拍一笔 --------------------------------------
  logic                      pend_any;
  logic [ID_W-1:0]           pend_idx;

  always_comb begin
    pend_any = 1'b0;
    pend_idx = '0;
    for (int e = N - 1; e >= 0; e--) begin
      if (v_q[e] && !out_q[e]) begin
        pend_any = 1'b1;
        pend_idx = ID_W'(e);
      end
    end
  end

  // 失效当拍不再向 L2 发新请求（该项已在同拍被清，发出去只会多一笔无人认领的
  // 事务）；`fence.i` 之后的第一笔请求由 fetch_pipe 在清扫结束后重发。
  assign l2_req_valid_o = pend_any && !inval_i;
  assign l2_req_pa_o    = {pa_q[pend_idx], {BLK_W{1'b0}}};
  assign l2_req_id_o    = 3'(pend_idx);

  // ---- 回填：id 定位 ------------------------------------------------------
  logic                      rsp_id_ok;
  logic                      rsp_own;      // 本模块的事务（out_q 有效）
  logic                      rsp_fill;     // 该项仍在等前端可见的 fill
  logic [ID_W-1:0]           ridx;

  assign ridx      = ID_W'(l2_rsp_id_i);
  // 注意不能用 `3'(N)` 比较：N=8 时 3 bit 里是 0，判据会恒假（把全部响应丢掉）。
  assign rsp_id_ok = (32'(l2_rsp_id_i) < 32'(N));
  assign rsp_own   = l2_rsp_valid_i && rsp_id_ok && out_q[ridx];
  assign rsp_fill  = rsp_own && v_q[ridx];

  assign fill_tag_addr_o  = {way_q[ridx], pa_q[ridx][SET_W-1:0]};
  assign fill_tag_data_o  = {pa_q[ridx][PAW-1:SET_W], 1'b1};
  assign fill_data_addr_o = fill_tag_addr_o;
  assign fill_data_o      = l2_rsp_data_i;
  assign fill_data_strb_o = {64{1'b1}};
  // 失效后到达的响应（`v=0`）只回收项，不写阵列：否则会把 fence.i 之前的旧行
  // 写回去（`openpif_l1i_inval` 的 epoch 闸门只在清扫窗口内挡得住）。
  assign fill_tag_we_o    = rsp_fill && !l2_rsp_err_i;
  assign fill_data_we_o   = fill_tag_we_o;
  assign fill_err_o       = rsp_fill &&  l2_rsp_err_i;
  assign fill_err_pa_o    = pa_q[ridx];
  assign fill_pa_o        = {pa_q[ridx], {BLK_W{1'b0}}};

  // ---- 迁移期：外部 fill 事件按 PA 匹配回收项 ----------------------------
  //   PA 由 {tag, set} 还原（与 fetch_pipe 的 `fill_line_is_miss` 同口径）。
  logic [PAW-1:0]            ext_pa;
  logic [N-1:0]              ext_hit;
  logic [N-1:0]              ext_clr;

  assign ext_pa = {ext_fill_tag_data_i[TAG_W:1], ext_fill_tag_addr_i[SET_W-1:0]};

  always_comb begin
    ext_hit = '0;
    for (int e = 0; e < N; e++) begin
      ext_hit[e] = ext_fill_tag_we_i && ext_fill_tag_data_i[0] &&
                   (pa_q[e] == ext_pa) && (v_q[e] || out_q[e]);
    end
  end

  always_comb begin
    ext_clr = '0;
    for (int e = 0; e < N; e++) begin
      ext_clr[e] = (ext_fill_err_i && (pa_q[e] == ext_fill_err_pa_i) &&
                    (v_q[e] || out_q[e])) | ext_hit[e];
    end
  end

  assign busy_o  = |v_q;
  assign valid_o = v_q;

  // ---- 状态更新（优先级：响应/外部回收 < 分配/发送 < 失效）---------------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      v_q    <= '0;
      out_q  <= '0;
      pa_q   <= '0;
      way_q  <= '0;
      wptr_q <= '0;
    end else begin
      // 1) L2 响应：回收该项。`v=0`（已失效）时只清 out。
      for (int e = 0; e < N; e++) begin
        if (rsp_own && (ridx == ID_W'(e))) begin
          out_q[e] <= 1'b0;
          v_q[e]   <= 1'b0;
        end
        // 1b) 迁移期外部 fill：按 PA 回收（含失效后仍在飞的项）
        if (ext_clr[e]) begin
          out_q[e] <= 1'b0;
          v_q[e]   <= 1'b0;
        end
      end

      // 2) 分配：锁存 PA 与分配时刻的 way；轮转指针同时推进
      if (alloc) begin
        v_q[alloc_idx]      <= 1'b1;
        pa_q[alloc_idx]     <= req_pa_i[PA_W-1:BLK_W];
        way_q[alloc_idx]    <= wptr_q;
        wptr_q              <= wptr_q + WAY_W'(1);
      end

      // 3) 发送：记下 L2 事务在飞
      if (l2_req_valid_o && l2_req_ready_i) out_q[pend_idx] <= 1'b1;

      // 4) 失效（最高优先级）：整表 flush 清全部等待项；`out` 保留
      for (int e = 0; e < N; e++) begin
        if (inval_line_i &&
            (pa_q[e] == inval_line_pa_i[PA_W-1:BLK_W]) && (v_q[e] || out_q[e]))
          v_q[e] <= 1'b0;
      end
      if (inval_i) v_q <= '0;
    end
  end

`ifndef SYNTHESIS
  // N 必须装得进 L2 的 3 bit L1I id。
  initial begin
    if (N > 8)
      $error("openpif_l1i_mshr: N=%0d exceeds the 3-bit L1I request id (max 8)", N);
    if (N < 2)
      $error("openpif_l1i_mshr: N=%0d cannot express multi-miss (need >= 2)", N);
  end

  // 失效是单拍脉冲，`v_q` 的清在时钟沿才生效 ⇒ "清干净了"必须在下一拍看。
  logic inval_d_q;
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) inval_d_q <= 1'b0;
    else          inval_d_q <= inval_i;
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i) begin
      // I-1：同一 line 最多一个等待项（同 line 合并的不变量）。
      for (int a = 0; a < N; a++)
        for (int b = a + 1; b < N; b++)
          if (v_q[a] && v_q[b] && (pa_q[a] == pa_q[b]))
            $error("l1i_mshr: two live entries for one line (a=%0d b=%0d pa=%h)",
                   a, b, {pa_q[a], 6'b0});

      // I-2：id 不重复 —— 每个 L2 响应必须正好落在 out=1 的项上（同一 id 不会有
      // 两笔同时在飞；响应到达时该项必须仍被本模块持有）。
      if (l2_rsp_valid_i && !(rsp_id_ok && out_q[ridx]))
        $error("l1i_mshr: response id %0d has no outstanding entry", l2_rsp_id_i);

      // I-3：失效后全清（脉冲的下一拍 `v` 必须全 0）。
      if (inval_d_q && (|v_q))
        $error("l1i_mshr: live entries survived an icache invalidate (%b)", v_q);

      // I-4：两笔 fill 写口同拍只能来自一个来源（MSHR 自己 vs 迁移期外部口）。
      if (fill_tag_we_o && ext_fill_tag_we_i)
        $error("l1i_mshr: MSHR fill and external fill asserted in the same cycle");
    end
  end
`endif

endmodule
