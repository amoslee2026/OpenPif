// openpif_prf.sv — 物理寄存器堆包装（int 288×64 / fp 160×64，读旧值）
//
// 职责
//   作为 `I2` 读口与 `M1` 写口的唯一访问点，包装 `rtl/mem` 的两个生成阵列：
//     - int：`openpif_sram_prf_int`（288×64，**18 个 64-bit 读口 = 9 个双源读组**：
//       rp0–rp7 为标量 8 组（rp7.s0 = P5 的整数源 I-10d、rp7.s1 = P4 第三源；
//       末组 s1 空置），rp8 = 向量 `.vx` 的 GPR 标量源（只选 s0）；
//       8 个写口：w0–w3 ALU、w4 MUL/DIV、w5 LSU ∪ FPU 整数目的（I-10b）、w6/w7 预留）；
//     - fp ：`openpif_sram_prf_fp`（160×64，2 读口 / 2 写口）。
//   本层只做端口映射、`x0`（preg 0）零寄存器语义与旁路总线导出，不再生成阵列。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口——阵列项有效性由 rename/freelist 的 valid 语义
//   屏蔽，数据通路 flop 不复位（logic_implementation_guideline.md §2）。
//
// 关键不变量
//   - I-1 读旧值：同拍同 preg 写后读返回**旧值**（阵列 `WR_BYPASS=0`）。IQ 的
//     ready 位是寄存的，消费者至少在生产者写回后一拍才发射；而同一 uop 的
//     `src_preg == dst_preg` 是合法情形（同组 WAW 旁路复用 dst_preg），此时写
//     优先读会把读口接成该 uop 自己的 ALU 结果 → 自反组合环（Verilator
//     DIDNOTCONVERGE）。多写口同址仍按写口编号大者胜，在时钟沿落盘。
//   - I-2 preg 0 是架构零寄存器：写使能被抑制（不写入阵列），读数据强制 0
//     （不依赖阵列初值，首拍即有确定值）。fp 无零寄存器语义，原样透传。
//   - I-3 读口未选通（`rd_en=0`）时输出 0（阵列 RDLAT=0 契约）。
//   - I-4 旁路端口（`bypass_*`）导出**本拍有效 int 写总线**（已抑制 x0 写），
//     供 I2 bypass 网络按 8 源 mux 比较（backend.md §4）；它是同拍前递的**唯一**
//     来源（阵列读旧值），上层把"写口命中"与 `e1_res` 直通排出统一优先级。
//   - I-5 整字写；flush 用 `wr_en=0` 取消写，不做部分写。
//
// @spec-ref spec/design/microarch/backend.md §4（PRF 读口/bypass：8 标量组 + 向量组，8 写口）
// @spec-ref spec/design/microarch/backend.md §10（写 x0 抑制）
//            注：同拍读写同 preg 返回**旧值**（读旧值），spec 侧待同步。
// @spec-ref spec/design/microarch/backend.md §3（PRF 288×64 / 160×64）
// @spec-ref rtl/mem/README.md（阵列二分：必须走 rtl/mem wrapper）
// @spec-invariant `wr_addr_i[k] == 0` 的写被静默丢弃，不产生断言/异常。
// @agent-caution fp 阵列只有 2 个物理读口（`PRF_FP_ENTRIES=160` 的 2R2W 生成物），
//   与 backend.md §4 的"2 个双源读组"（4 读）不一致：本层按阵列暴露 2 个读口，
//   双源 fp 操作由 `issue_sel` 在 `fp0`/`fp1` 两组间复用这两口。换真宏时必须
//   先改 `sram_inventory.json` 的口数，不能在本层私加阵列副本。

module openpif_prf import openpif_params_pkg::*, openpif_exec_pkg::*; #(
    // 读组数 = **物理**口径（`PRF_RD_GROUPS_TOTAL` = 9：rp0..rp7 标量组 +
    // rp8 = 向量 `.vx` 的 GPR 标量源，仍按「双源组」映射 p = 2g+s、只用 s0）。
    // 默认即物理 18 口，与生成阵列 `openpif_sram_prf_int`（inventory `ports.r=18`）
    // 逐位对齐；V=0 构建里 rp8 由 `exec_top` 恒驱 0（常量折叠，无截断/未用位）。
    parameter int RD_GROUPS = openpif_exec_pkg::PRF_RD_GROUPS_TOTAL
) (
    input  logic                                        clk_i,

    // ---- I2 读：RD_GROUPS 个双源读组 ---------------------------------------
    input  logic [RD_GROUPS-1:0]                    rd_en_i,
    input  logic [RD_GROUPS-1:0][1:0][PREG_W-1:0]   rd_addr_i,
    output logic [RD_GROUPS-1:0][1:0][63:0]         rd_data_o /*verilator split_var*/,

    // ---- M1 写：8 个 int 写口 ---------------------------------------------
    input  logic [PRF_INT_WR_PORTS-1:0]                 wr_en_i,
    input  logic [PRF_INT_WR_PORTS-1:0][PREG_W-1:0]     wr_addr_i,
    input  logic [PRF_INT_WR_PORTS-1:0][63:0]           wr_data_i,

    // ---- 旁路端口：本拍有效 int 写总线（x0 写已抑制）-----------------------
    output logic [PRF_INT_WR_PORTS-1:0]                 bypass_valid_o,
    output logic [PRF_INT_WR_PORTS-1:0][PREG_W-1:0]     bypass_preg_o,
    output logic [PRF_INT_WR_PORTS-1:0][63:0]           bypass_data_o,

    // ---- fp：2 读 / 2 写 ---------------------------------------------------
    input  logic [PRF_FP_RD_PORTS-1:0]                  fp_rd_en_i,
    input  logic [PRF_FP_RD_PORTS-1:0][FP_PREG_W-1:0]   fp_rd_addr_i,
    output logic [PRF_FP_RD_PORTS-1:0][63:0]            fp_rd_data_o,
    input  logic [PRF_FP_WR_PORTS-1:0]                  fp_wr_en_i,
    input  logic [PRF_FP_WR_PORTS-1:0][FP_PREG_W-1:0]   fp_wr_addr_i,
    input  logic [PRF_FP_WR_PORTS-1:0][63:0]            fp_wr_data_i,
    output logic [PRF_FP_WR_PORTS-1:0]                  fp_bypass_valid_o,
    output logic [PRF_FP_WR_PORTS-1:0][FP_PREG_W-1:0]   fp_bypass_preg_o,
    output logic [PRF_FP_WR_PORTS-1:0][63:0]            fp_bypass_data_o
);

  localparam logic [PREG_W-1:0] INT_ZERO_PREG = '0;

  // ---- 阵列端口 ----------------------------------------------------------
  localparam int RD_PORTS_C = 2*RD_GROUPS;
  logic [RD_PORTS_C-1:0]              int_rd_en;
  logic [RD_PORTS_C-1:0][PREG_W-1:0]  int_rd_addr;
  logic [RD_PORTS_C-1:0][63:0]        int_rd_data;
  logic [PRF_INT_WR_PORTS-1:0]              int_wr_en;
  logic [PRF_INT_WR_PORTS-1:0][PREG_W-1:0]  int_wr_addr;
  logic [PRF_INT_WR_PORTS-1:0][63:0]        int_wr_data;

  logic [PRF_FP_RD_PORTS-1:0][63:0]         fp_rd_data;

  // ---- int 读组展开：物理口 p = 2*g + s ---------------------------------
  always_comb begin
    int_rd_en   = '0;
    int_rd_addr = '0;
    for (int g = 0; g < RD_GROUPS; g++) begin
      for (int s = 0; s < 2; s++) begin
        int_rd_en[2*g+s]   = rd_en_i[g];
        int_rd_addr[2*g+s] = rd_addr_i[g][s];
      end
    end
  end

  // ---- int 写：x0 写抑制 -------------------------------------------------
  always_comb begin
    int_wr_en   = '0;
    int_wr_addr = '0;
    int_wr_data = '0;
    for (int w = 0; w < PRF_INT_WR_PORTS; w++) begin
      int_wr_en[w]   = wr_en_i[w] && (wr_addr_i[w] != INT_ZERO_PREG);
      int_wr_addr[w] = wr_addr_i[w];
      int_wr_data[w] = wr_data_i[w];
    end
  end

  // ---- I-187（SIM）：写口契约检查 ----------------------------------------
  //  ① `wr_en=1 && wr_addr=0` 是**契约内的静默丢弃**（模块头 @spec-invariant），
  //     这里只**计数**（`prf_mask_cnt`），用来证明掩盖层存在且被用到过；不断言。
  //  ② `wr_en=1` 且 `wr_addr` 未知 ⇒ **真 X 进了写口** ⇒ FAIL（不是未初始化槽的伪影）。
  //     `t=0` 的 X 由 `$isunknown` 限定自动跳过（PRF 无复位端口）。
`ifndef SYNTHESIS
  // `$isunknown` 限定已排除 t=0 的 X，故计数无需额外的上电门控（PRF 无复位端口）。
  longint unsigned prf_mask_cnt;
  always_ff @(posedge clk_i) begin
    for (int w = 0; w < PRF_INT_WR_PORTS; w++)
      if (!$isunknown({wr_en_i[w], wr_addr_i[w]}) && wr_en_i[w] && (wr_addr_i[w] == INT_ZERO_PREG))
        prf_mask_cnt <= prf_mask_cnt + 1;
  end
  always_comb begin
    for (int w = 0; w < PRF_INT_WR_PORTS; w++) begin
      assert (!$isunknown(wr_addr_i[w]) || (wr_en_i[w] !== 1'b1))
        else $error("prf: int write port %0d wr_addr is X while wr_en=1 (real X propagation)", w);
    end
  end
`endif

  // ---- int 读数据：x0 强制 0（不依赖阵列初值）----------------------------
  always_comb begin
    rd_data_o = '0;
    for (int g = 0; g < RD_GROUPS; g++) begin
      for (int s = 0; s < 2; s++) begin
        rd_data_o[g][s] = (rd_addr_i[g][s] == INT_ZERO_PREG)
                          ? 64'd0 : int_rd_data[2*g+s];
      end
    end
  end

  // ---- 旁路端口：有效写总线（已含 x0 抑制）-------------------------------
  always_comb begin
    bypass_valid_o = '0;
    bypass_preg_o  = '0;
    bypass_data_o  = '0;
    for (int w = 0; w < PRF_INT_WR_PORTS; w++) begin
      bypass_valid_o[w] = int_wr_en[w];
      bypass_preg_o[w]  = int_wr_addr[w];
      bypass_data_o[w]  = int_wr_data[w];
    end
  end

  // ---- 阵列例化（flop 阵列，RDLAT=0 同拍出数）----------------------------
  openpif_sram_prf_int u_prf_int (
      .clk_i       (clk_i),
      .rd_en_i     (int_rd_en),
      .rd_addr_i   (int_rd_addr),
      .rd_data_o   (int_rd_data),
      .bit_flip_i  ('0),
      .wr_en_i     (int_wr_en),
      .wr_addr_i   (int_wr_addr),
      .wr_data_i   (int_wr_data)
  );

  openpif_sram_prf_fp u_prf_fp (
      .clk_i       (clk_i),
      .rd_en_i     (fp_rd_en_i),
      .rd_addr_i   (fp_rd_addr_i),
      .rd_data_o   (fp_rd_data),
      .bit_flip_i  ('0),
      .wr_en_i     (fp_wr_en_i),
      .wr_addr_i   (fp_wr_addr_i),
      .wr_data_i   (fp_wr_data_i)
  );

  assign fp_rd_data_o = fp_rd_data;

  // fp 没有架构零寄存器：旁路端口就是写总线本身。
  assign fp_bypass_valid_o = fp_wr_en_i;
  assign fp_bypass_preg_o  = fp_wr_addr_i;
  assign fp_bypass_data_o  = fp_wr_data_i;

endmodule
