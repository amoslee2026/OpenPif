// openpif_bpu_top.sv — BPU 顶层：F1 快预测 / F3 精预测 / E1+1 训练与恢复
//
// 职责
//   把 uBTB、快速跳转对、FTB/BTB、TAGE、ITTAGE、RAS、历史与训练通路连成一个
//   64 B/拍的预测单元：F1 出 uBTB 零气泡预测，F2 读表，F3 四块同拍定案方向/目标/
//   掩码，E1 收解析结果，训练经内部 SUQ（`u_suq`）按程序序出队后写四张表。
//
// 时钟 / 复位
//   单时钟 `clk_i`，异步置位 `rst_n`（同步释放）：有效位/流水寄存器复位，
//   表体由各自的 INV 脉冲清理。全局 flush 只来自 W1（trap）与 E1（mispredict）。
//
// 关键不变量
//   I-1 F1 改道只由 uBTB（优先）与快速跳转对给出；方向定案在 F3（bpu.md §4）。
//   I-2 `o_f3_dir` 在 `i_mhcr_bpe=0` 时恒 0；与 F1 不同时置 `o_f3_override`。
//   I-3 四块按 A→D 顺序参与组重定向：块内 taken 位在 `br_mask` 中单热标出。
//   I-4 训练统一在 E1+1 之后的 SUQ 出队流上进行（`u_suq` → 四张表的盲写），
//       不在 E1+1 直接训练 `upd_*` 样本，不争用 F2 的读口（M-07）。
//   I-5 satp 写清 uBTB/快速跳转对/ITTAGE/RAS/GHR；fence.i 只清 uBTB 与快速跳转对；
//       mcor.*_INV 清各自结构（bpu.md §10）。
//
// 端口说明（相对 bpu.md §3.1 的新增，作为接口决策上报）
//   `i_e1_meta[1:0]`：训练元数据（provider/alt/ctr/u/折叠历史/ITTAGE 表号/BTB 路）。
//     1R1W 阵列没有空闲读口做读改写，TAGE/ITTAGE 的训练必须靠这条盲写通道；
//     它与 bpu.md §2.3 的 SUQ 字段同源，后续可并入 `uop_t`（接口变更请求 4 的延伸）。
//     本模块把它原样放进 SUQ 项（`PAYLOAD_W = $bits(bpu_meta_t)`），出队时用于训练。
//   `i_e1_seq[1:0][3:0]`：分支程序序（4 位回卷，rename 分配）。SUQ 出队排序与
//     重定向作废判定（`seq > redir_seq`）的唯一依据。
//   `i_restore_seq[3:0]`：重定向分支的程序序，与 `i_restore_br_id` 同源。
//   `i_e1_rvc[1:0]`：该槽为 16 位指令（链接地址 pc+2，否则 pc+4）。
//   `i_chk_valid/i_chk_br_id`：D2 的 checkpoint 分配（rename 是 `br_id` 的唯一定义方）。
//   `o_dbg[127:0]`：观测打包，`o_dbg_*` 为 §11 的命中率计数器。
//
// ---- v2 candidate-B 保真度：需要的接口（属别的 owner，本文件只做声明）--------
//   IR-1（core_top，2 行）`bpu_e1_meta[0].btb_slot = ftq_e1_meta.blk[blk].btb_slot;`
//        否则 PredBtbTwoSlot 拿不到"另一个 FTB 槽"，训练退化为只写 slot0
//        （= 已交付行为，不会变差，只是拿不到收益）。
//   IR-2（rename，已有 WAIT）`i_chk_valid/i_chk_br_id` 必须由 rename 分配。
//        当前 core_top 把它们接 0：GHR/RAS 的快照恢复路径永远走"无快照"分支。
//        candidate B 的 PredGhrSpec/PredRasSpec 的精确修复依赖它。
//   IR-3（exec，已有 WAIT）`i_restore_seq` 必须与 `i_e1_seq` 同源（当前接 0），
//        否则恢复拍只能靠 `br_id` 判定重定向分支（本文件已做该兜底）。
//   IR-4（rtl/mem，面积/时序）PredTageFull 的"first-free-entry 分配"需要 tagged
//        阵列第二个读口；当前实现用"向 provider+1 表盲写分配"近似。
//   IR-5（core_top，可选）若要换成 decode 的精确 RVC 位，不影响本文件的字段口径
//        （`bpu_meta_t.rvc` 由 bpu_top 在 SUQ 入队时填）。
//
// ---------------------------------------------------------------------------
// core_top 接线契约（M-06 "BPU 孤岛"）
//   本模块的全部 F1/F3 输出必须被 frontend 消费；下表是唯一契约，信号名/位宽/
//   时序都按本文件端口。缺任何一条，BPU 的预测就无法影响取指（"孤岛"）。
//
//   1) F1 快预测（与 i_f1_pc 同拍，组合）→ pc_gen/F1 末改道 mux：
//        o_f1_taken[3:0]          每块 1 位：本块有 taken 分支（uBTB / 跳跃对）
//        o_f1_target[3:0][38:0]   该块改道目标（16 B 对齐以下 bit0=0）
//        o_f1_pred[3:0]           预测有效（当前与 o_f1_taken 同值）
//        o_f1_btype[3:0][1:0]     uBTB 2 位类型（0=cond 1=jal 2=jalr 3=ret）
//        o_f1_off[3:0][2:0]       块内半字号（pc[3:1]），决定取指终止点
//        o_f1_rvc[3:0]            该块命中项的分支指令是 16 bit（I-201）：pc_gen 用它
//                                 判断分支能否整条落在本 64 B 行内（行尾 61..63 的
//                                 2 B 分支可取到 ⇒ 允许 F1 改道；4 B 分支则不能）
//   2) F3 精预测 → F3 末改道 mux。成立周期 = i_f2_pc 的下一拍；本模块**没有**
//      `o_f3_valid`，core_top 必须用该周期的 F2 级有效（fetch_pipe 的 f2_valid）
//      限定 o_f3_* 的采信：
//      **I-F3R 时序档（`OPENPIF_CFG_TIMING`）**：`o_f3_{dir,target,br_mask,
//      br_slots,override}` 在块内多打一拍（openpif_bpu_top_f3 的出口寄存器，拆掉
//      `u_tage/tag_f3_q → … → o_f3_br_mask` 的 49 级块内锥与 `bpu_f3_br_mask_i →
//      b1_contig_st_reg` 的 55 级跨块锥），成立周期改为 i_f2_pc 的**下 2 拍**；
//      出口寄存值在拍 T 描述 `bpu_f1_line_pc[T-3]`（晚 3 拍的组），故 core_top 的
//      组基址影子须同拍（晚 3 拍 `bpu_f3_shadow3_pc_q`）才能与出口寄存值复核到同一
//      组——晚 2 拍的 `bpu_f3_shadow_pc_q` 会比到上一组，定案被错配到相邻组；
//      `bpu_f3_valid_i` 取与 `o_f3_dir` 同拍成立的 `bpu_f2_valid_q`（馈入流恒定
//      及切换拍均与晚 3 拍等价，见 openpif_core_top 的 I-F3R 声明/连线注释）。
//      `o_f3_way_pred`/`o_f3_ras_action` 不在两条锥上，保持组合（成立周期不变，
//      相位差 1 拍无害）。PERF 档不寄存（逐位不变），影子仍是晚 2 拍。
//        o_f3_dir[3:0]            TAGE/ITTAGE/FTB 定案方向
//        o_f3_target[3:0][38:0]   定案目标（仅 `o_f3_dir=1` 时有意义）
//        o_f3_override[3:0]       F3 与 F1 结论不同 → 作废 F1 改道
//        o_f3_br_mask[1:0][15:0]  两个 32 B 半区的半字 taken 掩码：
//                                 半区 0 = 块 A/B，半区 1 = 块 C/D；
//                                 位号 = (块号%2)*8 + off[2:0]
//        o_f3_br_slots[3:0][1:0]  该块 FTB 槽数（0/1/2，取指终止/作废粒度）
//        o_f3_way_pred[3:0][2:0]  I-cache 路预测（0..7）
//        o_f3_ras_action[3:0][1:0] {pop, push}：预测侧 call/ret 标注
//                                 （JAL→push、RET→pop；JALR 标记为 0，见下）
//   3) E1 解析（每条解析分支 1 拍）：
//        i_e1_br_valid/i_e1_br_id/i_e1_seq/i_e1_btype/i_e1_rvc/i_e1_call_ret
//        i_e1_pc/i_e1_taken/i_e1_target/i_e1_meta   —— 与分支单元同拍
//   4) 检查点 / 重定向：
//        i_chk_valid/i_chk_br_id（D2 分配，≤2/拍）
//        i_restore_valid/i_restore_br_id/i_restore_seq（E1 mispredict 或 W1 trap）
//        i_trap_flush（W1 trap 单拍脉冲）、i_fence_i、i_satp_wr
//   5) 地址格式：i_f1_pc / i_f2_pc 都是 **64 B 组基址**（低 6 位为 0），四块取其
//      +0/16/32/48。uBTB/FTB 的 bank = pc[5:4]，必须等于块号 0..3（该假设贯穿
//      `blk_idx/blk_tag` 与 FTB 写口的 bank 门控）；i_f2_pc 与 i_f1_pc 必须同组，
//      且比 i_f1_pc 晚 1 拍（F2 是 F1 的下一级）。
//   6) 训练闭环：E1 样本经内部 SUQ 排序/过滤后写四张表；core_top 不需要另接
//      训练通路，只需要保证 i_e1_seq 单调（程序序）与 i_restore_seq 同源。
//
// @spec-ref spec/design/microarch/bpu.md §3.1、§4、§5、§6、§8、§10、§11
// @spec-ref spec/design/microarch/interface.md §5（恢复顺序）、§6（分级预算）
// @spec-invariant RAS 由 E1+1 的实测 `i_e1_call_ret` 更新（保守、功能安全）：
//   同程序序下 ret 不会早于其 call 解析，F1 栈顶因此反映已解析状态。
// @spec-invariant BTB 训练按单槽（slot0）重组整项：读口被预测占用，无读改写通路；
//   同块第二条 taken 槽由模块能力支持，顶层在下一次训练中重建最先的一条。
// @agent-caution `i_e1_meta` 缺失时 tagged 表永远学不到东西；不得为了"简化端口"
//   删除它，改动前先改 spec/design/microarch/bpu.md §3.1 与本文件端口表。

module openpif_bpu_top
  import openpif_params_pkg::*;
  import openpif_bpu_pkg::*;
#(
    // PredBtbTwoSlot 是唯一依赖外部接线的开关（IR-1），因此单独提成参数：系统默认
    // 跟随 `BPU_V2_BTB_2SLOT`（0 = 未接线时保持已交付行为），单元 TB 用 1 验证特性。
    parameter bit BTB_2SLOT_EN = BPU_V2_BTB_2SLOT,
    // PredTagePC（I-69）：TAGE/T0 的索引与标签混入"预测时的块内半字号"。
    // 读写同源（uBTB 项 off → F3 快照 → meta.off → 训练写口），不再用实测 pc[3:1]。
    // 缺省跟随 `BPU_V2_TAGE_PC`（A/B 用参数覆盖，不必改包常量）。
    parameter bit TAGE_PC_EN = BPU_V2_TAGE_PC
) (

    input  logic                                    clk_i,
    input  logic                                    rst_n,

    // ---- F1（组地址 + I-cache 路预测）------------------------------------
    input  logic [VA_W-1:0]                         i_f1_pc,
    input  logic                                    i_f1_valid,
    input  logic [BPU_FETCH_BLOCKS-1:0][2:0]        i_f1_way_pred,
    output logic [BPU_FETCH_BLOCKS-1:0]             o_f1_taken,
    output logic [BPU_FETCH_BLOCKS-1:0][VA_W-1:0]   o_f1_target,
    output logic [BPU_FETCH_BLOCKS-1:0]             o_f1_pred,
    output logic [BPU_FETCH_BLOCKS-1:0][1:0]        o_f1_btype,
    output logic [BPU_FETCH_BLOCKS-1:0][2:0]        o_f1_off,
    // I-201：命中项的分支指令长度（1 = 16 bit RVC）。pc_gen 的"分支能否整条落在
    // 本 64 B 行内"判据由"一律按 4 B 保守"改为按此位精确判断：行尾偏移 61..63 的
    // 2 B 分支（如 .text 末尾的 `c.j .` 自环）也能被 F1 精确改道，不再依赖一次
    // E1 mispredict。来源 = uBTB 项的 ctr[0]（训练时由 `i_e1_rvc` 记录该分支自身
    // 长度）；快速跳转对（`fj_*`）没有长度信息 ⇒ 恒 0（保守按 4 B）。
    output logic [BPU_FETCH_BLOCKS-1:0]             o_f1_rvc,
    // BPU_V2_DELIVER_TAKEN2：每块**第二条**合格 taken（比本块第一条 off 更晚的
    //   第一条已登记 taken）。语义同 o_f1_taken/o_f1_off/o_f1_target，供
    //   `openpif_f1_pred_sel` 的侧带端口（pred2_*）消费；未接线或 taken2=0 时
    //   保持已交付行为。
    output logic [BPU_FETCH_BLOCKS-1:0]             o_f1_taken2,
    output logic [BPU_FETCH_BLOCKS-1:0][VA_W-1:0]   o_f1_target2,
    output logic [BPU_FETCH_BLOCKS-1:0][2:0]        o_f1_off2,

    // ---- F2（组地址；FTB/TAGE bank 读）-----------------------------------
    input  logic [VA_W-1:0]                         i_f2_pc,
    input  logic                                    i_f2_valid,

    // ---- F3（精预测定案）--------------------------------------------------
    output logic [BPU_FETCH_BLOCKS-1:0]             o_f3_dir,
    output logic [BPU_FETCH_BLOCKS-1:0][VA_W-1:0]   o_f3_target,
    output logic [BPU_FETCH_BLOCKS-1:0]             o_f3_override,
    output logic [1:0][BPU_MASK_W-1:0]              o_f3_br_mask,
    output logic [BPU_FETCH_BLOCKS-1:0][1:0]        o_f3_br_slots,
    output logic [BPU_FETCH_BLOCKS-1:0][2:0]        o_f3_way_pred,
    output logic [BPU_FETCH_BLOCKS-1:0][1:0]        o_f3_ras_action,
    // F3 预测快照（I-25）：与 o_f3_dir 同拍，携带"产生本次预测"的表状态。
    // core_top 按 ftq_id 存进 FTQ 的 meta 通道，E1 训练样本按 pc[5:4] 取块。
    output bpu_grp_meta_t                           o_f3_meta,

    // ---- E1（每拍最多 2 条解析）------------------------------------------
    input  logic [1:0]                              i_e1_br_valid,
    input  logic [1:0][BPU_BR_ID_W-1:0]             i_e1_br_id,
    // 分支程序序（4 位回卷，rename 分配）：SUQ 出队排序的唯一依据（M-07）
    input  logic [1:0][3:0]                         i_e1_seq,
    input  logic [1:0][2:0]                         i_e1_btype,
    input  logic [1:0][1:0]                         i_e1_call_ret,   // {is_ret, is_call}
    input  logic [1:0][VA_W-1:0]                    i_e1_pc,
    input  logic [1:0]                              i_e1_taken,
    input  logic [1:0][VA_W-1:0]                    i_e1_target,
    // 1 = 该槽是 16 位（RVC）指令：RAS 链接地址 = pc+2，否则 pc+4（M-05）
    input  logic [1:0]                              i_e1_rvc,
    input  bpu_meta_t [1:0]                         i_e1_meta,

    // ---- 检查点分配（D2）与重定向/清空（E1/W1）---------------------------
    input  logic [1:0]                              i_chk_valid,
    input  logic [1:0][BPU_BR_ID_W-1:0]             i_chk_br_id,
    input  logic                                    i_restore_valid,
    input  logic [BPU_BR_ID_W-1:0]                  i_restore_br_id,
    // 重定向分支的程序序：SUQ 据此作废 `seq > i_restore_seq` 的错误路径项（M-07）
    input  logic [3:0]                              i_restore_seq,
    input  logic                                    i_trap_flush,
    input  logic                                    i_fence_i,
    input  logic                                    i_satp_wr,

    // ---- mhcr 使能（电平）与 mcor 无效化（单拍脉冲）-----------------------
    input  logic                                    i_mhcr_bpe,
    input  logic                                    i_mhcr_btb,
    input  logic                                    i_mhcr_ibpe,
    input  logic                                    i_mhcr_rs,
    input  logic                                    i_mhcr_l0btb,
    input  logic                                    i_mcor_bht_inv,
    input  logic                                    i_mcor_btb_inv,
    input  logic                                    i_mcor_ibp_inv,
    input  logic                                    i_mcor_l0btb_inv,
    input  logic                                    i_mcor_ras_inv,

    // ---- PMU / 调试 -------------------------------------------------------
    output logic [63:0]                             o_pmu_evt,
    output logic [31:0]                             o_dbg_ubtb_hit,
    output logic [31:0]                             o_dbg_ftb_hit,
    output logic [31:0]                             o_dbg_tage_mispred,
    output logic [31:0]                             o_dbg_ittage_mispred,
    // 观测打包：[31:0] GHR 低 32 位 | [63:32] {provider,alt} | [95:64] conf/ctr
    //          | [127:96] ih/RAS/LRU/fj_pair/br_id
    output logic [127:0]                            o_dbg,
    output logic                                    o_busy
);


  // 逻辑分段（纯结构切片；`include 原位展开，模块/端口/层次不变）。
  `include "rtl/bpu/openpif_bpu_top_pred.svh"
  `include "rtl/bpu/openpif_bpu_top_train.svh"
  `include "rtl/bpu/openpif_bpu_top_f3.svh"
  `include "rtl/bpu/openpif_bpu_top_obs.svh"

endmodule
