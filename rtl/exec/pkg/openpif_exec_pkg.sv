// openpif_exec_pkg.sv — 执行单元（E1）内部操作码定义
//
// 职责
//   为 `rtl/exec/**` 的整数执行单元提供统一的操作码编码：ALU 运算（含 RV64
//   的 *W 字操作）、分支条件/跳转类型。仅在 exec block 内使用，不进入
//   `openpif_types_pkg` 的跨 block 契约（uop 里用 `fu_e` + `inst` 字段，
//   译码在 frontend 完成，执行单元只消费本 block 的微操作码）。
//
// 关键不变量
//   - 编码是纯组合语义，不含顺序/状态；插入新值只能追加，不得改已有数值
//     （`exec_top` 的端口直接透传该编码）。
//   - `ALU_*W` 只对低 32 位运算，结果按 RISC-V RV64 规则一律**符号扩展**到
//     64 位（RISC-V 无零扩展字操作；`slli.uw` 属 Zba，用 ALU_SLLI_UW）。
//   - `rob_younger()` / `rob_older()` 是本 block（含 `mdu/**`）唯一的 rob_tag
//     年龄判定口径：MUST 用模 2^ROB_W 的有符号差，禁止裸无符号比较（见函数注释）。
//
// @spec-ref spec/design/microarch/backend.md §5.2（ALU 加减/逻辑/移位/比较/LUI/AUIPC）
// @spec-ref spec/design/microarch/backend.md §5.1（延迟表：ALU 均为 E1 单拍）
// @agent-caution 分支类型编码（`br_op_e`）与 `bpu.md` 的 `btype` 是两套口径：
//   前者是执行期条件，后者是预测器类型标签（cond/jal/jalr/ret），不得混用。

package openpif_exec_pkg;

  import openpif_params_pkg::*;

  // ---- PRF 口数（与 rtl/mem/sram_inventory.json 的 PRF_INT / PRF_FP 行一致）----
  // **8** 个标量双源读组 = 16 个 64-bit int 读口：rp0..rp6 服务 P0..P4/P6/P7，
  // rp7 是 P5 的**整数源**口（`fcvt.*.{w,wu,l,lu}`/`fmv.*.x` 的 rs1，I-10d）
  // **兼第三整数源**：rp7.s0 = P5 的整数源，rp7.s1 = P4 的第三源
  // （MAC 的累加数 / CMOV 的兜底值，I-129/I-132）。两者分属不同发射口、各自
  // 独立选通（`core_top` 的 `rd_en[7] = p5_int_src || p4_src3_en`），不构成结构
  // 冒险；第三源只可能在 P4（MULDIV 单发射口）出现，故一个口足够。
  // 8 个 int 写口（w0–w5 使用、w6/w7 预留）；fp 4R2W
  // （r0=fs1、r1=fs2、r2=FMA 的 rs3、r3=FP store 数据 —— 见 fpu_vector.md §2.1.1）。
  // @agent-caution 读口按**双源组**分配：加一个口只能加一组（14→16）。单加一个
  //   口（14→15）会破坏 `openpif_prf` 的 `物理口 p = 2*g + s` 映射。
  localparam int PRF_RD_GROUPS    = 8;
  // **物理**读组 = 8 标量组 + rp8（向量 `.vx` 的 GPR 标量源，本层第 9 组）。
  // 阵列与 prf 端口按物理口径恒为 9 组 ⇒ 18 个 64-bit 读口，与
  // `rtl/mem/sram_inventory.json` 的 PRF_INT `ports.r = 18` 一致；V=0 构建里
  // rp8 的 en/addr 恒 0（`exec_top` 用常量 `VEC_RD_GROUP` 折叠），不是截断。
  localparam int PRF_RD_GROUPS_TOTAL = PRF_RD_GROUPS + 1;
  localparam int PRF_INT_RD_PORTS = 2*PRF_RD_GROUPS_TOTAL;
  localparam int PRF_INT_WR_PORTS = 8;
  // 第 5 口 = 向量 .vf 的标量源（f[rs1]，S5 切片 2b；nibble 见 exec_top）
  localparam int PRF_FP_RD_PORTS  = 5;
  localparam int PRF_FP_WR_PORTS  = 2;
  // fp PRF 地址宽：params_pkg 只有共用的 PREG_W（按 288 取 9），fp 阵列深度
  // 160 ⇒ 8 位。显式推导一次，避免各处重复写 $clog2。
  localparam int FP_PREG_W        = $clog2(PRF_FP_ENTRIES);

  // ---- MUL 早一拍唤醒的数据旁路（I-506/I-507，默认关）----------------------
  // 置 1 时 `openpif_exec_top` 的整数读口多一臂：w4（MDU 写回）本拍写 PRF 的
  // **同一拍**，命中同 preg 的读口直接返回 w4 写总线数据（= `mdu_wb_i.data`，
  // 已是最终 64 b，MULW 的截断/sext 在 `openpif_mul` 内完成）。
  // 与 `rtl/issue/**` 的同拍唤醒（`wake_early_mul`）是**同一个逻辑开关**：
  // 只在本层置 1、issue 侧不开，则本前递不被任何消费者依赖（行为不变，仅多一级
  // 恒假 mux 臂）；只在 issue 侧开、本层关，则消费者拿到阵列旧值 ⇒ **必须同开**。
  // **现役默认 1**（判据 ELF `15b4bbf1…` i10 1,566,234→1,545,722，−1.309%；
  // S-ELF −0.665%；`retired`/`crc`/`tohost` 逐位不变；块级 DC SVT +0.0700、
  // 关键路径仍在 `u_ex_sys`）。
  // 回退实验（要"=0 逐位口径"）用 `-DQY_MUL_W4_NO_BYPASS`：宏**不删**，
  // 因为 `=0` 的网表与改动前**逐位相同**（1775.99 µm² / 28652 cells / +0.0901），
  // 是回归比对的金标准。注意 `ifdef` 不认宏的值，所以**不要**用
  // `-DQY_MUL_W4_BYPASS=0` 关它（那恒等于默认）；历史命令行 `-DQY_MUL_W4_BYPASS`
  // 仍被接受（= 默认，等价空操作）。
`ifdef QY_MUL_W4_NO_BYPASS
  parameter bit MUL_W4_BYPASS = 1'b0;
`else
  parameter bit MUL_W4_BYPASS = 1'b1;
`endif

  // ---- rob_tag 年龄比较（wrap-safe）--------------------------------------
  // ROB 是环形窗口（深度 <= 2^(ROB_W-1)），年龄序只能按模 2^ROB_W 的有符号差
  // 判定，不能直接用无符号 `a > b` —— 跨 255→0 时无符号序会整体翻转。
  //   `rob_younger(a,b)`：a 在 b 之后发射（更年轻）⇔ 模差 (a-b) ∈ (0, 2^(W-1))
  //   `rob_older(a,b)`  ：a 在 b 之前发射（更老）  ⇔ 模差 (a-b) ∈ (-2^(W-1), 0)
  // 同 tag（差 0）既非 younger 也非 older，flush 门控下「等于 flush_tag」保留。
  // 使用前提条件：|a-b| < 2^(ROB_W-1)（环窗口内的两点），由 ROB 容量保证。
  function automatic logic rob_younger(input logic [ROB_W-1:0] a,
                                       input logic [ROB_W-1:0] b);
    return $signed(a - b) > 0;
  endfunction

  function automatic logic rob_older(input logic [ROB_W-1:0] a,
                                     input logic [ROB_W-1:0] b);
    return $signed(a - b) < 0;
  endfunction

  // ---- SYSTEM 子类的架构编码判定（uop_t 的对应位不随 IQ 透传）-------------
  // `uop_t.is_wfi/is_ebreak/is_dret` 与 `fence_i/fence_tso` 都不在 `iq_entry_t`
  // （203 b 表项）也不在 `iq_sb_t`（50 b side-band：inst/csr_addr/csr_op/fp_rm/
  // serializing）里 ⇒ 发射口重建的 uop 上这些位**恒 0**。执行侧与 core_top 的
  // SYS 判类因此 MUST 从 `uop.inst`（原文，随 side-band 无损透传）恢复，与
  // dispatch 的 `dec_mret/dec_sret` 同一做法。RVC 里只有 c.ebreak 一个 SYSTEM
  // 编码（0x9002，低 2 位 != 11 ⇒ 与任何 32 b 编码不冲突）；ecall/mret/sret/
  // wfi/dret/fence/fence.i 没有压缩形式。
  localparam logic [31:0] SYS_INST_ECALL   = 32'h0000_0073;
  localparam logic [31:0] SYS_INST_EBREAK  = 32'h0010_0073;
  localparam logic [15:0] SYS_INST_C_EBREAK= 16'h9002;
  localparam logic [31:0] SYS_INST_WFI     = 32'h1050_0073;
  localparam logic [31:0] SYS_INST_DRET    = 32'h7b20_0073;

  function automatic logic sys_is_ecall(input logic [31:0] inst);
    return (inst == SYS_INST_ECALL);
  endfunction

  function automatic logic sys_is_ebreak(input logic [31:0] inst);
    // c.ebreak：16 b 编码；inst[1:0]=2'b10 ⇒ 只有 16 b 指令能命中这段模式
    return (inst == SYS_INST_EBREAK) || (inst[15:0] == SYS_INST_C_EBREAK);
  endfunction

  function automatic logic sys_is_wfi(input logic [31:0] inst);
    return (inst == SYS_INST_WFI);
  endfunction

  function automatic logic sys_is_dret(input logic [31:0] inst);
    return (inst == SYS_INST_DRET);
  endfunction

  // MISC-MEM（opcode 0x0f）：f3=001 是 fence.i，其余（含 fence / fence.tso）是
  // 需要排空的 fence 类。SFENCE.VMA 属 SYSTEM（0x73），不在此列。
  //
  // I-134（CustSync）：`sync.i`(0x01a0_000b) / `sync.is`(0x01b0_000b) 的指令同步
  // 语义 ≈ fence.i（“后续取指 MUST 看到最新存储内容”），本核**复用** fence.i 的
  // 同一条序列（L1D 整表 clean → 前端刷新 → L1I 失效），因此把这两条编码归入
  // 本判定：
  //   * core_top 的 `exec_sys_is_fencei`（= 本函数）为 1 ⇒ 请求走 LSU 的 **fence
  //     通道**（`lsu_fence_req`），该通道在 ack 前做 `l1d_clean_req`，把脏行写回
  //     下一级（cmo.md §3：只清 L1I 不 clean L1D 会取到旧指令）；
  //   * 并且 `exec_sys_is_sync` 归零，不会误走纯 store 序的 sync 通道。
  // retire 侧的 `sel_fence_i()` 同步认这两条编码（前端刷新/L1I sweep 由
  // flush_ctrl 产生，见 rtl/core/openpif_retire.sv 的补丁）。
  function automatic logic sys_is_fencei(input logic [31:0] inst);
    // I-593：icache.iall/ialls/ipa/iva 并入 fence.i 的序列化点（isa.md §2.10
    //   as-built「复用 fence.i 的序列化点」）：同一条件集 —— SQ 空 + LSU fence
    //   通道 ack（含 L1D clean，见上）——行类的 L1I cacheop 由 ex_sys 在 ack 后
    //   额外等待（`is_icmo_line_i`/`icmo_done_i`，见 openpif_ex_sys）。
    //   编码取证 = directed_vectors.txt 行样：iall `0x0100_000b`、ialls
    //   `0x0110_000b`（rs1=x0，32 bit 精确匹配）；iva `inst[31:20]=0x030`、
    //   ipa `inst[31:20]=0x038`（rs1 字段自由，只匹配 f12 头）。
    return ((inst[6:0] == 7'b000_1111) && (inst[14:12] == 3'b001)) ||
           (inst == 32'h01a0_000b) || (inst == 32'h01b0_000b) ||   // sync.i / sync.is
           (inst[6:0] == 7'h0b) &&
           ((inst == 32'h0100_000b) || (inst == 32'h0110_000b) ||
            (inst[31:20] == 12'h030) || (inst[31:20] == 12'h038));
  endfunction

  function automatic logic sys_is_fence(input logic [31:0] inst);
    return (inst[6:0] == 7'b000_1111) && (inst[14:12] != 3'b001);
  endfunction

  // ---- 写回 lane 号 → 寄存器域 ------------------------------------------
  // wb 总线 0..5 写 int PRF（`PRF_INT_WR_PORTS`），6/7（fw0/fw1）写 fp PRF。
  // int 与 fp 的物理号是**两个独立编号空间**（288 / 160 项，见 params_pkg），
  // 同号不同域之间没有数据相关。core_top 的同拍唤醒/写回顺序断言用它判域：
  // 只有"写回 lane 的域 == 消费者源的域"且 preg 相同时才是真冲突。
  localparam int WB_INT_LANES = 6;

  function automatic logic wb_lane_matches_domain(input int lane, input logic src_fp);
    return src_fp ? (lane >= WB_INT_LANES) : (lane < WB_INT_LANES);
  endfunction

  // ---- ALU 微操作 --------------------------------------------------------
  // 编码宽度/数值 MUST 与 `openpif_types_pkg` 的 `UOP_ALU_*` 逐值相同（uop 的
  // `alu_op[5:0]` 由 decode 直接写入，exec 侧按同一数值消费）；17..52 覆盖
  // Zba/Zbb/Zbs/Zicond 与 *W 变体。
  typedef enum logic [5:0] {
    ALU_ADD       = 6'd0,   // rd = rs1 + rs2
    ALU_SUB       = 6'd1,   // rd = rs1 - rs2
    ALU_SLL       = 6'd2,   // rd = rs1 << rs2[5:0]
    ALU_SRL       = 6'd3,   // rd = rs1 >> rs2[5:0]（逻辑）
    ALU_SRA       = 6'd4,   // rd = rs1 >>> rs2[5:0]（算术）
    ALU_AND       = 6'd5,
    ALU_OR        = 6'd6,
    ALU_XOR       = 6'd7,
    ALU_SLT       = 6'd8,   // rd = ($signed(rs1) < $signed(rs2)) ? 1 : 0
    ALU_SLTU      = 6'd9,   // rd = (rs1 < rs2) ? 1 : 0
    ALU_LUI       = 6'd10,  // rd = imm（B 口承载立即数）
    ALU_AUIPC     = 6'd11,  // rd = pc + imm（B 口承载立即数）
    ALU_ADDW      = 6'd12,  // rd = sext32(rs1[31:0] + rs2[31:0])
    ALU_SUBW      = 6'd13,  // rd = sext32(rs1[31:0] - rs2[31:0])
    ALU_SLLW      = 6'd14,  // rd = sext32(rs1[31:0] << rs2[4:0])
    ALU_SRLW      = 6'd15,  // rd = sext32(rs1[31:0] >> rs2[4:0])
    ALU_SRAW      = 6'd16,  // rd = sext32($signed(rs1[31:0]) >>> rs2[4:0])
    // ---- Zba：移位加 ------------------------------------------------------
    ALU_SH1ADD    = 6'd17,  // rd = (rs1 << 1) + rs2
    ALU_SH2ADD    = 6'd18,  // rd = (rs1 << 2) + rs2
    ALU_SH3ADD    = 6'd19,  // rd = (rs1 << 3) + rs2
    ALU_ADD_UW    = 6'd20,  // rd = zext32(rs1) + rs2
    ALU_SLLI_UW   = 6'd21,  // rd = zext32(rs1) << shamt
    ALU_SH1ADD_UW = 6'd22,  // rd = (zext32(rs1) << 1) + rs2
    ALU_SH2ADD_UW = 6'd23,
    ALU_SH3ADD_UW = 6'd24,
    // ---- Zbb：逻辑 / 最值 / 扩展 / 位计数 --------------------------------
    ALU_ANDN      = 6'd25,  // rd = rs1 & ~rs2
    ALU_ORN       = 6'd26,  // rd = rs1 | ~rs2
    ALU_XNOR      = 6'd27,  // rd = ~(rs1 ^ rs2)
    ALU_MIN       = 6'd28,  // 有符号
    ALU_MAX       = 6'd29,  // 有符号
    ALU_MINU      = 6'd30,
    ALU_MAXU      = 6'd31,
    ALU_ZEXT_H    = 6'd32,  // rd = zext16(rs1[15:0])
    ALU_SEXT_B    = 6'd33,  // rd = sext8(rs1[7:0])
    ALU_SEXT_H    = 6'd34,  // rd = sext16(rs1[15:0])
    ALU_CPOP      = 6'd35,  // 种群计数（64 位）
    ALU_CPOPW     = 6'd36,  // 低 32 位的种群计数
    ALU_CTZ       = 6'd37,  // 尾零数（cpop 反查，0 → 64）
    ALU_CTZW      = 6'd38,  // 0 → 32
    ALU_CLZ       = 6'd39,  // 首零数（对位反序做 ctz，0 → 64）
    ALU_CLZW      = 6'd40,  // 0 → 32
    ALU_REV8      = 6'd41,  // 字节序反转
    ALU_ORC_B     = 6'd42,  // 每字节：非零 → 0xff，否则 0x00
    ALU_ROL       = 6'd43,  // rol：B 口是移位量
    ALU_ROLW      = 6'd44,  // rolw（32 位旋转 + sext32）
    ALU_ROR       = 6'd45,  // ror / rori 共用（rori 的 B 口是立即数）
    ALU_RORW      = 6'd46,  // rorw / roriw 共用
    // ---- Zbs：单比特 ------------------------------------------------
    ALU_BSET      = 6'd47,  // bset/bseti 共用：rs1 | (1 << b[5:0])
    ALU_BCLR      = 6'd48,  // bclr/bclri 共用：rs1 & ~(1 << b[5:0])
    ALU_BINV      = 6'd49,  // binv/binvi 共用：rs1 ^ (1 << b[5:0])
    ALU_BEXT      = 6'd50,  // bext/bexti 共用：(rs1 >> b[5:0]) & 1
    // ---- Zicond ------------------------------------------------------------
    ALU_CZERO_EQZ = 6'd51,  // rd = (rs2 == 0) ? 0 : rs1
    ALU_CZERO_NEZ = 6'd52,  // rd = (rs2 != 0) ? 0 : rs1
    // ---- CustBs（追加编码，与 types_pkg 的 UOP_ALU_REV8W 逐值相同）-------
    ALU_REV8W     = 6'd53,  // rd = sext32(字节逆序(rs1[31:0]))
    // ---- CustBs 其余 4 条（I-115，数值与 types_pkg UOP_ALU_* 逐值相同）---
    ALU_FF0       = 6'd54,  // rd = 从 bit63 起连续 1 的个数（全 1 → 64）
    // EXT/EXTU 的 B 口**打包两个位段字段**：b[5:0] = imm2（低位号）、
    // b[11:6] = imm1（高位号）；rd = sext/zext(rs1[imm1:imm2])，imm1<imm2 → 0。
    ALU_EXT       = 6'd55,
    ALU_EXTU      = 6'd56,
    ALU_TSTNBZ    = 6'd57,  // rd 逐字节：rs1 的该字节为 0 → 0xff，否则 0x00
    // ---- 自研 th.crcu8（追加编码，与 types_pkg UOP_ALU_CRCU8 逐值相同）----
    ALU_CRCU8     = 6'd58   // rd = (rs1>>8) ^ crc8(rs1[7:0]^rs2[7:0]，poly 0xA001)
  } alu_op_e;

  // ---- 分支条件 / 跳转 ---------------------------------------------------
  typedef enum logic [3:0] {
    BR_NONE = 4'd0,  // 无效类型（不 taken，不产生 mispredict）
    BR_BEQ  = 4'd1,
    BR_BNE  = 4'd2,
    BR_BLT  = 4'd3,  // 有符号
    BR_BGE  = 4'd4,  // 有符号
    BR_BLTU = 4'd5,
    BR_BGEU = 4'd6,
    BR_JAL  = 4'd7,  // target = pc + imm
    BR_JALR = 4'd8   // target = (rs1 + imm) & ~1
  } br_op_e;

endpackage
