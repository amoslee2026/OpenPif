// openpif_mmu_top_fsm.svh — openpif_mmu_top.sv 的逻辑切片（`include 进同一模块体）。
//   功能：翻译引擎与失效序列的时序状态机
//   时钟 / 复位：与父模块相同（clk_i / rst_n 由模块头给出，段内不自建时钟）。
//   延迟：纯组合/时序原样搬移，不含新增流水级；时序口径见父模块模块头。
//   @spec-ref spec/design/microarch/memory.md §12（MMU 组织、延时、A/D）、§13（PMA/PMP）
//   @agent-caution 纯结构切片：段内代码与父文件逐字一致。除注释外不要在此改动
//     任何一行；语义变更必须同时改父文件模块头与 spec。

  // =========================================================================
  // 时序：引擎 / 失效序列 / PTE 口所有权
  // =========================================================================
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      eng_state_q      <= ENG_IDLE;
      eng_tgt_q        <= '0;
      eng_lane_q       <= '0;
      eng_acc_q        <= '0;
      eng_va_q         <= '0;
      fill_entry_q     <= '0;
      inv_state_q      <= INV_IDLE;
      satp_pend_q      <= 1'b0;
      satp_run_q       <= 1'b0;
      mem_outstanding_q<= 1'b0;
      mem_owner_q      <= 1'b0;
      drain_ok_q       <= 1'b0;
    end else begin
      // 排空快照（见上方 TS-40 说明）：只把「排空」状态交给失效序列，避免把
      // 三级 TLB 的 busy 组合路径带进 clr_idx_q 的 D 端。
      drain_ok_q <= drain_ok;

      // ---- satp 写：优先的全表失效 ----------------------------------------
      // 微刀（force_load）：写即 pend；skid 受理（force_accept）后转 run——
      // 该轮执行的是 skid 里的全清命令，**不弹队列**（inv_pop 的 !satp_run_q），
      // 队列里已排的 sfence 由后续轮次照常执行/弹出。受理拍同拍又来的写重新
      // 置 pend，留到下一轮（与旧协议等价）。
      if (satp_flush_now) begin
        satp_pend_q <= 1'b1;        // I-330：satp 写与 sysmap 段 CSR 重写同通道
      end
      if (force_accept) begin
        satp_run_q  <= 1'b1;
        satp_pend_q <= satp_flush_now;   // 受理拍同拍又写：留到下一轮
      end
      if (inv_complete) begin
        satp_run_q <= 1'b0;         // 轮完成：解除「不弹队列」抑制
      end

      // ---- PTE 口所有权 ---------------------------------------------------
      if (ptw_req_fire) begin
        mem_outstanding_q <= 1'b1;
        mem_owner_q       <= mem_grant0 ? 1'b0 : 1'b1;
      end else if (ptw_rsp_valid_i) begin
        mem_outstanding_q <= 1'b0;
      end

      // ---- 失效序列 -------------------------------------------------------
      unique case (inv_state_q)
        INV_IDLE: begin
          if (inval_fire) begin
            inv_state_q <= INV_WAIT;
          end
        end
        INV_WAIT: begin
          if (!l2_inval_busy) begin
            inv_state_q <= INV_IDLE;
          end
        end
        default: inv_state_q <= INV_IDLE;
      endcase

      // ---- 翻译引擎 -------------------------------------------------------
      unique case (eng_state_q)
        ENG_IDLE: begin
          if (l2_take) begin
            eng_tgt_q  <= sel_dtlb_miss ? 2'd0 : 2'd1;
            eng_lane_q <= sel_dtlb_miss ? dtlb_miss_lane : 2'd0;
            eng_va_q   <= l2_lookup_va;
            eng_acc_q  <= sel_dtlb_miss ? dtlb_miss_acc : MMU_ACC_FETCH;
            eng_state_q<= ENG_L2;
          end
        end
        ENG_L2: begin
          if (l2_resp_valid) begin
            if (l2_resp_hit) begin
              eng_state_q <= ENG_IDLE;             // uTLB 在同拍回填并响应
            end else begin
              eng_state_q <= ENG_PTW_REQ;
            end
          end
        end
        ENG_PTW_REQ: begin
          if ((eng_tgt_q == 2'd0) ? dw_req_ready : iw_req_ready) begin
            eng_state_q <= ENG_PTW;
          end
        end
        ENG_PTW: begin
          if ((eng_tgt_q == 2'd0) ? dw_done_valid : iw_done_valid) begin
            fill_entry_q <= fill_entry_aug;      // I-330：含 fill 侧 pma/straddle
            eng_state_q  <= ENG_L2FILL;
          end else if ((eng_tgt_q == 2'd0) ? dw_fault_valid : iw_fault_valid) begin
            eng_state_q <= ENG_IDLE;               // uTLB 在同拍收到 fault
          end
        end
        ENG_L2FILL: begin
          if (l2_fill_ready) begin
            eng_state_q <= ENG_IDLE;               // uTLB 在同拍回填并响应
          end
        end
        default: eng_state_q <= ENG_IDLE;
      endcase
    end
  end

