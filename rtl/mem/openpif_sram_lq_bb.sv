// @@GENERATED_BANNER@@
// openpif_sram_lq_bb.sv — load queue 项阵列（128 × 167 bit，2R + 128 项直通可见 / 2W，flop 阵列）
//
// 职责
//   `openpif_lq` 的项存储：按 lq 索引保存 `lsu_lq_entry_t`（=167 bit）。本阵列只存数据，
//   老化/选择逻辑仍在 `openpif_lq`（`all_o` 只是把 128 项当拍全量摊开，不做 mux）。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口。清空走 free-list / flush 的逐项写路径（sram_list.md §1.1），
//   阵列本身不带上电复位。
//
// 固定参数（与 sram_inventory.json 的 LSU_LQ 行一致）
//   DEPTH=128、WIDTH=167、**2 外部读 + 128 个 tap 读 = 130R / 2W**、RDLAT=0、整字写、无校验位。
//
// 端口角色
//   rd 0..1   = 两个功能读口（`rd_idx_i` 单口读 + replay 选中项的细节读）
//   all_o     = 128 项直通可见：模型读口 2..129 的地址钉死为 0..127、en 恒 1，综合后退化为
//               每项的直连线。`all_o[k]` 是第 k 项（167 bit），整个端口 128×167=21376 bit
//               作为一个 packed 端口，RTL 直接按 `all_o[i]` 切片，不需要 128:1 mux。
//   wr 0..1   = 分配写（2 lane 同拍各 1 项）
//
// 字布局（与 `openpif_lsu_pkg::lsu_lq_entry_t` 的 packed 顺序逐位对应，MSB 在左）
//   [166]    valid
//   [165]    completed
//   [164]    committed
//   [163]    replay_pend
//   [162]    waiting
//   [161]    replay_blk
//   [160:159] replay_cnt（饱和计数，>=3 记 3）
//   [158]    wait_mshr
//   [157:154] wait_id（MSHR id）
//   [153:147] wait_sq（SQ_W=7）
//   [146:139] rob_tag（ROB_W=8）
//   [138:123] seq（SEQ_W=16；I-172：半宽 32768，见 lsu_pkg 的 @spec-invariant）
//   [122:84] pc（VA_W=39）
//   [83:45]  va（VA_W=39）
//   [44:5]   pa（PA_W=40）
//   [4:3]    size
//   [2]      uns
//   [1]      nc
//   [0]      mmio
//
// 关键不变量
//   I-1 RDLAT=0：读地址当拍出数；`rd_en_i[p]=0` 输出 0。`all_o` 无使能、恒反映阵列内容。
//   I-2 `all_o` 是本拍写之前的阵列内容（组合读 + 时钟沿写）。同拍 alloc 的新项若要参与
//       老化/扫描，必须由 `openpif_lq` 用写数据旁路（只覆盖 ≤2 项），不得假设 `all_o` 已含新值。
//   I-3 写口只有 2 个，且**没有写掩码粒度小于整字**：对已存在项的就地更新（comp/
//       rpl_set/flush/st_ack 改 `completed`/`replay_pend`/`waiting`/`wait_mshr` 等）必须走
//       读—改—写：同拍 `rd_en` 组合读出、合并后从某个写口写入。RDLAT=0 使这条路径成立，
//       但**每拍总写操作（alloc + 就地更新）不得超过 2 次**；若某拍需要 2 个 alloc 加 2 个
//       更新，消费方必须拆拍或把该 live 位留在 RTL flop（同 IQ_* 的 5 bit 处理）。
//   I-4 多写口同址同拍按写口编号大者胜（模型 I-4），正常使用地址互异，不依赖该行为。
//   I-5 写优先读关闭（WR_BYPASS=0）：同拍写后读返回旧值，RMW 的读侧正好需要旧值。
//
// @spec-ref spec/design/microarch/memory.md §3（LQ 项与 replay 队列）
// @spec-ref spec/ip/logic_implementation_guideline.md §6（≥1 Kbit 阵列必须生成/登记）
// @agent-caution `all_o` 是 flop 扇出（20608 bit），不是免费的第 3 个读口：一拍的使能/选择
//   只能从这 20608 bit 里按项取用，禁止把它接到 128:1 mux 上做定址读（那等于又造一个读口）。

module openpif_sram_lq_bb (
    input  logic                        clk_i,
    // 读口（2）：按 lq 索引读
    input  logic [1:0]                  rd_en_i,
    input  logic [1:0][6:0]             rd_addr_i,
    output logic [1:0][166:0]           rd_data_o,
    input  logic [1:0][166:0]           bit_flip_i,
    // 全并行可见（128 项 × 167 bit 打包成一个输出端口）：RTL 按 all_o[k] 切片
    output logic [127:0][166:0]         all_o,
    // 写口（2）：分配
    input  logic [1:0]                  wr_en_i,
    input  logic [1:0][6:0]             wr_addr_i,
    input  logic [1:0][166:0]           wr_data_i
);

  // 130 个模型读口 = 2 个功能读口 + 128 个固定地址 tap。
  logic [129:0]        rd_en_m;
  logic [129:0][6:0]   rd_addr_m;
  logic [129:0][166:0] rd_data_m;
  logic [129:0][166:0] rd_flip_m;

  assign rd_en_m[1:0]   = rd_en_i;
  assign rd_addr_m[1:0] = rd_addr_i;
  assign rd_flip_m[1:0] = bit_flip_i;
  assign rd_data_o      = rd_data_m[1:0];

  // tap：地址钉死、en 恒 1、不注入翻转；综合后每项 167 bit 直接扇出，无 128:1 mux。
  for (genvar a = 0; a < 128; a = a + 1) begin : g_tap
    localparam logic [6:0] A = a;
    assign rd_en_m[2+a]   = 1'b1;
    assign rd_addr_m[2+a] = A;
    assign rd_flip_m[2+a] = '0;
    assign all_o[a]       = rd_data_m[2+a];
  end

  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_bb #(
        .DEPTH    (128),
        .WIDTH    (167),
        .RD_PORTS (130),
        .WR_PORTS (2),
        .RDLAT    (0),
        .MASK_GRAN(167),
        .CHK_MODE (0),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
  ) u_lq (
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
