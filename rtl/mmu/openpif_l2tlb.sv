// openpif_l2tlb.sv — 二级 TLB（1024 项 = 128 组 × 8 way，1 查 + 1 填/拍，命中 3 拍）
//
// 职责
//   1) 查找：接一条来自 uTLB 的缺失请求，走 `openpif_sram_l2tlb`（RDLAT=1）查组，
//      下一拍在阵列内做 8 路 CAM，第三拍给出 `resp_*`（memory.md §12：命中 3 拍 =
//      1 拍查表 + 1 拍比较 + 1 拍跨模块传递）；
//   2) 填充：PTW 走查完成后装一项（每拍 1 项），替换用每组独立轮转（FIFO 语义）；
//      size 由 `openpif_sram_l2tlb_size` 平行存放（主阵列 80 bit 行无 size 字段）；
//   3) 失效：`sfence.vma` 按 {VA, ASID, global} 清项；全表失效走 8 way 清零快路径；
//      扫描 128 组、每组 1 拍读 + 1 拍清（写与下一组的读同拍），期间 `inval_busy_o`
//      屏蔽查找/填充；
//   4) 复位：按全表清零扫描（阵列无复位端口，sram_list.md §1.1），供 4 态仿真与
//      冷启动使用。
//
// 时钟 / 复位
//   单时钟 `clk_i`；`rst_n_i` 异步置位、同步释放。valid/way_rr/扫描状态全 flop。
//
// 关键不变量
//   I-1 查找流水 1 拍 1 条；`lookup_ready_o` 在上一笔响应未取走时为 0，因此顶层
//       引擎「1 笔在途」的假设成立。
//   I-2 填充总是写 `way_rr_q[set]` 并轮转；同一 {set,VPN,ASID} 不会产生重复项，
//       因为填充只由缺失驱动且查找 1 笔在途。
//   I-3 失效扫描期间不接查找/填充；命中 way 的奇偶错按 miss 处理并就近清零。
//   I-5 失效精度：阵列读口只回**命中 way**（组内 8 路比较在 wrapper 内做），无法按
//       ASID 或按 VA 枚举一组内的所有 way。因此只有「VA+ASID 精确匹配」走逐项扫描
//       清除；`sfence.vma` 仅给 VA（rs2=x0）或仅给 ASID（rs1=x0）时退化为全表清零
//       （ISA 允许失效多于要求，代价是约 130 拍扫描 + L2 命中率）。
//   I-4 只缓存 4 KB 与 64 KB Svnapot 项：`openpif_sram_l2tlb` 的比较键没有页大小
//       域（行内只有 vpn[26:0]），2 MB/1 GB 项存入后只有「页首那个 4 KB」能命中，
//       会让同一超级页的其余访问反复走查。因此 size!=0 的填充**不写阵列**（仍接受
//       握手），超级页只驻留 uTLB（uTLB 的 CAM 按 size 屏蔽低位比较）。
//
// @spec-ref spec/design/microarch/memory.md §12（L2 TLB 1024 项 8-way、3 拍、A/D 走查）
// @spec-ref spec/ip/cache_mmu.md §3.1/§3.3（jTLB 组织与 1 bit 错误处置）
// @spec-ref rtl/mem/openpif_sram_l2tlb.sv（阵列行格式与 CAM 端口）
// @spec-invariant 不做按项精确的「仅 VA」「仅 ASID」失效（I-5 退化为全表）；
//   不缓存 2 MB/1 GB 超级页（I-4）；不做 Sv48（VPN 27 bit）。
// @agent-caution 阵列行没有页大小字段，size 走平行小阵列
//   `rtl/mem/openpif_sram_l2tlb_size`（主阵列 valid=0 时 size 为 don't-care，失效不写 size）；
//   若同一组内出现同 VPN+ASID 的重复项，扫描只清编号最小的那一项（填充路径不会
//   制造这种重复，软件层面由 `sfence.vma` 维持唯一性）。
module openpif_l2tlb
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_mmu_pkg::*;
(
    input  logic                    clk_i,
    input  logic                    rst_n_i,
    // ---- 查找（1 笔在途，3 拍）--------------------------------------------
    input  logic                    lookup_valid_i,
    output logic                    lookup_ready_o,
    input  logic [VA_W-13:0]        lookup_va_i,
    input  logic [15:0]             lookup_asid_i,
    input  logic [1:0]              lookup_tgt_i,     // 0=DTLB, 1=ITLB
    input  logic [1:0]              lookup_lane_i,
    output logic                    resp_valid_o,
    output logic                    resp_hit_o,
    output logic [1:0]              resp_tgt_o,
    output logic [1:0]              resp_lane_o,
    output mmu_entry_t              resp_entry_o,
    // ---- 填充（PTW 走查完成）----------------------------------------------
    input  logic                    fill_valid_i,
    output logic                    fill_ready_o,
    input  mmu_entry_t              fill_entry_i,
    // ---- 失效 ---------------------------------------------------------------
    input  logic                    inval_valid_i,
    output logic                    inval_ready_o,
    input  logic [VA_W-13:0]        inval_va_i,
    input  logic [15:0]             inval_asid_i,
    input  logic                    inval_all_va_i,
    input  logic                    inval_all_asid_i,
    output logic                    inval_busy_o,
    // ---- 状态 ---------------------------------------------------------------
    input  logic                    i_stall_i,
    output logic                    evt_miss_o,
    output logic                    parity_err_o
);

  localparam int SETS    = MMU_L2_SETS;
  localparam int WAYS    = MMU_L2_WAYS;
  localparam int SET_W   = MMU_L2_SET_W;
  localparam int WAY_W   = MMU_L2_WAY_W;
  localparam int ENTRY_W = MMU_L2_ENTRY_W;

  // ---- 流水寄存器 ---------------------------------------------------------
  logic                    s1_valid_q;      // 比较拍（阵列数据在本拍有效）
  logic [SET_W-1:0]        s1_set_q;
  logic [1:0]              s1_tgt_q;
  logic [1:0]              s1_lane_q;

  logic                    s2_valid_q;
  logic                    s2_hit_q;
  logic [1:0]              s2_tgt_q;
  logic [1:0]              s2_lane_q;
  logic [ENTRY_W-1:0]      s2_raw_q;
  logic [1:0]              s2_size_q;

  // ---- 阵列接口 -----------------------------------------------------------
  logic                    rd_en;
  logic [SET_W-1:0]        rd_set;
  logic [MMU_VPN_W-1:0]    rd_vpn;
  logic [15:0]             rd_asid;
  logic                    arr_hit;
  logic [WAY_W-1:0]        arr_way;
  logic [ENTRY_W-1:0]      arr_entry;
  logic [7:0]              wr_en;
  logic [7:0][SET_W-1:0]   wr_addr;
  logic [7:0][ENTRY_W-1:0] wr_data;
  logic [7:0][2:0]         wr_chk;
  logic [7:0]              chk_err;
  logic [7:0][1:0]         size_rd;

  // ---- 替换指针（每组独立轮转，FIFO 语义）----------------------------------
  logic [WAY_W-1:0]        way_rr_q [SETS];

  // ---- 失效/复位扫描 -------------------------------------------------------
  typedef enum logic [1:0] {
    CLR_IDLE = 2'd0,
    CLR_RUN  = 2'd1
  } clr_state_e;

  clr_state_e              clr_state_q;
  logic                    clr_all_q;
  logic [SET_W-1:0]        clr_idx_q;
  logic [15:0]             clr_asid_q;
  logic                    clr_asid_all_q;

  // ---- 校验错就地清零 -----------------------------------------------------
  logic                    kill_valid_q;
  logic [SET_W-1:0]        kill_set_q;
  logic [WAY_W-1:0]        kill_way_q;

  assign inval_busy_o  = (clr_state_q != CLR_IDLE);
  assign inval_ready_o = (clr_state_q == CLR_IDLE);

  // ---- 查找接受 -----------------------------------------------------------
  logic lookup_fire;
  assign lookup_ready_o = (clr_state_q == CLR_IDLE) && !s2_valid_q &&
                          !kill_valid_q && !i_stall_i;
  assign lookup_fire    = lookup_valid_i && lookup_ready_o;

  // ---- 阵列读口：查找优先，扫描次之 ---------------------------------------
  logic sweep_rd_en;
  logic [SET_W-1:0] sweep_set;
  // DC 要求「先声明后使用」（VER-956）：以下信号在本文件后面才被声明，前置到使用之前（仅搬声明）。
  logic [1:0]             clr_phase_q;      // 0=读组, 1=比较（锁存判定）, 2=清/前进
  assign sweep_rd_en = (clr_state_q == CLR_RUN) && !clr_all_q && (clr_phase_q == 2'd0);
  assign sweep_set   = clr_idx_q;

  // 比较键必须与「上一拍读出、本拍有效」的阵列数据对齐：阵列在读出后一拍做组合
  // 比较（wrapper 的 vpn_i/asid_i 在比较拍被采样），因此键要在接收拍寄存。
  //
  // TS-40 结构重做：比较键**只由寄存器驱动**（`key_*_q` / `clr_*_q`），不再有
  // `lookup_fire ? lookup_va_i : …` 这一支。
  //
  // TS-47 下一刀（reg2reg 0.3959→≤0.35）：**键 mux 整个删除**。查找与扫描互斥
  // （扫描只在顶层 drain 后启动，期间无 lookup_fire），扫描受理拍把失效命令键
  // **拷进查找键寄存器** `key_vpn_q/key_asid_q`（扫描期间 lookup 不会覆盖它），
  // 阵列比较键 = `key_vpn_q/key_asid_q` 纯寄存器直出——原 `cmp_scan ? clr_* :
  // key_*` 的 mux 选择锥（clr_state_q → NOR/反相 → 27 bit mux → CAM →
  // kill_valid/s2_hit，flat 0.3959）整段消失。查找路径拍数/时序不变，扫描拍数
  // 不变（判定改从寄存的阵列采样出发，见 sweep 四相位）。
  logic [MMU_VPN_W-1:0] key_vpn_q;
  logic [15:0]          key_asid_q;
  assign rd_en   = lookup_fire | sweep_rd_en;
  assign rd_set  = lookup_fire ? lookup_va_i[SET_W-1:0] : sweep_set;
  assign rd_vpn  = key_vpn_q;
  assign rd_asid = key_asid_q;

  // ---- 读数据比较（阵列数据在下一拍有效）----------------------------------
  logic hit_ok;
  assign hit_ok = arr_hit && !chk_err[arr_way];

  // ---- 失效目标判定 -------------------------------------------------------
  function automatic logic inval_target(input logic        glb,
                                        input logic [15:0] entry_asid,
                                        input logic [15:0] asid,
                                        input logic        asid_all);
    if (asid_all) inval_target = 1'b1;              // rs2=x0：任何 ASID（含 global）
    else          inval_target = !glb && (entry_asid == asid);
  endfunction

  // ---- 填充选择 -----------------------------------------------------------
  logic [SET_W-1:0]        fill_set;
  logic [WAY_W-1:0]        fill_way;
  logic [ENTRY_W-1:0]      fill_raw;
  logic                    fill_fire;
  assign fill_set  = fill_entry_i.vpn[SET_W-1:0];
  assign fill_way  = way_rr_q[fill_set];
  assign fill_raw  = mmu_entry_to_l2(fill_entry_i);
  assign fill_ready_o = (clr_state_q == CLR_IDLE) && !kill_valid_q;
  assign fill_fire = fill_valid_i && fill_ready_o;
  // I-4：超级页不进阵列（见文件头）。
  logic fill_cacheable;
  assign fill_cacheable = (fill_entry_i.size == 2'd0);

  // ---- 扫描：每组三拍（读 / 比较锁存 / 清或前进），命中清除后停在同组重扫 --
  // 三拍制（TS-40：flat 实测 `pend_valid_q → clr_idx_q` 0.56 ns 的最差项来自本拍
  // 组合的 `arr_hit → sweep_clear → clr_idx_q`，横跨「uTLB 缺失 → L2 查表 →
  // 阵列比较」整条链）。比较判定（arr_hit/arr_way/arr_entry）先锁存，下一拍只由
  // 寄存器决定清零/递增，阵列比较结果不再直接落在 clr_idx_q 的 D 上。
  // 代价：精确失效每組 +1 拍（128 组 ⇒ 约 384 拍/次），`sfence.vma` 不是热路径。
  logic                   sweep_wr_valid;
  logic [SET_W-1:0]       sweep_wr_addr;
  logic                   sweep_clear;
  logic                   sweep_hit_q;      // 判定拍寄存：本组命中项需清除
  logic [WAY_W-1:0]       sweep_way_q;
  logic [ENTRY_W-2:0]     sweep_raw_q;      // 行数据（不含阵列 valid 位 [79]）
  // TS-47 下一刀：比较判定改从**寄存的阵列采样**出发（相位 1 采样 → 相位 2 判定），
  // 去掉「cmp_scan_q/键 → CAM → inval_target(asid 比较) → sweep_hit_q」深锥。
  logic                   sweep_arr_hit_q;  // 相位 1 采样：阵列该组命中
  logic                   sweep_arr_g_q;    // 相位 1 采样：命中行 G 位
  logic [15:0]            sweep_arr_asid_q; // 相位 1 采样：命中行 ASID
  assign sweep_wr_valid = (clr_state_q == CLR_RUN) && !clr_all_q &&
                          (clr_phase_q == 2'd3);
  assign sweep_wr_addr  = clr_idx_q;
  assign sweep_clear    = sweep_wr_valid && sweep_hit_q;

  // ---- 写口合成：扫描清零 > 校验错清零 > 填充 ------------------------------
  always_comb begin
    wr_en   = '0;
    wr_addr = '0;
    wr_data = '0;
    wr_chk  = '0;
    for (int w = 0; w < WAYS; w = w + 1) begin
      wr_addr[w] = sweep_wr_addr;
    end
    if (clr_state_q != CLR_IDLE) begin
      if (clr_all_q) begin
        // 全表清零快路径：本组 8 way 一次写 0。
        wr_en   = 8'hFF;
        wr_data = '{default: {ENTRY_W{1'b0}}};
        wr_chk  = '{default: 3'b000};
        for (int w = 0; w < WAYS; w = w + 1) begin
          wr_addr[w] = clr_idx_q;
        end
      end else if (sweep_clear) begin
        wr_en[sweep_way_q]   = 1'b1;
        wr_data[sweep_way_q] = {1'b0, sweep_raw_q};
        wr_chk[sweep_way_q]  = mmu_l2_parity(wr_data[sweep_way_q]);
      end
    end else if (kill_valid_q) begin
      wr_en[kill_way_q]   = 1'b1;
      wr_addr[kill_way_q] = kill_set_q;
      wr_data[kill_way_q] = '0;
      wr_chk[kill_way_q]  = 3'b000;
    end else if (fill_fire && fill_cacheable) begin
      wr_en[fill_way]   = 1'b1;
      wr_addr[fill_way] = fill_set;
      wr_data[fill_way] = fill_raw;
      wr_chk[fill_way]  = mmu_l2_parity(fill_raw);
    end
  end

  // ---- 响应 ---------------------------------------------------------------
  assign resp_valid_o = s2_valid_q;
  assign resp_hit_o   = s2_hit_q;
  assign resp_tgt_o   = s2_tgt_q;
  assign resp_lane_o  = s2_lane_q;
  assign resp_entry_o = mmu_entry_from_l2(s2_raw_q, s2_size_q);
  assign evt_miss_o   = s2_valid_q && !s2_hit_q;
  assign parity_err_o = s1_valid_q && arr_hit && chk_err[arr_way];

  // ---- 页大小旁路阵列 -----------------------------------------------------
  // 页大小旁路阵列：`rtl/mem` 生成的 128 组 × 8 way × 2 bit（物理行 16 bit），
  // 1 组读（RDLAT=1） + 1 way 写；与主阵列同拍同 set/way 写（I-4 的超级页不写）。
  openpif_sram_l2tlb_size u_size (
      .clk_i     (clk_i),
      .rd_en_i   (rd_en),
      .rd_set_i  (rd_set),
      .rd_data_o (size_rd),
      .wr_en_i   (fill_fire && fill_cacheable),
      .wr_set_i  (fill_set),
      .wr_way_i  (fill_way),
      .wr_data_i (fill_entry_i.size)
  );

  // ---- 阵列例化 -----------------------------------------------------------
  /* verilator lint_off PINCONNECTEMPTY */
  openpif_sram_l2tlb u_arr (
      .clk_i        (clk_i),
      .rd_en_i      (rd_en),
      .rd_set_i     (rd_set),
      .vpn_i        (rd_vpn),
      .asid_i       (rd_asid),
      .hit_o        (arr_hit),
      .way_o        (arr_way),
      .entry_o      (arr_entry),
      .multi_hit_o  (),
      .rd_valid_o   (),
      .wr_en_i      (wr_en),
      .wr_addr_i    (wr_addr),
      .wr_data_i    (wr_data),
      .chk_wr_i     (wr_chk),
      .chk_rd_o     (),
      .chk_err_o    (chk_err),
      .chk_err_i    (8'h00),
      .bit_flip_i   ('0)
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // ---- 时序 ---------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      s1_valid_q   <= 1'b0;
      s1_set_q     <= '0;
      s1_tgt_q     <= '0;
      s1_lane_q    <= '0;
      s2_valid_q   <= 1'b0;
      s2_hit_q     <= 1'b0;
      s2_tgt_q     <= '0;
      s2_lane_q    <= '0;
      s2_raw_q     <= '0;
      s2_size_q    <= '0;
      clr_state_q  <= CLR_RUN;      // 复位后全表清零扫描
      clr_phase_q  <= 2'd0;
      clr_all_q    <= 1'b1;
      clr_idx_q    <= '0;
      clr_asid_q   <= '0;
      clr_asid_all_q <= 1'b0;
      kill_valid_q <= 1'b0;
      kill_set_q   <= '0;
      kill_way_q   <= '0;
      sweep_hit_q  <= 1'b0;
      sweep_way_q  <= '0;
      sweep_raw_q  <= '0;
      sweep_arr_hit_q  <= 1'b0;
      sweep_arr_g_q    <= 1'b0;
      sweep_arr_asid_q <= '0;

      for (int s = 0; s < SETS; s = s + 1) begin
        way_rr_q[s] <= '0;
      end
    end else begin
      // ---- 查找流水（T -> T+1 比较 -> T+2 响应）----
      s1_valid_q <= lookup_fire;
      if (lookup_fire) begin
        key_vpn_q <= lookup_va_i;
        key_asid_q <= lookup_asid_i;
        s1_set_q  <= lookup_va_i[SET_W-1:0];
        s1_tgt_q  <= lookup_tgt_i;
        s1_lane_q <= lookup_lane_i;
      end
      s2_valid_q <= s1_valid_q;
      s2_hit_q   <= s1_valid_q && hit_ok;
      s2_tgt_q   <= s1_tgt_q;
      s2_lane_q  <= s1_lane_q;
      s2_raw_q   <= arr_entry;
      s2_size_q  <= size_rd[arr_way];

      // ---- 填充 ----
      if (fill_fire) begin
        way_rr_q[fill_set] <= way_rr_q[fill_set] + 1'b1;
      end

      // ---- 校验错就地清零 ----
      // TS-47：使能与数据分离——阵列比较锥（arr_hit/chk_err[arr_way]）只落在
      // 1 bit 的 kill_valid_q 上；kill_set_q/kill_way_q 无条件捕获（无 ICG 使能），
      // 非 kill 拍的值是 don't-care（所有消费者都被 kill_valid_q 门控）。
      kill_valid_q <= s1_valid_q && arr_hit && chk_err[arr_way] && !kill_valid_q;
      kill_set_q   <= s1_set_q;
      kill_way_q   <= arr_way;

      // ---- 扫描状态机 ----
      unique case (clr_state_q)
        CLR_IDLE: begin
          if (inval_valid_i && inval_ready_o) begin
            // I-5：只有 VA+ASID 两者都给时才能逐项精确清；其余退化全表。
            clr_all_q      <= inval_all_va_i || inval_all_asid_i;
            clr_idx_q      <= '0;
            clr_asid_q     <= inval_asid_i;
            clr_asid_all_q <= inval_all_asid_i;
            clr_phase_q    <= 2'd0;
            clr_state_q    <= CLR_RUN;
            // TS-47 下一刀：扫描键拷进查找键寄存器（扫描期间无 lookup 覆盖它），
            // 阵列比较键保持纯寄存器直出（键 mux 已删）。
            key_vpn_q      <= inval_va_i;
            key_asid_q     <= inval_asid_i;
          end
        end
        CLR_RUN: begin
          if (clr_all_q) begin
            // 全表清零：每拍写一组 8 way
            if (clr_idx_q == SET_W'(SETS - 1)) clr_state_q <= CLR_IDLE;
            else                               clr_idx_q <= clr_idx_q + 1'b1;
          end else begin
            unique case (clr_phase_q)
              2'd0: clr_phase_q <= 2'd1;                  // 读组 -> 下一拍比较
              2'd1: begin                                 // 阵列采样（比较结果锁存）
                sweep_arr_hit_q  <= arr_hit;
                sweep_arr_g_q    <= arr_entry[78];
                sweep_arr_asid_q <= arr_entry[42:27];
                sweep_raw_q      <= arr_entry[ENTRY_W-2:0];
                sweep_way_q      <= arr_way;
                clr_phase_q      <= 2'd2;
              end
              2'd2: begin                                 // 判定（全部从寄存器出发）
                sweep_hit_q <= sweep_arr_hit_q &&
                               inval_target(sweep_arr_g_q, sweep_arr_asid_q,
                                            clr_asid_q, clr_asid_all_q);
                clr_phase_q <= 2'd3;
              end
              default: begin                              // 3: 清（若命中）或前进
                if (sweep_hit_q) begin
                  clr_phase_q <= 2'd0;                    // 同组重扫（可能有重复项）
                end else if (clr_idx_q == SET_W'(SETS - 1)) begin
                  clr_state_q <= CLR_IDLE;
                end else begin
                  clr_idx_q   <= clr_idx_q + 1'b1;
                  clr_phase_q <= 2'd0;
                end
              end
            endcase
          end
        end
        default: begin
          clr_state_q <= CLR_IDLE;
        end
      endcase
    end
  end

endmodule
