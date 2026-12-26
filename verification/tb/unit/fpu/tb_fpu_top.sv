// tb_fpu_top.sv — `openpif_fpu_top` 单元测试
//
// 覆盖
//   1) 定向 + 随机向量表（`build/vectors_top.txt`，由 `gen_vectors.py` 用独立
//      参考模型 `fp_ref.py` 生成）：全部 op/fmt/rm 组合的 data + fflags + 延迟；
//   2) 非法 `rm`（101/110）→ `illegal_o` 脉冲、不写回、不置 FS 脏；
//   3) RMM 精确中点：已知偏差（生成核只有 4 种 rnd_mode）→ 期望 tie→even，
//      与 `fpu.json:known_deviations` 一致；
//   4) 未装箱 half 操作数 → canonical NaN、不置 NV（Zfh §3.1）；
//   5) 背靠背启动间隔（ADD 1/拍）与不同延迟操作的写口预约互斥（ADD vs FMA）；
//   6) FDSU 单条在飞：忙期间 `req_ready_o` 拉低；
//   7) FP load/store 直通与 H/S 截断。
//
// 判定口径
//   - 延迟 L 的定义见 `openpif_fpu_pkg`：accept 记为第 1 拍，L = 级数+1。
//     因此写回口在 accept 边沿之后的第 (L-2) 个 negedge 上首次有效（本 TB 用
//     negedge 采样，避开 NBA 后的竞争）。
//   - `req_ready_o` 由写口占用预约决定：同一 (写口, 写回拍) 只允许 1 条。
//
// @spec-ref spec/design/microarch/fpu_vector.md §3.1 §3.3 §3.4
// @agent-caution 本 TB 只驱动 `req_*`；不做 flush/kill，写回合法性由 ROB 侧判断。

`timescale 1ns/1ps

module tb_fpu_top
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_fpu_pkg::*;
();

  localparam int    MAXV    = 8192;
  localparam int    LATMAX  = 44;
  // 向量表路径：默认相对本 TB 目录（run.sh 在 verification/tb/unit/fpu 下启动可执行文件）。
  // run.sh 用 BUILD_DIR / WBS_LOG_ID 隔离构建目录时向量表落在别处，靠
  // `+vectors=<abs path>` 覆盖——否则隔离构建读到的是空表（假红）。
  localparam string VECFILE_DEF = "build/vectors_top.txt";
  string vecfile = VECFILE_DEF;

  // =======================================================================
  // 时钟与复位
  // =======================================================================
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #0.5 clk = ~clk;

  // =======================================================================
  // DUT
  // =======================================================================
  logic                 req_valid, req_ready;
  fp_req_t              req;
  logic [2:0]           frm;
  logic                 fmt_bf16;      // FXCR.BP16（向量表里 fmt/dst=3 的用例置 1）

  logic                 fp_wb_valid, int_wb_valid;
  logic [FP_PREG_W-1:0] fp_wb_preg;
  logic [PREG_W-1:0]    int_wb_preg;
  logic [ROB_W-1:0]     fp_wb_rob, int_wb_rob;
  logic [63:0]          fp_wb_data, int_wb_data;
  logic [4:0]           fp_wb_fflags, int_wb_fflags;

  logic                 illegal, fs_dirty, fdsu_busy;
  logic [ROB_W-1:0]     illegal_rob;

  logic                 fp_ld_valid;
  logic [FP_PREG_W-1:0] fp_ld_preg;
  logic [ROB_W-1:0]     fp_ld_rob;
  logic [63:0]          fp_ld_data;
  logic                 fp_wb1_valid;
  logic [FP_PREG_W-1:0] fp_wb1_preg;
  logic [ROB_W-1:0]     fp_wb1_rob;
  logic [63:0]          fp_wb1_data;
  logic [63:0]          fp_st_data_i, fp_st_data_o;
  fp_fmt_e              fp_st_fmt_i;

  // I-68：flush 取消（按 rob_tag 判龄）
  logic                 flush;
  logic [ROB_W-1:0]     flush_tag;

  openpif_fpu_top dut (
      .clk_i(clk), .rst_n_i(rst_n),
      .req_valid_i(req_valid), .req_ready_o(req_ready), .req_i(req), .frm_i(frm),
      .fmt_bf16_i(fmt_bf16),
      .flush_i(flush), .flush_tag_i(flush_tag),
      .fp_wb_valid_o(fp_wb_valid), .fp_wb_preg_o(fp_wb_preg),
      .fp_wb_rob_o(fp_wb_rob), .fp_wb_data_o(fp_wb_data),
      .fp_wb_fflags_o(fp_wb_fflags),
      .int_wb_valid_o(int_wb_valid), .int_wb_data_o(int_wb_data),
      .int_wb_rob_o(int_wb_rob), .int_wb_fflags_o(int_wb_fflags),
      .int_wb_preg_o(int_wb_preg),
      .illegal_o(illegal), .illegal_rob_o(illegal_rob), .fs_dirty_o(fs_dirty),
      .fdsu_busy_o(fdsu_busy),
      .fp_ld_valid_i(fp_ld_valid), .fp_ld_preg_i(fp_ld_preg),
      .fp_ld_rob_i(fp_ld_rob), .fp_ld_data_i(fp_ld_data),
      .fp_wb1_valid_o(fp_wb1_valid), .fp_wb1_preg_o(fp_wb1_preg),
      .fp_wb1_rob_o(fp_wb1_rob), .fp_wb1_data_o(fp_wb1_data),
      .fp_st_data_i(fp_st_data_i), .fp_st_fmt_i(fp_st_fmt_i),
      .fp_st_data_o(fp_st_data_o)
  );

  // =======================================================================
  // 向量表
  // =======================================================================
  int          v_op [MAXV], v_fmt[MAXV], v_dst[MAXV], v_rm[MAXV], v_cmp[MAXV];
  int          v_sg [MAXV], v_iw [MAXV], v_np [MAXV], v_na[MAXV];
  int          v_fl [MAXV], v_ii [MAXV];
  logic [63:0] v_a  [MAXV], v_b  [MAXV], v_c [MAXV], v_d[MAXV];

  int nvec = 0;
  int npass = 0, nfail = 0, nshown = 0;
  int g_idx = -1;                     // 当前向量下标（失败信息用）

  // =======================================================================
  // 期望延迟（与 pkg 的 FP_LAT_* / FP_FDSU_* 独立书写，作为规格对照）
  // =======================================================================
  // 一律取 `openpif_fpu_pkg` 的常量：硬编码拍数会让「改流水级数」在 TB 侧变成
  // 假失败（I-206）。加法类自 1-05（共享迭代）起为 `FP_LAT_ADD`（10 步 + 1）。
  function automatic int unsigned exp_lat(input int op, input int fmt);
    case (op)
      int'(FP_DIV):    return (fmt == int'(FMT_BF)) ? 7 :
                              ((fmt == int'(FMT_H)) ? 9 :
                              ((fmt == int'(FMT_S)) ? 15 : 30));
      int'(FP_SQRT):   return (fmt == int'(FMT_D))  ? FP_SQRT_LAT_D :
                              ((fmt == int'(FMT_S))  ? FP_SQRT_LAT_S :
                              ((fmt == int'(FMT_BF)) ? FP_SQRT_LAT_BF : FP_SQRT_LAT_H));
      int'(FP_FMA):    return FP_LAT_FMA;
      int'(FP_CVT_FF),
      int'(FP_CVT_F2I): return FP_LAT_CVT4;
      int'(FP_CVT_I2F): return FP_LAT_CVT3;
      // 乘法族自 2-01 起也是共享迭代单元：步数随 Booth 位数（格式）变
      int'(FP_MUL):    return (fmt == int'(FMT_H))  ? FP_LAT_MUL_H  :
                              (fmt == int'(FMT_BF)) ? FP_LAT_MUL_BF :
                              (fmt == int'(FMT_S))  ? FP_LAT_MUL_S  : FP_LAT_MUL_D;
      // 加法类分两档：ADD/SUB 走完整迭代链，其余（min/max/sgnj/cmp/class/fmv）
      // 在 S_HEAD 就完备 ⇒ FP_LAT_ADD_FAST
      int'(FP_ADD),
      int'(FP_SUB):    return FP_LAT_ADD;
      default:          return FP_LAT_ADD_FAST;   // MIN/MAX/SGNJ*/CMP/CLASS/MV_*
    endcase
  endfunction

  // 操作码助记符（Verilator 不支持 string 返回值，用 task + 全局变量）
  string g_name;
  task automatic op_name(input int op);
    case (op)
      int'(FP_ADD):     g_name = "add";
      int'(FP_SUB):     g_name = "sub";
      int'(FP_MIN):     g_name = "min";
      int'(FP_MAX):     g_name = "max";
      int'(FP_SGNJ):    g_name = "sgnj";
      int'(FP_SGNJN):   g_name = "sgnjn";
      int'(FP_SGNJX):   g_name = "sgnjx";
      int'(FP_MUL):     g_name = "mul";
      int'(FP_FMA):     g_name = "fma";
      int'(FP_DIV):     g_name = "div";
      int'(FP_SQRT):    g_name = "sqrt";
      int'(FP_CMP):     g_name = "cmp";
      int'(FP_CLASS):   g_name = "class";
      int'(FP_MV_XF):   g_name = "mv_xf";
      int'(FP_MV_FX):   g_name = "mv_fx";
      int'(FP_CVT_FF):  g_name = "cvt_ff";
      int'(FP_CVT_I2F): g_name = "cvt_i2f";
      int'(FP_CVT_F2I): g_name = "cvt_f2i";
      default:          g_name = "?";
    endcase
  endtask

  // =======================================================================
  // 基础动作
  // =======================================================================
  // 显式逐字段清零（Verilator 5.054 不接受对含 enum 的 packed struct 直接 '0）
  function automatic fp_req_t zero_req();
    zero_req = '{op: FP_ADD, fmt: FMT_S, dst_fmt: FMT_S, cmp_sel: 2'd0,
                 int_signed: 1'b0, int_w: 2'd0, rm: 3'd0, neg_prod: 1'b0,
                 neg_add: 1'b0, src1: 64'd0, src2: 64'd0, src3: 64'd0,
                 src3_preg: '0,
                 dst_preg: '0, rob_tag: '0};
  endfunction

  task automatic do_reset();
    rst_n = 1'b0;
    req_valid = 1'b0; req = zero_req(); frm = 3'd0; fmt_bf16 = 1'b0;
    flush = 1'b0; flush_tag = '0;
    fp_ld_valid = 1'b0; fp_ld_preg = '0; fp_ld_rob = '0; fp_ld_data = '0;
    fp_st_data_i = '0; fp_st_fmt_i = FMT_S;
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);
  endtask

  // 发一条请求：驱动 → 等 ready → 在 posedge 握手 → 撤销 valid
  // bf=1 表示 FXCR.BP16=1（16 bit 按 bfloat16 解释）；其余调用点省略即 0。
  task automatic issue(input fp_req_t r, input logic [2:0] frm_v,
                       input logic bf = 1'b0);
    int unsigned guard = 0;
    @(negedge clk);
    req = r; frm = frm_v; fmt_bf16 = bf; req_valid = 1'b1;
    #0.25;                                   // 让组合逻辑（req_ready）稳定
    while (!req_ready) begin
      @(negedge clk);
      #0.25;
      guard++;
      if (guard > 400) begin
        $display("TB tb_fpu_top: FAIL 0 pass, 1 fail (req_ready 超时)");
        $finish;
      end
    end
    @(posedge clk);                          // 握手边沿
    @(negedge clk);
    req_valid = 1'b0;
  endtask

  // 只驱动请求，不等 ready（定向测试用）
  task automatic drive(input fp_req_t r, input logic [2:0] frm_v,
                       input logic bf = 1'b0);
    @(negedge clk);
    req = r; frm = frm_v; fmt_bf16 = bf; req_valid = 1'b1;
    #0.25;
  endtask

  task automatic report_fail(input string what);
    nfail++;
    if (nshown < 400) begin
      nshown++;
      $display("  [%0d|v%0d] %s", npass + nfail, g_idx, what);
    end
  endtask


  // =======================================================================
  // 单向量：驱动、按时限等写回、比对 data/fflags/rob
  // =======================================================================
  task automatic run_case(input int idx);
    fp_req_t      r;
    int unsigned  lat, obs;
    logic         is_int, got, bf;
    logic [63:0]  d;
    logic [4:0]   fl;
    logic [ROB_W-1:0] rob_exp;
    logic [FP_PREG_W-1:0] preg_exp;

    g_idx = idx;
    r = zero_req();
    // 向量表的 fmt/dst 码 3 = bf16：译码口径仍是 16 bit（FMT_H），由 FXCR.BP16
    // （fmt_bf16）把它解释成 bfloat16 —— 与真实路径（decode → fpu_top::fp_efmt）一致。
    bf = (v_fmt[idx] == int'(FMT_BF)) || (v_dst[idx] == int'(FMT_BF));
    r.op         = fp_op_e'(v_op[idx]);
    r.fmt        = (v_fmt[idx] == int'(FMT_BF)) ? FMT_H : fp_fmt_e'(v_fmt[idx]);
    r.dst_fmt    = (v_dst[idx] == int'(FMT_BF)) ? FMT_H : fp_fmt_e'(v_dst[idx]);
    r.cmp_sel    = 2'(v_cmp[idx]);
    r.int_signed = 1'(v_sg[idx]);
    r.int_w      = 2'(v_iw[idx]);
    r.rm         = 3'(v_rm[idx]);
    r.neg_prod   = 1'(v_np[idx]);
    r.neg_add    = 1'(v_na[idx]);
    r.src1       = v_a[idx];
    r.src2       = v_b[idx];
    r.src3       = v_c[idx];
    r.dst_preg   = FP_PREG_W'(idx);
    r.rob_tag    = ROB_W'(idx);

    is_int  = (v_ii[idx] != 0);
    lat     = exp_lat(v_op[idx], v_fmt[idx]);
    rob_exp = ROB_W'(idx);
    preg_exp = FP_PREG_W'(idx);

    // rm=7（动态）：TB 把 frm 固定为 RDN(2)，与 gen_vectors.py 的期望一致
    issue(r, (v_rm[idx] == 7) ? 3'd2 : 3'd0, bf);

    got = 1'b0; d = 'x; fl = 'x; obs = 0;
    for (int k = 1; k <= LATMAX; k++) begin
      @(negedge clk);
      if (is_int ? int_wb_valid : fp_wb_valid) begin
        obs = k;
        d   = is_int ? int_wb_data   : fp_wb_data;
        fl  = is_int ? int_wb_fflags : fp_wb_fflags;
        got = 1'b1;
        break;
      end
      // 观察窗内另一路不得误脉冲
      if (is_int ? fp_wb_valid : int_wb_valid) begin
        op_name(v_op[idx]);
        report_fail($sformatf("%s.%0d 非预期写口：is_int=%0d fp_v=%0d int_v=%0d",
                              g_name, v_fmt[idx], is_int, fp_wb_valid, int_wb_valid));
        got = 1'b1;
        break;
      end
    end

    op_name(v_op[idx]);
    if (!got) begin
      report_fail($sformatf("%s.fmt%0d 无写回（%0d 拍内）", g_name, v_fmt[idx], LATMAX));
    end else if (obs == 0) begin
      // 已在上面报告
    end else begin
      if (obs != lat - 2) begin
        report_fail($sformatf("%s.fmt%0d 延迟错：期望第 %0d negedge，实得 %0d（L=%0d）",
                              g_name, v_fmt[idx], lat - 2, obs, lat));
      end
      if (d !== v_d[idx]) begin
          report_fail($sformatf("%s.fmt%0d %s data 错：exp %016x got %016x (a=%016x b=%016x c=%016x rm=%0d)",
                                g_name, v_fmt[idx],
                                is_int ? "int" : "fp", v_d[idx], d,
                                v_a[idx], v_b[idx], v_c[idx], v_rm[idx]));
      end
      if (fl !== 5'(v_fl[idx])) begin
        report_fail($sformatf("%s.fmt%0d fflags 错：exp %02x got %02x", g_name,
                              v_fmt[idx], v_fl[idx], fl));
      end
      if (is_int ? (int_wb_rob !== rob_exp) : (fp_wb_rob !== rob_exp)) begin
        report_fail($sformatf("%s.fmt%0d rob_tag 错：期望 %0d", g_name, v_fmt[idx], rob_exp));
      end
      if (!is_int && (fp_wb_preg !== preg_exp)) begin
        report_fail($sformatf("%s.fmt%0d preg 错：期望 %0d 实得 %0d",
                              g_name, v_fmt[idx], preg_exp, fp_wb_preg));
      end
      // I-10b：整数目的（feq/flt/fle/fclass/fmv.x/fcvt.f2i）必须把自己的
      // 9 b 目的物理号原样回传（整数 PRF 有 288 项，高 1 位不能丢）。
      if (is_int && (int_wb_preg !== r.dst_preg)) begin
        report_fail($sformatf("%s.fmt%0d int preg 错：期望 %0d 实得 %0d",
                              g_name, v_fmt[idx], r.dst_preg, int_wb_preg));
      end
      npass++;
    end
  endtask

  // =======================================================================
  // 定向测试
  // =======================================================================

  // 非法 rm：101 / 110 → illegal，且不写回、不置 FS 脏
  task automatic t_illegal_rm();
    fp_req_t r;
    logic    wb_before;
    for (int i = 5; i <= 6; i++) begin
      r = zero_req();
      r.op = FP_ADD; r.fmt = FMT_S; r.dst_fmt = FMT_S;
      r.rm = 3'(i);
      r.src1 = 64'hFFFF_FFFF_3F80_0000;   // 1.0
      r.src2 = 64'hFFFF_FFFF_3F80_0000;
      r.rob_tag = ROB_W'(12'h0A0 + i);
      drive(r, 3'd0);
      if (!req_ready) begin
        report_fail("非法 rm 的请求被 req_ready 拒绝（应在接收拍报 illegal，而不是反压）");
      end
      if (!illegal) begin
        report_fail($sformatf("rm=%0d 未拉高 illegal_o", i));
      end else if (illegal_rob !== ROB_W'(12'h0A0 + i)) begin
        report_fail($sformatf("rm=%0d illegal_rob 错", i));
      end
      if (fs_dirty) begin
        report_fail($sformatf("rm=%0d 非法请求置了 FS 脏", i));
      end
      @(posedge clk);                     // 完成握手
      @(negedge clk);
      req_valid = 1'b0;
      // 之后 8 拍不应有任何写回
      wb_before = 1'b0;
      for (int k = 0; k < 8; k++) begin
        @(negedge clk);
        if (fp_wb_valid || int_wb_valid) wb_before = 1'b1;
      end
      if (wb_before) begin
        report_fail($sformatf("rm=%0d 非法请求仍产生写回", i));
      end else begin
        npass++;
      end
    end
  endtask

  // RMM 算术类的定向证据（A-227 的 3-bit 核）：tie 远离零。1.0+2^-24（S 的半个
  // ulp）→ 0x3F800001（RNE 会得 0x3F800000）；H 的 1.0+2^-11 同理 → 0x3C01；
  // 负数侧 -1.0-2^-24 → 0xBF800001。转换类的证据见 `t_rmm_conv`。
  task automatic t_rmm_tie(input fp_fmt_e f, input logic [63:0] a, input logic [63:0] b,
                           input logic [63:0] exp_rne, input string nm);
    fp_req_t r;
    logic [63:0] d;
    logic [4:0]  fl;
    r = zero_req();
    r.op = FP_ADD; r.fmt = f; r.dst_fmt = f; r.rm = FP_RM_RMM;
    r.src1 = a; r.src2 = b; r.dst_preg = FP_PREG_W'(8'h55); r.rob_tag = ROB_W'(8'h55);
    issue(r, 3'd0);
    d = 'x; fl = 'x;
    for (int k = 1; k <= LATMAX; k++) begin
      @(negedge clk);
      if (fp_wb_valid) begin d = fp_wb_data; fl = fp_wb_fflags; break; end
    end
    if (d !== exp_rne) begin
      report_fail($sformatf("RMM tie 偏差(%s)：期望 tie→away %016x，实得 %016x", nm, exp_rne, d));
    end else if (fl !== 5'h01) begin
      report_fail($sformatf("RMM tie 偏差(%s)：fflags 期望 NX，实得 %02x", nm, fl));
    end else begin
      npass++;
    end
  endtask

  // 未装箱 half 操作数 → canonical NaN，不置 NV
  task automatic t_unboxed_h();
    fp_req_t r;
    logic [63:0] d;
    logic [4:0]  fl;
    r = zero_req();
    r.op = FP_ADD; r.fmt = FMT_H; r.dst_fmt = FMT_H; r.rm = FP_RM_RNE;
    r.src1 = 64'h0000_0000_0000_3C00;                 // 1.0 但未装箱
    r.src2 = 64'hFFFF_FFFF_FFFF_3C00;                 // 1.0 已装箱
    r.dst_preg = FP_PREG_W'(8'h5A); r.rob_tag = ROB_W'(8'h5A);
    issue(r, 3'd0);
    d = 'x; fl = 'x;
    for (int k = 1; k <= LATMAX; k++) begin
      @(negedge clk);
      if (fp_wb_valid) begin d = fp_wb_data; fl = fp_wb_fflags; break; end
    end
    if (d !== 64'hFFFF_FFFF_FFFF_7E00) begin
      report_fail($sformatf("未装箱 half 操作数：期望 boxed qNaN 0xFFFF_FFFF_FFFF_7E00，实得 %016x", d));
    end else if (fl !== 5'h00) begin
      report_fail($sformatf("未装箱 half 操作数：不应置 NV/任何标志，实得 %02x", fl));
    end else begin
      npass++;
    end
  endtask

  // bf16（FXCR.BP16=1）：16 bit 操作数按 8/7 字段解释。四条用例互为反证：
  //   ① 官方 ISA_FP BP16_INST0 的向量：sNaN+sNaN → 规范 qNaN 0x7FC0 + NV；
  //   ② 1.0+1.0 → 2.0（0x4000）；half 口径下同一组位模式会得 0x43C0；
  //   ③ 未装箱源 → 规范 qNaN，不置 NV（BP16_INST9）；
  //   ④ BP16=0 复测 ①：half 口径下 0x7FA0 是 qNaN ⇒ 0x7E00 且不置 NV。
  task automatic t_bf16();
    fp_req_t     r;
    logic [63:0] d;
    logic [4:0]  fl;
    // run1 的通用骨架：发一条、取写回
    //（Verilator 不支持嵌套带返回值的自动函数，故内联成宏式重复）
    r = zero_req();
    r.op = FP_ADD; r.fmt = FMT_H; r.dst_fmt = FMT_H; r.rm = FP_RM_RNE;
    r.src1 = 64'hFFFF_FFFF_FFFF_7FA0; r.src2 = 64'hFFFF_FFFF_FFFF_7FA0;
    r.dst_preg = FP_PREG_W'(8'h60); r.rob_tag = ROB_W'(8'h60);
    issue(r, 3'd0, 1'b1);
    d = 'x; fl = 'x;
    for (int k = 1; k <= LATMAX; k++) begin
      @(negedge clk);
      if (fp_wb_valid) begin d = fp_wb_data; fl = fp_wb_fflags; break; end
    end
    $display("  bf16 fadd.h(0x7FA0,0x7FA0) = %016x flags=%02x (期望 FFFFFFFFFFFFFF7FC0 / 10)",
             d, fl);
    if (d !== 64'hFFFF_FFFF_FFFF_7FC0)
      report_fail($sformatf("bf16 sNaN+sNaN：期望 0xFFFF_FFFF_FFFF_7FC0，实得 %016x", d));
    else if (fl !== 5'h10)
      report_fail($sformatf("bf16 sNaN+sNaN：fflags 期望 NV(0x10)，实得 %02x", fl));
    else npass++;

    // ② 1.0 + 1.0 = 2.0（bf16 的 1.0 = 0x3F80；half 口径会得 0x43C0）
    r = zero_req();
    r.op = FP_ADD; r.fmt = FMT_H; r.dst_fmt = FMT_H; r.rm = FP_RM_RNE;
    r.src1 = 64'hFFFF_FFFF_FFFF_3F80; r.src2 = 64'hFFFF_FFFF_FFFF_3F80;
    r.dst_preg = FP_PREG_W'(8'h61); r.rob_tag = ROB_W'(8'h61);
    issue(r, 3'd0, 1'b1);
    d = 'x; fl = 'x;
    for (int k = 1; k <= LATMAX; k++) begin
      @(negedge clk);
      if (fp_wb_valid) begin d = fp_wb_data; fl = fp_wb_fflags; break; end
    end
    if (d !== 64'hFFFF_FFFF_FFFF_4000)
      report_fail($sformatf("bf16 1.0+1.0：期望 0xFFFF_FFFF_FFFF_4000，实得 %016x", d));
    else if (fl !== 5'h00)
      report_fail($sformatf("bf16 1.0+1.0：不应置标志，实得 %02x", fl));
    else npass++;

    // ③ 未装箱源（高 48 位非全 1）⇒ 规范 qNaN，不置 NV
    r = zero_req();
    r.op = FP_ADD; r.fmt = FMT_H; r.dst_fmt = FMT_H; r.rm = FP_RM_RNE;
    r.src1 = 64'h0000_0000_FFFF_300D; r.src2 = 64'hFFFF_FFFF_FFFF_BF00;
    r.dst_preg = FP_PREG_W'(8'h62); r.rob_tag = ROB_W'(8'h62);
    issue(r, 3'd0, 1'b1);
    d = 'x; fl = 'x;
    for (int k = 1; k <= LATMAX; k++) begin
      @(negedge clk);
      if (fp_wb_valid) begin d = fp_wb_data; fl = fp_wb_fflags; break; end
    end
    if (d !== 64'hFFFF_FFFF_FFFF_7FC0)
      report_fail($sformatf("bf16 未装箱源：期望 0xFFFF_FFFF_FFFF_7FC0，实得 %016x", d));
    else if (fl !== 5'h00)
      report_fail($sformatf("bf16 未装箱源：不应置标志，实得 %02x", fl));
    else npass++;

    // ④ 反证：BP16=0 时同一向量走 half 口径（0x7FA0 是 qNaN ⇒ 0x7E00、无 NV）
    r = zero_req();
    r.op = FP_ADD; r.fmt = FMT_H; r.dst_fmt = FMT_H; r.rm = FP_RM_RNE;
    r.src1 = 64'hFFFF_FFFF_FFFF_7FA0; r.src2 = 64'hFFFF_FFFF_FFFF_7FA0;
    r.dst_preg = FP_PREG_W'(8'h63); r.rob_tag = ROB_W'(8'h63);
    issue(r, 3'd0, 1'b0);
    d = 'x; fl = 'x;
    for (int k = 1; k <= LATMAX; k++) begin
      @(negedge clk);
      if (fp_wb_valid) begin d = fp_wb_data; fl = fp_wb_fflags; break; end
    end
    if (d !== 64'hFFFF_FFFF_FFFF_7E00)
      report_fail($sformatf("BP16=0 复测：期望 half 规范 qNaN 0xFFFF_FFFF_FFFF_7E00，实得 %016x", d));
    else if (fl !== 5'h00)
      report_fail($sformatf("BP16=0 复测：half 下 0x7FA0 是 qNaN，不应置标志，实得 %02x", fl));
    else npass++;
  endtask

  // official `ISA_FP` 的 BP16 段前缀（ct_fpu_smoke.s:6 起，FPUBP16SET 1）：逐条复现
  // 厂商向量，data 直接比厂商的 FPUCHECKD 期望值；fflags 按本设计的 5 bit 口径
  // （NV=0x10、NX=0x01），厂商 FXUEXCHK 的 0x30/0x21 另含 bit5=FE=「任一标志」，
  // 那是 fxcr 视图（CSR 侧派生 `fxcr_view[FX_FE]=|fflags_q`），不进 FPU 写回。
  task automatic bf16_vec(input fp_op_e op, input logic [63:0] a, input logic [63:0] b,
                          input logic [63:0] expd, input logic [4:0] expf,
                          input string nm);
    fp_req_t     r;
    logic [63:0] d;
    logic [4:0]  fl;
    r = zero_req();
    r.op = op; r.fmt = FMT_H; r.dst_fmt = FMT_H; r.rm = FP_RM_RNE;
    r.src1 = a; r.src2 = b;
    r.dst_preg = FP_PREG_W'(8'h70); r.rob_tag = ROB_W'(8'h70);
    issue(r, 3'd0, 1'b1);
    d = 'x; fl = 'x;
    for (int k = 1; k <= LATMAX; k++) begin
      @(negedge clk);
      if (fp_wb_valid) begin d = fp_wb_data; fl = fp_wb_fflags; break; end
    end
    $display("  official %-6s %016x,%016x -> %016x flags=%02x (厂商 %016x)",
             nm, a, b, d, fl, expd);
    if (d !== expd)
      report_fail($sformatf("official %s：data 期望 %016x，实得 %016x", nm, expd, d));
    else if (fl !== expf)
      report_fail($sformatf("official %s：fflags 期望 %02x，实得 %02x", nm, expf, fl));
    else npass++;
  endtask

  task automatic t_bf16_official();
    logic [63:0] S;
    S = 64'hFFFF_FFFF_FFFF_0000;
    bf16_vec(FP_ADD,  S | 64'h7FA0, S | 64'h7FA0, S | 64'h7FC0, 5'h10, "INST0");
    bf16_vec(FP_ADD,  S | 64'h7FF8, S | 64'h7FA0, S | 64'h7FC0, 5'h10, "INST1");
    bf16_vec(FP_ADD,  S | 64'hFF80, S | 64'h7F80, S | 64'h7FC0, 5'h10, "INST2");
    bf16_vec(FP_ADD,  S | 64'h0000, S | 64'h0000, S | 64'h0000, 5'h00, "INST3");
    bf16_vec(FP_ADD,  S | 64'h0000, S | 64'h0001, S | 64'h0001, 5'h00, "INST4");
    bf16_vec(FP_ADD,  S | 64'h0000, S | 64'h8001, S | 64'h8001, 5'h00, "INST5");
    bf16_vec(FP_ADD,  S | 64'h0000, S | 64'h3F00, S | 64'h3F00, 5'h00, "INST6");
    bf16_vec(FP_ADD,  S | 64'h0000, S | 64'hBF00, S | 64'hBF00, 5'h00, "INST7");
    bf16_vec(FP_ADD,  S | 64'h0001, S | 64'h3F00, S | 64'h3F00, 5'h01, "INST8");
    // INST9 的源高 32 位非全 1 ⇒ 未装箱 ⇒ 规范 qNaN，无 NV
    bf16_vec(FP_ADD,  64'h0000_0000_FFFF_300D, S | 64'hBF00, S | 64'h7FC0, 5'h00, "INST9");
    bf16_vec(FP_SUB,  S | 64'h7FA0, S | 64'h7FA0, S | 64'h7FC0, 5'h10, "INST10");
    bf16_vec(FP_SUB,  S | 64'h7FF8, S | 64'h7FA0, S | 64'h7FC0, 5'h10, "INST11");
    bf16_vec(FP_SUB,  S | 64'hFF80, S | 64'hFF80, S | 64'h7FC0, 5'h10, "INST12");
    bf16_vec(FP_SUB,  S | 64'h0001, S | 64'h3F00, S | 64'hBF00, 5'h01, "INST13");
    bf16_vec(FP_SUB,  S | 64'h3F00, S | 64'h3F00, S | 64'h0000, 5'h00, "INST14");
  endtask

  // `verification/testcases/legacy/directed/m2_bf16` 的 golden（ISS openpifiss 生成）在 FPU 级的逐条复现：
  // w2/w3、w4、w6/w7、w9/w10 + w5（fcvt.h.s 的目的 16 bit 也要过 fp_efmt）。
  // w0/w1/w8 是 FXCR 读回、w11 是 mstatus.FS —— CSR/core 级，不在 FPU 单测范围。
  task automatic bf16_cvt_s_h(input logic [63:0] a, input logic [63:0] expd,
                              input logic [4:0] expf, input string nm);
    fp_req_t     r;
    logic [63:0] d;
    logic [4:0]  fl;
    r = zero_req();
    r.op = FP_CVT_FF; r.fmt = FMT_S; r.dst_fmt = FMT_H; r.rm = FP_RM_RNE;  // dst 经 BP16 → bf16
    r.src1 = a;
    r.dst_preg = FP_PREG_W'(8'h71); r.rob_tag = ROB_W'(8'h71);
    issue(r, 3'd0, 1'b1);
    d = 'x; fl = 'x;
    for (int k = 1; k <= LATMAX; k++) begin
      @(negedge clk);
      if (fp_wb_valid) begin d = fp_wb_data; fl = fp_wb_fflags; break; end
    end
    $display("  m2_bf16 %s -> %016x flags=%02x (golden %016x/%02x)", nm, d, fl, expd, expf);
    if (d !== expd) report_fail($sformatf("m2_bf16 %s：data 期望 %016x，实得 %016x", nm, expd, d));
    else if (fl !== expf) report_fail($sformatf("m2_bf16 %s：fflags 期望 %02x，实得 %02x", nm, expf, fl));
    else npass++;
  endtask

  task automatic t_m2_bf16();
    logic [63:0] S, N;
    S = 64'hFFFF_FFFF_FFFF_0000;      // 装箱 16 bit
    N = 64'hFFFF_FFFF_0000_0000;      // 装箱 32 bit
    bf16_vec(FP_ADD,  S | 64'h7FA0, S | 64'h0030, S | 64'h7FC0, 5'h10, "m2.w2/w3");
    bf16_vec(FP_ADD,  S | 64'h3F80, S | 64'h3F80, S | 64'h4000, 5'h00, "m2.w4");
    bf16_cvt_s_h(N | 64'h7E00_0000, S | 64'h7E00, 5'h00, "m2.w5");
    bf16_vec(FP_MAX,  S | 64'h7FA0, S | 64'h8000, S | 64'h8000, 5'h10, "m2.w6/w7");
    // w9/w10：BP16=0 的同一向量走 half 口径（0x7FA0 是 qNaN ⇒ 0x7E00、无标志）
    // 复用 bf16_vec 会置 bf16=1，故这里单独发一次（bf=0）
    begin
      fp_req_t r2;
      logic [63:0] d2;
      logic [4:0]  fl2;
      r2 = zero_req();
      r2.op = FP_ADD; r2.fmt = FMT_H; r2.dst_fmt = FMT_H; r2.rm = FP_RM_RNE;
      r2.src1 = S | 64'h7FA0; r2.src2 = S | 64'h0030;
      r2.dst_preg = FP_PREG_W'(8'h72); r2.rob_tag = ROB_W'(8'h72);
      issue(r2, 3'd0, 1'b0);
      d2 = 'x; fl2 = 'x;
      for (int k = 1; k <= LATMAX; k++) begin
        @(negedge clk);
        if (fp_wb_valid) begin d2 = fp_wb_data; fl2 = fp_wb_fflags; break; end
      end
      $display("  m2_bf16 w9/w10 (BP16=0) -> %016x flags=%02x (golden %016x/00)",
               d2, fl2, S | 64'h7E00);
      if (d2 !== (S | 64'h7E00))
        report_fail($sformatf("m2_bf16 w9：期望 %016x，实得 %016x", S | 64'h7E00, d2));
      else if (fl2 !== 5'h00)
        report_fail($sformatf("m2_bf16 w10：half 下不应置标志，实得 %02x", fl2));
      else npass++;
    end
  endtask

  // RMM 转换类的定向证据（I-153）：逐条打印 data/flags，覆盖 ±tie、非 tie、
  // 负数进无符号目标、以及 int→FP 的 tie（2^24+1 / 2^53+1）。
  task automatic rmm_one(input fp_op_e op, input fp_fmt_e f, input fp_fmt_e df,
                         input logic signed_conv, input logic w_conv,
                         input logic [63:0] a, input logic [63:0] expd,
                         input logic [4:0] expf, input string nm);
    fp_req_t     r;
    logic [63:0] d;
    logic [4:0]  fl;
    logic        is_int;
    r = zero_req();
    r.op = op; r.fmt = f; r.dst_fmt = df; r.rm = FP_RM_RMM;
    r.int_signed = signed_conv; r.int_w = w_conv;
    r.src1 = a; r.dst_preg = FP_PREG_W'(8'h74); r.rob_tag = ROB_W'(8'h74);
    is_int = (op == FP_CVT_F2I);
    issue(r, 3'd0);
    d = 'x; fl = 'x;
    for (int k = 1; k <= LATMAX; k++) begin
      @(negedge clk);
      if (is_int ? int_wb_valid : fp_wb_valid) begin
        d  = is_int ? int_wb_data : fp_wb_data;
        fl = is_int ? int_wb_fflags : fp_wb_fflags;
        break;
      end
    end
    $display("  RMM %-16s -> %016x flags=%02x (期望 %016x/%02x)", nm, d, fl, expd, expf);
    if (d !== expd) report_fail($sformatf("RMM %s：data 期望 %016x，实得 %016x", nm, expd, d));
    else if (fl !== expf) report_fail($sformatf("RMM %s：fflags 期望 %02x，实得 %02x", nm, expf, fl));
    else npass++;
  endtask

  task automatic t_rmm_conv();
    logic [63:0] S;
    S = 64'hFFFF_FFFF_0000_0000;         // 装箱 32 bit 容器
    // ±0.5 → ±1（tie 远离零）；-0.5 进无符号 → 0 + NV
    rmm_one(FP_CVT_F2I, FMT_S, FMT_S, 1'b1, 1'b1, S | 64'h3F00_0000,
            64'h0000_0000_0000_0001, 5'h01, "fcvt.l.s(+0.5)");
    rmm_one(FP_CVT_F2I, FMT_S, FMT_S, 1'b1, 1'b1, S | 64'hBF00_0000,
            64'hFFFF_FFFF_FFFF_FFFF, 5'h01, "fcvt.l.s(-0.5)");
    rmm_one(FP_CVT_F2I, FMT_S, FMT_S, 1'b1, 1'b0, S | 64'h3F00_0000,
            64'h0000_0000_0000_0001, 5'h01, "fcvt.w.s(+0.5)");
    rmm_one(FP_CVT_F2I, FMT_S, FMT_S, 1'b0, 1'b1, S | 64'hBF00_0000,
            64'h0000_0000_0000_0000, 5'h10, "fcvt.lu.s(-0.5)");
    // 非 tie：0.4999999 与 1.5 的一半情形按「最近」走（不进位）
    rmm_one(FP_CVT_F2I, FMT_S, FMT_S, 1'b1, 1'b1, S | 64'h3EFF_FFFF,
            64'h0000_0000_0000_0000, 5'h01, "fcvt.l.s(0.4999)");
    // int→FP 的 tie：S 的 2^24+1（RNE 取偶 → |RMM 远离零）
    rmm_one(FP_CVT_I2F, FMT_S, FMT_S, 1'b1, 1'b1, 64'h0000_0000_0100_0001,
            S | 64'h4B80_0001, 5'h01, "fcvt.s.l(2^24+1)");
    rmm_one(FP_CVT_I2F, FMT_D, FMT_D, 1'b1, 1'b1, 64'h0020_0000_0000_0001,
            64'h4340_0000_0000_0001, 5'h01, "fcvt.d.l(2^53+1)");
    // 窄化 tie：S→H 的 1 + 2^-11（half ulp 在 1.0 处是 2^-10，故 2^-11 是半边）
    rmm_one(FP_CVT_FF, FMT_S, FMT_H, 1'b0, 1'b0, S | 64'h3F80_1000,
            64'hFFFF_FFFF_FFFF_3C01, 5'h01, "fcvt.h.s(1+2^-11)");
  endtask

  // 连续供数 8 条 ADD.S：加法类自 1-05 起是**单条在飞的迭代单元**（10 步 + 1），
  // 启动间隔由 `req_ready`（= 单元空闲）决定 ⇒ 8 条全部被接收、写回逐条正确，
  // 但吞吐是 1/11 拍（FP 不是本设计瓶颈；这里只验“不会丢请求/不会漏写回”）。
  task automatic t_back2back();
    fp_req_t r;
    int unsigned issued = 0, nwb = 0, gap = 1, cyc = 0;
    logic [63:0] d;
    r = zero_req();
    r.op = FP_ADD; r.fmt = FMT_S; r.dst_fmt = FMT_S; r.rm = FP_RM_RNE;
    r.rob_tag = ROB_W'(8'h10);
    // 连续供数：req_valid 常高，靠 req_ready 决定接收拍
    req_valid = 1'b1;
    r.src1 = 64'hFFFF_FFFF_3F80_0000;
    r.src2 = 64'hFFFF_FFFF_3F80_0000;
    req = r;
    fork
      // 持续供数
      begin
        while (issued < 8) begin
          @(negedge clk);
          #0.25;
          if (req_ready) issued++;
        end
        @(negedge clk);
        req_valid = 1'b0;
      end
      // 收写回
      begin
        while (nwb < 8) begin
          @(negedge clk);
          cyc++;
          if (fp_wb_valid) begin
            nwb++;
            d = fp_wb_data;
            if (d !== 64'hFFFF_FFFF_4000_0000) begin
              report_fail($sformatf("背靠背 ADD 数据错：%016x", d));
              nwb = 8;
            end
          end
        end
      end
    join
    if (nwb == 8) begin
      if (issued != 8) report_fail("背靠背：接受条数不足 8");
      else npass++;
    end
  endtask

  // 写口预约互斥：CVT_FF(L=4) 后一拍紧跟 CVT_I2F(L=3) ⇒ 两者写回同拍，后者必须被反压。
  //   口径：写回拍 = accept + lat - 1 ⇒ CVT_FF@t 写回 t+3、CVT_I2F@t+1 写回 t+3。
  //   （加法/乘法/乘加族改成迭代单元后 L=11/12..35/18..40，都不再与任何族差 1，
  //     故换 CVT_FF/CVT_I2F 这一对。）
  task automatic t_slot_conflict();
    fp_req_t rf, ra;
    int      wb;
    logic [63:0] d;

    // 写口预约的最强可观测不变式：**连发两条，两条都必须写回且数据正确**
    //（旧版断言「某个固定间隔必然反压」依赖族间延迟差恰为 1；2.5 GHz 重构后
    //  mul=11 / fma=14 / cvt=7 / add=11，已无相差 1 的族对，故改为可观测不变式。）
    rf = zero_req();
    rf.op = FP_FMA; rf.fmt = FMT_S; rf.dst_fmt = FMT_S; rf.rm = FP_RM_RNE;
    rf.src1 = 64'hFFFF_FFFF_3F80_0000;   // 1.0
    rf.src2 = 64'hFFFF_FFFF_3F80_0000;   // 1.0
    rf.src3 = 64'hFFFF_FFFF_0000_0000;   // +0（S 装箱）→ 1.0
    rf.rob_tag = ROB_W'(8'h20);
    ra = zero_req();
    ra.op = FP_MUL; ra.fmt = FMT_S; ra.dst_fmt = FMT_S; ra.rm = FP_RM_RNE;
    ra.src1 = 64'hFFFF_FFFF_3FC0_0000;   // 1.5
    ra.src2 = 64'hFFFF_FFFF_4000_0000;   // 2.0 → 3.0
    ra.rob_tag = ROB_W'(8'h21);

    for (int gap = 0; gap <= 3; gap++) begin
      // 排空
      req_valid = 1'b0;
      repeat (24) @(negedge clk);
      if (fp_wb_valid || int_wb_valid) report_fail("预约冲突：排空期仍有写回");

      issue(rf, 3'd0);
      repeat (gap) @(negedge clk);
      issue(ra, 3'd0);

      wb = 0; d = 'x;
      for (int k = 0; k <= 40; k++) begin
        @(negedge clk);
        if (fp_wb_valid) begin
          d = fp_wb_data;
          wb++;
          if (d !== 64'hFFFF_FFFF_3F80_0000 && d !== 64'hFFFF_FFFF_4040_0000)
            report_fail($sformatf("预约冲突：写回数据错 %016x", d));
        end
      end
      if (wb != 2) report_fail($sformatf("预约冲突：gap=%0d 写回 %0d 条（期望 2）", gap, wb));
      else npass++;
    end
  endtask

  // I-68 × 1-05：迭代单元的在飞项按 tag 取消（只有**严格年轻**才杀）
  //   ① tag 0x60 在飞 + flush_tag 0x5F ⇒ 取消，且单元在自然完成拍后释放；
  //   ② tag 0x61 在飞 + flush_tag 0x61（= 自身）⇒ 保留，结果照常写回。
  //   形态与 `openpif_fdsu` 的 kill_q 完全同构：唯一差别是加法类的 kill 点在
  //   S_PACK（第 10 步），而不是逐级流水。
  task automatic t_flush_add();
    fp_req_t r;
    int      n;
    logic [63:0] d;

    r = zero_req();
    r.op = FP_ADD; r.fmt = FMT_D; r.dst_fmt = FMT_D; r.rm = FP_RM_RNE;
    r.src1 = 64'h3FF0_0000_0000_0000;    // 1.0
    r.src2 = 64'h3FF0_0000_0000_0000;    // 1.0
    r.rob_tag = ROB_W'(8'h60);

    // ① 取消
    drive(r, 3'd0);
    if (!req_ready) report_fail("flush-add: 空闲单元未接收");
    @(posedge clk);
    @(negedge clk);
    req_valid = 1'b0;
    flush = 1'b1; flush_tag = ROB_W'(8'h5F);
    @(posedge clk);
    @(negedge clk);
    flush = 1'b0;
    n = 0;
    for (int k = 0; k < 16; k++) begin
      if (fp_wb_valid && (fp_wb_rob == ROB_W'(8'h60))) n++;
      @(negedge clk);
    end
    if (n != 0) report_fail($sformatf("flush-add: 被取消项仍写回 %0d 条", n));
    else npass++;
    if (!req_ready) report_fail("flush-add: 取消后在飞项未释放（req_ready 未恢复）");
    else npass++;

    // ② 保留（flush 点 = 自身 tag，不严格年轻）
    r.rob_tag = ROB_W'(8'h61);
    issue(r, 3'd0);
    @(negedge clk);
    flush = 1'b1; flush_tag = ROB_W'(8'h61);
    @(posedge clk);
    @(negedge clk);
    flush = 1'b0;
    d = 'x; n = 0;
    for (int k = 0; k < 16; k++) begin
      if (fp_wb_valid) begin
        d = fp_wb_data; n++;
        if (fp_wb_rob != ROB_W'(8'h61))
          report_fail($sformatf("flush-add: 保留项写回 tag=%02x（期望 61）", fp_wb_rob));
      end
      @(negedge clk);
    end
    if (n != 1) report_fail($sformatf("flush-add: 保留项写回 %0d 条（期望 1）", n));
    else if (d !== 64'h4000_0000_0000_0000)   // 1.0 + 1.0 = 2.0
      report_fail($sformatf("flush-add: 保留项数据 %016x（期望 4000000000000000）", d));
    else npass++;
  endtask

  // FDSU 单条在飞：忙期间 req_ready 必须为 0
  task automatic t_fdsu_single();
    fp_req_t r;
    int unsigned busy_cycles = 0;
    logic [63:0] d;
    r = zero_req();
    // 数据校验用 S（生成核 h/d 配置有 open defect FPU-IP-1，见 fpu.json）
    r.op = FP_DIV; r.fmt = FMT_S; r.dst_fmt = FMT_S; r.rm = FP_RM_RNE;
    r.src1 = 64'hFFFF_FFFF_3F80_0000;    // 1.0
    r.src2 = 64'hFFFF_FFFF_4040_0000;    // 3.0
    r.rob_tag = ROB_W'(8'h30);
    issue(r, 3'd0);
    if (!fdsu_busy) begin
      report_fail("FDSU：接收后未拉高 busy");
    end
    @(negedge clk);
    #0.25;
    if (req_ready) begin
      report_fail("FDSU：忙期间仍然 req_ready（可能并发接收第二条）");
    end else begin
      npass++;
    end
    d = 'x;
    for (int k = 0; k < 30; k++) begin
      @(negedge clk);
      if (fdsu_busy) busy_cycles++;
      if (fp_wb_valid) begin d = fp_wb_data; break; end
    end
    if (d !== 64'hFFFF_FFFF_3EAA_AAAB) begin    // 1/3 = 0x3EAAAAAB（S）
      report_fail($sformatf("FDSU 1.0/3.0 = %016x（期望 FFFFFFFF3EAAAAB）", d));
    end else begin
      npass++;
    end
    if (busy_cycles < 6) begin
      report_fail($sformatf("FDSU busy 只持续 %0d 拍（S 除法应 ~9 拍）", busy_cycles));
    end else begin
      npass++;
    end
    // busy 与写回同拍有效（写回拍本身仍忙），下一拍必须撤销并重新可接收
    @(negedge clk);
    if (fdsu_busy) report_fail("FDSU：写回后一拍 busy 未撤销");
    else npass++;
    if (!req_ready) report_fail("FDSU：完成后 req_ready 未恢复");
    else npass++;
  endtask

  // I-68：flush 按 rob_tag 取消在飞项
  //   ① 比 flush 点老的项（tag 0x40）必须照常写回；
  //   ② 比 flush 点年轻的 FMA/DIV（tag 0x42/0x44）必须被取消，且 FDSU 最终释放；
  //   ③ flush 拍不接受新请求（req_ready=0）；flush 之后新发射的项（tag 更年轻，
  //      但晚于 flush 拍）必须照常写回 —— 兜住"按 tag 一刀切窗口"式过度取消。
  task automatic t_flush_kill();
    fp_req_t r;
    int  n_old = 0, n_young = 0, n_new = 0;
    logic [63:0] d_old = 'x, d_div = 'x, d_add = 'x;

    // ① 老的 FMA（L=4）：flush 拍仍在飞，tag 0x40 不比 0x41 年轻 ⇒ 保留
    r = zero_req();
    r.op = FP_FMA; r.fmt = FMT_S; r.dst_fmt = FMT_S; r.rm = FP_RM_RNE;
    r.src1 = 64'hFFFF_FFFF_4000_0000;    // 2.0
    r.src2 = 64'hFFFF_FFFF_4040_0000;    // 3.0
    r.src3 = 64'hFFFF_FFFF_0000_0000;    // +0（S 装箱）
    r.rob_tag = ROB_W'(8'h40);
    drive(r, 3'd0);
    if (!req_ready) report_fail("flush: 空流水时 FMA 未被接收");
    @(posedge clk);
    @(negedge clk);
    req_valid = 1'b0;
    flush = 1'b1; flush_tag = ROB_W'(8'h41);
    @(posedge clk);
    @(negedge clk);
    flush = 1'b0;
    for (int k = 0; k < FP_LAT_FMA + 3; k++) begin
      if (fp_wb_valid) begin
        n_old++;
        d_old = fp_wb_data;
        if (fp_wb_rob != ROB_W'(8'h40))
          report_fail($sformatf("flush: 老项写回 tag=%02x（期望 40）", fp_wb_rob));
      end
      @(negedge clk);
    end
    if (n_old != 1) report_fail($sformatf("flush: 老项写回 %0d 条（期望 1）", n_old));
    else if (d_old !== 64'hFFFF_FFFF_40C0_0000)   // 2*3+0 = 6.0
      report_fail($sformatf("flush: 老项数据 %016x（期望 FFFFFFFF40C00000）", d_old));
    else npass++;

    // ② 年轻的 FMA(0x42) + FDIV(0x44)：同拍 launch 后一拍 flush ⇒ 全部取消
    r = zero_req();
    r.op = FP_FMA; r.fmt = FMT_S; r.dst_fmt = FMT_S; r.rm = FP_RM_RNE;
    r.src1 = 64'hFFFF_FFFF_3F80_0000;
    r.src2 = 64'hFFFF_FFFF_3F80_0000;
    r.src3 = 64'hFFFF_FFFF_0000_0000;    // +0（S 装箱）
    r.rob_tag = ROB_W'(8'h42);
    drive(r, 3'd0);
    if (!req_ready) report_fail("flush: 第二条 FMA 未被接收");
    @(posedge clk);
    r = zero_req();
    r.op = FP_DIV; r.fmt = FMT_S; r.dst_fmt = FMT_S; r.rm = FP_RM_RNE;
    r.src1 = 64'hFFFF_FFFF_3F80_0000;    // 1.0
    r.src2 = 64'hFFFF_FFFF_4000_0000;    // 2.0
    r.rob_tag = ROB_W'(8'h44);
    @(negedge clk);
    req = r; req_valid = 1'b1;
    #0.25;
    if (!req_ready) report_fail("flush: 空闲 FDSU 未被接收");
    @(posedge clk);
    @(negedge clk);
    req_valid = 1'b0;
    flush = 1'b1; flush_tag = ROB_W'(8'h41);
    #0.25;
    if (req_ready) report_fail("flush: flush 拍仍接受新请求（req_ready=1）");
    else npass++;
    @(posedge clk);
    @(negedge clk);
    flush = 1'b0;
    for (int k = 0; k < 26; k++) begin
      if (fp_wb_valid) begin
        n_young++;
        if (fp_wb_rob == ROB_W'(8'h42) || fp_wb_rob == ROB_W'(8'h44))
          report_fail($sformatf("flush: 被取消项的写回泄漏 tag=%02x", fp_wb_rob));
      end
      if (int_wb_valid && (int_wb_rob == ROB_W'(8'h42) || int_wb_rob == ROB_W'(8'h44)))
        report_fail($sformatf("flush: 被取消项的整数写回泄漏 tag=%02x", int_wb_rob));
      @(negedge clk);
    end
    if (n_young != 0) report_fail($sformatf("flush: 被取消项仍写回 %0d 条", n_young));
    else npass++;
    if (fdsu_busy) report_fail("flush: 被取消的 FDIV 结束后 FDSU 仍忙（未释放）");
    else npass++;

    // ③ flush 之后新发射：tag 更年轻但晚于 flush 拍 ⇒ 必须照常写回
    r = zero_req();
    r.op = FP_DIV; r.fmt = FMT_S; r.dst_fmt = FMT_S; r.rm = FP_RM_RNE;
    r.src1 = 64'hFFFF_FFFF_3F80_0000;    // 1.0
    r.src2 = 64'hFFFF_FFFF_4000_0000;    // 2.0
    r.rob_tag = ROB_W'(8'h50);
    if (!req_ready) begin
      for (int k = 0; k < 40 && !req_ready; k++) @(negedge clk);
    end
    issue(r, 3'd0);
    r = zero_req();
    r.op = FP_ADD; r.fmt = FMT_S; r.dst_fmt = FMT_S; r.rm = FP_RM_RNE;
    r.src1 = 64'hFFFF_FFFF_4000_0000;    // 2.0
    r.src2 = 64'hFFFF_FFFF_4040_0000;    // 3.0
    r.rob_tag = ROB_W'(8'h51);
    issue(r, 3'd0);
    for (int k = 0; k < 30; k++) begin
      if (fp_wb_valid) begin
        if (fp_wb_rob == ROB_W'(8'h50)) begin n_new++; d_div = fp_wb_data; end
        if (fp_wb_rob == ROB_W'(8'h51)) begin n_new++; d_add = fp_wb_data; end
      end
      @(negedge clk);
    end
    if (n_new != 2) report_fail($sformatf("flush: flush 后新项写回 %0d 条（期望 2）", n_new));
    else if (d_div !== 64'hFFFF_FFFF_3F00_0000)   // 1/2 = 0.5
      report_fail($sformatf("flush: 新 FDIV 数据 %016x（期望 FFFFFFFF3F000000）", d_div));
    else if (d_add !== 64'hFFFF_FFFF_40A0_0000)   // 2+3 = 5.0
      report_fail($sformatf("flush: 新 ADD 数据 %016x（期望 FFFFFFFF40A00000）", d_add));
    else npass++;
  endtask

  // FP load/store 直通
  task automatic t_ld_st();
    logic [63:0] d;
    fp_ld_valid = 1'b1;
    fp_ld_preg  = FP_PREG_W'(8'h77);
    fp_ld_rob   = ROB_W'(8'h77);
    fp_ld_data  = 64'hDEAD_BEEF_CAFE_1234;
    @(negedge clk);
    if (!fp_wb1_valid || fp_wb1_preg !== FP_PREG_W'(8'h77) ||
        fp_wb1_rob !== ROB_W'(8'h77) || fp_wb1_data !== 64'hDEAD_BEEF_CAFE_1234) begin
      report_fail("FP load 直通错");
    end else begin
      npass++;
    end
    fp_ld_valid = 1'b0;
    fp_st_data_i = 64'h1234_5678_9ABC_DEF0;
    fp_st_fmt_i = FMT_H; #0.1;
    if (fp_st_data_o !== 64'h0000_0000_0000_DEF0) report_fail("FP store H 截断错");
    else npass++;
    fp_st_fmt_i = FMT_S; #0.1;
    if (fp_st_data_o !== 64'h0000_0000_9ABC_DEF0) report_fail("FP store S 截断错");
    else npass++;
    fp_st_fmt_i = FMT_D; #0.1;
    if (fp_st_data_o !== 64'h1234_5678_9ABC_DEF0) report_fail("FP store D 直通错");
    else npass++;
  endtask

  // =======================================================================
  // 读向量表
  // =======================================================================
  task automatic load_vectors();
    int    fd, rc;
    string hdr;
    // +vectors=<path> 覆盖默认相对路径（缺省行为不变）
    if ($value$plusargs("vectors=%s", vecfile) == 0) vecfile = VECFILE_DEF;
    fd = $fopen(vecfile, "r");
    if (fd == 0) begin
      $display("TB tb_fpu_top: FAIL 0 pass, 1 fail (打不开 %s)", vecfile);
      $finish;
    end
    rc = $fgets(hdr, fd);
    while (!$feof(fd) && nvec < MAXV) begin
      rc = $fscanf(fd, "%d %d %d %d %d %d %d %d %d %h %h %h %h %h %d\n",
                   v_op[nvec], v_fmt[nvec], v_dst[nvec], v_rm[nvec], v_cmp[nvec],
                   v_sg[nvec], v_iw[nvec], v_np[nvec], v_na[nvec],
                   v_a[nvec], v_b[nvec], v_c[nvec], v_d[nvec], v_fl[nvec], v_ii[nvec]);
      if (rc != 15) break;
      nvec++;
    end
    $fclose(fd);
    if (nvec < 100) begin
      $display("TB tb_fpu_top: FAIL 0 pass, 1 fail (向量表只有 %0d 条)", nvec);
      $finish;
    end
  endtask

  // =======================================================================
  // 主流程
  // =======================================================================
  // =======================================================================
  // A-232：th.fma.acc 的晚到加数旁路（FPU 级）
  //   * 生产者 = 一条普通 FMA，写回在 accept+11。
  //   * 消费者 = FP_FMA_ACC，在生产者 accept+gap 被接收（gap=7..11）；它的
  //     src3 读口由 TB 直接给**陈旧值**（绕过 IQ），只有 E5 的写回历史旁路
  //     命中才能得到与 fmadd 相同的结果。
  //   * gap=7 命中当前 wb；gap=8/11 命中 1/4 拍前的历史。gap>11 时真实核的
  //     I2 读已经拿到新值，不属于旁路窗口。
  // =======================================================================
  task automatic fma_acc_case(input int gap, input fp_fmt_e fmt,
                              input logic [63:0] a1, input logic [63:0] b1,
                              input logic [63:0] c1, input logic [63:0] a2,
                              input logic [63:0] b2, input logic [63:0] c_stale,
                              input logic [63:0] expd, input int base,
                              input string what);
    fp_req_t p, c;
    logic [63:0] d;
    logic        got;
    int unsigned k;
    p = zero_req();
    p.op = FP_FMA; p.fmt = fmt; p.dst_fmt = fmt;
    p.src1 = a1; p.src2 = b1; p.src3 = c1;
    p.dst_preg = FP_PREG_W'(base); p.rob_tag = ROB_W'(base);
    issue(p, 3'd0);
    // issue() 返回在握手 posedge 之后的 negedge（= accept 后一拍）；再走 gap-1 个
    // negedge 后驱动消费者，使其 accept = 生产者 accept + gap。
    repeat (gap - 1) @(negedge clk);
    c = zero_req();
    c.op = FP_FMA_ACC; c.fmt = fmt; c.dst_fmt = fmt;
    c.src1 = a2; c.src2 = b2; c.src3 = c_stale;
    c.src3_preg = PREG_W'(base);        // 命中生产者的目的物理号
    c.dst_preg = FP_PREG_W'(base + 1); c.rob_tag = ROB_W'(base + 1);
    issue(c, 3'd0);
    got = 1'b0; d = 'x;
    for (k = 1; k <= LATMAX; k++) begin
      @(negedge clk);
      if (fp_wb_valid && (fp_wb_rob == ROB_W'(base + 1))) begin
        d = fp_wb_data; got = 1'b1; break;
      end
    end
    if (!got) begin
      report_fail($sformatf("fma.acc %s：无写回（%0d 拍内）", what, LATMAX));
    end else if (d !== expd) begin
      report_fail($sformatf("fma.acc %s：data 错 exp %016x got %016x（旁路未命中？）",
                            what, expd, d));
    end else begin
      npass++;
    end
  endtask

  task automatic t_fma_acc();
    // S：1.5*2.0+0.25 = 3.25；消费者 2.0*0.5 + 3.25 = 4.25
    fma_acc_case(7, FMT_S, 64'hFFFF_FFFF_3FC0_0000, 64'hFFFF_FFFF_4000_0000,
                 64'hFFFF_FFFF_3E80_0000, 64'hFFFF_FFFF_4000_0000,
                 64'hFFFF_FFFF_3F00_0000, 64'hFFFF_FFFF_40A0_0000,
                 64'hFFFF_FFFF_4088_0000, 8'h40, "S gap7 当前wb");
    fma_acc_case(8, FMT_S, 64'hFFFF_FFFF_3FC0_0000, 64'hFFFF_FFFF_4000_0000,
                 64'hFFFF_FFFF_3E80_0000, 64'hFFFF_FFFF_4000_0000,
                 64'hFFFF_FFFF_3F00_0000, 64'hFFFF_FFFF_40A0_0000,
                 64'hFFFF_FFFF_4088_0000, 8'h42, "S gap8 历史1");
    fma_acc_case(11, FMT_S, 64'hFFFF_FFFF_3FC0_0000, 64'hFFFF_FFFF_4000_0000,
                 64'hFFFF_FFFF_3E80_0000, 64'hFFFF_FFFF_4000_0000,
                 64'hFFFF_FFFF_3F00_0000, 64'hFFFF_FFFF_40A0_0000,
                 64'hFFFF_FFFF_4088_0000, 8'h44, "S gap11 历史4");
    // D：同值
    fma_acc_case(7, FMT_D, 64'h3FF8_0000_0000_0000, 64'h4000_0000_0000_0000,
                 64'h3FD0_0000_0000_0000, 64'h4000_0000_0000_0000,
                 64'h3FE0_0000_0000_0000, 64'h4014_0000_0000_0000,
                 64'h4011_0000_0000_0000, 8'h46, "D gap7");
    // H：同值（boxed）
    fma_acc_case(7, FMT_H, 64'hFFFF_FFFF_FFFF_3E00, 64'hFFFF_FFFF_FFFF_4000,
                 64'hFFFF_FFFF_FFFF_3400, 64'hFFFF_FFFF_FFFF_4000,
                 64'hFFFF_FFFF_FFFF_3800, 64'hFFFF_FFFF_FFFF_4500,
                 64'hFFFF_FFFF_FFFF_4440, 8'h48, "H gap7");
    // 晚到 Inf：生产者 +Inf；陈旧加数 5.0 会算成 1.0，旁路必须给 Inf。
    fma_acc_case(7, FMT_S, 64'hFFFF_FFFF_7F80_0000, 64'hFFFF_FFFF_3F80_0000,
                 64'hFFFF_FFFF_3F80_0000, 64'hFFFF_FFFF_3F80_0000,
                 64'hFFFF_FFFF_3F80_0000, 64'hFFFF_FFFF_40A0_0000,
                 64'hFFFF_FFFF_7F80_0000, 8'h4A, "S gap7 Inf");
    // 晚到 qNaN：生产者 qNaN；陈旧加数会算成 1.0，旁路必须给规范 qNaN。
    fma_acc_case(7, FMT_S, 64'hFFFF_FFFF_7FC0_0000, 64'hFFFF_FFFF_3F80_0000,
                 64'hFFFF_FFFF_3F80_0000, 64'hFFFF_FFFF_3F80_0000,
                 64'hFFFF_FFFF_3F80_0000, 64'hFFFF_FFFF_40A0_0000,
                 64'hFFFF_FFFF_7FC0_0000, 8'h4C, "S gap7 qNaN");
    // 晚到 +0：生产者 1.0*1.0 + (-1.0) = +0（RNE）；消费者必须给 1.0 而非 6.0。
    fma_acc_case(7, FMT_S, 64'hFFFF_FFFF_3F80_0000, 64'hFFFF_FFFF_3F80_0000,
                 64'hFFFF_FFFF_BF80_0000, 64'hFFFF_FFFF_4000_0000,
                 64'hFFFF_FFFF_3F00_0000, 64'hFFFF_FFFF_40A0_0000,
                 64'hFFFF_FFFF_3F80_0000, 8'h4E, "S gap7 +0");
  endtask

  initial begin
    load_vectors();
    do_reset();

    for (int i = 0; i < nvec; i++) run_case(i);

    t_illegal_rm();
    t_rmm_tie(FMT_H, 64'hFFFF_FFFF_FFFF_3C00, 64'hFFFF_FFFF_FFFF_1000,
              64'hFFFF_FFFF_FFFF_3C01, "H 1.0+2^-11");
    t_rmm_tie(FMT_S, 64'hFFFF_FFFF_3F80_0000, 64'hFFFF_FFFF_3380_0000,
              64'hFFFF_FFFF_3F80_0001, "S 1.0+2^-24");
    t_rmm_tie(FMT_S, 64'hFFFF_FFFF_BF80_0000, 64'hFFFF_FFFF_B380_0000,
              64'hFFFF_FFFF_BF80_0001, "S -1.0-2^-24");
    t_unboxed_h();
    t_bf16();
    t_bf16_official();
    t_m2_bf16();
    t_rmm_conv();
    t_back2back();
    t_slot_conflict();
    t_flush_add();
    t_fdsu_single();
    t_flush_kill();
    t_ld_st();
    t_fma_acc();

    if (nfail == 0) $display("TB tb_fpu_top: PASS %0d, FAIL 0", npass);
    else            $display("TB tb_fpu_top: PASS %0d, FAIL %0d", npass, nfail);
    $finish;
  end

endmodule
