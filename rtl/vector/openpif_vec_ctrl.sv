// openpif_vec_ctrl.sv — RVV 1.0 向量配置单元 + 向量 CSR 状态（P1 切片）
//
// 交付范围（P1，2026-12-02）
//   1) `vsetvli / vsetivli / vsetvl` 三条配置指令的**完整架构语义**：vtype 合法性
//      （保留位、SEW≤ELEN、LMUL 编码、VLMAX≠0）、RVV 1.0 §6.3 的 vl 三条规则、
//      `rs1=x0 ⇒ AVL=VLMAX`、`rd=x0 ⇒ 不写 GPR 但仍更新 vl/vtype`、`vstart` 清零；
//   2) 7 条非特权向量 CSR 的架构存储与访问视图：
//      `vstart(0x008) / vxsat(0x009) / vxrm(0x00A) / vcsr(0x00F) /
//       vl(0xC20,RO) / vtype(0xC21,RO) / vlenb(0xC22,RO)`；
//   3) 非法 vtype **不陷入**：按 RVV 1.0 §6.4 置 `vill`、`vl=0`、其余位清零
//      （与本仓 golden `models/iss/internal/cpu/exec_rvv_vset.go` 同口径）。
//
// 本模块不做的（P2/P3，见 spec/design/microarch/rvv.md §5 附录）
//   - 向量寄存器堆（32×VLEN）、元素数据通路、向量访存、vdot；
//   - `mstatus.VS` 的位段归属：本模块只给 `o_state_dirty` 脉冲，由 CSR 文件合成；
//   - 后续向量指令的「vill ⇒ 非法指令」判定：由执行侧读 `o_vill` 后报 cause 2。
//
// 执行契约
//   - `i_set_valid` 只在**非投机、不可回滚**的指令上拉高（与 CSR 写同款串行化点）；
//     状态在握手（= valid 且 rst_n）的时钟沿直接更新，本模块没有回滚通路。
//   - `o_set_ready` 恒 1：结果在**同拍**组合给出（`o_set_rd/o_set_wr_rd/o_set_vill`）。
//   - `i_set_vtype` 由译码给出：vsetvli = 零扩展的 insn[30:20]，vsetivli = 零扩展的
//     insn[29:20]，vsetvl = GPR[rs2] 的 64 bit 值。
//   - `i_set_avl` 由译码给出：vsetivli = uimm5；其余 = GPR[rs1] 值。
//     当 `i_set_avl_vlmax=1`（rs1=x0）时，本模块用**新 vtype 的 VLMAX** 覆盖 AVL。
//
// @spec-ref spec/ip/isa.md §2.6（RVV 1.0 §6.2/§6.3/§6.4）
// @spec-ref spec/design/microarch/rvv.md §3
module openpif_vec_ctrl
  import openpif_params_pkg::*;
  import openpif_vec_defs_pkg::*;
#(
    // 0 = 本模块不认领向量 CSR（读不命中、写不生效），状态保持复位值。
    // 核级默认跟随 ENABLE_RVV；单元 TB 用 1 直接验证。
    parameter bit RVV_EN = ENABLE_RVV
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // ---- 配置指令执行口（EX；同拍出结果）---------------------------------
    input  logic                    i_set_valid,
    input  logic [63:0]             i_set_vtype,     // vtype 值（见文件头）
    input  logic [63:0]             i_set_avl,       // AVL（见文件头）
    input  logic                    i_set_avl_vlmax, // rs1 == x0 ⇒ AVL = 新 VLMAX
    input  logic                    i_set_rd_x0,     // rd == x0 ⇒ 不写 GPR
    output logic                    o_set_ready,     // 恒 1
    output logic [63:0]             o_set_rd,        // 新 vl（写回 rd 的值，零扩展）
    output logic                    o_set_wr_rd,     // 1 = 需要写 rd
    output logic                    o_set_vill,      // 本次配置是否置 vill
    output logic                    o_state_dirty,   // 本拍改写了向量状态（mstatus.VS=Dirty）

    // ---- 向量访存的 vstart 硬件写口（S3）----------------------------------
    // 向量访存完成时由执行侧（`openpif_vu_exec` 的元素定序器）回写：
    //   成功 ⇒ 0；元素 fault ⇒ 该元素号（RVV 1.0 §5.4，供软件从 vstart 续算）。
    // 这不是 CSR 提交口：向量访存在 VU 里是非投机执行点，写发生在本条完成拍，
    // 而同拍的提交口 CSR 写只可能来自**更老**的指令（vset/CSRW），故提交口优先。
    input  logic                    i_vstart_wr_vld,
    input  logic [VEC_VSTART_W-1:0] i_vstart_wr_val,

    // ---- 向量访存的 vl 截断写口（S3b：fault-only-first，RVV 1.0 §7.5）-----
    // FOF 在第 k>0 个元素/段出错时**不陷入**，把 vl 截断为 k；由执行侧在完成拍
    // 给脉冲（与 vstart 同一拍序口径）。k=0 的真实 fault 走异常，不出本脉冲。
    input  logic                    i_vl_wr_vld,
    input  logic [VEC_VL_W-1:0]     i_vl_wr_val,

    // ---- vxsat sticky set（数据类向量指令饱和，RVV 1.0 §6.3）-------------
    // 脉冲在指令**提交**拍给（退休侧折入，见 core_top 的 pending 块）；vxsat 是
    // sticky：置位后只能由 CSR 写清零。
    input  logic                    i_vxsat_set,
    // 同拍并存时的程序序：1 = 本置位事件**晚于**同拍的 vxsat/vcsr 写（置位后到 ⇒
    // OR 进写值）；0 = 那个 CSR 写更年轻（写值覆盖置位）。无同拍 CSR 写时置 1。
    // 组内 lane 序由上游给：`csrw vxsat/vcsr` 是串行项，组形成必在它之后截断，
    // 故同组内它恒是最年轻的一条。
    input  logic                    i_vxsat_set_last,

    // ---- CSR 读口（EX 组合查询；非投机）----------------------------------
    input  logic [11:0]             i_csr_addr,
    output logic [63:0]             o_csr_rdata,
    output logic                    o_csr_hit,       // 1 = 本模块负责该地址
    output logic                    o_csr_ro,        // 1 = 只读（vl/vtype/vlenb）

    // ---- CSR 写口（W1 提交；wdata 已由 CSR 文件做 CSRRS/CSRRC 合并）------
    input  logic                    i_csr_we,
    input  logic [11:0]             i_csr_addr_w,
    // 写数据宽度 = 向量 CSR 的**架构有效位宽**（vstart 7 / vxrm 2 / vxsat 1 / vcsr 3）；
    // 高位是 WARL 丢弃位，由上游（core_top）在接线处截掉，避免本模块出现未用端口位。
    input  logic [VEC_VSTART_W-1:0] i_csr_wdata,
    output logic                    o_csr_wr_illegal, // 写只读 CSR → cause 2

    // ---- 架构状态导出（P2 执行侧 / mstatus / 调试）------------------------
    output logic [63:0]             o_vtype,         // vtype 的 64 bit 读视图（vill=bit63）
    output logic [VEC_VL_W-1:0]     o_vl,
    output logic [VEC_VSTART_W-1:0] o_vstart,
    output logic [1:0]              o_vxrm,
    output logic                    o_vxsat,
    output logic                    o_vill
);

  // ---- 架构状态 ----------------------------------------------------------
  logic [63:0]             vtype_q;   // 读视图（vill=bit63，bits[62:9]=0）
  logic [VEC_VL_W-1:0]     vl_q;
  logic [VEC_VSTART_W-1:0] vstart_q;
  logic [1:0]              vxrm_q;
  logic                    vxsat_q;

  // ---- 配置指令译码（组合）----------------------------------------------
  vec_vtype_t              vt_new;
  logic [VEC_VL_W-1:0]     vl_new;
  logic [VEC_VLMAX_W-1:0]  vlmax_new;
  logic [63:0]             avl_eff;
  logic                    set_go;

  assign vt_new    = vec_vtype_parse(i_set_vtype);
  assign vlmax_new = vt_new.vill ? '0 : vec_vlmax(vt_new.vsew, vt_new.vlmul);
  // rs1=x0 ⇒ AVL = 新 VLMAX（RVV 1.0 §6.3 的「AVL = ~0」特例在 golden 里的实现口径）
  assign avl_eff   = i_set_avl_vlmax ? {55'd0, vlmax_new} : i_set_avl;
  assign vl_new    = vt_new.vill ? '0 : vec_vl_select(avl_eff, vlmax_new);

  assign set_go      = i_set_valid && RVV_EN;
  assign o_set_ready = 1'b1;
  assign o_set_rd    = {56'd0, vl_new};
  assign o_set_wr_rd = !i_set_rd_x0;
  assign o_set_vill  = vt_new.vill;

  // ---- 状态更新 ----------------------------------------------------------
  // CSR 写（提交）与 vset（EX）在同拍时：CSR 写是**更老**的指令，先落库；
  // vset 只改 vtype/vl/vstart，两者正交，因此同拍都生效没有优先级问题。
  //
  // ---- vxsat 的两类写源按程序序合并 -------------------------------------
  //   ① 软件 CSR 写（`csrw vxsat` / `csrw vcsr`）——提交口，更老的事件先落库；
  //   ② 数据类向量指令的饱和事件（退休侧脉冲）——更年轻的项在其后 OR 1。
  //   同拍并存时由 `i_vxsat_set_last` 给出组内 lane 序：置位更年轻 ⇒ OR 进写值；
  //   写更年轻 ⇒ 写值覆盖（可能把刚置的位清掉）。
  logic vx_sw_wr;        // 本拍有写 vxsat（vxsat/vcsr 地址）
  logic vxsat_set_eff;   // 本拍饱和事件是否在程序序上最后落库
  assign vx_sw_wr      = i_csr_we && RVV_EN &&
                         ((i_csr_addr_w == VEC_CSR_VXSAT) || (i_csr_addr_w == VEC_CSR_VCSR));
  assign vxsat_set_eff = i_vxsat_set && RVV_EN && (i_vxsat_set_last || !vx_sw_wr);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      vtype_q  <= vec_vtype_encode(VEC_VTYPE_RESET);
      vl_q     <= '0;
      vstart_q <= '0;
      vxrm_q   <= 2'd0;
      vxsat_q  <= 1'b0;
    end else begin
      if (i_csr_we && RVV_EN) begin
        unique case (i_csr_addr_w)
          VEC_CSR_VSTART: vstart_q <= vec_vstart_clip(i_csr_wdata);
          VEC_CSR_VXSAT:  ;             // vxsat 由下方 `vx_sw_wr` 统一合并
          VEC_CSR_VXRM:   vxrm_q   <= i_csr_wdata[1:0];
          VEC_CSR_VCSR:   vxrm_q   <= i_csr_wdata[2:1];
          default: ;   // vl/vtype/vlenb 只读：由 o_csr_wr_illegal 报 cause 2
        endcase
      end
      // vxsat：写值（若有）作基，饱和事件在其后再 OR 1。sticky 只会被软件写清零。
      if (vx_sw_wr || vxsat_set_eff)
        vxsat_q <= (vx_sw_wr ? i_csr_wdata[0] : vxsat_q) | (vxsat_set_eff ? 1'b1 : 1'b0);
      if (set_go) begin
        vtype_q  <= vec_vtype_encode(vt_new);
        vl_q     <= vl_new;
        vstart_q <= '0;               // RVV 1.0 §6.4：配置指令清零 vstart
      end
      // 向量访存完成：fault ⇒ vstart=故障元素号，成功 ⇒ 0（优先级最低：同拍
      // 提交口/vset 都代表更老或同序的架构事件，见端口注释）。
      if (i_vstart_wr_vld && RVV_EN)
        vstart_q <= i_vstart_wr_val;
      // FOF 的 vl 截断（k>0 出错）。与 vstart 同拍：同一条指令的完成事件。
      if (i_vl_wr_vld && RVV_EN)
        vl_q <= i_vl_wr_val;
    end
  end

  // ---- CSR 读视图 --------------------------------------------------------
  assign o_csr_hit = RVV_EN &&
                     ((i_csr_addr == VEC_CSR_VSTART) || (i_csr_addr == VEC_CSR_VXSAT) ||
                      (i_csr_addr == VEC_CSR_VXRM)   || (i_csr_addr == VEC_CSR_VCSR) ||
                      (i_csr_addr == VEC_CSR_VL)     || (i_csr_addr == VEC_CSR_VTYPE) ||
                      (i_csr_addr == VEC_CSR_VLENB));

  assign o_csr_ro = (i_csr_addr == VEC_CSR_VL) || (i_csr_addr == VEC_CSR_VTYPE) ||
                    (i_csr_addr == VEC_CSR_VLENB);

  always_comb begin
    o_csr_rdata = 64'd0;
    unique case (i_csr_addr)
      VEC_CSR_VSTART: o_csr_rdata = {57'd0, vstart_q};
      VEC_CSR_VXSAT:  o_csr_rdata = {63'd0, vxsat_q};
      VEC_CSR_VXRM:   o_csr_rdata = {62'd0, vxrm_q};
      VEC_CSR_VCSR:   o_csr_rdata = {61'd0, vxrm_q, vxsat_q};
      VEC_CSR_VL:     o_csr_rdata = {56'd0, vl_q};
      VEC_CSR_VTYPE:  o_csr_rdata = vtype_q;
      VEC_CSR_VLENB:  o_csr_rdata = 64'(VEC_VLENB);
      default:        o_csr_rdata = 64'd0;
    endcase
  end

  // 写只读向量 CSR → 非法指令（caller 侧：CSR 文件把它并入 illegal）
  assign o_csr_wr_illegal = RVV_EN && i_csr_we &&
                            ((i_csr_addr_w == VEC_CSR_VL)    ||
                             (i_csr_addr_w == VEC_CSR_VTYPE) ||
                             (i_csr_addr_w == VEC_CSR_VLENB));

  // ---- 状态导出 ----------------------------------------------------------
  assign o_vtype     = vtype_q;
  assign o_vl        = vl_q;
  assign o_vstart    = vstart_q;
  assign o_vxrm      = vxrm_q;
  assign o_vxsat     = vxsat_q;
  assign o_vill      = vtype_q[63];
  assign o_state_dirty = set_go || ((i_vstart_wr_vld || i_vl_wr_vld) && RVV_EN);

  // ---- 仿真断言 ----------------------------------------------------------
`ifndef SYNTHESIS
  // vl 永不超过 VLMAX 上界；vill 时 vtype 读视图只允许 bit63。
  always_ff @(posedge clk or negedge rst_n) begin
    if (rst_n) begin
      assert (vl_q <= VEC_VL_W'(VEC_VLEN / 8 * VEC_LMUL_MAX))
        else $error("openpif_vec_ctrl: vl=%0d exceeds VLMAX bound", vl_q);
      if (vtype_q[63])
        assert (vtype_q[62:0] == 63'd0)
          else $error("openpif_vec_ctrl: vill set with non-zero vtype payload");
      if (!RVV_EN)
        assert ((vl_q == '0) && (vstart_q == '0) &&
                (vtype_q == vec_vtype_encode(VEC_VTYPE_RESET)))
          else $error("openpif_vec_ctrl: vector state moved while RVV_EN=0");
    end
  end
`endif

endmodule
