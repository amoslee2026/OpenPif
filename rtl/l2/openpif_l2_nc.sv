// openpif_l2_nc.sv — L2 的不可缓存（NC_LD/NC_ST）旁路通道（memory.md §13 §15）
//
// 职责
//   把 L1D 端口上的 `L2_OP_NC_LD`/`L2_OP_NC_ST` 直接变成**单拍**总线事务，不分配
//   tag/MSHR、不读写数据阵列、不影响替换状态：
//     * NC_ST：AW（AWLEN=0、AWSIZE=3）→ 1 × W（WLAST=1）→ B；
//     * NC_LD：AR（ARLEN=0、ARSIZE=3）→ 1 × R，取回该 8 B 块 → 响应；
//   完成后把结果按 L1D 端口的响应格式交回（`rsp_data_o[63:0]` = 访问所在的自然
//   对齐 8 B 块，与 `openpif_lsu_nc_path` 的 `pa[3:0]` 取字节口径一致）。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步置位同步释放低有效复位 `rst_n_i`，状态全 flop。
//
// 关键不变量
//   I-1 同一时刻只有一笔 NC 事务（LSU 侧的 `nc_gate` 同样保证一笔在途）：因此本引擎
//       只用一个固定 ARID/AWID（`L2_NC_BUS_RD_ID`/`L2_NC_BUS_WR_ID`），不需要 ID 表。
//   I-2 `rd_valid_o`/`wr_valid_o`/`w_valid_o` 在对应 ready 前保持（AXI 有效-就绪语义）；
//       ready 是外部 owner 授予，不含本模块的组合反馈。
//   I-3 所有事务都是单拍、16 B beat（总线主的 AxSIZE 固定 3'b100 = 16 B/beat）：
//       访问必须落在同一个 8 B 块内（LSU 的 nc_path 契约），写数据/字节使能按
//       `addr[3:0]` 在 16 B 总线字内就位，读回时按 `addr[3]` 取对应的 8 B 块
//       （nc_path 再用 pa[2:0] 取字节）。
//       **读**的 ARADDR 直发精确字节地址（设备寄存器副作用按精确地址译码：
//       PLIC claim / timer read-clear / UART）；**写**的 AWADDR 保持 16 B 对齐
//       （WSTRB 选字节）。
//   I-4 响应只产生一拍并保持到 `rsp_ready_i`（L2 内部要等 L1D 端口空出来）。
//   I-5 读写错误都只在本笔响应里带 error 位，不置 L2 的全局错误（由 LSU 转成异常）。
//
// @spec-ref spec/design/microarch/memory.md §13（PMA 旁路行为）、§15（NC_LD/NC_ST）
// @spec-ref spec/design/microarch/l2_bus.md §5 §6（窄传输、AxID 划分）
// @agent-caution 本通道不参与 L2 的一致性/顺序域：NC 的强序语义由 LSU 的 `nc_gate`
//   （同一时刻一笔、且挡住新访存发射）与 SYNC 的 `bar_done` 保证。若后续允许多笔 NC
//   并发，必须补 ID 表与按地址的顺序检查。
module openpif_l2_nc
  import openpif_params_pkg::*;
  import openpif_l2_pkg::*;
  import openpif_bus_pkg::*;
(
    input  logic          clk_i,
    input  logic          rst_n_i,
    // ---- L1D 侧（NC 请求 / 响应）-----------------------------------------
    input  logic          req_valid_i,
    output logic          req_ready_o,
    input  logic          req_is_wr_i,
    input  logic [PA_W-1:0] req_addr_i,
    input  logic [63:0]   req_wdata_i,
    input  logic [7:0]    req_wstrb_i,
    input  logic [3:0]    req_id_i,
    // 独占属性：LD 为 ARLOCK（非缓存 LR/AMO 独占读），ST 为 AWLOCK（SC/AMO 独占写）
    input  logic          req_lock_i,
    output logic          rsp_valid_o,
    input  logic          rsp_ready_i,
    output logic [511:0]  rsp_data_o,
    output logic          rsp_err_o,
    // 本笔响应带 EXOKAY（独占成功）：读段=monitor 授予，写段=独占写成功
    output logic          rsp_excl_o,
    output logic [3:0]    rsp_id_o,
    // ---- 总线读通道（owner mux 在外层）-----------------------------------
    output logic          rd_valid_o,
    input  logic          rd_ready_i,
    output logic [PA_W-1:0] rd_addr_o,
    output logic [3:0]    rd_id_o,
    output logic          rd_lock_o,
    // ---- 总线写通道 -------------------------------------------------------
    output logic          wr_valid_o,
    input  logic          wr_ready_i,
    output logic [PA_W-1:0] wr_addr_o,
    output logic [3:0]    wr_id_o,
    output logic          wr_lock_o,
    output logic          w_valid_o,
    input  logic          w_ready_i,
    output logic [127:0]  w_data_o,
    output logic [15:0]   w_strb_o,
    // ---- 总线响应 ---------------------------------------------------------
    input  logic          r_valid_i,
    input  logic [127:0]  r_data_i,
    input  logic [3:0]    r_resp_i,
    input  logic          r_last_i,
    input  logic [3:0]    r_id_i,
    input  logic          b_valid_i,
    input  logic [1:0]    b_resp_i,
    input  logic [3:0]    b_id_i
);

  typedef enum logic [2:0] {
    NC_IDLE = 3'd0,
    NC_AR   = 3'd1,
    NC_R    = 3'd2,
    NC_AW   = 3'd3,
    NC_W    = 3'd4,
    NC_B    = 3'd5,
    NC_RSP  = 3'd6
  } nc_state_e;

  nc_state_e         st_q;
  logic [PA_W-1:0]   addr_q;      // 原始地址（保留 addr[3] 作为 lane 选择）
  logic [63:0]       wdata_q;
  logic [7:0]        wstrb_q;
  logic [3:0]        id_q;
  logic [63:0]       rdata_q;     // 取回的 8 B 块
  logic              err_q;
  logic              lock_q;      // 本笔访问的独占属性
  logic              excl_q;      // 响应里的 EXOKAY（独占成功）

  // 突发地址按总线主的 AxSIZE=16 B 对齐（单一 beat 必须对齐到 transfer size）；
  // 数据/字节使能在 16 B 字内按 addr[3:0] 就位，读回按 addr[3] 选 8 B 块。
  logic [PA_W-1:0]   burst_addr;
  logic              lane_hi;
  logic [3:0]        byte_off;
  assign burst_addr = {addr_q[PA_W-1:4], 4'b000};
  assign lane_hi    = addr_q[3];
  assign byte_off   = addr_q[3:0];

  assign req_ready_o = (st_q == NC_IDLE);

  // 读地址**直发精确字节地址**（不做 16 B 对齐下压）：设备/MMIO 寄存器的
  // 副作用按精确地址译码（PLIC claim 0x…_200004、timer read-clear、UART 等），
  // 下压成 0x…_200000 会让从端把"claim 读"当成 threshold 读 ⇒ claim 计数为 0、
  // pending 清不掉、MEIP 永久保持（plic_int 表现为中断重入 + irq_not_delivered）。
  // 16 B beat 本身不变（总线主口 AxSIZE 固定 3'b100），从端返回的仍是**含该访问
  // 的 16 B 窗口**；8 B lane 选择只看 addr[3]（`lane_hi`），与地址是否对齐无关。
  // 写地址保持 16 B 对齐（`burst_addr`）：WSTRB 由 `lane_hi` + 8 B beat 内掩码
  // 生成（见下方 I-74b 注释），从端按 `WADDR & ~0xF` + WSTRB 落字节，语义一致。
  assign rd_valid_o  = (st_q == NC_AR);
  assign rd_addr_o   = addr_q;
  assign rd_id_o     = L2_NC_BUS_RD_ID;
  assign rd_lock_o   = (st_q == NC_AR) && lock_q;

  assign wr_valid_o  = (st_q == NC_AW);
  assign wr_addr_o   = burst_addr;
  assign wr_id_o     = L2_NC_BUS_WR_ID;
  assign wr_lock_o   = (st_q == NC_AW) && lock_q;
  assign w_valid_o   = (st_q == NC_W);
  assign w_data_o    = 128'(wdata_q) << {byte_off, 3'b000};
  // `wstrb_q` 的位号是 **8 B beat 内**的字节号（LSU 侧 `lsu_byte_mask(pa[2:0], n)`，
  // 见 openpif_lsu_nc_path 的端口注释），所以只能按 8 B lane 选择 `addr[3]` 平移。
  // 按含 `addr[3]` 的 `byte_off` 平移会在 `addr[3]=1` 且 beat 内偏移 >0 时越界：
  // `0x30 << 12 = 0x30000` 截到 16 b 即 0 ⇒ 字节选通全 0、写落空（I-74b：
  // m5_axi_full 的 `sh/sb` 段读到 0，ERR_WIDTH）。数据侧 `wdata_q` 是未就位的
  // 原始 store 数据，故仍按完整 `byte_off` 平移。
  assign w_strb_o    = 16'(wstrb_q) << {lane_hi, 3'b000};

  assign rsp_valid_o = (st_q == NC_RSP);
  assign rsp_id_o    = id_q;
  assign rsp_err_o   = err_q;
  assign rsp_excl_o  = excl_q;
  assign rsp_data_o  = {448'd0, rdata_q};

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      st_q    <= NC_IDLE;
      addr_q  <= '0;
      wdata_q <= '0;
      wstrb_q <= '0;
      id_q    <= '0;
      rdata_q <= '0;
      err_q   <= 1'b0;
      lock_q  <= 1'b0;
      excl_q  <= 1'b0;
    end else begin
      unique case (st_q)
        NC_IDLE: begin
          if (req_valid_i) begin
            addr_q  <= req_addr_i;
            wdata_q <= req_wdata_i;
            wstrb_q <= req_wstrb_i;
            id_q    <= req_id_i;
            err_q   <= 1'b0;
            lock_q  <= req_lock_i;
            excl_q  <= 1'b0;
            st_q    <= req_is_wr_i ? NC_AW : NC_AR;
          end
        end
        NC_AR: begin
          if (rd_ready_i) st_q <= NC_R;
        end
        NC_R: begin
          if (r_valid_i && (r_id_i == L2_NC_BUS_RD_ID) && r_last_i) begin
            rdata_q <= lane_hi ? r_data_i[127:64] : r_data_i[63:0];
            err_q   <= (bus_err_code(bus_decode_rresp(r_resp_i)) != 2'd0);
            excl_q  <= (bus_decode_rresp(r_resp_i) == BUS_EXOKAY);
            // 单拍事务：只在 RLAST（=1）到达时收；多拍必是总线侧配置错误
            st_q    <= NC_RSP;
          end
        end
        NC_AW: begin
          if (wr_ready_i) st_q <= NC_W;
        end
        NC_W: begin
          if (w_ready_i) st_q <= NC_B;
        end
        NC_B: begin
          if (b_valid_i && (b_id_i == L2_NC_BUS_WR_ID)) begin
            rdata_q <= '0;
            err_q   <= (bus_err_code(bus_decode_bresp(b_resp_i)) != 2'd0);
            excl_q  <= (bus_decode_bresp(b_resp_i) == BUS_EXOKAY);
            st_q    <= NC_RSP;
          end
        end
        NC_RSP: begin
          if (rsp_ready_i) st_q <= NC_IDLE;
        end
        default: st_q <= NC_IDLE;
      endcase
    end
  end

endmodule
