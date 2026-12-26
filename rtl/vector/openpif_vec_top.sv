// openpif_vec_top.sv — 向量执行核（P2b 切片 2a + S2 数据类扩展）：片序 + vl/vstart 窗口
//   + tail/mask + VR 写回
//
// 范围（`spec/design/microarch/rvv.md` 附录 A-6、`fpu_vector.md` §5.2）：
//   本模块执行**一条整型向量 uop**：按 LMUL 逐片（每拍 1 个 128 bit 寄存器）推进，
//   每片内：
//     · 元素窗口 = [max(vstart, 片基), min(vl, 片基 + VLEN/SEW))；
//     · `vm=0` 时按 `v0` 的**扁平元素号**取掩码位（RVV §4.6：掩码位与 SEW/LMUL 无关）；
//     · tail（e≥vl）：`vta=1` 填全 1、`vta=0` 保留旧值（undisturbed）；
//     · 被掩掉的元素：`vma=1` 填全 1、`vma=0` 保留旧值；
//     · `vstart` 之前：**恒保留**（续算语义）。
//   S2 扩展（2026-12-02，`fpu_vector.md` §2.2 的 vec_alu/vec_perm 范围内整型子集）：
//     · 比较类写 **v0 的掩码位**：本片元素区间对应的整字节（修复 P2b 2a 只写 bit0
//       字节的限制），掩码位的 tail/mask-agnostic 语义与数据元素同源；
//     · OP_MERGE（vmerge.vvm / vmv.v.x / vmv.v.i）：体部被掩掉元素 = **vs2 元素**
//       （合并语义，RVV §16.3），不是「保留旧值」；
//     · OP_VMV（vmv.v.v）：整组复制 **vs1**（汇编器：vmv.v.v vd,vs ⇒ vs1 域）；
//     · OP_SLIDEUP/OP_SLIDEDOWN（.vx/.vi）、OP_SLIDE1UP/OP_SLIDE1DOWN（.vx）、
//       OP_GATHER（.vv/.vx/.vi）、OP_COMPRESS.vm：**受限 LMUL=1**（跨片源需要在
//       飞缓冲，A-5b 同口径；调用方对 LMUL>1 报 cause 2）。
//       - vslideup：写窗 [max(off,vstart), vl)，[0,off) 恒保留；
//       - vslidedown：源越界（e+off ≥ 组元素数）按 tail 语义（vta）；
//       - vrgather：索引越界的目的元素写 **0**（RVV §17.3，不是保留）；
//       - vcompress：目的第 p 项 = 第 p 个置位选择子（vs1 按扁平位读选择子）
//         对应的 vs2 元素；p ≥ popcount 的项按 tail 语义。
//
// 不做：访存（S3）、乘除/归约/浮点（S4/S5）、元素级异常（S3 与访存一起做）。
//
// 执行契约
//   - 调用方保证：一条 uop 在位期间不被撤回（与 `openpif_vec_ctrl` 同款非投机点）；
//     `flush_i` 当拍取消未完成的片（本模块无架构状态，取消 = 回 idle，**不写 VR**）。
//     上层（vu_exec）只在「在飞 uop 比 flush 点年轻」时才把 flush_i 送进来。
//   - `o_req_ready` 在 idle 时为 1。
//   - 每片写 VR 的字节掩码由 `window/tail/mask` 合成；**不写**时 `o_wr_en=0`。
//
// @spec-ref RVV 1.0 §4.3/§4.6（LMUL 组与掩码）、§5（tail/mask agnostic）、§11/§12/§16/§17
// @spec-ref spec/design/microarch/rvv.md 附录 A-6/A-5b
module openpif_vec_top
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_vec_alu_pkg::*;
  import openpif_vdot_pkg::*;
#(
    parameter int VLEN_P = VLEN,
    parameter int VREG_N = VEC_VREG
) (
    input  logic                    clk,
    input  logic                    rst_n,
    input  logic                    flush_i,

    // ---- 执行请求（S2 起来自第 9 口 P8 的 vu_exec）------------------------
    input  logic                    i_req_valid,
    output logic                    o_req_ready,
    input  logic [4:0]              i_vd,        // 目的 VR（组首；比较类恒写 v0）
    input  logic [4:0]              i_vs2,       // 源 VR 二（a 操作数）
    input  logic [4:0]              i_vs1,       // 源 VR 一（.vv 的 b 操作数 / 压缩选择子）
    input  logic [63:0]             i_scalar,    // .vx 的 GPR 值 / .vi 的 imm5（解释权在本层）
    input  vec_alu_op_e             i_op,
    input  logic [1:0]              i_vdot_op,   // OP_VDOT 的变体（vdot_pkg::vdot_op_e）
    input  logic                    i_vx,        // 1 = b 操作数取 i_scalar 广播（.vx 或 .vi 立即数形；
                                                  //     调用方按 decode 契约合成 .vi：见 vu_exec::req_b_scalar）
    input  logic                    i_vm,        // 1 = 不掩码
    input  logic [2:0]              i_vsew,
    input  logic [2:0]              i_vlmul,
    input  logic                    i_vta,
    input  logic                    i_vma,
    input  logic [7:0]              i_vl,
    input  logic [7:0]              i_vstart,
    input  logic [127:0]            i_v0,        // v0 掩码位（扁平：bit e = 元素 e）
    input  logic [1:0]              i_vxrm,      // 定点舍入（vaadd/vaaddu/vsmul）

    // ---- VR 读口（三级流水：本层给出地址，数据在下一拍被 RD 级锁存）-------
    output logic [4:0]              o_rd_vd_addr,
    input  logic [127:0]            i_rd_vd_data,
    output logic [4:0]              o_rd_vs2_addr,
    input  logic [127:0]            i_rd_vs2_data,
    output logic [4:0]              o_rd_vs1_addr,
    input  logic [127:0]            i_rd_vs1_data,

    // ---- VR 写口 ----------------------------------------------------------
    output logic                    o_wr_en,
    output logic [4:0]              o_wr_addr,
    output logic [127:0]            o_wr_data,
    output logic [VLEN_P/8-1:0]     o_wr_mask,

    // ---- 完成 -------------------------------------------------------------
    output logic                    o_done,
    output logic [7:0]              o_vstart_out,  // 完成后 vstart 复位值（成功恒 0）
    // 本条指令有元素发生饱和（vsaddu/vssubu/vaadd(u)/vsmul）——CSR 侧 sticky 到
    // vxsat。合法完成时有效，保持到下一次 grant。
    output logic                    o_vxsat
);

  localparam int BYTES = VLEN_P / 8;          // 16
  localparam int SLICE_MAX = 8;               // LMUL 上限

  // 状态声明**必须前置**：下方 `nslice/sew_bytes` 的组合块先用 `busy_q/lmul_q/sew_q`；
  //   stock DC 按序解析 SV 时会先造隐式网络、再遇显式声明 ⇒ `VER-954`（2026-12-02 实测）。
  // ---- 状态 --------------------------------------------------------------
  logic            busy_q;
  logic [3:0]      slice_q;
  logic [3:0]      nslice_q;   // 接受请求那拍锁存（片数）
  // 快照（请求拍锁存，片序期间不变）
  logic [4:0]      vd_q, vs2_q, vs1_q;
  vec_alu_op_e     op_q;
  logic [1:0]      vdot_op_q;
  logic            vx_q, vm_q, vta_q, vma_q;
  logic [2:0]      sew_q;
  logic [7:0]      vl_q, vstart_q;
  logic [63:0]     scalar_q;
  logic [127:0]    v0_q;

  // ---- 三级流水寄存器（2026-12-08，vu_exec 400 ps 残余锥 I-VREG-400）----
  // 为什么必须切：原实现「VRF 组合读 → ALU/vdot/perm → VRF 写」全在一拍内，
  //   实测 arr 0.615 / 50 级（`vmem_ew_q → u_vrf/vreg_q_reg[3][30]`），0.400 档
  //   要求 0.340 ⇒ 一拍内塞不下 128 bit 片 ALU（vdot 的 4×4 字节乘加树本身就
  //   ≈0.32）。改为
  //     S0 读指针：给出 o_rd_*_addr（快照 + 片号）
  //     S1（RD）  ：锁存三份 128 bit 读数据 + 片号
  //     S2（EXE） ：ALU/置换/vdot + 窗口/掩码/写综合（全部组合，输入只有 S1 寄存器）
  //     S3（WB）  ：写口寄存器直连 VRF（vreg_q 的 D 端只有 4 级门）
  //   代价：每条向量 uop +2 拍；片/元素语义不变（同一拍只处理一个片）。
  //   **契约不变**：flush 当拍丢弃 S1/S2/S3（不写 VR），o_done 与最后一片的写同拍。
  logic            rd_pend_q;      // S0：还有片待读
  logic            rd_v_q;         // S1：读数据已锁存
  logic [15:0]     rd_v0_slice_q;  // S1：v0 的片内 16 bit（vdot 掩码位，S1 就移位好）
  logic [3:0]      rd_slice_q;     // S1：该片片号
  logic [127:0]    rd_vd_data;     // S1：vd 旧值（undisturbed / FMA src3）
  logic [127:0]    rd_vs2_data;    // S1：vs2（a 操作数）
  logic [127:0]    rd_vs1_data;    // S1：vs1（b 操作数 / 压缩选择子）
  logic            wr_v_q;         // S2：写口已锁存（本拍写 VR）
  logic [3:0]      wr_slice_q;     // S2：该片片号
  logic            wr_en_q;
  logic [4:0]      wr_addr_q;
  logic [127:0]    wr_data_q;
  logic [VLEN_P/8-1:0] wr_mask_q;
  // S1 用的片号（数据通路一律按「被锁存的那个片」算，不按读指针）
  logic [3:0]      rd_slice;
  assign rd_slice = rd_slice_q;

  // ---- 第二级切分（S2a 算 → S2b 写合成）--------------------------------
  // 实测（p4 网表）：`op_q/vdot_op_q/rd_slice_q → wr_data_q` = 0.50（-0.18），
  //   S2 一拍里同时装了 vdot 乘加树、置换/掩码决策**和**逐元素写数据合成。
  //   切成 S2a（ALU + 决策 + 每元素选中数据）→ 寄存器 → S2b（数据/字节掩码合成
  //   → 写口寄存器）。S2a 的 ALU 输出、决策向量、vd 旧值、比较位全部走寄存器，
  //   S2b 只剩「2:1 选择 + 字节放置」，实测同类 mux 树 ≈0.06。
  logic            wv_v_q;         // S2b 有效
  logic [3:0]      wv_slice_q;
  logic [7:0]      wv_base_q;      // 该片组内首元素号
  logic [15:0]     wv_pos_q;       // 每元素落笔（已含 tail/mask/agn 决策）
  logic [15:0]     wv_agn_q;       // 每元素 agnostic 填 1
  logic [127:0]    wv_ysel_q;      // 每元素选中数据（按 SEW 取字节）
  logic [15:0]     wv_cmp_q;       // 比较类：片内 v0 新位
  logic            wv_cmp_vld_q;
  logic            wv_cmp_any_q;
  logic            wv_vdot_q;      // S2b：该片是 vdot（部分和末级相加 + 累加都在 S2b）
  logic [127:0]    wv_ysel2_q;     // vdot 的第二个部分和（p2+p3，按 lane）
  logic [127:0]    wv_vd_q;        // 该片 vd 旧值（undisturbed 缺省）

  // ---- 参数派生 ----------------------------------------------------------
  // 4 bit：SEW=64 时 `1<<3` = 8 **装不进 3 bit**（截成 0 ⇒ `elems_reg=0` ⇒ 整条
  // e64 指令不写任何字节，元素级写窗口恒空）。2026-12-04 m5_rvv_lmul T3 实测
  // （e64/m2 的 vmv/vadd 写回全丢）后加宽。
  logic [3:0] sew_bytes;   // 1/2/4/8
  logic [4:0] elems_reg;   // VLEN/SEW（16/8/4/2）——e8 的 16 需要 5 bit（4 位截断变 0 的教训）

  always_comb begin
    sew_bytes = 4'd1 << sew_q;    // 1/2/4/8
    // BYTES / sew_bytes = 16 >> sew（sew_bytes 是 2 的幂）。原式用 `/` 让 DC 造了
    //   4 个 DesignWare 除法器（DW_div_a_width7_b_width5_tc，2026-12-08 综合日志实测），
    //   既吃面积又把这些信号所在的写窗口/C 组掩码路径拉长；改移位后逐位等价。
    elems_reg = 5'(5'd16 >> sew_q);
  end

  // ---- 本片派生 ----------------------------------------------------------
  logic [7:0]  base_elem;    // 本片组内首元素号 = slice * elems_reg
  logic [4:0]  slice_lo;     // 本片窗口起点（组内偏移；上限 = elems 可到 16）
  logic [4:0]  slice_hi;     // 本片窗口上界（不含）
  logic [127:0] alu_y, alu_mask;
  logic         alu_mask_vld;

  always_comb begin
    base_elem = 8'(rd_slice) * 8'(elems_reg);
    // 窗口 [max(vstart,base), min(vl, base+elems))
    if (vstart_q > base_elem + 8'(elems_reg) - 8'd1 || vl_q <= base_elem) begin
      slice_lo = 5'd0;
      slice_hi = 5'd0;                       // 空窗：仅 tail 处理
    end else begin
      slice_lo = 5'(vstart_q > base_elem ? (vstart_q - base_elem) : 8'd0);
      slice_hi = 5'(vl_q - base_elem > 8'(elems_reg) ? 8'(elems_reg) : (vl_q - base_elem));
    end
  end

  // ---- 操作分类 ----------------------------------------------------------
  logic op_cmp, op_merge, op_vmv, op_slideup, op_slidedown;
  logic op_slide1up, op_slide1down, op_gather, op_compress, op_vdot;
  logic op_vid, op_carry, op_mask_carry;
  always_comb begin
    // op_cmp 含 vmadc/vmsbc（vec_alu_is_cmp）：掩码形写**目的寄存器的位**。
    op_cmp       = vec_alu_is_cmp(op_q);
    op_vid       = (op_q == OP_VID);
    // 进位链族：进/借位入来自 v0（vm=0 时），在 SEW 边界判定
    op_carry     = (op_q == OP_VADC) || (op_q == OP_VSBC) ||
                   (op_q == OP_VMADC) || (op_q == OP_VMSBC);
    // 进位出写掩码位（vmadc/vmsbc）：vm=0 时 v0 只供进位入，**不做元素掩码**
    op_mask_carry = (op_q == OP_VMADC) || (op_q == OP_VMSBC);
    op_merge     = (op_q == OP_MERGE);
    op_vdot      = (op_q == OP_VDOT);
    op_vmv       = (op_q == OP_VMV);
    op_slideup   = (op_q == OP_SLIDEUP);
    op_slidedown = (op_q == OP_SLIDEDOWN);
    op_slide1up  = (op_q == OP_SLIDE1UP);
    op_slide1down= (op_q == OP_SLIDE1DOWN);
    op_gather    = (op_q == OP_GATHER);
    op_compress  = (op_q == OP_COMPRESS);
  end

  // ---- slide 偏移（.vx = GPR 值，.vi = imm5；本层按无符号元素号解释）------
  // 片内移位量 = off*SEW，cap 到 128 bit；窗口判定用 off_cap（≥组元素数 ⇒ 空窗）。
  logic [6:0]  off_raw;
  logic [4:0]  off_cap;
  logic [4:0]  off_eff;
  logic [12:0] shift_full;
  logic [7:0]  shift_bits;   // **位**数 = off × SEW（不是字节！）
  always_comb begin
    off_raw    = scalar_q[6:0];
    off_cap    = (int'(off_raw) >= int'(elems_reg)) ? elems_reg : 5'(off_raw);
    // off×SEW×8 = off << (sew+3)：13 bit 中间量（legal sew ≤ 3 ⇒ ≤ 16<<6 = 1024）
    //   才能把「≥128 位」真判出来；原式 `8'(int*int)` 把 288 截成 32（大位移变小位移）。
    off_eff    = (int'(off_raw) >= 16) ? 5'd16 : 5'(off_raw);
    shift_full = 13'(off_eff) << (3'(sew_q) + 3'd3);
    shift_bits = (shift_full > 13'd128) ? 8'd128 : 8'(shift_full);
  end

  // ALU：整片并行（元素超出 vl 的部分随后被掩码丢弃）
  //   操作数：a = vs2；b = vs1（.vv）或标量广播（.vx）。片序期间一律用**锁存快照**，
  //   避免调用方撤掉请求后输入变化影响后续片。
  //   广播按 SEW 用整宽复制字面量赋满 128 bit；逐元素 for + 动态/超界 part-select
  //   在 DC 被推成 alu_b 透明锁存（ELAB-974 / alu_b_reg Latch 118）并丢时序。
  logic [127:0] alu_b;
  always_comb begin
    if (vx_q && !op_gather) begin
      // 标量广播（按 SEW 复制到每个元素）。vrgather.vx/vi 的标量是**下标**，
      // 不广播（在 y_perm 里按常量下标取数）。
      unique case (sew_q)
        3'd0:    alu_b = {16{scalar_q[7:0]}};
        3'd1:    alu_b = {8{scalar_q[15:0]}};
        3'd2:    alu_b = {4{scalar_q[31:0]}};
        default: alu_b = {2{scalar_q[63:0]}};
      endcase
    end else begin
      alu_b = rd_vs1_data;
    end
  end

  // ---- 进位/借位入（vadc 族逐元素）---------------------------------------
  //   vm=0 时 v0[e] **同时**是元素使能位与进位入：数据形（vadc/vsbc）的活跃元素
  //   恰为 v0[e]=1 的那些（cin=1）；掩码形（vmadc/vmsbc）不做元素掩码，cin 对
  //   窗口内全部元素生效。vm=1（vmadc.vv/vmsbc.vv）⇒ cin=0。
  logic [15:0] alu_cin;
  always_comb begin
    for (int e = 0; e < 16; e++)
      alu_cin[e] = op_carry && !vm_q && v0_q[32'(base_elem) + e];
  end

  logic [15:0] alu_sat;
  openpif_vec_alu u_alu (
      .op(op_q), .sew(sew_q), .a(rd_vs2_data), .b(alu_b),
      .c(rd_vd_data),            // vmacc 族第三源 = 旧 vd（其余 op 忽略）
      .vxrm(i_vxrm), .i_cin(alu_cin),
      .y(alu_y), .o_mask(alu_mask), .o_mask_vld(alu_mask_vld),
      .o_sat(alu_sat));

  // ---- vdot 点积累加（G2）：逐片 vd[i] += Σ_j vs1[4i+j] × vs2[4i+j] ------
  //   操作数恒 8 bit，4 个/32 bit lane；.vx 的 a = 32 bit 打包标量（byte j）；
  //   SEW=e32 由 vu_exec 判合法（vtype 口径 = 厂商 QEMU）。掩码位按**源元素号**
  //   `v0[4i+j]`，因此片基平移 = 16 bit/片（每片 4 lane × 4 B），不是 vtype 元素数。
  //   写回只覆盖 vl 内的 lane（tail undisturbed）；vstart≠0 已在执行槽判非法。
  logic [135:0] vdot_dot_a;        // 4 x 34 bit 部分和 p0+p1
  logic [135:0] vdot_dot_b;        // 4 x 34 bit 部分和 p2+p3
  logic [127:0] vdot_vec;          // 部分和 p0+p1 按 lane 摆到 128 bit（wr_ysel 源）
  logic [127:0] vdot_vec_b;        // 部分和 p2+p3（wv_ysel2 源）
  logic [3:0]   vdot_lane_en;
  always_comb begin
    for (int lane = 0; lane < 4; lane++) begin
      vdot_lane_en[lane] = ((int'(rd_slice) * 4 + lane) < int'(vl_q));
      vdot_vec[lane*32 +: 32]   = 32'(vdot_dot_a[lane*34 +: 34]);
      vdot_vec_b[lane*32 +: 32] = 32'(vdot_dot_b[lane*34 +: 34]);
    end
  end
  openpif_vdot u_vdot (
      .op(vdot_op_e'(vdot_op_q)),
      // .vv：a = vs1（rs1 域 VR）、b = vs2；.vx：a = 标量打包字节、b = vs2
      .vs1(rd_vs1_data),
      .vs2(rd_vs2_data),
      .vx(vx_q),
      .scalar(scalar_q[31:0]),
      .vm(vm_q),
      .v0({112'd0, rd_v0_slice_q}),   // S1 已按片基移位好（v0 片内 16 bit 在 [15:0]）
      .lane_en(vdot_lane_en),
      .acc_in(rd_vd_data),
      .ena(op_vdot),
      .acc_out(),          // 累加在 S2b：本口不接（DC 自动裁掉那级加法）
      .dot_o(),                // 完整和本层不用（末级加法在 S2b）
      .dot_a_o(vdot_dot_a),
      .dot_b_o(vdot_dot_b)
  );

  // ---- 置换类结果 y_perm（LMUL=1 受限：调用方保证）-----------------------
  //   SLIDEUP/SLIDEDOWN/SLIDE1UP/SLIDE1DOWN：128 bit 桶形移位；
  //   GATHER：逐元素 a[idx]（.vv 下标来自 vs1 元素，.vx/.vi 下标 = scalar）；
  //   COMPRESS：目的 p = 第 p 个置位选择子（vs1 扁平位）对应的 a 元素。
  logic [127:0] y_perm;
  always_comb begin
    y_perm = '0;
    if (op_slideup)
      y_perm = rd_vs2_data << shift_bits;
    else if (op_slidedown)
      y_perm = rd_vs2_data >> shift_bits;
    else if (op_slide1up) begin
      y_perm = rd_vs2_data << (8'(sew_bytes) * 8);   // 一个元素 = SEW 位
      // vd[0] = 标量（窗口含 0 时才真正落笔，见写综合）
      unique case (sew_q)
        3'd0:    y_perm[7:0]   = scalar_q[7:0];
        3'd1:    y_perm[15:0]  = scalar_q[15:0];
        3'd2:    y_perm[31:0]  = scalar_q[31:0];
        default: y_perm[63:0]  = scalar_q[63:0];
      endcase
    end else if (op_slide1down) begin
      y_perm = rd_vs2_data >> (8'(sew_bytes) * 8);   // 一个元素 = SEW 位
    end else if (op_gather) begin
      // 下标：.vx/.vi = scalar（常量）；.vv = vs1 元素。越界 ⇒ 0（RVV §17.3）。
      unique case (sew_q)
        3'd0: begin
          for (int e = 0; e < 16; e++) begin
            automatic logic [6:0] idx = vx_q ? 7'(scalar_q[6:0]) : 7'(alu_b[e*8 +: 8]);
            y_perm[e*8 +: 8] = (int'(idx) < int'(elems_reg))
                               ? rd_vs2_data[int'(idx)*8 +: 8] : 8'd0;
          end
        end
        3'd1: begin
          for (int e = 0; e < 8; e++) begin
            automatic logic [6:0] idx = vx_q ? 7'(scalar_q[6:0]) : 7'(alu_b[e*16 +: 8]);
            y_perm[e*16 +: 16] = (int'(idx) < int'(elems_reg))
                                 ? rd_vs2_data[int'(idx)*16 +: 16] : 16'd0;
          end
        end
        3'd2: begin
          for (int e = 0; e < 4; e++) begin
            automatic logic [6:0] idx = vx_q ? 7'(scalar_q[6:0]) : 7'(alu_b[e*32 +: 8]);
            y_perm[e*32 +: 32] = (int'(idx) < int'(elems_reg))
                                 ? rd_vs2_data[int'(idx)*32 +: 32] : 32'd0;
          end
        end
        default: begin
          for (int e = 0; e < 2; e++) begin
            automatic logic [6:0] idx = vx_q ? 7'(scalar_q[6:0]) : 7'(alu_b[e*64 +: 8]);
            y_perm[e*64 +: 64] = (int'(idx) < int'(elems_reg))
                                 ? rd_vs2_data[int'(idx)*64 +: 64] : 64'd0;
          end
        end
      endcase
    end else if (op_compress) begin
      // 目的 p = 第 p 个置位选择子；选择子 = vs1 扁平位，仅 e<vl 参与。
      // src<0（p ≥ popcount）⇒ 该目的项不落笔（写综合按 tail 语义处理）。
      unique case (sew_q)
        3'd0: begin
          for (int p = 0; p < 16; p++) begin
            automatic int src = compress_src(p, sew_q, vl_q, rd_vs1_data);
            if (src >= 0) y_perm[p*8 +: 8] = rd_vs2_data[src*8 +: 8];
          end
        end
        3'd1: begin
          for (int p = 0; p < 8; p++) begin
            automatic int src = compress_src(p, sew_q, vl_q, rd_vs1_data);
            if (src >= 0) y_perm[p*16 +: 16] = rd_vs2_data[src*16 +: 16];
          end
        end
        3'd2: begin
          for (int p = 0; p < 4; p++) begin
            automatic int src = compress_src(p, sew_q, vl_q, rd_vs1_data);
            if (src >= 0) y_perm[p*32 +: 32] = rd_vs2_data[src*32 +: 32];
          end
        end
        default: begin
          for (int p = 0; p < 2; p++) begin
            automatic int src = compress_src(p, sew_q, vl_q, rd_vs1_data);
            if (src >= 0) y_perm[p*64 +: 64] = rd_vs2_data[src*64 +: 64];
          end
        end
      endcase
    end
  end

  // vcompress：目的位置 p 的源元素号（第 p 个置位选择子；e<vl 才参与）。
  // 返回 -1 = p ≥ popcount（tail 语义）。纯函数，y_perm 与写综合共用一份口径。
  function automatic int compress_src(input int p, input logic [2:0] sew,
                                      input logic [7:0] vl, input logic [127:0] sel);
    automatic int cnt = 0;
    automatic int found = -1;
    compress_src = -1;
    for (int e = 0; e < 16; e++) begin
      if ((e < (VLEN >> (int'(sew) + 3))) && (e < int'(vl)) && sel[e]) begin
        if (cnt == p) found = e;
        cnt++;
      end
    end
    if (found >= 0) compress_src = found;
  endfunction

  // ---- vid.v：vd[e] = 组内元素号（片基 + 片内偏移）-------------------------
  //   逐元素把元素号放进**它自己的元素槽**（与 alu_y 同形：整向量候选，写综合
  //   按 SEW 取 `[e*SEW +: SEW]`）。LMUL>1 时元素号是组内扁平号，故用 base_elem。
  logic [127:0] vid_vec;
  always_comb begin
    vid_vec = '0;
    unique case (sew_q)
      3'd0:    for (int e = 0; e < 16; e++) vid_vec[e*8  +: 8]  = 8'(base_elem + e);
      3'd1:    for (int e = 0; e < 8;  e++) vid_vec[e*16 +: 16] = 16'(base_elem + e);
      3'd2:    for (int e = 0; e < 4;  e++) vid_vec[e*32 +: 32] = 32'(base_elem + e);
      default: for (int e = 0; e < 2;  e++) vid_vec[e*64 +: 64] = 64'(base_elem + e);
    endcase
  end

  // ---- 字节掩码 + 数据合成（窗口 / tail / mask / agnostic）：信号声明见下方
  //      写综合块（wr_* 决策向量先物化，再进综合循环）。

  // 逐元素判定（e 为组内偏移 0..15；真实元素号 = base_elem + e）。
  //   实现口径：不在 always_comb 的 for 循环体内声明自动变量——循环体只做纯
  //   赋值，每元素的决策先物化成决策向量（wr_ 前缀），由写综合循环消费。
  //   原写法（循环内自动变量 + case）在本仓 5.054 版仿真器下出现「写位置
  //   相对数据源错位一元素」的错序评估（tb_vec_top T11-T19 全红，位级探针
  //   定位），改写后逐元素语义与逐值期望一致。
  logic [15:0] wr_in_slice_v, wr_in_body_v, wr_mpass_v;
  logic [15:0] wr_pos_v, wr_agn_v;
  logic [127:0] wr_ysel_v [0:15];
  // S2a 输出（→ S2b 寄存器）
  logic [127:0] y_sel_v;              // 每元素选中数据（按 SEW 取字节）
  logic [15:0]  cmp_bit_v;            // 比较类片内 v0 新位
  logic         cmp_any_v;
  logic         sat_any_v;            // 本片有落笔元素饱和（vxsat）
  // 决策与写综合**必须在同一个 always_comb**：拆成两个块时，Verilator 5.054 的
  // 跨块数组依赖首拍评估错序（写综合读到上一拍的决策向量，全 0 ⇒ 数据丢失，
  // 实测 tb_vu_exec T1 写回全 0；单块顺序求值与 VCS/DC 一致）。
  always_comb begin
    for (int e = 0; e < 16; e++) begin
      wr_in_slice_v[e] = (5'(e) >= slice_lo) && (5'(e) < slice_hi);
      wr_in_body_v[e]  = (int'(base_elem) + e >= int'(vstart_q)) &&
                         (int'(base_elem) + e <  int'(vl_q));
      wr_mpass_v[e]    = vm_q || v0_q[32'(base_elem) + e];
      wr_pos_v[e]      = 1'b0;
      wr_agn_v[e]      = 1'b0;
      wr_ysel_v[e]     = alu_y;
    end
    // 置换类共用 y_perm；merge 的 per-element 选择在循环外无法表达——
    // merge 是「pass ? b : a」，逐元素等价于按 mpass 选两路整向量：
    if (op_cmp) begin
      ; // 比较类走 v0 合成，不写数据
    end else if (op_merge) begin
      // 体部全写：mpass ? alu_b : vs2（合并语义，RVV §16.3）
      for (int e = 0; e < 16; e++) begin
        if (e < int'(elems_reg)) begin
          wr_pos_v[e] = wr_in_slice_v[e] && wr_in_body_v[e];
          wr_ysel_v[e] = wr_mpass_v[e] ? alu_b : rd_vs2_data;
        end
      end
    end else if (op_vmv) begin
      // vmv.v.v 的源 = **vs1**（汇编器实测：vmv.v.v vd,vs ⇒ vs1=vs、vs2=0）
      for (int e = 0; e < 16; e++) begin
        if (e < int'(elems_reg)) begin
          wr_pos_v[e] = wr_in_slice_v[e] && wr_in_body_v[e];
          wr_ysel_v[e] = rd_vs1_data;
        end
      end
    end else if (op_slideup) begin
      // 写窗 [max(off,vstart), vl)；[0,off) 恒保留
      for (int e = 0; e < 16; e++) begin
        if (e < int'(elems_reg)) begin
          wr_pos_v[e] = wr_in_slice_v[e] && wr_in_body_v[e] && wr_mpass_v[e] &&
                        (5'(e) >= off_cap);
          wr_ysel_v[e] = y_perm;
        end
      end
    end else if (op_slidedown || op_slide1down) begin
      // 源越界（e+off ≥ 组元素数）⇒ tail 语义：vta=1 填 1（agn）、vta=0 保留
      for (int e = 0; e < 16; e++) begin
        if (e < int'(elems_reg)) begin
          automatic int srcidx = op_slide1down ? (e + 1) : (e + int'(off_raw));
          wr_pos_v[e] = wr_in_slice_v[e] && wr_in_body_v[e] && wr_mpass_v[e] &&
                        ((srcidx < int'(elems_reg)) || vta_q);
          wr_agn_v[e] = (srcidx >= int'(elems_reg));
          wr_ysel_v[e] = y_perm;
        end
      end
    end else if (op_slide1up) begin
      // vd[0]=标量、vd[e]=vs2[e-1]；窗口 [vstart, vl) 标准掩码
      for (int e = 0; e < 16; e++) begin
        if (e < int'(elems_reg)) begin
          wr_pos_v[e] = wr_in_slice_v[e] && wr_in_body_v[e] && wr_mpass_v[e];
          wr_ysel_v[e] = y_perm;
        end
      end
    end else if (op_gather) begin
      // 索引越界的目的元素写 0（体部恒写）
      for (int e = 0; e < 16; e++) begin
        if (e < int'(elems_reg)) begin
          wr_pos_v[e] = wr_in_slice_v[e] && wr_in_body_v[e] && wr_mpass_v[e];
          wr_ysel_v[e] = y_perm;
        end
      end
    end else if (op_compress) begin
      // 目的 p：p < popcount ⇒ 打包值；p ≥ popcount ⇒ tail 语义
      for (int e = 0; e < 16; e++) begin
        if (e < int'(elems_reg)) begin
          automatic int src = compress_src(e, sew_q, vl_q, rd_vs1_data);
          wr_pos_v[e] = wr_in_slice_v[e] && wr_in_body_v[e] && (src >= 0);
          wr_ysel_v[e] = y_perm;
        end
      end
    end else if (op_vdot) begin
      // vdot（G2）：只写 vl 内的目的 lane（tail undisturbed）；掩码只影响累加项，
      // 不参与写使能（厂商 QEMU `do_vext_vv_x`：lane i<vl 恒写回部分和）。
      // SEW 恒 e32 ⇒ elems_reg=4、元素号 = lane 号、字节宽 = 4 B。
      for (int e = 0; e < 16; e++) begin
        if (e < int'(elems_reg)) begin
          wr_pos_v[e] = vdot_lane_en[e];
          wr_ysel_v[e] = vdot_vec;
          wr_agn_v[e]  = 1'b0;
        end
      end
    end else if (op_vid) begin
      // vid.v：标准窗口 + 掩码；数据 = 元素号
      for (int e = 0; e < 16; e++) begin
        if (e < int'(elems_reg)) begin
          wr_pos_v[e] = wr_in_slice_v[e] && wr_in_body_v[e] && wr_mpass_v[e];
          wr_ysel_v[e] = vid_vec;
        end
      end
    end else begin
      // 元素类（算术/逻辑/移位/min/max/乘/乘加/饱和/定点/进位链）：
      // 标准窗口 + 掩码（vadc/vsbc 的掩码位同时是进位入，见 alu_cin）
      for (int e = 0; e < 16; e++) begin
        if (e < int'(elems_reg)) begin
          wr_pos_v[e] = wr_in_slice_v[e] && wr_in_body_v[e] && wr_mpass_v[e];
          wr_ysel_v[e] = alu_y;
        end
      end
    end
    // tail / body-mask-off 的 agnostic 统一口径（merge/vmv/vdot 除外，见文件头注释）
    for (int e = 0; e < 16; e++) begin
      if (e < int'(elems_reg)) begin
        if (!op_cmp && !op_vdot && !wr_pos_v[e] && !op_merge && !op_vmv) begin
          if (!wr_in_body_v[e] && vta_q) begin
            wr_pos_v[e] = 1'b1;
            wr_agn_v[e] = 1'b1;
          end else if (wr_in_body_v[e] && !wr_mpass_v[e] && vma_q) begin
            wr_pos_v[e] = 1'b1;
            wr_agn_v[e] = 1'b1;
          end
        end
      end
    end

    // ---- 饱和标志：只看**实际落笔**的元素（掩掉/尾部不算）-----------------
    //   必须用 rd_v_q（S1 数据有效）门控：S0 那一拍 rd_* 还挂着上一片的残留数据，
    //   否则上一条饱和指令的 sat 会在新指令的 S0 拍被重复计入（实测 vsaddu 之后
    //   紧跟一条不饱和的 vsaddu，vxsat 仍然置位）。
    sat_any_v = 1'b0;
    if (rd_v_q)
      for (int e = 0; e < 16; e++)
        if (wr_pos_v[e] && alu_sat[e]) sat_any_v = 1'b1;

    // ---- S2a 输出：每元素选中数据 + 比较类新位（数据合成留给 S2b）----------
    y_sel_v   = '0;
    cmp_bit_v = '0;
    cmp_any_v = 1'b0;
    for (int e = 0; e < 16; e++) begin
      if (e < int'(elems_reg)) begin
        unique case (sew_q)
          3'd0:    y_sel_v[e*8  +: 8]  = wr_ysel_v[e][e*8  +: 8];
          3'd1:    y_sel_v[e*16 +: 16] = wr_ysel_v[e][e*16 +: 16];
          3'd2:    y_sel_v[e*32 +: 32] = wr_ysel_v[e][e*32 +: 32];
          default: y_sel_v[e*64 +: 64] = wr_ysel_v[e][e*64 +: 64];
        endcase
      end
      // 比较类：v0 位合成。体部+掩码通过 = 谓词；体部掩掉 = vma；尾部 = vta；
      // 其余（含窗口外）保留 v0_q 快照值。整片字节全写（数据逐位合成）。
      if (op_cmp) begin
        automatic logic newbit;
        // vmadc/vmsbc：窗口内**每个**元素都写进位/借位出（v0 只当进位入，不当掩码）；
        //   普通谓词类仍按 v0 掩码（掩掉位保留旧值 / vma 填 1）。
        // 「保留旧位」的源是**目的寄存器旧值**（rd_vd_data）而不是 v0：vd=0 时二者
        //   相同（掩码类指令的常规写法），vd≠0 时必须取目的寄存器的旧位
        //   （2026-12-11：原实现恒取 v0，vd≠0 的 vmseq/vmadc 尾部位会串成 v0 的位）。
        if (wr_in_slice_v[e] && wr_in_body_v[e] && (wr_mpass_v[e] || op_mask_carry))
          newbit = alu_mask[e];
        else if (wr_in_slice_v[e] && wr_in_body_v[e] && !wr_mpass_v[e])
          newbit = vma_q ? 1'b1 : rd_vd_data[32'(base_elem) + e];
        else if (!wr_in_body_v[e])
          newbit = vta_q ? 1'b1 : rd_vd_data[32'(base_elem) + e];   // 尾部跨 slice_hi
        else
          newbit = rd_vd_data[32'(base_elem) + e];
        cmp_bit_v[e] = newbit;
        if ((int'(base_elem) + e) < 128) cmp_any_v = 1'b1;
      end
    end
  end

  // ---- S2b：写数据/字节掩码合成（输入全部来自寄存器）---------------------
  //   vdot（G2）：y_sel_v 每 32 bit lane 就是 vdot_acc 的该 lane（SEW=e32 ⇒
  //   elems_reg=4，元素 = lane，pos = lane_en）；其它 op 的 agnostic 填 1 仍按
  //   SEW 宽度由 wv_agn_q 选。
  logic [127:0]        wv_data;
  logic [VLEN_P/8-1:0] wv_mask;
  logic [VLEN_P/8-1:0] wv_cmp_mask;
  always_comb begin
    wv_data     = wv_vd_q;
    wv_mask     = '0;
    wv_cmp_mask = '0;
    if (wv_cmp_vld_q) begin
      // 比较/掩码形：位合成（片内 16 bit 落到组内偏移 wv_base_q 处）。基数据用
      // **旧 vd**（`wv_vd_q`）——vd=0 时它就是 v0（同源），vd≠0 时才是正确的
      // 目的寄存器旧值（vmslt/vmadc 等写任意掩码寄存器，RVV §11.8/§12.3）。
      wv_data = wv_vd_q;
      for (int e = 0; e < 16; e++) begin
        if ((32'(wv_base_q) + e) < 128)
          wv_data[32'(wv_base_q) + e] = wv_cmp_q[e];
      end
      // 字节跨度：本片元素区间对应的 v0 字节（LMUL>1 时随片基平移）
      for (int b = 0; b < int'(BYTES); b++) begin
        wv_cmp_mask[b] = (b >= int'(wv_base_q) / 8) &&
                         (b < (int'(wv_base_q) + int'(elems_reg) + 7) / 8);
      end
    end else if (wv_vdot_q) begin
      // vdot：S2b 做 S32 环绕累加（S2a 只出点积和）；非 lane_en 的 lane 保留旧值
      wv_data = wv_vd_q;
      wv_mask = '0;
      for (int lane = 0; lane < 4; lane++) begin
        if (wv_pos_q[lane]) begin
          // 三个 32 bit 量模 2^32 相加 = 有符号和（真值 ≤ 2^17，不溢出）
          wv_data[lane*32 +: 32] = 32'(wv_vd_q[lane*32 +: 32] +
                                      wv_ysel_q[lane*32 +: 32] +
                                      wv_ysel2_q[lane*32 +: 32]);
          wv_mask[lane*4 +: 4]   = 4'hF;
        end
      end
    end else begin
      for (int e = 0; e < 16; e++) begin
        if (wv_pos_q[e]) begin
          unique case (sew_q)
            3'd0: begin
              wv_data[e*8 +: 8] = wv_agn_q[e] ? 8'hFF : wv_ysel_q[e*8 +: 8];
              wv_mask[e] = 1'b1;
            end
            3'd1: begin
              wv_data[e*16 +: 16] = wv_agn_q[e] ? 16'hFFFF : wv_ysel_q[e*16 +: 16];
              wv_mask[e*2 +: 2] = 2'b11;
            end
            3'd2: begin
              wv_data[e*32 +: 32] = wv_agn_q[e] ? 32'hFFFF_FFFF : wv_ysel_q[e*32 +: 32];
              wv_mask[e*4 +: 4] = 4'hF;
            end
            default: begin
              wv_data[e*64 +: 64] = wv_agn_q[e] ? 64'hFFFF_FFFF_FFFF_FFFF
                                               : wv_ysel_q[e*64 +: 64];
              wv_mask[e*8 +: 8] = 8'hFF;
            end
          endcase
        end
      end
    end
  end

  // ---- 拍序（S0 读指针 → S1 RD → S2 EXE → S3 WB）--------------------------
  // 读地址由**锁存快照**给（不再用 i_vd：授权后调用方端口会翻页，原实现的
  //   `i_vd + slice_q` 只在「读与授权同拍」时成立；切流水后读晚一拍，必须用
  //   `vd_q`）。
  assign o_req_ready = !busy_q;
  // 掩码形（比较/vmadc/vmsbc）的旧值来自**单个**寄存器 vd（掩码寄存器不是 LMUL
  //   组），其余数据类按组内片号递增读。
  assign o_rd_vd_addr  = op_cmp ? vd_q : 5'(vd_q  + 5'(slice_q));
  assign o_rd_vs2_addr = 5'(vs2_q + 5'(slice_q));
  assign o_rd_vs1_addr = 5'(vs1_q + 5'(slice_q));

  // 比较类：写回的是 **v0 的掩码位**（不写数据 VR）
  logic cmp_q;
  assign cmp_q = alu_mask_vld;

  // ---- S2b → S3（写口寄存器）-------------------------------------------
  // 门控：flush 当拍不落笔（与 `openpif_vec_ctrl` 的「flush 拍取消」契约一致）。
  logic            wr_en_c;
  logic [4:0]      wr_addr_c;
  logic [127:0]    wr_data_c;
  logic [VLEN_P/8-1:0] wr_mask_c;
  assign wr_en_c   = wv_v_q && !flush_i &&
                     (wv_cmp_vld_q ? (wv_cmp_any_q && (|wv_cmp_mask)) : (|wv_mask));
  assign wr_addr_c = wv_cmp_vld_q ? vd_q : 5'(vd_q + 5'(wv_slice_q));
  assign wr_data_c = wv_data;
  assign wr_mask_c = wv_cmp_vld_q ? wv_cmp_mask : wv_mask;

  // ---- S3（WB）：写口寄存器直连 VRF --------------------------------------
  // 完成 = 最后一片的写拍（与旧口径同拍关系：done 与最后一次写同拍）
  assign o_wr_en   = wr_en_q && !flush_i;   // flush 拍不落笔（旧口径保持）
  assign o_wr_addr = wr_addr_q;
  assign o_wr_data = wr_data_q;
  assign o_wr_mask = wr_mask_q;

  // 完成 = 最后一片的写拍（与旧口径同拍关系：done 与最后一次写同拍）
  assign o_done        = wr_v_q && (wr_slice_q == 4'(nslice_q - 4'd1));
  assign o_vstart_out  = 8'd0;

  logic wr_last;
  assign wr_last = o_done;

  // ---- vxsat：整条指令的饱和累积（grant 清零；每片 OR）-------------------
  logic sat_acc_q;
  assign o_vxsat = sat_acc_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      busy_q    <= 1'b0;
      slice_q   <= 4'd0;
      nslice_q  <= 4'd1;
      rd_pend_q <= 1'b0;
      rd_v_q    <= 1'b0;
      rd_slice_q<= 4'd0;
      rd_vd_data<= '0; rd_vs2_data <= '0; rd_vs1_data <= '0;
      rd_v0_slice_q <= 16'd0;
      wv_v_q    <= 1'b0;
      wv_slice_q<= 4'd0;
      wv_base_q <= 8'd0;
      wv_pos_q  <= '0; wv_agn_q <= '0; wv_cmp_q <= '0;
      wv_ysel_q <= '0; wv_ysel2_q <= '0; wv_vd_q <= '0;
      wv_cmp_vld_q <= 1'b0; wv_cmp_any_q <= 1'b0; wv_vdot_q <= 1'b0;
      wr_v_q    <= 1'b0;
      wr_slice_q<= 4'd0;
      wr_en_q   <= 1'b0; wr_addr_q <= '0; wr_data_q <= '0; wr_mask_q <= '0;
      sat_acc_q <= 1'b0;
      vd_q      <= '0; vs2_q <= '0; vs1_q <= '0; op_q <= OP_ADD;
      vdot_op_q <= 2'd0;
      vx_q      <= 1'b0; vm_q <= 1'b1; vta_q <= 1'b0; vma_q <= 1'b0;
      sew_q     <= 3'd2;
      vl_q      <= '0; vstart_q <= '0; scalar_q <= '0; v0_q <= '0;
    end else if (flush_i) begin
      // 取消：三段全部作废（S3 里挂着的写也丢掉 ⇒ flush 拍不写 VR）
      busy_q  <= 1'b0;
      slice_q <= 4'd0;
      nslice_q <= 4'd1;
      rd_pend_q <= 1'b0;
      rd_v_q    <= 1'b0;
      wv_v_q    <= 1'b0;
      wv_cmp_vld_q <= 1'b0;
      wr_v_q    <= 1'b0;
      wr_en_q   <= 1'b0;
      sat_acc_q <= 1'b0;            // 被冲刷的指令不得置 vxsat
    end else if (!busy_q) begin
      if (i_req_valid) begin
        busy_q <= 1'b1; slice_q <= 4'd0;
        rd_pend_q <= 1'b1; rd_v_q <= 1'b0; wr_v_q <= 1'b0; wr_en_q <= 1'b0;
        wv_v_q <= 1'b0; wv_cmp_vld_q <= 1'b0;
        sat_acc_q <= 1'b0;
        unique case (i_vlmul)
          3'd0: nslice_q <= 4'd1;
          3'd1: nslice_q <= 4'd2;
          3'd2: nslice_q <= 4'd4;
          3'd3: nslice_q <= 4'd8;
          default: nslice_q <= 4'd1;
        endcase
        vd_q <= i_vd; vs2_q <= i_vs2; vs1_q <= i_vs1; op_q <= i_op;
        vdot_op_q <= i_vdot_op;
        vx_q <= i_vx; vm_q <= i_vm; vta_q <= i_vta; vma_q <= i_vma;
        sew_q <= i_vsew;
        vl_q <= i_vl; vstart_q <= i_vstart; scalar_q <= i_scalar; v0_q <= i_v0;
      end
    end else begin
      // S3 ← S2b（写口）
      wr_v_q     <= wv_v_q;
      wr_slice_q <= wv_slice_q;
      wr_en_q    <= wr_en_c;
      wr_addr_q  <= wr_addr_c;
      wr_data_q  <= wr_data_c;
      wr_mask_q  <= wr_mask_c;
      // S2b ← S2a（ALU 结果 + 逐元素决策 + 该片 vd 旧值）
      wv_v_q       <= rd_v_q;
      wv_slice_q   <= rd_slice_q;
      wv_base_q    <= base_elem;
      wv_pos_q     <= wr_pos_v;
      wv_agn_q     <= wr_agn_v;
      wv_ysel_q    <= y_sel_v;
      wv_ysel2_q   <= vdot_vec_b;
      wv_cmp_q     <= cmp_bit_v;
      wv_cmp_vld_q <= cmp_q;
      wv_cmp_any_q <= cmp_any_v;
      wv_vdot_q    <= op_vdot;
      wv_vd_q      <= rd_vd_data;
      sat_acc_q    <= sat_acc_q | sat_any_v;
      // S2a ← S1（本拍读到的片数据）
      rd_v_q     <= rd_pend_q;
      rd_slice_q <= slice_q;
      rd_vd_data <= i_rd_vd_data;
      rd_vs2_data<= i_rd_vs2_data;
      rd_vs1_data<= i_rd_vs1_data;
      rd_v0_slice_q <= 16'(v0_q >> (int'(slice_q) * 16));
      // S0 读指针推进（片数到了就停，靠 S1/S2 排空）
      if (rd_pend_q) begin
        if (slice_q == 4'(nslice_q - 4'd1)) rd_pend_q <= 1'b0;
        else slice_q <= slice_q + 4'd1;
      end
      // 收尾：最后一片的写拍 ⇒ 下拍 idle（o_done 见上）
      if (wr_last) busy_q <= 1'b0;
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (o_wr_en) begin
      assert (o_wr_mask != '0) else $error("vec_top: write with empty mask");
      assert (int'(o_wr_addr) < VREG_N) else $error("vec_top: VR write addr out of range");
    end
    if (o_done)
      assert (vl_q <= 8'd128) else $error("vec_top: vl beyond VLMAX bound");
  end
`endif

endmodule
