// openpif_dec_ilen.sv — `D1` 长度译码 + 6 条边界聚合（frontend.md §2 模块表 / §7）
//
// 职责
//   - 逐 lane 由**指令编码**判 RVC 与长度：`inst[1:0] != 2'b11` ⇒ RVC（2 B，编码 `2'd2`），
//     否则 32 bit（编码 `2'd0`）。本模块是 `uop_t.len`/`uop_t.rvc` 的唯一权威来源；
//     ibuf/loop buffer 随条目携带的长度（`len_up_i`）只做交叉核对，不再决定 `uop.len`。
//   - 取指异常 lane（`exc_valid_i`）：`inst` 不可信 ⇒ 长度取 fetch 侧 `len_up_i`
//     （ITLB/取指访问故障按 2 B lane 交付；跨行 32 bit 的高半被拒时 len=4，见 I-230）。
//   - 6 条边界聚合：相邻 lane 满足 `pc[i+1] == pc[i] + len[i]`（同一取指组内程序序连续）。
//     断点的合法来源只有三类，逐条从判据里剔除：预测 taken 的分支截断（`pred_taken_i`）、
//     跨组（`ftq_id` 不同）、异常 lane（`pc/len` 由 fetch 侧定，编码不可信）。
//
// 消费者
//   - `ilen_o` → `openpif_dec_lane` 的 `uop_o.len`；`rvc_o` → RVC 展开选择
//     （`work_inst` 走 `dec_rvc` 展开还是按 32 bit 原样译码）。
//   - `len_err_o`/`gap_o` → `openpif_decode` 的 `+ilenchk` 自洽检查（与 ibuf 的 A1、
//     core_top 的 A2 同口径），以及 `verification/tb/unit/decode` 的逐项核对
//     （TB 直接例化本模块，含负向激励）。
//
// @spec-ref spec/design/microarch/frontend.md §2（模块表）、§7（D1 长度译码）
// @spec-ref spec/design/microarch/interface.md §4（uop_t 的 rvc/len）

module openpif_dec_ilen
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
(
    input  logic [CORE_WIDTH-1:0]                 valid_i,
    input  logic [CORE_WIDTH-1:0][VA_W-1:0]       pc_i,
    input  logic [CORE_WIDTH-1:0][31:0]           inst_i,
    // 取指异常 lane：inst 不可信，长度取 fetch 侧值
    input  logic [CORE_WIDTH-1:0]                 exc_valid_i,
    // ibuf/loop buffer 随条目携带的长度（2'd2 = 2 B / 2'd0 = 4 B），仅交叉核对
    input  logic [CORE_WIDTH-1:0][1:0]            len_up_i,
    // 组内预测 taken 的截断点（该 lane 是分支且被预测 taken ⇒ 下一条从目标开始）
    input  logic [CORE_WIDTH-1:0]                 pred_taken_i,
    input  logic [CORE_WIDTH-1:0][FTQ_ID_W-1:0]   ftq_id_i,
    // D1 权威长度（`2'd0` = 4 B / `2'd2` = 2 B，与 ibuf entry 同编码）与 RVC 判定
    output logic [CORE_WIDTH-1:0][1:0]            ilen_o,
    output logic [CORE_WIDTH-1:0]                 rvc_o,
    // 交叉核对：D1 长度与上游携带值不一致（异常 lane 不参与）
    output logic [CORE_WIDTH-1:0]                 len_err_o,
    // 边界聚合：lane i 与 lane i-1 同组、非 taken 截断、非异常，但 pc 不连续
    output logic [CORE_WIDTH-1:0]                 gap_o
);

  logic [CORE_WIDTH-1:0][2:0] len_bytes;   // 2 / 4

  always_comb begin
    ilen_o    = '0;
    rvc_o     = '0;
    len_err_o = '0;
    gap_o     = '0;
    len_bytes = '0;
    for (int l = 0; l < CORE_WIDTH; l++) begin
      // D1：编码判长。取指异常 lane 的 inst 不是真指令，长度只能取 fetch 侧值。
      ilen_o[l] = exc_valid_i[l] ? len_up_i[l]
                                 : ((inst_i[l][1:0] == 2'b11) ? 2'd0 : 2'd2);
      rvc_o[l]  = (ilen_o[l] == 2'd2);
      // 上游长度脱钩即报（A1/A2 的 D1 侧同构判据）；异常 lane 的上游值是唯一真值，不比对。
      len_err_o[l] = valid_i[l] && !exc_valid_i[l] && (ilen_o[l] != len_up_i[l]);
      len_bytes[l] = rvc_o[l] ? 3'd2 : 3'd4;
    end
    for (int l = 1; l < CORE_WIDTH; l++) begin
      gap_o[l] = valid_i[l-1] && valid_i[l] &&
                 !exc_valid_i[l-1] && !exc_valid_i[l] &&
                 !pred_taken_i[l-1] &&
                 (ftq_id_i[l-1] == ftq_id_i[l]) &&
                 (pc_i[l] != (pc_i[l-1] + {{(VA_W-3){1'b0}}, len_bytes[l-1]}));
    end
  end

endmodule
