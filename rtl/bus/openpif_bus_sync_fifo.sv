// openpif_bus_sync_fifo.sv — clk_en 采样模式的单通道同步 FIFO（`l2_bus.md` §9.4）
//
// 职责
//   单时钟（`clk_i`）FIFO：写/读各自带一个 tick 使能，只有 tick 有效的拍才推进。
//   用于 CPU/SYS 同步整数分频场景：SYS 侧逻辑在 `pll_cpu_clk` 上以 `clk_en` 作
//   使能（手册 §5.3），无需 gray 指针异步 FIFO。
//
// 语义
//   · 写：`wr_valid_i && wr_ready_o && wr_tick_i` 入队；
//   · 读：`rd_valid_o && rd_ready_i && rd_tick_i` 出队；
//   · `rd_data_o` 为队首直读（first-word fall-through），非 tick 拍保持稳定；
//   · `wr_ready_o = !full`，`rd_valid_o = !empty`，均为组合状态。
//
// 关键不变量
//   I-1 `DEPTH` 必须是 2 的幂（指针回绕用）。
//   I-2 写/读同一拍命中不同槽（满时写被 `wr_ready_o` 禁止）。
//   I-3 复位同步清零指针与计数，不做跨域同步。
//
// @spec-ref spec/design/microarch/l2_bus.md §9.4、§13.3
module openpif_bus_sync_fifo #(
    parameter int WIDTH = 72,
    parameter int DEPTH = 8
) (
    input  logic             clk_i,
    input  logic             rst_n_i,
    // ---- 写侧 --------------------------------------------------------------
    input  logic             wr_valid_i,
    output logic             wr_ready_o,
    input  logic [WIDTH-1:0] wr_data_i,
    input  logic             wr_tick_i,
    // ---- 读侧 --------------------------------------------------------------
    output logic             rd_valid_o,
    input  logic             rd_ready_i,
    output logic [WIDTH-1:0] rd_data_o,
    input  logic             rd_tick_i
);

  localparam int AW = $clog2(DEPTH);

  logic [WIDTH-1:0] mem [0:DEPTH-1];
  logic [AW-1:0]    wr_ptr_q, rd_ptr_q;
  logic [AW:0]      count_q;

  logic wr_fire, rd_fire;

  assign wr_ready_o = (count_q != (AW + 1)'(DEPTH));
  assign rd_valid_o = (count_q != '0);
  assign rd_data_o  = mem[rd_ptr_q];

  assign wr_fire = wr_valid_i && wr_ready_o && wr_tick_i;
  assign rd_fire = rd_valid_o && rd_ready_i && rd_tick_i;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      wr_ptr_q <= '0;
      rd_ptr_q <= '0;
      count_q  <= '0;
    end else begin
      if (wr_fire) begin
        mem[wr_ptr_q] <= wr_data_i;
        wr_ptr_q      <= wr_ptr_q + 1'b1;
      end
      if (rd_fire) begin
        rd_ptr_q <= rd_ptr_q + 1'b1;
      end
      case ({wr_fire, rd_fire})
        2'b10:   count_q <= count_q + 1'b1;
        2'b01:   count_q <= count_q - 1'b1;
        default: count_q <= count_q;
      endcase
    end
  end

endmodule
