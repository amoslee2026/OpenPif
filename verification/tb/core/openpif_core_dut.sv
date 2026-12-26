// openpif_core_dut.sv — 核心级 harness 的默认 DUT：最小 RV64 解释器（桩）
//
// 存在的理由
//   `rtl/core/openpif_core_top.sv` 尚未落地，而 harness（AXI 内存模型 / ELF 装载 /
//   tohost 退出 / retire trace / result.json）必须先自证可用。本模块用一套**与真核
//   同级**的外部接口（AXI4 主口 + retire trace 口 + instret 计数）跑通一条真实指令
//   流：它取指、执行、访存，并把每条退休指令按 trace 交出来。等真核落地后，用
//   `--dut-src` 换掉本文件、保持同名端口即可，TB 与脚本不动。
//
// 指令覆盖（够跑手写自检程序与大部分标量 riscv-tests 用例）
//   LUI/AUIPC/JAL/JALR、B 型 6 条、LB/LH/LW/LD/LBU/LHU/LWU、SB/SH/SW/SD、
//   OP-IMM/OP/OP-IMM-32/OP-32 的整数子集（无 M/A/F/D/V）、FENCE/FENCE.I/WFI/
//   SFENCE.VMA 视作 NOP、CSR 读（cycle/time/instret/mhartid，写忽略）、
//   ECALL/EBREAK/非法指令 → 停机（mcause 11/3/2）。不支持压缩指令（4 字节对齐取指）。
//
// 微结构（刻意简单）
//   S_FETCH_AR → S_FETCH_R → S_EXEC →（load/store 各自若干拍）→ 退休脉冲 → S_FETCH_AR
//   取指/访存都是「16 字节对齐、单拍、ARSIZE=4」的 AXI 事务，所以不需要窄传输 lane
//   逻辑；每次访问都真实经过 `latency_i` 个周期的响应延迟。
//
// 端口契约
//   与真核 wrapper 必须逐位一致（见 verification/tb/core/README.md §3）。TB 只依赖这些端口。
//
// @spec-ref plan/ongoing/phase3_rtl_plan.md §4.3（core 级 ELF 仿真环境）
// @spec-ref models/model_v2/README.md（tohost 退出约定、UART 地址）
`timescale 1ns/1ps
module openpif_core_dut (
    input  logic         clk_i,
    input  logic         rst_n,
    input  logic [63:0]  boot_pc_i,      // 复位后的首条指令地址（ELF e_entry）

    // ---- AXI4 主口：读 ----------------------------------------------------
    output logic [3:0]   m_arid,
    output logic [63:0]  m_araddr,
    output logic [7:0]   m_arlen,
    output logic [2:0]   m_arsize,
    output logic [1:0]   m_arburst,
    output logic         m_arvalid,
    input  logic         m_arready,
    input  logic [3:0]   m_rid,
    input  logic [127:0] m_rdata,
    input  logic [1:0]   m_rresp,
    input  logic         m_rlast,
    input  logic         m_rvalid,
    output logic         m_rready,

    // ---- AXI4 主口：写 ----------------------------------------------------
    output logic [3:0]   m_awid,
    output logic [63:0]  m_awaddr,
    output logic [7:0]   m_awlen,
    output logic [2:0]   m_awsize,
    output logic [1:0]   m_awburst,
    output logic         m_awvalid,
    input  logic         m_awready,
    output logic [127:0] m_wdata,
    output logic [15:0]  m_wstrb,
    output logic         m_wlast,
    output logic         m_wvalid,
    input  logic         m_wready,
    input  logic [3:0]   m_bid,
    input  logic [1:0]   m_bresp,
    input  logic         m_bvalid,
    output logic         m_bready,

    // ---- 退休 trace（每拍一整组 6 lane；桩每拍最多退休一条 → 只用 lane 0）----
    output logic [5:0]        retire_vec_valid,
    output logic [5:0][63:0]  retire_pc,
    output logic [5:0][31:0]  retire_inst,
    output logic [5:0][4:0]   retire_rd,
    output logic [5:0][63:0]  retire_wdata,
    output logic [1:0]        retire_priv,

    // ---- 计数 / 状态 ------------------------------------------------------
    output logic [63:0]  instret_o,      // 已退休指令数（minstret 语义）
    output logic         halted_o,       // 停机（异常/ECALL，非 tohost）
    output logic [63:0]  mcause_o,
    // PMU 事件总线（与真核 wrapper 端口同名；桩不产生事件）
    output logic [63:0]  pmu_evt_o
);

  // ---------------------------------------------------------------------------
  // 状态
  // ---------------------------------------------------------------------------
  typedef enum logic [2:0] {
    S_FETCH_AR,
    S_FETCH_R,
    S_EXEC,
    S_LD_AR,
    S_LD_R,
    S_ST_WR,
    S_ST_B,
    S_HALT
  } state_e;

  state_e      state;
  logic [63:0] pc;
  logic [31:0] inst;
  logic [63:0] regs [0:31];
  logic [63:0] instret_q;
  logic        halted_q;
  logic [63:0] mcause_q;

  // 退休脉冲与载荷（一拍，TB 在下一个时钟沿采到）
  logic        ret_valid_q;
  logic [63:0] ret_pc_q;
  logic [31:0] ret_inst_q;
  logic [4:0]  ret_rd_q;
  logic [63:0] ret_wdata_q;

  // load / store 现场
  logic [63:0] ld_addr_q;
  logic [2:0]  ld_f3_q;
  logic [4:0]  ld_rd_q;
  logic [63:0] ld_pc_q;
  logic [31:0] ld_inst_q;
  logic [63:0] st_addr_q;
  logic [63:0] st_data_q;
  logic [2:0]  st_f3_q;
  logic [63:0] st_pc_q;
  logic [31:0] st_inst_q;

  logic [63:0]  ar_addr_q, aw_addr_q;
  logic [127:0] aw_data_q;
  logic [15:0]  aw_strb_q;
  logic         aw_done_q, w_done_q;

  always_comb begin
    retire_vec_valid = '0;
    retire_pc        = '0;
    retire_inst      = '0;
    retire_rd        = '0;
    retire_wdata     = '0;
    retire_vec_valid[0] = ret_valid_q;
    retire_pc[0]        = ret_pc_q;
    retire_inst[0]      = ret_inst_q;
    retire_rd[0]        = ret_rd_q;
    retire_wdata[0]     = ret_wdata_q;
  end
  assign retire_priv  = 2'd3;            // 桩只在 M 模式跑
  assign instret_o    = instret_q;
  assign halted_o     = halted_q;
  assign mcause_o     = mcause_q;
  assign pmu_evt_o    = '0;

  // ---------------------------------------------------------------------------
  // 译码（组合）
  // ---------------------------------------------------------------------------
  logic [6:0]  opc;
  logic [4:0]  rd_f, rs1_f, rs2_f;
  logic [2:0]  f3;
  logic [6:0]  f7;
  logic [63:0] imm_i, imm_s, imm_b, imm_u, imm_j;
  logic [63:0] rs1v, rs2v;

  assign opc   = inst[6:0];
  assign rd_f  = inst[11:7];
  assign f3    = inst[14:12];
  assign rs1_f = inst[19:15];
  assign rs2_f = inst[24:20];
  assign f7    = inst[31:25];
  assign rs1v  = regs[rs1_f];
  assign rs2v  = regs[rs2_f];

  assign imm_i = {{52{inst[31]}}, inst[31:20]};
  assign imm_s = {{52{inst[31]}}, inst[31:25], inst[11:7]};
  assign imm_b = {{51{inst[31]}}, inst[31], inst[7], inst[30:25], inst[11:8], 1'b0};
  assign imm_u = {{32{inst[31]}}, inst[31:12], 12'b0};
  assign imm_j = {{43{inst[31]}}, inst[31], inst[19:12], inst[20], inst[30:21], 1'b0};

  // 32 位结果符号扩展
  function automatic logic [63:0] sext32(input logic [31:0] v);
    return {{32{v[31]}}, v};
  endfunction

  // 组合译码结果
  typedef enum logic [3:0] {
    K_ALU, K_LOAD, K_STORE, K_BRANCH, K_JAL, K_JALR, K_CSR, K_NOP, K_HALT
  } kind_e;

  kind_e       d_kind;
  logic        d_ok;         // 指令在桩的实现范围内
  logic        d_rd_we;
  logic [4:0]  d_rd;
  logic [63:0] d_wdata;
  logic [63:0] d_npc;
  logic        d_halt;
  logic [63:0] d_cause;
  logic [63:0] d_acc;        // load/store 有效地址
  logic [2:0]  d_f3;
  logic [63:0] d_st_val;

  always_comb begin
    d_kind   = K_ALU;
    d_ok     = 1'b1;
    d_rd_we  = 1'b0;
    d_rd     = 5'd0;
    d_wdata  = 64'd0;
    d_npc    = pc + 64'd4;
    d_halt   = 1'b0;
    d_cause  = 64'd0;
    d_acc    = 64'd0;
    d_f3     = f3;
    d_st_val = rs2v;

    case (opc)
      // ---- LUI / AUIPC ---------------------------------------------------
      7'b0110111: begin d_rd_we = 1'b1; d_rd = rd_f; d_wdata = imm_u; end
      7'b0010111: begin d_rd_we = 1'b1; d_rd = rd_f; d_wdata = pc + imm_u; end

      // ---- JAL / JALR ----------------------------------------------------
      7'b1101111: begin
        d_kind = K_JAL; d_rd_we = 1'b1; d_rd = rd_f; d_wdata = pc + 64'd4;
        d_npc = pc + imm_j;
      end
      7'b1100111: begin
        d_kind = K_JALR; d_rd_we = 1'b1; d_rd = rd_f; d_wdata = pc + 64'd4;
        d_npc = (rs1v + imm_i) & ~64'd1;
      end

      // ---- BRANCH --------------------------------------------------------
      7'b1100011: begin
        d_kind = K_BRANCH;
        case (f3)
          3'b000: d_npc = (rs1v == rs2v) ? pc + imm_b : pc + 64'd4;                    // beq
          3'b001: d_npc = (rs1v != rs2v) ? pc + imm_b : pc + 64'd4;                    // bne
          3'b100: d_npc = ($signed(rs1v) <  $signed(rs2v)) ? pc + imm_b : pc + 64'd4;  // blt
          3'b101: d_npc = ($signed(rs1v) >= $signed(rs2v)) ? pc + imm_b : pc + 64'd4;  // bge
          3'b110: d_npc = (rs1v <  rs2v) ? pc + imm_b : pc + 64'd4;                    // bltu
          3'b111: d_npc = (rs1v >= rs2v) ? pc + imm_b : pc + 64'd4;                    // bgeu
          default: d_ok = 1'b0;
        endcase
      end

      // ---- LOAD ----------------------------------------------------------
      7'b0000011: begin
        d_acc = rs1v + imm_i;
        case (f3)
          3'b000, 3'b001, 3'b010, 3'b011, 3'b100, 3'b101, 3'b110: d_kind = K_LOAD;
          default: d_ok = 1'b0;
        endcase
      end

      // ---- STORE ---------------------------------------------------------
      7'b0100011: begin
        d_acc = rs1v + imm_s;
        case (f3)
          3'b000, 3'b001, 3'b010, 3'b011: d_kind = K_STORE;
          default: d_ok = 1'b0;
        endcase
      end

      // ---- OP-IMM --------------------------------------------------------
      7'b0010011: begin
        d_rd_we = 1'b1; d_rd = rd_f;
        case (f3)
          3'b000: d_wdata = rs1v + imm_i;                                        // addi
          3'b010: d_wdata = ($signed(rs1v) < $signed(imm_i)) ? 64'd1 : 64'd0;    // slti
          3'b011: d_wdata = (rs1v < imm_i) ? 64'd1 : 64'd0;                      // sltiu
          3'b100: d_wdata = rs1v ^ imm_i;                                        // xori
          3'b110: d_wdata = rs1v | imm_i;                                        // ori
          3'b111: d_wdata = rs1v & imm_i;                                        // andi
          3'b001: d_wdata = rs1v << inst[25:20];                                 // slli
          3'b101: d_wdata = inst[30] ? ($signed(rs1v) >>> inst[25:20])
                                     : (rs1v >> inst[25:20]);                     // srai/srli
          default: d_ok = 1'b0;
        endcase
        if (!d_ok) d_rd_we = 1'b0;
      end

      // ---- OP ------------------------------------------------------------
      7'b0110011: begin
        if (f7 == 7'b0000000 || f7 == 7'b0100000) begin
          d_rd_we = 1'b1; d_rd = rd_f;
          case (f3)
            3'b000: d_wdata = f7[5] ? (rs1v - rs2v) : (rs1v + rs2v);            // add/sub
            3'b001: d_wdata = rs1v << rs2v[5:0];                                // sll
            3'b010: d_wdata = ($signed(rs1v) < $signed(rs2v)) ? 64'd1 : 64'd0;  // slt
            3'b011: d_wdata = (rs1v < rs2v) ? 64'd1 : 64'd0;                    // sltu
            3'b100: d_wdata = rs1v ^ rs2v;                                      // xor
            3'b101: d_wdata = f7[5] ? ($signed(rs1v) >>> rs2v[5:0])
                                    : (rs1v >> rs2v[5:0]);                      // sra/srl
            3'b110: d_wdata = rs1v | rs2v;                                      // or
            3'b111: d_wdata = rs1v & rs2v;                                      // and
          endcase
        end else begin
          d_ok = 1'b0;                                                          // 无 M/A 扩展
        end
      end

      // ---- OP-IMM-32 -----------------------------------------------------
      7'b0011011: begin
        d_rd_we = 1'b1; d_rd = rd_f;
        case (f3)
          3'b000: d_wdata = sext32(rs1v[31:0] + imm_i[31:0]);                  // addiw
          3'b001: d_wdata = sext32(rs1v[31:0] << inst[24:20]);                 // slliw
          3'b101: d_wdata = inst[30] ? sext32($signed(rs1v[31:0]) >>> inst[24:20])
                                     : sext32(rs1v[31:0] >> inst[24:20]);      // sraiw/srliw
          default: d_ok = 1'b0;
        endcase
        if (!d_ok) d_rd_we = 1'b0;
      end

      // ---- OP-32 ---------------------------------------------------------
      7'b0111011: begin
        if (f7 == 7'b0000000 || f7 == 7'b0100000) begin
          d_rd_we = 1'b1; d_rd = rd_f;
          case (f3)
            3'b000: d_wdata = f7[5] ? sext32(rs1v[31:0] - rs2v[31:0])
                                    : sext32(rs1v[31:0] + rs2v[31:0]);         // addw/subw
            3'b001: d_wdata = sext32(rs1v[31:0] << rs2v[4:0]);                 // sllw
            3'b101: d_wdata = f7[5] ? sext32($signed(rs1v[31:0]) >>> rs2v[4:0])
                                    : sext32(rs1v[31:0] >> rs2v[4:0]);         // sraw/srlw
            default: d_ok = 1'b0;
          endcase
        end else begin
          d_ok = 1'b0;
        end
        if (!d_ok) d_rd_we = 1'b0;
      end

      // ---- MISC-MEM：fence / fence.i 视作 NOP ----------------------------
      7'b0001111: begin
        d_kind = K_NOP;
        d_ok   = (f3 == 3'b000) || (f3 == 3'b001);
      end

      // ---- SYSTEM --------------------------------------------------------
      7'b1110011: begin
        if (f3 == 3'b000) begin
          case (inst)
            32'h0000_0073: begin d_kind = K_HALT; d_halt = 1'b1; d_cause = 64'd11; end  // ecall
            32'h0010_0073: begin d_kind = K_HALT; d_halt = 1'b1; d_cause = 64'd3;  end  // ebreak
            32'h1050_0073: d_kind = K_NOP;                                              // wfi
            32'h3020_0073, 32'h1020_0073:
              begin d_kind = K_HALT; d_halt = 1'b1; d_cause = 64'd2; end                // mret/sret
            default: begin
              // sfence.vma / sinval.vma（funct7 0x09/0x0b）：RTL 走 MMU flush 握手，
              // 桩模型无 TLB ⇒ 按 NOP（2026-12-09 补齐 Svinval）。
              if (f7 == 7'b0001001 || f7 == 7'b0001011) d_kind = K_NOP;
              // sfence.w.inval / sfence.inval.ir（funct7 0x0c，rs2=0/1）：架构允许的 NOP。
              else if (f7 == 7'b0001100) d_kind = K_NOP;
              // wrs.nto / wrs.sto（Zawrs 1.0）：RTL 立即完成（非驻留）
              else if (inst == 32'h00d0_0073 || inst == 32'h01d0_0073) d_kind = K_NOP;
              else begin d_kind = K_HALT; d_halt = 1'b1; d_cause = 64'd2; end
            end
          endcase
        end else begin
          // CSR：读 cycle/time/instret/mhartid；写一律忽略（桩无特权状态）
          d_kind  = K_CSR;
          d_rd_we = 1'b1;
          d_rd    = rd_f;
          d_wdata = (inst[31:20] == 12'hF14) ? 64'd0 : instret_q;
        end
      end

      default: d_ok = 1'b0;
    endcase

    if (!d_ok) begin
      d_kind  = K_HALT;
      d_halt  = 1'b1;
      d_cause = 64'd2;
      d_rd_we = 1'b0;
    end
  end

  // ---------------------------------------------------------------------------
  // AXI 主口接线
  // ---------------------------------------------------------------------------
  assign m_arid    = 4'd0;
  assign m_arlen   = 8'd0;
  assign m_arsize  = 3'd4;               // 16 字节
  assign m_arburst = 2'b01;              // INCR
  assign m_awid    = 4'd0;
  assign m_awlen   = 8'd0;
  assign m_awsize  = 3'd4;
  assign m_awburst = 2'b01;
  assign m_wlast   = 1'b1;
  assign m_bready  = 1'b1;

  logic [63:0] fetch_addr;
  assign fetch_addr = {pc[63:4], 4'h0};  // 取指行（16 字节对齐）

  assign m_araddr  = (state == S_FETCH_AR) ? fetch_addr : ar_addr_q;
  assign m_awaddr  = aw_addr_q;
  assign m_wdata   = aw_data_q;
  assign m_wstrb   = aw_strb_q;
  assign m_arvalid = (state == S_FETCH_AR) || (state == S_LD_AR);
  assign m_rready  = (state == S_FETCH_R)  || (state == S_LD_R);
  assign m_awvalid = (state == S_ST_WR);
  assign m_wvalid  = (state == S_ST_WR);

  // 取指 / load 数据在总线字内的 lane 窗口
  logic [127:0] fetch_win, load_win;
  assign fetch_win = m_rdata >> (pc[3:0] * 8);
  assign load_win  = m_rdata >> (ld_addr_q[3:0] * 8);

  logic [63:0] ld_val;

  // ---------------------------------------------------------------------------
  // 顺序逻辑
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk_i) begin
    if (!rst_n) begin
      state       <= S_FETCH_AR;
      pc          <= boot_pc_i;
      inst        <= 32'd0;
      instret_q   <= 64'd0;
      halted_q    <= 1'b0;
      mcause_q    <= 64'd0;
      ret_valid_q <= 1'b0;
      ret_pc_q    <= 64'd0;
      ret_inst_q  <= 32'd0;
      ret_rd_q    <= 5'd0;
      ret_wdata_q <= 64'd0;
      ar_addr_q   <= 64'd0;
      aw_addr_q   <= 64'd0;
      aw_data_q   <= 128'd0;
      aw_strb_q   <= 16'd0;
      aw_done_q   <= 1'b0;
      w_done_q    <= 1'b0;
      ld_addr_q   <= 64'd0;
      ld_f3_q     <= 3'd0;
      ld_rd_q     <= 5'd0;
      ld_pc_q     <= 64'd0;
      ld_inst_q   <= 32'd0;
      st_addr_q   <= 64'd0;
      st_data_q   <= 64'd0;
      st_f3_q     <= 3'd0;
      st_pc_q     <= 64'd0;
      st_inst_q   <= 32'd0;
      ld_val      = 64'd0;
      for (int unsigned i = 0; i < 32; i++) regs[i] <= 64'd0;
    end else begin
      ret_valid_q <= 1'b0;
      // minstret 语义与真核一致：退休脉冲在拍 T 可见，`instret_o` 到 T+1 才加。
      // TB 的冻结快照按 `instret + popcount(retire_vec_valid)` 补齐本拍提交组。
      if (ret_valid_q) instret_q <= instret_q + 64'd1;

      case (state)
        // ---- 取指 --------------------------------------------------------
        S_FETCH_AR: if (m_arready) state <= S_FETCH_R;
        S_FETCH_R: begin
          if (m_rvalid) begin
            inst  <= fetch_win[31:0];
            state <= S_EXEC;
          end
        end

        // ---- 执行 --------------------------------------------------------
        S_EXEC: begin
          case (d_kind)
            K_ALU, K_BRANCH, K_JAL, K_JALR, K_CSR, K_NOP: begin
              if (d_rd_we && d_rd != 5'd0) regs[d_rd] <= d_wdata;
              ret_valid_q <= 1'b1;
              ret_pc_q    <= pc;
              ret_inst_q  <= inst;
              ret_rd_q    <= d_rd_we ? d_rd : 5'd0;
              ret_wdata_q <= (d_rd_we && d_rd != 5'd0) ? d_wdata : 64'd0;
              if (d_kind == K_JAL || d_kind == K_JALR || d_kind == K_BRANCH) pc <= d_npc;
              else pc <= pc + 64'd4;
              state       <= S_FETCH_AR;
            end
            K_LOAD: begin
              ld_addr_q <= d_acc;
              ld_f3_q   <= d_f3;
              ld_rd_q   <= rd_f;
              ld_pc_q   <= pc;
              ld_inst_q <= inst;
              ar_addr_q <= {d_acc[63:4], 4'h0};
              state     <= S_LD_AR;
            end
            K_STORE: begin
              st_addr_q <= d_acc;
              st_data_q <= d_st_val;
              st_f3_q   <= d_f3;
              st_pc_q   <= pc;
              st_inst_q <= inst;
              aw_addr_q <= {d_acc[63:4], 4'h0};
              aw_data_q <= {64'd0, d_st_val} << (d_acc[3:0] * 8);
              case (d_f3)
                3'b000: aw_strb_q <= 16'h0001 << d_acc[3:0];
                3'b001: aw_strb_q <= 16'h0003 << d_acc[3:0];
                3'b010: aw_strb_q <= 16'h000F << d_acc[3:0];
                default: aw_strb_q <= 16'h00FF << d_acc[3:0];
              endcase
              aw_done_q <= 1'b0;
              w_done_q  <= 1'b0;
              state     <= S_ST_WR;
            end
            default: begin  // K_HALT
              halted_q <= 1'b1;
              mcause_q <= d_cause;
              state    <= S_HALT;
            end
          endcase
        end

        // ---- load --------------------------------------------------------
        S_LD_AR: if (m_arready) state <= S_LD_R;
        S_LD_R: begin
          if (m_rvalid) begin
            case (ld_f3_q)
              3'b000:  ld_val = sext32({24'd0, load_win[7:0]});   // lb
              3'b001:  ld_val = sext32({16'd0, load_win[15:0]});  // lh
              3'b010:  ld_val = sext32(load_win[31:0]);       // lw
              3'b011:  ld_val = load_win[63:0];               // ld
              3'b100:  ld_val = {56'd0, load_win[7:0]};       // lbu
              3'b101:  ld_val = {48'd0, load_win[15:0]};      // lhu
              3'b110:  ld_val = {32'd0, load_win[31:0]};      // lwu
              default: ld_val = load_win[63:0];
            endcase
            if (ld_rd_q != 5'd0) regs[ld_rd_q] <= ld_val;
            ret_valid_q <= 1'b1;
            ret_pc_q    <= ld_pc_q;
            ret_inst_q  <= ld_inst_q;
            ret_rd_q    <= ld_rd_q;
            ret_wdata_q <= (ld_rd_q != 5'd0) ? ld_val : 64'd0;
            pc          <= ld_pc_q + 64'd4;
            state       <= S_FETCH_AR;
          end
        end

        // ---- store -------------------------------------------------------
        S_ST_WR: begin
          if (m_awready) aw_done_q <= 1'b1;
          if (m_wready)  w_done_q  <= 1'b1;
          if ((aw_done_q || m_awready) && (w_done_q || m_wready)) state <= S_ST_B;
        end
        S_ST_B: begin
          if (m_bvalid) begin
            ret_valid_q <= 1'b1;
            ret_pc_q    <= st_pc_q;
            ret_inst_q  <= st_inst_q;
            ret_rd_q    <= 5'd0;
            ret_wdata_q <= 64'd0;
            pc          <= st_pc_q + 64'd4;
            state       <= S_FETCH_AR;
          end
        end

        S_HALT: state <= S_HALT;
        default: state <= S_FETCH_AR;
      endcase
    end
  end

  // ---------------------------------------------------------------------------
  // 边界检查：16 字节 lane 放不下的非对齐访问会取错数据，直接报出来
  // ---------------------------------------------------------------------------
  // synopsys translate_off
  always_ff @(posedge clk_i) begin
    if (rst_n && state == S_EXEC) begin
      if (d_kind == K_LOAD && (({4'd0, d_acc[3:0]} + (8'd1 << d_f3)) > 8'd16))
        $display("[stub] WARN: 非对齐 load 跨 16 字节边界 addr=%0h f3=%0d", d_acc, d_f3);
      if (d_kind == K_STORE && (({4'd0, d_acc[3:0]} + (8'd1 << d_f3)) > 8'd16))
        $display("[stub] WARN: 非对齐 store 跨 16 字节边界 addr=%0h f3=%0d", d_acc, d_f3);
    end
  end
  // synopsys translate_on

endmodule
