// openpif_lsu_pkg.sv — LSU 内部类型与纯组合辅助函数
//
// 职责
//   为 `rtl/lsu/**` 提供专用类型（流水操作 `lsu_op_t`、LQ/SQ 项）与可综合的
//   字节掩码/对齐/年龄比较函数。跨模块契约（`uop_t`/`lsq_entry_t`/`wb_pkt_t`）
//   仍只来自 `openpif_types_pkg`，本包不重新定义它们的字段。
//
// 时钟 / 复位
//   纯声明/函数，无时钟无复位。
//
// 关键不变量
//   I-1 `lsu_byte_mask` 的 `<nbytes> <= 8`、`off <= 15`，返回值是 16 B 窗口内的
//       字节使能（低 16 bit 为第一拍，高 16 bit 为跨窗第二拍）。
//   I-2 年龄比较一律用"模差值 < 2^(SEQ_W-1)"判老。`seq` 由 LSU 顶层按 ROB 头
//       扩展生成（程序序，不是到达 LSU 的顺序）；LSU 窗口（LQ 128 + SQ 96）远小于
//       512，且任意两个在飞项的程序序距离 < 256，因此回绕不会翻转比较结果。
//   I-3 rob_tag 的 younger 判定用同一模差值口径（ROB_ENTRIES=256 半窗）。
//   I-4 FP 访存只由 opcode 判型（`LSU_OPC_LOAD_FP`/`LSU_OPC_STORE_FP`），宽度仍取
//       `uop_t.mem_size`（flw=W、fld=D）；`lsu_fp_load_align` 是 flw 的 NaN-box 唯一
//       实现处，整数 load 不得调用它。
//
// @spec-ref spec/design/microarch/memory.md §3 §4 §7
// @spec-ref spec/design/microarch/fpu_vector.md §4（FP load NaN-box / FP store 读口）
// @spec-ref spec/design/microarch/interface.md §1（命名）、§4（uop_t 字段来源）
// @agent-caution 本包内的 `mem_size_e` 编码必须与 `openpif_types_pkg` 一致；
//   新增访存宽度时先改 types_pkg 与 interface.md，再改这里。

package openpif_lsu_pkg;

  import openpif_params_pkg::*;
  import openpif_types_pkg::*;

  // ---- 结构常量 -----------------------------------------------------------
  localparam int LSU_LANES   = 2;                 // 2 load + 2 store 发射
  localparam int WIN_BYTES   = 16;                // 访存窗口（memory.md §4）
  localparam int WIN_W       = 4;                 // 窗口内偏移宽度
  localparam int BE_W        = WIN_BYTES;         // 16 B 字节使能
  // 程序序序号宽度（老化比较半窗 = 2^(SEQ_W-1)）。
  // @spec-invariant(I-172) 半窗必须覆盖 LSU 内**任意两个被比较项**的真实程序序距离：
  //   ① 未退休项之间（含 LQ 项 ↔ 新 store）：两者都在 ROB 窗口内 ⇒ 距离 ≤
  //      ROB_INFLIGHT_MAX = 128（`openpif_rob` 把派发窗口收敛到 128）；
  //   ② SQ 项 ↔ 新 load：**没有 ROB 上界** —— committed 但未 drain 的 store 已退出
  //      ROB，`seq` 冻结在发射拍，而 head 继续按序前进（MMIO/慢写/写在 miss 后面的
  //      store 可滞留任意久）。CoreMark i1 实测最大滞留距离 **577**；旧 `SEQ_W=10`
  //      （半窗 512）因此把本该转发的 store 判成"更年轻"，load 直读 L1D 旧值
  //      ⇒ 首个架构分歧 pc=0x8000022a，CRC 错。
  //   ②无界 ⇒ 加宽只能把阈值推远，所以另配结构性护栏（见 openpif_lsu.sv 的
  //   I172_GUARD）：`po_base − oldest_undrained_sq_seq ≥ 3/4·半窗` 时禁止 load 在 M1
  //   完成/转发（replay 等该 store）并禁止注入 AMO ⇒ 被采信的任意比较满足
  //   distance ≤ 24576 + 128 = 24704 < 32768。
  //   取值：16 b（半窗 32768）。为什么不是 11 b（半窗 1024）：护栏要到 768 就触发，
  //   而实测滞留距离已到 577，护栏会频繁进入"放行不了 load"的状态，且 1024−768 = 256
  //   只剩 2×ROB 窗口的余量；16 b 让护栏成为永不触发的安全网（CoreMark 全程 0 次）。
  //   改本参数必须同步改：① 本不变量；② `openpif_lsu.sv` 的 `PO_EP_W`
  //   （epoch 位宽 = SEQ_W−9，覆盖 ROB head 9 bit 之外的进位）；
  //   ③ rtl/mem 的 LSU_SQ/LSU_LQ 行宽（= `$bits(lsu_{sq,lq}_entry_t)`，经
  //   `utils/gen_sram.py` 生成）。
  localparam int SEQ_W       = 16;
  localparam int L2_ID_W     = 4;                 // MSHR / L2 id 宽度（memory.md §15）
  localparam int L1D_STATE_W = 2;
  localparam int L1D_WAYS_L  = L1D_WAYS;          // 8
  localparam int L1D_WAY_W   = $clog2(L1D_WAYS);  // 3
  localparam int L1D_WORD_W  = 2;                 // 64 B 行 = 4 × 16 B
  localparam int TAG_ROW_W   = 32;                // sram_inventory L1D_TAG 行宽
  localparam int TAG_PA_W    = 28;                // 行内 tag 字段（PA[39:12]）
  localparam int L1D_MSHR_D  = MSHR_D;            // 16

  // L1D tag 行状态编码（行格式 {tag[27:0], state[1:0], dirty, lock}）
  localparam logic [L1D_STATE_W-1:0] L1D_ST_INVALID = 2'd0;
  localparam logic [L1D_STATE_W-1:0] L1D_ST_CLEAN   = 2'd1;
  localparam logic [L1D_STATE_W-1:0] L1D_ST_DIRTY   = 2'd3;

  // FP load/store 的 opcode（RISC-V LOAD-FP / STORE-FP）。
  // `uop_t` 没有 `is_fp` 字段，与 `openpif_rename_pkg::dst_is_fp` 同口径：由 opcode
  // 低 7 位在消费侧就地判定，不给跨 block 结构体加端口（interface.md §4）。
  localparam logic [6:0] LSU_OPC_LOAD_FP  = 7'b000_0111;
  localparam logic [6:0] LSU_OPC_STORE_FP = 7'b010_0111;

  // L2 请求类型（memory.md §15 type）
  typedef enum logic [2:0] {
    L2_RD_FILL = 3'd0,
    L2_WR_WB   = 3'd1,
    L2_AMO     = 3'd2,
    L2_CMO     = 3'd3,
    L2_SYNC    = 3'd4,
    L2_NC_LD   = 3'd5,
    L2_NC_ST   = 3'd6,
    L2_RSVD7   = 3'd7
  } l2_req_type_e;

  // ---- 纯组合辅助函数 -----------------------------------------------------
  // 尺寸 -> 字节数；非法编码返回 0（由上层当作异常/无访问）
  function automatic logic [3:0] lsu_size_bytes(input logic [1:0] size);
    unique case (size)
      2'd0:    lsu_size_bytes = 4'd1;   // MEM_B
      2'd1:    lsu_size_bytes = 4'd2;   // MEM_H
      2'd2:    lsu_size_bytes = 4'd4;   // MEM_W
      default: lsu_size_bytes = 4'd8;   // MEM_D
    endcase
  endfunction

  // CustMemIdx（索引寻址）：decode 把 `rs2 << imm2` 形式编码进 uop 的 `imm`
  //   imm[63]=1、imm[61:2]=0、imm[1:0]=imm2，**imm[62] = 索引是否 zext.w**
  //   （I-156 的 UR 族 `lur*/sur*`：`rs1 + (zext.w(rs2) << imm2)`）。
  //   12 bit 符号扩展的字节偏移取不到该图案（bit63=1 ⇒ bits[62:12] 全 1），故判定
  //   无歧义；索引值本身走第二源通路（`issue_sdata_i`），AGU 用 `idx_en_i`/
  //   `idx_sh_i` 算 `base + (idx << imm2)`，zx 时索引先零扩展（见 LSU 的 agu_idx）。
  //   两个判据必须**同源**：`lsu_is_idx_imm` 决定「是不是索引形态」（AGU 使能与
  //   LSU 的被存值 mux 都只吃它），`lsu_idx_zx` 只决定索引的扩展口径。
  // @spec-ref spec/ip/isa.md §2.9（LR*/SR*/LUR*/SUR* 位移寻址）
  // 掩码比较（读出所有位，避免"函数入参位未用"告警）：只允许 imm[62] 与 imm[1:0] 自由。
  //   bit63 必须 1；bits61:2 必须 0；bit62 = zext.w 标记；bits1:0 = imm2。
  function automatic logic lsu_is_idx_imm(input logic [63:0] imm);
    return ((imm & 64'hBFFF_FFFF_FFFF_FFFC) == 64'h8000_0000_0000_0000);
  endfunction

  // 索引零扩展标记（UR 族）：只有与 `lsu_is_idx_imm` 同时为真才有意义。
  function automatic logic lsu_idx_zx(input logic [63:0] imm);
    return ((imm & 64'hC000_0000_0000_0000) == 64'hC000_0000_0000_0000);
  endfunction

  // 成对 store 标记（I-110，`th.sdd/swd`）：`imm[62]=1`、`imm[63]=0`（与 MemIdx 的
  // 索引 marker 互斥），`imm[38:0]` 仍是 `imm2 << shift` 的地址位移。
  // 为什么借用 `imm` 的高位：AGU 只取 `imm[VA_W-1:0]`（39 bit）做加法，bit62 不参与
  // 地址；而 `uop_t` 没有"成对 store"字段，另开一条 IQ side-band 要为 1 bit 付整条
  // 通路。MemIdx 的索引形态已用同一手法（`lsu_is_idx_imm`，`imm[63]=1`）。
  // 两个判据必须互补：`imm[63]=1` ⇒ 索引形态；`imm[62]=1 && imm[63]=0` ⇒ 成对 store。
  // 掩码比较（读出所有位，避免"函数入参位未用"告警）：bit63 必须 0（否则是 MemIdx 索引
  // marker）、bit62 必须 1。imm[61:0] 不参与判据（其中 imm[38:0] 是地址位移）。
  function automatic logic lsu_is_pair_store_imm(input logic [63:0] imm);
    return ((imm & 64'hC000_0000_0000_0000) == 64'h4000_0000_0000_0000);
  endfunction

  // CustMemIdx **IA/IB（基址自增）** marker（I-131）：与上面两个 marker 三者互斥。
  //   imm[63] = 1（MemIdx 族）、imm[62] = 0（与 LR*/LUR* 的 zx 位区分）、
  //   imm[61] = 1（基址回写子标记；`lsu_is_idx_imm` 要求 imm[61:2]==0 ⇒ 无歧义）。
  //   imm[60]      = ia（1 = increment **after**，0 = increment **before**）
  //   imm[47:40]   = 增量 `sext5(imm5) << imm2`（8 bit 有符号；范围 -128..120）
  //   imm[38:0]    = 访问偏移（IB = 增量本身，IA = 0）—— 只有 AGU 读这一段，
  //                  故 marker 与增量都不进地址（与 MemPair 的 imm[62] 手法同源）。
  // 语义（isa.md §2.9 as-built，逐条对 厂商 A binutils 取证）：
  //   IA：`rd := mem[rs1]`，之后 `rs1 := rs1 + delta`（store 同构：先存后更新）
  //   IB：先 `rs1 := rs1 + delta`，再访问**新** `rs1`
  //   基址回写是**第二个目的**（复用 `dst_preg2`/ROB `wb_pend`），值 = 新的 rs1
  //   （架构值，不是 PA）；访存异常时不回写（异常完成让另一笔作废）。
  function automatic logic lsu_is_upd_imm(input logic [63:0] imm);
    // 掩码只覆盖 bits63:61（bit60 = ia、bits47:40 = 增量、bits38:0 = 访问偏移都
    // 不参与判据）
    return ((imm & 64'hE000_0000_0000_0000) == 64'hA000_0000_0000_0000);
  endfunction

  // 掩码比较口径（读出所有位，避免"函数入参位未用"告警）
  function automatic logic lsu_upd_is_ia(input logic [63:0] imm);
    return ((imm & 64'h1000_0000_0000_0000) == 64'h1000_0000_0000_0000);
  endfunction

  // 增量（sext8 → 64 bit）：`sext5(imm5) << imm2`
  function automatic logic [63:0] lsu_upd_inc(input logic [63:0] imm);
    logic [7:0] inc8;
    inc8 = 8'((imm & 64'h0000_FF00_0000_0000) >> 40);
    return {{56{inc8[7]}}, inc8};
  endfunction

  // 16 B 窗口字节使能（32 bit：高 16 bit 为跨窗第二拍）
  function automatic logic [31:0] lsu_byte_mask(input logic [3:0] off,
                                                input logic [3:0] nbytes);
    logic [31:0] ones;
    ones = (32'd1 << nbytes) - 32'd1;   // nbytes<=8，移位安全
    lsu_byte_mask = ones << off;
  endfunction

  // 5 bit 版本（I-110）：成对 store（`sdd`）的**范围**是 16 B —— CAM 的覆盖/重叠
  // 判定必须按整对判，否则只与高半重叠的 load 会漏判而直读 L1D 的旧值。
  // 4 bit 装不下 16，故单独一个函数（已有调用点全是 ≤8 B，不动它们）。
  function automatic logic [31:0] lsu_byte_mask5(input logic [3:0] off,
                                                 input logic [4:0] nbytes);
    logic [31:0] ones;
    ones = (32'd1 << nbytes) - 32'd1;   // nbytes<=16，32 位移位安全
    lsu_byte_mask5 = ones << off;
  endfunction

  // store 数据在 32 B 窗口内的对齐位置（低 16 B 是第一拍，高 16 B 是跨窗第二拍）
  function automatic logic [255:0] lsu_store_win(input logic [63:0] data,
                                                 input logic [3:0]  off);
    logic [255:0] ext;
    ext = 256'({192'd0, data});
    ext = ext << (off * 8);
    lsu_store_win = ext;
  endfunction

  // 32 B 窗口数据 -> 按 load 尺寸/符号扩展的 64 bit 结果
  // [127:0] = 低 16 B 字，[255:128] = 跨窗口时的高 16 B 字（memory.md §4：跨 16 B 窗口拆两拍）
  function automatic logic [63:0] lsu_load_align(input logic [255:0] win,
                                                 input logic [3:0]   off,
                                                 input logic [3:0]   nbytes,
                                                 input logic         uns);
    logic [63:0]  d;
    logic [63:0]  shifted_ext;
    d = 64'(win >> (off * 8));
    if (nbytes == 4'd8) begin
      lsu_load_align = d;
    end else begin
      shifted_ext = d << (64 - nbytes * 8);
      if (uns) begin
        lsu_load_align = shifted_ext >> (64 - nbytes * 8);
      end else begin
        lsu_load_align = 64'($signed(shifted_ext) >>> (64 - nbytes * 8));
      end
    end
  endfunction

  // FP load 数据格式化（F §11.3/§12、Zfh §3.1 boxing）：
  //   nbytes==4（flw）取低 32 bit 零扩展后把高 32 位置 1（NaN-box）
  //   nbytes==2（flh）取低 16 bit 后把高 48 位置 1
  //   nbytes==8（fld）原样
  // 不做符号扩展：FP 寄存器高位的 1 是 boxing 标记，不是数值扩展。
  function automatic logic [63:0] lsu_fp_load_align(input logic [255:0] win,
                                                    input logic [3:0]   off,
                                                    input logic [3:0]   nbytes);
    logic [63:0] d;
    d = lsu_load_align(win, off, nbytes, 1'b1);   // 零扩展取位
    unique case (nbytes)
      4'd2:    lsu_fp_load_align = {48'hFFFF_FFFF_FFFF, d[15:0]};
      4'd4:    lsu_fp_load_align = {32'hFFFF_FFFF, d[31:0]};
      default: lsu_fp_load_align = d;
    endcase
  endfunction

  // ---- AMO 读-改-写（唯一定义处）----------------------------------------
  //   缓存页 AMO 在 `openpif_amo` 内用它算新值；非缓存 AMO 由 `openpif_lsu_nc_path`
  //   在 L2 的独占读-写序列里用它算新值（同一函数，避免两份 ALU 语义漂移）。
  //   `.W` 在 32 bit 上运算并按符号扩展回 64 bit（与存储只取低 size 字节配合）。
  //   `AMO_NONE/AMO_LR/AMO_SC` 不是 RMW：返回 old（调用方保证不会用到）。
  function automatic logic [63:0] lsu_amo_rmw(
      input amo_op_e      op,
      input logic [1:0]   size,
      input logic [63:0]  old_v,
      input logic [63:0]  operand);
    logic [31:0] old_lo, op_lo, res_lo;
    logic [63:0] res_x;
    old_lo = old_v[31:0];
    op_lo  = operand[31:0];
    res_lo = 32'd0;
    case (op)
      AMO_SWAP: res_lo = op_lo;
      AMO_ADD:  res_lo = old_lo + op_lo;
      AMO_XOR:  res_lo = old_lo ^ op_lo;
      AMO_AND:  res_lo = old_lo & op_lo;
      AMO_OR:   res_lo = old_lo | op_lo;
      AMO_MIN:  res_lo = ($signed(old_lo) < $signed(op_lo)) ? old_lo : op_lo;
      AMO_MAX:  res_lo = ($signed(old_lo) > $signed(op_lo)) ? old_lo : op_lo;
      AMO_MINU: res_lo = (old_lo < op_lo) ? old_lo : op_lo;
      AMO_MAXU: res_lo = (old_lo > op_lo) ? old_lo : op_lo;
      default:  res_lo = old_lo;
    endcase
    if (size == 2'(MEM_W)) begin
      res_x = {{32{res_lo[31]}}, res_lo};
    end else begin
      case (op)
        AMO_SWAP: res_x = operand;
        AMO_ADD:  res_x = old_v + operand;
        AMO_XOR:  res_x = old_v ^ operand;
        AMO_AND:  res_x = old_v & operand;
        AMO_OR:   res_x = old_v | operand;
        AMO_MIN:  res_x = ($signed(old_v) < $signed(operand)) ? old_v : operand;
        AMO_MAX:  res_x = ($signed(old_v) > $signed(operand)) ? old_v : operand;
        AMO_MINU: res_x = (old_v < operand) ? old_v : operand;
        AMO_MAXU: res_x = (old_v > operand) ? old_v : operand;
        default:  res_x = old_v;
      endcase
    end
    return res_x;
  endfunction

  // 访问宽度对应的字节使能（8 B 块内，低 size 字节）：NC 存储/AMO 共用
  function automatic logic [7:0] lsu_size_strb8(input logic [1:0] size);
    unique case (size)
      2'd0:    lsu_size_strb8 = 8'h01;
      2'd1:    lsu_size_strb8 = 8'h03;
      2'd2:    lsu_size_strb8 = 8'h0f;
      default: lsu_size_strb8 = 8'hff;
    endcase
  endfunction

  // a 比 b 老（模差值口径）：(b - a) 落在 (0, 2^(SEQ_W-1)) 内
  function automatic logic lsu_is_older(input logic [SEQ_W-1:0] a,
                                        input logic [SEQ_W-1:0] b);
    logic [SEQ_W-1:0] diff;
    diff = b - a;
    lsu_is_older = (diff != '0) && !diff[SEQ_W-1];
  endfunction

  // D-1：程序序键的**唯一公式**（I-2 的生成侧）：
  //     seq = po_base + (rob_tag − head_tag)
  // `po_base = {回卷 epoch, rob_head_ext}`，epoch 只在 `openpif_lsu` 内维护（ROB
  //   头每回卷 512 递增；`rob_head_ext` 自身只有 1 个回卷位，跨多圈不可复现）⇒
  //   任何 seq 计算必须经 `openpif_lsu.po_base_o` 取**同一拍**基准调用本函数，
  //   **禁止在包外手写差式**：第一版 D-1 在 core_top 手写
  //   `rob_head_ext + (rob_tag − head)`，塌缩成到达序，`lsu_is_older` 把更年轻的
  //   store 判成更老 ⇒ load 永久阻塞（实测 i10 在 1141 条指令处死锁）。
  //   core_top 的同源审计拷贝（+ 逐拍相等断言）见 `openpif_core_top.sv` 的
  //   `g_so_ead`；LSU 内部调用点：`po0/po1`（发射序）、`ead_wr_seq`（D-1 早期写）、
  //   `flush_seq`（flush 截断）。
  function automatic logic [SEQ_W-1:0] lsu_po_seq(
      input logic [SEQ_W-1:0] po_base,   // {epoch, rob_head_ext}，同一拍基准
      input logic [ROB_W-1:0] head_tag,  // = rob_head_ext[ROB_W-1:0]
      input logic [ROB_W-1:0] rob_tag);
    // **先在 8 bit 内取模差，再零扩展进 SEQ_W 相加**。
    //   SV 的宽度 cast（`SEQ_W'(...)`）会把减法的**上下文**放大到 SEQ_W：8 bit
    //   操作数先零扩展再减 ⇒ `rob_tag < head_tag`（tag 回绕的更年轻项）时差值是
    //   16 bit 二补数（少一圈 mod-256 回绕），seq 集体偏 −256 ⇒ st_fwd 转发判序
    //   全错（实测默认构建 CoreMark CRC 错、90k 周期早退）。等价旧实现是 8 bit
    //   中间量 `po_d = rob_tag - head`（截断即取模）。
    return po_base + SEQ_W'(ROB_W'(rob_tag - head_tag));
  endfunction

  // t 比参考 tag 年轻（flush 截断用）
  function automatic logic lsu_tag_younger(input logic [ROB_W-1:0] t,
                                         input logic [ROB_W-1:0] base);
    // 7-bit magnitude compare 3+2+2；x=t^base 复用为 eq（~x）与 gt（t&x），
    // 使 base 每位每项只驱动一个 XOR（128 项高扇出负载减半）。
    logic [6:0] x, e, g;
    logic eq65, gt65, eq_hi, gt_hi, eq32, gt32, eq10, gt10, eq_lo, gt_lo, eq7, gt7;
    begin
      x = t[6:0] ^ base[6:0];
      e = ~x;
      g = t[6:0] & x;
      eq65 = e[6] & e[5]; gt65 = g[6] | (e[6] & g[5]);
      eq_hi = eq65 & e[4]; gt_hi = gt65 | (eq65 & g[4]);
      eq32 = e[3] & e[2]; gt32 = g[3] | (e[3] & g[2]);
      eq10 = e[1] & e[0]; gt10 = g[1] | (e[1] & g[0]);
      eq_lo = eq32 & eq10; gt_lo = gt32 | (eq32 & gt10);
      eq7 = eq_hi & eq_lo; gt7 = gt_hi | (eq_hi & gt_lo);
      lsu_tag_younger = ~(t[7] ^ base[7]) ? gt7 : (~gt7 & ~eq7);
    end
  endfunction

  // ---- 流水操作载体 -------------------------------------------------------
  // `lsu_issue_i` -> I1 -> E1 -> E2 -> M1 的唯一定义；字段在 valid 保持期间稳定。
  typedef struct packed {
    logic             valid;
    logic             is_replay;    // 从 replay 队列重发（不重新分配 LQ）
    logic             is_fp;        // FP load/store（flw/fld/fsw/fsd）
    logic             is_load;
    logic             is_store;
    logic             fault;        // 已判定异常，M1 只报 exc、不访存
    logic             cross4k;
    logic             misalign;
    logic             nc;           // 旁路 L1D（nc/Device，memory.md §13）
    logic             mmio;
    logic             is_sc;
    logic             is_lr;        // LR：M1 完成后置本地 reservation（memory.md §8）
    logic             amo_rd;       // AMO 的“读旧值”拍：M1 走 load 数据通路但不分配 LQ
    logic             amo_aq;       // aq：wb_ack 前不放行更年轻 mem op（memory.md §9）
    logic             amo_rl;       // rl：本 op 前等更老 store 写回/load 完成
    amo_op_e          amo_op;
    exc_cause_e       exc_cause;
    logic [VA_W-1:0]  exc_tval;
    logic [VA_W-1:0]  pc;
    logic [VA_W-1:0]  va;
    logic [PA_W-1:0]  pa;
    logic [1:0]       size;
    logic             uns;
    logic [3:0]       nbytes;
    logic [3:0]       off;
    logic [63:0]      sdata;        // 原始 store 数据（SQ 内保持原样）
    logic [ROB_W-1:0] rob_tag;
    // 目的物理寄存器：WB 写 PRF 的唯一来源（必须随 op 走完 E1/E2/M1，包括 replay
    // 与 nc 通路）。FP load 时该字段装 FP 索引（`wb_is_fp_o` 区分口径）。
    logic [PREG_W-1:0] dst_preg;
    // I-110（CustMemPair `th.ldd`）：成对 load 的**第二目的**。
    //   `dst_preg2 != 0` ⇔ 本 op 要把 16 B 一对写进两个架构寄存器（两个 preg）；
    //   LSU 因此把它拆成两遍 8 B 读：第一遍（低半）写 `dst_preg`、第二遍（高半）
    //   把 `dst_preg` 换成 `dst_preg2` 再写。`rd2 == x0` 时 rename 不给第二 preg
    //   ⇒ 这里恒 0 ⇒ 按普通单目的 load 处理（只取低半），与 ISA 一致。
    logic [PREG_W-1:0] dst_preg2;
    logic              is_pair;
    // I-110（CustMemPair `th.sdd/swd`）：成对 **store**。两个被存值走两条现成
    //   源通路 —— 第一笔在 `sdata`（decode 把 `rd1` 填进 `rs2`，即第二读口）、第二笔
    //   在 `sdata2`（decode 把 `rd2` 填进 `rs3` + `uses_src2`，即第三读口 `sidx`）。
    //   `is_pair_store` 由 decode 的 `imm[62]` marker 给出（见 `lsu_is_pair_store_imm`）。
    logic [63:0]       sdata2;
    logic              is_pair_store;
    // I-131（CustMemIdx IA/IB 基址自增）：本 op 还要把**基址**写回（第二目的 =
    // `dst_preg2`）。`upd_val` 在 I1 算好（IA = 旧基址 + 增量、IB = 新基址 = 访问
    // 地址），随 op 流过 E1/E2/M1；完成拍（cacheable load / store / nc 请求）
    // 把它锁进 LSU 的 1 项保持寄存器，再用**空闲写回槽**播出（与 ncwb 同一手法）。
    logic              upd_en;
    logic [VA_W-1:0]   upd_val;
    logic [SEQ_W-1:0] seq;
    logic [LQ_W-1:0]  lq_idx;
    logic [SQ_W-1:0]  sq_idx;
  } lsu_op_t;

  // ---- LQ 项 --------------------------------------------------------------
  // 注意：本结构体的打包宽度 = `rtl/mem/openpif_sram_lq` 行宽（161 b，不由本文件
  // 增删）。`is_fp` 因此不放这里，而由 `openpif_lq` 的 flop 影子（与 LR 标记同口径）
  // 通过 `rd_is_fp_o` 交给 top 组装重发 op。
  typedef struct packed {
    logic             valid;
    logic             completed;    // M1 已产生写回数据
    logic             committed;    // ROB 退休
    logic             replay_pend;  // 有未完成的 replay 需求
    logic             waiting;      // replay 目标（store ack / fill done）未达成
    logic             replay_blk;   // replay_cnt>=3 后的保守阻塞
    logic [1:0]       replay_cnt;   // 饱和计数（>=3 记 3）
    logic             wait_mshr;    // 1=等 fill_done，0=等 store wb_ack
    logic [3:0]       wait_id;      // MSHR id
    logic [SQ_W-1:0]  wait_sq;      // 阻塞它的 store
    logic [ROB_W-1:0] rob_tag;
    logic [SEQ_W-1:0] seq;
    logic [VA_W-1:0]  pc;
    logic [VA_W-1:0]  va;
    logic [PA_W-1:0]  pa;
    logic [1:0]       size;
    logic             uns;
    logic             nc;
    logic             mmio;
  } lsu_lq_entry_t;

  // ---- SQ 项 --------------------------------------------------------------
  // 打包宽度 = `rtl/mem/openpif_sram_sq` 行宽（197 b）。I-110 在 **MSB 端**追加 65 bit
  // （`pair` + `data2`），使原有 132 bit 的位位置/位图注释保持不变：
  //   [196] pair、[195:132] data2、[131:0] 原项。
  typedef struct packed {
    // I-110：成对 store（`th.sdd/swd`）标记 + 第二笔被存值。第二笔必须在**退休后**
    // drain 才写（store 不得提前可见），而 store 数据只能按 SQ 项保存 ⇒ 两项跟着项走。
    logic             pair;
    logic [63:0]      data2;
    logic             valid;
    logic             committed;
    logic             wb_ack;       // 写 L1D / 总线应答完成
    logic             fault;        // 已判定异常：drain 时丢弃
    logic             lo_done;      // 跨 16 B 窗口 store 的低窗口已写 / 成对 store 的第一笔已写
    logic             nc;
    logic             mmio;
    logic             is_sc;
    logic [1:0]       size;
    logic [ROB_W-1:0] rob_tag;
    logic [SEQ_W-1:0] seq;
    logic [PA_W-1:0]  pa;
    logic [63:0]      data;
  } lsu_sq_entry_t;

endpackage
