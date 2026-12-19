// @@GENERATED_BANNER@@
// openpif_sram_lq.sv — load queue 项阵列（128 × 167 bit）的**真实同步宏模型**
//
// 职责
//   `openpif_lq` 的项存储：按 lq 索引保存 `lsu_lq_entry_t`（=167 bit）。阵列只存
//   **分配时快照**（payload 字段分配后不变）；valid/completed/committed/replay_*/
//   wait_* 等活跃位在 `openpif_lq` 的 flop 影子里，不回写阵列。
//
// 视图（双视图契约，见 rtl/mem/README.md）
//   本文件是**仿真模型**：存储器用变量数组建模，存储与读/写时序全部在
//   `ifndef SYNTHESIS` 内 —— 它不是可综合的触发器阵列。
//   综合视图是 `rtl/mem/openpif_sram_lq_bb.sv`：由 utils/gen_sram.py 从本文件的
//   module 头生成的 `(* blackbox *)` 端口壳（零存储/零逻辑），DC 只读它；
//   面积与 `clk→data` 同步读弧由工艺库宏的 Liberty 提供。
//   `utils/synth/gen_filelist.py --sram-view blackbox` 生成的
//   `logs/synth/sram_blackbox/openpif_sram_lq.sv` 是同一壳体（模块名不带 _bb）。
//
// 时钟 / 复位
//   单时钟 `clk_i`；无复位端口（sram_list.md §1.1：宏端口只有 A/D/WEN*/CEN*/CLK/Q）。
//   清空走 free-list / flush 的逐项写路径，阵列本身不带上电复位。
//
// 端口（真实宏口径：2R2W，整字写，无校验位）
//   rd_en_i[p] / rd_addr_i[p] → rd_data_o[p]   p = 0,1
//   wr_en_i[p] / wr_addr_i[p] / wr_data_i[p]   p = 0,1
//   `openpif_lq` 只用写口做分配、只用读口 0 取 replay 选中的项；读口 1 接常量
//   （`rd_en_i[1]=0`，输出保持）。
//
// 时序（I-1/I-2/I-3，与 spec/design/microarch/memory.md §3 对应）
//   I-1 **RDLAT=%(rdlat)s（同步读）**：第 T 拍采样 `rd_en_i[p]&rd_addr_i[p]`，数据在
//       T+1 拍有效；`rd_en_i[p]=0` 的拍 `rd_data_o[p]` 保持（真实宏 CEN 无效时 Q 保持）。
//       消费方必须把自己的地址/选择流水与这级读寄存对齐。
//   I-2 **写后读（WR_BYPASS=0）**：T 拍写、T 拍同址读 ⇒ T+1 读到写前值；T+1 拍
//       同址读 ⇒ T+2 读到新值。LQ 的分配写与 replay 读天然相隔 ≥2 拍（读口的
//       选择要求 `vld_q=1`，而 `vld_q` 与阵列写在同沿置位），故**不需要**写数据
//       旁路；payload 分配后不变，读回的永远是正式内容。
//       **没有 `all_o`**：128 项一拍全量直通在真实宏上不存在。老化/扫描所需的
//       比较字段（`rob_tag`/`seq`）与有效位在 `openpif_lq` 的 flop 影子里
//       （每项 8+16 bit），不从阵列取全量视图。仿真白盒断言经
//       `(* public_flat_rd *) mem` 后门直接看存储（仅仿真；DC 视图不含该数组）。
//   I-3 写口只有 2 个、整字写：LQ 每拍最多 2 次分配（2 lane），且**只写 alloc**
//       （就地更新全部留在 flop 影子）⇒ 不需要读—改—写。同拍两写口同址时写口 1 胜
//       （正常使用地址互异，不依赖该行为）。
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
// @spec-ref spec/design/microarch/memory.md §3（LQ 项与 replay 队列）
// @spec-ref spec/ip/logic_implementation_guideline.md §6（≥1 Kbit 阵列必须生成/登记）
// @agent-caution 本模型不是时序模型：RDLAT 只表达拍数，不建模 setup/hold、Q 保持的
//   电气条件与宏的 1 拍访问窗口；PD 换宏后必须重跑 unit TB 与 CoreMark 拍数对比。

module openpif_sram_lq (
    input  logic                        clk_i,
    // 读口（2）：同步读，RDLAT=%(rdlat)s
    input  logic [1:0]                  rd_en_i,
    input  logic [1:0][%(addr_msb)s:0]  rd_addr_i,
    output logic [1:0][%(w_msb)s:0]     rd_data_o,
    // 写口（2）：分配
    input  logic [1:0]                  wr_en_i,
    input  logic [1:0][%(addr_msb)s:0]  wr_addr_i,
    input  logic [1:0][%(w_msb)s:0]     wr_data_i
);

  localparam int DEPTH = %(depth)s;
  localparam int AW    = %(addr_n)s;
  localparam int DW    = %(w_n)s;
  localparam int RDLAT = %(rdlat)s;   // 1 = 读出数据寄存（本模型固定实现该档）

`ifndef SYNTHESIS
  // SIM-only 存储：变量数组（不是触发器阵列）。`public_flat_rd` 让父模块的
  // I-8 白盒断言可以经层次名读（Verilator 无 --public-flat-rw 也可用；VCS 忽略该属性）。
  (* public_flat_rd *) logic [DW-1:0] mem [DEPTH];

  // 同步写：沿写；同拍两写口同址时编号大者胜（与真实宏的双写口仲裁一致）。
  always @(posedge clk_i) begin
    for (int p = 0; p < 2; p = p + 1) begin
      if (wr_en_i[p]) mem[wr_addr_i[p]] <= wr_data_i[p];
    end
  end

  // 同步读（RDLAT=1）：沿采样地址，数据次拍有效；未使能拍保持（Q hold）。
  // 读与写在同一沿：非阻塞读拿到的是沿前的存储内容（WR_BYPASS=0 语义）。
  always @(posedge clk_i) begin
    for (int p = 0; p < 2; p = p + 1) begin
      if (rd_en_i[p]) rd_data_o[p] <= mem[rd_addr_i[p]];
    end
  end
`else
  // 综合视图占位：DC 的 blackbox 视图不读本文件（见 logs/synth/sram_blackbox/），
  // 这里保持空体，确保本文件即使被误收进文件表也不会推断出任何 DFF。
`endif

endmodule
