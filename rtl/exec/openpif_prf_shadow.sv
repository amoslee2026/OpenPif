// openpif_prf_shadow.sv — PRF 影子阵列 / 操作数陈旧检查（SIM-only，`ifndef SYNTHESIS`）
//
// 职责
//   把 **真正送进 PRF 阵列的写口**（exec_top 的 int_wr_en/addr/data 与 wb_arb 的
//   fp 写口）镜像到一份影子阵列里，并在每个读口上做两类检查：
//     ① 值检查：读数据必须等于该 preg 最近一次真实写入的值。不等 ⇒ 消费者读到
//        比生产者写回更老的操作数（I-40/I-53/I-55 这一类"陈旧操作数"故障）。
//     ② 同拍读写检查：读的 preg 若在同一拍被**别的 uop** 写 ⇒ 消费者在生产者写
//        回的那一拍就发射了，读旧值语义（PRF WR_BYPASS=0）会让它拿到旧值。
//        例外是 w5（LSU load/AMO）：`LD_USE_BYPASS=1` 时 exec_top 会把 w5 的写
//        数据同拍前递到读口（I-7），这一情形改为检查"读值 == w5 本拍写值"。
//        其余写口（w0..w4）没有前递，命中仍然是契约被破坏。
//
//   为什么放在 exec_top（而不是 core_top）
//     唤醒/就绪侧的信号（wb_arb 的 prf_*_wr_*）是"打算写"，与真正写进阵列的
//     写口可能不同（I-55 的审计对象就是这个差集）。影子必须挂在**实际写口**上，
//     否则检查会跟着错的信号一起错。
//
// 关键不变量
//   - 影子只在时钟沿更新，读比较在沿前采样 ⇒ 比较双方都是"沿前的阵列内容"，
//     与阵列 `WR_BYPASS=0`（读旧值）语义严格对齐。
//   - preg 0（int x0）不写不存，读恒 0；影子对 preg 0 只做"读出必须为 0"检查。
//   - 每个读组 g 与"同一 uop 的写口"w 的映射 = {g<5 → w=g, g=5/6 → w=5}；同拍
//     读写命中同一 preg 且来自同一 uop 时是合法自反旁路（见 openpif_prf.sv I-1），
//     不报同拍读写；值检查仍然照做。
//   - fp 读口 0 ← P5（FPU，写 fw0）；fp 读口 1 是 fp store 数据源（没有对应写口）。
//   - 未写过的 preg（`vld=0`）无法判定值，跳过（复位后架构初值不经 PRF 写入）。
//   - `+no_shadow_prf` 关掉全部检查（长跑性能用）；检查默认开。
//
// @spec-ref spec/design/microarch/backend.md §4（PRF 读旧值 + e1_res 直通）
// @spec-ref spec/design/microarch/interface.md §6（I1 ready 与写回时序）
// @agent-caution 本模块只是观测：除 `$error` 外没有任何输出，也不得驱动任何数据
//   通路信号。新增写口/读口时必须同步改这里的端口映射，否则检查会漏口。

module openpif_prf_shadow
  import openpif_params_pkg::*;
  import openpif_exec_pkg::*;
#(
    // 与 exec_top 的 `LD_USE_BYPASS` 同源：置 1 时读侧的 w5 同拍命中由
    // exec_top 前递写总线数据（I-7），影子按"必须等于 w5 的写数据"检查。
    parameter bit LD_USE_BYPASS = 1'b0,
    // 与 exec_pkg 的 `MUL_W4_BYPASS` 同源（I-8）：置 1 时读侧的 w4（MDU）同拍
    // 命中同样由写总线前递 ⇒ 按"必须等于 w4 的写数据"检查（`g != 3`）。
    parameter bit MUL_W4_FWD = 1'b0
) (
    input  logic                                        clk_i,
    input  logic                                        rst_n_i,

    // ---- 实际 int 写口（已含 x0/store 抑制，直接连 PRF 阵列写口）----------
    input  logic [PRF_INT_WR_PORTS-1:0]                 int_wr_en_i,
    input  logic [PRF_INT_WR_PORTS-1:0][PREG_W-1:0]     int_wr_addr_i,
    input  logic [PRF_INT_WR_PORTS-1:0][63:0]           int_wr_data_i,
    input  logic [PRF_INT_WR_PORTS-1:0][ROB_W-1:0]      int_wr_tag_i,

    // ---- 实际 int 读口（PRF_RD_GROUPS 组双源）------------------------------
    input  logic [PRF_RD_GROUPS-1:0]                    rd_en_i,
    input  logic [PRF_RD_GROUPS-1:0][1:0][PREG_W-1:0]   rd_addr_i,
    input  logic [PRF_RD_GROUPS-1:0][1:0][63:0]         rd_data_i,

    // ---- E2 提前写回（load-use 3→2）：LSU 在 M1 拍的前递源 -----------------
    //   exec_top 在 `rd_data_o` 上把它的数据覆盖进读口（比 w5 早一拍、**不写
    //   PRF**）。影子必须认这条前递，否则会把"合法的本拍新值"报成 STALE-READ
    //   （PRF 里还是旧值，且同拍没有对应写口）。
    input  logic [1:0]                                  e2_wb_valid_i,
    input  logic [1:0][PREG_W-1:0]                      e2_wb_preg_i,
    input  logic [1:0][63:0]                            e2_wb_data_i,

    // ---- 实际 fp 写口 ------------------------------------------------------
    input  logic [PRF_FP_WR_PORTS-1:0]                  fp_wr_en_i,
    input  logic [PRF_FP_WR_PORTS-1:0][FP_PREG_W-1:0]   fp_wr_addr_i,
    input  logic [PRF_FP_WR_PORTS-1:0][63:0]            fp_wr_data_i,
    input  logic [PRF_FP_WR_PORTS-1:0][ROB_W-1:0]       fp_wr_tag_i,

    // ---- 实际 fp 读口 ------------------------------------------------------
    input  logic [PRF_FP_RD_PORTS-1:0]                  fp_rd_en_i,
    input  logic [PRF_FP_RD_PORTS-1:0][FP_PREG_W-1:0]   fp_rd_addr_i,
    input  logic [PRF_FP_RD_PORTS-1:0][63:0]            fp_rd_data_i
);

  localparam int INT_N = PRF_INT_ENTRIES;
  localparam int FP_N  = PRF_FP_ENTRIES;

  logic [INT_N-1:0][63:0]   sh_int;
  logic [INT_N-1:0]         sh_int_vld;
  logic [INT_N-1:0][ROB_W-1:0] sh_int_tag;

  logic [FP_N-1:0][63:0]    sh_fp;
  logic [FP_N-1:0]          sh_fp_vld;
  logic [FP_N-1:0][ROB_W-1:0] sh_fp_tag;

  // 读组 g → 同一 uop 的 int 写口（其余写口视为"别的 uop"）
  function automatic int grp_wr_port(input int g);
    return (g < 5) ? g : 5;
  endfunction

  bit shadow_off;

  initial begin
    shadow_off = $test$plusargs("no_shadow_prf");
    if (!shadow_off)
      $display("[shadow_prf] enabled (int %0d / fp %0d entries)", INT_N, FP_N);
  end

  integer cyc;
  always_ff @(posedge clk_i) cyc <= (rst_n_i ? cyc + 1 : 0);

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      sh_int_vld <= '0;
      sh_fp_vld  <= '0;
      // 逐项清零：整条 `'0` 在 -Wall 下会触发超大复制的 WIDTHCONCAT 告警
      for (int i = 0; i < INT_N; i++) begin
        sh_int[i]     <= '0;
        sh_int_tag[i] <= '0;
      end
      for (int i = 0; i < FP_N; i++) begin
        sh_fp[i]     <= '0;
        sh_fp_tag[i] <= '0;
      end
    end else begin
      if (!shadow_off) begin
        // ---- ① int 读侧检查（沿前值 = 上一拍写入后的阵列内容）-----------
        for (int g = 0; g < PRF_RD_GROUPS; g++) begin
          for (int s = 0; s < 2; s++) begin
            if (rd_en_i[g]) begin
              automatic logic [PREG_W-1:0] p = rd_addr_i[g][s];
              automatic int               wp = grp_wr_port(g);
              // I-7：w5 同拍命中由 exec_top 前递写总线数据；影子验证"确实拿到了
              // 本拍要写的值"，且不再按读旧值口径报同拍读写/值不符。
              // **g=3（P3/分支）例外，与 `exec_top.sv` 的 `rd_fwd_hit` 同口径**：
              // P3 不做 w5 同拍前递（`int_wr_en[5]→rd_data[3]→flush→int_wr_en[5]`
              // 真实组合环；BR 分区 `EARLY_WAKE=0`，分支不会去消费同拍新值）。
              // 分支在 w5 写同 preg 的这拍读到阵列**旧值**是合法的（写发生在沿上），
              // 影子不得按"必须等于 w5 新值"判，否则旧读者被误报 BYPASS-MISMATCH。
              automatic logic             fwd_ok = LD_USE_BYPASS && (g != 3) &&
                                                    int_wr_en_i[5] &&
                                                    (int_wr_addr_i[5] == p);
              // I-8：w4（MDU）同拍命中同样由写总线前递（只做组 0..2，与 exec_top 一致）
              // I-639：MAC 累加数读口 = 读组 7 的 **s1**，w4 同拍前递对它同样生效
              // （与 `exec_top` 的 `rd_mul_hit` 组掩码 `(g<3) || (g==7 && s==1)` 严格同源）。
              automatic logic             mul_ok = MUL_W4_FWD &&
                                                    ((g < 3) ||
                                                     ((g == PRF_RD_GROUPS-1) && (s == 1))) &&
                                                    int_wr_en_i[4] &&
                                                    (int_wr_addr_i[4] == p);
              // E2 前递（load-use 3→2）：比 w5 早一拍、且本拍**不写** PRF。
              automatic logic             e2_ok = LD_USE_BYPASS && (g != 3) &&
                                                   ((e2_wb_valid_i[0] && (e2_wb_preg_i[0] == p)) ||
                                                    (e2_wb_valid_i[1] && (e2_wb_preg_i[1] == p)));
              automatic logic [63:0]      e2_dat = (e2_wb_valid_i[0] &&
                                                    (e2_wb_preg_i[0] == p))
                                                   ? e2_wb_data_i[0] : e2_wb_data_i[1];
              if (p == '0) begin
                if (rd_data_i[g][s] != '0)
                  $error("[shadow_prf] cyc=%0d grp=%0d src=%0d read preg 0 (x0) = %0h, must be 0",
                         cyc, g, s, rd_data_i[g][s]);
              end else if (e2_ok) begin
                // 命中 E2 前递：读值必须等于本拍 LSU 给出的数据
                if (rd_data_i[g][s] != e2_dat)
                  $error("[shadow_prf] cyc=%0d BYPASS-MISMATCH(E2): grp=%0d src=%0d preg=%0d read=%0h e2=%0h",
                         cyc, g, s, p, rd_data_i[g][s], e2_dat);
              end else if (mul_ok) begin
                // I-8：命中 w4（MUL/DIV）同拍前递：读值必须等于本拍 w4 写数据
                // （64 b 成品，含 MULW 截断/sext；本层不重塑宽度）
                if (rd_data_i[g][s] != int_wr_data_i[4])
                  $error("[shadow_prf] cyc=%0d BYPASS-MISMATCH(W4/MUL): grp=%0d src=%0d preg=%0d read=%0h w4(new)=%0h tag=%0d",
                         cyc, g, s, p, rd_data_i[g][s], int_wr_data_i[4], int_wr_tag_i[4]);
              end else begin
                if (fwd_ok && (rd_data_i[g][s] != int_wr_data_i[5]))
                  $error("[shadow_prf] cyc=%0d BYPASS-MISMATCH: grp=%0d src=%0d preg=%0d read=%0h w5(new)=%0h",
                         cyc, g, s, p, rd_data_i[g][s], int_wr_data_i[5]);
                // 同拍"别的 uop"写同 preg 且不是 w5/w4 同拍前递源 ⇒ 消费者在写回
                // 拍发射，读到旧值（IQ 同拍唤醒只覆盖 w5 与 w4）
                for (int w = 0; w < PRF_INT_WR_PORTS; w++) begin
                  if ((w != wp) && int_wr_en_i[w] && (int_wr_addr_i[w] == p) &&
                      !(LD_USE_BYPASS && (w == 5)) && !(MUL_W4_FWD && (w == 4)))
                    $error("[shadow_prf] cyc=%0d STALE-READ: grp=%0d src=%0d preg=%0d read while w%0d (tag=%0d) writes it; read=%0h new=%0h",
                           cyc, g, s, p, w, int_wr_tag_i[w], rd_data_i[g][s],
                           int_wr_data_i[w]);
                end
                // 值检查：与最近一次真实写入比较（前递命中时读的是"本拍新值"，
                // 影子要到下一拍才更新，故跳过）
                if (!fwd_ok && sh_int_vld[p] && (rd_data_i[g][s] != sh_int[p]))
                  $error("[shadow_prf] cyc=%0d STALE-READ: grp=%0d src=%0d preg=%0d read=%0h shadow=%0h (last writer tag=%0d)",
                         cyc, g, s, p, rd_data_i[g][s], sh_int[p], sh_int_tag[p]);
              end
            end
          end
        end

        // ---- ② fp 读侧检查 ----------------------------------------------
        for (int r = 0; r < PRF_FP_RD_PORTS; r++) begin
          if (fp_rd_en_i[r]) begin
            automatic logic [FP_PREG_W-1:0] p = fp_rd_addr_i[r];
            // fp 读口 0 ↔ fw0（同一 uop，FPU 结果自反旁路合法）
            if (r != 0) begin
              for (int w = 0; w < PRF_FP_WR_PORTS; w++) begin
                if (fp_wr_en_i[w] && (fp_wr_addr_i[w] == p))
                  $error("[shadow_prf] cyc=%0d STALE-READ(fp): rd=%0d fp_preg=%0d read while fw%0d (tag=%0d) writes it",
                         cyc, r, p, w, fp_wr_tag_i[w]);
              end
            end
            if (sh_fp_vld[p] && (fp_rd_data_i[r] != sh_fp[p]))
              $error("[shadow_prf] cyc=%0d STALE-READ(fp): rd=%0d fp_preg=%0d read=%0h shadow=%0h (last writer tag=%0d)",
                     cyc, r, p, fp_rd_data_i[r], sh_fp[p], sh_fp_tag[p]);
          end
        end
      end

      // ---- ③ 影子更新：与阵列同序（写口编号大者胜）---------------------
      for (int w = 0; w < PRF_INT_WR_PORTS; w++) begin
        if (int_wr_en_i[w] && (int_wr_addr_i[w] != '0)) begin
          sh_int[int_wr_addr_i[w]]     <= int_wr_data_i[w];
          sh_int_vld[int_wr_addr_i[w]] <= 1'b1;
          sh_int_tag[int_wr_addr_i[w]] <= int_wr_tag_i[w];
        end
      end
      for (int w = 0; w < PRF_FP_WR_PORTS; w++) begin
        if (fp_wr_en_i[w]) begin
          sh_fp[fp_wr_addr_i[w]]     <= fp_wr_data_i[w];
          sh_fp_vld[fp_wr_addr_i[w]] <= 1'b1;
          sh_fp_tag[fp_wr_addr_i[w]] <= fp_wr_tag_i[w];
        end
      end
    end
  end

endmodule
