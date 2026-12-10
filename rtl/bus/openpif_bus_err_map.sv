// openpif_bus_err_map.sv — 总线响应 → 内部错误语义（`l2_bus.md` §10）
//
// 职责
//   * 读 refill：`SLVERR/DECERR` → `refill_err_o` + `err_code_o`（不分配行，L1D 报
//     load/instruction access fault）；
//   * 预取读错误：只计 PMU（`pf_err_o`），不影响架构状态；
//   * 写回 / CMO 写错误：`wb_err_o` / `cmo_err_o` 脉冲，忽略响应（手册表 11.4）；
//   * exclusive 读 `EXOKAY/OKAY`：`excl_ok_o`（LR 成功语义）。
//
// 时钟 / 复位
//   纯组合；脉冲的「一拍」语义由调用方在 RESP 级寄存。
//
// @spec-ref spec/design/microarch/l2_bus.md §10（错误响应与 mcause 映射）
module openpif_bus_err_map
  import openpif_bus_pkg::*;
(
    input  logic [3:0]  r_resp_i,
    input  logic [1:0]  b_resp_i,
    // 事务类别（由 tracker 随响应给出）
    input  logic        r_is_refill_i,
    input  logic        r_is_prefetch_i,
    input  logic        r_is_excl_i,
    input  logic        b_is_writeback_i,
    input  logic        b_is_cmo_i,
    output logic [1:0]  err_code_o,      // 0=OK 1=SLVERR 2=DECERR
    output logic        refill_err_o,
    output logic        pf_err_o,
    output logic        wb_err_o,
    output logic        cmo_err_o,
    output logic        excl_ok_o
);


  logic [1:0] r_code;
  logic [1:0] b_code;

  assign r_code = bus_err_code(bus_decode_rresp(r_resp_i));
  assign b_code = bus_err_code(bus_decode_bresp(b_resp_i));

  assign refill_err_o = r_is_refill_i && (r_code != 2'd0);
  assign pf_err_o     = r_is_prefetch_i && (r_code != 2'd0);
  assign excl_ok_o    = r_is_excl_i && (bus_decode_rresp(r_resp_i) == BUS_EXOKAY);
  assign wb_err_o     = b_is_writeback_i && (b_code != 2'd0);
  assign cmo_err_o    = b_is_cmo_i && (b_code != 2'd0);

  assign err_code_o   = r_is_prefetch_i ? 2'd0 : r_code;

endmodule
