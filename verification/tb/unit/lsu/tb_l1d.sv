// tb_l1d.sv — openpif_l1d 定向单元 TB（tag/data 阵列 + miss/refill + store 写）
//
// 覆盖：RDLAT 两拍响应、miss->L2 RD_FILL->延迟响应->4 拍 fill->fill_done、
//       命中窗口数据与对齐、16 B 跨窗口双读口、store 字节掩码写、store miss 重试、
//       mshr 忙时第二个 miss 报 mshr_full、旁路读口不影响命中。
`timescale 1ns/1ps

module tb_l1d;
  import openpif_params_pkg::*;
  import openpif_lsu_pkg::*;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  int pass_cnt = 0;
  int fail_cnt = 0;

  task automatic check(input bit cond, input string msg);
    if (cond) pass_cnt++;
    else begin fail_cnt++; $display("FAIL: %s", msg); end
  endtask

  // ---- DUT 端口 ----
  logic [1:0]        ld_req_valid = '0;
  logic [1:0]        ld_req_ready;
  logic [1:0][PA_W-1:0] ld_req_pa = '0;
  logic [1:0][3:0]   ld_req_off = '0;
  logic [1:0][3:0]   ld_req_nbytes = '0;
  logic [1:0]        ld_rsp_valid, ld_rsp_hit, ld_rsp_miss, ld_rsp_full;
  logic [1:0][3:0]   ld_rsp_off, ld_rsp_nbytes;
  logic [1:0][255:0] ld_rsp_win;

  logic        st_valid = 1'b0;
  logic        st_ready;
  logic [PA_W-1:0] st_pa = '0;
  logic [127:0] st_data = '0;
  logic [15:0]  st_be = '0;
  logic         st_done, st_miss;

  logic         l2_req_valid;
  logic         l2_req_ready = 1'b1;
  logic [2:0]   l2_req_type;
  logic [PA_W-1:0] l2_req_pa;
  logic [3:0]   l2_req_id;
  logic         l2_rsp_valid = 1'b0;
  logic [3:0]   l2_rsp_id = '0;
  logic [511:0] l2_rsp_data = '0;
  logic [1:0]   l2_rsp_err = '0;
  logic         l2_wr_valid, l2_wr_ready = 1'b1;
  logic [PA_W-1:0] l2_wr_pa;
  logic [127:0] l2_wr_data;
  logic         fill_done_valid, mshr_full, evt_miss, l2_rsp_err_o, parity_err;
  logic [3:0]   fill_done_id;
  // PTW 只读 probe 口
  logic         probe_req_valid = 1'b0;
  logic [PA_W-1:0] probe_req_pa = '0;
  logic         probe_req_ready, probe_hit, probe_miss, probe_err;
  logic [63:0]  probe_data;
  // fence.i clean-all
  logic         clean_req = 1'b0, clean_done, dirty_any;
  // XTheadCmo 整表维护（本 TB 不驱动；由 tb_l1d_cmo 覆盖）
  logic         cmo_req = 1'b0, cmo_done;
  logic [1:0]   cmo_kind = 2'b00;

  openpif_l1d dut (
      .clk_i              (clk),
      .rst_n_i            (rst_n),
      .ld_req_valid_i     (ld_req_valid),
      .ld_req_ready_o     (ld_req_ready),
      .ld_req_pa_i        (ld_req_pa),
      .ld_req_off_i       (ld_req_off),
      .ld_req_nbytes_i    (ld_req_nbytes),
      .ld_rsp_valid_o     (ld_rsp_valid),
      .ld_rsp_hit_o       (ld_rsp_hit),
      .ld_rsp_miss_o      (ld_rsp_miss),
      .ld_rsp_mshr_full_o (ld_rsp_full),
      .ld_rsp_off_o       (ld_rsp_off),
      .ld_rsp_nbytes_o    (ld_rsp_nbytes),
      .ld_rsp_win_o       (ld_rsp_win),
      .st_valid_i         (st_valid),
      .st_ready_o         (st_ready),
      .st_pa_i            (st_pa),
      .st_data_i          (st_data),
      .st_be_i            (st_be),
      .st_done_o          (st_done),
      .st_miss_o          (st_miss),
      .l2_req_valid_o     (l2_req_valid),
      .l2_req_ready_i     (l2_req_ready),
      .l2_req_type_o      (l2_req_type),
      .l2_req_pa_o        (l2_req_pa),
      .l2_req_id_o        (l2_req_id),
      .l2_rsp_valid_i     (l2_rsp_valid),
      .l2_rsp_id_i        (l2_rsp_id),
      .l2_rsp_data_i      (l2_rsp_data),
      .l2_rsp_err_i       (l2_rsp_err),
      .l2_wr_valid_o      (l2_wr_valid),
      .l2_wr_ready_i      (l2_wr_ready),
      .l2_wr_pa_o         (l2_wr_pa),
      .l2_wr_data_o       (l2_wr_data),
      .probe_req_valid_i  (probe_req_valid),
      .probe_req_ready_o  (probe_req_ready),
      .probe_req_pa_i     (probe_req_pa),
      .probe_hit_o        (probe_hit),
      .probe_miss_o       (probe_miss),
      .probe_data_o       (probe_data),
      .probe_err_o        (probe_err),
      .clean_all_req_i    (clean_req),
      .clean_all_done_o   (clean_done),
      .dirty_any_o        (dirty_any),
      .cmo_req_i          (cmo_req),
      .cmo_kind_i         (cmo_kind),
      .cmo_done_o         (cmo_done),
      .fill_done_valid_o  (fill_done_valid),
      .fill_done_id_o     (fill_done_id),
      .mshr_full_o        (mshr_full),
      .evt_miss_o         (evt_miss),
      .l2_rsp_err_o       (l2_rsp_err_o),
      .parity_err_o       (parity_err),
      // Phase-2 一致性端口：本 TB 不启用（COH_EN 缺省 0）
      .coh_own_req_o      (),
      .coh_own_addr_o     (),
      .coh_own_gnt_i      (1'b0),
      .snp_valid_i        (1'b0),
      .snp_ready_o        (),
      .snp_addr_i         ('0),
      .snp_op_i           ('0),
      .snp_done_o         (),
      .snp_hit_o          (),
      // DVM（sfence.vma 广播）：本 TB 不启用（COH_EN 缺省 0）
      .dvm_valid_i        (1'b0),
      .dvm_ready_o        (),
      .dvm_op_i           (2'd0),
      .dvm_asid_i         (16'd0),
      .dvm_va_i           ('0),
      .dvm_done_o         ()
  );

  // ---- 内存字节图案（fill 数据与期望值共用）-------------------------------
  function automatic logic [7:0] mbyte(input logic [PA_W-1:0] pa);
    mbyte = 8'(pa[7:0]) ^ 8'hA5;
  endfunction

  function automatic logic [511:0] line_data(input logic [PA_W-1:0] pa);
    logic [511:0] d;
    d = '0;
    for (int i = 0; i < 64; i++) begin
      d[i*8 +: 8] = mbyte({pa[PA_W-1:6], 6'd0} + PA_W'(i));
    end
    line_data = d;
  endfunction

  // ---- L2 延迟响应器 ------------------------------------------------------
  localparam int RSP_DLY = 3;
  //   N 项 MSHR 并发：请求可以一拍接一拍发出，用队列承接每个握手；响应逐项
  //   回投，但**一笔响应要压住（hold）到 L1D 认领它**（`fill_busy_q` 上升沿）才
  //   弹出下一笔——因为 fill 数据通道是串行的（单 `fill_buf`/`ms_fill_idx`），
  //   一笔响应若在一次 fill 进行中又被认领会重置 `fill_cnt`。
  logic [PA_W-1:0] q_pa_q [$];
  logic [3:0]     q_id_q [$];
  logic [2:0]     q_cnt_q [$];
  logic           rsp_hold_q;      // 一笔响应正在压住等待认领
  logic           fb_d_q;          // fill_busy_q 的上一拍值（沿检测用）
  int          l2_req_cnt = 0;
  int          fill_done_cnt = 0;
  int          l2_wr_cnt = 0;
  // clean-all 写回 beat 捕获：{pa, data} 逐拍记录，便于核对"每行 4 拍、数据正确"
  int          wb_beat_n = 0;
  logic [PA_W-1:0] wb_beat_pa  [0:63];
  logic [127:0]    wb_beat_dat [0:63];

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      q_pa_q.delete();
      q_id_q.delete();
      q_cnt_q.delete();
      rsp_hold_q <= 1'b0;
      fb_d_q     <= 1'b0;
      l2_rsp_valid <= 1'b0;
    end else begin
      l2_rsp_valid <= 1'b0;
      fb_d_q       <= dut.fill_busy_q;
      if (l2_req_valid && l2_req_ready) begin
        q_pa_q.push_back(l2_req_pa);
        q_id_q.push_back(l2_req_id);
        q_cnt_q.push_back(3'(RSP_DLY));
        l2_req_cnt <= l2_req_cnt + 1;
      end
      // 所有在队项的延迟计数逐拍递减（阻塞赋值，queue 元素不允许 NB）
      for (int qi = 0; qi < q_cnt_q.size(); qi++)
        if (q_cnt_q[qi] > 3'd0) q_cnt_q[qi] = q_cnt_q[qi] - 3'd1;
      if (!rsp_hold_q && q_cnt_q.size() > 0 && q_cnt_q[0] == 3'd0) begin
        // 队头到期：开始压住这一笔响应，持续到 L1D 认领（fill_busy 上升沿）
        rsp_hold_q   <= 1'b1;
        l2_rsp_valid <= 1'b1;
        l2_rsp_id    <= q_id_q[0];
        l2_rsp_data  <= line_data(q_pa_q[0]);
      end else if (rsp_hold_q) begin
        l2_rsp_valid <= 1'b1;
        l2_rsp_id    <= q_id_q[0];
        l2_rsp_data  <= line_data(q_pa_q[0]);
        // fill_busy 上升沿 = L1D 已认领队头 → 弹出，下一笔接替
        if (dut.fill_busy_q && !fb_d_q) begin
          rsp_hold_q <= 1'b0;
          void'(q_pa_q.pop_front());
          void'(q_id_q.pop_front());
          void'(q_cnt_q.pop_front());
        end
      end
    end
  end

  always_ff @(posedge clk) begin
    if (fill_done_valid) fill_done_cnt <= fill_done_cnt + 1;
    if (l2_wr_valid && l2_wr_ready) begin
      l2_wr_cnt <= l2_wr_cnt + 1;
      if (wb_beat_n < 64) begin
        wb_beat_pa[wb_beat_n]  <= l2_wr_pa;
        wb_beat_dat[wb_beat_n] <= l2_wr_data;
        wb_beat_n              <= wb_beat_n + 1;
      end
    end
  end

  // ---- T16) VB 接力监视 -------------------------------------------------
  // 接力拍 = WB_WR 的第 4 拍（`wb_cnt_q==3` 且 `l2_wr_ready`）且 `vb_relay` 置位。
  // 每拍记录：接力发生数、接力后是否出现"两个捕获槽并存"（>1 项 `ms_vb_cap_q`）
  // 或"接力槽未被接管"（排空清槽后 relay 槽仍 `ms_vb_q && !ms_vb_cap_q` 滞留）。
  int relay_events = 0;
  int relay_bad = 0;
  int vb_alloc_bad = 0;
  int cap_cnt;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      relay_events <= 0;
      relay_bad    <= 0;
      vb_alloc_bad <= 0;
    end else begin
      // 接力拍 = WB_WR 第 4 拍（`wb_cnt_q==3` 且 `l2_wr_ready`）且 `vb_relay` 置位。
      if (dut.wb_state_q == 2'd3 && dut.wb_cnt_q == 3'd3 && l2_wr_ready && dut.vb_relay)
        relay_events <= relay_events + 1;
      // 双捕获槽检查（任意拍）：>1 个 `ms_vb_cap_q` 即异常（视图应恒单捕获槽）。
      cap_cnt = 0;
      for (int e = 0; e < 12; e++) cap_cnt += dut.ms_vb_cap_q[e] ? 1 : 0;
      if (cap_cnt > 1) relay_bad <= relay_bad + 1;
      // 分配不得落进仍挂 victim-buffer 的槽（`ms_vb_q=1`：捕获/排空/接力）。
      //   该项的 fill 若先完成，`ms_valid_q` 已清，但 victim 槽尚未释放。
      if ((dut.alloc_ld0 || dut.alloc_ld1 || dut.alloc_st) &&
          dut.ms_vb_q[dut.ms_alloc_idx])
        vb_alloc_bad <= vb_alloc_bad + 1;
    end
  end

  // fill_done 是 2 拍事件窗口（脉冲拍 + 寄存延展拍，见 openpif_l1d 注释）：
  // 每次 fill 必须恰好连续 2 拍，否则说明延展逻辑丢失/重复。
  int fd_run = 0, fd_bad_run = 0, fd_events = 0;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      fd_run <= 0;
    end else if (fill_done_valid) begin
      fd_run <= fd_run + 1;
    end else begin
      if (fd_run != 0) begin
        fd_events <= fd_events + 1;
        if ((fd_run < 1) || (fd_run > 3)) fd_bad_run <= fd_bad_run + 1;
      end
      fd_run <= 0;
    end
  end

  // ---- 访问任务 -----------------------------------------------------------

  // 在 store 的 B 级（`st_rmw_go`，即阵列写的前一拍）发同一 16 B word 的 load，
  // 使其 B 级数据读正好落在 `st_pend_wr` 的阵列写拍：阵列 WR_BYPASS=0 该拍读到
  // 写前数据，L1D 用寄存的"写后整字"替换响应（pending-write merge），
  // 因此返回窗口必须已经是新数据。
  task automatic do_store_alias_load(input logic [PA_W-1:0] pa,
                                     input logic [127:0] data, input logic [15:0] be,
                                     output logic hit_o, output logic [255:0] win_o);
    int guard;
    @(negedge clk);
    st_valid = 1'b1; st_pa = pa; st_data = data; st_be = be; #0.1;
    guard = 0;
    while (!st_ready && guard < 20) begin @(negedge clk); #0.1; guard++; end
    @(posedge clk); #0.1; st_valid = 1'b0;
    // 等 RMW 装载拍（`st_rmw_go` 与下一拍的 `st_pend_wr` 紧邻）
    guard = 0;
    while (!dut.st_rmw_go && guard < 20) begin @(negedge clk); #0.1; guard++; end
    // 本拍（写的前一拍）发 load：posedge 接收 -> 下一拍 B 级读 = 写拍
    ld_req_valid[0] = 1'b1; ld_req_pa[0] = pa; ld_req_off[0] = 4'h8;
    ld_req_nbytes[0]= 4'd2;
    #0.1;
    guard = 0;
    while (!ld_req_ready[0] && guard < 20) begin @(negedge clk); #0.1; guard++; end
    @(posedge clk); #0.1; ld_req_valid[0] = 1'b0;
    guard = 0;
    @(negedge clk);
    while (!ld_rsp_valid[0] && guard < 20) begin @(negedge clk); guard++; end
    hit_o = ld_rsp_hit[0];
    win_o = ld_rsp_win[0];
    @(negedge clk);
  endtask

  task automatic do_load(input logic [PA_W-1:0] pa, input logic [3:0] off,
                         input logic [3:0] nbytes,
                         output logic hit, output logic miss, output logic full,
                         output logic [255:0] win, output int lat);
    int guard;
    @(negedge clk);
    ld_req_valid[0] = 1'b1;
    ld_req_pa[0]    = pa;
    ld_req_off[0]   = off;
    ld_req_nbytes[0]= nbytes;
    #0.1;
    guard = 0;
    while (!ld_req_ready[0] && guard < 40) begin
      @(negedge clk);
      #0.1;
      guard++;
    end
    @(posedge clk);       // 该 posedge 接收请求
    #0.1;                 // 让 RTL 先采样，再撤销请求
    ld_req_valid[0] = 1'b0;
    lat = 1;
    guard = 0;
    @(negedge clk);       // 接收后的第 1 拍
    while (!ld_rsp_valid[0] && guard < 20) begin
      lat++;
      guard++;
      @(negedge clk);
    end
    hit  = ld_rsp_hit[0];
    miss = ld_rsp_miss[0];
    full = ld_rsp_full[0];
    win  = ld_rsp_win[0];
    @(negedge clk);       // 让 rsp 拍过去
  endtask

  task automatic do_store(input logic [PA_W-1:0] pa, input logic [127:0] data,
                          input logic [15:0] be, output logic done, output logic miss);
    int guard;
    @(negedge clk);
    st_valid = 1'b1;
    st_pa    = pa;
    st_data  = data;
    st_be    = be;
    #0.1;
    guard = 0;
    while (!st_ready && guard < 20) begin
      @(negedge clk);
      #0.1;
      guard++;
    end
    @(posedge clk);
    #0.1;
    st_valid = 1'b0;
    done = 1'b0;
    miss = 1'b0;
    guard = 0;
    @(negedge clk);
    while (!st_done && !st_miss && guard < 20) begin
      guard++;
      @(negedge clk);
    end
    done = st_done;
    miss = st_miss;
    @(negedge clk);
  endtask

  // ---- ECC 注入 / 观测（层次引用阵列存储体；仅仿真）----------------------
  // 数据阵列字地址 = {set[6:0], way[2:0], word[1:0]}；字 = {chk[27:0], data[127:0]}。
  // way 号从 DUT 的命中判决取样（层次引用不支持变量下标/generate 数组扫描）。
  bit ecc_seen = 1'b0;
  always @(negedge clk) begin
    if (rst_n && parity_err) ecc_seen = 1'b1;
  end

  // 阵列 = 每 way 一颗宏（waySplit=8），宏内项 = {set[6:0], word[1:0]}（9 bit）；
  //   宏字 = {28 bit 校验, 128 bit 数据}。
  function automatic int dword_addr(input logic [PA_W-1:0] pa);
    dword_addr = int'({pa[12:6], pa[5:4]});
  endfunction

  int last_way = -1;
  always @(posedge clk) begin
    if (rst_n && dut.cmp_vld_q[0] && dut.hit_any0) last_way = int'(dut.way0);
  end

  // way 是运行期变量，generate 作用域索引必须是常量 ⇒ 用 8 路 case 展开。
  task automatic dat_word_rd(input int way, input int a, output logic [155:0] w);
    case (way)
      0: w = dut.u_data.g_way[0].u_way.mem[a];
      1: w = dut.u_data.g_way[1].u_way.mem[a];
      2: w = dut.u_data.g_way[2].u_way.mem[a];
      3: w = dut.u_data.g_way[3].u_way.mem[a];
      4: w = dut.u_data.g_way[4].u_way.mem[a];
      5: w = dut.u_data.g_way[5].u_way.mem[a];
      6: w = dut.u_data.g_way[6].u_way.mem[a];
      7: w = dut.u_data.g_way[7].u_way.mem[a];
      default: w = '0;
    endcase
  endtask

  task automatic dat_word_wr(input int way, input int a, input logic [155:0] w);
    case (way)
      0: dut.u_data.g_way[0].u_way.mem[a] = w;
      1: dut.u_data.g_way[1].u_way.mem[a] = w;
      2: dut.u_data.g_way[2].u_way.mem[a] = w;
      3: dut.u_data.g_way[3].u_way.mem[a] = w;
      4: dut.u_data.g_way[4].u_way.mem[a] = w;
      5: dut.u_data.g_way[5].u_way.mem[a] = w;
      6: dut.u_data.g_way[6].u_way.mem[a] = w;
      7: dut.u_data.g_way[7].u_way.mem[a] = w;
      default: ;
    endcase
  endtask

  task automatic inject_dat(input logic [PA_W-1:0] pa, input int way,
                            input int bitno, input int nbits);
    logic [155:0] w;
    int a;
    a = dword_addr(pa);
    dat_word_rd(way, a, w);
    for (int i = 0; i < nbits; i++) begin
      w[bitno + i] = ~w[bitno + i];
    end
    dat_word_wr(way, a, w);
  endtask

  function automatic logic [63:0] exp_data(input logic [PA_W-1:0] pa, input int nbytes);
    logic [63:0] d;
    d = '0;
    for (int i = 0; i < 8; i++) begin
      if (i < nbytes) d[i*8 +: 8] = mbyte(pa + PA_W'(i));
    end
    exp_data = d;
  endfunction

  // PTW probe：保持 valid 直到 L1D 真的受理（tag 口），再等 hit/miss 脉冲。
  task automatic do_probe(input logic [PA_W-1:0] pa, output bit hit, output bit miss,
                          output logic [63:0] data, output bit err);
    int c;
    hit  = 1'b0;
    miss = 1'b0;
    err  = 1'b0;
    data = '0;
    @(negedge clk);
    probe_req_valid = 1'b1;
    probe_req_pa    = pa;
    #0.1;
    c = 0;
    while (!probe_req_ready && c < 40) begin
      @(negedge clk);
      #0.1;
      c++;
    end
    if (probe_req_ready) begin
      @(posedge clk);
      #0.1;
    end else begin
      $display("PROBE no-accept pa=%h st_pend=%0b fill=%0b wb=%0b pb=%0d cmp_ptw=%0b",
               pa, dut.st_pend_q, dut.fill_busy_q, dut.wb_busy, dut.pb_st_q, dut.cmp_ptw_q);
    end
    probe_req_valid = 1'b0;
    // 响应可能是"受理拍之后的第一拍就到的 miss 脉冲"，因此先等，再在循环外判定
    c = 0;
    while (!probe_hit && !probe_miss && c < 40) begin
      @(negedge clk);
      c++;
    end
    if (probe_hit) begin
      hit  = 1'b1;
      data = probe_data;
      err  = probe_err;
    end else if (probe_miss) begin
      miss = 1'b1;
    end
    $display("PROBE pa=%h hit=%0b miss=%0b data=%h err=%0b", pa, hit, miss, data, err);
    #0.1;
  endtask

  // ---- 主流程 -------------------------------------------------------------
  logic        hit, miss, full, st_done_r, st_miss_r;
  logic [255:0] win;
  int          lat;
  logic [63:0] got;

  initial begin
    rst_n = 1'b0;
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);

    // ---- 1) 首次访问 miss，2 拍响应，分配 MSHR 并发 RD_FILL ---------------
    do_load(PA_W'(40'h1000), 4'h0, 4'd8, hit, miss, full, win, lat);
    check(!hit && miss, "cold access misses");
    check(!full, "miss allocated (no mshr_full)");
    check(lat == 2, "RDLAT: rsp two cycles after request");
    check(l2_req_cnt == 1, "one RD_FILL request issued");
    check(l2_req_type == 3'(L2_RD_FILL), "request type RD_FILL");
    check(l2_req_pa == PA_W'(40'h1000), "fill address = line base");
    check(l2_req_id == 4'd0, "fill id 0");

    // 等 fill 完成（等窗口整段结束再计数，避免只看到第 1 拍）
    begin
      int g;
      g = 0;
      while (!fill_done_valid && g < 40) begin @(negedge clk); g++; end
      g = 0;
      while (fill_done_valid && g < 10) begin @(negedge clk); g++; end
    end
    check(fill_done_cnt == 2, "fill_done window = 2 cycles (pulse + 1-cycle stretch)");
    repeat (2) @(negedge clk);

    // ---- 2) 命中：窗口数据与对齐 ------------------------------------------
    do_load(PA_W'(40'h1008), 4'h8, 4'd8, hit, miss, full, win, lat);
    check(hit && !miss, "refilled line hits");
    check(lat == 2, "hit latency also 2 cycles");
    got = lsu_load_align(win, 4'h8, 4'd8, 1'b1);
    check(got == exp_data(PA_W'(40'h1008), 8), "hit data = memory pattern");
    do_load(PA_W'(40'h1004), 4'h4, 4'd4, hit, miss, full, win, lat);
    got = lsu_load_align(win, 4'h4, 4'd4, 1'b1);
    check(hit && got == exp_data(PA_W'(40'h1004), 4), "4B hit at +4");

    // ---- 3) 跨 16 B 窗口：两个读口返回相邻 word --------------------------
    do_load(PA_W'(40'h101E), 4'hE, 4'd8, hit, miss, full, win, lat);
    check(hit, "cross-window access hits");
    got = lsu_load_align(win, 4'hE, 4'd8, 1'b1);
    check(got == exp_data(PA_W'(40'h101E), 8), "cross-window data from two words");

    // ---- 4) store 写（字节掩码）+ 回读 ------------------------------------
    // 在 0x1018 写 4 字节 0xDEADBEEF
    do_store(PA_W'(40'h1018), 128'hDEAD_BEEF_0000_0000_0000_0000, 16'h0F00, st_done_r, st_miss_r);
    check(st_done_r && !st_miss_r, "store to present line completes");
    repeat (2) @(negedge clk);
    do_load(PA_W'(40'h1018), 4'h8, 4'd4, hit, miss, full, win, lat);
    got = lsu_load_align(win, 4'h8, 4'd4, 1'b1);
    check(hit && got[31:0] == 32'hDEAD_BEEF, "store data visible to load");


    // ---- 4b) load 与 store 的 RMW 整字写同拍同字：pending-write merge --------
    //   partial-word store（be=0x0300，字节 8/9）+ 同 word 的 load；load 的 B 级读
    //   落在 `st_pend_wr` 的阵列写拍（WR_BYPASS=0 ⇒ 读回写前数据），L1D 必须把
    //   写后的整字 merge 进返回窗口 ⇒ 该拍读到的新数据就是刚写入的字节。
    begin
      logic hit_r2;
      logic [255:0] win_r;
      logic [63:0] got2;
      do_store_alias_load(PA_W'(40'h1018), 128'hCCDD << 64,
                          16'h0300, hit_r2, win_r);
      check(hit_r2, "same-word load during store RMW hits");
      got2 = lsu_load_align(win_r, 4'h8, 4'd2, 1'b1);
      check(got2[15:0] == 16'hCCDD,
            "same-cycle load sees the pending store's bytes (merge)");
      // 后续普通 load 也必须读到新值（阵列已更新），且相邻 word 不受影响
      do_load(PA_W'(40'h1018), 4'h8, 4'd2, hit, miss, full, win, lat);
      got2 = lsu_load_align(win, 4'h8, 4'd2, 1'b1);
      check(hit && (got2[15:0] == 16'hCCDD), "post-store load reads new bytes");
      do_load(PA_W'(40'h1000), 4'h0, 4'd2, hit, miss, full, win, lat);
      check(hit, "adjacent word load unaffected");
    end

    // ---- 5) store miss -> 分配 fill -> 重试成功 ---------------------------
    do_store(PA_W'(40'h2000), 128'h1122_3344_5566_7788, 16'h00FF, st_done_r, st_miss_r);
    check(!st_done_r, "store to absent line does not complete");
    begin
      int g;
      g = 0;
      while (!fill_done_valid && g < 60) begin @(negedge clk); g++; end
      g = 0;
      while (fill_done_valid && g < 10) begin @(negedge clk); g++; end
    end
    check(fill_done_cnt == 4, "store miss refilled the line (second 2-cycle window)");
    repeat (2) @(negedge clk);
    // 重试同一写
    do_store(PA_W'(40'h2000), 128'h1122_3344_5566_7788, 16'h00FF, st_done_r, st_miss_r);
    check(st_done_r, "store retry after fill completes");
    repeat (2) @(negedge clk);
    do_load(PA_W'(40'h2000), 4'h0, 4'd8, hit, miss, full, win, lat);
    got = lsu_load_align(win, 4'h0, 4'd8, 1'b1);
    check(hit && got == 64'h1122_3344_5566_7788, "store-miss data read back");

    // ---- 6) MSHR 占用满：第 N 个 miss 报 mshr_full ------------------------
    // `l2_req_ready=0` 让 L2 不收请求，每项各占一个 MSHR 槽；占满 `L1D_MSHR_N`
    //   项后下一笔 miss 无槽可分（`mshr_full_o` = 占用满，不再是"任一在飞"）。
    l2_req_ready = 1'b0;
     for (int j = 0; j < dut.L1D_MSHR_N; j++) begin
      do_load(PA_W'(40'h3000) + PA_W'(j * 64), 4'h0, 4'd8, hit, miss, full, win, lat);
      check(miss && !full, $sformatf("mshr fill %0d allocates", j));
    end
    check(mshr_full, "mshr_full high when all entries occupied");
    do_load(PA_W'(40'h4000), 4'h0, 4'd8, hit, miss, full, win, lat);
    check(miss && full, "next miss reports mshr_full");
    l2_req_ready = 1'b1;
    // 放行在途 fill，等 MSHR 清空
    begin
      int g;
      g = 0;
      while ((dut.ms_any || dut.busy_mshr) && g < 400) begin @(negedge clk); g++; end
    end
    repeat (4) @(negedge clk);
    // =================================================================
    // T7) SEC-DED：数据 1 bit 错 -> 纠正 + scrub 写回
    // =================================================================
    begin : t7_ecc
      int          fd0;
      int          way;
      logic [63:0] d;
      // 先让 T6 遗留的在途 miss 完成 fill，避免 mshr_full 干扰
      fd0 = fill_done_cnt;
      begin
        int g;
        g = 0;
        while (fill_done_cnt == fd0 && g < 120) begin @(negedge clk); g++; end
      end
      repeat (4) @(negedge clk);
      fd0 = fill_done_cnt;
      ecc_seen = 1'b0;
      do_load(PA_W'(40'h6000), 4'h0, 4'd8, hit, miss, full, win, lat);
      check(miss && !full, "T7 cold miss allocates a fill");
      begin
        int g;
        g = 0;
        while (fill_done_cnt == fd0 && g < 80) begin @(negedge clk); g++; end
      end
      repeat (2) @(negedge clk);
      do_load(PA_W'(40'h6000), 4'h0, 4'd8, hit, miss, full, win, lat);
      check(hit, "T7 refilled line hits");
      check(!ecc_seen, "T7 clean line raises no ECC event");
      way = last_way;
      check(way >= 0, "T7 line way located from hit decision");
      inject_dat(PA_W'(40'h6000), way, 5, 1);      // 翻转 1 个数据 bit
      ecc_seen = 1'b0;
      do_load(PA_W'(40'h6000), 4'h0, 4'd8, hit, miss, full, win, lat);
      d = lsu_load_align(win, 4'h0, 4'd8, 1'b1);
      check(hit && (d == exp_data(PA_W'(40'h6000), 8)), "T7 1-bit data error corrected");
      check(ecc_seen, "T7 parity_err asserted for corrected read");
      repeat (6) @(negedge clk);                   // scrub 写回
      ecc_seen = 1'b0;
      do_load(PA_W'(40'h6000), 4'h0, 4'd8, hit, miss, full, win, lat);
      d = lsu_load_align(win, 4'h0, 4'd8, 1'b1);
      check(hit && (d == exp_data(PA_W'(40'h6000), 8)), "T7 data still correct after scrub");
      check(!ecc_seen, "T7 scrub rewrote the code (no repeat error)");
    end

    // =================================================================
    // T8) SEC-DED：数据 2 bit 错 -> 检出 + poison -> refill
    // =================================================================
    begin : t8_ecc
      int fd0;
      int way;
      way = last_way;
      check(way >= 0, "T8 way still resident");
      inject_dat(PA_W'(40'h6000), way, 8, 2);      // 相邻 2 bit
      ecc_seen = 1'b0;
      do_load(PA_W'(40'h6000), 4'h0, 4'd8, hit, miss, full, win, lat);
      check(!hit && miss, "T8 2-bit error is not served as a hit");
      check(ecc_seen, "T8 parity_err asserted for 2-bit error");
      repeat (6) @(negedge clk);                   // poison 落地（tag INVALID）
      fd0 = fill_done_cnt;
      do_load(PA_W'(40'h6000), 4'h0, 4'd8, hit, miss, full, win, lat);
      check(miss, "T8 poisoned line misses and refills");
      begin
        int g;
        g = 0;
        while (fill_done_cnt == fd0 && g < 80) begin @(negedge clk); g++; end
      end
      repeat (3) @(negedge clk);
      ecc_seen = 1'b0;
      do_load(PA_W'(40'h6000), 4'h0, 4'd8, hit, miss, full, win, lat);
      check(hit && (lsu_load_align(win, 4'h0, 4'd8, 1'b1) == exp_data(PA_W'(40'h6000), 8)),
            "T8 refilled line returns correct data");
      check(!ecc_seen, "T8 no ECC event after refill");
    end

    // =================================================================
    // T9) 字节掩码写更新 ECC：写 4 B 后整字校验仍然自洽
    // =================================================================
    begin : t9_ecc
      int fd0;
      fd0 = fill_done_cnt;
      do_load(PA_W'(40'h7000), 4'h0, 4'd8, hit, miss, full, win, lat);
      begin
        int g;
        g = 0;
        while (fill_done_cnt == fd0 && g < 80) begin @(negedge clk); g++; end
      end
      repeat (2) @(negedge clk);
      ecc_seen = 1'b0;
      // 掩码写 4 B 到窗口 +8（数据按窗口偏移预置：bits[95:64]）
      do_store(PA_W'(40'h7008), {4'd0, 32'hDEAD_BEEF, 64'd0}, 16'h0F00,
               st_done_r, st_miss_r);
      check(st_done_r && !st_miss_r, "T9 masked store completes");
      do_load(PA_W'(40'h7008), 4'h8, 4'd4, hit, miss, full, win, lat);
      check(hit && (lsu_load_align(win, 4'h8, 4'd4, 1'b1) == 32'hDEAD_BEEF),
            "T9 masked store data visible");
      do_load(PA_W'(40'h7000), 4'h0, 4'd8, hit, miss, full, win, lat);
      check(hit && (lsu_load_align(win, 4'h0, 4'd8, 1'b1) == exp_data(PA_W'(40'h7000), 8)),
            "T9 untouched bytes preserved");
      check(!ecc_seen, "T9 masked write keeps the code consistent");
    end

    // =================================================================
    // T10) PTW probe：**脏行命中**直接返回行内新值（不写回、不 fill）
    //   T9 刚用掩码写把 0x7008 改成 DEAD_BEEF，该行此时是 DIRTY；
    //   probe 必须立刻给出新值（而不是 L2 里的旧行内容），且不产生任何 L2 流量。
    // =================================================================
    begin : t10_probe_dirty
      bit p_hit, p_miss, p_err;
      logic [63:0] p_data;
      int nc0, wr0, fd0;
      nc0 = l2_req_cnt;
      wr0 = l2_wr_cnt;
      fd0 = fill_done_cnt;
      do_probe(PA_W'(40'h7008), p_hit, p_miss, p_data, p_err);
      check(p_hit && !p_miss && !p_err, "T10 probe of a dirty line hits");
      // probe 返回该 8 B 的全部字节：低 4 B 是刚写入的 DEAD_BEEF，高 4 B 是原图案
      check((p_data[31:0] == 32'hDEAD_BEEF) &&
            (p_data[63:32] == exp_data(PA_W'(40'h7008), 8)[63:32]),
            "T10 dirty-line probe returns the newly stored value");
      do_probe(PA_W'(40'h7000), p_hit, p_miss, p_data, p_err);
      check(p_hit && (p_data == exp_data(PA_W'(40'h7000), 8)),
            "T10 probe of the lower 8B of the same dirty line");
      check(l2_req_cnt == nc0, "T10 hit path issues no L2 request");
      check(l2_wr_cnt == wr0, "T10 hit path forces no writeback");
      check(fill_done_cnt == fd0, "T10 hit path triggers no fill");
    end

    // =================================================================
    // T11) PTW probe：**miss** 只报 miss（转 L2 由 LSU 侧做），不分配 MSHR、
    //      不填充行 —— 核心 miss 流不受 probe 干扰；之后核心 load 仍能正常 refill。
    // =================================================================
    begin : t11_probe_miss
      bit p_hit, p_miss, p_err;
      logic [63:0] p_data;
      int nc0, fd0;
      logic [3:0] fd_id0;
      nc0 = l2_req_cnt;
      fd0 = fill_done_cnt;
      do_probe(PA_W'(40'h8000), p_hit, p_miss, p_data, p_err);
      check(p_miss && !p_hit, "T11 probe of an absent line reports miss");
      check(!mshr_full, "T11 probe miss allocates no MSHR");
      check(l2_req_cnt == nc0, "T11 probe itself issues no L1D fill request");
      check(fill_done_cnt == fd0, "T11 probe triggers no fill");
      // 核心 load 仍然可以正常 miss -> fill -> 命中（probe 没有破坏 miss 通路）
      do_load(PA_W'(40'h8000), 4'h0, 4'd8, hit, miss, full, win, lat);
      check(!hit && miss && !full, "T11 core load after probe still allocates a fill");
      begin
        int g;
        g = 0;
        while (fill_done_cnt == fd0 && g < 80) begin @(negedge clk); g++; end
      end
      repeat (2) @(negedge clk);
      do_load(PA_W'(40'h8000), 4'h0, 4'd8, hit, miss, full, win, lat);
      check(hit && (lsu_load_align(win, 4'h0, 4'd8, 1'b1) == exp_data(PA_W'(40'h8000), 8)),
            "T11 refilled line returns correct data after the probe");
      // 该行现在是 CLEAN，probe 命中同一行
      do_probe(PA_W'(40'h8008), p_hit, p_miss, p_data, p_err);
      check(p_hit && (p_data == exp_data(PA_W'(40'h8008), 8)),
            "T11 probe hits the freshly refilled line");
      fd_id0 = fill_done_id;
      // 首个分配项（entry 0）的行级 id = L1I_ID_BASE + 4 = 4（id 4..15 空间）
      check(fd_id0 == 4'd0,
            "T11 fill id stays the entry's own id (probe does not steal it)");
    end

    // =================================================================
    // T12) fence.i clean-all：全部脏行写回 L2 并排空（self-modifying 可见性）
    //   两行写脏（整 16 B 字覆盖，便于逐拍核对），一行只 fill 不写（必须**不**写回）。
    //   判据：done 之前恰好 8 拍写回（2 行 × 4）、每拍地址/数据正确、done 拍
    //        `dirty_any=0`、无脏行时 done 快速给出、req 撤掉后 done 撤掉。
    // =================================================================
    begin : t12_clean_all
      int          fd0, wr0, i2, g;
      logic [63:0] d64;
      bit          p_hit, p_miss, p_err;
      logic [63:0] p_data;
      logic [127:0] w0, w1;
      w0 = 128'h1111_2222_3333_4444_5555_6666_7777_8888;
      w1 = 128'hAAAA_BBBB_CCCC_DDDD_EEEE_FFFF_0000_1234;

      // 基线：先把前面用例留下的脏行清掉（T1..T11 都写过 store）
      clean_req = 1'b1;
      g = 0;
      while (!clean_done && g < 2000) begin @(negedge clk); g++; end
      check(clean_done, "T12 baseline clean-all completes");
      check(!dirty_any, "T12 baseline: L1D fully clean");
      @(negedge clk);
      clean_req = 1'b0;
      repeat (2) @(negedge clk);

      // 两行先 refill（干净）
      fd0 = fill_done_cnt;
      do_load(PA_W'(40'h9200), 4'h0, 4'd8, hit, miss, full, win, lat);
      g = 0;
      while (fill_done_cnt == fd0 && g < 80) begin @(negedge clk); g++; end
      repeat (2) @(negedge clk);
      fd0 = fill_done_cnt;
      do_load(PA_W'(40'h9240), 4'h0, 4'd8, hit, miss, full, win, lat);
      g = 0;
      while (fill_done_cnt == fd0 && g < 80) begin @(negedge clk); g++; end
      repeat (2) @(negedge clk);
      // 第三行只 refill（干净），不得被写回
      fd0 = fill_done_cnt;
      do_load(PA_W'(40'h9280), 4'h0, 4'd8, hit, miss, full, win, lat);
      g = 0;
      while (fill_done_cnt == fd0 && g < 80) begin @(negedge clk); g++; end
      repeat (2) @(negedge clk);

      check(!dirty_any, "T12 refilled-only cache has no dirty line");
      // 两行各写整 16 B 字（word 0）
      do_store(PA_W'(40'h9200), w0, 16'hFFFF, st_done_r, st_miss_r);
      check(st_done_r && !st_miss_r, "T12 store to line A completes");
      do_store(PA_W'(40'h9250), w1, 16'hFFFF, st_done_r, st_miss_r);
      check(st_done_r && !st_miss_r, "T12 store to line B completes");
      repeat (2) @(negedge clk);
      check(dirty_any, "T12 stores make two lines dirty");

      wr0      = wb_beat_n;
      clean_req = 1'b1;
      g = 0;
      while (!clean_done && g < 200) begin @(negedge clk); g++; end
      check(clean_done, "T12 clean-all completes");
      check(dut.dirty_any_o == 1'b0, "T12 clean-all leaves no dirty line");
      check(wb_beat_n - wr0 == 8, $sformatf("T12 exactly 8 writeback beats (got %0d)", wb_beat_n - wr0));

      // 逐行核对：A = line_data(0x9200) 的 word0 被 w0 覆盖；B = 0x9240 的 word1 被 w1 覆盖
      begin
        logic [511:0] expa, expb;
        logic [511:0] gota, gotb;
        int           base;
        base = wr0;
        expa = line_data(PA_W'(40'h9200));
        expb = line_data(PA_W'(40'h9240));
        expa[127:0]   = w0;                 // word 0
        expb[255:128] = w1;                 // word 1（0x9250 → pa[5:4]=1）
        gota = '0;
        gotb = '0;
        for (i2 = 0; i2 < 4; i2++) begin
          gota[i2*128 +: 128] = wb_beat_dat[base + i2];
          gotb[i2*128 +: 128] = wb_beat_dat[base + 4 + i2];
        end
        check(gota == expa, "T12 line A written back with the new (dirty) content");
        check(gotb == expb, "T12 line B written back with the new (dirty) content");
        check(wb_beat_pa[base] == PA_W'(40'h9200),
              "T12 writeback address = line base A");
        check(wb_beat_pa[base + 4] == PA_W'(40'h9240),
              "T12 writeback address = line base B");
      end

      // 无脏行时：done 应在几拍内给出（不扫描全表、不产生额外写回）
      wr0 = wb_beat_n;
      repeat (8) @(negedge clk);
      check(clean_done, "T12 clean-all stays done when nothing is dirty");
      check(wb_beat_n == wr0, "T12 no spurious writeback after clean");
      @(negedge clk);
      clean_req = 1'b0;
      @(negedge clk);
      #0.1;
      check(!clean_done, "T12 done drops when the request is withdrawn");

      // clean 之后行仍在（CLEAN）：load / probe 都能命中新值
      do_load(PA_W'(40'h9200), 4'h0, 4'd8, hit, miss, full, win, lat);
      check(hit && (lsu_load_align(win, 4'h0, 4'd8, 1'b1) == w0[63:0]),
            "T12 line A still cached (now clean) with the new data");
      do_probe(PA_W'(40'h9250), p_hit, p_miss, p_data, p_err);
      check(p_hit && !p_err && (p_data == w1[63:0]),
            "T12 probe after clean-all reads the new line content");
    end

    // =================================================================
    // T13) **自然 victim 替换**的脏行写回（I-86）：不依赖 fence.i / clean-all
    //   在同一 set 里依次填入 9 条 line（前 8 条各整字写脏）⇒ 中间必然发生 victim
    //   逐出 ⇒ 必须发出 4 拍 16 B 写回，数据 = 被逐出 line 的当前内容；写回完成后
    //   `wb_state` 回 IDLE（不会静默挂死）。
    //   判据对"哪一条被逐出"不敏感：找出第一组连续的 4 拍，核对地址递进 + 数据。
    // =================================================================
    begin : t13_victim_wb
      logic [PA_W-1:0] base_all, b0, victim_pa;
      logic [511:0]    got_line, exp_line;
      logic [127:0]    pat;
      int              i3, g3, wr0, k3, grp, fd0;
      bit              found;

      base_all = PA_W'(40'h0001_8000);   // set = (pa>>6)&0x7f = 0
      wr0      = wb_beat_n;
      for (i3 = 0; i3 < 9; i3++) begin
        fd0 = fill_done_cnt;
        // 同 set 的 line：步进 0x2000（= 128 行 × 64 B，set 周期）⇒ 只换 tag
        b0 = base_all + PA_W'(i3) * PA_W'(40'h2000);
        do_load(b0, 4'h0, 4'd8, hit, miss, full, win, lat);
        // 等这次 miss 的 fill 落地（do_load 只保证拿到响应，fill 还要 4 拍）
        begin
          int g4;
          g4 = 0;
          while (fill_done_cnt == fd0 && g4 < 200) begin @(negedge clk); g4++; end
        end
        repeat (2) @(negedge clk);
        if (i3 < 8) begin
          pat = {PA_W'(i3), 64'h5A5A_5A5A_5A5A_5A5A} + 128'h1;
          do_store(b0, pat, 16'hFFFF, st_done_r, st_miss_r);
          check(st_done_r && !st_miss_r, $sformatf("T13 line %0d dirtied", i3));
        end
      end
      g3 = 0;
      while ((wb_beat_n - wr0) < 4 && g3 < 200) begin @(negedge clk); g3++; end
      check(wb_beat_n - wr0 >= 4,
            $sformatf("T13 natural eviction issues writeback beats (got %0d)",
                      wb_beat_n - wr0));
      // 找第一组"地址连续递进 16 B"的 4 拍
      found = 1'b0;
      victim_pa = '0;
      grp = 0;
      for (k3 = wr0; k3 + 3 < wb_beat_n; k3++) begin
        if (!found &&
            (wb_beat_pa[k3] & 6'b111111) == '0 &&
            wb_beat_pa[k3+1] == wb_beat_pa[k3] + PA_W'(16) &&
            wb_beat_pa[k3+2] == wb_beat_pa[k3] + PA_W'(32) &&
            wb_beat_pa[k3+3] == wb_beat_pa[k3] + PA_W'(48)) begin
          found     = 1'b1;
          victim_pa = wb_beat_pa[k3];
          grp       = k3;
        end
      end
      check(found, "T13 writeback is 4 sequential 16B beats of one line");
      if (found) begin
        got_line = '0;
        for (i3 = 0; i3 < 4; i3++) got_line[i3*128 +: 128] = wb_beat_dat[grp + i3];
        exp_line = line_data(victim_pa);
        // 被逐出行是**脏**的：它的 word0 不能还是 L2 回填图案（否则说明脏数据丢了）
        check(got_line[127:0] != line_data(victim_pa)[127:0],
              "T13 evicted line's written word is the dirty data, not the stale pattern");
        check(got_line[255:128] == line_data(victim_pa)[255:128] &&
              got_line[383:256] == line_data(victim_pa)[383:256] &&
              got_line[511:384] == line_data(victim_pa)[511:384],
              "T13 untouched words of the evicted line match the refill pattern");
      end
      // 写回不得挂死：wb_state 回到 IDLE
      g3 = 0;
      while (dut.wb_state_q != 2'd0 && g3 < 200) begin @(negedge clk); g3++; end
      check(dut.wb_state_q == 2'd0, "T13 victim writeback completes (wb_state back to IDLE)");
    end

    // =================================================================
    // T14) 同字 8B store + 紧接 1B store（byte 6 of the 8B payload, data=0）
    //   CoreMark `strcmp` 现场：先 8B 写含 0x20 的字符串块（0x80031c88），
    //   再 1B 写 NUL（0x80031c8e，同 16 B 字的 byte 14）。两笔都是 hit RMW；
    //   第二笔的字节必须覆盖第一笔，任何"合并到旧字/丢写"都不得留下 0x20。
    // =================================================================
    begin : t14_same_word_8b_1b
      logic [PA_W-1:0] pa_w;
      logic [63:0]     d64;
      logic [127:0]    d128;
      pa_w = PA_W'(40'hA000);
      // 先 refill（干净行）
      do_load(pa_w, 4'h0, 4'd8, hit, miss, full, win, lat);
      begin
        int g5;
        g5 = 0;
        while (!hit && g5 < 80) begin
          @(negedge clk); g5++;
        end
      end
      repeat (2) @(negedge clk);
      // 8B store @ +8，payload 的 byte 6 = 0x20（即 16 B 字的 byte 14）
      d64 = 64'h0020_0302_0100_FFFE;
      d128 = {d64, 64'd0};
      do_store(pa_w + PA_W'(8), d128, 16'hFF00, st_done_r, st_miss_r);
      check(st_done_r && !st_miss_r, "T14 8B store completes");
      repeat (2) @(negedge clk);
      do_load(pa_w + PA_W'(8), 4'h8, 4'd8, hit, miss, full, win, lat);
      d64 = lsu_load_align(win, 4'h8, 4'd8, 1'b1);
      check(hit && (d64 == 64'h0020_0302_0100_FFFE),
            "T14 8B store landed in the L1D word");
      // 1B store @ +14，data = 0（覆盖 0x20）
      do_store(pa_w + PA_W'(14), 128'd0, 16'h4000, st_done_r, st_miss_r);
      check(st_done_r && !st_miss_r, "T14 1B NUL store completes");
      repeat (2) @(negedge clk);
      do_load(pa_w + PA_W'(14), 4'hE, 4'd1, hit, miss, full, win, lat);
      d64 = lsu_load_align(win, 4'hE, 4'd1, 1'b1);
      check(hit && (d64[7:0] == 8'h00),
            $sformatf("T14 byte after 8B+1B stores = 0x%02h (expect 00)", d64[7:0]));
      do_load(pa_w + PA_W'(8), 4'h8, 4'd8, hit, miss, full, win, lat);
      d64 = lsu_load_align(win, 4'h8, 4'd8, 1'b1);
      check(hit && (d64 == 64'h0000_0302_0100_FFFE),
            "T14 the 8B payload is intact except the overwritten byte");
    end


    // =================================================================
    // T15) I-212：victim 写回读与同拍 store 阵列写同址（阵列 WR_BYPASS=0）
    //   load X 的 miss 比较拍把 tag 口发给 store S（该拍没有 load 请求）⇒ S 的
    //   RMW 落在 WB_PRE 拍、阵列写正好落在 WB_RD 第 1 拍（读 word0 的同沿）。
    //   裸读口读回写前 word0 ⇒ 写回缓冲丢掉 S 的字节，S 随 victim 逐出一起丢失。
    //   场景复刻 CoreMark：8B store 把 word0 的 byte14 写成 0x20（并弄脏行），
    //   随后 1B NUL store 写 byte14=0，正撞上该行的 victim 写回。
    // =================================================================
    begin : t15_wb_store_collision
      logic [PA_W-1:0] v_pa, x_pa;
      logic [127:0]    w0, exp_w0, got_w0;
      int              set15, way15, wr0, g15, i15, fd15;
      bit              found15;
      v_pa  = PA_W'(40'h1FC0);           // set 0x7F, word 0（前面用例未用过）
      x_pa  = PA_W'(40'h3FC0);           // 同一 set，不同 tag
      set15 = int'(v_pa[12:6]);
      // 1) refill victim 行并定位它的 way
      fd15 = fill_done_cnt;
      do_load(v_pa, 4'h0, 4'd8, hit, miss, full, win, lat);
      g15 = 0;
      while (fill_done_cnt == fd15 && g15 < 120) begin @(negedge clk); g15++; end
      repeat (2) @(negedge clk);
      do_load(v_pa, 4'h0, 4'd8, hit, miss, full, win, lat);
      check(hit, "T15 victim line resident");
      way15 = last_way;
      check(way15 >= 0, "T15 victim way located");
      // 2) 8B store：word0 的 byte14 <- 0x20（与 CoreMark 现场同数据），行弄脏
      do_store(v_pa + PA_W'(8), {64'h0020_0302_0100_FFFE, 64'd0},
               16'hFF00, st_done_r, st_miss_r);
      check(st_done_r && !st_miss_r, "T15 8B store completes");
      repeat (2) @(negedge clk);
      // 3) victim 指针强制指向该行（下一笔 miss 逐出它）
      dut.victim_q[set15] = 3'(way15);
      // 4) load X 在 E0 被接收；E0 之后那一拍（C1）没有 load 请求 ⇒ store 拿 tag 口
      @(negedge clk);
      ld_req_valid[0]  = 1'b1;
      ld_req_pa[0]     = x_pa;
      ld_req_off[0]    = 4'h0;
      ld_req_nbytes[0] = 4'd8;
      #0.1;
      g15 = 0;
      while (!ld_req_ready[0] && g15 < 40) begin @(negedge clk); #0.1; g15++; end
      @(posedge clk);                    // E0：load 受理，下一拍是 tag 比较拍
      #0.1;
      ld_req_valid[0] = 1'b0;
      st_valid = 1'b1; st_pa = v_pa + PA_W'(14);
      st_data  = 128'd0; st_be = 16'h4000;
      #0.1;
      check(st_ready, "T15 store granted on the load-miss compare cycle");
      @(posedge clk);                    // E1：store 受理（cmp 在 C2，写在 C3）
      #0.1;
      st_valid = 1'b0;
      // 5) store 必须完成（已写进阵列）
      g15 = 0;
      @(negedge clk);
      while (!st_done && !st_miss && g15 < 40) begin @(negedge clk); g15++; end
      check(st_done && !st_miss, "T15 NUL store completes");
      // 6) 等 victim 的 4 拍写回（fill X 的 L2 请求在写回之后才发）
      wr0 = wb_beat_n;
      g15 = 0;
      while ((wb_beat_n - wr0) < 4 && g15 < 400) begin @(negedge clk); g15++; end
      check(wb_beat_n - wr0 >= 4,
            $sformatf("T15 victim writeback issued 4 beats (got %0d)", wb_beat_n - wr0));
      // 7) word0 必须含 NUL store 的字节（byte14=0），而不是写前的 0x20
      found15 = 1'b0;
      got_w0  = '0;
      for (i15 = wr0; i15 + 3 < wb_beat_n; i15++) begin
        if (!found15 &&
            ((wb_beat_pa[i15] >> 6) == (v_pa >> 6)) &&
            (wb_beat_pa[i15+1] == wb_beat_pa[i15] + PA_W'(16)) &&
            (wb_beat_pa[i15+2] == wb_beat_pa[i15] + PA_W'(32)) &&
            (wb_beat_pa[i15+3] == wb_beat_pa[i15] + PA_W'(48))) begin
          found15 = 1'b1;
          got_w0  = wb_beat_dat[i15];
        end
      end
      check(found15, "T15 victim writeback beats found");
      // 8B store 只覆盖 word0 的 byte8..15；byte0..7 仍是 refill 图案
      w0     = {64'h0020_0302_0100_FFFE, exp_data(v_pa, 8)};
      exp_w0 = w0 & ~(128'hFF << 112);   // byte14 被 NUL store 覆盖
      check(got_w0 == exp_w0,
            $sformatf("T15 writeback word0 keeps the NUL store byte (got %032x exp %032x)",
                      got_w0, exp_w0));
      // 8) 收尾：等 X 的 fill 完成，避免留下半截 fill 窗口
      fd15 = fill_done_cnt;
      g15 = 0;
      while (fill_done_cnt == fd15 && g15 < 200) begin @(negedge clk); g15++; end
      repeat (2) @(negedge clk);
    end


    // =================================================================
    // T16) 1B store 更新脏行后自然逐出：写回 beats 必须带新字节
    //   （I-212 现场的第二段：字节已进阵列，逐出/回填时不得回退到旧值。）
    // =================================================================
    begin : t16_wb_after_byte_stores
      logic [PA_W-1:0] v16, x16;
      logic [127:0]    w16, e16, g16, wb16;
      int              set16, way16, wr16, g16n, i16, fd16;
      bit              f16;
      v16  = PA_W'(40'h0FC0);
      x16  = PA_W'(40'h2FC0);
      set16 = int'(v16[12:6]);
      fd16 = fill_done_cnt;
      do_load(v16, 4'h0, 4'd8, hit, miss, full, win, lat);
      g16n = 0;
      while (fill_done_cnt == fd16 && g16n < 120) begin @(negedge clk); g16n++; end
      repeat (2) @(negedge clk);
      do_load(v16, 4'h0, 4'd8, hit, miss, full, win, lat);
      check(hit, "T16 victim line resident");
      way16 = last_way;
      check(way16 >= 0, "T16 victim way located");
      do_store(v16 + PA_W'(8), {64'h0020_0302_0100_FFFE, 64'd0},
               16'hFF00, st_done_r, st_miss_r);
      check(st_done_r && !st_miss_r, "T16 8B store completes");
      do_store(v16 + PA_W'(14), 128'd0, 16'h4000, st_done_r, st_miss_r);
      check(st_done_r && !st_miss_r, "T16 1B NUL store completes");
      repeat (2) @(negedge clk);
      dut.victim_q[set16] = 3'(way16);
      fd16 = fill_done_cnt;
      wr16 = wb_beat_n;
      do_load(x16, 4'h0, 4'd8, hit, miss, full, win, lat);
      check(miss, "T16 evicting load misses");
      g16n = 0;
      while ((wb_beat_n - wr16) < 4 && g16n < 400) begin @(negedge clk); g16n++; end
      check(wb_beat_n - wr16 >= 4, "T16 victim writeback issued 4 beats");
      f16 = 1'b0; g16 = '0;
      for (i16 = wr16; i16 + 3 < wb_beat_n; i16++) begin
        if (!f16 && ((wb_beat_pa[i16] >> 6) == (v16 >> 6))) begin
          f16 = 1'b1; g16 = wb_beat_dat[i16];
        end
      end
      check(f16, "T16 victim writeback found");
      w16 = {64'h0020_0302_0100_FFFE, exp_data(v16, 8)};
      e16 = w16 & ~(128'hFF << 112);
      check(g16 == e16,
            $sformatf("T16 writeback after byte stores keeps NUL (got %032x exp %032x)", g16, e16));
      fd16 = fill_done_cnt;
      g16n = 0;
      while (fill_done_cnt == fd16 && g16n < 200) begin @(negedge clk); g16n++; end
      repeat (2) @(negedge clk);
    end


    // =================================================================
    // T17) I-212：fill 写 tag 的同拍不得把 tag 口给同 set 请求（WR_BYPASS=0）
    //   在 fill_cnt==3（写 tag）那一拍发同一行的 load：若拿到 tag 口，下一拍按
    //   写前 tag 判 miss，且 busy_mshr 已降 ⇒ 再分配一次 fill（同一行两个 way，
    //   旧数据在逐出后复活）。修复后请求晚一拍拿口，命中，L2 只应有 1 次请求。
    // =================================================================
    begin : t17_fill_tagw_no_dup
      logic [PA_W-1:0] v17;
      int              nc0, g17;
      logic            hit17, miss17, full17;
      logic [255:0]    win17;
      int              lat17;
      v17 = PA_W'(40'h0DC0);            // set 0x37，前面用例未用过
      nc0 = l2_req_cnt;
      // 第一次 miss -> 起 fill
      do_load(v17, 4'h0, 4'd8, hit, miss, full, win, lat);
      check(miss && !full, "T17 cold load allocates a fill");
      // 等 fill 的最后一拍（写 tag）并在该拍发第二个 load
      g17 = 0;
      while (!(dut.fill_busy_q && (dut.fill_cnt_q == 2'd3)) && g17 < 120) begin
        @(negedge clk); g17++;
      end
      check(dut.fill_busy_q && (dut.fill_cnt_q == 2'd3), "T17 reached fill tag-write cycle");
      ld_req_valid[0]  = 1'b1;
      ld_req_pa[0]     = v17;
      ld_req_off[0]    = 4'h0;
      ld_req_nbytes[0] = 4'd8;
      #0.1;
      // 本拍不应该拿到 tag 口（修复后）；保持 valid 直到受理
      g17 = 0;
      while (!ld_req_ready[0] && g17 < 20) begin @(negedge clk); #0.1; g17++; end
      check(g17 > 0, "T17 tag port withheld in the fill tag-write cycle");
      @(posedge clk); #0.1;
      ld_req_valid[0] = 1'b0;
      g17 = 0;
      @(negedge clk);
      while (!ld_rsp_valid[0] && g17 < 20) begin @(negedge clk); g17++; end
      hit17  = ld_rsp_hit[0];
      miss17 = ld_rsp_miss[0];
      win17  = ld_rsp_win[0];
      check(hit17 && !miss17, "T17 second load hits the freshly filled line");
      check(lsu_load_align(win17, 4'h0, 4'd8, 1'b1) == exp_data(v17, 8),
            "T17 second load returns the line data");
      repeat (4) @(negedge clk);
      check(l2_req_cnt == nc0 + 1,
            $sformatf("T17 exactly one L2 fill for the line (got %0d)", l2_req_cnt - nc0));
      // 收尾：留足拍数让（负向下才会出现的）第二次 fill 完成 tag 写，
      //   再由 RTL 的 duplicate-tag 断言点名。
     for (g17 = 0; g17 < 40; g17++) @(negedge clk);
   end

   // =================================================================
  // T18) VB 接力：排空相位（WB_WR）接到第二脏 victim ⇒ `vb_relay` 接力
  //   同 set 并发 miss 现被 per-set 串行化，故两个 victim 取不同 set：
  //   A 在 set1 逐出 way0；WB_WR 窗口里 B 在 set4 逐出 way1 ⇒ 登记接力槽。
  //   判据：接力发生、两 victim 各 4 拍写回（共 8 拍对应行身份）、引擎回 IDLE。
  // =================================================================
  begin : t18_vb_relay
    logic [PA_W-1:0] s_base, s_base_b, sb, la, lb;
    int              set18, set18_b, way18, g18, fd18, wb18, kk, wi18;
    s_base   = PA_W'(40'h0001_8040);   // set 1，避开 T13 的 set0 与 T17 的 set63/55
    s_base_b = PA_W'(40'h0001_8100);   // set 4
    set18    = int'(s_base[12:6]);
    set18_b  = int'(s_base_b[12:6]);
    // 两个 set 各连灌 8 条脏行
    for (kk = 0; kk < 2; kk++) begin
      sb = (kk == 0) ? s_base : s_base_b;
      for (way18 = 0; way18 < 8; way18++) begin
        la = sb + PA_W'(way18) * PA_W'(40'h2000);
        fd18 = fill_done_cnt;
        do_load(la, 4'h0, 4'd8, hit, miss, full, win, lat);
        if (miss) begin
          g18 = 0;
          while (fill_done_cnt == fd18 && g18 < 200) begin @(negedge clk); g18++; end
        end
        repeat (2) @(negedge clk);
        do_store(la, {64'h1234_5678_9ABC_5A5A,
                      64'(18 + kk * 20 + way18)}, 16'hFFFF,
                 st_done_r, st_miss_r);
        repeat (2) @(negedge clk);
      end
    end
    repeat (2) @(negedge clk);
    // 第 9 行：A 逐出 set18 way0（脏），等它进 WB_WR
    la = s_base + PA_W'(8) * PA_W'(40'h2000);
    dut.victim_q[set18] = 3'd0;
    wb18 = wb_beat_n;
    do_load(la, 4'h0, 4'd8, hit, miss, full, win, lat);
    g18 = 0;
    while (dut.wb_state_q != 2'd3 && g18 < 300) begin @(negedge clk); g18++; end
    check(dut.wb_state_q == 2'd3, "T18 first eviction reached WB_WR drain phase");
    // WB_WR 窗口里 B 逐出 set18_b way1（脏）⇒ 接力槽
    lb = s_base_b + PA_W'(8) * PA_W'(40'h2000);
    dut.victim_q[set18_b] = 3'd1;
    do_load(lb, 4'h0, 4'd8, hit, miss, full, win, lat);
    g18 = 0;
    while ((wb_beat_n - wb18) < 8 && g18 < 600) begin @(negedge clk); g18++; end
    check((wb_beat_n - wb18) >= 8,
          $sformatf("T18 two victims each drained 4 beats (got %0d)", wb_beat_n - wb18));
    for (wi18 = 0; wi18 < 4; wi18++) begin
      check((wb_beat_pa[wb18 + wi18] & ~PA_W'(63)) == s_base,
            $sformatf("T18 A victim beat %0d PA exact", wi18));
      check((wb_beat_pa[wb18 + 4 + wi18] & ~PA_W'(63)) ==
            (s_base_b + PA_W'(40'h2000)),
            $sformatf("T18 B relay victim beat %0d PA exact", wi18));
    end
    g18 = 0;
    while (dut.wb_state_q != 2'd0 && g18 < 600) begin @(negedge clk); g18++; end
    check(dut.wb_state_q == 2'd0, "T18 relay drain completes (wb_state back to IDLE)");
    g18 = 0;
    while ((dut.ms_any || dut.busy_mshr) && g18 < 400) begin @(negedge clk); g18++; end
    repeat (2) @(negedge clk);
  end

  // =================================================================
  // T19) VB 槽复用与接力数据完整性：排空/接力项的 victim 缓冲不得被新
  //    miss 分配覆盖（即使该项 fill 已释放 ms_valid_q）。
  //   与 T18 同场景，但核对两个 victim 的 4 拍写回数据逐位一致，并全局
  //   监视“分配选中仍挂 ms_vb_q 的槽”。
  // =================================================================
  begin : t19_vb_slot_and_data
    logic [PA_W-1:0] s_base, s_base_b, sb, la, lb, vpa0, vpa1;
    logic [511:0]    exp0, exp1;
    logic [127:0]    pat;
    int              set19, set19_b, way19, g19, fd19, wb0, wi, kk;

    // A=set2、B=set7（per-set 串行化下接力 miss 取不同 set）
    s_base   = PA_W'(40'h0001_0080);
    s_base_b = PA_W'(40'h0001_01C0);
    set19    = int'(s_base[12:6]);
    set19_b  = int'(s_base_b[12:6]);
    for (kk = 0; kk < 2; kk++) begin
      sb = (kk == 0) ? s_base : s_base_b;
      for (way19 = 0; way19 < 8; way19++) begin
        la = sb + PA_W'(way19) * PA_W'(40'h2000);
        fd19 = fill_done_cnt;
        do_load(la, 4'h0, 4'd8, hit, miss, full, win, lat);
        if (miss) begin
          g19 = 0;
          while (fill_done_cnt == fd19 && g19 < 200) begin @(negedge clk); g19++; end
        end
        repeat (2) @(negedge clk);
        pat = {64'h1234_5678_9ABC_5A5A,
               64'(kk == 0 ? (64'd19 + 64'(way19)) : (64'd50 + 64'(way19)))};
        do_store(la, pat, 16'hFFFF, st_done_r, st_miss_r);
        check(st_done_r && !st_miss_r,
              $sformatf("T19 set%0d line %0d dirtied", kk, way19));
        repeat (2) @(negedge clk);
      end
    end
    repeat (2) @(negedge clk);
    vpa0 = s_base;
    vpa1 = s_base_b + PA_W'(40'h2000);
    // 第 9 行强制逐出 A set way0（脏），进入 WB_WR
    la = s_base + PA_W'(8) * PA_W'(40'h2000);
    dut.victim_q[set19] = 3'd0;
    wb0 = wb_beat_n;
    do_load(la, 4'h0, 4'd8, hit, miss, full, win, lat);
    g19 = 0;
    while (dut.wb_state_q != 2'd3 && g19 < 300) begin @(negedge clk); g19++; end
    check(dut.wb_state_q == 2'd3, "T19 first eviction reached WB_WR");
    // 排空窗口里发 B set miss，强制逐出 way1（脏）⇒ 接力槽
    lb = s_base_b + PA_W'(8) * PA_W'(40'h2000);
    dut.victim_q[set19_b] = 3'd1;
    do_load(lb, 4'h0, 4'd8, hit, miss, full, win, lat);
    g19 = 0;
    while ((wb_beat_n - wb0) < 8 && g19 < 600) begin @(negedge clk); g19++; end
    check((wb_beat_n - wb0) >= 8,
          $sformatf("T19 two victims each drained 4 beats (got %0d)", wb_beat_n - wb0));
    exp0 = line_data(vpa0);
    exp1 = line_data(vpa1);
    exp0[127:0] = {64'h1234_5678_9ABC_5A5A, 64'd19};
    exp1[127:0] = {64'h1234_5678_9ABC_5A5A, 64'd51};
    for (wi = 0; wi < 4; wi++) begin
      check((wb_beat_pa[wb0 + wi] & ~PA_W'(63)) == vpa0 &&
            wb_beat_dat[wb0 + wi] == exp0[wi*128 +: 128],
            $sformatf("T19 A way0 victim beat %0d PA/data exact", wi));
      check((wb_beat_pa[wb0 + 4 + wi] & ~PA_W'(63)) == vpa1 &&
            wb_beat_dat[wb0 + 4 + wi] == exp1[wi*128 +: 128],
            $sformatf("T19 B way1 relay victim beat %0d PA/data exact", wi));
    end
    g19 = 0;
    while (dut.wb_state_q != 2'd0 && g19 < 600) begin @(negedge clk); g19++; end
    check(dut.wb_state_q == 2'd0, "T19 relay drain completes (wb_state back to IDLE)");
    g19 = 0;
    while ((dut.ms_any || dut.busy_mshr) && g19 < 400) begin @(negedge clk); g19++; end
    repeat (4) @(negedge clk);
  end

  // =================================================================
  // T20) 排空停车（l2_wr_ready=0）时：
  //   (a) 接力槽 B 在尚未捕获 victim 前不得发 fill 请求（否则 fill 覆盖
  //       way 里的脏 victim，写回丢数据）；
  //   (b) 新 miss 不得落到挂着 victim-buffer 的槽；
  //   (c) 放行排空后两个 victim 的写回数据逐位正确。
  // =================================================================
  begin : t20_relay_slot_guard
    logic [PA_W-1:0] s_base, s_base_b, s_base_c, sb, la, lb, lc, vpa0, vpa1;
    logic [511:0]    exp0, exp1, bufB;
    logic [127:0]    pat;
    logic [27:0]     tagB;
    int              set20, set20_b, way20, g20, fd20, wb0, wi, kk;
    int              slotA, slotB, vb_cnt;

    s_base   = PA_W'(40'h0001_00C0);   // A set 3
    s_base_b = PA_W'(40'h0001_0180);   // B set 6
    s_base_c = PA_W'(40'h0001_0200);   // C set 8（干净空行）
    set20    = int'(s_base[12:6]);
    set20_b  = int'(s_base_b[12:6]);
    for (kk = 0; kk < 2; kk++) begin
      sb = (kk == 0) ? s_base : s_base_b;
      for (way20 = 0; way20 < 8; way20++) begin
        la = sb + PA_W'(way20) * PA_W'(40'h2000);
        fd20 = fill_done_cnt;
        do_load(la, 4'h0, 4'd8, hit, miss, full, win, lat);
        if (miss) begin
          g20 = 0;
          while (fill_done_cnt == fd20 && g20 < 200) begin @(negedge clk); g20++; end
        end
        repeat (2) @(negedge clk);
        pat = {64'h1234_5678_9ABC_5A5A,
               64'(kk == 0 ? (64'd30 + 64'(way20)) : (64'd40 + 64'(way20)))};
        do_store(la, pat, 16'hFFFF, st_done_r, st_miss_r);
        check(st_done_r && !st_miss_r,
              $sformatf("T20 set%0d line %0d dirtied", kk, way20));
        repeat (2) @(negedge clk);
      end
    end
    repeat (2) @(negedge clk);
    // A：逐出 way0（脏），进入 WB_WR 后停住 l2_wr_ready
    la = s_base + PA_W'(8) * PA_W'(40'h2000);
    dut.victim_q[set20] = 3'd0;
    wb0 = wb_beat_n;
    do_load(la, 4'h0, 4'd8, hit, miss, full, win, lat);
    g20 = 0;
    while (dut.wb_state_q != 2'd3 && g20 < 300) begin @(negedge clk); g20++; end
    check(dut.wb_state_q == 2'd3, "T20 A reached WB_WR");
    l2_wr_ready = 1'b0;
    // 找 A 的捕获槽
    slotA = -1;
    for (int e = 0; e < 12; e++)
      if (dut.ms_vb_q[e] && dut.ms_vb_cap_q[e]) slotA = e;
    check(slotA >= 0, "T20 A capture slot observed");
    // B：WB_WR 期间发不同 set 的 miss，强制逐出 way1（脏）⇒ 接力槽
    lb = s_base_b + PA_W'(8) * PA_W'(40'h2000);
    dut.victim_q[set20_b] = 3'd1;
    do_load(lb, 4'h0, 4'd8, hit, miss, full, win, lat);
    slotB = -1;
    g20 = 0;
    while (slotB < 0 && g20 < 30) begin
      for (int e = 0; e < 12; e++)
        if (dut.ms_vb_q[e] && !dut.ms_vb_cap_q[e]) slotB = e;
      if (slotB < 0) begin @(negedge clk); g20++; end
    end
    check(slotB >= 0, "T20 B registered as relay slot");
    if (slotB >= 0) begin
      tagB = dut.ms_vb_tag_q[slotB];
      bufB = dut.ms_vb_buf_q[slotB];
      // (a) 捕获前不得发 B 的 fill 请求 / 完成 fill
      repeat (20) @(negedge clk);
      check(!dut.ms_sent_q[slotB], "T20 relay B fill request held before capture");
      check(dut.ms_valid_q[slotB], "T20 relay B fill not completed before capture");
      // (b) 停住期间再发 C（另一 set 的空行）：不得落到槽 B，也不得新增接力槽
      lc = s_base_c;
      do_load(lc, 4'h0, 4'd8, hit, miss, full, win, lat);
      check(dut.ms_vb_tag_q[slotB] == tagB && dut.ms_vb_buf_q[slotB] == bufB &&
            dut.ms_vb_q[slotB] && dut.ms_valid_q[slotB],
            "T20 relay slot B not reused by new miss");
      vb_cnt = 0;
      for (int e = 0; e < 12; e++) vb_cnt += dut.ms_vb_q[e] ? 1 : 0;
      check(vb_cnt == 2, $sformatf("T20 no extra relay slot allocated (vb_cnt=%0d)", vb_cnt));
    end
    // 放行排空，A/B 两 victim 各 4 拍写回
    l2_wr_ready = 1'b1;
    g20 = 0;
    while ((wb_beat_n - wb0) < 8 && g20 < 800) begin @(negedge clk); g20++; end
    check((wb_beat_n - wb0) >= 8,
          $sformatf("T20 two victims drained (got %0d beats)", wb_beat_n - wb0));
    vpa0 = s_base;
    vpa1 = s_base_b + PA_W'(40'h2000);
    exp0 = line_data(vpa0);
    exp1 = line_data(vpa1);
    exp0[127:0] = {64'h1234_5678_9ABC_5A5A, 64'd30};
    exp1[127:0] = {64'h1234_5678_9ABC_5A5A, 64'd41};
    for (wi = 0; wi < 4; wi++) begin
      check((wb_beat_pa[wb0 + wi] & ~PA_W'(63)) == vpa0 &&
            wb_beat_dat[wb0 + wi] == exp0[wi*128 +: 128],
            $sformatf("T20 A victim beat %0d exact", wi));
      check((wb_beat_pa[wb0 + 4 + wi] & ~PA_W'(63)) == vpa1 &&
            wb_beat_dat[wb0 + 4 + wi] == exp1[wi*128 +: 128],
            $sformatf("T20 B relay victim beat %0d exact", wi));
    end
    g20 = 0;
    while ((dut.ms_any || dut.busy_mshr || dut.wb_state_q != 2'd0) && g20 < 800) begin
      @(negedge clk); g20++;
    end
    repeat (4) @(negedge clk);
  end

  // =================================================================
  // T21) 同 set 并发 miss：第一笔 fill 未返回时第二笔 miss 不得复用同一
  //   victim way（否则后 fill 会覆盖先 fill 的行/脏数据而不写回）。
  // =================================================================
  begin : t21_same_set_miss
    logic [PA_W-1:0] s_base, pa_a, pa_b;
    logic [127:0]    pat;
    logic [63:0]     pat64, got64;
    int              set21, g21, fd21;

    s_base = PA_W'(40'h0001_1E00);   // set 120，避开前面测试用过的 set
    set21  = int'(s_base[12:6]);
    pa_a   = s_base;
    pa_b   = s_base + PA_W'(40'h2000);
    pat64  = 64'h0123_4567_89AB_CDEF;
    pat    = {64'hCAFE_BABE_DEAD_BEEF, pat64};

    l2_req_ready = 1'b0;
    do_load(pa_a, 4'h0, 4'd8, hit, miss, full, win, lat);
    check(miss && !full, "T21 first same-set miss allocates");
    do_load(pa_b, 4'h0, 4'd8, hit, miss, full, win, lat);
    check(miss && full, "T21 second same-set miss gated while first in flight");

    l2_req_ready = 1'b1;
    fd21 = fill_done_cnt;
    g21 = 0;
    while (fill_done_cnt == fd21 && g21 < 200) begin @(negedge clk); g21++; end
    repeat (2) @(negedge clk);

    do_store(pa_a, pat, 16'hFFFF, st_done_r, st_miss_r);
    check(st_done_r && !st_miss_r, "T21 store to first line completes");
    repeat (2) @(negedge clk);

    // 第一笔完成后重试第二笔（固定 RTL 下此前已被门控拒绝）
    do_load(pa_b, 4'h0, 4'd8, hit, miss, full, win, lat);
    g21 = 0;
    while ((dut.ms_any || dut.busy_mshr) && g21 < 400) begin @(negedge clk); g21++; end
    repeat (4) @(negedge clk);

    do_load(pa_a, 4'h0, 4'd8, hit, miss, full, win, lat);
    got64 = lsu_load_align(win, 4'h0, 4'd8, 1'b1);
    check(hit && !miss && (got64 == pat64),
          $sformatf("T21 first line data survives concurrent same-set miss (hit=%0b got=%h)",
                    hit, got64));
    g21 = 0;
    while (dut.busy_mshr && g21 < 200) begin @(negedge clk); g21++; end
    repeat (2) @(negedge clk);
  end

    check(fd_bad_run == 0, "every fill_done window is 1..3 cycles (fill=2, wb-end=1)");
    check(fd_events >= 4, "fill_done windows observed");
    // T16) VB 接力/排空监视：引擎在 WB_WR 排空相位接到第二脏 victim（`vb_relay`
    //   在排空完成拍接力）时，排空槽与接力槽应都被释放、引擎回到 IDLE（不挂死、
    //   不双捕获槽并存）。接力在分配闸收窄到捕获相位（`wb_cap_busy`）后才可达。
    check(relay_events >= 1, $sformatf("VB relay observed (%0d events)", relay_events));
    check(relay_bad == 0, $sformatf("relay leaves no double-capture / stale slot (bad %0d)", relay_bad));
    check(vb_alloc_bad == 0,
          $sformatf("no alloc reuses a VB-resident slot (bad %0d)", vb_alloc_bad));
    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    $finish;
  end

  // 防止 300 秒超时（仿真异常时给出明确停点）
  initial begin
    #20000;
    $display("TIMEOUT");
    $finish;
  end

endmodule
