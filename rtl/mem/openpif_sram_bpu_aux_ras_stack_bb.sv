// @@GENERATED_BANNER@@
// openpif_sram_bpu_aux_ras_stack_bb.sv — RAS 返回地址栈（32 × 38，4R / 12W，flop 阵列）
//
// 职责
//   保存 32 层返回地址（VA[38:1]），F1 四块各查一次"本块动作之前"的栈顶
//   （bpu.md §5.5）；同拍最多 4 次 push，重定向恢复时另做最多 8 次撤销回放。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口。栈内容不复位，`ptr`/`ovf` 在
//   `openpif_ras` 内复位并由 valid 语义保证只读已 push 的项。
//
// 固定参数（与 sram_inventory.json 的 BPU_AUX_RAS_STACK 行一致）
//   DEPTH=32、WIDTH=38、RD_PORTS=4、WR_PORTS=12、**RDLAT=0**（F1 同拍出数）、
//   整字写、无校验位。12 个物理写口 = 4 个正常写（push / 恢复写）
//   + 8 个撤销写（重定向回放被覆盖的旧栈项）。
//
// 关键不变量
//   I-1 `wr_*`（0..3）是正常上下文写，`undo_*`（4..11）是撤销写；两组在 RTL 中
//       互斥（restore 分支优先，正常写被屏蔽），不得同拍对同址同时有效。
//   I-2 同拍同址多写按写口编号大者胜（模型 I-4）；撤销写编号更大，满足
//       "恢复覆盖同拍正常写"的优先级。
//   I-3 `WR_BYPASS=0`：`rd_data_o` 反映本拍上升沿之前的内容，与 RTL 的
//       `o_top` 组合读一致。
//   I-4 `rd_en_i[p]=0` 时该口输出 0；`ptr==0` 时上层输出 0，不依赖本层屏蔽。
//
// @spec-ref spec/design/microarch/bpu.md §5.5（RAS push/pop、撤销日志、溢出）
// @spec-ref spec/ip/logic_implementation_guideline.md §6（阵列必须由 rtl/mem 生成并登记）
// @agent-caution 4 读口 + 12 写口是触发器阵列的成本主体；任何把 undo 改成
//   多拍回放的方案都会破坏 bpu.md §5.5 的"重定向后 1 拍恢复"。

module openpif_sram_bpu_aux_ras_stack_bb (
    input  logic                  clk_i,
    // 读口（4）：F1 四块各查栈顶
    input  logic [3:0]            rd_en_i,
    input  logic [3:0][4:0]       rd_addr_i,       // clog2(32) = 5
    output logic [3:0][37:0]      rd_data_o,
    input  logic [3:0][37:0]      bit_flip_i,
    // 正常写口（4）：push / 恢复写
    input  logic [3:0]            wr_en_i,
    input  logic [3:0][4:0]       wr_addr_i,
    input  logic [3:0][37:0]      wr_data_i,
    // 撤销写口（8）：重定向回放被覆盖的旧栈项（restore 拍使用）
    input  logic [7:0]            undo_en_i,
    input  logic [7:0][4:0]       undo_addr_i,
    input  logic [7:0][37:0]      undo_data_i
);

  // ---- 单 flop 阵列：4 组合读 + 12 同步写 --------------------------------------
  // 撤销写接模型写口 4..11（编号更大，同址时胜出）。
  // 本阵列无校验位：模型的 CHK_* 钩子按 CHK_MODE=0 留空。
  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_bb #(
        .DEPTH    (32),
        .WIDTH    (38),
        .RD_PORTS (4),
        .WR_PORTS (12),
        .RDLAT    (0),
        .MASK_GRAN(38),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_ras_stack (
      .clk_i       (clk_i),
      .rd_en_i     (rd_en_i),
      .rd_addr_i   (rd_addr_i),
      .rd_data_o   (rd_data_o),
      .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出（PINCONNECTEMPTY 已豁免）
      .rd_chk_o    (),
      .rd_chk_err_o(),
      .rd_chk_err_i('0),
      .rd_flip_i   (bit_flip_i),
      .wr_en_i     ({undo_en_i, wr_en_i}),
      .wr_addr_i   ({undo_addr_i, wr_addr_i}),
      .wr_data_i   ({undo_data_i, wr_data_i}),
      .wr_strb_i   ('1),
      .wr_chk_i    ('0)
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule
