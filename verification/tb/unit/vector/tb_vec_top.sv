// tb_vec_top.sv — 向量执行核（P2b 2a）单元 TB：片序 / vl+vstart 窗口 / tail+mask / VR 写回
//
// 判据（期望值全部手算，独立于 RTL 的窗口/掩码实现）：
//   T1 e32,m1 vl=3 vta=0：元素 0..2 写 = vs2+vs1，元素 3 保留旧值
//   T2 同上 vta=1：元素 3 = 0xFFFF_FFFF（agnostic 填 1）
//   T3 vm=0 + v0=0b0101：元素 1/3 保留旧值，0/2 写入
//   T4 e32,m2 vl=4：两片 ⇒ v_d 与 v_d+1 各写 4 个元素（片序）
//   T5 vstart=2：元素 0/1 保留旧值，2/3 写入
//   T6 vmseq（比较类）：结果写 v0 的掩码位（bit0 字节），不写数据 VR
//   T7 vlmul=m1、vl=0：不产生任何写（o_wr_en 恒 0）
`timescale 1ns/1ps

module tb_vec_top;

  import openpif_params_pkg::*;
  import openpif_types_pkg::*;   // vec_alu_op_e（枚举唯一出处；Verilator 不透传包内 import）
  import openpif_vec_alu_pkg::*;

  logic clk = 1'b0;
  always #1 clk = ~clk;
  logic rst_n = 1'b0;

  logic        req_valid, req_ready, flush;
  logic [4:0]  vd, vs2, vs1;
  logic [63:0] scalar;
  vec_alu_op_e op;
  logic [1:0]  vdot_op;
  logic        vx, vm, vta, vma;
  logic [2:0]  vsew, vlmul;
  logic [7:0]  vl, vstart;
  logic [127:0] v0;
  logic [4:0]  rd_vd_a, rd_vs2_a, rd_vs1_a;
  logic [127:0] rd_vd_d, rd_vs2_d, rd_vs1_d;
  logic        wr_en;
  logic [4:0]  wr_addr;
  logic [127:0] wr_data;
  logic [15:0]  wr_mask;
  logic        done;
  logic [7:0]  vstart_out;
  logic [1:0]  vxrm;
  logic        vxsat_out;

  // 简化 VR：TB 内部 32×128（只有被读/写的项有意义）
  logic [127:0] vr [0:31];

  assign rd_vd_d  = vr[rd_vd_a];
  assign rd_vs2_d = vr[rd_vs2_a];
  assign rd_vs1_d = vr[rd_vs1_a];

  openpif_vec_top dut (
      .clk(clk), .rst_n(rst_n), .flush_i(flush),
      .i_req_valid(req_valid), .o_req_ready(req_ready),
      .i_vd(vd), .i_vs2(vs2), .i_vs1(vs1), .i_scalar(scalar), .i_op(op),
      .i_vdot_op(vdot_op),
      .i_vx(vx), .i_vm(vm), .i_vsew(vsew), .i_vlmul(vlmul),
      .i_vta(vta), .i_vma(vma), .i_vl(vl), .i_vstart(vstart), .i_v0(v0),
      .i_vxrm(vxrm),
      .o_rd_vd_addr(rd_vd_a), .i_rd_vd_data(rd_vd_d),
      .o_rd_vs2_addr(rd_vs2_a), .i_rd_vs2_data(rd_vs2_d),
      .o_rd_vs1_addr(rd_vs1_a), .i_rd_vs1_data(rd_vs1_d),
      .o_wr_en(wr_en), .o_wr_addr(wr_addr), .o_wr_data(wr_data), .o_wr_mask(wr_mask),
      .o_done(done), .o_vstart_out(vstart_out), .o_vxsat(vxsat_out));

  int n_pass = 0, n_fail = 0;
  task automatic chk(input bit c, input string m);
    if (c) n_pass++; else begin n_fail++; $display("FAIL: %s", m); end
  endtask

  // VR 写入（字节掩码）
  always_ff @(posedge clk) begin
    if (rst_n && wr_en) begin
      for (int b = 0; b < 16; b++)
        if (wr_mask[b]) vr[wr_addr][b*8 +: 8] <= wr_data[b*8 +: 8];
    end
  end

  // 发一条并跑完（每片一拍 + 1 拍收尾）
  task automatic run_uop;
    @(negedge clk);
    req_valid = 1'b1;
    @(negedge clk);
    req_valid = 1'b0;
    while (!done) @(negedge clk);
    @(negedge clk);
  endtask

  function automatic logic [31:0] e32(input logic [127:0] v, input int i);
    e32 = v[i*32 +: 32];
  endfunction

  initial begin
    req_valid = 0; flush = 0; vd = 1; vs2 = 2; vs1 = 3; scalar = 0;
    op = OP_ADD; vx = 0; vm = 1; vta = 0; vma = 0; vsew = 3'd2; vlmul = 3'd0;
    vl = 0; vstart = 0; v0 = 0; vxrm = 2'd0;

    for (int i = 0; i < 32; i++) vr[i] = '0;


    // 初值：vd=1 全 0xAAAA_AAAA（"旧值"标记）；vs2=2 = {1,2,3,4}；vs1=3 = {10,20,30,40}
    vr[1] = {4{32'hAAAA_AAAA}};
    vr[2][31:0] = 32'd1;   vr[2][63:32] = 32'd2;
    vr[2][95:64] = 32'd3;  vr[2][127:96] = 32'd4;
    vr[3][31:0] = 32'd10;  vr[3][63:32] = 32'd20;
    vr[3][95:64] = 32'd30; vr[3][127:96] = 32'd40;

    repeat (2) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // T0（S2 调试）：merge 独立最小例——v2={F0,F1,F2,F3}、v3={A0,A1,A2,A3}、
    // v0=0b0101 ⇒ 期望 v1={A0,F1,A2,F3}
    vr[2][31:0]=32'hF0; vr[2][63:32]=32'hF1; vr[2][95:64]=32'hF2; vr[2][127:96]=32'hF3;
    vr[3][31:0]=32'hA0; vr[3][63:32]=32'hA1; vr[3][95:64]=32'hA2; vr[3][127:96]=32'hA3;
    vr[1] = {4{32'hBBBB_BBBB}};
    vsew = 3'd2; vlmul = 3'd0; vl = 8'd4; vstart = 0; vta = 0; vma = 0;
    vm = 0; v0 = 128'h5; vx = 0; op = OP_MERGE; vd = 5'd1; vs2 = 5'd2; vs1 = 5'd3;
    run_uop();
    chk(e32(vr[1],0)==32'hA0 && e32(vr[1],1)==32'hF1 &&
        e32(vr[1],2)==32'hA2 && e32(vr[1],3)==32'hF3, "T0 vmerge 最小例");
    op = OP_ADD; vm = 1; v0 = '0;
    vr[1] = {4{32'hAAAA_AAAA}};
    vr[2][31:0] = 32'd1;   vr[2][63:32] = 32'd2;
    vr[2][95:64] = 32'd3;  vr[2][127:96] = 32'd4;
    vr[3][31:0] = 32'd10;  vr[3][63:32] = 32'd20;
    vr[3][95:64] = 32'd30; vr[3][127:96] = 32'd40;

    // T1 vadd.vv e32,m1, vl=3, vta=0
    vl = 8'd3; vta = 0; vm = 1; vstart = 0;
    run_uop();
    chk(e32(vr[1],0) == 32'd11 && e32(vr[1],1) == 32'd22 && e32(vr[1],2) == 32'd33,
        "T1 前 3 元素 = vs2+vs1");
    chk(e32(vr[1],3) == 32'hAAAA_AAAA, "T1 第 4 元素保留旧值（vta=0）");

    // T2 vta=1
    vr[1] = {4{32'hAAAA_AAAA}};
    vta = 1;
    run_uop();
    chk(e32(vr[1],3) == 32'hFFFF_FFFF, "T2 尾部 agnostic 填 1");

    // T3 vm=0 + v0=0b0101（元素 0/2 使能）
    vr[1] = {4{32'hAAAA_AAAA}};
    vta = 0; vm = 0; v0 = 128'h5;
    run_uop();
    chk(e32(vr[1],0) == 32'd11 && e32(vr[1],2) == 32'd33, "T3 使能元素写入");
    chk(e32(vr[1],1) == 32'hAAAA_AAAA, "T3 掩掉元素保留旧值（vma=0）");
    vm = 1; v0 = 0;

    // T4 e32,m2, vl=8 ⇒ 写 vd 与 vd+1（两片）
    //   **源/目的不重叠**：RVV 1.0 对「目的组与任一组源重叠」在 LMUL>1 时定义为
    //   unspecified（组内片序的可见性不作契约）。2026-12-08 流水化（读→算→写
    //   三级）后，片1 的读不再能看到片0 刚写下的值 ⇒ 原用例把 UB 当契约，改为
    //   vs2=6、vs1=7（片0 读 v6/v7、片1 读 v7/v8），判据仍验「读口按组内递增」。
    vr[6] = {4{32'd1}};   vr[7] = {4{32'd10}};   vr[8] = {4{32'd100}};
    vd = 5'd4; vs2 = 5'd6; vs1 = 5'd7; vlmul = 3'd1; vl = 8'd8;
    run_uop();
    chk(e32(vr[4],0) == 32'd11 && e32(vr[4],3) == 32'd11,
        "T4 片0：v4 = v6 + v7 = 1+10");
    chk(e32(vr[5],0) == 32'd110 && e32(vr[5],3) == 32'd110,
        "T4 片1：v5 = v7 + v8 = 10+100（片序读口 = 组内递增）");
    vlmul = 3'd0; vd = 5'd1; vs2 = 5'd2; vs1 = 5'd3;   // 恢复后续用例的源

    // T5 vstart=2：元素 0/1 保留（先恢复源：v2={1,2,3,4}、v3={10,20,30,40}）
    vr[2][31:0] = 32'd1;   vr[2][63:32] = 32'd2;
    vr[2][95:64] = 32'd3;  vr[2][127:96] = 32'd4;
    vr[3][31:0] = 32'd10;  vr[3][63:32] = 32'd20;
    vr[3][95:64] = 32'd30; vr[3][127:96] = 32'd40;
    vr[1] = {4{32'hAAAA_AAAA}};
    vstart = 8'd2; vl = 8'd4;
    run_uop();
    chk(e32(vr[1],0) == 32'hAAAA_AAAA && e32(vr[1],1) == 32'hAAAA_AAAA, "T5 vstart 之前保留");
    chk(e32(vr[1],2) == 32'd33 && e32(vr[1],3) == 32'd44, "T5 vstart 之后写入");
    vstart = 0;

    // T6 vmseq：vs1 == vs2 ⇒ 4 个元素全相等，vd 的 byte0 = 0b1111
    //   掩码类指令写的是 **vd**（不是固定 v0）；这里显式用 vd=0（即 v0）。
    vr[0] = '0; vs1 = 5'd2; vl = 8'd4; vstart = 0;
    op = OP_EQ; vd = 5'd0;
    run_uop();
    chk(vr[0][7:0] == 8'h0F, "T6 比较类写 vd(=v0) 掩码位（0x0F）");
    op = OP_ADD; vs1 = 5'd3; vd = 5'd1;

    // T8 .vx：标量广播（vs2 + 5）
    vr[2][31:0] = 32'd1;   vr[2][63:32] = 32'd2;
    vr[2][95:64] = 32'd3;  vr[2][127:96] = 32'd4;
    vr[1] = {4{32'hAAAA_AAAA}};
    vx = 1'b1; scalar = 64'd5; vl = 8'd4; vta = 0; vm = 1; vstart = 0;
    run_uop();
    chk(e32(vr[1],0) == 32'd6 && e32(vr[1],1) == 32'd7 &&
        e32(vr[1],2) == 32'd8 && e32(vr[1],3) == 32'd9, "T8 .vx 标量广播 = vs2+5");
    vx = 1'b0; scalar = 64'd0;

    // T9 vma=1：被掩掉的元素填全 1
    vr[1] = {4{32'hAAAA_AAAA}};
    vm = 1'b0; v0 = 128'h5; vma = 1'b1; vl = 8'd4;
    run_uop();
    chk(e32(vr[1],0) == 32'd11 && e32(vr[1],2) == 32'd33, "T9 vma=1 使能元素照常写");
    chk(e32(vr[1],1) == 32'hFFFF_FFFF, "T9 vma=1 被掩元素填 1");
    vm = 1'b1; v0 = 0; vma = 1'b0;

    // T7 vl=0：不写
    vr[1] = {4{32'hAAAA_AAAA}};
    vl = 8'd0;
    run_uop();
    chk(vr[1] == {4{32'hAAAA_AAAA}}, "T7 vl=0 不写 VR");

    // T10 flush：LMUL=2 进行中冲掉 ⇒ 后续片不写、busy 归零
    vr[2][31:0] = 32'd1;   vr[2][63:32] = 32'd2;
    vr[2][95:64] = 32'd3;  vr[2][127:96] = 32'd4;
    vr[3][31:0] = 32'd10;  vr[3][63:32] = 32'd20;
    vr[3][95:64] = 32'd30; vr[3][127:96] = 32'd40;
    vr[4] = {4{32'h1111_1111}}; vr[5] = {4{32'h2222_2222}};
    vd = 5'd4; vs2 = 5'd2; vs1 = 5'd3; vlmul = 3'd1; vl = 8'd8;
    @(negedge clk); req_valid = 1'b1;
    @(negedge clk); req_valid = 1'b0;
    @(negedge clk); flush = 1'b1;      // 片0 刚执行完/正在执行时冲
    @(negedge clk); flush = 1'b0;
    repeat (3) @(negedge clk);
    chk(req_ready === 1'b1, "T10 flush 后回 idle（可接新请求）");
    chk(vr[5] === {4{32'h2222_2222}}, "T10 flush 后续片不写（v5 保持）");
    vlmul = 3'd0; vd = 5'd1; vs2 = 5'd2; vs1 = 5'd3;

    // ---- S2 扩展：v0 多字节比较 / merge / vmv / 置换类（LMUL=1）------------

    // T11 e8 比较：16 元素谓词写 v0 的 **byte0+byte1**（修复 P2b 2a 只写 bit0 字节）
    vr[0] = '0;
    vr[2] = {4{32'h0302_0100}};          // e8 元素 0..15 = 0,1,2,3,0,1,2,3,...
    vr[3][7:0] = 8'd2;                   // vs1 标量? 不——e8 .vv：vs1 元素全=2
    vr[3] = {16{8'd2}};
    vsew = 3'd0; vl = 8'd10; vta = 1; vm = 1; op = OP_EQ;  // 元素 0..9：0/1/2 相等⇒偶数位
    vd = 5'd0;
    run_uop();
    // 元素 e（0..9）= {0,1,2,3,0,1,2,3,0,1}，vs1 全 2 ⇒ 谓词=1 当 e≡2 (mod 4)
    //   ⇒ e=2/6 ⇒ byte0（e0..7）= 0x44；byte1（e8..15）= e8/e9 谓词 0 +
    //   e10..15 尾部 vta=1 填 1 ⇒ 0xFC
    chk(vr[0][7:0] == 8'b0100_0100 && vr[0][15:8] == 8'b1111_1100,
        "T11 e8 比较写 v0 两字节（谓词 e=2/6 + 尾部 agnostic）");
    chk(vr[0][15:10] == 6'b111111, "T11 v0 尾部 agnostic 填 1");
    vsew = 3'd2; vta = 0; vl = 8'd4; op = OP_ADD; vd = 5'd1;
    // 恢复 T1 时代的源/旧值（T11 已把 v2 改成 e8 图案）
    vr[2][31:0] = 32'd1;   vr[2][63:32] = 32'd2;
    vr[2][95:64] = 32'd3;  vr[2][127:96] = 32'd4;
    vr[3][31:0] = 32'd10;  vr[3][63:32] = 32'd20;
    vr[3][95:64] = 32'd30; vr[3][127:96] = 32'd40;
    vr[0] = '0;

    // T12 vmerge.vvm：v0 选 vs1，否则 vs2（合并语义——掩掉位置 = vs2 元素）
    vr[1] = {4{32'hAAAA_AAAA}};
    vr[3][31:0] = 32'd10;  vr[3][63:32] = 32'd20;
    vr[3][95:64] = 32'd30; vr[3][127:96] = 32'd40;
    v0 = 128'h5; vm = 0; op = OP_MERGE;   // 元素 0/2 取 vs1(10/30)，1/3 取 vs2(2/4)
    run_uop();
    $display("DBG12 v1=%h", vr[1]);
    chk(e32(vr[1],0) == 32'd10 && e32(vr[1],1) == 32'd2 &&
        e32(vr[1],2) == 32'd30 && e32(vr[1],3) == 32'd4,
        "T12 vmerge.vvm = v0 ? vs1 : vs2");
    vm = 1; v0 = '0; op = OP_ADD;

    // T13 vmv.v.v：整组复制。RVV 1.0 里源寄存器落在 **vs1 字段**（vs2=0，
    // 与 golden ISS exec_rvv_arith.go「vmv.v.v 的源在 vs1 域」同口径）；
    // 此处 vs1=v3={10,20,30,40}。
    vr[1] = {4{32'hAAAA_AAAA}};
    op = OP_VMV; vl = 8'd4;
    run_uop();
    chk(e32(vr[1],0) == 32'd10 && e32(vr[1],1) == 32'd20 &&
        e32(vr[1],2) == 32'd30 && e32(vr[1],3) == 32'd40,
        "T13 vmv.v.v 复制 vs1（源在 vs1 字段）");
    op = OP_ADD;

    // T14 vslideup.vx off=2：[0,2) 保留、[2,4) = vs2[0..1]；尾部(vta=0)保留
    vr[1] = {4{32'hAAAA_AAAA}};
    vr[2][31:0] = 32'd1; vr[2][63:32] = 32'd2;
    vr[2][95:64] = 32'd3; vr[2][127:96] = 32'd4;
    vx = 1'b1; scalar = 64'd2; op = OP_SLIDEUP; vl = 8'd4;
    run_uop();
    $display("DBGT14 v1=%h", vr[1]);
    chk(e32(vr[1],0) == 32'hAAAA_AAAA && e32(vr[1],1) == 32'hAAAA_AAAA &&
        e32(vr[1],2) == 32'd1 && e32(vr[1],3) == 32'd2,
        "T14 vslideup off=2 只写 [2,4)");
    vx = 1'b0; scalar = 64'd0; op = OP_ADD;

    // T15 vslidedown.vi off=1：vd[e]=vs2[e+1]；源越界（e=3）按 tail（vta=0 保留）
    vr[1] = {4{32'hAAAA_AAAA}};
    scalar = 64'd1; op = OP_SLIDEDOWN;
    run_uop();
    chk(e32(vr[1],0) == 32'd2 && e32(vr[1],1) == 32'd3 && e32(vr[1],2) == 32'd4 &&
        e32(vr[1],3) == 32'hAAAA_AAAA,
        "T15 vslidedown off=1，源越界保留（vta=0）");
    // T15b vta=1：源越界位置填 1
    vr[1] = {4{32'hAAAA_AAAA}};
    vta = 1;
    run_uop();
    chk(e32(vr[1],3) == 32'hFFFF_FFFF, "T15b vslidedown 源越界 + vta=1 填 1");
    vta = 0; scalar = 64'd0; op = OP_ADD;

    // T16 vslide1up.vx：vd[0]=标量、vd[e]=vs2[e-1]
    vr[1] = {4{32'hAAAA_AAAA}};
    vx = 1'b1; scalar = 64'd99; op = OP_SLIDE1UP;
    run_uop();
    chk(e32(vr[1],0) == 32'd99 && e32(vr[1],1) == 32'd1 &&
        e32(vr[1],2) == 32'd2 && e32(vr[1],3) == 32'd3,
        "T16 vslide1up vd[0]=标量、其余上移");
    vx = 1'b0; scalar = 64'd0; op = OP_ADD;

    // T17 vslide1down.vx：vd[e]=vs2[e+1]；e=3 源越界 → tail（vta=0 保留）
    vr[1] = {4{32'hAAAA_AAAA}};
    vx = 1'b1; op = OP_SLIDE1DOWN;
    run_uop();
    chk(e32(vr[1],0) == 32'd2 && e32(vr[1],1) == 32'd3 &&
        e32(vr[1],2) == 32'd4 && e32(vr[1],3) == 32'hAAAA_AAAA,
        "T17 vslide1down 下移、末元素保留");
    vx = 1'b0; op = OP_ADD;

    // T18 vrgather.vv：下标来自 vs1 元素（1,0,3,2）→ 交叉；越界下标 ⇒ 0
    vr[1] = {4{32'hAAAA_AAAA}};
    vr[3][31:0] = 32'd1; vr[3][63:32] = 32'd0;
    vr[3][95:64] = 32'd3; vr[3][127:96] = 32'd2;
    op = OP_GATHER; vl = 8'd4;
    run_uop();
    chk(e32(vr[1],0) == 32'd2 && e32(vr[1],1) == 32'd1 &&
        e32(vr[1],2) == 32'd4 && e32(vr[1],3) == 32'd3,
        "T18 vrgather.vv 按下标取数");
    // T18b 越界下标（idx=9 ≥ 4 元素？——组元素数=4，idx≥4 ⇒ 0）
    vr[1] = {4{32'hAAAA_AAAA}};
    vr[3][31:0] = 32'd9;
    vl = 8'd1;
    run_uop();
    chk(e32(vr[1],0) == 32'd0, "T18b vrgather 越界下标写 0");
    op = OP_ADD; vl = 8'd4;

    // T19 vcompress.vm：选择子=vs1 位（0101）→ 打包 vs2 的 0/2 号元素
    vr[1] = {4{32'hAAAA_AAAA}};
    vr[3] = 128'h5;                       // 选择子位 0/2
    op = OP_COMPRESS; vm = 1; vl = 8'd4;
    run_uop();
    chk(e32(vr[1],0) == 32'd1 && e32(vr[1],1) == 32'd3 &&
        e32(vr[1],2) == 32'hAAAA_AAAA && e32(vr[1],3) == 32'hAAAA_AAAA,
        "T19 vcompress 按 vs1 位打包（尾项 vta=0 保留）");
    op = OP_ADD; vm = 1;

    // ---- G2：th.vmaqa* 点积累加（OP_VDOT，acc_in = vd 旧值）---------------
    // 语义 = 厂商 QEMU：SEW 必须 e32；操作数恒 8 bit（4 个/32 bit lane）；
    //   lane i += Σ_j a[4i+j]×b[4i+j]；v0[4i+j] 逐乘积掩码；i≥vl 不写。
    // T20 vmaqa.vv：vs2 字节 {1,2,3,4}；vs1 字节 {10,20,30,40}
    //   lane0 = 10×1+20×2+30×3+40×4 = 300；lane1..3 元素=0 ⇒ 0
    vr[1] = '0;
    vr[2] = 128'h04_03_02_01;
    vr[3] = 128'h28_1E_14_0A;
    vsew = 3'd2; vlmul = 3'd0; vl = 8'd4; vm = 1; vx = 0; scalar = 64'd0;
    op = OP_VDOT; vdot_op = 2'd0;               // VDOT_SS
    run_uop();
    chk(e32(vr[1],0) == 32'd300 && e32(vr[1],1) == 32'd0 &&
        e32(vr[1],2) == 32'd0 && e32(vr[1],3) == 32'd0,
        "T20 vmaqa.vv e32：lane0=Σ vs1×vs2（S32 环绕）");
    // T20b 累加性：再跑一遍 ⇒ lane0 = 600
    run_uop();
    chk(e32(vr[1],0) == 32'd600, "T20b vmaqa.vv 累加到旧 vd（读-改-写）");
    // T21 vmaqau.vx：vs2 字节 {1,2,3,4}，标量打包 {1,2,3,4}
    //   ⇒ 1×1+2×2+3×3+4×4 = 30（验证按 byte j 取标量）
    vr[1] = '0;
    vsew = 3'd2; vx = 1; scalar = 64'h0000_0000_0403_0201; vdot_op = 2'd1;   // VDOT_UU
    run_uop();
    chk(e32(vr[1],0) == 32'd30, "T21 vmaqau.vx e32：标量按 byte j 打包");
    // T22 掩码版 vmaqa.vv：v0=0b0010（lane0 的 j=1 源字节参与）
    //   vs2 字节 {1,2}；vs1 {10,20} ⇒ 仅 20×2=40
    vr[1] = '0;
    vr[2] = 128'h0000_0201;
    vr[3] = 128'h0000_140A;
    v0 = 128'h2; vm = 0; vx = 0; scalar = 64'd0; vsew = 3'd2;
    op = OP_VDOT; vdot_op = 2'd0;
    run_uop();
    chk(e32(vr[1],0) == 32'd40 && e32(vr[1],1) == 32'd0,
        "T22 vmaqa.vv 掩码：仅 v0=1 的源字节累加");
    // T23 tail undisturbed：vl=2 ⇒ 只写 lane0/1，lane2/3 保留旧值
    vr[1] = {32'hAAAA_AAAA, 32'hAAAA_AAAA, 32'd0, 32'd0};
    vr[2] = 128'h04_03_02_01;
    vr[3] = 128'h28_1E_14_0A;
    v0 = '1; vm = 1; vx = 0; vl = 8'd2; vsew = 3'd2; vlmul = 3'd0;
    op = OP_VDOT; vdot_op = 2'd0;
    run_uop();
    chk(e32(vr[1],0) == 32'd300 && e32(vr[1],1) == 32'd0 &&
        e32(vr[1],2) == 32'hAAAA_AAAA && e32(vr[1],3) == 32'hAAAA_AAAA,
        "T23 vmaqa.vv vl=2：lane2/3 tail 不动");
    // T24 LMUL=m2 掩码片基：vl=8，v0 只有 bit17（第二片 lane0 的 j=1）
    //   vd=v8（vr8/vr9）、vs2=v2（vr2/vr3）、vs1=v4（vr4/vr5）
    //   lane4 = 0x1111_1111 + vs1[17]×vs2[17] = 0x1111_1111 + 3×2
    vd = 5'd8; vs2 = 5'd2; vs1 = 5'd4;
    vr[8] = {4{32'hA5A5_A5A5}};
    vr[9] = {4{32'hA5A5_A5A5}};
    vr[2] = {4{32'h0202_0202}};
    vr[3] = {4{32'h0202_0202}};
    vr[4] = {4{32'h0101_0101}};
    vr[5] = {4{32'h0303_0303}};
    vr[9][31:0] = 32'h1111_1111;
    v0 = 128'h2_0000; vm = 0; vlmul = 3'd1; vl = 8'd8;
    run_uop();
    chk(e32(vr[8],0) == 32'hA5A5_A5A5 && e32(vr[9],0) == 32'h1111_1117 &&
        e32(vr[9],1) == 32'hA5A5_A5A5,
        "T24 vmaqa.vv m2：第二片掩码位基址 +16/片");
    op = OP_ADD; vm = 1; vx = 0; vsew = 3'd2; vlmul = 3'd0; vl = 8'd4;
    vd = 5'd1; vs2 = 5'd2; vs1 = 5'd3;
    v0 = '0; scalar = 64'd0;

    // ===== FV-09：移位 / 乘 / 乘加 / 进位链 / vid / 饱和 / 定点 ============
    //  这些用例钉「decode → vu_exec → vec_top 的集成语义」，元素级穷举在
    //  tb_vec_alu（4 种 SEW × 全 op × 4 种 vxrm × 3 种 cin）。
    begin
      // ---- T25 vsll.vv（.vv；移位量取低 log2(SEW) 位）-------------------
      vr[1] = {16{8'hAA}};
      vr[2] = {16{8'd1}};
      vr[3] = {16{8'd3}};
      vsew = 3'd0; vlmul = 3'd0; vl = 8'd4; vm = 1; vta = 0; vma = 0; vx = 0;
      op = OP_SLL; vd = 5'd1; vs2 = 5'd2; vs1 = 5'd3;
      run_uop();
      chk(vr[1][7:0] === 8'd8 && vr[1][15:8] === 8'd8 &&
          vr[1][23:16] === 8'd8 && vr[1][31:24] === 8'd8, "T25 vsll.vv e8 = 1<<3");
      chk(vr[1][39:32] === 8'hAA, "T25 尾部（vl=4 之后）保留旧值");

      // ---- T26 vsll.vx / vsll.vi（标量/立即数广播）---------------------
      vr[1] = {16{8'h00}};
      vr[2] = {16{8'd1}};
      vx = 1'b1; scalar = 64'd5; op = OP_SLL;
      run_uop();
      chk(vr[1][7:0] === 8'd32 && vr[1][15:8] === 8'd32, "T26 vsll.vx e8 = 1<<5");
      vx = 1'b0; scalar = 64'd0;
      vr[1] = {16{8'h00}};
      // `.vi` 在 vu_exec 已折进「标量广播」（req_b_scalar = vx|vi），本层只看到
      // i_vx=1 ⇒ 这里与 .vx 同口径驱动。
      scalar = 64'd2; op = OP_SLL; vx = 1'b1;
      run_uop();
      chk(vr[1][7:0] === 8'd4, "T26 vsll.vi e8 = 1<<2");
      scalar = 64'd0; vx = 1'b0;

      // ---- T27 vmulh / vmulhu / vmulhsu（e8 高位半）---------------------
      vr[1] = {16{8'h00}};
      vr[2] = {16{8'h80}};            // -128
      vr[3] = {16{8'h80}};            // -128
      op = OP_MULH;
      run_uop();
      chk(vr[1][7:0] === 8'h40, "T27 vmulh e8：(-128×-128)>>8 = 0x40");
      vr[1] = {16{8'h00}};
      op = OP_MULHU;
      run_uop();
      chk(vr[1][7:0] === 8'h40, "T27 vmulhu e8：(128×128)>>8 = 0x40");
      vr[1] = {16{8'h00}};
      vr[3] = {16{8'h80}};            // 无符号 128
      op = OP_MULHSU;
      run_uop();
      chk(vr[1][7:0] === 8'hC0, "T27 vmulhsu e8：(-128×128)>>8 = 0xC0");
      // vmul 低半
      vr[1] = {16{8'h00}};
      vr[2] = {16{8'h10}}; vr[3] = {16{8'h11}};
      op = OP_MUL;
      run_uop();
      chk(vr[1][7:0] === 8'h10 * 8'h11, "T27 vmul e8 低半 = 0x10×0x11");

      // ---- T28 vmacc.vv：第三源 = 旧 vd ---------------------------------
      //   vd=1 旧 {1,2,3,4}；vs2=2 {10,20,30,40}；vs1=3 {2,2,2,2}
      //   ⇒ vd = 旧 vd + vs1×vs2 = {21,42,63,84}
      vr[1] = {16{8'h00}};
      vr[1][7:0] = 8'd1;  vr[1][15:8] = 8'd2;
      vr[1][23:16] = 8'd3; vr[1][31:24] = 8'd4;
      vr[2] = {16{8'h00}};
      vr[2][7:0] = 8'd10; vr[2][15:8] = 8'd20;
      vr[2][23:16] = 8'd30; vr[2][31:24] = 8'd40;
      vr[3] = {16{8'd2}};
      op = OP_MACC;
      run_uop();
      chk(vr[1][7:0] === 8'd21 && vr[1][15:8] === 8'd42 &&
          vr[1][23:16] === 8'd63 && vr[1][31:24] === 8'd84,
          "T28 vmacc.vv e8 = 旧vd + vs1×vs2");
      // vnmsac：旧 vd − vs1×vs2 ⇒ 1-20 = 0xED
      vr[1] = {16{8'h00}};
      vr[1][7:0] = 8'd1;
      op = OP_NMSAC;
      run_uop();
      chk(vr[1][7:0] === 8'hED, "T28 vnmsac e8 = 旧vd − vs1×vs2");
      // vmadd：vs2 + vs1×旧vd ⇒ 10 + 3×2 = 16。
      //   **必须让三个操作数互不相同**：vd=1 时 a + b×c 与 b + a×c 会退化相等，
      //   2026-12-11 的 vmadd 操作数互换 bug 就是这样漏过旧用例的（core 级
      //   rvv_alu 的 lane3 才暴露）。
      vr[1] = {16{8'h00}};
      vr[1][7:0] = 8'd2;
      vr[2] = {16{8'd10}}; vr[3] = {16{8'd3}};
      op = OP_MADD;
      run_uop();
      chk(vr[1][7:0] === 8'd16, "T28 vmadd e8 = vs2 + vs1×旧vd（操作数不可交换）");
      // vnmsub：vs2 − vs1×旧vd ⇒ 10 − 3×2 = 4（互换实现会给 3 − 20 = 0xEF）
      vr[1] = {16{8'h00}};
      vr[1][7:0] = 8'd2;
      op = OP_NMSUB;
      run_uop();
      chk(vr[1][7:0] === 8'd4, "T28 vnmsub e8 = vs2 − vs1×旧vd");

      // ---- T29 vadc.vvm：v0 同时是掩码与进位入（只有掩码形）-------------
      //   vs2={01,FF,80,7F} vs1={02,01,80,7F} v0=0b0101
      //   e0=1+2+1=4（写）；e1 掩掉（保留 0xAA）；e2=0x80+0x80+1=0x01（写）；
      //   e3 掩掉
      vr[1] = {16{8'hAA}};
      vr[2] = {16{8'h00}}; vr[2][7:0]=8'h01; vr[2][15:8]=8'hFF;
      vr[2][23:16]=8'h80; vr[2][31:24]=8'h7F;
      vr[3] = {16{8'h00}}; vr[3][7:0]=8'h02; vr[3][15:8]=8'h01;
      vr[3][23:16]=8'h80; vr[3][31:24]=8'h7F;
      vm = 0; v0 = 128'h5; op = OP_VADC;
      run_uop();
      chk(vr[1][7:0] === 8'd4 && vr[1][23:16] === 8'h01, "T29 vadc e8 进位入 = v0[e]");
      chk(vr[1][15:8] === 8'hAA && vr[1][31:24] === 8'hAA, "T29 vadc 非活跃元素保留旧值");

      // ---- T29b vadc e32：与 core 级 rvv_alu 完全同值（-1,1,2,0x80000000）--
      //   e0: -1+1+1 = 1；e2: 2+(-1)+1 = 2；e1/e3 掩掉 ⇒ 保留旧值 7
      vr[1] = {4{32'd7}};
      vr[2] = {32'h8000_0000, 32'd2, 32'd1, 32'hFFFF_FFFF};
      vr[3] = {32'h8000_0000, 32'hFFFF_FFFF, 32'd1, 32'd1};
      vsew = 3'd2; vlmul = 3'd0; vl = 8'd4; vm = 0; v0 = 128'h5; vta = 0; vma = 0;
      op = OP_VADC;
      run_uop();
      chk(e32(vr[1],0) === 32'd1 && e32(vr[1],2) === 32'd2,
          "T29b vadc e32 活跃元素 = vs2+b+v0[e]");
      chk(e32(vr[1],1) === 32'd7 && e32(vr[1],3) === 32'd7,
          "T29b vadc e32 掩掉元素保留旧值");
      vsew = 3'd0;                      // 恢复 e8（后续 T30 起是 e8 用例）

      // ---- T30 vsbc.vvm：借位入 = v0[e] --------------------------------
      //   T29b 把 v2/v3 换成了 e32 图案，这里重建 e8 源（与 T29 同值）
      vr[2] = {16{8'h00}}; vr[2][7:0]=8'h01; vr[2][15:8]=8'hFF;
      vr[2][23:16]=8'h80; vr[2][31:24]=8'h7F;
      vr[3] = {16{8'h00}}; vr[3][7:0]=8'h02; vr[3][15:8]=8'h01;
      vr[3][23:16]=8'h80; vr[3][31:24]=8'h7F;
      vr[1] = {16{8'hAA}};
      op = OP_VSBC;
      run_uop();
      chk(vr[1][7:0] === 8'hFE && vr[1][23:16] === 8'hFF, "T30 vsbc e8 借位入 = v0[e]");
      chk(vr[1][15:8] === 8'hAA, "T30 vsbc 非活跃元素保留旧值");

      // ---- T31 vmadc.vvm：进位出写**目的寄存器**的位，且不做元素掩码 ----
      //   vd=5（不是 v0）；e0:1+2+1=4→进位0；e1:FF+1+0=0x100→1；
      //   e2:80+80+1=0x101→1；e3:7F+7F+0=0xFE→0 ⇒ bit[3:0]=0b0110
      vr[5] = {16{8'h00}};
      vr[5][7:0] = 8'h3C;                  // 旧掩码（尾部保持）
      vd = 5'd5; vm = 0; v0 = 128'h5; op = OP_VMADC;
      run_uop();
      chk(vr[5][7:0] === 8'h36, "T31 vmadc.vvm 进位出 = 0b0110（尾部保留旧位 0x30）");
      chk(vr[5][15:8] === 8'h00, "T31 vmadc 只写 vl 内位（第 2 字节保持）");

      // ---- T32 vmsbc.vvm：借位出（e3: 00-01-0 ⇒ 借位 1）---------------
      //   e0:1-2-1→1；e1:FF-1-0→0；e2:80-80-1→1；e3:0-1-0→1 ⇒ 0b1101
      vr[2][31:24] = 8'h00;  vr[3][31:24] = 8'h01;
      vr[5] = {16{8'h00}};
      op = OP_VMSBC;
      run_uop();
      chk(vr[5][7:0] === 8'h0D, "T32 vmsbc.vvm 借位出 = 0b1101");
      // vmadc.vv（vm=1）：进位入 = 0。e0:1+2=3→0；e1:FF+1=0x100→1；
      //   e2:80+80=0x100→1；e3:0+1=1→0 ⇒ 0b0110（与 vm=0 的 cin 无关性对照）
      vr[5] = {16{8'h00}};
      vm = 1; v0 = '0; op = OP_VMADC;
      run_uop();
      chk(vr[5][7:0] === 8'h06, "T32 vmadc.vv（vm=1）进位入 = 0");
      vm = 1;

      // ---- T33 vid.v：元素号（e8，含 LMUL=2 跨片扁平号）----------------
      vr[4] = {16{8'hAA}};
      vd = 5'd4; vsew = 3'd0; vlmul = 3'd0; vl = 8'd8; vm = 1; v0 = '0;
      op = OP_VID;
      run_uop();
      chk(vr[4][7:0] === 8'd0 && vr[4][15:8] === 8'd1 && vr[4][63:56] === 8'd7,
          "T33 vid.v e8 vl=8：vd[k] = k");
      chk(vr[4][71:64] === 8'hAA, "T33 vid.v 尾部保留旧值");
      // 跨片元素号：e32/m2（每片 4 元素），vl=8 ⇒ 片0 = 0..3、片1 = 4..7
      vr[6] = {4{32'hAAAA_AAAA}}; vr[7] = {4{32'hAAAA_AAAA}};
      vd = 5'd6; vsew = 3'd2; vlmul = 3'd1; vl = 8'd8;
      run_uop();
      chk(e32(vr[6],0) === 32'd0 && e32(vr[6],3) === 32'd3,
          "T33 vid.v e32/m2 片0 = 0..3");
      chk(e32(vr[7],0) === 32'd4 && e32(vr[7],3) === 32'd7,
          "T33 vid.v e32/m2 片1 = 4..7（组内扁平元素号）");
      vlmul = 3'd0; vsew = 3'd0;

      // ---- T34 vsaddu / vssubu：饱和 + vxsat --------------------------
      //   e8：10+01=11 不饱和；FF+01 ⇒ FF 饱和；80+80 ⇒ FF 饱和；7F+80=FF 不饱和
      vr[1] = {16{8'h00}};
      vr[2] = {16{8'h00}}; vr[2][7:0]=8'h10; vr[2][15:8]=8'hFF;
      vr[2][23:16]=8'h80; vr[2][31:24]=8'h7F;
      vr[3] = {16{8'h00}}; vr[3][7:0]=8'h01; vr[3][15:8]=8'h01;
      vr[3][23:16]=8'h80; vr[3][31:24]=8'h80;
      vd = 5'd1; op = OP_SADDU;
      run_uop();
      chk(vr[1][7:0] === 8'h11 && vr[1][15:8] === 8'hFF &&
          vr[1][23:16] === 8'hFF && vr[1][31:24] === 8'hFF,
          "T34 vsaddu e8 饱和到 FF");
      chk(vxsat_out === 1'b1, "T34 vsaddu 溢出置 vxsat");
      // 不饱和 ⇒ vxsat 清零（02+03=05）
      vr[1] = {16{8'h00}};
      vr[2] = {16{8'h02}}; vr[3] = {16{8'h03}};
      run_uop();
      chk(vr[1][7:0] === 8'h05, "T34 vsaddu 不溢出仍相加");
      chk(vxsat_out === 1'b0, "T34 不溢出 ⇒ vxsat 不置位");
      // vssubu：00-01 ⇒ 0（饱和）；05-05 ⇒ 0；07-03 = 04
      vr[1] = {16{8'h00}};
      vr[2] = {16{8'h00}}; vr[2][7:0]=8'h00; vr[2][15:8]=8'h05; vr[2][23:16]=8'h07;
      vr[3] = {16{8'h00}}; vr[3][7:0]=8'h01; vr[3][15:8]=8'h05; vr[3][23:16]=8'h03;
      op = OP_SSUBU;
      run_uop();
      chk(vr[1][7:0] === 8'h00 && vr[1][15:8] === 8'h00 && vr[1][23:16] === 8'h04,
          "T34 vssubu e8 下溢取 0");
      chk(vxsat_out === 1'b1, "T34 vssubu 下溢置 vxsat");

      // ---- T35 vaadd：vxrm 4 种舍入经 vec_top 生效 ---------------------
      //   e8 无符号/有符号同值下的平均：a=01,b=02 ⇒ 和 3
      //     RNU=(3+1)>>1=2；RNE=(3+1)>>1=2（3 的 bit1=1 ⇒ 3+1=4>>1=2）；
      //     RDN=3>>1=1；ROD=(3>>1)|1=1|1=1
      vr[2] = {16{8'h01}}; vr[3] = {16{8'h02}};
      op = OP_AADD; vd = 5'd1;
      for (int md = 0; md < 4; md++) begin
        vr[1] = {16{8'h00}};
        vxrm = 2'(md);
        run_uop();
        unique case (md)
          0: chk(vr[1][7:0] === 8'd2, "T35 vaadd RNU = 2");
          1: chk(vr[1][7:0] === 8'd2, "T35 vaadd RNE = 2");
          2: chk(vr[1][7:0] === 8'd1, "T35 vaadd RDN = 1");
          default: chk(vr[1][7:0] === 8'd1, "T35 vaadd ROD = 1");
        endcase
      end
      vxrm = 2'd0;

      // ---- T36 vsmul：舍入 + 饱和（1×0x40 = 0.5 ulp ⇒ 4 种舍入各不相同）--
      //   e8：a=01（1）、b=40（64）⇒ 乘积 64，右移 SEW-1=7：
      //     RNU=(64+64)>>7=1；RNE=(64+0+64-1)>>7=0；RDN=0；ROD=0|1=1
      vr[2] = {16{8'h01}}; vr[3] = {16{8'h40}};
      op = OP_SMUL;
      for (int md = 0; md < 4; md++) begin
        vr[1] = {16{8'h00}};
        vxrm = 2'(md);
        run_uop();
        unique case (md)
          0: chk(vr[1][7:0] === 8'd1, "T36 vsmul RNU = 1");
          1: chk(vr[1][7:0] === 8'd0, "T36 vsmul RNE = 0（tie 到偶）");
          2: chk(vr[1][7:0] === 8'd0, "T36 vsmul RDN = 0");
          default: chk(vr[1][7:0] === 8'd1, "T36 vsmul ROD = 1");
        endcase
      end
      // 饱和：0x7F × 0x7F（127×127 = 16129；>>7 = 126（RNU: (16129+64)>>7 = 126））
      //   用 0x40×0x7F：64×127 = 8128；>>7 = 63.5 → RNU 64；不饱和。
      //   改用 0x7F×0x7F 与 0x80×0x40（-128×64 = -8192 → -64，不饱和）覆盖下溢侧：
      //   -128 × 0x7F(127) = -16256；/128 = -127 ⇒ 不饱和。用 -128×-128：
      //   16384/128 = 128 > 127 ⇒ 饱和到 0x7F。
      vr[1] = {16{8'h00}};
      vr[2] = {16{8'h80}}; vr[3] = {16{8'h80}};
      vxrm = 2'd0;
      run_uop();
      chk(vr[1][7:0] === 8'h7F, "T36 vsmul e8 上溢饱和到 0x7F");
      chk(vxsat_out === 1'b1, "T36 vsmul 饱和置 vxsat");
      // 负向饱和：-128 × 127 = -16256；>>7 = -127（S8 下界 -128）⇒ 不饱和；
      //   用 -128×-128 已测上界；下界用 127×127? 不能到 -128 下界以下。
      //   换 0x81（-127）×0x40（64）= -8128；>>7 = -63.5 ⇒ RDN -64、RNU -63。
      vr[1] = {16{8'h00}};
      vr[2] = {16{8'h81}}; vr[3] = {16{8'h40}};
      vxrm = 2'd2;                       // RDN
      run_uop();
      chk(vr[1][7:0] === 8'hC0, "T36 vsmul RDN 负积 = -64（0xC0）");

      // 复位（后续无用例，仍保持状态干净）
      op = OP_ADD; vm = 1; vx = 0; vxrm = 2'd0; scalar = 64'd0; v0 = '0;
      vd = 5'd1; vs2 = 5'd2; vs1 = 5'd3; vsew = 3'd2; vlmul = 3'd0; vl = 8'd4;
    end

    $display("checks=%0d PASS=%0d FAIL=%0d", n_pass + n_fail, n_pass, n_fail);
    if (n_fail == 0) begin $display("RESULT: PASS"); $finish; end
    else begin $display("RESULT: FAIL"); $fatal(1, "tb_vec_top FAILED"); end
  end

endmodule
