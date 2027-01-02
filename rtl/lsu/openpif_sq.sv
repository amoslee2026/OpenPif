// openpif_sq.sv — 96 项 store queue（memory.md §3、§7 forwarding CAM 源）
//
// 职责
//   1) 按 dispatch 顺序分配 store 项，保存 `pa/data/size/seq`；
//   2) 只把 **已退休**（ROB `lsu_commit_i`）的最老项送到 drain 口，每拍最多 1 条
//      （`D-05`：1 store/cycle 写 L1D）；
//   3) 向 `openpif_st_fwd` 提供逐项 CAM 视图（valid/pa/data/size/seq/nc/sc）。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步置位/同步释放 `rst_n_i`；valid/committed/wb_ack 是控制位，
//   一律 flop（guideline §6）。
//
// 阵列实现（rtl/mem 生成 wrapper）
//   entry 存储 = `openpif_sram_sq`（96 × `$bits(lsu_sq_entry_t)`，2 写口 / 1 读口 + `all_o` 全量可见）。
//   wrapper 只有 **2 个写口**，本模块每拍最多 2 次分配，另有 `wb_ack/lo_done` 等
//   活跃位更新，因此与 LQ 同口径：
//     - SRAM 写口：仅分配（≤2 次/拍，不超 2 写口）；
//     - flop 影子：valid/committed/wb_ack/fault/lo_done（每拍任意更新）；
//     - `all_o` 提供 96 项 payload（pa/data/size/seq/nc/mmio/is_sc/rob_tag）供
//       drain 选择、CAM 与老化比较；
//     - `all_o` 是写前值：CAM/drain 用 flop 影子的 valid 门控，同拍分配项从下一拍
//       起才可见（本模块的 drain 需要 committed，同拍不可能命中）。
//
// 关键不变量
//   I-0 分配索引由 dispatch/rename 给出（`alloc_idx_i`）；本模块按索引落位，
//       `alloc_ready_o` 只报告该索引当拍真实空闲。退休的 `cmt_idx_i` 必须与之同源，
//       才能释放同一项（I-08）。
//   I-0b `free_count_o`/`free_vec_o` 是次态空闲视图（含本拍分配/drain 释放/flush），
//       供 rename 做剩余量反压；本拍分配的项不显示为 free。
//   I-1 drain 严格按程序序：选 `valid && committed && !wb_ack` 中 `seq` 最老的项。
//       `seq` 由 LSU 顶层按 ROB 头扩展生成（程序序，窗口 512），不是"到达 LSU 的
//       序号"——否则更老的 store 因操作数晚就绪而后到时，同地址两条 store 的写回
//       顺序会被判反（I-30）。因此不同地址 store→store 天然保序（memory.md §9）。
//   I-2 未退休 store 永不出现在 drain 口（A-02）。
//   I-3 `wb_ack` 只由 `dr_ack_i` 置位并释放该项；drain miss 时 top 不 ack，项保持。
//   I-4 flush 按 rob_tag 清年轻项（flush 优先于同拍其它更新）。
//   I-5 SRAM payload 只在分配时写一次；`data` 字段在分配后不可改（AMO 的新数据由
//       top 在 drain 口替换，不改本模块阵列）。
//
// @spec-ref spec/design/microarch/memory.md §3 §7 §9
// @spec-ref spec/design/microarch/interface.md §5
// @spec-ref rtl/mem/openpif_sram_sq.sv（端口/位图来源，勿手改）
// @agent-caution `cam_*` 是 96 项并行读的扇出，替换生成 wrapper 时必须保持
//   "一拍内全项可见"，否则 `st_fwd` 的字节级覆盖判定会漏项。

module openpif_sq
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_lsu_pkg::*;
(
    input  logic                  clk_i,
    input  logic                  rst_n_i,
    // 分配（I1）
    input  logic [1:0]            alloc_valid_i,
    output logic [1:0]            alloc_ready_o,
    input  logic [1:0][ROB_W-1:0] alloc_rob_tag_i,
    input  logic [1:0][SEQ_W-1:0] alloc_seq_i,
    input  logic [1:0][PA_W-1:0]  alloc_pa_i,
    input  logic [1:0][1:0]       alloc_size_i,
    input  logic [1:0][63:0]      alloc_data_i,
    // I-110 成对 store（`th.sdd/swd`）：第二笔被存值 + 标记。两者随项保存到 drain
    //   （store 不得在退休前可见，所以不能提前写 L1D；数据只能按项存）。
    input  logic [1:0][63:0]      alloc_data2_i,
    input  logic [1:0]            alloc_pair_i,
    input  logic [1:0]            alloc_nc_i,
    input  logic [1:0]            alloc_mmio_i,
    input  logic [1:0]            alloc_sc_i,
    input  logic [1:0]            alloc_fault_i,
    // dispatch 分配的 SQ 索引（rename 分配；LSU 按索引落位并校验真实空闲）
    input  logic [1:0][SQ_W-1:0]  alloc_idx_i,
    // ---- D-1：store **地址**早期写口（dispatch 期，1 口）--------------------
    //   动机：`STORE_ORDER` 保守门（`openpif_iq`）之所以必须存在，是因为 store 的
    //   PA 只在 **I1 发射**时才进 SQ，IQ 层又没有操作数值 ⇒ load 无法与更老 store
    //   按地址比较。D-1 让地址早一步（dispatch 期由前端 AGU 算出 VA）写进本模块的
    //   "地址视图"，I1 就能拿它和 load 的 PA 比较：不别名 ⇒ 放行，别名 ⇒ 在 I1 停。
    //   **比较只看页内偏移（VA[11:0] == PA[11:0]，翻译不变）**，所以本口收 VA、
    //   不需要提前翻译（没有额外的 DTLB 端口），代价是跨页别名会按"同偏移"误判为
    //   别名（保守方向，假别名率 ≈ 访问宽度/4 KiB ≈ 0.2%）。
    //   本口**只写地址**（不置 `valid`/不分配）：项是否已分配仍由 I1 的 `alloc_*`
    //   决定，所以本口不改变 `alloc_ready_o`/余量/`free_vec_o` 的任何语义。
    //   驱动侧（前端 AGU + PRF rs1 读口）见 `reports/experiment/mem_parallel_study_
    //   20261126.md` §10 的接口清单；本波（LSU 段）驱动接 0，通路先建好。
    input  logic                  ead_wr_valid_i,
    input  logic [SQ_W-1:0]       ead_wr_idx_i,
    input  logic [11:0]            ead_wr_off_i,    // 页内偏移（= VA[11:0]，翻译不变）
    input  logic [4:0]             ead_wr_nbytes_i, // 访问字节数（成对 store = 2×元素，最大 16）
    input  logic [SEQ_W-1:0]      ead_wr_seq_i,     // 程序序键（I1 侧筛"更老"用）
    // 当前程序序基准（top 的 `po_base`，观测口）：SIM 幽灵检测用 —— `eadv=1` 且
    //   阵列无项的槽，其 seq 落后基准 ≥ 半个 ROB 窗 ⇒ 影子生命周期泄漏（死 store 残留）。
    input  logic [SEQ_W-1:0]      po_base_i,
    // D-1 写确认（写后一拍）：IQ 的 `has_ead` 影子必须以**本确认**置位（不再是
    //   core_top 的"尝试"），与 `ead_valid_o` 的置位沿严格同拍对齐；`*_view_o` 是
    //   确认拍该槽的视图位（收敛断言用）。
    output logic                  ead_ack_valid_o,
    output logic [SQ_W-1:0]       ead_ack_idx_o,
    output logic                  ead_ack_view_o,
    // "地址已知"广播视图（早期写 ∪ 已发射项；已发射项以阵列内容为准）。
    //   `ead_off_o` 一律是**页内偏移**：已发射项取阵列 `pa[11:0]`（与 VA[11:0] 相同），
    //   早期项取 `ead_wr_off_i` ⇒ I1 用 `load.pa[11:0]` 直接比，无翻译需求。
    output logic [SQ_ENTRIES-1:0]            ead_valid_o,
    output logic [SQ_ENTRIES-1:0][11:0]      ead_off_o,
    output logic [SQ_ENTRIES-1:0][4:0]       ead_nbytes_o,
    output logic [SQ_ENTRIES-1:0][SEQ_W-1:0] ead_seq_o,
    // 跨 4 KiB 的项：**不进偏移比较**（低 12 位会绕到下个页 ⇒ 偏移比较会命中错字节），
    //   改为"比它年轻的读者一律保守挡"（`openpif_so_alias` 的 xpage 路径）。这是
    //   I-100b 的 cross4k store 在 SQ 里的显式标记，与 `dr_cross` 同源判据。
    output logic [SQ_ENTRIES-1:0]            ead_xpage_o,
    // 退休提交（ROB `lsu_commit_i`，4 路）
    input  logic [3:0]            cmt_valid_i,
    input  logic [3:0][SQ_W-1:0]  cmt_idx_i,
    // drain 口（top 组装 L1D/旁路写请求）
    output logic                  dr_valid_o,
    output logic [SQ_W-1:0]       dr_idx_o,
    output openpif_lsu_pkg::lsu_sq_entry_t dr_entry_o,
    input  logic                  dr_lo_done_i,   // 跨窗 store 的低半已写（不释放）
    input  logic                  dr_ack_i,
    // head-NC 排除位：按 SQ 索引标记 AMO 项（AMO/SC 的写由 nc 原子序列/M1 完成，
    //   不得被「ROB 头 NC store 提前 drain」选中）
    input  logic [SQ_ENTRIES-1:0] hd_excl_i,
    // forwarding CAM 视图
    output logic [SQ_ENTRIES-1:0]            cam_valid_o,
    output logic [SQ_ENTRIES-1:0][PA_W-1:0]  cam_pa_o,
    output logic [SQ_ENTRIES-1:0][63:0]      cam_data_o,
    output logic [SQ_ENTRIES-1:0][4:0]       cam_nbytes_o,  // 访问字节数（成对 store = 2×元素，最大 16）
    output logic [SQ_ENTRIES-1:0][SEQ_W-1:0] cam_seq_o,
    output logic [SQ_ENTRIES-1:0]            cam_nc_o,
    output logic [SQ_ENTRIES-1:0]            cam_sc_o,
    output logic [SQ_ENTRIES-1:0]            cam_pair_o,   // I-110：成对 store（不转发）
    // flush
    input  logic                  flush_valid_i,
    input  logic [ROB_W-1:0]      flush_tag_i,
    // 状态
    output logic                  full_o,
    output logic                  empty_o,
    // 是否仍有「已退休且未写回」的 store（drain 没做完）。向量访存的顺序门用它：
    // LSU 的 `n`（无在飞 drain / 接口空闲）在两条 store 之间会有 1 拍空档，单靠
    // 它会让向量组在更老 store 还没落地时就被受理（m5_rvv_lmul T1 实测读到 0）。
    output logic                  cmt_pend_o,
    output logic [SQ_W:0]         count_o,
    // 队列余量（rename/dispatch 信用）：含本拍分配/释放/flush 的次态效果。
    // `free_vec_o[i]=1` 表示该项下一拍可分配；本拍分配的项不会显示为 free。
    output logic [SQ_W:0]             free_count_o,
    output logic [SQ_ENTRIES-1:0]     free_vec_o
);


  localparam int ENT = SQ_ENTRIES;

  // ---------------------------------------------------------------------
  // 阵列（rtl/mem 生成 wrapper；位图 = lsu_sq_entry_t 的打包顺序）。宽度用 $bits
  // 从结构体派生，避免与 `rtl/mem/openpif_sram_sq` 的行宽（现在 203 = I-172 的 SEQ_W=16）漂移。
  // ---------------------------------------------------------------------
  logic [6:0]            mem_rd_addr;
  logic [$bits(lsu_sq_entry_t)-1:0]          mem_rd_data;
  logic [ENT-1:0][$bits(lsu_sq_entry_t)-1:0] mem_all;
  logic [1:0]            mem_wr_en;
  logic [1:0][6:0]       mem_wr_addr;
  logic [1:0][$bits(lsu_sq_entry_t)-1:0]     mem_wr_data;
  logic [ENT-1:0]        alloc_oh[2];  // 分配 one-hot 预解码
  openpif_sram_sq u_mem (
      .clk_i     (clk_i),
      .rd_en_i   (1'b0),
      .rd_addr_i (mem_rd_addr),
      .rd_data_o (mem_rd_data),
      .bit_flip_i('0),
      .all_o     (mem_all),
      .wr_en_i   (mem_wr_en),
      .wr_addr_i (mem_wr_addr),
      .wr_data_i (mem_wr_data)
  );

  // ---------------------------------------------------------------------
  // 活跃位影子（flop）
  // ---------------------------------------------------------------------
  logic [ENT-1:0]      vld_q;
  logic [ENT-1:0]      cmt_q;
  logic [ENT-1:0]      ack_q;
  logic [ENT-1:0]      flt_q;
  logic [ENT-1:0]      lod_q;   // lo_done

  // ---- D-1：早期地址影子（只存"还没发射"的 store 地址）--------------------
  //   已发射项以阵列里的 `pa/size/seq` 为准（`all_e[i]`），本影子在项发射、
  //   释放、被 flush 时清掉 ⇒ 不会与阵列抢权威，也不会让旧占用者的地址残留。
  logic [ENT-1:0]              eadv_q;
  logic [ENT-1:0][11:0]        eadoff_q;
  logic [ENT-1:0][4:0]         eadnb_q;
  logic [ENT-1:0][SEQ_W-1:0]   eadseq_q;
  // rob_tag 影子（LQ 同口径，I-8 `seqq_q` 先例）：rob_tag 是分配时不变量，影子与阵列
  // 在**同一时钟沿、同一 `mem_wr_en` 条件**下写入 ⇒ 逐拍取值等价。逐项 tag 比较
  // （fl_c / flush 清）原先从 `all_o`（96×203 bit flop 扇出）按项切 `rob_tag`，
  // 8-bit 减法器输入悬在巨大扇出上 ⇒ 400 ps 下成为 SQ 主违例锥（startpoint 家族
  // = SRAM 行 flop → 8-bit 减法器 → 影子 D 口，如 `eadv_q`/`flt_q`）。
  logic [ENT-1:0][ROB_W-1:0]   robt_q;

  lsu_sq_entry_t new_entry [1:0];

  logic [SQ_W:0]   count_c;
  logic [ENT-1:0]  rel_c, fl_c, alc_c, vld_nxt;
  //   寄存器增量计数（消除 count_o / free_count_o 的 96 项串行 popcount 深路径）：
  //   `count_q` 是占用数寄存器（= popcount(vld_q)，复位 0），每拍按本拍事件增减：
  //     count_next = count_q + alloc_cnt - rel_n，其中 rel_n = popcount(rel_c|fl_c)
  //     用平衡树求和（16 项一组），alloc_cnt ≤ 2 为少数位加法。
  //   count_o = count_next（次态占用，浅路径）；free_count_o = ENT - count_o
  //     （次态空闲，恒等式 count_o + free_count_o = ENT，I-0b 信用语义不变）。
  //     SIM 断言用平衡树复算 popcount 参考值逐拍校验。
  logic [SQ_W:0]   count_q;
  logic [SQ_W:0]   count_nxt;
  logic [SQ_W:0]   alc_n;   // 本拍分配数（≤2）；与 count_q 同宽避免 WIDTHEXPAND
  logic [SQ_W-1:0] dr_sel_idx;
  logic            dr_sel_vld;

  // ---- 新分配项 -----------------------------------------------------------
  always_comb begin
    for (int l = 0; l < 2; l++) begin
      new_entry[l]           = '0;
      new_entry[l].valid     = 1'b1;
      new_entry[l].rob_tag   = alloc_rob_tag_i[l];
      new_entry[l].seq       = alloc_seq_i[l];
      new_entry[l].pa        = alloc_pa_i[l];
      new_entry[l].size      = alloc_size_i[l];
      new_entry[l].data      = alloc_data_i[l];
      new_entry[l].data2     = alloc_data2_i[l];
      new_entry[l].pair      = alloc_pair_i[l];
      new_entry[l].nc        = alloc_nc_i[l];
      new_entry[l].mmio      = alloc_mmio_i[l];
      new_entry[l].is_sc     = alloc_sc_i[l];
      new_entry[l].fault     = alloc_fault_i[l];
    end
  end

  // ---- `all_o` 的 payload 视图 -------------------------------------------
  lsu_sq_entry_t all_e [ENT];
  always_comb begin
    for (int i = 0; i < ENT; i++) begin
      lsu_sq_entry_t e;
      e       = mem_all[i];
      e.valid     = vld_q[i];
      e.committed = cmt_q[i];
      e.wb_ack    = ack_q[i];
      e.fault     = flt_q[i];
      e.lo_done   = lod_q[i];
      all_e[i] = e;
    end
  end

  // 平衡树 popcount（16 项一组求和 + 4 项一组求和；96 项 = 6 组×16 + 尾部 16，
  //   仅 SIM 参考路径与次态基值使用）。
  logic [SQ_W:0]   free_c;
  // 16 项一组的位向量求和：每个操作数是 1bit SEL，Verilator -Wall 会对 5bit 上下文里的
  //   1bit 加数报 WIDTHEXPAND。求和结果就是组内置位数（≤16），无信息丢失，统一豁免。
  /* verilator lint_off WIDTHEXPAND */
  function automatic logic [SQ_W:0] popc_sq96(input logic [ENT-1:0] v);
    // 每组 16 bit 全置位时 g=16，须 5bit（[3:0] 会把 16 截成 0）。
    logic [4:0] g0, g1, g2, g3, g4, g5;
    logic [6:0] h;
    begin
      g0 = v[ 0]+v[ 1]+v[ 2]+v[ 3]+v[ 4]+v[ 5]+v[ 6]+v[ 7]+v[ 8]+v[ 9]+v[10]+v[11]+v[12]+v[13]+v[14]+v[15];
      g1 = v[16]+v[17]+v[18]+v[19]+v[20]+v[21]+v[22]+v[23]+v[24]+v[25]+v[26]+v[27]+v[28]+v[29]+v[30]+v[31];
      g2 = v[32]+v[33]+v[34]+v[35]+v[36]+v[37]+v[38]+v[39]+v[40]+v[41]+v[42]+v[43]+v[44]+v[45]+v[46]+v[47];
      g3 = v[48]+v[49]+v[50]+v[51]+v[52]+v[53]+v[54]+v[55]+v[56]+v[57]+v[58]+v[59]+v[60]+v[61]+v[62]+v[63];
      g4 = v[64]+v[65]+v[66]+v[67]+v[68]+v[69]+v[70]+v[71]+v[72]+v[73]+v[74]+v[75]+v[76]+v[77]+v[78]+v[79];
      g5 = v[80]+v[81]+v[82]+v[83]+v[84]+v[85]+v[86]+v[87]+v[88]+v[89]+v[90]+v[91]+v[92]+v[93]+v[94]+v[95];
      // h 可达 96（6 组×16），须 7bit；返回类型 [SQ_W:0]=8bit 容纳。不可写
      // SQ_W'(...)（SQ_W=7 时 96 虽不截断，但 6 组求和若超 127 仍会回卷）。
      h  = g0+g1+g2+g3+g4+g5;
      popc_sq96 = h;
    end
  endfunction
  /* verilator lint_on WIDTHEXPAND */

  for (genvar g = 0; g < 2; g++) begin : g_oh_l
    for (genvar gi = 0; gi < ENT; gi++) begin : g_oh_b
      assign alloc_oh[g][gi] = (alloc_idx_i[g] == SQ_W'(gi)); end end
  assign alloc_ready_o[0] = ~(|(alloc_oh[0] & vld_q));
  assign alloc_ready_o[1] = ~(|(alloc_oh[1] & vld_q)) &&
                            ~(alloc_valid_i[0] && alloc_ready_o[0] &&
                              (alloc_idx_i[1] == alloc_idx_i[0]));

  // ---- 次态空闲视图（rename 信用；含本拍分配/释放/flush）------------------
  always_comb begin
    rel_c  = '0;
    fl_c   = '0;
    alc_c  = '0;
    for (int l = 0; l < 2; l++)
      if (mem_wr_en[l]) alc_c |= alloc_oh[l];
    if (dr_ack_i && dr_sel_vld) begin
      // 已退休项：写完成即可释放。ROB 头的 NC store 是**提前 drain**（尚未退休），
      //   只置 `wb_ack`（不再重发），等提交那一拍再释放（见下方 cmt 循环）。
      if (cmt_q[dr_sel_idx]) rel_c[dr_sel_idx] = 1'b1;
    end
    for (int c = 0; c < 4; c++) begin
      // 提前 drain 过的项在提交时释放
      if (cmt_valid_i[c] && ack_q[cmt_idx_i[c]]) rel_c[cmt_idx_i[c]] = 1'b1;
    end
    for (int i = 0; i < ENT; i++) begin
      // 只清**未退休**的年轻项。`committed` 项已经过退休点，必定比任何 E1
      // 重定向分支更老，必须保留到 drain 完成——否则 SQ 积压（L1D 慢）超过
      // 一个 ROB tag 回卷窗口后，`lsu_tag_younger` 的 1..127 环绕比较会把
      // 这些"远古且已提交"的 store 误判成年轻项丢弃（I-30：列表构建丢写）。
      fl_c[i]    = flush_valid_i && vld_q[i] && !cmt_q[i] &&
                   lsu_tag_younger(robt_q[i], flush_tag_i);
      vld_nxt[i] = (vld_q[i] & ~rel_c[i] & ~fl_c[i]) | alc_c[i];
    end
    alc_n    = SQ_W'(mem_wr_en[0]) + SQ_W'(mem_wr_en[1]);
    // rel_n = popc(rel_c|fl_c)：本拍释放/flush 项数，平衡树求和。rel_c（drain 释放/
    //   提前 drain 的 cmt 释放）与 fl_c（flush）均带 vld_q 门控且 | 去重；alloc 槽
    //   分配前必空闲 ⇒ 无双计。公式与 I-0b 次态语义见上方声明区。free_c 用 SQ_W+1 位。
    count_nxt = count_q + alc_n - popc_sq96(rel_c | fl_c);
    count_c   = count_nxt;
    free_c    = (SQ_W + 1)'(ENT) - count_c;
  end

  assign count_o      = count_c;
  assign free_count_o = free_c;
  assign free_vec_o   = ~vld_nxt;
  assign full_o       = (count_c == (SQ_W + 1)'(ENT));
  assign empty_o      = (count_c == '0);

`ifndef SYNTHESIS
  // I-185：**产生侧**必须保证"余量计数"与"空闲位图"同源 —— 两者都由本拍的
  //   `vld_nxt` 一次算出（`free_c` 数 `!vld_nxt`，`free_vec_o = ~vld_nxt`），
  //   所以 count 恒等于 |free_vec|。rename/dispatch 用的是这两者的组合，
  //   一旦哪天有人给其中一个加了旁路（例如把 drain 释放只算进 count），
  //   dispatch 就会"计数说还有空位、位图里却挑不出索引"。在时钟沿守这一条。
  //   另两条守寄存器增量计数本身：count_q 恒等于 popc(vld_q)（当前占用），
  //   count_o 恒等于 popc(vld_nxt)（次态占用，含本拍事件）。
  logic [SQ_W:0] cnt_ref;
  assign cnt_ref = popc_sq96(vld_nxt);
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (rst_n_i) begin
      if (count_q !== popc_sq96(vld_q))
        $error("sq: count_q=%0d != popcount(vld_q)=%0d (register drift; alc=%0d popc_rel|fl=%0d)",
               count_q, popc_sq96(vld_q), alc_n, popc_sq96(rel_c | fl_c));
      if (count_o !== cnt_ref)
        $error("sq: count_o=%0d != popcount(vld_nxt)=%0d [count_q=%0d alc=%0d popc_rel|fl=%0d] (incremental drift)",
               count_o, cnt_ref, count_q, alc_n, popc_sq96(rel_c | fl_c));
      if (int'(free_count_o) != $countones(free_vec_o))
        $error("sq: free_count (%0d) disagrees with |free_vec| (%0d) - credit/bitmap not same-source [count_q=%0d count_c=%0d vld_q_cnt=%0d rel|fl_cnt=%0d alc=%0d]",
               free_count_o, $countones(free_vec_o),
               count_q, count_c, $countones(vld_q), $countones(rel_c | fl_c), alc_n);
    end
  end
`endif

  // 已退休未写回（= drain 待办）的**精确**存在性：flop 影子，无每拍空档
  assign cmt_pend_o = |(vld_q & cmt_q & ~ack_q);

  // ---- drain 选择：已退休且未应答的最老项 ---------------------------------
  //   **NC store 的提前 drain**：NC store 的完成项要等 AXI 写响应（access fault
  //   精确性），因此它在 ROB **头**（`seq == po_base`，此时所有更老指令都已退休）
  //   时就发写请求——这正是它的架构提交点。已退休未应答的项仍然优先（`seq` 更老）。
  //   AMO/SC 由 `hd_excl_i`/`is_sc` 排除；fault 项不写内存（等退休后由 dr_fault 释放）。
  always_comb begin
    dr_sel_idx = '0;
    dr_sel_vld = 1'b0;
    for (int i = 0; i < ENT; i++) begin
      if (all_e[i].valid && !all_e[i].wb_ack &&
          (all_e[i].committed ||
           (all_e[i].nc && !all_e[i].fault && !all_e[i].is_sc && !hd_excl_i[i] &&
            (all_e[i].seq == po_base_i)))) begin
        if (!dr_sel_vld || lsu_is_older(all_e[i].seq, all_e[dr_sel_idx].seq)) begin
          dr_sel_idx = SQ_W'(i);
          dr_sel_vld = 1'b1;
        end
      end
    end
  end

  assign dr_valid_o = dr_sel_vld;
  assign dr_idx_o   = dr_sel_idx;
  assign dr_entry_o = all_e[dr_sel_idx];

  // ---- CAM 视图 -----------------------------------------------------------
  // **异常 store 不进 CAM**：非对齐 / 跨 4 KB 的 store（含 AMO/SC）在 AGU 当拍就
  //   判 fault，架构效果只有"陷阱"，**永远不会有写**（drain 跳过），因此它既不能
  //   做转发源，也不能成为更年轻 load 的 replay 等待目标。旧实现把它留在 CAM 里，
  //   m2_amo 实测：`amoswap.d @DATA_BASE+4`（cause 6）陷阱后，其后 `ld 0(DATA_BASE)`
  //   与它的 8 B 范围部分重叠 ⇒ `st_fwd` 置 replay、等这条 store 的 `wb_ack`
  //   —— 而它永不 drain，load 永久 `waiting`，ROB 头（tag=187 pc=0x80000f5c）
  //   冻结，retired 停在 955。
  always_comb begin
    for (int i = 0; i < ENT; i++) begin
      cam_valid_o[i] = all_e[i].valid && !all_e[i].fault;
      cam_pa_o[i]    = all_e[i].pa;
      cam_data_o[i]  = all_e[i].data;
      // I-110：成对 store 的**范围是两笔元素**（`sdd` 16 B / `swd` 8 B）。CAM 的
      //   覆盖/重叠判定按字节使能，必须看到全范围，否则只与"高半"重叠的更年轻
      //   load 会漏判 ⇒ 直读 L1D 读到尚未 drain 的旧值。
      // 5 bit：成对 store 的范围是 2×元素（最大 16 B = `sdd`），4 bit 装不下 16
      cam_nbytes_o[i] = {1'b0, lsu_size_bytes(all_e[i].size)} << all_e[i].pair;
      cam_seq_o[i]   = all_e[i].seq;
      cam_nc_o[i]    = all_e[i].nc;
      cam_sc_o[i]    = all_e[i].is_sc;
      cam_pair_o[i]  = all_e[i].pair;
    end
  end

`ifndef SYNTHESIS
  // 结构性不变量（SIM）：CAM 里不得出现异常项（m2_amo L9 的第二条根因）。
  //   有人把上面的 `&& !all_e[i].fault` 去掉时，这里首拍报错。
  always_comb begin
    for (int i = 0; i < ENT; i++) begin
      if (cam_valid_o[i] && all_e[i].fault)
        $error("sq: faulted entry %0d is visible to the forwarding/ordering CAM (tag=%0d pa=%0h)",
               i, all_e[i].rob_tag, all_e[i].pa);
    end
  end
`endif

  // ---- 写口：仅分配（≤2 次/拍）-------------------------------------------
  always_comb begin
    for (int l = 0; l < 2; l++) begin
      mem_wr_en[l]   = alloc_valid_i[l] && alloc_ready_o[l];
      mem_wr_addr[l] = 7'(alloc_idx_i[l]);
      mem_wr_data[l] = new_entry[l];
    end
    mem_rd_addr = 7'd0;
  end

  // ---- D-1：地址已知视图 = **仅"已早写、未发射"的 store** --------------------
  //   D-1 第一版把已发射项（阵列 `all_e.valid`）也并进本视图：已发射 store 的数据
  //   已在 SQ，年轻 load 与它重叠时由 **st_fwd 转发**兜住（默认机制，逐位等价），
  //   别名检查再挡一遍纯属浪费 —— 且窗口被拉长到 alloc→drain（保序 drain 很慢），
  //   I1 重试风暴 +147k issue（CoreMark 实测 1,813,885 vs 基线 1,666,740，+8.8%）。
  //   检查器只需要挡住"**地址已知但还没发射**"的 store（IQ 门放行的唯一新自由度）；
  //   发射即 `alc_c` 清 `eadv_q`，此后回落默认转发语义。跨 4 KiB 同口径（xpage 只
  //   作用于仍在影子里的项）。
  always_comb begin
    for (int i = 0; i < ENT; i++) begin
      // 视图 = 仅"已早写、未发射"（早期影子）：已发射项回落默认 st_fwd 转发语义
      //   （I1 重试风暴回归 1,813,885 的教训见 git 历史；发射即 alc_c 清 eadv）。
      ead_valid_o[i] = eadv_q[i];
      ead_off_o[i]    = eadoff_q[i];
      ead_nbytes_o[i] = eadnb_q[i];
      ead_seq_o[i]   = eadseq_q[i];
      // 跨 4 KiB 判据（**边界**：off+nbytes == 4096 是合法、不跨页）：
      //   低 12 位 + 宽度 > 4096 ⇒ 该项的实际字节跨到下一个 PA 页，偏移比较不可用。
      //   这类项从 `ead_valid_o`（偏移视图）里剔除，并置 `ead_xpage_o` 让别名检查
      //   对它后面的读者**一律保守挡**（等价于旧的 soblk 行为，只在极罕见形态出现）。
      begin : xp
        automatic logic [12:0] hi = {1'b0, ead_off_o[i]} + {8'd0, ead_nbytes_o[i]};
        ead_xpage_o[i] = eadv_q[i] && (hi > 13'd4096);
        if (ead_xpage_o[i]) ead_valid_o[i] = 1'b0;
      end
    end
  end

  // ---------------------------------------------------------------------
  // 状态更新（flop 影子；SRAM 只在分配时写）
  // ---------------------------------------------------------------------
  // 早期地址写（`ead_wr_valid_i`）只在**槽还没被分配**时被接受。理由（I-383 已证）：
  //   glue 的写到达 dispatch+3 拍，晚于该项自己"发射即 alloc"的可能时刻；
  //   `alc_c` 在发射拍清 `eadv`（权威地址此后在阵列，转发由 `st_fwd` 负责），
  //   晚到的写会把 `eadv` 在**已发射项**上重新置 1，并带着 dispatch 时的旧偏移/
  //   旧程序序号活到 drain ack ⇒ 之后所有与旧偏移相交的年轻 load 在 I1 被永久
  //   挡住（ISA_EXT 实测 c2632 alloc → c2634 eadv 置位 ⇒ 50000 拍零退休）。
  //   条件取"阵列未分配"即可：该槽的索引由 rename 在 dispatch 时预留，在它自己
  //   释放前不会被别的 store 复用；而 drain（rel_c）最早也在它发射后两拍，与本
  //   写（dispatch+3）同拍或更晚 ⇒ "已释放的空槽再被旧写污染"结构上不可能。
  logic ead_wr_acc;
  assign ead_wr_acc = ead_wr_valid_i && !vld_q[ead_wr_idx_i];

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      vld_q <= '0;
      cmt_q <= '0;
      ack_q <= '0;
      flt_q <= '0;
      lod_q <= '0;
      eadv_q <= '0;
      eadoff_q <= '0;
      eadnb_q <= '0;
      eadseq_q <= '0;
      robt_q   <= '0;
      count_q <= '0;
    end else begin
      for (int i = 0; i < ENT; i++)
        for (int l = 0; l < 2; l++)
          if (alloc_oh[l][i] && mem_wr_en[l]) begin
            vld_q[i] <= 1'b1;
            cmt_q[i] <= 1'b0;
            ack_q[i] <= 1'b0;
            flt_q[i] <= alloc_fault_i[l];
            lod_q[i] <= 1'b0;
            robt_q[i] <= alloc_rob_tag_i[l];
          end

      // 退休：ROB 提交的 store 置 committed（按 sq_idx 定位，memory.md §3）
      for (int c = 0; c < 4; c++) begin
        if (cmt_valid_i[c]) begin
          cmt_q[cmt_idx_i[c]] <= 1'b1;
          // 提前 drain（ROB 头 NC store）已置 wb_ack：提交时释放
          if (ack_q[cmt_idx_i[c]]) vld_q[cmt_idx_i[c]] <= 1'b0;
        end
      end

      // 跨窗 store：低半写完成，等第二拍
      if (dr_lo_done_i && dr_sel_vld) begin
        lod_q[dr_sel_idx] <= 1'b1;
      end

      // drain 应答：写 L1D 完成或旁路总线应答，置 wb_ack。
      //   只有**已退休**项在这一拍释放；未退休的提前 drain（ROB 头 NC store）留到
      //   提交拍（见上方 cmt 循环）。
      if (dr_ack_i && dr_sel_vld) begin
        ack_q[dr_sel_idx] <= 1'b1;
        if (cmt_q[dr_sel_idx]) vld_q[dr_sel_idx] <= 1'b0;
      end

      // flush：只清未退休的年轻项（`committed` 项必须保留到 drain，见 free_c 处
      // 的环绕比较说明；两条路径必须同一判据，否则 vld/cmv/credit 三者会分叉）
      if (flush_valid_i) begin
        for (int i = 0; i < ENT; i++) begin
          if (vld_q[i] && !cmt_q[i] &&
              lsu_tag_younger(robt_q[i], flush_tag_i)) begin
            vld_q[i] <= 1'b0;
            cmt_q[i] <= 1'b0;
            ack_q[i] <= 1'b0;
            lod_q[i] <= 1'b0;
            flt_q[i] <= 1'b0;
          end
        end
      end

      // 寄存器增量计数：count_q <= 上一拍占用 + 本拍分配 - 本拍释放/flush（见声明区）。
      count_q <= count_nxt;

      // ---- D-1：早期地址影子维护 -------------------------------------------
      // ⓪ 本拍早期写（1 口）。**必须放在所有清零之前**：同拍"写 vs 清"一律以
      //   **清** 为准。反例（实测 8870 条指令死锁）：store 早期写落拍的同拍发生
      //   flush，旧序"写在最后"让一个**已被杀**的 store 留下永久 `eadv=1` 幽灵
      //   （它永远不会 alloc/drain，没有任何清零点），此后所有更年轻、区间相交的
      //   load 在 I1 被它挡住 ⇒ ROB 头停摆。写先清后 = 同拍冲突时视图收窄
      //   （更保守、不会漏别名），且被分配的槽由阵列给出权威地址，无损。
      if (ead_wr_acc) begin
        eadv_q[ead_wr_idx_i]   <= 1'b1;
        eadoff_q[ead_wr_idx_i]  <= ead_wr_off_i;
        eadnb_q[ead_wr_idx_i]   <= ead_wr_nbytes_i;
        eadseq_q[ead_wr_idx_i] <= ead_wr_seq_i;
      end
      // ① 项离队（drain ack）、被 flush、或本拍被分配 ⇒ 影子失效（阵列/valid 接管）
      //   注：本波驱动接 0（`ead_wr_valid_i`），Verilator 会把这条清零循环判为
      //   "dead"（UNUSEDLOOP）。第二段接上驱动后它立即变成活的；此处显式放行，
      //   避免 lint 计数从 12 漂到 13。
      /* verilator lint_off UNUSEDLOOP */
      for (int i = 0; i < ENT; i++) begin
        if (rel_c[i] | fl_c[i] | alc_c[i]) eadv_q[i] <= 1'b0;
      end
      /* verilator lint_on UNUSEDLOOP */
      // flush 整窗作废：已经 dispatch 但还没发射的 store 也一并作废（它们的 ROB 项
      //   可能已被杀；保守全清只会让别名检查更保守，不会漏别名）。仍存活的更老
      //   store 若还没发射，会在它发射时由阵列写出权威地址。
      //   放在最后 = 整窗清压倒同拍早期写（⓪），被杀 store 不留幽灵。
      if (flush_valid_i) eadv_q <= '0;
    end
  end



  // ---- D-1 写确认：写后一拍给出（与 `ead_valid_o` 影子置位沿同拍可见）------
  //   IQ 的 `has_ead` 影子以**本确认**置位（对齐"尝试写 ≠ 确认写"）；同拍 flush
  //   会把这笔写作废（写先清后，视图不收敛）⇒ 不给确认，该 store 已被杀，保守
  //   方向正确。`ead_ack_view_o` = 确认拍该槽的视图位（IQ 收敛断言的参照）。
  logic                 ead_ack_v_q;
  logic [SQ_W-1:0]      ead_ack_idx_q;
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      ead_ack_v_q   <= 1'b0;
      ead_ack_idx_q <= '0;
    end else begin
      ead_ack_v_q   <= ead_wr_acc && !flush_valid_i;
      ead_ack_idx_q <= ead_wr_idx_i;
    end
  end
  assign ead_ack_valid_o = ead_ack_v_q;
  assign ead_ack_idx_o   = ead_ack_idx_q;
  // 视图位 = "该槽地址已跟踪"（`eadv | vld`，**不含 xpage 折叠**）：跨 4 KiB 的项
  //   会被 `ead_valid_o` 的 xpage 规则刻意清零（偏移比较不可靠 ⇒ 检查器改走"更年轻
  //   一律挡"路径），但那是**保守挡**而非"地址未知" —— 影子照常成立，否则合法放行
  //   会被误判成影子/视图失配（实测 CoreMark c≈903k 处 idx=3 eadv=1 vld=0 触发）。
  assign ead_ack_view_o  = eadv_q[ead_ack_idx_q] | vld_q[ead_ack_idx_q];

`ifndef SYNTHESIS
  // D1DBG: ack 拍视图状态打印（定位 IQ ① 与 SQ 收敛判据的分歧）
  always_comb begin
    if (rst_n_i && ead_ack_valid_o && !ead_ack_view_o)
      $display("d1sqDBG: ack v=1 view=0 idx=%0d eadv=%b vld=%b fl=%b wr=%b t=%0t",
               ead_ack_idx_q, eadv_q[ead_ack_idx_q], vld_q[ead_ack_idx_q],
               flush_valid_i, ead_wr_valid_i, $time);
  end
`endif

`ifndef SYNTHESIS
  // ---- D-1 机检（SIM）-----------------------------------------------------
  //   ① ##1 收敛：早期写后一拍，"地址已知"视图必须覆盖该槽（同拍 flush 作废除外）。
  //     抓"确认在、视图不在"（影子提前置位/写被吞）——变异自检 ① 的红灯。
  //   ② 幽灵检测：`eadv=1` 且阵列无项、seq 落后 po_base ≥ ROB 窗（256）⇒ 生命周期
  //     泄漏（死 store 残留）。存活未发射 store 与头的距离 ≤ 派发窗（128），不会误报。
  logic             d1_wr_v_q, d1_wr_fl_q;
  logic [SQ_W-1:0]  d1_wr_idx_q;
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      d1_wr_v_q <= 1'b0; d1_wr_fl_q <= 1'b0; d1_wr_idx_q <= '0;
    end else begin
      d1_wr_v_q   <= ead_wr_valid_i;
      d1_wr_fl_q  <= flush_valid_i;
      d1_wr_idx_q <= ead_wr_idx_i;
      if (d1_wr_v_q && !ead_valid_o[d1_wr_idx_q] && !d1_wr_fl_q &&
          !(eadv_q[d1_wr_idx_q] | vld_q[d1_wr_idx_q]))
        $error("d1sq: 早期写后视图未收敛 idx=%0d (视图位=0)", d1_wr_idx_q);
      for (int i = 0; i < ENT; i++) begin
        if (eadv_q[i] && !vld_q[i]) begin
          automatic logic [SEQ_W-1:0] d = po_base_i - eadseq_q[i];
          // 只判"确实落后基准 ≥ ROB 窗"：存活未发射 store 的 seq 在基准**前方**
          // （模差为负 ⇒ d[15]=1），不得误报。
          if (!d[SEQ_W-1] && (d >= SEQ_W'(256)))
            $error("d1sq: eadv 幽灵 idx=%0d seq=%0d po_base=%0d", i, eadseq_q[i], po_base_i);
        end
      end
    end
  end
`endif

`ifndef SYNTHESIS
  // SIM 断言：提交索引必须是已分配项（I-08：退休释放错项会在这里报出）；分配索引
  // 当拍必须真空闲；drain 选中项必须有效。
  always_ff @(posedge clk_i) begin
    if (rst_n_i) begin
      for (int l = 0; l < 2; l++) begin
        if (mem_wr_en[l] && vld_q[alloc_idx_i[l]])
          $error("sq: alloc idx %0d not free (lane %0d)", alloc_idx_i[l], l);
      end
      for (int c = 0; c < 4; c++) begin
        if (cmt_valid_i[c] && !vld_q[cmt_idx_i[c]])
          $error("sq: commit idx %0d not allocated", cmt_idx_i[c]);
      end
      if (dr_valid_o && !vld_q[dr_idx_o])
        $error("sq: drain idx %0d not allocated", dr_idx_o);
      // D-1/SO_FASTPATH：早期地址的**页内偏移**必须与该项真实 `pa[11:0]` 一致。
      //   EAD 在 dispatch 期由 core_top 的 glue 算（base + imm），真实 pa 在 I1 由
      //   DTLB 给出；两者低 12 位在翻译下不变，**必须相等**。
      //   不一致 ⇒ 别名检查（`openpif_so_alias`）拿错偏移比较，而 IQ 已按
      //   `has_ead=1` 放行了更年轻 load ⇒ 静默错值（2026-11-28 实测：glue 在 C 拍
      //   取 RDLAT=0 的 PRF 数据，`ead off=000` 而真值 `0x7f8`，`ISA_AMO` FAIL 996）。
      //   本断言是该类的机检；`SO_FASTPATH=0` 时 `eadv_q` 恒 0，天然静默。
      for (int l = 0; l < 2; l++) begin
        if (mem_wr_en[l] && eadv_q[mem_wr_addr[l]] &&
            (eadoff_q[mem_wr_addr[l]] != new_entry[l].pa[11:0]))
          $error("sq: ead off=%h != pa[11:0]=%h (idx=%0d tag=%0d)",
                 eadoff_q[mem_wr_addr[l]], new_entry[l].pa[11:0],
                 mem_wr_addr[l], new_entry[l].rob_tag);
      end
    end
  end
`endif

endmodule
