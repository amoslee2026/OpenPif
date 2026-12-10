// openpif_tlb_inval.sv — sfence.vma / sinval.vma 失效队列（4 项）
//
// 职责
//   缓存软件发来的 `sfence.vma`（及后续 Svinval 的 `sinval.vma`）命令，按序交给
//   顶层失效序列：队列头部给出 {VA, ASID}，`va==0`/`asid==0` 分别表示「全部 VA」/
//   「全部 ASID」（RISC-V：rs1=x0 / rs2=x0）。顶层在三级 TLB 都排空后执行命令，
//   完成一拍脉冲 `pop_i`，队列清空后给出 `done_o`。
//
// 时钟 / 复位
//   单时钟 `clk_i`；`rst_n_i` 异步置位、同步释放。指针/项全 flop（4 项 < 1 Kbit）。
//
// 关键不变量
//   I-1 队列满（4 项）时 `push_ready_o=0`，`sfence_busy_o` 保持到清空。
//   I-2 头部命令在 `pop_i` 前保持不变（顶层可跨多拍执行 128 组 L2 TLB 扫描）。
//   I-3 同拍 push+pop 不丢项；`done_o` 只在 pop 后队列为空且无同拍 push 时给出。
//
// @spec-ref spec/design/microarch/memory.md §12（Svinval 4 项队列、sfence.w.inval 排空）
// @spec-ref spec/design/microarch/interface.md §1（valid/ready 单拍语义）
// @agent-caution Svinval 的 `sinval.vma`/`sfence.w.inval`/`sfence.inval.ir` 与本队列
//   共用同一入口（`sinval` 只需额外保证指令侧完成，接口不变）。
module openpif_tlb_inval
  import openpif_params_pkg::*;
  import openpif_mmu_pkg::*;
(
    input  logic                clk_i,
    input  logic                rst_n_i,
    // ---- 入队（sfence.vma / 写 satp）--------------------------------------
    input  logic                push_valid_i,
    output logic                push_ready_o,
    input  logic [VA_W-1:0]     push_va_i,
    input  logic [15:0]         push_asid_i,
    // ---- 出队（顶部命令；保持到 pop）--------------------------------------
    output logic                cmd_valid_o,
    output logic [VA_W-13:0]    cmd_va_o,
    output logic [15:0]         cmd_asid_o,
    // 第二份键（纯扇出复制，同拍同值）——见下方 out_va_b_q 注释
    output logic [VA_W-13:0]    cmd_va_b_o,
    output logic [15:0]         cmd_asid_b_o,
    output logic                cmd_all_va_o,
    output logic                cmd_all_asid_o,
    // TS-47 下一刀：satp 全清命令插队加载（优先于队列加载，仅 skid 空闲时生效）。
    // `force_accept_o` 为受理脉冲：mmu_top 据此把 satp_pend→satp_run（该轮不弹队列）。
    input  logic                force_load_i,
    output logic                force_accept_o,
    input  logic                pop_i,
    // ---- 状态 --------------------------------------------------------------
    output logic                busy_o,
    output logic                done_o
);

  localparam int DEPTH  = 4;
  localparam int PTR_W  = 2;

  logic [PTR_W-1:0]        head_q;
  logic [PTR_W-1:0]        tail_q;
  logic [PTR_W:0]          cnt_q;
  logic [VA_W-1:0]         va_q [DEPTH];
  logic [15:0]             asid_q [DEPTH];

  logic                    full;
  logic                    empty;
  logic                    push_fire;
  logic                    do_pop;

  assign full       = (cnt_q == (PTR_W+1)'(DEPTH));
  assign empty      = (cnt_q == '0);
  assign push_ready_o = !full;
  assign push_fire  = push_valid_i && push_ready_o;

  // TS-47 下一刀（I-303 首选路线）：**出队侧 skid 寄存**。队头命令在受理时拷入
  // `out_*_q`（保持到 pop），`cmd_*_o` 改由寄存器直出——mmu_top 的失效比较键
  // `head_q → 行读 mux → 命令 mux → 逐项 mmu_va_match → valid_q` 深锥
  // （0.4ns flat 实测 0.4235）的源头（行读 mux + ==0 译码）整段变为寄存器直出。
  // 语义：命令可见性晚 1 拍（push → +2 拍可见 vs 原 +1）；背靠背失效每条 +1 拍
  // （pop 拍不加载下一条）。均为 sfence 域延迟，非热路径（CoreMark bare 无失效）。
  // done/pop/busy 语义不变；查找路径零改动、零加拍。
  logic                    out_v_q;
  logic [VA_W-13:0]        out_va_q;
  logic [15:0]             out_asid_q;
  // 第二份命令键：**纯扇出复制**（同拍、同值、同加载条件），零加拍零语义变化。
  // 为什么需要：失效键要驱 itlb 32 + dtlb 48 项的 VA/ASID 比较，单寄存器扇出 ~80 项
  // 时 flat 0.4 ns 实测 clk-Q + 首级缓冲就占 **0.195 ns**（reg2reg 最差
  // `out_va_q[13] → u_itlb/valid_q[12]` 0.3376，其余全在 0.33 内）。两份各驱一侧
  // （A=itlb+l2tlb，B=dtlb），每份 ~40 项。
  logic [VA_W-13:0]        out_va_b_q;
  logic [15:0]             out_asid_b_q;
  logic                    out_all_va_q;
  logic                    out_all_asid_q;
  logic                    out_is_force_q;   // skid 里是 force 注入的 satp 全清命令

  assign cmd_valid_o    = out_v_q;
  assign cmd_va_o       = out_va_q;
  assign cmd_asid_o     = out_asid_q;
  assign cmd_va_b_o     = out_va_b_q;
  assign cmd_asid_b_o   = out_asid_b_q;
  assign cmd_all_va_o   = out_all_va_q;
  assign cmd_all_asid_o = out_all_asid_q;

  assign busy_o = !empty || out_v_q;
  // 受理脉冲 = 强载条件本身（组合），mmu_top 用它把 satp_pend 转 satp_run。
  assign force_accept_o = force_load_i && !out_v_q;
  // pop 语义：完成拍无条件释放 skid；**force 轮不弹队列头**（该轮执行的是 satp
  // 全清，队列头尚未执行——弹了会丢命令）。队列轮照常前进+给 done。
  assign do_pop = pop_i && !empty && !out_is_force_q;
  assign done_o = do_pop && (cnt_q == (PTR_W+1)'(1)) && !push_fire;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      head_q <= '0;
      tail_q <= '0;
      cnt_q  <= '0;
      out_v_q            <= 1'b0;
      out_va_q           <= '0;
      out_asid_q         <= '0;
      out_va_b_q         <= '0;
      out_asid_b_q       <= '0;
      out_all_va_q       <= 1'b0;
      out_all_asid_q     <= 1'b0;
      out_is_force_q     <= 1'b0;
      for (int i = 0; i < DEPTH; i = i + 1) begin
        va_q[i]   <= '0;
        asid_q[i] <= '0;
      end
    end else begin
      // skid：pop 拍命令完成、寄存器释放（pop 优先）；空闲时加载——satp 强载
      // 优先于队头（保持 satp 对队列的优先语义）。skid 被占用时 force 等待
      //（mmu_top 的 satp_pend 持有），正在执行的队列命令先完成（其全清语义被
      // 随后的 satp 全清所包含，两种顺序均架构安全）。
      if (pop_i) begin
        out_v_q <= 1'b0;                          // 本轮完成：释放执行位
      end else if (force_load_i && !out_v_q) begin
        out_v_q        <= 1'b1;
        out_va_q       <= '0;
        out_asid_q     <= '0;
        out_va_b_q     <= '0;
        out_asid_b_q   <= '0;
        out_all_va_q   <= 1'b1;
        out_all_asid_q <= 1'b1;
        out_is_force_q <= 1'b1;
      end else if (!out_v_q && !empty) begin
        out_v_q        <= 1'b1;
        out_va_q       <= va_q[head_q][VA_W-1:12];
        out_asid_q     <= asid_q[head_q];
        out_va_b_q     <= va_q[head_q][VA_W-1:12];
        out_asid_b_q   <= asid_q[head_q];
        out_all_va_q   <= (va_q[head_q] == '0);
        out_all_asid_q <= (asid_q[head_q] == '0);
        out_is_force_q <= 1'b0;
      end
      if (push_fire) begin
        va_q[tail_q]   <= push_va_i;
        asid_q[tail_q] <= push_asid_i;
        tail_q         <= tail_q + 1'b1;
      end
      if (do_pop) begin
        head_q <= head_q + 1'b1;
      end
      if (push_fire && !do_pop) begin
        cnt_q <= cnt_q + 1'b1;
      end else if (!push_fire && do_pop) begin
        cnt_q <= cnt_q - 1'b1;
      end
    end
  end

endmodule
