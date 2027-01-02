// openpif_so_alias.sv — D-1：load ↔ 更老 store 的**地址别名**检查（每条 mem lane 一份）
//
// 职责
//   把 `openpif_sq` 的"地址已知"视图（`ead_valid/ead_off/ead_nbytes/ead_seq`）与一条
//   正在 I1 的 load 做比较，回答一句话：**这条 load 能不能越过更老的 store 发射？**
//     block_o = ∃i ( ead_valid_i[i] && older16(ead_seq_i[i], ld_seq_i)
//                    && 访问区间相交(ead_off_i[i], ead_nbytes_i[i], ld_off_i, ld_nbytes_i) )
//
// 为什么比页内偏移（而不是物理地址）
//   前端 AGU 只能算出 VA；PA 在 LSU 的 I1 才由 DTLB 给出（I-104）。而**页内偏移在
//   翻译下不变**（VA[11:0] ≡ PA[11:0]）⇒ "同偏移 ⇒ 可能别名"是**保守且充分**的判据，
//   不需要给 dispatch 加 DTLB 端口。代价只是跨页假别名（≈ 宽度/4 KiB ≈ 0.2%）。
//
// 宽度口径（调用方必须给**真实访问字节数**）
//   `ld_nbytes_i` 是 5 b：CustMemPair（`th.lwd`）一次读 16 B（rd, rd+1），必须按 16
//   传（`openpif_lsu` 侧按 `is_pair` 选择），否则上半 8 B 的别名会漏判。store 侧同理
//   （早期地址源固定按 16 B 传，是保守上限，不会漏）。
//
// 跨 4 KiB 的两种来源（都必须保守，不能漏判）
//   * **更老 store** 跨页：SQ 把它从偏移视图里剔除并置 `ead_xpage_i` ⇒ 本模块对它
//     后面的读者**一律挡**（等价旧的 `soblk` 行为）。
//   * **本 load** 跨页（MM=1 时整数跨页 ld 由 LSU 拆两拍，但 I1 这一拍它就是跨页访问）：
//     页内偏移区间绕回页首 ⇒ `range_hit` 按"页内两段"比较（见该函数注释）。
//
// 两种粒度（`MODE`）
//   MODE=0：12 b 页内偏移上的**字节区间**相交（精确）。每项：1 次加法 + 2 次比较。
//   MODE=1：**8 B 块粒度**（`off[11:3]` 9 b 相等 + 覆盖块数），无加法、锥更短；
//           假别名多 ~0.2%（同一 8 B 块内不重叠也会挡）。
//   （页内 512 bit 位图版需要 512×3 b 引用计数 + 512 个加减器 ≈ 1.5 Kb 状态，比
//     MODE=1 的"只把比较器收窄到 9 b"更贵且更慢，故不作为候选；代价对比见报告 §11.4。）
//
// 顺序
//   `older16(a,b) = (b-a) != 0 && !(b-a)[15]`：16 bit 模差判"a 比 b 老"，与
//   `openpif_iq` 的 `po_older` 同口径（`SEQ_W` = 16）。load 自己不是 store ⇒ 不会自锁。
//
// 时钟 / 复位
//   纯组合，无状态、无时钟。调用方（`openpif_lsu`）把它并进 `pre_ok[l]`（I1 是唯一
//   停顿点），命中即在该拍拒绝受理，op 留在 IQ（不 replay、不丢）。

module openpif_so_alias
  import openpif_params_pkg::*;
  import openpif_lsu_pkg::*;
#(
    parameter bit MODE = 1'b0   // 0 = 字节区间（精确）；1 = 8 B 块粒度（更快）
) (
    // SQ 的"地址已知"视图（早期写 ∪ 已发射项）
    input  logic [SQ_ENTRIES-1:0]            ead_valid_i,
    input  logic [SQ_ENTRIES-1:0][11:0]      ead_off_i,
    input  logic [SQ_ENTRIES-1:0][4:0]       ead_nbytes_i,
    input  logic [SQ_ENTRIES-1:0][SEQ_W-1:0] ead_seq_i,
    // 跨 4 KiB 的项：偏移比较不可用（低 12 位会绕页）⇒ 对更年轻的读者**一律挡住**
    input  logic [SQ_ENTRIES-1:0]            ead_xpage_i,
    // 本 lane 正在 I1 的候选 load
    input  logic                             ld_v_i,
    input  logic [SEQ_W-1:0]                 ld_seq_i,
    input  logic [11:0]                      ld_off_i,
    input  logic [4:0]                       ld_nbytes_i,   // 1..16（pair load = 16）
    // 结果：1 = 存在别名（或更老的 store 结构上更老），必须停在 I1
    output logic                             block_o
);


  // 访问区间相交（页内偏移）。两侧都允许跨 4 KiB：hi > 4095 表示绕回页首的第二段
  //   [0, hi-4096]。字节模式逐段相交；块模式任一侧跨页即判命中（只多挡，不缺判）。
  //
  // 为什么必须处理"load 跨页"：MM=1 时整数跨页 ld 由 LSU 拆成两拍，但 **I1 这一拍**
  //   它就是一条跨页访问（`cand.pa[11:0] + nbytes > 4096`）。单段比较会漏判"落在
  //   下一页页首"的更老 store（低 12 位绕回）⇒ 年轻 load 越过同址 store 读到旧值。
  //   store 侧跨页由 SQ 的 `ead_xpage` 剔除并一律挡（见上），这里再兜一层。
  function automatic logic range_hit(input logic [11:0] s_lo, input logic [4:0] s_nb,
                                     input logic [11:0] l_lo, input logic [4:0] l_nb);
    automatic logic [12:0] s_hi = {1'b0, s_lo} + {8'd0, s_nb} - 13'd1;
    automatic logic [12:0] l_hi = {1'b0, l_lo} + {8'd0, l_nb} - 13'd1;
    automatic logic        s_wr = (s_hi > 13'd4095);   // store 跨页
    automatic logic        l_wr = (l_hi > 13'd4095);   // load  跨页
    automatic logic [12:0] s_top = s_wr ? 13'd4095 : s_hi;
    automatic logic [12:0] l_top = l_wr ? 13'd4095 : l_hi;
    automatic logic [12:0] s_w2  = s_wr ? (s_hi - 13'd4096) : 13'd0;
    automatic logic [12:0] l_w2  = l_wr ? (l_hi - 13'd4096) : 13'd0;
    if (!MODE) begin
      // 精确字节区间：第一段 ∩ 第一段，加两条"一方绕回页首"的交叉项
      range_hit = (({1'b0, s_lo} <= l_top) && ({1'b0, l_lo} <= s_top))
               || (s_wr && ({1'b0, l_lo} <= s_w2))
               || (l_wr && ({1'b0, s_lo} <= l_w2))
               || (s_wr && l_wr);
    end else begin
      if (s_wr || l_wr) begin
        range_hit = 1'b1;
      end else begin
        automatic logic [8:0] s_b0 = s_lo[11:3];
        automatic logic [8:0] s_b1 = s_hi[11:3];
        automatic logic [8:0] l_b0 = l_lo[11:3];
        automatic logic [8:0] l_b1 = l_hi[11:3];
        // 块粒度：区间 [s_b0,s_b1] 与 [l_b0,l_b1] 相交（块号单调，端点比较即可）
        range_hit = (s_b0 <= l_b1) && (l_b0 <= s_b1);
      end
    end
  endfunction

  always_comb begin
    block_o = 1'b0;
    if (ld_v_i) begin
      for (int i = 0; i < SQ_ENTRIES; i++) begin
        automatic logic [SEQ_W-1:0] d = ld_seq_i - ead_seq_i[i];   // store 比 load 老 ⇒ 差为正
        automatic logic older = (d != '0) && !d[SEQ_W-1];
        // 跨 4 KiB 的更老 store：偏移比较不可靠 ⇒ 保守挡（等价旧 soblk，仅罕见形态）
        if (ead_xpage_i[i] && older) begin
          block_o = 1'b1;
        end
        if (ead_valid_i[i] && older &&
            range_hit(ead_off_i[i], ead_nbytes_i[i], ld_off_i, 5'(ld_nbytes_i))) begin
          block_o = 1'b1;
        end
      end
    end
  end

endmodule
