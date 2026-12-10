// @@GENERATED_BANNER@@
// openpif_sram_rat_fp_bb.sv — 浮点投机 RAT（32 × 9 bit，18R + 32 项直通 tap / 32W，flop 阵列）
//
// 职责
//   32 个架构浮点寄存器 → 物理寄存器号（`PREG_W=9`）的投机映射。int 域是独立阵列
//   `openpif_sram_rat_int`；`am_rat`（架构副本）由退休路径单独维护，不复用本阵列。
//   vector 走静态表（`v_i → VR[i]`，rename_dispatch.md §8），不在本清单内。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口。初值由 rename 的复位清零/`am_rat` 重建路径写入，
//   阵列本身不带上电复位（sram_list.md §1.1）。
//
// 固定参数（与 sram_inventory.json 的 RAT_FP 行一致）
//   DEPTH=32、WIDTH=9、**50R/32W**（18 个外部读口 + 32 个直通 tap 读口）、RDLAT=0、整字写、无校验位。
//
// 端口角色
//   rd 0..17  = 6 lane × 3 源（第 3 源 = FMA 的 rs3；连 0..17 供 rename 的三个读组）
//   all_o     = 32 项直通 tap：模型读口 18..49 的地址钉死为 0..31、en 恒 1，综合后退化为
//               每项的直连线，用于在快照拍一次拼出 576 bit 的 checkpoint RAT 部分（无 32:1 mux）
//   wr 0..5   = 6 lane 的目的写（每 lane 至多 1 个本域目的）
//   wr 6..31  = checkpoint 恢复 / 全截断重建；恢复拍可同时驱动全部 32 个写口（此时 wr 0..5 关掉），
//               地址互不相同，1 拍写满全阵列（spec §7.1）
//
// 关键不变量
//   I-1 RDLAT=0：读地址当拍出数；`rd_en_i[p]=0` 输出 0。
//   I-2 `all_o` 反映的是本拍写之前的阵列内容（RDLAT=0 组合读 + 时钟沿写）；checkpoint 在 R1 末
//       采样时必须把本组 6 个目的写旁路进快照（旁路只覆盖 6 项，其余 26 项取 `all_o`）。
//   I-3 恢复是整块写：32 个写口同拍使用、地址互异；与正常 6 个目的写不能同拍（由 rename 的
//       stall（S6）保证）。
//   I-4 多写口同址同拍按写口编号大者胜（模型 I-4）；正常 6 个目的地址在组内已去重（同域同 arch
//       只能由最年轻 lane 写，rename §4.1 lane 原子性），恢复地址互异，故不依赖该兜底。
//   I-5 写优先读关闭：同拍写后读返回旧值；R1 读源与写目的同 index 时，源映射取旧值是正确的
//       （本组内更年轻写者不能作为本组源，由 br_mask/依赖检查保证）。
//
// @spec-ref spec/design/microarch/rename_dispatch.md §3（fp 32 项、18 读/32 写口径）
// @spec-ref spec/design/microarch/rename_dispatch.md §7.1（1 拍整块写回）
// @agent-caution 32W 只服务快照恢复；若后续把恢复改成多拍，必须同步改 §7.1 的恢复时序，
//   不能只降口数。`all_o` 不是第 19 个功能读口，禁止拿它做选择逻辑（会把 32 项全扇出到 R1 路径）。

module openpif_sram_rat_fp_bb (
    input  logic                        clk_i,
    // 读口（18）：6 lane × 3 源
    input  logic [17:0]            rd_en_i,
    input  logic [17:0][4:0]       rd_addr_i,
    output logic [17:0][8:0]       rd_data_o,
    input  logic [17:0][8:0]       bit_flip_i,
    // 直通 tap（32）：checkpoint 快照一次读全 32 项
    output logic [31:0][8:0]            all_o,
    // 写口（32）：0..CORE_WIDTH-1 = 目的写，CORE_WIDTH..31 = 恢复（恢复拍可全 32 口）
    input  logic [31:0]                 wr_en_i,
    input  logic [31:0][4:0]            wr_addr_i,
    input  logic [31:0][8:0]            wr_data_i
);

  // 模型读口 = 外部源读口（3 × CORE_WIDTH）+ 32 个固定地址 tap（6 宽 → 50）。
  logic [49:0]       rd_en_m;
  logic [49:0][4:0]  rd_addr_m;
  logic [49:0][8:0]  rd_data_m;
  logic [49:0][8:0]  rd_flip_m;

  assign rd_en_m[17:0]   = rd_en_i;
  assign rd_addr_m[17:0] = rd_addr_i;
  assign rd_flip_m[17:0] = bit_flip_i;
  assign rd_data_o       = rd_data_m[17:0];

  // tap：地址钉死、en 恒 1、不注入翻转；综合后每项 9 bit 直接扇出，无 mux。
  for (genvar a = 0; a < 32; a = a + 1) begin : g_tap
    localparam logic [4:0] A = a;
    assign rd_en_m[18+a]   = 1'b1;
    assign rd_addr_m[18+a] = A;
    assign rd_flip_m[18+a] = '0;
    assign all_o[a]        = rd_data_m[18+a];
  end

  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_bb #(
        .DEPTH    (32),
        .WIDTH    (9),
        .RD_PORTS (50),
        .WR_PORTS (32),
        .RDLAT    (0),
        .MASK_GRAN(9),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_rat (
      .clk_i       (clk_i),
      .rd_en_i     (rd_en_m),
      .rd_addr_i   (rd_addr_m),
      .rd_data_o   (rd_data_m),
      .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出
      .rd_chk_o    (),
      .rd_chk_err_o(),
      .rd_chk_err_i('0),
      .rd_flip_i   (rd_flip_m),
      .wr_en_i     (wr_en_i),
      .wr_addr_i   (wr_addr_i),
      .wr_data_i   (wr_data_i),
      .wr_strb_i   ('1),
      .wr_chk_i    ('0)
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule
