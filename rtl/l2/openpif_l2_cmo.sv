// openpif_l2_cmo.sv — CMO 子操作 → 行状态迁移与写回判定（`l2_bus.md` §7）
//
// 职责
//   `cbo.clean/flush/inval`、`dcache.*` 落到 L2 时以 wstrb[1:0] 的子操作编码传入：
//     0 = clean        ：脏行先写回，行转 S
//     1 = flush(CleanInvalid)：脏行先写回，行转 I
//     2 = invalidate   ：不写回，行转 I
//   整表（set/way 式）CMO 对每个非 I 行套用同一判定。
//
// 关键不变量
//   I-1 写回只由 dirty 位与子操作决定；clean 行不产生总线事务。
//   I-2 子操作为 3 时按 invalidate 处理（`wstrb[1:0]==3` 的整表 flush 由 L2 的 scan
//       模式承担，本模块只做行级判定）。
//
// @spec-ref spec/design/microarch/l2_bus.md §7（CMO）、§8（行状态）
module openpif_l2_cmo
  import openpif_l2_pkg::*;
(
    input  logic [1:0]  subop_i,
    input  logic [1:0]  state_i,
    input  logic        dirty_i,
    output logic [1:0]  state_o,
    output logic        wb_need_o,
    output logic        is_hit_o
);


  always_comb begin
    state_o   = state_i;
    wb_need_o = 1'b0;
    is_hit_o  = (state_i != L2_ST_I);
    if (state_i != L2_ST_I) begin
      unique case (subop_i)
        2'd0: begin                 // clean
          wb_need_o = dirty_i;
          state_o   = L2_ST_S;
        end
        2'd1: begin                 // flush / clean-invalid
          wb_need_o = dirty_i;
          state_o   = L2_ST_I;
        end
        default: begin              // invalidate（含 wstrb[1:0]==3 的行级退化）
          wb_need_o = 1'b0;
          state_o   = L2_ST_I;
        end
      endcase
    end
  end

endmodule
