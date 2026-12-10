// @@GENERATED_BANNER@@
// openpif_sram_l2tlb_bb.sv — L2 TLB 阵列 + 全相联比较（128 组 × 8 way × 80 bit）
//
// 职责
//   L2 TLB 的 1024 项 = 128 组 × 8 路。每项 80 bit：
//     [79] valid、[78] global、[77:76] pbmt、[75] napot(N)、[74:71] perm(RWXU)、
//     [70:43] ppn[27:0]、[42:27] asid[15:0]、[26:0] vpn[26:0]。
//   wrapper 在读出后做组内 8 路 CAM 比较（含 ASID/global/N 屏蔽），输出命中 way 与项内容。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口——TLB 失效由 `sfence.vma`/硬件 invalidate 完成
//   （memory.md §12、sram_list.md §1.1）。
//
// 固定参数（与 sram_inventory.json 的 L2_TLB 行一致）
//   DEPTH=128/way、WIDTH=80、8 way、1R1W/way、RDLAT=1（查表 1 拍）、parity 每 32 bit 1 位
//   （CHK_GRAN=32 → 每项 3 位）。`memory.md` 的「L2 TLB 命中 3 拍」= 1 拍查表 + 1 拍属性合成
//   + 1 拍跨 block 传递；属性合成与传递在 `openpif_mmu_top`，不在本阵列。
//
// 关键不变量
//   I-1 `n=1` 时只比较 `vpn[26:4]`（Svnapot 64 KB 连续区，memory.md §12）；其他 N 编码由
//       消费方判 page fault，wrapper 不做合法性判决。
//   I-2 `global=1` 的项忽略 ASID 比较；否则 ASID 必须全等。
//   I-3 多路同时命中（软件写出别名项）时取**编号最小的 way**，并在 `multi_hit_o` 上报，
//       供断言/调试发现非法状态；正常流程下 `sfence.vma` 保证唯一。
//   I-4 `rd_valid_o` 与命中结果同拍，消费方用它对齐到 `E2` 之后的流水级。
//
// @spec-ref spec/design/microarch/memory.md §12（L2 TLB 1024 项 8-way、Svnapot/PBMT、命中 3 拍）
// @spec-ref spec/ip/sram_list.md §2.1 SRAM-14/15（jTLB TAG/DATA RAM）
// @agent-caution 比较逻辑在读出后组合完成：若把 perm/PBMT 合成与 PMP 检查也塞进这里，
//   E2 的关键路径会超预算；权限合成属 `openpif_mmu_top`，本 wrapper 只给原始项。

module openpif_sram_l2tlb_bb (
    input  logic              clk_i,
    // 查找（组地址 + 比较键）
    input  logic              rd_en_i,
    input  logic [6:0]        rd_set_i,          // 128 组
    input  logic [26:0]       vpn_i,             // VA[38:12]
    input  logic [15:0]       asid_i,
    output logic              hit_o,
    output logic [2:0]        way_o,
    output logic [79:0]       entry_o,
    output logic              multi_hit_o,
    output logic              rd_valid_o,
    // 填充/更新（每 way 独立写口）
    input  logic [7:0]        wr_en_i,
    input  logic [7:0][6:0]   wr_addr_i,
    input  logic [7:0][79:0]  wr_data_i,
    input  logic [7:0][2:0]   chk_wr_i,
    // parity / 注入钩子
    output logic [7:0][2:0]   chk_rd_o,
    output logic [7:0]        chk_err_o,
    input  logic [7:0]        chk_err_i,
    input  logic [7:0][79:0]  bit_flip_i
);

  // ---- 8 个 way 阵列：同组地址并行读，各 way 独立写 ------------------------------
  logic [7:0][79:0] way_data;
  logic [7:0][2:0]  way_chk;
  logic [7:0]       way_err;

  for (genvar w = 0; w < 8; w = w + 1) begin : g_way
    openpif_sram_bb #(
        .DEPTH    (128),
        .WIDTH    (80),
        .RD_PORTS (1),
        .WR_PORTS (1),
        .RDLAT    (1),
        .MASK_GRAN(80),
        .CHK_MODE (1),
        .CHK_GRAN (32),
        .EXT_CHK_W(0),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
    ) u_way (
        .clk_i       (clk_i),
        .rd_en_i     (rd_en_i),
        .rd_addr_i   ({rd_set_i}),
        .rd_data_o   (way_data[w]),
        .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出
        .rd_chk_o    (way_chk[w]),
        .rd_chk_err_o(way_err[w]),
        .rd_chk_err_i(chk_err_i[w]),
        .rd_flip_i   (bit_flip_i[w]),
        .wr_en_i     (wr_en_i[w]),
        .wr_addr_i   ({wr_addr_i[w]}),
        .wr_data_i   (wr_data_i[w]),
        .wr_strb_i   (1'b1),
        .wr_chk_i    (chk_wr_i[w])
    );
  end

  assign chk_rd_o = way_chk;
  assign chk_err_o = way_err;

  // ---- 组内 8 路 CAM 比较 --------------------------------------------------------
  // 前置条件：way_data 是上一拍 rd_set_i 对应的 8 个项（RDLAT=1 保证）。
  // 边界：n=1 只比 vpn[26:4]；global 项绕过 ASID；有效位为 0 的项永不命中。
  logic [7:0] match;
  always_comb begin
    for (int w = 0; w < 8; w = w + 1) begin
      logic        vld;
      logic        glb;
      logic        nap;
      logic [26:0] evpn;
      logic [15:0] easid;
      vld   = way_data[w][79];
      glb   = way_data[w][78];
      nap   = way_data[w][75];
      easid = way_data[w][42:27];
      evpn  = way_data[w][26:0];
      match[w] = vld
                 && (glb || (easid == asid_i))
                 && (nap ? (evpn[26:4] == vpn_i[26:4]) : (evpn == vpn_i));
    end
  end

  // 命中选择：编号最小的 way 胜（I-3），并给出多项同中标志。
  always_comb begin
    hit_o       = 1'b0;
    multi_hit_o = 1'b0;
    way_o       = 3'd0;
    entry_o     = 80'd0;
    for (int w = 0; w < 8; w = w + 1) begin
      if (match[w]) begin
        if (!hit_o) begin
          hit_o   = 1'b1;
          way_o   = w[2:0];
          entry_o = way_data[w];
        end else begin
          multi_hit_o = 1'b1;
        end
      end
    end
  end

  // 读有效与命中同拍（查表 1 拍）。
  always_ff @(posedge clk_i) begin
    rd_valid_o <= rd_en_i;
  end

endmodule
