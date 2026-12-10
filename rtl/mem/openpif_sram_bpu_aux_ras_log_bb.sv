// @@GENERATED_BANNER@@
// openpif_sram_bpu_aux_ras_log_bb.sv — RAS 撤销日志（8 × 42，8R / 12W，flop 阵列）
//
// 职责
//   记录每次 push 覆盖前的旧栈项，供重定向时逆序回放（bpu.md §5.5）。
//   项宽 42 bit = vld 1 + 栈索引 3 + 旧返回地址 38（VA[38:1]）。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口。日志有效位随条目存进本阵列，复位/清空走
//   `clr_*` 写 0（无复位阵列契约，logic_implementation_guideline.md §2）。
//
// 固定参数（与 sram_inventory.json 的 BPU_AUX_RAS_LOG 行一致）
//   DEPTH=8、WIDTH=42、RD_PORTS=8、WR_PORTS=12、**RDLAT=0**、整字写、无校验位。
//   12 个物理写口 = 4 个正常写（push 记录旧值）+ 8 个清除写（restore 清 8 个 vld）。
//
// 关键不变量
//   I-1 `wr_*`（0..3）是 push 记录写；`clr_*`（4..11）是 restore 的 vld 清除写，
//       数据恒为 0（vld=0；被清的条目下次 push 会整字重写）。两组在 RTL 中互斥。
//   I-2 8 个清除写必须在同一拍完成：RTL 的 restore 分支一次清 `k=0..7` 全部日志有效位；
//       因此写口是 12 而非表里的 4（4 只覆盖 push）。
//   I-3 `WR_BYPASS=0`：撤销读（8 口）看到的是本拍上升沿之前的内容。
//   I-4 同拍同址多写按写口编号大者胜（模型 I-4）；清除写编号更大。
//   I-5 `rd_en_i[p]=0` 时该口输出 0；撤销回放由 `log_vld`（读出的 bit41）筛选。
//
// @spec-ref spec/design/microarch/bpu.md §5.5（8 项日志、日志溢出后清栈重建）
// @spec-ref spec/ip/logic_implementation_guideline.md §6（阵列必须由 rtl/mem 生成并登记）
// @agent-caution 清除写之所以要 8 个口，是因为 vld 被打包进条目；若把 vld 留在
//   RTL flop（8 bit），本阵列可降到 39 bit/4W，但需同步改 inventory 与 RTL 字段布局。

module openpif_sram_bpu_aux_ras_log_bb (
    input  logic                  clk_i,
    // 读口（8）：撤销回放
    input  logic [7:0]            rd_en_i,
    input  logic [7:0][2:0]       rd_addr_i,       // clog2(8) = 3
    output logic [7:0][41:0]      rd_data_o,       // {vld, idx, addr}
    input  logic [7:0][41:0]      bit_flip_i,
    // 正常写口（4）：push 记录 {vld=1, idx, 旧地址}
    input  logic [3:0]            wr_en_i,
    input  logic [3:0][2:0]       wr_addr_i,
    input  logic [3:0][41:0]      wr_data_i,
    // 清除写口（8）：restore 清 vld（整字写 0）
    input  logic [7:0]            clr_en_i,
    input  logic [7:0][2:0]       clr_addr_i
);

  // ---- 单 flop 阵列：8 组合读 + 12 同步写 --------------------------------------
  // 清除写接模型写口 4..11，数据恒 0（vld=0）。
  // 本阵列无校验位：模型的 CHK_* 钩子按 CHK_MODE=0 留空。
  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_bb #(
        .DEPTH    (8),
        .WIDTH    (42),
        .RD_PORTS (8),
        .WR_PORTS (12),
        .RDLAT    (0),
        .MASK_GRAN(42),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_ras_log (
      .clk_i       (clk_i),
      .rd_en_i     (rd_en_i),
      .rd_addr_i   (rd_addr_i),
      .rd_data_o   (rd_data_o),
      .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出（PINCONNECTEMPTY 已豁免）
      .rd_chk_o    (),
      .rd_chk_err_o(),
      .rd_chk_err_i('0),
      .rd_flip_i   (bit_flip_i),
      .wr_en_i     ({clr_en_i, wr_en_i}),
      .wr_addr_i   ({clr_addr_i, wr_addr_i}),
      .wr_data_i   ({{8{42'd0}}, wr_data_i}),
      .wr_strb_i   ('1),
      .wr_chk_i    ('0)
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule
