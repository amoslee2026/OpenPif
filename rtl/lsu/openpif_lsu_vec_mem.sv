// openpif_lsu_vec_mem.sv — RVV S3 向量访存组引擎（LSU 侧）
//
// 职责
//   把 `openpif_vec_mem` 定序器（rtl/vector/，元素粒度、单飞）送来的**元素组**
//   请求变成一次可缓存的 L1D 访问，并给出恰好一次响应：
//     · 组宽 ≤ `VEC_MEM_GROUP_BYTES`（16 B），带组内字节掩码 `be`；组内允许
//       任意对齐、允许跨 16 B 窗口与跨 4 KiB 页 —— 内部拆成 ≤2 拍：
//       第一拍止于「16 B 窗口边界 / 4 KiB 页边界 / 组尾」的最近者，第二拍从
//       该边界开始（因此第二拍必然窗口对齐，且跨页时单独做一次 DTLB 翻译）；
//     · 翻译共享 DTLB 的 store/AMO 端口（`openpif_lsu_dtlb_ports` 的 vec 口，
//       见该模块）：命中同拍，未命中由前端持有；组内跨页的第二拍另发一次。
//     · L1D 数据访问复用现有 2 读口 + 1 写口：load 走 **lane0 读口**（标量优先，
//       本引擎只在标量流水静默时工作），store 走唯一写口；miss 时等 L1D 的
//       `fill_done` 后重发（复用标量 load/store 的同一唤醒事件）。
//
// 顺序与正确性（与定序器的契约，见 `openpif_vec_mem` 头注释）
//   V-1 组按**程序序串行**处理（组表 FIFO，单飞），一条向量指令的组不会乱序；
//   V-2 调用方保证该向量访存指令是程序序最老（ROB 头）：LSU 受理时要求标量
//       流水静默 + SQ 已排空（`vec_env_idle`），受理到响应之间阻塞新标量发射
//       （`vec_blk`）⇒ 向量与标量访存之间不存在可观察的乱序；
//   V-3 每个被受理的组恰好回一次 `vec_rsp_*`；fault 时**已成功的字节仍回传**
//       （`vec_rsp_be_o` + `vec_rsp_rdata_o` 只含 fault 之前的字节），fault 起始
//       字节由 `vec_rsp_fault_boff_o` 给出 —— 定序器按 `vstart = elem + boff/EEW`
//       截断并回放。
//   V-4 本引擎**不**做异常提交、不写 VR：fault 只是响应字段，架构语义由向量单元
//       的 vstart 重入路径完成。
//
// 限制（与现有标量同口径）
//   nc/IO（DTLB attr 的 cacheable=0）向量访问报 access fault（5/7）：标量 AMO 在
//   nc 上同样未实现 RMW（见 openpif_lsu.sv 头注释的 @agent-caution）；向量访存
//   的 Device 支持留待 PMA 侧统一口径。
//
// @spec-ref spec/design/microarch/fpu_vector.md §5.3/§5.4（元素循环/fault/vstart）
// @spec-ref spec/design/microarch/rvv.md 附录 A-6（S3 访存切片）
// @spec-ref RVV 1.0 §5.4/§7.3（unit-stride/strided、FFO、掩码）
module openpif_lsu_vec_mem
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_mmu_pkg::*;
(
    input  logic                    clk_i,
    input  logic                    rst_n_i,

    // ---- 组请求（组表入队；valid&&ready 才算一条）--------------------------
    input  logic                    vec_req_valid_i,
    output logic                    vec_req_ready_o,
    input  logic                    vec_req_we_i,
    input  logic [VA_W-1:0]         vec_req_va_i,
    input  logic [4:0]              vec_req_nbytes_i,     // 1..VEC_MEM_GROUP_BYTES(=16)
    input  logic [127:0]            vec_req_wdata_i,      // store：组内字节从 bit0 起
    input  logic [15:0]             vec_req_be_i,         // store：组内字节掩码
    input  logic [7:0]              vec_req_elem_idx_i,   // 首元素号（仅回传）

    // ---- 组响应（恰好一次；ready 用于定序器背压）--------------------------
    output logic                    vec_rsp_valid_o,
    input  logic                    vec_rsp_ready_i,
    output logic [127:0]            vec_rsp_rdata_o,
    output logic [15:0]             vec_rsp_be_o,
    output logic [7:0]              vec_rsp_elem_idx_o,
    output logic                    vec_rsp_fault_o,
    output logic [4:0]              vec_rsp_cause_o,
    output logic [VA_W-1:0]         vec_rsp_tval_o,
    output logic [3:0]              vec_rsp_fault_boff_o,

    // ---- DTLB 向量口（共享端口 2，见 openpif_lsu_dtlb_ports）---------------
    output logic                    vec_tlb_v_o,
    output logic [VA_W-1:0]         vec_tlb_va_o,
    output logic [1:0]              vec_tlb_acc_o,
    input  logic                    vec_tlb_ok_i,
    input  logic [PA_W-1:0]         vec_tlb_pa_i,
    input  logic [1:0]              vec_tlb_fault_i,
    input  logic [4:0]              vec_tlb_cause_i,
    input  logic [VA_W-1:0]         vec_tlb_tval_i,
    // 只消费 cacheable（bit5）；其余属性位留给 PMA 统一口径，显式豁免。
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [5:0]              vec_tlb_attr_i,
    /* verilator lint_on UNUSEDSIGNAL */

    // ---- L1D lane0 读口（标量优先：本引擎只在标量静默时驱动）-------------
    output logic                    vec_ld_v_o,
    input  logic                    vec_ld_ready_i,
    output logic [PA_W-1:0]         vec_ld_pa_o,
    output logic [3:0]              vec_ld_off_o,
    output logic [3:0]              vec_ld_nbytes_o,
    input  logic                    vec_ld_rsp_v_i,
    input  logic                    vec_ld_rsp_hit_i,
    input  logic [127:0]            vec_ld_rsp_win_i,   // 本拍不跨 16 B 窗口

    // ---- L1D 写口 ----------------------------------------------------------
    output logic                    vec_st_v_o,
    input  logic                    vec_st_ready_i,
    output logic [PA_W-1:0]         vec_st_pa_o,
    output logic [127:0]            vec_st_data_o,
    output logic [15:0]             vec_st_be_o,
    input  logic                    vec_st_done_i,
    input  logic                    vec_st_miss_i,

    // ---- miss 唤醒（来自 u_l1d 的 `fill_done_valid_o`）---------------------
    input  logic                    fill_done_i,

    // ---- 忙（LSU 用它阻塞新标量发射）--------------------------------------
    output logic                    vec_busy_o
);

  localparam int GN = VEC_MEM_GROUPS;
  localparam int GW = $clog2(GN);
  localparam int NBYTES = VEC_MEM_GROUP_BYTES;

  // =====================================================================
  // 组表（按组分配，不逐元素）—— FIFO，head 出队，tail 入队
  // =====================================================================
  logic [VA_W-1:0]   va_q [GN];
  logic [4:0]        nb_q [GN];
  logic [127:0]      wd_q [GN];
  logic [15:0]       be_q [GN];
  logic [7:0]        ei_q [GN];
  logic              we_q [GN];

  logic [GW-1:0]     head_q, tail_q;
  logic [GW:0]       cnt_q;

  logic              enq;
  logic              deq;

  assign vec_req_ready_o = (cnt_q != (GW+1)'(GN));

  assign enq = vec_req_valid_i && vec_req_ready_o;
  assign deq = vec_rsp_valid_o && vec_rsp_ready_i;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      head_q <= '0;
      tail_q <= '0;
      cnt_q  <= '0;
      for (int i = 0; i < GN; i++) begin
        va_q[i] <= '0;
        nb_q[i] <= '0;
        wd_q[i] <= '0;
        be_q[i] <= '0;
        ei_q[i] <= '0;
        we_q[i] <= '0;
      end
    end else begin
      if (enq) begin
        va_q[tail_q] <= vec_req_va_i;
        nb_q[tail_q] <= vec_req_nbytes_i;
        wd_q[tail_q] <= vec_req_wdata_i;
        be_q[tail_q] <= vec_req_be_i;
        ei_q[tail_q] <= vec_req_elem_idx_i;
        we_q[tail_q] <= vec_req_we_i;
        tail_q <= tail_q + 1'b1;
      end
      if (deq) head_q <= head_q + 1'b1;
      // 占用计数（enq/deq 同拍可同时发生），分两支避免 1 bit 常量扩宽告警。
      if (enq && !deq)      cnt_q <= cnt_q + 1'b1;
      else if (!enq && deq) cnt_q <= cnt_q - 1'b1;
    end
  end

  // =====================================================================
  // 主动组（head）寄存器与拆拍
  // =====================================================================
  typedef enum logic [2:0] {
    S_IDLE = 3'd0,
    S_TLB  = 3'd1,
    S_LD   = 3'd2,
    S_LDW  = 3'd3,
    S_ST   = 3'd4,
    S_STW  = 3'd5,
    S_WAIT = 3'd6,
    S_RSP  = 3'd7
  } st_e;

  st_e               st_q;

  logic              act_we_q;
  logic [VA_W-1:0]   act_va_q;
  logic [4:0]        act_nb_q;
  logic [127:0]      act_wd_q;
  logic [15:0]       act_be_q;
  logic [7:0]        act_ei_q;

  logic [1:0]        part_q;        // 0 = 首拍；1 = 第二拍
  logic              pg_cross_q;    // 组跨 4 KiB 页（第二拍要另做翻译）
  logic [4:0]        first_len_q;   // 首拍字节数（拆拍判据，锁存；1..16）
  // 本拍 PA 的页号：翻译成功拍锁存。**不得**用线上 `vec_tlb_pa_i` —— DTLB 的
  // 命中响应只与 req_valid 同拍，出 S_TLB 后线上值已不是本组的翻译结果。
  logic [PA_W-1:0]   p_pa_q;        // 本拍翻译结果（PA 全宽）

  // 响应/故障锁存
  logic [127:0]      acc_data_q;
  logic [15:0]       acc_be_q;
  logic              fault_q;
  logic [4:0]        fcause_q;
  logic [VA_W-1:0]   ftval_q;
  logic [3:0]        fboff_q;

  // 访问等待
  logic [1:0]        ld_pipe_q;     // L1D 读口固定 2 拍响应（fire → +2）
  logic [1:0]        st_wait_q;     // store 结果窗口（+2 miss / +3 done）
  logic              st_done_l_q;
  logic              st_miss_l_q;
  logic              retry_ld_q;    // S_WAIT 返回后走读口（否则写口）
  logic              wait_fill_q;   // S_WAIT 入口同拍已见 fill_done（防丢唤醒）

  // ---- 拆拍（组合，源自 act_*）------------------------------------------
  //   分界 = min(组尾, 16 B 窗口边界, 4 KiB 页边界)；第二拍从分界开始，必为窗口
  //   对齐地址（窗口/页边界都是 16 B 对齐）⇒ 至多两拍、第二拍不跨窗口。
  logic [13:0]       first_len14;
  logic [4:0]        p_len;
  logic [3:0]        p_off;
  logic [3:0]        p_boff;
  logic [VA_W-1:0]   p_va;
  logic [127:0]      p_wdata;
  logic [15:0]       p_be;

  always_comb begin
    automatic logic [13:0] l0, l1, l2, lm;
    l0 = 14'(act_nb_q);
    l1 = 14'(NBYTES) - 14'(act_va_q[3:0]);
    l2 = 14'h1000 - 14'(act_va_q[11:0]);
    lm = (l0 < l1) ? l0 : l1;
    first_len14 = (lm < l2) ? lm : l2;
    if (first_len14 == 14'd0) first_len14 = 14'd1;   // act_nb≥1 时不可能为 0

    if (part_q == 2'd0) begin
      p_len  = first_len14[4:0];
      p_va   = act_va_q;
      p_boff = 4'd0;
    end else begin
      p_len  = 5'(act_nb_q) - first_len14[4:0];
      p_va   = act_va_q + VA_W'(first_len14[4:0]);
      p_boff = first_len14[3:0];   // 有第二拍 ⇒ 首拍 ≤15
    end
    p_off   = p_va[3:0];
    p_wdata = 128'(act_wd_q) >> (p_boff * 8);
    p_be    = (act_be_q >> p_boff) & ~(16'hFFFF << p_len);
  end

  logic [PA_W-1:0]   cur_pa;        // 本拍 PA（翻译结果 / 同页推导）
  logic              part1_exists;

  assign part1_exists = (5'(act_nb_q) > first_len_q);
  // 跨页/首拍：用锁存的翻译页号；同页第二拍：页号复用、低 12 bit 取本拍 VA
  //   （任何页大小下同一 4 KiB 页内 PA[11:0] == VA[11:0]）。
  assign cur_pa = (part_q == 2'd0) ? p_pa_q : {p_pa_q[PA_W-1:12], p_va[11:0]};

  // 本拍 PA 的字节偏移（用于写口 be/data 与读口 off）
  // p_wdata/p_be 已按组内偏移右对齐；写口期望「16 B 窗口内」的 be，p_off 即窗口偏移
  logic [15:0] p_be_win;
  assign p_be_win = p_be << p_off;

  // L1D 读口的 `nbytes` 是 4 bit（标量单元素 ≤8 B，跨窗另拆）；向量拍宽可达
  // 16 B ⇒ 对齐的整 16 B 拍传 15（L1D 只用它做「off+nbytes>16 ⇒ 跨窗」判定与
  // 回显；15 不触发跨窗，且本引擎自己按 p_len 取字节，不回显该值）。
  logic [3:0] p_len_port;
  assign p_len_port = (p_len == 5'd16) ? 4'd15 : p_len[3:0];

  // =====================================================================
  // 主状态机
  // =====================================================================
  assign vec_busy_o = (cnt_q != 0) || (st_q != S_IDLE);

  assign vec_ld_v_o = (st_q == S_LD);
  assign vec_ld_pa_o = cur_pa;
  assign vec_ld_off_o = p_off;
  assign vec_ld_nbytes_o = p_len_port;

  assign vec_st_v_o = (st_q == S_ST);
  assign vec_st_pa_o = cur_pa;
  assign vec_st_data_o = p_wdata << (p_off * 8);   // 对齐到 16 B 窗口
  assign vec_st_be_o = p_be_win;

  assign vec_tlb_v_o = (st_q == S_TLB);
  assign vec_tlb_va_o = p_va;
  assign vec_tlb_acc_o = act_we_q ? MMU_ACC_STORE : MMU_ACC_LOAD;

  assign vec_rsp_valid_o = (st_q == S_RSP);
  assign vec_rsp_rdata_o = acc_data_q;
  assign vec_rsp_be_o = acc_be_q;
  assign vec_rsp_elem_idx_o = act_ei_q;
  assign vec_rsp_fault_o = fault_q;
  assign vec_rsp_cause_o = fcause_q;
  assign vec_rsp_tval_o = ftval_q;
  assign vec_rsp_fault_boff_o = fboff_q;

  // 本拍读口响应（只在固定响应拍采信）
  logic              ld_rsp_now;
  logic [127:0]      ld_part;
  logic [15:0]       ld_mask;
  logic [127:0]      ld_mask128;    // 按字节展开的 128 bit 掩码

  assign ld_rsp_now = (st_q == S_LDW) && ld_pipe_q[1] && vec_ld_rsp_v_i;
  // 本拍不跨 16 B 窗口 ⇒ 只需低 128 bit 字，按窗口偏移右移到组内起点
  assign ld_part    = vec_ld_rsp_win_i >> (p_off * 8);
  assign ld_mask    = ~(16'hFFFF << p_len);
  always_comb begin
    for (int i = 0; i < 16; i++) ld_mask128[i*8 +: 8] = ld_mask[i] ? 8'hFF : 8'h00;
  end

  logic              st_rsp_now;   // store 结果窗口到期
  assign st_rsp_now = (st_q == S_STW) && (st_wait_q == 2'd0) &&
                      (vec_st_done_i || st_done_l_q || vec_st_miss_i || st_miss_l_q);

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      st_q <= S_IDLE;
      act_we_q <= 1'b0;
      act_va_q <= '0;
      act_nb_q <= '0;
      act_wd_q <= '0;
      act_be_q <= '0;
      act_ei_q <= '0;
      part_q <= 2'd0;
      pg_cross_q <= 1'b0;
      first_len_q <= 5'd0;
      p_pa_q <= '0;
      acc_data_q <= '0;
      acc_be_q <= '0;
      fault_q <= 1'b0;
      fcause_q <= 5'd0;
      ftval_q <= '0;
      fboff_q <= 4'd0;
      ld_pipe_q <= 2'd0;
      st_wait_q <= 2'd0;
      st_done_l_q <= 1'b0;
      st_miss_l_q <= 1'b0;
      retry_ld_q <= 1'b0;
      wait_fill_q <= 1'b0;
    end else begin
      // 每拍默认递减等待计数器（fire 拍会覆盖）
      if (st_wait_q != 2'd0) st_wait_q <= st_wait_q - 2'd1;
      ld_pipe_q <= {ld_pipe_q[0], 1'b0};

      case (st_q)
        S_IDLE: begin
          if (cnt_q != 0) begin
            act_we_q <= we_q[head_q];
            act_va_q <= va_q[head_q];
            act_nb_q <= nb_q[head_q];
            act_wd_q <= wd_q[head_q];
            act_be_q <= be_q[head_q];
            act_ei_q <= ei_q[head_q];
            part_q   <= 2'd0;
            pg_cross_q <= (13'(va_q[head_q][11:0]) + 13'(nb_q[head_q])) > 13'h1000;
            first_len_q <= 5'd0;   // 下一拍 S_TLB 时由组合式算出；此处占位
            p_pa_q <= '0;
            acc_data_q <= '0;
            acc_be_q <= '0;
            fault_q <= 1'b0;
            fcause_q <= 5'd0;
            ftval_q <= '0;
            fboff_q <= 4'd0;
            st_done_l_q <= 1'b0;
            st_miss_l_q <= 1'b0;
            st_wait_q <= 2'd0;
            ld_pipe_q <= 2'd0;
            retry_ld_q <= 1'b0;
            wait_fill_q <= 1'b0;
            st_q <= S_TLB;
          end
        end

        S_TLB: begin
          // 首拍的拆拍长度在此锁存（act_* 已稳定一拍）
          if (part_q == 2'd0) first_len_q <= first_len14[4:0];
          // 同页第二拍不需要翻译，直接推导 PA
          if (part_q == 2'd1 && !pg_cross_q) begin
            st_q <= act_we_q ? S_ST : S_LD;
          end else if (vec_tlb_ok_i) begin
            if (vec_tlb_fault_i != MMU_OK) begin
              fault_q  <= 1'b1;
              fcause_q <= vec_tlb_cause_i;
              ftval_q  <= vec_tlb_tval_i;
              fboff_q  <= p_boff;
              st_q     <= S_RSP;
            end else if (!vec_tlb_attr_i[5]) begin
              // 非可缓存（nc/IO）：本实现按 access fault 处理（见模块头「限制」）
              fault_q  <= 1'b1;
              fcause_q <= act_we_q ? 5'(EXC_STORE_ACCESS) : 5'(EXC_LOAD_ACCESS);
              ftval_q  <= p_va;
              fboff_q  <= p_boff;
              st_q     <= S_RSP;
            end else begin
              p_pa_q <= vec_tlb_pa_i;
              st_q <= act_we_q ? S_ST : S_LD;
            end
          end
        end

        S_LD: begin
          if (vec_ld_ready_i) begin
            ld_pipe_q <= 2'b01;
            st_q <= S_LDW;
          end
        end

        S_LDW: begin
          if (ld_rsp_now) begin
            if (vec_ld_rsp_hit_i) begin
              acc_data_q <= acc_data_q |
                            ((ld_part & ld_mask128) << (p_boff * 8));
              acc_be_q   <= acc_be_q | (ld_mask << p_boff);
              if (part_q == 2'd0 && part1_exists) begin
                part_q <= 2'd1;
                st_q   <= S_TLB;
              end else begin
                st_q <= S_RSP;
              end
            end else begin
              // miss / ECC 不可纠错：等 L1D 的 fill 唤醒后重发本拍
              retry_ld_q <= 1'b1;
              wait_fill_q <= fill_done_i;
              st_q <= S_WAIT;
            end
          end
        end

        S_ST: begin
          if (vec_st_ready_i) begin
            st_wait_q   <= 2'd2;
            st_done_l_q <= 1'b0;
            st_miss_l_q <= 1'b0;
            st_q <= S_STW;
          end
        end

        S_STW: begin
          if (vec_st_done_i) st_done_l_q <= 1'b1;
          if (vec_st_miss_i) st_miss_l_q <= 1'b1;
          if (st_rsp_now) begin
            if (vec_st_miss_i || st_miss_l_q) begin
              // 行缺失 / 读口被占：等 fill 后重发（同一 PA，无需再翻译）
              retry_ld_q <= 1'b0;
              wait_fill_q <= fill_done_i;
              st_q <= S_WAIT;
            end else if (part_q == 2'd0 && part1_exists) begin
              part_q <= 2'd1;
              st_q   <= S_TLB;
            end else begin
              st_q <= S_RSP;
            end
          end
        end

        S_WAIT: begin
          if (fill_done_i || wait_fill_q) begin
            wait_fill_q <= 1'b0;
            st_q <= retry_ld_q ? S_LD : S_ST;
          end
        end

        S_RSP: begin
          if (vec_rsp_ready_i) st_q <= S_IDLE;
        end

        default: st_q <= S_IDLE;
      endcase
    end
  end

endmodule
