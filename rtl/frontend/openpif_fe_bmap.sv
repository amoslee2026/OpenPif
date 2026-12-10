// openpif_fe_bmap.sv — 行内指令起点**可达性位图**（对齐级第 1 拍，T-05 v2 三级拆分）
//
// 职责（只做"位图"，不含秩/选择）
//   给定 64 B 行数据与组起始行内偏移（2 B 对齐），用仿射 2×2 布尔映射的
//   **Hillis-Steele 前缀积**（5 轮）一次求出整行 32 个半字位置的可达性：
//     r[h] = eq(h,h0) | !t4[h-1]·r[h-1] | t4[h-2]·r[h-2]
//   同时给出**第二条链**（注入点 `(h0==0) ? 1 : h0`），供"组首条是上一行跨行
//   32 bit 后半"的拼接消费使用 —— 该消费由上一组的 F3 同拍定案，本拍看不到，
//   所以两条链都给出、由下游按精确条件选。
//
// 为什么单独成拍
//   2 GHz（0.5 ns / reg2reg 360 ps / ≤26 级）要求把"前缀积"与"前缀 popcount +
//   rank/select"分开。本模块 = 第 1 拍，深度 ≈ 18–20 级。
//
// 时钟/复位：纯组合。
//
// @spec-ref spec/design/microarch/frontend.md §5
// @spec-ref plan/ongoing/exploration_timing.md T-05
// ===========================================================================
typedef struct packed {
  logic a;  // out1 ← r[h-1]
  logic b;  // out1 ← r[h-2]
  logic c;  // out0 ← r[h-1]
  logic d;  // out0 ← r[h-2]
  logic e;  // out1 常数项
  logic f;  // out0 常数项
} fe_aff_t;

function automatic fe_aff_t fe_aff_compose(input fe_aff_t l, input fe_aff_t r);
  fe_aff_t o;
  // 先 l（左段）后 r（右段）
  o.a = (r.a & l.a) | (r.b & l.c);
  o.b = (r.a & l.b) | (r.b & l.d);
  o.c = (r.c & l.a) | (r.d & l.c);
  o.d = (r.c & l.b) | (r.d & l.d);
  o.e = (r.a & l.e) | (r.b & l.f) | r.e;
  o.f = (r.c & l.e) | (r.d & l.f) | r.f;
  return o;
endfunction

// openpif_fe_scan — 行内指令起点位图（F2 拍组合）
module openpif_fe_bmap

#(
    parameter int SCAN_POS = 32      // 64 B 行 / 2 B = 32 个半字位置
) (
    input  logic [5:0]          start_off,       // 组起始行内偏移（2 B 对齐）
    input  logic [511:0]        line,
    // ---- 结果：**两条链**的可达性位图 -------------------------------------
    //   A = 从组起点 `start_off/2` 起算的正常链；
    //   B = 从 `(start_off==0) ? 1 : start_off/2` 起算 —— 即"组首条是上一行跨行
    //       32 bit 的后半"时用的链（本行只占 2 B，其后从 offset 2 继续）。
    //   两条链只在"组起点为行首"时可能不同，其它情况 B 与 A 完全一样。
    output logic [SCAN_POS-1:0]      r_bm,
    output logic [SCAN_POS-1:0]      r_bm_s
);
  // ---- 每半字位置的"4 字节指令"标志 --------------------------------------
  // 拼接消费时本行该条只占 2 字节（与 legacy 的 `al_lenb = 3'(ipc[5:0]+4)` 同值：
  // 跨行 32 bit 的低半必在偏移 62，本行占用 2 B）⇒ 位置 0 按 2 字节处理。
  logic [SCAN_POS-1:0] t4;
  always_comb begin
    for (int h = 0; h < SCAN_POS; h++)
      t4[h] = (line[16*h +: 2] == 2'b11);
  end

  // ---- 单步仿射映射 ------------------------------------------------------
  // r[h] = A·r[h-1] | B·r[h-2] | E ；A=!t4[h-1]、B=t4[h-2]、E=(h==h0)
  // 行首两个"虚拟位置"取 0（t4[-1]=t4[-2]=0 ⇒ A=1,B=0），与"初态 (r[-1],r[-2])=0"一致。
  logic [4:0] h0;      // 链 A 的注入位置（组起点）
  logic [4:0] h1;      // 链 B 的注入位置
  fe_aff_t    m0 [2][SCAN_POS];
  assign h0 = start_off[5:1];
  assign h1 = (h0 == 5'd0) ? 5'd1 : h0;

  // 起点恒 2 B 对齐（调用方 f2_pc_q / grp_off_q 都是指令起点）——位 [0] 不参与
  // 算术，但必须为 0；用断言把它"用"起来，避免机制被悄悄破坏。
`ifndef SYNTHESIS
  /* verilator lint_off UNUSEDSIGNAL */
  always_comb begin
    assert (start_off[0] == 1'b0)
      else $error("openpif_fe_scan: start_off=%0d 不是 2 B 对齐", start_off);
  end
  /* verilator lint_on UNUSEDSIGNAL */
`endif
  always_comb begin
    for (int h = 0; h < SCAN_POS; h++) begin
      logic a, b;
      a = (h == 0) ? 1'b1 : ~t4[h-1];
      b = (h <  2) ? 1'b0 :  t4[h-2];
      for (int n = 0; n < 2; n++) begin
        m0[n][h].a = a;
        m0[n][h].b = b;
        m0[n][h].c = 1'b1;
        m0[n][h].d = 1'b0;
        m0[n][h].e = ({1'b0, h[4:0]} == (n == 0 ? {1'b0, h0} : {1'b0, h1}));
        m0[n][h].f = 1'b0;
      end
    end
  end

  // ---- 前缀积（Hillis-Steele，5 轮 = log2(32)）----------------------------
  // 深度 ≈ 5 × 1 级 AOI；比"12 级串行偏移链 × (mux + 3 bit 加)"浅一个数量级。
  logic [1:0][SCAN_POS-1:0] rb;
  always_comb begin
    fe_aff_t cur [SCAN_POS];
    fe_aff_t nxt [SCAN_POS];
    for (int n = 0; n < 2; n++) begin
      for (int h = 0; h < SCAN_POS; h++) cur[h] = m0[n][h];
      for (int s = 0; s < 5; s++) begin
        for (int h = 0; h < SCAN_POS; h++) begin
          if (h >= (1 << s)) nxt[h] = fe_aff_compose(cur[h - (1 << s)], cur[h]);
          else               nxt[h] = cur[h];
        end
        for (int h = 0; h < SCAN_POS; h++) cur[h] = nxt[h];
      end
      // 初态为 0 ⇒ 可达性就是前缀映射的常数项（e 字段）
      for (int h = 0; h < SCAN_POS; h++) rb[n][h] = cur[h].e;
    end
  end
  assign r_bm   = rb[0];
  assign r_bm_s = rb[1];
endmodule
