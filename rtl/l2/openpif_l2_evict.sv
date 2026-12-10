// openpif_l2_evict.sv — L2 替换策略（每组 5 bit 环形 age，FIFO 语义）
//
// 职责
//   从 16 路状态字中选出 victim：优先 I 态（最低路号），否则最老的一行；
//   同时给出新行写入时应使用的 age（= 现有最大 age + 1，模 32 回绕），实现「每组
//   环形 victim 指针」的 FIFO 语义（`l2_bus.md` §1、§7）。
//
// age 编码（修复 M-10「4-bit 环形 age 失效」）
//   age 存在 tag 状态字的 bit[7:3]（5 bit 模 32），布局 `{age[4:0], dirty, state[1:0]}`。
//   纯 4 bit age 无法编码 16 路的插入顺序：16 个 age 恰好占满 4 bit 的 16 个码点，
//   「max+1 mod 16」必然与现存 age 冲突，victim 会一直是最新那一路（LIFO 且卡死在
//   同一路上）。5 bit 下 16 个 live age 只占 32 个码点的一半，「谁更新」在模 32 下
//   无歧义：newer(a,b) ⇔ a!=b 且 (a-b) mod 32 ∈ 1..15；16 个 live age 的跨度不超过
//   15 步，故该比较是传递的，31→0 回绕后仍然成立。
//
// 结构（T-06：三条 16 深度串行扫描 → 三条平衡归约树）
//   旧实现：无效优先 / 最大 age / 「落后最远」各是一遍 16 深度串行扫描（每级带 5 bit
//   模减比较 + 后赋值覆盖的优先级链），DC 展平后块级 232–240 级、WNS −2.76。
//   新实现：三条**互不依赖**的平衡归约树（16→8→4→2→1，各 4 级结构深度）：
//     A) 无效路优先树：携带 `{way, dirty, state}`，低位路号优先；
//     B) 最大 age 树：只归约 age 值（`newer` 在 age 一致时是传递全序），得到
//        `max_age`/`any_valid` —— 只喂 `next_age_o`，**不在 victim 路径上**；
//     C) 最老行树：`older(a,b) ≡ newer(b,a)`，携带 `{way, dirty, state}`，
//        并列取低位路号 —— 直接给出 victim，**不再依赖 max_age**。
//   等价性：替换策略的关键不变量是「同组 live age 两两可比较且跨度 ≤15 步」
//   （每次 fill 取 max+1，I 路残龄不参与），此时 `argmax(max_age-age)` 与
//   `argmin(age)` 是同一路；并列（全部同 age）两种写法都取最低路号。串行扫描与
//   平衡树在传递比较下归约结果相同 ⇒ **逐位等价**，由 `verification/tb/unit/l2/tb_l2_evict.sv`
//   （空组/填满 FIFO/31→0 回绕/挡脏/无效优先）覆盖。
//
// 使用方式（不增流水级）
//   `states_i` 由 tag_bank 的**组合**状态字（`states_now_o`）驱动，与 16 路比较同拍；
//   本模块的组合结果在下一拍与 `cmp_*` 一起被寄存（`victim_*_q`）——不增拍，只把
//   「states → victim」与「states → cmp_*」这两条同起点路径摊到相邻两拍上。
//
// @spec-ref spec/design/microarch/l2_bus.md §1（每 bank 组×路）、§7（替换）
module openpif_l2_evict
  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;
(
    // 16 路状态字（与 tag 同拍读出）
    input  logic [L2_WAYS-1:0][7:0]  states_i,
    // victim 选择
    output logic [L2_WAY_W-1:0]      victim_way_o,
    output logic                     victim_dirty_o,
    output logic [1:0]               victim_state_o,
    // 新行写入的 age
    output logic [4:0]               next_age_o,
    // 是否还有无效路（fill 优先填空路，无需写回）
    output logic                     has_invalid_o
);

  localparam int NW    = L2_WAYS;         // 16
  localparam int SEL_W = L2_WAY_W + 3;    // {way, dirty, state[1:0]}

  // a 比 b 新：(a-b) mod 32 ∈ 1..15（5 bit 减法天然回绕）
  function automatic logic newer(input logic [4:0] a, input logic [4:0] b);
    logic [4:0] d;
    d = a - b;
    return (d != 5'd0) && (d[4] == 1'b0);
  endfunction

  // ---- 叶子 --------------------------------------------------------------
  logic [NW-1:0]              inv;        // 该路无效
  logic [NW-1:0]              ok;         // 该路有效
  logic [NW-1:0][4:0]         ag;         // 该路 age
  logic [NW-1:0][SEL_W-1:0]   sel;        // {way, dirty, state}

  // ---- A) 无效路优先树（低位路号优先）------------------------------------
  logic [NW/2-1:0]            ia_f;
  logic [NW/2-1:0][SEL_W-1:0] ia_s;
  logic [NW/4-1:0]            ib_f;
  logic [NW/4-1:0][SEL_W-1:0] ib_s;
  logic [NW/8-1:0]            ic_f;
  logic [NW/8-1:0][SEL_W-1:0] ic_s;
  logic                       id_f;
  logic [SEL_W-1:0]           id_s;

  // ---- B) 最大 age 树（只服务 next_age_o）-------------------------------
  logic [NW/2-1:0]            ba_ok;
  logic [NW/2-1:0][4:0]       ba_ag;
  logic [NW/4-1:0]            bb_ok;
  logic [NW/4-1:0][4:0]       bb_ag;
  logic [NW/8-1:0]            bc_ok;
  logic [NW/8-1:0][4:0]       bc_ag;
  logic                       bd_ok;
  logic [4:0]                 bd_ag;

  // ---- C) 最老行树（older ≡ newer 反向；并列取低位路号）-----------------
  logic [NW/2-1:0]            ca_ok;
  logic [NW/2-1:0][4:0]       ca_ag;
  logic [NW/2-1:0][SEL_W-1:0] ca_s;
  logic [NW/4-1:0]            cb_ok;
  logic [NW/4-1:0][4:0]       cb_ag;
  logic [NW/4-1:0][SEL_W-1:0] cb_s;
  logic [NW/8-1:0]            cc_ok;
  logic [NW/8-1:0][4:0]       cc_ag;
  logic [NW/8-1:0][SEL_W-1:0] cc_s;
  logic [SEL_W-1:0]           cd_s;

  logic [4:0]                 max_age;
  logic                       any_valid;
  logic [SEL_W-1:0]           sel_final;

  always_comb begin
    for (int w = 0; w < NW; w++) begin
      inv[w] = (states_i[w][1:0] == L2_ST_I);
      ok[w]  = !inv[w];
      ag[w]  = states_i[w][7:3];
      sel[w] = {L2_WAY_W'(w), states_i[w][2:0]};
    end

    // ---- A: 第 1..4 级（无效优先，低位胜）------------------------------
    for (int i = 0; i < NW/2; i++) begin
      ia_f[i] = inv[2*i] | inv[2*i+1];
      ia_s[i] = inv[2*i] ? sel[2*i] : sel[2*i+1];
    end
    for (int i = 0; i < NW/4; i++) begin
      ib_f[i] = ia_f[2*i] | ia_f[2*i+1];
      ib_s[i] = ia_f[2*i] ? ia_s[2*i] : ia_s[2*i+1];
    end
    for (int i = 0; i < NW/8; i++) begin
      ic_f[i] = ib_f[2*i] | ib_f[2*i+1];
      ic_s[i] = ib_f[2*i] ? ib_s[2*i] : ib_s[2*i+1];
    end
    id_f = ic_f[0] | ic_f[1];
    id_s = ic_f[0] ? ic_s[0] : ic_s[1];

    // ---- B: 第 1..4 级（最大 age）--------------------------------------
    for (int i = 0; i < NW/2; i++) begin
      ba_ok[i] = ok[2*i] | ok[2*i+1];
      ba_ag[i] = !ok[2*i]                          ? ag[2*i+1] :
                 (!ok[2*i+1]                       ? ag[2*i]   :
                  (newer(ag[2*i+1], ag[2*i])       ? ag[2*i+1] : ag[2*i]));
    end
    for (int i = 0; i < NW/4; i++) begin
      bb_ok[i] = ba_ok[2*i] | ba_ok[2*i+1];
      bb_ag[i] = !ba_ok[2*i]                        ? ba_ag[2*i+1] :
                 (!ba_ok[2*i+1]                     ? ba_ag[2*i]   :
                  (newer(ba_ag[2*i+1], ba_ag[2*i])  ? ba_ag[2*i+1] : ba_ag[2*i]));
    end
    for (int i = 0; i < NW/8; i++) begin
      bc_ok[i] = bb_ok[2*i] | bb_ok[2*i+1];
      bc_ag[i] = !bb_ok[2*i]                        ? bb_ag[2*i+1] :
                 (!bb_ok[2*i+1]                     ? bb_ag[2*i]   :
                  (newer(bb_ag[2*i+1], bb_ag[2*i])  ? bb_ag[2*i+1] : bb_ag[2*i]));
    end
    bd_ok = bc_ok[0] | bc_ok[1];
    bd_ag = !bc_ok[0]                            ? bc_ag[1] :
            (!bc_ok[1]                           ? bc_ag[0] :
             (newer(bc_ag[1], bc_ag[0])          ? bc_ag[1] : bc_ag[0]));

    max_age   = bd_ag;
    any_valid = bd_ok;

    // ---- C: 第 1..4 级（右侧更老才换右，否则保左 ⇒ 并列取低位）--------
    for (int i = 0; i < NW/2; i++) begin
      ca_ok[i] = ok[2*i] | ok[2*i+1];
      ca_ag[i] = !ok[2*i]                           ? ag[2*i+1] :
                 (!ok[2*i+1]                        ? ag[2*i]   :
                  (newer(ag[2*i], ag[2*i+1])        ? ag[2*i+1] : ag[2*i]));
      ca_s[i]  = !ok[2*i]                           ? sel[2*i+1] :
                 (!ok[2*i+1]                        ? sel[2*i]   :
                  (newer(ag[2*i], ag[2*i+1])        ? sel[2*i+1] : sel[2*i]));
    end
    for (int i = 0; i < NW/4; i++) begin
      cb_ok[i] = ca_ok[2*i] | ca_ok[2*i+1];
      cb_ag[i] = !ca_ok[2*i]                        ? ca_ag[2*i+1] :
                 (!ca_ok[2*i+1]                     ? ca_ag[2*i]   :
                  (newer(ca_ag[2*i], ca_ag[2*i+1])  ? ca_ag[2*i+1] : ca_ag[2*i]));
      cb_s[i]  = !ca_ok[2*i]                        ? ca_s[2*i+1] :
                 (!ca_ok[2*i+1]                     ? ca_s[2*i]   :
                  (newer(ca_ag[2*i], ca_ag[2*i+1])  ? ca_s[2*i+1] : ca_s[2*i]));
    end
    for (int i = 0; i < NW/8; i++) begin
      cc_ok[i] = cb_ok[2*i] | cb_ok[2*i+1];
      cc_ag[i] = !cb_ok[2*i]                        ? cb_ag[2*i+1] :
                 (!cb_ok[2*i+1]                     ? cb_ag[2*i]   :
                  (newer(cb_ag[2*i], cb_ag[2*i+1])  ? cb_ag[2*i+1] : cb_ag[2*i]));
      cc_s[i]  = !cb_ok[2*i]                        ? cb_s[2*i+1] :
                 (!cb_ok[2*i+1]                     ? cb_s[2*i]   :
                  (newer(cb_ag[2*i], cb_ag[2*i+1])  ? cb_s[2*i+1] : cb_s[2*i]));
    end
    cd_s  = !cc_ok[0]                           ? cc_s[1] :
            (!cc_ok[1]                          ? cc_s[0] :
             (newer(cc_ag[0], cc_ag[1])         ? cc_s[1] : cc_s[0]));

    // ---- 输出 -----------------------------------------------------------
    // 无效路优先；都有效时取最老的一行
    sel_final = id_f ? id_s : cd_s;
  end

  assign victim_way_o   = sel_final[SEL_W-1:3];
  assign victim_dirty_o = sel_final[2];
  assign victim_state_o = sel_final[1:0];
  assign has_invalid_o  = id_f;
  // 新 age = 最大 age + 1（5 bit 回绕；全 I 组从 1 开始）
  assign next_age_o     = any_valid ? (max_age + 5'd1) : 5'd1;

endmodule
