// tb_vec_fp.sv — openpif_vec_fp 元素串行 FP 单元 TB（S5 切片 1）
//
// 覆盖（fpu_vector.md §5/§6 语义；值级期望独立手算）：
//   T1  vfadd.vv e32（1.0+2.0=3.0 / 5.0+6.0=11.0 / 尾部 vta=0 保留）
//   T2  vfsub.vv e32（5.0-2.0=3.0）
//   T3  vfmul.vv e32（1.5×2.0=3.0）
//   T4  vfmacc.vv e32（vd旧 3.0 + 1.5×2.0=6.0，读-改-写）
//   T5  vmfeq.vv e32（等/不等 → v0 位；vmfne 取反）
//   T6  掩码关断：vm=0、v0=0b01 ⇒ 元素 1 不参与（保留旧值）
//   T7  vfadd.vv e64（1.0+2.0=3.0 double）
//   T8  vfmin.vv e32（min(1.0, 2.0)=1.0）
//
// @spec-ref spec/design/microarch/fpu_vector.md §5/§6
module tb_vec_fp;
  logic clk = 1'b0;
  always #1 clk = ~clk;
  logic rst_n = 1'b0;

  logic        req_valid, req_ready;
  logic [7:0]  rob_tag;
  logic [4:0]  fp_op;
  logic [1:0]  cmp_sel;
  logic        cmp_neg, neg_prod, neg_add;
  logic        int_signed, int_w, rtz;
  logic        vm, vta, vma;
  logic [2:0]  vsew, vlmul;
  logic [7:0]  vl, vstart;
  logic [127:0] v0, vd_old, vs2_data, vs1_data;
  logic [1:0]  rm_hw;
  logic        rm_rmm;
  logic [63:0] scalar_fp;
  logic        vf_sel, vf_swap, fma_add;

  logic [3:0][63:0] elem_data;
  logic [3:0]  elem_valid;
  logic        cmp_wr;
  logic [3:0]  cmp_bits;
  logic [4:0]  fflags;
  logic        slice_done, group_done;
  logic [2:0]  slice;
  logic [7:0]  base_elem;
  logic        slice_ack;

  int n_pass = 0, n_fail = 0;
  task automatic chk(input bit c, input string m);
    if (c) n_pass++; else begin n_fail++; $display("FAIL: %s", m); end
  endtask

  openpif_vec_fp dut (
      .clk(clk), .rst_n(rst_n), .flush_i(1'b0), .flush_tag_i(8'd0),
      .i_req_valid(req_valid), .o_req_ready(req_ready),
      .i_rob_tag(rob_tag), .i_fp_op(fp_op), .i_cmp_sel(cmp_sel),
      .i_cmp_neg(cmp_neg), .i_neg_prod(neg_prod), .i_neg_add(neg_add),
      .i_int_signed(int_signed), .i_int_w(int_w), .i_rm_rtz(rtz),
      .i_vm(vm), .i_vsew(vsew), .i_vlmul(vlmul), .i_vta(vta), .i_vma(vma),
      .i_vl(vl), .i_vstart(vstart), .i_v0(v0),
      .i_vd_old(vd_old), .i_vs2_data(vs2_data), .i_vs1_data(vs1_data),
      .i_rm_hw(rm_hw), .i_rm_rmm(rm_rmm),
      .i_scalar_fp(scalar_fp), .i_vf(vf_sel), .i_vf_swap(vf_swap),
      .i_fma_add(fma_add),
      .o_elem_data(elem_data), .o_elem_valid(elem_valid),
      .o_cmp_wr(cmp_wr), .o_cmp_bits(cmp_bits), .o_fflags(fflags),
      .o_slice_done(slice_done), .o_group_done(group_done),
      .o_slice(slice), .o_base_elem(base_elem),
      .i_slice_ack(slice_ack));

  // f32 位型（Verilator 不支持 $bitstoreshort：手抄 IEEE-754 位型）
  function automatic logic [31:0] f32(input int v);
    f32 = 32'(v);
  endfunction
  // f32 按 RVV 打包布局放（元素 e = [32e+31:32e]，无逐元素装箱——装箱由
  // vec_fp 的 elem_bits 在交管道时按 64 bit 源口径补 FFFF 上半）。
  task automatic st32(input int e, input logic [31:0] x, inout logic [127:0] v);
    v[32*e +: 32] = x;
  endtask

  // 运行一条（e32/e64 单片；LMUL=1）
  task automatic run(input int n_elem);
    slice_ack = 1'b0;
    @(posedge clk);
    req_valid = 1'b1;
    @(posedge clk);
    req_valid = 1'b0;
    do begin @(posedge clk); #1; end while (!slice_done);
    @(posedge clk);
    slice_ack = 1'b1;
    @(posedge clk);
    slice_ack = 1'b0;
  endtask

  initial begin
    rob_tag = 8'd1; cmp_sel = 2'd0; cmp_neg = 0; neg_prod = 0; neg_add = 0;
    vm = 1; vta = 0; vma = 0; vlmul = 3'd0; vstart = 8'd0;
    v0 = '0; rm_hw = 2'd0; rm_rmm = 1'b0;
    scalar_fp = '0; vf_sel = 1'b0; vf_swap = 1'b0; fma_add = 1'b0;
    #3 rst_n = 1;

    // T1 vfadd.vv e32 vl=2（元素 2 为 tail，vta=0 保留旧值 0xAAAA_AAAA）
    fp_op = 5'd0; vsew = 3'd2; vl = 8'd2;
    vd_old = '0; vd_old[95:64] = 32'hAAAA_AAAA;   // 元素 2 旧值
    vs2_data = '0; st32(0, f32(32'h3F80_0000), vs2_data); st32(1, f32(32'h40A0_0000), vs2_data);
    vs1_data = '0; st32(0, f32(32'h4000_0000), vs1_data); st32(1, f32(32'h40C0_0000), vs1_data);
    run(3);
    // 尾元素 valid=0 ⇒ 调用方按 vd_old 合成；此处核对 valid 位与「合并视图」
    chk(elem_valid[0] && elem_valid[1] && !elem_valid[2],
        "T1 valid 位（尾元素不落笔）");
    chk((elem_valid[2] ? elem_data[2][31:0] : vd_old[95:64]) == 32'hAAAA_AAAA,
        "T1b 尾元素合并视图 = vd_old");
    chk(elem_data[0][31:0] == f32(32'h4040_0000), "T1 1.0+2.0=3.0");
    chk(elem_data[1][31:0] == f32(32'h4130_0000), "T1 5.0+6.0=11.0");

    // T2 vfsub.vv e32 vl=2：5.0-2.0=3.0
    fp_op = 5'd1; vl = 8'd2;
    vs2_data = '0; st32(0, f32(32'h40A0_0000), vs2_data); st32(1, f32(32'h4080_0000), vs2_data);
    vs1_data = '0; st32(0, f32(32'h4000_0000), vs1_data); st32(1, f32(32'h3F80_0000), vs1_data);
    run(2);
    chk(elem_data[0][31:0] == f32(32'h4040_0000) && elem_data[1][31:0] == f32(32'h4040_0000),
        "T2 vfsub：5-2=3、4-1=3");

    // T3 vfmul.vv e32：1.5×2.0=3.0
    fp_op = 5'd7;
    vs2_data = '0; st32(0, f32(32'h3FC0_0000), vs2_data);
    vs1_data = '0; st32(0, f32(32'h4000_0000), vs1_data);
    run(1);
    chk(elem_data[0][31:0] == f32(32'h4040_0000), "T3 vfmul：1.5×2.0=3.0");

    // T4 vfmacc.vv e32：vd旧 3.0 + 1.5×2.0 = 6.0
    fp_op = 5'd8; neg_prod = 0; neg_add = 0;
    vd_old = '0; st32(0, f32(32'h4040_0000), vd_old);
    run(1);
    chk(elem_data[0][31:0] == f32(32'h40C0_0000), "T4 vfmacc：3.0+1.5×2.0=6.0");

    // T5 vmfeq.vv e32：1.0 vs (1.0, 2.0) ⇒ 位 1=1、0=0；再 vmfne 反转
    fp_op = 5'd11; cmp_sel = 2'd0; cmp_neg = 0;
    vs2_data = '0; st32(0, f32(32'h3F80_0000), vs2_data); st32(1, f32(32'h3F80_0000), vs2_data);
    vs1_data = '0; st32(0, f32(32'h3F80_0000), vs1_data); st32(1, f32(32'h4000_0000), vs1_data);
    run(2);
    chk(cmp_wr && cmp_bits[0] == 1'b1 && cmp_bits[1] == 1'b0,
        "T5 vmfeq：1.0==1.0 ⇒1、1.0==2.0 ⇒0");
    fp_op = 5'd11; cmp_neg = 1;
    run(2);
    chk(cmp_wr && cmp_bits[0] == 1'b0 && cmp_bits[1] == 1'b1, "T5b vmfne 取反");
    cmp_neg = 0;

    // T6 掩码关断：vm=0、v0=0b01 ⇒ 元素 1 不参与（valid=0）
    fp_op = 5'd0; vm = 0; v0 = 128'h1; vl = 8'd2;
    vs2_data = '0; st32(0, f32(32'h3F80_0000), vs2_data); st32(1, f32(32'h4000_0000), vs2_data);
    vs1_data = '0; st32(0, f32(32'h4000_0000), vs1_data); st32(1, f32(32'h4000_0000), vs1_data);
    run(2);
    chk(elem_valid[0] && !elem_valid[1], "T6 掩码关断：元素 1 无结果");
    vm = 1;

    // T7 vfadd.vv e64：1.0+2.0=3.0（double）
    fp_op = 5'd0; vsew = 3'd3; vl = 8'd2;
    vs2_data = '0; vs2_data[63:0] = 64'h4000_0000_0000_0000;   // 2.0
    vs1_data = '0; vs1_data[63:0] = 64'h3FF0_0000_0000_0000;   // 1.0
    run(2);
    chk(elem_valid[0] && elem_data[0] == 64'h4008_0000_0000_0000,
        "T7 e64：1.0+2.0=3.0");
    vsew = 3'd2; vl = 8'd4;

    // T8 vfmin.vv e32：min(1.0,2.0)=1.0
    fp_op = 5'd2;
    vs2_data = '0; st32(0, f32(32'h3F80_0000), vs2_data);
    vs1_data = '0; st32(0, f32(32'h4000_0000), vs1_data);
    run(1);
    chk(elem_data[0][31:0] == f32(32'h3F80_0000), "T8 vfmin：min(1.0,2.0)=1.0");

    // ---- S5 切片 2：vfdiv/vfsqrt（FDSU）+ vfcvt（cvt pipe）-----------------
    // T9 vfdiv.vv e32：6.0/2.0=3.0
    fp_op = 5'd9; vsew = 3'd2; vl = 8'd1;
    vs2_data = '0; st32(0, 32'h40C0_0000, vs2_data);   // 6.0
    vs1_data = '0; st32(0, 32'h4000_0000, vs1_data);   // 2.0
    run(1);
    chk(elem_data[0][31:0] == 32'h4040_0000, "T9 vfdiv：6.0/2.0=3.0");
    // T10 vfsqrt.v e32：4.0→2.0
    fp_op = 5'd10;
    vs2_data = '0; st32(0, 32'h4080_0000, vs2_data);   // 4.0
    run(1);
    chk(elem_data[0][31:0] == 32'h4000_0000, "T10 vfsqrt：4.0→2.0");
    // T11 vfcvt.x.f.v e32：2.0→2（有符号整，数据写 vd）
    fp_op = 5'd17; int_signed = 1; int_w = 0; rtz = 0;
    vs2_data = '0; st32(0, 32'h4000_0000, vs2_data);   // 2.0
    run(1);
    chk(elem_data[0][31:0] == 32'd2, "T11 vfcvt.x.f：2.0→2");
    // T12 vfcvt.f.x.v e32：2→2.0
    fp_op = 5'd16; int_signed = 1;
    vs2_data = '0; vs2_data[31:0] = 32'd2;
    run(1);
    chk(elem_data[0][31:0] == 32'h4000_0000, "T12 vfcvt.f.x：2→2.0");
    // T13 vfcvt.rtz.x.f.v e32：2.5→2（RTZ 强制）
    fp_op = 5'd17; rtz = 1;
    vs2_data = '0; st32(0, 32'h4020_0000, vs2_data);   // 2.5
    run(1);
    chk(elem_data[0][31:0] == 32'd2, "T13 vfcvt.rtz.x.f：2.5→2");
    int_signed = 0; rtz = 0;

    $display("checks=%0d PASS=%0d FAIL=%0d", n_pass + n_fail, n_pass, n_fail);
    if (n_fail == 0) begin $display("RESULT: PASS"); $finish; end
    else begin $display("RESULT: FAIL"); $fatal(1, "tb_vec_fp FAILED"); end
  end

  // 看门狗
  initial begin
    #100000;
    $display("FAIL: 看门狗超时");
    $fatal(1, "tb_vec_fp TIMEOUT");
  end
endmodule
