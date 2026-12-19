// tb_csr.sv — openpif_csr 单元 TB
//
// 覆盖
//   - 复位值（mstatus/misa/mtvec/mxstatus）、misa 只读常量与写无效；
//   - M/S/U 三模式读写权限：M-only 从 S/U 非法、S CSR 从 U 非法；
//   - WARL：mstatus.MPP 10->11、FS/SD、mtvec.MODE 2/3->0、mepc/sepc bit0=0、
//     satp.MODE 非法值整笔写无效果（保留 MODE/ASID/PPN）、medeleg/mideleg 保留位、mxstatus ZKTE 只读 1 与
//     COPINSTEE/CUSTISAEE 互斥、mhint 掩码、mcounteren/scounteren 掩码；
//   - fcsr 家族（I-143/I-149）：fflags/frm/fcsr 三笔同源（写任一者另两者读回同步）、
//     frm **不 WARL 收敛**（保留编码 5/6/7 原样读回；其违法性由 rm=DYN 的指令在
//     FPU 侧判）、fcsr 写逐字段（fflags 不受 frm 取值影响）、U/S/M 均可访问、
//     FPU 标记累积口（i_fp_flags_we/i_fp_flags 按位或不丢位）、
//     fxcr 的 RM/fflags 映射视图与 FE 派生位（写穿）；
//   - sie/sip 由 mideleg 掩码、mip 软件可写位（SSIP/STIP/SEIP）；
//   - TVM 限制 S 访问 satp；实现集外地址（0x7FF）非法、`i_ext_hit` 认领放行；
//   - 计数器：mcycle/minstret 抑制与写优先、mcountinhibit、hpm 事件计数与溢出/OF；
//   - trap/xret 事件更新 mepc/mcause/mtval 与 mstatus（MPIE/MIE/MPP、SPIE/SIE/SPP）；
//     **trap entry 不改 MPRV（进 M / 进 S 都保留）**，xRET 仅在目标特权 != M 时清 0
//     （I-226；Priv 1.10 §3.1.6.1 trap entry 只写 xPIE/xIE/xPP，Priv 1.12 明写
//     "If y≠M, xRET also sets MPRV=0"）；`+negative` 负向自检见 run.sh --negative；
//   - 中断仲裁：8 源 × M/S/U × {MIE,SIE} × {未委托, 已委托} 全矩阵（B-17），
//     并校验 M 目标项优先于 S 目标项、组内固定优先级；
//   - menvcfg.ADUE(61) 可写/可读/复位 0 且经 `o_menvcfg[61]` 导出给 PTW（M-08），
//     senvcfg 无 ADUE/PBMTE/STCE；
//   - 调试模式 CSR（phase 2 并入的 `u_dbg_csr`，dcsr/dpc/dscratch0-1 = 0x7B0–0x7B3）：
//     复位值（dcsr=0x4000_0000）、4 笔认领 + 0x7B4 未实现、非调试模式 M/S/U 读写
//     全 ILL_PRIV 且状态不变、dcsr 可写掩码与 prv WARL(2->3)/cause[8:6] 可写、
//     csrrs/csrrc 合并与 csrrw-rd=x0 读抑制、dpc bit0=0/bit1 可写、dscratch 全宽、
//     进入调试写 cause/prv/dpc（异步 halt 编码 8→dcsr 3、同拍提交写被丢弃、
//     不写 mepc/mcause）、状态导出（o_ebreak_en/o_dbg_*/o_dbg_mem_prv）、
//     Debug Mode 屏蔽中断响应（挂起位仍可见）。
//
// 判据：TB csr: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_csr;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;

  int checks = 0;
  int errors = 0;
  logic [63:0] base_cnt = 64'd0;   // 计数增量基线（INH 门控测试用）
  // 负向自检开关（`+negative`）：把 I-226 的「进 M 的 trap 保留 MPRV」期望翻成
  // 「清 0」。若 RTL 真按旧口径在 trap 时清零，正向跑就会变红；反过来 `+negative`
  // 跑必须红，证明这条判据不是恒真。用法见 run.sh --negative。
  bit negative_mode = 1'b0;

  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", nm);
    end
  endtask

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  // DUT 输入
  logic        i_commit_valid = 1'b0;
  logic [11:0] i_commit_addr = 12'd0;
  csr_op_e     i_commit_op = CSR_NOP;
  logic [63:0] i_commit_wdata = 64'd0;
  logic        i_commit_rd_is_x0 = 1'b0;
  logic [1:0]  i_prv = PRV_M;
  logic        i_ext_hit = 1'b0;
  logic [63:0] i_ext_rdata = 64'd0;
  logic        i_ext_illegal = 1'b0;
  logic        i_trap_valid = 1'b0;
  logic        i_trap_intr = 1'b0;
  logic        i_trap_to_s = 1'b0;
  logic [4:0]  i_trap_cause = 5'd0;
  logic [63:0] i_trap_tval = 64'd0;
  logic [VA_W-1:0] i_trap_pc = '0;
  logic        i_xret_valid = 1'b0;
  logic        i_xret_sret = 1'b0;
  logic [16:0] i_irq_src = '0;
  logic [63:0] i_mtime = 64'h1234_5678_9ABC_DEF0;
  logic [63:0] i_evt_pulse = 64'd0;
  logic        i_retire_valid = 1'b0;
  logic [2:0]  i_retire_num = 3'd0;
  logic [VA_W-1:0] i_retire_pc = '0;
  logic        i_pmu_stop = 1'b0;
  logic        i_fp_dirty = 1'b0;
  logic        i_fp_flags_we = 1'b0;
  logic [4:0]  i_fp_flags = '0;
  // 调试模式（phase 2 并入 openpif_dbg_csr）
  logic        i_dbg_mode = 1'b0;
  logic        i_dbg_entry = 1'b0;
  logic [3:0]  i_dbg_entry_cause = 4'd0;
  logic [VA_W-1:0] i_dbg_entry_pc = '0;
  logic [1:0]  i_dbg_entry_prv = PRV_M;
  logic [63:0] i_dbg_mstatus = 64'd0;

  // DUT 输出
  logic [63:0] o_rdata;
  logic        o_csr_hit, o_illegal;
  csr_ill_e    o_ill_kind;
  csr_state_t  o_state;
  logic [63:0] o_mstatus, o_misa, o_mtvec, o_mepc, o_mcause, o_mtval;
  logic [63:0] o_medeleg, o_mideleg, o_mie, o_mip;
  logic [63:0] o_mcounteren, o_scounteren, o_satp, o_mxstatus, o_mhint;
  logic [63:0] o_menvcfg;
  logic [63:0] o_stvec, o_sepc, o_scause, o_stval;
  logic [63:0] o_mcycle, o_minstret, o_mcountinhibit;
  logic [4:0]  o_fflags;
  logic [2:0]  o_frm;
  logic [63:0] o_mcor_pulse;
  logic        o_irq_valid, o_irq_to_s, o_irq_pending, o_lcofi;
  logic [4:0]  o_irq_code;
  logic [63:0] o_dcsr, o_dpc, o_dscratch0, o_dscratch1;
  logic        o_ebreak_en, o_dbg_step, o_dbg_stepie, o_dbg_stopcount;
  logic        o_dbg_mprven;
  logic [1:0]  o_dbg_prv, o_dbg_mem_prv;

  // ---- mcontrol 触发器引擎（SYS-01；openpif_trigger 镜像）----------------
  logic             i_trig_valid = 1'b0;
  logic [VA_W-1:0] i_trig_pc = '0;
  logic             i_trig_mmode = 1'b0;
  logic             trig_dbg, trig_bp, trig_hit;
  logic [3:0]      trig_hit_idx;
  // tdata 写捕获（与 core_top 同形：watch i_commit_* 提交口）
  logic             tb_tdata1_wr, tb_tdata2_wr;
  logic [3:0]      tb_tsel;
  logic [63:0]     tb_tdata1, tb_tdata2;

  always_comb begin
    tb_tdata1_wr = 1'b0;
    tb_tdata2_wr = 1'b0;
    tb_tsel      = 4'd0;
    tb_tdata1    = 64'd0;
    tb_tdata2    = 64'd0;
    if (i_commit_valid && (i_commit_op != CSR_NOP)) begin
      unique case (i_commit_addr)
        CSR_TSELECT:  tb_tsel = 4'(i_commit_wdata[4:0] & 5'h1F);
        CSR_TDATA1: begin
          if (dut.tselect_q[4:0] < 5'd4) begin
            tb_tdata1_wr = 1'b1;
            tb_tsel      = 4'(dut.tselect_q[4:0]);
            tb_tdata1    = i_commit_wdata;
          end
        end
        CSR_TDATA2: begin
          if (dut.tselect_q[4:0] < 5'd4) begin
            tb_tdata2_wr = 1'b1;
            tb_tsel      = 4'(dut.tselect_q[4:0]);
            tb_tdata2    = i_commit_wdata;
          end
        end
        default: ;
      endcase
    end
  end

  openpif_trigger u_trigger (
      .clk           (clk),
      .rst_n         (rst_n),
      .i_valid       (i_trig_valid),
      .i_pc          (i_trig_pc),
      .i_is_load     (1'b0),
      .i_is_store    (1'b0),
      .i_dbg_mode    (i_dbg_mode),
      .i_mmode       (i_trig_mmode),
      .i_tdata1_wr   (tb_tdata1_wr),
      .i_tdata2_wr   (tb_tdata2_wr),
      .i_tsel        (tb_tsel),
      .i_tdata1      (tb_tdata1),
      .i_tdata2      (tb_tdata2),
      .o_trigger_dbg (trig_dbg),
      .o_trigger_bp  (trig_bp),
      .o_hit         (trig_hit),
      .o_hit_idx     (trig_hit_idx)
  );

  openpif_csr dut (
      .clk(clk), .rst_n(rst_n),
      .i_commit_valid(i_commit_valid), .i_commit_addr(i_commit_addr),
      .i_commit_op(i_commit_op), .i_commit_wdata(i_commit_wdata),
      .i_commit_rd_is_x0(i_commit_rd_is_x0), .i_prv(i_prv),
      .i_dbg_mode(i_dbg_mode), .i_dbg_entry(i_dbg_entry),
      .i_dbg_entry_cause(i_dbg_entry_cause), .i_dbg_entry_pc(i_dbg_entry_pc),
      .i_dbg_entry_prv(i_dbg_entry_prv), .i_mstatus(i_dbg_mstatus),
      .i_ext_hit(i_ext_hit), .i_ext_rdata(i_ext_rdata), .i_ext_illegal(i_ext_illegal),
      .i_trap_valid(i_trap_valid), .i_trap_intr(i_trap_intr),
      .i_trap_to_s(i_trap_to_s), .i_trap_cause(i_trap_cause),
      .i_trap_tval(i_trap_tval), .i_trap_pc(i_trap_pc),
      .i_xret_valid(i_xret_valid), .i_xret_sret(i_xret_sret),
      .i_irq_src(i_irq_src), .i_mtime(i_mtime), .i_evt_pulse(i_evt_pulse),
      .i_retire_valid(i_retire_valid),
      .i_retire_num(i_retire_num), .i_pmu_stop(i_pmu_stop), .i_fp_dirty(i_fp_dirty),
      .i_retire_pc(i_retire_pc),
      .i_vec_dirty(1'b0),   // S1：tb_csr 不注入向量脏脉冲（VS 恒 Off 视图）
      .i_fp_flags_we(i_fp_flags_we), .i_fp_flags(i_fp_flags),
      .o_rdata(o_rdata), .o_csr_hit(o_csr_hit), .o_illegal(o_illegal),
      .o_ill_kind(o_ill_kind), .o_state(o_state),
      .o_dcsr(o_dcsr), .o_dpc(o_dpc),
      .o_dscratch0(o_dscratch0), .o_dscratch1(o_dscratch1),
      .o_ebreak_en(o_ebreak_en), .o_dbg_prv(o_dbg_prv),
      .o_dbg_step(o_dbg_step), .o_dbg_stepie(o_dbg_stepie),
      .o_dbg_stopcount(o_dbg_stopcount), .o_dbg_mprven(o_dbg_mprven),
      .o_dbg_mem_prv(o_dbg_mem_prv),
      .o_mstatus(o_mstatus), .o_misa(o_misa), .o_mtvec(o_mtvec),
      .o_mepc(o_mepc), .o_mcause(o_mcause), .o_mtval(o_mtval),
      .o_medeleg(o_medeleg), .o_mideleg(o_mideleg), .o_mie(o_mie), .o_mip(o_mip),
      .o_mcounteren(o_mcounteren), .o_scounteren(o_scounteren), .o_satp(o_satp),
      .o_menvcfg(o_menvcfg),
      .o_mxstatus(o_mxstatus), .o_mhint(o_mhint), .o_stvec(o_stvec),
      .o_sepc(o_sepc), .o_scause(o_scause), .o_stval(o_stval),
      .o_mcycle(o_mcycle), .o_minstret(o_minstret), .o_mcountinhibit(o_mcountinhibit),
      .o_fflags(o_fflags), .o_frm(o_frm),
      .o_mcor_pulse(o_mcor_pulse),
      .o_irq_valid(o_irq_valid), .o_irq_code(o_irq_code), .o_irq_to_s(o_irq_to_s),
      .o_irq_pending(o_irq_pending), .o_lcofi(o_lcofi)
  );

  // 触发器引擎捕获口已接线（见上方 always_comb + u_trigger 实例化）

  logic [63:0] last_rdata;
  logic        last_ill;
  csr_ill_e    last_kind;
  logic        last_hit;

  // 单次 CSR 访问：负沿给激励，正沿提交，采样组合读值
  // `x0` = 该指令的 rd 是否为 x0（csrrw/csrrwi 的 x0 形态只抑制读回，不抑制写）
  // `dmode` = 本拍是否处于 Debug Mode（dcsr/dpc/dscratch0-1 只在调试模式可访问）
  task automatic access(input logic [11:0] a, input csr_op_e op,
                        input logic [63:0] d, input logic [1:0] prv,
                        input logic x0 = 1'b0, input logic dmode = 1'b0);
    @(negedge clk);
    i_commit_valid = 1'b1;
    i_commit_addr  = a;
    i_commit_op    = op;
    i_commit_wdata = d;
    i_prv          = prv;
    i_commit_rd_is_x0 = x0;
    i_dbg_mode     = dmode;
    #1;
    last_rdata = o_rdata;
    last_ill   = o_illegal;
    last_kind  = o_ill_kind;
    last_hit   = o_csr_hit;
    @(posedge clk);
    #1;
    @(negedge clk);
    i_commit_valid = 1'b0;
    i_commit_op    = CSR_NOP;
    i_commit_rd_is_x0 = 1'b0;
    i_dbg_mode     = 1'b0;
    @(posedge clk);
    #1;
  endtask

  task automatic wr(input logic [11:0] a, input logic [63:0] d, input logic [1:0] prv);
    access(a, CSR_RW, d, prv);
  endtask

  task automatic rd(input logic [11:0] a, input logic [1:0] prv);
    access(a, CSR_NOP, 64'd0, prv);
  endtask

  task automatic check_rd(input logic [11:0] a, input logic [1:0] prv,
                          input logic [63:0] exp, input string nm);
    rd(a, prv);
    chk(last_rdata == exp, nm);
  endtask

  task automatic check_ill(input logic [11:0] a, input logic [1:0] prv,
                           input csr_op_e op, input logic [63:0] d,
                           input bit exp_ill, input string nm);
    access(a, op, d, prv);
    chk(last_ill == exp_ill, nm);
  endtask

  // ---- 调试模式 CSR（dcsr/dpc/dscratch0-1，0x7B0–0x7B3）辅助 --------------
  task automatic dbg_access(input logic [11:0] a, input csr_op_e op,
                            input logic [63:0] d, input logic [1:0] prv,
                            input logic x0 = 1'b0);
    access(a, op, d, prv, x0, 1'b1);
  endtask

  task automatic dbg_wr(input logic [11:0] a, input logic [63:0] d);
    dbg_access(a, CSR_RW, d, PRV_M);
  endtask

  task automatic dbg_check_rd(input logic [11:0] a, input logic [63:0] exp,
                              input string nm);
    dbg_access(a, CSR_NOP, 64'd0, PRV_M);
    chk(last_rdata == exp, nm);
    chk(!last_ill, {nm, ": legal"});
  endtask

  // 进入调试：1 拍 i_dbg_entry（此时**不**拉 i_trap_valid，见 mas_debug.md §7.5 A.5）
  task automatic dbg_enter(input logic [3:0] cause, input logic [VA_W-1:0] pc,
                           input logic [1:0] prv);
    @(negedge clk);
    i_dbg_entry       = 1'b1;
    i_dbg_entry_cause = cause;
    i_dbg_entry_pc    = pc;
    i_dbg_entry_prv   = prv;
    @(posedge clk);
    #1;
    @(negedge clk);
    i_dbg_entry       = 1'b0;
    i_dbg_entry_cause = 4'd0;
    @(posedge clk);
    #1;
  endtask

  // mcor 操作位脉冲：写 d 后**下一拍** o_mcor_pulse == d（单拍）；操作位是
  // 自清寄存器（@spec-ref iss_matrix_csr.md:81），读回恒 0。
  task automatic mcor_write_pulse(input logic [63:0] d, input logic [63:0] exp,
                                  input string nm);
    @(negedge clk);
    i_commit_valid = 1'b1;
    i_commit_addr  = CSR_MCOR;
    i_commit_op    = CSR_RW;
    i_commit_wdata = d;
    i_prv          = PRV_M;
    @(posedge clk); #1;
    chk(o_mcor_pulse == exp, {nm, ": pulse value"});
    // 同拍组合读回：自清（无存储面）
    i_commit_addr = CSR_MCOR;
    i_commit_op   = CSR_NOP;
    #1;
    chk(o_rdata == 64'd0, {nm, ": self-clear readback 0"});
    @(negedge clk);
    i_commit_valid = 1'b0;
    i_commit_op    = CSR_NOP;
    @(posedge clk); #1;
    chk(o_mcor_pulse == 64'd0, {nm, ": pulse single-cycle"});
  endtask

  // ---- 中断仲裁参考模型（ISA priv §3.1.9，独立于 RTL 实现）---------------
  // 返回 0=不响应 1=进 M 2=进 S
  function automatic int irq_expect(input logic [1:0] prv, input bit mie_en,
                                    input bit sie_en, input bit deleg);
    bit can_m, can_s;
    can_m = (prv != PRV_M) || mie_en;          // 目标 M：S/U 态不看 MIE
    can_s = (prv == PRV_U) || ((prv == PRV_S) && sie_en);  // 目标 S：U 态不看 SIE
    if (!deleg) return can_m ? 1 : 0;
    return (can_s && (prv != PRV_M)) ? 2 : 0;  // M 态不取已委托中断
  endfunction

  function automatic int irq_code_of(input int i);
    unique case (i)
      0: return IRQ_MCIP;
      1: return IRQ_MEI;
      2: return IRQ_MSI;
      3: return IRQ_MTI;
      4: return IRQ_SEI;
      5: return IRQ_SSI;
      6: return IRQ_STI;
      default: return IRQ_LCOFI;
    endcase
  endfunction

  function automatic bit irq_delegatable(input int code);
    return (code != IRQ_MEI) && (code != IRQ_MSI) && (code != IRQ_MTI);
  endfunction

  // 单源探针：写 MIE/SIE 使能 → 施加源 → 比对参考模型
  task automatic irq_probe(input logic [1:0] prv, input bit mie_en, input bit sie_en,
                           input int code, input bit deleg);
    logic [63:0] ms;
    int exp_r;
    string nm;
    ms = 64'd0;
    if (mie_en) ms[MS_MIE] = 1'b1;
    if (sie_en) ms[MS_SIE] = 1'b1;
    wr(CSR_MSTATUS, ms, PRV_M);
    i_prv = prv;
    @(negedge clk);
    i_irq_src = 17'd1 << code;
    #1;
    exp_r = irq_expect(prv, mie_en, sie_en, deleg);
    nm = $sformatf("irq code=%0d prv=%0d MIE=%0d SIE=%0d deleg=%0d",
                   code, prv, mie_en, sie_en, deleg);
    chk(o_irq_valid == (exp_r != 0), {nm, " valid"});
    chk(o_irq_to_s == (exp_r == 2), {nm, " to_s"});
    if (exp_r != 0) chk(o_irq_code == 5'(code), {nm, " code"});
    i_irq_src = '0;
    @(posedge clk); #1;
  endtask

  initial begin
    if ($test$plusargs("negative")) negative_mode = 1'b1;
    repeat (4) @(posedge clk);
    #1 rst_n = 1'b1;
    repeat (2) @(posedge clk);

    // ---------------- 复位值 / misa / 基本信息 ------------------------
    check_rd(CSR_MSTATUS, PRV_M, 64'h0000_000A_0000_1900, "mstatus reset");
    check_rd(CSR_MISA, PRV_M, MISA, "misa == params MISA");
    chk(MISA[12:8] == 5'b1_0001, "misa has I/M bits");
    chk(MISA[5] && MISA[3] && MISA[2] && MISA[0], "misa has F/D/C/A");
    chk(MISA[18] && MISA[20], "misa has S and U");
    // misa.V 与 ENABLE_RVV 绑死（P2 数据通路落地前 ENABLE_RVV=0 ⇒ misa.V=0，
    // 避免「声明 V 但多数 V 指令 trap」；见 rvv.md §3 D-RVV-03）。
    chk(!MISA[7] && (MISA[21] === ENABLE_RVV) && !MISA[23], "misa V 跟随 ENABLE_RVV，H/X off");
    check_rd(CSR_MTVEC, PRV_M, 64'd0, "mtvec reset");
    check_rd(CSR_MXSTATUS, PRV_M, 64'hC080_8000, "mxstatus reset (PM=11|ZKTE|MM)");
    check_rd(CSR_SATP, PRV_M, 64'd0, "satp reset");
    check_rd(CSR_MVENDORID, PRV_M, 64'h5B7, "mvendorid");
    check_rd(CSR_MHARTID, PRV_M, 64'd0, "mhartid");

    // ---------------- misa 写无效、不报异常 ---------------------------
    wr(CSR_MISA, 64'd0, PRV_M);
    chk(!last_ill, "misa write no illegal");
    check_rd(CSR_MISA, PRV_M, MISA, "misa unchanged after write");

    // ---------------- mtvec / mepc / satp WARL -------------------------
    wr(CSR_MTVEC, 64'h0000_0000_0000_0102, PRV_M);   // mode=2 -> 0
    check_rd(CSR_MTVEC, PRV_M, 64'h0000_0000_0000_0100, "mtvec MODE 2 -> 0");
    wr(CSR_MTVEC, 64'h0000_0000_0000_1001, PRV_M);   // mode=1
    check_rd(CSR_MTVEC, PRV_M, 64'h0000_0000_0000_1001, "mtvec MODE 1 kept");
    wr(CSR_MEPC, 64'h1234_5678_9ABC_DEF9, PRV_M);
    check_rd(CSR_MEPC, PRV_M, 64'h1234_5678_9ABC_DEF8, "mepc bit0 cleared");
    wr(CSR_SEPC, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    check_rd(CSR_SEPC, PRV_M, 64'hFFFF_FFFF_FFFF_FFFE, "sepc bit0 cleared");
    wr(CSR_SATP, {SATP_MODE_SV, 16'h00A5, 44'h00_0000_0002}, PRV_M);
    check_rd(CSR_SATP, PRV_M, {SATP_MODE_SV, 16'h00A5, 44'h00_0000_0002},
             "satp MODE=SV round-trip");
    // N-07：不支持的 MODE 整笔写无效果（priv §4.1.11），不得清零丢失 ASID/PPN
    wr(CSR_SATP, {4'd5, 16'h1234, 44'hFFF_FFFF_FFFF}, PRV_M);
    check_rd(CSR_SATP, PRV_M, {SATP_MODE_SV, 16'h00A5, 44'h00_0000_0002},
             "satp unsupported MODE=5 write ignored (all fields kept)");
    wr(CSR_SATP, {4'd10, 16'h0BAD, 44'hA_5A5A_5A5A}, PRV_M);
    check_rd(CSR_SATP, PRV_M, {SATP_MODE_SV, 16'h00A5, 44'h00_0000_0002},
             "satp reserved MODE=10 write ignored (all fields kept)");
    wr(CSR_SATP, {4'd15, 16'hFFFF, 44'h0}, PRV_M);
    check_rd(CSR_SATP, PRV_M, {SATP_MODE_SV, 16'h00A5, 44'h00_0000_0002},
             "satp unsupported MODE=15 write ignored");
    // MODE=Bare 合法：ASID/PPN 仍按写入存储并原样读回
    wr(CSR_SATP, {4'd0, 16'hFFFF, 44'hFFF_FFFF_FFFF}, PRV_M);
    check_rd(CSR_SATP, PRV_M, {4'd0, 16'hFFFF, 44'hFFF_FFFF_FFFF},
             "satp Bare round-trip keeps ASID/PPN");
    wr(CSR_SATP, 64'd0, PRV_M);
    check_rd(CSR_SATP, PRV_M, 64'd0, "satp cleared");

    // ---------------- 委托寄存器保留位 --------------------------------
    // 可写 = 异常 0..9/12/13/15 → 0xB3F7；bit10/14 保留、bit11 M ecall、
    // bit3 断点（system.md §5 固定不可委托）、bit16 越界，均只读 0。
    wr(CSR_MEDELEG, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    check_rd(CSR_MEDELEG, PRV_M, 64'h0000_0000_0000_B3F7,
             "medeleg all-ones -> legal bits only");
    // 合法位写 1、只读位写 1：只读位不存储，合法位保持
    wr(CSR_MEDELEG, 64'hFFFF_FFFF_FFFF_B3F7, PRV_M);
    check_rd(CSR_MEDELEG, PRV_M, 64'h0000_0000_0000_B3F7,
             "medeleg RO bits write ignored, legal bits kept");
    // 只写只读位 → 读 0（bit3/10/11/14/16 均不可存储）
    wr(CSR_MEDELEG, 64'h0000_0000_0001_4C08, PRV_M);
    check_rd(CSR_MEDELEG, PRV_M, 64'd0,
             "medeleg reserved bits never stored");
    wr(CSR_MEDELEG, 64'd0, PRV_M);
    check_rd(CSR_MEDELEG, PRV_M, 64'd0, "medeleg cleared");
    wr(CSR_MIDELEG, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    check_rd(CSR_MIDELEG, PRV_M, 64'h0000_0000_0001_2222, "mideleg mask 1/5/9/13/16");
    wr(CSR_MIE, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    check_rd(CSR_MIE, PRV_M, 64'h0000_0000_0001_2AAA, "mie mask");
    check_rd(CSR_SIE, PRV_S, 64'h0000_0000_0001_2222, "sie = mie & mideleg");

    // ---------------- mie 的 WARL（I-158）-----------------------------
    // 合法位 = 本核实现了中断源的位 1/3/5/7/9/11/13/16（R3S1 §19.1.2.5 图 19.3）；
    // 其余位只读 0。厂商判据：ISA_IMAC 的 `MIE_CSRRWL` 写全 1 后 `& 0xFFF` 期望 0xAAA、
    // `MIE_CSRRWI` 写 zimm=31 后读回期望 0xA（0/2/4 被挡掉）。
    wr(CSR_MIE, 64'h0000_0000_0000_0AAA, PRV_M);
    check_rd(CSR_MIE, PRV_M, 64'h0000_0000_0000_0AAA, "mie low 6 legal bits round-trip");
    wr(CSR_MIE, 64'h0000_0000_0001_FFFF, PRV_M);
    check_rd(CSR_MIE, PRV_M, 64'h0000_0000_0001_2AAA,
             "mie all-17-ones -> only implemented sources");
    // 只写非法位：读回 0，且不动已存的合法位
    wr(CSR_MIE, 64'h0000_0000_0001_5555, PRV_M);
    check_rd(CSR_MIE, PRV_M, 64'h0000_0000_0001_0000,
             "mie bits 0/2/4/6/8/10/12/14 dropped, MCIE(16) kept");
    wr(CSR_MIE, 64'd0, PRV_M);
    wr(CSR_MIE, 64'h0000_0000_0000_5555, PRV_M);
    check_rd(CSR_MIE, PRV_M, 64'd0, "mie illegal bits only -> reads 0");
    // 精确到「写 31（zimm 形态的值）→ 读 0xA」，即 ISA_IMAC MIE_CSRRWI/CSRRSI 的判据
    wr(CSR_MIE, 64'd31, PRV_M);
    check_rd(CSR_MIE, PRV_M, 64'hA, "mie write 31 -> 0xA (USIE/UTIE/UEIE are RO-0)");
    wr(CSR_MIE, 64'hFFFFFFFFFFFFFFE0, PRV_M);
    check_rd(CSR_MIE, PRV_M, 64'h0000_0000_0001_2AA0,
             "mie high bits + no low bits -> 0x12AA0");
    // csrrs/csrrc 的 read-modify-write 语义（模块级算的就是 ISA 的 RMW 结果）
    wr(CSR_MIE, 64'd0, PRV_M);
    access(CSR_MIE, CSR_RS, 64'd31, PRV_M);          // csrrsi mie, 31 → 0|31
    chk(last_rdata == 64'd0, "csrrsi mie,31 returns old 0");
    check_rd(CSR_MIE, PRV_M, 64'hA, "csrrsi mie,31 -> 0xA");
    access(CSR_MIE, CSR_RS, 64'h0000_0000_0000_0AAA, PRV_M);
    chk(last_rdata == 64'hA, "csrrsi mie,0xAAA returns old 0xA");
    check_rd(CSR_MIE, PRV_M, 64'hAAA, "csrrsi mie,0xAAA -> 0xAAA (idempotent legal bits)");
    access(CSR_MIE, CSR_RC, 64'h4, PRV_M);           // csrrci mie, 4（非法位）
    chk(last_rdata == 64'hAAA, "csrrci mie,4 returns old 0xAAA");
    check_rd(CSR_MIE, PRV_M, 64'hAAA, "csrrci mie,4 leaves mie (bit2 not stored)");
    access(CSR_MIE, CSR_RC, 64'h008, PRV_M);         // csrrci mie, 8（MSIE）
    chk(last_rdata == 64'hAAA, "csrrci mie,8 returns old 0xAAA");
    check_rd(CSR_MIE, PRV_M, 64'hAA2, "csrrci mie,8 clears MSIE only");
    // 写 mie 不得凭空造出 pending：mip 只由中断源/软件写 mip 驱动
    wr(CSR_MIP, 64'd0, PRV_M);
    wr(CSR_MIE, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    check_rd(CSR_MIP, PRV_M, 64'd0, "writing mie does not fabricate mip pending");
    chk(!o_irq_valid, "no irq_valid without irq source");
    chk(!o_irq_pending, "no irq_pending without irq source");
    // mie 与 mstatus.MIE 是两笔独立状态（全局使能 vs 逐源使能）
    wr(CSR_MSTATUS, 64'd1 << MS_MIE, PRV_M);
    wr(CSR_MIE, 64'd0, PRV_M);
    chk(o_mstatus[MS_MIE], "mstatus.MIE survives mie=0");
    check_rd(CSR_MIE, PRV_M, 64'd0, "mie=0 while mstatus.MIE=1");
    wr(CSR_MIE, 64'h1FF, PRV_M);
    wr(CSR_MSTATUS, 64'd0, PRV_M);
    chk(!o_mstatus[MS_MIE], "mstatus.MIE=0 while mie keeps bits");
    check_rd(CSR_MIE, PRV_M, 64'hAA, "mie unaffected by mstatus.MIE");
    wr(CSR_MIE, 64'h0000_0000_0001_2AAA, PRV_M);     // 还原（后续中断矩阵用）
    wr(CSR_MSTATUS, 64'd0, PRV_M);

    // ---------------- CSR 立即数形态的写值（I-158）-----------------------
    // `csrrsi/csrrci/csrrwi rd, csr, uimm` 的写值是 **uimm（zimm）**，与 rd 旧值无关。
    // 上游（core_top 的 sys_src 选择）必须送 zimm；错送 rd_data 时该笔写的落点不同：
    //   wdata=31    → 0x1F & MIE_WMASK = 0xA
    //   wdata=0xdead→ 0xDEAD & MIE_WMASK = 0xAA8   （位 3/5/7/9/11）
    // 因此「写 31 后读 0xA、写 0xdead 后读 0xAA8」两条一起才能判别上游是否丢了 zimm。
    // A. csrrsi rd!=x0：旧值 0x800(MEIE)，zimm=31 → 读回旧值，mie=0x80A
    wr(CSR_MIE, 64'h800, PRV_M);
    access(CSR_MIE, CSR_RS, 64'd31, PRV_M);
    chk(last_rdata == 64'h800, "csrrsi rd!=x0 returns old mie (0x800)");
    chk(!last_ill, "csrrsi rd!=x0 legal");
    check_rd(CSR_MIE, PRV_M, 64'h80A, "csrrsi mie,31 = old|zimm (0x80A)");
    // B. csrrsi rd==x0：写照样生效；本模块只在 CSR_RW + rd=x0 时抑制读回
    wr(CSR_MIE, 64'h800, PRV_M);
    access(CSR_MIE, CSR_RS, 64'd31, PRV_M, 1'b1);
    chk(last_rdata == 64'h800, "csrrsi rd=x0: read value still driven (suppress is RW-only)");
    check_rd(CSR_MIE, PRV_M, 64'h80A, "csrrsi rd=x0 still writes zimm");
    // C. 反证：上游若把 rd 的值（0xdead）当写值送来，落点是 0xAA8 ≠ 0xA
    wr(CSR_MIE, 64'd0, PRV_M);
    access(CSR_MIE, CSR_RS, 64'h0000_0000_0000_DEAD, PRV_M);
    check_rd(CSR_MIE, PRV_M, 64'hAA8, "csrrsi with 0xdead (rd_data-like) -> 0xAA8");
    // D. csrrwi rd!=x0：RW 是覆盖写（不是 OR）
    wr(CSR_MIE, 64'hAAA, PRV_M);
    access(CSR_MIE, CSR_RW, 64'd31, PRV_M);
    chk(last_rdata == 64'hAAA, "csrrwi rd!=x0 returns old 0xAAA");
    check_rd(CSR_MIE, PRV_M, 64'hA, "csrrwi mie,31 replaces with zimm (0xA)");
    // E. csrrwi rd=x0：读回被抑制（RW 形态），写仍生效
    wr(CSR_MIE, 64'hAAA, PRV_M);
    access(CSR_MIE, CSR_RW, 64'd31, PRV_M, 1'b1);
    chk(last_rdata == 64'd0, "csrrwi rd=x0 readback suppressed");
    check_rd(CSR_MIE, PRV_M, 64'hA, "csrrwi rd=x0 still writes zimm");
    // F. csrrci rd!=x0：清 zimm 指定位
    wr(CSR_MIE, 64'hAAA, PRV_M);
    access(CSR_MIE, CSR_RC, 64'd31, PRV_M);
    chk(last_rdata == 64'hAAA, "csrrci rd!=x0 returns old 0xAAA");
    check_rd(CSR_MIE, PRV_M, 64'hAA0, "csrrci mie,31 clears SSIE|MSIE (zimm) -> 0xAA0");
    // G. csrrci/csrrsi zimm=0：架构上「不写 CSR」的只读形态
    wr(CSR_MIE, 64'hAAA, PRV_M);
    access(CSR_MIE, CSR_RC, 64'd0, PRV_M);
    chk(last_rdata == 64'hAAA, "csrrci mie,0 reads old");
    check_rd(CSR_MIE, PRV_M, 64'hAAA, "csrrci mie,0 does not write (read-only form)");
    wr(CSR_MIE, 64'd0, PRV_M);

    // ---------------- mip 软件可写位 ----------------------------------
    wr(CSR_MIDELEG, 64'd0, PRV_M);
    wr(CSR_MIP, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    check_rd(CSR_MIP, PRV_M, 64'h0000_0000_0000_0222, "mip SW bits 1/5/9 only");
    wr(CSR_MIDELEG, 64'h0000_0000_0001_2222, PRV_M);
    wr(CSR_SIP, 64'h0000_0000_0000_0002, PRV_S);
    chk(!last_ill, "sip write delegated ok");
    check_rd(CSR_SIP, PRV_S, 64'h0000_0000_0000_0002, "sip SSIP visible");
    wr(CSR_MIP, 64'd0, PRV_M);
    check_rd(CSR_MIP, PRV_M, 64'd0, "mip cleared");

    // ---------------- 三模式权限 --------------------------------------
    check_ill(CSR_MSTATUS, PRV_S, CSR_NOP, 64'd0, 1'b1, "S cannot read mstatus");
    check_ill(CSR_MSTATUS, PRV_U, CSR_RW, 64'd0, 1'b1, "U cannot write mstatus");
    check_ill(CSR_SSTATUS, PRV_U, CSR_NOP, 64'd0, 1'b1, "U cannot read sstatus");
    check_ill(CSR_SATP, PRV_U, CSR_NOP, 64'd0, 1'b1, "U cannot read satp");
    check_ill(CSR_MVENDORID, PRV_M, CSR_RW, 64'd1, 1'b1, "M-RO write illegal");
    check_ill(12'h7FF, PRV_M, CSR_NOP, 64'd0, 1'b1, "unimplemented read illegal");
    check_ill(12'h7FF, PRV_M, CSR_RW, 64'd0, 1'b1, "unimplemented write illegal");

    // ---------------- 厂商扩展：mhcr / mcor / mccr2 / fxcr ----------------
    // 存在性 + WARL 掩码 + 权限（I-99：crt0 第一条 CSR 不再 cause=2）
    check_rd(CSR_MHCR, PRV_M, 64'h0000_0000_0000_11FF, "mhcr reset 0x11FF");
    check_rd(CSR_MCOR, PRV_M, 64'd0, "mcor reset 0");
    check_rd(CSR_MCCR2, PRV_M, 64'h0000_0000_0000_0009, "mccr2 reset 0x9");
    check_rd(CSR_FXCR, PRV_M, 64'd0, "fxcr reset 0");
    // mhcr：可写位 = IE/DE/WA/RS/BPE/BTB/IBPE/L0BTB；WB(3)/WBR(8) 固定 1，
    // SCK[18:16] 与保留位写忽略
    wr(CSR_MHCR, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    chk(!last_ill, "mhcr all-ones write not illegal");
    check_rd(CSR_MHCR, PRV_M, 64'h0000_0000_0000_11FF,
             "mhcr wmask + fixed WB/WBR");
    wr(CSR_MHCR, 64'd0, PRV_M);
    check_rd(CSR_MHCR, PRV_M, 64'h0000_0000_0000_0108, "mhcr cleared -> fixed bits only");
    wr(CSR_MHCR, 64'd1 << MH_DE, PRV_M);
    check_rd(CSR_MHCR, PRV_M, 64'h0000_0000_0000_010A, "mhcr DE bit1 writable");
    wr(CSR_MHCR, 64'h0000_0000_0007_0000, PRV_M);   // SCK[18:16] + reserved
    check_rd(CSR_MHCR, PRV_M, 64'h0000_0000_0000_0108, "mhcr SCK/reserved read 0");
    // mcor：操作位自清 + 写 1 同拍操作脉冲，读回恒 0
    //   @spec-ref iss_matrix_csr.md:81
    mcor_write_pulse(64'h0000_0000_0001_0011, 64'h0000_0000_0001_0011,
                     "mcor write 1");
    check_rd(CSR_MCOR, PRV_M, 64'd0, "mcor self-cleared after write");
    mcor_write_pulse(64'd0, 64'd0, "mcor write 0");
    mcor_write_pulse(64'h0000_0000_0005_0011, 64'h0000_0000_0005_0011,
                     "mcor multi-bit write");
    check_rd(CSR_MCOR, PRV_M, 64'd0, "mcor still 0 after multi-bit write");
    // mccr2：RW 位 = L2EN/TPRF/DLTNCY/TLTNCY/IPRF/PAE；RFE(3) 只读 1、
    // ECCEN(1)/TSETUP(19)/DSETUP(24) 只读 0
    wr(CSR_MCCR2, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    check_rd(CSR_MCCR2, PRV_M, 64'h0000_0001_CE71_0009,
             "mccr2 wmask 0x1CE710001 + RO RFE=1");
    wr(CSR_MCCR2, 64'd0, PRV_M);
    check_rd(CSR_MCCR2, PRV_M, 64'h0000_0000_0000_0008, "mccr2 L2EN clear, RFE stays 1");
    wr(CSR_MCCR2, 64'd1, PRV_M);
    check_rd(CSR_MCCR2, PRV_M, 64'h0000_0000_0000_0009, "mccr2 L2EN bit0 writable");
    // fxcr：自有存储 = BP16(31)/QNANCH(23)/BF16(6)；RM[26:24] 与 fflags[4:0]
    // 是 fcsr 的映射视图（写穿），FE(5)=|fflags 派生只读（I-143）
    wr(CSR_FXCR, 64'h8000_0000, PRV_M);
    check_rd(CSR_FXCR, PRV_M, 64'h0000_0000_8000_0000, "fxcr BP16 round-trip");
    wr(CSR_FXCR, 64'h0000_0000_0380_0040, PRV_M);   // RM=3(RUP)
    check_rd(CSR_FXCR, PRV_M, 64'h0000_0000_0380_0040,
             "fxcr RM(26:24)+QNANCH(23)+BF16(6) round-trip");
    check_rd(CSR_FRM, PRV_M, 64'd3, "fxcr RM write-through -> frm=3");
    wr(CSR_FXCR, 64'h3F, PRV_M);   // fflags[4:0] + FE(5)
    check_rd(CSR_FXCR, PRV_M, 64'h3F, "fxcr fflags view + FE derived = 0x3F");
    check_rd(CSR_FFLAGS, PRV_M, 64'h1F, "fxcr fflags write-through -> fflags=0x1F");
    // 权限：mhcr/mcor/mccr2 M-only；fxcr U-RW
    check_ill(CSR_MHCR, PRV_S, CSR_NOP, 64'd0, 1'b1, "S cannot read mhcr");
    check_ill(CSR_MCOR, PRV_S, CSR_RW, 64'd0, 1'b1, "S cannot write mcor");
    check_ill(CSR_MCCR2, PRV_U, CSR_NOP, 64'd0, 1'b1, "U cannot read mccr2");
    wr(CSR_FXCR, 64'd0, PRV_U);
    chk(!last_ill, "U can write fxcr");
    wr(CSR_FXCR, 64'h8000_0000, PRV_U);
    check_rd(CSR_FXCR, PRV_U, 64'h0000_0000_8000_0000, "U reads back fxcr.BP16");
    wr(CSR_FXCR, 64'd0, PRV_M);

    // ---------------- fcsr 家族（I-143）：fflags/frm/fcsr 同源 + WARL + U/S 权限 --
    // 上一条 fxcr 写把 RM/fflags 视图一并写穿成 0 ⇒ 此刻 fcsr 存储为 0
    check_rd(CSR_FFLAGS, PRV_M, 64'd0, "fflags 0 before first fcsr write");
    check_rd(CSR_FRM, PRV_M, 64'd0, "frm 0 (RNE) before first fcsr write");
    check_rd(CSR_FCSR, PRV_M, 64'd0, "fcsr 0 before first fcsr write");
    // 写 fflags：只落 [4:0]（高位不是 WARL 而是无此位），frm 不受影响；fcsr 同步
    wr(CSR_FFLAGS, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    chk(!last_ill, "M writes fflags without illegal");
    check_rd(CSR_FFLAGS, PRV_M, 64'h1F, "fflags mask [4:0]");
    chk(!last_ill, "M reads fflags without illegal");
    check_rd(CSR_FCSR, PRV_M, 64'h1F, "fcsr[4:0] follows fflags write (same storage)");
    check_rd(CSR_FRM, PRV_M, 64'd0, "writing fflags leaves frm untouched");
    wr(CSR_FFLAGS, 64'h0000_0005, PRV_M);            // NX|OF
    check_rd(CSR_FFLAGS, PRV_M, 64'h05, "fflags NX|OF round-trip");
    check_rd(CSR_FCSR, PRV_M, 64'h05, "fcsr follows second fflags write");
    // 写 frm：fcsr[7:5] 同步；fflags 不动。4=RMM
    wr(CSR_FRM, 64'd4, PRV_M);
    chk(!last_ill, "M writes frm without illegal");
    check_rd(CSR_FRM, PRV_M, 64'd4, "frm RMM(4) round-trip");
    check_rd(CSR_FCSR, PRV_M, 64'h85, "fcsr[7:5]=frm, [4:0]=fflags");
    chk(!last_ill, "M reads fcsr without illegal");
    check_rd(CSR_FFLAGS, PRV_M, 64'h05, "writing frm leaves fflags untouched");
    check_rd(CSR_FRM, PRV_M, 64'd4, "frm still 4 after fflags read");
    // I-149：frm **不 WARL 收敛**，保留编码 5/6/7 原样存住（其违法性由 rm=DYN 的
    // 指令在 FPU 侧判，不在存储面）。fcsr 写逐字段：frm=[7:5]、fflags=[4:0] 互不影响。
    wr(CSR_FCSR, 64'h0000_00A3, PRV_M);              // frm=5(保留), fflags=0x03
    chk(!last_ill, "fcsr write with reserved frm is not illegal");
    check_rd(CSR_FCSR, PRV_M, 64'hA3, "fcsr stores reserved frm=5 verbatim + fflags=3");
    chk(o_frm == 3'd5, "o_frm = 5 (reserved value stored, not WARL-folded)");
    chk(o_fflags == 5'h03, "o_fflags reflects written 3");
    check_rd(CSR_FRM, PRV_M, 64'd5, "frm=5 visible through the FRM view");
    check_rd(CSR_FFLAGS, PRV_M, 64'h03, "fflags written in the same fcsr store");
    // 写 fcsr 合法值：两个视图同时更新
    wr(CSR_FCSR, {56'd0, 3'd2, 5'h1E}, PRV_M);       // frm=2(RDN), fflags=0x1E
    check_rd(CSR_FCSR, PRV_M, 64'h5E, "fcsr legal round-trip");
    check_rd(CSR_FRM, PRV_M, 64'd2, "fcsr write -> frm=2");
    check_rd(CSR_FFLAGS, PRV_M, 64'h1E, "fcsr write -> fflags=0x1E");
    // 直接写 frm 的保留编码 5/6/7：读回原值（旧 WARL「保留原值」行为已按 I-149 反转）
    for (int r = 5; r < 8; r++) begin
      wr(CSR_FRM, 64'(r), PRV_M);
      chk(!last_ill, $sformatf("frm %0d write not illegal", r));
      check_rd(CSR_FRM, PRV_M, 64'(r),
               $sformatf("frm %0d (reserved) stored verbatim", r));
      check_rd(CSR_FCSR, PRV_M, 64'(r) << 5 | 64'h1E,
               $sformatf("frm %0d reflected in fcsr[7:5]", r));
    end
    // 逐字段：frm=6 与 fflags=0x0A 同笔写入，两者都生效（frm 不再影响 fflags）
    wr(CSR_FCSR, {56'd0, 3'd6, 5'h0A}, PRV_M);
    check_rd(CSR_FCSR, PRV_M, 64'hCA, "fcsr frm=6|fflags=0x0A round-trip");
    check_rd(CSR_FRM, PRV_M, 64'd6, "reserved frm=6 kept verbatim");
    check_rd(CSR_FFLAGS, PRV_M, 64'h0A, "fflags independent of frm value");
    // U/S 态访问合法（F 扩展 CSR 不是 M-only）
    check_ill(CSR_FCSR, PRV_U, CSR_RW, {56'd0, 3'd1, 5'h09}, 1'b0,
              "U writes fcsr legally");
    check_rd(CSR_FCSR, PRV_U, 64'h29, "U reads back fcsr (frm=1, fflags=0x09)");
    check_rd(CSR_FFLAGS, PRV_U, 64'h09, "U reads fflags view");
    check_rd(CSR_FRM, PRV_U, 64'd1, "U reads frm view");
    wr(CSR_FFLAGS, 64'h1F, PRV_S);
    chk(!last_ill, "S writes fflags legally");
    wr(CSR_FRM, 64'd0, PRV_S);
    chk(!last_ill, "S writes frm legally");
    check_rd(CSR_FCSR, PRV_S, 64'h1F, "S sees fcsr = frm0|fflags0x1F");
    wr(CSR_FCSR, {56'd0, 3'd1, 5'h09}, PRV_M);       // 复位到 frm=1/fflags=9
    // fxcr 视图（跨视图一致性）：fflags=0x09、frm=1、自有位为 0 → 0x0100_0029
    check_rd(CSR_FXCR, PRV_M, 64'h0000_0000_0100_0029,
             "fxcr reads fcsr views (RM=1, FE=0, fflags=0x09)");
    wr(CSR_FXCR, 64'h0000_0000_0400_0012, PRV_M);    // RM=4, fflags=0x12
    check_rd(CSR_FCSR, PRV_M, 64'h92, "fxcr write-through -> fcsr=0x92");
    check_rd(CSR_FXCR, PRV_M, 64'h0000_0000_0400_0032,
             "fxcr read: RM=4 + FE=1 + fflags=0x12");
    // FPU 异常标志累积口：与硬件源按位或（不清旧位）
    wr(CSR_FFLAGS, 64'd0, PRV_M);
    @(negedge clk); i_fp_flags_we = 1'b1; i_fp_flags = 5'b01000; #1;
    @(posedge clk); #1;
    @(negedge clk); i_fp_flags_we = 1'b0; i_fp_flags = '0;
    @(posedge clk); #1;
    check_rd(CSR_FFLAGS, PRV_M, 64'h08, "FPU flags accumulate DZ");
    @(negedge clk); i_fp_flags_we = 1'b1; i_fp_flags = 5'b00001; #1;
    @(posedge clk); #1;
    @(negedge clk); i_fp_flags_we = 1'b0; i_fp_flags = '0;
    @(posedge clk); #1;
    check_rd(CSR_FFLAGS, PRV_M, 64'h09, "FPU flags OR-accumulate (DZ|NX kept)");
    check_rd(CSR_FRM, PRV_M, 64'd4, "FPU flags never touch frm");
    // fxcr.RM 同样不收敛：写 7 经视图存进 frm（I-149；随后 rm=DYN 的 FP 指令由 FPU 判非法）
    wr(CSR_FXCR, 64'h0000_0000_0700_0009, PRV_M);    // RM=7（保留）+ fflags=0x09
    check_rd(CSR_FRM, PRV_M, 64'd7, "fxcr RM=7 write-through stores reserved 7");
    check_rd(CSR_FCSR, PRV_M, 64'hE9, "fcsr = frm7<<5 | fflags0x09");
    wr(CSR_FCSR, {56'd0, 3'd4, 5'h09}, PRV_M);       // 还原 frm=4
    // 同拍「软件写 0」+「FPU 标志」：标志不丢（先写后或）
    @(negedge clk);
    i_commit_valid = 1'b1; i_commit_addr = CSR_FFLAGS; i_commit_op = CSR_RW;
    i_commit_wdata = 64'd0; i_prv = PRV_M;
    i_fp_flags_we = 1'b1; i_fp_flags = 5'h10;        // NV
    #1;
    @(posedge clk); #1;
    @(negedge clk);
    i_commit_valid = 1'b0; i_commit_op = CSR_NOP;
    i_fp_flags_we = 1'b0; i_fp_flags = '0;
    @(posedge clk); #1;
    check_rd(CSR_FFLAGS, PRV_M, 64'h10, "same-cycle sw clear + FPU NV: NV kept");
    wr(CSR_FFLAGS, 64'd0, PRV_M);
    wr(CSR_FRM, 64'd0, PRV_M);
    wr(CSR_FXCR, 64'd0, PRV_M);

    // ---------------- 调试触发器组 / Cache 访问组（I-106）-----------------
    // 存在性 + 掩码 + 权限（这批地址原先不在实现集 ⇒ cause=2）
    check_rd(CSR_TSELECT, PRV_M, 64'd0, "tselect reset 0");
    check_rd(CSR_TDATA1, PRV_M, 64'd0, "tdata1 reset 0");
    check_rd(CSR_TDATA2, PRV_M, 64'd0, "tdata2 reset 0");
    check_rd(CSR_TDATA3, PRV_M, 64'd0, "tdata3 reset 0");
    check_rd(CSR_TCONTROL, PRV_M, 64'd0, "tcontrol reset 0");
    check_rd(CSR_MCINS, PRV_M, 64'd0, "mcins reset 0");
    check_rd(CSR_MCINDEX, PRV_M, 64'd0, "mcindex reset 0");
    check_rd(CSR_MCDATA0, PRV_M, 64'd0, "mcdata0 reset/read 0");
    check_rd(CSR_MCDATA1, PRV_M, 64'd0, "mcdata1 reset/read 0");
    // tselect：SELECT=[4:0]，高位写忽略
    wr(CSR_TSELECT, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    check_rd(CSR_TSELECT, PRV_M, 64'h1F, "tselect SELECT[4:0] mask");
    wr(CSR_TSELECT, 64'h10, PRV_M);
    check_rd(CSR_TSELECT, PRV_M, 64'h10, "tselect SELECT[4] writable");
    wr(CSR_TSELECT, 64'd0, PRV_M);
    check_rd(CSR_TSELECT, PRV_M, 64'd0, "tselect cleared");
    // tinfo（0x7A4，I-112）：M-RO 能力位图。引擎只实现 mcontrol（type=2），
    //   所有 N_TRIG=4 个单元均报 0x100（bit 8 = mcontrol）；≥4 读 0。
    //   写是只读 ⇒ 非法指令。
    check_rd(CSR_TINFO, PRV_M, 64'h0000_0000_0000_0100, "tinfo unit0 = mcontrol");
    wr(CSR_TSELECT, 64'd3, PRV_M);
    check_rd(CSR_TINFO, PRV_M, 64'h0000_0000_0000_0100, "tinfo unit3 = mcontrol (engine only)");
    wr(CSR_TSELECT, 64'd4, PRV_M);
    check_rd(CSR_TINFO, PRV_M, 64'd0, "tinfo unit>=N reads 0");
    wr(CSR_TSELECT, 64'd0, PRV_M);
    check_ill(CSR_TINFO, PRV_M, CSR_RW, 64'hFFFF_FFFF_FFFF_FFFF, 1'b1,
              "tinfo write illegal (M-RO)");
    check_rd(CSR_TINFO, PRV_M, 64'h0000_0000_0000_0100, "tinfo unchanged after write");
    check_ill(CSR_TINFO, PRV_S, CSR_NOP, 64'd0, 1'b1, "S cannot read tinfo");
    // scontext（0x5A8，I-112）：S-RW 全宽存储，U 访问非法。
    check_rd(CSR_SCONTEXT, PRV_S, 64'd0, "scontext reset 0");
    wr(CSR_SCONTEXT, 64'h0000_0000_C0FF_EE11, PRV_S);
    check_rd(CSR_SCONTEXT, PRV_S, 64'h0000_0000_C0FF_EE11, "scontext S round-trip");
    check_rd(CSR_SCONTEXT, PRV_M, 64'h0000_0000_C0FF_EE11, "scontext readable from M");
    check_ill(CSR_SCONTEXT, PRV_U, CSR_NOP, 64'd0, 1'b1, "U cannot read scontext");
    wr(CSR_SCONTEXT, 64'd0, PRV_M);
    // tdata1-3 / tcontrol：全宽存储（图 19.10–19.14 字段位号 OCR 不唯一）
    wr(CSR_TDATA1, 64'h2100_0000_0000_005C, PRV_M);
    check_rd(CSR_TDATA1, PRV_M, 64'h2100_0000_0000_005C, "tdata1 full-width round-trip");
    wr(CSR_TDATA2, 64'h0000_0000_8000_0B50, PRV_M);
    check_rd(CSR_TDATA2, PRV_M, 64'h0000_0000_8000_0B50, "tdata2 full-width round-trip");
    wr(CSR_TDATA3, 64'h1234_5678_9ABC_DEF0, PRV_M);
    check_rd(CSR_TDATA3, PRV_M, 64'h1234_5678_9ABC_DEF0, "tdata3 full-width round-trip");
    wr(CSR_TCONTROL, 64'h0000_0000_8000_0B50, PRV_M);
    check_rd(CSR_TCONTROL, PRV_M, 64'h0000_0000_8000_0B50,
             "tcontrol full-width round-trip");
    // mcins/mcindex：全宽存储（op 编码/RID 宽度不唯一）
    wr(CSR_MCINS, 64'd1, PRV_M);
    check_rd(CSR_MCINS, PRV_M, 64'd1, "mcins R=1 round-trip");
    wr(CSR_MCINDEX, 64'h0000_0000_3000_3FC0, PRV_M);
    check_rd(CSR_MCINDEX, PRV_M, 64'h0000_0000_3000_3FC0,
             "mcindex RID/WAY/INDEX round-trip");
    // mcdata0/1：手册 M-RO ⇒ 写非法（模块级），读 0
    check_ill(CSR_MCDATA0, PRV_M, CSR_RW, 64'hFFFF_FFFF_FFFF_FFFF, 1'b1,
              "mcdata0 write illegal (M-RO)");
    check_rd(CSR_MCDATA0, PRV_M, 64'd0, "mcdata0 still 0 after write");
    check_ill(CSR_MCDATA1, PRV_M, CSR_RW, 64'hFFFF_FFFF_FFFF_FFFF, 1'b1,
              "mcdata1 write illegal (M-RO)");
    check_rd(CSR_MCDATA1, PRV_M, 64'd0, "mcdata1 still 0 after write");
    // 权限：整组 M-only
    check_ill(CSR_TSELECT, PRV_S, CSR_NOP, 64'd0, 1'b1, "S cannot read tselect");
    check_ill(CSR_TDATA1, PRV_S, CSR_RW, 64'd0, 1'b1, "S cannot write tdata1");
    check_ill(CSR_TCONTROL, PRV_U, CSR_NOP, 64'd0, 1'b1, "U cannot read tcontrol");
    check_ill(CSR_MCINS, PRV_S, CSR_NOP, 64'd0, 1'b1, "S cannot read mcins");
    check_ill(CSR_MCINDEX, PRV_S, CSR_RW, 64'd0, 1'b1, "S cannot write mcindex");
    check_ill(CSR_MCDATA0, PRV_S, CSR_NOP, 64'd0, 1'b1, "S cannot read mcdata0");
    // 恢复存储面，避免影响后续用例（本 TB 只跑一次）
    wr(CSR_TDATA1, 64'd0, PRV_M);
    wr(CSR_TDATA2, 64'd0, PRV_M);
    wr(CSR_TDATA3, 64'd0, PRV_M);
    wr(CSR_TCONTROL, 64'd0, PRV_M);
    wr(CSR_MCINS, 64'd0, PRV_M);
    wr(CSR_MCINDEX, 64'd0, PRV_M);

    // ---- mcontrol 触发器引擎（SYS-01；rtl/csr/openpif_trigger.sv）----------
    //   引擎与 CSR 文件同侧接线（core_top 把 tselect/tdata1/2 写捕获进引擎），
    //   本 TB 用同一捕获逻辑驱动引擎镜像；匹配发生在退休边界（i_trig_valid），
    //   动作 = o_trigger_dbg（action=1 进调试）/ o_trigger_bp（action=0 断点）。
    //   位域按 Debug 0.13.2 §5.2 实现集：TYPE=[63:60]=2、Action=[26]、
    //   Select=[31:28]=0、size=[29:27]（0=全宽/2=低32位）、M=[31]、U=[29]、
    //   Execute=[22]、Store=[21]、Load=[20]、DMode=[63]。
    // 触发器引擎激励：i_trig_valid 拍给 i_trig_pc/i_trig_mmode，采样动作输出
    for (int ti = 0; ti < 4; ti = ti + 1) begin
      wr(CSR_TSELECT, 64'd3, PRV_M);   // 选中单元 3（tinfo=可配置）
    end
    // T1 地址匹配（action=1 → 进调试）
    wr(CSR_TSELECT, 64'd0, PRV_M);
    wr(CSR_TDATA1, 64'h2000_0000_A440_0000, PRV_M);  // TYPE=2,M,U,Exec,Action=1
    wr(CSR_TDATA2, 64'h0000_0000_0000_0100, PRV_M);
    i_trig_valid = 1'b1; i_trig_pc = 64'h0000_0000_0000_0100; i_trig_mmode = 1'b0;
    @(posedge clk); #1;
    chk(trig_dbg && !trig_bp, "trig T1: address match -> debug (action=1)");
    chk(trig_hit_idx == 4'd0, "trig T1: hit index 0");
    @(negedge clk); i_trig_valid = 1'b0; i_trig_pc = '0; i_trig_mmode = 1'b0;
    @(posedge clk); #1;
    // T2 无命中（地址不符）
    i_trig_valid = 1'b1; i_trig_pc = 64'h0000_0000_0000_0101; i_trig_mmode = 1'b0;
    @(posedge clk); #1;
    chk(!trig_dbg && !trig_bp, "trig T2: no address match -> no action");
    @(negedge clk); i_trig_valid = 1'b0; i_trig_pc = '0; i_trig_mmode = 1'b0;
    @(posedge clk); #1;
    // T3 M 态退休项、m 位置位单元 → 命中
    wr(CSR_TDATA1, 64'h2000_0000_8440_0000, PRV_M);  // +M 位（去 U）
    wr(CSR_TDATA2, 64'h0000_0000_0000_0100, PRV_M);
    i_trig_valid = 1'b1; i_trig_pc = 64'h0000_0000_0000_0100; i_trig_mmode = 1'b1;
    @(posedge clk); #1;
    chk(trig_dbg && !trig_bp, "trig T3: M-mode hit with m-bit set");
    @(negedge clk); i_trig_valid = 1'b0; i_trig_pc = '0; i_trig_mmode = 1'b0;
    @(posedge clk); #1;
    // T4 M 态退休项、仅 u 位单元 → 不命中
    wr(CSR_TDATA1, 64'h2000_0000_2440_0000, PRV_M);  // 去 M 位（仅 U）
    wr(CSR_TDATA2, 64'h0000_0000_0000_0100, PRV_M);
    i_trig_valid = 1'b1; i_trig_pc = 64'h0000_0000_0000_0100; i_trig_mmode = 1'b1;
    @(posedge clk); #1;
    chk(!trig_dbg && !trig_bp, "trig T4: M-mode retiree, u-only unit -> no match");
    @(negedge clk); i_trig_valid = 1'b0; i_trig_pc = '0; i_trig_mmode = 1'b0;
    @(posedge clk); #1;
    // T5 action=0 → breakpoint 异常
    wr(CSR_TDATA1, 64'h2000_0000_2040_0000, PRV_M);  // U|Exec，Action=0
    wr(CSR_TDATA2, 64'h0000_0000_0000_0100, PRV_M);
    i_trig_valid = 1'b1; i_trig_pc = 64'h0000_0000_0000_0100; i_trig_mmode = 1'b0;
    @(posedge clk); #1;
    chk(trig_bp && !trig_dbg, "trig T5: action=0 -> breakpoint exception");
    @(negedge clk); i_trig_valid = 1'b0; i_trig_pc = '0; i_trig_mmode = 1'b0;
    @(posedge clk); #1;
    // T6 恢复存储面（后续用例不受触发器影响）
    wr(CSR_TSELECT, 64'd0, PRV_M);
    wr(CSR_TDATA1, 64'd0, PRV_M);
    wr(CSR_TDATA2, 64'd0, PRV_M);
    wr(CSR_TDATA3, 64'd0, PRV_M);
    wr(CSR_TCONTROL, 64'd0, PRV_M);

    // 外部 claim（PMP / FPU 等）
    @(negedge clk);
    i_commit_valid = 1'b1; i_commit_addr = 12'h3B0; i_commit_op = CSR_NOP;
    i_ext_hit = 1'b1; i_ext_rdata = 64'hDEAD_BEEF;
    #1;
    chk(!o_illegal, "ext claimed addr not illegal");
    chk(o_rdata == 64'hDEAD_BEEF, "ext rdata mux");
    @(negedge clk); i_commit_valid = 1'b0; i_ext_hit = 1'b0; @(posedge clk);

    // ---------------- TVM / mstatus 字段 ------------------------------
    wr(CSR_MSTATUS, 64'h0000_0000_0010_0000, PRV_M);   // TVM=1
    // ACT Sv_Sm_sv_mstatus_tvm 的四条 S 态访问都要 illegal：csrr（NOP 读探针）、
    // csrw/csrs/csrc（三种写形态）；sfence.vma 的 TVM 非法判在 openpif_sfence。
    check_ill(CSR_SATP, PRV_S, CSR_NOP, 64'd0, 1'b1, "TVM blocks S satp read");
    check_ill(CSR_SATP, PRV_S, CSR_RW,  64'd0, 1'b1, "TVM blocks S satp write (csrw)");
    check_ill(CSR_SATP, PRV_S, CSR_RS,  64'd0, 1'b1, "TVM blocks S satp set (csrs)");
    check_ill(CSR_SATP, PRV_S, CSR_RC,  64'd0, 1'b1, "TVM blocks S satp clear (csrc)");
    check_rd(CSR_SATP, PRV_M, 64'd0, "TVM does not block M satp");
    wr(CSR_MSTATUS, 64'h0000_0000_0060_0000, PRV_M);   // TVM|TW
    check_rd(CSR_MSTATUS, PRV_M, 64'h0000_000A_0060_0000, "TVM/TW writable");
    wr(CSR_MSTATUS, 64'h0000_0000_0040_0000, PRV_M);   // TSR only
    check_rd(CSR_MSTATUS, PRV_M, 64'h0000_000A_0040_0000, "TSR writable");

    // MPP WARL 10 -> 11
    wr(CSR_MSTATUS, 64'h0000_0000_0000_1000, PRV_M);
    chk(o_mstatus[12:11] == 2'b11, "MPP 10 WARL -> 11");
    // FS dirty -> SD
    wr(CSR_MSTATUS, 64'h0000_0000_0000_6000, PRV_M);
    chk(o_mstatus[14:13] == 2'b11, "FS dirty");
    chk(o_mstatus[63], "SD set when FS dirty");
    check_rd(CSR_SSTATUS, PRV_S, 64'h8000_0002_0000_6000, "sstatus view (SD|UXL|FS)");
    // FS clean
    wr(CSR_MSTATUS, 64'h0000_0000_0000_2000, PRV_M);
    chk(!o_mstatus[63], "SD clear when FS clean");
    // i_fp_dirty 置 FS=Dirty
    @(negedge clk); i_fp_dirty = 1'b1; @(posedge clk); @(negedge clk);
    i_fp_dirty = 1'b0; @(posedge clk); #1;
    chk(o_mstatus[14:13] == 2'b11, "fp_dirty sets FS");

    // sstatus 写只影响 S 视图字段
    wr(CSR_MSTATUS, 64'h0000_0000_0000_0000, PRV_M);
    wr(CSR_SSTATUS, 64'hFFFF_FFFF_FFFF_FFFF, PRV_S);
    chk(o_mstatus[17] == 1'b0 && o_mstatus[20] == 1'b0, "sstatus write masks M-only bits");
    chk(o_mstatus[1] && o_mstatus[5] && o_mstatus[8], "sstatus SIE/SPIE/SPP writable");

    // ---------------- sie/sip 由 mideleg 掩码 -------------------------
    wr(CSR_MIDELEG, 64'h0000_0000_0000_0022, PRV_M);   // SSI|STI
    wr(CSR_MIE, 64'd0, PRV_M);
    wr(CSR_SIE, 64'h0000_0000_0000_0222, PRV_S);
    check_rd(CSR_MIE, PRV_M, 64'h0000_0000_0000_0022, "sie write only delegated bits");
    check_rd(CSR_SIE, PRV_S, 64'h0000_0000_0000_0022, "sie read masked");

    // ---------------- 计数器授权 --------------------------------------
    wr(CSR_MCOUNTEREN, 64'd0, PRV_M);
    check_ill(CSR_CYCLE, PRV_S, CSR_NOP, 64'd0, 1'b1, "S cycle needs mcounteren");
    check_ill(CSR_INSTRET, PRV_U, CSR_NOP, 64'd0, 1'b1, "U instret needs mcounteren");
    wr(CSR_MCOUNTEREN, 64'd7, PRV_M);
    rd(CSR_CYCLE, PRV_S);
    chk(!last_ill, "S cycle allowed after mcounteren");
    check_ill(CSR_CYCLE, PRV_U, CSR_NOP, 64'd0, 1'b1, "U cycle needs scounteren");
    wr(CSR_SCOUNTEREN, 64'd7, PRV_M);
    rd(CSR_CYCLE, PRV_U);
    chk(!last_ill, "U cycle allowed after scounteren");
    check_rd(CSR_TIME, PRV_U, i_mtime, "time = mtime");
    check_ill(CSR_TIME, PRV_M, CSR_RW, 64'd0, 1'b1, "time is read-only");
    check_ill(CSR_SCYCLE, PRV_S, CSR_RW, 64'd1, 1'b1, "S cycle write needs mcounterwen");
    wr(CSR_SCOUNTEREN, 64'd7, PRV_M);
    wr(CSR_MCOUNTINHIBIT, 64'd1, PRV_M);   // 冻结 mcycle 便于精确比较
    wr(CSR_MCOUNTERWEN, 64'h7, PRV_M);
    wr(CSR_SCYCLE, 64'd77, PRV_S);
    chk(!last_ill, "S cycle write with mcounteren+mcounterwen");
    check_rd(CSR_MCYCLE, PRV_M, 64'd77, "scycle writes mcycle");
    wr(CSR_MCOUNTERWEN, 64'd0, PRV_M);
    wr(CSR_MCOUNTINHIBIT, 64'd0, PRV_M);

    // ---------------- 计数器：写优先 / 抑制 / 溢出 --------------------
    wr(CSR_MCOUNTINHIBIT, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    check_rd(CSR_MCOUNTINHIBIT, PRV_M, 64'h7FD, "mcountinhibit WARL 11 bits");
    chk(!last_rdata[1], "mcountinhibit TM(bit1) read-only zero");
    wr(CSR_MCYCLE, 64'd500, PRV_M);
    repeat (5) @(posedge clk);
    check_rd(CSR_MCYCLE, PRV_M, 64'd500, "mcycle inhibited");
    wr(CSR_MINSTRET, 64'd100, PRV_M);
    i_retire_valid = 1'b1; i_retire_num = 3'd1;
    repeat (3) @(posedge clk);
    i_retire_valid = 1'b0; i_retire_num = 3'd0;
    check_rd(CSR_MINSTRET, PRV_M, 64'd100, "minstret inhibited");

    wr(CSR_MCOUNTINHIBIT, 64'd0, PRV_M);
    // 写 minstret 与自增同拍：写优先，随后每拍按退休数递增
    @(negedge clk);
    i_commit_valid = 1'b1; i_commit_addr = CSR_MINSTRET; i_commit_op = CSR_RW;
    i_commit_wdata = 64'd1000; i_prv = PRV_M;
    i_retire_valid = 1'b1; i_retire_num = 3'd1;
    @(posedge clk); #1;
    @(negedge clk);
    i_commit_valid = 1'b0; i_commit_op = CSR_NOP;
    i_retire_valid = 1'b0; i_retire_num = 3'd0;
    @(posedge clk); #1;
    chk(o_minstret == 64'd1000, "minstret write priority (no same-cycle increment)");

    // hpm 事件计数：mhpmevent3 = event 1
    wr(CSR_MHPMEVENT3, 64'h1, PRV_M);
    for (int i = 0; i < 3; i++) begin
      @(negedge clk); i_evt_pulse = 64'h2; @(posedge clk);
    end
    @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd3, "hpmcounter3 event count");
    wr(CSR_MCOUNTINHIBIT, 64'h8, PRV_M);
    for (int i = 0; i < 3; i++) begin
      @(negedge clk); i_evt_pulse = 64'h2; @(posedge clk);
    end
    @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd3, "hpmcounter3 inhibited");
    wr(CSR_MCOUNTINHIBIT, 64'd0, PRV_M);

    // 溢出：全 1 + 一个事件
    wr(CSR_MHPMCOUNTER3, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    @(negedge clk); i_evt_pulse = 64'h2; #1;
    chk(o_lcofi, "lcofi pulse on hpm overflow");
    @(posedge clk); @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd0, "hpmcounter3 wrapped");
    rd(CSR_MHPMEVENT3, PRV_M);
    chk(last_rdata[63], "mhpmevent3 OF set");
    wr(CSR_MHPMEVENT3, 64'h1, PRV_M);
    rd(CSR_MHPMEVENT3, PRV_M);
    chk(!last_rdata[63], "mhpmevent3 OF write-clear");

    // ---- mhpmevent/mhpmcounter 11..31：架构存在、读 0、写忽略、不陷入 --
    check_ill(12'h32B, PRV_M, CSR_RW, 64'hFFFF_FFFF_FFFF_FFFF, 1'b0,
              "mhpmevent11 write no trap");
    check_rd(12'h32B, PRV_M, 64'd0, "mhpmevent11 reads 0");
    check_rd(12'h33F, PRV_M, 64'd0, "mhpmevent31 reads 0");
    check_rd(12'h32F, PRV_M, 64'd0, "mhpmevent15 reads 0");
    check_ill(12'hB0B, PRV_M, CSR_RW, 64'hFFFF_FFFF_FFFF_FFFF, 1'b0,
              "mhpmcounter11 write no trap");
    check_rd(12'hB0B, PRV_M, 64'd0, "mhpmcounter11 reads 0");
    check_rd(12'hB1F, PRV_M, 64'd0, "mhpmcounter31 reads 0");
    check_ill(12'h32B, PRV_S, CSR_NOP, 64'd0, 1'b1, "mhpmevent11 still M-only");
    check_ill(12'hB0B, PRV_U, CSR_NOP, 64'd0, 1'b1, "mhpmcounter11 still M-only");

    // ---- PMU 计数门控（SYS-03/04/05/06/07/08）-----------------------------
    // 复位所有门控位为干净状态：清 mhpmevent3 事件号、清 mhpmcr、清 inhibit
    wr(CSR_MHPMEVENT3, 64'd0, PRV_M);
    wr(CSR_MHPMCR, 64'd0, PRV_M);
    wr(CSR_MCOUNTINHIBIT, 64'd0, PRV_M);
    // TME 门控：先让 mhpmcr.TME=01（Trigger/Stop，看 TS）
    wr(CSR_MHPMCR, 64'd0, PRV_M);
    wr(CSR_MHPMEVENT3, 64'h1, PRV_M);         // 事件号 1（pulse bit1）
    wr(CSR_MHPMCR, (64'd1 << 63) | 64'd1, PRV_M);  // TS=1, TME=01
    // evt 1（pulse bit1）打 3 拍，TS=1 ⇒ 计 3
    for (int i = 0; i < 3; i++) begin
      @(negedge clk); i_evt_pulse = 64'h2; @(posedge clk);
    end
    @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd3, "hpm T/S TS=1 counts");
    wr(CSR_MHPMCR, 64'd1, PRV_M);           // TS=0, TME=01
    for (int i = 0; i < 3; i++) begin
      @(negedge clk); i_evt_pulse = 64'h2; @(posedge clk);
    end
    @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd3, "hpm T/S TS=0 stops");
    // TME=10（Start/End 闭区间，用 i_retire_pc 选 [msr, mer]）
    wr(CSR_MHPMSR, 64'h40, PRV_M);
    wr(CSR_MHPMER,  64'h80, PRV_M);
    wr(CSR_MHPMCR,  (64'd2 << 0), PRV_M);    // TME=10
    i_retire_pc = 64'h60;                    // 区间内
    for (int i = 0; i < 2; i++) begin
      @(negedge clk); i_evt_pulse = 64'h2; @(posedge clk);
    end
    @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd5, "hpm S/E in-range counts");
    i_retire_pc = 64'h40;                    // 区间下界
    for (int i = 0; i < 1; i++) begin
      @(negedge clk); i_evt_pulse = 64'h2; @(posedge clk);
    end
    @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd6, "hpm S/E lower bound inclusive");
    i_retire_pc = 64'h81;                    // 区间外
    for (int i = 0; i < 1; i++) begin
      @(negedge clk); i_evt_pulse = 64'h2; @(posedge clk);
    end
    @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd6, "hpm S/E out-range stops");
    // TME=11（保留）恒 0
    wr(CSR_MHPMCR, (64'd1 << 63) | (64'd3 << 0), PRV_M);  // TS=1, TME=11
    i_retire_pc = 64'h60;
    for (int i = 0; i < 2; i++) begin
      @(negedge clk); i_evt_pulse = 64'h2; @(posedge clk);
    end
    @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd6, "hpm TME=11 never counts");
    // 复位 TME 与触发寄存器，恢复 TME=00
    wr(CSR_MHPMCR, 64'd0, PRV_M);
    wr(CSR_MHPMSR, 64'd0, PRV_M);
    wr(CSR_MHPMER, 64'd0, PRV_M);
    i_retire_pc = 64'h0;
    // PMD：PMDM=1 时 M 态停（i_prv=M），PMDS=1 时 S 态停
    wr(CSR_MHPMCR, (64'd1 << 13), PRV_M);   // PMDM
    for (int i = 0; i < 2; i++) begin
      @(negedge clk); i_evt_pulse = 64'h2; @(posedge clk);
    end
    @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd6, "hpm PMDM stops M-mode count");
    wr(CSR_MHPMCR, (64'd1 << 11), PRV_M);   // PMDS
    wr(CSR_MHPMCOUNTER3, 64'd0, PRV_M);
    for (int i = 0; i < 2; i++) begin
      @(negedge clk); i_evt_pulse = 64'h2; @(posedge clk);
    end
    @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd2, "hpm PMDS: M still counts");
    wr(CSR_MHPMCR, 64'd0, PRV_M);
    wr(CSR_MHPMCOUNTER3, 64'd0, PRV_M);
    for (int i = 0; i < 2; i++) begin
      @(negedge clk); i_evt_pulse = 64'h2; @(posedge clk);
    end
    @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd2, "hpm no PMD counts again");
    // INH：mhpmevent3 MINH=1（bit62）在 M 态停
    wr(CSR_MHPMEVENT3, (64'd1 << 62) | 64'd1, PRV_M);
    wr(CSR_MHPMCOUNTER3, 64'd0, PRV_M);
    for (int i = 0; i < 2; i++) begin
      @(negedge clk); i_evt_pulse = 64'h2; @(posedge clk);
    end
    @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd0, "hpm MINH stops M count");
    wr(CSR_MHPMEVENT3, 64'd1, PRV_M);        // 清 MINH
    // 事件号 [7:6] 越界：0x41（bit6=1）超总线宽度 ⇒ 不计数
    wr(CSR_MHPMCOUNTER3, 64'd0, PRV_M);
    wr(CSR_MHPMEVENT3, 64'h41, PRV_M);
    for (int i = 0; i < 2; i++) begin
      @(negedge clk); i_evt_pulse = 64'h2; @(posedge clk);
    end
    @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    check_rd(CSR_MHPMCOUNTER3, PRV_M, 64'd0, "hpm evt 0x41 out of bus width");
    wr(CSR_MHPMEVENT3, 64'd1, PRV_M);
    wr(CSR_MHPMCOUNTER3, 64'd0, PRV_M);

    // S 视图 PMU 族：SCE 门控
    check_ill(CSR_SHPMCR, PRV_S, CSR_NOP, 64'd0, 1'b1, "shpmcr illegal w/o SCE");
    wr(CSR_MHPMCR, (64'd1 << 62), PRV_M);    // SCE=1
    check_ill(CSR_SHPMCR, PRV_S, CSR_NOP, 64'd0, 1'b0, "shpmcr legal with SCE");
    wr(CSR_SHPMCR, (64'd1 << 13) | 64'd3, PRV_S);  // PMDM + TME=11（S 视图写）
    check_rd(CSR_SHPMCR, PRV_S, (64'd1 << 13) | 64'd3, "shpmcr S write/read");
    // SCE(62) 不被 S 视图写覆盖（SHPMCR_WMASK 不含 bit62），读回需带上
    check_rd(CSR_MHPMCR, PRV_M, (64'd1 << 13) | 64'd3 | (64'd1 << 62),
             "mhpmcr sees S-view PMDM/TME");
    wr(CSR_SHPMSR, 64'hAA, PRV_S);
    check_rd(CSR_SHPMSR, PRV_S, 64'hAA, "shpmsr S write");
    wr(CSR_SHPMER, 64'hBB, PRV_S);
    check_rd(CSR_SHPMER, PRV_S, 64'hBB, "shpmer S write");
    check_rd(CSR_MHPMSR, PRV_M, 64'hAA, "mhpmsr = shpmsr storage");
    check_rd(CSR_MHPMER, PRV_M, 64'hBB, "mhpmer = shpmer storage");
    // scountinhibit：S 视图读 mcountinhibit 同一存储
    wr(CSR_MCOUNTINHIBIT, 64'h7FD, PRV_M);
    check_rd(CSR_SCOUNTINHIBIT, PRV_S, 64'h7FD, "scountinhibit S view = mcountinhibit");
    wr(CSR_SCOUNTINHIBIT, 64'h1, PRV_S);     // S 视图写 bit0
    check_rd(CSR_MCOUNTINHIBIT, PRV_M, 64'h1, "scountinhibit S write hits storage");
    wr(CSR_MCOUNTINHIBIT, 64'd0, PRV_M);
    // shint/shint2 寄存器面
    wr(CSR_SHINT, 64'h1234, PRV_S);
    check_rd(CSR_SHINT, PRV_S, 64'h1234, "shint S write/read");
    wr(CSR_SHINT2, 64'h5678, PRV_S);
    check_rd(CSR_SHINT2, PRV_S, 64'h5678, "shint2 S write/read");
    // 复位 mhpmcr 的 TME（S 视图写过 TME=11），并恢复门控
    wr(CSR_MHPMCR, 64'd0, PRV_M);
    wr(CSR_MHPMSR, 64'd0, PRV_M);
    wr(CSR_MHPMER, 64'd0, PRV_M);

    // mhpmevent0/2（0x7E0/0x7E1）：OFINT 门控 + 计数
    check_ill(CSR_MHPMEVENT0, PRV_M, CSR_RW, 64'd0, 1'b0, "mhpmevent0 write no trap");
    check_rd(CSR_MHPMEVENT0, PRV_M, 64'd0, "mhpmevent0 reads 0 (OFINT=0)");
    check_rd(CSR_MHPMEVENT2, PRV_M, 64'd0, "mhpmevent2 reads 0 (OFINT=0)");
    // 打开 OFINT
    wr(CSR_MXSTATUS, 64'h100, PRV_M);        // MX_OFINT(bit8)
    wr(CSR_MHPMEVENT0, (64'd1 << 61), PRV_M); // SINH=1
    check_rd(CSR_MHPMEVENT0, PRV_M, 64'h2000_0000_0000_0000, "mhpmevent0 read back");
    // mcycle 在 S 态被 SINH 停（i_prv=S, OFINT=1）。冻结 mcycle 写 0，i_prv=S
    // 连打 3 拍仍停；清 SINH 后解冻再连打 3 拍应 +3。
    wr(CSR_MCOUNTINHIBIT, 64'h1, PRV_M);      // 冻结 mcycle 便于精确比较
    wr(CSR_MCYCLE, 64'd0, PRV_M);
    wr(CSR_MCOUNTEREN, 64'h7, PRV_M);
    i_prv = PRV_S;
    repeat (3) @(posedge clk);                // 冻结期内 i_prv=S，mcycle 不动
    i_prv = PRV_M;
    check_rd(CSR_MCYCLE, PRV_M, 64'd0, "mcycle stopped by SINH in S");
    wr(CSR_MHPMEVENT0, 64'd0, PRV_M);        // 清 SINH
    // 解冻后从 mcycle 当前值数 3 拍增量（写 0 的解仿拍会 +1，用基线消除）
    wr(CSR_MCOUNTINHIBIT, 64'd0, PRV_M);
    base_cnt = dut.mcycle_q;
    repeat (3) @(posedge clk);
    check_rd(CSR_MCYCLE, PRV_M, base_cnt + 64'd3, "mcycle counts after SINH clear");
    // instret 的 INH（mhpmevent2）与 OF
    wr(CSR_MHPMEVENT2, 64'h4000_0000_0000_0000, PRV_M);  // MINH(bit62)
    wr(CSR_MCOUNTINHIBIT, 64'h4, PRV_M);      // 冻结 minstret 便于精确比较
    wr(CSR_MINSTRET, 64'd0, PRV_M);
    i_retire_valid = 1'b1; i_retire_num = 3'd1;
    repeat (3) @(posedge clk);                // 冻结期内被 MINH 停
    i_retire_valid = 1'b0; i_retire_num = 3'd0;
    check_rd(CSR_MINSTRET, PRV_M, 64'd0, "minstret stopped by MINH in M");
    wr(CSR_MHPMEVENT2, 64'd0, PRV_M);
    wr(CSR_MCOUNTINHIBIT, 64'd0, PRV_M);
    base_cnt = dut.minstret_q;
    // 末拍落存延迟由 repeat(4) 的第 4 拍吸收（负沿采样的最后一拍 NBA 不生效）
    i_retire_valid = 1'b1; i_retire_num = 3'd1;
    #1;
    repeat (4) @(posedge clk);   // 第 4 拍吸收最后一拍的落存延迟
    i_retire_valid = 1'b0; i_retire_num = 3'd0;
    check_rd(CSR_MINSTRET, PRV_M, base_cnt + 64'd3, "minstret counts after MINH clear");
    // scountovf：mhpmevent0/2 的 OF 映射到 bit0/bit2（mcounteren 逐位门控）
    wr(CSR_MHPMEVENT0, 64'h8000_0000_0000_0000, PRV_M);  // OF=1（cycle）
    wr(CSR_MHPMEVENT2, 64'h8000_0000_0000_0000, PRV_M);  // OF=1（instret）
    wr(CSR_MCOUNTEREN, 64'h5, PRV_M);         // bit0|bit2
    check_rd(CSR_SCOUNTOVF, PRV_M, 64'h5, "scountovf CY/IR from mhpmevent0/2");
    wr(CSR_MHPMEVENT0, 64'd0, PRV_M);
    wr(CSR_MHPMEVENT2, 64'd0, PRV_M);
    check_rd(CSR_SCOUNTOVF, PRV_M, 64'd0, "scountovf cleared");
    // 复位 mcounteren 与 mxstatus（恢复干净状态给后续段落）
    wr(CSR_MCOUNTEREN, 64'h0, PRV_M);
    wr(CSR_MXSTATUS, 64'd0, PRV_M);
    wr(CSR_MCYCLE, 64'd0, PRV_M);
    wr(CSR_MINSTRET, 64'd0, PRV_M);

    // ---- menvcfg / senvcfg：独立存储 + menvcfg 独有位（STCE/PBMTE/ADUE）--
    check_rd(CSR_MENVCFG, PRV_M, 64'd0, "menvcfg reset 0 (ADUE=0)");
    chk(o_menvcfg == 64'd0, "o_menvcfg reset 0");
    // M-08：menvcfg.ADUE(61) 可写/可读，并出现在导出端口（PTW i_menvcfg_adue）
    wr(CSR_MENVCFG, 64'd1 << ME_ADUE, PRV_M);
    check_rd(CSR_MENVCFG, PRV_M, 64'd1 << ME_ADUE, "menvcfg ADUE writable");
    chk(o_menvcfg[ME_ADUE], "o_menvcfg.ADUE drives PTW adue port");
    chk(o_menvcfg == (64'd1 << ME_ADUE), "o_menvcfg mirrors ADUE only");
    wr(CSR_MENVCFG, 64'd0, PRV_M);
    chk(!o_menvcfg[ME_ADUE], "ADUE clear disables PTW A/D update");
    wr(CSR_MENVCFG, 64'hC000_0000_0000_00F1, PRV_M);
    check_rd(CSR_MENVCFG, PRV_M, 64'hC000_0000_0000_00F1, "menvcfg mask");
    wr(CSR_MENVCFG, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    check_rd(CSR_MENVCFG, PRV_M, 64'hE000_0000_0000_00F1,
             "menvcfg mask STCE|PBMTE|ADUE|CBZE|CBCFE|CBIE|FIOM");
    chk(o_menvcfg[ME_ADUE] && o_menvcfg[ME_PBMTE] && o_menvcfg[ME_STCE],
        "menvcfg exports ADUE/PBMTE/STCE");
    wr(CSR_MENVCFG, 64'hC000_0000_0000_00F1, PRV_M);
    // senvcfg 无 STCE/PBMTE/ADUE：S 写全 1 只留 FIOM/CBIE/CBCFE/CBZE
    wr(CSR_SENVCFG, 64'hFFFF_FFFF_FFFF_FFFF, PRV_S);
    check_rd(CSR_SENVCFG, PRV_S, 64'h0000_0000_0000_00F1,
             "senvcfg mask (no ADUE/PBMTE/STCE)");
    check_rd(CSR_MENVCFG, PRV_M, 64'hC000_0000_0000_00F1,
             "S senvcfg write does not change menvcfg");
    chk(!o_menvcfg[ME_ADUE], "senvcfg cannot alias menvcfg.ADUE");
    wr(CSR_SENVCFG, 64'd0, PRV_S);
    check_rd(CSR_SENVCFG, PRV_S, 64'd0, "senvcfg cleared independently");
    check_rd(CSR_MENVCFG, PRV_M, 64'hC000_0000_0000_00F1, "menvcfg still intact");
    check_ill(CSR_SENVCFG, PRV_U, CSR_NOP, 64'd0, 1'b1, "U cannot read senvcfg");
    check_ill(CSR_MENVCFG, PRV_S, CSR_NOP, 64'd0, 1'b1, "S cannot read menvcfg");

    // OF 已 1 时再次溢出：只回绕、不重复上报
    wr(CSR_MHPMCOUNTER3, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    @(negedge clk); i_evt_pulse = 64'h2; #1;
    chk(o_lcofi, "second overflow sets OF");
    @(posedge clk); @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    wr(CSR_MHPMCOUNTER3, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    @(negedge clk); i_evt_pulse = 64'h2; #1;
    chk(!o_lcofi, "OF already set: no re-report");
    @(posedge clk); @(negedge clk); i_evt_pulse = 64'd0; @(posedge clk); #1;
    wr(CSR_MHPMEVENT3, 64'h1, PRV_M);

    // ---------------- mxstatus ----------------------------------------
    wr(CSR_MXSTATUS, 64'h0, PRV_M);
    check_rd(CSR_MXSTATUS, PRV_M, 64'hC080_0000, "mxstatus ZKTE RO / MM cleared");
    wr(CSR_MXSTATUS, 64'h0000_0000_0140_0000, PRV_M);   // COPINSTEE|CUST_ISA_EE both 1
    check_rd(CSR_MXSTATUS, PRV_M, 64'hC080_0000, "COPINSTEE/CUST_ISA_EE both set -> keep");
    wr(CSR_MXSTATUS, 64'h0000_0000_0100_0000, PRV_M);   // COPINSTEE only
    rd(CSR_MXSTATUS, PRV_M);
    chk(last_rdata[24] && !last_rdata[22], "COPINSTEE writable alone");
    wr(CSR_MXSTATUS, 64'h0000_0000_0000_8000, PRV_M);   // MM=1
    rd(CSR_MXSTATUS, PRV_M);
    chk(last_rdata[15], "mxstatus.MM writable");
    wr(CSR_MHINT, 64'hFFFF_FFFF_FFFF_FFFF, PRV_M);
    rd(CSR_MHINT, PRV_M);
    chk(last_rdata == 64'h0000_0000_0008_612D, "mhint WARL mask (bit0 LPE writable)");

    // ---------------- trap / xret 更新 ---------------------------------
    wr(CSR_MSTATUS, 64'h0000_0000_0000_1888, PRV_M);   // MIE|MPIE|MPP=3
    @(negedge clk);
    i_trap_valid = 1'b1; i_trap_intr = 1'b0; i_trap_to_s = 1'b0;
    i_trap_cause = 5'd13; i_trap_tval = 64'h4000_0000;
    i_trap_pc = {VA_W{1'b1}}; i_prv = PRV_S;
    @(posedge clk); #1;
    @(negedge clk); i_trap_valid = 1'b0; @(posedge clk); #1;
    chk(o_mepc[0] == 1'b0 && o_mepc[VA_W-1:1] == {(VA_W-1){1'b1}}, "trap mepc aligned");
    chk(o_mcause == 64'd13, "trap mcause");
    chk(o_mtval == 64'h4000_0000, "trap mtval");
    chk(o_mstatus[7] == 1'b1 && o_mstatus[3] == 1'b0, "MPIE <- MIE, MIE cleared");
    chk(o_mstatus[12:11] == 2'b01, "MPP <- S(pre-trap priv)");

    // 委托到 S（先置 SIE=1 便于观察 SPIE<-SIE）
    wr(CSR_MSTATUS, 64'h0000_0000_0000_0002, PRV_M);
    @(negedge clk);
    i_trap_valid = 1'b1; i_trap_intr = 1'b1; i_trap_to_s = 1'b1;
    i_trap_cause = 5'd5; i_trap_tval = 64'hDEAD;
    i_trap_pc = 39'h8000_0101; i_prv = PRV_S;
    @(posedge clk); #1;
    @(negedge clk); i_trap_valid = 1'b0; @(posedge clk); #1;
    chk(o_sepc == 64'h8000_0100, "S trap sepc aligned");
    chk(o_scause == {1'b1, 58'd0, 5'd5}, "S trap scause interrupt");
    chk(o_stval == 64'hDEAD, "S trap stval");
    chk(o_mstatus[5] == 1'b1 && o_mstatus[1] == 1'b0, "S trap SPIE<-SIE, SIE=0");
    chk(o_mstatus[8] == 1'b1, "S trap SPP <- 1");

    // ---- B-23 / I-226：trap entry **不改** mstatus.MPRV（进 M 与进 S 都保留）----
    // 期望值来源：Priv 1.10 §3.1.6.1（riscv-isa-manual tag riscv-priv-1.10，
    //   src/machine.tex:521-525）——「a trap is taken from privilege mode y into
    //   privilege mode x ⇒ xPIE←xIE、xIE←0、xPP←y」：trap entry 只写这三个字段，
    //   MPRV 不在其中；§3.1.6.1 的 MPRV 段（同文件 :616-621）只讲「按 MPP 翻译」，
    //   亦不提 trap 清零。Priv 1.12 §3.1.6.1 明确同一口径（"If y≠M, xRET also
    //   sets MPRV=0" —— 只在 xRET 且目标 ≠ M 时清）。
    // @spec-ref spec/ip/csr.md §mstatus 行（I-226）；spec/ip/exceptions.md U-E11；
    //   Sail refs/sail-riscv/model/sys/sys_control.sail trap_handler_inner 的 M 分支
    //   （只写 MPIE/MIE/MPP/MPV/GVA，不写 MPRV）。
    // 负向保护：negative_mode 把期望翻成 0 —— 等价于「将来有人把 MPRV 在 trap 时
    //   清零」的 RTL 回归，此时本 TB 正向必红（反向自检见 run.sh --negative）。
    wr(CSR_MSTATUS, (64'd1 << MS_MPRV) | (64'd1 << MS_MPP_L) | (64'd1 << MS_MIE), PRV_M);
    chk(o_mstatus[MS_MPRV], "MPRV set before trap");
    @(negedge clk);
    i_trap_valid = 1'b1; i_trap_intr = 1'b1; i_trap_to_s = 1'b0;
    i_trap_cause = 5'(IRQ_MTI); i_trap_tval = 64'd0;
    i_trap_pc = 39'h8000_2004; i_prv = PRV_S;
    @(posedge clk); #1;
    @(negedge clk); i_trap_valid = 1'b0; @(posedge clk); #1;
    chk(o_mstatus[MS_MPRV] == !negative_mode, "trap into M keeps MPRV (I-226)");
    // 从 CSR 读口再验一次：断言寄存器落库值，不依赖 o_mstatus 调试导出
    rd(CSR_MSTATUS, PRV_M);
    chk(last_rdata[MS_MPRV] == !negative_mode, "trap into M keeps MPRV (mstatus readback)");
    chk(o_mstatus[MS_MPP_L+:2] == 2'b01, "MPP <- S, MPRV unaffected");
    wr(CSR_MSTATUS, (64'd1 << MS_MPRV) | (64'd1 << MS_MPP_L) | (64'd1 << MS_SIE), PRV_M);
    @(negedge clk);
    i_trap_valid = 1'b1; i_trap_intr = 1'b1; i_trap_to_s = 1'b1;
    i_trap_cause = 5'(IRQ_SEI); i_trap_tval = 64'd0;
    i_trap_pc = 39'h8000_3004; i_prv = PRV_S;
    @(posedge clk); #1;
    @(negedge clk); i_trap_valid = 1'b0; @(posedge clk); #1;
    chk(o_mstatus[MS_MPRV] == 1'b1, "trap into S keeps MPRV");

    // mret 语义（直接驱动 xret 事件）
    wr(CSR_MSTATUS, 64'h0000_0000_0000_1880, PRV_M);   // MPIE=1, MPP=3, MIE=0
    @(negedge clk); i_xret_valid = 1'b1; i_xret_sret = 1'b0; @(posedge clk);
    @(negedge clk); i_xret_valid = 1'b0; @(posedge clk); #1;
    chk(o_mstatus[3] == 1'b1, "mret MIE <- MPIE");
    chk(o_mstatus[7] == 1'b1, "mret MPIE <- 1");
    chk(o_mstatus[12:11] == 2'b00, "mret MPP <- U");
    // I-226 的另一半：xRET 只在**目标特权 y != M** 时清 MPRV
    // @spec-ref Priv 1.12 §3.1.6.1「If y≠M, xRET also sets MPRV=0」（Priv 1.10
    //   §3.1.6.1 的 xRET 段 :543-546 只说 xPIE/xPP 动作，未要求清；实现取 1.12
    //   的显式口径）；spec/ip/csr.md §mstatus 行（I-226）。
    //   mret，MPP=M ⇒ y=M ⇒ MPRV 必须保留。
    wr(CSR_MSTATUS, 64'h0000_0000_0000_1880 | (64'd1 << MS_MPRV), PRV_M);  // MPP=M, MPRV=1
    @(negedge clk); i_xret_valid = 1'b1; i_xret_sret = 1'b0; @(posedge clk);
    @(negedge clk); i_xret_valid = 1'b0; @(posedge clk); #1;
    chk(o_mstatus[MS_MPRV] == 1'b1, "mret to M keeps MPRV");
    //   mret，MPP=S ⇒ y=S ⇒ MPRV 清 0，MPP 回 U。
    wr(CSR_MSTATUS, (64'd1 << MS_MPRV) | (64'd1 << MS_MPP_L) | (64'd1 << MS_MPIE), PRV_M);
    @(negedge clk); i_xret_valid = 1'b1; i_xret_sret = 1'b0; @(posedge clk);
    @(negedge clk); i_xret_valid = 1'b0; @(posedge clk); #1;
    chk(o_mstatus[MS_MPRV] == 1'b0, "mret to S clears MPRV");
    chk(o_mstatus[MS_MPP_L+:2] == 2'b00, "mret MPP <- U");
    // sret
    wr(CSR_MSTATUS, 64'h0000_0000_0000_0022, PRV_M);   // SPIE=1, SPP=0
    @(negedge clk); i_xret_valid = 1'b1; i_xret_sret = 1'b1; @(posedge clk);
    @(negedge clk); i_xret_valid = 1'b0; @(posedge clk); #1;
    chk(o_mstatus[1] == 1'b1 && o_mstatus[5] == 1'b1, "sret SIE<-SPIE, SPIE<-1");
    chk(o_mstatus[8] == 1'b0, "sret SPP cleared");

    // ---------------- 中断仲裁 ----------------------------------------
    wr(CSR_MSTATUS, 64'h0000_0000_0000_0008, PRV_M);   // MIE=1, MPP=S
    wr(CSR_MIE, 64'h0000_0000_0000_0AAA, PRV_M);       // MSI|MTI|SEI|MEI
    @(negedge clk); i_irq_src = (17'd1 << IRQ_MEI) | (17'd1 << IRQ_MTI); #1;
    chk(o_irq_valid && o_irq_code == 5'(IRQ_MEI), "MEI priority over MTI");
    i_irq_src = (17'd1 << IRQ_MTI); #1;
    chk(o_irq_valid && o_irq_code == 5'(IRQ_MTI), "MTI alone");
    i_irq_src = '0;
    i_prv = PRV_M;
    @(posedge clk);

    // 降级后 S 态响应
    wr(CSR_MIDELEG, 64'h0000_0000_0000_0200, PRV_M);   // SEI
    wr(CSR_MSTATUS, 64'h0000_0000_0000_0002, PRV_M);   // MIE=0, SIE=1
    i_prv = PRV_S;
    @(negedge clk); i_irq_src = (17'd1 << IRQ_SEI); #1;
    chk(o_irq_valid && o_irq_to_s && o_irq_code == 5'(IRQ_SEI), "delegated SEI to S");
    i_irq_src = '0; i_prv = PRV_M;
    @(posedge clk);

    // ---- B-17：目标特权模式响应矩阵（ISA priv §3.1.9）------------------
    // (a) 具名用例：M 态 MIE=0/SIE=1，已委托 SEI 待决 → 不得响应
    wr(CSR_MIDELEG, 64'h0000_0000_0000_0200, PRV_M);   // SEI 委托
    wr(CSR_MIE, 64'h0000_0000_0000_0A00, PRV_M);       // SEI|MEI 使能
    wr(CSR_MSTATUS, 64'd1 << MS_SIE, PRV_M);           // MIE=0, SIE=1
    i_prv = PRV_M;
    @(negedge clk); i_irq_src = 17'd1 << IRQ_SEI; #1;
    chk(!o_irq_valid, "M-mode MIE=0: delegated SEI not taken");
    chk(!o_irq_to_s, "M-mode: delegated SEI never targets S");
    i_prv = PRV_S; #1;
    chk(o_irq_valid && o_irq_to_s && (o_irq_code == 5'(IRQ_SEI)),
        "S-mode SIE=1: delegated SEI traps to S");
    // S 态 MIE=0：未委托 MEI 仍须进 M（目标 M 不看 MIE）
    i_irq_src = 17'd1 << IRQ_MEI; #1;
    chk(o_irq_valid && !o_irq_to_s && (o_irq_code == 5'(IRQ_MEI)),
        "S-mode MIE=0: non-delegated MEI traps to M");
    // U 态 SIE=0：已委托 SEI 仍须进 S（目标 S 不看 SIE）
    i_prv = PRV_U; i_irq_src = 17'd1 << IRQ_SEI; #1;
    chk(o_irq_valid && o_irq_to_s && (o_irq_code == 5'(IRQ_SEI)),
        "U-mode SIE=0: delegated SEI traps to S");
    // M 态 MIE=1：已委托 SEI 仍不响应；未委托 SEI 才进 M
    wr(CSR_MSTATUS, 64'd1 << MS_MIE, PRV_M);
    i_prv = PRV_M; i_irq_src = 17'd1 << IRQ_SEI; #1;
    chk(!o_irq_valid, "M-mode MIE=1: delegated SEI still not taken");
    wr(CSR_MIDELEG, 64'd0, PRV_M);
    @(negedge clk); i_irq_src = 17'd1 << IRQ_SEI; #1;
    chk(o_irq_valid && !o_irq_to_s && (o_irq_code == 5'(IRQ_SEI)),
        "M-mode MIE=1: non-delegated SEI traps to M");
    // 优先级：M 目标项先于 S 目标项
    wr(CSR_MIDELEG, 64'h0000_0000_0000_0200, PRV_M);   // SEI 委托
    wr(CSR_MSTATUS, (64'd1 << MS_MIE) | (64'd1 << MS_SIE), PRV_M);
    i_prv = PRV_S; i_irq_src = (17'd1 << IRQ_MEI) | (17'd1 << IRQ_SEI); #1;
    chk(o_irq_valid && !o_irq_to_s && (o_irq_code == 5'(IRQ_MEI)),
        "S-mode: non-delegated MEI beats delegated SEI");
    i_prv = PRV_U; #1;
    chk(o_irq_valid && !o_irq_to_s && (o_irq_code == 5'(IRQ_MEI)),
        "U-mode: M-target MEI beats S-target SEI");
    // 组内次序：SSI 先于 STI（均委托、SIE=1）
    wr(CSR_MIDELEG, 64'h0000_0000_0000_0022, PRV_M);   // SSI|STI
    wr(CSR_MIE, 64'h0000_0000_0000_0222, PRV_M);
    wr(CSR_MSTATUS, 64'd1 << MS_SIE, PRV_M);
    i_prv = PRV_S; i_irq_src = (17'd1 << IRQ_SSI) | (17'd1 << IRQ_STI); #1;
    chk(o_irq_valid && o_irq_to_s && (o_irq_code == 5'(IRQ_SSI)),
        "S-mode: SSI priority over STI");
    i_irq_src = '0;
    @(posedge clk);

    // (b) 全矩阵：8 源 × 3 特权 × {MIE,SIE} × 未委托/已委托
    wr(CSR_MIE, 64'h0000_0000_0001_2AAA, PRV_M);
    for (int dg = 0; dg < 2; dg++) begin
      wr(CSR_MIDELEG, (dg != 0) ? 64'h0000_0000_0001_2222 : 64'd0, PRV_M);
      for (int ci = 0; ci < 8; ci++) begin
        for (int pi = 0; pi < 3; pi++) begin
          for (int ei = 0; ei < 4; ei++) begin
            int code;
            logic [1:0] prv;
            code = irq_code_of(ci);
            prv  = (pi == 0) ? PRV_M : (pi == 1) ? PRV_S : PRV_U;
            irq_probe(prv, ei[1], ei[0], code,
                      (dg != 0) && irq_delegatable(code));
          end
        end
      end
    end
    i_prv = PRV_M;

    // ---------------- 调试模式 CSR（phase 2 并入 u_dbg_csr）----------------
    // 复位值：dcsr = xdebugver(4@bit28) + 其余 0；dpc/dscratch0-1 = 0。
    // 四笔只在 Debug Mode 可访问 ⇒ 读值检查必须在 dbg_access 里做。
    dbg_check_rd(CSR_DCSR, 64'h0000_0000_4000_0000, "dcsr reset (xdebugver=4)");
    dbg_check_rd(CSR_DPC, 64'd0, "dpc reset");
    dbg_check_rd(CSR_DSCRATCH0, 64'd0, "dscratch0 reset");
    dbg_check_rd(CSR_DSCRATCH1, 64'd0, "dscratch1 reset");
    chk(o_dcsr == 64'h0000_0000_4000_0000, "o_dcsr mirrors dcsr");
    chk(o_dbg_prv == PRV_U, "dcsr.prv reset = U");
    chk(!o_dbg_step && !o_dbg_stepie && !o_dbg_stopcount && !o_dbg_mprven,
        "dcsr control bits reset 0");
    chk(!o_ebreak_en, "ebreak-to-debug off at reset");

    // 地址认领：0x7B0–0x7B3 认领（o_csr_hit=1）；0x7B4 未实现（ILL_UNIMPL）
    for (int ai = 0; ai < 4; ai++) begin
      logic [11:0] a;
      a = (ai == 0) ? CSR_DCSR : (ai == 1) ? CSR_DPC :
          (ai == 2) ? CSR_DSCRATCH0 : CSR_DSCRATCH1;
      dbg_access(a, CSR_NOP, 64'd0, PRV_M);
      chk(last_hit && !last_ill, $sformatf("debug CSR 0x%0h claimed in debug mode", a));
      access(a, CSR_NOP, 64'd0, PRV_M);         // 非调试模式
      chk(last_hit && last_ill, $sformatf("debug CSR 0x%0h still claimed outside debug", a));
    end
    access(12'h7B4, CSR_NOP, 64'd0, PRV_M, 1'b0, 1'b1);
    chk(last_ill && (last_kind == ILL_UNIMPL), "0x7B4 unimplemented (ILL_UNIMPL)");
    chk(!last_hit, "0x7B4 not claimed");
    access(12'h7B4, CSR_RW, 64'd0, PRV_M, 1'b0, 1'b1);
    chk(last_ill && (last_kind == ILL_UNIMPL), "0x7B4 write unimplemented");

    // 非调试模式：四笔 × M/S/U 读写一律 ILL_PRIV（不静默读 0），且状态不变
    for (int pi = 0; pi < 3; pi++) begin
      logic [1:0] pv;
      pv = (pi == 0) ? PRV_M : (pi == 1) ? PRV_S : PRV_U;
      for (int ai = 0; ai < 4; ai++) begin
        logic [11:0] a;
        a = (ai == 0) ? CSR_DCSR : (ai == 1) ? CSR_DPC :
            (ai == 2) ? CSR_DSCRATCH0 : CSR_DSCRATCH1;
        access(a, CSR_RW, 64'hFFFF_FFFF_FFFF_FFFF, pv);
        chk(last_ill && (last_kind == ILL_PRIV),
            $sformatf("non-debug write 0x%0h prv=%0d illegal", a, pv));
        access(a, CSR_NOP, 64'd0, pv);
        chk(last_ill && (last_kind == ILL_PRIV),
            $sformatf("non-debug read 0x%0h prv=%0d illegal", a, pv));
      end
    end
    dbg_check_rd(CSR_DCSR, 64'h0000_0000_4000_0000, "dcsr unchanged by illegal writes");
    dbg_check_rd(CSR_DPC, 64'd0, "dpc unchanged by illegal writes");
    dbg_check_rd(CSR_DSCRATCH0, 64'd0, "dscratch0 unchanged by illegal writes");
    dbg_check_rd(CSR_DSCRATCH1, 64'd0, "dscratch1 unchanged by illegal writes");

    // dcsr 可写字段：ebreakm/ebreaks/ebreaku/stepie/stopcount/stoptime/cause/
    // mprven/step/prv；xdebugver(RO=4) 与 nmip(bit3) 写忽略（非非法）
    dbg_wr(CSR_DCSR, 64'hFFFF_FFFF_FFFF_FFFF);
    dbg_check_rd(CSR_DCSR, 64'h0000_0000_4000_BFD7, "dcsr write mask (all-ones -> 0xBFD7)");
    chk(o_dbg_step && o_dbg_stepie && o_dbg_stopcount && o_dbg_mprven,
        "o_dbg_step/stepie/stopcount/mprven mirror dcsr");
    chk(o_dbg_prv == 2'b11, "dcsr.prv = M after all-ones write");

    // prv WARL：保留编码 2 收敛到 3（Debug 0.13.2 §4.1）
    dbg_wr(CSR_DCSR, 64'd2);
    dbg_check_rd(CSR_DCSR, 64'h0000_0000_4000_0003, "dcsr.prv WARL 2->3");
    dbg_wr(CSR_DCSR, 64'd1);
    dbg_check_rd(CSR_DCSR, 64'h0000_0000_4000_0001, "dcsr.prv S writable");
    dbg_wr(CSR_DCSR, 64'd0);
    dbg_check_rd(CSR_DCSR, 64'h0000_0000_4000_0000, "dcsr writable bits clear");
    // cause[8:6] 可写（软件可读回进入原因；进入调试时才被硬件改写）
    dbg_wr(CSR_DCSR, 64'h0000_0000_0000_01C0);
    dbg_check_rd(CSR_DCSR, 64'h0000_0000_4000_01C0, "dcsr.cause[8:6] writable");
    dbg_wr(CSR_DCSR, 64'd0);

    // csrrs/csrrc 的合并基值是**当前读值**（与 openpif_csr 同口径）
    dbg_access(CSR_DCSR, CSR_RS, (64'd1 << DC_EBREAKM) | (64'd1 << DC_STEP), PRV_M);
    dbg_check_rd(CSR_DCSR, 64'h0000_0000_4000_8004, "csrrs merges dcsr read value");
    dbg_access(CSR_DCSR, CSR_RC, (64'd1 << DC_STEP), PRV_M);
    dbg_check_rd(CSR_DCSR, 64'h0000_0000_4000_8000, "csrrc clears dcsr bit");
    // csrrw rd=x0：读口抑制、写照样生效
    dbg_access(CSR_DCSR, CSR_RW, 64'd0, PRV_M, 1'b1);
    chk(last_rdata == 64'd0, "csrrw x0 suppresses dcsr read");
    dbg_check_rd(CSR_DCSR, 64'h0000_0000_4000_0000, "csrrw x0 still writes dcsr");

    // dpc：bit0 恒 0、bit1 可写（C 扩展已实现）
    dbg_wr(CSR_DPC, 64'h1234_5678_9ABC_DEFB);
    dbg_check_rd(CSR_DPC, 64'h1234_5678_9ABC_DEFA, "dpc bit0 WARL / bit1 writable");
    chk(o_dpc == 64'h1234_5678_9ABC_DEFA, "o_dpc mirrors dpc");

    // dscratch0/1：全宽 RW 且互不影响
    dbg_wr(CSR_DSCRATCH0, 64'hA5A5_5A5A_0123_4567);
    dbg_wr(CSR_DSCRATCH1, 64'h0123_4567_89AB_CDEF);
    dbg_check_rd(CSR_DSCRATCH0, 64'hA5A5_5A5A_0123_4567, "dscratch0 round-trip");
    dbg_check_rd(CSR_DSCRATCH1, 64'h0123_4567_89AB_CDEF, "dscratch1 round-trip");
    chk(o_dscratch0 == 64'hA5A5_5A5A_0123_4567, "o_dscratch0 mirrors storage");
    chk(o_dscratch1 == 64'h0123_4567_89AB_CDEF, "o_dscratch1 mirrors storage");

    // ---- 进入调试（i_dbg_entry）：写 dcsr.cause/prv 与 dpc ----------------
    // 进入调试**不**写 mepc/mcause（ebreak 走调试入口不是异常）
    wr(CSR_MEPC, 64'h1234, PRV_M);
    wr(CSR_MCAUSE, 64'hB, PRV_M);
    dbg_wr(CSR_DCSR, 64'd0);
    dbg_enter(4'd2, 'h1004, PRV_S);              // trigger，S 态进入
    dbg_check_rd(CSR_DCSR, 64'h0000_0000_4000_0081, "dcsr cause=trigger(2) / prv=S");
    dbg_check_rd(CSR_DPC, 64'h1004, "dpc = entry pc");
    check_rd(CSR_MEPC, PRV_M, 64'h1234, "mepc untouched by debug entry");
    check_rd(CSR_MCAUSE, PRV_M, 64'hB, "mcause untouched by debug entry");
    // 异步 halt 的 hook 编码 8 在 dcsr 里记为 haltreq(3)；prv 保留编码 2 收敛到 3
    dbg_enter(4'd8, 'h2001, 2'b10);
    dbg_check_rd(CSR_DCSR, 64'h0000_0000_4000_00C3, "dcsr cause=haltreq(3) / prv 2->3");
    dbg_check_rd(CSR_DPC, 64'h2000, "dpc bit0 cleared on entry");
    // 进入调试优先于同拍提交写：只有 cause/prv/dpc 被改，提交的 ebreakm 等被丢弃
    @(negedge clk);
    i_commit_valid    = 1'b1;
    i_commit_addr     = CSR_DCSR;
    i_commit_op       = CSR_RW;
    i_commit_wdata    = 64'hFFFF_FFFF_FFFF_FFFF;
    i_prv             = PRV_M;
    i_dbg_mode        = 1'b1;
    i_dbg_entry       = 1'b1;
    i_dbg_entry_cause = 4'd4;                    // 单步进入
    i_dbg_entry_pc    = 'h8000;
    i_dbg_entry_prv   = PRV_M;
    @(posedge clk); #1;
    @(negedge clk);
    i_commit_valid = 1'b0;
    i_commit_op    = CSR_NOP;
    i_dbg_entry    = 1'b0;
    i_dbg_mode     = 1'b0;
    @(posedge clk); #1;
    dbg_check_rd(CSR_DCSR, 64'h0000_0000_4000_0103, "debug entry beats same-cycle dcsr write");
    dbg_check_rd(CSR_DPC, 64'h8000, "dpc written by entering beat");
    // resethaltreq(5)
    dbg_enter(4'd5, 'h9000, PRV_M);
    dbg_check_rd(CSR_DCSR, 64'h0000_0000_4000_0143, "dcsr cause=resethaltreq(5)");
    // 非法的进入原因（0/6/7/9..15）触发断言；TB 不施加

    // ---- 状态导出：ebreak_en / 调试模式访存特权 ---------------------------
    dbg_wr(CSR_DCSR, 64'd1 << DC_EBREAKS);
    i_prv = PRV_S; #1;
    chk(o_ebreak_en, "ebreaks=1: S-mode ebreak enters debug");
    i_prv = PRV_M; #1;
    chk(!o_ebreak_en, "ebreakm=0: M-mode ebreak stays exception");
    i_prv = PRV_U; #1;
    chk(!o_ebreak_en, "ebreaku=0: U-mode ebreak stays exception");
    dbg_wr(CSR_DCSR, (64'd1 << DC_EBREAKM) | (64'd1 << DC_EBREAKS) | (64'd1 << DC_EBREAKU));
    i_prv = PRV_M; #1;
    chk(o_ebreak_en, "ebreakm=1: M-mode ebreak enters debug");
    // o_mem_prv：mprven & mstatus.MPRV ⇒ mstatus.MPP，否则 M（Debug 0.13.2 §4.1）
    chk(o_dbg_mem_prv == PRV_M, "no mprven: debug mem prv = M");
    dbg_wr(CSR_DCSR, 64'd1 << DC_MPRVEN);
    chk(o_dbg_mem_prv == PRV_M, "mprven=1 but MPRV=0: still M");
    i_dbg_mstatus = (64'd1 << MS_MPRV) | (64'd1 << MS_MPP_L);   // MPP=S
    #1;
    chk(o_dbg_mem_prv == PRV_S, "mprven&MPRV: debug mem prv = MPP");
    i_dbg_mstatus = 64'd0;
    #1;
    chk(o_dbg_mem_prv == PRV_M, "MPRV cleared: debug mem prv back to M");
    i_prv = PRV_M;
    dbg_wr(CSR_DCSR, 64'd0);

    // ---- Debug Mode 屏蔽中断（挂起照旧上报）-----------------------------
    wr(CSR_MSTATUS, 64'd1 << MS_MIE, PRV_M);
    wr(CSR_MIE, 64'h0000_0000_0000_0888, PRV_M);  // MEI|MTI|MSI
    i_prv = PRV_M;
    @(negedge clk);
    i_irq_src = 17'd1 << IRQ_MTI; #1;
    chk(o_irq_valid && (o_irq_code == 5'(IRQ_MTI)), "MTI taken before debug mode");
    i_dbg_mode = 1'b1; #1;
    chk(!o_irq_valid, "debug mode masks irq response");
    chk(o_irq_code == 5'd0, "debug mode clears irq code");
    chk(!o_irq_to_s, "debug mode never targets S");
    chk(o_irq_pending, "debug mode keeps pending visible");
    i_dbg_mode = 1'b0; #1;
    chk(o_irq_valid && (o_irq_code == 5'(IRQ_MTI)), "irq restored after leaving debug");
    i_irq_src = '0;
    @(posedge clk); #1;

    // ---------------- 结果 --------------------------------------------
    repeat (2) @(posedge clk);
    $display("TB csr: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors != 0) $fatal(1, "tb_csr failures");
    $finish;
  end

endmodule
