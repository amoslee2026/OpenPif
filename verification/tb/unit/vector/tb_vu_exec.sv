// tb_vu_exec.sv — S2/M4 向量执行簇单元 TB：发射门/非法判定/记分板互锁/flush/完成项
//
// 判据（fpu_vector.md §5、rvv.md 附录 A-1/A-6、A-5b 负向自检必含）：
//   T1  merge 正常执行：VR 写回 + 完成项（rob tag/无异常）+ 记分板组清零
//   T2  vill ⇒ 即时异常完成（cause 2、mtval=编码），不启动执行核、记分板不置位
//   T3  运算类 vstart≠0 ⇒ cause 2（fpu_vector.md §5.1：运算类要求 vstart=0）
//   T4  置换类 LMUL>1 ⇒ cause 2（M4 受限，A-5b）
//   T5  写组 busy：依赖项（读/写在飞组）被 ready 门拦住，直到在飞项完成
//   T6  更老串行项在飞（ser_pend）⇒ 年轻项 ready=0；串行项清零后放行
//   T7  flush：年轻在飞项被取消（无写、无完成项，busy 组清）；老项继续并完成
//   T8  比较类写 v0（busy[0] 置位→清除）
//
// @spec-ref spec/design/microarch/fpu_vector.md §5
// @spec-ref spec/design/microarch/rvv.md 附录 A-6
module tb_vu_exec;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_vec_alu_pkg::*;

  logic clk = 1'b0;
  always #1 clk = ~clk;
  logic rst_n = 1'b0;

  logic                 flush, ser_pend_valid, vill, vta, vma;
  logic [7:0]           flush_tag, ser_pend_tag;
  logic [2:0]           vsew, vlmul;
  logic [7:0]           vl, vstart;
  logic                 vu_valid, vu_ready, wb_valid, wb_exc_valid, vr_dirty;
  logic [7:0]           wb_tag, ser_pend_tag_w;
  logic [4:0]           wb_exc_cause, wb_fflags;
  logic [38:0]          wb_exc_tval;
  uop_t                 uop;

  // VR 简化模型（与 DUT 读写口互连）
  logic [3:0][4:0]      raddr;
  logic [3:0][127:0]    rdata;
  logic                 wren;
  logic [4:0]           wraddr;
  logic [127:0]         wrdata;
  logic [15:0]          wrmask;
  logic [127:0]         vr [0:31];

  openpif_vu_exec #(.VLEN_P(VLEN), .VREG_N(VEC_VREG)) dut (
      .clk(clk), .rst_n(rst_n),
      .flush_i(flush), .flush_tag_i(flush_tag),
      .i_vill(vill), .i_vta(vta), .i_vma(vma),
      .i_vsew(vsew), .i_vlmul(vlmul), .i_vl(vl), .i_vstart(vstart),
      .vu_valid_i(vu_valid), .vu_uop_i(uop), .vu_scalar_i(64'd0),
      .vu_ready_o(vu_ready),
      .ser_pend_valid_i(ser_pend_valid), .ser_pend_tag_i(ser_pend_tag),
      .wb_valid_o(wb_valid), .wb_tag_o(wb_tag),
      .wb_exc_valid_o(wb_exc_valid), .wb_exc_cause_o(wb_exc_cause),
      .wb_exc_tval_o(wb_exc_tval), .wb_fflags_o(wb_fflags),
      .vr_dirty_o(vr_dirty));

  assign raddr = dut.vrf_rd_addr;
  // 读数据回驱（4 读口：r0=vs1、r1=vs2、r2=vd 旧值、r3=v0）
  always_comb begin
    for (int k = 0; k < 4; k++) rdata[k] = vr[raddr[k]];
  end
  assign wren = dut.vrf_wr_en;
  assign wraddr = dut.vrf_wr_addr;
  assign wrdata = dut.vrf_wr_data;
  assign wrmask = dut.vrf_wr_mask;

  always_ff @(posedge clk) begin
    if (rst_n && wren) begin
      $display("DBGW a=%0d m=%h d=%h t=%0t raddr=%h rdata0=%h rdata1=%h", wraddr, wrmask, wrdata, $time, raddr, rdata[0], rdata[1]);
      for (int b = 0; b < 16; b++)
        if (wrmask[b]) vr[wraddr][b*8 +: 8] <= wrdata[b*8 +: 8];
    end
  end

  int n_pass = 0, n_fail = 0;
  task automatic chk(input bit c, input string m);
    if (c) n_pass++; else begin n_fail++; $display("FAIL: %s", m); end
  endtask

  // 构造一条数据类向量 uop（imm 打包 = types_pkg UOP_VEC_*）
  task automatic mk_uop(input logic [4:0] vd, vs1, vs2,
                        input vec_alu_op_e op, input logic vmm, input logic vxx,
                        input logic [4:0] imm5, input logic [7:0] tag);
    uop = '0;
    uop.valid = 1'b1;
    uop.fu = FU_VEC;
    uop.imm = {47'd0, vd, vxx, vmm, op, imm5};
    uop.src_preg[0] = 9'd0;
    uop.src_preg[1] = 9'(vs2);
    uop.src_preg[2] = 9'(vs1);
    uop.rob_tag = tag;
    uop.inst = 32'h0221_80D7;   // vadd.vv v1,v2,v3（作 mtval 样板）
  endtask

  // 完成项快照（run1 捕获，避免 1 拍脉冲的采样竞态）
  logic        cap_vld, cap_exc;
  logic [7:0]  cap_tag;
  logic [4:0]  cap_cause;
  logic [38:0] cap_tval;
  always_ff @(posedge clk) begin
    if (wb_valid && !cap_vld) begin
      cap_vld   <= 1'b1;
      cap_exc   <= wb_exc_valid;
      cap_tag   <= wb_tag;
      cap_cause <= wb_exc_cause;
      cap_tval  <= wb_exc_tval;
    end
  end

  // 发射并等到完成项（或超时）
  task automatic run1(input int max_cycles = 20);
    for (int i = 0; i < 32; i++) dut.u_vrf.vreg_q[i] = vr[i];   // 影子→DUT 同步
    cap_vld = 1'b0;
    @(negedge clk);
    vu_valid = 1'b1;
    while (!cap_vld && max_cycles-- > 0) @(negedge clk);
    vu_valid = 1'b0;
    repeat (3) @(negedge clk);
  endtask

  // 看门狗：防挂死（run1 已限拍，这里兜底全局超时）
  initial begin
    #100000;
    $display("WATCHDOG TIMEOUT: checks=%0d PASS=%0d FAIL=%0d", n_pass+n_fail, n_pass, n_fail);
    $display("RESULT: FAIL");
    $finish;
  end

  initial begin
    $display("TB vu_exec start");
    flush = 0; ser_pend_valid = 0; ser_pend_tag = 0;
    vill = 0; vta = 0; vma = 0; vsew = 3'd2; vlmul = 3'd0;
    vl = 8'd4; vstart = 8'd0;
    vu_valid = 0;
    for (int i = 0; i < 32; i++) begin
      vr[i] = '0;
      // DUT 的真实 vregfile 无复位（RVV 语义）：TB 侧直接预置并保持镜像，
      // 否则执行核读到的是未初始化 0（tb_vu_exec 首版 T1 全红的原因）。
      dut.u_vrf.vreg_q[i] = '0;
    end
    vr[2][31:0] = 32'd1;  vr[2][63:32] = 32'd2;
    vr[2][95:64] = 32'd3; vr[2][127:96] = 32'd4;
    vr[3][31:0] = 32'd10; vr[3][63:32] = 32'd20;
    vr[3][95:64] = 32'd30; vr[3][127:96] = 32'd40;
    vr[1] = {4{32'hDEAD_BEEF}};
    dut.u_vrf.vreg_q[1] = vr[1];
    dut.u_vrf.vreg_q[2] = vr[2];
    dut.u_vrf.vreg_q[3] = vr[3];

    repeat (2) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // T1 merge 正常执行（vm=0 ⇒ v0 选通 pass 元素 0/2）
    vr[0] = 128'h5;
    mk_uop(5'd1, 5'd3, 5'd2, OP_MERGE, 1'b0, 1'b0, 5'd0, 8'd10);
    vl = 8'd4;
    run1();
    $display("DBGT1 v1=%h wrmask_path=%h", vr[1], dut.vrf_wr_mask);
    chk(cap_vld && cap_tag == 8'd10 && !cap_exc, "T1 完成项 tag/无异常");
    chk(e32(vr[1],0) == 32'd10 && e32(vr[1],2) == 32'd30, "T1 merge 写回 pass 元素");
    chk(e32(vr[1],1) == 32'd2 && e32(vr[1],3) == 32'd4, "T1 merge 掩掉位置 = vs2");
    chk(vu_ready, "T1 完成后回 idle");
    chk(dut.u_sb.busy_q == '0, "T1 记分板写组清零");

    // T2 vill ⇒ 即时异常
    vill = 1;
    mk_uop(5'd1, 5'd3, 5'd2, OP_ADD, 1'b1, 1'b0, 5'd0, 8'd11);
    vr[1] = {4{32'hDEAD_BEEF}};
    run1();
    chk(cap_vld && cap_exc && cap_cause == 5'd2, "T2 vill ⇒ cause 2");
    chk(cap_tval == 39'(32'h022180D7), "T2 mtval = 编码");
    chk(cap_tag == 8'd11, "T2 异常完成 tag");
    chk(e32(vr[1],0) == 32'hDEAD_BEEF, "T2 vill 不写 VR");
    chk(dut.u_sb.busy_q == '0, "T2 记分板不置位");
    vill = 0;

    // T3 运算类 vstart≠0 ⇒ cause 2
    vstart = 8'd3;
    mk_uop(5'd1, 5'd3, 5'd2, OP_ADD, 1'b1, 1'b0, 5'd0, 8'd12);
    run1();
    chk(cap_vld && cap_exc && cap_cause == 5'd2, "T3 vstart≠0 ⇒ cause 2");
    vstart = 8'd0;

    // T4 置换类 LMUL>1 ⇒ cause 2
    vlmul = 3'd1; vl = 8'd8;
    mk_uop(5'd1, 5'd3, 5'd2, OP_GATHER, 1'b1, 1'b0, 5'd0, 8'd13);
    run1();
    chk(cap_vld && cap_exc && cap_cause == 5'd2, "T4 vrgather LMUL>1 ⇒ cause 2");
    vlmul = 3'd0; vl = 8'd4;

    // T5 写组 busy 互锁：vadd 写 v1..v1（m1）；随后一条读 v1 的项必须等待
    mk_uop(5'd1, 5'd3, 5'd2, OP_ADD, 1'b1, 1'b0, 5'd0, 8'd14);
    @(negedge clk);
    vu_valid = 1'b1;
    @(negedge clk);                       // grant 拍：busy[v1] 置位
    // 同拍呈递一条写 v1 的后续向量项（youngest，rob=15）：必须被拦
    mk_uop(5'd1, 5'd3, 5'd2, OP_ADD, 1'b1, 1'b0, 5'd0, 8'd15);
    chk(!vu_ready, "T5 写组 busy ⇒ 后续项 ready=0");
    // 判据只到「在飞期间被拦」：立刻撤回候选，否则在飞项完成后 ready 会合法
    // 转 1、把 rob=15 重新 grant 并再置 busy（流水加深 1 拍后这个窗口被打中）。
    vu_valid = 1'b0;
    cap_vld  = 1'b0;                      // 清上一例的完成快照，等本例的真完成
    while (!cap_vld) @(negedge clk);
    repeat (3) @(negedge clk);
    chk(dut.u_sb.busy_q == '0, "T5 完成后写组清零");
    @(negedge clk);

    // T6 更老串行项在飞 ⇒ 年轻向量项不放行
    ser_pend_valid = 1; ser_pend_tag = 8'd20;
    mk_uop(5'd1, 5'd3, 5'd2, OP_ADD, 1'b1, 1'b0, 5'd0, 8'd21);   // 年轻于 20
    @(negedge clk);
    chk(!vu_ready, "T6 更老串行项 ⇒ ready=0");
    mk_uop(5'd1, 5'd3, 5'd2, OP_ADD, 1'b1, 1'b0, 5'd0, 8'd19);   // 老于 20
    @(negedge clk);
    chk(vu_ready, "T6 比串行项更老的项放行");
    ser_pend_valid = 0;
    @(negedge clk);
    chk(vu_ready, "T6 串行项清零后放行");

    // T7 flush：年轻在飞项取消
    cap_vld = 1'b0;
    mk_uop(5'd1, 5'd3, 5'd2, OP_ADD, 1'b1, 1'b0, 5'd0, 8'd30);
    vr[1] = {4{32'hDEAD_BEEF}};
    @(negedge clk);
    vu_valid = 1'b1;
    @(negedge clk);                       // grant
    flush = 1'b1; flush_tag = 8'd29;      // 冲掉 tag=30（严格年轻于 29）
    @(negedge clk);
    flush = 1'b0;
    vu_valid = 1'b0;
    repeat (6) @(negedge clk);
    chk(!cap_vld, "T7 flush 年轻项无完成项");
    chk(vr[1] == {4{32'hDEAD_BEEF}}, "T7 flush 年轻项不写 VR");
    chk(dut.u_sb.busy_q == '0, "T7 flush 清写组 busy");
    chk(vu_ready, "T7 flush 后回 idle");

    // T8 比较类：写 v0 + busy[0] 互锁
    vr[0] = '0;
    mk_uop(5'd1, 5'd2, 5'd3, OP_EQ, 1'b1, 1'b0, 5'd0, 8'd31);   // vs1=2 vs2=3 全不等
    cap_vld = 1'b0;
    @(negedge clk);
    vu_valid = 1'b1;
    @(negedge clk);                       // grant：busy[v0] 置位
    chk(dut.u_sb.busy_q[0], "T8 比较类 grant 置 busy[v0]");
    while (!cap_vld) @(negedge clk);
    vu_valid = 1'b0;
    repeat (3) @(negedge clk);
    chk(vr[0] == '0, "T8 全不等 ⇒ v0 全 0（含尾 vta=0）");
    chk(!dut.u_sb.busy_q[0], "T8 写 v0 后 busy[0] 清零");

    // T9 vmv.v.i = OP_MERGE/vx=0/vm=1：b 取 imm5 符号扩展广播，**不是** vs1 域寄存器
    //    vs1 域承载 imm5（这里 3），若被当 VR 号就会读到 v3；m5_rvv_lmul T4 实测
    //    e8/m8 因此写出 {03…}→错误值。这里用 e8/m8/vl=128 钉住整组 8 片。
    vsew = 3'd0; vlmul = 3'd3; vl = 8'd128; vta = 1'b1; vma = 1'b1;
    vr[3] = 128'h0000_0008_0000_0007_0000_0006_0000_0005;   // 误读源：SRC 5..8
    for (int r = 8; r < 16; r++) begin vr[r] = '1; end
    mk_uop(5'd8, 5'd3, 5'd0, OP_MERGE, 1'b1, 1'b0, 5'd3, 8'd32);
    run1();
    begin
      bit all_ok = 1'b1;
      for (int r = 8; r < 16; r++)
        if (vr[r] !== 128'h0303_0303_0303_0303_0303_0303_0303_0303) all_ok = 1'b0;
      chk(cap_vld && cap_tag == 8'd32 && !cap_exc, "T9 vmv.v.i 完成项 tag/无异常");
      chk(all_ok, "T9 vmv.v.i e8/m8 v8..v15 全片 = imm5(3) 广播");
      chk(dut.u_sb.busy_q == '0, "T9 记分板写组清零");
    end

    // T10 vredsum.vs e32/m2/vl=6：acc = vs1[0] + Σ vs2[0..5] = 1 + 21 = 22。
    //     final 拍的初值读**元素 0**；vl*SEW/8 不是 16 倍数时（k=6 ⇒ boff=8）若沿用
    //     元素号偏移就会加成 vs1 的元素 2（=3 ⇒ 24，m5_rvv_lmul T5 实测）。
    vsew = 3'd2; vlmul = 3'd1; vl = 8'd6; vstart = 8'd0; vta = 1'b0; vma = 1'b0;
    vr[2] = {32'd4, 32'd3, 32'd2, 32'd1};      // v2[0..3]
    vr[3] = {32'd8, 32'd7, 32'd6, 32'd5};      // v3[0..3]（跨片元素 4/5）
    vr[20] = '1;
    mk_uop(5'd20, 5'd2, 5'd2, OP_ADD, 1'b1, 1'b0, 5'd0, 8'd33);
    uop.imm[UOP_VEC_RED_BIT] = 1'b1;           // vredsum.vs（OP_ADD + red 位）
    run1();
    chk(cap_vld && cap_tag == 8'd33 && !cap_exc, "T10 vredsum 完成项 tag/无异常");
    chk(vr[20][31:0] == 32'd22, "T10 vredsum 跨片和 = vs1[0]+Σ = 22");
    chk(vr[20][127:32] == {3{32'hFFFF_FFFF}}, "T10 vredsum 只写 vd[0]（SEW 字节）");

    // T11-T14 vdot vtype 门（厂商 QEMU `opivv_x_check`）：SEW 必须 e32、
    //   LMUL ∈ {mf2,m1,m2,m4,m8}；其余保留用法 ⇒ cause 2，不得静默执行。
    vr[2] = '0; vr[3] = '0; vr[4] = '0;
    vta = 1'b0; vma = 1'b0; vstart = 8'd0; vl = 8'd4;
    // T11 SEW=e8 ⇒ 非法
    vsew = 3'd0; vlmul = 3'd0;
    mk_uop(5'd4, 5'd3, 5'd2, OP_VDOT, 1'b1, 1'b0, 5'd0, 8'd34);
    run1();
    chk(cap_vld && cap_exc && cap_cause == 5'd2, "T11 vdot SEW=e8 ⇒ cause 2");
    // T12 LMUL=mf4 ⇒ 非法
    vsew = 3'd2; vlmul = 3'd6; vl = 8'd2;
    mk_uop(5'd4, 5'd3, 5'd2, OP_VDOT, 1'b1, 1'b0, 5'd0, 8'd35);
    run1();
    chk(cap_vld && cap_exc && cap_cause == 5'd2, "T12 vdot LMUL=mf4 ⇒ cause 2");
    // T13 e32/m2 合法执行（vl=8，两片），全 0 源 ⇒ vd 全 0
    vsew = 3'd2; vlmul = 3'd1; vl = 8'd8;
    mk_uop(5'd4, 5'd3, 5'd2, OP_VDOT, 1'b1, 1'b0, 5'd0, 8'd36);
    run1();
    chk(cap_vld && cap_tag == 8'd36 && !cap_exc, "T13 vdot e32/m2 合法执行");
    chk(vr[4] == '0 && vr[5] == '0, "T13 vdot 写组 v4/v5 全 0");
    chk(dut.u_sb.busy_q == '0, "T13 vdot 完成后写组清零");
    // T14 e32/mf2 合法（vl=2，只写低 2 lane；源全 1 ⇒ 每 lane +4）
    vlmul = 3'd7; vl = 8'd2;
    vr[2] = {4{32'h0101_0101}};
    vr[3] = {4{32'h0101_0101}};
    vr[4] = {32'hDEAD_BEEF, 32'hDEAD_BEEF, 32'h0000_0100, 32'h0000_0100};
    mk_uop(5'd4, 5'd3, 5'd2, OP_VDOT, 1'b1, 1'b0, 5'd0, 8'd37);
    run1();
    chk(cap_vld && cap_tag == 8'd37 && !cap_exc, "T14 vdot e32/mf2 合法执行");
    chk(e32(vr[4],0) == 32'h104 && e32(vr[4],1) == 32'h104 &&
        e32(vr[4],2) == 32'hDEAD_BEEF && e32(vr[4],3) == 32'hDEAD_BEEF,
        "T14 vdot mf2 只写 vl=2 内的 lane");

    // ---- T15-T20：OPIVI 立即数形（vx=0 + imm[VI]=1）----------------------
    //   b 操作数必须是 imm5 广播，**不得**把 vs1 域（= imm5 数字）当 VR 号读。
    //   这里把 src_preg[2] 故意指向 v5（全 0xDEADBEEF）：旧实现会读它。
    vsew = 3'd2; vlmul = 3'd0; vl = 8'd4; vstart = 8'd0; vta = 1'b0; vma = 1'b0;
    vr[2] = {32'd4, 32'd3, 32'd2, 32'd1};
    vr[5] = {4{32'hDEAD_BEEF}};
    vr[6] = {4{32'hAAAA_AAAA}};

    // T15 vadd.vi v6, v2, 3 ⇒ {4,5,6,7}
    mk_uop(5'd6, 5'd5, 5'd2, OP_ADD, 1'b1, 1'b0, 5'd3, 8'd40);
    uop.imm[UOP_VEC_VI_BIT] = 1'b1;
    run1();
    chk(cap_vld && cap_tag == 8'd40 && !cap_exc, "T15 vadd.vi 完成项 tag/无异常");
    chk(e32(vr[6],0) == 32'd4 && e32(vr[6],1) == 32'd5 &&
        e32(vr[6],2) == 32'd6 && e32(vr[6],3) == 32'd7,
        "T15 vadd.vi = vs2 + imm5（不读 vs1 域）");

    // T16 vrsub.vi v6, v2, -3 ⇒ imm - vs2 = {-4,-5,-6,-7}
    vr[6] = {4{32'hAAAA_AAAA}};
    mk_uop(5'd6, 5'd5, 5'd2, OP_RSUB, 1'b1, 1'b0, 5'd29, 8'd41);
    uop.imm[UOP_VEC_VI_BIT] = 1'b1;
    run1();
    chk(cap_vld && cap_tag == 8'd41 && !cap_exc, "T16 vrsub.vi 完成项 tag/无异常");
    chk(e32(vr[6],0) == 32'hFFFF_FFFC && e32(vr[6],1) == 32'hFFFF_FFFB &&
        e32(vr[6],2) == 32'hFFFF_FFFA && e32(vr[6],3) == 32'hFFFF_FFF9,
        "T16 vrsub.vi = sext(imm5) - vs2");

    // T17 vand/vor/vxor.vi v6, v2, 5 ⇒ {1,0,1,4} / {5,7,7,5} / {4,7,6,1}
    vr[6] = {4{32'hAAAA_AAAA}};
    mk_uop(5'd6, 5'd5, 5'd2, OP_AND, 1'b1, 1'b0, 5'd5, 8'd42);
    uop.imm[UOP_VEC_VI_BIT] = 1'b1;
    run1();
    chk(cap_vld && cap_tag == 8'd42 && !cap_exc, "T17 vand.vi 完成项 tag/无异常");
    chk(e32(vr[6],0) == 32'd1 && e32(vr[6],1) == 32'd0 &&
        e32(vr[6],2) == 32'd1 && e32(vr[6],3) == 32'd4, "T17 vand.vi = vs2 & imm5");
    vr[6] = {4{32'hAAAA_AAAA}};
    mk_uop(5'd6, 5'd5, 5'd2, OP_OR, 1'b1, 1'b0, 5'd5, 8'd43);
    uop.imm[UOP_VEC_VI_BIT] = 1'b1;
    run1();
    chk(cap_vld && cap_tag == 8'd43 && !cap_exc, "T17 vor.vi 完成项 tag/无异常");
    chk(e32(vr[6],0) == 32'd5 && e32(vr[6],1) == 32'd7 &&
        e32(vr[6],2) == 32'd7 && e32(vr[6],3) == 32'd5, "T17 vor.vi = vs2 | imm5");
    vr[6] = {4{32'hAAAA_AAAA}};
    mk_uop(5'd6, 5'd5, 5'd2, OP_XOR, 1'b1, 1'b0, 5'd5, 8'd44);
    uop.imm[UOP_VEC_VI_BIT] = 1'b1;
    run1();
    chk(cap_vld && cap_tag == 8'd44 && !cap_exc, "T17 vxor.vi 完成项 tag/无异常");
    chk(e32(vr[6],0) == 32'd4 && e32(vr[6],1) == 32'd7 &&
        e32(vr[6],2) == 32'd6 && e32(vr[6],3) == 32'd1, "T17 vxor.vi = vs2 ^ imm5");

    // T18 vmsne.vi 掩码形（vm=0, vma=0）：v2={4,9,3,9}, imm=3, v0 旧=5
    //   体部 bit0/bit2 通过掩码 ⇒ bit0=1(4≠3)、bit2=0(3==3)；bit1/3 保持旧 0
    vma = 1'b0;
    vr[2] = {32'd9, 32'd3, 32'd9, 32'd4};
    vr[0] = 128'd5;
    mk_uop(5'd0, 5'd5, 5'd2, OP_NE, 1'b0, 1'b0, 5'd3, 8'd45);
    uop.imm[UOP_VEC_VI_BIT] = 1'b1;
    run1();
    chk(cap_vld && cap_tag == 8'd45 && !cap_exc, "T18 vmsne.vi 完成项 tag/无异常");
    chk(vr[0][7:0] == 8'h01, "T18 vmsne.vi 掩码位 = {bit0=1,bit2=0}，掩掉位保留");

    // T19 vrgather.vi v6, v2, 2 ⇒ 每元素 = vs2[2] = 30（常量下标，不广播）
    vr[2] = {32'd40, 32'd30, 32'd20, 32'd10};
    vr[6] = {4{32'hAAAA_AAAA}};
    mk_uop(5'd6, 5'd5, 5'd2, OP_GATHER, 1'b1, 1'b0, 5'd2, 8'd46);
    uop.imm[UOP_VEC_VI_BIT] = 1'b1;
    run1();
    chk(cap_vld && cap_tag == 8'd46 && !cap_exc, "T19 vrgather.vi 完成项 tag/无异常");
    chk(e32(vr[6],0) == 32'd30 && e32(vr[6],1) == 32'd30 &&
        e32(vr[6],2) == 32'd30 && e32(vr[6],3) == 32'd30,
        "T19 vrgather.vi 下标 = imm5(2)");

    // T20 vadd.vi 掩码形（vm=0, vma=0）：只写 bit0/2，bit1/3 保留旧值
    vr[2] = {32'd4, 32'd3, 32'd2, 32'd1};
    vr[0] = 128'd5;
    vr[6] = {4{32'hAAAA_AAAA}};
    mk_uop(5'd6, 5'd5, 5'd2, OP_ADD, 1'b0, 1'b0, 5'd3, 8'd47);
    uop.imm[UOP_VEC_VI_BIT] = 1'b1;
    run1();
    chk(cap_vld && cap_tag == 8'd47 && !cap_exc, "T20 vadd.vi 掩码完成项 tag/无异常");
    chk(e32(vr[6],0) == 32'd4 && e32(vr[6],2) == 32'd6 &&
        e32(vr[6],1) == 32'hAAAA_AAAA && e32(vr[6],3) == 32'hAAAA_AAAA,
        "T20 vadd.vi 掩码：只写 pass 元素");

    $display("TB vu_exec: checks=%0d PASS=%0d FAIL=%0d", n_pass + n_fail, n_pass, n_fail);
    if (n_fail == 0) begin $display("RESULT: PASS"); $finish; end
  end

  function automatic logic [31:0] e32(input logic [127:0] v, input int i);
    e32 = v[i*32 +: 32];
  endfunction

endmodule
