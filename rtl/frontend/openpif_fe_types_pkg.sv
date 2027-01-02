// openpif_fe_types_pkg.sv — frontend 内部数据结构（非跨 block 契约）
//
// 职责
//   定义只在 rtl/frontend/ 内部流通的两种载体：
//     fe_ibuf_entry_t  —— ibuf 项（frontend.md §5 表：1 entry = 1 条指令）
//     fe_loop_uop_t    —— loop buffer 项（frontend.md §6：{pc, inst, 后继 PC}）
//   跨 block 的载波仍只从 openpif_types_pkg 取（uop_t / fetch_pkt_t）；
//   本 package 不引入新的跨 block 字段，改动只影响 rtl/frontend/。
//
// 时钟 / 复位
//   纯类型定义，无逻辑。
//
// 参数
//   位宽全部由 openpif_params_pkg 推导，禁止在此写字面魔法数。
//
// @spec-ref spec/design/microarch/frontend.md §5（ibuf 项字段）
// @spec-ref spec/design/microarch/frontend.md §6（loop buffer 条目）
// @spec-invariant 预译码位是 D1 之前的"影子"信息，只用于 loop buffer/BPU 早更新，
//   不得替代 D2 的 uop 译码结论（frontend.md §5 第 3 条）。
// @agent-caution 若把这些类型提升为跨 block 契约，必须先改 interface.md §4 并通知
//   rename/BPU owner；否则会出现两处同名不同义的结构。
package openpif_fe_types_pkg;
  import openpif_params_pkg::*;

  // FTQ_ENTRIES / FTQ_ID_W 已上移到 openpif_params_pkg（唯一数值来源）。
  localparam int IBUF_ENTRIES = 48;
  localparam int IBUF_IDX_W   = $clog2(IBUF_ENTRIES);
  localparam int IBUF_UOP_CREDIT = 72;
  localparam int IBUF_CREDIT_W   = $clog2(IBUF_UOP_CREDIT + 1);
  localparam int IBUF_WR_PORTS   = FETCH_INST;   // 12 条/拍写入
  localparam int IBUF_RD_PORTS   = CORE_WIDTH;   // 6 条/拍给 D1
  localparam int LOOP_RD_PORTS   = 8;            // 8 uop/拍读出（frontend.md §6）
  localparam int LOOP_WR_PORTS   = CORE_WIDTH;   // D1 影子填充 6 uop/拍

  // 16 bit 槽预译码（frontend.md §5 第 3 条）：不展开 uop。
  typedef struct packed {
    logic is_branch;
    logic is_jalr;
    logic is_call;
    logic is_ret;
    logic is_csr;
    logic is_fence_i;
  } fe_pred_t;

  // ibuf 项：1 条指令（frontend.md §5 表）。
  typedef struct packed {
    logic [VA_W-1:0] pc;
    logic [31:0]     inst;
    logic [1:0]      len;        // 2 或 4 字节
    logic [1:0]      uop_cnt;    // 多 uop 指令的信用预占
    logic [FTQ_ID_W-1:0] ftq_id;
    fe_pred_t        pred;
  } fe_ibuf_entry_t;

  // loop buffer 项：{pc, inst, 后继 PC} + 长度/分支位（frontend.md §6）。
  typedef struct packed {
    logic [VA_W-1:0] pc;
    logic [31:0]     inst;
    logic [1:0]      len;
    logic [VA_W-1:0] next_pc;
    logic            is_branch;
  } fe_loop_uop_t;

  // -------------------------------------------------------------------------
  // 指令元信息（预译码 / 长度 / uop 信用）
  // -------------------------------------------------------------------------
  // 三个函数是前端唯一实现点：取指侧（f4_align 写 ibuf）与 loop buffer 命中侧
  // （写回 ibuf 时无预译码位可用，只能从 inst 重算）必须给出完全相同的位。
  // 否则同一条指令经 "普通取指" 与 "loop 命中" 两路进 ibuf 会带不同 pred/uop_cnt，
  // D1 之后的 BPU 早更新与信用记账会分叉（N-03/N-04）。
  /* verilator lint_off UNUSEDSIGNAL */  // 形参按编码字段切片使用
  function automatic fe_pred_t fe_predecode(input logic [31:0] inst, input logic [1:0] len);
    fe_pred_t p;
    logic [6:0] opc;
    logic [2:0] f3;
    logic [4:0] rd;
    logic [4:0] rs1;
    p = '0;
    opc = inst[6:0];
    f3  = inst[14:12];
    rd  = inst[11:7];
    rs1 = inst[19:15];
    if (len == 2'd2) begin
      case (inst[1:0])
        2'b01: begin
          p.is_branch = (inst[15:13] == 3'b101) ||   // C.J
                        (inst[15:13] == 3'b110) ||   // C.BEQZ
                        (inst[15:13] == 3'b111);     // C.BNEZ
          p.is_call   = (inst[15:13] == 3'b001);     // RV32 C.JAL（RV64 为 C.ADDIW）
        end
        2'b10: begin
          if (f3 == 3'b100) begin
            p.is_jalr = 1'b1;
            p.is_call = inst[12];
            p.is_ret  = !inst[12] && (inst[11:7] == 5'd1 || inst[11:7] == 5'd5);
          end
        end
        default: p = '0;
      endcase
    end else begin
      case (opc)
        7'h6f: begin   // JAL
          p.is_branch = 1'b1;
          p.is_call   = (rd == 5'd1);
        end
        7'h67: begin   // JALR
          p.is_branch = 1'b1;
          p.is_jalr   = 1'b1;
          p.is_call   = (rd == 5'd1);
          p.is_ret    = (rd == 5'd0) && (rs1 == 5'd1 || rs1 == 5'd5);
        end
        7'h63: p.is_branch = 1'b1;                       // BRANCH
        7'h73: p.is_csr = (f3 != 3'b000);                 // SYSTEM（非 ecall/ebreak）
        7'h0f: p.is_fence_i = (f3 == 3'b001);             // fence.i
        default: p = '0;
      endcase
    end
    fe_predecode = p;
  endfunction

  // 预译码位的打包形式（ibuf 项里的 6 bit：{branch,jalr,call,ret,csr,fence_i}）。
  function automatic logic [5:0] fe_predecode_bits(input logic [31:0] inst, input logic [1:0] len);
    fe_pred_t p;
    p = fe_predecode(inst, len);
    fe_predecode_bits = {p.is_branch, p.is_jalr, p.is_call, p.is_ret, p.is_csr, p.is_fence_i};
  endfunction

  // 指令字节长度：`len` 的 2 bit 编码里 0 表示 4 字节、2 表示 2 字节
  // （与 f4_align 的 `al_ilen` 一致，见 frontend.md §5）。
  function automatic logic [2:0] fe_len_bytes(input logic [1:0] len);
    fe_len_bytes = (len == 2'd0) ? 3'd4 : 3'd2;
  endfunction

  // uop 信用预占（frontend.md §5/§7）：AMO 与双精度 store 各占 2 个 ibuf 信用。
  // 这是 **流水占用预留**，不是"让 rename 把一条指令拆成两个 uop"的请求；
  // 拆分位置在 rename/dispatch（dec_lane 的 `uop_idx` 恒 0）——见 N-04 说明。
  function automatic logic [1:0] fe_uop_count(input logic [31:0] inst, input logic [1:0] len);
    fe_uop_count = 2'd1;
    if (len == 2'd0) begin   // 4 字节编码
      if (inst[6:0] == 7'h2f) fe_uop_count = 2'd2;                        // AMO
      else if (inst[6:0] == 7'h23 && inst[14:12] == 3'b011) fe_uop_count = 2'd2; // SD
    end
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

endpackage
