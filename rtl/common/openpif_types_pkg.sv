// openpif_types_pkg.sv — 跨 block 数据结构契约（spec/design/microarch/interface.md §4–§5）
//   FV-09（2026-12-11）：`vec_alu_op_e` 加宽到 6 bit（0..31 不变，追加 32..50），
//   imm 位图新增 [48] op 第 6 bit 与 [51:49] 归约算子；读取统一走 `uop_vec_op6()`。
//
// @spec-ref spec/design/microarch/interface.md §4（uop_t / imm 布局）
// @spec-ref spec/design/mas_vector.md §6/§7（向量整型 as-built 与易错口径）
// @spec-ref spec/design/microarch/fpu_vector.md §5.2（vec_alu 单元分配）
package openpif_types_pkg;
  import openpif_params_pkg::*;

  typedef enum logic [3:0] {
    FU_ALU   = 4'd0,  // 单拍 ALU
    FU_BR    = 4'd1,  // 分支/跳转
    FU_MUL   = 4'd2,  // 3 拍流水乘法
    FU_DIV   = 4'd3,  // 可变延迟除法
    FU_LSU   = 4'd4,  // load/store AGU
    FU_AMO   = 4'd5,  // AMO/LR/SC
    FU_FPU   = 4'd6,  // FALU/转换/比较
    FU_FMA   = 4'd7,
    FU_FDIV  = 4'd8,
    FU_CSR   = 4'd9,
    FU_SYS   = 4'd10, // fence/ecall/mret/wfi
    FU_VEC   = 4'd11,
    FU_NOP   = 4'd12
  } fu_e;

  typedef enum logic [1:0] { MEM_B=2'd0, MEM_H=2'd1, MEM_W=2'd2, MEM_D=2'd3 } mem_size_e;

  typedef enum logic [4:0] {
    AMO_NONE=5'd0, AMO_LR=5'd1, AMO_SC=5'd2, AMO_SWAP=5'd3,
    AMO_ADD=5'd4,  AMO_XOR=5'd5, AMO_AND=5'd6, AMO_OR=5'd7,
    AMO_MIN=5'd8,  AMO_MAX=5'd9, AMO_MINU=5'd10, AMO_MAXU=5'd11
  } amo_op_e;

  typedef enum logic [1:0] { CSR_NOP=2'd0, CSR_RW=2'd1, CSR_RS=2'd2, CSR_RC=2'd3 } csr_op_e;

  // 数值 MUST 与 RISC-V privileged spec 的 mcause 编码一致；
  // EXC_NONE 是非架构哨兵值，不得写入 mcause。
  typedef enum logic [4:0] {
    EXC_INST_MISALIGN   = 5'd0,
    EXC_INST_ACCESS     = 5'd1,
    EXC_ILLEGAL         = 5'd2,
    EXC_BREAKPOINT      = 5'd3,
    EXC_LOAD_MISALIGN   = 5'd4,
    EXC_LOAD_ACCESS     = 5'd5,
    EXC_STORE_MISALIGN  = 5'd6,
    EXC_STORE_ACCESS    = 5'd7,
    EXC_ECALL_U         = 5'd8,
    EXC_ECALL_S         = 5'd9,
    EXC_ECALL_M         = 5'd11,
    EXC_INST_PAGE_FAULT = 5'd12,
    EXC_LOAD_PAGE_FAULT = 5'd13,
    EXC_STORE_PAGE_FAULT= 5'd15,
    EXC_NONE            = 5'd31
  } exc_cause_e;

  typedef struct packed {
    logic       vm;
    logic [2:0] lmul;
    logic [2:0] sew;
    logic [2:0] nf;
    logic [1:0] mop;
    logic       vill;
    logic [7:0] vstart;
  } vec_ctl_t;

  // ---- uop 操作选择子编码（interface.md §4.1）----------------------------
  // uop_t 用**原始向量**承载执行期微操作码：types_pkg 被 exec/mdu/fpu 包依赖，
  // 反向 import 它们会成环（fpu_pkg 就依赖本包），故数值以 localparam 固化在这里。
  // 这些数值是跨 block 契约，**只能追加、不得改已有值**：
  //   ALU 0..16  与 openpif_exec_pkg::alu_op_e 逐值相同；
  //   ALU 17..52 B 扩展（Zba/Zbb/Zbs/Zicond）与 *W 变体的追加编码 ——
  //              exec_pkg::alu_op_e 已按同一数值扩宽到 6 bit（两边数值表必须
  //              逐值一致）；openpif_alu 的对应 case 分支尚未落地，在 exec
  //              补齐前这些编码没有运算实现。
  //   MDU 0..12  与 openpif_mdu_pkg::mdu_op_e 逐值相同；13..15 是
  //              clmul/clmulh/clmulr，16..23 是 CustMac（MULA..MULSH）与
  //              CustCondMov（CMOVEQZ/CMOVNEZ）。`mdu_op_e` 已随之加宽到
  //              5 bit（0..15 一个不动，只追加），5 b 字段正好放得下。
  //   BR  0..8   与 openpif_exec_pkg::br_op_e 逐值相同。
  //   FP  0..17  与 openpif_fpu_pkg::fp_op_e 逐值相同。
  // 其它字段（fp_fmt/dst_fmt）用 fp_fmt_e 的数值：0=H、1=S、2=D。
  // ---- S2/M4：向量整型操作码（vec_alu_pkg 的元素语义唯一出处；枚举本体放
  // types_pkg 是**文件序**约束——decode_pkg 先于 rtl/vector 的包解析，不能反向
  // import；数值语义（SEW 截断/符号扩展/比较谓词）仍在 vec_alu_pkg）--------
  // FV-09（2026-12-11）：6 bit（原 5 bit 值 0..31 不变，只追加 32..50）。
  //   第 6 bit 不进 imm[9:5]（那里是 vm 位），单独放 imm[UOP_VEC_OP6_BIT]；
  //   读取统一走 `uop_vec_op6()`。
  typedef enum logic [5:0] {
    OP_ADD   = 6'd0,
    OP_SUB   = 6'd1,
    OP_RSUB  = 6'd2,
    OP_AND   = 6'd3,
    OP_OR    = 6'd4,
    OP_XOR   = 6'd5,
    OP_SLL   = 6'd6,
    OP_SRL   = 6'd7,
    OP_SRA   = 6'd8,
    OP_MIN   = 6'd9,
    OP_MINU  = 6'd10,
    OP_MAX   = 6'd11,
    OP_MAXU  = 6'd12,
    OP_EQ    = 6'd13,
    OP_NE    = 6'd14,
    OP_LT    = 6'd15,
    OP_LTU   = 6'd16,
    OP_LE    = 6'd17,
    OP_LEU   = 6'd18,
    OP_GT    = 6'd19,
    OP_GTU   = 6'd20,
    // ---- S2 追加（vec_top 消费；纯元素类以外的置换/合并语义，见各 op 注释）----
    OP_MERGE      = 6'd21,  // vmerge.vvm/vmv.v.x/vmv.v.i：掩码选 b（vs1/标量），否则 a（vs2）
    OP_VMV        = 6'd22,  // vmv.v.v：整组复制 a（vs2）
    OP_SLIDEUP    = 6'd23,  // vslideup.vx/.vi：y[e] = a[e-off]；受限 LMUL=1
    OP_SLIDEDOWN  = 6'd24,  // vslidedown.vx/.vi：y[e] = a[e+off]；受限 LMUL=1
    OP_SLIDE1UP   = 6'd25,  // vslide1up.vx：vd[0]=标量、y[e]=a[e-1]；受限 LMUL=1
    OP_SLIDE1DOWN = 6'd26,  // vslide1down.vx：y[e]=a[e+1]；受限 LMUL=1
    OP_GATHER     = 6'd27,  // vrgather.vv/.vx/.vi：y[e]=a[idx[e]]，越界⇒0；受限 LMUL=1
    OP_COMPRESS   = 6'd28,  // vcompress.vm：按 vs1 位打包 a（vs2）；受限 LMUL=1
    OP_VDOT       = 6'd29,  // th.vmaqa*（CustVdot，S4）：32 bit lane 点积累加；
                            //   元素宽 e8/e16（sew>e16 由执行槽判非法）；变体在
                            //   imm[UOP_VEC_VDOT_LSB +: 2]（vdot_pkg 的 vdot_op_e）；
                            //   逐片 vd[i] += Σ vs1[i].e × vs2[i].e（e8: lane j 用
                            //   片内元素 4j..4j+3；语义唯一出处 = openpif_vdot_pkg）
    OP_VF         = 6'd30,  // RVV 向量 FP（S5）：fp_op_e 在 imm[UOP_VEC_VF_LSB +: 5]
                            //   （fpu_pkg::fp_op_e），cmp_sel 在 imm[UOP_VEC_CMP_LSB +: 2]
                            //   （仅 vfcmp 写 v0 用），FMA 符号在 imm[27:26]=
                            //   {neg_prod, neg_add}；元素宽 e32/e64（其余 decode 判非法）
    OP_VMEM       = 6'd31,  // RVV 向量访存（S3 接线）：vle*/vse* 走定序器
                            //   `openpif_vec_mem`；**不进 vec_top**（vu_exec 用它做
                            //   类别判别）。字段见 imm[UOP_VEC_EEW_LSB +: 3] /
                            //   UOP_VEC_MEM_STORE_BIT / UOP_VEC_MOP_LSB / UOP_VEC_NF_LSB
    // ---- FV-09 追加（vec_alu_pkg 的元素语义 + vec_top/vu_exec 的分派）--------
    //   只能在 32..63：低 5 bit 仍进 imm[9:5]，第 6 bit 进 imm[UOP_VEC_OP6_BIT]。
    OP_VID    = 6'd32,  // vid.v：vd[k] = 组内元素号 k（按 SEW 截断）
    OP_VRED   = 6'd33,  // vred*.vs：归约算子 = imm[UOP_VEC_RED_SEL_LSB +: 3]
                        //   （= funct6[2:0]，RVV 1.0 编码序：0 sum/1 and/2 or/
                        //   3 xor/4 minu/5 min/6 maxu/7 max）；结果只写 vd[0]
    OP_VADC   = 6'd34,  // vadc.vvm/.vxm/.vim：vd = vs2 + b + v0[e]（⚠ **只有掩码形**）
    OP_VSBC   = 6'd35,  // vsbc.vvm/.vxm：vd = vs2 − b − v0[e]（只有掩码形）
    OP_VMADC  = 6'd36,  // vmadc.vv/.vvm/.vx/.vxm/.vi/.vim：进位出写 vd 的**掩码位**
                        //   （vm=0 时 v0[e] 供进位入且**不做元素掩码**）
    OP_VMSBC  = 6'd37,  // vmsbc.vv/.vvm/.vx/.vxm：借位出写 vd 的掩码位（同上）
    OP_MUL    = 6'd38,  // vmul：SEW 低半乘积
    OP_MULH   = 6'd39,  // vmulh：有符号×有符号高半
    OP_MULHU  = 6'd40,  // vmulhu：无符号高半
    OP_MULHSU = 6'd41,  // vmulhsu：有符号(vs2)×无符号(vs1) 高半
    OP_MACC   = 6'd42,  // vmacc：vd + vs1×vs2（第三源 = 旧 vd）
    OP_NMSAC  = 6'd43,  // vnmsac：vd − vs1×vs2
    OP_MADD   = 6'd44,  // vmadd：vs2 + vs1×vd（乘积含旧 vd）
    OP_NMSUB  = 6'd45,  // vnmsub：vs2 − vs1×vd
    OP_SADDU  = 6'd46,  // vsaddu：无符号饱和加（溢出取全 1，置 vxsat）
    OP_SSUBU  = 6'd47,  // vssubu：无符号饱和减（下溢取 0，置 vxsat）
    OP_AADD   = 6'd48,  // vaadd：有符号平均（vxrm 舍入 + 算术右移 1）
    OP_AADDU  = 6'd49,  // vaaddu：无符号平均（vxrm 舍入）
    OP_SMUL   = 6'd50   // vsmul：有符号定点乘（vxrm 舍入 → SEW-1 右移 → 饱和）
  } vec_alu_op_e;

  localparam logic [5:0] UOP_ALU_ADD       = 6'd0;
  localparam logic [5:0] UOP_ALU_SUB       = 6'd1;
  localparam logic [5:0] UOP_ALU_SLL       = 6'd2;
  localparam logic [5:0] UOP_ALU_SRL       = 6'd3;
  localparam logic [5:0] UOP_ALU_SRA       = 6'd4;
  localparam logic [5:0] UOP_ALU_AND       = 6'd5;
  localparam logic [5:0] UOP_ALU_OR        = 6'd6;
  localparam logic [5:0] UOP_ALU_XOR       = 6'd7;
  localparam logic [5:0] UOP_ALU_SLT       = 6'd8;
  localparam logic [5:0] UOP_ALU_SLTU      = 6'd9;
  localparam logic [5:0] UOP_ALU_LUI       = 6'd10;
  localparam logic [5:0] UOP_ALU_AUIPC     = 6'd11;
  localparam logic [5:0] UOP_ALU_ADDW      = 6'd12;
  localparam logic [5:0] UOP_ALU_SUBW      = 6'd13;
  localparam logic [5:0] UOP_ALU_SLLW      = 6'd14;
  localparam logic [5:0] UOP_ALU_SRLW      = 6'd15;
  localparam logic [5:0] UOP_ALU_SRAW      = 6'd16;
  localparam logic [5:0] UOP_ALU_SH1ADD    = 6'd17;  // (rs1 << 1) + rs2
  localparam logic [5:0] UOP_ALU_SH2ADD    = 6'd18;
  localparam logic [5:0] UOP_ALU_SH3ADD    = 6'd19;
  localparam logic [5:0] UOP_ALU_ADD_UW    = 6'd20;  // zext32(rs1) + rs2
  localparam logic [5:0] UOP_ALU_SLLI_UW   = 6'd21;  // zext32(rs1) << shamt
  localparam logic [5:0] UOP_ALU_SH1ADD_UW = 6'd22;  // (zext32(rs1) << 1) + rs2
  localparam logic [5:0] UOP_ALU_SH2ADD_UW = 6'd23;
  localparam logic [5:0] UOP_ALU_SH3ADD_UW = 6'd24;
  localparam logic [5:0] UOP_ALU_ANDN      = 6'd25;
  localparam logic [5:0] UOP_ALU_ORN       = 6'd26;
  localparam logic [5:0] UOP_ALU_XNOR      = 6'd27;
  localparam logic [5:0] UOP_ALU_MIN       = 6'd28;
  localparam logic [5:0] UOP_ALU_MAX       = 6'd29;
  localparam logic [5:0] UOP_ALU_MINU      = 6'd30;
  localparam logic [5:0] UOP_ALU_MAXU      = 6'd31;
  localparam logic [5:0] UOP_ALU_ZEXT_H    = 6'd32;  // zext16(rs1)
  localparam logic [5:0] UOP_ALU_SEXT_B    = 6'd33;  // sext8(rs1[7:0])
  localparam logic [5:0] UOP_ALU_SEXT_H    = 6'd34;  // sext16(rs1[15:0])
  localparam logic [5:0] UOP_ALU_CPOP      = 6'd35;
  localparam logic [5:0] UOP_ALU_CPOPW     = 6'd36;
  localparam logic [5:0] UOP_ALU_CTZ       = 6'd37;
  localparam logic [5:0] UOP_ALU_CTZW      = 6'd38;
  localparam logic [5:0] UOP_ALU_CLZ       = 6'd39;
  localparam logic [5:0] UOP_ALU_CLZW      = 6'd40;
  localparam logic [5:0] UOP_ALU_REV8      = 6'd41;  // 字节序反转
  localparam logic [5:0] UOP_ALU_ORC_B     = 6'd42;  // 每字节 0x00/0xff
  localparam logic [5:0] UOP_ALU_ROL       = 6'd43;  // rol/rori 共用（shamt 走 B 口）
  localparam logic [5:0] UOP_ALU_ROLW      = 6'd44;
  localparam logic [5:0] UOP_ALU_ROR       = 6'd45;
  localparam logic [5:0] UOP_ALU_RORW      = 6'd46;
  localparam logic [5:0] UOP_ALU_BSET      = 6'd47;  // bset/bseti 共用
  localparam logic [5:0] UOP_ALU_BCLR      = 6'd48;
  localparam logic [5:0] UOP_ALU_BINV      = 6'd49;
  localparam logic [5:0] UOP_ALU_BEXT      = 6'd50;
  localparam logic [5:0] UOP_ALU_CZERO_EQZ = 6'd51;  // rs2==0 ? 0 : rs1
  localparam logic [5:0] UOP_ALU_CZERO_NEZ = 6'd52;  // rs2!=0 ? 0 : rs1
  // CustBs `revw`（追加编码，2026-11-24 I-101）：低 32 位字节逆序后 sign-extend。
  // 与 `UOP_ALU_REV8`（64 位字节逆序）区分开，否则 revw 的高 32 位口径无处安放。
  localparam logic [5:0] UOP_ALU_REV8W     = 6'd53;
  // CustBs 其余 4 条（追加编码，2026-11-24 I-115）：
  //   FF0    从 bit63 起连续 1 的个数（全 1 → 64）；
  //   EXT/EXTU 位段提取（B 口打包 {imm1[5:0], imm2[5:0]}，见 exec_pkg 注释）；
  //   TSTNBZ 逐字节取反的“存在 0 字节”标志（源字节 0 → 0xff）。
  localparam logic [5:0] UOP_ALU_FF0        = 6'd54;
  localparam logic [5:0] UOP_ALU_EXT        = 6'd55;
  localparam logic [5:0] UOP_ALU_EXTU       = 6'd56;
  localparam logic [5:0] UOP_ALU_TSTNBZ     = 6'd57;
  // 自研 `th.crcu8`（追加编码，2026-12-02 t/crcu8）：CRC-16 字节单步。
  //   rd = (rs1 >> 8) ^ zext16(lfsr8(rs1[7:0] ^ rs2[7:0]))
  // lfsr8 = 反射多项式 0xA001 的 8 步移位；rs1[63:16] 原样从 (rs1>>8) 透传。
  // 纯组合，1 拍出结果（LAT_FIX1），走 ALU 的既有写回/旁路通路。
  localparam logic [5:0] UOP_ALU_CRCU8     = 6'd58;

  localparam logic [3:0] UOP_BR_NONE = 4'd0;
  localparam logic [3:0] UOP_BR_BEQ  = 4'd1;
  localparam logic [3:0] UOP_BR_BNE  = 4'd2;
  localparam logic [3:0] UOP_BR_BLT  = 4'd3;
  localparam logic [3:0] UOP_BR_BGE  = 4'd4;
  localparam logic [3:0] UOP_BR_BLTU = 4'd5;
  localparam logic [3:0] UOP_BR_BGEU = 4'd6;
  localparam logic [3:0] UOP_BR_JAL  = 4'd7;
  localparam logic [3:0] UOP_BR_JALR = 4'd8;

  localparam logic [4:0] UOP_MDU_MUL     = 5'd0;
  localparam logic [4:0] UOP_MDU_MULH    = 5'd1;
  localparam logic [4:0] UOP_MDU_MULHSU  = 5'd2;
  localparam logic [4:0] UOP_MDU_MULHU   = 5'd3;
  localparam logic [4:0] UOP_MDU_MULW    = 5'd4;
  localparam logic [4:0] UOP_MDU_DIV     = 5'd5;
  localparam logic [4:0] UOP_MDU_DIVU    = 5'd6;
  localparam logic [4:0] UOP_MDU_REM     = 5'd7;
  localparam logic [4:0] UOP_MDU_REMU    = 5'd8;
  localparam logic [4:0] UOP_MDU_DIVW    = 5'd9;
  localparam logic [4:0] UOP_MDU_DIVUW   = 5'd10;
  localparam logic [4:0] UOP_MDU_REMW    = 5'd11;
  localparam logic [4:0] UOP_MDU_REMUW   = 5'd12;
  localparam logic [4:0] UOP_MDU_CLMUL   = 5'd13;
  localparam logic [4:0] UOP_MDU_CLMULH  = 5'd14;
  localparam logic [4:0] UOP_MDU_CLMULR  = 5'd15;
  // CustMac 6 条（追加编码，2026-11-24 I-132）：`rd = rd ± (rs1 × rs2)`，`rd` 同时
  // 是**第三源**（累加数）。16 起是 `mdu_op_e` 4→5 bit 加宽后的新值空间；旧值
  // 0..15 一个不动（跨 block 契约只追加）。
  localparam logic [4:0] UOP_MDU_MULA    = 5'd16;  // rd += rs1*rs2（64 位回绕）
  localparam logic [4:0] UOP_MDU_MULS    = 5'd17;  // rd -= rs1*rs2
  localparam logic [4:0] UOP_MDU_MULAW   = 5'd18;  // sext.w 操作数，结果 sext.w
  localparam logic [4:0] UOP_MDU_MULSW   = 5'd19;
  localparam logic [4:0] UOP_MDU_MULAH   = 5'd20;  // sext.h 操作数，结果 sext.w
  localparam logic [4:0] UOP_MDU_MULSH   = 5'd21;
  // CustCondMov 2 条（2026-11-24 I-129）：`rd = cond ? rs1 : rd_old`。
  localparam logic [4:0] UOP_MDU_CMOVEQZ = 5'd22;  // rs2 == 0 时取 rs1
  localparam logic [4:0] UOP_MDU_CMOVNEZ = 5'd23;  // rs2 != 0 时取 rs1

  localparam logic [4:0] UOP_FP_ADD      = 5'd0;
  localparam logic [4:0] UOP_FP_SUB      = 5'd1;
  localparam logic [4:0] UOP_FP_MIN      = 5'd2;
  localparam logic [4:0] UOP_FP_MAX      = 5'd3;
  localparam logic [4:0] UOP_FP_SGNJ     = 5'd4;
  localparam logic [4:0] UOP_FP_SGNJN    = 5'd5;
  localparam logic [4:0] UOP_FP_SGNJX    = 5'd6;
  localparam logic [4:0] UOP_FP_MUL      = 5'd7;
  localparam logic [4:0] UOP_FP_FMA      = 5'd8;
  localparam logic [4:0] UOP_FP_DIV      = 5'd9;
  localparam logic [4:0] UOP_FP_SQRT     = 5'd10;
  localparam logic [4:0] UOP_FP_CMP      = 5'd11;
  localparam logic [4:0] UOP_FP_CLASS    = 5'd12;
  localparam logic [4:0] UOP_FP_MV_XF    = 5'd13;
  localparam logic [4:0] UOP_FP_MV_FX    = 5'd14;
  localparam logic [4:0] UOP_FP_CVT_FF   = 5'd15;
  localparam logic [4:0] UOP_FP_CVT_I2F  = 5'd16;
  localparam logic [4:0] UOP_FP_CVT_F2I  = 5'd17;
  // ---- .vf 标量源哨兵（S5 切片 2b；uop_t.fp_op 专用，不进 fpu_pkg 枚举）----
  //   decode 对 f3=101（.vf）/f3=011 的 vfmerge·vfmv.v.f 置本值 ⇒ src_is_fp 认
  //   src0 为 FP 域（rs1 = f 寄存器号，走 FP RAT/FP PRF 第 5 读口）。
  localparam logic [4:0] UOP_FP_VF_SCALAR = 5'd19;
  localparam logic [4:0] UOP_FP_VEC_MERGE = 5'd20;   // vfmerge.vfm（imm fp_op）
  localparam logic [4:0] UOP_FP_VEC_MV    = 5'd21;   // vfmv.v.f（imm fp_op）
  // 自研 th.fma.acc（A-232 / 1-01）：语义与 fmadd 相同，额外携带「rs3 是同一
  // FMA 链上的累加数」的性能提示（执行侧决定是否走晚到加数旁路）。
  localparam logic [4:0] UOP_FP_FMA_ACC  = 5'd18;

  localparam logic [1:0] UOP_FMT_H = 2'd0;
  localparam logic [1:0] UOP_FMT_S = 2'd1;
  localparam logic [1:0] UOP_FMT_D = 2'd2;

  // ---- FP 请求旁带位宽（I-10）-------------------------------------------
  // 比较选择子、转换的整数宽/符号性在 `uop_t`（decode 产出）、
  // `openpif_issue_pkg` 的 FP 分区 side-band（透传）与 `fpu_pkg::fp_req_t`
  // （FPU 消费）三处出现，宽度只在这里定义一次；任何一侧都不得写死 1/2。
  localparam int UOP_FP_CMP_SEL_W = 2;   // 0 = eq(feq) / 1 = lt(flt) / 2 = le(fle)
  localparam int UOP_FP_INT_W_W   = 2;   // 0 = 32 b(W) / 1 = 64 b(L)

  // ---- S2/M4：数据类向量指令的 imm 打包布局（唯一出处）--------------------
  // `uop_t.imm` 在 iq_entry_t 里原生透传（无新增 side-band）。数据类 V 指令
  //   （fu=FU_VEC && !is_vset）的 imm 承载执行槽需要的全部静态字段：
  //   vd/操作码/掩码/.vx 与 .vi 立即数；vd 不走 dst_arch（has_rd=0 ⇒ rename
  //   不分配物理号，A-6 的免费实现）。vs1/vs2 走 src_preg[2]/[1]（原始 VR 号，
  //   rename 跳 RAT + ready=1）；.vx 的 GPR rs1 走 src_preg[0]（正常换名）。
  //   SEW/LMUL/VTA/VMA/VL/VSTART 由执行槽在**发射拍**从 openpif_vec_ctrl 快照
  //   （rvv.md 附录 A-2：译码期 vtype 未定，不能进 imm）。
  localparam int UOP_VEC_IMM5_LSB = 0;    // [4:0] .vi 立即数（算术类按 SEW 符号扩展；slide 用零扩展）
  localparam int UOP_VEC_OP_LSB   = 5;    // [9:5] vec_alu_op_e
  localparam int UOP_VEC_VM_BIT   = 10;   // [10]  1 = 不掩码（vm）
  localparam int UOP_VEC_VX_BIT   = 11;   // [11]  1 = .vx（rs1 是 GPR 标量源）
  localparam int UOP_VEC_VD_LSB   = 12;   // [16:12] 目的 VR 号（组首）
  localparam int UOP_VEC_VDOT_LSB = 17;   // [18:17] th.vmaqa* 变体（vdot_pkg::vdot_op_e）
  localparam int UOP_VEC_VF_LSB   = 19;   // [23:19] OP_VF 的 fp_op_e（fpu_pkg）
  localparam int UOP_VEC_CMP_LSB  = 24;
  localparam int UOP_VEC_VF_BIT   = 32;   // [32] 1 = .vf 标量形式（f[rs1]）；
                                          //      高位 = 符号位对（OP_VF 符号表口径）
  localparam int UOP_VEC_VF_SWAP_BIT = 33; // [33] 1 = 操作数交换（vfrsub/vfrdiv/vmfgt）
  localparam int UOP_VEC_FMA_ADD_BIT = 34; // [34] 1 = FMA add 族（乘积=vd×vs1、加数=vs2）   // [25:24] vfcmp 的比较选择（0=eq 1=lt 2=le）
  // [27:26] OP_VF 的 FMA 符号：{neg_prod, neg_add}（vfmacc 族 ↔ 4 组合）

  // ---- S3：向量访存（vle*/vse*）的 imm 打包（与数据类共用低 35 位）--------
  // 低 35 位沿用数据类布局：vd[16:12]、vm[10]；`UOP_VEC_VX_BIT` 在这里复用为
  // 「rs1 是 GPR 基址源」——rename 的 `lvec_vx` 据此把 src0 当整数源换名并等
  // 记分板，exec_top 的 rp8.s0 读口也据此选通。访存专属字段全部落在 [44:35]
  // （数据类用不到这些位，反之访存不带 op 的低位语义，OP_VMEM 已区分类别）。
  localparam int UOP_VEC_EEW_LSB       = 35; // [37:35] EEW 指数（0=e8 1=e16 2=e32 3=e64）
  localparam int UOP_VEC_MEM_STORE_BIT = 38; // [38] 1 = store（vse*）；0 = load
  localparam int UOP_VEC_MEM_FFO_BIT   = 39; // [39] 1 = fault-only-first（lumop=0b10000）
  localparam int UOP_VEC_MOP_LSB       = 40; // [41:40] 指令原始 mop
                                             //   （00=unit 01=idx-unord 10=strided 11=idx-ord）
  localparam int UOP_VEC_NF_LSB        = 42; // [44:42] nf（segment 字段；本切片恒 0）
  // ---- FV-09（2026-12-11）：归约算子 + op 第 6 bit ------------------------
  // [51:49] 整型归约算子 = 指令 funct6[2:0]（RVV 1.0 编码序，唯一出处 = decode
  //   `dec_vec_data` 的 OPMVV 表）：
  //     0 vredsum / 1 vredand / 2 vredor / 3 vredxor / 4 vredminu / 5 vredmin /
  //     6 vredmaxu / 7 vredmax
  //   只对 `op = OP_VRED` 有意义，数据类其余恒 0。
  localparam int UOP_VEC_RED_SEL_LSB   = 49;
  // [48] `vec_alu_op_e` 的第 6 bit（值 32）：op 低 5 bit 仍在 [9:5]（[10] 是 vm
  //   位，不能把 6 bit 挪成 [10:5]）。读取一律走 `uop_vec_op6()`。
  localparam int UOP_VEC_OP6_BIT       = 48;
  // [46] 向量访存带**第二个整数源**（strided 的步长 rs2 GPR）。rename 的
  //   `uses_src2` 只在 rename 内部可见（IQ 表项不携带该位），而 exec_top 必须
  //   据此选通 PRF 读组 8 的 lane1（rp8.s1）读步长值 ⇒ 把判据放进随 uop 走完
  //   全流程的 imm。仅 mop=10（strided）置位；其余访存/数据类恒 0。
  localparam int UOP_VEC_MEM_STRIDE_BIT = 46;
  // [47] 数据类 **.vi 立即数形**（OPIVI，f3=011）：b 操作数 = imm5 按 SEW 符号扩展
  //   广播，**不是** vs1 VR。VX 位只区分 .vx（imm 的 rs1 是 GPR 号），.vv 与 .vi
  //   的 vx 都是 0 且 op 相同，故必须独立一位；vu_exec 据此置 req_b_scalar
  //   （与 .vx 共用标量广播通路，sign/zero 扩展按 op 选）。访存/数据类其余恒 0。
  localparam int UOP_VEC_VI_BIT = 47;

  // vec_alu_op_e 的 6 bit 读取（低 5 bit 在 [9:5]、第 6 bit 在 [48]）。
  //   所有消费者用它取代裸 `imm[UOP_VEC_OP_LSB +: 5]`，避免 [10:5] 撞 vm 位。
  function automatic logic [5:0] uop_vec_op6(input logic [63:0] imm);
    return {imm[UOP_VEC_OP6_BIT], imm[UOP_VEC_OP_LSB +: 5]};
  endfunction

  // 每个源的寄存器域（rename 换名与 IQ 唤醒都要用同一口径，避免两处判域漂移）。
  //   域判据用 decode 打好的 `uop.is_fp`/`uop.is_store`（I-66），**不用** opcode：
  //   `uop.inst` 保留原文，RVC 的 c.fld/c.fsd 在这里是 16 bit 编码，按 `inst[6:0]`
  //   判会把 c.fsd 的 fs2 当成整数源（从 int PRF 取数据）且 FP store 的唤醒域错。
  //   FLH/FLW/FLD  : rs1 = 整数 base（目的在 fp 域）
  //   FSH/FSW/FSD  : rs1 = 整数 base，rs2 = fp 数据
  //   fcvt.{s,d,h}.{w,wu,l,lu} / fmv.*.x : rs1 = 整数操作数
  //   其余 FPU/FMA/FDIV 指令：源都在 fp 域；FMA 的 rs3（idx=2）恒 fp
  // 目的域另判（LOAD-FP 的目的在 fp 域，见 rename_pkg::dst_is_fp）。
  function automatic logic src_is_fp(input fu_e fu, input logic [4:0] fp_op,
                                     input int idx, input logic is_fp,
                                     input logic is_store);
    logic int_src0, fpu_class;
    // .vf：向量的标量源 rs1 是 f 寄存器（src0 = FP 域；src1/2 仍是 VR 原始号）
    if (fu == FU_VEC && fp_op == UOP_FP_VF_SCALAR) return (idx == 0);
    fpu_class = (fu == FU_FPU) || (fu == FU_FMA) || (fu == FU_FDIV);
    int_src0  = (fu == FU_FPU) && ((fp_op == UOP_FP_CVT_I2F) ||
                                   (fp_op == UOP_FP_MV_FX));
    // idx0：FPU 家族的非整数源；FP load/store 的 rs1 是整数基址
    if (idx == 0) return fpu_class && !int_src0 && !is_fp;
    // idx1：FP store 的数据源是 fp；FP load 没有第二个源
    if (idx == 1) return (is_fp && is_store) || (fpu_class && !int_src0 && !is_fp);
    return (fu == FU_FMA);
  endfunction

  // 译码/重命名/发射的通用载体。字段语义见 interface.md §4。
  typedef struct packed {
    logic                       valid;
    logic [VA_W-1:0]            pc;
    logic [31:0]                inst;
    logic                       rvc;
    logic [1:0]                 len;
    logic [1:0]                 uop_idx;
    logic [1:0]                 uop_cnt;
    fu_e                        fu;
    // 执行期操作选择子（原始向量，编码见本文件 UOP_* 表与 interface.md §4.1）。
    // 由 decode 产出、rename/dispatch 透传、issue 用 side-band 承载，执行单元直接
    // 消费；core_top **不得**再按 inst 重新译码。
    logic [5:0]                 alu_op;      // ALU 微操作（6 b，含 B 扩展）
    logic                       alu_b_sel;   // 0 = B 口取 rs2；1 = 取 imm
    logic [3:0]                 br_op;       // 分支条件/跳转类型
    logic [4:0]                 mdu_op;      // MUL/DIV/CLMUL（高 1 位恒 0，对齐 mdu_op_e）
    logic [4:0]                 fp_op;       // FPU 微操作
    logic [1:0]                 fp_fmt;      // FP 源格式 0=H 1=S 2=D（含 FLH/FLW/FLD）
    logic [1:0]                 dst_fmt;     // FP 目的格式（F2F 与 FP 目的转换）
    // LOAD-FP/STORE-FP 标记（I-10c）：`uop_t` 无其它地方能区分 flw/fld/fsw/fsd
    // 与整数访存（mem_size 相同、fp_fmt 在整数访存上恒 D），而 LSU 需要它决定
    // 写回域（fp PRF 的 fw1 口）与 store 数据来源（FP PRF 第 4 读口）。
    // decode 按 opcode 0x07/0x27 填，其余恒 0；MEM 分区 side-band 承载。
    logic                       is_fp;
    // FP 请求旁带（I-10）：decode 按指令编码产出，rename/dispatch 透传、IQ 的 FP
    // 分区 side-band 承载，`openpif_fpu_top` 直接映射到 `fp_req_t` 的同名字段。
    // 位宽只用 UOP_FP_*_W（见上），三处不得各写一份。
    logic [UOP_FP_CMP_SEL_W-1:0] fp_cmp_sel;   // feq/flt/fle：0 = eq/1 = lt/2 = le
    logic                       fp_int_signed; // fcvt int↔fp 的有符号性（rs2[0] 取反）
    logic [UOP_FP_INT_W_W-1:0]  fp_int_w;      // fcvt int↔fp 的整数宽：0 = W / 1 = L
    logic                       fp_neg_prod;   // FMA：乘积取负（fnmsub/fnmadd）
    logic                       fp_neg_add;    // FMA：加数取负（fmsub/fnmadd）
    // FP 的第三个源（FMA 的 rs3 = inst[31:27]）走 `src_preg[2]`：D2 填架构号，
    // rename 换物理号，IQ 表项原样带到发射口（`iq_entry_t.src_preg[2]`）。
    logic [2:0][PREG_W-1:0]     src_preg;
    logic [2:0]                 src_ready;
    // 源生产者类型（只供 PMU 的 load-use 计数，不参与调度）：bit s = 1 ⇔ 源 s
    // 的当前生产者是一条**在飞的 load**（rename 的 int_ld 位图给出）。
    logic [2:0]                 src_ld;
    // 本 uop 是否把**整数第三源**接进执行单元（I-129/I-132 的 MAC/CMOV）。
    // 这两类指令的 `rd` 同时是源（累加数 / 条件不成立时的兜底值）与目的：
    // decode 只置本标位并填 `src_preg[2]` 的架构号（= rd），rename 据此把
    // `src_preg[2]` 换成 rd 的**旧**物理号（`old_preg`）——不能取新分配的 dst，
    // 否则该 uop 等自己的写回，永久死锁。
    // 它与 `fu == FU_FMA` 互斥（FMA 的 rs3 走同一条 `src_preg[2]`，fp 域）。
    logic                       uses_src2;
    logic [2:0][PREG_W-1:0]     dst_preg;
    logic [2:0][4:0]            dst_arch;
    logic [63:0]                imm;
    logic                       is_load;
    logic                       is_store;
    mem_size_e                  mem_size;
    logic                       mem_unsigned;
    amo_op_e                    amo_op;
    // LSQ 项索引：R2 dispatch 按 LQ/SQ 空闲位图**唯一**分配（最低空闲优先），
    // LSU 不得自行分配。load 用 lq_idx、store 用 sq_idx，其余指令恒 0。
    logic [LQ_W-1:0]            lq_idx;
    logic [SQ_W-1:0]            sq_idx;
    logic [11:0]                csr_addr;
    csr_op_e                    csr_op;
    logic                       is_branch;
    // I-18：该分支在**取指时**被预测的方向与目标（2 B 粒度，bit0 恒 0）。
    // 由前端随指令携带（F1 预测 → fetch_pipe → ibuf → decode），不是"当前 F1 的
    // 预测"：D1 的指令与当拍 F1 无关，只能在取指拍把预测挂到指令上。
    // 非预测 taken 的 lane 恒 0（都预测 not-taken），故 `pred_taken=0` 表示
    // "顺序取指"，与 BPU 的 uBTB 口径一致（uBTB 只登记 taken）。
    logic                       pred_taken;
    logic [VA_W-1:0]            pred_target;
    logic                       is_indirect;
    logic [2:0]                 btype;
    logic [15:0]                br_mask;
    logic [FTQ_ID_W-1:0]                 ftq_id;
    logic                       is_call;
    logic                       is_ret;
    logic                       serializing;
    logic                       exc_valid;
    exc_cause_e                 exc_cause;
    logic [VA_W-1:0]            exc_tval;
    logic [2:0]                 fp_rm;
    logic [ROB_W-1:0]           rob_tag;
    logic [BR_ID_W-1:0]         br_id;
    logic                       is_wfi;
    logic                       is_ebreak;
    logic                       is_dret;
    logic                       amo_aq;
    logic                       amo_rl;
    logic [1:0]                 fence_pred;
    logic [1:0]                 fence_succ;
    logic                       fence_tso;
    logic                       fence_i;
    logic [2:0]                 cbo_op;
    logic                       is_cmo;   // CMO 类指令族 = cbo.*(Zicbom) ∪ th.*cache.*(CustCmo 21 条)；
                                          //   本核两者都退化为串行化空操作；该位只用于「族标记」
                                          //   （A-169 的 S 态 SPER 门控在 ex_sys 里消费它）
    logic                       is_vec;
    vec_ctl_t                   vec_ctl;
    // RVV 1.0 P1：vsetvli/vsetvl/vsetivli 的族标记（编码来源 = decode_pkg 的
    // dec_vset_kind；执行侧按它把 uop 送到 openpif_vec_ctrl，非法指令不会到达
    // 执行级 ⇒ 该位只在「向量执行槽已接线」时才有意义）。与 `is_vec` 无关：
    // `is_vec` 是 dispatch 的 RVV 门控位（当前恒 0），本标记只做族识别。
    logic                       is_vset;
    logic [2:0]                 lat_class;
    logic [3:0]                 pred_lat;
    logic [1:0]                 iq_part;
    logic [1:0]                 replay_pri;
  } uop_t;

  typedef struct packed {
    logic                       valid;
    logic                       completed;
    logic                       exception;
    logic [VA_W-1:0]            pc;
    logic [31:0]                inst;
    logic [ROB_W-1:0]           rob_tag;
    logic [2:0][4:0]            dst_arch;
    logic [2:0][PREG_W-1:0]     old_preg;
    logic                       is_load;      // 退休侧 LSU load-commit 通知的来源（rob_word_t 同名字段）
    logic                       is_store;
    logic                       store_committed;
    logic                       is_branch;
    logic                       serializing;
    logic [4:0]                 fflags;
    logic                       is_fence;
    logic                       is_csr;
    logic                       is_mret;
    logic                       is_sret;
    logic                       is_ebreak;
    logic [BR_ID_W-1:0]         br_checkpoint;
    logic                       csr_illegal;
    logic                       dbg_halt_boundary;
    exc_cause_e                 exc_cause;
    logic [VA_W-1:0]            exc_tval;
    logic [11:0]                csr_addr;
    logic [SQ_W-1:0]            sq_idx;
    logic                       mem_wait_ack;
    logic [4:0]                 fflags_pending;
    logic                       ser_done;
    logic                       is_vec;
    vec_ctl_t                   vec_ctl;
  } rob_entry_t;

  typedef struct packed {
    logic [63:0] mstatus;
    logic [63:0] misa;
    logic [63:0] mtvec;
    logic [63:0] mepc;
    logic [63:0] mcause;
    logic [63:0] mtval;
    logic [63:0] satp;
    logic [63:0] mxstatus;
    logic [63:0] mhint;
  } csr_state_t;

  typedef struct packed {
    logic                       valid;
    logic                       issued;
    logic                       completed;
    logic                       committed;  // store 仅在 ROB 退休后置位
    logic                       wb_ack;
    logic [VA_W-1:0]            pc;
    logic [VA_W-1:0]            vaddr;
    logic [PA_W-1:0]            paddr;
    logic                       is_store;
    mem_size_e                  size;
    logic                       sign_ext;
    amo_op_e                    amo_op;
    logic [63:0]                store_data;
    logic [ROB_W-1:0]           rob_tag;
    logic [1:0]                 replay_cnt; // ≥3 转阻塞等待，防活锁（memory.md §4）
    logic                       fault;
    exc_cause_e                 exc_cause;
    logic [VA_W-1:0]            exc_tval;
    logic                       cacheable;
    logic                       mmio;
    logic                       nc;         // 旁路 L1D，不可缓存/设备
    logic [5:0]                 merge_of;   // 写合并归属项
  } lsq_entry_t;

  typedef struct packed {
    logic                       valid;
    logic [ROB_W-1:0]           rob_tag;
    logic [PREG_W-1:0]          dst_preg;
    logic [63:0]                data;
    logic                       is_fp;
    logic [4:0]                 fflags;    // 仅 is_fp；随 wb 写入 rob_entry_t.fflags
    logic                       exception;
    exc_cause_e                 exc_cause;
    logic [VA_W-1:0]            exc_tval;
    // I-206（P3）：tval 的**高位**（`[63:VA_W]`，25 b）。只有分支单元能给出精确值
    // （非 canonical 取指目标），其余产生者只有 VA_W 位 ⇒ 必须自行填**符号扩展**
    // `{25{exc_tval[VA_W-1]}}`，这样 mtval/stval 对高半区 canonical VA 仍然正确。
    logic [63-VA_W:0]           exc_tval_hi;
    // I-206 取指侧：本异常的 epc 取 `{exc_tval_hi, exc_tval}`。分支跳到非 canonical
    //   目标时，参考模型把 fault 记在**目标取指**上（mepc == mtval == 该 64 位目标），
    //   而不是跳转指令的 PC；其余异常源恒 0（epc = 指令 PC）。
    logic                       exc_epc_from_tval;
  } wb_pkt_t;

  typedef struct packed {
    logic                       valid;
    logic [VA_W-1:0]            pc;
    logic                       taken;
    logic [VA_W-1:0]            target;
    logic [2:0]                 btype;
    logic                       is_call;
    logic                       is_ret;
    logic [BR_ID_W-1:0]         br_id;
  } br_update_t;

  typedef struct packed {
    logic                       valid;
    logic [VA_W-1:0]            pc;
    logic [3:0]                 inst_cnt;
    logic [FTQ_ID_W-1:0]                 ftq_id;   // FTQ_ENTRIES=8
    logic [FETCH_W*8-1:0]       data;    // 32B fetch
    logic                       page_cross;
    logic                       fault;
  } fetch_pkt_t;

  // ---- FP 舍入模式合法性（I-150 的单一真相源）---------------------------
  // 入参是**已解析**的 rm：指令 rm 为 DYN(111) 时调用者先用 fcsr.frm 替换。
  // 语义（RISC-V F §11.2 / 本仓 as-built）：
  //   * 0..4 = RNE/RTZ/RDN/RUP/RMM ⇒ 合法；
  //   * 5..7 = 保留（含「frm 本身是 111」这种 DYN 套 DYN）⇒ 该 FP 指令非法。
  // 消费方：
  //   * `openpif_decode_pkg.dec32`：rm 保留 ⇒ 译码期非法指令（FU_NOP + cause 2，
  //     ROB 派发即完成+异常）；
  //   * `openpif_fpu_top` 的 `rm_illegal`：执行期兜底（`!fp_rm_legal(rm_eff) ||
  //     rm_eff == DYN`，与本函数等价，故那一项可退化为 `!fp_insn_rm_legal(rm_eff)`）。
  // 注意与 `openpif_fpu_pkg.fp_rm_legal` 的区别：后者判的是**指令字段**（7=DYN 合法），
  // 本函数判的是**已解析值**（7 = frm 里存了 DYN ⇒ 非法），故另起名避免语义混淆。
  function automatic logic fp_insn_rm_legal(input logic [2:0] rm_eff);
    return (rm_eff <= 3'd4);
  endfunction

endpackage
