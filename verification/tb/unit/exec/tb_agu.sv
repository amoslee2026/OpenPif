// tb_agu.sv — 地址生成单元 TB（base+offset、跨 4 KB、非对齐、双 lane 独立）
//
// 覆盖
//   - 每种访问宽度（B/H/W/D）的跨 4 KB 判定：0xFFF+1B 不跨、0xFFF+2B 跨、
//     0xFF8+8B 恰好不跨、0xFFC+4B 跨；
//   - 非对齐判定：B 恒对齐、H/W/D 按各低位掩码；
//   - 64 位加法回绕（0xFFFF…FFFC + 4 = 0）后再取 VA_W 截断；
//   - 2 lane 独立（不同 base/size/is_store/valid），is_store 纯透传；
//   - 200 组确定性随机（base/offset/size 全随机）与参考模型比对。
//
// 判据：TB agu: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_agu;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;

  int checks = 0;
  int errors = 0;

  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", nm);
    end
  endtask

  logic [1:0]                 valid_i;
  logic [1:0][63:0]           base_i, offset_i;
  logic                       canon_en_i;
  mem_size_e [1:0]            size_i;
  logic [1:0]                 is_store_i;
  logic [1:0]                 addr_valid_o;
  logic [1:0][VA_W-1:0]       vaddr_o;
  logic [1:0]                 canon_fault_o;
  logic [1:0][63-VA_W:0]      vaddr_hi_o;
  logic [1:0]                 cross4k_o, misaligned_o, is_store_o;

  openpif_agu dut (
      .valid_i       (valid_i),
      .base_i        (base_i),
      .offset_i      (offset_i),
      .canon_en_i    (canon_en_i),
      .size_i        (size_i),
      .is_store_i    (is_store_i),
      .addr_valid_o  (addr_valid_o),
      .vaddr_o       (vaddr_o),
      .canon_fault_o (canon_fault_o),
      .vaddr_hi_o    (vaddr_hi_o),
      .cross4k_o     (cross4k_o),
      .misaligned_o  (misaligned_o),
      .is_store_o    (is_store_o)
  );

  // ---- 参考模型 ----------------------------------------------------------
  function automatic logic [2:0] bytes_m1(input mem_size_e sz);
    case (sz)
      MEM_B:   return 3'd0;
      MEM_H:   return 3'd1;
      MEM_W:   return 3'd3;
      MEM_D:   return 3'd7;
      default: return 3'd0;
    endcase
  endfunction

  function automatic logic [63:0] ref_sum(input logic [63:0] b, input logic [63:0] o);
    return b + o;
  endfunction

  // ---- 单 lane 比对 ------------------------------------------------------
  task automatic run_lane(input int lane, input logic [63:0] b, o,
                          input mem_size_e sz, input logic st, input bit vld,
                          input string nm);
    logic [63:0] s;
    logic [11:0] low;
    logic [2:0]  m1;
    logic        exp_cross;
    logic        exp_mis;
    if (lane == 0) begin
      valid_i[0]  = vld;
      base_i[0]   = b;
      offset_i[0] = o;
      size_i[0]   = sz;
      is_store_i[0] = st;
    end else begin
      valid_i[1]  = vld;
      base_i[1]   = b;
      offset_i[1] = o;
      size_i[1]   = sz;
      is_store_i[1] = st;
    end
    #0.2;
    s   = ref_sum(b, o);
    low = s[11:0];
    m1  = bytes_m1(sz);
    exp_cross = ({1'b0, low} + {10'd0, m1}) > 13'h0FFF;
    exp_mis   = |(s[2:0] & m1);
    chk(addr_valid_o[lane] == vld, $sformatf("%s addr_valid", nm));
    chk(vaddr_o[lane] == s[VA_W-1:0], $sformatf("%s vaddr", nm));
    chk(cross4k_o[lane] == exp_cross, $sformatf("%s cross4k", nm));
    chk(misaligned_o[lane] == exp_mis, $sformatf("%s misaligned", nm));
    chk(is_store_o[lane] == st, $sformatf("%s is_store", nm));
    // I-206 数据侧：高位逐位 = sum[63:VA_W]；非 canonical = 高位 != 符号扩展
    chk(vaddr_hi_o[lane] == s[63:VA_W], $sformatf("%s vaddr_hi", nm));
    chk(canon_fault_o[lane] == (vld && canon_en_i &&
                                (s[63:VA_W] != {(64-VA_W){s[VA_W-1]}})),
        $sformatf("%s canon_fault", nm));
  endtask

  // ---- 确定性随机源 ------------------------------------------------------
  logic [63:0] rng = 64'h9E37_79B9_7F4A_7C15;
  function automatic logic [63:0] rnd();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 7);
    rng = rng ^ (rng << 17);
    return rng;
  endfunction

  function automatic logic rd_st(input int it);
    return it[0];
  endfunction

  logic [63:0] ra, rb, ro;
  mem_size_e   rs;
  logic [1:0]  rst;

  initial begin
    valid_i    = '0;
    base_i     = '0;
    offset_i   = '0;
    canon_en_i = 1'b1;      // 默认 Sv39 生效；G7 的 Bare 用例单独清零
    size_i     = {MEM_D, MEM_D};
    is_store_i = '0;
    #0.2;

    // ---- G1 窗口边界：0xFFF / 0xFF8 / 0xFFC -----------------------------
    run_lane(0, 64'h1000, 64'h8, MEM_D, 1'b0, 1'b1, "G1 aligned D");
    run_lane(0, 64'h0FFF, 64'h0, MEM_B, 1'b1, 1'b1, "G1 last byte of page");
    run_lane(0, 64'h0FFF, 64'h0, MEM_H, 1'b1, 1'b1, "G1 h at 0xFFF crosses");
    run_lane(0, 64'h0FFE, 64'h0, MEM_W, 1'b1, 1'b1, "G1 w at 0xFFE crosses");
    run_lane(0, 64'h0FF8, 64'h0, MEM_D, 1'b1, 1'b1, "G1 d at 0xFF8 fits");
    run_lane(0, 64'h0FFC, 64'h0, MEM_D, 1'b1, 1'b1, "G1 d at 0xFFC crosses");
    run_lane(0, 64'h0FFC, 64'h0, MEM_W, 1'b1, 1'b1, "G1 w at 0xFFC fits");

    // ---- G2 非对齐 -------------------------------------------------------
    run_lane(0, 64'h2001, 64'h0, MEM_B, 1'b0, 1'b1, "G2 b unaligned ok");
    run_lane(0, 64'h2001, 64'h0, MEM_H, 1'b0, 1'b1, "G2 h odd misaligned");
    run_lane(0, 64'h2002, 64'h0, MEM_H, 1'b0, 1'b1, "G2 h even aligned");
    run_lane(0, 64'h2002, 64'h0, MEM_W, 1'b0, 1'b1, "G2 w +2 misaligned");
    run_lane(0, 64'h2004, 64'h0, MEM_W, 1'b0, 1'b1, "G2 w +4 aligned");
    run_lane(0, 64'h2004, 64'h0, MEM_D, 1'b0, 1'b1, "G2 d +4 misaligned");
    run_lane(0, 64'h2008, 64'h0, MEM_D, 1'b0, 1'b1, "G2 d +8 aligned");

    // ---- G3 64 位回绕与 VA_W 截断 ---------------------------------------
    run_lane(0, 64'hFFFF_FFFF_FFFF_FFFC, 64'h4, MEM_W, 1'b0, 1'b1, "G3 64-bit wrap");
    run_lane(0, 64'h0000_00FF_FFFF_FFF0, 64'h20, MEM_D, 1'b0, 1'b1, "G3 carry into VA_W upper bits");
    run_lane(0, 64'h0000_0000_0000_0000, 64'hFFFF_FFFF_FFFF_FFF8, MEM_D,
             1'b0, 1'b1, "G3 negative offset");

    // ---- G4 双 lane 独立 -------------------------------------------------
    valid_i  = 2'b11;
    base_i[0]   = 64'h3000;
    offset_i[0] = 64'h0;
    size_i[0]   = MEM_B;
    is_store_i[0] = 1'b0;
    base_i[1]   = 64'h4000;
    offset_i[1] = 64'hFFC;
    size_i[1]   = MEM_D;
    is_store_i[1] = 1'b1;
    #0.2;
    chk(vaddr_o[0] == 39'h3000 && vaddr_o[1] == 39'h4FFC, "G4 two lanes vaddr");
    chk(cross4k_o[0] == 1'b0 && cross4k_o[1] == 1'b1, "G4 lane1 crosses page");
    chk(is_store_o[0] == 1'b0 && is_store_o[1] == 1'b1, "G4 is_store per lane");

    // ---- G5 valid 透传 ---------------------------------------------------
    valid_i[0] = 1'b0;
    #0.2;
    chk(addr_valid_o[0] == 1'b0 && addr_valid_o[1] == 1'b1, "G5 addr_valid per lane");

    // ---- G7 I-206 数据侧：canonical 边界 ---------------------------------
    //   Sv39 的 canonical 区间 = [0, 0x0000_003F_FFFF_FFFF] ∪
    //   [0xFFFF_FFC0_0000_0000, 0xFFFF_FFFF_FFFF_FFFF]；判据 = 64 位和的高位
    //   `sum[63:VA_W]` 必须等于 `sum[VA_W-1]` 的符号扩展。
    run_lane(0, 64'h0000_003F_FFFF_FFFF, 64'h0, MEM_B, 1'b1, 1'b1,
             "G7 low-half upper bound canonical");
    run_lane(0, 64'hFFFF_FFC0_0000_0000, 64'h0, MEM_D, 1'b1, 1'b1,
             "G7 high-half lower bound canonical");
    run_lane(0, 64'h0000_0040_0000_0000, 64'h0, MEM_B, 1'b1, 1'b1,
             "G7 non-canonical low side");
    run_lane(0, 64'hFFFF_FFBF_FFFF_FFFF, 64'h0, MEM_B, 1'b1, 1'b1,
             "G7 non-canonical high side");
    // 进位跨过 canonical 分界：0x3F_FFFF_FFFF + 1 = 0x40_0000_0000
    //   （bit38 置 1、高位仍全 0 ⇒ 非 canonical；证明判定在**加法之后**）
    run_lane(0, 64'h0000_003F_FFFF_FFFF, 64'h1, MEM_B, 1'b1, 1'b1,
             "G7 carry across canonical split");
    // Bare（canon_en_i=0）：同一个非 canonical 值不得误报
    canon_en_i = 1'b0;
    run_lane(0, 64'h0000_0040_0000_0000, 64'h0, MEM_W, 1'b1, 1'b1,
             "G7 Bare: same value not flagged");
    run_lane(1, 64'hFFFF_FFFF_FFFF_F000, 64'h0, MEM_D, 1'b0, 1'b1,
             "G7 Bare: high-half phys addr ok");
    canon_en_i = 1'b1;
    // valid=0 时即使地址非 canonical 也不报（判定只对真实访问生效）
    run_lane(0, 64'h0000_0040_0000_0000, 64'h0, MEM_B, 1'b0, 1'b0,
             "G7 invalid lane no fault");
    // 双 lane 各自独立判定
    valid_i = 2'b11;
    base_i[0]   = 64'h0000_0040_0000_0000;
    offset_i[0] = 64'h0;
    size_i[0]   = MEM_B;
    base_i[1]   = 64'hFFFF_FFC0_0000_1000;
    offset_i[1] = 64'h0;
    size_i[1]   = MEM_B;
    #0.2;
    chk(canon_fault_o[0] == 1'b1 && canon_fault_o[1] == 1'b0,
        "G7 per-lane canon verdict");
    chk(vaddr_hi_o[0] == '0 && vaddr_hi_o[1] == {(64-VA_W){1'b1}},
        "G7 per-lane vaddr_hi");

    // ---- G6 随机扫描（2 lane × 200 组）----------------------------------
    for (int it = 0; it < 200; it++) begin
      ra = rnd();
      // 让低 12 位更容易落在 4 KB 边界附近，提升跨页覆盖率
      if (rnd()[0]) ra = {ra[63:12], (12'hF00 | ra[11:0])};
      rb = rnd();
      ro = rnd();
      rst = rnd()[1:0];
      rs = mem_size_e'(rst);
      run_lane(0, ra, ro, rs, rd_st(it), 1'b1, "G6 random lane0");
      run_lane(1, rb, ra, rs, ~rd_st(it), 1'b1, "G6 random lane1");
    end

    $display("TB agu: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors == 0) $display("PASS tb_agu");
    else             $display("FAILED tb_agu");
    $finish;
  end

endmodule
