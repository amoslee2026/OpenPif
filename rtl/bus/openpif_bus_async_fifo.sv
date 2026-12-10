// openpif_bus_async_fifo.sv — 总线时钟桥的单通道异步 FIFO（`l2_bus.md` §9.4）
//
// 职责
//   跨 CPU/SYS 域的 gray 指针异步 FIFO：写侧按 `wr_clk_i`，读侧按 `rd_clk_i`；两侧指针
//   跨域各经两级同步器。
//
// 命名约定（避免两个方向同步器混淆）
//   `rdp_wr_s1/s2`：读指针同步到写域（用于 full）
//   `wrp_rd_s1/s2`：写指针同步到读域（用于 empty）
//
// 关键不变量
//   I-1 写侧 `wr_valid_i && !full_o` 才写；读侧 `rd_valid` 由 `!empty_o` 给出，出队
//       由 `rd_ready_i` 握手完成。
//   I-2 DEPTH 必须是 2 的幂（指针回绕比较依赖该性质）。
//   I-3 复位：两域共用同一个时间点释放的 `rst_n`。
//
// @spec-ref spec/design/microarch/l2_bus.md §9.4（gray 指针 + 两级同步、深度 8）
module openpif_bus_async_fifo #(
    parameter int WIDTH = 72,
    parameter int DEPTH = 8
) (
    input  logic             wr_clk_i,
    input  logic             wr_rst_n_i,
    input  logic             wr_valid_i,
    output logic             full_o,
    input  logic [WIDTH-1:0] wr_data_i,
    input  logic             rd_clk_i,
    input  logic             rd_rst_n_i,
    output logic             empty_o,
    output logic [WIDTH-1:0] rd_data_o,
    input  logic             rd_ready_i
);

  localparam int AW = $clog2(DEPTH);

  logic [WIDTH-1:0] mem [0:DEPTH-1];

  logic [AW:0] wr_ptr_q, wr_gray_q;
  logic [AW:0] rd_ptr_q, rd_gray_q;

  logic [AW:0] rdp_wr_s1, rdp_wr_s2;   // 读指针 → 写域
  logic [AW:0] wrp_rd_s1, wrp_rd_s2;   // 写指针 → 读域

  function automatic logic [AW:0] bin2gray(input logic [AW:0] b);
    return b ^ (b >> 1);
  endfunction

  // ---- 写侧 --------------------------------------------------------------
  logic [AW:0] wr_bin_next;
  logic [AW:0] wr_gray_next;
  logic        wr_fire;

  assign wr_bin_next  = wr_ptr_q + (AW+1)'(1);
  assign wr_gray_next = bin2gray(wr_bin_next);
  assign wr_fire      = wr_valid_i && !full_o;
  // 满：当前写指针 == 读指针（高两位取反）；用当前指针（不是 next）才允许写满 DEPTH 项
  assign full_o       = (wr_gray_q == {~rdp_wr_s2[AW:AW-1], rdp_wr_s2[AW-2:0]});

  always_ff @(posedge wr_clk_i or negedge wr_rst_n_i) begin
    if (!wr_rst_n_i) begin
      wr_ptr_q  <= '0;
      wr_gray_q <= '0;
      rdp_wr_s1 <= '0;
      rdp_wr_s2 <= '0;
    end else begin
      if (wr_fire) begin
        mem[wr_ptr_q[AW-1:0]] <= wr_data_i;
        wr_ptr_q  <= wr_bin_next;
        wr_gray_q <= wr_gray_next;
      end
      rdp_wr_s1 <= rd_gray_q;
      rdp_wr_s2 <= rdp_wr_s1;
    end
  end

  // ---- 读侧 --------------------------------------------------------------
  logic [AW:0] rd_bin_next;
  logic [AW:0] rd_gray_next;

  assign rd_bin_next  = rd_ptr_q + (AW+1)'(1);
  assign rd_gray_next = bin2gray(rd_bin_next);
  assign empty_o      = (rd_gray_q == wrp_rd_s2);
  assign rd_data_o    = mem[rd_ptr_q[AW-1:0]];

  always_ff @(posedge rd_clk_i or negedge rd_rst_n_i) begin
    if (!rd_rst_n_i) begin
      rd_ptr_q  <= '0;
      rd_gray_q <= '0;
      wrp_rd_s1 <= '0;
      wrp_rd_s2 <= '0;
    end else begin
      if (!empty_o && rd_ready_i) begin
        rd_ptr_q  <= rd_bin_next;
        rd_gray_q <= rd_gray_next;
      end
      wrp_rd_s1 <= wr_gray_q;
      wrp_rd_s2 <= wrp_rd_s1;
    end
  end

endmodule
