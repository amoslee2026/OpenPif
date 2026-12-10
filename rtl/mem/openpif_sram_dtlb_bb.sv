// @@GENERATED_BANNER@@
// openpif_sram_dtlb_bb.sv — DTLB 项阵列（48 × 87 bit，全项组合直通 / 1 写，flop 阵列）
//
// 职责
//   `openpif_dtlb` 的表项存储：48 项全相联（2 lane 共享一份 CAM），每项 87 bit =
//   `openpif_mmu_pkg::mmu_entry_t`。CAM 比较（含 size/Svnapot 屏蔽）、valid 屏蔽与命中项
//   选择都在 `openpif_dtlb` 内完成，本阵列只存 payload，`all_o` 就是比较源。
//
// 时钟 / 复位
//   单时钟 `clk_i`；**无复位端口**。`valid` 位不在本阵列内：由 `openpif_dtlb` 的
//   `valid_q`（可复位 flop）持有（guideline §6：valid/flush 属控制路径，必须 flop）。
//
// 固定参数（与 sram_inventory.json 的 MMU_DTLB 行一致）
//   DEPTH=48、WIDTH=87、**48 个直通 tap 读口 / 1 写**、RDLAT=0、整字写、无校验位。
//
// 端口角色
//   all_o    = 48 项直通可见：模型读口 0..47 的地址钉死为 0..47、en 恒 1，综合后退化为
//              每项的直连线。`all_o[k]` 是第 k 项（87 bit），整个端口 48×87=4176 bit
//              作为一个 packed 输出端口，RTL 直接按 `all_o[i]` 切片，不需要 48:1 mux。
//   wr       = 填充分配（`rr_q` 指针选一项）；同拍最多写一项。
//
// 地址边界
//   48 不是 2 的幂：写地址端口是 6 bit（$clog2(48)），0..47 有效、48..63 是未接线的编码。
//   `openpif_dtlb` 的 `rr_q` 必须在 47 处显式回绕，否则填充会落到不存在的行。
//   同理模型的行号只到 47，读地址由 tap 钉死为 0..47，不会越界。
//
// 关键不变量
//   I-1 没有定址读口、也没有读使能：CAM 每拍读全表，未命中项由 `openpif_dtlb` 的
//       `valid_q` 屏蔽，阵列里没有 valid 位可供误用。
//   I-2 写后同拍 `all_o` 仍是旧值（RDLAT=0 组合读 + 时钟沿写，WR_BYPASS=0）；
//       `openpif_dtlb` 在填充拍直接用填充项产生响应，不回读阵列。
//   I-3 无校验位：uTLB 按 flop 阵列综合，不占用 SRAM-14/15 的 parity 宏；无对应 vendor
//       宏，综合视图按 blackbox 保持（清单 notes 登记）。
//
// @spec-ref spec/design/microarch/memory.md §12（uTLB 全相联、命中 0 拍额外延迟）
// @spec-ref spec/design/guidelines/logic_implementation_guideline.md §6（阵列生成/登记）
// @agent-caution `all_o` 是 4176 bit 的 flop 扇出，不是可寻址读口：禁止接到 48:1 mux 上
//   做定址读（那等于再造一个读口）；48 项的上限也决定了替换策略的空间，改深度必须同步
//   改 inventory 行与 `openpif_dtlb` 的指针回绕。

module openpif_sram_dtlb_bb (
    input  logic                clk_i,
    // CAM 比较源：全部表项（组合读，无使能）
    output logic [47:0][86:0]   all_o,
    // 单写口：填充分配
    input  logic                wr_en_i,
    input  logic [5:0]          wr_addr_i,
    input  logic [86:0]         wr_data_i
);

  // 48 个模型读口 = 48 个地址钉死的 tap（en 恒 1、不注入翻转）。
  logic [47:0]        rd_en_m;
  logic [47:0][5:0]   rd_addr_m;
  logic [47:0][86:0]  rd_data_m;
  logic [47:0][86:0]  rd_flip_m;

  // tap：综合后每项 87 bit 直接扇出，无 48:1 mux；RDLAT=0 使 `all_o` 与存储同拍可见。
  for (genvar a = 0; a < 48; a = a + 1) begin : g_tap
    localparam logic [5:0] A = a;
    assign rd_en_m[a]   = 1'b1;
    assign rd_addr_m[a] = A;
    assign rd_flip_m[a] = '0;
    assign all_o[a]     = rd_data_m[a];
  end

  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_bb #(
        .DEPTH    (48),
        .WIDTH    (87),
        .RD_PORTS (48),
        .WR_PORTS (1),
        .RDLAT    (0),
        .MASK_GRAN(87),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_ent (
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
