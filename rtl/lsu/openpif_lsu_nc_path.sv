// openpif_lsu_nc_path.sv — MMIO / 不可缓存旁路边界（memory.md §13 §15）
//
// 职责
//   把 nc/Device 访问从 LSU 主通路送到 L2/总线：请求类型固定为 `NC_LD`/`NC_ST`
//   （memory.md §15），一笔在途（Device `so=1` 要求逐条串行，§13），完成后用
//   `done_*` 脉冲把结果交回 top（load 数据/存储应答）。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步置位/同步释放 `rst_n_i`。
//
// 关键不变量
//   I-1 `req_valid_i` 在 `req_ready_o` 前保持稳定（top 在 M1 固定给出请求）。
//   I-2 L2 id 由参数 `NC_ID` 给定（默认 4'h1）：top 用 id 0 给 L1D fill、id 1 给
//       核心 NC、id 2 给 PTW probe 的 NC 读（memory.md §15 的 id 空间划分，严格
//       按 id 配对；响应 id 必须原样回显）。
//   I-3 `done_data_o` 已按访问尺寸/符号扩展（FP load 则按 NaN-box 格式化）；总线 beat
//       约定为"含该访问的自然对齐 8 B 块"，因此 nc 访问**不得跨 8 B 边界**（跨 4 KB
//       由 AGU 先拒绝）。注意 `off_q` 是**8 B 块内**的字节偏移（= pa[2:0]），块本身由
//       `pa[3]` 在 128 bit 总线字内选 lane，由 L2 的 NC 通道
//       (`openpif_l2_nc`) 完成 lane 选择与窄传输 strobe 生成。
//   I-4 每次访问只产生一拍 `done_valid_o`（rsp 拍），随后 busy 清除。
//
// @spec-ref spec/design/microarch/memory.md §13（PMA 旁路行为）、§15（NC_LD/NC_ST）
// @spec-ref spec/design/microarch/interface.md §3（LSU/L2 端口契约）
// @agent-caution 跨 8 B 的 nc 访问需要 2 拍 beat 与重组逻辑；接入总线后若不支持
//   必须在 PMA 侧把这类访问标成 Device 并拆分，否则会静默丢字节。

module openpif_lsu_nc_path
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_lsu_pkg::*;
#(
    // L2 响应 id：核心 NC 通道用 1，PTW probe 通道用 2（memory.md §15 的 id 划分）
    parameter logic [3:0] NC_ID = 4'h1
)(
    input  logic                 clk_i,
    input  logic                 rst_n_i,
    // LSU 侧请求（load 或 store，单笔）
    input  logic                 req_valid_i,
    output logic                 req_ready_o,
    input  logic                 req_is_store_i,
    input  logic [PA_W-1:0]      req_pa_i,
    input  logic [3:0]           req_off_i,
    input  logic [3:0]           req_nbytes_i,
    input  logic                 req_uns_i,
    input  logic                 req_is_fp_i,   // FP load（flw/fld）：结果按 NaN-box 格式化
    input  logic [63:0]          req_wdata_i,
    input  logic [ROB_W-1:0]     req_tag_i,
    input  logic [6:0]           req_idx_i,
    // ---- 非缓存原子（I-170/I-171）-----------------------------------------
    //   `req_is_atomic_i`=1 时本笔是 AMO（`req_is_sc_i`=0）或 SC（=1）：与 LD/ST 复用
    //   req 通道；`req_wdata_i` 装 AMO 操作数 / SC 被存值，`req_size_i` 给宽度。
    //   `req_excl_i`=1：LR/SC 需要由 slave 的 exclusive monitor 裁决。
    input  logic                 req_is_atomic_i,
    input  logic                 req_is_sc_i,
    input  amo_op_e              req_amo_op_i,
    input  logic [1:0]           req_size_i,
    input  logic                 req_excl_i,
    // L2 / 总线（NC_LD / NC_ST）
    output logic                 l2_req_valid_o,
    input  logic                 l2_req_ready_i,
    output logic [2:0]           l2_req_type_o,
    output logic [PA_W-1:0]      l2_req_pa_o,
    output logic [3:0]           l2_req_id_o,
    output logic                 l2_req_lock_o,   // ARLOCK/AWLOCK：独占访问
    output logic [63:0]          l2_nc_wdata_o,   // NC_ST 写数据（与 req 同拍有效）
    output logic [7:0]           l2_nc_wstrb_o,   // NC_ST 字节掩码（8 B beat 内）
    input  logic                 l2_rsp_valid_i,
    input  logic [3:0]           l2_rsp_id_i,
    input  logic [63:0]          l2_rsp_data_i,
    input  logic [1:0]           l2_rsp_err_i,
    input  logic                 l2_rsp_excl_i,   // 本笔响应带 EXOKAY（独占成功）
    // 完成
    output logic                 done_valid_o,
    output logic                 done_is_store_o,
    output logic [6:0]           done_idx_o,
    output logic [ROB_W-1:0]     done_tag_o,
    output logic [63:0]          done_data_o,
    output logic                 done_is_fp_o,
    output logic                 done_err_o,
    // 原子完成属性（`done_is_atomic_o`=1 时有效）
    output logic                 done_is_atomic_o,
    output logic                 done_is_sc_o,
    output logic [63:0]          done_new_o,      // AMO RMW 新值（转发/抑制重放）
    output logic                 done_excl_o,     // 独占成功（LR 授予 / SC 写成功）
    output logic                 busy_o
);


  typedef enum logic [2:0] {
    NC_IDLE = 3'd0,
    NC_AR   = 3'd1,   // 发 NC_LD（普通 LD / LR / AMO 读段）
    NC_R    = 3'd2,   // 等读响应
    NC_AW   = 3'd3,   // 发 NC_ST（普通 ST / SC / AMO 写段）
    NC_B    = 3'd4,   // 等写响应
    NC_RSP  = 3'd5    // 单拍完成
  } nc_state_e;

  nc_state_e        st_q;
  logic             is_store_q;
  logic [PA_W-1:0]  addr_q;
  logic [3:0]       off_q;
  logic [3:0]       nbytes_q;
  logic             uns_q;
  logic             fp_q;
  logic [63:0]      wdata_q;
  logic [ROB_W-1:0] tag_q;
  logic [6:0]       idx_q;
  // ---- 非缓存原子（I-170/I-171）-----------------------------------------
  logic             atomic_q;      // 本笔是 AMO/SC（走独占读-算-写序列）
  logic             is_sc_q;       // 原子种类：1=SC，0=AMO
  logic             req_excl_q;    // SC/LR 的"由 slave 监视器裁决"属性
  logic [1:0]       size_q;        // AMO/SC 访问宽度
  amo_op_e          amo_op_q;
  logic [63:0]      operand_q;
  logic [63:0]      old_q;         // AMO 旧值（按访问宽度零扩展）
  logic [63:0]      new_q;         // AMO RMW 新值（转发/抑制重放用）
  logic             rd_excl_q;     // AMO 独占读是否拿到监视器
  logic             sc_ok_q;       // SC 是否写成功
  logic             err_q;         // 本次事务收到 SLVERR/DECERR（架构 access fault 来源）
  logic [63:0]      ld_block_q;    // 读回的 8 B 块

  // DC 不支持对函数返回值做位选（f(...)[7:0]）：先接住 32 bit 结果再切片
  /* verilator lint_off UNUSEDSIGNAL */  // 高位在切片处丢弃，是 DC 兼容写法的副作用
  logic [31:0] byte_mask;
  assign byte_mask = lsu_byte_mask(off_q, nbytes_q);
  /* verilator lint_on UNUSEDSIGNAL */

  logic rsp_hit;
  assign rsp_hit = (st_q == NC_RSP);

  assign req_ready_o     = (st_q == NC_IDLE);
  assign l2_req_valid_o  = (st_q == NC_AR) || (st_q == NC_AW);
  assign l2_req_type_o   = (st_q == NC_AW) ? 3'(L2_NC_ST) : 3'(L2_NC_LD);
  assign l2_req_pa_o     = addr_q;
  assign l2_req_id_o     = NC_ID;
  // ARLOCK：LR 读 / AMO 读；AWLOCK：SC 写（保留为全局时）/ AMO 写（读段拿到监视器时）
  assign l2_req_lock_o   = atomic_q
                           ? ((st_q == NC_AR) ? 1'b1
                                              : (is_sc_q ? req_excl_q : rd_excl_q))
                           : req_excl_q;
  assign l2_nc_wdata_o   = (st_q == NC_AW) ? wdata_q : 64'd0;
  // 普通 ST 的字节掩码按注册后的 off/nbytes 组合给出（原实现同口径）；
  // 原子写用访问宽度对应的 8 B lane 内掩码（L2 再按 addr[3] 搬到 16 B beat）。
  assign l2_nc_wstrb_o   = (st_q == NC_AW)
                           ? (atomic_q ? lsu_size_strb8(size_q) : byte_mask[7:0])
                           : 8'h00;

  // load：从自然对齐 8 B beat 中取字节并扩展；store：无返回数据
  // FP load 走同一取字节路径，只把扩展/装箱换成 NaN-box（flw 高位全 1）
  assign done_valid_o    = rsp_hit;
  assign done_is_store_o = atomic_q ? 1'b1 : is_store_q;
  assign done_is_fp_o    = fp_q && !atomic_q;
  assign done_idx_o      = idx_q;
  assign done_tag_o      = tag_q;
  assign done_data_o     = atomic_q
                           ? (is_sc_q ? {63'd0, ~sc_ok_q}
                                      : lsu_load_align({192'd0, old_q}, 4'd0,
                                                       nbytes_q, uns_q))
                           : (is_store_q ? 64'd0
                                         : (fp_q ? lsu_fp_load_align({192'd0, ld_block_q},
                                                                     off_q, nbytes_q)
                                                 : lsu_load_align({192'd0, ld_block_q},
                                                                  off_q, nbytes_q, uns_q)));
  assign done_err_o      = rsp_hit && err_q;
  assign done_is_atomic_o= rsp_hit && atomic_q;
  assign done_is_sc_o    = rsp_hit && atomic_q && is_sc_q;
  assign done_new_o      = new_q;
  // LR 的独占读授予（SC 据此决定是否走独占写）与 AMO 的原子完成标志
  assign done_excl_o     = rsp_hit && (atomic_q ? (is_sc_q ? sc_ok_q : rd_excl_q)
                                                : rd_excl_q);   // LR 的独占读授予
  assign busy_o          = (st_q != NC_IDLE);

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      st_q       <= NC_IDLE;
      is_store_q <= 1'b0;
      addr_q     <= '0;
      off_q      <= '0;
      nbytes_q   <= '0;
      uns_q      <= 1'b0;
      fp_q       <= 1'b0;
      wdata_q    <= '0;
      tag_q      <= '0;
      idx_q      <= '0;
      atomic_q   <= 1'b0;
      is_sc_q    <= 1'b0;
      req_excl_q <= 1'b0;
      size_q     <= '0;
      amo_op_q   <= AMO_NONE;
      operand_q  <= '0;
      old_q      <= '0;
      new_q      <= '0;
      rd_excl_q  <= 1'b0;
      sc_ok_q    <= 1'b0;
      err_q      <= 1'b0;
      ld_block_q <= '0;
    end else begin
      unique case (st_q)
        NC_IDLE: begin
          if (req_valid_i) begin
            addr_q     <= req_pa_i;
            off_q      <= req_off_i;
            nbytes_q   <= req_is_atomic_i ? 4'(4'd1 << req_size_i) : req_nbytes_i;
            uns_q      <= req_uns_i;
            fp_q       <= req_is_fp_i;
            tag_q      <= req_tag_i;
            idx_q      <= req_idx_i;
            is_store_q <= req_is_store_i;
            atomic_q   <= req_is_atomic_i;
            is_sc_q    <= req_is_sc_i;
            req_excl_q <= req_excl_i;
            size_q     <= req_size_i;
            amo_op_q   <= req_amo_op_i;
            operand_q  <= req_wdata_i;
            rd_excl_q  <= 1'b0;
            sc_ok_q    <= 1'b0;
            err_q      <= 1'b0;
            // 写数据：普通 ST = 被存值；原子 = 操作数（AMO 在写段前被新值覆盖）
            wdata_q    <= req_wdata_i;
            // AMO 先读后写；SC/普通 store 直接写；LR/普通 load 直接读
            st_q       <= (req_is_atomic_i && !req_is_sc_i) ? NC_AR
                        : (req_is_store_i || (req_is_atomic_i && req_is_sc_i)) ? NC_AW
                        : NC_AR;
          end
        end
        NC_AR: begin
          if (l2_req_ready_i) st_q <= NC_R;
        end
        NC_R: begin
          if (l2_rsp_valid_i && (l2_rsp_id_i == NC_ID)) begin
            // 响应错误（SLVERR/DECERR）必须锁住：读段出错时 AMO/SC 的写段**不得**
            // 再发（时钟沿 RMW 的前半段已失败），直接以 done_err 结束本次事务。
            err_q <= err_q | (l2_rsp_err_i != 2'd0);
            if (atomic_q && (l2_rsp_err_i != 2'd0)) begin
              st_q <= NC_RSP;
            end else if (atomic_q) begin
              // AMO 读段：旧值（访问宽度、零扩展）→ RMW 新值 → 写段
              old_q     <= lsu_load_align({192'd0, l2_rsp_data_i}, off_q, nbytes_q, 1'b1);
              new_q     <= lsu_amo_rmw(amo_op_q, size_q,
                                       lsu_load_align({192'd0, l2_rsp_data_i},
                                                      off_q, nbytes_q, 1'b1),
                                       operand_q);
              wdata_q   <= lsu_amo_rmw(amo_op_q, size_q,
                                       lsu_load_align({192'd0, l2_rsp_data_i},
                                                      off_q, nbytes_q, 1'b1),
                                       operand_q);
              rd_excl_q <= l2_rsp_excl_i;
              st_q      <= NC_AW;
            end else begin
              ld_block_q <= l2_rsp_data_i;
              rd_excl_q  <= l2_rsp_excl_i;   // LR：报告监视器是否授予
              st_q       <= NC_RSP;
            end
          end
        end
        NC_AW: begin
          if (l2_req_ready_i) st_q <= NC_B;
        end
        NC_B: begin
          if (l2_rsp_valid_i && (l2_rsp_id_i == NC_ID)) begin
            err_q <= err_q | (l2_rsp_err_i != 2'd0);
            if (atomic_q && is_sc_q) begin
              // SC：独占写 EXOKAY 才算成功；无监视器的普通写恒成功
              sc_ok_q <= !req_excl_q || l2_rsp_excl_i;
              st_q    <= NC_RSP;
            end else if (atomic_q && rd_excl_q && !l2_rsp_excl_i &&
                         (l2_rsp_err_i == 2'd0)) begin
              // AMO 写段监视器丢失（他核插写）：旧值可能已变，重读重试
              st_q    <= NC_AR;
            end else begin
              st_q    <= NC_RSP;
            end
          end
        end
        NC_RSP: begin
          st_q <= NC_IDLE;
        end
        default: st_q <= NC_IDLE;
      endcase
    end
  end

endmodule
