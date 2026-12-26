// tb_st_fwd.sv — openpif_st_fwd 定向单元 TB
//
// 覆盖：同地址整覆盖、部分覆盖 replay、跨 store 拆分 replay、更年轻 store 不转发、
//       nc store 不转发；sc store 不转发但强制 replay（等写回后重读）、
//       不同 16 B 窗口不匹配、多候选取最年轻覆盖项、
//       nc load 不查询、无候选时既不命中也不 replay、FP load（no_fwd）只 replay 不转发、
//       跨 16 B 窗口 load 的字节掩码（B-13）：相邻窗口内的 store 必须参与 overlap
//       判定（replay），不能因 `[15:0]` 截断而误判"完全覆盖"（错转发/丢 replay）。
`timescale 1ns/1ps

module tb_st_fwd;
  import openpif_params_pkg::*;
  import openpif_lsu_pkg::*;

  int pass_cnt = 0;
  int fail_cnt = 0;

  task automatic check(input bit cond, input string msg);
    if (cond) pass_cnt++;
    else begin fail_cnt++; $display("FAIL: %s", msg); end
  endtask

  // ---- DUT 端口 ----
  logic                    ld_valid = 1'b0;
  logic [PA_W-1:0]         ld_pa = '0;
  logic [3:0]              ld_nbytes = 4'd0;
  logic [SEQ_W-1:0]        ld_seq = '0;
  logic                    ld_nc = 1'b0;
  logic                    ld_no_fwd = 1'b0;

  logic [SQ_ENTRIES-1:0]            cam_v = '0;
  logic [SQ_ENTRIES-1:0][PA_W-1:0]  cam_pa = '0;
  logic [SQ_ENTRIES-1:0][63:0]      cam_data = '0;
  // I-110：CAM 的访问字节数（5 bit；成对 store = 2×元素，最大 16）与 pair 标志
  logic [SQ_ENTRIES-1:0][4:0]       cam_nbytes = '0;
  logic [SQ_ENTRIES-1:0]            cam_pair = '0;
  logic [SQ_ENTRIES-1:0][SEQ_W-1:0] cam_seq = '0;
  logic [SQ_ENTRIES-1:0]            cam_nc = '0;
  logic [SQ_ENTRIES-1:0]            cam_sc = '0;

  logic                    fwd_hit;
  logic [63:0]             fwd_data;
  logic [SQ_W-1:0]         fwd_idx;
  logic                    replay;
  logic [SQ_W-1:0]         replay_idx;

  openpif_st_fwd dut (
      .ld_valid_i       (ld_valid),
      .ld_pa_i          (ld_pa),
      .ld_nbytes_i      (ld_nbytes),
      .ld_seq_i         (ld_seq),
      .ld_nc_i          (ld_nc),
      .ld_no_fwd_i      (ld_no_fwd),
      .sq_valid_i       (cam_v),
      .sq_pa_i          (cam_pa),
      .sq_data_i        (cam_data),
      .sq_nbytes_i      (cam_nbytes),
      .sq_pair_i        (cam_pair),
      .sq_seq_i         (cam_seq),
      .sq_nc_i          (cam_nc),
      .sq_sc_i          (cam_sc),
      .fwd_hit_o        (fwd_hit),
      .fwd_data_o       (fwd_data),
      .fwd_idx_o        (fwd_idx),
      .replay_o         (replay),
      .replay_wait_idx_o(replay_idx)
  );

  // 字节图案：地址 -> 数据，store/load 期望值共用
  function automatic logic [63:0] pat(input logic [PA_W-1:0] pa);
    logic [63:0] d;
    d = '0;
    for (int j = 0; j < 8; j++) begin
      d[j*8 +: 8] = 10'(pa[7:0] + 10'(j)) ^ 8'h5A;
    end
    pat = d;
  endfunction

  task automatic clr_store(input int idx);
    cam_v[idx]    = 1'b0;
    cam_pa[idx]   = '0;
    cam_data[idx] = '0;
    cam_nbytes[idx] = '0;
    cam_pair[idx]   = 1'b0;
    cam_seq[idx]  = '0;
    cam_nc[idx]   = 1'b0;
    cam_sc[idx]   = 1'b0;
  endtask

  task automatic set_store(input int idx, input logic [PA_W-1:0] pa, input logic [1:0] size,
                           input logic [SEQ_W-1:0] seq, input logic nc, input logic sc);
    cam_v[idx]    = 1'b1;
    cam_pa[idx]   = pa;
    cam_data[idx] = pat(pa);
    cam_nbytes[idx] = 5'(lsu_size_bytes(size));
    cam_pair[idx]   = 1'b0;
    cam_seq[idx]  = seq;
    cam_nc[idx]   = nc;
    cam_sc[idx]   = sc;
  endtask

  // I-110 成对 store（`sdd/swd`）：范围 = 2×元素，且**永不转发**（数据分在 data/data2）
  task automatic set_pair_store(input int idx, input logic [PA_W-1:0] pa,
                                input logic [1:0] size, input logic [SEQ_W-1:0] seq,
                                input logic nc, input logic sc);
    cam_v[idx]      = 1'b1;
    cam_pa[idx]     = pa;
    cam_data[idx]   = pat(pa);
    cam_nbytes[idx] = 5'(lsu_size_bytes(size)) << 1;
    cam_pair[idx]   = 1'b1;
    cam_seq[idx]    = seq;
    cam_nc[idx]     = nc;
    cam_sc[idx]     = sc;
  endtask

  task automatic set_load(input logic [PA_W-1:0] pa, input logic [3:0] nbytes,
                          input logic [SEQ_W-1:0] seq, input logic nc,
                          input logic no_fwd = 1'b0);
    ld_valid  = 1'b1;
    ld_pa     = pa;
    ld_nbytes = nbytes;
    ld_seq    = seq;
    ld_nc     = nc;
    ld_no_fwd = no_fwd;
  endtask

  task automatic clear_all();
    for (int i = 0; i < SQ_ENTRIES; i++) begin
      clr_store(i);
    end
    ld_valid  = 1'b0;
    ld_pa     = '0;
    ld_nbytes = 4'd0;
    ld_seq    = '0;
    ld_nc     = 1'b0;
    ld_no_fwd = 1'b0;
  endtask

  initial begin
    clear_all();
    #1;

    // ---- 1) 同地址 8B store -> 8B load：命中 -------------------------------
    set_store(0, PA_W'(40'h1000), 2'd3, 10'(90), 1'b0, 1'b0);
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b0);
    #1;
    check(fwd_hit, "8B store fully covers 8B load");
    check(fwd_idx == SQ_W'(0), "hit idx 0");
    check(fwd_data == pat(PA_W'(40'h1000)), "forwarded data = store bytes");
    check(!replay, "no replay when covered");

    // ---- 2) 8B store -> 4B load @+4：命中且取高 4 字节 ---------------------
    set_load(PA_W'(40'h1004), 4'd4, 10'(100), 1'b0);
    #1;
    check(fwd_hit && !replay, "tail 4B covered by 8B store");
    check(fwd_data[31:0] == pat(PA_W'(40'h1004))[31:0], "data at +4");

    // ---- 3) 4B store -> 8B load：replay -----------------------------------
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd2, 10'(90), 1'b0, 1'b0);
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b0);
    #1;
    check(!fwd_hit, "4B store cannot cover 8B load");
    check(replay && replay_idx == SQ_W'(0), "replay waits for the covering store");

    // ---- 4) 两条 4B store 拼接：仍 replay（单条不覆盖）--------------------
    set_store(1, PA_W'(40'h1004), 2'd2, 10'(92), 1'b0, 1'b0);
    #1;
    check(!fwd_hit && replay, "two 4B stores still need replay (no byte merge)");
    check(replay_idx == SQ_W'(0), "replay target = oldest overlapping store");

    // ---- 5) 更年轻 store 不参与转发 ---------------------------------------
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd3, 10'(120), 1'b0, 1'b0);   // seq 120 > load 100 ⇒ 程序序更年轻
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b0);
    #1;
    check(!fwd_hit && !replay, "younger store ignored");

    // ---- 6) nc store 不转发也不 replay -----------------------------------
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd3, 10'(90), 1'b1, 1'b0);
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b0);
    #1;
    check(!fwd_hit && !replay, "nc store bypasses forwarding");

    // ---- 7) sc store 不转发，但**必须 replay** ---------------------------
    //   SC 的 SQ payload 是操作数，新值/成败在 LSU 覆盖表里 ⇒ 不能转发；
    //   但也不能"既无转发也无 replay"（那会直读 L1D 旧值：m2_amo 的
    //   `sc.d ; ld` 序列即此）。正确契约：不转发 + replay 等该 SC 项写回。
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd3, 10'(90), 1'b0, 1'b1);
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b0);
    #1;
    check(!fwd_hit && replay, "sc store never forwards but forces a replay");
    check(replay_idx == 8'(0), "sc replay waits the sc's own SQ entry");

    // ---- 8) 不同 16 B 窗口不匹配 -----------------------------------------
    clear_all();
    set_store(0, PA_W'(40'h1010), 2'd3, 10'(90), 1'b0, 1'b0);
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b0);
    #1;
    check(!fwd_hit && !replay, "different window ignored");

    // ---- 9) 单字节覆盖 ----------------------------------------------------
    clear_all();
    set_store(0, PA_W'(40'h1007), 2'd0, 10'(90), 1'b0, 1'b0);
    set_load(PA_W'(40'h1007), 4'd1, 10'(100), 1'b0);
    #1;
    check(fwd_hit && fwd_data[7:0] == pat(PA_W'(40'h1007))[7:0], "1B/1B forward");

    // ---- 10) 无候选 ------------------------------------------------------
    clear_all();
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b0);
    #1;
    check(!fwd_hit && !replay, "no store -> go to L1D");

    // ---- 11) nc load 不查询 ----------------------------------------------
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd3, 10'(90), 1'b0, 1'b0);
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b1);
    #1;
    check(!fwd_hit && !replay, "nc load bypasses CAM");

    // ---- 11b) I-93：nc load 与**更老同址**的 nc store → replay（不转发）-----
    //   nc store 的写要等它退休后经 nc 通路发 `WN`；nc load 直读总线若不等它，
    //   就会读到旧值（m5_axi_full tohost=0x30001 ERR_ORDER 的根因）。
    //   注：更激进的"nc 全覆盖转发/全序"会与 fence 的 `lq_all_done` 成环
    //   （MMU/ISA_BARRIER 实测死锁），本 wave 保守保留 replay。
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd3, 10'(90), 1'b1, 1'b0);
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b1);
    #1;
    check(!fwd_hit && replay, "nc load waits an older same-address nc store");
    check(replay_idx == 8'(0), "nc replay target is the older nc store");

    // ---- 11c) 不同地址 / 更年轻的 nc store 不产生等待 ---------------------
    clear_all();
    set_store(0, PA_W'(40'h1010), 2'd3, 10'(90), 1'b1, 1'b0);
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b1);
    #1;
    check(!fwd_hit && !replay, "nc load ignores a different-address nc store");
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd3, 10'(120), 1'b1, 1'b0);   // 更年轻
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b1);
    #1;
    check(!fwd_hit && !replay, "nc load ignores a younger nc store");

    // ---- 11d) nc load 部分重叠也要等（字节粒度）--------------------------
    clear_all();
    set_store(0, PA_W'(40'h1004), 2'd2, 10'(90), 1'b1, 1'b0);   // 4 B @+4
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b1);
    #1;
    check(!fwd_hit && replay && replay_idx == 8'(0),
          "nc load waits a partially overlapping nc store (partial cover cannot forward)");

    // ---- 11e) 前一个 16 B 窗口的跨窗 store 溢出到本窗口：必须 replay --------
    //   形状（I-100b 实测）：`sd 0x…0FFE, 8 B`（窗口 w-1，溢出 6 B 到窗口 w）
    //   之后，一个落在窗口 w 的 load。旧实现只比"同窗口 / 后一窗口"，这类项被
    //   完全漏掉 ⇒ load 直读 L1D，而 store 的第二拍（溢出字节）还没 drain ⇒
    //   读到旧值。契约：不转发、replay 等该 store 的 wb_ack。
    clear_all();
    set_store(0, PA_W'(40'h0FFE), 2'd3, 10'(90), 1'b0, 1'b0);   // 8 B @0x0FFE
    set_load(PA_W'(40'h1000), 4'd6, 10'(100), 1'b0);
    #1;
    check(!fwd_hit && replay && replay_idx == 8'(0),
          "load waits a cross-window store spilling in from the previous window");
    // 不溢出的前窗口 store（4 B @0x0FF0）不参与：既不转发也不 replay
    clear_all();
    set_store(0, PA_W'(40'h0FF0), 2'd2, 10'(90), 1'b0, 1'b0);
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b0);
    #1;
    check(!fwd_hit && !replay, "non-spilling previous-window store is ignored");
    // 更年轻的跨窗 store 同样不参与（年龄门）
    clear_all();
    set_store(0, PA_W'(40'h0FFE), 2'd3, 10'(120), 1'b0, 1'b0);
    set_load(PA_W'(40'h1000), 4'd6, 10'(100), 1'b0);
    #1;
    check(!fwd_hit && !replay, "younger cross-window store is ignored");
    // 前窗口的**nc** store 不得影响 cacheable load（域隔离仍成立）
    clear_all();
    set_store(0, PA_W'(40'h0FFE), 2'd3, 10'(90), 1'b1, 1'b0);
    set_load(PA_W'(40'h1000), 4'd6, 10'(100), 1'b0);
    #1;
    check(!fwd_hit && !replay, "previous-window nc store does not stall a cacheable load");

    // ---- 12) 多候选取最年轻的覆盖项（年龄用程序序 seq） --------------------------------------
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd2, 10'(80), 1'b0, 1'b0);   // 4B @0
    set_store(1, PA_W'(40'h1000), 2'd3, 10'(95), 1'b0, 1'b0);   // 8B @0（更新）
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b0);
    #1;
    check(fwd_hit && fwd_idx == SQ_W'(1), "youngest covering store wins");
    // 若 load 只需低 4B，两条都覆盖，仍应选最年轻（idx 1）
    set_load(PA_W'(40'h1000), 4'd4, 10'(100), 1'b0);
    #1;
    check(fwd_hit && fwd_idx == SQ_W'(1), "still youngest for partial-size load");

    // ---- 13) FP load（no_fwd）：完全覆盖也不转发，改判 replay ------------
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd2, 10'(80), 1'b0, 1'b0);   // 4B @0
    set_store(1, PA_W'(40'h1000), 2'd3, 10'(95), 1'b0, 1'b0);   // 8B @0（更新）
    set_load(PA_W'(40'h1000), 4'd4, 10'(100), 1'b0, 1'b1);
    #1;
    check(!fwd_hit, "FP load never forwards (covered)");
    check(replay && replay_idx == SQ_W'(1),
          "FP load replays behind the youngest covering store");

    // ---- 14) FP load 部分重叠：replay 目标是最老重叠项 -------------------
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd2, 10'(80), 1'b0, 1'b0);   // 4B @0
    set_store(1, PA_W'(40'h1004), 2'd2, 10'(95), 1'b0, 1'b0);   // 4B @4
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b0, 1'b1);
    #1;
    check(!fwd_hit && replay && replay_idx == SQ_W'(0),
          "FP load partial overlap replays on the oldest store");

    // ---- 15) FP load 无重叠：不 replay，直接走 L1D ----------------------
    clear_all();
    set_store(0, PA_W'(40'h1010), 2'd3, 10'(80), 1'b0, 1'b0);
    set_load(PA_W'(40'h1000), 4'd4, 10'(100), 1'b0, 1'b1);
    #1;
    check(!fwd_hit && !replay, "FP load without overlap goes to L1D");

    // ---- 16) FP load + nc store：nc 不参与，仍不转发不 replay ------------
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd3, 10'(80), 1'b1, 1'b0);
    set_load(PA_W'(40'h1000), 4'd4, 10'(100), 1'b0, 1'b1);
    #1;
    check(!fwd_hit && !replay, "FP load ignores nc store");

    // =================================================================
    // B-13) 跨 16 B 窗口 load 的掩码/数据窗口
    //   load 8B @off=14 覆盖字节 14..21：其中 16..21 落在相邻的 16 B 窗口。
    //   旧实现把掩码截到 `[15:0]`，只看得到 bit14/15，于是 2 B store 就被当成
    //   "完全覆盖"，并把 st_win 截到 128 bit（高 6 字节为 0）转发出去。
    // =================================================================

    // 17) 跨窗口 load + 同窗口 2 B store：必须 replay，不得转发
    clear_all();
    set_store(0, PA_W'(40'h100E), 2'd1, 10'(90), 1'b0, 1'b0);   // 2B @off=14
    set_load(PA_W'(40'h100E), 4'd8, 10'(100), 1'b0);
    #1;
    check(!fwd_hit, "B-13 cross-window load not 'covered' by a 2B same-window store");
    check(replay && replay_idx == SQ_W'(0), "B-13 cross-window load replays behind it");

    // 18) 跨窗口 load + 相邻窗口内的 store：也必须 replay（旧实现完全不匹配）
    clear_all();
    set_store(0, PA_W'(40'h1010), 2'd1, 10'(90), 1'b0, 1'b0);   // 2B @窗口+1 的 off=0
    set_load(PA_W'(40'h100E), 4'd8, 10'(100), 1'b0);
    #1;
    check(!fwd_hit, "B-13 adjacent-window store is not a forwarding candidate");
    check(replay && replay_idx == SQ_W'(0),
          "B-13 adjacent-window store still forces replay (no stale L1D read)");

    // 19) 相邻窗口里不相交的 store：既不转发也不 replay
    clear_all();
    set_store(0, PA_W'(40'h1016), 2'd1, 10'(90), 1'b0, 1'b0);   // 2B @窗口+1 的 off=6
    set_load(PA_W'(40'h100E), 4'd8, 10'(100), 1'b0);
    #1;
    check(!fwd_hit && !replay, "B-13 non-overlapping adjacent-window store ignored");

    // 20) 单条跨窗 8 B store 完全覆盖跨窗 8 B load：转发数据必须是完整 8 字节
    clear_all();
    set_store(0, PA_W'(40'h100E), 2'd3, 10'(90), 1'b0, 1'b0);   // 8B @off=14
    set_load(PA_W'(40'h100E), 4'd8, 10'(100), 1'b0);
    #1;
    check(fwd_hit && fwd_idx == SQ_W'(0), "B-13 crossing store covers crossing load");
    check(fwd_data == pat(PA_W'(40'h100E)),
          "B-13 forwarded bytes 16..21 not truncated to the first 16B window");

    // 21) 两条各自部分覆盖的 store（跨窗口拼接）：必须 replay
    clear_all();
    set_store(0, PA_W'(40'h100E), 2'd2, 10'(80), 1'b0, 1'b0);   // 4B @off=14 -> 14..17
    set_store(1, PA_W'(40'h1012), 2'd2, 10'(90), 1'b0, 1'b0);   // 4B @窗口+1 off=2 -> 18..21
    set_load(PA_W'(40'h100E), 4'd8, 10'(100), 1'b0);
    #1;
    check(!fwd_hit, "B-13 two partial stores never forward (byte merge not allowed)");
    check(replay && replay_idx == SQ_W'(0),
          "B-13 stitching case replays on the oldest overlapping store");

    // =================================================================
    // O-01) 程序序优先：更年轻的更老 store 必须压过更老的覆盖项
    //   load 8B @0x1000 同时被"更老的 8B 全窗口 store"和"更年轻的 4B store"
    //   覆盖。旧实现只选"最年轻的**完全覆盖**项"，于是转发更老那条的数据，
    //   重叠的 4 字节是**旧值**（stale）。正确做法：更年轻的重叠项存在时不得
    //   转发，必须 replay 到它写回。
    // =================================================================

    // 22) 老覆盖项 + 更年轻部分重叠：不得转发，replay 等更年轻那条
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd3, 10'(80), 1'b0, 1'b0);   // 8B @0x1000（更老，全覆盖）
    set_store(1, PA_W'(40'h1004), 2'd2, 10'(95), 1'b0, 1'b0);   // 4B @0x1004（更年轻，部分）
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b0);
    #1;
    check(!fwd_hit, "O-01 younger partial store blocks the older full cover");
    check(replay && replay_idx == SQ_W'(1), "O-01 replay waits for the younger partial store");

    // 23) 老覆盖项 + 两条更年轻部分项：同样 replay，等最年轻的阻塞项
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd3, 10'(80), 1'b0, 1'b0);   // 8B 全覆盖（最老）
    set_store(1, PA_W'(40'h1000), 2'd2, 10'(88), 1'b0, 1'b0);   // 4B @+0
    set_store(2, PA_W'(40'h1004), 2'd2, 10'(92), 1'b0, 1'b0);   // 4B @+4（最年轻）
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b0);
    #1;
    check(!fwd_hit, "O-01 two younger partials also block forwarding");
    check(replay && replay_idx == SQ_W'(2),
          "O-01 replay waits for the youngest blocking store");

    // 24) 更年轻但落在别的 16 B 窗口：不重叠，不影响转发
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd3, 10'(80), 1'b0, 1'b0);   // 8B 全覆盖
    set_store(1, PA_W'(40'h1010), 2'd3, 10'(95), 1'b0, 1'b0);   // 更年轻，另一个窗口
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b0);
    #1;
    check(fwd_hit && fwd_idx == SQ_W'(0), "O-01 younger store in another window is irrelevant");
    check(fwd_data == pat(PA_W'(40'h1000)), "O-01 forward unaffected by another window");
    check(!replay, "O-01 no replay for a non-overlapping younger store");

    // 25) 更年轻但同窗口不重叠（load 字节 0..7，store 在 8..11）：不影响转发
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd3, 10'(80), 1'b0, 1'b0);   // 8B 全覆盖
    set_store(1, PA_W'(40'h1008), 2'd2, 10'(95), 1'b0, 1'b0);   // 同窗口、字节 8..11
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b0);
    #1;
    check(fwd_hit && fwd_idx == SQ_W'(0), "O-01 same-window non-overlap does not block");
    check(!replay, "O-01 no replay for same-window non-overlap");

    // 26) 与 load 重叠但比 load 更年轻：既不阻塞也不参与（语义不变）
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd3, 10'(80), 1'b0, 1'b0);   // 8B 全覆盖
    set_store(1, PA_W'(40'h1004), 2'd2, 10'(120), 1'b0, 1'b0);  // 比 load(100) 更年轻
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b0);
    #1;
    check(fwd_hit && fwd_idx == SQ_W'(0), "O-01 younger-than-load store never blocks");
    check(!replay, "O-01 younger-than-load store does not force replay");

    // =================================================================
    // I-30 回归：年龄只看程序序 seq，与 SQ 索引/到达先后无关
    //   seq 由 LSU 顶层按 ROB 头扩展生成（程序序）。同地址两条 store 中 seq 小
    //   的更老、seq 大的更新；命中项必须是 seq 最大的覆盖项。旧实现用"到达
    //   LSU 的序号"做年龄，更老的 store 因操作数晚就绪后到时会被当成更新值
    //   （RTL 实测 load 得到 0x80004dcc 而非 0x80004b24）。
    // =================================================================

    // 27) 更新的 store 在 idx0：命中 idx0（seq 53 > 50）
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd3, 10'(53), 1'b0, 1'b0);
    set_store(1, PA_W'(40'h1000), 2'd3, 10'(50), 1'b0, 1'b0);
    set_load(PA_W'(40'h1000), 4'd8, 10'(59), 1'b0);
    #1;
    check(fwd_hit && fwd_idx == SQ_W'(0), "I-30 youngest program-seq store wins");

    // 28) 交换索引：仍选 seq 53（idx1）
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd3, 10'(50), 1'b0, 1'b0);
    set_store(1, PA_W'(40'h1000), 2'd3, 10'(53), 1'b0, 1'b0);
    set_load(PA_W'(40'h1000), 4'd8, 10'(59), 1'b0);
    #1;
    check(fwd_hit && fwd_idx == SQ_W'(1), "I-30 program-seq order independent of SQ index");

    // ---- 11f) I-110 成对 store（`sdd/swd`）：范围 = 整对，且**永不转发** ------
    //   (a) 与**高半**重叠的 8 B load：必须 replay（旧实现只看 size 的 8 B 范围，
    //       这条 load 会漏判 → 直读 L1D 旧值）
    //   (b) 完全落在低半的 8 B load：也不转发（data/data2 分在两条总线上），replay
    //   (c) `swd`（元素 W）：整对 8 B，落在高 4 B 的 load 同样 replay
    clear_all();
    set_pair_store(0, PA_W'(40'h1000), 2'd3, 10'(90), 1'b0, 1'b0);   // sdd @0x1000
    set_load(PA_W'(40'h1008), 4'd8, 10'(100), 1'b0);
    #1;
    check(!fwd_hit && replay && replay_idx == 8'(0),
          "I-110: load overlapping the pair store's HIGH half must replay");
    clear_all();
    set_pair_store(0, PA_W'(40'h1000), 2'd3, 10'(90), 1'b0, 1'b0);
    set_load(PA_W'(40'h1000), 4'd8, 10'(100), 1'b0);
    #1;
    check(!fwd_hit && replay, "I-110: pair store never forwards (even the low half)");
    clear_all();
    set_pair_store(0, PA_W'(40'h1000), 2'd2, 10'(90), 1'b0, 1'b0);   // swd @0x1000（8 B）
    set_load(PA_W'(40'h1004), 4'd4, 10'(100), 1'b0);
    #1;
    check(!fwd_hit && replay, "I-110: swd covers 8 B (high 4 B load replays)");
    //   (d) 更年轻的成对 store 不参与（程序序）
    clear_all();
    set_pair_store(0, PA_W'(40'h1000), 2'd3, 10'(120), 1'b0, 1'b0);   // 更年轻
    set_load(PA_W'(40'h1008), 4'd8, 10'(100), 1'b0);
    #1;
    check(!fwd_hit && !replay, "I-110: younger pair store is ignored");

    // =================================================================
    // I-172 回归：存储队列项的滞留距离可以超过 ROB 深度
    //   ROB 只有 256 项，但在飞 tag 距离 < 256 **只对未退休项成立**；committed
    //   但尚未 drain 的 store 项会带着发射时冻结的 seq 留在 SQ 里，而 ROB head
    //   继续前进。CoreMark i1 实测：store（pc=0x80000618、seq 差 569 条）仍在
    //   SQ，load（pc=0x8000022a）因模差 569 落在"更年轻"半区被判掉转发，直读
    //   L1D 旧值 0 ⇒ 首个架构分歧。
    //   因此老化比较的半窗必须覆盖"SQ 项滞留距离"，而不只是 ROB 深度。
    // 29) 真的更老（距离 517 > 旧 512 半窗）必须转发
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd3, SEQ_W'(5), 1'b0, 1'b0);
    set_load(PA_W'(40'h1000), 4'd8, SEQ_W'(522), 1'b0);
    #1;
    check(fwd_hit && fwd_idx == SQ_W'(0),
          "I-172: store 517 program-order positions behind still forwards");

    // 30) 真的更年轻（同样距离 517）仍然不转发：加宽窗口不能变成"无条件转发"
    clear_all();
    set_store(0, PA_W'(40'h1000), 2'd3, SEQ_W'(522), 1'b0, 1'b0);
    set_load(PA_W'(40'h1000), 4'd8, SEQ_W'(5), 1'b0);
    #1;
    check(!fwd_hit && !replay,
          "I-172: truly younger store at distance 517 is still ignored");

    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    $finish;
  end

endmodule
