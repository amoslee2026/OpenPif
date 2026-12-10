// @@GENERATED_BANNER@@
// openpif_sram_bpu_aux_fastjump_bb.sv — 快跳转表（4 项 × 77 bit，flop 阵列）
//
// 职责
//   保存最近 4 个已解析的跳转目标（bpu.md §5.6）：F1 用 blk_pc 全相联比较，
//   命中即给出 off/target，节省一次 BTB 访问。项宽 77 bit = vld 1 +
//   blk_pc 35（VA[38:4]）+ off 3 + target 38（VA[38:1]），字段与
//   `rtl/bpu/openpif_fastjump.sv` 的 TW=VA_W-4 / DW=VA_W-1 一致。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口。无效化（fence.i / satp 写）与项有效位由
//   `openpif_fastjump` 的 vld 语义处理：清空只能通过写 vld=0 的条目完成
//   （logic_implementation_guideline.md §2 的无复位阵列契约）。
//
// 固定参数（与 sram_inventory.json 的 BPU_AUX_FASTJUMP 行一致）
//   DEPTH=4、WIDTH=77、RD_PORTS=4、WR_PORTS=2、**RDLAT=0**（F1 同拍出数）、
//   整字写、无校验位。
//
// 关键不变量
//   I-1 一次逻辑读返回全部 4 项：4 个物理读口的地址在本包装内钉死 0..3，
//       故 `rd_en_i` 是标量广播，`rd_data_o[e]` 恒为第 e 项。
//   I-2 写口 2 个，对应同拍两条 taken 分支的训练写；同址同拍按编号大者胜（模型 I-4），
//       fastjump 的替换逻辑保证两槽索引不同。
//   I-3 读优先于同拍写：`WR_BYPASS=0`，同拍写入的新值下一拍才可见（F1 读到旧值
//       等价于"本拍命中不含刚训练项"，与 RTL 的时序一致）。
//   I-4 `rd_en_i=0` 时 4 项输出全 0；`o_hit` 由上层与 vld 位共同屏蔽。
//
// @spec-ref spec/design/microarch/bpu.md §5.6（快跳转表）、§2.3（项宽账目）
// @spec-ref spec/ip/logic_implementation_guideline.md §6（阵列必须由 rtl/mem 生成并登记）
// @agent-caution 4 读口在本层只是把 4 项一次性搬出；若改成 1 读口串行，F1 全相联
//   比较会多拍，必须同步改 bpu.md §5.6 的零气泡论证。

module openpif_sram_bpu_aux_fastjump_bb (
    input  logic                  clk_i,
    // 逻辑读：1 次返回全部 4 项（物理 4 个读口地址钉死 0..3）
    input  logic                  rd_en_i,
    output logic [3:0][76:0]      rd_data_o,
    input  logic [3:0][76:0]      bit_flip_i,
    // 写口（2）：同拍两条 taken 分支的训练写
    input  logic [1:0]            wr_en_i,
    input  logic [1:0][1:0]       wr_addr_i,       // 2 bit 项索引
    input  logic [1:0][76:0]      wr_data_i
);

  // ---- 单 flop 阵列：4 个读口各钉住一项，2 个同步写口 -------------------------
  // 本阵列无校验位：模型的 CHK_* 钩子按 CHK_MODE=0 留空。
  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_bb #(
        .DEPTH    (4),
        .WIDTH    (77),
        .RD_PORTS (4),
        .WR_PORTS (2),
        .RDLAT    (0),
        .MASK_GRAN(77),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_fastjump (
      .clk_i       (clk_i),
      .rd_en_i     ({4{rd_en_i}}),
      .rd_addr_i   ({2'd3, 2'd2, 2'd1, 2'd0}),
      .rd_data_o   (rd_data_o),
      .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出（PINCONNECTEMPTY 已豁免）
      .rd_chk_o    (),
      .rd_chk_err_o(),
      .rd_chk_err_i('0),
      .rd_flip_i   (bit_flip_i),
      .wr_en_i     (wr_en_i),
      .wr_addr_i   (wr_addr_i),
      .wr_data_i   (wr_data_i),
      .wr_strb_i   ('1),
      .wr_chk_i    ('0)
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule
