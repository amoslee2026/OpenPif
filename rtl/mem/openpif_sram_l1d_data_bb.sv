// @@GENERATED_BANNER@@
// openpif_sram_l1d_data_bb.sv — L1D 数据阵列（8 way 并行读出，2R1W，SEC-DED 钩子）
//
// 职责
//   L1D 的 64 KB 数据体：128 set × 8 way × 64 B 行，按 16 B 切成 4 个 word。
//   **存储组织 = 8 个 way 宏**（waySplit=8），每个宏 512 项 × 128 bit
//   （项 = {set[6:0], word[1:0]}），校验位仍按 4 × 32 bit 存 28 bit/宏。
//   读口地址**不含 way**：一次读同时使能 8 个 way 宏，整组 way 的数据一起返回
//   （8 组读出放大 + L1D 侧的 8:1 mux）。这是"L1D 命中延迟 3→2 拍"的存储侧前提：
//   数据读不必等 tag 比较给出 way，可与 tag 读同拍（A 级）发出。
//   写口仍是 16 B 粒度、地址含 way：只有被选 way 的宏被写（`wr_en` + 地址译码），
//   因此写不会触碰其它 way 的数据/校验位。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口（spec/ip/sram_list.md §1.1），复位后由硬件 invalidate 清空。
//
// 固定参数（与 sram_inventory.json 的 L1D_DATA 行一致，**每宏**）
//   DEPTH=512、WIDTH=128、RD_PORTS=2、WR_PORTS=1、RDLAT=1（地址拍后一拍出数）、
//   MASK_GRAN=8（字节写掩码 wstrb[15:0]）、SEC-DED 校验位外部存储（EXT_CHK_W=28）。
//   聚合 = 8 × 512 × (128 + 28) = 638,976 bit，与旧几何（4096 项 × 156 bit）完全相同；
//   代价在读出侧（每读口 8 份 sense-amp / 1024 bit 总线 + 8:1 mux）。
//
// 关键不变量
//   I-1 同一拍两个读口可指向不同 {set, word}；8 个 way 宏始终同址并行读
//       ⇒ 两端口各自拿到整组 way 的数据（模型独立读口，无仲裁）。
//   I-2 读延迟 1 拍：地址拍后一拍数据有效；消费方必须用 valid 流水对齐。
//   I-3 写口只写 16 B、只写一个 way：`wr_strb_i` 是 16 个字节掩码，
//       `wr_addr_i[4:2]` 选 way；fill 需 4 拍依次写 word 0..3。
//   I-4 数据/校验按 way 切片：way w 的数据 = `rd*_data_o[w*128 +: 128]`，
//       校验 = `rd*_chk_o[w*28 +: 28]`（与旧几何的 28 位布局逐位相同）。
//   I-5 `bit_flip_i` 是**注入**端口：只翻转读出数据，用来验证 1/2 bit ECC 路径，不改阵列。
//   I-6 每个 way 宏的写校验位只属于该 way（写口一次只使能一个宏）⇒ 部分写不会
//       破坏其它 way 的 ECC（单宏 1024+224 bit 的"整组 way 一字"组织做不到这点）。
//
// @spec-ref spec/design/microarch/memory.md §5（L1D 2 读 + 1 写、SEC-DED 粒度 32/7）
// @spec-ref spec/ip/sram_list.md §2.1 SRAM-04（L1 D-Cache DATA RAM）
// @agent-caution 读口位宽 ×8（每口 1024 bit）：sense-amp / 8:1 mux / 线负载的代价
//   必须在综合与 PD 阶段复核；若要退回"地址含 way"的窄口几何，必须同时改
//   inventory + 本模板 + `openpif_l1d`。
// @agent-caution waySplit=8 是**物理结构**（每个 way 一颗宏），不是逻辑别名：
//   不要把 8 个宏换回单颗 1024 bit 宽的宏 —— 那样 16 B 写会整字覆盖其它 7 个 way
//   的校验位（I-6）。

module openpif_sram_l1d_data_bb #(
    // 每个读口并行读出的 way 数：必须等于 L1D 的 way 数（L1D 侧显式传 L1D_WAYS）
    parameter int WAY_PAR = 8
) (
    input  logic                       clk_i,
    // 读口 0 / 1（地址不含 way：整组 way 一起读出）
    input  logic                       rd0_en_i,
    input  logic [8:0]      rd0_addr_i,     // {set[6:0], word[1:0]}
    output logic [WAY_PAR*128-1:0]   rd0_data_o,   // way w = [w*128 +: 128]
    output logic [WAY_PAR*28-1:0] rd0_chk_o,    // way w = [w*28 +: 28]
    output logic                       rd0_chk_err_o,
    input  logic                       rd0_chk_err_i,
    input  logic [WAY_PAR*128-1:0]   rd0_bit_flip_i,
    input  logic                       rd1_en_i,
    input  logic [8:0]      rd1_addr_i,
    output logic [WAY_PAR*128-1:0]   rd1_data_o,
    output logic [WAY_PAR*28-1:0] rd1_chk_o,
    output logic                       rd1_chk_err_o,
    input  logic                       rd1_chk_err_i,
    input  logic [WAY_PAR*128-1:0]   rd1_bit_flip_i,
    // 写口（16 B 粒度，地址含 way：只有被选 way 的宏被写）
    input  logic                       wr_en_i,
    input  logic [11:0]                wr_addr_i,      // {set[6:0], way[2:0], word[1:0]}
    input  logic [127:0]         wr_data_i,
    input  logic [15:0]      wr_strb_i,      // 字节写掩码
    input  logic [27:0]       wr_chk_i
);

  logic [WAY_PAR-1:0] rd0_chk_err_w, rd1_chk_err_w;
  // 宏内地址 = {set[6:0], word[1:0]}（写口地址是 {set, way, word}，去掉 way）
  logic [8:0] wr_macro_addr;
  assign wr_macro_addr = {wr_addr_i[11:5], wr_addr_i[1:0]};

  // ---- 8 个 way 宏：读全并行、写按 way 译码 ---------------------------------
  for (genvar gw = 0; gw < WAY_PAR; gw++) begin : g_way
    openpif_sram_bb #(
        .DEPTH    (512),
        .WIDTH    (128),
        .RD_PORTS (2),
        .WR_PORTS (1),
        .RDLAT    (1),
        .MASK_GRAN(8),
        .CHK_MODE (2),
        .CHK_GRAN (32),
        .EXT_CHK_W(28),
        .WR_BYPASS(1'b0),
        .INIT_ZERO(1'b1)
    ) u_way (
        .clk_i       (clk_i),
        .rd_en_i     ({rd1_en_i, rd0_en_i}),
        .rd_addr_i   ({rd1_addr_i, rd0_addr_i}),
        .rd_data_o   ({rd1_data_o[gw*128 +: 128],
                       rd0_data_o[gw*128 +: 128]}),
        .rd_data_pre_o(),   // 仅 BPU BTB 消费；本阵列有意不引出
        .rd_chk_o    ({rd1_chk_o[gw*28 +: 28],
                       rd0_chk_o[gw*28 +: 28]}),
        .rd_chk_err_o({rd1_chk_err_w[gw], rd0_chk_err_w[gw]}),
        .rd_chk_err_i({rd1_chk_err_i, rd0_chk_err_i}),
        .rd_flip_i   ({rd1_bit_flip_i[gw*128 +: 128],
                       rd0_bit_flip_i[gw*128 +: 128]}),
        .wr_en_i     (wr_en_i && (wr_addr_i[4:2] == 3'(gw))),
        .wr_addr_i   (wr_macro_addr),
        .wr_data_i   (wr_data_i),
        .wr_strb_i   (wr_strb_i),
        .wr_chk_i    (wr_chk_i)
    );
  end

  assign rd0_chk_err_o = |rd0_chk_err_w;
  assign rd1_chk_err_o = |rd1_chk_err_w;

endmodule
