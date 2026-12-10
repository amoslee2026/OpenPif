// openpif_params_pkg.sv — OPENPIF 架构参数（唯一数值来源）
// 默认值 = spec/design/architecture.md §4 的交付配置；几何由本 package 推导，
// 位宽类开关走编译宏（OPENPIF_PA48 / OPENPIF_SV48），不改本文件取值语义。
package openpif_params_pkg;
  // ---- 地址与分页 ---------------------------------------------------------
`ifdef OPENPIF_PA48
  parameter int PA_W = 48;
`else
  parameter int PA_W = 40;
`endif
`ifdef OPENPIF_SV48
  parameter int VA_W = 48;
`else
  parameter int VA_W = 39;
`endif
  parameter int BLK_N = 64;
  parameter int BLK_W = $clog2(BLK_N);
  parameter int PPN_W = PA_W - 12;
  parameter int VPN_W = VA_W - 12;

  // ---- 流水线宽度 ---------------------------------------------------------
  // 决策 8：6-wide + 前端重构（4×16 B banks，I-cache data 读下移一级）
  parameter int FETCH_W          = 64;    // bytes/cycle（4×16 B banks）
  parameter int FETCH_INST       = 12;    // max instructions into ibuf per cycle
  parameter int CORE_WIDTH       = 6;     // decode/rename/dispatch
  // 退休组宽：ROB 每拍把 CORE_WIDTH 条交给 retire，故它必须等于 CORE_WIDTH
  // （不再是独立旋钮——6→8 时两者一起走，避免"改了 CORE_WIDTH 忘了 RETIRE_W"
  // 造成的端口截断）。
  parameter int RETIRE_W         = CORE_WIDTH;
  // ISSUE_PORTS 是**按类型分口**的总数，不是"总宽度"：每拍最多进 CORE_WIDTH=6 条
  // （译码上限），8 口只降低同类型指令扎堆时的结构冒险。各口用途固定：
  //   3 ALU + 1 ALU/BR + 1 MUL/DIV + 1 FPU + 2 AGU
  // 特别注意 **2 个 AGU 口是结构必需**：LSU 为双 lane（`openpif_lq.sv` /
  //   `openpif_sq.sv` 的 `alloc_valid_i[1:0]` / `alloc_rob_tag_i[1:0]`），
  //   砍到 1 口会直接打死双 lane 访存。同理"6 条全是 ALU"时只有 4 个 ALU 口可发。
  // ⇒ 性能结论口径（TS-42）：**总口数不缺，缺的是每拍可发的独立指令数**
  //   （实测平均退休组宽 2.80 条、误预测占 57.5% 周期）；**加宽/砍口都不是收益点**。
  // @spec-caution 改这个数会同时影响 `LANE_W`/`FREE_W`/写回总线与 IQ 端口矩阵，
  //   且必须重跑 BPU/多发射相关用例（`m1_bpu`/`m2_bpu`/`m2_issue`/`m3_xt_pair`）。
  parameter int ISSUE_PORTS      = 8;     // 3 ALU + 1 ALU/BR + 1 MUL/DIV + 1 FPU + 2 AGU
  parameter int MISPREDICT_PENALTY = 5;   // 实测：E1末→目标进 E1 p50=4 / p90=5（原 10 是 F1..I2 十级
                                          // 结构算式；交付 RTL 已压掉 F3→ibuf 直写、ibuf 写→读直通、
                                          // D1/D2 合并三拍）。纯账目，改它不动 cycles
                                          // ⇒ reports/experiment/mispredict-penalty-attrib.md
  // load→消费者距离（拍）：load 在 `I1` 发射（AGU + L1D A 级 tag/宽读），数据与前递在 `E1` 到
  //   （L1D B 级 way mux / store 转发 CAM），`M1` 写回 PRF；同拍唤醒允许消费者在 load 的 E1 拍
  //   发射 ⇒ 最小 gap = 1 拍。旁路不了的形态（L1D miss、跨 4 KiB/成对 load、nc、FP load、
  //   AMO 读旧值、需 replay 的重叠 store）仍是 3 拍。
  parameter int LOAD_USE_LAT     = 3;

  // ---- 宽度派生量（RTL 内**禁止**再写死 `[5:0]` / `6` 表示 lane 数）--------
  // LANE_W : lane 序号字段（exc_lane/csr_lane/br_lane_idx…）0..CORE_WIDTH-1；
  //          6→3 bit、8→3 bit（0..7 恰好装下）
  // NUM_W  : "本拍多少条"字段（ret_num/acc_num/ren_num/plan_num/commit_num…）
  //          0..CORE_WIDTH；6→3 bit、8→4 bit（8 装不进 3 bit，这是 6→8 的硬点）
  // FREE_W : 退休组释放需求计数（每 lane 最多 2 个 preg）0..2*CORE_WIDTH
  // 断言（SIM）：params_assert.sv 的 `PARAM_WIDTH_CONSISTENT` 检查这些关系；
  // 所有依赖它们的断言必须在时钟沿求值（I-185），不在组合块里判。
  parameter int LANE_W     = (CORE_WIDTH <= 1) ? 1 : $clog2(CORE_WIDTH);
  parameter int NUM_W      = $clog2(CORE_WIDTH + 1);
  // freelist 的每拍释放口数 = 每 lane 一个（与 6 宽时代的 6 口同构）
  parameter int FREE_PORTS = CORE_WIDTH;
  parameter int FREE_W     = $clog2(2 * CORE_WIDTH + 1);

  // ---- 后端契约（**不随 CORE_WIDTH 变**，由后端结构决定）------------------
  // DISP_W : IQ 每拍可接收的 uop 槽数 = `disp_valid_i` 的端口数。物理上限是 5 个
  //          IQ 阵列的写口数（rtl/mem 的 IQ_* `ports.w`）与 iq.sv 的按 lane 索引
  //          矩阵；当前 6。把 CORE_WIDTH 提到 8 时**不能**跟着提：必须先加宽
  //          `rtl/issue/**` 与 IQ 阵列（w:8），否则第 7/8 条 uop 无处可去。
  //          dispatch 的前缀仲裁取 min(plan, DISP_W)，rename 的接收集合随之收窄，
  //          ibuf 只弹出被接收的条数 ⇒ 不会丢掉也未派发任何 lane。
  // WB_INT_PORTS / WB_FP_PORTS : 写回总线（= 发射口 8 条：6 int + 2 fp）。写回
  //          带宽由发射口数决定，与"一拍能退休几条"无关（ROB 存结果），故不随
  //          CORE_WIDTH 变。
  parameter int DISP_W       = 6;
  parameter int WB_INT_PORTS = 6;
  parameter int WB_FP_PORTS  = 2;
  parameter int WB_PORTS     = WB_INT_PORTS + WB_FP_PORTS;
  // RAT 阵列的读口总数（32 项 tap + 每 lane 的外部源读口）：供
  // rtl/mem/sram_inventory.json 的 RAT_INT/RAT_FP 行符号引用。
  //   6 宽 → 32+12=44 / 32+18=50（与冻结产物一致）；8 宽 → 48 / 56。
  parameter int RAT_INT_RD_PORTS = 32 + 2 * CORE_WIDTH;
  parameter int RAT_FP_RD_PORTS  = 32 + 3 * CORE_WIDTH;

  // ---- 后端结构 -----------------------------------------------------------
  parameter int ROB_ENTRIES      = 256;
  parameter int PRF_INT_ENTRIES  = 288;   // = ROB 256 + 32 arch regs，freelist 覆盖整个 ROB 窗口
  parameter int PRF_FP_ENTRIES   = 160;   // = 128 in-flight + 32 arch
  parameter int PRF_VEC_ENTRIES  = 32;    // VR 架构寄存器，不参与 rename
  parameter int IQ_INT_ENTRIES   = 128;   // ALU 48 / MUL-DIV 16 / BR 64
  parameter int IQ_FP_ENTRIES    = 40;
  parameter int IQ_MEM_ENTRIES   = 96;    // 2 lane × 48
  parameter int LQ_ENTRIES       = 128;
  parameter int SQ_ENTRIES       = 96;
  parameter int MSHR_D           = 16;
  parameter int MSHR_I           = 8;
  // 分支 checkpoint 数（= 在飞分支数上限 = 有效指令窗口的一阶约束）。
  // I-427 实测：`ck_valid==4'hF` 使派发整组停拍 **231,965 拍（13.92%）**；同拍复用
  // （I-434）后仍剩 **193,151 拍（12.3%）** 纯"无释放"。⇒ 4 → 8（PerfNext-20261129）。
  // ---- FTQ 组队列（唯一数值来源；fe_types_pkg 的 localparam 已并入此处）----
  // FTQ_DEPTH_W : 环形窗口深度位宽（8 项 ⇒ 3 bit，head/tail/count 都用它）
  // FTQ_ID_W    : **对外的 ftq_id 字段宽度** = 深度位 + 1 个 **epoch 位**（PerfNext-20261129 step-1）。
  //               当前 epoch 位恒 0（`alloc_id_o = {1'b0, tail}`），行为与旧 3 bit 逐位相同；
  //               加宽的目的是给"提前 reclaim / 跨代区分"留位（I-184 的账本先决）。
  parameter int FTQ_ENTRIES = 8;
  parameter int FTQ_DEPTH_W = $clog2(FTQ_ENTRIES);
  parameter int FTQ_ID_W    = FTQ_DEPTH_W + 1;
  parameter int FTQ_CNT_W   = $clog2(FTQ_ENTRIES + 1);
  parameter int RAT_CHECKPOINTS  = 8;

  parameter int ROB_W    = $clog2(ROB_ENTRIES);
  // ROB **在飞**上限（派发窗口），不是阵列深度。rob tag 只有 ROB_W=8 位，而所有
  // 冲刷/写回门控都用 8 位有符号年龄比较（`$signed(a-b)>0` / `tag_younger`），
  // 只有"在飞 < 2^(ROB_W-1) = 128"时该比较才是单值；PRF 条目数（128 in-flight +
  // 32 arch）本来就按这个上限设计。派发侧必须消费它（rename.accept），否则 ROB
  // 可以堆到 250 条，年龄比较失真 ⇒ 写回被 flush 门控误杀而 uop 未被移除，
  // 出现永久不完成项（hp10 死锁，I-51）。
  parameter int ROB_INFLIGHT_MAX = 128;
  parameter int PREG_W   = $clog2(PRF_INT_ENTRIES > PRF_FP_ENTRIES ? PRF_INT_ENTRIES : PRF_FP_ENTRIES);
  parameter int LQ_W     = $clog2(LQ_ENTRIES);
  parameter int SQ_W     = $clog2(SQ_ENTRIES);

  // ---- L1 几何（VIPT，4KB page 下别名位 = IDX_W + BLK_W - 12）-------------
  parameter int L1I_KB   = 64;
  parameter int L1I_WAYS = 8;
  parameter int L1I_SETS = L1I_KB * 1024 / BLK_N / L1I_WAYS;
  parameter int L1I_IDX_W = $clog2(L1I_SETS);
  parameter int L1I_TAG_W = PA_W - BLK_W - L1I_IDX_W;
  parameter int L1I_ALIAS_W = (L1I_IDX_W + BLK_W) > 12 ? (L1I_IDX_W + BLK_W - 12) : 0;

  parameter int L1D_KB   = 64;
  parameter int L1D_WAYS = 8;
  parameter int L1D_SETS = L1D_KB * 1024 / BLK_N / L1D_WAYS;
  parameter int L1D_IDX_W = $clog2(L1D_SETS);
  parameter int L1D_TAG_W = PA_W - BLK_W - L1D_IDX_W;
  parameter int L1D_ALIAS_W = (L1D_IDX_W + BLK_W) > 12 ? (L1D_IDX_W + BLK_W - 12) : 0;

  // ---- L1D 命中延迟开关（wave2 候选 B）----------------------------------
  //   0 = 3 拍（A 级发 tag 读 → B 级比较+发 data 读 → C 级出数），**默认**；
  //   1 = 2 拍（A 级 tag 与 data 并行读 → B 级 way mux 直接给 LSU 的同拍唤醒，
  //       名称里的 "L1D_HITLAT=2" 即此模式）。`ld_rsp_*` 的拍位两种模式都不变，
  //       load 的 LQ/ROB 完成仍在 M1；1 只多一条 B 级快口。
  //   改动影响 `rtl/lsu/openpif_l1d.sv`（读口分配 / way mux）与
  //   `rtl/lsu/openpif_lsu.sv`（`e2wb_*` 的 E1 源）。逐拍等价判据：0 时必须与
  //   改动前指纹一致（无新增可观测行为）。
  parameter bit L1D_FASTHIT = 1'b1;   // I-195：=1 命中 2 拍（i10 -4.42%）；原 sleep 阻塞已证为 TB 从端模型缺陷（I-198/I-202，commit d93631a5c），两档 19/0/0 + sleep 20/20

  // ---- SO_FASTPATH：`STORE_ORDER` 保守门 → I1 精确别名判定 ----------------
  //   0（**默认，交付态**）⇒ 完全走 `openpif_iq` 的 `STORE_ORDER` 保守门
  //        （任何更老 store 在 IQ 里就挡读者），行为逐位不变；
  //   1 ⇒ IQ 侧门旁路（`SO_GATE_EN=0`），改由两条合起来放行：
  //        ① IQ 仍挡"更老 store **尚无早期地址**"的读者（`ord_ne_*`，结构性保守）；
  //        ② LSU 的 I1 用 SQ 的"地址已知"视图（`ead_*`）做 load↔store **字节区间**
  //           别名检查（`openpif_so_alias`）：命中 ⇒ 该拍不受理，op 留在 IQ。
  //        即放行条件 = "所有更老 store 的地址都已知 **且** 与本 load 访问区间不相交"；
  //        任一不满足 ⇒ 回退保守阻塞。AMO/LR/SC 的读旧值**不**享受这条放行
  //        （它们的读在 LSU 的 amo_rd 相，不在 I1 检查覆盖内）。
  //   `SO_ALIAS_MODE`（仅 SO_FASTPATH=1 时有意义）：0 = 96 项 12 b **页内偏移区间**
  //        精确比较（含页内加法/端点比较）；1 = **8 B 块粒度**（9 b 比较、无加法）
  //        —— 更省面积/时序，代价只是假别名（更保守，不会错值）。
  //   跨 4 KiB 的 store（off+nbytes > 4096）不能用页内偏移比较（低 12 位会绕页）：
  //        SQ 把它从偏移视图中剔除并置 `xpage` ⇒ 检查器对它后面的读者**一律保守挡**。
  //   A/B 用法：`QY_RTL_DEFINES="-DQY_SO_FASTPATH [-DQY_SO_ALIAS_MODE]"`
  //        （`run_core_rtl.sh` / `run_vendor_tb.sh --local` 均透传）。
  //   早期地址源：`rtl/core/openpif_core_top.sv` 的 `g_so_ead`（借用整数 PRF 组 7 的
  //        s0 读口 + 40 b 加法器，dispatch 后 3 拍写 `sq.ead_wr_*`）。它只在
  //        `SO_FASTPATH=1` 时存在 ⇒ 默认构建的 PRF 端口/时序零变化。
`ifdef QY_SO_FASTPATH
  parameter bit SO_FASTPATH = 1'b1;
`else
  // PerfNext-20261129：默认翻 1（= `QY_SO_FASTPATH` 定义态）。A/B 实测 = −0.87%（`I-483`/`I-510`，vendor ELF），
  // 参考 TB 19/0/0、ACT 228/18、legacy IDENTICAL 已绿；仍待 `core_top` 盲区块级时序证据。
  parameter bit SO_FASTPATH = 1'b1;
`endif
`ifdef QY_SO_ALIAS_MODE
  parameter bit SO_ALIAS_MODE = 1'b1;
`else
  parameter bit SO_ALIAS_MODE = 1'b0;
`endif

  // ---- L2 几何 ------------------------------------------------------------
  parameter int L2_KB    = 1024;
  parameter int L2_WAYS  = 16;
  parameter int L2_SETS  = L2_KB * 1024 / BLK_N / L2_WAYS;
  parameter int L2_IDX_W = $clog2(L2_SETS);
  parameter int L2_TAG_W = PA_W - BLK_W - L2_IDX_W;

  // ---- TLB ----------------------------------------------------------------
  parameter int ITLB_ENTRIES   = 32;
  parameter int DTLB_ENTRIES   = 48;
  parameter int JTLB_ENTRIES   = 1024;
  parameter int PAGE_WALKERS   = 2;
  parameter int PMP_ENTRIES    = 16;

  // ---- BPU ----------------------------------------------------------------
  parameter int UBTB_ENTRIES = 256;
  parameter int BTB_ENTRIES  = 4096;
  parameter int TAGE_TABLES  = 4;   // tagged T1..T4 only; T0 base table separate (bpu.md §2.2)
  parameter int ITTAGE_ENTRIES = 256;
  parameter int RAS_ENTRIES  = 32;
  parameter int LOOP_BUF_UOPS = 128;  // 512 B 体（决策：6-wide 下扩到 128 uop / 512 B）
  parameter int LOOP_BUF_BYTES = 512;
  parameter int BR_ID_W      = $clog2(RAT_CHECKPOINTS);   // checkpoint 标签宽度（4→2 bit / 8→3 bit）

  // ---- 半精度浮点 Zfh（M2，决策 5-03）-------------------------------------
  // 1 = 实现 Zfh 全量（含 Zfhmin）：flh/fsh、fmv、fcvt、fadd/fsub/fmul/fdiv/
  // fsqrt/fmadd/fmsub/fnmadd/fnmsub.h、fcmp/fclass/fmin/fmax.h；复用 F/FMA 通路，
  // 复用 f0-f31 与 fflags/frm。0 = 相关编码非法（cause 2）。
  parameter bit ENABLE_ZFH   = 1'b1;

  // ---- 压缩扩展 Zc*（M3 门控）---------------------------------------------
  // ENABLE_ZC=0 时 Zcb 编码（C.LBU/C.LHU/C.LH/C.SB/C.SH/C.ZEXT.B 等）按非法指令（cause 2）处理；
  // Zca 属基础 C（恒实现），Zcd（c.fld/c.fsd/c.fldsp/c.fsdsp）属基础 C+D（恒实现），
  // 二者**不受本参数影响**；Zcmp/Zcmt 未实现（Zcmt 编码恒非法，Zcmp 别名 C.FSDSP）。
  // 默认 1（2026-12-04 用户决策：Zc* 默认开启）。
  parameter bit ENABLE_ZC    = 1'b1;

  // ---- 向量（RVV 1.0，M4）-------------------------------------------------
  // ENABLE_RVV=1：**声明**实现 V 扩展（misa.V=1，CSR/参数口径按 RVV 1.0）。
  //   P1 已交付：vsetvli/vsetivli/vsetvl 的架构语义 + 7 条向量 CSR + 参数派生
  //   （rtl/vector/）。数据通路（VR 堆/ALU/访存）属 P2+，尚未落地。
  // 编译期覆盖：**默认 1**（2026-12-04 用户决策 1-02：默认开启 RVV；
  //   原 D-RVV-03/ccde23fab 的「默认 0」被本决策取代）。
  //   * 关闭通路：`-DOPENPIF_RVV_DIS`（两向判别实验/回归对照专用）；
  //   * `+define+OPENPIF_RVV` 保留为兼容写法（与默认 1 等价）。
  //   已知后果（1-02 接受）：`m5_rvv`/`m5_rvv_lmul` 从 scope 例外转为需通过项；
  //   面积/时序（含 400 ps）与 CMP 证据需按 V=1 构建重测。
`ifdef OPENPIF_RVV_DIS
  parameter bit ENABLE_RVV      = 1'b0;
`else
  parameter bit ENABLE_RVV      = 1'b1;
`endif
  // VEC_EXEC_READY：向量**执行槽**是否接线完成（FU_VEC 有消费者、dispatch/issue
  //   能发射它）。0 ⇒ 向量指令（含 vset 族）在译码期一律判非法（cause 2，
  //   mtval=编码），这是「已声明、未实现 ⇒ 显式非法」的安全态；接线落地后置 1，
  //   vset 族才放行为合法并交给 openpif_vec_ctrl 执行。
  // S1（2026-12-02）：vset 族执行槽已落地（P3 阻塞槽 + u_vec_ctrl + CSR 面，
  //   fpu_vector.md §5.1 / rvv.md §2.2），故置 1。数据类 V 指令仍由 decode 判非法
  //   （它们的 legal 门另含 RVV_VEC_PORT && RVV_VEC_PART_READY，见 decode_pkg）。
  parameter bit VEC_EXEC_READY  = 1'b1;
  // RVV_VEC_PORT：向量执行口（第 9 口 P8 + IQ_P_VEC 分区）是否**存在**。
  //   elaboration-time 常量：0 时分区/端口都不生成，`fu_to_part(FU_VEC)` 回落 IQ_P_BR
  //   （P1 现状）⇒ 默认档网表逐位不变。
  parameter bit RVV_VEC_PORT    = ENABLE_RVV && VEC_EXEC_READY;
  // RVV_VEC_PART_READY：IQ 里**真的存在**第 6 分区（`IQ_P_VEC`）与第 9 口 `P8`。
  // S2（2026-12-02）起分区落地，置 1。默认档 ENABLE_RVV=0 ⇒ RVV_VEC_PORT=0 ⇒
  //   分区/端口仍不例化、`fu_to_part(FU_VEC)` 回落 IQ_P_BR，网表逐位不变；
  //   只有 +define+OPENPIF_RVV（ENABLE_RVV=1）构建才生成向量执行面。
  parameter bit RVV_VEC_PART_READY = 1'b1;
  parameter int VLEN         = 128;
  parameter int ELEN         = 64;
  parameter int VEC_LMUL_MAX = 8;
  parameter int VEC_VREG     = 32;
  // ---- 向量访存（S3）------------------------------------------------------
  // VEC_MEM_GROUP_BYTES：LSU 向量请求口的**元素组**宽度（字节）。
  //   本实现 = VLEN/8 = 16：一条组请求携带 1..16 B + 组内字节掩码，组内不跨
  //   16 B 窗口（跨窗/跨 4 KiB 由 LSU 向量引擎内部拆成 ≤2 拍）。
  // VEC_MEM_MAX_ELEMS：一条向量访存指令的最大元素数（vl 上界；VLEN/SEW × LMUL
  //   的最小 SEW=8 情形 = 16 × 8 = 128）。
  // VEC_MEM_GROUPS：LSU 向量组表深度（一条向量指令的组按程序序排队；不是逐元素
  //   分配 LQ/SQ 项 —— 元素计数留在 `openpif_vec_mem` 定序器）。
  parameter int VEC_MEM_GROUP_BYTES = 16;
  parameter int VEC_MEM_MAX_ELEMS   = 128;
  parameter int VEC_MEM_GROUPS      = 2;

  // ---- 系统 ---------------------------------------------------------------
  parameter logic [63:0] RESET_VEC = 64'h0000_0000_8000_0000;
  // 复位向量 strap 的对齐粒度（bit 数）。默认 1 = 既有契约（rvba[0]=0，2 B 对齐）。
  // FPGA/BRAM 集成要求 boot_pc 落在 4 KiB 页边界：定义 `QY_BOOT_PC_4K` 后
  // cluster 的 strap SVA 改为检查 rvba[11:0]==0；RTL 行为不变，只是断言更严。
  `ifdef QY_BOOT_PC_4K
  parameter int BOOT_PC_ALIGN_LSB = 12;
  `else
  parameter int BOOT_PC_ALIGN_LSB = 1;
  `endif
  // hart id 引脚宽度：集成手册 `pad_core(x)_hartid[7:0]`（IM-R2S1 §4.6 p45）。
  // 缺省 8；多 cluster 时全局 hart 号 = cluster_base + 核内序号。单核 tie 0 时
  // mhartid 读值仍为 0，行为与旧 HART_ID_W=4 逐位一致。
  parameter int HART_ID_W = 8;
  parameter int PMU_COUNTERS = 8;     // mhpmcounter3..10；11..31 不存在
  parameter int N_TRIG       = 4;     // mcontrol 个数，无链

  // ---- 观测口资源开关 -----------------------------------------------------
  // OBS_TRACE_EN=1（默认）：cluster 把核的 retire_* 6 lane trace 原样引出，
  //   行为与加本参数前逐位相同。
  // OBS_TRACE_EN=0：cluster 把 retire_valid/pc/inst/rd/wdata/priv 恒置 0，
  //   核的这些输出不再有负载 ⇒ 综合可裁掉 trace 产生/汇聚逻辑（省 LUT/FF）。
  //   mcause/halted/instret 属状态观测（OBS-02），不受本开关影响。
  // 打开方式：编译期 `-DQY_OBS_TRACE_OFF`（与 `QY_SO_FASTPATH` 同一风格）。
  `ifdef QY_OBS_TRACE_OFF
  parameter bit OBS_TRACE_EN = 1'b0;
  `else
  parameter bit OBS_TRACE_EN = 1'b1;
  `endif

  // misa（只读常量）：MXL=2(RV64) + I/M/A/F/D/C + B + S/U + V，逐位绑定使能里程碑
  //   bit 8      I  ← M1（RV64I）
  //   bit 0/2/3/5  A/C/D/F ← M2
  //   bit 12     M  ← M2
  //   bit 1      B  ← M2；Zba/Zbb/Zbc/Zbs 已全部交付，故置 1（B 是这四个扩展的集合位）
  //   bit 18/20  S/U ← M2
  //   bit 7      H  ← M3（M1/M2 保持 0；开启 H 时再改此处）
  //   bit 21     V  ← M4：**P1 起置 1**（ENABLE_RVV=1；向量配置指令 + CSR 已交付，
  //              见 rtl/vector/ 与 spec/design/microarch/rvv.md）。未实现的向量
  //              运算/访存编码在译码期显式判非法（cause 2 + mtval），不静默。
  //   bit 23     X  ← M4（Cust 子集，未交付前保持 0）
  //   misa.C=1 表示基础压缩指令（RV64GC 必需，decode 做 RVC 展开）；
  //   ENABLE_ZC=0 只关可选 Zc*（Zca/Zcb/Zcd/Zcf），两者语义不同，不矛盾。
  //   合计 = 0x8000_0000_0000_0000 + 0x0000_0000_0034_0000(bit21+bit20+bit18)
  //        + 0x0000_0000_0000_112f(bit12+8+5+3+2+1+0)
  parameter logic [63:0] MISA_BASE = 64'h8000_0000_0014_112f;
  parameter logic [63:0] MISA = MISA_BASE | (ENABLE_RVV ? 64'h0000_0000_0020_0000 : 64'h0);

  // ---- L2 / 总线 ----------------------------------------------------------
  parameter int L2_TAG_LAT      = 2;
  parameter int L2_DATA_LAT     = 3;
  parameter int L2_TAG_SETUP_FLOP = 1;
  parameter int L2_DATA_SETUP_FLOP = 1;
  parameter int L2_MSHR         = 32;
  parameter int L2_SNOOP_BUF    = 2;
  parameter int L2_ECC_EN       = 1;      // MCCR2.ECCEN 复位值
  parameter int BUS_ID_W        = 4;      // ACE/AXI 主口 ARID/AWID/BID/RID
  // ---- AXI 特性开关（SI-B1；默认全 0 = 与加参数前逐位一致）----------------
  // BUS_WRAP4_EN=1：4 拍（AxLEN=3）读 burst 以 WRAP4 发出（地址 64 B 对齐时与
  //   INCR 的数据顺序相同，属手册 §6.2.1.1 允许的传输类型）；写始终 INCR。
  parameter bit BUS_WRAP4_EN    = 1'b0;
  // BUS_OUT_REG=1：AR/AW 出栈各加 1 级寄存器（引脚时序解耦）；0 = 组合直通。
  parameter bit BUS_OUT_REG     = 1'b0;
  // BUS_LP_CHAN_EN=1：低功耗通道生效；csysreq 为 SoC 请求，csysack 在总线
  //   无在飞事务时同拍应答，cactive = ~idle。0 = csysack/cactive 恒 1（手册复位值）。
  parameter bit BUS_LP_CHAN_EN  = 1'b0;
  // 主口类型：1 = ACE-lite（默认，与手册集成口径一致）；0 = 纯 AXI4。
  // BUSTYPE=0 时 bus_axi_master 把 arsnoop/awsnoop/ardomain/awdomain 与
  // arlock/awlock 驱动为确定常量 0（无 X、无悬空），供不启用一致性的 FPGA 配置。
  // core_top 的 l2_top 实例需把 `.BUSTYPE(1)` 改为 `.BUSTYPE(BUS_BUSTYPE)`
  // （跨 owner，diff 见 spec/design/ip_fpga_reqs.md §2）。
  `ifdef QY_BUS_AXI4
  parameter int BUS_BUSTYPE    = 0;
  `else
  parameter int BUS_BUSTYPE    = 1;
  `endif
  parameter int BUS_RD_OSTD     = 8;
  parameter int BUS_WR_OSTD     = 8;
  parameter int LLP_RD_OSTD     = 4;
  parameter int LLP_WR_OSTD     = 4;
  parameter int BUS_CLK_RATIO   = 1;
  parameter int DCP_ID_W        = 5;      // AXI4 slave 外部端口宽度：手册 §11.2 / ip_list IP-05
  // DCP_EN=1：l2_top 例化 DCP AXI4 从口并挂到 L2 CIU；0（默认）端口输出常量、
  //   不产生任何逻辑（网表与加参数前一致）。
  parameter bit DCP_EN          = 1'b0;
  // DCP 数据位宽：手册为 128（AxSIZE=100）；32/64 供小位宽集成档（SIZE 随之变化）。
  parameter int DCP_DATA_W      = 128;
  parameter int PTW_NUM         = 2;
  parameter int PREFETCH_STREAMS = 8;
  parameter int MSHR_WB         = 4;
  parameter int REPLAY_Q        = 8;

  // ---- 一致性 -------------------------------------------------------------
  parameter int ACE_ID_W      = 4;   // 8 outstanding/ID
  parameter int OUTSTANDING_RD = 8;
  parameter int OUTSTANDING_WR = 8;
endpackage
