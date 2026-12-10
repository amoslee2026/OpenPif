// openpif_suq.sv — 16 项 program-order speculative update queue（BPU 训练队列）
//
// 职责
//   E1 解析出的分支（每拍 ≤2 条）携带程序序 `seq[3:0]` 与训练元数据入队；
//   下一个周期（E1+1）起每拍按**入队序**出队 1~2 项，交给 BPU 训练 FSM
//   （A/B bank 各一项，无读写口冲突）。重定向时按 `seq` 丢弃比解析点更年轻的
//   项（错误路径不训练），全 flush（trap/fence.i）清空全部项。
//
// 集成位置（M-07）
//   本模块是 BPU 训练路径上的排序/过滤级，由 `openpif_bpu_top` 直接实例化
//   （`u_suq`）：E1 解析样本入队，出队流是 BPU 四张表（uBTB/FTB/TAGE/ITTAGE）的
//   唯一写源，BPU 不再有"E1+1 直接盲训"的旁路。文件位置仍在 rtl/core（目录归并
//   留待集成波），逻辑上属 bpu.md §6 的 BPU 训练单元。
//
// 结构（2026-11-25 T-04/TS-10：指针制 FIFO + 尾部撤回）
//   旧实现按 `seq` 最小做两遍 16 项串行扫描取"最老两项"，并把结果当拍回灌同一
//   阵列的写地址（`ent_q[i].seq → 选择 → pop → 空槽 → 写地址`）：块级 DC 实测
//   251 级 / −2.81 ns，占 bpu TNS 89.8%（其中 232 级在 u_suq 内）。
//   本实现改为**入队序 = 程序序的环形 FIFO**：
//     - 写地址 = `head_q + live_prefix`（全是寄存器/短减法），读地址 = `head_q`
//       （寄存器）⇒ 阵列读不再
//       组合穿透到写地址，自环被结构消除；
//     - 出队只判 `head_q`/`head_q+1` 与占用计数，无 16 项扫描/选择树；
//     - 重定向作废的是「比解析点年轻的项」= **队尾连续段**（入队序即程序序），
//       于是"作废"= 把队尾（写基址）回撤到第一个被作废项（并清有效位），队内
//       始终无空洞 ⇒ head/写基址/占用数三者恒一致；
//     - 占用数用 up/down 计数器（入队 +0/+1/+2，出队/作废 −1/−2），16 位 popcount
//       只用于"还能训练几条"（训练抑制），不进阵列地址路径；
//     - **重定向作废判决打一拍**（TS-10 第二刀）：同拍只算 `kill_now`（16 个并行
//       4 bit 模差比较），寄存成 `kill_q`，**下一拍**才用它做存储维护（清位/计数/
//       写基址）。因此 `i_restore_seq` 只挂在两条 1 bit 通路上（同拍入队过滤、
//       本拍训练抑制），不再串到 `ent_q` 的写地址；代价是"作废生效"晚 1 拍
//       （训练顺序与内容不变：被判作废的项从来不会被训练）。
//   依据：`reports/experiment/timing-critical-paths-20261125.md` §3.3 档③（推荐 FIFO）。
//
// 载荷
//   每项除 bpu.md §6 的 {seq,br_id,pc,taken,target,btype} 外还带一份**不透明**
//   `PAYLOAD_W` 位训练元数据。bpu.md 的 94 b/项 只列了 provider/alt，但本实现的
//   TAGE/ITTAGE 阵列是 1R1W、预测期读口占满，只能盲写，因此训练需要
//   `bpu_meta_t` 的 fold[4×10]、prov/alt 计数器、alloc_tbl、itbl、btb_way 与
//   pred_target（同 openpif_bpu_top 端口说明里的"接口决策上报"）。`PAYLOAD_W`
//   由 BPU 用 `$bits(bpu_meta_t)` 覆盖（106），缺省值只为独立 TB 编译。
//
// 时钟 / 复位
//   单时钟 `clk_i`；`rst_n_i` 异步置位、同步释放。复位后空。
//
// 时序档（`OPENPIF_CFG_TIMING`，I-625）——**仿真/综合语义逐位不变，仅换算式**：
//   S-1 空队判据用已寄存的 `live_fast5`（`pref_cnt_q/trained_q/enq_cnt_q/drop_cnt`）
//       替代当拍的「旋转→前缀 AND→popcount」；SIM 断言 A7 在**每个非 flush 拍**
//       逐拍证明 `live_fast5 == live_prefix`。flush 拍 head 被强制 0，与判据无关。
//   S-2 `head_q+1/+2` 与 alive 锥并行预计算，D 端只用 `trained` 选 mux。
//   ⇒ `head_q` 自环去掉 [旋转/前缀/加法] 两段长链（块级 0.4 ns 档 0.34 → 目标 ≤0.33）。
//   性能档（未定义该宏）走原式，PERF 网表逐位不变。
//
// 关键不变量
//   I-1' 出队顺序 = **入队序**，而 E1 入队序 = 程序序（E1 按程序序收解析结果；
//       跨重定向的错误路径项由 I-3 丢弃，正确路径项在其后重新入队）⇒ 与旧实现
//       "取 seq 最小两项"在合法输入下等价。旧实现用选择器兜住"乱序到达"，本实现
//       把这条假设显式化为入队序不变量（时序上省掉两遍 16 项扫描）。同拍两条若
//       lane1 更老（乱序同拍），入队时交换槽位（`lane_swap`），保证程序序。
//       若未来 E1 变成跨拍乱序到达，必须改回选择器或扩宽 `seq`。
//   I-2 E1+1：入队在时钟沿写入 `valid_q`，训练选择只看寄存后的 `valid_q`/`cnt_q`，
//       因此同拍入队的项本拍不可见，最早在下一拍出队。
//   I-3 重定向丢弃规则（4 bit 回卷，窗口 ≤8，见 bpu.md §6）：`delta =
//       entry.seq - redir.seq`，`1 ≤ delta ≤ 7` 为更年轻；`delta == 0` 是重定向
//       分支自身（正确路径，保留训练），`8 ≤ delta ≤ 15` 为更老（保留）。
//   I-3' 由 I-1'（入队序 = 程序序）可推出：更年轻的项必是队尾连续段 ⇒ 作废等价于
//       写基址回撤 `kill_cnt` 个槽。若输入违反 I-1'（中间项被判年轻），本实现会把整个
//       尾部区间一起作废（比旧实现保守：多丢样本，不产生错误训练）。
//   I-4 重定向/flush 与入队同拍时，入队项同样按 I-3 过滤（`enq_drop` 仍是同拍
//       组合判决）；`flush_all` 当拍拒绝一切入队、当拍不训练、时钟沿清空，
//       避免错误路径项在 flush 脉冲后残留被训练。
//   I-4' 重定向的**存储维护**（清有效位/改计数/回撤写基址）在判决后一拍生效
//       （`kill_q`）；这一拍内被判作废的项仍在 `valid_q` 里，但被 I-5' 的训练
//       抑制挡住，也仍被 `drop` 计入"不可用槽"，所以不会漏训练、不会写坏阵列。
//   I-5 出队是 valid/ready 握手：`train_valid_o` 保持到 `train_ready_i`（选择是
//       组合的，反压期间状态不变 ⇒ 输出稳定，不丢项）。
//   I-5' 被判作废的项（本拍 `kill_now` 或上一拍 `kill_q`）本拍一律不训练
//       （`alive_a/alive_b` + `live_cnt`），因此"作废晚 1 拍生效"不影响训练集合。
//   I-5'' (I-205) 出队**载荷**由呈现寄存器 out0_q/out1_q 直驱（数据锥与 head_q/
//       阵列 16:1 读解耦，bpu 块时序刀）；有效性门控（train_v = alive + flush）
//       仍逐拍按基线计算，pop/consume/head/cnt 语义不变。A9 断言逐拍锁
//       「out_q 呈现 == 基线 ent_q[head] 组合呈现」。
//   I-6 同拍入队与出队可复用同一槽：可用槽数 = `16 - live_prefix + trained`
//       （`live_prefix` 已扣掉上一拍判决的作废项），满队列当拍训练腾出的槽可立即
//       入队（入队写在时钟沿覆盖出队清除）。
//
// @spec-ref spec/design/microarch/bpu.md §4（E1 解析 → E1+1 SUQ 出队训练 2 项）
// @spec-ref spec/design/microarch/bpu.md §6（SUQ 16 项、2 写 2 读、seq 程序序、
//   重定向 seq>S 作废、字段 94 b/项）
// @spec-ref plan/ongoing/phase3_rtl_plan.md §4.2（集成胶合波）
// @spec-invariant 每项字段 {seq, br_id, pc, taken, target, btype, payload[PAYLOAD_W]}
//   与训练 FSM 的写入端口一一对应；本模块不做表项写入，只做排序/过滤/握手。
// @agent-caution `seq` 只有 4 bit：重定向丢弃依赖「在飞分支程序的 seq 跨度 ≤ 8」
//   这一不变量（4 个 RAT checkpoint + 1~2 拍训练延迟保证）。若把 SUQ 加深超过
//   8 个分支的解析窗口，必须扩宽 `seq`，否则会误保留/误丢弃。
module openpif_suq
  import openpif_params_pkg::*;
#(
    // 训练元数据载荷宽度（不透明）：openpif_bpu_top 用 $bits(bpu_meta_t) 覆盖，
    // 独立 TB 用缺省值即可。SUQ 不解释载荷内容。
    parameter int PAYLOAD_W = 106
) (
    input  logic                    clk_i,
    input  logic                    rst_n_i,

    // ---- 入队（E1 解析，2 条/拍）-----------------------------------------
    input  logic [1:0]              enq_valid_i,
    input  logic [1:0][3:0]         enq_seq_i,       // 程序序（4 bit 回卷）
    input  logic [1:0][BR_ID_W-1:0] enq_br_id_i,     // checkpoint 标签
    input  logic [1:0][VA_W-1:0]    enq_pc_i,
    input  logic [1:0]              enq_taken_i,
    input  logic [1:0][VA_W-1:0]    enq_target_i,
    input  logic [1:0][2:0]         enq_btype_i,      // cond/jal/jalr/ret
    input  logic [1:0][PAYLOAD_W-1:0] enq_payload_i,  // 训练元数据（透传，SUQ 不解释）
    output logic [1:0]              enq_ready_o,      // [0]=≥1 空位，[1]=≥2 空位

    // ---- 出队训练（E1+1，2 条/拍；A 先于 B）------------------------------
    output logic [1:0]              train_valid_o,
    input  logic                    train_ready_i,
    output logic [1:0][3:0]         train_seq_o,
    output logic [1:0][BR_ID_W-1:0] train_br_id_o,
    output logic [1:0][VA_W-1:0]    train_pc_o,
    output logic [1:0]              train_taken_o,
    output logic [1:0][VA_W-1:0]    train_target_o,
    output logic [1:0][2:0]         train_btype_o,
    output logic [1:0][PAYLOAD_W-1:0] train_payload_o,

    // ---- 重定向 / 全清 ----------------------------------------------------
    input  logic                    redir_valid_i,
    input  logic [3:0]              redir_seq_i,      // 解析分支的程序序
    input  logic [BR_ID_W-1:0]      redir_br_id_i,    // 解析分支的 checkpoint 标签
    input  logic                    flush_all_i,      // trap / fence.i

    // ---- 状态 --------------------------------------------------------------
    output logic [4:0]              count_o,
    output logic                    empty_o,
    output logic                    full_o
);


  localparam int SUQ_ENTRIES = 16;
  localparam int SUQ_IDX_W   = 4;


  // 逻辑分段（纯结构切片；`include 原位展开，模块/端口/层次不变）。
  `include "rtl/core/openpif_suq_kill.svh"
  `include "rtl/core/openpif_suq_enq.svh"

endmodule
