// openpif_rst_sync.sv — 异步置位、同步释放的复位同步器（`soc_integration.md` §3.1 SI-A3）
//
// 职责
//   把异步复位源同步到目标时钟域：复位**断言**与时钟无关（异步生效、无毛刺），
//   复位**释放**经 `STAGES` 级触发器移位后同步到 `clk_i`，消除释放沿的亚稳态。
//
// 极性
//   `ACTIVE_LOW=1`（缺省）：`rst_async_i` 低有效，`rst_sync_o` 低有效；
//   `ACTIVE_LOW=0`        ：`rst_async_i` 高有效，`rst_sync_o` 高有效。
//
// SCAN 旁路（手册 §5.5：scan 模式下同步寄存器被旁路，复位选择 `pad_yy_scan_rst_b`）
//   `SCAN_BYPASS=1` 且 `scan_mode_i=1` 时 `rst_sync_o = scan_rst_b_i`（低有效直通）；
//   功能模式 `scan_mode_i=0` 输出同步后的功能复位。门控放在同步器之后，扫描复位
//   不改变同步寄存器的行为，功能模式下 `scan_rst_b_i` 被完全忽略。
//   `SCAN_BYPASS=0` 时扫描端口不参与逻辑（`scan_mode_i`/`scan_rst_b_i` 可 tie 0）。
//
// 关键不变量
//   I-1 `STAGES>=1`；缺省 2（本仓集成口径），手册三级复位系统可配 `STAGES=3`。
//   I-2 复位断言不等待时钟；释放只发生在 `clk_i` 上升沿之后，级数 = `STAGES`。
//   I-3 同步链本身只由异步复位清零/置一，无组合反馈。
//
// @spec-ref inputs_docs/integration_manual_r2s1/integration_manual_r2s1.md §4.3、§5.5
//           （异步复位、同步释放；三级复位系统；scan 旁路）
module openpif_rst_sync #(
    parameter int   STAGES      = 2,
    parameter logic ACTIVE_LOW  = 1'b1,
    parameter logic SCAN_BYPASS = 1'b1
) (
    input  logic clk_i,
    input  logic rst_async_i,
    /* verilator lint_off UNUSEDSIGNAL */
    // 说明：SCAN_BYPASS=0 时两端口不参与逻辑（可 tie 0）。
    input  logic scan_mode_i,
    input  logic scan_rst_b_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic rst_sync_o
);

  generate
    if (ACTIVE_LOW) begin : g_active_low
      // 低有效：异步 negedge 清零，移位注入 1 释放
      (* ASYNC_REG = "true" *) logic [STAGES-1:0] sync_q;

      always_ff @(posedge clk_i or negedge rst_async_i) begin
        if (!rst_async_i) begin
          sync_q <= '0;
        end else begin
          sync_q <= (sync_q << 1) | {{(STAGES-1){1'b0}}, 1'b1};
        end
      end

      if (SCAN_BYPASS) begin : g_scan
        assign rst_sync_o = scan_mode_i ? scan_rst_b_i : sync_q[STAGES-1];
      end else begin : g_noscan
        assign rst_sync_o = sync_q[STAGES-1];
      end
    end else begin : g_active_high
      // 高有效：异步 posedge 置一，移位注入 0 释放
      (* ASYNC_REG = "true" *) logic [STAGES-1:0] sync_q;

      always_ff @(posedge clk_i or posedge rst_async_i) begin
        if (rst_async_i) begin
          sync_q <= '1;
        end else begin
          sync_q <= sync_q << 1;
        end
      end

      if (SCAN_BYPASS) begin : g_scan
        // 扫描复位 pad 固定低有效；高有效配置下反相以保持输出极性
        assign rst_sync_o = scan_mode_i ? ~scan_rst_b_i : sync_q[STAGES-1];
      end else begin : g_noscan
        assign rst_sync_o = sync_q[STAGES-1];
      end
    end
  endgenerate

endmodule
