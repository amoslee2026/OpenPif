// tb_ciu.sv — CIU 一致性单元 + 3 × 真实 L1D + 共享 L2 模型（COH_EN=1）
//
// 覆盖
//   ---- 第一波（目录 / snoop / 写许可）----
//   T1 双核写→读：A 写（独占/脏）→ B 冷读，B 必须看到 A 的脏数据（A 被 snoop 写回）。
//   T2 共享读→升级写→失效：A/B 共享读 → A 写（OWN 授予，snoop 失效 B）→ B 再读必须
//      **miss** 并读到新值（证明 B 的副本真的被失效，而不是旧值命中）。
//   T3 第三核 snoop：A/B 共享 → C 写独占（同时失效 A/B）→ A、B 再读都 miss 且见新值。
//   T4 外部 AC 探针：A 持有脏行，互连发 CleanInvalid → CR 无 data/pass_dirty，脏数据
//      经 A 的写回通道落到 L2（直接检查 L2 模型内容）。
//   T5 AC DVM 报文不支持：AC DVM → CRRESP.error=1（外部 DVM 解码属 Phase-3）。
//   T6 驱逐写回可见性：A 的脏行被同 set 的第 9 行挤掉（写回 L2）→ B 读见新值
//      （同时验证"目录不反标写回"的多记安全）。
//   ---- 第二波（MSI 写无效 / DVM）----
//   T8 双核交替写同一行：每次升级都 snoop 旧 owner 的脏行（CLEAN_INVAL → L2）。
//   T9 写→读转发抑制：读者必须从 L2 取数（`l2_rd_cnt` 增加）、CR data/pass_dirty=0、
//      CD 恒空；探针 op/message 断言为 CLEAN_INVAL/CLEAN_UNIQUE。
//   T10 脏行升级：脏 owner 被 CLEAN_UNIQUE 替换，旧副本失效。
//   T11 AC MakeUnique：共享行被外部升独占，两个共享者都失效。
//   T12/T13/T14 sfence.vma（ALL / ASID / VA）：CIU 广播 → L1D 整表 clean+invalidate
//      （重读必须 miss 且数据不变），ASID/VA 载荷原样广播。
//   T15 DVM 与在飞 fill 并发：DVM 在该核 miss 在飞时完成（不死锁），fill 数据正确。
//   T16 DVM 与并发整表 CMO：CMO 不被静默跳过（真的扫表 >100 拍）。
//   T7 40 轮伪随机：多核交错读写 + 同 set 驱逐压力。
//
// 判据：PASS/FAIL 计数 + `RESULT` 行（run.sh 用 `PASS n, FAIL m` 提取）。
`timescale 1ns/1ps

module tb_ciu;
  import openpif_params_pkg::*;
  import openpif_lsu_pkg::*;
  import openpif_bus_pkg::*;
  import openpif_ciu_pkg::*;

  localparam int N        = 3;
  localparam int L2_LINES = 2048;   // 128 KiB；index = PA[16:6]

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;

  int pass_cnt = 0;
  int fail_cnt = 0;

  task automatic check(input bit cond, input string msg);
    if (cond) pass_cnt++;
    else begin fail_cnt++; $display("FAIL: %s", msg); end
  endtask

  // ---- 每核 L1D 端口 -------------------------------------------------------
  logic [N-1:0]             ld_req_valid;
  logic [N-1:0][1:0]        ld_req_ready;
  logic [N-1:0][PA_W-1:0]   ld_req_pa;
  logic [N-1:0][3:0]        ld_req_off;
  logic [N-1:0][3:0]        ld_req_nbytes;
  logic [N-1:0][1:0]        ld_rsp_valid;
  logic [N-1:0][1:0]        ld_rsp_hit;
  logic [N-1:0][1:0]        ld_rsp_miss;
  logic [N-1:0][1:0]        ld_rsp_full;
  logic [N-1:0][1:0][3:0]  ld_rsp_off;
  logic [N-1:0][1:0][3:0]  ld_rsp_nbytes;
  logic [N-1:0][1:0][255:0] ld_rsp_win;

  logic [N-1:0]             st_valid;
  logic [N-1:0]             st_ready;
  logic [N-1:0][PA_W-1:0]   st_pa;
  logic [N-1:0][127:0]      st_data;
  logic [N-1:0][15:0]       st_be;
  logic [N-1:0]             st_done;
  logic [N-1:0]             st_miss;

  logic [N-1:0]             fill_done_v;
  logic [N-1:0][3:0]        fill_done_id;
  logic [N-1:0]             l1d_mshr_full, l1d_evt_miss, l1d_rsp_err;
  logic [N-1:0]             l1d_parity, l1d_ecc_fatal;
  logic [N-1:0][2:0]        l1d_ecc_ramid;

  // L1D ↔ CIU
  logic [N-1:0]             l1d_fill_req_valid;
  logic [N-1:0]             l1d_fill_req_ready;
  logic [N-1:0][PA_W-1:0]   l1d_fill_req_addr;
  logic [N-1:0]             l1d_fill_rsp_valid;
  logic [N-1:0][511:0]      l1d_fill_rsp_data;
  logic [N-1:0][1:0]        l1d_fill_rsp_err;
  logic [N-1:0]             l1d_wb_valid;
  logic [N-1:0]             l1d_wb_ready;
  logic [N-1:0][PA_W-1:0]   l1d_wb_addr;
  logic [N-1:0][127:0]      l1d_wb_data;
  logic [N-1:0]             l1d_own_valid;
  logic [N-1:0]             l1d_own_gnt;
  logic [N-1:0][PA_W-1:0]   l1d_own_addr;
  logic [N-1:0]             l1d_snp_valid;
  logic [N-1:0]             l1d_snp_ready;
  logic [N-1:0]             l1d_snp_done;
  logic [N-1:0]             l1d_snp_hit;
  logic [PA_W-1:0]          snp_addr;
  logic [1:0]               snp_op;

  // L2 模型端口
  logic                     mem_rd_valid, mem_rd_ready;
  logic [PA_W-1:0]          mem_rd_addr;
  logic                     mem_rsp_valid;
  logic [511:0]             mem_rsp_data;
  logic [1:0]               mem_rsp_err;
  logic                     mem_wr_valid, mem_wr_ready;
  logic [PA_W-1:0]          mem_wr_addr;
  logic [127:0]             mem_wr_data;

  // 外部 AC
  logic                     ac_valid, ac_ready;
  logic [PA_W-1:0]          ac_addr;
  logic [3:0]               ac_snoop;
  logic                     cr_valid, cr_ready;
  logic [BUS_ACE_RESP_W-1:0] cr_resp;

  // 本地 DVM（sfence.vma 广播）
  logic [N-1:0]             l1d_dvm_valid, l1d_dvm_ready, l1d_dvm_done;
  logic [N-1:0]             l1d_cmo_req, l1d_cmo_done;
  logic [N-1:0][1:0]        l1d_cmo_kind;
  logic [1:0]               rn_dvm_op;
  logic [15:0]              rn_dvm_asid;
  logic [PA_W-1:0]          rn_dvm_va;
  logic                     sf_valid, sf_ready, sf_all, dvm_prv_err, dvm_busy;
  logic [15:0]              sf_asid;
  logic [PA_W-1:0]          sf_va;
  logic                     ciu_dvm_valid, ciu_dvm_ready, ciu_dvm_done;
  logic [1:0]               ciu_dvm_op;
  logic [15:0]              ciu_dvm_asid;
  logic [PA_W-1:0]          ciu_dvm_va;
  logic [3:0]               ciu_msi_msg;

  // CD 通道（本阶段恒空）
  logic                     cd_valid, cd_ready, cd_last;
  logic [127:0]             cd_data;

  // MSI/DVM 观测
  logic [1:0]               last_snp_op = 2'd0;
  logic [3:0]               last_snp_msi = 4'd0;
  int                       l2_rd_cnt = 0;
  int                       cr_cnt = 0;

  // 观测
  logic                     ciu_busy, ciu_dir_evict, ciu_ac_unsup;
  logic [N-1:0]             ciu_snp_hit;
  int                       snp_cnt [N];
  int                       snp_hit_cnt [N];

  // ---- 3 × L1D（COH_EN=1，真实阵列/填充/写回）-----------------------------
  for (genvar i = 0; i < N; i++) begin : g_l1d
    openpif_l1d #(
        .COH_EN (1'b1)
    ) u_l1d (
        .clk_i              (clk),
        .rst_n_i            (rst_n),
        .ld_req_valid_i     ({1'b0, ld_req_valid[i]}),
        .ld_req_ready_o     (ld_req_ready[i]),
        .ld_req_pa_i        ({{PA_W{1'b0}}, ld_req_pa[i]}),
        .ld_req_off_i       ({4'd0, ld_req_off[i]}),
        .ld_req_nbytes_i    ({4'd0, ld_req_nbytes[i]}),
        .ld_rsp_valid_o     (ld_rsp_valid[i]),
        .ld_rsp_hit_o       (ld_rsp_hit[i]),
        .ld_rsp_miss_o      (ld_rsp_miss[i]),
        .ld_rsp_mshr_full_o (ld_rsp_full[i]),
        .ld_rsp_off_o       (ld_rsp_off[i]),
        .ld_rsp_nbytes_o    (ld_rsp_nbytes[i]),
        .ld_rsp_win_o       (ld_rsp_win[i]),
        .st_valid_i         (st_valid[i]),
        .st_ready_o         (st_ready[i]),
        .st_pa_i            (st_pa[i]),
        .st_data_i          (st_data[i]),
        .st_be_i            (st_be[i]),
        .st_done_o          (st_done[i]),
        .st_miss_o          (st_miss[i]),
        .l2_req_valid_o     (l1d_fill_req_valid[i]),
        .l2_req_ready_i     (l1d_fill_req_ready[i]),
        .l2_req_type_o      (),
        .l2_req_pa_o        (l1d_fill_req_addr[i]),
        .l2_req_id_o        (),
        .l2_rsp_valid_i     (l1d_fill_rsp_valid[i]),
        .l2_rsp_id_i        (4'd0),
        .l2_rsp_data_i      (l1d_fill_rsp_data[i]),
        .l2_rsp_err_i       (l1d_fill_rsp_err[i]),
        .l2_wr_valid_o      (l1d_wb_valid[i]),
        .l2_wr_ready_i      (l1d_wb_ready[i]),
        .l2_wr_pa_o         (l1d_wb_addr[i]),
        .l2_wr_data_o       (l1d_wb_data[i]),
        .probe_req_valid_i  (1'b0),
        .probe_req_ready_o  (),
        .probe_req_pa_i     ('0),
        .probe_hit_o        (),
        .probe_miss_o       (),
        .probe_data_o       (),
        .probe_err_o        (),
        .clean_all_req_i    (1'b0),
        .clean_all_done_o   (),
        .dirty_any_o        (),
        .cmo_req_i          (l1d_cmo_req[i]),
        .cmo_kind_i         (l1d_cmo_kind[i]),
        .cmo_done_o         (l1d_cmo_done[i]),
        .line_cmo_req_i     (1'b0),
        .line_cmo_op_i      (2'd0),
        .line_cmo_sw_i      (1'b0),
        .line_cmo_pa_i      ('0),
        .line_cmo_done_o    (),
        .fill_done_valid_o  (fill_done_v[i]),
        .fill_done_id_o     (fill_done_id[i]),
        .mshr_full_o        (l1d_mshr_full[i]),
        .evt_miss_o         (l1d_evt_miss[i]),
        .l2_rsp_err_o       (l1d_rsp_err[i]),
        .parity_err_o       (l1d_parity[i]),
        .ecc_fatal_o        (l1d_ecc_fatal[i]),
        .ecc_ramid_o        (l1d_ecc_ramid[i]),
        .ld_e1_valid_o      (),
        .ld_e1_hit_o        (),
        .ld_e1_off_o        (),
        .ld_e1_nbytes_o     (),
        .ld_e1_win_o        (),
        .st_wr_pulse_o      (),
        .st_wr_sw_o         (),
        .st_wr_be_o         (),
        .st_wr_tag_o        (),
        .coh_own_req_o      (l1d_own_valid[i]),
        .coh_own_addr_o     (l1d_own_addr[i]),
        .coh_own_gnt_i      (l1d_own_gnt[i]),
        .snp_valid_i        (l1d_snp_valid[i]),
        .snp_ready_o        (l1d_snp_ready[i]),
        .snp_addr_i         (snp_addr),
        .snp_op_i           (snp_op),
        .snp_done_o         (l1d_snp_done[i]),
        .snp_hit_o          (l1d_snp_hit[i]),
        .dvm_valid_i        (l1d_dvm_valid[i]),
        .dvm_ready_o        (l1d_dvm_ready[i]),
        .dvm_op_i           (rn_dvm_op),
        .dvm_asid_i         (rn_dvm_asid),
        .dvm_va_i           (rn_dvm_va),
        .dvm_done_o         (l1d_dvm_done[i])
    );
  end

  // ---- CIU ----------------------------------------------------------------
  openpif_ciu_top #(
      .HART_N (N)
  ) u_ciu (
      .clk_i               (clk),
      .rst_n_i             (rst_n),
      .rn_fill_req_valid_i (l1d_fill_req_valid),
      .rn_fill_req_ready_o (l1d_fill_req_ready),
      .rn_fill_req_addr_i  (l1d_fill_req_addr),
      .rn_fill_rsp_valid_o (l1d_fill_rsp_valid),
      .rn_fill_rsp_data_o  (l1d_fill_rsp_data),
      .rn_fill_rsp_err_o   (l1d_fill_rsp_err),
      .rn_wb_valid_i       (l1d_wb_valid),
      .rn_wb_ready_o       (l1d_wb_ready),
      .rn_wb_addr_i        (l1d_wb_addr),
      .rn_wb_data_i        (l1d_wb_data),
      .rn_own_valid_i      (l1d_own_valid),
      .rn_own_addr_i       (l1d_own_addr),
      .rn_own_gnt_o        (l1d_own_gnt),
      .rn_snp_valid_o      (l1d_snp_valid),
      .rn_snp_ready_i      (l1d_snp_ready),
      .rn_snp_addr_o       (snp_addr),
      .rn_snp_op_o         (snp_op),
      .rn_snp_done_i       (l1d_snp_done),
      .rn_snp_hit_i        (l1d_snp_hit),
      .snp_hit_o           (ciu_snp_hit),
      .dvm_req_valid_i     (ciu_dvm_valid),
      .dvm_req_ready_o     (ciu_dvm_ready),
      .dvm_op_i            (ciu_dvm_op),
      .dvm_asid_i          (ciu_dvm_asid),
      .dvm_va_i            (ciu_dvm_va),
      .dvm_done_o          (ciu_dvm_done),
      .rn_dvm_valid_o      (l1d_dvm_valid),
      .rn_dvm_ready_i      (l1d_dvm_ready),
      .rn_dvm_op_o         (rn_dvm_op),
      .rn_dvm_asid_o       (rn_dvm_asid),
      .rn_dvm_va_o         (rn_dvm_va),
      .rn_dvm_done_i       (l1d_dvm_done),
      .cd_valid_o          (cd_valid),
      .cd_ready_i          (cd_ready),
      .cd_data_o           (cd_data),
      .cd_last_o           (cd_last),
      .msi_msg_o           (ciu_msi_msg),
      .mem_rd_valid_o      (mem_rd_valid),
      .mem_rd_ready_i      (mem_rd_ready),
      .mem_rd_addr_o       (mem_rd_addr),
      .mem_rsp_valid_i     (mem_rsp_valid),
      .mem_rsp_data_i      (mem_rsp_data),
      .mem_rsp_err_i       (mem_rsp_err),
      .mem_wr_valid_o      (mem_wr_valid),
      .mem_wr_ready_i      (mem_wr_ready),
      .mem_wr_addr_o       (mem_wr_addr),
      .mem_wr_data_o       (mem_wr_data),
      .ac_valid_i          (ac_valid),
      .ac_ready_o          (ac_ready),
      .ac_addr_i           (ac_addr),
      .ac_snoop_i          (ac_snoop),
      .cr_valid_o          (cr_valid),
      .cr_ready_i          (cr_ready),
      .cr_resp_o           (cr_resp),
      .busy_o              (ciu_busy),
      .dir_evict_o         (ciu_dir_evict),
      .ac_unsup_o          (ciu_ac_unsup)
  );

  // ---- sfence.vma → DVM 消息编码器 ----------------------------------------
  openpif_ciu_dvm u_dvm (
      .clk_i      (clk),
      .rst_n_i    (rst_n),
      .sf_valid_i (sf_valid),
      .sf_ready_o (sf_ready),
      .sf_all_i   (sf_all),
      .sf_asid_i  (sf_asid),
      .sf_va_i    (sf_va),
      .sf_prv_i   (2'b01),        // S 态
      .dvm_valid_o(ciu_dvm_valid),
      .dvm_ready_i(ciu_dvm_ready),
      .dvm_op_o   (ciu_dvm_op),
      .dvm_asid_o (ciu_dvm_asid),
      .dvm_va_o   (ciu_dvm_va),
      .dvm_done_i (ciu_dvm_done),
      .busy_o     (dvm_busy),
      .prv_err_o  (dvm_prv_err)
  );

  // ---- 全局一致性/通道不变量监控 ------------------------------------------
  int cd_hits = 0;      // CD 通道出现 valid 的次数（必须恒 0）
  int cr_bad  = 0;      // CRRESP 的 Data/PassDirty 置位次数（必须恒 0）

  always_ff @(posedge clk) begin
    if (rst_n) begin
      if (l1d_snp_valid[0] && l1d_snp_ready[0]) begin
        last_snp_op  <= snp_op;
        last_snp_msi <= ciu_msi_msg;
      end
      if (mem_rd_valid && mem_rd_ready) l2_rd_cnt <= l2_rd_cnt + 1;
      if (cd_valid)                     cd_hits   <= cd_hits + 1;
      if (cr_valid) begin
        cr_cnt <= cr_cnt + 1;
        if (cr_resp[3] || cr_resp[1]) cr_bad <= cr_bad + 1;
      end
      // DVM 广播内容 + "DVM 与在飞 fill 并发"证据
      if (l1d_dvm_valid[0] && l1d_dvm_ready[0]) begin
        last_dvm_op   <= rn_dvm_op;
        last_dvm_asid <= rn_dvm_asid;
        last_dvm_va   <= rn_dvm_va;
      end
      if (l1d_dvm_valid[2] && l1d_dvm_ready[2] && l1d_mshr_full[2])
        dvm_with_mshr <= 1'b1;
    end
  end

  // 共享 L2 模型（128 KiB，行内按 beat 掩码写入）------------------------
  logic [511:0] mem   [L2_LINES];
  logic [2:0]   rd_cnt_q;
  logic         rd_pend_q;
  logic [PA_W-1:0] rd_addr_q;

  function automatic int midx(input logic [PA_W-1:0] a);
    return int'(a[16:6]);
  endfunction

  initial begin
    for (int i = 0; i < L2_LINES; i++)
      for (int b = 0; b < 64; b++)
        mem[i][b*8 +: 8] = 8'((i * 7 + b * 13) & 8'hFF);
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rd_pend_q     <= 1'b0;
      rd_cnt_q      <= 3'd0;
      mem_rsp_valid <= 1'b0;
      mem_rsp_err   <= 2'd0;
    end else begin
      mem_rsp_valid <= 1'b0;
      if (mem_rd_valid && mem_rd_ready && !rd_pend_q) begin
        rd_pend_q <= 1'b1;
        rd_cnt_q  <= 3'd3;
        rd_addr_q <= mem_rd_addr;
      end else if (rd_pend_q) begin
        if (rd_cnt_q == 3'd0) begin
          rd_pend_q     <= 1'b0;
          mem_rsp_valid <= 1'b1;
          mem_rsp_data  <= mem[midx(rd_addr_q)];
        end else begin
          rd_cnt_q <= rd_cnt_q - 3'd1;
        end
      end
    end
  end

  always_ff @(posedge clk) begin
    if (mem_wr_valid && mem_wr_ready) begin
      for (int b = 0; b < 16; b++)
        mem[midx(mem_wr_addr)][mem_wr_addr[5:4]*128 + b*8 +: 8]
          <= mem_wr_data[b*8 +: 8];
    end
  end

  assign mem_rd_ready = 1'b1;
  assign mem_wr_ready = 1'b1;
  assign cr_ready     = 1'b1;

  // snoop 握手计数（证明"真的探针了"）
  always_ff @(posedge clk) begin
    for (int i = 0; i < N; i++) begin
      if (rst_n && l1d_snp_valid[i] && l1d_snp_ready[i]) snp_cnt[i] <= snp_cnt[i] + 1;
      if (rst_n && l1d_snp_done[i] && l1d_snp_hit[i])  snp_hit_cnt[i] <= snp_hit_cnt[i] + 1;
    end
  end

  // =========================================================================
  // 访问驱动
  // =========================================================================
  // 只把 load 请求打进 L1D（等到受理），不等待响应：用于"在飞 miss + DVM"用例。
  task automatic load_req(input int core, input logic [PA_W-1:0] pa,
                          input logic [3:0] off, input logic [3:0] nbytes);
    int g;
    @(negedge clk);
    ld_req_valid[core]  = 1'b1;
    ld_req_pa[core]     = pa;
    ld_req_off[core]    = off;
    ld_req_nbytes[core] = nbytes;
    #0.1;
    g = 0;
    while (!ld_req_ready[core][0] && g < 400) begin @(negedge clk); #0.1; g++; end
    if (!ld_req_ready[core][0]) $display("LOAD no-ready core=%0d pa=%h", core, pa);
    @(posedge clk);
    #0.1;
    ld_req_valid[core] = 1'b0;
  endtask

  task automatic load_wait(input int core, output bit hit, output bit miss,
                           output bit full, output logic [255:0] win);
    int g;
    hit  = 1'b0;
    miss = 1'b0;
    full = 1'b0;
    win  = '0;
    g = 0;
    @(negedge clk);
    while (!ld_rsp_valid[core][0] && g < 400) begin g++; @(negedge clk); end
    hit  = ld_rsp_hit[core][0];
    miss = ld_rsp_miss[core][0];
    full = ld_rsp_full[core][0];
    win  = ld_rsp_win[core][0];
    @(negedge clk);
  endtask

  task automatic do_load(input int core, input logic [PA_W-1:0] pa,
                         input logic [3:0] off, input logic [3:0] nbytes,
                         output bit hit, output bit miss, output bit full,
                         output logic [255:0] win);
    load_req(core, pa, off, nbytes);
    load_wait(core, hit, miss, full, win);
  endtask

  // sfence.vma（S 态）：驱动核内 flush 握手 → DVM 编码器 → CIU 广播 → 等完成。
  task automatic do_sfence(input bit all_pages, input logic [15:0] asid,
                           input logic [PA_W-1:0] va);
    int g;
    @(negedge clk);
    sf_valid = 1'b1;
    sf_all   = all_pages;
    sf_asid  = asid;
    sf_va    = va;
    #0.1;
    g = 0;
    while (!sf_ready && g < 400) begin @(negedge clk); #0.1; g++; end
    check(sf_ready, "DVM: sfence accepted by encoder");
    @(posedge clk);
    #0.1;
    sf_valid = 1'b0;
    g = 0;
    @(negedge clk);
    while (dvm_busy && g < 4000) begin
      g++; @(negedge clk);
    end
    check(!dvm_busy, "DVM: broadcast completed (no deadlock)");
    check(!dvm_prv_err, "DVM: S-mode sfence not rejected");
    @(negedge clk);
  endtask

  task automatic do_store(input int core, input logic [PA_W-1:0] pa,
                          input logic [127:0] data, input logic [15:0] be,
                          output bit done, output bit miss);
    int g;
    @(negedge clk);
    st_valid[core] = 1'b1;
    st_pa[core]    = pa;
    st_data[core]  = data;
    st_be[core]    = be;
    #0.1;
    g = 0;
    while (!st_ready[core] && g < 800) begin @(negedge clk); #0.1; g++; end
    if (!st_ready[core]) $display("STORE no-ready core=%0d pa=%h own_v=%0b", core, pa, l1d_own_valid[core]);
    @(posedge clk);
    #0.1;
    st_valid[core] = 1'b0;
    done = 1'b0;
    miss = 1'b0;
    g = 0;
    @(negedge clk);
    while (!st_done[core] && !st_miss[core] && g < 800) begin g++; @(negedge clk); end
    done = st_done[core];
    miss = st_miss[core];
    @(negedge clk);
  endtask

  task automatic wait_fill_done(input int core);
    int g;
    g = 0;
    while (!fill_done_v[core] && g < 800) begin @(negedge clk); g++; end
    g = 0;
    while (fill_done_v[core] && g < 20) begin @(negedge clk); g++; end
  endtask

  // 读到 8 B（off 给定），自动处理 miss→等 fill→重试
  task automatic read8(input int core, input logic [PA_W-1:0] pa,
                       input logic [3:0] off,
                       output logic [63:0] data, output bit miss_seen);
    bit hit, miss, full;
    logic [255:0] win;
    int tries;
    data      = '0;
    miss_seen = 1'b0;
    for (tries = 0; tries < 8; tries++) begin
      do_load(core, pa, off, 4'd8, hit, miss, full, win);
      if (hit) begin
        data = lsu_load_align(win, off, 4'd8, 1'b1);
        return;
      end
      if (miss) begin
        miss_seen = 1'b1;
        wait_fill_done(core);
      end
    end
    $display("read8 gave up core=%0d pa=%h", core, pa);
    fail_cnt++;
  endtask

  // 写 16 B（行内 offset 0），自动处理 miss→等 fill→重试
  task automatic write16(input int core, input logic [PA_W-1:0] pa,
                         input logic [127:0] data);
    bit done, miss;
    int tries;
    for (tries = 0; tries < 8; tries++) begin
      do_store(core, pa, data, 16'hFFFF, done, miss);
      if (done) return;
      if (miss) wait_fill_done(core);
    end
    $display("write16 gave up core=%0d pa=%h", core, pa);
    fail_cnt++;
  endtask

  task automatic ac_probe(input logic [PA_W-1:0] pa, input logic [3:0] snoop,
                          output logic [BUS_ACE_RESP_W-1:0] cr);
    int g;
    @(negedge clk);
    ac_valid = 1'b1;
    ac_addr  = pa;
    ac_snoop = snoop;
    #0.1;
    g = 0;
    while (!ac_ready && g < 400) begin @(negedge clk); #0.1; g++; end
    @(posedge clk);
    #0.1;
    ac_valid = 1'b0;
    g = 0;
    @(negedge clk);
    while (!cr_valid && g < 800) begin g++; @(negedge clk); end
    cr = cr_resp;
    @(negedge clk);
  endtask

  // =========================================================================
  // 用例
  // =========================================================================
  localparam logic [PA_W-1:0] A1 = 40'h0000_1000;
  localparam logic [PA_W-1:0] A2 = 40'h0000_2000;
  localparam logic [PA_W-1:0] A3 = 40'h0000_3000;
  localparam logic [PA_W-1:0] A4 = 40'h0000_4000;
  localparam logic [PA_W-1:0] A5 = 40'h0000_5000;
  localparam logic [PA_W-1:0] A6 = 40'h0000_9000;
  localparam logic [PA_W-1:0] A7 = 40'h0000_A000;
  localparam logic [PA_W-1:0] A8 = 40'h0000_B000;
  localparam logic [PA_W-1:0] A9 = 40'h0000_C000;
  localparam logic [PA_W-1:0] A10 = 40'h0000_D000;
  localparam logic [PA_W-1:0] A11 = 40'h0000_E000;
  localparam logic [PA_W-1:0] A12 = 40'h0000_F000;
  localparam logic [PA_W-1:0] A13 = 40'h0001_0000;

  localparam logic [127:0] D1 = {64'h1111_2222_3333_4444, 64'h5555_6666_7777_8888};
  localparam logic [127:0] D2 = {64'hAAAA_BBBB_CCCC_DDDD, 64'h0BAD_F00D_1234_5678};
  localparam logic [127:0] D3 = {64'hDEAD_BEEF_CAFE_0003, 64'h3333_3333_3333_3333};
  localparam logic [127:0] D4 = {64'h4444_4444_4444_4444, 64'h4444_5555_6666_7777};
  localparam logic [127:0] D5 = {64'h1111_0000_0000_0005, 64'h5555_0000_0000_0005};
  localparam logic [127:0] D6 = {64'h1111_0000_0000_0006, 64'h6666_0000_0000_0006};
  localparam logic [127:0] D7 = {64'h1111_0000_0000_0007, 64'h7777_0000_0000_0007};
  localparam logic [127:0] D8 = {64'h1111_0000_0000_0008, 64'h8888_0000_0000_0008};

  // DVM 观测：最后一次被 L1D 受理的广播内容 / DVM 是否与在飞 fill 并发
  logic [1:0]  last_dvm_op   = 2'd0;
  logic [15:0] last_dvm_asid = 16'd0;
  logic [PA_W-1:0] last_dvm_va = '0;
  bit          dvm_with_mshr = 1'b0;

  logic [63:0] d, d0, d1;
  bit          m, m0, m1;
  logic [BUS_ACE_RESP_W-1:0] cr;
  int          sc0, sc1, sc2;

  initial begin
    ld_req_valid  = '0;
    ld_req_pa     = '0;
    ld_req_off    = '0;
    ld_req_nbytes = '0;
    st_valid      = '0;
    st_pa         = '0;
    st_data       = '0;
    st_be         = '0;
    ac_valid      = 1'b0;
    ac_addr       = '0;
    ac_snoop      = '0;
    sf_valid      = 1'b0;
    sf_all        = 1'b0;
    sf_asid       = '0;
    sf_va         = '0;
    cd_ready      = 1'b1;
    l1d_cmo_req   = '0;
    l1d_cmo_kind  = '0;
    for (int i = 0; i < N; i++) begin snp_cnt[i] = 0; snp_hit_cnt[i] = 0; end

    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    repeat (5) @(negedge clk);

    // ---- T1 双核 写→读（脏数据经 snoop 写回 L2）--------------------------
    write16(0, A1, D1);
    read8(1, A1, 4'h0, d, m);
    check(m, "T1: core1 cold read must miss");
    check(d == 64'h5555_6666_7777_8888, "T1: core1 sees core0's dirty value");
    read8(0, A1, 4'h0, d, m);
    check(m && (d == 64'h5555_6666_7777_8888),
          "T1: core0 was snoop-invalidated by core1's fill; refill sees its own value");

    // ---- T2 共享读 → 升级写 → 失效 ---------------------------------------
    read8(0, A2, 4'h0, d0, m0);
    read8(1, A2, 4'h0, d1, m1);
    check(m0 && m1, "T2: both cold misses");
    check(d0 == d1, "T2: both see the same initial line");
    sc1 = snp_cnt[1];
    write16(0, A2, D2);
    check(snp_cnt[1] > sc1, "T2: core1 was snooped on core0's upgrade");
    check(snp_hit_cnt[1] > 0, "T2: core1's probe actually hit the resident line");
    read8(1, A2, 4'h0, d, m);
    check(m, "T2: core1's shared copy was invalidated (must miss)");
    check(d == 64'h0BAD_F00D_1234_5678, "T2: core1 refill sees core0's new value");

    // ---- T3 第三核 snoop --------------------------------------------------
    read8(0, A3, 4'h0, d0, m0);
    read8(1, A3, 4'h0, d1, m1);
    check(m0 && m1, "T3: A/B cold misses");
    sc0 = snp_cnt[0];
    sc1 = snp_cnt[1];
    write16(2, A3, D3);
    check((snp_cnt[0] > sc0) && (snp_cnt[1] > sc1),
          "T3: third core's upgrade snooped both sharers");
    read8(0, A3, 4'h0, d, m);
    check(m && (d == 64'h3333_3333_3333_3333), "T3: core0 invalidated, sees new value");
    read8(1, A3, 4'h0, d, m);
    check(m && (d == 64'h3333_3333_3333_3333), "T3: core1 invalidated, sees new value");

    // ---- T4 外部 AC CleanInvalid：脏数据落到 L2 ---------------------------
    write16(0, A4, D4);
    ac_probe(A4, ACE_SNOOP_CLEAN_INVALID, cr);
    check(!cr[2], "T4: CR error=0");
    check(!cr[0] && !cr[1] && !cr[3], "T4: CR shared/pass_dirty/data all 0");
    check(mem[midx(A4)][63:0] == 64'h4444_5555_6666_7777,
          "T4: dirty line written back to L2 by AC snoop");
    read8(2, A4, 4'h0, d, m);
    check(m && (d == 64'h4444_5555_6666_7777), "T4: another core reads AC-cleaned value");

    // ---- T5 DVM 不支持 ----------------------------------------------------
    ac_probe(A4, ACE_SNOOP_DVM, cr);
    check(cr[2], "T5: DVM snoop reported as error");

    // ---- T6 脏行被同 set 挤掉 → 写回 L2 -----------------------------------
    // L1D: 128 set × 8 way；index = PA[12:6]。A5 与 9 条 PA[19:13] 不同的行同 set。
    write16(0, A5, {64'h6666_6666_6666_6666, 64'h6666_7777_8888_9999});
    for (int k = 1; k <= 9; k++) begin
      read8(0, A5 + (40'(k) << 13), 4'h0, d, m);
    end
    read8(1, A5, 4'h0, d, m);
    check(d == 64'h6666_7777_8888_9999,
          "T6: evicted dirty line's value reaches L2 and other core");

    // =====================================================================
    // MSI（写无效）路径：双核写同一行 / 写-读转发抑制 / 脏行升级 / AC 升独占
    // =====================================================================

    // ---- T8 双核交替写同一行（写无效）------------------------------------
    write16(0, A6, D5);
    write16(1, A6, D6);                       // OWN：snoop A 脏行 → CLEAN_INVAL 写回
    check(mem[midx(A6)][63:0] == 64'h5555_0000_0000_0005,
          "T8: core0's dirty line written back before core1 takes ownership");
    read8(0, A6, 4'h0, d, m);
    check(m && (d == 64'h6666_0000_0000_0006),
          "T8: core0 invalidated by core1's write; refill sees new value");
    read8(2, A6, 4'h0, d, m);
    check(m && (d == 64'h6666_0000_0000_0006), "T8: third core sees core1's write");
    write16(0, A6, D7);                       // 回到 A：snoop B 脏行
    read8(0, A6, 4'h0, d, m);
    check(!m && (d == 64'h7777_0000_0000_0007), "T8: core0 hits its own new line");
    read8(1, A6, 4'h0, d, m);
    check(m && (d == 64'h7777_0000_0000_0007), "T8: core1 sees the third write");
    read8(0, A6, 4'h0, d, m);
    check(m && (d == 64'h7777_0000_0000_0007),
          "T8: core0's line was invalidated by core1's read (dirty clean-out)");

    // ---- T9 写→读：不做 cache-to-cache 转发（数据只经 L2）-----------------
    write16(0, A7, D8);
    begin : t9_forward
      int rd0; int sc0;
      rd0 = l2_rd_cnt;
      sc0 = snp_cnt[0];
      read8(1, A7, 4'h0, d, m);
      check(m && (d == 64'h8888_0000_0000_0008),
            "T9: reader gets the dirty value (via L2)");
      check(snp_cnt[0] > sc0, "T9: dirty owner snooped on the reader's fill");
      check(last_snp_op == 2'(CIU_SNP_CLEAN_INVAL),
            "T9: write-invalidate used CLEAN_INVAL (dirty writeback, no data forward)");
      check(last_snp_msi == 4'(COH_MSG_CLEAN_UNIQUE),
            "T9: MSI message for read-of-dirty = CLEAN_UNIQUE (take the line away)");
      check(l2_rd_cnt > rd0, "T9: reader's line came from L2 (forwarding suppressed)");
      check(cd_hits == 0, "T9: CD channel stayed empty");
    end

    // ---- T10 脏行升级：脏 owner 被替换（CLEAN_UNIQUE）---------------------
    begin : t10_dirty_upgrade
      int sc0;
      // 先让 core0 重新持有脏行（core1 的共享副本被失效），再让 core1 抢独占。
      write16(0, A7, D5);
      sc0 = snp_cnt[0];
      write16(1, A7, D6);
      check(snp_cnt[0] > sc0, "T10: dirty owner snooped on the upgrade");
      check(last_snp_op == 2'(CIU_SNP_CLEAN_INVAL),
            "T10: dirty upgrade uses CLEAN_INVAL");
      check(last_snp_msi == 4'(COH_MSG_CLEAN_UNIQUE),
            "T10: MSI message for dirty upgrade = CLEAN_UNIQUE");
      read8(0, A7, 4'h0, d, m);
      check(m && (d == 64'h6666_0000_0000_0006),
            "T10: old owner invalidated; refill sees the new writer's value");
      read8(2, A7, 4'h0, d, m);
      check(m && (d == 64'h6666_0000_0000_0006), "T10: third core sees the upgrade");
    end

    // ---- T11 AC MakeUnique：共享行被外部升级独占 --------------------------
    begin : t11_ac_make_unique
      int s0; int s1;
      read8(0, A8, 4'h0, d0, m0);
      read8(1, A8, 4'h0, d1, m1);
      check(m0 && m1 && (d0 == d1), "T11: both cores share the line");
      s0 = snp_cnt[0]; s1 = snp_cnt[1];
      ac_probe(A8, ACE_SNOOP_MAKE_UNIQUE, cr);
      check(!cr[2], "T11: CR error=0 (supported snoop)");
      check(!cr[0] && !cr[1] && !cr[3], "T11: CR shared/pass_dirty/data all 0");
      check((snp_cnt[0] > s0) && (snp_cnt[1] > s1), "T11: both sharers snooped");
      read8(0, A8, 4'h0, d, m);
      check(m, "T11: core0 copy invalidated by AC MakeUnique");
      read8(1, A8, 4'h0, d, m);
      check(m, "T11: core1 copy invalidated by AC MakeUnique");
    end

    // =====================================================================
    // DVM：sfence.vma → 编码器 → CIU 广播 → L1D 整表 clean+invalidate
    // =====================================================================

    // ---- T12 sfence.vma 全地址空间：两核的副本都被冲刷 --------------------
    read8(0, A9, 4'h0, d0, m0);
    read8(1, A9, 4'h0, d1, m1);
    check(m0 && (d0 == d1), "T12: line filled and shared before sfence");
    do_sfence(1'b1, 16'h0, '0);
    check(last_dvm_op == 2'(CIU_DVM_ALL), "T12: DVM message encoded as ALL");
    read8(0, A9, 4'h0, d, m);
    check(m && (d == d0), "T12: core0 L1D flushed by DVM (must miss, same data)");
    read8(1, A9, 4'h0, d, m);
    check(m && (d == d0), "T12: core1 L1D flushed by DVM (must miss, same data)");

    // ---- T13 sfence.vma 按 ASID（本阶段保守整表）-------------------------
    read8(2, A10, 4'h0, d0, m0);
    check(m0, "T13: cold read before ASID-scoped sfence");
    do_sfence(1'b0, 16'h0042, '0);
    check(last_dvm_op == 2'(CIU_DVM_ASID), "T13: DVM message encoded as ASID");
    check(last_dvm_asid == 16'h0042, "T13: ASID carried on the DVM broadcast");
    read8(2, A10, 4'h0, d, m);
    check(m && (d == d0), "T13: ASID-scoped DVM flushed the L1D (conservative superset)");

    // ---- T14 sfence.vma 按 VA：冲刷且不破坏目录 --------------------------
    read8(0, A11, 4'h0, d0, m0);
    read8(1, A11, 4'h0, d1, m1);
    check(m0 && (d0 == d1), "T14: line shared before VA-scoped sfence");
    do_sfence(1'b0, 16'h0, A11);
    check(last_dvm_op == 2'(CIU_DVM_VA), "T14: DVM message encoded as VA");
    check(last_dvm_va == A11, "T14: VA carried on the DVM broadcast");
    check(!ciu_busy, "T14: CIU idle right after DVM completes");
    read8(0, A11, 4'h0, d, m);
    check(m && (d == d0), "T14: core0 flushed by VA-scoped DVM");
    read8(1, A11, 4'h0, d, m);
    check(m && (d == d0), "T14: core1 flushed; refill coherent after DVM");

    // ---- T15 DVM 与在飞 miss 并发（死锁/排序）----------------------------
    begin : t15_dvm_inflight
      bit lhit, lmiss, lfull;
      logic [255:0] lwin;
      load_req(2, A12, 4'h0, 4'd8);       // 请求进 L1D：miss → fill 请求在 CIU 排队
      do_sfence(1'b1, 16'h0, '0);         // DVM 必须在 miss 在飞时完成（不死锁）
      check(dvm_with_mshr, "T15: DVM was accepted while a fill was outstanding");
      load_wait(2, lhit, lmiss, lfull, lwin);
      if (lhit) begin
        d = lsu_load_align(lwin, 4'h0, 4'd8, 1'b1);
      end else begin
        // 首个响应可能是 miss 或 mshr_full（DVM 维护窗口占用 MSHR）——交给 read8 重试。
        if (lmiss) wait_fill_done(2);
        read8(2, A12, 4'h0, d, m);
      end
      check(d == mem[midx(A12)][63:0], "T15: in-flight fill data correct after DVM");
      check(!ciu_busy, "T15: CIU idle after DVM + fill");
    end

    // ---- T16 DVM 与并发整表 CMO：不丢、不静默跳过 ------------------------
    begin : t16_dvm_cmo
      int g;
      logic [63:0] dsnap;
      bit msnap;
      read8(0, A13, 4'h0, dsnap, msnap);
      check(dsnap == mem[midx(A13)][63:0], "T16: line resident before DVM");
      @(negedge clk);
      sf_valid = 1'b1;
      sf_all   = 1'b1;
      sf_asid  = 16'h0;
      sf_va    = '0;
      @(posedge clk);
      #0.1;
      sf_valid = 1'b0;
      // 等 core0 的 DVM 握手窗（valid&&ready），在**握手拍之后**才拉起整表 CMO：
      //   握手前拉 cmo_req 会让 core0 拒绝受理（受理条件含 !cmo_req_i），广播卡死。
      g = 0;
      while (!(l1d_dvm_valid[0] && l1d_dvm_ready[0]) && g < 4000) begin
        @(negedge clk); g++;
      end
      check(l1d_dvm_valid[0] && l1d_dvm_ready[0], "T16: core0 accepted the DVM");
      @(posedge clk);            // 握手拍：CIU 撤销 send[0]，L1D 进入 DVM_WAIT
      #0.1;
      l1d_cmo_req[0]  = 1'b1;
      l1d_cmo_kind[0] = 2'b11;           // iall
      g = 0;
      while (dvm_busy && g < 4000) begin @(negedge clk); g++; end
      check(!dvm_busy, "T16: DVM completed with a CMO pending");
      g = 0;
      while (!l1d_cmo_done[0] && g < 4000) begin @(negedge clk); g++; end
      check(l1d_cmo_done[0], "T16: concurrent CMO completed");
      check(g > 100, "T16: concurrent CMO really swept the table (not skipped)");
      @(negedge clk);
      l1d_cmo_req[0] = 1'b0;
      @(negedge clk);
      read8(0, A13, 4'h0, d, m);
      check(m && (d == dsnap), "T16: cache empty after DVM+CMO, data intact");
    end

    // ---- 汇总全局不变量 ---------------------------------------------------
    check(cr_cnt > 0, "GLOBAL: CR channel exercised");
    check(cr_bad == 0, "GLOBAL: CRRESP Data/PassDirty never asserted");
    check(cd_hits == 0, "GLOBAL: CD channel never asserted (no cache-to-cache)");

    // ---- T7 伪随机序列：多核交错读写，每次写后三核都必须见新值 -------------
    begin : t7_random
      logic [PA_W-1:0] rnd_addr [0:5];
      int              seed;
      int              core_i;
      int              addr_i;
      logic [63:0]     val;
      rnd_addr[0] = 40'h0000_8000;
      rnd_addr[1] = 40'h0000_8040;
      rnd_addr[2] = 40'h0000_8080;
      rnd_addr[3] = 40'h0000_80C0;
      rnd_addr[4] = 40'h0000_8100;
      rnd_addr[5] = 40'h0001_8000;   // 与 0x8000 同 set、不同 tag（驱逐压力）
      seed = 32'h1234_5678;
      for (int it = 0; it < 40; it++) begin
        seed     = seed ^ (seed << 13);
        seed     = seed ^ (seed >> 17);
        seed     = seed ^ (seed << 5);
        core_i   = seed[1:0] % N;
        addr_i   = (seed[5:2] ^ seed[9:6]) % 6;
        val      = 64'hA000_0000_0000_0000 + 64'(it) * 64'h1_0001;
        write16(core_i, rnd_addr[addr_i], {64'hFFFF_FFFF_FFFF_FFFF, val});
        for (int c = 0; c < N; c++) begin
          read8(c, rnd_addr[addr_i], 4'h0, d, m);
          if (d !== val) begin
            check(1'b0, "T7: random write not visible to a core");
            $display("  it=%0d core=%0d addr=%h got=%h exp=%h",
                     it, c, rnd_addr[addr_i], d, val);
          end else begin
            pass_cnt++;
          end
        end
      end
      check(!ciu_busy, "T7: CIU idle after random sequence");
    end

    // ---- 汇总 -------------------------------------------------------------
    repeat (10) @(negedge clk);
    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    if (fail_cnt != 0) $display("RESULT: FAIL");
    else               $display("RESULT: PASS");
    $finish;
  end

  // 全局看门狗
  initial begin
    #500000;
    $display("TIMEOUT: sim exceeded 500 us");
    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt + 1);
    $finish;
  end

endmodule
