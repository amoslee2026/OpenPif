// ---------------------------------------------------------------------------
// 本文件由 utils/gen_sram.py 从 rtl/mem/sram_inventory.json 生成，请勿手改。
// 视图: sim（功能模型；允许 initial/X；给 Verilator/VCS，DC 不得读）
//   重新生成: python3 utils/gen_sram.py      漂移检查: python3 utils/gen_sram.py --check
// ---------------------------------------------------------------------------
// openpif_sram_model.sv — OPENPIF 参数化行为级 SRAM（无供应商宏依赖）
//
// 职责
//   为全部片上阵列提供统一的功能模型：同步写、按 RDLAT 参数化的同步读、
//   字节（或位）写掩码、parity / 外部 SEC-DED 校验钩子、仿真错误注入。
//   集成与综合共用同一份 `rtl/mem/sram_inventory.json` 的参数来源。
//
// 时钟 / 复位
//   单时钟 `clk_i`。**没有复位端口**：与 `spec/ip/sram_list.md` §1.1 的宏契约一致
//   （spsram 端口只有 A/D/WEN*/CEN*/CLK/Q），阵列内容只能由硬件 invalidate 路径清空；
//   未初始化读返回 X。综合语义不含任何复位逻辑。
//
// 参数
//   DEPTH      : 字数（set × way × bank 展开后的宏深度）
//   WIDTH      : 每字**有效数据**位宽（校验位不计）
//   RD_PORTS   : 读口数（各自地址/使能/输出，同拍并行）
//   WR_PORTS   : 写口数（同拍多写口写同一地址时编号大者胜，见不变量 I-4）
//   RDLAT      : 读延迟 0/1/2（0 = flop 阵列组合读；1 = 读数据寄存；2 = 地址寄存 + 读数据寄存）
//   MASK_GRAN  : 写掩码粒度（bit）；1 = 逐位写使能，8 = 字节写，WIDTH = 整字写
//   CHK_MODE   : 0 = 无校验位；1 = 内部 even parity（每 CHK_GRAN 位 1 位）；
//                2 = 外部 SEC-DED（校验位由消费方编码，经 wr_chk_i / rd_chk_o 存取）
//   CHK_GRAN   : parity 分组宽度（仅 CHK_MODE=1）
//   EXT_CHK_W  : 外部校验位宽（仅 CHK_MODE=2）
//   WR_BYPASS  : 1 = 同拍同址写的数据前递给读口（写优先读）；0 = 读到旧值
//   INIT_ZERO  : `ifdef SIM` 时 1 = 预置 0，0 = 预置 X（仅仿真，不影响综合）
//
// 关键不变量
//   I-1 读只在 `rd_en_i[p]` 有效的拍采样；无效拍输出保持（对应宏的 Q 保持要求）。
//   I-2 写掩码为 0 的位保持原值；parity 模式在每次写后按整字重算校验位，
//       因此部分写不会留下与数据不符的旧校验位。
//   I-3 读错误注入 `rd_flip_i` 只翻转**读出的值**，不改写阵列内容。
//   I-4 多写口同址同拍时按 WR_PORTS 生成序覆盖，调用方不得依赖该行为做功能。
//   I-5 RDLAT=2 时地址与控制在第 1 拍寄存，阵列读在第 2 拍；写口同拍比较的是
//       第 1 拍寄存的地址（即写与读在同一拍发生），`WR_BYPASS` 语义不变。
//
// @spec-ref spec/ip/sram_list.md §1.1（spsram 端口/时序契约）、§3.2（行为模型与注入）
// @spec-ref spec/design/microarch/memory.md §5（L1D tag/data 与 ECC 粒度）
// @spec-ref plan/ongoing/phase3_rtl_plan.md §2.1（模型参数要求）
// @agent-caution 本模型是功能模型，不是宏时序模型：RDLAT 只表达拍数，不建模 setup/hold、
//   Q 保持的电气条件与 2 分频时钟；PD 换宏后必须重跑单元 TB（sram_list.md §3.3）。

`ifndef OPENPIF_SRAM_MODEL_SV
`define OPENPIF_SRAM_MODEL_SV

module openpif_sram_model #(
    parameter int DEPTH     = 1024,
    parameter int WIDTH     = 64,
    parameter int RD_PORTS  = 1,
    parameter int WR_PORTS  = 1,
    parameter int RDLAT     = 1,
    parameter int MASK_GRAN = 8,
    parameter int CHK_MODE  = 0,
    parameter int CHK_GRAN  = 32,
    parameter int EXT_CHK_W = 0,
    parameter bit WR_BYPASS = 1'b0,
    // INIT_ZERO 仅被 `ifdef SIM 的预置块引用；综合视角下未使用，故局部豁免 UNUSEDPARAM。
    /* verilator lint_off UNUSEDPARAM */
    parameter bit INIT_ZERO = 1'b1,
    /* verilator lint_on UNUSEDPARAM */
    // ---- 派生参数（禁止在实例化处覆盖）------------------------------------
    localparam int ADDR_W   = (DEPTH <= 1) ? 1 : $clog2(DEPTH),
    localparam int STRB_W   = WIDTH / MASK_GRAN,
    localparam int CHK_UNITS = (CHK_MODE == 1) ? ((WIDTH + CHK_GRAN - 1) / CHK_GRAN) : 1,
    localparam int CHK_W    = (CHK_MODE == 1) ? CHK_UNITS
                            : ((CHK_MODE == 2) ? ((EXT_CHK_W > 0) ? EXT_CHK_W : 1) : 0),
    // 端口至少 1 bit（SV 不允许零宽端口）；内部存储只保留真实校验位
    localparam int CHK_PW   = (CHK_W > 0) ? CHK_W : 1,
    localparam int STORE_W  = WIDTH + CHK_W
) (
    input  logic                            clk_i,
    // 读口
    input  logic [RD_PORTS-1:0]             rd_en_i,
    input  logic [RD_PORTS-1:0][ADDR_W-1:0] rd_addr_i,
    output logic [RD_PORTS-1:0][WIDTH-1:0]  rd_data_o,
    // I-310：**预寄存组合读出**（RDLAT=1 时输出寄存器之前的原始读数；RDLAT=0
    // 与 rd_data_o 同值；RDLAT=2 无此语义恒 0）。**仅供需要在读出同拍做比较的
    // 消费者（当前唯一：BTB way_hit 预比较）；其余阵列禁止消费**——拿它当
    // "快一拍的数据口"会在 lat2 阵列上读到常数 0。
    output logic [RD_PORTS-1:0][WIDTH-1:0]  rd_data_pre_o,
    output logic [RD_PORTS-1:0][CHK_PW-1:0] rd_chk_o,
    output logic [RD_PORTS-1:0]             rd_chk_err_o,
    input  logic [RD_PORTS-1:0]             rd_chk_err_i,
    input  logic [RD_PORTS-1:0][WIDTH-1:0]  rd_flip_i,
    // 写口
    input  logic [WR_PORTS-1:0]             wr_en_i,
    input  logic [WR_PORTS-1:0][ADDR_W-1:0] wr_addr_i,
    input  logic [WR_PORTS-1:0][WIDTH-1:0]  wr_data_i,
    input  logic [WR_PORTS-1:0][STRB_W-1:0] wr_strb_i,
    input  logic [WR_PORTS-1:0][CHK_PW-1:0] wr_chk_i
);

  // ---------------------------------------------------------------------------
  // 存储体：STORE_W = 数据 + 可选校验位
  // 综合映射为寄存器阵列；PD 阶段整体替换为工艺库宏（宽度/深度由 inventory 固定）。
  // ---------------------------------------------------------------------------
  logic [STORE_W-1:0] mem [0:DEPTH-1];

  // 仿真预置：只在 `ifdef SIM` 下存在，综合无任何 initial。
  // 用 INIT_ZERO 区分「全 0 预置（便于波形判读）」与「全 X（与门级未初始化一致）」。
`ifdef SIM
  integer init_i;
  initial begin
    for (init_i = 0; init_i < DEPTH; init_i = init_i + 1) begin
      mem[init_i] = INIT_ZERO ? {STORE_W{1'b0}} : {STORE_W{1'bx}};
    end
  end
`endif

  // ---------------------------------------------------------------------------
  // 校验编解码辅助：
  //   gen_chk  写侧：parity 模式按整字重算；外部 ECC 模式直通 wr_chk_i
  //   chk_bad  读侧：parity 模式比对分组奇偶；外部 ECC 模式由消费方给判定
  // 边界：WIDTH 不是 CHK_GRAN 整数倍时，末组只覆盖剩余位（不补 0）。
  // ---------------------------------------------------------------------------
  function automatic logic [CHK_PW-1:0] gen_chk(input logic [WIDTH-1:0] d,
                                                input logic [CHK_PW-1:0] ext);
    logic [CHK_PW-1:0] c;
    logic              p;
    c = ext;
    if (CHK_MODE == 1) begin
      for (int g = 0; g < CHK_UNITS; g = g + 1) begin
        p = 1'b0;
        for (int b = 0; b < CHK_GRAN; b = b + 1) begin
          if ((g * CHK_GRAN + b) < WIDTH) begin
            p = p ^ d[g*CHK_GRAN+b];
          end
        end
        c[g] = p;
      end
    end
    return c;
  endfunction

  function automatic logic chk_bad(input logic [STORE_W-1:0] w);
    logic bad;
    logic p;
    bad = 1'b0;
    if (CHK_MODE == 1) begin
      for (int g = 0; g < CHK_UNITS; g = g + 1) begin
        p = 1'b0;
        for (int b = 0; b < CHK_GRAN; b = b + 1) begin
          if ((g * CHK_GRAN + b) < WIDTH) begin
            p = p ^ w[g*CHK_GRAN+b];
          end
        end
        bad = bad | (p != w[WIDTH+g]);
      end
    end
    return bad;
  endfunction

  // 数据 + 校验位打包 / 拆包：CHK_MODE=0 时校验位宽为 0，不产生任何拼接。
  function automatic logic [STORE_W-1:0] pack_word(input logic [WIDTH-1:0]  d,
                                                   input logic [CHK_PW-1:0] c);
    logic [STORE_W-1:0] r;
    r = '0;
    r[WIDTH-1:0] = d;
    for (int i = 0; i < CHK_W; i = i + 1) begin
      r[WIDTH+i] = c[i];
    end
    return r;
  endfunction

  function automatic logic [CHK_PW-1:0] get_chk(input logic [STORE_W-1:0] w);
    logic [CHK_PW-1:0] c;
    c = '0;
    for (int i = 0; i < CHK_W; i = i + 1) begin
      c[i] = w[WIDTH+i];
    end
    return c;
  endfunction

  // 写掩码合并：strb[m] = 1 时整体替换第 m 个 MASK_GRAN 位片，否则保留旧值。
  function automatic logic [WIDTH-1:0] merge_word(input logic [WIDTH-1:0] old_w,
                                                  input logic [WIDTH-1:0] new_w,
                                                  input logic [STRB_W-1:0] strb);
    logic [WIDTH-1:0] r;
    r = old_w;
    for (int m = 0; m < STRB_W; m = m + 1) begin
      if (strb[m]) begin
        r[m*MASK_GRAN +: MASK_GRAN] = new_w[m*MASK_GRAN +: MASK_GRAN];
      end
    end
    return r;
  endfunction

  // ---------------------------------------------------------------------------
  // 写口组：每拍按各写口独立提交，校验位与数据同拍更新（parity 为整字重算）。
  // 前置条件：wr_strb_i 的位宽 = WIDTH / MASK_GRAN；wr_en_i=0 时其余写作废。
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk_i) begin
    for (int w = 0; w < WR_PORTS; w = w + 1) begin
      if (wr_en_i[w]) begin
        logic [WIDTH-1:0] wd;
        wd = merge_word(mem[wr_addr_i[w]][WIDTH-1:0], wr_data_i[w], wr_strb_i[w]);
        mem[wr_addr_i[w]] <= pack_word(wd, gen_chk(wd, wr_chk_i[w]));
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 读口组（按 RDLAT 分三种实现）
  //   公共语义：Q 保持（I-1）、读错误注入只作用于输出（I-3）、
  //   WR_BYPASS=1 时读取同拍同址写口的新值。
  // ---------------------------------------------------------------------------

  // 组合读辅助：返回含校验位的整字，并在 WR_BYPASS 时叠加同拍写口结果。
  // 只在读口被采样时调用（由下方 always_ff/always_comb 保证），不是独立寄存器。
  function automatic logic [STORE_W-1:0] read_word(input logic [ADDR_W-1:0] a);
    logic [STORE_W-1:0] w;
    w = mem[a];
    if (WR_BYPASS) begin
      for (int p = 0; p < WR_PORTS; p = p + 1) begin
        if (wr_en_i[p] && (wr_addr_i[p] == a)) begin
          logic [WIDTH-1:0] wd;
          wd = merge_word(w[WIDTH-1:0], wr_data_i[p], wr_strb_i[p]);
          w  = pack_word(wd, gen_chk(wd, wr_chk_i[p]));
        end
      end
    end
    return w;
  endfunction

  generate
    if (RDLAT == 0) begin : g_rd_comb
      // flop 阵列（uBTB / T0 / ITTAGE / PRF）：同拍出数，调用方自行对齐流水。
      // RDLAT=0 没有输出寄存器，`rd_en_i=0` 时把输出驱动为 0（未选通），
      // 这样 rd_en 仍参与功能、且不会把上一次的地址数据留在总线上。
      always_comb begin
        for (int p = 0; p < RD_PORTS; p = p + 1) begin
          logic [STORE_W-1:0] w;
          logic [WIDTH-1:0]   d;
          w = read_word(rd_addr_i[p]);
          d = w[WIDTH-1:0] ^ rd_flip_i[p];
          rd_data_o[p]    = rd_en_i[p] ? d : {WIDTH{1'b0}};
          rd_data_pre_o[p] = rd_data_o[p];   // RDLAT=0 本就组合，pre 同值
          rd_chk_o[p]     = rd_en_i[p] ? get_chk(w) : {CHK_PW{1'b0}};
          rd_chk_err_o[p] = rd_en_i[p]
                            ? ((CHK_MODE == 1) ? chk_bad(pack_word(d, get_chk(w)))
                                               : ((CHK_MODE == 2) ? rd_chk_err_i[p] : 1'b0))
                            : 1'b0;
        end
      end
    end else if (RDLAT == 1) begin : g_rd_lat1
      // 读数据寄存一拍；rd_en=0 时保持（Q 保持）。
      // rd_data_pre_o = **寄存器之前的组合读出**（rd_en 选通时 = d，同拍可见）；
      // 仅供读出同拍比较类消费者（I-310：当前唯一 = BTB way_hit 预比较）。
      always_comb begin
        for (int p = 0; p < RD_PORTS; p = p + 1) begin
          logic [STORE_W-1:0] wpre;
          logic [WIDTH-1:0]   dpre;
          wpre = read_word(rd_addr_i[p]);
          dpre = wpre[WIDTH-1:0] ^ rd_flip_i[p];
          rd_data_pre_o[p] = rd_en_i[p] ? dpre : {WIDTH{1'b0}};
        end
      end
      always_ff @(posedge clk_i) begin
        for (int p = 0; p < RD_PORTS; p = p + 1) begin
          if (rd_en_i[p]) begin
            logic [STORE_W-1:0] w;
            logic [WIDTH-1:0]   d;
            w = read_word(rd_addr_i[p]);
            d = w[WIDTH-1:0] ^ rd_flip_i[p];
            rd_data_o[p]    <= d;
            rd_chk_o[p]     <= get_chk(w);
            rd_chk_err_o[p] <= (CHK_MODE == 1) ? chk_bad(pack_word(d, get_chk(w)))
                                               : ((CHK_MODE == 2) ? rd_chk_err_i[p] : 1'b0);
          end
        end
      end
    end else begin : g_rd_lat2
      // 第 1 拍寄存地址/使能/注入；第 2 拍出数。对应 L2 TAG/DATA 宏的 2 拍访问。
      logic [RD_PORTS-1:0]             en_q;
      logic [RD_PORTS-1:0][ADDR_W-1:0] addr_q;
      logic [RD_PORTS-1:0][WIDTH-1:0]  flip_q;
      // I-310：RDLAT=2 无"读出同拍"语义 ⇒ rd_data_pre_o 恒 0（消费方禁止使用）
      assign rd_data_pre_o = '0;
      always_ff @(posedge clk_i) begin
        en_q   <= rd_en_i;
        addr_q <= rd_addr_i;
        flip_q <= rd_flip_i;
      end
      always_ff @(posedge clk_i) begin
        for (int p = 0; p < RD_PORTS; p = p + 1) begin
          if (en_q[p]) begin
            logic [STORE_W-1:0] w;
            logic [WIDTH-1:0]   d;
            w = read_word(addr_q[p]);
            d = w[WIDTH-1:0] ^ flip_q[p];
            rd_data_o[p]    <= d;
            rd_chk_o[p]     <= get_chk(w);
            rd_chk_err_o[p] <= (CHK_MODE == 1) ? chk_bad(pack_word(d, get_chk(w)))
                                               : ((CHK_MODE == 2) ? rd_chk_err_i[p] : 1'b0);
          end
        end
      end
    end
  endgenerate

  // ---------------------------------------------------------------------------
  // 参数合法性断言（elaboration 期；lint 可见，避免误用导致静默错误）
  //   边界：WIDTH % MASK_GRAN != 0 时 STRB_W 会截断，必须显式失败。
  // ---------------------------------------------------------------------------
  // synopsys translate_off
  initial begin
    if ((WIDTH % MASK_GRAN) != 0) begin
      $error("openpif_sram_model: WIDTH=%0d 不是 MASK_GRAN=%0d 的整数倍", WIDTH, MASK_GRAN);
    end
    if (RDLAT > 2) begin
      $error("openpif_sram_model: RDLAT=%0d 超出 0/1/2", RDLAT);
    end
  end
  // synopsys translate_on

endmodule

`endif  // OPENPIF_SRAM_MODEL_SV
