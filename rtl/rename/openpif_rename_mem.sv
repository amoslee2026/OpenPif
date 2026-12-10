// openpif_rename_mem.sv — rename/dispatch 的阵列适配层（薄包装 rtl/mem wrapper）
//
// 每个模块只做端口形状转换：block 侧始终是本文件的端口，阵列来自 `rtl/mem`
// 的生成物（sim + `_bb` 双视图，RDLAT=0，无复位口）。换 vendor 宏时只改 `rtl/mem`。
//
// 绑定关系
//   openpif_rename_arr_rat    → openpif_sram_rat_int（32×9，12R + all + 32W）/
//                               openpif_sram_rat_fp（32×9，18R + all + 32W，第 3 源 = FMA 的 rs3）
//   openpif_rename_arr_am_rat → openpif_sram_rat_int / _rat_fp 的第二实例（am_rat；6W + all 读）
//   openpif_rename_arr_ckpt   → openpif_sram_rat_ckpt（4×611，1R/1W）
//   openpif_rename_arr_fl     → openpif_sram_fl_int（288×9）/ openpif_sram_fl_fp（160×9）
//   ROB 不再经适配器：openpif_rob 直接例化 openpif_sram_rob 的 8 个 bank 端口。
//
// 无复位口 ⇒ 初始值由使用方写入：RAT/am_rat 的恒等映射由 openpif_rat 的 init FSM
// 用 32 写口两拍灌入；freelist 的 {32..DEPTH-1} 初值由 openpif_freelist 的 init FSM
// 以 6 项/拍灌入（48 / 27 拍，只在复位释放后发生一次，期间 dispatch stall）。
//
// @spec-ref spec/design/microarch/rename_dispatch.md §3
// @spec-ref spec/design/guidelines/logic_implementation_guideline.md §6/§8（阵列只来自 rtl/mem）
/* verilator lint_off DECLFILENAME */  // 适配层按用途分组：一个文件多个 arr_* 模块

// ---------------------------------------------------------------------------
// 投机 RAT 阵列：12 组合读 + 32 项 tap + 32 同步写。
// ---------------------------------------------------------------------------
module openpif_rename_arr_rat #(
    parameter bit IS_FP = 1'b0,
    // 读口数必须与目标阵列一致：int 12（6 lane × 2 源）、fp 18（6 lane × 3 源）
    parameter int RD_N  = 12
) (
    input  logic                        clk_i,
    input  logic [RD_N-1:0][4:0]        rd_addr_i,
    output logic [RD_N-1:0][8:0]        rd_data_o,
    output logic [31:0][8:0]            all_o,
    input  logic [31:0]                 wr_en_i,
    input  logic [31:0][4:0]            wr_addr_i,
    input  logic [31:0][8:0]            wr_data_i
);

  if (IS_FP) begin : g_fp
    openpif_sram_rat_fp u_ram (
        .clk_i (clk_i),
        .rd_en_i ('1), .rd_addr_i (rd_addr_i), .rd_data_o (rd_data_o),
        .bit_flip_i ('0), .all_o (all_o),
        .wr_en_i (wr_en_i), .wr_addr_i (wr_addr_i), .wr_data_i (wr_data_i)
    );
  end else begin : g_int
    openpif_sram_rat_int u_ram (
        .clk_i (clk_i),
        .rd_en_i ('1), .rd_addr_i (rd_addr_i), .rd_data_o (rd_data_o),
        .bit_flip_i ('0), .all_o (all_o),
        .wr_en_i (wr_en_i), .wr_addr_i (wr_addr_i), .wr_data_i (wr_data_i)
    );
  end

endmodule

// ---------------------------------------------------------------------------
// am_rat：只由退休写（≤ 2*CORE_WIDTH 口），重建时 32 项并行读。复用 RAT 阵列的 32W/all 结构。
// ---------------------------------------------------------------------------
module openpif_rename_arr_am_rat #(
    parameter bit IS_FP = 1'b0,
    // 阵列读口数必须与 RAT 实例一致（wrapper 的 rd_data_o 端口宽度）
    parameter int RD_N  = 12
) (
    input  logic                        clk_i,
    input  logic [31:0]                 wr_en_i,
    input  logic [31:0][4:0]            wr_addr_i,
    input  logic [31:0][8:0]            wr_data_i,
    output logic [31:0][8:0]            all_o
);

  if (IS_FP) begin : g_fp
    logic [RD_N-1:0][8:0] rd_unused;
    openpif_sram_rat_fp u_ram (
        .clk_i (clk_i),
        .rd_en_i ('0), .rd_addr_i ('0), .rd_data_o (rd_unused),
        .bit_flip_i ('0), .all_o (all_o),
        .wr_en_i (wr_en_i), .wr_addr_i (wr_addr_i), .wr_data_i (wr_data_i)
    );
  end else begin : g_int
    logic [RD_N-1:0][8:0] rd_unused;
    openpif_sram_rat_int u_ram (
        .clk_i (clk_i),
        .rd_en_i ('0), .rd_addr_i ('0), .rd_data_o (rd_unused),
        .bit_flip_i ('0), .all_o (all_o),
        .wr_en_i (wr_en_i), .wr_addr_i (wr_addr_i), .wr_data_i (wr_data_i)
    );
  end

endmodule

// ---------------------------------------------------------------------------
// checkpoint 快照阵列：4 × 611 bit，1R/1W。
// ---------------------------------------------------------------------------
module openpif_rename_arr_ckpt
  import openpif_params_pkg::*;
(
    input  logic                        clk_i,
    input  logic [BR_ID_W-1:0]          wr_id_i,
    input  logic                        wr_en_i,
    input  logic [610:0]                wr_data_i,
    input  logic [BR_ID_W-1:0]          rd_id_i,
    output logic [610:0]                rd_data_o
);

  openpif_sram_rat_ckpt u_ram (
      .clk_i (clk_i),
      .rd_en_i (1'b1), .rd_addr_i (rd_id_i), .rd_data_o (rd_data_o), .bit_flip_i ('0),
      .wr_en_i (wr_en_i), .wr_addr_i (wr_id_i), .wr_data_i (wr_data_i)
  );

endmodule

// ---------------------------------------------------------------------------
// FIFO freelist 阵列：CORE_WIDTH 组合读（pop）+ CORE_WIDTH 同步写（push）。
// ---------------------------------------------------------------------------
module openpif_rename_arr_fl
  import openpif_params_pkg::*;
#(
    parameter int DEPTH = 288
) (
    input  logic                        clk_i,
    input  logic [CORE_WIDTH-1:0][8:0]  rd_addr_i,
    output logic [CORE_WIDTH-1:0][8:0]  rd_data_o,
    input  logic [CORE_WIDTH-1:0]       wr_en_i,
    input  logic [CORE_WIDTH-1:0][8:0]  wr_addr_i,
    input  logic [CORE_WIDTH-1:0][8:0]  wr_data_i
);

  if (DEPTH == 288) begin : g_int
    openpif_sram_fl_int u_ram (
        .clk_i (clk_i),
        .rd_en_i ('1), .rd_addr_i (rd_addr_i), .rd_data_o (rd_data_o), .bit_flip_i ('0),
        .wr_en_i (wr_en_i), .wr_addr_i (wr_addr_i), .wr_data_i (wr_data_i)
    );
  end else begin : g_fp
    logic [CORE_WIDTH-1:0][7:0] rd_addr_fp, wr_addr_fp;
    always_comb begin
      for (int i = 0; i < CORE_WIDTH; i++) begin
        rd_addr_fp[i] = rd_addr_i[i][7:0];
        wr_addr_fp[i] = wr_addr_i[i][7:0];
      end
    end
    openpif_sram_fl_fp u_ram (
        .clk_i (clk_i),
        .rd_en_i ('1), .rd_addr_i (rd_addr_fp), .rd_data_o (rd_data_o), .bit_flip_i ('0),
        .wr_en_i (wr_en_i), .wr_addr_i (wr_addr_fp), .wr_data_i (wr_data_i)
    );
  end

endmodule

/* verilator lint_on DECLFILENAME */
