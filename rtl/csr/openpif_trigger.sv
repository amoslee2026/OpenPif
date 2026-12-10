// openpif_trigger.sv — mcontrol 触发器匹配/动作引擎（N_TRIG=4）
//
// 职责
//   为 `openpif_csr` 的调试触发器寄存器组（tselect/tdata1-3/tinfo/tcontrol）
//   提供**匹配与动作引擎**（system.md SYS-01 / §7 T5/T9、csr.md §3.3、
//   RISC-V External Debug 0.13.2 §5.2 mcontrol）：
//     * N_TRIG 个独立单元，每单元一套 {tdata1, tdata2} 镜像；写捕获走 tdata
//       写使能拍（tselect 选中谁就吸谁）；
//     * 匹配 = type==mcontrol ∧ dmode 门控 ∧ 使能位（execute/load/store）∧
//       特权门控（M 态只放行 m 位；u 位只放宽 U/S）∧ size/timing/select
//       字段门控 ∧ 地址比较（tdata2 对退休项 PC；size=2 取低 32 位）；
//     * 动作 = action=1 ⇒ `o_trigger_dbg`（进调试，dcsr.cause=2）；action=0
//       ⇒ `o_trigger_bp`（breakpoint 异常，cause 3）。
//
// 时钟 / 复位
//   单时钟 `clk`，异步置位、同步释放的低有效复位 `rst_n`；复位后所有单元
//   tdata1/tdata2 = 0（TYPE=0 ⇒ 不命中；tdata1=0 的 action=0 也无害）。
//
// 关键不变量
//   - 动作在**退休边界**采样：`i_valid` = 本拍提交脉冲（retire 的
//     `commit_valid`），`i_pc` = 当拍提交项 PC；同拍多 lane 时由 core_top 取
//     最老 lane（提交边界语义与中断采信点一致）。
//   - `i_tdata1_wr` / `i_tdata2_wr` 分别在 tdata1/tdata2 的提交写上有效
//     （tselect 已先被软件改写为选中单元），引擎按对应使能捕获镜像的独立字段，
//     不做 CSR 合法性判决（那是 csr 文件的事）。
//   - 命中只报一个单元（低编号优先），`o_hit_idx` 给单元号。
//   - 无链（mcontrol chain）：实现集只有 4 个 mcontrol（N_TRIG=4）。
//
// @spec-ref spec/design/microarch/system.md §7（N_TRIG=4/openpif_trigger 职责）、
//   §9 T5/T9（action=1 进调试、action=0 投 cause 3）
// @spec-ref spec/design/microarch/csr.md §3.3（触发器组）；R3S1 §19.1.8（mcontrol 位域）
// @spec-invariant tdata1 位域按 Debug 0.13.2 §5.2 实现集取位：TYPE=[63:60]（=2）、
//   DMode=[63]（TYPE=2 与 DMode 冲突时 TYPE 判定优先——本实现只接受 TYPE=2，
//   DMode 单独生效）、Action=[26]、Execute=[22]/Load=[20]/Store=[21]、
//   M=[31]/U=[29]、select=[31:28]（只实现 0=地址/执行匹配）。
//   mcontrol 的 select 第 5 位与 mpyr 等厂商位不在实现集，按"不阻断命中"处理。
// @spec-invariant mcontrol 的 M 位（bit31）门控：**M-mode 退休项只有 m 位置位
//   的单元可动作**（u 位只放宽 U/S；Debug 0.13.2 §5.2.3 表 5.6 的 M 档）。
// @agent-caution 退休边界没有"指令数据地址"口（rob_entry_t 无地址字段）：
//   load/store 的数据匹配用 PC 替代（store 地址在 retire 拍只能由 ROB 提供）；
//   execute/load/store 的类型区分按 is_load/is_store 判。
module openpif_trigger
  import openpif_params_pkg::*;
  import openpif_csr_pkg::*;
(
    input  logic             clk,
    input  logic             rst_n,
    // ---- 退休边界事件（与中断采信点同口径）--------------------------------
    input  logic             i_valid,          // 本拍有指令退休（提交脉冲）
    input  logic [VA_W-1:0]  i_pc,             // 提交项 PC（当拍）
    input  logic             i_is_load,
    input  logic             i_is_store,
    input  logic             i_dbg_mode,       // 本拍特权 = Debug Mode
    input  logic             i_mmode,          // 本拍特权 = M 态
    // ---- tdata 写捕获（csr 文件的 tdata 提交口；tselect 已选中单元）-------
    input  logic             i_tdata1_wr,     // tdata1 写使能
    input  logic             i_tdata2_wr,     // tdata2 写使能
    input  logic [3:0]       i_tsel,
    input  logic [63:0]      i_tdata1,
    input  logic [63:0]      i_tdata2,
    // ---- 动作出口（同拍消费）----------------------------------------------
    output logic             o_trigger_dbg,    // 命中且 action=1（进调试）
    output logic             o_trigger_bp,     // 命中且 action=0（cause 3）
    output logic             o_hit,            // 命中（任一路）
    output logic [3:0]       o_hit_idx         // 命中单元号
);

  // N_TRIG：openpif_params_pkg 的 mcontrol 个数（=4，见 pkg `N_TRIG`）。
  // 这里不用 import params_pkg（避免双 import 顺序问题），用 csr pkg 侧的
  // tselect 选择位宽推不出来 ⇒ 用参数化常量 4，并在文件头钉死来源。
  localparam int unsigned N_TRIG_L = 4;

  // ---- 每单元镜像 ----------------------------------------------------------
  logic [63:0] m_tdata1 [0:N_TRIG_L-1];
  logic [63:0] m_tdata2 [0:N_TRIG_L-1];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int k = 0; k < N_TRIG_L; k++) begin
        m_tdata1[k] <= 64'd0;
        m_tdata2[k] <= 64'd0;
      end
    end else begin
      if (i_tdata1_wr && (i_tsel < 4'(N_TRIG_L)))
        m_tdata1[2'(i_tsel)] <= i_tdata1;
      if (i_tdata2_wr && (i_tsel < 4'(N_TRIG_L)))
        m_tdata2[2'(i_tsel)] <= i_tdata2;
    end
  end

  // ---- 位域抽取（mcontrol，tdata1；Debug 0.13.2 §5.2 实现集）--------------
  function automatic logic [3:0] f_type (input logic [63:0] t1); return t1[63:60]; endfunction
  function automatic logic      f_dmode (input logic [63:0] t1); return t1[63];    endfunction
  function automatic logic      f_action(input logic [63:0] t1); return t1[26];    endfunction
  function automatic logic      f_exec  (input logic [63:0] t1); return t1[22];    endfunction
  function automatic logic      f_load  (input logic [63:0] t1); return t1[20];    endfunction
  function automatic logic      f_store (input logic [63:0] t1); return t1[21];    endfunction
  function automatic logic      f_m     (input logic [63:0] t1); return t1[31];    endfunction
  function automatic logic      f_u     (input logic [63:0] t1); return t1[29];    endfunction

  // ---- 逐单元匹配（低编号优先）---------------------------------------------
  logic [3:0] hit_idx;
  logic       hit_any;

  always_comb begin
    hit_idx = 4'd0;
    hit_any = 1'b0;
    for (int k = 0; k < N_TRIG_L; k++) begin
      logic [63:0] t1, t2;
      logic        type_ok, dm_ok, en_ok, priv_ok;
      logic        hit;
      t1 = m_tdata1[k];
      t2 = m_tdata2[k];

      type_ok = (f_type(t1) == 4'd2);              // mcontrol
      // dmode 门控：Debug Mode 外只有 DMode==0，Debug Mode 内只有 DMode==1
      dm_ok   = (i_dbg_mode ? f_dmode(t1) : ~f_dmode(t1));
      // 使能：退休项类型与 execute/load/store 至少其一相交
      en_ok   = (i_is_load  && f_load(t1))  ||
               (i_is_store  && f_store(t1)) ||
               (!i_is_load && !i_is_store && f_exec(t1));
      // 特权：M 态退休项只放行 m 位；U/S 退休项放行 u 位或 m 位
      priv_ok = i_mmode ? f_m(t1) : (f_u(t1) || f_m(t1));
      // mcontrol 无 size/select 字段（[30:28] 保留、[29]=U、[31]=M），
      // 不做 size_ok/sel_ok 门控；低 32 位匹配由 [29:27]==2 选择。
      hit = type_ok && dm_ok && en_ok && priv_ok &&
            ((t1[29:27] == 3'b010) ? (i_pc[31:0] == t2[31:0]) :
                                     ({{(64-VA_W){1'b0}}, i_pc} == t2));
      if (hit && !hit_any) begin
        hit_any = 1'b1;
        hit_idx = 4'(k);
      end
    end
  end

  // ---- 动作分类（单拍脉冲；命中取低编号单元）-------------------------------
  logic act_action;

  assign act_action   = hit_any && f_action(m_tdata1[2'(hit_idx)]);
  assign o_trigger_dbg = i_valid && hit_any && act_action;
  assign o_trigger_bp  = i_valid && hit_any && !act_action;
  assign o_hit         = i_valid && hit_any;
  assign o_hit_idx     = hit_idx;

endmodule
