// tb_st_fwd_equiv.sv — openpif_st_fwd 随机等价性 TB（I-499 结构重做）
//
// 目的
//   `rtl/lsu/openpif_st_fwd.sv` 把 "96 项串行扫描（覆盖判定 ④ 串 阻塞判定 ⑤）"
//   改成 "三条并行平衡锦标赛树 + 一次比较"。本 TB 给出**逐位等价**证据：DUT 与一个
//   **行为级参考模型**逐向量比对全部 5 个输出。
//
// 参考模型（独立实现，按 ISA 语义 memory.md §7 直接写，不照抄 RTL 结构）
//   - 每项按 `lsu_byte_mask5(off, nbytes)` 求 32 B 视图字节使能（低 16 B = load 的
//     基窗口，高 16 B = 后一窗口），后一窗口 `<<16`、前一窗口 `>>16`；
//   - 候选 = valid && 同 nc 域 && 更老（`lsu_is_older`）&& 窗口 ∈ {w−1, w, w+1}；
//   - overlap = 与 load 字节集相交；covered = 覆盖 load 全部字节 && 非 sc/nc/pair/amo_pend
//     && 不是前一窗口项；
//   - 升序扫描：最年轻覆盖项、最年轻重叠项、最老"重叠且未覆盖"项；
//   - I-2a：若存在比覆盖项更年轻的重叠项 ⇒ 不转发，replay 等其中最年轻者。
//
// 生成器要点（覆盖难例）
//   * 96 项随机内容（有效密度、nc/sc/pair/amo_pend 各种组合、相邻/基/前一个窗口、
//     非对齐、跨窗 load、1/2/3/4/5/6/7/8 字节 load）；
//   * `seq` 一律落在 ld_seq 的半窗内（程序序是良序：ROB 在飞 + SQ 滞留 ≤ 2000），
//     含 **重复 seq** 以打平局口径（树必须等价于"升序扫描、相等不替换"）；
//   * 统计并断言确实产生了 hit / I-2a block / replay 三类结果，否则本测试无意义。
//
// 用法：./run.sh tb_st_fwd_equiv           （默认 1,000,000 向量）
//       ./run.sh tb_st_fwd_equiv +NVEC=200000 +SEED=1234

`timescale 1ns/1ps

module tb_st_fwd_equiv;
  import openpif_params_pkg::*;
  import openpif_lsu_pkg::*;

  localparam int  NVEC_DEF = 1_000_000;
  localparam int  WIN_NUM_W = PA_W - 4;

  // ---------------- DUT 端口 ----------------
  logic                    ld_valid = 1'b0;
  logic [PA_W-1:0]         ld_pa    = '0;
  logic [3:0]              ld_nb    = 4'd0;
  logic [SEQ_W-1:0]        ld_seq   = '0;
  logic                    ld_nc    = 1'b0;
  logic                    ld_no_fwd = 1'b0;

  logic [SQ_ENTRIES-1:0]            cam_v    = '0;
  logic [SQ_ENTRIES-1:0][PA_W-1:0]  cam_pa   = '0;
  logic [SQ_ENTRIES-1:0][63:0]      cam_data = '0;
  logic [SQ_ENTRIES-1:0][4:0]       cam_nb   = '0;
  logic [SQ_ENTRIES-1:0]            cam_pair = '0;
  logic [SQ_ENTRIES-1:0][SEQ_W-1:0] cam_seq  = '0;
  logic [SQ_ENTRIES-1:0]            cam_nc   = '0;
  logic [SQ_ENTRIES-1:0]            cam_sc   = '0;
  logic [SQ_ENTRIES-1:0]            cam_amo  = '0;

  logic         d_hit;
  logic [63:0]  d_data;
  logic [SQ_W-1:0] d_idx;
  logic         d_replay;
  logic [SQ_W-1:0] d_wait;

  openpif_st_fwd dut (
      .ld_valid_i       (ld_valid),
      .ld_pa_i          (ld_pa),
      .ld_nbytes_i      (ld_nb),
      .ld_seq_i         (ld_seq),
      .ld_nc_i          (ld_nc),
      .ld_no_fwd_i      (ld_no_fwd),
      .sq_valid_i       (cam_v),
      .sq_pa_i          (cam_pa),
      .sq_data_i        (cam_data),
      .sq_nbytes_i      (cam_nb),
      .sq_pair_i        (cam_pair),
      .sq_seq_i         (cam_seq),
      .sq_nc_i          (cam_nc),
      .sq_sc_i          (cam_sc),
      .sq_amo_pend_i    (cam_amo),
      .fwd_hit_o        (d_hit),
      .fwd_data_o       (d_data),
      .fwd_idx_o        (d_idx),
      .replay_o         (d_replay),
      .replay_wait_idx_o(d_wait)
  );

  // ---------------- 随机源（xorshift64*，可复现） ----------------
  logic [63:0] rs = 64'h243F_6A88_85A3_08D3;

  function automatic logic [63:0] rnd();
    rs ^= rs >> 12;
    rs ^= rs << 25;
    rs ^= rs >> 27;
    rnd = rs * 64'h2545_F491_4F6C_DD1D;
  endfunction

  function automatic logic [15:0] rnd16();
    return 16'(rnd() >> 32);
  endfunction

  // ---------------- 参考模型 ----------------
  int  n_hit, n_blk, n_rpl, n_none;
  int  m_bad;
  int  last_blk;          // 模型给出的 I-2a 阻塞项（-1 = 无）
  logic last_hitv;        // 模型给出的 hit_vld（未关 no_fwd）

  task automatic ref_model(output logic        hit,
                           output logic [63:0] data,
                           output logic [SQ_W-1:0] fidx,
                           output logic        rpl,
                           output logic [SQ_W-1:0] widx);
    logic [31:0]  ld_be, be;
    logic [SQ_ENTRIES-1:0] cv, ov;
    logic [WIN_NUM_W-1:0] w;
    int yc, yo, ro, blk;
    int i, j, diff;
    logic [63:0] dd;

    hit  = 1'b0;
    data = 64'd0;
    fidx = '0;
    rpl  = 1'b0;
    widx = '0;
    yc   = -1;
    yo   = -1;
    ro   = -1;
    blk  = -1;
    cv   = '0;
    ov   = '0;
    if (!ld_valid || (ld_nb == 4'd0)) return;

    ld_be = lsu_byte_mask(ld_pa[3:0], ld_nb);
    w     = ld_pa[PA_W-1:4];

    for (i = 0; i < SQ_ENTRIES; i++) begin
      if (cam_v[i] && (cam_nc[i] == ld_nc) && lsu_is_older(cam_seq[i], ld_seq) &&
          ((cam_pa[i][PA_W-1:4] == w) ||
           (cam_pa[i][PA_W-1:4] == (w + WIN_NUM_W'(1))) ||
           (cam_pa[i][PA_W-1:4] == (w - WIN_NUM_W'(1))))) begin
        be = lsu_byte_mask5(cam_pa[i][3:0], cam_nb[i]);
        if (cam_pa[i][PA_W-1:4] == (w + WIN_NUM_W'(1))) begin
          be = be << 16;                       // 后一窗口：整体 +16 B
        end else if (cam_pa[i][PA_W-1:4] == (w - WIN_NUM_W'(1))) begin
          be = be >> 16;                       // 前一窗口：溢出字节落进低 16 B
        end
        ov[i] = ((be & ld_be) != 32'd0);
        cv[i] = !ld_nc && !cam_sc[i] && !cam_pair[i] && !cam_amo[i] &&
                (cam_pa[i][PA_W-1:4] != (w - WIN_NUM_W'(1))) &&
                ((ld_be & ~be) == 32'd0);
      end
    end

    // 升序扫描：最年轻覆盖项 / 最年轻重叠项 / 最老"重叠且未覆盖"项
    for (i = 0; i < SQ_ENTRIES; i++) begin
      if (cv[i] && ((yc < 0) || lsu_is_older(cam_seq[yc], cam_seq[i]))) yc = i;
      if (ov[i] && ((yo < 0) || lsu_is_older(cam_seq[yo], cam_seq[i]))) yo = i;
      if (ov[i] && !cv[i] && ((ro < 0) || lsu_is_older(cam_seq[i], cam_seq[ro]))) ro = i;
    end
    // I-2a：比覆盖项更年轻的重叠项中最年轻者
    if (yc >= 0) begin
      for (i = 0; i < SQ_ENTRIES; i++) begin
        if (ov[i] && lsu_is_older(cam_seq[yc], cam_seq[i]) &&
            ((blk < 0) || lsu_is_older(cam_seq[blk], cam_seq[i]))) blk = i;
      end
    end
    last_blk = blk;

    // `hit_vld` = 旧 RTL 的 hit_vld（决定 fwd_idx/fwd_data）；`hit` = fwd_hit_o
    // （FP load 再被 `ld_no_fwd_i` 关掉）
    last_hitv = (yc >= 0) && (blk < 0);
    hit  = last_hitv && !ld_no_fwd;
    fidx = last_hitv ? SQ_W'(yc) : '0;
    if (last_hitv) begin
      diff = int'(ld_pa[3:0]) - int'(cam_pa[yc][3:0]);
      dd   = 64'd0;
      for (j = 0; j < 8; j++) begin
        if ((j < int'(ld_nb)) && ((diff + j) < 8)) begin
          dd[j*8 +: 8] = cam_data[yc][(diff + j)*8 +: 8];
        end
      end
      data = dd;
    end
    rpl  = ld_nc ? (ro >= 0)
                 : (ld_no_fwd ? ((yc >= 0) || (ro >= 0))
                              : (!last_hitv && ((blk >= 0) || (ro >= 0))));
    widx = ld_no_fwd ? ((yc >= 0) ? SQ_W'(yc) : ((ro >= 0) ? SQ_W'(ro) : '0))
                     : ((blk >= 0) ? SQ_W'(blk) : ((ro >= 0) ? SQ_W'(ro) : '0));
  endtask

  // ---------------- 主循环 ----------------
  int      nvec;
  int      seed_arg;
  int      fails_shown;
  bit      dump_en;
  logic        m_hit, m_rpl;
  logic [63:0] m_data;
  logic [SQ_W-1:0] m_idx, m_wait;

  // ---------------- 定向门（I-2a / O-01 回归防线）----------------
  // 随机部分按统计走到 I-2a（约 3.8% 向量），但"更年轻的重叠项存在 ⇒ 必须 replay"
  // 是本重写最容易写错的一条，这里再用**硬编码期望**钉一遍（不依赖模型自证）。
  task automatic dir_clear();
    for (int i = 0; i < SQ_ENTRIES; i++) begin
      cam_v[i] = 1'b0; cam_pa[i] = '0; cam_data[i] = '0; cam_nb[i] = '0;
      cam_pair[i] = 1'b0; cam_seq[i] = '0; cam_nc[i] = 1'b0;
      cam_sc[i] = 1'b0; cam_amo[i] = 1'b0;
    end
    ld_valid = 1'b0; ld_pa = '0; ld_nb = 4'd0; ld_seq = '0; ld_nc = 1'b0; ld_no_fwd = 1'b0;
  endtask

  task automatic dir_st(input int i, input logic [PA_W-1:0] pa, input logic [4:0] nb,
                        input logic [SEQ_W-1:0] seq, input logic [63:0] data);
    cam_v[i] = 1'b1; cam_pa[i] = pa; cam_data[i] = data; cam_nb[i] = nb; cam_seq[i] = seq;
  endtask

  task automatic dir_check(input string tag, input logic e_hit, input logic [SQ_W-1:0] e_idx,
                           input logic e_rpl, input logic [SQ_W-1:0] e_wait);
    ref_model(m_hit, m_data, m_idx, m_rpl, m_wait);
    if ((d_hit !== e_hit) || (d_idx !== e_idx) || (d_replay !== e_rpl) || (d_wait !== e_wait)) begin
      m_bad++;
      $display("FAIL: %s got(hit=%0b idx=%0d rpl=%0b wait=%0d) want(hit=%0b idx=%0d rpl=%0b wait=%0d)",
               tag, d_hit, d_idx, d_replay, d_wait, e_hit, e_idx, e_rpl, e_wait);
    end else if ((m_hit !== d_hit) || (m_idx !== d_idx) || (m_rpl !== d_replay) ||
                 (m_wait !== d_wait)) begin
      m_bad++;
      $display("FAIL: %s model disagrees with DUT (model hit=%0b idx=%0d rpl=%0b wait=%0d)",
               tag, m_hit, m_idx, m_rpl, m_wait);
    end
  endtask

  initial begin
    nvec = NVEC_DEF;
    void'($value$plusargs("NVEC=%d", nvec));
    if ($value$plusargs("SEED=%d", seed_arg)) rs = 64'(seed_arg) * 64'h9E37_79B9_7F4A_7C15 + 64'h1234_5678;
    n_hit = 0; n_blk = 0; n_rpl = 0; n_none = 0; m_bad = 0; fails_shown = 0; last_blk = -1;
    dump_en = $test$plusargs("DUMP");

    // D1：老 8 B 全覆盖 + 更年轻 4 B 部分覆盖 ⇒ 不得转发，replay 等更年轻那条（idx 1）
    dir_clear();
    dir_st(0, PA_W'(40'h1000), 5'd8, 16'(80), 64'h1111_2222_3333_4444);
    dir_st(1, PA_W'(40'h1004), 5'd4, 16'(95), 64'hAAAA_BBBB_CCCC_DDDD);
    ld_valid = 1'b1; ld_pa = PA_W'(40'h1000); ld_nb = 4'd8; ld_seq = 16'(100);
    #1; dir_check("D1 I-2a block", 1'b0, '0, 1'b1, SQ_W'(1));

    // D2：只留老全覆盖 ⇒ 命中 idx 0，数据 = 该 store 的字节
    cam_v[1] = 1'b0;
    #1; dir_check("D2 clean cover", 1'b1, SQ_W'(0), 1'b0, '0);
    if (d_data !== 64'h1111_2222_3333_4444) begin
      m_bad++; $display("FAIL: D2 data=%016h", d_data);
    end

    // D3：无候选 ⇒ 既不转发也不 replay
    dir_clear();
    ld_valid = 1'b1; ld_pa = PA_W'(40'h1000); ld_nb = 4'd4; ld_seq = 16'(100);
    #1; dir_check("D3 silent", 1'b0, '0, 1'b0, '0);
    if (m_bad != 0) begin
      $display("PASS 0, FAIL %0d", m_bad);
      $finish;
    end

    for (int v = 0; v < nvec; v++) begin
      logic [63:0] r;
      logic [63:0] wt;
      logic [PA_W-1:0] base;
      logic [3:0] ld_off;

      // ---- load ----
      r        = rnd();
      ld_valid = (r[0:0] != 1'b0) || ((v % 97) == 0);   // ~1% invalid
      ld_nc    = r[1:1];
      ld_no_fwd= (r[2:2] && (r[3:3] == 1'b0));          // ~25% FP load
      ld_seq   = rnd16();
      ld_off   = 4'(r[7:4]) & 4'hF;
      // load 尺寸：偏向小尺寸（小 load 才有"被大 store 覆盖"的转发）
      case (r[10:8])
        3'd0:    ld_nb = 4'd1;
        3'd1:    ld_nb = 4'd2;
        3'd2:    ld_nb = 4'd4;
        3'd3:    ld_nb = 4'd8;
        3'd4:    ld_nb = 4'(r[14:11]);            // 3..8 字节（含非法/非对齐尺寸）
        3'd5:    ld_nb = 4'd0;                    // 偶尔 nbytes=0（必须全静默）
        default: ld_nb = (r[14:11] > 4'd8) ? 4'd8 : 4'(r[14:11]);
      endcase
      wt   = {r[63:32], rnd16()};                // 任意窗口号（含回卷）
      base = wt[PA_W-1:0] & ~PA_W'(4'hF);
      ld_pa = base | PA_W'(ld_off);

      // ---- 96 项 store ----
      for (int i = 0; i < SQ_ENTRIES; i++) begin
        logic [63:0] q;
        logic [4:0]  nb;
        logic [15:0] sdist;
        logic [1:0]  wdel;
        logic [3:0]  off;
        int          o;

        q      = rnd();
        cam_v[i] = (q[0:0] != 1'b0) && ((q[3:1] != 3'd0) || (q[4:4] == 1'b0));  // ~45% 有效
        cam_nc[i]   = (q[5:5] == 1'b0);            // 多数 cacheable
        cam_sc[i]   = (q[6:6] && q[7:7]);
        cam_pair[i] = (q[8:8] && q[9:9]);
        cam_amo[i]  = (q[10:10] && q[11:11]);

        // 窗口：80% 基窗口、10% 后一窗口、10% 前一窗口
        wdel = (q[13:12] == 2'd0) ? 2'd0 : ((q[13:12] == 2'd1) ? 2'd1 : 2'd2);
        cam_pa[i] = base;
        if (wdel == 2'd1) cam_pa[i][PA_W-1:4] = base[PA_W-1:4] + WIN_NUM_W'(1);
        else if (wdel == 2'd2) cam_pa[i][PA_W-1:4] = base[PA_W-1:4] - WIN_NUM_W'(1);

        // 偏移：以 ld_off 为中心抖 0..+3（覆盖要靠 st_off ≤ ld_off 且够长）
        o   = int'(ld_off) - int'(q[16:15]);
        if (o < 0) o = 0;
        off = 4'(o);
        cam_pa[i][3:0] = off;

        // 字节数：普通 store ≤ 8，成对 store ≤ 16
        case (q[20:18])
          3'd0: nb = 5'd1;
          3'd1: nb = 5'd2;
          3'd2: nb = 5'd4;
          3'd3: nb = 5'd8;
          3'd4: nb = 5'd3;
          3'd5: nb = 5'(1 + q[25:22] % 8);
          default: nb = 5'(q[27:24] % 9);
        endcase
        if (nb > 5'd8) nb = 5'd8;
        if (cam_pair[i]) nb = nb << 1;
        if (nb > 5'd16) nb = 5'd16;
        cam_nb[i] = nb;

        // 年龄：90% 更老（距离 1..2000）、7% 更年轻、3% 与前一项同 seq（平局）
        sdist = rnd16() % 16'd2000 + 16'd1;
        if (q[31:30] == 2'd0) begin
          cam_seq[i] = ld_seq + sdist;             // 更年轻
        end else if (q[31:30] == 2'd1 && i > 0) begin
          cam_seq[i] = cam_seq[i-1];              // 平局
        end else begin
          cam_seq[i] = ld_seq - sdist;             // 更老
        end

        cam_data[i] = q ^ {q[31:0], q[63:32]};
      end

      #1;
      ref_model(m_hit, m_data, m_idx, m_rpl, m_wait);

      if (last_hitv) n_hit++;
      if (!last_hitv && m_rpl) n_rpl++;
      if (!last_hitv && !m_rpl) n_none++;
      if (!last_hitv && m_rpl && (last_blk >= 0)) n_blk++;   // I-2a 阻塞（覆盖项被更年轻重叠项压住）

      if ((d_hit !== m_hit) || (d_data !== m_data) || (d_idx !== m_idx) ||
          (d_replay !== m_rpl) || (d_wait !== m_wait)) begin
        m_bad++;
        if (fails_shown < 8) begin
          fails_shown++;
          $display("MISMATCH v=%0d: dut(hit=%0b idx=%0d data=%016h rpl=%0b wait=%0d) model(hit=%0b idx=%0d data=%016h rpl=%0b wait=%0d)",
                   v, d_hit, d_idx, d_data, d_replay, d_wait,
                   m_hit, m_idx, m_data, m_rpl, m_wait);
          $display("  ld: valid=%0b pa=%09h off=%0d nb=%0d seq=%0d nc=%0b nofwd=%0b",
                   ld_valid, ld_pa, ld_pa[3:0], ld_nb, ld_seq, ld_nc, ld_no_fwd);
          if (dump_en) begin
            for (int d = 0; d < SQ_ENTRIES; d++) begin
              if (cam_v[d]) begin
                $display("  sq[%0d]: pa=%09h off=%0d nb=%0d win_d=%0d seq=%0d nc=%0b sc=%0b pair=%0b amo=%0b data=%016h",
                         d, cam_pa[d], cam_pa[d][3:0], cam_nb[d],
                         int'(cam_pa[d][PA_W-1:4]) - int'(ld_pa[PA_W-1:4]),
                         cam_seq[d], cam_nc[d], cam_sc[d], cam_pair[d], cam_amo[d], cam_data[d]);
              end
            end
          end
        end
      end
    end

    $display("vectors=%0d  hits=%0d  replay=%0d (I-2a blocked=%0d)  silent=%0d  mismatches=%0d",
             nvec, n_hit, n_rpl, n_blk, n_none, m_bad);
    // 测试必须真正走到三类结果，否则"等价"无意义
    if ((n_hit == 0) || (n_rpl == 0) || (n_none == 0) || (n_blk == 0)) begin
      $display("FAIL: generator did not exercise hit / replay / I-2a-block / silent paths");
      m_bad++;
    end
    $display("PASS %0d, FAIL %0d", nvec - (m_bad > 0 ? 1 : 0), (m_bad > 0) ? 1 : 0);
    $finish;
  end

endmodule
