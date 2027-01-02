// tb_lsu_vec.sv — RVV S3：LSU 向量组引擎 + DTLB 共享口 单元 TB
//   DUT = openpif_lsu_dtlb_ports（真实，端口 2 共享）+ openpif_lsu_vec_mem（真实）
//       + L1D 行为模型（2 拍响应、行缺失→fill_done、字节掩码写）。
//   覆盖 V1..V12：对齐/跨窗/跨页组读、掩码/跨窗写、首拍/次拍页故障（前缀+boff）、
//   nc→access fault 5/7、miss→fill 重发、响应背压/组表反压与复用、DTLB 端口抢占、
//   3 拍翻译在途保持；并断言「每受理一次恰好一次响应」。
`timescale 1ns/1ps
module tb_lsu_vec;
  import openpif_params_pkg::*;
  import openpif_mmu_pkg::*;
  import openpif_types_pkg::*;
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #1 clk = ~clk;
  int pass_cnt = 0;
  int fail_cnt = 0;
  task automatic chk(input bit cond, input string msg);
    if (cond) pass_cnt++;
    else begin fail_cnt++; $display("FAIL: %s", msg); end
  endtask
  // DUT 端口
  logic [1:0]           lane_v = '0, lane_store = '0, lane_need = '0;
  logic [1:0][VA_W-1:0] lane_va = '0;
  logic [1:0][1:0]      lane_acc = '0;
  logic [1:0]           xok;
  logic [1:0][PA_W-1:0] xpa;
  logic [1:0][1:0]      xfault;
  logic [1:0][4:0]      xcause;
  logic [1:0][VA_W-1:0] xtval;
  logic [1:0][5:0]      xattr;
  logic                 store_busy;
  logic [2:0]           treq_v, treq_r;
  logic [2:0][VA_W-1:0] treq_va;
  logic [2:0][1:0]      treq_acc;
  logic                 vok;
  logic                 eng_tlb_v;
  logic [VA_W-1:0]      eng_tlb_va;
  logic [1:0]           eng_tlb_acc;
  logic [PA_W-1:0]      vpa;
  logic [1:0]           vfault;
  logic [4:0]           vcause;
  logic [VA_W-1:0]      vtval;
  logic [5:0]           vattr;
  logic                 vreq_v = 1'b0, vreq_r;
  logic                 vreq_we = 1'b0;
  logic [VA_W-1:0]      vreq_va = '0;
  logic [4:0]           vreq_nb = '0;
  logic [127:0]         vreq_wd = '0;
  logic [15:0]          vreq_be = '0;
  logic [7:0]           vreq_ei = '0;
  logic                 vrsp_v, vrsp_r = 1'b1;
  logic [127:0]         vrsp_data;
  logic [15:0]          vrsp_be;
  logic [7:0]           vrsp_ei;
  logic                 vrsp_fault;
  logic [4:0]           vrsp_cause;
  logic [VA_W-1:0]      vrsp_tval;
  logic [3:0]           vrsp_boff;
  logic                 vbusy;
  logic                 l1_ld_v, l1_ld_r;
  logic [PA_W-1:0]      l1_ld_pa;
  logic [3:0]           l1_ld_off, l1_ld_nb;
  logic                 l1_ld_rsp_v, l1_ld_rsp_hit;
  logic [127:0]         l1_ld_rsp_win;
  logic                 l1_st_v, l1_st_r, l1_st_done, l1_st_miss;
  logic [PA_W-1:0]      l1_st_pa;
  logic [127:0]         l1_st_data;
  logic [15:0]          l1_st_be;
  logic                 l1_fill_done;
  // 可编程 DTLB 替身（3 端口；页故障 / NC / 翻译延迟）
  //   lat==0：命中同拍（resp 与 req_valid 同拍）；
  //   lat>0 ：受理一拍（ready=1）后在途保持 VA，lat 拍后单拍响应。
  int              tlb_lat = 0;
  logic [VA_W-1:0] fault_page = '1;
  logic [VA_W-1:0] nc_page    = '1;
  logic [1:0]      fault_kind = MMU_PAGE;
  logic [2:0]           tp_pend;
  logic [2:0][2:0]      tp_cnt;
  logic [2:0][VA_W-1:0] tp_va;
  logic [2:0][1:0]      tp_acc;
  logic [2:0]           trsp_v;
  logic [2:0]           treq_r_c;
  // 已填充页（TLB 语义）：同页后续查找 0 延迟命中（不重新起 pend）
  bit                   pg_hit [128];
  int                   tlb_miss_cnt = 0;
  logic [2:0][PA_W-1:0] trsp_pa;
  logic [2:0][1:0]      trsp_fault;
  logic [2:0][4:0]      trsp_cause;
  logic [2:0][VA_W-1:0] trsp_tval;
  logic [2:0][5:0]      trsp_attr;
  logic [2:0]           trsp_comb;
  function automatic logic [PA_W-1:0] tlb_pa(input logic [VA_W-1:0] va);
    tlb_pa = {{(PA_W-VA_W){1'b0}}, va};
  endfunction
  function automatic logic [1:0] tlb_fault_of(input logic [VA_W-1:0] va);
    tlb_fault_of = (va[VA_W-1:12] == fault_page[VA_W-1:12]) ? fault_kind : MMU_OK;
  endfunction
  function automatic logic [5:0] tlb_attr_of(input logic [VA_W-1:0] va);
    tlb_attr_of = (va[VA_W-1:12] == nc_page[VA_W-1:12]) ? 6'b0_1_0_1_0_0
                                                        : 6'b1_0_0_1_0_0;
  endfunction
  always_comb begin
    for (int p = 0; p < 3; p++) begin
      trsp_comb[p] = treq_v[p] && ((tlb_lat == 0) || pg_hit[treq_va[p][18:12]]);
      if (trsp_v[p]) begin       // 延迟口径：用寄存的在途 VA
        trsp_pa[p]    = tlb_pa(tp_va[p]);
        trsp_fault[p] = tlb_fault_of(tp_va[p]);
        trsp_cause[p] = (tlb_fault_of(tp_va[p]) == MMU_OK) ? 5'd0 :
                        ((tp_acc[p] == MMU_ACC_STORE) ? 5'd15 : 5'd13);
        trsp_tval[p]  = tp_va[p];
        trsp_attr[p]  = tlb_attr_of(tp_va[p]);
      end else begin
        trsp_pa[p]    = tlb_pa(treq_va[p]);
        trsp_fault[p] = tlb_fault_of(treq_va[p]);
        trsp_cause[p] = (tlb_fault_of(treq_va[p]) == MMU_OK) ? 5'd0 :
                        ((treq_acc[p] == MMU_ACC_STORE) ? 5'd15 : 5'd13);
        trsp_tval[p]  = treq_va[p];
        trsp_attr[p]  = tlb_attr_of(treq_va[p]);
      end
    end
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      tp_pend <= '0;
      tp_cnt  <= '0;
      tp_va   <= '0;
      tp_acc  <= '0;
      trsp_v  <= '0;
      for (int i = 0; i < 128; i++) pg_hit[i] = 1'b0;
    end else begin
      trsp_v <= '0;
      for (int p = 0; p < 3; p++) begin
        if (!tp_pend[p]) begin
          if (treq_v[p] && tlb_lat != 0 && !pg_hit[treq_va[p][18:12]]) begin
            tp_pend[p] <= 1'b1;
            tp_cnt[p]  <= 3'(tlb_lat - 1);
            tp_va[p]   <= treq_va[p];
            tp_acc[p]  <= treq_acc[p];
            pg_hit[treq_va[p][18:12]] <= 1'b1;
            if (p == 2) tlb_miss_cnt <= tlb_miss_cnt + 1;
          end
        end else if (tp_cnt[p] == 3'd0) begin
          tp_pend[p] <= 1'b0;
          trsp_v[p]  <= 1'b1;
        end else begin
          tp_cnt[p] <= tp_cnt[p] - 3'd1;
        end
      end
    end
  end
  logic [2:0] resp_v;
  assign resp_v = trsp_v | trsp_comb;
  // ready 组合（= 端口无在途）：受第 1 个请求的同一拍就撤，避免"受理拍后仍报
  // ready"造成的重复计数/重复受理。
  assign treq_r = treq_r_c;
  genvar gp;
  generate
    for (gp = 0; gp < 3; gp++) begin : g_rdy
      assign treq_r_c[gp] = !tp_pend[gp];
    end
  endgenerate
  // DUT
  openpif_lsu_dtlb_ports u_ports (
      .clk_i (clk), .rst_n_i (rst_n),
      .lane_v_i (lane_v), .lane_va_i (lane_va), .lane_store_i (lane_store),
      .lane_need_i (lane_need), .lane_acc_i (lane_acc),
      .dtlb_req_valid_o (treq_v), .dtlb_req_ready_i (treq_r),
      .dtlb_req_va_o (treq_va), .dtlb_req_acc_o (treq_acc),
      .dtlb_resp_valid_i (resp_v), .dtlb_resp_pa_i (trsp_pa),
      .dtlb_resp_fault_i (trsp_fault), .dtlb_resp_cause_i (trsp_cause),
      .dtlb_resp_tval_i (trsp_tval), .dtlb_resp_attr_i (trsp_attr),
      .xlate_ok_o (xok), .xlate_pa_o (xpa), .xlate_fault_o (xfault),
      .xlate_cause_o (xcause), .xlate_tval_o (xtval), .xlate_attr_o (xattr),
      .store_port_busy_o (store_busy),
      .vec_v_i (eng_tlb_v), .vec_va_i (eng_tlb_va),
      .vec_acc_i (eng_tlb_acc),
      .vec_ok_o (vok), .vec_pa_o (vpa), .vec_fault_o (vfault),
      .vec_cause_o (vcause), .vec_tval_o (vtval), .vec_attr_o (vattr)
  );
  openpif_lsu_vec_mem u_eng (
      .clk_i (clk), .rst_n_i (rst_n),
      .vec_req_valid_i (vreq_v), .vec_req_ready_o (vreq_r), .vec_req_we_i (vreq_we),
      .vec_req_va_i (vreq_va), .vec_req_nbytes_i (vreq_nb),
      .vec_req_wdata_i (vreq_wd), .vec_req_be_i (vreq_be),
      .vec_req_elem_idx_i (vreq_ei),
      .vec_rsp_valid_o (vrsp_v), .vec_rsp_ready_i (vrsp_r),
      .vec_rsp_rdata_o (vrsp_data), .vec_rsp_be_o (vrsp_be),
      .vec_rsp_elem_idx_o (vrsp_ei), .vec_rsp_fault_o (vrsp_fault),
      .vec_rsp_cause_o (vrsp_cause), .vec_rsp_tval_o (vrsp_tval),
      .vec_rsp_fault_boff_o (vrsp_boff),
      .vec_tlb_v_o (eng_tlb_v), .vec_tlb_va_o (eng_tlb_va), .vec_tlb_acc_o (eng_tlb_acc),
      .vec_tlb_ok_i (vok), .vec_tlb_pa_i (vpa), .vec_tlb_fault_i (vfault),
      .vec_tlb_cause_i (vcause), .vec_tlb_tval_i (vtval), .vec_tlb_attr_i (vattr),
      .vec_ld_v_o (l1_ld_v), .vec_ld_ready_i (l1_ld_r), .vec_ld_pa_o (l1_ld_pa),
      .vec_ld_off_o (l1_ld_off), .vec_ld_nbytes_o (l1_ld_nb),
      .vec_ld_rsp_v_i (l1_ld_rsp_v), .vec_ld_rsp_hit_i (l1_ld_rsp_hit),
      .vec_ld_rsp_win_i (l1_ld_rsp_win),
      .vec_st_v_o (l1_st_v), .vec_st_ready_i (l1_st_r), .vec_st_pa_o (l1_st_pa),
      .vec_st_data_o (l1_st_data), .vec_st_be_o (l1_st_be),
      .vec_st_done_i (l1_st_done), .vec_st_miss_i (l1_st_miss),
      .fill_done_i (l1_fill_done), .vec_busy_o (vbusy)
  );
  // L1D 行为模型
  localparam int MEM_BYTES = 1 << 13;          // 8 KiB
  logic [7:0]   mem [MEM_BYTES];
  logic         lpresent [MEM_BYTES/64];
  int           fill_lat = 4;
  logic         ld_busy_q;
  logic [2:0]   ld_cnt_q;
  logic         ld_hit_q, ld_miss_q;
  logic [127:0] ld_win_q;
  logic         fill_busy_q;
  logic [2:0]   fill_cnt_q;
  logic [PA_W-1:0] fill_pa_q;
  logic         st_busy_q;
  logic [2:0]   st_cnt_q;
  logic         st_hit_q;
  logic         fill_done_q;
  int fill_cnt = 0, ld_cnt = 0, st_cnt = 0, rsp_cnt = 0;
  int grp_issued = 0;
  function automatic logic [7:0] pat(input logic [PA_W-1:0] pa);
    // 高位也进图案（0x100 与 0 的行不得同图案 —— 否则 PA 错到别的页也看不出来）
    pat = 8'(pa[7:0]) ^ 8'(pa[13:8]) ^ 8'hA5;
  endfunction
  task automatic preset_line(input logic [PA_W-1:0] pa);
    automatic logic [PA_W-1:0] base = {pa[PA_W-1:6], 6'd0};
    for (int i = 0; i < 64; i++) mem[base[12:0] + i] = pat(base + PA_W'(i));
    lpresent[base[12:6]] = 1'b1;
  endtask
  function automatic logic [127:0] word16(input logic [PA_W-1:0] pa);
    logic [127:0] w;
    automatic logic [PA_W-1:0] base = {pa[PA_W-1:4], 4'd0};
    w = '0;
    for (int i = 0; i < 16; i++) w[i*8 +: 8] = mem[base[12:0] + i];
    word16 = w;
  endfunction
  always_comb begin
    l1_ld_r = !ld_busy_q;
    l1_st_r = !st_busy_q;
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ld_busy_q <= 1'b0;
      ld_cnt_q  <= '0;
      ld_hit_q  <= 1'b0;
      ld_miss_q <= 1'b0;
      ld_win_q  <= '0;
      fill_busy_q <= 1'b0;
      fill_cnt_q  <= '0;
      fill_pa_q   <= '0;
      fill_done_q <= 1'b0;
      st_busy_q <= 1'b0;
      st_cnt_q  <= '0;
      st_hit_q  <= 1'b0;
      l1_ld_rsp_v   <= 1'b0;
      l1_ld_rsp_hit <= 1'b0;
      l1_ld_rsp_win <= '0;
      l1_st_done <= 1'b0;
      l1_st_miss <= 1'b0;
      l1_fill_done <= 1'b0;
    end else begin
      l1_ld_rsp_v   <= 1'b0;
      l1_st_done    <= 1'b0;
      l1_st_miss    <= 1'b0;
      l1_fill_done  <= fill_done_q;
      fill_done_q   <= 1'b0;
      // ---- load 受理 / 响应（固定 2 拍）----
      if (l1_ld_v && l1_ld_r) begin
        automatic logic [PA_W-1:0] line = {l1_ld_pa[PA_W-1:6], 6'd0};
        ld_busy_q <= 1'b1;
        ld_cnt_q  <= 3'd0;   // 受理后第 2 拍给 rsp（引擎 lp[1] 拍）
        ld_hit_q  <= lpresent[line[12:6]];
        ld_miss_q <= !lpresent[line[12:6]];
        ld_win_q  <= lpresent[line[12:6]] ? word16(l1_ld_pa) : '0;
        ld_cnt   <= ld_cnt + 1;
        if (!lpresent[line[12:6]] && !fill_busy_q) begin
          fill_busy_q <= 1'b1;
          fill_cnt_q  <= 3'(fill_lat - 1);
          fill_pa_q   <= line;
        end
      end else if (ld_busy_q) begin
        if (ld_cnt_q == 3'd0) begin
          ld_busy_q     <= 1'b0;
          l1_ld_rsp_v   <= 1'b1;
          l1_ld_rsp_hit <= ld_hit_q;
          l1_ld_rsp_win <= ld_win_q;
        end else begin
          ld_cnt_q <= ld_cnt_q - 3'd1;
        end
      end
      // ---- fill 完成：置行存在 + fill_done 脉冲 ----
      if (fill_busy_q) begin
        if (fill_cnt_q == 3'd0) begin
          automatic logic [PA_W-1:0] base = fill_pa_q;
          for (int i = 0; i < 64; i++) mem[base[12:0] + i] = pat(base + PA_W'(i));
          lpresent[base[12:6]] <= 1'b1;
          fill_busy_q <= 1'b0;
          fill_done_q <= 1'b1;
          fill_cnt <= fill_cnt + 1;
        end else begin
          fill_cnt_q <= fill_cnt_q - 3'd1;
        end
      end
      // ---- store 受理 / 结果（3 拍后 done 或 miss）----
      if (l1_st_v && l1_st_r) begin
        automatic logic [PA_W-1:0] line = {l1_st_pa[PA_W-1:6], 6'd0};
        automatic logic [PA_W-1:0] wbase = {l1_st_pa[PA_W-1:4], 4'd0};
        st_busy_q <= 1'b1;
        st_cnt_q  <= 3'd1;   // 受理拍后第 3 拍给 done/miss（引擎在 +3 拍判定）
        st_hit_q  <= lpresent[line[12:6]];
        if (lpresent[line[12:6]]) begin
          for (int i = 0; i < 16; i++)
            if (l1_st_be[i]) mem[wbase[12:0] + i] = l1_st_data[i*8 +: 8];
        end else if (!fill_busy_q) begin
          fill_busy_q <= 1'b1;
          fill_cnt_q  <= 3'(fill_lat - 1);
          fill_pa_q   <= line;
        end
        st_cnt <= st_cnt + 1;
      end else if (st_busy_q) begin
        if (st_cnt_q == 3'd0) begin
          st_busy_q <= 1'b0;
          if (st_hit_q) l1_st_done <= 1'b1;
          else          l1_st_miss <= 1'b1;
        end else begin
          st_cnt_q <= st_cnt_q - 3'd1;
        end
      end
      if (vrsp_v && vrsp_r) rsp_cnt <= rsp_cnt + 1;
    end
  end
  // 组请求任务
  task automatic enq(input bit we, input logic [VA_W-1:0] va, input logic [4:0] nb,
                     input logic [127:0] wd, input logic [15:0] be, input logic [7:0] ei,
                     output bit ok);
    int c;
    ok = 1'b0;
    @(negedge clk);
    vreq_v  = 1'b1;
    vreq_we = we;
    vreq_va = va;
    vreq_nb = nb;
    vreq_wd = wd;
    vreq_be = be;
    vreq_ei = ei;
    c = 0;
    while (!vreq_r && c < 200) begin
      @(negedge clk);
      #0.1;
      c++;
    end
    if (vreq_r) begin
      @(posedge clk);
      ok = 1'b1;
      grp_issued++;
    end
    @(negedge clk);
    vreq_v = 1'b0;
    #0.1;
  endtask
  task automatic get_rsp(output logic [127:0] data, output logic [15:0] be,
                         output logic [7:0] ei, output bit fault,
                         output logic [4:0] cause, output logic [VA_W-1:0] tval,
                         output logic [3:0] boff, output bit ok);
    int c;
    ok = 1'b0;
    c = 0;
    while (!vrsp_v && c < 400) begin
      @(negedge clk);
      #0.1;
      c++;
    end
    if (vrsp_v) begin
      data = vrsp_data; be = vrsp_be; ei = vrsp_ei;
      fault = vrsp_fault; cause = vrsp_cause; tval = vrsp_tval; boff = vrsp_boff;
      @(posedge clk);
      ok = 1'b1;
    end
    #0.1;
  endtask
  function automatic logic [127:0] exp_bytes(input logic [VA_W-1:0] va, input int nb);
    logic [127:0] d;
    d = '0;
    for (int i = 0; i < 16; i++)
      if (i < nb) d[i*8 +: 8] = pat({{(PA_W-VA_W){1'b0}}, va} + PA_W'(i));
    exp_bytes = d;
  endfunction
  // 掩码写后的回读判据：掩码内 = 新值，掩码外 = 原图案
  task automatic check_masked_after_store(input logic [VA_W-1:0] va,
                                          input logic [15:0] be, input logic [127:0] wd);
    automatic logic [PA_W-1:0] pa = {{(PA_W-VA_W){1'b0}}, va};
    automatic int bad = 0;
    for (int i = 0; i < 16; i++) begin
      automatic logic [7:0] got = mem[(pa[12:0] + 12'(i))];
      automatic logic [7:0] expb = be[i] ? wd[i*8 +: 8] : pat(pa + PA_W'(i));
      if (got !== expb) bad++;
    end
    chk(bad == 0, $sformatf("store be=%h at %h: %0d byte mismatch(es)", be, va, bad));
  endtask
  // 组 load / store 封装
  task automatic vec_ld(input logic [VA_W-1:0] va, input int nb,
                        output logic [127:0] data, output logic [15:0] be,
                        output bit fault, output logic [4:0] cause,
                        output logic [VA_W-1:0] tval, output logic [3:0] boff,
                        output bit ok);
    logic [7:0] ei;
    logic [127:0] wd;
    logic [15:0] wbe;
    enq(1'b0, va, 5'(nb), '0, '0, 8'd1, ok);
    if (!ok) begin data='0; be='0; fault=1'b0; cause='0; tval='0; boff='0; end
    else get_rsp(data, be, ei, fault, cause, tval, boff, ok);
  endtask
  task automatic vec_st(input logic [VA_W-1:0] va, input int nb,
                        input logic [127:0] wd, input logic [15:0] be,
                        output bit fault, output logic [4:0] cause,
                        output logic [3:0] boff, output bit ok);
    logic [127:0] data; logic [15:0] rbe; logic [7:0] ei; logic [VA_W-1:0] tval;
    enq(1'b1, va, 5'(nb), wd, be, 8'd2, ok);
    if (!ok) begin fault=1'b0; cause='0; boff='0; end
    else get_rsp(data, rbe, ei, fault, cause, tval, boff, ok);
  endtask
  // 主流程
  logic [127:0] d, wd;
  logic [15:0]  be;
  logic [7:0]   ei;
  bit           fault, ok;
  logic [4:0]   cause;
  logic [VA_W-1:0] tval;
  logic [3:0]   boff;
  int           tlb_before;
  initial begin
    #200000;
    $display("TIMEOUT (watchdog) pass=%0d fail=%0d", pass_cnt, fail_cnt);
    $finish;
  end
  initial begin
    for (int i = 0; i < MEM_BYTES; i++) mem[i] = 8'h00;
    for (int i = 0; i < MEM_BYTES/64; i++) lpresent[i] = 1'b0;
    preset_line(PA_W'(40'h100));
    preset_line(PA_W'(40'h107));
    preset_line(PA_W'(40'h110));
    preset_line(PA_W'(40'h180));
    preset_line(PA_W'(40'h1F7));
    preset_line(PA_W'(40'h200));
    preset_line(PA_W'(40'h1FC0));
    preset_line(PA_W'(40'h2000));
    preset_line(PA_W'(40'h2FC0));
    preset_line(PA_W'(40'h6000));
    rst_n = 1'b0;
    repeat (4) @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);
    $display("V1 start");
    // ---- V1：16 B 对齐组 load ----
    vec_ld(VA_W'(40'h100), 16, d, be, fault, cause, tval, boff, ok);
    chk(ok && !fault, "V1 aligned 16B group load completes without fault");
    chk(be == 16'hFFFF, "V1 all 16 bytes valid");
    chk(d == exp_bytes(VA_W'(40'h100), 16), "V1 data matches memory pattern");
    chk(vbusy == 1'b0, "V1 engine idle after response");
    $display("V2 start");
    // ---- V2：跨 16 B 窗口 ----
    vec_ld(VA_W'(40'h107), 16, d, be, fault, cause, tval, boff, ok);
    chk(ok && !fault, "V2 cross-window group load completes");
    chk(be == 16'hFFFF, "V2 all bytes valid across the window split");
    chk(d == exp_bytes(VA_W'(40'h107), 16), "V2 cross-window data assembled in order");
    $display("V3 start");
    // ---- V3：跨 4 KiB 页 ----
    vec_ld(VA_W'(40'h1FF8), 16, d, be, fault, cause, tval, boff, ok);
    chk(ok && !fault, "V3 cross-4K group load completes");
    chk(be == 16'hFFFF, "V3 all bytes valid across pages");
    chk(d == exp_bytes(VA_W'(40'h1FF8), 16), "V3 cross-page data assembled");
    $display("V4 start");
    // ---- V4：带掩码 store ----
    wd = '0;
    for (int i = 0; i < 16; i++) wd[i*8 +: 8] = 8'h5A;
    vec_st(VA_W'(40'h180), 16, wd, 16'h0FF0, fault, cause, boff, ok);
    chk(ok && !fault, "V4 masked group store completes");
    check_masked_after_store(VA_W'(40'h180), 16'h0FF0, wd);
    $display("V5 start");
    // ---- V5：跨窗 store ----
    wd = '0;
    for (int i = 0; i < 16; i++) wd[i*8 +: 8] = 8'hC3;
    vec_st(VA_W'(40'h1F7), 16, wd, 16'hFFFF, fault, cause, boff, ok);
    chk(ok && !fault, "V5 cross-window group store completes");
    check_masked_after_store(VA_W'(40'h1F7), 16'hFFFF, wd);
    $display("V6 start");
    // ---- V6：首拍页故障 + 恢复 ----
    fault_page = VA_W'(40'h3000);
    vec_ld(VA_W'(40'h3000), 16, d, be, fault, cause, tval, boff, ok);
    chk(ok && fault, "V6 first-beat page fault reported");
    chk(cause == 5'd13, "V6 load page fault cause 13");
    chk(boff == 4'd0 && be == 16'd0, "V6 fault at group start: boff=0, no bytes");
    chk(tval == VA_W'(40'h3000), "V6 tval = faulting VA");
    fault_page = '1;
    vec_ld(VA_W'(40'h100), 16, d, be, fault, cause, tval, boff, ok);
    chk(ok && !fault && d == exp_bytes(VA_W'(40'h100), 16),
        "V6 recovery: next group completes normally");
    $display("V7 start");
    // ---- V7：次拍页故障（前缀数据/be 有效）----
    fault_page = VA_W'(40'h3000);
    vec_ld(VA_W'(40'h2FF8), 16, d, be, fault, cause, tval, boff, ok);
    chk(ok && fault, "V7 second-beat page fault reported");
    chk(cause == 5'd13, "V7 cause 13");
    chk(boff == 4'd8, "V7 boff = first beat length (8)");
    chk(be == 16'h00FF, "V7 prefix bytes valid (low 8)");
    chk(d == exp_bytes(VA_W'(40'h2FF8), 8), "V7 prefix data preserved");
    fault_page = '1;
    $display("V8 start");
    // ---- V8：nc 页（load 5 / store 7）----
    nc_page = VA_W'(40'h4000);
    vec_ld(VA_W'(40'h4000), 8, d, be, fault, cause, tval, boff, ok);
    chk(ok && fault && cause == 5'd5, "V8 nc load -> access fault cause 5");
    vec_st(VA_W'(40'h4000), 8, '0, 16'h00FF, fault, cause, boff, ok);
    chk(ok && fault && cause == 5'd7, "V8 nc store -> access fault cause 7");
    nc_page = '1;
    $display("V9 start");
    // ---- V9：L1D miss → fill_done → 重发 ----
    vec_ld(VA_W'(40'h5008), 16, d, be, fault, cause, tval, boff, ok);
    chk(ok && !fault, "V9 cold-line group load completes after refill");
    chk(fill_cnt > 0, "V9 a line fill was performed");
    chk(d == exp_bytes(VA_W'(40'h5008), 16), "V9 refilled data correct");
    $display("V10 start");
    // ---- V10：响应背压 + 组表排队 ----
    enq(1'b0, VA_W'(40'h100), 5'd16, '0, '0, 8'd10, ok);
    chk(ok, "V10 group A accepted");
    wait (vrsp_v);
    @(negedge clk);
    vrsp_r = 1'b0;
    enq(1'b0, VA_W'(40'h100), 5'd16, '0, '0, 8'd11, ok);
    chk(ok, "V10 group B accepted while response stalled");
    @(negedge clk);
    vreq_v = 1'b1; vreq_we = 1'b0; vreq_va = VA_W'(40'h100);
    vreq_nb = 5'd16; vreq_wd = '0; vreq_be = '0; vreq_ei = 8'd12;
    repeat (3) @(negedge clk);
    chk(vreq_r == 1'b0, "V10 full table backpressures a third group");
    vreq_v = 1'b0;
    @(negedge clk);
    vrsp_r = 1'b1;
    get_rsp(d, be, ei, fault, cause, tval, boff, ok);
    chk(ok && (ei == 8'd10), "V10 response A first (in-order)");
    get_rsp(d, be, ei, fault, cause, tval, boff, ok);
    chk(ok && (ei == 8'd11) && !fault, "V10 response B second (in-order)");
    @(negedge clk);
    vreq_v = 1'b1; vreq_we = 1'b0; vreq_va = VA_W'(40'h100);
    vreq_nb = 5'd16; vreq_wd = '0; vreq_be = '0; vreq_ei = 8'd12;
    @(negedge clk);
    chk(vreq_r == 1'b1, "V10 table slot reused after drain");
    grp_issued++;   // 手工驱动的那一拍同样被受理（计数口径对齐）
    vreq_v = 1'b0;
    get_rsp(d, be, ei, fault, cause, tval, boff, ok);
    chk(ok && (ei == 8'd12), "V10 third group completes");
    $display("V11 start");
    // ---- V11：DTLB 共享口优先级（scalar store 占端口 2）----
    @(negedge clk);
    lane_v[0] = 1'b1; lane_store[0] = 1'b1; lane_need[0] = 1'b1;
    lane_acc[0] = MMU_ACC_STORE; lane_va[0] = VA_W'(40'h6000);
    repeat (2) @(negedge clk);
    chk(store_busy == 1'b1, "V11 scalar store owns DTLB port 2 -> vec held");
    enq(1'b0, VA_W'(40'h100), 5'd16, '0, '0, 8'd20, ok);
    chk(ok, "V11 vector group accepted while translation waits");
    repeat (3) @(negedge clk);
    chk(!vrsp_v, "V11 vector response waits for DTLB port 2");
    lane_v[0] = 1'b0; lane_store[0] = 1'b0; lane_need[0] = 1'b0;
    get_rsp(d, be, ei, fault, cause, tval, boff, ok);
    chk(ok && !fault && d == exp_bytes(VA_W'(40'h100), 16),
        "V11 vector completes after scalar releases port 2");
    $display("V12 start");
    // ---- V12：翻译多拍（3 拍）下跨页两次翻译 ----
    tlb_lat = 3;
    @(negedge clk);
    tlb_before = tlb_miss_cnt;
    vec_ld(VA_W'(40'h1FF8), 16, d, be, fault, cause, tval, boff, ok);
    chk(ok && !fault && d == exp_bytes(VA_W'(40'h1FF8), 16),
        "V12 cross-page load with 3-cycle translations");
    chk(tlb_miss_cnt - tlb_before == 2,
        $sformatf("V12 two TLB misses for a page-crossing group (got %0d)",
                  tlb_miss_cnt - tlb_before));
    tlb_lat = 0;
    chk(rsp_cnt == grp_issued,
        $sformatf("exactly one response per group (rsp %0d / issued %0d)",
                  rsp_cnt, grp_issued));
    $display("PASS %0d, FAIL %0d", pass_cnt, fail_cnt);
    $display("DONE");
    $finish;
  end
endmodule
