// openpif_sfence.sv — sfence.vma / fence.i 握手与 TVM 检查
//
// 职责
//   把 W1 退休的 `sfence.vma` 转成 MMU/TLB 的 flush 请求（req/ack 握手），
//   把 `fence.i` 转成前端 I-cache/取指流水刷新请求；执行 TVM/U 态权限检查。
//
// 时钟 / 复位
//   单时钟 `clk`，异步置位低有效 `rst_n`；复位无未完成请求。
//
// 关键不变量
//   - `sfence.vma` 在 U 态恒非法；S 态在 `mstatus.TVM=1` 时非法（cause=2）。
//   - 合法 `sfence.vma` 以单拍 `o_flush_req` 保持到 `o_flush_ack`，期间不接受新请求
//     （`o_ready=0`）；`fence.i` 独立握手，可与 sfence 并行未完成（不同资源）。
//   - 非法请求不产生任何 flush/刷新副作用。
//   - `o_flush_addr` 为 VA（rs1），`o_flush_asid` 取自 `satp.ASID`；rs1=x0 的
//     「刷全部」语义用 `o_flush_all` 标明（地址为 0 且 ASID=0 时不做区分）。
//
// @spec-ref spec/design/microarch/system.md §4（C3 排空类）、§3（TVM）
// @spec-ref spec/ip/csr.md §3.2（TVM）、§3.4（mepc/mtvec 约束）
// @spec-invariant 本模块不判断 `fence.i` 的模式（非特权指令，U/S/M 均合法）；
//   它只保证与前端的一次 req/ack 握手。
// @agent-caution 一个未完成 sfence 时不接受第二个：调用方（CSRQ/fence queue）保证
//   串行化；若未来允许多 outstanding，需要在此加 FIFO 并同步 budget。

module openpif_sfence
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;
(
    input  logic             clk,
    input  logic             rst_n,
    // ---- W1 退休：sfence.vma --------------------------------------------
    input  logic             i_sfence_exec,
    input  logic [VA_W-1:0]  i_sfence_va,
    input  logic [15:0]      i_sfence_asid,
    input  logic [1:0]       i_prv,
    input  logic             i_tvm,
    output logic             o_sfence_illegal,
    // ---- MMU flush 握手 -------------------------------------------------
    output logic             o_flush_req,
    output logic [VA_W-1:0]  o_flush_va,
    output logic [15:0]      o_flush_asid,
    output logic             o_flush_all,
    input  logic             i_flush_ack,
    // ---- fence.i 握手 ---------------------------------------------------
    input  logic             i_fence_i_exec,
    output logic             o_fence_i_req,
    input  logic             i_fence_i_ack,
    // ---- 状态 -----------------------------------------------------------
    output logic             o_ready,
    output logic             o_done
);

  logic        sf_valid_q, fi_valid_q;
  logic [VA_W-1:0] sf_va_q;
  logic [15:0] sf_asid_q;
  logic        sf_all_q, done_q;

  logic sf_accept, fi_accept, sf_illegal;

  always_comb begin
    sf_illegal = (i_prv == PRV_U) || ((i_prv == PRV_S) && i_tvm);
    o_sfence_illegal = i_sfence_exec && sf_illegal;
    // 只在空闲时接受新请求；非法请求不占用资源
    sf_accept = i_sfence_exec && !sf_illegal && !sf_valid_q;
    fi_accept = i_fence_i_exec && !fi_valid_q;
    o_flush_req   = sf_valid_q;
    o_flush_va    = sf_va_q;
    o_flush_asid  = sf_asid_q;
    o_flush_all   = sf_all_q;
    o_fence_i_req = fi_valid_q;
    o_ready       = !sf_valid_q && !fi_valid_q;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      sf_valid_q <= 1'b0;
      fi_valid_q <= 1'b0;
      sf_va_q    <= '0;
      sf_asid_q  <= '0;
      sf_all_q   <= 1'b0;
      done_q     <= 1'b0;
    end else begin
      done_q <= 1'b0;
      if (sf_accept) begin
        sf_valid_q <= 1'b1;
        sf_va_q    <= i_sfence_va;
        sf_asid_q  <= i_sfence_asid;
        sf_all_q   <= (i_sfence_va == {VA_W{1'b0}}) && (i_sfence_asid == 16'd0);
      end else if (sf_valid_q && i_flush_ack) begin
        sf_valid_q <= 1'b0;
        done_q     <= 1'b1;
      end
      if (fi_accept) begin
        fi_valid_q <= 1'b1;
      end else if (fi_valid_q && i_fence_i_ack) begin
        fi_valid_q <= 1'b0;
        done_q     <= 1'b1;
      end
    end
  end

  assign o_done = done_q;

endmodule
