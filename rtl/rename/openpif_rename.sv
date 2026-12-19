// openpif_rename.sv — 6-lane 重命名：源查表（含组内旁路）、目的分配、checkpoint 控制、stall
//
// 位置
//   上游 `openpif_dec` 的 6 条 uop（`uop_t`）；本模块把 `src_preg` 字段里的**架构号**
//   换成物理号（约定：decode 在 rename 前把架构号填进 uop_t.src_preg[4:0]），并为
//   `dst_arch[0]` 分配新 preg / 记录 `old_preg`；`dst_arch[1]`（fflags）与 `dst_arch[2]`
//   （vec）不重命名（rename_dispatch.md §8）。
//
// 组内相关性
//   同组更老 lane 写过同一架构寄存器时，年轻 lane 的源必须看到新 preg；目的 `old_preg`
//   也必须是该更老 lane 的 `dst_preg`。实现为 lane 间的按序旁路（不是 RAT 阵列的写优先读，
//   RAT 写仍在时钟沿生效）。**不做**组内 WAW 目的 preg 复用：
//   ready 记分板与 IQ wakeup 都是 **preg 粒度**（唤醒标记 = PRF 写地址），两个 uop 共用
//   同一 dst preg 时，**更老那个的写回**就会唤醒"要更年轻那个值"的消费者，而读旧值 PRF
//   那一刻还是更老那条的结果 ⇒ 读到落后一代的操作数（CoreMark `auipc a4` + `addi a4`
//   同组、`add t0,a0,a4` 下一拍发射即命中，跳转目标算错）。freelist 余量裁剪本来就按
//   "每条 int/fp 目的各占 1 项"计数，故取消复用不增加 freelist 压力。
//
// 前缀裁剪
//   `plan_num_i`/`plan_mask_i` 来自 `openpif_dispatch` 的队列余量仲裁（ROB/IQ/LSQ/分支数），
//   本模块再用 freelist 余量把它裁成 `ren_num_o`；两段都只做前缀截断，不跳 lane。
//   `plan_mask_i` 就是 `l < plan_num_i` 的掩码形式（`plan_num_i` 只留给 stall 原因判定），
//   有效位判据走掩码位选，少一级 3 位比较。
//   checkpoint：组内最老分支 lane 分配一个 checkpoint（≤1/拍，S3 满则整组 stall）。
//
// @spec-ref spec/design/microarch/rename_dispatch.md §3/§4.1/§8
// @spec-ref spec/design/microarch/interface.md §4/§5

module openpif_rename
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_rename_pkg::*;
(
    // 纯组合：RAT/freelist/checkpoint 的状态更新发生在各自模块的时钟沿
    // ---- decode 输入 -------------------------------------------------------
    input  logic [CORE_WIDTH-1:0]                  dec_valid_i,
    input  openpif_types_pkg::uop_t [CORE_WIDTH-1:0] dec_uop_i,
    input  logic [NUM_W-1:0]             plan_num_i,
    // 同一份前缀裁决的**掩码**形式：`plan_mask_i[l] ≡ (l < plan_num_i)`。
    //   `fail`/`lanes_ok` 用它做位选，避免在关键锥上再解一次 3 位比较。
    input  logic [CORE_WIDTH-1:0]        plan_mask_i,
    // ---- RAT 读回（源）与全表 tap（目的 old_preg）--------------------------
    input  logic [CORE_WIDTH-1:0][1:0][8:0]        src_int_preg_i,
    input  logic [CORE_WIDTH-1:0][2:0][8:0]        src_fp_preg_i,
    input  logic [31:0][8:0]            rat_int_all_i,
    input  logic [31:0][8:0]            rat_fp_all_i,
    // ---- freelist 分配候选与余量 ------------------------------------------
    input  logic [CORE_WIDTH-1:0][8:0]             fl_int_alloc_i,
    input  logic [CORE_WIDTH-1:0][8:0]             fl_fp_alloc_i,
    input  logic [8:0]                  fl_int_count_i,
    input  logic [8:0]                  fl_fp_count_i,
    // ---- checkpoint --------------------------------------------------------
    input  logic [RAT_CHECKPOINTS-1:0]  ck_valid_i,
    input  logic [BR_ID_W-1:0]          ck_free_id_i,
    // ---- 全局 stall --------------------------------------------------------
    input  logic                        init_busy_i,
    input  logic                        rebuild_busy_i,
    // ---- 输出 --------------------------------------------------------------
    output logic [CORE_WIDTH-1:0]                  ren_valid_o,
    output logic [NUM_W-1:0]             ren_num_o,
    output logic [CORE_WIDTH-1:0][1:0][4:0]        src_int_arch_o,
    output logic [CORE_WIDTH-1:0][2:0][4:0]        src_fp_arch_o,
    // 每个源的寄存器域（ren uop 消费：src_ready 取 fp/int 记分板）
    output logic [CORE_WIDTH-1:0][2:0][8:0]        old_preg_o,
    output logic [CORE_WIDTH-1:0][2:0][8:0]        dst_preg_o,
    output logic [CORE_WIDTH-1:0][2:0][8:0]        src_preg_o,
    output logic [CORE_WIDTH-1:0][2:0]             src_is_fp_o,
    output logic [CORE_WIDTH-1:0][2:0]             dst_is_fp_o,
    output logic [CORE_WIDTH-1:0]                  dst_int_en_o,
    output logic [CORE_WIDTH-1:0][4:0]             dst_int_arch_o,
    output logic [CORE_WIDTH-1:0][8:0]             dst_int_preg_o,
    output logic [CORE_WIDTH-1:0]                  dst_fp_en_o,
    output logic [CORE_WIDTH-1:0][4:0]             dst_fp_arch_o,
    output logic [CORE_WIDTH-1:0][8:0]             dst_fp_preg_o,
    output logic [CORE_WIDTH-1:0]                  alloc_en_int_o,
    output logic [CORE_WIDTH-1:0]                  alloc_en_fp_o,
    // I-110：第二整数目的（`th.ldd` 的 rd2）——与 `alloc_en_int_o` 同拍有效。
    // `alloc_en_int2_o` 让 freelist 本拍多弹/多记一项；`dst_int2_arch/preg` 进 spec RAT
    // 的第 7..12 号写口（RAT 阵列有 32 个写口，0..5 是本 lane 主目的）。
    output logic [CORE_WIDTH-1:0]                  alloc_en_int2_o,
    output logic [CORE_WIDTH-1:0][4:0]             dst_int2_arch_o,
    output logic [CORE_WIDTH-1:0][8:0]             dst_int2_preg_o,
    output logic                        ck_alloc_en_o,
    output logic [BR_ID_W-1:0]          ck_alloc_id_o,
    output logic [CORE_WIDTH-1:0]                  ck_alloc_lane_mask_o,
    // 快照同拍 freelist 的分配弹出数（lane ≤ 分支 lane）：checkpoint 的 head 回滚点
    output logic [NUM_W-1:0]            ck_alloc_int_num_o,
    output logic [NUM_W-1:0]            ck_alloc_fp_num_o,
    output logic [CORE_WIDTH-1:0][BR_ID_W-1:0]    br_id_o,
    // ---- Fix A：src_ready/src_ld 的消费者侧就绪修正 -----------------------
    //   `sp`（src_preg_o）与旁路生产者的 dst_preg 同拍产生；`src_ready` 的组合宽表读
    //   （`int_rdy_eff[sp]` 等）原来串在旁路链之后。这里输出「本 lane 每个源被更老
    //   lane 旁路命中的位」，rename_top 的消费者块用它对 sp 做本拍修正（fresh bypass
    //   ⇒ not-ready；int2 命中 ⇒ 整数域），把宽表读从旁路链上摘下来。
    output logic [CORE_WIDTH-1:0][2:0]             src_bp_int_o,
    output logic [CORE_WIDTH-1:0][2:0]             src_bp_fp_o,
    output logic [CORE_WIDTH-1:0][2:0]             src_bp_int2_o,
    output logic [CORE_WIDTH-1:0][2:0]             src_bp_int_valid_o,
    // 旁路生产者的**类型**：本 lane 该源被更老 lane 旁路命中时，命中那个生产者的
    // `is_load`（未命中时值无意义，由 `src_bp_int_valid_o` 选通）。消费者侧的
    // `src_ld` 原来把"选中 preg"再逐个和更老 lane 的 `dst_preg` 做 9 bit 等价比较
    // 来找"谁是生产者"，那条锥串在旁路链之后（实测 15 级 / 162 ps）。
    // 这里用与 `src_preg_sel`/`src_bp_int` **同一批架构号比较**直接给出结果，
    // 消费者的 `src_ld` 因此只剩一次位选。
    output logic [CORE_WIDTH-1:0][2:0]             src_bp_ld_o,
    output logic [2:0]                  stall_cause_o
);


  // ---- 每 lane 的架构号 / 目的域 -----------------------------------------
  logic [CORE_WIDTH-1:0][2:0][4:0] src_arch;
  logic [CORE_WIDTH-1:0][2:0]      src_fp;
  logic [CORE_WIDTH-1:0]           lane_fp;
  logic [CORE_WIDTH-1:0]           lane_fma;
  logic [CORE_WIDTH-1:0]           lane_int_dst, lane_fp_dst;
  // I-110：本 lane 是否还有**第二个整数目的**（`th.ldd` 的 rd2）。
  // decode 只对成对访存填 `dst_arch[1]`；其余指令该槽恒 0 ⇒ 本条通路上恒 0。
  // 只有「本 lane 的整数主目的真的分配」时才认第二目的（非法/被门控的指令
  // 若 has_rd2=1，主目的也可能不分配 —— 两者必须同生同灭，否则 freelist 账不平）。
  logic [CORE_WIDTH-1:0]           lane_int2_dst;
  // 本 lane 是否**把整数第三源接进执行单元**（I-129/I-132/I-135）：
  // MAC/CMOV 的 `rd` 旧值、索引 store 的被存值 —— 共同点是「第三个整数读值」。
  // 与 FMA 的 rs3 互斥（后者是 fp 域、走第 3 个 fp RAT 读口）。
  logic [CORE_WIDTH-1:0]           lane_src3;

  always_comb begin
    for (int l = 0; l < CORE_WIDTH; l++) begin
      src_arch[l][0] = dec_uop_i[l].src_preg[0][4:0];
      src_arch[l][1] = dec_uop_i[l].src_preg[1][4:0];
      // 第 3 源 = FMA 的 rs3（decode 对非 FMA 填 0）；只有 fp 域有第 3 源
      src_arch[l][2] = dec_uop_i[l].src_preg[2][4:0];
      src_int_arch_o[l]    = src_arch[l][1:0];
      src_fp_arch_o[l]     = src_arch[l];
      lane_fma[l]     = (dec_uop_i[l].fu == FU_FMA);
      lane_src3[l]    = dec_uop_i[l].uses_src2 && !lane_fma[l];
      lane_fp[l]      = dst_is_fp(dec_uop_i[l].fu, dec_uop_i[l].fp_op,
                                 dec_uop_i[l].is_fp);
      for (int j = 0; j < 3; j++)
        src_fp[l][j]  = src_is_fp(dec_uop_i[l].fu, dec_uop_i[l].fp_op, j,
                                  dec_uop_i[l].is_fp, dec_uop_i[l].is_store);
      src_is_fp_o[l]  = src_fp[l];
      // I-67：f0 是合法目的（fp 没有零寄存器），只有 store 真的没有目的。
      // AMO / SC 是"**带 rd 的 store**"：read-modify-write 的旧值（AMO）与成败
      // （SC）必须写回 rd。decode 对它们同时置 `is_store` 与 `dst_arch=rd`，
      // 若照 `is_store` 直接判"无目的"，rd 就永远拿不到分配到的物理寄存器
      // （AMO 的返回值丢失 ⇒ 后续消费者读到旧值；实测 m2_amo 在第一条
      // `amoswap.d t3,t0,(t2)` 之后的 `beq t3,t4` 即失配）。
      lane_int_dst[l] = !(dec_uop_i[l].is_store && (dec_uop_i[l].amo_op == AMO_NONE)) &&
                        !lane_fp[l] && (dec_uop_i[l].dst_arch[0] != 5'd0);
      lane_fp_dst[l]  = !(dec_uop_i[l].is_store && (dec_uop_i[l].amo_op == AMO_NONE)) &&
                        lane_fp[l];
      // 第二目的只在整数域；`dst_arch[1] != 0` 是 decode 给的"有第二目的"标记
      // （`rd2 == x0` 的 `th.ldd` 不置位 ⇒ 单目的，见 isa.md §2.9）。
      // **不依赖主目的是否存在**：`th.ldd x0, x6, (a0), 0, 4` 是合法形态（丢弃
      // 低半、只写 rd2），主目的 x0 不分配 preg，但第二目的必须照常分配/写回。
      lane_int2_dst[l] = !lane_fp[l] && (dec_uop_i[l].dst_arch[1] != 5'd0);
    end
  end

  // ---- freelist 余量裁剪：第 l lane 的组内分配序号 ------------------------
  // I-110：一个 lane 可能占**两个** int 目的（`th.ldd` 的 rd1/rd2）。freelist 的
  // 分配候选口数 = CORE_WIDTH（head..head+CORE_WIDTH-1，见 `openpif_freelist`），
  // 因此本组的 int 目的总数上限是 CORE_WIDTH：`int_alloc_idx` 给出主目的的序号、
  // `int2_alloc_idx` 给出第二目的的序号（两者都可能到 2*CORE_WIDTH-1）。超出
  // CORE_WIDTH 的组按前缀截断（下面的 `m` 裁剪）。
  // 序号是**组内总分配顺序**（不是 lane 号），因为 freelist 是 FIFO：同组的分配
  // 结果就是 head..head+n-1 这 n 项的一个排列，只要序号唯一且连续就等价。
  localparam int FL_ALLOC_PORTS = CORE_WIDTH;   // = freelist 的表头读口数
  localparam int FL_IDX_W       = (FL_ALLOC_PORTS <= 1) ? 1 : $clog2(FL_ALLOC_PORTS);
  logic [CORE_WIDTH-1:0][3:0] int_alloc_idx, int2_alloc_idx, fp_alloc_idx;
  logic [CORE_WIDTH-1:0][3:0] int_incl_idx, fp_incl_idx;
  always_comb begin
    // 旧写法是 6 级串行 `ni = ni + ...`（每级 4 bit 加）——它正好压在这条顺序环上：
    //   count_o → (本剪裁的 idx 比较) → ren_num → alloc_en → n_alloc → n_pops → count_q。
    // 换成 Kogge-Stone 前缀（3 级），语义逐位不变（组内总分配序号）。
    automatic logic [CORE_WIDTH-1:0][3:0] si, sf;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      si[l] = 4'(lane_int_dst[l]) + 4'(lane_int2_dst[l]);
      sf[l] = 4'(lane_fp_dst[l]);
    end
    for (int st = 1; st < CORE_WIDTH; st <<= 1) begin
      automatic logic [CORE_WIDTH-1:0][3:0] pi, pf;
      for (int l = 0; l < CORE_WIDTH; l++) begin
        pi[l] = si[l];
        pf[l] = sf[l];
      end
      for (int l = 0; l < CORE_WIDTH; l++) if (l >= st) begin
        si[l] = pi[l] + pi[l-st];
        sf[l] = pf[l] + pf[l-st];
      end
    end
    // 排他前缀：lane l 的序号 = 更老 lane 的目的数之和；同时保留含本 lane 的
    // 前缀值给 checkpoint 计数直接取（省掉下游再逐 lane 累加）。
    for (int l = 0; l < CORE_WIDTH; l++) begin
      int_alloc_idx[l]  = (l == 0) ? 4'd0 : si[l-1];
      fp_alloc_idx[l]   = (l == 0) ? 4'd0 : sf[l-1];
      int2_alloc_idx[l] = int_alloc_idx[l] + 4'(lane_int_dst[l]);  // 紧跟本 lane 主目的下一项
      int_incl_idx[l]   = si[l];
      fp_incl_idx[l]    = sf[l];
    end
  end

  always_comb begin
    automatic logic [CORE_WIDTH-1:0] fail, fail_cum, lanes_ok, br_mask;
    automatic logic                  grp_off;
    // 每 lane 的「必须截断」条件（lane 局部量并行算）。`plan_mask_i[l]` 就是旧的
    // `l < plan_num_i`（dispatch 直接给前缀掩码，省掉消费端的 3 位比较）。
    for (int l = 0; l < CORE_WIDTH; l++) begin
      fail[l] = plan_mask_i[l] &&
                ((lane_int_dst[l]  && ((9'(int_alloc_idx[l])  >= fl_int_count_i) ||
                                       (int_alloc_idx[l]  >= 4'(FL_ALLOC_PORTS)))) ||
                 // I-110：第二目的也要 freelist 余量 + 6 个表头读口的硬上限。
                 (lane_int2_dst[l] && ((9'(int2_alloc_idx[l]) >= fl_int_count_i) ||
                                       (int2_alloc_idx[l] >= 4'(FL_ALLOC_PORTS)))) ||
                 (lane_fp_dst[l]   &&  (9'(fp_alloc_idx[l])   >= fl_fp_count_i)));
    end
    fail_cum   = fail;
    for (int st = 1; st < CORE_WIDTH; st <<= 1) begin
      automatic logic [CORE_WIDTH-1:0] pv;
      pv = fail_cum;
      for (int l = 0; l < CORE_WIDTH; l++) if (l >= st) fail_cum[l] = pv[l] | pv[l-st];
    end
    for (int l = 0; l < CORE_WIDTH; l++) begin
      br_mask[l] = dec_uop_i[l].is_branch;
      lanes_ok[l] = plan_mask_i[l] && !fail[l] && ((l == 0) ? 1'b1 : !fail_cum[l-1]);
    end
    // 组级停发（原先是把 m 置 0，再由 `l < m` 归零 —— 同一语义，位级等价）
    grp_off = init_busy_i || rebuild_busy_i ||
              ((|(lanes_ok & br_mask)) && (&ck_valid_i));
    for (int l = 0; l < CORE_WIDTH; l++) ren_valid_o[l] = lanes_ok[l] && !grp_off;
    // 本拍接收条数 = 前缀长度（ren_valid 恒为前缀）；树形 popcount 去掉串行链
    begin : ren_num_tree
      automatic logic [CORE_WIDTH-1:0][3:0] ps;
      for (int l = 0; l < CORE_WIDTH; l++) ps[l] = 4'(ren_valid_o[l]);
      for (int st = 1; st < CORE_WIDTH; st <<= 1) begin
        automatic logic [CORE_WIDTH-1:0][3:0] pv;
        pv = ps;
        for (int l = 0; l < CORE_WIDTH; l++)
          if (l >= st) ps[l] = pv[l] + pv[l-st];
      end
      ren_num_o = ps[CORE_WIDTH-1][NUM_W-1:0];
    end
  end

  // ---- 分支 lane 与 checkpoint 分配 --------------------------------------
  logic [CORE_WIDTH-1:0] br_lane_onehot;
  always_comb begin
    automatic logic [CORE_WIDTH-1:0] br_cand, br_pref;
    for (int l = 0; l < CORE_WIDTH; l++)
      br_cand[l] = ren_valid_o[l] && dec_uop_i[l].is_branch;
    br_pref = br_cand;
    for (int st = 1; st < CORE_WIDTH; st <<= 1) begin
      automatic logic [CORE_WIDTH-1:0] pv;
      pv = br_pref;
      for (int l = 0; l < CORE_WIDTH; l++)
        if (l >= st) br_pref[l] = pv[l] | pv[l-st];
    end
    for (int l = 0; l < CORE_WIDTH; l++)
      br_lane_onehot[l] = br_cand[l] && ((l == 0) ? 1'b1 : !br_pref[l-1]);
    ck_alloc_en_o        = |br_cand;
    ck_alloc_id_o        = ck_free_id_i;
    ck_alloc_lane_mask_o = '0;
    for (int i = 0; i < CORE_WIDTH; i++) begin
      automatic logic m = 1'b0;
      for (int k = i; k < CORE_WIDTH; k++) m = m | br_lane_onehot[k];
      ck_alloc_lane_mask_o[i] = m;
    end
    ck_alloc_int_num_o = '0;
    ck_alloc_fp_num_o  = '0;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      if (br_lane_onehot[l]) begin
        ck_alloc_int_num_o = int_incl_idx[l][NUM_W-1:0];
        ck_alloc_fp_num_o  = fp_incl_idx[l][NUM_W-1:0];
      end
      br_id_o[l] = br_lane_onehot[l] ? ck_free_id_i : '0;
    end
  end

  // ---- 源与目的物理号（含组内旁路）--------------------------------------
  // 本块是**有序旁路链**：lane l 只读 k<l 已算出的 preg。Verilator 的 ALWCOMBORDER 是
  // 静态顺序检查，误报为潜在 latch；实际每次迭代只读更老的 lane，无组合环。
  /* verilator lint_off ALWCOMBORDER */
  always_comb begin
    for (int l = 0; l < CORE_WIDTH; l++) begin
      automatic logic [8:0] d_int, d_fp, d_int2;
      automatic logic [8:0] o_int, o_int2, o_fp;

      // 目的分配：每 lane 独立取 freelist 候选（不做组内 WAW 复用，理由见文件头
      // 「为什么不做组内 WAW 复用」）。
      // I-110：`int_alloc_idx` / `int2_alloc_idx` 是组内**总**分配序号（0..5），
      // 直接索引 freelist 的 6 个表头候选；序号 ≥6 的 lane 已被上面的 `m` 裁掉，
      // 这里把索引钳到 5 只为避免越界读（其 `ren_valid=0`，值不被消费）。
      d_int  = lane_fp_dst[l] ? 9'd0 :
               fl_int_alloc_i[(int_alloc_idx[l] >= 4'(FL_ALLOC_PORTS)) ? FL_IDX_W'(FL_ALLOC_PORTS-1)
                                                                      : int_alloc_idx[l][FL_IDX_W-1:0]];
      d_int2 = fl_int_alloc_i[(int2_alloc_idx[l] >= 4'(FL_ALLOC_PORTS)) ? FL_IDX_W'(FL_ALLOC_PORTS-1)
                                                                       : int2_alloc_idx[l][FL_IDX_W-1:0]];
      d_fp   = lane_fp_dst[l]  ? fl_fp_alloc_i[fp_alloc_idx[l]] : 9'd0;
      o_int  = lane_int_dst[l] ? rat_int_all_i[dec_uop_i[l].dst_arch[0]] : 9'd0;
      o_int2 = lane_int2_dst[l] ? rat_int_all_i[dec_uop_i[l].dst_arch[1]] : 9'd0;
      o_fp   = lane_fp_dst[l]  ? rat_fp_all_i[dec_uop_i[l].dst_arch[0]]  : 9'd0;
      // 组内 WAW：更老 lane 写过同一架构寄存器时，本 lane 的 old_preg 必须是那条
      // lane 的新 preg（否则两条 lane 都会在退休时释放同一个旧 preg → freelist
      // 双重压入同一个号，之后同一拍两个 lane 分到同一 preg，源/目的自依赖 →
      // 该 preg 永远等不到写回）。源侧旁路在 src_preg_sel 里另做。
      // I-110：更老 lane 的**第二目的**也是同架构的写者，同样要串起来。
      for (int k = 0; k < l; k++) begin
        if (lane_int_dst[l] && lane_int_dst[k] &&
            (dec_uop_i[k].dst_arch[0] == dec_uop_i[l].dst_arch[0]))
          o_int = dst_int_preg_o[k];
        if (lane_int_dst[l] && lane_int2_dst[k] &&
            (dec_uop_i[k].dst_arch[1] == dec_uop_i[l].dst_arch[0]))
          o_int = dst_int2_preg_o[k];
        if (lane_int2_dst[l] && lane_int_dst[k] &&
            (dec_uop_i[k].dst_arch[0] == dec_uop_i[l].dst_arch[1]))
          o_int2 = dst_int_preg_o[k];
        if (lane_int2_dst[l] && lane_int2_dst[k] &&
            (dec_uop_i[k].dst_arch[1] == dec_uop_i[l].dst_arch[1]))
          o_int2 = dst_int2_preg_o[k];
        if (lane_fp_dst[l] && lane_fp_dst[k] &&
            (dec_uop_i[k].dst_arch[0] == dec_uop_i[l].dst_arch[0]))
          o_fp = dst_fp_preg_o[k];
      end
      // 同 lane 内 rd1 == rd2（规范禁止的 UNPREDICTABLE 编码，本仓不判非法）：
      // 第二目的比第一目的"更年轻"，故它的 old_preg 就是本 lane 主目的的新 preg
      // ⇒ 退休时释放 [旧映射, preg1]，架构映射停在 preg2（高半的值），freelist 不 leak。
      if (lane_int2_dst[l] && (dec_uop_i[l].dst_arch[1] == dec_uop_i[l].dst_arch[0]))
        o_int2 = d_int;

      if (lane_int_dst[l]) begin
        dst_int_preg_o[l] = d_int;
        dst_int_arch_o[l] = dec_uop_i[l].dst_arch[0];
        old_preg_o[l][0]  = o_int;
      end else begin
        dst_int_preg_o[l] = 9'd0;
        dst_int_arch_o[l] = 5'd0;
        old_preg_o[l][0]  = 9'd0;
      end
      if (lane_fp_dst[l]) begin
        dst_fp_preg_o[l] = d_fp;
        dst_fp_arch_o[l] = dec_uop_i[l].dst_arch[0];
        old_preg_o[l][0] = o_fp;
      end else begin
        dst_fp_preg_o[l] = 9'd0;
        dst_fp_arch_o[l] = 5'd0;
      end

      old_preg_o[l][1] = lane_int2_dst[l] ? o_int2 : 9'd0;
      old_preg_o[l][2] = 9'd0;
      dst_preg_o[l][0] = lane_int_dst[l] ? dst_int_preg_o[l] : dst_fp_preg_o[l];
      // I-110：第二整数目的物理号走 `dst_preg[1]`（uop_t 的三槽之一，此前恒 0）。
      // dispatch 把它写进 ROB 项的 `dst_preg2`，IQ 的 MEM 分区 side-band 再把它带到
      // LSU（`iq_entry_t.dst_preg` 只有 9 b，放不下两个目的）。
      // **非 `ldd` 的 uop 在这里必须是 0**：LSU 以 `dst_preg[1] != 0` 判"有成对 load
      // 的第二笔"，残留非零会把普通 load 当双目的（ROB 会等一个永远不来的完成）。
      dst_preg_o[l][1] = lane_int2_dst[l] ? d_int2 : 9'd0;
      dst_preg_o[l][2] = 9'd0;
      dst_is_fp_o[l][0] = lane_fp_dst[l];
      dst_is_fp_o[l][1] = 1'b0;
      dst_is_fp_o[l][2] = 1'b0;

      dst_int_en_o[l] = ren_valid_o[l] && lane_int_dst[l];
      dst_fp_en_o[l]  = ren_valid_o[l] && lane_fp_dst[l];
      alloc_en_int_o[l] = dst_int_en_o[l];
      alloc_en_fp_o[l]  = dst_fp_en_o[l];
      // 第二目的：preg 与 RAT 写使能同源（`ren_valid` 门控），并交给 freelist 记账。
      alloc_en_int2_o[l]  = ren_valid_o[l] && lane_int2_dst[l];
      dst_int2_arch_o[l]  = lane_int2_dst[l] ? dec_uop_i[l].dst_arch[1] : 5'd0;
      dst_int2_preg_o[l]  = lane_int2_dst[l] ? d_int2 : 9'd0;
    end
  end

  /* verilator lint_on ALWCOMBORDER */

  // ---- 源物理号选择（组内旁路）------------------------------------------
  // j=2 有三种情形：
  //   * FMA 的 rs3：fp 域，走 RAT 的**第 3 个 fp 读口**（`src_fp_preg_i[l][2]`）；
  //   * 整数第三源（MAC/CMOV 的 rd 旧值、索引 store 的被存值）：int RAT 只有
  //     2R/lane（`src_int_preg_i` 是 [1:0]），没有第 3 个读口 ⇒ 直接查 RAT 的
  //     **全表 tap**（`rat_int_all_i`，32×9 组合读，本来就是 old_preg 与
  //     checkpoint 快照的来源）。32:1 mux × 6 lane 的面积远小于给 int RAT
  //     加第 13 个读口（那要动生成阵列的 RD_N）。
  //     这条通路**不要求本 uop 有目的**（索引 store 的 rd 只是源），因此不能
  //     复用 `old_preg`（它只在 lane_int_dst 时有效）。
  //   * 其余：固定 0 / ready=1，由 rename_top 负责（IQ 不等一个不存在的源）。
  logic [CORE_WIDTH-1:0][2:0][8:0] src_preg_sel;
  always_comb begin
    for (int l = 0; l < CORE_WIDTH; l++) begin
      // S2：数据类向量（fu=FU_VEC、非 vset）的源域：
      //   slot1 = vs2、slot2 = vs1 是 **VR 原始号**（架构号即物理号，不换名、
      //   不参与组内旁路——旁路只对 GPR/FP 域有意义，VR 号撞上 GPR 号纯属巧合，
      //   替换会读到错误的物理寄存器）；slot0 仅 .vx 是 GPR（正常换名+旁路，
      //   decode 对非 .vx 已清 rs1 ⇒ 落 preg 0 / ready）。
      automatic logic lvec = (dec_uop_i[l].fu == FU_VEC) && !dec_uop_i[l].is_vset;
      for (int j = 0; j < 3; j++) begin
        automatic logic int3 = (j == 2) && lane_src3[l];
        automatic logic use3 = (j < 2) || lane_fma[l] || lane_src3[l];
        automatic logic [8:0] p = 9'd0;
        // lvec 的 slot1/2 是 VR 原始号（架构号即物理号）。
        // **例外**：strided 向量访存的 slot2 是步长 GPR（lane_src3），必须走
        // 正常整数换名（RAT 全表 + 组内旁路），否则会把 GPR 号当 VR 号读到
        // 错误的操作数（静默错值）。
        if (lvec && (j != 0) && !int3) begin
          p = {4'd0, src_arch[l][j]};
        end else if (use3) begin
          if (int3)
            p = (src_arch[l][2] == 5'd0) ? 9'd0 : rat_int_all_i[src_arch[l][2]];
          else
            p = src_fp[l][j] ? src_fp_preg_i[l][j] : src_int_preg_i[l][j];
          for (int k = 0; k < CORE_WIDTH; k++) begin
            // I-67：fp 域没有零寄存器 ⇒ f0（arch 0）同样参与组内旁路。
            if ((k < l) && ((src_arch[l][j] != 5'd0) || src_fp[l][j]) &&
                (dec_uop_i[k].dst_arch[0] == src_arch[l][j]) &&
                ((lane_int_dst[k] && !src_fp[l][j]) ||
                 (lane_fp_dst[k] &&  src_fp[l][j]))) begin
              p = dst_preg_o[k][0];
            end
            // I-110：更老 lane 的**第二**目的（`th.ldd` 的 rd2）也是整数域的写者，
            // 且它比同 lane 的主目的更年轻 ⇒ 放在主目的之后覆盖（同 lane 内后写胜）。
            if ((k < l) && !src_fp[l][j] && (src_arch[l][j] != 5'd0) &&
                lane_int2_dst[k] &&
                (dec_uop_i[k].dst_arch[1] == src_arch[l][j])) begin
              p = dst_preg_o[k][1];
            end
          end
        end
        src_preg_sel[l][j] = p;
      end
    end
  end

  // ---- Fix A：旁路命中位（src_ready/src_ld 消费者侧修正的索引）------------
  //   `sp`（src_preg_o）由上面的旁路链在同拍算出；`src_ready`/`src_ld` 原来对 sp 做
  //   组合宽表读（`int_rdy_eff[sp]` 等），把宽表 mux 串在旁路链之后。这里输出
  //   「本 lane 每个源被更老 lane 旁路命中的位」，rename_top 的消费者块据此对 sp 做
  //   本拍修正（fresh bypass ⇒ not-ready；int2 命中 ⇒ 整数域），把宽表读从旁路链上摘下。
  //   匹配式与 src_preg_sel 的旁路逐条同源（同域/同架构/后写胜）。
  logic [CORE_WIDTH-1:0][2:0] bp_int, bp_fp, bp_int2, bp_int_valid, bp_ld;
  always_comb begin
    for (int l = 0; l < CORE_WIDTH; l++) begin
      for (int j = 0; j < 3; j++) begin
        automatic logic int3 = (j == 2) && lane_src3[l];
        automatic logic use3 = (j < 2) || lane_fma[l] || lane_src3[l];
        automatic logic bi = 1'b0, bf = 1'b0, b2 = 1'b0, bld = 1'b0;
        if (use3) begin
          for (int k = 0; k < CORE_WIDTH; k++) begin
            if ((k < l) && ((src_arch[l][j] != 5'd0) || src_fp[l][j]) &&
                (dec_uop_i[k].dst_arch[0] == src_arch[l][j]) &&
                ((lane_int_dst[k] && !src_fp[l][j]) ||
                 (lane_fp_dst[k] &&  src_fp[l][j])) && !int3) begin
              if (src_fp[l][j]) bf = 1'b1;
              else begin
                bi  = 1'b1;
                // 后写胜：与 `src_preg_sel` 的旁路链同一优先级（k 升序覆盖），
                // 故这里直接带出"最终命中的那个更老生产者"的类型。
                bld = dec_uop_i[k].is_load;
              end
            end
            // 就绪/负载位的**旧口径**只认主目的（`sp == dst_preg[k][0]`）：第二目的
            // 独占一次旁路时，旧式 9 bit 等价比较不命中 ⇒ `bpld` 保持"最后一个主
            // 目的命中者"的值（或 0）。这里逐位保留该口径，避免改变调度行为。
            if ((k < l) && !src_fp[l][j] && (src_arch[l][j] != 5'd0) &&
                lane_int2_dst[k] && (dec_uop_i[k].dst_arch[1] == src_arch[l][j]) && !int3)
              b2 = 1'b1;
          end
        end
        bp_int[l][j]      = bi;
        bp_fp[l][j]       = bf;
        bp_int2[l][j]     = b2;
        bp_ld[l][j]       = bld;
        bp_int_valid[l][j] = (bi || b2) && !src_fp[l][j];
      end
    end
    src_bp_int_o       = bp_int;
    src_bp_fp_o        = bp_fp;
    src_bp_int2_o      = bp_int2;
    src_bp_int_valid_o = bp_int_valid;
    src_bp_ld_o        = bp_ld;
  end

  // ---- stall 原因 --------------------------------------------------------
  always_comb begin
    automatic logic ck_stall = 1'b0;
    stall_cause_o = SEV_NONE;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      if (dec_valid_i[l] && dec_uop_i[l].is_branch && (&ck_valid_i)) ck_stall = 1'b1;
    end
    if (init_busy_i || rebuild_busy_i) stall_cause_o = SEV_FSM;
    // 只有「本组被裁掉」才算 stall；空输入时 ren_num=plan_num=0 不应报 stall，
    // 否则 dec_ready 在空闲拍为 0（会掐死整条前端）。
    else if (ren_num_o != plan_num_i) stall_cause_o = ck_stall ? SEV_CKPT : SEV_FREELIST;
  end

  always_comb src_preg_o = src_preg_sel;

endmodule
