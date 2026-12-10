// @@GENERATED_BANNER@@
// openpif_sram_l2tlb_size_bb.sv — L2 TLB 页大小旁路阵列（128 组 × 8 way × 2 bit，flop 阵列）
//
// 职责
//   `openpif_sram_l2tlb` 的行宽是 80 bit（valid/global/pbmt/napot/perm/ppn/asid/vpn），
//   **没有页大小字段**；2 MB/1 GB 页的 PA 合成需要 `size[1:0]`。本阵列按 {set, way}
//   平行存放 size，读时序与主阵列一致（RDLAT=1），使 L2 TLB 在命中拍同时拿到项与 size。
//
// 为什么不把主阵列行宽从 80 加到 82
//   80 bit 的位序（[79] valid、[78] global、[77:76] pbmt、[75] napot、[74:71] perm、
//   [70:43] ppn、[42:27] asid、[26:0] vpn）是 `openpif_mmu_pkg::mmu_entry_to_l2` /
//   `mmu_entry_from_l2`、`mmu_l2_parity`（80 = 32+32+16 → 3 位偶校验）以及 wrapper 内
//   CAM 切片的既有契约。加宽一行要同时改这三个函数、奇偶分组和所有消费方的字宽，
//   而 size 只在填充分配时写一次、命中拍才读回，独立 2 bit/way 阵列用 2048 bit 就能
//   拿到同样的时序；主阵列仍是单一口径的「CAM 键」。两份存储的一致性由「同拍、
//   同 set、同 way 写入」保证：invalidate 只清主阵列 valid 位，size 在其为 0 时是
//   don't-care，不会出现第二个有效来源。
//
// 时钟 / 复位
//   单时钟 `clk_i`；**无复位端口**。size 仅在主阵列 valid=1 时有效，由 valid 屏蔽。
//
// 固定参数（与 sram_inventory.json 的 MMU_L2TLB_SIZE 行一致）
//   DEPTH=128（组）、WIDTH=16（= 8 way × 2 bit）、**1R/1W**、RDLAT=1、写掩码 2 bit
//   （= 一个 way 的粒度）、无校验位。
//
// 端口角色
//   rd       = 按 set 读整组：一次给出 8 个 way 的 size（字 16 bit，way w 在 [2w+1:2w]），
//              数据在第 2 拍出（RDLAT=1），与 `openpif_sram_l2tlb` 的查表拍对齐；
//              `rd_en_i=0` 时输出保持（模型 I-1）。
//   wr       = 填充单个 way：`wr_way_i` 经 `1<<way` 变成 8 位的 2 bit 粒度写掩码，
//              `wr_data_i` 左移 2*way 对齐到该 way 的片；其余 way 的位保持不变。
//
// 关键不变量
//   I-1 读在 `rd_en_i` 拍采样 `rd_set_i`，数据下一拍出（与主阵列 RDLAT=1 对齐）；
//       `openpif_l2tlb` 用同一 `rd_en`/`rd_set` 驱动两个阵列，因此 `size_rd[way]` 与
//       `arr_hit`/`arr_way` 恒同拍。
//   I-2 每拍最多 1 笔写（一次填充只装一个 way）；写与读同址同拍时读到旧值（WR_BYPASS=0），
//       填充拍不依赖回读。
//   I-3 invalidate 不写本阵列：主阵列该 way 的 valid 被清 0 后，残留 size 不再被消费。
//   I-4 无校验位：size 是 2 bit 属性，错一位会给出错误的大页 PA；保护由主阵列的 3 位
//       parity（覆盖 vpn/ppn/属性）与「size=0 才允许缓存」的填充条件共同兜住。
//
// @spec-ref spec/design/microarch/memory.md §12（L2 TLB 1024 项 8-way、大页 PA 合成）
// @spec-ref rtl/mem/sram_inventory.json L2_TLB / MMU_L2TLB_SIZE 行
// @agent-caution 主阵列一旦补上 size 字段（inventory 变更），本文件必须删除并改用主阵列
//   输出，禁止两份 size 来源并存；同理 `openpif_l2tlb` 不得在 RTL flop 里另存一份 size。

module openpif_sram_l2tlb_size_bb (
    input  logic                clk_i,
    // 读：一组并行读出 WAYS 个 size
    input  logic                rd_en_i,
    input  logic [6:0]          rd_set_i,
    output logic [7:0][1:0]     rd_data_o,
    // 写：单个 way（set + way + 2 bit 数据）
    input  logic                wr_en_i,
    input  logic [6:0]          wr_set_i,
    input  logic [2:0]          wr_way_i,
    input  logic [1:0]          wr_data_i
);

  // 物理行 = 8 way × 2 bit（way w 占 [2w+1:2w]）；写掩码粒度 2 bit 正好选一个 way。
  logic [15:0] rd_data_m;
  logic [15:0] wr_data_m;
  logic [7:0]  wr_strb_m;

  // way 内的 2 bit 左移到该 way 的片；未选中的片由模型按写掩码保留旧值。
  assign rd_data_o = rd_data_m;
  assign wr_data_m = 16'(wr_data_i) << {wr_way_i, 1'b0};
  assign wr_strb_m = 8'b1 << wr_way_i;

  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_bb #(
        .DEPTH    (128),
        .WIDTH    (16),
        .RD_PORTS (1),
        .WR_PORTS (1),
        .RDLAT    (1),
        .MASK_GRAN(2),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_size (
      .clk_i       (clk_i),
      .rd_en_i     (rd_en_i),
      .rd_addr_i   (rd_set_i),
      .rd_data_o   (rd_data_m),
      .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出
      .rd_chk_o    (),
      .rd_chk_err_o(),
      .rd_chk_err_i('0),
      .rd_flip_i   ('0),
      .wr_en_i     (wr_en_i),
      .wr_addr_i   (wr_set_i),
      .wr_data_i   (wr_data_m),
      .wr_strb_i   (wr_strb_m),
      .wr_chk_i    ('0)
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule
