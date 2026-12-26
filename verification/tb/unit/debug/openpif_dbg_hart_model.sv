// openpif_dbg_hart_model.sv — 单元 TB 用的行为级 hart（只服务 DM 的 hook 契约）
//
// 这不是 RTL 设计件，是 verification/tb/unit/debug 的**被测 hart 替身**：它按
// spec/design/mas_debug.md §4 的 hook 时序回答 DM，内部实现一个足够跑通
// 厂商 `OpenPif_DEBUG_PATTERN.v` 所用指令子集的迷你 ISA：
//   addi / addiw / slli / div / csrrw / csrrs / csrrc / lw / sw / ebreak
// 另有 3 拍"流水排空"延迟，让 halt 握手不是 0 延迟的理想化。
//
// 覆盖的 CSR：mepc(0x341, RW)、dcsr(0x7b0, RW: xdebugver=4/ebreakm=1/step/prv)、
// mcause(0x342, RO)、mstatus(0x300, RO)。其它 CSR 读 → o_reg_err=1。
module openpif_dbg_hart_model #(
    parameter logic [63:0] PC_INIT = 64'h8000_0000
) (
    input  logic        clk,
    input  logic        rst_n,
    // ---- DM → hart 控制 ---------------------------------------------------
    input  logic        i_halt_req,
    input  logic        i_resume_req,
    // ---- DM → hart 抽象寄存器访问 ----------------------------------------
    input  logic        i_reg_vld,
    input  logic        i_reg_wr,
    input  logic        i_reg_is_csr,
    input  logic [15:0] i_reg_addr,
    input  logic [63:0] i_reg_wdata,
    input  logic [1:0]  i_reg_size,
    output logic        o_reg_rsp_vld,
    output logic        o_reg_err,
    output logic [63:0] o_reg_rdata,
    // ---- DM → hart PB / ITR 取指 -----------------------------------------
    input  logic        i_pb_vld,
    input  logic [31:0] i_pb_insn,
    input  logic        i_pb_itr,
    output logic [3:0]  o_pb_idx,
    output logic        o_pb_done,
    output logic        o_pb_err,
    // ---- hart → DM 状态 ---------------------------------------------------
    output logic        o_halted,
    output logic        o_dbg_mode,
    output logic [3:0]  o_halt_cause,
    output logic [63:0] o_dpc,
    output logic [1:0]  o_prv,
    output logic        o_dcsr_step,
    // 观测：抽象 PB 执行的访存最后一笔（TB 用 plusarg 关闭）
    output logic [63:0] o_mem_dbg_addr,
    output logic [31:0] o_mem_dbg_data
);

  localparam logic [31:0] INSN_EBREAK = 32'h0010_0073;

  logic [63:0] gpr_q  [0:31];
  // TB 影子内存：以地址低 12 bit 为索引的 4 KB 窗口（同一窗口内地址别名，
  // 单元 TB 只访问一个地址；真访存语义由 core 侧 LSU 负责）
  logic [31:0] mem_q  [0:1023];
  logic [63:0] pc_q;
  logic [63:0] mepc_q;
  logic [63:0] dcsr_q;
  logic [63:0] mcause_q;
  logic [63:0] mem_dbg_addr_q;
  logic [31:0] mem_dbg_data_q;

  logic        halted_q;
  logic        dbg_q;
  logic [3:0]  cause_q;
  logic [63:0] dpc_q;
  logic [1:0]  drain_q;
  logic [3:0]  idx_q;
  logic        err_dec;
  logic        win_done_q;   // 本 PB 窗口已结束（等 DM 撤 pb_vld，禁止重复执行）

  // ---- 指令字段（组合）----------------------------------------------------
  logic [63:0] imm_i;
  logic [63:0] imm_s;
  logic [4:0]  rs1;
  logic [4:0]  rs2;
  logic [4:0]  rd;
  logic [11:0] csr_a;
  logic [5:0]  shamt;
  logic [63:0] src1;
  logic [63:0] src2;
  logic [31:0] sum32;
  logic [63:0] ld_addr;
  logic [63:0] st_addr;

  assign imm_i   = {{52{i_pb_insn[31]}}, i_pb_insn[31:20]};
  assign imm_s   = {{52{i_pb_insn[31]}}, i_pb_insn[31:25], i_pb_insn[11:7]};
  assign rs1     = i_pb_insn[19:15];
  assign rs2     = i_pb_insn[24:20];
  assign rd      = i_pb_insn[11:7];
  assign csr_a   = i_pb_insn[31:20];
  assign shamt   = i_pb_insn[25:20];
  assign src1    = gpr_q[rs1];
  assign src2    = gpr_q[rs2];
  assign sum32   = src1[31:0] + imm_i[31:0];
  assign ld_addr = src1 + imm_i;
  assign st_addr = src1 + imm_s;

  // ---- CSR 读（纯函数）----------------------------------------------------
  function automatic logic [63:0] csr_read(input logic [11:0] a,
                                           output logic       ok);
    ok = 1'b1;
    case (a)
      12'h300: csr_read = {32'd0, 16'h1800, 8'd0, 1'b0, 2'b11, 3'd0};  // mstatus（化简）
      12'h341: csr_read = mepc_q;
      12'h342: csr_read = mcause_q;
      12'h7b0: csr_read = dcsr_q;
      12'h7b1: csr_read = dpc_q;
      default: begin
        csr_read = 64'd0;
        ok       = 1'b0;
      end
    endcase
  endfunction

  task automatic csr_write(input logic [11:0] a, input logic [63:0] v);
    case (a)
      12'h341: mepc_q <= v;
      12'h7b0: dcsr_q <= v;
      default: ;
    endcase
  endtask

  logic [63:0] csr_rd_r;
  logic        csr_ok_r;
  logic [63:0] csr_rd_i;
  logic        csr_ok_i;

  // VCS 不允许带 output 端口的函数出现在连续赋值右侧（Error-[SVA-FOPURCA]），
  // 因此这里用 always_comb 调用（Verilator 同样接受）。
  always_comb begin
    csr_rd_r = csr_read(i_reg_addr[11:0], csr_ok_r);
  end

  always_comb begin
    csr_rd_i = csr_read(csr_a, csr_ok_i);
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < 32; i++) gpr_q[i] <= 64'd0;
      for (int i = 0; i < 1024; i++) mem_q[i] <= 32'd0;
      pc_q           <= PC_INIT;
      mepc_q         <= 64'd0;
      mcause_q       <= 64'd0;
      dcsr_q         <= 64'h0000_0000_4000_8000;   // xdebugver=4、ebreakm=1
      mem_dbg_addr_q <= 64'd0;
      mem_dbg_data_q <= 32'd0;
      halted_q       <= 1'b0;
      dbg_q          <= 1'b0;
      cause_q        <= 4'd0;
      dpc_q          <= PC_INIT;
      drain_q        <= 2'd0;
      idx_q          <= 4'd0;
      err_dec        <= 1'b0;
      win_done_q     <= 1'b0;
      o_reg_rsp_vld  <= 1'b0;
      o_reg_err      <= 1'b0;
      o_reg_rdata    <= 64'd0;
      o_pb_done      <= 1'b0;
      o_pb_err       <= 1'b0;
    end else begin
      o_reg_rsp_vld <= 1'b0;
      o_pb_done     <= 1'b0;
      o_pb_err      <= 1'b0;

      // ---- halt：3 拍排空后停住，采样 dpc / cause -----------------------
      if (i_halt_req && !halted_q && !dbg_q) begin
        if (drain_q == 2'd2) begin
          halted_q <= 1'b1;
          dpc_q    <= pc_q;
          cause_q  <= 4'd3;                 // 同步调试请求
          drain_q  <= 2'd0;
        end else begin
          drain_q <= drain_q + 1'b1;
        end
      end else begin
        drain_q <= 2'd0;
      end

      // ---- resume -------------------------------------------------------
      if (i_resume_req) begin
        halted_q <= 1'b0;
        pc_q     <= dpc_q;
      end

      // ---- 抽象寄存器访问（halted 时 1 拍回执）---------------------------
      if (i_reg_vld) begin
        o_reg_rsp_vld <= 1'b1;
        o_reg_err     <= 1'b0;
        if (i_reg_is_csr) begin
          if (!csr_ok_r) begin
            o_reg_err <= 1'b1;
          end else if (i_reg_wr) begin
            csr_write(i_reg_addr[11:0], i_reg_wdata);
          end else begin
            o_reg_rdata <= csr_rd_r;
          end
        end else if (i_reg_addr[4:0] == 5'd0) begin
          o_reg_rdata <= 64'd0;
        end else if (i_reg_wr) begin
          gpr_q[i_reg_addr[4:0]] <= i_reg_wdata;
        end else begin
          o_reg_rdata <= gpr_q[i_reg_addr[4:0]];
        end
      end

      // ---- PB / ITR 执行 -------------------------------------------------
      if (!i_pb_vld) begin
        dbg_q     <= 1'b0;
        idx_q     <= 4'd0;
        win_done_q<= 1'b0;
        err_dec    = 1'b0;
      end else if (win_done_q) begin
        err_dec    = 1'b0;               // 窗口已结束：等 DM 撤 pb_vld，不重复执行
      end else if (!dbg_q) begin
        dbg_q   <= 1'b1;
        idx_q   <= 4'd0;
        err_dec  = 1'b0;
      end else if (i_pb_insn == INSN_EBREAK) begin
        o_pb_done  <= 1'b1;
        dbg_q      <= 1'b0;
        idx_q      <= 4'd0;
        win_done_q <= 1'b1;
        err_dec     = 1'b0;
      end else begin
        err_dec = 1'b0;
        case (i_pb_insn[6:0])
          7'h13: begin                      // OP-IMM
            case (i_pb_insn[14:12])
              3'd0:    gpr_q[rd] <= src1 + imm_i;
              3'd1:    gpr_q[rd] <= src1 << shamt;
              3'd2:    gpr_q[rd] <= {63'd0, ($signed(src1) < $signed(imm_i))};
              3'd3:    gpr_q[rd] <= {63'd0, (src1 < imm_i)};
              3'd4:    gpr_q[rd] <= src1 ^ imm_i;
              3'd6:    gpr_q[rd] <= src1 | imm_i;
              3'd7:    gpr_q[rd] <= src1 & imm_i;
              default: err_dec    = 1'b1;
            endcase
          end
          7'h1b: begin                      // OP-IMM-32（addiw）
            gpr_q[rd] <= {{32{sum32[31]}}, sum32};
          end
          7'h33: begin                      // OP（只实现 div）
            if ((i_pb_insn[14:12] == 3'd4) && (i_pb_insn[31:25] == 7'd1)) begin
              if ($signed(src2) == 0) begin
                gpr_q[rd] <= 64'hFFFF_FFFF_FFFF_FFFF;
              end else if (($signed(src1) == $signed(64'h8000_0000_0000_0000)) &&
                           ($signed(src2) == -64'sd1)) begin
                gpr_q[rd] <= src1;
              end else begin
                gpr_q[rd] <= $signed(src1) / $signed(src2);
              end
            end else begin
              err_dec = 1'b1;
            end
          end
          7'h73: begin                      // SYSTEM（csr*）
            if (!csr_ok_i) begin
              err_dec = 1'b1;
            end else begin
              case (i_pb_insn[14:12])
                3'd1: begin                   // csrrw
                  csr_write(csr_a, src1);
                  if (rd != 5'd0) gpr_q[rd] <= csr_rd_i;
                end
                3'd2: begin                   // csrrs
                  if (rs1 != 5'd0) csr_write(csr_a, csr_rd_i | src1);
                  if (rd != 5'd0) gpr_q[rd] <= csr_rd_i;
                end
                3'd3: begin                   // csrrc
                  if (rs1 != 5'd0) csr_write(csr_a, csr_rd_i & ~src1);
                  if (rd != 5'd0) gpr_q[rd] <= csr_rd_i;
                end
                default: err_dec = 1'b1;
              endcase
            end
          end
          7'h03: begin                      // LOAD（lw）
            if (i_pb_insn[14:12] == 3'd2) begin
              gpr_q[rd] <= {{32{mem_q[ld_addr[11:2]][31]}}, mem_q[ld_addr[11:2]][31:0]};
            end else begin
              err_dec = 1'b1;
            end
          end
          7'h23: begin                      // STORE（sw）
            if (i_pb_insn[14:12] == 3'd2) begin
              mem_q[st_addr[11:2]] <= src2[31:0];
              mem_dbg_addr_q   <= st_addr;
              mem_dbg_data_q   <= src2[31:0];
            end else begin
              err_dec = 1'b1;
            end
          end
          default: err_dec = 1'b1;
        endcase

        if (err_dec) begin
          o_pb_err   <= 1'b1;
          dbg_q      <= 1'b0;
          idx_q      <= 4'd0;
          win_done_q <= 1'b1;
        end else if (i_pb_itr) begin
          o_pb_done  <= 1'b1;               // ITR：一条即结束
          dbg_q      <= 1'b0;
          idx_q      <= 4'd0;
          win_done_q <= 1'b1;
        end else begin
          idx_q <= idx_q + 4'd1;
        end
      end

      // x0 恒 0（PB 写 rd=x0 时也不破坏）
      gpr_q[0] <= 64'd0;
    end
  end

  assign o_pb_idx      = idx_q;
  assign o_halted      = halted_q;
  assign o_dbg_mode    = dbg_q;
  assign o_halt_cause  = cause_q;
  assign o_dpc         = dpc_q;
  assign o_prv         = dcsr_q[1:0];
  assign o_dcsr_step   = dcsr_q[2];
  assign o_mem_dbg_addr= mem_dbg_addr_q;
  assign o_mem_dbg_data= mem_dbg_data_q;

endmodule
