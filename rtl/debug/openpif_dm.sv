// openpif_dm.sv — RISC-V External Debug 0.13.2 Debug Module（单 hart）
//
// 能力面（详见 spec/design/mas_debug.md §2）
//   · 标准寄存器：data0-11 / dmcontrol / dmstatus / hartinfo / hawindow(sel) /
//     abstractcs / command / abstractauto / nextdm / progbuf0-15 / sbcs / haltsum0
//   · 厂商扩展（UM 表 13.1）：ITR(0x1f) / CUSTOMCS(0x70) / CUSTOMCMD(0x71) / COMPID(0x7f)
//   · 抽象命令 cmdtype=0（access register）：CSR 0x000-0xFFF、GPR 0x1000-0x101F，
//     8/16/32/64 bit 读写 + aarpostincrement + postexec；
//     FPR 0x1020+ 与保留分区 → cmderr=2（V31：官方用例不带 -DFPU）
//   · halt（电平）/resume（脉冲）/step（透传 dcsr.step）/reset-halt（电平）
//   · 系统复位控制输出：`o_ndmreset`（dmcontrol.ndmreset，高有效）与
//     `o_hartreset`（dmcontrol.hartreset，高有效；`dmactive=0` 时不驱动），供集成层
//     接 SoC 复位分发与 `tdt_dm_pad_hartreset_n`。
//   · PB（progbuf 可执行窗口 = PROGBUF_SIZE）与 ITR 走同一套 hook：
//     o_hart_pb_vld/o_hart_pb_insn/o_hart_pb_itr + i_hart_pb_idx/i_hart_pb_done/pb_err
//   · 无 SBA（sbcs 读 0）；无 hart array 窗口（hasel=1 时 cmderr=4）
//
// DMI 语义：任何地址都回 op=00（成功）；未实现地址读 0 / 写忽略。**永不回 op=10（失败）**
// ——官方 BFM 把失败当错误累加（JTAG_DRV.vh:1111-1133），真错误只走 abstractcs.cmderr。
//
// @spec-ref spec/design/mas_debug.md §2/§4/§5
// @spec-ref inputs_docs/user_manual_r3s1 §13.1-13.4（p148-152）、§19.1.9（p381-383）
module openpif_dm
  import openpif_dm_pkg::*;
#(
    parameter int          PROGBUF_SIZE = 2,               // abstractcs.progbufsize
    parameter logic [31:0] COMPID       = 32'hB6F0_0001,   // UM 表 13.5
    parameter int          CMD_TIMEOUT  = 1024,            // 抽象命令/PB 超时（clk 拍）
    parameter logic        SEC_DBG_EN   = 1'b1             // 安全调试（UM §9.3.4）
) (
    input  logic        clk,
    input  logic        rst_n,
    // ---- DMI（clk 域）----------------------------------------------------
    input  logic        i_dmi_req_vld,
    input  logic [1:0]  i_dmi_req_op,
    input  logic [9:0]  i_dmi_req_addr,
    input  logic [31:0] i_dmi_req_data,
    output logic        o_dmi_rsp_vld,
    output logic [1:0]  o_dmi_rsp_op,
    output logic [31:0] o_dmi_rsp_data,
    // ---- 到 hart：控制/状态 ----------------------------------------------
    output logic        o_hart_halt_req,      // 电平
    output logic        o_hart_resume_req,    // 1 拍脉冲
    output logic        o_hart_step,          // dcsr.step 透传
    output logic        o_hart_resethaltreq,  // 复位后进调试（电平）
    output logic        o_ndmreset,           // dmcontrol.ndmreset
    output logic        o_hartreset,          // dmcontrol.hartreset（电平；集成层取反成低有效）
    // ---- 到 hart：抽象寄存器访问（halted 时使用）-------------------------
    output logic        o_hart_reg_vld,       // 1 拍
    output logic        o_hart_reg_wr,
    output logic        o_hart_reg_is_csr,
    output logic [15:0] o_hart_reg_addr,      // 已剥 regno 基址
    output logic [63:0] o_hart_reg_wdata,     // 已按 aarsize 掩码
    output logic [1:0]  o_hart_reg_size,
    input  logic        i_hart_reg_rsp_vld,
    input  logic        i_hart_reg_err,
    input  logic [63:0] i_hart_reg_rdata,
    // ---- 到 hart：PB / ITR 取指注入 --------------------------------------
    output logic        o_hart_pb_vld,
    output logic [31:0] o_hart_pb_insn,
    output logic        o_hart_pb_itr,
    input  logic [3:0]  i_hart_pb_idx,
    input  logic        i_hart_pb_done,
    input  logic        i_hart_pb_err,
    // ---- hart 报上来的状态 ------------------------------------------------
    input  logic        i_hart_halted,
    input  logic        i_hart_dbg_mode,
    input  logic [3:0]  i_hart_halt_cause,
    input  logic [63:0] i_hart_dpc,
    input  logic [1:0]  i_hart_dcsr_prv,
    input  logic        i_hart_dcsr_step,
    // ---- 观测（TB / 顶层探针）--------------------------------------------
    output logic [3:0]  o_hart_halt_cause,
    output logic [63:0] o_hart_dpc,
    output logic [1:0]  o_hart_prv            // dcsr.prv 镜像（观测）
);

  localparam int CMD_TO_W = (CMD_TIMEOUT <= 1) ? 1 : $clog2(CMD_TIMEOUT + 1);

  // =========================================================================
  // 寄存器面
  // =========================================================================
  logic [31:0] data_q     [0:15];              // data0..data11（4..15 保留，索引安全用）
  logic [31:0] progbuf_q  [0:15];
  logic [31:0] command_q;
  logic [31:0] abstractauto_q;
  logic [31:0] itr_q;
  logic [2:0]  cmderr_q;
  logic [2:0]  cuscmderr_q;
  logic        busy_q;

  logic        dmactive_q;
  logic        ndmreset_q;
  logic        haltreq_q;
  logic        hartreset_q;
  logic        resethaltreq_q;
  logic        resumeack_q;
  logic        resume_pend_q;   // resume 已受理、等 hart 撤 halted

  logic        wake_resume_pulse_q;   // resumereq 的 1 拍脉冲

  // 抽象命令发起 bundle
  logic        launch_pend_q;
  logic        launch_itr_q;
  logic [31:0] launch_word_q;

  // 正在执行的命令参数
  logic [15:0] cmd_regno_q;
  logic [1:0]  cmd_size_q;
  logic        cmd_wr_q;
  logic        cmd_is_csr_q;
  logic        cmd_exec_q;
  logic        cmd_inc_q;
  logic [63:0] cmd_wdata_q;

  // PB 窗口
  logic        pb_vld_q;
  logic        pb_itr_q;
  logic [CMD_TO_W-1:0] tmout_q;

  typedef enum logic [2:0] {
    CMD_IDLE      = 3'd0,
    CMD_REG_ISSUE = 3'd1,
    CMD_REG_WAIT  = 3'd2,
    CMD_PB_WAIT   = 3'd3,
    CMD_FIN       = 3'd4
  } cmd_st_e;
  cmd_st_e st_q;

  // =========================================================================
  // 读值组装
  // =========================================================================
  logic [6:0]  addr7;
  logic [3:0]  data_idx;
  logic [31:0] rd_mux;
  logic [31:0] dmcontrol_rd;
  logic [31:0] dmstatus_val;
  logic [31:0] abstractcs_val;
  logic [31:0] customcs_val;

  assign addr7    = i_dmi_req_addr[6:0];
  assign data_idx = addr7[3:0] - 4'h4;

  // 地址高 3 bit 未参与解码（0.13.2 的 DMI 地址只用到 7 bit）；reserved 位显式消费。
  logic        unused_dmi_addr_hi;
  logic        unused_cmd_rsvd;
  assign unused_dmi_addr_hi = ^i_dmi_req_addr[9:7];
  assign unused_cmd_rsvd    = launch_word_q[23];
  logic [4:0]  auto_idx;
  assign auto_idx = {1'b0, data_idx};

  assign dmcontrol_rd = {haltreq_q, 1'b0, hartreset_q, 1'b0, 1'b0, 1'b0,
                         10'd0,           // hartsel（单 hart 恒 0）
                         8'd0,            // [15:8] 保留
                         1'b0,            // [7] clrresethaltreq（W1，读 0）
                         resethaltreq_q,  // [6] resethaltreq 状态
                         4'd0, ndmreset_q, dmactive_q};

  assign dmstatus_val = {8'd0,
                         /* [23] */ 1'b0,    // allhavereset（core 无 dcsr：暂不建模）
                         /* [22] */ 1'b0,    // anyhavereset
                         /* [21] */ 1'b0,    // allunavail
                         /* [20] */ 1'b0,    // anyunavail
                         /* [19] */ 1'b0,    // allnonexistent
                         /* [18] */ 1'b0,    // anynonexistent（单 hart）
                         /* [17] */ resumeack_q,
                         /* [16] */ resumeack_q,
                         6'd0,               // [15:10]
                         /* [9] */ i_hart_halted & dmactive_q,
                         /* [8] */ i_hart_halted & dmactive_q,
                         /* [7] */ 1'b0,     // authenticated
                         /* [6] */ 1'b0,
                         /* [5] */ 1'b1,     // hasresethaltreq
                         /* [4] */ 1'b0,     // confstrptrvalid
                         DMSTATUS_VERSION};

  assign abstractcs_val = {3'd0, PROGBUFSIZE_FIELD, 11'd0, busy_q, 1'b0,
                           cmderr_q, 4'd0, DATACOUNT_FIELD};

  assign customcs_val = {cuscmderr_q, 4'd0, 7'd0, 1'b0, 1'b0, 16'h0003};

  always_comb begin
    rd_mux = 32'd0;
    if (addr7 >= DM_DATA0 && addr7 <= DM_DATA_LAST) begin
      rd_mux = data_q[data_idx];
    end else if (addr7 >= DM_PROGBUF0 && addr7 <= DM_PROGBUF_LAST) begin
      rd_mux = progbuf_q[addr7[3:0]];
    end else begin
      case (addr7)
        DM_DMCONTROL   : rd_mux = dmcontrol_rd;
        DM_DMSTATUS    : rd_mux = dmstatus_val;
        DM_HARTINFO    : rd_mux = {8'd0, HARTINFO_NSCRATCH, 3'd0, 1'b0, 4'd0, 12'd0};
        DM_HAWINDOWSEL : rd_mux = 32'd0;
        DM_HAWINDOW    : rd_mux = 32'd0;
        DM_ABSTRACTCS  : rd_mux = abstractcs_val;
        DM_COMMAND     : rd_mux = command_q;
        DM_ABSTRACTAUTO: rd_mux = abstractauto_q;
        DM_NEXTDM      : rd_mux = 32'd0;
        DM_ITR         : rd_mux = itr_q;
        DM_HALTSUM0    : rd_mux = {31'd0, i_hart_halted & dmactive_q};
        DM_CUSTOMCS    : rd_mux = customcs_val;
        DM_CUSTOMCMD   : rd_mux = 32'd0;
        DM_COMPID      : rd_mux = COMPID;
        default        : rd_mux = 32'd0;   // 含 sbcs/sbaddress/sbdata（无 SBA）
      endcase
    end
  end

  // =========================================================================
  // launch word 的分类（组合）
  // =========================================================================
  logic [15:0] lw_regno;
  logic        lw_is_csr;
  logic        lw_is_gpr;
  logic        lw_size_ok;

  assign lw_regno   = launch_word_q[15:0];
  assign lw_is_csr  = (lw_regno <= REGNO_CSR_HI);
  assign lw_is_gpr  = (lw_regno >= REGNO_GPR_LO) && (lw_regno <= REGNO_GPR_HI);
  assign lw_size_ok = (launch_word_q[22:20] <= 3'd3);

  // =========================================================================
  // PB 取指数据选择（组合）
  // =========================================================================
  logic [31:0] pb_insn_mux;

  always_comb begin
    pb_insn_mux = progbuf_q[0];
    if (pb_itr_q) begin
      pb_insn_mux = itr_q;
    end else if (i_hart_pb_idx < 4'(PROGBUF_SIZE)) begin
      pb_insn_mux = progbuf_q[i_hart_pb_idx];
    end else begin
      pb_insn_mux = 32'h0000_0013;   // 可执行窗口之外：给 nop（不应发生）
    end
  end

  assign o_hart_pb_vld  = pb_vld_q;
  assign o_hart_pb_insn = pb_insn_mux;
  assign o_hart_pb_itr  = pb_itr_q;

  assign o_hart_reg_wr     = cmd_wr_q;
  assign o_hart_reg_is_csr = cmd_is_csr_q;
  // CSR：regno[11:0]；GPR：regno 已去掉 0x1000 基址（mas_dm.md §4.2）
  assign o_hart_reg_addr   = cmd_is_csr_q ? {4'd0, cmd_regno_q[11:0]}
                                          : {11'd0, cmd_regno_q[4:0]};
  assign o_hart_reg_wdata  = cmd_wdata_q;
  assign o_hart_reg_size   = cmd_size_q;

  assign o_hart_halt_req = dmactive_q & haltreq_q & ~i_hart_halted &
                           ~i_hart_dbg_mode & SEC_DBG_EN;
  assign o_hart_resume_req = dmactive_q & wake_resume_pulse_q;
  assign o_hart_step       = i_hart_dcsr_step;
  assign o_hart_resethaltreq = resethaltreq_q;
  assign o_ndmreset          = ndmreset_q;
  // dmcontrol.hartreset（0.13.2 §3.14.2 bit29）：DM 未激活（dmactive=0）时不驱动
  // hart 复位，避免"关掉 DM 却把核按在复位里"。
  assign o_hartreset         = hartreset_q & dmactive_q;

  assign o_hart_prv        = i_hart_dcsr_prv;
  assign o_hart_halt_cause = i_hart_halt_cause;
  assign o_hart_dpc        = i_hart_dpc;

  // =========================================================================
  // 写 / 命令 / halt-resume 主时序
  // =========================================================================
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < 16; i++) begin
        data_q[i]    <= 32'd0;
        progbuf_q[i] <= 32'd0;
      end
      command_q         <= 32'd0;
      abstractauto_q    <= 32'd0;
      itr_q             <= 32'd0;
      cmderr_q          <= CMDERR_NONE;
      cuscmderr_q       <= CMDERR_NONE;
      busy_q            <= 1'b0;
      dmactive_q        <= 1'b0;
      ndmreset_q        <= 1'b0;
      haltreq_q         <= 1'b0;
      hartreset_q       <= 1'b0;
      resethaltreq_q    <= 1'b0;
      resumeack_q       <= 1'b0;
      resume_pend_q     <= 1'b0;
      wake_resume_pulse_q <= 1'b0;
      launch_pend_q     <= 1'b0;
      launch_itr_q      <= 1'b0;
      launch_word_q     <= 32'd0;
      cmd_regno_q       <= 16'd0;
      cmd_size_q        <= 2'd0;
      cmd_wr_q          <= 1'b0;
      cmd_is_csr_q      <= 1'b0;
      cmd_exec_q        <= 1'b0;
      cmd_inc_q         <= 1'b0;
      cmd_wdata_q       <= 64'd0;
      pb_vld_q          <= 1'b0;
      pb_itr_q          <= 1'b0;
      tmout_q           <= '0;
      st_q              <= CMD_IDLE;
      o_dmi_rsp_vld     <= 1'b0;
      o_dmi_rsp_op      <= DMI_OP_NOP;
      o_dmi_rsp_data    <= 32'd0;
      o_hart_reg_vld    <= 1'b0;
    end else begin
      o_dmi_rsp_vld <= 1'b0;
      o_hart_reg_vld <= 1'b0;

      // ---- 0) halt/resume 自清与 resumeack ------------------------------
      if (wake_resume_pulse_q) begin
        // 请求已被接受；hart 下一拍才撤 halted，用 pend 把 ack 推迟到真正恢复
        resume_pend_q <= 1'b1;
        resumeack_q   <= 1'b0;
      end else if (i_hart_halted) begin
        haltreq_q     <= 1'b0;
        resumeack_q   <= 1'b0;
        resume_pend_q <= 1'b0;
      end else if (resume_pend_q) begin
        resumeack_q   <= 1'b1;
        resume_pend_q <= 1'b0;
      end
      wake_resume_pulse_q <= 1'b0;

      // ---- 1) DMI 事务 --------------------------------------------------
      if (i_dmi_req_vld) begin
        o_dmi_rsp_vld  <= 1'b1;
        o_dmi_rsp_op   <= DMI_OP_NOP;   // 成功
        o_dmi_rsp_data <= (i_dmi_req_op == DMI_OP_READ) ? rd_mux : 32'd0;

        if (i_dmi_req_op == DMI_OP_WRITE) begin
          if (addr7 >= DM_DATA0 && addr7 <= DM_DATA_LAST) begin
            data_q[data_idx] <= i_dmi_req_data;
            // abstractauto：写 dataN 命中 autoexecdata[N] 且空闲 ⇒ 执行 current command
            if (abstractauto_q[auto_idx] && !busy_q) begin
              launch_pend_q <= 1'b1;
              launch_itr_q  <= 1'b0;
              launch_word_q <= command_q;
            end
          end else if (addr7 >= DM_PROGBUF0 && addr7 <= DM_PROGBUF_LAST) begin
            progbuf_q[addr7[3:0]] <= i_dmi_req_data;
            if (abstractauto_q[16 + addr7[3:0]] && !busy_q) begin
              launch_pend_q <= 1'b1;
              launch_itr_q  <= 1'b0;
              launch_word_q <= command_q;
            end
          end else begin
            case (addr7)
              DM_DMCONTROL: begin
                dmactive_q     <= i_dmi_req_data[0];
                ndmreset_q     <= i_dmi_req_data[1];
                if (i_dmi_req_data[6]) begin
                  resethaltreq_q <= 1'b1;
                end else if (i_dmi_req_data[7]) begin
                  resethaltreq_q <= 1'b0;
                end
                hartreset_q    <= i_dmi_req_data[29];
                haltreq_q      <= i_dmi_req_data[31] & i_dmi_req_data[0];
                if (i_dmi_req_data[30]) begin
                  wake_resume_pulse_q <= 1'b1;
                end
                if (!i_dmi_req_data[0]) begin
                  haltreq_q   <= 1'b0;
                  resumeack_q <= 1'b0;
                end
              end
              DM_ABSTRACTCS: begin
                cmderr_q <= cmderr_q & ~i_dmi_req_data[10:8];   // W1C
              end
              DM_COMMAND: begin
                command_q <= i_dmi_req_data;
                if (busy_q) begin
                  cmderr_q <= CMDERR_BUSY;
                end else if (i_dmi_req_data[17] | i_dmi_req_data[18]) begin
                  launch_pend_q <= 1'b1;
                  launch_itr_q  <= 1'b0;
                  launch_word_q <= i_dmi_req_data;
                end
              end
              DM_ABSTRACTAUTO: begin
                abstractauto_q <= {i_dmi_req_data[31:16], 4'd0,
                                   i_dmi_req_data[11:0]};
              end
              DM_ITR: begin
                itr_q <= i_dmi_req_data;
                if (busy_q) begin
                  cmderr_q <= CMDERR_BUSY;
                end else begin
                  launch_pend_q <= 1'b1;
                  launch_itr_q  <= 1'b1;
                end
              end
              DM_CUSTOMCMD: begin
                case (i_dmi_req_data[31:24])
                  CUSCMD_ASYNC_HALT: begin
                    if (SEC_DBG_EN && dmactive_q) haltreq_q <= 1'b1;
                  end
                  CUSCMD_PC_SAMPLE: begin
                    data_q[0] <= i_hart_dpc[31:0];
                    data_q[1] <= i_hart_dpc[63:32];
                  end
                  CUSCMD_CTX_SAMPLE: begin
                    cuscmderr_q <= CMDERR_NOTSUP;   // 无 context hook（见 MAS §9）
                  end
                  default: begin
                    cuscmderr_q <= CMDERR_NOTSUP;
                  end
                endcase
              end
              default: ;   // 只读寄存器与无 SBA 的 sb*: 写忽略
            endcase
          end
        end
      end

      // ---- 2) 抽象命令 FSM ----------------------------------------------
      case (st_q)
        CMD_IDLE: begin
          if (launch_pend_q) begin
            launch_pend_q <= 1'b0;
            tmout_q       <= '0;
            if (launch_itr_q) begin
              pb_vld_q <= 1'b1;
              pb_itr_q <= 1'b1;
              busy_q   <= 1'b1;
              st_q     <= CMD_PB_WAIT;
            end else if ((launch_word_q[31:24] != 8'd0) || !lw_size_ok ||
                         (launch_word_q[17] && !(lw_is_csr || lw_is_gpr))) begin
              cmderr_q <= CMDERR_NOTSUP;
            end else if (!(launch_word_q[17] | launch_word_q[18])) begin
              // 既无 transfer 也无 postexec：空命令
            end else begin
              cmd_regno_q  <= launch_word_q[15:0];
              cmd_size_q   <= launch_word_q[21:20];
              cmd_wr_q     <= launch_word_q[16];
              cmd_is_csr_q <= lw_is_csr;
              cmd_exec_q   <= launch_word_q[18];
              cmd_inc_q    <= launch_word_q[19];
              cmd_wdata_q  <= aarsize_mask(launch_word_q[21:20],
                                           {data_q[1], data_q[0]});
              busy_q       <= 1'b1;
              if (launch_word_q[17]) begin
                st_q <= CMD_REG_ISSUE;
              end else begin
                pb_vld_q <= 1'b1;
                pb_itr_q <= 1'b0;
                st_q     <= CMD_PB_WAIT;
              end
            end
          end
        end

        CMD_REG_ISSUE: begin
          o_hart_reg_vld <= 1'b1;
          tmout_q        <= '0;
          st_q           <= CMD_REG_WAIT;
        end

        CMD_REG_WAIT: begin
          if (tmout_q != CMD_TO_W'(CMD_TIMEOUT)) tmout_q <= tmout_q + 1'b1;
          if (i_hart_reg_rsp_vld) begin
            if (i_hart_reg_err) begin
              cmderr_q <= CMDERR_EXC;
              st_q     <= CMD_FIN;
            end else begin
              if (!cmd_wr_q) begin
                data_q[0] <= i_hart_reg_rdata[31:0];
                data_q[1] <= i_hart_reg_rdata[63:32];
              end
              if (cmd_inc_q) cmd_regno_q <= cmd_regno_q + 16'd1;
              if (cmd_exec_q) begin
                pb_vld_q <= 1'b1;
                pb_itr_q <= 1'b0;
                st_q     <= CMD_PB_WAIT;
              end else begin
                st_q     <= CMD_FIN;
              end
            end
          end else if (tmout_q >= CMD_TO_W'(CMD_TIMEOUT)) begin
            cmderr_q <= CMDERR_TIMEOUT;
            st_q     <= CMD_FIN;
          end
        end

        CMD_PB_WAIT: begin
          if (tmout_q != CMD_TO_W'(CMD_TIMEOUT)) tmout_q <= tmout_q + 1'b1;
          if (i_hart_pb_done) begin
            st_q <= CMD_FIN;
          end else if (i_hart_pb_err) begin
            cmderr_q <= CMDERR_EXC;
            st_q     <= CMD_FIN;
          end else if (tmout_q >= CMD_TO_W'(CMD_TIMEOUT)) begin
            cmderr_q <= CMDERR_TIMEOUT;
            st_q     <= CMD_FIN;
          end
        end

        CMD_FIN: begin
          pb_vld_q <= 1'b0;
          busy_q   <= 1'b0;
          st_q     <= CMD_IDLE;
        end

        default: st_q <= CMD_IDLE;
      endcase
    end
  end

endmodule
