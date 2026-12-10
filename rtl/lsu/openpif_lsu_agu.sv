// openpif_lsu_agu.sv — 双 lane 地址生成（memory.md §4 `E1`）
//
// 职责
//   `va = base + imm`（两个独立加法器）+ 窗口偏移/字节使能/跨 16 B 窗口拆分/
//   跨 4 KB 判定/AMO 自然对齐判定。纯组合，输入来自 I1 发射端口，输出在 I1
//   末随流水寄存器进 `E1`；不在本模块内寄存。
//
//   CustMemIdx（索引寻址）：`idx_en_i=1` 时地址改为 `base + (idx << imm2)`
//   —— 索引值来自第二源通路（load 的 rs2），`idx_sh_i` = imm2（0..3）。加法器
//   仍是一个：移位是布线（2 bit 选择），没有第二级加法。
//
// 时钟 / 复位
//   无（纯组合模块；调用方负责寄存）。
//
// 关键不变量
//   I-1 `cross_win` 表示访问需要拆成两个 16 B 窗口（`be_lo` + `be_hi`）；
//       拆分不保证原子（RVWMO 允许，memory.md §11）。
//   I-2 `cross4k` 表示访问跨 4 KB 页边界：直接产生 cause 4/6，**不**拆页
//       （memory.md §11），调用方不得再发第二次访问。
//   I-3 `misalign` 在 `amo_i=1`（AMO/LR/SC）时按自然对齐判定；`fp_i=1` 且宽度为
//       8 B（fld/fsd）时必须 8 B 对齐（cause 4/6）。其余普通 load/store（含 flw/fsw）
//       允许任意非对齐（memory.md §11）。
//   I-4 尺寸非法（nbytes=0）时 `cross_win/cross4k/misalign` 均为 0，由调用方
//       按非法指令/异常处理。
//   I-5 块内只用局部量 `sum_va`，不读回本块刚写的输出口 `va_o`（回读 = 自依赖边）。
//       本模块本身没有环；`va_o` 若被外部组合送回输入（例如送进 LSQ 的分配写数据、
//       再旁路回 replay 读口），Verilator 会把这个自依赖边串成 UNOPTFLAT 环。
//
// @spec-ref spec/design/microarch/memory.md §4（AGU、窗口拆分）、§11（非对齐/跨页）
// @spec-ref spec/design/microarch/interface.md §6（E1 组合预算）
// @agent-caution 4 KB 判定必须在 VA 侧完成（PA 尚未翻译时就要拒绝拆页请求），
//   不要改成 `pa` 判定，否则 DTLB miss 的请求会漏判。

module openpif_lsu_agu
  import openpif_params_pkg::*;
  import openpif_lsu_pkg::*;
(
    input  logic [1:0][VA_W-1:0] base_i,
    input  logic [1:0][63:0]     imm_i,
    // 索引寻址（CustMemIdx）：`idx_en_i=1` 时忽略 `imm_i`，用
    //   `idx_i << idx_sh_i` 作为加数（`idx_sh_i` = imm2 ∈ 0..3）。
    input  logic [1:0][63:0]     idx_i,
    input  logic [1:0][1:0]      idx_sh_i,
    input  logic [1:0]           idx_en_i,
    input  logic [1:0][1:0]      size_i,      // mem_size_e 编码
    input  logic [1:0]           amo_i,       // AMO/LR/SC：要求自然对齐
    input  logic [1:0]           fp_i,        // FP 访存：8 B（fld/fsd）必须 8 B 对齐
    // mxstatus.MM（非对齐访存使能）：0 = 任何非对齐普通访问都 cause 4/6；
    //   1 = 普通整数访问允许非对齐（由 16 B 窗口/跨页两拍机制完成）。
    //   AMO/LR/SC 与 FP 8 B 不受此位影响（始终要求自然对齐）。
    input  logic                 mm_i,
    output logic [1:0][VA_W-1:0] va_o,
    output logic [1:0][3:0]      off_o,
    output logic [1:0][3:0]      nbytes_o,
    output logic [1:0][15:0]     be_lo_o,
    output logic [1:0][15:0]     be_hi_o,
    output logic [1:0]           cross_win_o,
    output logic [1:0]           cross4k_o,
    output logic [1:0]           misalign_o
);


  // 组合临时量（在 always_comb 顶部统一赋默认值，避免 latch）
  logic [VA_W:0]  sum_va  [1:0];
  logic [VA_W-1:0] addend [1:0];
  logic [31:0]    be32    [1:0];
  logic [4:0]     win_end [1:0];
  logic [12:0]    pg_end  [1:0];
  logic [2:0]     align_mask [1:0];
  // 输出口的局部映像：块内一律读这两个局部量，绝不回读输出口（见 I-5）
  logic [3:0]     off_c   [1:0];
  logic [3:0]     nb_c    [1:0];

  always_comb begin
    va_o         = '0;
    off_o        = '0;
    nbytes_o     = '0;
    be_lo_o      = '0;
    be_hi_o      = '0;
    cross_win_o  = '0;
    cross4k_o    = '0;
    misalign_o   = '0;
    for (int l = 0; l < 2; l++) begin
      sum_va[l]     = '0;
      addend[l]     = '0;
      be32[l]       = '0;
      win_end[l]    = '0;
      pg_end[l]     = '0;
      align_mask[l] = '0;
      off_c[l]      = '0;
      nb_c[l]       = '0;
    end

    for (int l = 0; l < 2; l++) begin
      // 地址：加数先截到 VA 位宽（显式），再做 VA_W 位加法。
      //   普通访存 = 符号扩展的字节偏移；索引访存 = `idx << imm2`
      //   （CustMemIdx 的 `rs1 + (rs2 << imm2)`，isa.md §2.9）。
      addend[l] = idx_en_i[l] ? (idx_i[l][VA_W-1:0] << idx_sh_i[l])
                              : imm_i[l][VA_W-1:0];
      sum_va[l] = {1'b0, base_i[l]} + {1'b0, addend[l]};
      va_o[l]   = sum_va[l][VA_W-1:0];

      // 后续所有判定都只读局部量 `sum_va` / `nb_c` / `off_c`，不回读本块刚写的输出口
      // `va_o` / `nbytes_o` / `off_o`（块内回读输出 = 自依赖边；外部一旦把 `va_o`
      // 组合送回输入，这条边就会被串成 UNOPTFLAT 环，见 I-5）。
      nb_c[l]     = lsu_size_bytes(size_i[l]);
      nbytes_o[l] = nb_c[l];
      off_c[l]    = sum_va[l][3:0];
      off_o[l]    = off_c[l];

      // 窗口字节使能：{be_hi, be_lo} = ones(nbytes) << off
      be32[l]     = lsu_byte_mask(off_c[l], nb_c[l]);
      be_lo_o[l]  = be32[l][15:0];
      be_hi_o[l]  = be32[l][31:16];

      // 跨 16 B 窗口：off + nbytes > 16
      win_end[l]  = {1'b0, off_c[l]} + {1'b0, nb_c[l]};
      cross_win_o[l] = (win_end[l] > 5'd16) && (nb_c[l] != 4'd0);

      // 跨 4 KB：va[11:0] + nbytes > 0x1000
      pg_end[l]   = {1'b0, sum_va[l][11:0]} + {9'd0, nb_c[l]};
      cross4k_o[l] = (pg_end[l] > 13'h1000) && (nb_c[l] != 4'd0);

      // 自然对齐检查：
      //   AMO/LR/SC：任意宽度都要求自然对齐 -> cause 6/4（memory.md §11）
      //   FP 8 B 访存（fld/fsd）：要求 8 B 对齐，否则 cause 4（load）/6（store）
      //   普通整数/4 B FP 访存：**MX.MM=0 时非对齐必须 trap**（spec/ip/csr.md:157
      //     「MM = 非对齐访问使能，默认 1」）；MM=1 时允许（16 B 窗口 / 跨页两拍）。
      align_mask[l] = 3'(nb_c[l][2:0] - 3'd1);
      misalign_o[l] = (nb_c[l] != 4'd0) &&
                      ((amo_i[l] && ((sum_va[l][2:0] & align_mask[l]) != 3'd0)) ||
                       (!amo_i[l] && fp_i[l] && (nb_c[l] == 4'd8) &&
                        (sum_va[l][2:0] != 3'd0)) ||
                       (!amo_i[l] && !mm_i && ((sum_va[l][2:0] & align_mask[l]) != 3'd0)));
    end
  end

endmodule
