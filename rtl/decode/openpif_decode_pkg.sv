// openpif_decode_pkg.sv — 译码 block（D1/D2）的编码表与纯组合函数
//
// 职责
//   给 `openpif_dec_lane` 提供三件东西，均无状态、无时钟：
//     - `dec_rvc`：16 bit 压缩指令 → 规范 32 bit 展开（保留编码 ok=0）；
//     - `dec32`  ：32 bit 指令 → `dec_info_t`（架构级译码事实）；
//     - 本地编码常量（`btype`/`lat_class`/`pred_lat`/`cbo_op`）。
//   `uop_t` 中由 rename/dispatch 填写的字段（src_preg/dst_preg/rob_tag/br_id/
//   src_ready/iq_part/replay_pri）不在这里出现。
//
// 立即数口径（`dec_info_t.imm`，64 bit）
//   - I/S/B/U/J 型：符号扩展到 64 bit 的偏移/立即数（B/J 即 pc 相对偏移）；
//   - 移位立即数（slli/srli/srai/rori/slli.uw 与 bseti/bclri/binvi/bexti）：
//     零扩展的 shamt（RV64 6 bit、*W 5 bit），便于 I2 直接把它接到 ALU B 口；
//   - Zbb/Zbs 一元 OP-IMM 形式（clz/ctz/cpop/sext.b/sext.h/orc.b/rev8）与
//     全部 R 型/FP/系统指令：0（操作类型由 `inst` 唯一确定）。
//
// 非法判定（`legal=0`）
//   未知 opcode、保留 funct3/funct7、RVC 保留编码、`ENABLE_ZFH=0` 时的 H 格式、
//   未实现扩展的编码（Q/V/H/Zcmp/Zcmt）、`ENABLE_ZC=0` 时的 Zcb、rd/rs1 保留位
//   非 0 的系统指令、custom-1（`0x2B`，CPX0–CPX10 空间，as-built 显式保留；
//   见 isa.md §2.13 与下方 `7'h2b` 分支）。
//   调用方 MUST 把它翻译成 `exc_valid=1, exc_cause=EXC_ILLEGAL`，不得静默 NOP。
//
// 执行期操作选择子（`dec_info_t.alu_op/alu_b_sel/br_op/mdu_op/fp_op/fp_fmt/dst_fmt`）
//   每个合法编码都在这里算出执行单元要用的微操作码；数值表与不变量见
//   `openpif_types_pkg.sv` 的 `UOP_*`（interface.md §4.1），本文件不另立编号。
//   - ALU：OP/OP-IMM/OP-32/OP-IMM-32/LUI/AUIPC 全家族，含 Zba/Zbb/Zbs/Zicond；
//     `alu_b_sel=1` 仅用于 OP-IMM、OP-IMM-32、LUI、AUIPC（B 口取 imm）。
//   - custom-0（0x0b，I-101/I-115/I-134）：CustBs `rev`/`revw`/`ff0`/`ff1`/`tst`/
//     `tstnbz`/`ext`/`extu`（真实运算）与 CustBb `srri`/`srriw`（复用 ROR/RORW）、
//     CustBa `addsl`（复用 ADD/SH*ADD，A/B 口对调）、CustSync `sync`/`sync.s`/
//     `sync.i`/`sync.is`（屏障/指令同步，`fu=FU_SYS, serializing=1`，**语义完整**）；
//     CustCmo 的 21 条 `th.{d,i,l2}cache.*` **退化为串行化空操作**（丢真实 cacheop）。
//   - BR：JAL/JALR/6 条条件分支 → `br_op`；非分支为 0。
//   - MDU：MUL/MULH/MULHSU/MULHU/MULW/DIV*/REM* + clmul/clmulh/clmulr
//     （clmul 家族按 3 拍乘法流水归类，`fu=FU_MUL`）。
//   - FP：OP-FP/FMA 全 fmt（F/D/Zfh）→ `fp_op`；`fp_fmt/dst_fmt` 用 fp_fmt_e
//     编号（0=H 1=S 2=D），而指令的 fmt/rs2 字段是 0=S/1=D/2=H 的另一套编号，
//     经 `dec_fp_fmt()` 换算。`fcvt.fp.fp` 的 fmt 是目的、rs2 是源；
//     FLH/FLW/FLD/FSH/FSW/FSD 也按 funct3 填 `fp_fmt`（执行侧用它定访问宽度）。
//     FP 请求旁带（I-10）同拍给出：`fp_cmp_sel`（feq/flt/fle ← funct3）、
//     `fp_int_signed`/`fp_int_w`（← fcvt 的 rs2 = {L,U}）、`fp_neg_prod`/
//     `fp_neg_add`（← FMA opcode 的 [3:2]）、`rs3`（← inst[31:27]，仅 FMA）。
//     这六个字段与 `uop_t` 的同名字段一一对应，issue 的 FP side-band 原样透传，
//     `openpif_fpu_top` 直接消费；下游不得再按 `inst` 反推。
//   - 非法编码在后处理里把选择子一并复位为默认值（ADD/NONE/MUL/FP_ADD/D），
//     执行单元看不到任何副作用。
//
// 契约边角（有意为之）
//   - C.ADDI/C.LI/C.SLLI/C.MV/C.ADD 的 rd=x0 形式是 RISC-V 定义的 HINT（不写状态），
//     一律按合法 NOP 译码；C.ADDIW/C.LWSP/C.LDSP/C.LUI(rd=0)/C.JR(rd=0) 仍是保留
//     编码（非法）。Go ISS 的 `expandRVC` 对 HINT 返回非法，故交叉语料跳过这些点，
//     改由定向语料覆盖。
//   - 目的域（fp/int）不在 uop_t 内：rename 用 `fu` + `inst[6:0]` 判定
//     （openpif_rename_pkg::dst_is_fp），因此 FP 目的的 `dst_arch[0]` 直传 rd。
//
// @spec-ref spec/design/microarch/frontend.md §7（D1/D2 译码、多 uop、非法指令）
// @spec-ref spec/design/microarch/interface.md §4（uop_t 字段契约）
// @spec-ref spec/design/requirements.md §2.2 / §2.2.1（扩展裁剪与默认档）
// @spec-ref spec/design/microarch/bpu.md §7（btype 分类）
// @spec-ref spec/design/microarch/backend.md §6.1（唤醒延迟类）

package openpif_decode_pkg;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  // S2/M4：数据类向量指令译码产出 `vec_alu_op_e`——枚举本体在 types_pkg（文件序
  // 约束：decode_pkg 先于 rtl/vector 的包解析，不能 import vec_alu_pkg）。

  // ---- 分支类型：数值与 openpif_bpu_pkg 的 BPU_BTYPE_* 一致（bpu.md §7）----
  localparam logic [2:0] BT_NONE = 3'd0;
  localparam logic [2:0] BT_COND = 3'd1;  // BEQ/BNE/BLT(U)/BGE(U)/C.BEQZ/C.BNEZ
  localparam logic [2:0] BT_JAL  = 3'd2;  // JAL / C.J
  localparam logic [2:0] BT_JALR = 3'd3;  // JALR / C.JR
  localparam logic [2:0] BT_RET  = 3'd4;  // 链接寄存器返回（RAS 弹出）

  // ---- 唤醒延迟类（backend.md §6.1）：IQ 用 pred_lat 建 deadline ----
  localparam logic [2:0] LAT_FIX1   = 3'd0;  // ALU / BR / AGU / store
  localparam logic [2:0] LAT_MUL    = 3'd1;  // 3 拍乘法（距离 4）
  localparam logic [2:0] LAT_VARLD  = 3'd2;  // L1D load / AMO（距离 4，可 replay）
  localparam logic [2:0] LAT_VARDIV = 3'd3;  // 基 16 SRT 除法（iter+4）
  localparam logic [2:0] LAT_FIXFP  = 3'd4;  // FALU / FMA
  localparam logic [2:0] LAT_FDIV   = 3'd5;  // FDIV / FSQRT
  localparam logic [2:0] LAT_SER    = 3'd6;  // CSR/SYS/fence：不推测唤醒

  localparam logic [3:0] PL_FIX1 = 4'd1;   // ALU/BR/AGU
  localparam logic [3:0] PL_MUL  = 4'd4;   // MUL*
  localparam logic [3:0] PL_LOAD = 4'd4;   // load / AMO（L1D hit）
  localparam logic [3:0] PL_DIVW = 4'd12;  // DIVW/DIVUW/REMW/REMUW 上界
  localparam logic [3:0] PL_DIV  = 4'd15;  // DIV/DIVU/REM/REMU 上界（pred_lat 4 bit）
  localparam logic [3:0] PL_FALU = 4'd3;   // FADD/FMUL/FSGNJ/比较/转换
  localparam logic [3:0] PL_FMA  = 4'd4;   // F[N]MADD/F[N]MSUB
  localparam logic [3:0] PL_FDIV = 4'd8;   // FDIV.S/FSQRT.S 最快完成拍
  localparam logic [3:0] PL_SER  = 4'd0;   // 串行项：只认 M1 实测广播

  // ---- S3：向量访存接线门（vle*/vse* 的 legal 依据）----------------------
  // 1 = 元素定序器 `openpif_vec_mem_ext` 已实例化在 `openpif_vu_exec`，其元素口经
  //     `openpif_lsu_vec_intf` 接进 LSU 的向量组口（core_top 的 vec_elem_*）。
  // 与 ENABLE_RVV/RVV_VEC_PORT/RVV_VEC_PART_READY 一样是**编译期**开关：把它置 0
  // 就回到「向量访存整族非法（cause 2）」的旧行为，用来做对照构建。
  localparam bit VEC_MEM_READY = 1'b1;

  // ---- S5：向量浮点（OPFVV/OPFVF）接线门 ---------------------------------
  // **1'b0 = 未实现**（2026-12-09 定性）：`rtl/vector/openpif_vec_fp.sv` 只是
  //   FALU/MUL/FMA 切片，未接 `openpif_fpu` 的完整舍入/异常/fflags 通路，实测
  //   「合法但不产生结果」（vfadd.vv 不 trap、lane0 读回 0）。按「未实现即非法」
  //   的安全默认：**整族 OPFVV/OPFVF 一律 cause 2 + mtval=编码**，绝不静默 NOP。
  //   编码表 `dec_vf_data` 保留（一个开关即可回到可译码态），但 VEC_FP_READY=0 时
  //   它的 `valid` 不参与 legal。放开前提：vec_fp 对拍 `verification/tb/unit/vector/
  //   tb_vec_fp*.sv` 全绿 + spec/ip/isa.md 向量浮点行改为 implemented。
  localparam bit VEC_FP_READY  = 1'b0;

  // ---- CBO 子类型（Zicbom/Zicboz；数值 = 编码所选的 op 位）----
  localparam logic [2:0] CBO_INVAL = 3'd0;
  localparam logic [2:0] CBO_CLEAN = 3'd1;
  localparam logic [2:0] CBO_FLUSH = 3'd2;
  localparam logic [2:0] CBO_ZERO  = 3'd4;

  // ---- RVV 1.0 向量配置指令族（P1；**编码的唯一出处**）--------------------
  // 三条配置指令的切分（编码取证：refs 侧 binutils/ISS 的 MATCH/MASK）：
  //   vsetvli : opcode=0x57 funct3=111 bit31=0        → vtypei = insn[30:20]（11 bit）
  //   vsetvl  : opcode=0x57 funct3=111 bits31:25=1000000 → vtype = GPR[rs2] 全 64 bit
  //   vsetivli: opcode=0x57 funct3=111 bits31:30=11   → vtypei = insn[29:20]（10 bit）
  // 其余 `0x57 funct3=111 bit31=1 bit30=0 bits29:25!=0` 是**保留编码**（非法指令，
  // 不是 vill）：vill 只由 vtype **值**的保留位/字段非法触发（RVV 1.0 §6.2/§6.4）。
  typedef enum logic [1:0] {
    VSET_NONE = 2'd0,
    VSET_VLI  = 2'd1,   // vsetvli
    VSET_VL   = 2'd2,   // vsetvl
    VSET_IVLI = 2'd3    // vsetivli
  } vset_kind_e;

  // 三个 helper 与下面的立即数抽取函数同性质：按**字段**取编码位，未用位的形参
  // 本来就无意义（保留位/其它格式字段）⇒ 只在本地豁免 UNUSEDSIGNAL。
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic vset_kind_e dec_vset_kind(input logic [31:0] w);
    if ((w[6:0] != 7'h57) || (w[14:12] != 3'b111))
      return VSET_NONE;
    if (!w[31])                       return VSET_VLI;
    if (!w[30])                       return (w[29:25] == 5'd0) ? VSET_VL : VSET_NONE;
    return VSET_IVLI;
  endfunction

  // 编码是否落在 RVV 向量空间（未实现 ⇒ 必须 cause 2 + mtval=编码，不得静默）：
  //   OP-V(0x57) 全部；LOAD-FP/STORE-FP(0x07/0x27) 的向量宽度 000/101/110/111
  //   （001/010/011 是标量 flh/flw/fld，不属向量空间）。
  function automatic logic dec_vec_space(input logic [31:0] w);
    case (w[6:0])
      7'h57: return 1'b1;
      7'h07, 7'h27: begin
        case (w[14:12])
          3'b001, 3'b010, 3'b011: return 1'b0;
          default:                return 1'b1;
        endcase
      end
      default: return 1'b0;
    endcase
  endfunction

  // 向量 vtypei 的抽取（供执行侧/调试；上界与 CSD 语义见 openpif_vec_defs_pkg）：
  //   VLI → insn[30:20] 零扩；IVLI → insn[29:20] 零扩；VL → 0（取自 GPR[rs2]）。
  function automatic logic [63:0] dec_vtypei(input logic [31:0] w, input vset_kind_e k);
    case (k)
      VSET_VLI:  return {53'd0, w[30:20]};
      VSET_IVLI: return {54'd0, w[29:20]};
      default:   return 64'd0;
    endcase
  endfunction

  // ---- S2/M4：数据类向量指令识别（整型子集；编码 = 汇编器实测，EncScout 2026-12-02）----
  // 覆盖（fpu_vector.md §2.2 的 vec_alu 范围 + 分派 S2 清单 + FV-09）：
  //   OPIVV/OPIVX/OPIVI（f3=000/100/011）：vadd/vsub/vrsub/vmin(u)/vmax(u)/
  //     vand/vor/vxor/比较类/vrgather/vslideup(.vx/.vi)/vslidedown(.vx/.vi)/
  //     vmerge.vvm/vmv.v.{v,x,i}/vsll/vsrl/vsra(.vv/.vx/.vi)/vsaddu(.vv/.vx/.vi)/
  //     vssubu(.vv/.vx)/vsmul(.vv/.vx)/vadc(.vvm/.vxm/.vim)/vsbc(.vvm/.vxm)/
  //     vmadc(.vv/.vvm/.vx/.vxm/.vi/.vim)/vmsbc(.vv/.vvm/.vx/.vxm)；
  //   OPMVX（f3=110）：vslide1up.vx/vslide1down.vx/vmulh(u|su)(.vx)/
  //     vmacc/vnmsac/vmadd/vnmsub(.vx)/vaadd(u)(.vx)；
  //   OPMVV（f3=010）：vcompress.vm/vred*.vs（8 个子码）/vid.v/vmul*(.vv)/
  //     vmacc/vnmsac/vmadd/vnmsub(.vv)/vaadd(u)(.vv)。
  //   `.vx` 的 MAC 族 GPR 在 rs1 域（vd, rs1, vs2；工具链实测）。
  // 不在本集（仍非法）：vrgatherei16、vmslt(u).vi、vmsgt(u).vv、vmv.s.x/vmv.x.s、
  //   vdiv(u)/vrem(u)、vsadd/vssub/vasub/vsrl.vv 之外的加宽/窄化、掩码逻辑
  //   (.mm)、全部 OPFVV/OPFVF（S5）、vle/vse（S3）。
  // vm 位（bit25）约束：vmv.v.* 与 vcompress 必须 1；vmerge.vvm 必须 0；其余任意。
  typedef struct packed {
    logic       valid;
    vec_alu_op_e op;
    logic       vx;        // 1 = .vx（rs1 = GPR 标量源，rename 正常换名）
    logic       vm_fixed;  // 1 = vm 位必须等于 vm_val
    logic       vm_val;
    logic [2:0] red_sel;   // vred* 归约算子（= 指令 funct6[2:0]；imm[UOP_VEC_RED_SEL_LSB]）
    logic       vi;        // 1 = .vi 立即数形（f3=011，b = imm5；imm[UOP_VEC_VI_BIT]）
  } vec_dec_t;

  // ---- S5/M4：vf 数据类识别（f3=001 OPFVV，.vv；编码 = 厂商 A 实测 2026-12-02）----
  // funct6 → fpu_pkg::fp_op_e 的**数值**（fpu_pkg 不可在此 import——文件序；
  //   数值钉死并在 tb_vec_fp/tb_decode 对拍：ADD=0 SUB=1 MIN=2 MAX=3 SGNJ=4
  //   SGNJN=5 SGNJX=6 MUL=7 FMA=8 CMP=11）。
  // FMA 8 形 → FP_FMA + {neg_prod, neg_add}（vfmacc=00 vfmadd=00 vfmsac=10
  //   vfmsub=01 vfnmacc=10 vfnmadd=10 vfnmsac=01 vfnmsub=11；src3 = vd 旧值）。
  // 比较 → FP_CMP + cmp_sel（0=eq 1=lt 2=le）+ cmp_neg（vmfne=1）。
  // **不在本集**（valid=0 ⇒ 保持非法）：vfsqrt（010011）、vfclass（100111，后续切片）、
  //   vfw*/vfcvt*。f3=011 不是 FP 数据类（整数 vmerge.vim/vmv.v.i 的编码）。
  typedef struct packed {
    logic       valid;
    logic [4:0] fp_op;     // fpu_pkg::fp_op_e 数值（.vf merge/mv = 20/21）
    logic [1:0] cmp_sel;
    logic       cmp_neg;
    logic       neg_prod;
    logic       neg_add;
    logic       int_signed; // vfcvt：整数侧符号（F2I/I2F）
    logic       int_w;      // vfcvt：整数宽（0=W 1=L；向量口径 = SEW）
    logic       rm_rtz;     // vfcvt.rtz.*：舍入强制 RTZ（忽略 frm）
    logic       vf_scalar;  // 1 = .vf（标量源 = f[rs1]，FP PRF 第 5 读口）
    logic       vf_swap;    // 1 = 操作数交换（vfrsub/vfrdiv/vmfgt）
    logic       fma_add;    // 1 = FMA add 族（乘积 = vd×vs1、加数 = vs2）
  } vf_dec_t;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic vf_dec_t dec_vf_data(input logic [31:0] w);
    // 编码 = 厂商 A 工具链 objdump 实测（/tmp/vmem/vfenc/all.o，2026-12-02）：
    //   .vv/.vf 共用 funct6，funct3 区分（001=OPFVV / 101=OPFVF）；
    //   FMA 8 形 funct6：101100 vfmacc / 101101 vfnmacc / 101110 vfmsac /
    //   101111 vfnmsac / 101000 vfmadd / 101001 vfnmadd / 101010 vfmsub /
    //   101011 vfnmsub。【add 族】乘积操作数是 vd×vs1、加数 vs2（fma_add 标志
    //   让 vec_fp 交换源路由）；【macc 族】乘积 vs1×vs2、加数 vd。
    vf_dec_t d;
    d = '{valid: 1'b0, fp_op: 5'd0, cmp_sel: 2'd0,
          cmp_neg: 1'b0, neg_prod: 1'b0, neg_add: 1'b0,
          int_signed: 1'b0, int_w: 1'b0, rm_rtz: 1'b0,
          vf_scalar: 1'b0, vf_swap: 1'b0, fma_add: 1'b0};
    if (w[6:0] != 7'h57 ||
        (w[14:12] != 3'b001 && w[14:12] != 3'b101)) return d;
    // f3=011 是整数 vmerge.vim / vmv.v.i（funct6=010111）的编码，不存在 FP 形；
    //   绝不能在此截走，否则整数向量移动会被译成无消费者的 FP uop 而挂死
    //   （m4_alu 在 vadd.vx 前停摆、retire 卡死，2026-12-02 由 16d519ec8→.vf 二分定位）。
    // ---- .vf（f3=101）：标量源 = f[rs1]（FP 域）---------------------------
    if (w[14:12] == 3'b101) begin
      unique case (w[31:26])
        6'b000000: d = '{default: '0, valid: 1'b1, fp_op: 5'd0,  vf_scalar: 1'b1};       // vfadd.vf
        6'b000010: d = '{default: '0, valid: 1'b1, fp_op: 5'd1,  vf_scalar: 1'b1};       // vfsub.vf
        6'b100111: d = '{default: '0, valid: 1'b1, fp_op: 5'd1,  vf_scalar: 1'b1, vf_swap: 1'b1}; // vfrsub.vf
        6'b000100: d = '{default: '0, valid: 1'b1, fp_op: 5'd2,  vf_scalar: 1'b1};       // vfmin.vf
        6'b000110: d = '{default: '0, valid: 1'b1, fp_op: 5'd3,  vf_scalar: 1'b1};       // vfmax.vf
        6'b001000: d = '{default: '0, valid: 1'b1, fp_op: 5'd4,  vf_scalar: 1'b1};       // vfsgnj.vf
        6'b001001: d = '{default: '0, valid: 1'b1, fp_op: 5'd5,  vf_scalar: 1'b1};       // vfsgnjn.vf
        6'b001010: d = '{default: '0, valid: 1'b1, fp_op: 5'd6,  vf_scalar: 1'b1};       // vfsgnjx.vf
        6'b100100: d = '{default: '0, valid: 1'b1, fp_op: 5'd7,  vf_scalar: 1'b1};       // vfmul.vf
        6'b100000: d = '{default: '0, valid: 1'b1, fp_op: 5'd9,  vf_scalar: 1'b1};       // vfdiv.vf
        6'b100001: d = '{default: '0, valid: 1'b1, fp_op: 5'd9,  vf_scalar: 1'b1, vf_swap: 1'b1}; // vfrdiv.vf
        6'b101100: d = '{default: '0, valid: 1'b1, fp_op: 5'd8,  vf_scalar: 1'b1};       // vfmacc.vf
        6'b101101: d = '{default: '0, valid: 1'b1, fp_op: 5'd8,  vf_scalar: 1'b1,
                        neg_prod: 1'b1, neg_add: 1'b1};                      // vfnmacc.vf
        6'b101110: d = '{default: '0, valid: 1'b1, fp_op: 5'd8,  vf_scalar: 1'b1, neg_add: 1'b1}; // vfmsac.vf
        6'b101111: d = '{default: '0, valid: 1'b1, fp_op: 5'd8,  vf_scalar: 1'b1, neg_prod: 1'b1};// vfnmsac.vf
        6'b101000: d = '{default: '0, valid: 1'b1, fp_op: 5'd8,  vf_scalar: 1'b1, fma_add: 1'b1}; // vfmadd.vf
        6'b101001: d = '{default: '0, valid: 1'b1, fp_op: 5'd8,  vf_scalar: 1'b1, fma_add: 1'b1,
                        neg_prod: 1'b1, neg_add: 1'b1};                      // vfnmadd.vf
        6'b101010: d = '{default: '0, valid: 1'b1, fp_op: 5'd8,  vf_scalar: 1'b1, fma_add: 1'b1,
                        neg_add: 1'b1};                                      // vfmsub.vf
        6'b101011: d = '{default: '0, valid: 1'b1, fp_op: 5'd8,  vf_scalar: 1'b1, fma_add: 1'b1,
                        neg_prod: 1'b1};                                     // vfnmsub.vf
        6'b011000: d = '{default: '0, valid: 1'b1, fp_op: 5'd11, vf_scalar: 1'b1};       // vmfeq.vf
        6'b011001: d = '{default: '0, valid: 1'b1, fp_op: 5'd11, vf_scalar: 1'b1, cmp_neg: 1'b1}; // vmfne.vf
        6'b011011: d = '{default: '0, valid: 1'b1, fp_op: 5'd11, vf_scalar: 1'b1, cmp_sel: 2'd1}; // vmflt.vf
        6'b011100: d = '{default: '0, valid: 1'b1, fp_op: 5'd11, vf_scalar: 1'b1, cmp_sel: 2'd2}; // vmfle.vf
        6'b011111: d = '{default: '0, valid: 1'b1, fp_op: 5'd11, vf_scalar: 1'b1, cmp_sel: 2'd1,
                        vf_swap: 1'b1};                                      // vmfgt.vf
        6'b011101: d = '{default: '0, valid: 1'b1, fp_op: 5'd11, vf_scalar: 1'b1, cmp_sel: 2'd1,
                        cmp_neg: 1'b1};                                      // vmfge.vf
        // 010111（OPFVF）：bit25=0 ⇒ vfmerge.vfm（vm=1、v0 隐式掩码）；
        //   bit25=1 且 vs2=0 ⇒ vfmv.v.f。工具链实测：0x5c2550d7 / 0x5e05d1d7。
        //   注意 f3=011 的同 funct6 是整数 vmerge.vim/vmv.v.i（见上，不得混入）。
        6'b010111: begin
          if (w[25]) begin
            if (w[24:20] == 5'd0)
              d = '{default: '0, valid: 1'b1, fp_op: 5'd21, vf_scalar: 1'b1};  // vfmv.v.f
          end else
            d = '{default: '0, valid: 1'b1, fp_op: 5'd20, vf_scalar: 1'b1};    // vfmerge.vfm
        end
        default: ;
      endcase
      return d;
    end
    // ---- .vv（f3=001）----------------------------------------------------
    unique case (w[31:26])
      6'b000000: d = '{default: '0, valid: 1'b1, fp_op: 5'd0};                            // vfadd.vv
      6'b000010: d = '{default: '0, valid: 1'b1, fp_op: 5'd1};                            // vfsub.vv
      6'b000100: d = '{default: '0, valid: 1'b1, fp_op: 5'd2};                            // vfmin.vv
      6'b000110: d = '{default: '0, valid: 1'b1, fp_op: 5'd3};                            // vfmax.vv
      6'b001000: d = '{default: '0, valid: 1'b1, fp_op: 5'd4};                            // vfsgnj.vv
      6'b001001: d = '{default: '0, valid: 1'b1, fp_op: 5'd5};                            // vfsgnjn.vv
      6'b001010: d = '{default: '0, valid: 1'b1, fp_op: 5'd6};                            // vfsgnjx.vv
      6'b100100: d = '{default: '0, valid: 1'b1, fp_op: 5'd7};                            // vfmul.vv
      6'b100000: d = '{default: '0, valid: 1'b1, fp_op: 5'd9};                            // vfdiv.vv
      6'b101100: d = '{default: '0, valid: 1'b1, fp_op: 5'd8};                            // vfmacc.vv
      6'b101101: d = '{default: '0, valid: 1'b1, fp_op: 5'd8, neg_prod: 1'b1, neg_add: 1'b1}; // vfnmacc.vv
      6'b101110: d = '{default: '0, valid: 1'b1, fp_op: 5'd8, neg_add: 1'b1};             // vfmsac.vv
      6'b101111: d = '{default: '0, valid: 1'b1, fp_op: 5'd8, neg_prod: 1'b1};            // vfnmsac.vv
      6'b101000: d = '{default: '0, valid: 1'b1, fp_op: 5'd8, fma_add: 1'b1};             // vfmadd.vv
      6'b101001: d = '{default: '0, valid: 1'b1, fp_op: 5'd8, fma_add: 1'b1,
                      neg_prod: 1'b1, neg_add: 1'b1};                        // vfnmadd.vv
      6'b101010: d = '{default: '0, valid: 1'b1, fp_op: 5'd8, fma_add: 1'b1, neg_add: 1'b1}; // vfmsub.vv
      6'b101011: d = '{default: '0, valid: 1'b1, fp_op: 5'd8, fma_add: 1'b1, neg_prod: 1'b1};// vfnmsub.vv
      6'b011000: d = '{default: '0, valid: 1'b1, fp_op: 5'd11};                           // vmfeq.vv
      6'b011001: d = '{default: '0, valid: 1'b1, fp_op: 5'd11, cmp_neg: 1'b1};            // vmfne.vv
      6'b011011: d = '{default: '0, valid: 1'b1, fp_op: 5'd11, cmp_sel: 2'd1};            // vmflt.vv
      6'b011100: d = '{default: '0, valid: 1'b1, fp_op: 5'd11, cmp_sel: 2'd2};            // vmfle.vv
      6'b010011: d = '{default: '0, valid: 1'b1, fp_op: 5'd10};                           // vfsqrt.v
      6'b010010: begin                                                       // vfcvt 族
        if (w[19:15] == 5'd0)      d = '{default: '0, valid: 1'b1, fp_op: 5'd17};
        else if (w[19:15] == 5'd1) d = '{default: '0, valid: 1'b1, fp_op: 5'd17, int_signed: 1'b1};
        else if (w[19:15] == 5'd2) d = '{default: '0, valid: 1'b1, fp_op: 5'd16};
        else if (w[19:15] == 5'd3) d = '{default: '0, valid: 1'b1, fp_op: 5'd16, int_signed: 1'b1};
        else if (w[19:15] == 5'd6) d = '{default: '0, valid: 1'b1, fp_op: 5'd17, rm_rtz: 1'b1};
        else if (w[19:15] == 5'd7) d = '{default: '0, valid: 1'b1, fp_op: 5'd17, int_signed: 1'b1,
                                         rm_rtz: 1'b1};
      end
      default: ;
    endcase
    return d;
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic vec_dec_t dec_vec_data(input logic [31:0] w);
    vec_dec_t d;
    d = '{default: '0, valid: 1'b0, op: OP_ADD, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0,
           red_sel: 3'd0};
    if (w[6:0] != 7'h57 || w[14:12] == 3'b111) return d;   // vset 族另有出处
    // vs1 字段 = 0 且 vm=1 的 vmv.v.v（编码器产物；vs1≠0 的该编码保留）
    unique case (w[14:12])
      3'b000: begin   // OPIVV
        unique case (w[31:26])
          6'b000000: d = '{default: '0, valid: 1'b1, op: OP_ADD,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b000010: d = '{default: '0, valid: 1'b1, op: OP_SUB,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b000100: d = '{default: '0, valid: 1'b1, op: OP_MINU, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b000101: d = '{default: '0, valid: 1'b1, op: OP_MIN,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b000110: d = '{default: '0, valid: 1'b1, op: OP_MAXU, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b000111: d = '{default: '0, valid: 1'b1, op: OP_MAX,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001001: d = '{default: '0, valid: 1'b1, op: OP_AND,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001010: d = '{default: '0, valid: 1'b1, op: OP_OR,   vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001011: d = '{default: '0, valid: 1'b1, op: OP_XOR,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001100: d = '{default: '0, valid: 1'b1, op: OP_GATHER, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          // ---- FV-09：移位 / 饱和 / 定点 / 带进位（.vv）-----------------
          //   编码 = Xuantie 工具链 objdump 实测（2026-12-11）：
          //     vsll=100101 vsrl=101000 vsra=101001（OPIVV/OPIVX/OPIVI 同值）
          //     vsaddu=100000 vssubu=100010 vsmul=100111（vssubu/vsmul 无 .vi）
          //     vadc=010000 vsbc=010010 vmadc=010001 vmsbc=010011
          6'b100101: d = '{default: '0, valid: 1'b1, op: OP_SLL,   vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b101000: d = '{default: '0, valid: 1'b1, op: OP_SRL,   vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b101001: d = '{default: '0, valid: 1'b1, op: OP_SRA,   vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b100000: d = '{default: '0, valid: 1'b1, op: OP_SADDU, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b100010: d = '{default: '0, valid: 1'b1, op: OP_SSUBU, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b100111: d = '{default: '0, valid: 1'b1, op: OP_SMUL,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          // vadc/vsbc **只有掩码形**（进位入 = v0）⇒ vm_fixed=1/vm_val=0；
          //   vmadc/vmsbc 兼有 .vv(vm=1)/.vvm(vm=0) ⇒ vm_fixed=0（两形都收）。
          6'b010000: d = '{default: '0, valid: 1'b1, op: OP_VADC,  vx: 1'b0, vm_fixed: 1'b1, vm_val: 1'b0};
          6'b010001: d = '{default: '0, valid: 1'b1, op: OP_VMADC, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b010010: d = '{default: '0, valid: 1'b1, op: OP_VSBC,  vx: 1'b0, vm_fixed: 1'b1, vm_val: 1'b0};
          6'b010011: d = '{default: '0, valid: 1'b1, op: OP_VMSBC, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b010111: begin
            if (w[25]) d = '{default: '0, valid: 1'b1, op: OP_VMV, vx: 1'b0, vm_fixed: 1'b1, vm_val: 1'b1};
            else       d = '{default: '0, valid: 1'b1, op: OP_MERGE, vx: 1'b0, vm_fixed: 1'b1, vm_val: 1'b0};
          end
          6'b011000: d = '{default: '0, valid: 1'b1, op: OP_EQ,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b011001: d = '{default: '0, valid: 1'b1, op: OP_NE,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b011010: d = '{default: '0, valid: 1'b1, op: OP_LTU, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b011011: d = '{default: '0, valid: 1'b1, op: OP_LT,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b011100: d = '{default: '0, valid: 1'b1, op: OP_LEU, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b011101: d = '{default: '0, valid: 1'b1, op: OP_LE,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          // 011110/011111（vmsgtu/vmsgt）没有 .vv 形式
          default:   d = '{default: '0, valid: 1'b0, op: OP_ADD, vx: 1'b0,
                          vm_fixed: 1'b0, vm_val: 1'b0, red_sel: 3'd0};
        endcase
        // vmv.v.v 的源在 **vs1 域**（汇编器实测：vmv.v.v v1,v2 ⇒ vs1=2、
        // vs2=0）；vs2 字段必须为 0（非 0 = 保留编码，illegal）。
        if (d.valid && (d.op == OP_VMV) && (w[24:20] != 5'd0))
          d.valid = 1'b0;
      end
      3'b100: begin   // OPIVX
        unique case (w[31:26])
          6'b000000: d = '{default: '0, valid: 1'b1, op: OP_ADD,  vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b000010: d = '{default: '0, valid: 1'b1, op: OP_SUB,  vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b000100: d = '{default: '0, valid: 1'b1, op: OP_MINU, vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b000101: d = '{default: '0, valid: 1'b1, op: OP_MIN,  vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b000110: d = '{default: '0, valid: 1'b1, op: OP_MAXU, vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b000111: d = '{default: '0, valid: 1'b1, op: OP_MAX,  vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001001: d = '{default: '0, valid: 1'b1, op: OP_AND,  vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001010: d = '{default: '0, valid: 1'b1, op: OP_OR,   vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001011: d = '{default: '0, valid: 1'b1, op: OP_XOR,  vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001100: d = '{default: '0, valid: 1'b1, op: OP_GATHER, vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          // ---- FV-09：移位 / 饱和 / 定点 / 带进位（.vx）-----------------
          6'b100101: d = '{default: '0, valid: 1'b1, op: OP_SLL,   vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b101000: d = '{default: '0, valid: 1'b1, op: OP_SRL,   vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b101001: d = '{default: '0, valid: 1'b1, op: OP_SRA,   vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b100000: d = '{default: '0, valid: 1'b1, op: OP_SADDU, vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b100010: d = '{default: '0, valid: 1'b1, op: OP_SSUBU, vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b100111: d = '{default: '0, valid: 1'b1, op: OP_SMUL,  vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b010000: d = '{default: '0, valid: 1'b1, op: OP_VADC,  vx: 1'b1, vm_fixed: 1'b1, vm_val: 1'b0};
          6'b010001: d = '{default: '0, valid: 1'b1, op: OP_VMADC, vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b010010: d = '{default: '0, valid: 1'b1, op: OP_VSBC,  vx: 1'b1, vm_fixed: 1'b1, vm_val: 1'b0};
          6'b010011: d = '{default: '0, valid: 1'b1, op: OP_VMSBC, vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001110: d = '{default: '0, valid: 1'b1, op: OP_SLIDEUP,   vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001111: d = '{default: '0, valid: 1'b1, op: OP_SLIDEDOWN, vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b010111: begin
            // vmv.v.x（vm 必须 1）；vm=0 的该编码保留
            if (w[25]) d = '{default: '0, valid: 1'b1, op: OP_MERGE, vx: 1'b1, vm_fixed: 1'b1, vm_val: 1'b1};
          end
          6'b011000: d = '{default: '0, valid: 1'b1, op: OP_EQ,  vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b011001: d = '{default: '0, valid: 1'b1, op: OP_NE,  vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b011010: d = '{default: '0, valid: 1'b1, op: OP_LTU, vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b011011: d = '{default: '0, valid: 1'b1, op: OP_LT,  vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b011100: d = '{default: '0, valid: 1'b1, op: OP_LEU, vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b011101: d = '{default: '0, valid: 1'b1, op: OP_LE,  vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b011110: d = '{default: '0, valid: 1'b1, op: OP_GTU, vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b011111: d = '{default: '0, valid: 1'b1, op: OP_GT,  vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          default: ;
        endcase
      end
      3'b011: begin   // OPIVI
        unique case (w[31:26])
          6'b000000: d = '{default: '0, valid: 1'b1, op: OP_ADD,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b000011: d = '{default: '0, valid: 1'b1, op: OP_RSUB, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001001: d = '{default: '0, valid: 1'b1, op: OP_AND,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001010: d = '{default: '0, valid: 1'b1, op: OP_OR,   vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001011: d = '{default: '0, valid: 1'b1, op: OP_XOR,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001100: d = '{default: '0, valid: 1'b1, op: OP_GATHER, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001110: d = '{default: '0, valid: 1'b1, op: OP_SLIDEUP,   vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001111: d = '{default: '0, valid: 1'b1, op: OP_SLIDEDOWN, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          // ---- FV-09：移位 / 饱和加 / 带进位（.vi）------------------------
          //   OPIVI 只定义 vsll/vsrl/vsra.vi、vsaddu.vi、vadc.vim、vmadc.vi/.vim；
          //   vssubu/vsmul/vsbc/vmsbc **没有** .vi 形（保持非法）。
          6'b100101: d = '{default: '0, valid: 1'b1, op: OP_SLL,   vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b101000: d = '{default: '0, valid: 1'b1, op: OP_SRL,   vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b101001: d = '{default: '0, valid: 1'b1, op: OP_SRA,   vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b100000: d = '{default: '0, valid: 1'b1, op: OP_SADDU, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b010000: d = '{default: '0, valid: 1'b1, op: OP_VADC,  vx: 1'b0, vm_fixed: 1'b1, vm_val: 1'b0};
          6'b010001: d = '{default: '0, valid: 1'b1, op: OP_VMADC, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b010111: begin
            // vmv.v.i（vm 必须 1）；vs1 字段承载 imm5（不是寄存器号）
            if (w[25]) d = '{default: '0, valid: 1'b1, op: OP_MERGE, vx: 1'b0, vm_fixed: 1'b1, vm_val: 1'b1};
          end
          6'b011000: d = '{default: '0, valid: 1'b1, op: OP_EQ,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b011001: d = '{default: '0, valid: 1'b1, op: OP_NE,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b011100: d = '{default: '0, valid: 1'b1, op: OP_LEU, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b011101: d = '{default: '0, valid: 1'b1, op: OP_LE,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b011110: d = '{default: '0, valid: 1'b1, op: OP_GTU, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b011111: d = '{default: '0, valid: 1'b1, op: OP_GT,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          // vmsltu.vi / vmslt.vi 不存在；vsub/vmin*/vmax* 无 .vi
          default: ;
        endcase
        // OPIVI 的 b 操作数恒为 imm5（w[19:15] 是立即数，不是 vs1 寄存器号）。
        // 合法项一律打 .vi 位，执行侧据此走标量广播（vu_exec::req_b_scalar）。
        if (d.valid) d.vi = 1'b1;
      end
      3'b110: begin   // OPMVX
        unique case (w[31:26])
          6'b001110: d = '{default: '0, valid: 1'b1, op: OP_SLIDE1UP,   vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001111: d = '{default: '0, valid: 1'b1, op: OP_SLIDE1DOWN, vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          // ---- FV-09：乘 / 乘加 / 平均（.vx；编码 = 工具链 objdump 实测）----
          //   vmulhu=100100 vmul=100101 vmulhsu=100110 vmulh=100111
          //   vaaddu=001000 vaadd=001001（OPMVV/OPMVX，**不在 OPIVV**）
          //   vmadd=101001 vnmsub=101011 vmacc=101101 vnmsac=101111
          //   MAC 族 .vx 的 GPR 在 rs1 域（vd, rs1, vs2；工具链实测）。
          6'b100100: d = '{default: '0, valid: 1'b1, op: OP_MULHU,  vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b100101: d = '{default: '0, valid: 1'b1, op: OP_MUL,    vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b100110: d = '{default: '0, valid: 1'b1, op: OP_MULHSU, vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b100111: d = '{default: '0, valid: 1'b1, op: OP_MULH,   vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001000: d = '{default: '0, valid: 1'b1, op: OP_AADDU,  vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001001: d = '{default: '0, valid: 1'b1, op: OP_AADD,   vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b101001: d = '{default: '0, valid: 1'b1, op: OP_MADD,   vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b101011: d = '{default: '0, valid: 1'b1, op: OP_NMSUB,  vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b101101: d = '{default: '0, valid: 1'b1, op: OP_MACC,   vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b101111: d = '{default: '0, valid: 1'b1, op: OP_NMSAC,  vx: 1'b1, vm_fixed: 1'b0, vm_val: 1'b0};
          default: ;
        endcase
      end
      3'b010: begin   // OPMVV
        unique case (w[31:26])
          // ---- 整型归约 vred*.vs（FV-09 全族）---------------------------
          //   编码（工具链实测 + riscv-opcodes rv_v 同源）：
          //     000000 vredsum / 000001 vredand / 000010 vredor / 000011 vredxor /
          //     000100 vredminu / 000101 vredmin / 000110 vredmaxu / 000111 vredmax
          //   算子 = funct6[2:0] → imm[UOP_VEC_RED_SEL_LSB]（vu_exec 的归约状态机
          //   消费）；结果只写 vd[0]，初值 = vs1[0]，掩码关闭的元素不参与。
          //   **旧实现在这里只收 000000**（其余子码落 default ⇒ illegal），不存在
          //   「子码静默当 vredsum」的放行路径；FV-09 把 8 个子码全部接通。
          6'b000000: d = '{default: '0, valid: 1'b1, op: OP_VRED, vx: 1'b0,
                           vm_fixed: 1'b0, vm_val: 1'b0, red_sel: 3'd0};
          6'b000001: d = '{default: '0, valid: 1'b1, op: OP_VRED, vx: 1'b0,
                           vm_fixed: 1'b0, vm_val: 1'b0, red_sel: 3'd1};
          6'b000010: d = '{default: '0, valid: 1'b1, op: OP_VRED, vx: 1'b0,
                           vm_fixed: 1'b0, vm_val: 1'b0, red_sel: 3'd2};
          6'b000011: d = '{default: '0, valid: 1'b1, op: OP_VRED, vx: 1'b0,
                           vm_fixed: 1'b0, vm_val: 1'b0, red_sel: 3'd3};
          6'b000100: d = '{default: '0, valid: 1'b1, op: OP_VRED, vx: 1'b0,
                           vm_fixed: 1'b0, vm_val: 1'b0, red_sel: 3'd4};
          6'b000101: d = '{default: '0, valid: 1'b1, op: OP_VRED, vx: 1'b0,
                           vm_fixed: 1'b0, vm_val: 1'b0, red_sel: 3'd5};
          6'b000110: d = '{default: '0, valid: 1'b1, op: OP_VRED, vx: 1'b0,
                           vm_fixed: 1'b0, vm_val: 1'b0, red_sel: 3'd6};
          6'b000111: d = '{default: '0, valid: 1'b1, op: OP_VRED, vx: 1'b0,
                           vm_fixed: 1'b0, vm_val: 1'b0, red_sel: 3'd7};
          // ---- FV-09：乘 / 乘加 / 平均 / vid（.vv；OPMVV）----------------
          6'b001000: d = '{default: '0, valid: 1'b1, op: OP_AADDU,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b001001: d = '{default: '0, valid: 1'b1, op: OP_AADD,   vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b100100: d = '{default: '0, valid: 1'b1, op: OP_MULHU,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b100101: d = '{default: '0, valid: 1'b1, op: OP_MUL,    vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b100110: d = '{default: '0, valid: 1'b1, op: OP_MULHSU, vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b100111: d = '{default: '0, valid: 1'b1, op: OP_MULH,   vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b101001: d = '{default: '0, valid: 1'b1, op: OP_MADD,   vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b101011: d = '{default: '0, valid: 1'b1, op: OP_NMSUB,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b101101: d = '{default: '0, valid: 1'b1, op: OP_MACC,   vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b101111: d = '{default: '0, valid: 1'b1, op: OP_NMSAC,  vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          // vid.v：无源寄存器（vs2=0、vs1=10001 是编码固定位，工具链实测
          //   0x5208a0d7；vm 可为 0/1，掩码形合法）。vd[k] = 组内元素号 k。
          6'b010100: d = '{default: '0, valid: 1'b1, op: OP_VID,    vx: 1'b0, vm_fixed: 1'b0, vm_val: 1'b0};
          6'b010111: begin
            // vcompress.vm：vm 必须 1（无掩码形式）；vs1 = 选择子掩码 VR
            if (w[25]) d = '{default: '0, valid: 1'b1, op: OP_COMPRESS, vx: 1'b0, vm_fixed: 1'b1, vm_val: 1'b1};
          end
          default: ;
        endcase
      end
      default: ;   // 001/101 = OPFVV/OPFVF（S5）；111 = vset（上层已接）
    endcase
    return d;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- 译码结果载体 ------------------------------------------------------
  typedef struct packed {
    logic        legal;        // 0 = 非法指令（调用方置 exc_cause=EXC_ILLEGAL）
    fu_e         fu;
    // 执行期操作选择子（数值见 openpif_types_pkg 的 UOP_* 表；interface.md §4.1）
    logic [5:0]  alu_op;
    logic        alu_b_sel;    // 1 = ALU B 口取 imm（OP-IMM/LUI/AUIPC）
    logic [3:0]  br_op;
    logic [4:0]  mdu_op;
    logic [4:0]  fp_op;
    logic [1:0]  fp_fmt;       // 非 FP 指令按 D 填（与 core_top 的默认口径一致）
    logic [1:0]  dst_fmt;
    // FP 请求旁带（interface.md §4 / I-10）：按指令编码给出，非 FP 形式恒 0。
    // 与 uop_t.fp_cmp_sel/fp_int_signed/fp_int_w/fp_neg_prod/fp_neg_add 同宽。
    logic [UOP_FP_CMP_SEL_W-1:0] fp_cmp_sel;  // feq/flt/fle = 0/1/2
    logic        fp_int_signed;               // fcvt int↔fp：rs2[0]=0 → 有符号
    logic [UOP_FP_INT_W_W-1:0] fp_int_w;      // fcvt int↔fp：rs2[1]（0 = W / 1 = L）
    logic        fp_neg_prod;                 // FMA：fnmsub/fnmadd
    logic        fp_neg_add;                  // FMA：fmsub/fnmadd
    logic [4:0]  rs3;          // FMA 的 rs3（inst[31:27]）；其余形式为 0
    // 整数第三源（I-129/I-132）：MAC/CMOV 的 `rd` 旧值。1 ⇔ 本 uop 读 `src_preg[2]`
    // 的整数值；此时 `rs3` 填 rd（架构号），rename 换名时取 rd 的**旧**物理号。
    logic        uses_src2;
    logic [63:0] imm;
    logic [4:0]  rd;           // 架构目的号（f 目的也用同一字段）
    // 第二整数目的（I-110，CustMemPair `th.ldd`）：`rd2 = inst[24:20]`。
    // 与 `rd` 同域（整数 PRF），由 rename 分配到 `dst_preg[1]`；`has_rd2=0` 时
    // 该 uop 只有一个目的（`rd2 == x0` 的 `ldd` 属合法单目的形态，见 isa.md §2.9）。
    logic [4:0]  rd2;
    logic        has_rd2;
    logic [4:0]  rs1;
    logic [4:0]  rs2;          // 无 rs2 的形式为 0
    logic        has_rd;       // 是否写目的
    logic        is_load;
    logic        is_store;
    mem_size_e   mem_size;
    logic        mem_unsigned;
    amo_op_e     amo_op;
    logic        amo_aq;
    logic        amo_rl;
    logic [11:0] csr_addr;
    csr_op_e     csr_op;
    logic        is_branch;
    logic        is_indirect;
    logic        is_call;
    logic        is_ret;
    logic [2:0]  btype;
    logic        serializing;
    logic        is_wfi;
    logic        is_ebreak;
    logic        is_dret;
    logic [2:0]  fp_rm;        // 0-4 静态，7=动态（frm）
    logic [1:0]  fence_pred;   // {PW, PR}
    logic [1:0]  fence_succ;   // {SW, SR}
    logic        fence_tso;
    logic        fence_i;
    logic [2:0]  cbo_op;
    logic        is_cmo;
    // RVV 1.0（P1）：`is_vset` = 命中 vsetvli/vsetvl/vsetivli。**在非法路径上同样
    // 保留**（uop 靠它区分"识别到的 vset 族"与"未知编码"）；编码细分（哪一条、
    // 是否属向量空间）由 `dec_vset_kind()/dec_vec_space()` 现算，不进结构体
    // （无消费者的字段会变成 dec_lane 的隐式未用位）。
    logic        is_vset;
    // S2/M4：数据类向量指令（fu=FU_VEC，走第 9 口）。合法路径置 1；非法路径
    // 恒 0（与 is_vset 的「识别解耦」不同——非法向量不进 dispatch 的向量账目）。
    logic        is_vec;
    logic [2:0]  lat_class;
    logic [3:0]  pred_lat;
  } dec_info_t;

  // ---- RVC 展开结果 ------------------------------------------------------
  typedef struct packed {
    logic        ok;
    logic [31:0] w;
  } dec_rvc_t;

  // =====================================================================
  // 立即数与编码辅助
  // =====================================================================
  /* verilator lint_off UNUSEDSIGNAL */
  // 立即数/编码器是**字段抽取**函数：形参只取编码里该格式用到的位，
  // 其余位本来就无意义（保留位或其它格式的字段），豁免仅限本段。
  function automatic logic [63:0] dec_sext32(input logic [31:0] v);
    return {{32{v[31]}}, v};
  endfunction

  function automatic logic [63:0] imm_i(input logic [31:0] i);
    return dec_sext32({{20{i[31]}}, i[31:20]});
  endfunction

  function automatic logic [63:0] imm_s(input logic [31:0] i);
    return dec_sext32({{20{i[31]}}, i[31:25], i[11:7]});
  endfunction

  function automatic logic [63:0] imm_b(input logic [31:0] i);
    return dec_sext32({{19{i[31]}}, i[31], i[7], i[30:25], i[11:8], 1'b0});
  endfunction

  function automatic logic [63:0] imm_u(input logic [31:0] i);
    return dec_sext32({i[31:12], 12'b0});
  endfunction

  function automatic logic [63:0] imm_j(input logic [31:0] i);
    return dec_sext32({{11{i[31]}}, i[31], i[19:12], i[20], i[30:21], 1'b0});
  endfunction

  // 指令里的 FP 格式码（fmt/rs2 字段：0=S 1=D 2=H 3=Q）→ fp_fmt_e 数值
  // （fpu_pkg 的 FMT_H=0/FMT_S=1/FMT_D=2）。两套编号不同，必须显式换算：
  // 直接透传会把 fadd.s 当成 H、fcvt.s.d 的源/目的弄反。
  function automatic logic [1:0] dec_fp_fmt(input logic [1:0] code);
    case (code)
      2'b00:   return 2'd1;   // S
      2'b01:   return 2'd2;   // D
      2'b10:   return 2'd0;   // H
      default: return 2'd2;   // Q/保留：非法指令不会到达执行级，取 D 只为确定值
    endcase
  endfunction

  // ---- CustCmo 编码判定（I-101；isa.md §2.10 / cmo.md §2）---------------
  // 布局：opcode = custom-0(0x0b)、funct3 = 0、rd = 0、inst[31:26] = 0；
  //       bit25 = 1 ⇒ 指令携带 rs1（按行/按 set-way），0 ⇒ rs1 字段必须为 0
  //       （整表操作）。合法操作号 = 表 3.9 的 18 条 L1 CMO + 3 条 l2cache.*。
  // 本核把这些指令退化为**串行化空操作**（不做任何 cacheop），退化口径写在
  // `dec32` 的 7'h0b 分支上；这里的判定只负责「编码合法 ⇒ 可译码/可退休」。
  function automatic logic xth_cmo_legal(input logic [11:0] f12,
                                         input logic [4:0]  rs1_f);
    logic [4:0] op;
    logic       has_rs1;
    op      = f12[4:0];
    has_rs1 = f12[5];
    if (f12[11:6] != 6'd0) return 1'b0;   // bits31:26 保留
    case (op)
      // dcache.(c/i)all 与 (c/is)w 共用操作号，靠 bit25 区分
      5'h01, 5'h02, 5'h03: return has_rs1 || (rs1_f == 5'd0);
      // icache.iall（bit25=0）/ icache.iva（bit25=1）
      5'h10:               return has_rs1 || (rs1_f == 5'd0);
      5'h11:               return !has_rs1 && (rs1_f == 5'd0);   // icache.ialls
      5'h15, 5'h16, 5'h17: return !has_rs1 && (rs1_f == 5'd0);   // l2cache.*
      // 按行/按 set-way（dcache.cval1/cva/iva/civa/cpal1/cpa/ipa/cipa、icache.ipa）
      5'h04, 5'h05, 5'h06, 5'h07, 5'h08, 5'h09, 5'h0a, 5'h0b, 5'h18:
                           return has_rs1;
      default:             return 1'b0;
    endcase
  endfunction

  // ---- CustCmo 的三个「整表」操作号 → 维护类型（I-634）------------------
  // 只对 bit25=0（整表/整 L1）形态给 kind；bit25=1 的 cpal1/cval1 等整行/按 set
  // 操作仍返回 2'b00（当前不实现真实 cacheop）。编码来源同 `xth_cmo_legal`
  // （isa.md §2.10 表 3.9）：op=00001 dcache.call、00011 dcache.ciall、00010 dcache.iall。
  function automatic logic [1:0] xth_cmo_kind(input logic [11:0] f12);
    if (f12[11:6] != 6'd0 || f12[5] != 1'b0) return 2'b00;  // 非整表形态
    case (f12[4:0])
      5'h01:   return 2'b01;   // th.dcache.call  : clean all
      5'h03:   return 2'b10;   // th.dcache.ciall : clean + invalidate all
      5'h02:   return 2'b11;   // th.dcache.iall  : invalidate all
      default: return 2'b00;
    endcase
  endfunction

  // ---- CustCmo I 侧（icache.*）操作号（I-593）---------------------------
  // 与 `xth_cmo_legal` 的 icache 行同口径（isa.md §2.10 表 3.9 / 编码取证 =
  // verification/tb/unit/decode/directed_vectors.txt 行样）：
  //   2'b01 = 整表类：icache.iall（op=0x10、bit25=0、rs1=x0）、
  //                   icache.ialls（op=0x11、无 rs1）
  //   2'b10 = 行类  ：icache.iva（op=0x10、bit25=1、rs1=VA）、
  //                   icache.ipa（op=0x18、bit25=1、rs1=PA）
  //   2'b00 = 非 I 侧 / 非法形态（含 dcache 全族——dcache 侧语义由
  //                   `xth_cmo_kind` 描述，本函数不改它）。
  // D 侧整表 op（0x01/0x02/0x03）与按行 dcache（0x04..0x0b）一律 2'b00：
  // 两条函数的正交性由 legal 表的 op 划分保证（无重叠操作号）。
  function automatic logic [1:0] xth_icmo_op(input logic [11:0] f12,
                                             input logic [4:0]  rs1_f);
    if (f12[11:6] != 6'd0) return 2'b00;   // bits31:26 保留
    case (f12[4:0])
      5'h10:     return f12[5] ? 2'b10
                    : ((rs1_f == 5'd0) ? 2'b01 : 2'b00);
      5'h11:     return (rs1_f == 5'd0) ? 2'b01 : 2'b00;
      5'h18:     return f12[5] ? 2'b10 : 2'b00;
      default:   return 2'b00;
    endcase
  endfunction

  // ---- CustCmo L2 侧（l2cache.*）子操作号（I-594）-----------------------
  // 编码（C906 译码器取证，isa.md §2.10）：op=0x15 call / 0x16 iall / 0x17 ciall，
  // bit25=0、rs1=x0（legal 表 5'h15/16/17 行）。子操作沿用 L2 的 wstrb[1:0] 口径
  // （spec/ip/cmo.md §1.3）：0=clean（保留行）、1=flush（clean+invalidate）、
  // 2=invalidate；2'b11 = 非 l2cache / 非法形态。
  function automatic logic [1:0] xth_l2cmo_subop(input logic [11:0] f12);
    if (f12[11:6] != 6'd0 || f12[5] != 1'b0) return 2'b11;
    case (f12[4:0])
      5'h15:     return 2'd0;   // th.l2cache.call  : clean all（行保留）
      5'h16:     return 2'd2;   // th.l2cache.iall  : invalidate all（不写回）
      5'h17:     return 2'd1;   // th.l2cache.ciall : clean + invalidate all
      default:   return 2'b11;
    endcase
  endfunction

  // ---- CustCmo 按行 dcache CMO 操作号（I-595）---------------------------
  // 编码（bit25=1 携带 rs1，bits24:20=操作号；isa.md §2.10 / cmo.md §2）：
  //   op=4 cval1  ：L1D 单行 clean（仅 L1，VA）        → L1D op=00
  //   op=5 cva    ：L1D 单行 clean + L2 子操作 0(clean) → L1D op=00
  //   op=6 iva    ：L1D 单行 invalidate + L2 子操作 2   → L1D op=01
  //   op=7 civa   ：L1D clean+inval + L2 子操作 1(flush)→ L1D op=10
  //   op=8 cpal1  ：L1D 单行 clean（仅 L1，PA）        → L1D op=00
  //   op=9 cpa    ：同 cva（PA）
  //   op=A ipa    ：同 iva（PA）
  //   op=B cipa   ：同 civa（PA）
  // 返回 {valid, l2_en, l2_subop[1:0], l1d_op[1:0]}（6 bit）；l2 子操作沿用 L2 的
  // wstrb[1:0] 口径（0=clean 1=flush 2=invalidate）。VA 类（cva/civa/iva/cval1）
  // 按「有效地址==物理地址」口径执行（U-ISA-5/ISA-P-5 遗留，与本表 cva 行一致）。
  // 显式拼接（不用 7'b1_1_10_01 这类缩位字面量：6 位数字在 7 位宽度里 MSB 补 0
  // 会使 valid 错位到 [5]，is_dcmo 恒 0 —— 全部退化为屏障且单元 TB 探不到）。
  function automatic logic [5:0] xth_dcmo_line(input logic [11:0] f12);
    if (f12[11:6] != 6'd0 || f12[5] != 1'b1) return 6'd0;
    case (f12[4:0])
      5'h04:     return {1'b1, 1'b0, 2'b00, 2'b00};   // cval1：仅 L1，clean
      5'h05:     return {1'b1, 1'b1, 2'b00, 2'b00};   // cva：L2 clean，clean
      5'h06:     return {1'b1, 1'b1, 2'b10, 2'b01};   // iva：L2 invalidate，inval
      5'h07:     return {1'b1, 1'b1, 2'b01, 2'b10};   // civa：L2 flush，clean+inval
      5'h08:     return {1'b1, 1'b0, 2'b00, 2'b00};   // cpal1：仅 L1，clean
      5'h09:     return {1'b1, 1'b1, 2'b00, 2'b00};   // cpa：同 cva（PA）
      5'h0a:     return {1'b1, 1'b1, 2'b10, 2'b01};   // ipa：同 iva（PA）
      5'h0b:     return {1'b1, 1'b1, 2'b01, 2'b10};   // cipa：同 civa（PA）
      default:   return 6'd0;
    endcase
  endfunction

  // ---- RVC 展开用的规范编码器 -------------------------------------------
  // A-169（spec/csr.md:309）：整条指令是否属 **th.*cache.* 21 条**。
  //   发射口（core_top）没有 `uop.is_cmo`（IQ 不回传该位），故与 is_mret/is_wfi
  //   同法按架构编码重建；编码口径**唯一**复用 `xth_cmo_legal`。
  //   **必须同时判 opcode = custom-0 (0x0b)**：`xth_cmo_legal` 只按 f12 位段判，
  //   而同一 f12 位段在别的 opcode 上合法（如 vsetvli 的 vtypei=0x01 且 rs1=x0，
  //   f12 恰为 CMO 的 `dcache.call` 形态）—— 漏掉 opcode 会把 vset 误判成 CMO。
  function automatic logic xth_is_cache(input logic [31:0] inst);
    return (inst[6:0] == 7'h0b) && xth_cmo_legal(inst[31:20], inst[19:15]);
  endfunction

  // ---- CustVdot（`vmaqa*`，14 条；G2a）-------------------------------------
  // 编码取证（工具链实测）：opcode = 0x0b（CUSTOM-0）、funct3 = 110、bit25 = vm；
  //   funct6（insn[31:26]）∈ {100000 vmaqa.vv, 100010 vmaqau.vv, 100100 vmaqasu.vv,
  //                          100001 vmaqa.vx, 100011 vmaqau.vx, 100101 vmaqasu.vx,
  //                          100111 vmaqaus.vx}（`vmaqaus.vv` 不存在）。
  //   实测样例：0x8231608b / 0x8031608b / 0x8e25608b / 0x9c25608b。
  // 判定只看形状（funct6 + funct3 + opcode）；vm 位不参与识别（只在执行侧用）。
  function automatic logic xth_is_vdot(input logic [31:0] inst);
    if (inst[6:0] != 7'h0b || inst[14:12] != 3'b110) return 1'b0;
    unique case (inst[31:26])
      6'b100000, 6'b100010, 6'b100100,
      6'b100001, 6'b100011, 6'b100101, 6'b100111: return 1'b1;
      default: return 1'b0;
    endcase
  endfunction

  function automatic logic [31:0] enc_i(input logic [6:0] op, input logic [4:0] rd,
                                        input logic [2:0] f3, input logic [4:0] rs1,
                                        input logic [11:0] imm);
    return {imm, rs1, f3, rd, op};
  endfunction

  function automatic logic [31:0] enc_r(input logic [6:0] op, input logic [4:0] rd,
                                        input logic [2:0] f3, input logic [4:0] rs1,
                                        input logic [4:0] rs2, input logic [6:0] f7);
    return {f7, rs2, rs1, f3, rd, op};
  endfunction

  function automatic logic [31:0] enc_s(input logic [6:0] op, input logic [2:0] f3,
                                        input logic [4:0] rs1, input logic [4:0] rs2,
                                        input logic [11:0] imm);
    return {imm[11:5], rs2, rs1, f3, imm[4:0], op};
  endfunction

  function automatic logic [31:0] enc_b(input logic [6:0] op, input logic [2:0] f3,
                                        input logic [4:0] rs1, input logic [4:0] rs2,
                                        input logic [12:0] imm);
    return {imm[12], imm[10:5], rs2, rs1, f3, imm[4:1], imm[11], op};
  endfunction

  function automatic logic [31:0] enc_u(input logic [6:0] op, input logic [4:0] rd,
                                        input logic [31:0] imm);
    return {imm[31:12], rd, op};
  endfunction

  function automatic logic [31:0] enc_j(input logic [6:0] op, input logic [4:0] rd,
                                        input logic [20:0] imm);
    return {imm[20], imm[10:1], imm[11], imm[19:12], rd, op};
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // =====================================================================
  // RVC 16 → 32 规范展开（RV64GC + Zcb）
  //   Zca/Zcd（基础 C，含 C.FLD/C.FSD/C.FLDSP/C.FSDSP）恒实现——RV64GC 的 D 扩展
  //   已包含 Zcd，C.FLD* 在现代工具链的栈帧里普遍出现，不受 ENABLE_ZC 门控。
  //   ENABLE_ZC=0 ⇒ Zcb 全部编码（含其保留子编码）按非法指令处理；
  //   Zcmp/Zcmt 不在实现集合内，其编码空间恒非法（不受 ENABLE_ZC 影响）。
  // =====================================================================
  function automatic dec_rvc_t dec_rvc(input logic [15:0] h);
    dec_rvc_t r;
    logic [1:0]  q;
    logic [2:0]  f3;
    logic [4:0]  rd;
    logic [4:0]  rs2;
    logic [5:0]  ci6;
    logic [11:0] ci12;
    logic [9:0]  u10;
    logic [11:0] u12;
    logic [12:0] b13;
    logic [20:0] j21;

    r    = '{ok: 1'b0, w: 32'd0};
    q    = h[1:0];
    f3   = h[15:13];
    rd   = h[11:7];
    rs2  = h[6:2];
    ci6  = {h[12], h[6:2]};
    ci12 = {{6{ci6[5]}}, ci6};
    u10  = 10'd0;
    u12  = 12'd0;
    b13  = 13'd0;
    j21  = 21'd0;

    case (q)
      // ------------------------------------------------------------------
      2'b00: begin
        case (f3)
          3'b000: begin  // C.ADDI4SPN
            u10  = {h[10:7], h[12:11], h[5], h[6], 2'b00};
            r.ok = (h != 16'd0) && (u10 != 10'd0);
            r.w  = enc_i(7'h13, {2'b01, h[4:2]}, 3'b000, 5'd2, {2'b00, u10});
          end
          3'b001: begin  // C.FLD（D，不受 Zfh 门控）
            u12  = {4'b0000, h[6:5], h[12:10], 3'b000};
            r.ok = 1'b1;
            r.w  = enc_i(7'h07, {2'b01, h[4:2]}, 3'b011, {2'b01, h[9:7]}, u12);
          end
          3'b010: begin  // C.LW
            u12  = {5'b00000, h[5], h[12:10], h[6], 2'b00};
            r.ok = 1'b1;
            r.w  = enc_i(7'h03, {2'b01, h[4:2]}, 3'b010, {2'b01, h[9:7]}, u12);
          end
          3'b011: begin  // C.LD（RV64）
            u12  = {4'b0000, h[6:5], h[12:10], 3'b000};
            r.ok = 1'b1;
            r.w  = enc_i(7'h03, {2'b01, h[4:2]}, 3'b011, {2'b01, h[9:7]}, u12);
          end
          3'b101: begin  // C.FSD
            u12  = {4'b0000, h[6:5], h[12:10], 3'b000};
            r.ok = 1'b1;
            r.w  = enc_s(7'h27, 3'b011, {2'b01, h[9:7]}, {2'b01, h[4:2]}, u12);
          end
          3'b110: begin  // C.SW
            u12  = {5'b00000, h[5], h[12:10], h[6], 2'b00};
            r.ok = 1'b1;
            r.w  = enc_s(7'h23, 3'b010, {2'b01, h[9:7]}, {2'b01, h[4:2]}, u12);
          end
          3'b111: begin  // C.SD（RV64）
            u12  = {4'b0000, h[6:5], h[12:10], 3'b000};
            r.ok = 1'b1;
            r.w  = enc_s(7'h23, 3'b011, {2'b01, h[9:7]}, {2'b01, h[4:2]}, u12);
          end
          3'b100: begin  // Zcb load/store（ENABLE_ZC 门控）
            // 编码取证（Zc 1.0 §Zcb；xpack binutils 2.45 汇编/反汇编逐条对照）：
            //   [12:10]=000 C.LBU  uimm[1:0]={h[5],h[6]}      → lbu
            //   [12:10]=001 h[6]=0 C.LHU / h[6]=1 C.LH，uimm={h[5],1'b0}
            //   [12:10]=010 C.SB   uimm[1:0]={h[5],h[6]}      → sb
            //   [12:10]=011 C.SH   h[6] 恒 0，uimm={h[5],1'b0} → sh
            //   一元（c.zext.b 等）与 c.mul 在 quadrant 1（见 C.MISC-ALU 分支）。
            //   保留：[12:10]=1xx 属 Zcmp/保留空间。
            r.ok = 1'b0;
            if (ENABLE_ZC) begin
              case (h[12:10])
                3'b000: begin  // C.LBU rd', uimm(rs1')
                  r.ok = 1'b1;
                  r.w  = enc_i(7'h03, {2'b01, h[4:2]}, 3'b100, {2'b01, h[9:7]},
                               {10'b0, h[5], h[6]});
                end
                3'b001: begin  // C.LHU / C.LH（h[6]=1 为有符号）
                  r.ok = 1'b1;
                  r.w  = enc_i(7'h03, {2'b01, h[4:2]},
                               h[6] ? 3'b001 : 3'b101, {2'b01, h[9:7]},
                               {10'b0, h[5], 1'b0});
                end
                3'b010: begin  // C.SB rs2', uimm(rs1')
                  r.ok = 1'b1;
                  r.w  = enc_s(7'h23, 3'b000, {2'b01, h[9:7]}, {2'b01, h[4:2]},
                               {10'b0, h[5], h[6]});
                end
                3'b011: begin  // C.SH rs2', uimm(rs1')（h[6] 保留位必须为 0）
                  r.ok = (h[6] == 1'b0);
                  r.w  = enc_s(7'h23, 3'b001, {2'b01, h[9:7]}, {2'b01, h[4:2]},
                               {10'b0, h[5], 1'b0});
                end
                default: r.ok = 1'b0;   // [12:10]=1xx 属 Zcmp/保留空间（不实现）
              endcase
            end
          end
          default: r.ok = 1'b0;
        endcase
      end
      // ------------------------------------------------------------------
      2'b01: begin
        case (f3)
          3'b000: begin  // C.NOP / C.ADDI（rd=x0 为 HINT）
            r.ok = 1'b1;
            if (rd == 5'd0) r.w = enc_i(7'h13, 5'd0, 3'b000, 5'd0, 12'd0);
            else            r.w = enc_i(7'h13, rd, 3'b000, rd, ci12);
          end
          3'b001: begin  // C.ADDIW（RV64）
            r.ok = (rd != 5'd0);
            r.w  = enc_i(7'h1b, rd, 3'b000, rd, ci12);
          end
          3'b010: begin  // C.LI（rd=x0 为 HINT）
            r.ok = 1'b1;
            r.w  = enc_i(7'h13, rd, 3'b000, 5'd0, ci12);
          end
          3'b011: begin  // C.LUI / C.ADDI16SP
            if (rd == 5'd2) begin
              u10  = {h[12], h[4:3], h[5], h[2], h[6], 4'b0000};
              r.ok = (ci6 != 6'd0);
              r.w  = enc_i(7'h13, 5'd2, 3'b000, 5'd2, {{2{h[12]}}, u10});
            end else if (rd == 5'd0) begin
              r.ok = 1'b0;                            // 保留
            end else if (ci6 == 6'd0) begin
              r.ok = 1'b0;                            // C.LUI imm=0 保留
            end else begin
              r.ok = 1'b1;
              r.w  = enc_u(7'h37, rd, {{14{h[12]}}, h[12], h[6:2], 12'b0});
            end
          end
          3'b100: begin  // C.MISC-ALU
            case (h[11:10])
              2'b00: begin  // C.SRLI
                r.ok = 1'b1;
                r.w  = enc_i(7'h13, {2'b01, h[9:7]}, 3'b101, {2'b01, h[9:7]},
                             {6'b000000, h[12], h[6:2]});
              end
              2'b01: begin  // C.SRAI
                r.ok = 1'b1;
                r.w  = enc_i(7'h13, {2'b01, h[9:7]}, 3'b101, {2'b01, h[9:7]},
                             {6'b010000, h[12], h[6:2]});
              end
              2'b10: begin  // C.ANDI
                r.ok = 1'b1;
                r.w  = enc_i(7'h13, {2'b01, h[9:7]}, 3'b111, {2'b01, h[9:7]}, ci12);
              end
              default: begin  // C.SUB/XOR/OR/AND 或 C.SUBW/ADDW/Zcb（[12]=1 且 [6:5]=10/11）
                if (h[12] == 1'b0) begin
                  r.ok = 1'b1;
                  case (h[6:5])
                    2'b00: r.w = enc_r(7'h33, {2'b01, h[9:7]}, 3'b000,
                                       {2'b01, h[9:7]}, {2'b01, h[4:2]}, 7'h20);
                    2'b01: r.w = enc_r(7'h33, {2'b01, h[9:7]}, 3'b100,
                                       {2'b01, h[9:7]}, {2'b01, h[4:2]}, 7'h00);
                    2'b10: r.w = enc_r(7'h33, {2'b01, h[9:7]}, 3'b110,
                                       {2'b01, h[9:7]}, {2'b01, h[4:2]}, 7'h00);
                    default: r.w = enc_r(7'h33, {2'b01, h[9:7]}, 3'b111,
                                         {2'b01, h[9:7]}, {2'b01, h[4:2]}, 7'h00);
                  endcase
                end else begin
                  case (h[6:5])
                    2'b00: begin  // C.SUBW
                      r.ok = 1'b1;
                      r.w  = enc_r(7'h3b, {2'b01, h[9:7]}, 3'b000,
                                   {2'b01, h[9:7]}, {2'b01, h[4:2]}, 7'h20);
                    end
                    2'b01: begin  // C.ADDW
                      r.ok = 1'b1;
                      r.w  = enc_r(7'h3b, {2'b01, h[9:7]}, 3'b000,
                                   {2'b01, h[9:7]}, {2'b01, h[4:2]}, 7'h00);
                    end
                    2'b10: begin  // C.MUL（Zcb；rd'=rs1'，rs2'=[4:2]）
                      r.ok = ENABLE_ZC;
                      if (ENABLE_ZC)
                        r.w = enc_r(7'h33, {2'b01, h[9:7]}, 3'b000,
                                    {2'b01, h[9:7]}, {2'b01, h[4:2]}, 7'h01);
                    end
                    default: begin  // [6:5]=11：Zcb 一元（[4:2] 选 op）
                      r.ok = ENABLE_ZC && (h[4:2] <= 3'b101);
                      if (ENABLE_ZC) begin
                        case (h[4:2])
                          3'b000: r.w = enc_i(7'h13, {2'b01, h[9:7]}, 3'b111,
                                              {2'b01, h[9:7]}, 12'h0ff);      // andi 0xff
                          3'b001: r.w = enc_i(7'h13, {2'b01, h[9:7]}, 3'b001,
                                              {2'b01, h[9:7]}, 12'h604);    // sext.b
                          3'b010: r.w = enc_r(7'h3b, {2'b01, h[9:7]}, 3'b100,
                                              {2'b01, h[9:7]}, 5'd0, 7'h04);  // zext.h
                          3'b011: r.w = enc_i(7'h13, {2'b01, h[9:7]}, 3'b001,
                                              {2'b01, h[9:7]}, 12'h605);    // sext.h
                          3'b100: r.w = enc_r(7'h3b, {2'b01, h[9:7]}, 3'b000,
                                              {2'b01, h[9:7]}, 5'd0, 7'h04);  // add.uw
                          3'b101: r.w = enc_i(7'h13, {2'b01, h[9:7]}, 3'b100,
                                              {2'b01, h[9:7]}, 12'hfff);     // xori -1
                          default: r.w = 32'd0;   // 110/111 保留（r.ok 已置 0）
                        endcase
                      end
                    end
                  endcase
                end
              end
            endcase
          end
          3'b101: begin  // C.J
            j21  = {{9{h[12]}}, h[12], h[8], h[10:9], h[6], h[7], h[2],
                    h[11], h[5:3], 1'b0};
            r.ok = 1'b1;
            r.w  = enc_j(7'h6f, 5'd0, j21);
          end
          3'b110, 3'b111: begin  // C.BEQZ / C.BNEZ
            b13  = {{4{h[12]}}, h[12], h[6:5], h[2], h[11:10], h[4:3], 1'b0};
            r.ok = 1'b1;
            r.w  = enc_b(7'h63, (f3 == 3'b111) ? 3'b001 : 3'b000,
                         {2'b01, h[9:7]}, 5'd0, b13);
          end
          default: r.ok = 1'b0;
        endcase
      end
      // ------------------------------------------------------------------
      2'b10: begin
        case (f3)
          3'b000: begin  // C.SLLI（rd=x0 为 HINT）
            r.ok = 1'b1;
            r.w  = enc_i(7'h13, rd, 3'b001, rd, {6'b000000, h[12], h[6:2]});
          end
          3'b001: begin  // C.FLDSP
            u12  = {3'b000, h[4:2], h[12], h[6:5], 3'b000};
            // **f0 是合法目的寄存器**（I-154）：`rd != x0` 的保留码点规则只适用于
            // 整数形态 C.LWSP/C.LDSP（x0 拿不到 load 结果）；C.FLDSP 的 rd 是
            // fregidx，f0..f31 全部可用。依据（可执行黄金模型 + 工具链三处一致）：
            //   refs/sail-riscv/model/extensions/FD/zcd_insts.sail：C_FLDSP(rd: fregidx)
            //   refs/spike/riscv/insns/c_fldsp.h：WRITE_FRD(...)（无 rd 约束）
            //   binutils 自己会生成 `c.fldsp f0,imm(sp)`（本仓 sleep ELF 的 0x206a）
            // 旧写法 `r.ok = (rd != 5'd0)` 把 f0 判非法 ⇒ sleep 的中断现场恢复
            // （`fld ft0,152(sp)`）在 Verilator 上 cause=2。
            r.ok = 1'b1;
            r.w  = enc_i(7'h07, rd, 3'b011, 5'd2, u12);
          end
          3'b010: begin  // C.LWSP
            u12  = {4'b0000, h[3:2], h[12], h[6:4], 2'b00};
            r.ok = (rd != 5'd0);
            r.w  = enc_i(7'h03, rd, 3'b010, 5'd2, u12);
          end
          3'b011: begin  // C.LDSP
            u12  = {3'b000, h[4:2], h[12], h[6:5], 3'b000};
            r.ok = (rd != 5'd0);
            r.w  = enc_i(7'h03, rd, 3'b011, 5'd2, u12);
          end
          3'b100: begin
            if (h[12] == 1'b0) begin
              if (rs2 == 5'd0) begin
                r.ok = (rd != 5'd0);                  // C.JR（rd=0 属 Zcmt）
                r.w  = enc_i(7'h67, 5'd0, 3'b000, rd, 12'd0);
              end else begin
                r.ok = 1'b1;                          // C.MV（rd=0 为 HINT）
                r.w  = enc_r(7'h33, rd, 3'b000, 5'd0, rs2, 7'h00);
              end
            end else begin
              if ((rd == 5'd0) && (rs2 == 5'd0)) begin
                r.ok = 1'b1;                          // C.EBREAK
                r.w  = 32'h0010_0073;
              end else if (rs2 == 5'd0) begin
                r.ok = (rd != 5'd0);                  // C.JALR（rd=0 保留）
                r.w  = enc_i(7'h67, 5'd1, 3'b000, rd, 12'd0);
              end else begin
                r.ok = 1'b1;                          // C.ADD（rd=0 为 HINT）
                r.w  = enc_r(7'h33, rd, 3'b000, rd, rs2, 7'h00);
              end
            end
          end
          3'b101: begin  // C.FSDSP
            u12  = {3'b000, h[9:7], h[12:10], 3'b000};
            r.ok = 1'b1;
            r.w  = enc_s(7'h27, 3'b011, 5'd2, rs2, u12);
          end
          3'b110: begin  // C.SWSP
            u12  = {4'b0000, h[8:7], h[12:9], 2'b00};
            r.ok = 1'b1;
            r.w  = enc_s(7'h23, 3'b010, 5'd2, rs2, u12);
          end
          default: begin  // C.SDSP
            u12  = {3'b000, h[9:7], h[12:10], 3'b000};
            r.ok = 1'b1;
            r.w  = enc_s(7'h23, 3'b011, 5'd2, rs2, u12);
          end
        endcase
      end
      // ------------------------------------------------------------------
      default: begin
        // q = 2'b11 的 16 bit 槽不是压缩指令：调用方不会走到这里。
        r.ok = 1'b0;
        r.w  = 32'd0;
      end
    endcase
    return r;
  endfunction

  // =====================================================================
  // 32 bit 指令 → dec_info_t
  // =====================================================================
  // `ee`  = MXSTATUS.CUSTISAEE(bit22)、`cop` = MXSTATUS.COPINSTEE(bit24)。
  // `frm` = fcsr.frm（I-150）：rm=DYN 的 FP 指令要靠它判「保留舍入模式 → 非法」。
  // 默认值 (ee=1, cop=0, frm=RNE) 让未改的调用点（单测/直调）保持现行为；
  // **生产路径（dec_lane）一律显式传参**。
  function automatic dec_info_t dec32(input logic [31:0] w,
                                      input logic ee  = 1'b1,
                                      input logic cop = 1'b0,
                                      input logic [2:0] frm = 3'd0);
    dec_info_t r;
    vset_kind_e  vk;
    logic [6:0]  opc;
    logic [2:0]  f3;
    logic [6:0]  f7;
    logic [5:0]  f6;
    logic [4:0]  rd, rs1, rs2;
    logic [4:0]  f5;
    logic [1:0]  fmt;
    logic [11:0] imm12;
    logic [5:0]  sh6;
    logic [4:0]  sh5;
    logic        ret_v;

    r = '{legal: 1'b0, fu: FU_NOP,
          alu_op: UOP_ALU_ADD, alu_b_sel: 1'b0, br_op: UOP_BR_NONE,
          mdu_op: UOP_MDU_MUL, fp_op: UOP_FP_ADD, fp_fmt: UOP_FMT_D,
          dst_fmt: UOP_FMT_D, fp_cmp_sel: '0, fp_int_signed: 1'b0,
          fp_int_w: '0, fp_neg_prod: 1'b0, fp_neg_add: 1'b0, rs3: 5'd0,
          uses_src2: 1'b0, imm: 64'd0, rd: 5'd0, rd2: 5'd0, has_rd2: 1'b0,
          rs1: 5'd0, rs2: 5'd0,
          has_rd: 1'b0, is_load: 1'b0, is_store: 1'b0, mem_size: MEM_B,
          mem_unsigned: 1'b0, amo_op: AMO_NONE, amo_aq: 1'b0, amo_rl: 1'b0,
          csr_addr: 12'd0, csr_op: CSR_NOP, is_branch: 1'b0, is_indirect: 1'b0,
          is_call: 1'b0, is_ret: 1'b0, btype: BT_NONE, serializing: 1'b0,
          is_wfi: 1'b0, is_ebreak: 1'b0, is_dret: 1'b0, fp_rm: 3'd0,
          fence_pred: 2'd0, fence_succ: 2'd0, fence_tso: 1'b0, fence_i: 1'b0,
          cbo_op: 3'd0, is_cmo: 1'b0, is_vset: 1'b0, is_vec: 1'b0,
          lat_class: LAT_FIX1, pred_lat: PL_FIX1};

    opc   = w[6:0];
    f3    = w[14:12];
    f7    = w[31:25];
    f6    = w[31:26];
    rd    = w[11:7];
    rs1   = w[19:15];
    rs2   = w[24:20];
    f5    = w[31:27];
    fmt   = w[26:25];
    imm12 = w[31:20];
    sh6   = w[25:20];
    sh5   = w[24:20];
    ret_v = 1'b0;

    r.rd  = rd;
    r.rs1 = rs1;
    r.rs2 = rs2;
    vk    = dec_vset_kind(w);   // RVV P1：vset 族细类（本函数内多次使用）

    case (opc)
      // ---- U 型 --------------------------------------------------------
      7'h37, 7'h17: begin  // LUI / AUIPC
        r.legal = 1'b1; r.fu = FU_ALU; r.imm = imm_u(w);
        r.has_rd = 1'b1; r.rs1 = 5'd0; r.rs2 = 5'd0;
        r.alu_op = (opc == 7'h37) ? UOP_ALU_LUI : UOP_ALU_AUIPC;
        r.alu_b_sel = 1'b1;                     // B 口承载立即数
      end
      // ---- JAL / JALR --------------------------------------------------
      7'h6f: begin  // JAL
        r.legal = 1'b1; r.fu = FU_BR; r.imm = imm_j(w);
        r.has_rd = 1'b1; r.rs1 = 5'd0; r.rs2 = 5'd0;
        r.is_branch = 1'b1; r.btype = BT_JAL;
        r.is_call = (rd == 5'd1) || (rd == 5'd5);
        r.br_op = UOP_BR_JAL;
      end
      7'h67: begin  // JALR
        ret_v = (rd == 5'd0) && ((rs1 == 5'd1) || (rs1 == 5'd5));
        r.legal = (f3 == 3'b000);
        r.fu = FU_BR; r.imm = imm_i(w);
        r.has_rd = 1'b1; r.rs2 = 5'd0;
        r.is_branch = 1'b1;
        r.is_indirect = 1'b1;
        r.is_call = (rd == 5'd1) || (rd == 5'd5);
        r.is_ret  = ret_v;
        r.btype   = ret_v ? BT_RET : BT_JALR;
        r.br_op   = UOP_BR_JALR;
      end
      // ---- 条件分支 ----------------------------------------------------
      7'h63: begin  // BRANCH
        r.legal = (f3 != 3'b010) && (f3 != 3'b011);
        r.fu = FU_BR; r.imm = imm_b(w);
        r.rd = 5'd0; r.has_rd = 1'b0;
        r.is_branch = 1'b1; r.btype = BT_COND;
        unique case (f3)
          3'b000:  r.br_op = UOP_BR_BEQ;
          3'b001:  r.br_op = UOP_BR_BNE;
          3'b100:  r.br_op = UOP_BR_BLT;
          3'b101:  r.br_op = UOP_BR_BGE;
          3'b110:  r.br_op = UOP_BR_BLTU;
          default: r.br_op = UOP_BR_BGEU;   // 3'b111
        endcase
      end
      // ---- 整数 load ---------------------------------------------------
      7'h03: begin  // LOAD
        r.legal = (f3 != 3'b111);
        r.imm = imm_i(w); r.rs2 = 5'd0;
        r.is_load = 1'b1; r.has_rd = 1'b1;
        r.mem_unsigned = (f3 == 3'b100) || (f3 == 3'b101) || (f3 == 3'b110);
        case (f3)
          3'b000, 3'b100: r.mem_size = MEM_B;      // lb / lbu
          3'b001, 3'b101: r.mem_size = MEM_H;      // lh / lhu
          3'b010, 3'b110: r.mem_size = MEM_W;      // lw / lwu
          default:        r.mem_size = MEM_D;      // ld
        endcase
        r.fu = FU_LSU;
        r.lat_class = LAT_VARLD; r.pred_lat = PL_LOAD;
      end
      // ---- 整数 store --------------------------------------------------
      7'h23: begin  // STORE
        r.legal = 1'b1;
        r.imm = imm_s(w); r.rd = 5'd0; r.has_rd = 1'b0;
        r.is_store = 1'b1;
        case (f3)
          3'b000: r.mem_size = MEM_B;
          3'b001: r.mem_size = MEM_H;
          3'b010: r.mem_size = MEM_W;
          3'b011: r.mem_size = MEM_D;
          default: r.legal = 1'b0;
        endcase
        r.fu = FU_LSU;
        r.lat_class = LAT_FIX1; r.pred_lat = PL_FIX1;   // store 无结果广播
      end
      // ---- OP-IMM（含 Zbb/Zbs 立即数形式）------------------------------
      7'h13: begin
        r.fu = FU_ALU;
        r.has_rd = 1'b1; r.rs2 = 5'd0;
        r.alu_b_sel = 1'b1;                     // 全部 OP-IMM 的 B 口取立即数
        case (f3)
          3'b000, 3'b010, 3'b011, 3'b100, 3'b110, 3'b111: begin
            r.legal = 1'b1;
            r.imm = imm_i(w);
            r.alu_op = (f3 == 3'b000) ? UOP_ALU_ADD  :
                       (f3 == 3'b010) ? UOP_ALU_SLT  :
                       (f3 == 3'b011) ? UOP_ALU_SLTU :
                       (f3 == 3'b100) ? UOP_ALU_XOR  :
                       (f3 == 3'b110) ? UOP_ALU_OR   : UOP_ALU_AND;
          end
          3'b001: begin
            case (f6)
              6'h00: begin  // slli
                r.legal = 1'b1; r.imm = {58'd0, sh6};
                r.alu_op = UOP_ALU_SLL;
              end
              6'h18: begin  // clz/ctz/cpop/sext.b/sext.h
                r.legal = (rs2 <= 5'd2) || (rs2 == 5'd4) || (rs2 == 5'd5);
                r.imm = 64'd0;
                r.alu_op = (rs2 == 5'd0) ? UOP_ALU_CLZ    :
                           (rs2 == 5'd1) ? UOP_ALU_CTZ    :
                           (rs2 == 5'd2) ? UOP_ALU_CPOP   :
                           (rs2 == 5'd4) ? UOP_ALU_SEXT_B : UOP_ALU_SEXT_H;
              end
              6'h0a, 6'h12, 6'h1a: begin  // bseti/bclri/binvi
                r.legal = 1'b1; r.imm = {58'd0, sh6};
                r.alu_op = (f6 == 6'h0a) ? UOP_ALU_BSET  :
                           (f6 == 6'h12) ? UOP_ALU_BCLR  : UOP_ALU_BINV;
              end
              default: r.legal = 1'b0;
            endcase
          end
          default: begin  // f3 == 3'b101
            case (f6)
              6'h00, 6'h10, 6'h18: begin  // srli/srai/rori
                r.legal = 1'b1; r.imm = {58'd0, sh6};
                r.alu_op = (f6 == 6'h00) ? UOP_ALU_SRL :
                           (f6 == 6'h10) ? UOP_ALU_SRA : UOP_ALU_ROR;
              end
              6'h0a: begin  // orc.b（imm=0x287）
                r.legal = (imm12 == 12'h287);
                r.imm = 64'd0;
                r.alu_op = UOP_ALU_ORC_B;
              end
              6'h12: begin  // bexti
                r.legal = 1'b1; r.imm = {58'd0, sh6};
                r.alu_op = UOP_ALU_BEXT;
              end
              6'h1a: begin  // rev8（imm=0x6b8）
                r.legal = (imm12 == 12'h6b8);
                r.imm = 64'd0;
                r.alu_op = UOP_ALU_REV8;
              end
              default: r.legal = 1'b0;
            endcase
          end
        endcase
      end
      // ---- OP（含 M/Zba/Zbb/Zbc/Zbs/Zicond）---------------------------
      7'h33: begin
        r.fu = FU_ALU; r.has_rd = 1'b1;
        case (f7)
          7'h00: begin                              // add sll slt sltu xor srl or and
            r.legal = 1'b1;
            r.alu_op = (f3 == 3'b000) ? UOP_ALU_ADD  :
                       (f3 == 3'b001) ? UOP_ALU_SLL  :
                       (f3 == 3'b010) ? UOP_ALU_SLT  :
                       (f3 == 3'b011) ? UOP_ALU_SLTU :
                       (f3 == 3'b100) ? UOP_ALU_XOR  :
                       (f3 == 3'b101) ? UOP_ALU_SRL  :
                       (f3 == 3'b110) ? UOP_ALU_OR   : UOP_ALU_AND;
          end
          7'h20: begin                              // sub sra/xnor orn andn
            r.legal = (f3 == 3'b000) || (f3 == 3'b100) || (f3 == 3'b101) ||
                      (f3 == 3'b110) || (f3 == 3'b111);
            r.alu_op = (f3 == 3'b000) ? UOP_ALU_SUB  :
                       (f3 == 3'b100) ? UOP_ALU_XNOR :
                       (f3 == 3'b101) ? UOP_ALU_SRA  :
                       (f3 == 3'b110) ? UOP_ALU_ORN  : UOP_ALU_ANDN;
          end
          7'h01: begin                              // M
            r.legal = 1'b1;
            if (f3 <= 3'b011) begin
              r.fu = FU_MUL; r.lat_class = LAT_MUL; r.pred_lat = PL_MUL;
              r.mdu_op = (f3 == 3'b000) ? UOP_MDU_MUL    :
                         (f3 == 3'b001) ? UOP_MDU_MULH   :
                         (f3 == 3'b010) ? UOP_MDU_MULHSU : UOP_MDU_MULHU;
            end else begin
              r.fu = FU_DIV; r.lat_class = LAT_VARDIV; r.pred_lat = PL_DIV;
              r.mdu_op = (f3 == 3'b100) ? UOP_MDU_DIV  :
                         (f3 == 3'b101) ? UOP_MDU_DIVU :
                         (f3 == 3'b110) ? UOP_MDU_REM  : UOP_MDU_REMU;
            end
          end
          7'h10: begin                              // sh1add/sh2add/sh3add
            r.legal = (f3 == 3'b010) || (f3 == 3'b100) || (f3 == 3'b110);
            r.alu_op = (f3 == 3'b010) ? UOP_ALU_SH1ADD :
                       (f3 == 3'b100) ? UOP_ALU_SH2ADD : UOP_ALU_SH3ADD;
          end
          7'h05: begin                              // clmul* / min/max
            r.legal = 1'b1;
            case (f3)
              3'b001, 3'b010, 3'b011: begin
                r.fu = FU_MUL; r.lat_class = LAT_MUL; r.pred_lat = PL_MUL;
                r.mdu_op = (f3 == 3'b001) ? UOP_MDU_CLMUL  :
                           (f3 == 3'b010) ? UOP_MDU_CLMULR : UOP_MDU_CLMULH;
              end
              3'b100, 3'b101, 3'b110, 3'b111: begin   // min/minu/max/maxu
                r.alu_op = (f3 == 3'b100) ? UOP_ALU_MIN  :
                           (f3 == 3'b101) ? UOP_ALU_MINU :
                           (f3 == 3'b110) ? UOP_ALU_MAX  : UOP_ALU_MAXU;
              end
              default: r.legal = 1'b0;
            endcase
          end
          7'h30: begin                              // rol/ror
            r.legal = (f3 == 3'b001) || (f3 == 3'b101);
            r.alu_op = (f3 == 3'b001) ? UOP_ALU_ROL : UOP_ALU_ROR;
          end
          7'h14: begin                              // bset
            r.legal = (f3 == 3'b001);
            r.alu_op = UOP_ALU_BSET;
          end
          7'h24: begin                              // bclr/bext
            r.legal = (f3 == 3'b001) || (f3 == 3'b101);
            r.alu_op = (f3 == 3'b001) ? UOP_ALU_BCLR : UOP_ALU_BEXT;
          end
          7'h34: begin                              // binv
            r.legal = (f3 == 3'b001);
            r.alu_op = UOP_ALU_BINV;
          end
          7'h07: begin                              // czero.eqz/nez
            r.legal = (f3 == 3'b101) || (f3 == 3'b111);
            r.alu_op = (f3 == 3'b101) ? UOP_ALU_CZERO_EQZ : UOP_ALU_CZERO_NEZ;
          end
          default: r.legal = 1'b0;
        endcase
      end
      // ---- OP-IMM-32 ---------------------------------------------------
      7'h1b: begin
        r.fu = FU_ALU; r.has_rd = 1'b1; r.rs2 = 5'd0;
        r.alu_b_sel = 1'b1;
        case (f3)
          3'b000: begin
            r.legal = 1'b1; r.imm = imm_i(w);          // addiw
            r.alu_op = UOP_ALU_ADDW;
          end
          3'b001: begin
            case (f6)
              6'h00: begin  // slliw（bit25 必须 0）
                r.legal = 1'b1; r.imm = {59'd0, sh5};
                r.alu_op = UOP_ALU_SLLW;
              end
              6'h02: begin  // slli.uw（6 bit shamt）
                r.legal = 1'b1; r.imm = {58'd0, sh6};
                r.alu_op = UOP_ALU_SLLI_UW;
              end
              6'h18: begin  // clzw/ctzw/cpopw
                r.legal = (sh5 <= 5'd2);
                r.imm = {59'd0, sh5};
                r.alu_op = (sh5 == 5'd0) ? UOP_ALU_CLZW :
                           (sh5 == 5'd1) ? UOP_ALU_CTZW : UOP_ALU_CPOPW;
              end
              default: r.legal = 1'b0;
            endcase
          end
          3'b101: begin
            case (f6)
              6'h00, 6'h10, 6'h18: begin  // srliw/sraiw/roriw（bit25 必须 0）
                r.legal = (w[25] == 1'b0);
                r.imm = {59'd0, sh5};
                r.alu_op = (f6 == 6'h00) ? UOP_ALU_SRLW :
                           (f6 == 6'h10) ? UOP_ALU_SRAW : UOP_ALU_RORW;
              end
              default: r.legal = 1'b0;
            endcase
          end
          default: r.legal = 1'b0;
        endcase
      end
      // ---- OP-32（含 Zba/Zbb/M）---------------------------------------
      7'h3b: begin
        r.fu = FU_ALU; r.has_rd = 1'b1;
        case (f7)
          7'h00: begin
            r.legal = (f3 == 3'b000) || (f3 == 3'b001) || (f3 == 3'b101);
            r.alu_op = (f3 == 3'b000) ? UOP_ALU_ADDW :
                       (f3 == 3'b001) ? UOP_ALU_SLLW : UOP_ALU_SRLW;
          end
          7'h20: begin
            r.legal = (f3 == 3'b000) || (f3 == 3'b101);
            r.alu_op = (f3 == 3'b000) ? UOP_ALU_SUBW : UOP_ALU_SRAW;
          end
          7'h30: begin                              // rolw/rorw
            r.legal = (f3 == 3'b001) || (f3 == 3'b101);
            r.alu_op = (f3 == 3'b001) ? UOP_ALU_ROLW : UOP_ALU_RORW;
          end
          7'h01: begin
            r.legal = 1'b1;
            if (f3 == 3'b000) begin
              r.fu = FU_MUL; r.lat_class = LAT_MUL; r.pred_lat = PL_MUL;
              r.mdu_op = UOP_MDU_MULW;
            end else if (f3 >= 3'b100) begin
              r.fu = FU_DIV; r.lat_class = LAT_VARDIV; r.pred_lat = PL_DIVW;
              r.mdu_op = (f3 == 3'b100) ? UOP_MDU_DIVW  :
                         (f3 == 3'b101) ? UOP_MDU_DIVUW :
                         (f3 == 3'b110) ? UOP_MDU_REMW  : UOP_MDU_REMUW;
            end else begin
              r.legal = 1'b0;
            end
          end
          7'h04: begin
            if (f3 == 3'b000) begin
              r.legal = 1'b1;                           // add.uw
              r.alu_op = UOP_ALU_ADD_UW;
            end else if (f3 == 3'b100) begin
              r.legal = (rs2 == 5'd0);                  // zext.h
              r.alu_op = UOP_ALU_ZEXT_H;
            end else begin
              r.legal = 1'b0;
            end
          end
          7'h10: begin                              // sh*add.uw
            r.legal = (f3 == 3'b010) || (f3 == 3'b100) || (f3 == 3'b110);
            r.alu_op = (f3 == 3'b010) ? UOP_ALU_SH1ADD_UW :
                       (f3 == 3'b100) ? UOP_ALU_SH2ADD_UW : UOP_ALU_SH3ADD_UW;
          end
          default: r.legal = 1'b0;
        endcase
      end
      // ---- AMO / LR / SC ----------------------------------------------
      7'h2f: begin
        r.fu = FU_AMO;
        r.legal = (f3 == 3'b010) || (f3 == 3'b011);
        r.mem_size = (f3 == 3'b011) ? MEM_D : MEM_W;
        r.mem_unsigned = 1'b0;
        r.amo_aq = w[26];
        r.amo_rl = w[25];
        case (f5)
          5'h02: begin  // LR
            r.amo_op = AMO_LR;
            r.legal = r.legal && (rs2 == 5'd0);
            r.has_rd = 1'b1; r.is_load = 1'b1; r.rs2 = 5'd0;
          end
          5'h03: begin  // SC
            r.amo_op = AMO_SC; r.has_rd = 1'b1; r.is_store = 1'b1;
          end
          5'h01: r.amo_op = AMO_SWAP;
          5'h00: r.amo_op = AMO_ADD;
          5'h04: r.amo_op = AMO_XOR;
          5'h0c: r.amo_op = AMO_AND;
          5'h08: r.amo_op = AMO_OR;
          5'h10: r.amo_op = AMO_MIN;
          5'h14: r.amo_op = AMO_MAX;
          5'h18: r.amo_op = AMO_MINU;
          5'h1c: r.amo_op = AMO_MAXU;
          default: r.legal = 1'b0;
        endcase
        if ((r.amo_op != AMO_LR) && (r.amo_op != AMO_SC) && (r.amo_op != AMO_NONE)) begin
          r.has_rd = 1'b1; r.is_load = 1'b1; r.is_store = 1'b1;
        end
        r.lat_class = LAT_VARLD; r.pred_lat = PL_LOAD;
      end
      // ---- FENCE / FENCE.I / CBO --------------------------------------
      7'h0f: begin
        r.fu = FU_SYS; r.has_rd = 1'b0; r.rd = 5'd0; r.rs2 = 5'd0;
        case (f3)
          3'b000: begin  // FENCE / FENCE.TSO / PAUSE
            if (w[31:28] == 4'b1000) begin
              r.legal = 1'b1;
              r.fence_tso = 1'b1;
              r.fence_pred = 2'b11; r.fence_succ = 2'b11;
            end else begin
              r.legal = 1'b1;   // fm 为保留字段：base 实现必须忽略，按普通 FENCE 执行
              r.fence_pred = {w[24], w[25]};           // {PW, PR}
              r.fence_succ = {w[20], w[21]};           // {SW, SR}
            end
            r.serializing = 1'b1;
            r.rs1 = 5'd0;                            // FENCE 不读寄存器
          end
          3'b001: begin  // FENCE.I
            r.legal = 1'b1;
            r.fence_i = 1'b1;
            r.rs1 = 5'd0;
            r.fence_pred = 2'b11; r.fence_succ = 2'b11;
            r.serializing = 1'b1;
          end
          3'b010: begin  // CBO.INVAL/CLEAN/FLUSH/ZERO（Zicbom/Zicboz）
            r.legal = (rd == 5'd0);
            case (imm12)
              12'h000: r.cbo_op = CBO_INVAL;
              12'h001: r.cbo_op = CBO_CLEAN;
              12'h002: r.cbo_op = CBO_FLUSH;
              12'h004: r.cbo_op = CBO_ZERO;
              default: r.legal = 1'b0;
            endcase
            r.is_cmo = 1'b1;
            r.serializing = 1'b1;
          end
          default: r.legal = 1'b0;
        endcase
        r.lat_class = LAT_SER; r.pred_lat = PL_SER;
      end
      // ---- LOAD-FP / STORE-FP / 向量步长访存（vle*/vse*）-----------------
      // opcode 0x07/0x27 同时承载 FP 与向量两种编码，靠 funct3 分开（RVV 1.0 §7.2）：
      //   001/010/011 = FLH/FLW/FLD、FSH/FSW/FSD（既有 FP 口径，逐位不变）；
      //   000/101/110/111 = 向量宽度 8/16/32/64；
      //   100 = 两种编码都保留 ⇒ 非法。
      // 向量位图：nf=w[31:29]、mew=w[28]、mop=w[27:26]、vm=w[25]、rs2/vs3=w[24:20]
      //   （store 的数据向量；load 恒 0）、rs1=w[19:15]（GPR 基址）、
      //   width=funct3、vd/vs3=w[11:7]。
      //
      // 支持的形式（`VEC_MEM_READY` = 元素定序器 `openpif_vec_mem_ext` 已接进
      // vu_exec 与 LSU 元素口）：
      //   * unit-stride（mop=00）与 segment（nf=0..7，NFIELDS=nf+1）：数据宽度 =
      //     funct3（EEW）；段间距 = NFIELDS*EEW（§7.5）；
      //   * strided（mop=10）：步长 = rs2 GPR（第二整数源，rename 的 `uses_src2`
      //     通路；exec_top 用 rp8.s1 读出，vu_exec 的 i_stride）；
      //   * indexed（mop=01 无序 / 11 有序）：funct3 是**索引宽度**，数据宽度 =
      //     SEW（RVV §7.4 / spike `VI_LD_INDEX`），索引 = vs2 的 VR 元素（零扩展）；
      //   * fault-only-first：unit-stride load 的 lumop=0b10000（§7.5），nf 任意
      //     （vlseg…ff）；k=0 陷入、k>0 截断 vl。
      // 仍非法：mew=1（§7.2 保留）、whole-register（lumop/sumop=0b01000）、
      //   mask（0b01011）——它们没有元素定序器语义，与 mew 一样显式 cause 2。
      //
      // 源域布局（uop_t 三槽）：
      //   slot0 = rs1 GPR 基址（imm 的 VX 位让 rename 按整数换名/等记分板）；
      //   slot1 = store 数据 VR（vs3 = inst[11:7]，原始号；load 为 0）；
      //   slot2 = strided 的 rs2 GPR（`uses_src2=1`，整数第三源，换名到物理号）
      //           或 indexed 的 vs2 索引 VR（原始号，rename 对 lvec 跳 RAT）。
      7'h07, 7'h27: begin
        automatic logic       v_mem;
        automatic logic [2:0] v_eew;
        automatic logic       v_unit, v_str, v_idx, v_ffo;
        automatic logic [4:0] v_lumop;
        v_mem = (f3 == 3'b000) || (f3 == 3'b101) ||
                (f3 == 3'b110) || (f3 == 3'b111);
        v_eew = (f3 == 3'b000) ? 3'd0 :    // e8
                (f3 == 3'b101) ? 3'd1 :    // e16
                (f3 == 3'b110) ? 3'd2 : 3'd3;   // e32 / e64
        // mop：00=unit 01=indexed-unordered 10=strided 11=indexed-ordered
        v_unit = (w[27:26] == 2'b00);
        v_str  = (w[27:26] == 2'b10);
        v_idx  = w[26];                        // 01/11
        v_lumop = w[24:20];
        v_ffo  = v_unit && (opc == 7'h07) && (v_lumop == 5'b10000);
        if (v_mem) begin
          r.fu          = FU_VEC;
          r.is_vec      = 1'b1;
          r.is_load     = (opc == 7'h07);
          r.is_store    = (opc == 7'h27);
          r.has_rd      = 1'b0;              // vd 不是 GPR
          r.rd          = 5'd0;
          // indexed 的 funct3 是索引宽度、数据宽度 = SEW（§7.4），mem_size 只
          // 对标量 LSU 有意义（rename 对 lvec 清 is_load/is_store）⇒ 保持 funct3。
          r.mem_size    = mem_size_e'(v_eew);
          r.serializing = 1'b0;              // 完成边界由 VU 的 ROB lane 8 给
          r.rs1         = rs1;               // GPR 基址（rename 正常换名）
          // store 的数据向量 vs3 = **inst[11:7]**（store 格式的 rd 槽，RVV §7.2）。
          // 放进 uop 的 vs2 槽（src_preg[1]，VR 原始号）由 vu_exec 消费；
          // load 的 inst[11:7] 是 vd，无数据源 ⇒ 该槽为 0。
          r.rs2         = (opc == 7'h27) ? rd : 5'd0;
          // 第三槽：strided = rs2 步长 GPR（整数域，uses_src2）；indexed = vs2 索引
          // VR（原始号）；unit/segment = 0。
          r.rs3         = (v_str || v_idx) ? rs2 : 5'd0;
          r.uses_src2   = v_str;
          r.legal       = ENABLE_RVV && RVV_VEC_PORT && RVV_VEC_PART_READY &&
                          VEC_MEM_READY &&
                          (w[28] == 1'b0) &&       // mew=0（≥128 bit 保留，§7.2）
                          (v_idx || v_str ||       // 索引/跨步：域是 GPR/VR 号
                           (v_lumop == 5'd0) ||    // unit：lumop/sumop=0
                           v_ffo);                 // unit load：FFO
          // imm 打包（布局唯一出处 = types_pkg 的 UOP_VEC_*；bit 位置逐位对齐）
          // [44:42]=nf、[41:40]=mop、[39]=ffo、[38]=store、[37:35]=EEW、
          // [16:12]=vd/vs3、[11]=VX、[10]=vm、[9:5]=OP_VMEM 低 5 bit
          // （OP_VMEM=31 ⇒ 第 6 bit=0；仍按 6 bit 布局显式落位，见 [48]）
          r.imm = {17'd0, v_str, 1'b0, w[31:29], w[27:26], v_ffo, r.is_store, v_eew,
                   18'd0, w[11:7], 1'b1, w[25], OP_VMEM[4:0], 5'd0};
          r.imm[UOP_VEC_OP6_BIT] = OP_VMEM[5];
          r.lat_class = LAT_FIX1; r.pred_lat = PL_FIX1;
        end else begin
          // ---- FP 形式（原口径，逐位不变）--------------------------------
          if (opc == 7'h07) begin  // FLH/FLW/FLD
            r.imm = imm_i(w); r.rs2 = 5'd0;
            r.is_load = 1'b1; r.has_rd = 1'b1;
            r.fu = FU_LSU;
            case (f3)
              3'b001: begin r.mem_size = MEM_H; r.legal = ENABLE_ZFH;
                            r.fp_fmt = UOP_FMT_H; r.dst_fmt = UOP_FMT_H; end
              3'b010: begin r.mem_size = MEM_W; r.legal = 1'b1;
                            r.fp_fmt = UOP_FMT_S; r.dst_fmt = UOP_FMT_S; end
              3'b011: begin r.mem_size = MEM_D; r.legal = 1'b1;
                            r.fp_fmt = UOP_FMT_D; r.dst_fmt = UOP_FMT_D; end
              default: r.legal = 1'b0;
            endcase
            r.lat_class = LAT_VARLD; r.pred_lat = PL_LOAD;
          end else begin           // FSH/FSW/FSD
            r.imm = imm_s(w); r.rd = 5'd0; r.has_rd = 1'b0;
            r.is_store = 1'b1;
            r.fu = FU_LSU;
            case (f3)
              3'b001: begin r.mem_size = MEM_H; r.legal = ENABLE_ZFH;
                            r.fp_fmt = UOP_FMT_H; r.dst_fmt = UOP_FMT_H; end
              3'b010: begin r.mem_size = MEM_W; r.legal = 1'b1;
                            r.fp_fmt = UOP_FMT_S; r.dst_fmt = UOP_FMT_S; end
              3'b011: begin r.mem_size = MEM_D; r.legal = 1'b1;
                            r.fp_fmt = UOP_FMT_D; r.dst_fmt = UOP_FMT_D; end
              default: r.legal = 1'b0;
            endcase
            r.lat_class = LAT_FIX1; r.pred_lat = PL_FIX1;
          end
        end
      end
      // ---- FMA 家族 ---------------------------------------------------
      7'h43, 7'h47, 7'h4b, 7'h4f: begin
        r.fu = FU_FMA;
        r.has_rd = 1'b1;
        r.fp_rm = w[14:12];
        r.legal = (fmt != 2'b11) && ((fmt != 2'b10) || ENABLE_ZFH) &&
                  ((f3 <= 3'b100) || (f3 == 3'b111));
        r.lat_class = LAT_FIXFP; r.pred_lat = PL_FMA;
        r.fp_op = UOP_FP_FMA;
        r.fp_fmt = dec_fp_fmt(fmt); r.dst_fmt = r.fp_fmt;   // FMA 无格式转换
        // 四个变体由 opcode 的 [3:2] 区分（RISC-V 手册 F 扩展的编码定义）：
        //   [3]=1 ⇔ 乘积取负（fnmsub/fnmadd）、[2]=1 ⇔ 加数取负（fmsub/fnmadd）⇒
        //   0x43 fmadd(0,0) / 0x47 fmsub(0,1) / 0x4b fnmsub(1,0) / 0x4f fnmadd(1,1)。
        r.fp_neg_prod = opc[3];
        r.fp_neg_add  = opc[2];
        r.rs3         = f5;                                  // inst[31:27]
      end
      // ---- 自研 th.fma.acc（CUSTOM-2，A-232 / 用户批准 1-01）------------
      // 语义 = fmadd.{s,d,h}（逐位相同：单次舍入/fflags/FS 门控）；额外信息只是
      // 「rs3 是同一 FMA 链上的累加数」的**性能提示**，执行侧可据此走晚到加数
      // 旁路。编码：opcode=0x5b、bits[26:25]=fmt(00=S/01=D/10=H/11 非法)、
      // funct3=rm、R4 布局（rs3=inst[31:27]）。与 custom-0/1/3 无重叠
      // （custom-0 = Cust，custom-3 = th.crcu8，custom-1 = CPX 保留空间；见
      //   isa.md §2.17/§2.18/§2.13）。
      7'h5b: begin
        r.fu          = FU_FMA;
        r.has_rd      = 1'b1;
        r.fp_rm       = f3;
        r.legal       = (fmt != 2'b11) && ((fmt != 2'b10) || ENABLE_ZFH);
        r.lat_class   = LAT_FIXFP;
        r.pred_lat    = PL_FMA;
        r.fp_op       = UOP_FP_FMA_ACC;
        r.fp_fmt      = dec_fp_fmt(fmt);
        r.dst_fmt     = r.fp_fmt;         // FMA 无格式转换
        r.fp_neg_prod = 1'b0;
        r.fp_neg_add  = 1'b0;
        r.rs3         = f5;               // inst[31:27]
      end
      // ---- OP-FP ------------------------------------------------------
      7'h53: begin
        r.fu = FU_FPU;
        r.has_rd = 1'b1;
        r.fp_rm = 3'd0;
        r.lat_class = LAT_FIXFP; r.pred_lat = PL_FALU;
        r.legal = (fmt != 2'b11) && ((fmt != 2'b10) || ENABLE_ZFH);
        r.fp_fmt = dec_fp_fmt(fmt);   // 源格式（指令 fmt 码 0=S 1=D 2=H）
        r.dst_fmt = r.fp_fmt;         // 目的默认同源；F2F 在 5'h08 覆盖
        case (f5)
          5'h00, 5'h01, 5'h02: begin  // fadd/fsub/fmul
            r.legal = r.legal && ((f3 <= 3'b100) || (f3 == 3'b111));
            r.fp_rm = f3;
            r.fp_op = (f5 == 5'h00) ? UOP_FP_ADD :
                      (f5 == 5'h01) ? UOP_FP_SUB : UOP_FP_MUL;
          end
          5'h03: begin  // fdiv
            r.legal = r.legal && ((f3 <= 3'b100) || (f3 == 3'b111));
            r.fp_rm = f3;
            r.fu = FU_FDIV;
            r.lat_class = LAT_FDIV; r.pred_lat = PL_FDIV;
            r.fp_op = UOP_FP_DIV;
          end
          5'h04: begin  // fsgnj*
            r.legal = r.legal && (f3 <= 3'b010);
            r.fp_op = (f3 == 3'b000) ? UOP_FP_SGNJ  :
                      (f3 == 3'b001) ? UOP_FP_SGNJN : UOP_FP_SGNJX;
          end
          5'h05: begin  // fmin/fmax
            r.legal = r.legal && (f3 <= 3'b001);
            r.fp_op = (f3 == 3'b000) ? UOP_FP_MIN : UOP_FP_MAX;
          end
          5'h08: begin  // fcvt.fp.fp：fmt = 目的格式，rs2 = 源格式
            r.legal = r.legal && (rs2[1:0] != fmt) && (rs2[1:0] != 2'b11) &&
                      ((rs2[1:0] != 2'b10) || ENABLE_ZFH) &&
                      ((f3 <= 3'b100) || (f3 == 3'b111));
            r.fp_rm = f3;
            r.fp_op = UOP_FP_CVT_FF;
            // 指令 fmt = 目的格式、rs2 = 源格式（两者都是 0=S/1=D/2=H 码）；
            // 都要换成 fp_fmt_e 数值，不能直接透传。
            r.fp_fmt  = dec_fp_fmt(rs2[1:0]);
            r.dst_fmt = dec_fp_fmt(fmt);
          end
          5'h0b: begin  // fsqrt
            r.legal = r.legal && (rs2 == 5'd0) &&
                      ((f3 <= 3'b100) || (f3 == 3'b111));
            r.fp_rm = f3;
            r.fu = FU_FDIV;
            r.lat_class = LAT_FDIV; r.pred_lat = PL_FDIV;
            r.fp_op = UOP_FP_SQRT;
          end
          5'h14: begin  // feq/flt/fle（三者在执行侧同一微操作 FP_CMP，由 cmp_sel 区分）
            r.legal = r.legal && (f3 <= 3'b010);
            r.fp_op = UOP_FP_CMP;
            // RISC-V funct3：**010 = FEQ / 001 = FLT / 000 = FLE**（f3 = 100..110 是
            // fgt/fge 的保留别名）；而 `fp_cmp_sel` 的内部编码是 {0 = eq, 1 = lt,
            // 2 = le}（fpu_pkg / fp_add_lane / interface.md §4），两者顺序相反。
            // 必须显式重映射：直接透传 f3 会让 feq 算成 le、fle 算成 eq
            // （I-10b 实测 feq.d(1.5, 3.0) 返回 1）。
            r.fp_cmp_sel = (f3 == 3'b010) ? 2'd0 :      // FEQ → eq
                           (f3 == 3'b001) ? 2'd1 :      // FLT → lt
                                            2'd2;       // FLE → le
          end
          5'h18: begin  // fcvt.{w,wu,l,lu}.{s,d,h}（目的是整数）
            r.legal = r.legal && (rs2 <= 5'd3) &&
                      ((f3 <= 3'b100) || (f3 == 3'b111));
            r.fp_rm = f3;
            r.fp_op = UOP_FP_CVT_F2I;
            // rs2 = {L, U}：rs2[1] = 0 是 32 b(W)、1 是 64 b(L)；
            // rs2[0] = 1 表示无符号（WU/LU）。
            r.fp_int_w      = UOP_FP_INT_W_W'(rs2[1]);
            r.fp_int_signed = ~rs2[0];
          end
          5'h1a: begin  // fcvt.{s,d,h}.{w,wu,l,lu}（目的是浮点）
            r.legal = r.legal && (rs2 <= 5'd3) &&
                      ((f3 <= 3'b100) || (f3 == 3'b111));
            r.fp_rm = f3;
            r.fp_op = UOP_FP_CVT_I2F;
            r.fp_int_w      = UOP_FP_INT_W_W'(rs2[1]);
            r.fp_int_signed = ~rs2[0];
          end
          5'h1c: begin  // fmv.x.*（f3=0）/ fclass（f3=1）
            r.legal = r.legal && (rs2 == 5'd0) && (f3 <= 3'b001);
            r.fp_op = (f3 == 3'b000) ? UOP_FP_MV_XF : UOP_FP_CLASS;
          end
          5'h1e: begin  // fmv.*.x（目的浮点）
            r.legal = r.legal && (rs2 == 5'd0) && (f3 == 3'b000);
            r.fp_op = UOP_FP_MV_FX;
          end
          default: r.legal = 1'b0;
        endcase
      end
      // ---- custom-0：CustBs（rev/revw）+ CustCmo --------------------
      // I-101 / G1（2026-12-02）执行面口径：
      //   * rev/revw 是真实运算（REV8 / 新增 REV8W，1 拍出结果）；
      //   * th.dcache.call/ciall/iall（**整表**三条，bit25=0）已实现真实执行面：
      //     core_top 用 `xth_cmo_kind()` 重建维护类型（01/10/11）→ LSU 三态序列
      //     → L1D 维护引擎（clean 复用 clean-all 写回；iall 逐 set 写 INVALID）。
      //   * 其余 th.*cache.*（按行 / icache / l2cache）仍只做「译码 + 串行化退休」，
      //     `serializing=1` 让它们在 ROB head 走 SYNC 屏障通道（排空 SQ/LQ 后完成），
      //     不产生 L1D 之外的 cacheop；编码合法性/门控照旧。
      //   * 不置 `cbo_op`：该字段仍无人消费（真实类型由 `xth_cmo_kind` 从 inst 重建）。
      //   * 门控：MXSTATUS.CUSTISAEE/COPINSTEE 由 CSR 经 decode 端口传入（I-130），
      //     见下方 `xt_*_ok`；U 态的 Cache 指令特权检查（cmo.md §3 的 M/S-only）
      //     不在此处，属另一条 EX 级切片。
      7'h0b: begin
        // ---- 厂商门控（I-130；isa.md §1.3 的双选门控）---------------------
        //   ee  = MXSTATUS.CUSTISAEE(bit22)，cop = MXSTATUS.COPINSTEE(bit24)
        //   算术/位操作/索引访存类：`ee && !cop`
        //   Cache 维护 / 多核同步类：`ee ^ cop`（“恰一为 1”）
        // `(1,1)` 被 CSR WARL 挡住（同置 1 保持原值），故 XOR 与「皆 1 非法 /
        // 皆 0 非法」在可达状态上等价；取 isa.md §1.3 的 “恰一” 口径并把差异注释在此
        // （cmo.md §3 的措辞是「两者皆 0 才非法」）。
        automatic logic xt_arith_ok, xt_cache_ok;
        xt_arith_ok = ee && !cop;
        xt_cache_ok = ee ^  cop;
        // CustSync 4 条（I-134）：**32 bit 精确匹配**（bits24:20 是操作选择子
        // 24/25/26/27，不编码寄存器；rd=rs1=0）。四条都是**完整语义**，不是空操作：
        //   sync    (0x0180_000b) 全序屏障   ≈ fence iorw,iorw
        //   sync.s  (0x0190_000b) store 序屏障 ≈ fence ow,ow
        //     → 走本核 ex_sys 的 **SYNC 屏障通道**：排空 SQ/LQ + 在途访存后才完成
        //       退休（`serializing=1` 由 dispatch 折进 ROB 的 is_fence，core_top 的
        //       `exec_sys_is_sync` 据此选 sync 通道）。单核下 `sync.s` 的“仅 store
        //       序”与 `sync` 的“全序”架构可见效果相同，实现取更强的全序（合法）。
        //   sync.i  (0x01a0_000b) 指令同步   ≈ fence.i
        //   sync.is (0x01b0_000b) 指令 + store 同步
        //     → 除上面的排空外，还要求“后续取指看到最新存储”：由
        //       `exec_pkg::sys_is_fencei()`（把这两条编码归入 FENCE.I 类）让
        //       core_top 走 **fence 通道**（含 L1D 整表 clean），并由 retire 的
        //       `sel_fence_i()` + flush_ctrl 复用 fence.i 的「前端刷新 + L1I 失效 +
        //       pc+4 重取」序列（I-134 同批落地）。
        //     与 CMO 的退化实现**本质不同**：CMO 丢掉了真实 cacheop（只保留顺序点），
        //     而 sync 族的屏障/指令同步语义在这里是完整落地的。
        // 为什么用「32 bit 精确匹配」而不是像 CMO 那样按 `bit25/op` 位段判合法性：
        //   这 4 条的 `bits24:20` 是**操作选择子**（24..27），不是寄存器号，四条编码
        //   全固定；若沿用 `xth_cmo_legal()` 的位段模式，`bit25=0 & op=0x18..0x1b`
        //   就会与 CMO 的操作号空间混在一起（0x18 正是 `th.dcache.cpal1` 的 op），
        //   将来 CMO 表增删会误吞/误放 sync。精确匹配也让门控、mtval、ISS 对拍一一对应。
        if ((w == 32'h0180_000b) || (w == 32'h0190_000b) ||
            (w == 32'h01a0_000b) || (w == 32'h01b0_000b)) begin
          r.legal = xt_cache_ok;
          r.fu = FU_SYS; r.has_rd = 1'b0;
          r.rd = 5'd0; r.rs1 = 5'd0; r.rs2 = 5'd0;   // 全固定编码，不读寄存器
          r.serializing = 1'b1;                     // SYNC/CMO 屏障类
          // sync.i / sync.is：额外请求“指令同步”（fence 通道 + L1D clean 的判定在
          // exec_pkg::sys_is_fencei；uop 的 fence_i 位只用于自文档/后续扩展）。
          r.fence_i = (w == 32'h01a0_000b) || (w == 32'h01b0_000b);
          r.fence_pred = 2'b11; r.fence_succ = 2'b11;
          r.lat_class = LAT_SER; r.pred_lat = PL_SER;
        end else if (xth_is_vdot(w)) begin
          // ---- CustVdot 14 条（S4/G2b 起：数据类向量 op，走第 9 口）--------
          // 门控 = ENABLE_RVV && RVV_VEC_PORT && RVV_VEC_PART_READY（与数据类
          //   同口径）：默认（全 0）⇒ **cause 2**、`mtval` = 原始编码（vd 是
          //   架构可见累加目的，不得静默成 NOP）。
          // imm 打包（布局 = types_pkg UOP_VEC_*）：vd/vm/op=OP_VDOT/vx/imm5，
          //   变体 = funct6[2:1]（vdot_pkg::vdot_op_e：00=SS 01=UU 10=SU 11=US，
          //   14 条的 funct6 位型与该映射一致：100000/100010/100100/100111）。
          // 源域：rs2 = vs2（VR 原始号）；vv 的 vs1 = rs1 域（r.rs3，rename 对
          //   数据类向量当 VR 原始号）；.vx 的 rs1 是 GPR 标量（r.rs1 正常换名，
          //   PRF 读经第 9 组 rp8.s0 → vu_scalar，低 32 bit = 4 个打包 byte）。
          //   vtype 合法性（SEW=e32 + LMUL∈{mf2,m1,m2,m4,m8}）在执行槽 grant 拍判
          //   （vu_exec，cause 2 + mtval；口径 = 厂商 QEMU `opivv_x_check`）。
          r.has_rd = 1'b0;
          r.legal  = ENABLE_RVV && RVV_VEC_PORT && RVV_VEC_PART_READY;
          if (r.legal) begin
            r.fu        = FU_VEC;
            r.is_vec    = 1'b1;
            r.has_rd    = 1'b0;
            r.uses_src2 = 1'b0;
            r.serializing = 1'b0;
            r.lat_class = LAT_FIX1;
            r.pred_lat  = PL_FIX1;
            r.rs2 = rs2;                          // vs2（insn[24:20]，VR 原始号）
            r.rs3 = rs1;                          // vv：vs1 域（insn[19:15]，VR 原始号）
            r.rs1 = w[26] ? rs1 : 5'd0;           // .vx（funct6[0]=insn[26]）：GPR 标量
            // 变体必须在 imm[18:17]；**取 funct6[2:1] = insn[28:27]**（insn[27:26]
            // 会把 100001/100101 撞成同值，2026-12-05 定向用例 V2 实测抓到）。
            r.imm = {45'd0, w[28:27], w[11:7], w[26], w[25], 5'd29, w[19:15]};
          end
        end else if ((f3 == 3'b001) && (w[31:27] == 5'd0)) begin
          r.legal = xt_arith_ok;              // 门控（I-130）
          r.fu = FU_ALU; r.has_rd = 1'b1;
          r.rs1 = rs2;                        // A 口 = 被移位的 rs2
          r.rs2 = rs1;                        // B 口 = 加数 rs1
          r.alu_op = (w[26:25] == 2'd0) ? UOP_ALU_ADD    :
                     (w[26:25] == 2'd1) ? UOP_ALU_SH1ADD :
                     (w[26:25] == 2'd2) ? UOP_ALU_SH2ADD : UOP_ALU_SH3ADD;
        end else if ((f3 == 3'b001) && ((f6 == 6'h08) || (f6 == 6'h09) ||
                                        (f6 == 6'h0a))) begin
          // ---- CustMac 6 条（I-132，isa.md §2.7）-------------------------
          // `rd = rd ± (rs1 × rs2)`：`rd` 既是目的又是**第三源**（累加数）。
          // 位域：bits31:25 = 0010000(MULA) / 0010001(MULS) / 0010010(MULAW) /
          //   0010011(MULSW) / 0010100(MULAH) / 0010101(MULSH)——即 bits31:26 选
          //   宽度口径 {D,W,H}、bit25 选 ±（与 OPENPIF 扩展规范 §12 的位图一致）。
          // 一律落 P4（FU_MUL）单发射口：第三读口只有一条，钉在一个口上就不存在
          // 「同拍两条三源 op 抢口」的结构冒险。
          r.legal      = xt_arith_ok;         // 门控（I-130）：ee && !cop
          r.fu         = FU_MUL;
          r.lat_class  = LAT_MUL; r.pred_lat = PL_MUL;
          r.has_rd     = 1'b1;
          r.rs1        = rs1;
          r.rs2        = rs2;
          r.rs3        = rd;                  // 架构第三源 = rd（rename 换旧物理号）
          r.uses_src2  = 1'b1;
          r.mdu_op     = (f6 == 6'h08) ? (w[25] ? UOP_MDU_MULS  : UOP_MDU_MULA)  :
                         (f6 == 6'h09) ? (w[25] ? UOP_MDU_MULSW : UOP_MDU_MULAW) :
                                         (w[25] ? UOP_MDU_MULSH : UOP_MDU_MULAH);
        end else if ((f3 == 3'b001) && (f6 == 6'h10)) begin
          // ---- CustCondMov 2 条（I-129，isa.md §2.7）---------------------
          // `if (rs2 ==/!= 0) rd = rs1; else rd 不变`。架构等价实现：无条件写回
          // `cond ? rs1 : rd_old`（写 0 会失败，厂商标定用例 `mveqz x7,x8,x4` 断言
          // x7 保持旧值），故 `rd` 也是**第三源**。
          // 位域：bits31:25 = 0100000(MVEQZ) / 0100001(MVNEZ)。
          // 落 P4 走乘法流水（3 拍）而非 1 拍组合旁路：`mdu_top.wb_o` 是单写回口
          // （DIV > MUL 结构仲裁），3 拍复用既有 valid/wb 链，零仲裁风险；手册写
          // 1 拍，属记录在案的实现选择（与「MUL 手册 4 / 本核 3」同类）。
          r.legal      = xt_arith_ok;         // 门控（I-130）：ee && !cop
          r.fu         = FU_MUL;
          r.lat_class  = LAT_MUL; r.pred_lat = PL_MUL;
          r.has_rd     = 1'b1;
          r.rs1        = rs1;
          r.rs2        = rs2;
          r.rs3        = rd;                  // 架构第三源 = rd（兜底值）
          r.uses_src2  = 1'b1;
          r.mdu_op     = w[25] ? UOP_MDU_CMOVNEZ : UOP_MDU_CMOVEQZ;
        end else if (f3 == 3'b001) begin
          r.fu = FU_ALU; r.rs2 = 5'd0;
          case (imm12)
            12'h820: begin                        // th.rev（64 位字节逆序）
              r.legal = 1'b1; r.has_rd = 1'b1; r.alu_op = UOP_ALU_REV8;
            end
            12'h900: begin                        // th.revw（低 32 位字节逆序）
              r.legal = 1'b1; r.has_rd = 1'b1; r.alu_op = UOP_ALU_REV8W;
            end
            12'h840: begin                        // th.ff0（bit63 起连续 1 的个数）
              r.legal = 1'b1; r.has_rd = 1'b1; r.alu_op = UOP_ALU_FF0;
            end
            12'h860: begin                        // th.ff1（= clz：连续 0 的个数）
              r.legal = 1'b1; r.has_rd = 1'b1; r.alu_op = UOP_ALU_CLZ;
            end
            12'h800: begin                        // th.tstnbz（逐字节 0 标志）
              r.legal = 1'b1; r.has_rd = 1'b1; r.alu_op = UOP_ALU_TSTNBZ;
            end
            default: begin
              // 带 6 bit 立即数的三条：B 口承载 imm（alu_b_sel=1）
              r.alu_b_sel = 1'b1;
              r.imm       = {58'd0, w[25:20]};    // imm6 / imm5
              case (w[31:26])
                6'h22: begin                      // th.tst rd,rs1,imm6
                  r.legal = 1'b1; r.has_rd = 1'b1;
                  r.alu_op = UOP_ALU_BEXT;        // (rs1 >> imm6) & 1
                end
                6'h04: begin                      // th.srri（64 位循环右移）
                  r.legal = 1'b1; r.has_rd = 1'b1;
                  r.alu_op = UOP_ALU_ROR;
                end
                6'h05: begin                      // th.srriw（ror32 + sext.w）
                  r.legal = (w[25] == 1'b0);
                  r.has_rd = 1'b1;
                  r.imm    = {59'd0, w[24:20]};
                  r.alu_op = UOP_ALU_RORW;
                end
                default: r.legal = 1'b0;
              endcase
            end
          endcase
          r.legal = r.legal && xt_arith_ok;   // 门控（I-130）：rev/ff/tst/srri 家族
        end else if ((f3 == 3'b010) || (f3 == 3'b011)) begin
          // th.ext / th.extu：位段提取。imm1=w[31:26]（高位号）、imm2=w[25:20]
          // （低位号），打包进 B 口的 {imm1, imm2}（见 exec_pkg 的 ALU_EXT 注释）。
          r.legal = xt_arith_ok;             // 门控（I-130）
          r.fu = FU_ALU; r.has_rd = 1'b1; r.rs2 = 5'd0;
          r.alu_b_sel = 1'b1;
          r.imm = {52'd0, w[31:26], w[25:20]};
          r.alu_op = (f3 == 3'b010) ? UOP_ALU_EXT : UOP_ALU_EXTU;
        end else if ((f3 == 3'b100) && ((w[31:27] == 5'b11111) ||
                                        (w[31:27] == 5'b11100) ||
                                        (w[31:27] == 5'b11110))) begin
          // ---- CustMemPair `load` 三条（I-110）：`th.ldd / lwd / lwud` ----
          // 语义（isa.md §2.9 / 扩展规范 第 10 章）：一对相邻元素
          //   `addr = rs1 + (imm2 << shift)`；`rd1 ← mem[a+size-1:a]`，
          //   `rd2 ← mem[a+2*size-1:a+size]`。两笔访问**不要求原子**（规范：拆成两条 load）。
          // 编码（本分支认三个选择子，bits31:27）：
          //   11111 → `ldd`  （2×64，shift = 4，无扩展语义）
          //   11100 → `lwd`  （2×32，shift = 3，**符号**扩展）
          //   11110 → `lwud` （2×32，shift = 3，**零**扩展）
          //   bits26:25 = imm2（**位移量**，不是 MemIdx 的移位次数）、bits24:20 = rd2、
          //   bits19:15 = rs1（基址）、funct3 = 100（load）、bits11:7 = rd1。
          //   选择子 11101/110xx 等未分配 ⇒ 不匹配（落到 MemIdx/非法）。
          // 与 MemIdx load 的判别：MemIdx 的选择子 bit1:0 ∈ {00,10}（IA/IB 是 01/11
          //   且 bit4=0），而 MemPair load 的这三个选择子 bit4 都是 1 ⇒ 互斥；本分支
          //   必须排在 MemIdx load 分支之前（f5[1:0]=11 已被后者排除，显式前置让
          //   "谁先匹配"与规范表逐条对应）。
          // `rs1` 是唯一源（rd2 槽位与 rs2 重叠，**不是源**）：`rs2 = 0`。
          // 第二目的只在 `rd2 != x0` 时有效：`rd2 == x0` 是合法形态（高半丢弃），
          //   此时按**单目的**处理 —— rename 不分配第二 preg、ROB 的完成计数 = 1，
          //   LSU 只做一笔读（低半），见 isa.md §2.9 的 as-built 条目。
          r.legal        = xt_arith_ok;      // 门控（I-130）：ee && !cop
          r.fu           = FU_LSU;
          r.mem_size     = (w[31:27] == 5'b11111) ? MEM_D : MEM_W;
          r.mem_unsigned = (w[31:27] == 5'b11110);
          r.rs1          = rs1;              // 基址
          r.rs2          = 5'd0;             // 无索引源
          // 位移量：2×64 对 <<4，2×32 对 <<3
          r.imm          = (w[31:27] == 5'b11111) ? {58'd0, w[26:25], 4'd0}
                                                  : {59'd0, w[26:25], 3'd0};
          r.is_load      = 1'b1;
          r.has_rd       = 1'b1;
          r.rd           = rd;               // rd1 = inst[11:7]
          r.rd2          = rs2;              // rd2 = inst[24:20]
          r.has_rd2      = (rs2 != 5'd0);    // rd2 == x0 ⇒ 单目的
          r.lat_class    = LAT_VARLD; r.pred_lat = PL_LOAD;
        end else if ((f3 == 3'b101) && ((w[31:27] == 5'b11111) ||
                                        (w[31:27] == 5'b11100))) begin
          // ---- CustMemPair `store` 两条（I-110）：`th.sdd / swd` ----
          // 语义：把 `rd1`/`rd2` 两笔被存值写进相邻元素（`rd1` 在低地址）：
          //   `addr = rs1 + (imm2 << shift)`；`mem[a+size-1:a] ← rd1`，
          //   `mem[a+2*size-1:a+size] ← rd2`。规范明确「拆分为两条 store」：
          //   第一笔落盘后第二笔若出错，第一笔的写已生效（与两条独立 store 等价）。
          // 选择子：11111 → `sdd`（2×64，shift = 4）；11100 → `swd`（2×32 低 32 位，
          //   shift = 3）。`swud` **不存在**（第 10 章与表 3.8 都只有 SDD/SWD）。
          // 两个被存值是**源**（不是目的）：`rd1` → `rs2`（第二读口 `issue_sdata`）、
          //   `rd2` → `rs3` + `uses_src2`（第三读口 `issue_sidx`，I-129/I-135 建的
          //   rp7.s1 通路）。rename 侧零改动。
          // `imm` = `{marker, imm2<<shift}`：bit62 = 成对 store 标记（`lsu_pkg::
          //   lsu_is_pair_store_imm`），AGU 只取 `imm[38:0]` ⇒ 不影响地址。
          // `rd2 == x0` 是合法形态：x0 恒 0 ⇒ **第二笔写 0**（不是"不写"），
          //   与 ISS `xtMemPairStore`（`c.X[0] == 0`）一致。
          r.legal        = xt_arith_ok;      // 门控（I-130）：ee && !cop
          r.fu           = FU_LSU;
          r.mem_size     = (w[31:27] == 5'b11111) ? MEM_D : MEM_W;
          r.mem_unsigned = 1'b0;             // store 无符号性
          r.is_store     = 1'b1;
          r.has_rd       = 1'b0;             // 纯 store：无目的
          r.rd           = 5'd0;
          r.rs1          = rs1;              // 基址
          r.rs2          = rd;               // 第一笔被存值 = rd1（inst[11:7]）
          r.rs3          = rs2;              // 第二笔被存值 = rd2（inst[24:20]）→ 第三源
          r.uses_src2    = 1'b1;
          r.imm          = ((w[31:27] == 5'b11111) ? {58'd0, w[26:25], 4'd0}
                                                   : {59'd0, w[26:25], 3'd0})
                           | 64'h4000_0000_0000_0000;      // imm[62] = 成对 store 标记
          r.lat_class    = LAT_FIX1; r.pred_lat = PL_FIX1;   // store 无结果广播
        end else if ((f3 == 3'b100) && f5[0] && !(f5[4] && (f5[3:2] == 2'd3))) begin
          // ---- CustMemIdx **IA/IB 基址自增 load**（I-131，ISA_EXT 缺口）----
          // 14 条：`lb/lh/lw/ld/lbu/lhu/lwu` × {ia, ib}；选择子 = 同宽度 LR* 的
          // 选择子 +1（IB，bit1:0=01）/ +3（IA，bit1:0=11），即 **1..27 的奇数**；
          // 「无符号 64 位」（29）无对应指令 ⇒ 非法（上面的 `!(f5[4]&&width==3)`）。
          // 位域（isa.md §2.9 as-built，逐条对 厂商 A binutils 取证，如
          // `ldib t0,(tp),-8,2` = `0x6d82_428b`、`ldia …` = `0x7d82_428b`）：
          //   bits31:27 = 选择子、bits26:25 = imm2（移位量）、
          //   **bits24:20 = imm5（5 bit 有符号立即数 -16..15，不是寄存器！）**、
          //   bits19:15 = rs1（基址）、funct3 = 100、bits11:7 = rd。
          // 语义：`delta = sext5(imm5) << imm2`
          //   IB：先 `rs1 += delta`，再访问**新** `rs1`（地址 = rs1+delta）
          //   IA：先访问**旧** `rs1`，之后 `rs1 += delta`
          // 基址回写 = **第二个目的**（`dst_arch[1] = rs1`，复用 `dst_preg2`/
          //   ROB `wb_pend`）；`rs1 == x0` 不分配（写 x0 丢弃）；`rs1 == rd` 是
          //   规范禁止的 UNPREDICTABLE 编码，本核不判非法、按「只写主目的」退化
          //   （与 as-built 口径一致，定向用例不构造）。
          // `imm` 编码见 `lsu_pkg` 的 `lsu_is_upd_imm`：marker + ia 位 + 8 bit 增量
          //   + `imm[38:0]` 访问偏移（只有 AGU 读这一段，故 marker 不进地址）。
          automatic logic [4:0] imm5 = w[24:20];
          automatic logic [1:0] imm2 = w[26:25];
          automatic logic signed [10:0] inc11 = $signed({{6{imm5[4]}}, imm5}) <<< imm2;
          automatic logic ia = f5[1];
          r.legal        = xt_arith_ok;      // 门控（I-130）：ee && !cop
          r.fu           = FU_LSU;
          r.mem_size     = mem_size_e'(f5[3:2]);
          r.mem_unsigned = f5[4];
          r.rs1          = rs1;              // 基址（唯一寄存器源）
          r.rs2          = 5'd0;             // bits24:20 是 imm5，不是源
          r.imm          = {1'b1, 1'b0, 1'b1, ia, 12'd0, inc11[7:0], 1'b0,
                            (ia ? 39'd0 : {{28{inc11[10]}}, inc11})};
          r.is_load      = 1'b1;
          r.has_rd       = 1'b1;
          r.rd           = rd;
          r.rd2          = rs1;              // 基址回写目的
          r.has_rd2      = (rs1 != 5'd0) && (rs1 != rd);
          r.lat_class    = LAT_VARLD; r.pred_lat = PL_LOAD;
        end else if ((f3 == 3'b101) && f5[0] && !f5[4]) begin
          // ---- CustMemIdx **IA/IB 基址自增 store**（I-131）----
          // 8 条：`sb/sh/sw/sd` × {ia, ib}；选择子 = 同宽度 SR* +1(IB)/+3(IA)，
          // 即 **1..15 的奇数**（`f5[4]=1` 的 store 形态不存在 ⇒ 非法）。
          // 位域与 load 同构：bits24:20 = imm5（有符号增量）、bits19:15 = rs1、
          // **被存值在 rd 槽位**（bits11:7，与 SR* 同：内部走第二读口 —— decode
          // 把它填进 `rs2`，LSU 的 `issue_sdata_i` 就是它；`bits24:20` 不是源）。
          // 语义：`delta = sext5(imm5) << imm2`；`mem[addr] := rd`，其后
          //   `rs1 := rs1 + delta`（IB 的 addr = rs1+delta，IA 的 addr = rs1）。
          // 基址回写同样是第二目的；`rs1 == rd` 按「只写主目的」退化（store 没有
          //   主目的 ⇒ 不回写），`rs1 == x0` 不分配。
          automatic logic [4:0] imm5 = w[24:20];
          automatic logic [1:0] imm2 = w[26:25];
          automatic logic signed [10:0] inc11 = $signed({{6{imm5[4]}}, imm5}) <<< imm2;
          automatic logic ia = f5[1];
          r.legal        = xt_arith_ok;      // 门控（I-130）：ee && !cop
          r.fu           = FU_LSU;
          r.mem_size     = mem_size_e'(f5[3:2]);
          r.mem_unsigned = 1'b0;
          r.is_store     = 1'b1;
          r.has_rd       = 1'b0;             // 纯 store：无数据目的
          r.rd           = 5'd0;
          r.rs1          = rs1;              // 基址
          r.rs2          = rd;               // 被存值 = rd 槽位（第二读口）
          r.rd2          = rs1;              // 基址回写目的
          r.has_rd2      = (rs1 != 5'd0) && (rs1 != rd);
          r.imm          = {1'b1, 1'b0, 1'b1, ia, 12'd0, inc11[7:0], 1'b0,
                            (ia ? 39'd0 : {{28{inc11[10]}}, inc11})};
          r.lat_class    = LAT_FIX1; r.pred_lat = PL_FIX1;   // store 无结果广播
        end else if ((f3 == 3'b100) && (f5[1:0] != 2'd1) && (f5[1:0] != 2'd3) &&
                     !(f5[4] && (f5[3:2] == 2'd3))) begin
          // ---- CustMemIdx 索引 load（ISA_EXT 位移寻址族）----------------
          // LR*（`f5[1:0]=00`，索引取完整 64 bit）与 UR 族（`f5[1:0]=10`，
          // 索引 **zext.w**，I-156）：`addr = rs1 + (idx << imm2)`；`f5[1:0]` 为
          // 奇数的是 IA/IB（基址自增，后续批次）。
          // LRB/LRBU/LRH/LRHU/LRW/LRWU/LRD + LURB/LURBU/LURH/LURHU/LURW/LURWU/LURD。
          // 位域（spec/ip/isa.md §2.9 / 扩展规范 §9.1）：
          //   bits31:27 = 选择子，bits26:25 = imm2（移位量），bits24:20 = rs2
          //   （**索引**），bits19:15 = rs1（基址），funct3 = 100，bits11:7 = rd。
          //   选择子：bit1:0 = 00 → LR*（索引取完整 64 bit；本批）；10 → LUR*
          //   （zext.w 索引）；01/11 → IB/IA（imm5 增量）—— 后续批次。
          //   bit4 = 1 → 无符号（只有 load 有）；bits[3:2] = 宽度 0/1/2/3 = B/H/W/D。
          //   「无符号 64 位」（选择子 11100）没有对应指令 ⇒ 非法。
          // 地址不在 ALU 算：索引值走第二源通路（`issue_sdata_i`），AGU 用
          // `idx_en/idx_sh` 算 `base + (idx << imm2)`（见 openpif_lsu_agu）。
          // `imm` 只用作「索引寻址」标记 + imm2：`{1'b1, 61'd0, imm2}` ——
          // 12 bit 符号扩展偏移取不到该图案（lsu_pkg::lsu_is_idx_imm）。
          r.legal = xt_arith_ok;             // 门控（I-130）：ee && !cop
          r.fu = FU_LSU;
          r.mem_size     = mem_size_e'(f5[3:2]);
          r.mem_unsigned = f5[4];
          r.rs1 = rs1;                       // 基址
          r.rs2 = rs2;                       // 索引（load 的第二源）
          // {索引标记, zext.w 标记, imm2}：见 lsu_pkg 的 lsu_is_idx_imm/lsu_idx_zx
          r.imm = {1'b1, (f5[1:0] == 2'd2), 60'd0, w[26:25]};
          r.is_load = 1'b1; r.has_rd = 1'b1;
          r.lat_class = LAT_VARLD; r.pred_lat = PL_LOAD;
        end else if ((f3 == 3'b101) && ((f5[1:0] == 2'd0) || (f5[1:0] == 2'd2)) &&
                     !f5[4]) begin
          // ---- CustMemIdx 索引 store（I-135，ISA_IMAC/ISA_EXT 的 th.srb 族）----
          // `th.srb/srh/srw/srd rd, (rs1), rs2, imm2`：`addr = rs1 + (rs2 << imm2)`，
          // **被存值在 rd 槽位**（不是 rs2 —— rs2 是索引）。位域与 load 同构：
          //   bits31:27 = 选择子（bit1:0=00 → SR*，bit4=1 不存在于 store）、
          //   bits26:25 = imm2、bits24:20 = rs2（索引）、bits19:15 = rs1（基址）。
          // SR*（`f5[1:0]=00`）与 SUR*（`f5[1:0]=10`，索引 zext.w，I-156）同构：
          // 三个源：rs1 → src0（base）、rs2 → src1（索引，走第二源通路喂 AGU）、
          //   rd → src2（第三读口 = 被存值，I-129/I-132 建的 rp7.s1 通路）。
          // store 无目的（`has_rd=0`），第三源因此必须由 rename 的「架构号查 RAT
          // 全表」通路给出（`old_preg` 对无目的 uop 恒 0，会存进常量 0）。
          // `imm` 必须**原样**打上索引 marker（`lsu_is_idx_imm`：imm[63]=1、
          //   imm[62:2]=0、imm[1:0]=imm2）：它同时驱动 `agu_idx_en` 与 LSU 的
          //   数据 mux（`u_is_idx_store`），两者必须同源。
          r.legal        = xt_arith_ok;      // 门控（I-130）：ee && !cop
          r.fu           = FU_LSU;
          r.mem_size     = mem_size_e'(f5[3:2]);
          r.mem_unsigned = 1'b0;             // store 无符号性
          r.rs1          = rs1;              // 基址
          r.rs2          = rs2;              // 索引（第二源通路 → AGU 左移）
          r.imm          = {1'b1, (f5[1:0] == 2'd2), 60'd0, w[26:25]};
          r.is_store     = 1'b1;
          r.has_rd       = 1'b0;             // 纯 store：无目的
          r.rd           = 5'd0;
          r.rs3          = rd;               // 被存值 = rd 槽位 → 第三源
          r.uses_src2    = 1'b1;
          r.lat_class    = LAT_FIX1; r.pred_lat = PL_FIX1;   // store 无结果广播
        end else if ((f3 == 3'b110) && !f5[4] && !f5[0] &&
                     ((f5[3:2] == 2'd2) || (f5[3:2] == 2'd3))) begin
          // ---- CustMemIdx **浮点索引 load**（FMemIdx，I-131 最后一族）----
          // `th.flrw/flrd/flurw/flurd rd(FPR), (rs1), rs2, imm2`：
          //   `addr = rs1 + (idx << imm2)`、结果写 **FPR**（`flrw` 按 FP32 装箱、
          //   `flrd` 原生 64 bit —— 与 `flw/fld` 同口径，由 LSU 的 FP load 对齐
          //   逻辑完成）。选择子：rw=8 / urw=10 / rd=12 / urd=14（UR 族索引
          //   zext.w），即 `f5[4]=0`、`f5[0]=0`、宽度 `f5[3:2] ∈ {2,3}`。
          // 位域与整数 `LR*/LUR*` 完全同构（bits24:20 = 索引 rs2、bits19:15 =
          //   基址 rs1、bits11:7 = FPR 号）；`imm` 打同一个索引 marker，AGU 的
          //   `idx_en/idx_sh` 直接复用。编码取证（厂商 A binutils，ISA_EXT）：
          //   `flrw fa5,gp,zero,0` 内层 = `0x4001_e78b`、`flurw` = `0x5041_e78b`、
          //   `flrd` = `0x6001_e78b`、`flurd` = `0x7041_e78b`。
          r.legal        = xt_arith_ok;      // 门控（I-130）：ee && !cop
          r.fu           = FU_LSU;
          r.mem_size     = mem_size_e'(f5[3:2]);
          r.mem_unsigned = 1'b0;             // FP load 无符号扩展（装箱由 fp_fmt 定）
          r.fp_fmt       = (f5[3:2] == 2'd3) ? UOP_FMT_D : UOP_FMT_S;
          r.dst_fmt      = r.fp_fmt;
          r.rs1          = rs1;              // 基址
          r.rs2          = rs2;              // 索引（load 的第二源 → AGU）
          r.imm          = {1'b1, (f5[1:0] == 2'd2), 60'd0, w[26:25]};
          r.is_load      = 1'b1;
          r.has_rd       = 1'b1;
          r.rd           = rd;               // FPR（rename 走 FP 域）
          r.lat_class    = LAT_VARLD; r.pred_lat = PL_LOAD;
        end else if ((f3 == 3'b111) && !f5[4] && !f5[0] &&
                     ((f5[3:2] == 2'd2) || (f5[3:2] == 2'd3))) begin
          // ---- CustMemIdx **浮点索引 store**（FMemIdx）----
          // `th.fsrw/fsrd/fsurw/fsurd`：`mem[rs1 + (idx << imm2)] := rd(FPR)`。
          // 与整数 `sr*` 的差别是**被存值在 rd 槽位的 FPR**（不是 GPR），因此
          //   两个坑都要避开：
          //   ① FPR 数据必须留在 `src_preg[1]`（rs2 槽位）——core_top 的 fp 第 4
          //      读口（`fp_rd_addr[3]`）只读 P6/P7 的 `src_preg[1]`，LSU 的
          //      `fp_st_data_i` 也由它来；所以 `rs2 = rd`（FPR 号进 FP 域）。
          //   ② 索引于是没有 rs2 槽位可用，改走**第三源**（`rs3 = inst[24:20]`，
          //      `uses_src2=1`）：rename 从整数 RAT/PRF 映射并读到 rp7.s1，LSU 侧
          //      在 `issue_sidx_i` —— 与 I-135 整数索引 store 的「数据」恰好互换
          //      （那边数据在 sidx、索引在 sdata；这里反过来），所以 AGU 的索引
          //      源要按 `is_fp && is_store` 选 `issue_sidx_i`（见 openpif_lsu）。
          r.legal        = xt_arith_ok;      // 门控（I-130）：ee && !cop
          r.fu           = FU_LSU;
          r.mem_size     = mem_size_e'(f5[3:2]);
          r.mem_unsigned = 1'b0;
          r.fp_fmt       = (f5[3:2] == 2'd3) ? UOP_FMT_D : UOP_FMT_S;
          r.dst_fmt      = r.fp_fmt;
          r.rs1          = rs1;              // 基址
          r.rs2          = rd;               // 被存值 = rd 槽位的 FPR（fp_st 读口）
          r.rs3          = rs2;              // 索引 = inst[24:20]（第三源，整数）
          r.uses_src2    = 1'b1;
          r.imm          = {1'b1, (f5[1:0] == 2'd2), 60'd0, w[26:25]};
          r.is_store     = 1'b1;
          r.has_rd       = 1'b0;
          r.rd           = 5'd0;
          r.lat_class    = LAT_FIX1; r.pred_lat = PL_FIX1;   // store 无结果广播
        end else if ((f3 == 3'b000) && (rd == 5'd0) &&
                     xth_cmo_legal(imm12, rs1)) begin             // th.*cache.*
          r.legal = xt_cache_ok;             // 门控（I-130）：Cache/同步类取“恰一”
          r.fu = FU_SYS; r.has_rd = 1'b0;
          // 按行/按 set-way 形态（bit25=1，见 xth_dcmo_line）携带 rs1 地址：
          // ex_sys 的按行 CMO 地址取自源读口，置 0 会让维护落到 PA 0（G1）。
          // 整表形态（bit25=0，xth_cmo_legal 要求 rs1=x0）不读寄存器、不建依赖。
          r.rs1 = imm12[5] ? rs1 : 5'd0;
          r.rs2 = 5'd0;
          r.serializing = 1'b1;
          r.fence_pred = 2'b11; r.fence_succ = 2'b11;
          r.lat_class = LAT_SER; r.pred_lat = PL_SER;
          // A-169（spec/csr.md:309）：这 21 条在 **S 态且 MCPER.SPER=0** 时是非法
          // 指令。`is_cmo` 是「该指令属 th.*cache.* 族」的标记，送到 `ex_sys`
          // 做特权门控（无 uop 位宽变化）；`cbo_op` 保持 0（真实维护类型由
          // core_top 的 `xth_cmo_kind(inst[31:20])` 重建，不占 uop 宽度）。
          r.is_cmo = 1'b1;
          // I-634：维护类型不占 uop 位宽——core_top 用 `xth_cmo_kind(inst[31:20])`
          // 从已发射的指令字重建（与 `exec_sys_is_xt_cache` 同法）。这样 decode
          // 组合锥/rename 输入 bundle 都不加宽（uop 字段 +2 bit 实测 +50 ps）。
        end
      end
      // ---- custom-3：自研 `th.crcu8`（t/crcu8，spec/ip/isa.md §2.18）------
      // 编码：opcode = custom-3 (0x7B)、funct3 = 000、funct7 = 0000000，R 型。
      //   match = 0x0000_007B、mask = 0xFE00_707F（rd/rs1/rs2 全自由）。
      // 选择理由：custom-0 (0x0B) 已被 CustBs/CMO/Sync/MemIdx/Vdot 占用；
      //   custom-1 (0x2B) 是手册第 12 章协处理器 CPX0–CPX10 的固定空间（§2.13，
      //   as-built 未实现 ⇒ 保持非法）；custom-2 (0x5B) 已由自研 `th.fma.acc`
      //   占用（A-232），custom-3 (0x7B) 全仓无使用者。取 custom-3 让本指令与
      //   协处理器空间的未来落地互斥于 opcode 层，不需要 funct3/funct7 级仲裁。
      // 语义：`rd = (rs1 >> 8) ^ zext16(lfsr8(rs1[7:0] ^ rs2[7:0]))`——CRC-16
      //   字节单步（反射多项式 0xA001），与 CoreMark `crcu8(d,c)` 等价。
      // 不设门控：自研基础运算指令，不依赖 MXSTATUS（默认档即合法）；1 拍 ALU。
      7'h7b: begin
        r.legal = (f3 == 3'b000) && (f7 == 7'h00);
        if (r.legal) begin
          r.fu         = FU_ALU;
          r.has_rd     = 1'b1;
          r.rs1        = rs1;                  // CRC 值（低 16 位有意义）
          r.rs2        = rs2;                  // 数据字节（低 8 位）
          r.alu_op     = UOP_ALU_CRCU8;
          r.alu_b_sel  = 1'b0;                 // B 口 = rs2（不是立即数）
          r.lat_class  = LAT_FIX1; r.pred_lat = PL_FIX1;
        end
      end
      // ---- custom-1（0x2B）：CPX0–CPX10 协处理器空间，显式保留非法 --------
      // 规范：spec/ip/isa.md §2.13（R3S1 §3.2.7，PDF p56–58）把 custom-1 定义为
      //   协处理器扩展的固定空间：CPX0–CPX10（整型）/ VCPX0–VCPX10（vector）/
      //   FCPX0–FCPX6（浮点），功能由用户定义，手册只约定编码域。
      // as-built 裁决：**不实现任何 CPX 语义** —— 本核没有 `cop_index` 消费者，
      //   也没有 coprocessor 握手/发送时序（coprocessor_interface.md 未落地），
      //   因此 custom-1 的**全部**子编码（任意 funct3/funct7/rs1/rs2/rd）一律
      //   非法：cause=EXC_ILLEGAL(2)、mtval=原始 32 bit 编码、无 CSR/GPR 副作用。
      // 这是**显式**分支而不是落到 `default`：
      //   ① 与 custom-0(0x0B)/custom-2(0x5B)/custom-3(0x7B) 的自研指令在 opcode
      //      层互斥，不共享任何 funct3/funct7 仲裁逻辑（后者的合法格见各自分支）；
      //   ② 未来若落地 CPX，必须先在 isa.md §2.13 新增语义与译码判据，再把本分支
      //      换成真实译码；不得删掉本分支让它从 `default`「静默转正」。
      // 门控不改变裁决：MXSTATUS.CUSTISAEE/COPINSTEE 的任何组合（含手册要求的
      //   CUSTISAEE=0 且 COPINSTEE=1）都在「无消费者」上失败，保持非法；与 RVV
      //   「合法但无消费者 ⇒ 非法」同一口径。
      // 断言面：verification/tb/unit/decode/tb_decode.sv 穷举 8 funct3 × 128
      //   funct7 个子编码，逐条要求 cause=2 / mtval=编码 / 无副作用。
      7'h2b: begin
        r.legal = 1'b0;   // 后处理会把选择子、源/目的寄存器一并复位（无副作用）
      end
      // ---- OP-V（RVV 1.0，P1 切片）-------------------------------------
      // P1 只**识别并实现** vsetvli/vsetvl/vsetivli；其余向量编码（vadd/vle/…）
      // 一律非法（cause 2 + mtval=原始编码），不得静默成 NOP —— 与 vdot 的
      // OUT_OF_SCOPE 口径一致（spec/ip/isa.md §3.1「未实现扩展必须显式判非法」）。
      // 放开条件：执行单元（openpif_vec_ctrl 的 FU_VEC 槽 + issue/dispatch 接线）
      // 落地后把 `VEC_EXEC_READY` 置 1；在那之前 `legal` 保持 0（否则 FU_VEC 没有
      // 消费者，uop 会滞留在 IQ/ROB 而不完成）。
      7'h57: begin
        // DC V-2023.12 不支持对函数返回值直接取字段（VER-294），故先落到
        // automatic 变量再取字段；语义不变（dec_vf_data 是纯函数 of w）。
        automatic vf_dec_t vf_d = dec_vf_data(w);
        r.has_rd = 1'b0;
        if (vk != VSET_NONE) begin
          r.is_vset   = 1'b1;
          r.legal     = ENABLE_RVV && VEC_EXEC_READY;
          if (r.legal) begin
            r.fu        = FU_VEC;
            r.has_rd    = 1'b1;
            r.serializing = 1'b1;              // 改 vtype/vl：更年轻的向量指令按新配置
            r.lat_class = LAT_SER;
            r.pred_lat  = PL_SER;
            // AVL：VLI/VL 读 rs1（x0 ⇒ AVL=VLMAX）；IVLI 的 rs1 字段是 uimm5 立即数
            if (vk == VSET_IVLI) begin
              r.imm = {59'd0, rs1};
              r.rs1 = 5'd0;
            end
            // vtype：VL 取 rs2 的**值**；VLI/IVLI 用立即数（后处理给出 dec_vtypei）
            if (vk != VSET_VL) r.rs2 = 5'd0;
          end
        end
        // funct3≠111 的 OP-V：S2 起**整型子集**可执行（第 9 口落地后才合法）。
        // legal 门 = ENABLE_RVV && RVV_VEC_PORT && RVV_VEC_PART_READY：三态缺一
        // 都保持非法（cause 2、mtval=编码），杜绝「合法但无消费者」的挂死。
        else if ((f3 == 3'b001 || f3 == 3'b011 || f3 == 3'b101) &&
                 vf_d.valid) begin
          // ---- S5：vf 数据类（f3=001 OPFVV，.vv）——fp_op/符号/比较选择 ------
          // 编码取证（厂商 A 实测 /tmp/vfenc.S，2026-12-02）：funct6 见下表。
          // FMA 8 形 → FP_FMA + {neg_prod, neg_add}（src3 = vd 旧值，执行槽供给）。
          // vmfeq/ne/lt/le → FP_CMP + cmp_sel/neg（结果写 v0）。
          // .vf（f3=101，标量在 FP 寄存器）/f3=011（vfdiv/vfmv/merge）/vfsqrt/
          // vfw*/vfcvt* 不在本切片 ⇒ 保持非法（「合法但无消费者」禁令同上）。
          // 2026-12-09：**整族 OPFVV/OPFVF 未实现** ⇒ `VEC_FP_READY=0` 恒判非法
          // （cause 2 + mtval=编码）。vec_fp 目前只是可综合切片，实测不产生结果；
          // 「合法但不执行」比「非法」危险得多（软件拿到静默错值）。
          r.legal = ENABLE_RVV && RVV_VEC_PORT && RVV_VEC_PART_READY &&
                    VEC_FP_READY && vf_d.valid;
          if (r.legal) begin
            r.fu        = FU_VEC;
            r.is_vec    = 1'b1;
            r.has_rd    = 1'b0;
            r.uses_src2 = 1'b0;
            r.serializing = 1'b0;
            r.lat_class = LAT_FIX1;
            r.pred_lat  = PL_FIX1;
            r.rs2 = rs2;                        // vs2（VR 原始号）
            // .vf：标量源 = insn[19:15] 字段（f 寄存器号）走 src0（FP 域，哨兵
            //   fp_op=UOP_FP_VF_SCALAR 让 rename 走 FP RAT）；vs1 域留 0（无 VR 源）
            r.rs3 = vf_d.vf_scalar ? 5'd0 : rs1;  // vs1（VR 原始号）
            r.rs1 = vf_d.vf_scalar ? rs1 : 5'd0;
            r.fp_op = vf_d.vf_scalar ? UOP_FP_VF_SCALAR : 5'd0;
            // imm 位图（无重叠）：[4:0] imm5（不用）、[9:5]=OP_VF、[10] vm、
            // [11] vx=0、[16:12] vd、[18:17]=0（vdot 专用）、[23:19] fp_op、
            // [25:24] cmp_sel、[26] neg_prod、[27] neg_add（FMA 族）、
            // [28] cmp_neg（CMP 族）、[29] int_w、[30] int_signed（vfcvt 族）、
            // [31] rm_rtz（vfcvt.rtz）——三族字段互斥（vfdiv 无额外位）。
            // [31]=rm_rtz（vfcvt.rtz）、[30:29]={int_signed, int_w}（vfcvt）
            // [33] vf_swap、[32] vf_scalar（.vf 新位；高位 30 位仍 0）
            r.imm = {29'd0, vf_d.fma_add, vf_d.vf_swap, vf_d.vf_scalar, vf_d.rm_rtz,
                     vf_d.int_signed, vf_d.int_w, vf_d.cmp_neg, vf_d.neg_add, vf_d.neg_prod,
                     vf_d.cmp_sel, vf_d.fp_op, 2'd0, w[11:7], 1'b0, w[25], 5'd30,
                     vf_d.vf_scalar ? 5'd0 : w[19:15]};
          end
        end
        else begin
          automatic vec_dec_t vdc = dec_vec_data(w);
          if (vdc.valid) begin
            r.legal = ENABLE_RVV && RVV_VEC_PORT && RVV_VEC_PART_READY &&
                      (!vdc.vm_fixed || (w[25] == vdc.vm_val));
            if (r.legal) begin
              r.fu        = FU_VEC;
              r.is_vec    = 1'b1;
              r.has_rd    = 1'b0;                 // vd 不是 GPR：rename 不分配（A-6）
              r.uses_src2 = 1'b0;
              r.serializing = 1'b0;
              r.lat_class = LAT_FIX1;
              r.pred_lat  = PL_FIX1;
              // 源域：rs2 = vs2（VR，原始号）；rs3 = vs1 域（w[19:15]——decode
              //   的 src_preg[2] 取 rs3，rename 对数据类向量把它当 VR 原始号；
              //   .vx 的 GPR rs1 走 r.rs1 正常换名；OPIVI 的该字段是 imm5，
              //   **不是寄存器号** ⇒ 置 0，避免 rename/记分板对 VR#imm5 假依赖）。
              r.rs2 = rs2;
              r.rs3 = vdc.vi ? 5'd0 : rs1;
              r.rs1 = vdc.vx ? rs1 : 5'd0;
              // vid.v 没有源寄存器：vs1 域的 10001 是**编码固定位**，不是 VR 号
              //   ⇒ 两个源槽清零，避免 rename/vu_exec 对 VR#17 建假依赖。
              if (vdc.op == OP_VID) begin
                r.rs2 = 5'd0;
                r.rs3 = 5'd0;
              end
              // imm 打包（布局唯一出处 = types_pkg 的 UOP_VEC_*）：vd/操作码/
              // vm/vx/vi/imm5。imm5 = insn[19:15] 原始 5 bit（算术类按 SEW 符号扩、
              // slide/vrgather/vsll.vi 的移位量用零扩，解释权在执行侧）。
              //   op 是 6 bit：低 5 bit 进 [9:5]，第 6 bit 进 [UOP_VEC_OP6_BIT]
              //   （[10] 是 vm 位，不能把 6 bit 直接拼接进去）。
              r.imm = {47'd0, w[11:7], vdc.vx, w[25], vdc.op[4:0], w[19:15]};
              r.imm[UOP_VEC_OP6_BIT] = vdc.op[5];
              // .vi 立即数形：b 操作数 = imm5 广播（不是 vs1 VR）
              r.imm[UOP_VEC_VI_BIT] = vdc.vi;
              // vred*：算子选择（funct6[2:0]）——vu_exec 的归约状态机消费
              r.imm[UOP_VEC_RED_SEL_LSB +: 3] = vdc.red_sel;
            end
          end
        end
      end
      // ---- SYSTEM -----------------------------------------------------
      7'h73: begin
        r.fu = FU_SYS; r.serializing = 1'b1;
        r.lat_class = LAT_SER; r.pred_lat = PL_SER;
        if (f3 == 3'b000) begin
          r.has_rd = 1'b0;
          r.rs1 = 5'd0; r.rs2 = 5'd0;      // 默认无源寄存器（sfence 家族下面回填）
          case (imm12)
            12'h000: r.legal = (rd == 5'd0) && (rs1 == 5'd0);         // ECALL
            12'h001: begin                                           // EBREAK
              r.legal = (rd == 5'd0) && (rs1 == 5'd0);
              r.is_ebreak = 1'b1;
            end
            12'h302: r.legal = (rd == 5'd0) && (rs1 == 5'd0);         // MRET
            12'h102: r.legal = (rd == 5'd0) && (rs1 == 5'd0);         // SRET
            12'h7b2: begin                                           // DRET
              r.legal = (rd == 5'd0) && (rs1 == 5'd0);
              r.is_dret = 1'b1;
            end
            12'h105: begin                                           // WFI
              r.legal = (rd == 5'd0) && (rs1 == 5'd0);
              r.is_wfi = 1'b1;
            end
            // ---- Zawrs 1.0：wrs.nto / wrs.sto ---------------------------
            // 编码（Zawrs 1.0 §13.1.1 / riscv-opcodes rv_zawrs）：
            //   wrs.nto = 0x00d0_0073（rs2=01101）wrs.sto = 0x01d0_0073（rs2=11101）
            //   ⇒ imm12 精确匹配；rd/rs1 是保留位，非 0 即 illegal。
            // 语义（本实现）：**立即完成、不驻留**。Zawrs 的等待是提示：
            //   §13.1.1「Hart execution **may** be stalled while …」「While
            //   stalled, an implementation is permitted to occasionally terminate
            //   the stall and complete execution for any reason」⇒ 不等待是合法
            //   退化实现，软件本就按「完成后重新检查」循环。由此：
            //     * TW=1 / U 态都不会陷入（只有「未在有界时间内完成」才 trap，
            //       本实现恒立即完成；§13.1.1 明确 U 态 TW=0 不得因此非法）；
            //     * 无等待 ⇒ 无挂死风险，不需要超时计数器。
            //   `serializing=1` 沿用 f3=000 的 SYSTEM 口径（先于后续指令完成），
            //   执行侧按 FU_SYS 的「无条件完成」路径（ex_sys fire_c）退休。
            12'h00d: begin                                           // WRS.NTO
              r.legal = (rd == 5'd0) && (rs1 == 5'd0);
            end
            12'h01d: begin                                           // WRS.STO
              r.legal = (rd == 5'd0) && (rs1 == 5'd0);
            end
            default: begin
              case (f7)
                7'h09, 7'h0b: begin                                  // SFENCE.VMA / SINVAL.VMA
                  // Svinval 1.0：SINVAL.VMA 是 SFENCE.VMA 的「只失效」版本。
                  // 本实现把它当 **SFENCE.VMA 的全量失效超集**：retire 的
                  // `sel_sfence_vma` 认 {0x09,0x0b} 两个 funct7 ⇒ 同一套 MMU
                  // flush 握手 + 同一套特权检查（U 态恒非法 / TVM=1 的 S 态非法）。
                  // rs1/rs2 仍按字段送出（vaddr/asid）；core_top 侧当前接 0（全量）。
                  r.legal = (rd == 5'd0);
                  r.rs1 = rs1; r.rs2 = rs2;                          // vaddr / asid
                end
                // SFENCE.W.INVAL / SFENCE.INVAL.IR（Svinval 1.0）：
                //   编码（ratified / riscv-opcodes rv_svinval 实测）：
                //     SFENCE.W.INVAL   = 0x1800_0073  funct7=0x0C, rs2=0, rs1=0, rd=0
                //     SFENCE.INVAL.IR  = 0x1810_0073  funct7=0x0C, **rs2=1**, rs1=0, rd=0
                //   ⇒ 两者共享 funct7，靠 rs2 ∈ {0,1} 区分；rs2>1、rs1≠0、rd≠0 均为
                //   保留编码（非法）。**0x1A00_0073（funct7=0x0D）不是架构编码**：
                //   旧表按 funct7=0x0C/0x0D 切分，会把真正的 sfence.inval.ir 判非法、
                //   又放行一个不存在的编码（2026-12-09 由 zawrs_svinval 用例证伪）。
                //   次序语义：见下方 NOP 说明（本核 SINVAL.VMA 握手已覆盖）。
                7'h0c: begin
                  r.legal = (rd == 5'd0) && (rs1 == 5'd0) &&
                            ((rs2 == 5'd0) || (rs2 == 5'd1));
                  r.rs1 = 5'd0; r.rs2 = 5'd0;
                  // 次序语义（为何可以按 NOP 执行）：SFENCE.W.INVAL 只要求
                  //   「先前 store → 后续 SINVAL.VMA」，SFENCE.INVAL.IR 只要求
                  //   「先前 SINVAL.VMA → 后续隐式页表读」。本核 SINVAL.VMA 的 MMU
                  //   flush 握手在入失效队列前等 `sq_bar_ok`（store 对走查可见）、
                  //   且握手完成后才退休 ⇒ 两条语句的次序要求已被更强实现覆盖，
                  //   按架构允许的 NOP 执行（串行化 FU_SYS，不产生失效动作）。
                end
                default: r.legal = 1'b0;
              endcase
            end
          endcase
        end else if ((f3 >= 3'b001) && (f3 <= 3'b011)) begin
          // CSR 寄存器形式：csrrw/csrrs/csrrc
          r.legal = 1'b1;
          r.fu = FU_CSR;
          r.has_rd = 1'b1;
          r.rs2 = 5'd0;
          r.csr_addr = imm12;
          case (f3)
            3'b001: r.csr_op = CSR_RW;
            3'b010: r.csr_op = CSR_RS;
            default: r.csr_op = CSR_RC;
          endcase
        end else if (f3 >= 3'b101) begin
          // CSR 立即数形式：csrrwi/csrrsi/csrrci（rs1 字段 = zimm）
          r.legal = 1'b1;
          r.fu = FU_CSR;
          r.has_rd = 1'b1;
          r.csr_addr = imm12;
          r.imm = {59'd0, rs1};
          r.rs1 = 5'd0;
          r.rs2 = 5'd0;
          case (f3)
            3'b101: r.csr_op = CSR_RW;
            3'b110: r.csr_op = CSR_RS;
            default: r.csr_op = CSR_RC;
          endcase
        end else begin
          r.legal = 1'b0;                        // f3 = 100：HLV/HSV（H，未实现）
        end
      end
      default: r.legal = 1'b0;
    endcase

    // ---- 后处理 A0：RVV vset 族标记（P1）---------------------------------
    // 与合法性**解耦**：`is_vset` 如实反映编码是不是 vsetvli/vsetvl/vsetivli，
    // 即使随后因未实现而判非法也保留（uop/断言据此区分"识别到的 vset 族"与
    // "未知编码"）。向量空间判定由 `dec_vec_space()` 现算（tb_decode 直接用）。
    r.is_vset = (vk != VSET_NONE);
    // 注意：`imm` 只承载 AVL（vsetivli 的 uimm5）；vtypei 由执行侧用
    // `dec_vtypei(uop.inst, uop_kind)` 现取（编码唯一出处，避免把 11 bit 挤进 imm
    // 再和 AVL 抢字段）。

    // ---- 后处理 A：FP 舍入模式非法（I-150）--------------------------------
    // 语义与 `openpif_fpu_top.rm_illegal` 等价（那里是执行期兜底，这里是**译码期**
    // 判定，让 ROB 走"派发即完成+异常"的既有路径，而不是把 uop 收进 FPU 后既不
    // dispatch 也不写回 —— 后者会让 ROB 项永不完成，ISA_FP 挂死的根因）。
    //   rm_eff  = (fp_rm == DYN) ? frm : fp_rm
    //   非法 ⇔ rm_eff ∈ {5,6,7}；判据统一走 `openpif_types_pkg::fp_insn_rm_legal`
    //   （单一真相源；FPU 侧建议把 `rm_illegal` 也改成调用它，见该函数注释）。
    // 只对 FPU 计算类（FU_FPU/FU_FMA/FU_FDIV）生效：FP load/store 走 LSU，不进 FPU。
    // frm 必须由 core_top 从 `fcsr.frm` 静态送入，并且 `csr_flush_after()` 认 fcsr
    // 家族（写 frm/BP16 后重取更年轻指令），否则本判定会读到旧值。
    if (r.legal && ((r.fu == FU_FPU) || (r.fu == FU_FMA) || (r.fu == FU_FDIV))) begin
      automatic logic [2:0] rm_eff = (r.fp_rm == 3'd7) ? frm : r.fp_rm;
      if (!fp_insn_rm_legal(rm_eff)) r.legal = 1'b0;
    end

    // ---- 后处理：非法指令不携带任何副作用 ---------------------------------
    if (!r.legal) begin
      automatic logic        keep_is_vset = r.is_vset;
      r = '{legal: 1'b0, fu: FU_NOP,
          alu_op: UOP_ALU_ADD, alu_b_sel: 1'b0, br_op: UOP_BR_NONE,
          mdu_op: UOP_MDU_MUL, fp_op: UOP_FP_ADD, fp_fmt: UOP_FMT_D,
          dst_fmt: UOP_FMT_D, fp_cmp_sel: '0, fp_int_signed: 1'b0,
          fp_int_w: '0, fp_neg_prod: 1'b0, fp_neg_add: 1'b0, rs3: 5'd0,
          uses_src2: 1'b0, imm: 64'd0, rd: 5'd0, rd2: 5'd0, has_rd2: 1'b0,
            rs1: 5'd0, rs2: 5'd0,
            has_rd: 1'b0, is_load: 1'b0, is_store: 1'b0, mem_size: MEM_B,
            mem_unsigned: 1'b0, amo_op: AMO_NONE, amo_aq: 1'b0, amo_rl: 1'b0,
            csr_addr: 12'd0, csr_op: CSR_NOP, is_branch: 1'b0, is_indirect: 1'b0,
            is_call: 1'b0, is_ret: 1'b0, btype: BT_NONE, serializing: 1'b0,
            is_wfi: 1'b0, is_ebreak: 1'b0, is_dret: 1'b0, fp_rm: 3'd0,
            fence_pred: 2'd0, fence_succ: 2'd0, fence_tso: 1'b0, fence_i: 1'b0,
            cbo_op: 3'd0, is_cmo: 1'b0, is_vset: 1'b0, is_vec: 1'b0,
            lat_class: LAT_FIX1, pred_lat: PL_FIX1};
      // vset 族标记是「事实」而非副作用：非法路径同样保留（见后处理 A0）。
      r.is_vset = keep_is_vset;
    end else if (r.is_branch) begin
      r.fu = FU_BR;
      r.lat_class = LAT_FIX1;
      r.pred_lat = PL_FIX1;
    end
    return r;
  endfunction

endpackage
