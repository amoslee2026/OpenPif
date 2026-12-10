// openpif_issue_mem.sv — IQ 阵列适配层（薄包装 rtl/mem 的 IQ_ALU/MULDIV/BR/FP/MEM）
//
// 绑定
//   DEPTH=48 → openpif_sram_iq_alu（6W/4R，addr 6）  DEPTH=16 → openpif_sram_iq_muldiv（6W/1R，addr 4）
//   DEPTH=64 → openpif_sram_iq_br（6W/1R，addr 6）   DEPTH=40 → openpif_sram_iq_fp（6W/1R，addr 6）
//   DEPTH=96 → openpif_sram_iq_mem（6W/2R，addr 7）
//
// 适配端口固定为 6 写 + 4 读 + 7 位地址：分区只用前面的读口，未用读口输出 0。
// 只搬 203 b 表项，不解释字段；valid/ready 等活状态在 openpif_iq 的触发器里。
//
// @spec-ref spec/design/microarch/backend.md §3.2
// @spec-ref spec/design/guidelines/logic_implementation_guideline.md §6/§8
/* verilator lint_off DECLFILENAME */
// 适配端口固定 4 读；单读口分区只用 rd_addr_i[0]/rd_data_o[0]，其余位刻意不消费。
/* verilator lint_off UNUSEDSIGNAL */

module openpif_issue_arr #(
    parameter int DEPTH = 48
) (
    input  logic                   clk_i,
    input  logic [3:0][6:0]        rd_addr_i,
    output logic [3:0][202:0]      rd_data_o,
    input  logic [5:0]             wr_en_i,
    input  logic [5:0][6:0]        wr_addr_i,
    input  logic [5:0][202:0]      wr_data_i
);

  if (DEPTH == 48) begin : g_alu
    openpif_sram_iq_alu u_ram (
        .clk_i (clk_i),
        .rd_en_i ('1),
        .rd_addr_i ({rd_addr_i[3][5:0], rd_addr_i[2][5:0],
                     rd_addr_i[1][5:0], rd_addr_i[0][5:0]}),
        .rd_data_o (rd_data_o), .bit_flip_i ('0),
        .wr_en_i (wr_en_i),
        .wr_addr_i ({wr_addr_i[5][5:0], wr_addr_i[4][5:0], wr_addr_i[3][5:0],
                     wr_addr_i[2][5:0], wr_addr_i[1][5:0], wr_addr_i[0][5:0]}),
        .wr_data_i (wr_data_i)
    );
  end else if (DEPTH == 16) begin : g_muldiv
    logic [0:0][202:0] d0;
    openpif_sram_iq_muldiv u_ram (
        .clk_i (clk_i), .rd_en_i ('1), .rd_addr_i (rd_addr_i[0][3:0]),
        .rd_data_o (d0), .bit_flip_i ('0),
        .wr_en_i (wr_en_i),
        .wr_addr_i ({wr_addr_i[5][3:0], wr_addr_i[4][3:0], wr_addr_i[3][3:0],
                     wr_addr_i[2][3:0], wr_addr_i[1][3:0], wr_addr_i[0][3:0]}),
        .wr_data_i (wr_data_i)
    );
    assign rd_data_o = {203'd0, 203'd0, 203'd0, d0[0]};
  end else if (DEPTH == 64) begin : g_br
    logic [0:0][202:0] d0;
    openpif_sram_iq_br u_ram (
        .clk_i (clk_i), .rd_en_i ('1), .rd_addr_i (rd_addr_i[0][5:0]),
        .rd_data_o (d0), .bit_flip_i ('0),
        .wr_en_i (wr_en_i),
        .wr_addr_i ({wr_addr_i[5][5:0], wr_addr_i[4][5:0], wr_addr_i[3][5:0],
                     wr_addr_i[2][5:0], wr_addr_i[1][5:0], wr_addr_i[0][5:0]}),
        .wr_data_i (wr_data_i)
    );
    assign rd_data_o = {203'd0, 203'd0, 203'd0, d0[0]};
  end else if (DEPTH == 40) begin : g_fp
    logic [0:0][202:0] d0;
    openpif_sram_iq_fp u_ram (
        .clk_i (clk_i), .rd_en_i ('1), .rd_addr_i (rd_addr_i[0][5:0]),
        .rd_data_o (d0), .bit_flip_i ('0),
        .wr_en_i (wr_en_i),
        .wr_addr_i ({wr_addr_i[5][5:0], wr_addr_i[4][5:0], wr_addr_i[3][5:0],
                     wr_addr_i[2][5:0], wr_addr_i[1][5:0], wr_addr_i[0][5:0]}),
        .wr_data_i (wr_data_i)
    );
    assign rd_data_o = {203'd0, 203'd0, 203'd0, d0[0]};
  end else begin : g_mem
    logic [1:0][202:0] d01;
    openpif_sram_iq_mem u_ram (
        .clk_i (clk_i), .rd_en_i ('1),
        .rd_addr_i ({rd_addr_i[1][6:0], rd_addr_i[0][6:0]}),
        .rd_data_o (d01), .bit_flip_i ('0),
        .wr_en_i (wr_en_i), .wr_addr_i (wr_addr_i), .wr_data_i (wr_data_i)
    );
    assign rd_data_o = {203'd0, 203'd0, d01[1], d01[0]};
  end

endmodule

/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on DECLFILENAME */
