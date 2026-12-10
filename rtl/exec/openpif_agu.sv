// openpif_agu.sv — 地址生成单元（E1，2 lane 独立）
//
// 职责
//   每个 lane 一个 64 位加法器：`vaddr = base + offset`（rs1 + imm，或
//   base + index），截断到 VA_W；同拍给出跨 4 KB 边界标志 `cross4k` 与非对齐
//   标志，供 LSU 决定拆分访问 / 直接报 misaligned（memory.md §4/§11）。
//   `cross4k` 的判据按最终的 `vaddr[11:0] + bytes - 1 > 0xFFF`：地址进位已
//   含在 64 位加法里，因此不受 base/offset 的低位拆分影响。
//
// 时钟 / 复位
//   纯组合模块，无时钟、无复位、无内部状态；`o_addr_valid` 与输入 valid 同拍，
//   地址在 E1 末被打入 LSU 的 E2 级（本模块不做寄存）。
//
// 关键不变量
//   - 2 lane 完全独立：无跨 lane 依赖，lane1 的存在只为满足 2 mem uop/拍。
//   - `cross4k` 只由 `vaddr[11:0]` 与访问字节数决定；大小 1/2/4/8 一一对应
//     `mem_size_e`（MEM_B/H/W/D）。
//   - `misaligned` 按大小取低位与掩码：B→恒 0，H→bit0，W→bit1:0，D→bit2:0。
//     跨 4 KB 与"非对齐"是两个独立判定，二者可同时为真（memory.md §11 要求
//     跨页优先报 misaligned，由 LSU 按优先级链处理）。
//   - `is_store` 纯透传，不参与地址计算。
//   - `canon_fault_o`（I-206 数据侧）：Sv39 生效（`canon_en_i=1`）时，64 位加法
//     **结果**的高位 `sum[63:VA_W]` 必须等于 `sum[VA_W-1]` 的符号扩展，否则该
//     访问的 VA 非 canonical ⇒ 必须报 load/store page fault（cause 13/15），
//     `mtval` = 该 64 位 VA（高位由 `vaddr_hi_o` 送出）。
//     只吃加法器输出的高 25 位，**不进地址通路**：`vaddr_o` 一位都不变（→ LSU 的
//     `cand[].va`/DTLB 请求/PA 计算），新判定只驱动 fault 位（见 §1 的时序论证）。
//     `canon_en_i=0`（Bare / M 态 satp=0）时恒 0：Bare 模式没有 canonical 概念，
//     把 39 位物理地址误判成缺页会把整条 M 态通路打断。
//
// @spec-ref spec/design/microarch/backend.md §5.2（`ex_agu` 双 lane base+offset 与 cross4k）
// @spec-ref spec/isa/priv.md（Sv39：VA 非 canonical ⇒ 取指/访存 page fault，mtval=VA）
// @spec-ref spec/design/microarch/memory.md §4（AGU、非对齐判定、窗口拆分）
// @spec-ref spec/design/microarch/memory.md §11（跨 4 KB 直接 cause 4/6）
// @spec-invariant 地址加法在 64 位域内完成后才截断到 VA_W：这样 `vaddr` 与
//   跨页判定一致，且不会因先截断丢掉 bit12 的进位。
// @agent-caution 跨 4 KB 的"拆两次访问"由 LSU 执行；本模块只报标志，不产生第二
//   地址。若将来支持 16 B/32 B 向量访问，`cross4k` 的字节数掩码必须同步加宽。

module openpif_agu import openpif_params_pkg::*, openpif_types_pkg::*; (
    input  logic [1:0]              valid_i,
    input  logic [1:0][63:0]        base_i,
    input  logic [1:0][63:0]        offset_i,
    // I-206 数据侧：Sv39 分页生效（satp.MODE=8）时为 1 ⇒ 判定 VA 的 canonical。
    //   Bare/关分页恒 0（见文件头"关键不变量"最后一条）。
    input  logic                    canon_en_i,
    input  mem_size_e [1:0]         size_i,
    input  logic [1:0]              is_store_i,
    output logic [1:0]              addr_valid_o,
    output logic [1:0][VA_W-1:0]    vaddr_o,
    // I-206：非 canonical VA（仅 `canon_en_i && valid_i` 时可能为 1）与其高位
    output logic [1:0]              canon_fault_o,
    output logic [1:0][63-VA_W:0]   vaddr_hi_o,
    output logic [1:0]              cross4k_o,
    output logic [1:0]              misaligned_o,
    output logic [1:0]              is_store_o
);

  localparam int LANES = 2;

  logic [LANES-1:0][63:0]     sum_v;
  logic [LANES-1:0][11:0]     off_v;        // vaddr[11:0]
  logic [LANES-1:0][2:0]      bytes_m1_v;   // 访问字节数 - 1
  logic [LANES-1:0][12:0]     end_off_v;    // off + bytes - 1（含 carry）
  // I-206 数据侧：64 位和的高位与其符号扩展的逐位异或归约
  logic [LANES-1:0][63-VA_W:0] hi_v;
  logic [LANES-1:0]            canon_bad_v;

  always_comb begin
    sum_v       = '0;
    off_v       = '0;
    bytes_m1_v  = '0;
    end_off_v   = '0;
    hi_v        = '0;
    canon_bad_v = '0;
    addr_valid_o = '0;
    vaddr_o      = '0;
    canon_fault_o = '0;
    vaddr_hi_o    = '0;
    cross4k_o    = '0;
    misaligned_o = '0;
    is_store_o   = '0;

    for (int l = 0; l < LANES; l++) begin
      sum_v[l] = base_i[l] + offset_i[l];
      vaddr_o[l] = sum_v[l][VA_W-1:0];
      off_v[l]   = sum_v[l][11:0];

      // 25 XOR + 25 输入 OR（≈2 级，纯组合）；只挂在加法器输出的高位上，
      // `vaddr_o` 的 39 位通路不经过这里（见文件头）。
      hi_v[l]        = sum_v[l][63:VA_W];
      canon_bad_v[l] = |(hi_v[l] ^ {(64-VA_W){sum_v[l][VA_W-1]}});
      vaddr_hi_o[l]  = hi_v[l];
      canon_fault_o[l] = valid_i[l] && canon_en_i && canon_bad_v[l];

      unique case (size_i[l])
        MEM_B: bytes_m1_v[l] = 3'd0;
        MEM_H: bytes_m1_v[l] = 3'd1;
        MEM_W: bytes_m1_v[l] = 3'd3;
        MEM_D: bytes_m1_v[l] = 3'd7;
      endcase

      // {1'b0, off[11:0]} + {10'b0, bytes-1}：bit12 即跨页进位。
      end_off_v[l] = {1'b0, off_v[l]} + {{10{1'b0}}, bytes_m1_v[l]};

      addr_valid_o[l] = valid_i[l];
      cross4k_o[l]    = end_off_v[l][12];
      misaligned_o[l] = |(sum_v[l][2:0] & bytes_m1_v[l]);
      is_store_o[l]   = is_store_i[l];
    end
  end

endmodule
