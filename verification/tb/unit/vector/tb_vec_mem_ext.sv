// tb_vec_mem_ext.sv — `openpif_vec_mem_ext` 元素定序器单元 TB
//
// 覆盖（RVV 1.0 §7.2–§7.5）：五种访存形式 × 功能正确性 + fault/越界路径。
//   E1  unit-stride  load  e32：VA = base + k*EEW，字段恒 0
//   E2  strided       正步长 e32
//   E3  strided       负步长 e32（VA 按 64 bit 模运算回退）
//   E4  strided       零步长（全部元素同址）
//   E5  indexed-unordered（mop=01）：VA = base + off[k]（off 非单调）
//   E6  indexed-ordered  （mop=11）：与 E5 请求序同构（单飞串行 ⇒ 有序）
//   E7  unit-stride segment nf=1（2 字段）：VA = base + k*2*EEW + f*EEW
//   E8  strided segment    nf=2（3 字段）：VA = base + k*stride + f*EEW
//   E9  indexed segment    nf=1：VA = base + off[k] + f*EEW
//   E10 segment 掩码以整段为单位：v0=0b010 ⇒ 段 1 的 2 个字段都不发
//   E11 segment 的 vstart 是**段号**：vstart=1 ⇒ 从段 1 的字段 0 起
//   E12 非 FOF load fault（段 1 字段 1）：cause 13、vstart=1、其后不再发请求、
//       已回写的前序元素保持
//   E13 FOF fault 在 k=2：不陷入、vl_eff=2、vstart=2
//   E14 FOF fault 在 k=0：陷入（cause 13）、vl 不变、vstart=0
//   E15 FOF segment fault 在 k=1 字段 1：不陷入、vl_eff=1
//   E16 store segment fault 在 k=0：cause 15；wdata 旁带逐字段
//   E17 vl=0：不请求、直接完成
//   E18 vstart=vl：不请求、直接完成
//   E19 flush：当拍取消，不出 done/fault，回 idle 可再受理
//   E20 地址回绕：base 近 2^64 的正步长（64 bit 模）
//   E21 nf=7（NFIELDS=8）边界：字段号 0..7 完整走一遍
//
// 响应模型：每请求隔 rsp_dly 拍回；fault 按 (k,f) 注入；数据 = 可识别函数。
// @spec-ref RVV 1.0 §5.4/§7.2/§7.3/§7.4/§7.5
module tb_vec_mem_ext;
  logic clk = 1'b0;
  always #1 clk = ~clk;
  logic rst_n = 1'b0;

  localparam int MAXREQ = 256;

  logic        req_valid, req_ready, flush;
  logic        is_store, is_ffo, vm;
  logic [1:0]  mop;
  logic [2:0]  eew, nf;
  logic [127:0] v0;
  logic [7:0]  vl, vstart;
  logic [63:0] base_va, stride, idx_elem;
  logic [63:0] st_elem;

  // indexed 的偏移源：按 DUT 的当前段号 k 组合给出 vs2 元素（等价于接线后的
  // 「VR vs2 元素 k」组合读）。`idx_mode=0` 时恒 0（非 indexed 形式不用该口）。
  logic [63:0] idx_off [256];
  logic        idx_mode;
  always_comb idx_elem = idx_mode ? idx_off[elem_idx] : 64'd0;

  logic        elem_req_valid, elem_req_ready;
  logic [63:0] elem_va, elem_wdata;
  logic [3:0]  elem_nbytes;
  logic [7:0]  elem_idx;
  logic [2:0]  elem_field;
  logic        rsp_valid, rsp_fault;
  logic [63:0] rsp_data;
  logic        ld_elem_valid;
  logic [7:0]  ld_elem_idx;
  logic [2:0]  ld_elem_field;
  logic [63:0] ld_elem_data;
  logic        done, fault;
  logic [4:0]  fault_cause;
  logic [63:0] fault_tval;
  logic [7:0]  vstart_k, vl_eff;

  int n_pass = 0, n_fail = 0;
  task automatic chk(input bit c, input string m);
    if (c) n_pass++;
    else begin n_fail++; $display("FAIL: %s", m); end
  endtask

  openpif_vec_mem_ext dut (
      .clk(clk), .rst_n(rst_n), .flush_i(flush),
      .i_req_valid(req_valid), .o_req_ready(req_ready),
      .i_is_store(is_store), .i_is_ffo(is_ffo), .i_mop(mop), .i_eew(eew),
      .i_nf(nf), .i_vm(vm), .i_v0(v0), .i_vl(vl), .i_vstart(vstart),
      .i_base_va(base_va), .i_stride(stride), .i_idx_elem(idx_elem),
      .i_st_elem(st_elem),
      .o_elem_req_valid(elem_req_valid), .i_elem_req_ready(elem_req_ready),
      .o_elem_va(elem_va), .o_elem_nbytes(elem_nbytes),
      .o_elem_wdata(elem_wdata), .o_elem_idx(elem_idx),
      .o_elem_field(elem_field),
      .i_elem_rsp_valid(rsp_valid), .i_elem_rsp_data(rsp_data),
      .i_elem_rsp_fault(rsp_fault),
      .o_ld_elem_valid(ld_elem_valid), .o_ld_elem_idx(ld_elem_idx),
      .o_ld_elem_field(ld_elem_field), .o_ld_elem_data(ld_elem_data),
      .o_done(done), .o_fault(fault), .o_fault_cause(fault_cause),
      .o_fault_tval(fault_tval), .o_vstart_k(vstart_k), .o_vl_eff(vl_eff));

  // ---- 响应模型 ----------------------------------------------------------
  bit  fault_map [256][8];        // [段号][字段号]
  int  rsp_dly = 0;
  logic       pend_v;
  logic [7:0] pend_idx;
  logic [2:0] pend_f;
  logic       pend_flt;
  int         wait_cnt;
  logic [63:0] fd_data;
  assign fd_data = 64'hA000 + 64'(pend_idx) * 64'd256 + 64'(pend_f);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rsp_valid <= 1'b0; rsp_data <= '0; rsp_fault <= 1'b0;
      pend_v <= 1'b0; pend_idx <= '0; pend_f <= '0; pend_flt <= 1'b0;
      wait_cnt <= 0;
    end else begin
      rsp_valid <= 1'b0;
      if (elem_req_valid && elem_req_ready) begin
        pend_v   <= 1'b1;
        pend_idx <= elem_idx;
        pend_f   <= elem_field;
        pend_flt <= fault_map[elem_idx][elem_field];
        wait_cnt <= rsp_dly;
      end else if (pend_v) begin
        if (wait_cnt > 0) begin
          wait_cnt <= wait_cnt - 1;
        end else begin
          rsp_valid <= 1'b1;
          rsp_data  <= fd_data;
          rsp_fault <= pend_flt;
          pend_v    <= 1'b0;
        end
      end
    end
  end

  // ---- 请求/写回流日志（顺序可查）---------------------------------------
  logic [63:0] log_va [MAXREQ];
  logic [3:0]  log_nb [MAXREQ];
  logic [7:0]  log_ix [MAXREQ];
  logic [2:0]  log_f  [MAXREQ];
  logic [63:0] log_wd [MAXREQ];
  int nreq;
  int nld;
  logic [7:0]  log_ld_ix [MAXREQ];
  logic [2:0]  log_ld_f  [MAXREQ];
  logic [63:0] log_ld_d  [MAXREQ];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      nreq <= 0; nld <= 0;
    end else begin
      if (elem_req_valid && elem_req_ready && (nreq < MAXREQ)) begin
        log_va[nreq] <= elem_va;
        log_nb[nreq] <= elem_nbytes;
        log_ix[nreq] <= elem_idx;
        log_f[nreq]  <= elem_field;
        log_wd[nreq] <= elem_wdata;
        nreq <= nreq + 1;
      end
      if (ld_elem_valid && (nld < MAXREQ)) begin
        log_ld_ix[nld] <= ld_elem_idx;
        log_ld_f[nld]  <= ld_elem_field;
        log_ld_d[nld]  <= ld_elem_data;
        nld <= nld + 1;
      end
    end
  end

  // ---- 完成拍结果锁存 ----------------------------------------------------
  // done 是单拍组合脉冲，且完成拍之后总线即回 idle（fault/cause 组合失效）⇒
  // 在 done 的那一拍把结果锁进 res_*，供 run_mem 返回后断言。
  logic        res_fault;
  logic [4:0]  res_cause;
  logic [63:0] res_tval;
  logic [7:0]  res_vstart;
  logic [7:0]  res_vl;
  always @(posedge clk) begin
    if (rst_n && done) begin
      res_fault  = fault;
      res_cause  = fault_cause;
      res_tval   = fault_tval;
      res_vstart = vstart_k;
      res_vl     = vl_eff;
    end
  end

  // ---- 激励任务 ----------------------------------------------------------
  // 激励在 negedge 驱动（输入改变与 DUT 的 posedge 采样错开，避免同拍竞争）；
  // done 是单拍组合脉冲 ⇒ 在 posedge 后 #1（组合落定）再采。
  task automatic run_mem();
    // 等引擎空闲（上一条已回 idle）后再给一拍请求；输入在 negedge 改变。
    while (!req_ready) @(negedge clk);
    @(negedge clk);
    req_valid = 1'b1;
    @(negedge clk);
    req_valid = 1'b0;
    // done 是单拍**组合**脉冲 ⇒ 用 negedge 轮询（每个周期内必有一个 negedge 落在
    // done 高的那一拍；用 posedge+#1 轮询会漏掉 vl=0 / vstart=vl 的单拍完成）。
    while (!done) @(negedge clk);
    @(negedge clk);
  endtask

  // 发一组请求前清日志
  task automatic clear_log();
    nreq = 0; nld = 0;
    res_fault = 1'b0; res_cause = 5'd0; res_tval = 64'd0;
    res_vstart = 8'd0; res_vl = 8'd0;
    for (int k = 0; k < 256; k++) begin
      fault_map[k][0] = 1'b0; fault_map[k][1] = 1'b0; fault_map[k][2] = 1'b0;
      fault_map[k][3] = 1'b0; fault_map[k][4] = 1'b0; fault_map[k][5] = 1'b0;
      fault_map[k][6] = 1'b0; fault_map[k][7] = 1'b0;
    end
  endtask

  // 检查第 n 条请求的 (va, nb, k, f)
  task automatic chk_req(input int n, input logic [63:0] va, input int nb,
                         input int k, input int f, input string tag);
    if (n >= nreq) begin
      n_fail++; $display("FAIL: %s 请求数不足（第 %0d 条不存在）", tag, n);
      return;
    end
    if (log_va[n] !== va || log_nb[n] !== 4'(nb) || log_ix[n] !== 8'(k) ||
        log_f[n] !== 3'(f)) begin
      n_fail++;
      $display("FAIL: %s 第 %0d 条请求 va=%h(exp %h) nb=%0d(exp %0d) k=%0d(exp %0d) f=%0d(exp %0d)",
               tag, n, log_va[n], va, log_nb[n], nb, log_ix[n], k, log_f[n], f);
    end else begin
      n_pass++;
    end
  endtask

  initial begin
    flush = 0; req_valid = 0; is_store = 0; is_ffo = 0; vm = 1;
    mop = 2'b00; eew = 3'd2; nf = 3'd0; v0 = '0; vl = 8'd4; vstart = 8'd0;
    base_va = 64'h0000_0000_8000_2000; stride = 64'd0; idx_mode = 1'b0;
    st_elem = 64'd0; elem_req_ready = 1'b1; rsp_dly = 0;
    clear_log();
    #3 rst_n = 1;
    #2;

    // ---- E1 unit-stride e32 ---------------------------------------------
    clear_log();
    vl = 8'd4; eew = 3'd2;
    run_mem();
    chk(nreq == 4, "E1 请求数 = 4");
    for (int k = 0; k < 4; k++)
      chk_req(k, 64'h0000_0000_8000_2000 + 64'(k * 4), 4, k, 0, "E1");
    chk(nld == 4, "E1 load 写回 4 个元素");
    chk(!res_fault && res_vl == 8'd4, "E1 无 fault、vl_eff=vl");
    chk(log_ld_ix[3] == 8'd3 && log_ld_f[3] == 3'd0 &&
        log_ld_d[3] == 64'hA000 + 64'd3 * 64'd256, "E1 末元素写回旁带/数据");

    // ---- E2 strided 正步长 ----------------------------------------------
    clear_log();
    mop = 2'b10; stride = 64'd8; base_va = 64'h0000_0000_8000_3000;
    run_mem();
    for (int k = 0; k < 4; k++)
      chk_req(k, 64'h0000_0000_8000_3000 + 64'(k * 8), 4, k, 0, "E2");

    // ---- E3 strided 负步长 ----------------------------------------------
    clear_log();
    stride = 64'hFFFF_FFFF_FFFF_FFF8;   // -8
    run_mem();
    for (int k = 0; k < 4; k++)
      chk_req(k, 64'h0000_0000_8000_3000 - 64'(k * 8), 4, k, 0, "E3");

    // ---- E4 strided 零步长 ----------------------------------------------
    clear_log();
    stride = 64'd0;
    run_mem();
    chk(nreq == 4 && log_va[2] == 64'h0000_0000_8000_3000, "E4 零步长同址");

    // ---- E5/E6 indexed（无序/有序请求序同构）----------------------------
    begin
      idx_mode = 1'b1;
      idx_off[0] = 64'h100; idx_off[1] = 64'h20;
      idx_off[2] = 64'h0;   idx_off[3] = 64'h30;
      for (int form = 0; form < 2; form++) begin
        clear_log();
        mop = (form == 0) ? 2'b01 : 2'b11;
        base_va = 64'h0000_0000_8000_4000;
        run_mem();
        for (int k = 0; k < 4; k++)
          chk_req(k, 64'h0000_0000_8000_4000 + idx_off[k], 4, k, 0,
                  (form == 0) ? "E5" : "E6");
      end
      idx_mode = 1'b0;
    end

    // ---- E7 unit-stride segment nf=1（2 字段）--------------------------
    clear_log();
    mop = 2'b00; nf = 3'd1; eew = 3'd2; vl = 8'd3; base_va = 64'h0000_0000_8000_5000;
    run_mem();
    chk(nreq == 6, "E7 请求数 = vl*NFIELDS = 6");
    for (int k = 0; k < 3; k++)
      for (int f = 0; f < 2; f++)
        chk_req(k * 2 + f, 64'h0000_0000_8000_5000 + 64'(k * 8 + f * 4), 4, k, f, "E7");
    chk(nld == 6 && log_ld_ix[5] == 8'd2 && log_ld_f[5] == 3'd1, "E7 写回 (k,f) 旁带");

    // ---- E8 strided segment nf=2（3 字段）------------------------------
    clear_log();
    mop = 2'b10; nf = 3'd2; stride = 64'd16; vl = 8'd2;
    base_va = 64'h0000_0000_8000_6000;
    run_mem();
    chk(nreq == 6, "E8 请求数 = 2*3");
    for (int k = 0; k < 2; k++)
      for (int f = 0; f < 3; f++)
        chk_req(k * 3 + f, 64'h0000_0000_8000_6000 + 64'(k * 16 + f * 4), 4, k, f, "E8");

    // ---- E9 indexed segment nf=1 ---------------------------------------
    begin
      idx_mode = 1'b1;
      idx_off[0] = 64'h40; idx_off[1] = 64'h0;
      clear_log();
      mop = 2'b01; nf = 3'd1; vl = 8'd2; base_va = 64'h0000_0000_8000_7000;
      run_mem();
      idx_mode = 1'b0;
      chk_req(0, 64'h0000_0000_8000_7040, 4, 0, 0, "E9");
      chk_req(1, 64'h0000_0000_8000_7044, 4, 0, 1, "E9");
      chk_req(2, 64'h0000_0000_8000_7000, 4, 1, 0, "E9");
      chk_req(3, 64'h0000_0000_8000_7004, 4, 1, 1, "E9");
    end

    // ---- E10 整段掩码（v0 位 = 段号；bit1=0 ⇒ 段 1 关断）----------------
    clear_log();
    mop = 2'b00; nf = 3'd1; vm = 0; v0 = 128'h5; vl = 8'd3;
    base_va = 64'h0000_0000_8000_5100;
    run_mem();
    chk(nreq == 4, "E10 段 1 掩码关断 ⇒ 只有 4 条请求");
    chk_req(0, 64'h0000_0000_8000_5100, 4, 0, 0, "E10");
    chk_req(1, 64'h0000_0000_8000_5104, 4, 0, 1, "E10");
    chk_req(2, 64'h0000_0000_8000_5110, 4, 2, 0, "E10");
    chk_req(3, 64'h0000_0000_8000_5114, 4, 2, 1, "E10");
    vm = 1; v0 = '0;

    // ---- E11 segment 的 vstart = 段号 -----------------------------------
    clear_log();
    nf = 3'd1; vl = 8'd3; vstart = 8'd1;
    run_mem();
    chk(nreq == 4 && log_ix[0] == 8'd1 && log_f[0] == 3'd0,
        "E11 vstart=1 ⇒ 从段 1 首字段起（4 条请求）");
    vstart = 8'd0;

    // ---- E12 非 FOF load fault（段 1 字段 1）---------------------------
    clear_log();
    nf = 3'd1; vl = 8'd3; fault_map[1][1] = 1'b1;
    base_va = 64'h0000_0000_8000_5200;
    run_mem();
    chk(res_fault && res_cause == 5'd13, "E12 load fault ⇒ cause 13");
    chk(res_vstart == 8'd1, "E12 vstart = fault 段号 1");
    chk(res_tval == 64'h0000_0000_8000_520C, "E12 mtval = fault 字段的 VA");
    chk(nreq == 4, "E12 fault 后不再发请求（0,0 / 0,1 / 1,0 / 1,1）");
    chk(nld == 3, "E12 fault 前已写回的元素保持（段 0 两字段 + 段 1 字段 0）");

    // ---- E13 FOF fault 在 k=2 ------------------------------------------
    clear_log();
    nf = 3'd0; vl = 8'd4; is_ffo = 1; fault_map[2][0] = 1'b1;
    base_va = 64'h0000_0000_8000_5300;
    run_mem();
    chk(!res_fault && res_vl == 8'd2 && res_vstart == 8'd2,
        "E13 FOF k=2 ⇒ 不陷入、vl_eff=2、vstart=2");
    chk(nreq == 3, "E13 FOF：k=2 之后不再发");

    // ---- E14 FOF fault 在 k=0（必须陷入）------------------------------
    clear_log();
    fault_map[0][0] = 1'b1;
    run_mem();
    chk(res_fault && res_cause == 5'd13 && res_vstart == 8'd0,
        "E14 FOF k=0 ⇒ 陷入、vstart=0");
    chk(res_vl == 8'd4, "E14 FOF k=0：vl 不变");
    is_ffo = 0;

    // ---- E15 FOF segment fault 在 k=1 字段 1 ---------------------------
    clear_log();
    nf = 3'd1; vl = 8'd3; is_ffo = 1; fault_map[1][1] = 1'b1;
    vstart = 8'd0;
    run_mem();
    chk(!res_fault && res_vl == 8'd1 && res_vstart == 8'd1,
        "E15 FOF segment：段 1 字段 1 fault ⇒ 截断 vl=1、不陷入");
    is_ffo = 0;

    // ---- E16 store segment fault 在 k=0 --------------------------------
    clear_log();
    is_store = 1; nf = 3'd1; vl = 8'd2; st_elem = 64'hDEAD_BEEF;
    fault_map[0][0] = 1'b1;
    run_mem();
    chk(res_fault && res_cause == 5'd15 && res_vstart == 8'd0,
        "E16 store fault ⇒ cause 15、vstart=0");
    chk(nreq >= 1 && log_wd[0] == 64'hDEAD_BEEF, "E16 store 数据旁带 = i_st_elem");
    is_store = 0;

    // ---- E17/E18 vl=0 / vstart=vl --------------------------------------
    clear_log();
    vl = 8'd0; nf = 3'd0;
    run_mem();
    chk(nreq == 0 && !res_fault && res_vl == 8'd0, "E17 vl=0：无请求、直接完成");
    clear_log();
    vl = 8'd4; vstart = 8'd4;
    run_mem();
    chk(nreq == 0 && !res_fault, "E18 vstart=vl：无请求、直接完成");
    vstart = 8'd0;

    // ---- E19 flush 取消 -------------------------------------------------
    clear_log();
    vl = 8'd4;
    @(posedge clk);
    req_valid = 1'b1;
    @(posedge clk);
    req_valid = 1'b0;
    @(posedge clk);
    flush = 1'b1;
    @(posedge clk);
    flush = 1'b0;
    #1;
    chk(!done && !fault, "E19 flush 拍不出 done/fault");
    chk(req_ready === 1'b1, "E19 flush 后回 idle");
    // 取消后可以再受理
    clear_log();
    run_mem();
    chk(nld == 4 && !res_fault, "E19 flush 后可再受理并完成");

    // ---- E20 地址回绕（64 bit 模）--------------------------------------
    clear_log();
    mop = 2'b10; stride = 64'd16; base_va = 64'hFFFF_FFFF_FFFF_FFF0; vl = 8'd2;
    run_mem();
    chk_req(0, 64'hFFFF_FFFF_FFFF_FFF0, 4, 0, 0, "E20");
    chk_req(1, 64'h0000_0000_0000_0000, 4, 1, 0, "E20 回绕");

    // ---- E21 nf=7（NFIELDS=8）边界 -------------------------------------
    clear_log();
    mop = 2'b00; nf = 3'd7; eew = 3'd0; vl = 8'd1;
    base_va = 64'h0000_0000_8000_8000;
    run_mem();
    chk(nreq == 8, "E21 NFIELDS=8 ⇒ 8 条请求");
    for (int f = 0; f < 8; f++)
      chk_req(f, 64'h0000_0000_8000_8000 + 64'(f), 1, 0, f, "E21");

    $display("checks=%0d PASS=%0d FAIL=%0d", n_pass + n_fail, n_pass, n_fail);
    if (n_fail == 0) begin $display("RESULT: PASS"); $finish; end
    else begin $display("RESULT: FAIL"); $fatal(1, "tb_vec_mem_ext FAILED"); end
  end

  initial begin
    #200000;
    $display("FAIL: 看门狗超时");
    $fatal(1, "tb_vec_mem_ext TIMEOUT");
  end
endmodule
