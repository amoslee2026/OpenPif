// @@GENERATED_BANNER@@
// openpif_sram_sq_bb.sv — store queue 项阵列（96 × 203 bit，1R + 96 项直通可见 / 2W，flop 阵列）
//
// 职责
//   `openpif_sq` 的项存储：按 sq 索引保存 `lsu_sq_entry_t`（=203 bit）。drain 口用 1 个
//   功能读口；`st_fwd` 的 96 路 CAM 用 `all_o` 的当拍全量可见性，CAM 比较逻辑仍在 RTL。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口。清空走 drain/wb_ack 与 flush 的逐项写路径（sram_list.md §1.1）。
//
// 固定参数（与 sram_inventory.json 的 LSU_SQ 行一致）
//   DEPTH=96、WIDTH=203、**1 外部读 + 96 个 tap 读 = 97R / 2W**、RDLAT=0、整字写、无校验位。
//
// 端口角色
//   rd 0      = drain 读口（最老 committed && !wb_ack 项）
//   all_o     = 96 项直通可见：模型读口 1..96 的地址钉死为 0..95、en 恒 1，综合后退化为
//               每项的直连线。`all_o[k]` 是第 k 项（203 bit），整个端口 96×203=19488 bit
//               作为一个 packed 端口，CAM 侧按 `all_o[i]` 切片。
//   wr 0..1   = 分配写（2 lane 同拍各 1 项）
//
// 字布局（与 `openpif_lsu_pkg::lsu_sq_entry_t` 的 packed 顺序逐位对应，MSB 在左）
//   [202]    pair（成对 store 标记，I-110：`th.sdd/swd` 的第二笔要单独写一次）
//   [201:138] data2（第二笔 8 B / 4 B 被存值；非成对 store 恒 0）
//   [137]    valid
//   [136]    committed
//   [135]    wb_ack
//   [134]    fault
//   [133]    lo_done
//   [132]    nc
//   [131]    mmio
//   [130]    is_sc
//   [129:128] size
//   [127:120] rob_tag（ROB_W=8）
//   [119:104] seq（SEQ_W=16；I-172：半窗 32768，见 lsu_pkg 的 @spec-invariant）
//   [103:64] pa（PA_W=40）
//   [63:0]   data（64 bit，原始 store 数据）
//
// 关键不变量
//   I-1 RDLAT=0：读地址当拍出数；`rd_en_i[0]=0` 输出 0。`all_o` 无使能、恒反映阵列内容。
//   I-2 `all_o` 是本拍写之前的阵列内容（组合读 + 时钟沿写）。同拍 alloc 的新项若要进入
//       CAM 广播，必须由 `openpif_sq` 用写数据旁路（只覆盖 ≤2 项）。
//   I-3 写口只有 2 个、整字写：就地更新（wb_ack/fault/lo_done/flush）必须走读—改—写——
//       同拍 `rd_en` 读出、合并后从写口写回。因此**每拍总写操作（alloc + 就地更新）≤2**；
//       不够时消费方拆拍，或把该 live 位留在 RTL flop（CAM 只比较 `all_o` 里的快照不算数）。
//   I-4 多写口同址同拍按写口编号大者胜（模型 I-4），正常使用地址互异，不依赖该行为。
//   I-5 写优先读关闭（WR_BYPASS=0）：同拍写后读返回旧值。
//
// @spec-ref spec/design/microarch/memory.md §3（SQ 项）、§7（forwarding CAM）、§9（drain 保序）
// @spec-ref spec/ip/logic_implementation_guideline.md §6（≥1 Kbit 阵列必须生成/登记）
// @agent-caution `all_o` 是 19488 bit 的 flop 扇出；CAM 可以并行比较全部 96 项，但禁止把它
//   接到 96:1 mux 上代替功能读口（那会多造一个读口，并让 drain 路径串进 CAM 的扇出）。

module openpif_sram_sq_bb (
    input  logic                        clk_i,
    // 读口（1）：drain
    input  logic                        rd_en_i,
    input  logic [6:0]                  rd_addr_i,
    output logic [202:0]                rd_data_o,
    input  logic [202:0]                bit_flip_i,
    // 全并行可见（96 项 × 203 bit 打包成一个输出端口）：CAM 侧按 all_o[k] 切片
    output logic [95:0][202:0]          all_o,
    // 写口（2）：分配
    input  logic [1:0]                  wr_en_i,
    input  logic [1:0][6:0]             wr_addr_i,
    input  logic [1:0][202:0]           wr_data_i
);

  // 97 个模型读口 = 1 个功能读口 + 96 个固定地址 tap。
  logic [96:0]        rd_en_m;
  logic [96:0][6:0]   rd_addr_m;
  logic [96:0][202:0] rd_data_m;
  logic [96:0][202:0] rd_flip_m;

  assign rd_en_m[0]   = rd_en_i;
  assign rd_addr_m[0] = rd_addr_i;
  assign rd_flip_m[0] = bit_flip_i;
  assign rd_data_o    = rd_data_m[0];

  // tap：地址钉死、en 恒 1、不注入翻转；综合后每项 203 bit 直接扇出，无 96:1 mux。
  for (genvar a = 0; a < 96; a = a + 1) begin : g_tap
    localparam logic [6:0] A = a;
    assign rd_en_m[1+a]   = 1'b1;
    assign rd_addr_m[1+a] = A;
    assign rd_flip_m[1+a] = '0;
    assign all_o[a]       = rd_data_m[1+a];
  end

  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_bb #(
        .DEPTH    (96),
        .WIDTH    (203),
        .RD_PORTS (97),
        .WR_PORTS (2),
        .RDLAT    (0),
        .MASK_GRAN(203),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_sq (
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
