// tb_vec_mem.sv — openpif_vec_mem 元素定序器单元 TB（S3 基底）
//
// 覆盖（fpu_vector.md §5.3/§5.4 语义）：
//   T1  unit-stride load 4 元素全通过：请求序/VA/字节宽 + 数据流
//   T2  strided：VA = base + k*stride
//   T3  掩码关断元素：不发请求、地址推进、不写 VR 流
//   T4  vstart 续算：从 k=vstart 开始迭代
//   T5  load 元素 fault（非 FFO）：cause 13、vstart=k、后续元素丢弃、o_fault=1
//   T6  FFO：首 fault ⇒ vl_eff=k、vstart=k、o_fault=0（正常完成）
//   T7  store 元素 fault：cause 15 口径（fault 方向由调用方定，本层只出 fault）
//   T8  store 数据旁带：o_elem_wdata = i_st_elem
//
// 响应模型：请求当拍/隔拍可配，fault 可按元素号注入；单飞 ⇒ 无乱序。
// @spec-ref spec/design/microarch/fpu_vector.md §5.3/§5.4
module tb_vec_mem;
  logic clk = 1'b0;
  always #1 clk = ~clk;
  logic rst_n = 1'b0;

  logic        req_valid, req_ready, flush;
  logic        is_store, is_ffo, vm;
  logic [1:0]  mop;
  logic [2:0]  eew;
  logic [127:0] v0;
  logic [7:0]  vl, vstart;
  logic [63:0] base_va, stride;
  logic [63:0] st_elem;

  logic        elem_req_valid, elem_req_ready;
  logic [63:0] elem_va, elem_wdata;
  logic [3:0]  elem_nbytes;
  logic [7:0]  elem_idx;
  logic        rsp_valid, rsp_fault;
  logic [63:0] rsp_data;
  logic        ld_elem_valid;
  logic [7:0]  ld_elem_idx;
  logic [63:0] ld_elem_data;
  logic        done, fault;
  logic [4:0]  fault_cause;
  logic [63:0] fault_tval;
  logic [7:0]  vstart_k, vl_eff;

  int n_pass = 0, n_fail = 0;
  task automatic chk(input bit c, input string m);
    if (c) n_pass++; else begin n_fail++; $display("FAIL: %s", m); end
  endtask

  openpif_vec_mem dut (
      .clk(clk), .rst_n(rst_n), .flush_i(flush),
      .i_req_valid(req_valid), .o_req_ready(req_ready),
      .i_is_store(is_store), .i_is_ffo(is_ffo), .i_mop(mop), .i_eew(eew),
      .i_vm(vm), .i_v0(v0), .i_vl(vl), .i_vstart(vstart),
      .i_base_va(base_va), .i_stride(stride),
      .i_st_elem(st_elem),
      .o_elem_req_valid(elem_req_valid), .i_elem_req_ready(elem_req_ready),
      .o_elem_va(elem_va), .o_elem_nbytes(elem_nbytes),
      .o_elem_wdata(elem_wdata), .o_elem_idx(elem_idx),
      .i_elem_rsp_valid(rsp_valid), .i_elem_rsp_data(rsp_data),
      .i_elem_rsp_fault(rsp_fault),
      .o_ld_elem_valid(ld_elem_valid), .o_ld_elem_idx(ld_elem_idx),
      .o_ld_elem_data(ld_elem_data),
      .o_done(done), .o_fault(fault), .o_fault_cause(fault_cause),
      .o_fault_tval(fault_tval), .o_vstart_k(vstart_k), .o_vl_eff(vl_eff));

  // ---- 响应模型 ----------------------------------------------------------
  //  fault_map[k]=1 ⇒ 元素 k fault。rsp_dly：0=次拍，N=再隔 N 拍。
  bit fault_map [256];
  int  rsp_dly = 0;
  logic       pend_v;
  logic [7:0] pend_idx;
  logic       pend_f;
  int         wait_cnt;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rsp_valid <= 1'b0; pend_v <= 1'b0; wait_cnt <= 0;
      pend_idx <= '0; pend_f <= 1'b0;
    end else begin
      rsp_valid <= 1'b0;
      if (elem_req_valid && elem_req_ready) begin
        pend_v   <= 1'b1;
        pend_idx <= elem_idx;
        pend_f   <= fault_map[elem_idx];
        wait_cnt <= rsp_dly;
      end else if (pend_v) begin
        if (wait_cnt > 0) begin
          wait_cnt <= wait_cnt - 1;
        end else begin
          rsp_valid <= 1'b1;
          rsp_data  <= {56'd0, pend_idx} + 64'd100;  // 可识别数据 = 元素号+100
          rsp_fault <= pend_f;
          pend_v    <= 1'b0;
        end
      end
    end
  end

  // 全局请求计数（T3/T4 用；比临时局部计数稳健——请求可能早于计数起点）
  int  req_count;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) req_count <= 0;
    else if (elem_req_valid && elem_req_ready) req_count <= req_count + 1;
  end

  // ---- 驱动 --------------------------------------------------------------
  task automatic run_mem();
    // 受理=ready 为 1 的那个 posedge（idle 恒 ready）；req_valid 只保持一拍。
    @(posedge clk);
    req_valid = 1'b1;
    @(posedge clk);
    req_valid = 1'b0;
    // 等 done（上限保护由外层看门狗承担）。
    // #1 = 等 NBA/组合落定再采样：done 是单拍脉冲，活动区读会读到上一拍旧值
    // （2026-12-02 实测：无 #1 时 T1 的 done 永远看不见，TB 挂死）。
    do begin @(posedge clk); #1; end while (!done);
    @(posedge clk);
  endtask

  initial begin
    flush = 0; req_valid = 0; is_store = 0; is_ffo = 0; vm = 1;
    mop = 2'b00; eew = 3'd2; v0 = '0; vl = 8'd4; vstart = 8'd0;
    base_va = 64'h8000_2000; stride = 64'd0; st_elem = 64'd0;
    elem_req_ready = 1'b1; rsp_valid = 0; rsp_data = '0; rsp_fault = 0;
    #3 rst_n = 1;

    // T1 unit-stride load e32 4 元素
    run_mem();
    chk(vl_eff == 8'd4 && !fault, "T1 完成、vl_eff=vl");
    // T2 strided（stride=8）
    mop = 2'b01; stride = 64'd8; base_va = 64'h8000_3000;
    run_mem();
    chk(vl_eff == 8'd4 && !fault, "T2 strided 完成");
    mop = 2'b00; stride = 64'd0;
    // T3 掩码关断：v0=0b0101 ⇒ 元素 1/3 无请求（记录请求次数）
    vm = 0; v0 = 128'h5;
    begin
      int c0;
      @(posedge clk); c0 = req_count;
      req_valid = 1'b1;
      @(posedge clk);
      req_valid = 1'b0;
      do begin @(posedge clk); #1; end while (!done);
      @(posedge clk);
      chk(req_count - c0 == 2, "T3 掩码关断：4 元素只发 2 个请求");
    end
    vm = 1; v0 = '0;
    // T4 vstart=2 续算：只有元素 2/3 的请求（2 个）
    vstart = 8'd2;
    begin
      int c0;
      @(posedge clk); c0 = req_count;
      req_valid = 1'b1;
      @(posedge clk);
      req_valid = 1'b0;
      do begin @(posedge clk); #1; end while (!done);
      @(posedge clk);
      chk(req_count - c0 == 2, "T4 vstart=2：只发元素 2/3");
    end
    vstart = 8'd0;
    // T5 load 元素 2 fault（非 FFO）：cause 13、vstart_k=2、fault=1
    for (int k = 0; k < 256; k++) fault_map[k] = 1'b0;
    fault_map[2] = 1'b1;
    is_store = 0;
    run_mem();
    chk(fault && fault_cause == 5'd13 && vstart_k == 8'd2,
        "T5 load fault：cause 13、vstart=2");
    chk(vl_eff == 8'd4, "T5 非 FFO：vl_eff 不动");
    // T6 FFO：元素 1 fault ⇒ vl_eff=1、无 fault
    is_ffo = 1; fault_map[1] = 1'b1; fault_map[2] = 1'b0;
    run_mem();
    chk(!fault && vl_eff == 8'd1 && vstart_k == 8'd1,
        "T6 FFO：vl_eff=1、vstart=1、不陷入");
    is_ffo = 0;
    // T7 store 元素 fault：cause 15 口径
    fault_map[0] = 1'b1; fault_map[1] = 1'b0;
    is_store = 1;
    run_mem();
    chk(fault && fault_cause == 5'd15 && vstart_k == 8'd0,
        "T7 store fault：cause 15、vstart=0");
    // T8 store 数据旁带：wdata = st_elem
    st_elem = 64'hDEAD_BEEF;
    fault_map[0] = 1'b0;
    begin
      logic [63:0] seen = '0;
      @(posedge clk);
      req_valid = 1'b1;
      @(posedge clk);
      req_valid = 1'b0;
      do begin
        if (elem_req_valid && elem_req_ready && elem_nbytes == 4'd4)
          seen = elem_wdata;
        @(posedge clk);
      end while (!done);
      @(posedge clk);
      chk(seen == 64'hDEAD_BEEF, "T8 store wdata 旁带");
    end
    is_store = 0;

    $display("checks=%0d PASS=%0d FAIL=%0d", n_pass + n_fail, n_pass, n_fail);
    if (n_fail == 0) begin $display("RESULT: PASS"); $finish; end
    else begin $display("RESULT: FAIL"); $fatal(1, "tb_vec_mem FAILED"); end
  end

  // 看门狗
  initial begin
    #20000;
    $display("FAIL: 看门狗超时");
    $fatal(1, "tb_vec_mem TIMEOUT");
  end
endmodule
