// openpif_f1_pred_sel.sv — F1 预测仲裁：把 BPU 的四块输出折成本拍唯一一次改道
//
// 职责
//   `openpif_bpu_top` 的 F1 输出是**四块并行**的（A..D，每块 16 B）：每块给出
//   「本块内第一条 taken 分支」的块内半字号 `o_f1_off`（pc[3:1]）与改道目标。
//   前端每拍只能改道一次，本模块完成三件事：
//     1) 由 64 B 行基址 + 16*块号 + 2*off 还原**分支 PC**（不是组基址）；
//     2) 丢掉分支 PC 落在当前取指 PC **之前**的块（陈旧项）：
//        重定向落在行中部时 uBTB 仍会命中行首块（表按 pc[11:6] 索引、按
//        pc[38:12] 打标签，一行内的块共享同一索引），直接用它的目标会把 PC
//        拉回到已经走过的地址，表现为"同一条指令 / 数拍"的幻影循环（I-17）；
//     3) 在合格块里取**编号最小**（地址最低）的一个作为本拍唯一预测。
//
// 端口契约
//   `f1_pc_i`   未对齐的取指 PC（重定向可落在 64 B 行中部），只读 pc[5:0] 与行号。
//   `off_i`     块内半字号（pc[3:1]），来自 uBTB / 快速跳转对的 `o_f1_off`。
//   `target_i`  块改道目标（bit0 恒 0，16 B 对齐以下取 2 B 粒度）。
//   `rvc_i`     该块命中项的分支指令是否 16 bit（uBTB 训练时记录）；随被采纳的
//               那一块一起送出（`pred_rvc_o`），供 pc_gen 判断行尾分支的可取性
//               （I-201：行尾偏移 61..63 的 2 B 分支能整条落在本行内）。
//
// 关键不变量
//   - 分支 PC = `{f1_pc[VA-1:6], 6'b0} + 16*blk + 2*off[blk]`；off 是半字号，
//     故 RVC（2 B 对齐）分支与 32 bit 分支用同一条算式，不需要额外区分。
//   - `pred_valid_o = f1_valid_i && ∃合格块`。uBTB 只登记 taken 分支，因此
//     `pred_taken_o == pred_valid_o`（本模块不产生 not-taken 预测）。
//   - 分支 PC 必然落在 `[f1_pc_i, 行基址+64)` 内（off ∈ 0..7 ⇒ 不越出本块），
//     下游 pc_gen / fetch_pipe 不需要再做区间裁剪。
//   - 只做组合：与 F1 的 I-cache 读、BPU 查表同拍成立（bpu_top I-1）。
//
// @spec-ref spec/design/microarch/bpu.md §4（F1 零气泡快预测）、§8（组内四块仲裁）
// @spec-ref spec/design/microarch/frontend.md §8（重定向时序）
// @spec-invariant `i_f1_pc` 送 BPU 时必须是 **64 B 组基址**（bpu_top 端口契约 5）：
//   用未对齐 PC 索引会让块号 ≠ pc[5:4]、块跨越行边界，uBTB 的 tag 只到
//   pc[38:12]，于是别处/行首的项被误命中。core_top 必须传对齐基址，本模块再
//   用未对齐 PC 做"是否已越过该分支"的判断。
// @agent-caution 不能把这个筛选简化成 `off[最低块]`：重定向落在行中部时最低块
//   往往是**已经走过**的块，必须按还原出的分支 PC 与 F1 PC 比较后再取。
module openpif_f1_pred_sel
  import openpif_params_pkg::*;
#(
    // 变异体钩子（**仅**供定向验证断言仍能抓真违例）：关闭"分支 PC 不得早于
    // F1 PC"的筛选。综合与正常仿真恒 0（常量折叠后无逻辑）。
    parameter bit MUTANT = 1'b0
)(
    // ---- 时钟（**只**用于 SIM 断言的时钟化采样；本模块数据通路仍是纯组合）--
    // 为什么需要：断言判据的两端（f1_pc_i 直连 vs uBTB 64:1 读 + 优先选择）
    // 在同一 delta 序列里不同时收敛，VCS 下 `always_comb` 逐 delta 判定会采到
    // 中间态（2026-12-01 实测 coremark 6 次误报）。采样点移到 posedge 后判据
    // 逐位不变，真违例（MUTANT=1 的定向用例）仍会触发。
    /* verilator lint_off UNUSEDSIGNAL */  // clk_i 只在 `ifdef SIM 的断言里使用
    input  logic                 clk_i,
    /* verilator lint_on UNUSEDSIGNAL */
    // ---- F1 取指组（未对齐 PC + 有效）-------------------------------------
    input  logic                 f1_valid_i,
    input  logic [VA_W-1:0]      f1_pc_i,

    // ---- BPU F1 四块输出（bpu_top 端口契约 1）-----------------------------
    input  logic [3:0]           taken_i,
    input  logic [3:0][2:0]      off_i,
    input  logic [3:0][VA_W-1:0] target_i,
    // I-201：该块命中项的分支指令是 16 bit（RVC）。随预测一起交给 pc_gen，
    // 由它判断分支能否整条落在本 64 B 行内（行尾 61..63 的 2 B 分支可以）。
    input  logic [3:0]           rvc_i,
    // BPU_V2_DELIVER_TAKEN2：每块第二条 taken 的侧带（uBTB 另一槽，o_f1_taken2/
    //   off2/target2）。取指侧只把它当**第二候选**：`f3_pick` 由此每组多看见一条
    //   F3 分支（E2 纠错），不再因块内第二条 taken 被折叠而吃掉一次 E1 mispredict。
    //   恒 0（BPU_V2_DELIVER_TAKEN2=0 或未接）时 pred2_* 全 0，行为逐位回退。
    input  logic [3:0]           taken2_i,
    input  logic [3:0][2:0]      off2_i,
    input  logic [3:0][VA_W-1:0] target2_i,

    // ---- 折成一次改道 ------------------------------------------------------
    output logic                 pred_valid_o,
    output logic                 pred_taken_o,
    output logic [VA_W-1:0]      pred_pc_o,
    output logic [VA_W-1:0]      pred_target_o,
    output logic [1:0]           pred_blk_o,
    output logic                 pred_rvc_o,
    // BPU_V2_DELIVER_TAKEN2：第二候选侧带。仅当本拍取了最低合格块、且其后还存在
    //   另一条合格 taken（下一块的最低块，或同块第二槽）时非 0。
    output logic                 pred2_valid_o,
    output logic [VA_W-1:0]      pred2_pc_o,
    output logic [VA_W-1:0]      pred2_target_o
);

  localparam int NB = 4;

  logic [VA_W-1:0]         line_pc;
  logic [NB-1:0]           cand;
  logic [NB-1:0][VA_W-1:0] br_pc;
  logic [VA_W-1:0]         sel_pc;
  logic [VA_W-1:0]         sel_target;
  logic [1:0]              sel_blk;
  logic                    sel_rvc;
  logic                    found;
  // BPU_V2_DELIVER_TAKEN2：第二候选侧带
  logic [VA_W-1:0]         sel2_pc;
  logic [VA_W-1:0]         sel2_target;
  logic                    found2;

  assign line_pc = {f1_pc_i[VA_W-1:6], 6'b0};

  always_comb begin
    br_pc      = '0;
    cand       = '0;
    sel_pc     = '0;
    sel_target = '0;
    sel_blk    = '0;
    sel_rvc    = 1'b0;
    found      = 1'b0;
    // BPU_V2_DELIVER_TAKEN2：第二候选侧带（见下）
    sel2_pc     = '0;
    sel2_target = '0;
    found2      = 1'b0;

    for (int b = 0; b < NB; b++) begin
      // 分支 PC：块基址 + 半字号*2（pc[3:1] 粒度，RVC 与 32 bit 通用）
      br_pc[b] = line_pc + (VA_W'(b) << 4) + (VA_W'(off_i[b]) << 1);
      // 只认「本组还没走过」的块：分支 PC >= 当前取指 PC
      cand[b]  = taken_i[b] && (MUTANT || (br_pc[b] >= f1_pc_i));
    end

    // 编号最小的合格块优先（块号升序 = 地址升序）
    for (int b = 0; b < NB; b++) begin
      if (cand[b] && !found) begin
        sel_pc     = br_pc[b];
        sel_target = target_i[b];
        sel_blk    = 2'(b);
        sel_rvc    = rvc_i[b];
        found      = 1'b1;
      end
    end

    // BPU_V2_DELIVER_TAKEN2：第二候选。取「最低合格块之后**地址最低**的另一条
    //   合格 taken」，两种来源合成一条按地址排序的序列：
    //     * 后续块（b > sel_blk）里地址最低的 taken（off_i 或 taken2 中较小者）；
    //     * 同块（sel_blk）的第二槽 taken2（若 off2 比已选的 off_i 大）。
    //   只在已取到第一候选（found）且本拍有 taken2 信息时给出；没有 = 无第二候选。
    if (found && (|taken2_i)) begin
      automatic logic [VA_W-1:0] br2;
      automatic logic            take2;
      for (int b = 0; b < NB; b++) begin
        br2   = line_pc + (VA_W'(b) << 4) + (VA_W'(off2_i[b]) << 1);
        take2 = taken2_i[b] && (MUTANT || (br2 >= f1_pc_i));
        // 同块第二槽 vs 下一块第一槽：取地址更低者
        if (!found2) begin
          if (take2 && ((2'(b) > sel_blk) || ((2'(b) == sel_blk) &&
              (off2_i[b] > off_i[2'(sel_blk)])))) begin
            sel2_pc     = br2;
            sel2_target = target2_i[b];
            found2      = 1'b1;
          end
        end
      end
    end
  end

  // uBTB 只登记 taken 分支：有预测 ⇒ taken；没有预测 ⇒ 顺序取指。
  assign pred_valid_o  = f1_valid_i & found;
  assign pred_taken_o  = pred_valid_o;
  assign pred_pc_o     = sel_pc;
  assign pred_target_o = sel_target;
  assign pred_blk_o    = sel_blk;
  // I-201：长度只对被采纳的那一块有意义（无预测时恒 0 = 保守 4 B）
  assign pred_rvc_o    = pred_valid_o & sel_rvc;
  // BPU_V2_DELIVER_TAKEN2：第二候选侧带（仅在已取第一候选且存在合格第二候选时非 0）
  assign pred2_valid_o  = pred_valid_o & found2;
  assign pred2_pc_o     = sel2_pc;
  assign pred2_target_o = sel2_target;

`ifdef SIM
  // 时钟化采样（见端口 clk_i 注释）：判据与旧 always_comb 版逐字相同。
  always_ff @(posedge clk_i) begin
    if (f1_valid_i && pred_valid_o) begin
      assert (pred_pc_o[0] == 1'b0)
        else $error("f1_pred_sel: branch PC must be 2-byte aligned");
      assert (pred_pc_o >= f1_pc_i)
        else $error("f1_pred_sel: branch PC behind the fetch PC escaped the filter");
      assert (pred_pc_o[VA_W-1:6] == f1_pc_i[VA_W-1:6])
        else $error("f1_pred_sel: branch PC is outside the fetch group's 64 B line");
    end
  end
`endif

endmodule
