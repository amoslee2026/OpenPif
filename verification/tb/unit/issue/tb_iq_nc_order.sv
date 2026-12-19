// tb_iq_nc_order.sv — I-74：MEM 双 lane 的 nc 同拍仲裁单元 TB
//
// 被测
//   `openpif_iq_part`（MEM 分区参数，STORE_ORDER=1）+ `openpif_issue_nc_arb`
//   + 一个按 LSU 语义写的**行为模型**：nc 通路一次只受理一笔（`nc_gate` 期间
//   所有新发射被拒；同拍两条 nc 只有 lane0 的请求被受理，lane1 **静默丢弃**）。
//
// 判据（必须全部成立）
//   1) 同拍两条候选都是 nc 时，只有更老的 lane0 进 LSU；更年轻的 lane1 下一拍
//      作为 lane0 再发 —— 于是两笔都完成（done[]），没有一笔被丢（n_drop==0）。
//   2) nc store 连发（推测执行里的"nc store 循环"）时也不会丢项：所有 dispatch
//      过的 mem op 都完成（更老的 nc load 不会被饿死）。
//   3) **不过度阻塞**：两条 cacheable op 同拍仍然两条都进 LSU（保持 2 mem/cycle）；
//      一条 nc + 一条 cacheable 也同拍都进（nc 单笔在途只约束"两条都是 nc"）。
//
// 变异检查：`MUT=no-nc-arb bash verification/tb/unit/issue/run.sh tb_iq_nc_order`
//   `-DTB_IQ_MUT_NO_NC_ARB` 把仲裁输出恒置 1（= 旧设计），本 TB 必须 FAIL
//   （T1/T2 会报 dropped），否则用例对判据没有鉴别力。
//
// 背景（I-74 实测）：m5_axi_full 的 rob39 `lwu a1,8(s0)` @0x8000009c 与更老的
//   `ld a0,0(s0)` @0x80000074 同拍被 MEM IQ 放行（两条都落 NC 页），LSU 的
//   `nc_req_v`/`ncld_pend_q` 单口只受理 lane0，lane1 既不发请求也不落保持项 ⇒
//   该 ROB 项永不完成，退休窗口卡死（retired 冻结 39，20000 拍不涨）。
//
// @spec-ref spec/design/microarch/backend.md §3.4（P6/P7 双 lane 选择）
// @spec-ref spec/design/microarch/memory.md §11（NC 单笔在途）
`timescale 1ns/1ps
module tb_iq_nc_order;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_issue_pkg::*;
  import openpif_mmu_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
    else $display("ok   %s", nm);
  endtask

  // ---------------------------------------------------------------------
  // DUT1：MEM IQ（与 openpif_iq 里 u_mem 同参数）
  // ---------------------------------------------------------------------
  logic [5:0]      disp_valid;
  iq_entry_t [5:0] disp_entry;
  iq_sb_t [5:0]    disp_sb;
  logic [5:0][0:0] disp_sel;
  logic [5:0][0:0] disp_pred;
  logic [5:0][2:0] disp_src_fp;
  logic [7:0][8:0] wake_tag;
  logic [7:0]      wake_ok;
  logic            wake_early_ok;   // I-173: 单 bit 同拍唤醒（= 本拍 w5 在写 PRF）
  logic            flush_valid;
  logic [7:0]      flush_tag;
  logic [6:0]      free_o;
  logic [1:0]      issue_valid;    // IQ grant（未门控）
  logic [1:0]      iq_ready;       // 送进 IQ 的 issue_ready（= LSU 确认 & 仲裁掩码）
  logic [1:0][7:0] issue_tag;
  iq_entry_t [1:0] issue_entry;
  logic [1:0][0:0] issue_sel;
  logic [1:0][0:0] issue_pred;

  openpif_iq_part #(.DEPTH(96), .AW(7), .RP(2),
                    .SEL_W(1), .SEL_EN(1'b0),
                    .SRC_FP_EN(1'b0), .STORE_ORDER(1'b1),
                    .EARLY_WAKE(1'b0)) dut (
      .clk_i           (clk),
      .rst_n           (rst_n),
      .disp_valid_i    (disp_valid),
      .disp_entry_i    (disp_entry),
      .disp_sb_i       (disp_sb),
      .disp_sel_i      (disp_sel),
      .disp_pred_i     (disp_pred),
      .disp_src_fp_i   (disp_src_fp),
      .wake_tag_i      (wake_tag),
      .wake_ok_i       (wake_ok),
      .wake_early_i    (wake_early_ok),   // I-173: 单 bit 同拍唤醒（只有 w5）
      .wake_e2_ok_i    (2'd0), .wake_e2_tag_i ('0),   // E2 前递源（本 TB 不开）
      .flush_valid_i   (flush_valid),
      .flush_tag_i     (flush_tag),
      .free_o          (free_o),
      .issue_valid_o   (issue_valid),
      .issue_ready_i   (iq_ready),
      .issue_tag_o     (issue_tag),
      .issue_entry_o   (issue_entry),
      .issue_sel_o     (issue_sel),
      .issue_pred_o    (issue_pred),
      .o_evt_lduse     ()
  );

  // ---------------------------------------------------------------------
  // DUT2：nc 同拍仲裁
  // ---------------------------------------------------------------------
  logic [63:0]           tgt [256];        // "PRF rs1"：base = 地址，imm = 0
  logic [PA_W-13:0]      sysmap_base [8];
  logic [PA_W-13:0]      sysmap_mask [8];
  pma_attr_t             sysmap_attr [8];
  logic [1:0][PA_W-13:0] sysmap_base_v, sysmap_mask_v;
  pma_attr_t [7:0]       sysmap_attr_v;
  logic [1:0][VA_W-1:0]  arb_base;
  logic                  lane1_ok;

  always_comb begin
    for (int s = 0; s < 8; s++) begin
      sysmap_base_v[s] = sysmap_base[s];
      sysmap_mask_v[s] = sysmap_mask[s];
      sysmap_attr_v[s] = sysmap_attr[s];
    end
  end

  // 真实设计里这是 PRF 的 rs1 读口（按 IQ 选中的 uop 取寄存器值）
  always_comb begin
    arb_base[0] = tgt[issue_tag[0]][VA_W-1:0];
    arb_base[1] = tgt[issue_tag[1]][VA_W-1:0];
  end

`ifdef TB_IQ_MUT_NO_NC_ARB
  // 变异体：等于旧设计（无仲裁），lane1 永不被压
  localparam bit MUT_NO_ARB = 1'b1;
`else
  localparam bit MUT_NO_ARB = 1'b0;
`endif

  openpif_issue_nc_arb u_arb (
      .issue_valid_i (issue_valid),
      .issue_uop_i   ({issue_entry[1], issue_entry[0]}),
      .base_i        (arb_base),
      .sysmap_base_i (sysmap_base_v),
      .sysmap_mask_i (sysmap_mask_v),
      .sysmap_attr_i (sysmap_attr_v),
      .issue_unc_i   (2'b00),
      .lane1_ok_o    (lane1_ok)
  );

  // ---------------------------------------------------------------------
  // LSU 行为模型（照 openpif_lsu 的 nc 通路语义）
  //   * nc_gate：有 nc 事务在途时新发射全拒（`new_ok` 里的 !nc_gate）
  //   * 同拍两条 nc：只受理 lane0（`nc_req_v` 优先 lane0，`ncld_pend_q` 只存一条），
  //     lane1 被静默丢弃（这正是 I-74 的缺陷形态；仲裁修好后它不会再发生）
  //   * cacheable op 当拍完成
  // ---------------------------------------------------------------------
  localparam int NC_LAT = 2;         // nc 事务占用拍数

  logic lsu_accept;                  // 本拍 LSU 能否收 op（对应 new_ok）
  logic nc_busy;
  int   nc_cnt;
  bit   done_flag [256];
  bit   is_nc [256];
  int   n_drop;

  always_comb begin
    lsu_accept  = !nc_busy;
    iq_ready[0] = lsu_accept;
    // 仲裁掩码与真实 core_top 同位置：只压更年轻的 lane1
    iq_ready[1] = lsu_accept && (MUT_NO_ARB ? 1'b1 : lane1_ok);
  end

  // 接受（IQ pop 与 LSU 收 op 同源：issue_valid & iq_ready）
  logic [1:0] accept;
  assign accept = issue_valid & iq_ready;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      nc_busy <= 1'b0;
      nc_cnt  <= 0;
      n_drop  <= 0;
    end else begin
      // nc 事务在途计时
      if (nc_busy) begin
        nc_cnt <= nc_cnt - 1;
        if (nc_cnt == 1) nc_busy <= 1'b0;
      end

      // 受理与完成
      for (int l = 0; l < 2; l++) begin
        if (accept[l]) begin
          if (is_nc[issue_tag[l]]) begin
            if (!nc_busy) begin
              nc_busy <= 1'b1;
              nc_cnt  <= NC_LAT;
            end
            done_flag[issue_tag[l]] <= 1'b1;
          end else begin
            done_flag[issue_tag[l]] <= 1'b1;   // cacheable：当拍完成
          end
        end
      end

      // 同拍两条 nc：LSU 只有一套 nc 请求口 → lane1 静默丢弃（I-74）
      if (!nc_busy && accept[0] && accept[1] &&
          is_nc[issue_tag[0]] && is_nc[issue_tag[1]]) begin
        done_flag[issue_tag[1]] <= 1'b0;
        n_drop                  <= n_drop + 1;
      end
    end
  end

  // ---------------------------------------------------------------------
  // 激励辅助
  // ---------------------------------------------------------------------
  function automatic iq_entry_t mk(input logic [7:0] tag, input logic is_store,
                                   input logic [63:0] addr);
    iq_entry_t e;
    e = '0;
    e.valid     = 1'b1;
    e.rob_tag   = tag;
    e.fu        = 4'(FU_LSU);
    e.is_store  = is_store;
    e.is_load   = !is_store;
    e.src_ready = 3'b111;      // 源全部就绪，发射不受操作数影响
    e.mem_size  = 2'd3;
    e.imm       = 64'd0;       // 地址完全由"PRF"基址给出
    tgt[tag]    = addr;
    return e;
  endfunction

  task automatic idle();
    disp_valid    = '0;
    disp_entry    = '0;
    wake_ok       = '0;
    wake_tag      = '0;
    wake_early_ok = 1'b0;
    flush_valid   = 1'b0;
    flush_tag     = '0;
    @(negedge clk);
  endtask

  task automatic flush_all();
    disp_valid = '0; wake_ok = '0;
    flush_valid = 1'b1; flush_tag = 8'd255;
    @(negedge clk);
    flush_valid = 1'b0;
    @(negedge clk);
  endtask

  // sysmap：0x8000_0000 的 4 KB 页 cacheable（seg0，优先级最高）；其余地址无段
  // 命中 ⇒ 默认 Device（so=1 ⇒ nc=1），与 m5_axi_full 的 NC 窗口同一语义。
  task automatic init_sysmap();
    for (int s = 0; s < 8; s++) begin
      sysmap_base[s] = '0;
      sysmap_mask[s] = '1;       // 全 don't-care（不参与比较）
      sysmap_attr[s] = '0;
    end
    sysmap_base[0] = PA_W'(64'h8000_0000) >> 12;
    sysmap_mask[0] = '0;
    sysmap_attr[0] = pma_attr_t'('0);
    sysmap_attr[0].c  = 1'b1;
    sysmap_attr[0].so = 1'b0;
    sysmap_attr[0].r  = 1'b1;
    sysmap_attr[0].w  = 1'b1;
    sysmap_attr[0].x  = 1'b1;
    sysmap_attr[0].idempotent = 1'b1;
  endtask

  // dispatch 两个 mem op（lane0 = 更老的 tag，lane1 = 更年轻的 tag）
  task automatic disp2(input logic [7:0] t0, input logic st0, input logic [63:0] a0,
                       input logic [7:0] t1, input logic st1, input logic [63:0] a1);
    disp_valid[0] = 1'b1; disp_entry[0] = mk(t0, st0, a0);
    disp_valid[1] = 1'b1; disp_entry[1] = mk(t1, st1, a1);
    @(negedge clk);
    disp_valid = '0;
    // seg0（0x8000_0000 + 4 KB）以外的地址都无段命中 ⇒ Device ⇒ nc
    is_nc[t0]  = !((a0 >= 64'h8000_0000) && (a0 < 64'h8000_1000));
    is_nc[t1]  = !((a1 >= 64'h8000_0000) && (a1 < 64'h8000_1000));
  endtask

  // ---------------------------------------------------------------------
  // 主流程
  // ---------------------------------------------------------------------
  initial begin
    disp_valid    = '0;
    disp_entry    = '0;
    disp_sb       = '0;
    disp_sel      = '0;
    disp_pred     = '0;
    disp_src_fp   = '0;
    wake_tag      = '0;
    wake_ok       = '0;
    wake_early_ok = 1'b0;
    flush_valid   = 1'b0;
    flush_tag     = '0;
    for (int i = 0; i < 256; i++) begin
      tgt[i]       = '0;
      done_flag[i] = 1'b0;
      is_nc[i]     = 1'b0;
    end
    init_sysmap();

    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // ---- T1：同拍一对 nc（更老的 load + 更年轻的 store）---------------------
    flush_all();
    disp2(8'd10, 1'b0, 64'h8000_2000,     // 更老：nc load（I-74 的 ROB head 形态）
          8'd11, 1'b1, 64'h8000_2010);    // 更年轻：nc store
    chk(accept == 2'b01, "T1: only the older nc lane0 enters the LSU this cycle");
    chk(!done_flag[8'd11], "T1: younger nc store not dropped, still queued");
    repeat (18) @(negedge clk);
    chk(n_drop == 0, "T1: no nc uop dropped (same-cycle nc pair arbitrated)");
    chk(done_flag[8'd10], "T1: older nc load completes");
    chk(done_flag[8'd11], "T1: younger nc store completes on the next slot");

    // ---- T2：nc store 连发（推测执行的 nc store 循环）------------------------
    flush_all();
    for (int k = 0; k < 8; k++) begin
      disp2(8'(8'd20 + k), 1'b1, 64'h8000_2020 + 64'(k * 8),
            8'(8'd40 + k), 1'b1, 64'h8000_2060 + 64'(k * 8));
      repeat (2) @(negedge clk);
      idle();
    end
    repeat (40) @(negedge clk);
    chk(n_drop == 0, "T2: nc store burst never drops a uop");
    begin
      automatic bit all_done = 1'b1;
      for (int k = 0; k < 8; k++) begin
        if (!done_flag[8'(8'd20 + k)] || !done_flag[8'(8'd40 + k)]) all_done = 1'b0;
      end
      chk(all_done, "T2: every uop of the nc store burst completes");
    end

    // ---- T3：不过度阻塞 —— 两条 cacheable 同拍都进 LSU ----------------------
    flush_all();
    disp2(8'd60, 1'b0, 64'h8000_0000,     // cacheable（seg0）
          8'd61, 1'b0, 64'h8000_0008);
    chk(accept == 2'b11,
        "T3: two cacheable mem ops still issue in the same cycle (2 mem/cycle kept)");

    // ---- T4：一条 nc + 一条 cacheable 同拍都进 -----------------------------
    flush_all();
    disp2(8'd70, 1'b0, 64'h8000_2000,     // nc
          8'd71, 1'b0, 64'h8000_0000);    // cacheable
    chk(accept == 2'b11, "T4: nc + cacheable pair still issues together");

    repeat (8) @(negedge clk);
    $display("PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors != 0) $fatal(1, "tb_iq_nc_order failed");
    $finish;
  end

  // 看门狗：异常挂死时给诊断而不是静默超时
  initial begin
    repeat (4000) @(posedge clk);
    $display("FAIL watchdog: no progress (n_drop=%0d)", n_drop);
    $fatal(1, "tb_iq_nc_order timeout");
  end

endmodule
