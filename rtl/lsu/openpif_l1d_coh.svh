// =============================================================================
// openpif_l1d_coh.svh — Phase-2 一致性切片（snoop 接收 + store 行独占令牌）
//
// 本文件是 openpif_l1d.sv 的 **include 切片**（同 module 内 `include）：
//   parent 保留模块头/端口/参数；本段是该模块最后的语义切片。
//
// 职责
//   1) 按行引擎（openpif_l1d_cmo_line）的请求来源串行仲裁：
//        EXT = LSU 的 line_cmo（CustCmo 按行维护）
//        SNP = CIU 的 snoop 探针（clean / invalidate / clean+invalidate）
//      两者共用一个物理引擎与 tag 读口；owner 之间留一拍 QUIET，保证引擎已经
//      回 IDLE 再换源（否则上一源的 done 电平会被下一源误认，见 ace.md §6 R6）。
//   2) store 行独占令牌：`COH_EN=1` 时 `st_ready_o` 只在"本行已从 CIU 取得
//      写独占"时授予；令牌在 snoop 命中/整表维护/新 miss 分配时清除。
//   3) snoop 端口语义（拍级契约见 `spec/design/ace_if.md` §4）：
//        `snp_valid_i` 保持到 `snp_ready_o`；受理后 rn_snp_done 单拍；
//        `snp_hit_o` 与 done 同拍（命中原行才有效）。
//
// 关键不变量
//   I-1 `COH_EN=0`（默认）：全部直通/常量，模块内部与加参数前逐位等价
//       （引擎实例仍在，端口连接与旧实现完全相同）。
//   I-2 snoop 使用**宽松静止条件** `array_quiet_base`（不含 `!ms_valid_q`）：
//       L1D 有在飞 miss 时阵列仍静止（fill 尚未开始写），探针可完成。否则
//       "CIU 等本核探针、本核等 CIU 发 fill"构成死锁（ace.md §6 D-2）。
//   I-3 令牌是单行缓存（1 项）：snoop 受理即清、整表 CMO/新 miss 也清；重取
//       只需一次 CIU 往返（CIU 侧该行已是 M 时零 snoop）。
//   I-4 写许可只挡 `grant_st`（tag 口授予）——store 未被接受就不会进入 B 级
//       比较/RMW，LSU 保持请求等待即可。
//
// @spec-ref spec/ip/ace.md §4.4（写独占）、§6（死锁 R6/D-2）
// @spec-ref spec/design/ace_if.md §2（L1D 一致性端口）
// =============================================================================

  // ---- 按行引擎的 tag 快照（`line_tag_flat` 在 sim 切片里构造）------------

  // ---- FSM / 仲裁枚举 -------------------------------------------------------
  //   **必须声明在 module 级**：块级 DC（远端节点 site launcher, run_dc_local.sh）
  //   的 PRESTO 前端报 `Error: The construct 'enum declaration inside generate'
  //   is not supported. (VER-721)`（`openpif_l1d_coh.svh` 3 个 typedef ⇒ 10 条
  //   Error），块级 DC `dc_qor.valid=false`。注意 stock dc_shell 的 analyze-only
  //   （`utils/dc_parse_check.sh`）**不报**这条 ⇒ 该门抓不到，只有块级 DC 暴露。
  //   typedef 不产生任何逻辑、不改变 elaborated 结果：`COH_EN=0` 时下面的
  //   generate 分支仍只做常量/直通（I-1 逐位零回归），`COH_EN=1` 时变量类型与
  //   取值与声明在 generate 内时完全相同。
  //   字面量只被本切片使用（module 内无同名冲突，`rg -n 'LO_|SNP_|DVM_'` 核过）。
  typedef enum logic [1:0] {
    LO_NONE  = 2'd0,
    LO_EXT   = 2'd1,
    LO_SNP   = 2'd2,
    LO_QUIET = 2'd3
  } line_owner_e;

  typedef enum logic [1:0] {
    SNP_IDLE  = 2'd0,
    SNP_WAIT  = 2'd1,
    SNP_QUIET = 2'd2
  } snp_fsm_e;

  typedef enum logic [1:0] {
    DVM_IDLE  = 2'd0,
    DVM_WAIT  = 2'd1,
    DVM_QUIET = 2'd2
  } dvm_rx_e;

generate
  if (!COH_EN) begin : g_coh_off
    // ---- 关闭态：与 Phase-1 逐位一致 -------------------------------------
    assign line_req_int   = line_cmo_req_i;
    assign line_op_int    = line_cmo_op_i;
    assign line_sw_int    = line_cmo_sw_i;
    assign line_pa_int    = line_cmo_pa_i;
    assign line_quiet_int = array_quiet;
    assign coh_st_ok      = 1'b1;
    assign coh_own_req_o  = 1'b0;
    assign coh_own_addr_o = '0;
    assign snp_ready_o    = 1'b0;
    assign snp_done_o     = 1'b0;
    assign snp_hit_o      = 1'b0;
    assign line_cmo_active = line_cmo_req_i && !line_done_int;
    assign line_cmo_done_o = line_done_int;

    // DVM：关闭态不接收（CIU 不应向非一致性 L1D 广播；ready/done 恒 0）。
    assign dvm_ready_o  = 1'b0;
    assign dvm_done_o   = 1'b0;
    assign dvm_active   = 1'b0;
    // 整表序列器请求口直通 CMO（逐位等价于加 DVM 之前）。
    assign seq_req   = cmo_req_i;
    assign seq_kind  = cmo_kind_i;
    assign seq_quiet = array_quiet;

    // 关闭态：一致性输入/引擎 hit 不参与行为，进 reduction 防 lint 未用告警。
    logic unused_coh_in;
    assign unused_coh_in = &{1'b0, coh_own_gnt_i, snp_valid_i, snp_addr_i,
                             snp_op_i, line_hit_int, dvm_valid_i, dvm_op_i,
                             dvm_asid_i, dvm_va_i};

    openpif_l1d_cmo_line u_l1d_cmo_line (
        .clk_i          (clk_i),
        .rst_n_i        (rst_n_i),
        .req_i          (line_req_int),
        .op_i           (line_op_int),
        .sw_i           (line_sw_int),
        .pa_i           (line_pa_int),
        .array_quiet_i  (line_quiet_int),
        .tag_data_i     (line_tag_flat),
        .tag_rd_gnt_i   (grant_line),
        .tag_rd_req_o   (line_tag_req),
        .set_o          (line_set),
        .inval_en_o     (line_inval_en),
        .inval_way_o    (line_inval_way),
        .inval_set_o    (line_inval_set),
        .cln_req_o      (cln_line_req),
        .cln_set_o      (cln_line_set),
        .cln_way_o      (cln_line_way),
        .cln_done_i     (cln_line_done),
        .done_o         (line_done_int),
        .hit_o          (line_hit_int)
    );
  end else begin : g_coh_on
    // ---- 行引擎 owner 仲裁 ------------------------------------------------
    line_owner_e     lo_q;
    logic [1:0]      ext_op_q;
    logic            ext_sw_q;
    logic            ext_armed_q;    // 上一次 EXT 的 req 已撤销（防同一请求重复执行）
    logic [PA_W-1:0] ext_pa_q;
    logic [1:0]      snp_eng_op_q;   // 映射到按行引擎：00 clean / 01 inval / 10 clean+inval
    logic [PA_W-1:0] snp_pa_lat_q;

    // ---- snoop 接收 FSM ---------------------------------------------------
    snp_fsm_e        snp_st_q;
    logic            snp_pend_q;    // 已受理、未完成
    logic            snp_done_int;
    logic            snp_accept;

    assign snp_accept  = snp_valid_i && snp_ready_o;
    assign snp_ready_o = (snp_st_q == SNP_IDLE);
    assign snp_done_int = (lo_q == LO_SNP) && line_done_int;
    assign snp_done_o   = snp_done_int;
    assign snp_hit_o    = snp_done_int && line_hit_int;
    assign line_req_int = (lo_q == LO_EXT) || (lo_q == LO_SNP);
    assign line_op_int  = (lo_q == LO_EXT) ? ext_op_q : snp_eng_op_q;
    assign line_sw_int  = (lo_q == LO_EXT) ? ext_sw_q : 1'b0;
    assign line_pa_int  = (lo_q == LO_EXT) ? ext_pa_q : snp_pa_lat_q;
    assign line_quiet_int = (lo_q == LO_SNP) ? array_quiet_base : array_quiet;

    assign line_cmo_active = (lo_q != LO_NONE);
    assign line_cmo_done_o = (lo_q == LO_EXT) && line_done_int;

    // ---- DVM 接收（sfence.vma 广播；整表 clean+invalidate）----------------
    //   与 snoop 共用阵列与整表序列器：
    //     * 受理条件：按行引擎空、无在飞 snoop、无 CMO/line-CMO 请求（互相排斥）；
    //     * 执行：`seq_kind=10`（ciall 语义：脏行先写回 L2，再逐 set 整组 INVALID），
    //       绝不直接丢弃脏行（DVM 只是地址翻译屏障，不能丢数据）；
    //     * 静止条件用 `array_quiet_base`（允许本核有在飞 miss），理由同 snoop D-2：
    //       CIU 广播 DVM 时本核的 fill 请求只能排队，若 DVM 等 `ms_valid_q` 就构成
    //       "CIU 等 DVM、DVM 等 CIU 的 fill"环（ace.md §6.4 D-5）；
    //     * 粒度（ALL/ASID/VA）只作观测：tag 行无 ASID/VA 字段，统一整表（保守超集）。
    dvm_rx_e dvm_st_q;
    logic    dvm_pend_q;     // 序列器请求持有中
    logic    dvm_accept;

    assign dvm_accept  = dvm_valid_i && dvm_ready_o;
    assign dvm_ready_o = (dvm_st_q == DVM_IDLE) && (snp_st_q == SNP_IDLE) &&
                         !snp_pend_q && (lo_q == LO_NONE) &&
                         !line_cmo_req_i && !cmo_req_i && !snp_valid_i;
    assign dvm_active  = dvm_pend_q;
    assign dvm_done_o  = (dvm_st_q == DVM_QUIET);

    // 整表序列器请求口：DVM 优先（屏障语义），CMO 请求保持到自己的 done 即可。
    //   `DVM_QUIET` 那 1 拍强制把 req 拉低：序列器只在 IDLE 拍采样 `kind_i`，若 CMO
    //   请求在 DVM 期间一直保持（req 不落），序列器会停在 ICM_DONE 并把"上一位的
    //   done"当成 CMO 的完成（静默跳过整表维护）。拉低一拍让它回 IDLE 重新采样。
    assign seq_req   = dvm_pend_q | (cmo_req_i && (dvm_st_q != DVM_QUIET));
    assign seq_kind  = dvm_pend_q ? 2'b10 : cmo_kind_i;
    assign seq_quiet = dvm_pend_q ? array_quiet_base : array_quiet;

    // ---- store 行独占令牌 -------------------------------------------------
    logic            own_vld_q;
    logic            own_pend_q;
    logic [PA_W-7:0] own_line_q;
    logic [PA_W-7:0] own_req_line_q;
    logic            own_clear;

    assign coh_own_req_o  = own_pend_q;
    assign coh_own_addr_o = {own_req_line_q, 6'd0};
    assign coh_st_ok      = own_vld_q && (own_line_q == st_pa_i[PA_W-1:6]);

    // 令牌清除源：snoop 受理（可能失效本行）、整表/按行 CMO、DVM 整表冲刷、
    // 新 miss 分配。
    assign own_clear = snp_accept || line_cmo_req_i || cmo_req_i ||
                       clean_all_req_i || miss_any || dvm_pend_q;

    always_ff @(posedge clk_i or negedge rst_n_i) begin
      if (!rst_n_i) begin
        lo_q        <= LO_NONE;
        ext_op_q    <= 2'd0;
        ext_sw_q    <= 1'b0;
        ext_armed_q <= 1'b1;
        ext_pa_q    <= '0;
        snp_eng_op_q<= 2'd1;
        snp_pa_lat_q<= '0;
        snp_st_q    <= SNP_IDLE;
        snp_pend_q  <= 1'b0;
        own_vld_q   <= 1'b0;
        own_pend_q  <= 1'b0;
        own_line_q  <= '0;
        own_req_line_q <= '0;
        dvm_st_q    <= DVM_IDLE;
        dvm_pend_q  <= 1'b0;
      end else begin
        // 行引擎 owner
        case (lo_q)
          LO_NONE: begin
            if (snp_pend_q) begin
              lo_q <= LO_SNP;
            end else if (line_cmo_req_i && ext_armed_q && !dvm_pend_q) begin
              lo_q        <= LO_EXT;
              ext_armed_q <= 1'b0;
              ext_op_q    <= line_cmo_op_i;
              ext_sw_q    <= line_cmo_sw_i;
              ext_pa_q    <= line_cmo_pa_i;
            end
          end
          LO_EXT: begin
            if (line_done_int) lo_q <= LO_QUIET;
          end
          LO_SNP: begin
            if (line_done_int) lo_q <= LO_QUIET;
          end
          default: begin // LO_QUIET
            lo_q <= LO_NONE;
          end
        endcase

        // EXT 请求撤销后才允许同一根线再次触发（LSU 看到 done 后至少隔一拍才撤）
        if (!line_cmo_req_i) ext_armed_q <= 1'b1;

        // snoop 接收
        case (snp_st_q)
          SNP_IDLE: begin
            if (snp_accept) begin
              snp_pa_lat_q <= snp_addr_i;
              // CIU 编码（0=inval 1=clean 2=clean+inval）→ 引擎编码
              // （00=clean 01=inval 10=clean+inval）。
              snp_eng_op_q <= (snp_op_i == 2'd0) ? 2'd1 :
                              (snp_op_i == 2'd1) ? 2'd0 : 2'd2;
              snp_pend_q   <= 1'b1;
              snp_st_q     <= SNP_WAIT;
            end
          end
          SNP_WAIT: begin
            if (snp_done_int) begin
              snp_pend_q <= 1'b0;
              snp_st_q   <= SNP_QUIET;
            end
          end
          default: snp_st_q <= SNP_IDLE;
        endcase

        // DVM 接收：受理 → 整表序列器（ciall 语义）→ 单拍 done → QUIET
        case (dvm_st_q)
          DVM_IDLE: begin
            if (dvm_accept) begin
              dvm_pend_q <= 1'b1;
              dvm_st_q   <= DVM_WAIT;
            end
          end
          DVM_WAIT: begin
            if (dvm_pend_q && cmo_seq_done) begin
              dvm_pend_q <= 1'b0;
              dvm_st_q   <= DVM_QUIET;
            end
          end
          default: dvm_st_q <= DVM_IDLE;   // DVM_QUIET
        endcase

        // 独占令牌
        if (own_clear) begin
          own_vld_q  <= 1'b0;
          own_pend_q <= 1'b0;
        end else if (own_pend_q) begin
          if (coh_own_gnt_i) begin
            own_pend_q <= 1'b0;
            own_vld_q  <= 1'b1;
            own_line_q <= own_req_line_q;
          end
        end else if (st_valid_i &&
                     !(own_vld_q && (own_line_q == st_pa_i[PA_W-1:6]))) begin
          own_pend_q     <= 1'b1;
          own_req_line_q <= st_pa_i[PA_W-1:6];
        end
      end
    end

    openpif_l1d_cmo_line u_l1d_cmo_line (
        .clk_i          (clk_i),
        .rst_n_i        (rst_n_i),
        .req_i          (line_req_int),
        .op_i           (line_op_int),
        .sw_i           (line_sw_int),
        .pa_i           (line_pa_int),
        .array_quiet_i  (line_quiet_int),
        .tag_data_i     (line_tag_flat),
        .tag_rd_gnt_i   (grant_line),
        .tag_rd_req_o   (line_tag_req),
        .set_o          (line_set),
        .inval_en_o     (line_inval_en),
        .inval_way_o    (line_inval_way),
        .inval_set_o    (line_inval_set),
        .cln_req_o      (cln_line_req),
        .cln_set_o      (cln_line_set),
        .cln_way_o      (cln_line_way),
        .cln_done_i     (cln_line_done),
        .done_o         (line_done_int),
        .hit_o          (line_hit_int)
    );

`ifndef SYNTHESIS
    // 引擎 done 只能由当前 owner 认领；owner 切换必须隔 QUIET
    always_ff @(posedge clk_i) begin
      if (rst_n_i && line_done_int && (lo_q == LO_NONE))
        $error("l1d_coh: line engine done with no owner");
      if (rst_n_i && (lo_q == LO_SNP) && !snp_pend_q)
        $error("l1d_coh: SNP owner without pending snoop");
    end
`endif
  end
endgenerate
