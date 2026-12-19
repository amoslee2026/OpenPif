---
title: "L1I 8-way 并行 tag 字微架构契约（候选 B）"
type: composite
purpose: spec
status: implemented
version: "0.1.0"
created: "2026-11-19"
audience: both
direction: output
tags: [frontend, l1i, icache, sram, timing, area, candidate-b, model]
related_docs:
  - frontend.md
  - ../architecture.md
  - ../timing_budget.json
  - ../area_power.md
  - ../../ip/sram_list.md
section_meta: []
---

# L1I 8-way 并行 tag 字微架构契约（候选 B）

> **状态：契约，未实现。** 本文件是 RTL 施工的前置门：用户决策 2-03 选择候选 B
> （8-way 单拍并行 tag 字 + loop buffer 默认开 + MDP，保留 way-pred 作可选加速），
> 但在模型保真度（predictor 训练/预热/元数据 + hold-out 验证）通过并经用户批准前，
> **`rtl/**` 不得按本文件施工**。本文件只固定接口、时序、面积与模型假设，供
> `wt/arch-perf` 之外的实施分支引用；所有数值均标注 ASSUMPTION / INFERRED / 待综合。
>
> 基线：`t/arch-perf @ d68251ea`（模型 v1 结构旋钮 + 严格 `fe_chk`），`main` 的
> `WAY_PRED_EN=0` / F3 默认开启树。分支工作树 `wt/arch-perf` **不含任何本契约的 RTL 改动**。

## 快速导航

| 我需要… | 章节 |
|---|---|
| 几何、tag 字位域 | §1 |
| SRAM 组织（1R1W / waySplit / 写掩码 / alias / fill） | §2 |
| F1–F4 流水与时序预算（目标 2.5 GHz；legacy 1.5 GHz 档估算见 §3.2） | §3 |
| 命中/way 选择、parity、错误上报 | §4 |
| 与 F3 改道/组序号、loop buffer、预取的交互 | §5–§7 |
| `rtl/mem` 清单行（可直接落 `sram_inventory.json`） | §8 |
| 面积/功耗/时序估计与预算登记 | §9 |
| 模型 vs RTL 时序假设 | §10 |
| 模型 v1/v2 与可复现命令（golden 9.9278 / candidate B） | §11 |
| 后续 RTL 的验收门与风险 | §12–§13 |

## 1 几何与 tag 字位域

参数唯一来源：`rtl/common/openpif_params_pkg.sv`（`L1I_KB=64`、`L1I_WAYS=8`、
`BLK_N=64`、`L1I_SETS=128`、`L1I_IDX_W=7`、`L1I_TAG_W=27`）。本契约**不新增架构参数**，
只改变 tag 的物理组织。

| 项 | 值 | 来源 |
|---|---|---|
| 容量 / 相联 / 行 | 64 KB / 8-way / 64 B | `L1I_KB`、`L1I_WAYS`、`BLK_N` |
| set 数 / 索引 | 128 / `VA[12:6]`（另用 `VA[12]` 处理 VIPT 别名） | `L1I_SETS`、`L1I_IDX_W`、`L1I_ALIAS_W=1` |
| 物理 tag | `PA[39:13]` 27 bit | `L1I_TAG_W` |
| 数据阵列 | 4 bank × 1024 × 128 bit（每 bank 1024 项 = 128 set × 8 way） | `frontend.md` §3，`L1I_DATA` 清单行 |
| tag 字（逻辑） | **128 set × 232 bit = 8 way × 29 bit** | 本契约 |
| tag 存储位 | 128 × (8×28 载荷 + 8×1 parity) = 29,696 bit | 同上（原稿 30,720 为笔误：128×232=29,696，与旧 1024×29 等位） |

tag 字位域（每个 set 一次读出整字，lane 顺序 = way 号）：

```text
bit 231                                  0
┌────────────┬────────────┬─────┬────────────┐
│ way7 lane  │ way6 lane  │ ... │ way0 lane  │
│ 29 bit     │ 29 bit     │     │ 29 bit     │
└────────────┴────────────┴─────┴────────────┘

每个 lane（29 bit）= { parity, valid, tag[26:0] }
  tag[26:0]  : PA[39:13]，比较对象是 ITLB 返回的物理地址高位
  valid      : 该行在该 way 有效；写无效 = 写 {tag, 1'b0}
  parity     : 对 {tag[26:0], valid} 28 bit 的偶校验（每 way 1 bit），
               等价于现有 1024×28+parity 阵列的 1 bit/项口径
```

物理实现把 parity 放在宏的校验列（`CHK_MODE=1`、`CHK_GRAN=28`、`CHK_UNITS=8`），
宏的载荷口宽 224 bit、校验口宽 8 bit；逻辑视图仍是 232 bit/字。这样
`frontend.md` §3 的「tag 每 28 bit 一个 parity」**逐位不变**。

## 2 SRAM 组织（1R1W）

### 2.1 推荐组织：waySplit=2 的两个宏

| 项 | 值 |
|---|---|
| 宏数 | 2（way0–3 / way4–7），同一个 set 地址、同拍读、输出拼接成 232 bit |
| 深度 | 128（= set 数） |
| 每宏载荷宽度 | 112 bit = 4 way × 28 bit（`{tag[26:0], valid}`） |
| 每宏校验位 | 4 bit（每 way 1 bit 偶校验） |
| 端口 | 1R1W（每宏 1 读 1 写；读口跨两个宏并联，等价于 1 个 set 读口） |
| RDLAT | 1（上升沿采样地址，下一拍 Q 有效） |
| 写掩码 | 28 bit/way（每宏 4 个 strobe，填一行只写命中的那一个 way lane） |
| 写旁路 | 0（同拍同址读返回旧值；fill 后由现有「任何 tag fill 都触发重扫」逻辑兜底） |
| 读口仲裁 | 单一 set 读口：F1/F2 共用；每拍最多 1 个 64 B 组的 tag 读。与模型 `FetchTagPortShared=true` 的一口一拍语义一致 |

选择 waySplit=2 的理由：232 bit 的字线/灵敏放大器列数对宏编译器偏宽，
拆成 2×112 bit 后与现有 `128×28` 的位线负载同量级，时序余量更稳；代价是
多一份宏外围（约 +3–5% 面积，INFERRED）。若宏编译器支持 232 bit 宽字
（需厂商 `MAX_WIDTH` 确认），单宏 128×(224+8) 是面积更小的等价解。

### 2.2 备选组织

| 方案 | 组织 | 面积 | 时序 | 结论 |
|---|---|---|---|---|
| A | 单宏 128×(224+8) | 最小（少一份外围） | 232 bit 宽字，宏宽上限/字线 RC 风险 | 仅当宏编译器允许 |
| **B** | **2× 128×(112+4)，同 set 地址** | **+3–5% 外围（INFERRED）** | **推荐** | **默认** |
| C | 8× 每 way 128×(28+1)（L1D_TAG 风格） | 8 份外围/时钟负载，泄漏最高 | 时序最好（最短位线） | 仅在 B 不收敛时降级；仍无顺序扫描 |

三种方案读出到比较的**逻辑行为完全相同**：一拍拿到 8 个 lane，无 `f2_way_q`
轮转、无 `f2_scan_cnt_q`。方案选择只影响宏数量/面积/功耗，不影响流水与模型口径。

### 2.3 alias / fill / 单副本

- 索引由 VA 生成、比较用 PA（`FE-I3` 不变）。别名位 `VA[12]^PA[12]=1` 时，
  本拍读的是 `VA[12:6]` 的 tag 字；不命中则下一拍重扫 `set^1`（现有语义）。
  并行 tag 不改变「1 拍别名重扫」的代价（模型不建模 alias）。
- 同一个物理行在 L1I 内最多 1 份（`frontend.md` §3）：fill 前由 core_top 的
  fill 段做同 PA 探测；tag 字的写口 1R1W，允许与 demand 读同拍写，但
  **不得依赖同拍写后读**（`WR_BYPASS=0`）。
- 填一行 = 用 4-bit（每宏）写 strobe 只覆盖目标 way lane；`valid` 是 lane
  内的 1 bit，写无效/写有效都走同一条写口。
- `way_pred` 仍是每 set 3+1 bit 的 flop 表（128×4 b），**不进 tag 字**、
  不改变 `rtl/mem/sram_inventory.json` 的 L1I_TAG 口径。

## 3 流水与时序预算（目标 2.5 GHz / 400 ps；legacy 1.5 GHz 档估算见 §3.2）

> 频率口径（2026-12-03 用户裁定）：目标 **2.5 GHz / 400 ps**（`required_D ≈ 328.5 ps`）。§3.2/§9 的数值是
> **legacy 1.5 GHz / 667 ps 档**（历史），2.5 GHz 下的 F2 单拍可行性**待重推**（`plan/ongoing/timing_2p5g.md`）。

### 3.1 流水阶段（与现有 F1–F4 相同，不新增级）

| 级 | 并行 tag 路径做什么 | 关键寄存器 |
|---|---|---|
| F1 | PC 选择、FTQ 分配、BPU 索引；产生 `{set=VA[12:6]}` 与 way-pred 提示（可选） | `pc_q`、`ftq_id_q`、tag 读地址寄存器 |
| **F2** | tag 字 Q 有效 → 8 lane 并行比较 → hit one-hot → way 编码 → **data 读地址**（`{way,set}` + 4 bank）在 F2 沿打入 | `f2_hit_q`、`f2_way_q`、data 读地址寄存器 |
| F3 | 4 bank × 128 bit 数据 Q（512 bit）→ 对齐/RVC/拼接、F3 精确预测决策、改道判定 | `f3_data_q`、`f3_dir_q` |
| F4 | 64 B 对齐、预译码、ibuf 写（≤12 条/拍；12+4 拆包） | F4 bundle、`stitch_q` |

**不新增流水级**：tag Q 在 F2 内完成比较/选择，data 读地址在 F2 沿寄存器化，
data Q 在 F3 使用。这是模型 `L1ITagParallel` 的「1 拍 tag 访问、0 拍扫描」口径，
也是候选 B 与 `openpif_real`（串行扫描，6.1 探针/组）的区别。

### 3.2 F2 组合路径预算（legacy 667 ps @1.5 GHz；历史档）

| 段 | 估计 | 依据 |
|---|---|---|
| tag 宏地址→Q（RDLAT=1） | 220 ps | 128 深 × 112 bit 宏，N6 HD 0.75 V；**ASSUMPTION**，待厂商 `.lib` |
| 27 bit tag XOR（1 级） | 50 ps | 每 way 一个 27 位 XOR |
| 27 bit OR 归约（3 级 OR4） | 150 ps | 8 way 并行 |
| valid & parity 合并进 match（parity 归约与 OR 归约并行） | 50 ps | parity = 28 bit 偶校验，XOR 树 3 级 < 比较 4 级，不延长关键路径 |
| hit one-hot → 3 bit way 编码（3 × OR4） | 60 ps | 单副本 ⇒ 至多一个 hit，无需优先级编码 |
| data 读地址 2:1（alias set）选择 + 地址 setup | 60 ps | 4 bank 共用 way 编码 |
| **小计（不含余量）** | **590 ps** | |
| 时钟偏斜/OCV/setup 余量 | 77 ps | 11.5% |

结论：**F2 单拍可在 legacy 1.5 GHz（667 ps）闭合（边缘，INFERRED）**；2.5 GHz 目标下本条 590 ps 估计已超 `required_D ≈ 328.5 ps`，F2 必须重做（拆级/waySplit 或改 tag 组织），计划见 `plan/ongoing/timing_2p5g.md`。若厂商宏 `TQ > 260 ps`
或不满足 setup：

1. 用 waySplit=2（已推荐）把字线/位线减半；
2. 比较按高 14 bit / 低 13 bit 两段并行再 AND（关键路径再降约 50 ps）；
3. **不允许**把 way 选择寄存到 F3（那会新增一级、破坏模型口径与 10 拍重填预算）；
4. 极端情况下降低 tag 宏电压/换库，或把 L1I 命中延迟写入 `timing_budget`
   并同步重跑模型校准（属于架构变更，需重新决策）。

### 3.3 F3/F4 时序

F3 的 data 读延迟、对齐 barrel shifter、拼接、F3 决策与 F4 写 ibuf 均**不变**；
tag 并行化只把 F2 的 6.1 拍平均扫描压成 1 拍，F3 的 512 bit 数据路径与 F4 的
12+4 拆包仍是原预算。

## 4 命中、way 选择与 parity

- **hit 判定**（每 lane 独立、同拍）：
  `match[w] = valid[w] & (tag[w] == PA[39:13]) & !parity_err[w]`；
  `hit = |match`；`hit_way` 由 one-hot 直接 OR 编码（3 bit）。
  由于 L1I 对同一 PA 只保留 1 份（§2.3），`match` 必须 one-hot；`!$onehot0(match)`
  作为 SIM 断言。出现多个 match 时按最低 way 取（防御性，不改变正常语义）。
- **parity**：每 lane 对 `{tag[26:0], valid}` 28 bit 偶校验，逐位沿用现有口径。
  错误 lane **不能产生 hit**；若该 lane 的 tag 本来匹配，则本次按 miss 处理
  （与现有 `f2_hit = ... && !tag_parity_err` 一致），并通过 `fe_cer_*`
  上报 `{type, way, index}`。非匹配 lane 的 parity 错误不改变本次命中结果；
  其上报顺序可能比串行扫描更早（一次读出 8 lane 的观测顺序差异），
  定向 TB 必须同时覆盖「匹配 lane 翻转」与「非匹配 lane 翻转」两种情形。
- **无顺序扫描**：并行路径中不存在 `f2_way_q` 轮转/`f2_scan_cnt_q` 饱和置
  miss 的状态机；未命中（`|match==0`）同拍进入 MSHR/miss 流程。
- **way-pred（可选）**：`WAY_PRED_EN` 与 128×{valid,way} 表保留，**默认 0**。
  并行 tag 下它只能用于「用预测 way 先读 data，比较后再校正」的功耗/延迟混合模式；
  预测错需要一次 data 重放（模型 `WayPredWrongPenalty=2`）。主路径不依赖它。

## 5 与 F3 改道 / 组序号的交互

并行 tag 把 F2 变成**每拍可换组**，因此 `fetch_pipe` 的「改道保留自己的组」
不变量必须由组身份而不是时序巧合来保证。RTL 必须满足（实现细节归
`fix/waypred-order` / F3 修复的 owner）：

| ID | 不变量 |
|---|---|
| `PT-I1` | 改道拍 F4 里**必须是改道自己的组**（用 4 bit 组序号核对），且正在写 ibuf；F3/F2/F1 里是更年轻的错误路径组，被丢弃 |
| `PT-I2` | 改道挂起期间**不得**让更年轻的组装进 F4（`f4_load_ok` 类准入闸门）；挂起组的最后一块必须先进入 F4，改道才可发 |
| `PT-I3` | 挂起项只能由**最早的**那一个 F3 决策建立；挂起期间更年轻组的 F3 决策不得重挂/覆盖（单 outstanding redirect） |
| `PT-I4` | flush 清除挂起；组序号 4 bit 回绕不得造成假匹配（挂起期间 F3 不换组，结构上排除；SIM 断言须检查 `pend` 的最长存活拍数） |
| `PT-I5` | F4 的组序号（`f4_seq_q`）必须与 F4 里实际写 ibuf 的组同源；F4 空闲/被 flush 时不得残留旧值 |
| `PT-I6` | 上述不变量在 `WAY_PRED_EN=0`（串行 tag 退化为 1 拍命中时也一样）与 `WAY_PRED_EN=1` 两种时序下都成立 |

`fe_stream_check` 的 `uop-stream` / `chunk-trunc` / `stitch-lost` / `f1-group`
四类检查**保持严格**（不因并行 tag 放宽白名单）。已知失败签名
`ibuf write 0x8000379a after F3 redirect to 0x800000f2 @cyc 60051` 是
`PT-I1/PT-I2` 的负例，必须作为定向回归保留。

## 6 与 loop buffer 的交互

- loop buffer 命中**完全旁路** L1I/ITLB/BPU：不占 tag 读口、不占 data 口。
  现有 `fetch_top` 的排序门（`arm → ibuf_empty && !pipe_inflight → loop_clean_q`）
  不变；并行 tag 不会让 F1–F4 的在飞组变多，因此门控条件不变。
- 候选 B 默认 `LoopBufEnabled=true`（RTL 侧是 `mhint.LPE` 默认上膛 + 现有严格填充
  规则），模型口径 `LoopBufCoveragePermille=1000`。若实测命中率 <2% 的
  CoreMark 段无法复现模型收益，回退开关必须仍是「默认开、可关」的单一参数，
  不得改填充规则来凑数。
- loop 命中期间 tag 宏可以 **clock-gate**（读使能 0），这是并行 tag 相对
  串行扫描额外拿到的功耗收益，写入功耗估算（§9.3）。

## 7 与预取 / MSHR 的交互

- 候选 B **默认关闭** next-line 预取（`L1IPrefetch=false`；CoreMark 中性）。
- 若后续开启：预取只分配 MSHR、经**写口**填 tag/data，**不读** demand tag 口；
  唯一可能的读口冲突是 fill 前的同 PA/别名探测。单读口方案下，探测必须
  时分复用（占一个 demand 读拍）或由 core_top 的 fill 段在 MSHR 侧解决；
  **不得**为预取增加第二个 tag 读口而不重算面积/时序预算。
- MSHR-I 仍为 8（候选 B 的 B++ 变体才是 16，需单独决策）。fill 的同拍读
  返回旧值（`WR_BYPASS=0`），由现有「任何 tag fill 触发重扫」兜底。

## 8 `rtl/mem` 清单行（可直接落 `sram_inventory.json`）

新增阵列（推荐 waySplit=2 时，两个宏由 wrapper 例化，清单行用 `sub_arrays` 描述）：

```json
{
  "id": "L1I_TAGW",
  "name": "L1I tag word (8-way parallel)",
  "rtl_module": "openpif_sram_l1i_tagw",
  "file": "rtl/mem/openpif_sram_l1i_tagw.sv",
  "block": "frontend/l1i",
  "banks": 2,
  "depth": 128,
  "depth_per_bank": 128,
  "width": 224,
  "ports": {"r": 1, "w": 1, "per_bank": false},
  "latency_cycles": 1,
  "rdlat": 1,
  "write_mask_granularity_bits": 28,
  "check": {"kind": "parity", "gran_bits": 28, "bits_per_word": 8, "correct": "detect-only"},
  "sub_arrays": [
    {"name": "ways0_3", "width": 112, "check_bits": 4},
    {"name": "ways4_7", "width": 112, "check_bits": 4}
  ],
  "size_bits": 29696,
  "payload_bits": 28672,
  "sram_list_ref": "SRAM-01",
  "notes": "128 set × 8 way × (tag27+valid+parity) = 232 bit/字；逻辑字按 way0..7 拼接，物理上 waySplit=2（2×128×116）。地址 = set[6:0]（7 bit），两个宏同址同拍读。写掩码 28 bit/way（每宏 4 个 strobe），fill 只覆盖一个 way lane。RDLAT=1；WR_BYPASS=0。替代现有 L1I_TAG（1024×28，way 展开）作为并行 tag 主路径；串行扫描回退配置保留旧 L1I_TAG 行。"
}
```

生成方式（与现有阵列一致）：

```bash
python3 utils/gen_sram.py           # 生成 sim/synth 双视图 + filelists
python3 utils/gen_sram.py --check   # CI 门：漂移/互斥/禁用 token
```

`rtl/mem/tmpl/wrap_l1i_tagw.sv.tpl` 需新增；`rtl/mem/openpif_sram_l1i_tagw.sv` 与
`_bb.sv` 由模板生成，**不得手改**。若选单宏方案，`sub_arrays` 删除、`width` 改 224、
`banks` 改 1；若选 8×per-way 方案，清单行改为 `instances=8` 的 128×29 单口宏
（与 `L1D_TAG` 同款写法）。三种方案的 `size_bits` 都是 29,696（28,672 载荷 + 1,024 校验）。

## 9 面积 / 功耗 / 时序估计（legacy 1.5 GHz 档；目标 2.5 GHz）

### 9.1 面积

| 项 | 位/门 | 面积 | 说明 |
|---|---|---|---|
| tag 存储（逻辑） | 29,696 bit | 29,696 × 0.030 mm²/Mb = **0.00089 mm²** | `area_power.md` §2 的 0.030 mm²/Mb SRAM 口径 |
| 相对现有 tag（1024×29=29,696 b） | +1,024 b | **+0.00003 mm²** | 位增量来自 8 个 parity lane 的重新组织，同位数几乎不变 |
| hit 比较/编码/地址 mux | ≈400 门（8×27 XOR + OR 归约 + 3×OR4 + mux） | ≈0.0002 mm² | 2.0 M gates/mm² 口径；替换原扫描 FSM/way 计数器（≈100 门），净 **+0.00015 mm²** |
| 宏外围（waySplit=2） | — | **+3–5% tag 宏面积**（INFERRED） | 两份外围/时钟；单宏方案为 0 |
| **预算影响** | — | **不改变 `area_power.md` 的 L1I 行**（0.017 SRAM / 0.060 logic / 0.077 total） | 现有行已按 `128×8×29` 计 tag；本契约净增 < 0.001 mm²，落在舍入内 |

面积结论：**候选 B 的 tag 改造对 3.55 mm² target 无可测影响**（<0.03%）。
真正的面积风险仍是 8-way 数据阵列与 loop buffer，不在 tag 组织。

### 9.2 时序

- 宏 `RDLAT=1`，F2 内完成「Q → 8 路比较 → way 编码 → data 地址」；
  §3.2 估计 590 ps（不含余量），legacy 667 ps 周期下余量 77 ps（历史档；2.5 GHz 目标下不成立）。**边缘/INFERRED**，
  必须用厂商 `.lib` + DC 复核（`utils/n6_timing.sh` 的宏路径扫描）。
- 时序不收敛时的降级顺序见 §3.2；**不允许**用新增流水级换频率而不重跑模型。
- F3/F4 路径不变；tag 并行化不会恶化 data 读或对齐路径。

### 9.3 功耗（一阶）

- 每次组取指读 232 bit（waySplit=2 时 2×116），现有串行方案平均 6.1 次 × 28 bit
  ≈ 172 bit-读/组。按「组/拍」速率比较，并行 tag 的 tag 读活动约 **8×**
  （组率提高 6.1× × 每次 1.35× 位宽）。
- 绝对量很小：232 bit/拍 × ~0.5–1 pJ/bit（N6 SRAM 读，ASSUMPTION）≈
  **0.17–0.35 mW @1.5 GHz（历史档）**，占 `area_power.md` 的
  Frontend+L1I+loop（109 mW）不到 0.4%。loop 命中/ibuf 反压期间读使能为 0，
  可再降。结论：**不需要改 5.00 W TDP 预算**，但 `area_power.md` 下次修订
  应在 L1I 行加一条注释说明 tag 读活动口径变化。

### 9.4 预算登记（timing budget 片段）

待 RTL 实施时把下列条目并入 `spec/design/timing_budget.d/frontend.json`
（由 integration owner 合并，本契约不直接改预算文件）：

```json
"openpif_sram_l1i_tagw": {
  "owner": "RtlFront",
  "parent": "openpif_mem",
  "pipeline_stage": "F2",
  "comb_budget_ps": 447,
  "input_arrival_ps": 0,
  "output_required_ps": 447,
  "cross_module_path": true,
  "cross_module_note": "tag SRAM Q (valid after ~220 ps into F2) -> 8-way compare -> way encode -> data SRAM read address setup before the F2->F3 edge; parity checked in parallel per lane, does not extend the compare path",
  "est_levels": 9,
  "est_area_um2": 1.1,
  "latch_intended": false,
  "sta_result": "logic-only: N6 has no SRAM compiler, dummy blackbox (see spec/design/synth_sram_dummy.md)",
  "closed": false
}
```

`comb_budget_ps=447` = 667 − 220（宏 Q 到达）——即 F2 内**比较/选择/地址**
可用时间，而不是整拍；宏本身的 220 ps 记在 SRAM 行的 `output_required_ps`。

**并入结果（I-60，2026-11-19）**：上面的片段按原样**没有**并入——`.d/` 分片目录未启用，
账本只有单文件 `spec/design/timing_budget.json`。`openpif_sram_l1i_tagw` / `_bb` 按
**SRAM wrapper 口径**登记为 100/80/260 ps、2 级（与另外 20 个 `sram_*` wrapper 一致）；
上面这 447 ps 是 F2 拍内比较/way 选择的预算，已包含在消费者 `openpif_fetch_pipe`
（F2，`comb_budget_ps=520`）中，不再重复记到宏 wrapper 上。

## 10 模型 vs RTL 时序假设

模型 v2 用结构参数表达同一组织；本表是三处口径的唯一对照。任何 RTL 改动
使下表的「RTL 目标」变化，都必须同步改模型预设并重新校准，不能只改一侧。

| 项 | 模型 v2 参数（candidate B） | RTL 目标 | 说明 |
|---|---|---|---|
| **L1I 命中总拍数** | **`L1IHitLatency=2`**（tag 读 1 拍 + data 读 1 拍；比较/way 选择与 tag 读同拍完成） | F2 发 tag 地址并读整字，同拍 8 路比较；F3 用 data | **硬性条件**：模型不得按 1 拍命中评分；v2 必须有显式 `L1IHitLatency` knob，并与本行一致，否则候选 B 分数虚高 |
| tag 访问 | `L1ITagParallel=true`，扫描代价 0 | 1 拍读出整字（RDLAT=1） | 模型 `l1iScanCost=0`；不再有 6.1 探针/组 |
| tag 读口 | `FetchTagPortShared=true`（一口，组率受 1 读/拍限制） | 单 set 读口，每拍 1 组 | 并行 tag 不等于多读口；不要为提速加第二口 |
| 相联度 | `L1IAssoc=0`→`L1Ways=8` | 8-way | 索引/set 数不变 |
| 在飞组 | `FetchInflightGroups=2`（F2+F3） | F2 一组 + F3 一组（F4 写 bundle 另计） | 并行 tag 后 F2 每拍可换组，F4 准入必须按 §5 门控 |
| F4 额外级 | `FetchExtraLat=1` | F4 = 对齐/预译码/ibuf 写 | 不新增级 |
| data 读 | 命中延迟含 1 拍 data 访问（L1I 内部） | F2 沿发 data 地址，F3 用数据 | 若 RTL 改成 F3 发地址，模型需 +1 拍并重跑 |
| 组内 took/截断 | 12 条/拍上限 + 12+4 拆包 | `FETCH_INST=12`，`grp_valid` 第二拍 | 模型 `IbufWriteInsts=12` |
| 重定向惩罚 | `MispredictPenalty=9`（流水涌现默认） | E1/F3 改道后 10 拍重填（`frontend.md` §9） | tag 并行化不改变该惩罚 |
| F3 改道 | 模型无「挂起/组序号」细节，只计 redirect 数 | §5 的 `PT-I1..I6` | 这是模型**不建模**的时序风险，必须由 RTL 不变量兜住 |
| loop buffer | `LoopBufEnabled=true`，覆盖 1000‰ | `mhint.LPE` 默认上膛 + 严格填充 | 命中旁路 tag/data 口 |
| MDP | `MDPEnabled=true`，`StoreOrderGate=false` | 投机 load + 地址冲突重放 | 独立于 tag 组织；Wave 3 施工 |
| 预取 | `L1IPrefetch=false` | next-line 预取关闭 | 预取与单读口冲突，默认关 |
| way-pred | `WayPredEnabled=false`；`WayPredWrongPenalty=2` | `WAY_PRED_EN=0`，代码保留 | 仅作可选加速 |
| 预测器保真 | v2 结构 TAGE（训练/预热/元数据），**不注入** 300‰ | RTL TAGE 训练保真 | 9.9 的前提；见 §11 的门 |

## 11 模型 v1/v2 与可复现命令

### 11.1 版本边界

| 版本 | 目录 / module path | 角色 | 规则 |
|---|---|---|---|
| **v1** | `models/model_v2/`（`module openpif/model`） | **冻结的 golden 模型** | 结构旋钮已在 v1 末尾加入，但 golden `openpif` 全部结构项保持惰性；**不得再改数值** |
| **v2** | `models/model_v2/`（`module openpif/model_v2`，由 `t/model-fidelity` 落地） | 真实结构微架构模型（预测器训练/预热/元数据、hold-out 校准） | 所有结构性/保真度工作只进 v2；候选评估以 v2 为准 |

`models/model_v2/` 的 README（由 `t/model-fidelity` 提供）定义预设与验证协议；
本契约只固定 **golden 不变** 与 **候选 B 的旋钮组合**。

### 11.2 预设

| 预设 | 语义 | 关键旋钮 |
|---|---|---|
| `openpif` | golden 参考（v1/v2 逐位一致） | `L1ITagParallel=true`、`WayScanSim=false`、`WayPredEnabled=false`、`FetchInflightGroups=0`、`FetchTagPortShared=false`、`LoopBufEnabled=true`、`MDPEnabled=false`、`StoreOrderGate=false`、`PredictorPenaltyPermille=0` |
| `openpif_real` | 出货 RTL 状态（校准 sanity，不用于调优） | `L1ITagParallel=false`、`WayScanSim=true`、`FetchInflightGroups=2`、`FetchTagPortShared=true`、`L1IFillRoundRobin=true`、`LoopBufEnabled=false`、`StoreOrderGate=true`、`PredictorPenaltyPermille=300` |
| `openpif_cand_b` | **候选 B** | `= real` 后覆盖：`L1ITagParallel=true`、`WayPredEnabled=false`、`LoopBufEnabled=true`、`LoopBufCoveragePermille=1000`、`MDPEnabled=true`、`StoreOrderGate=false`、`L1IPrefetch=false`、`PredictorPenaltyPermille=0` |

### 11.3 命令与期望值

模型 v1（当前 `wt/arch-perf`，已实测）：

```bash
cd models/model_v2
# golden：必须 1,007,276 拍 / 9.9278 / crc_ok=true
go run ./cmd/coremark --elf /tmp/newtest/coremark-hp10/coremark.elf --iters 10 --cfg openpif
# 候选 B：1,007,367 拍 / 9.9269 / crc_ok=true
go run ./cmd/coremark --elf /tmp/newtest/coremark-hp10/coremark.elf --iters 10 --cfg openpif_cand_b
# 出货 RTL sanity：5,064,932 拍 / 1.9744 / crc_ok=true
go run ./cmd/coremark --elf /tmp/newtest/coremark-hp10/coremark.elf --iters 10 --cfg openpif_real
# 固定 200k 窗口（与 RTL 方法论一致）
go run ./cmd/coremark --elf /tmp/newtest/coremark-hp10/coremark.elf --iters 10 \
  --cfg openpif_real --window-cycles 200000 --no-check
```

模型 v2（`t/model-fidelity` 落地后；目录/模块路径以 v2 README 为准）：

```bash
cd models/model_v2
# golden 必须与 v1 逐位一致：1,007,276 拍 / 9.9278 / crc_ok=true
go run ./cmd/coremark --elf /tmp/newtest/coremark-hp10/coremark.elf --iters 10 --cfg openpif
# 候选 B（真实结构预测器）：分数以 v2 hold-out 报告为准，达到 ≥9.0 才可作为目标
go run ./cmd/coremark --elf /tmp/newtest/coremark-hp10/coremark.elf --iters 10 --cfg openpif_cand_b
# ITERS=1（小 ELF，模型 133,020 拍 / 7.5177——与 RTL 483,414 拍不同口径，只作方向参考）
go run ./cmd/coremark --elf /tmp/newtest/coremark/coremark.elf --iters 1 --cfg openpif_cand_b
```

**9.9 的成立条件**：v1 的理想 TAGE 给出候选 B 1,007,367 拍（9.9269）；v2 的
结构预测器若把误预测率从 ~3.5% 拉到 5%，分数掉到 ~6.78、10% 掉到 ~5.65。
因此 **v2 的 hold-out 报告未通过前，本契约不构成「RTL 能达到 9.0」的结论**。

### 11.4 把模型预设带到 main

| 提交/文件 | 内容 | 顺序 |
|---|---|---|
| `t/arch-perf @ d68251ea`（模型部分） | `models/model_v2/cfg/cfg.go`（结构旋钮 + `openpif_real` / `openpif_cand_b` 预设）、`models/model_v2/core/{core,cache}.go`、`models/model_v2/cmd/coremark/main.go`、`models/model_v2/core/struct_test.go`、`reports/arch-perf-model-2026-11-19.md` | 1（先合并 v1 结构旋钮；golden 数值必须不变） |
| `t/model-fidelity` | `models/model_v2/`（复制 v1 树、module path `openpif/model_v2`、README、hold-out 报告） | 2（只新增 `models/model_v2/`，不动 `models/model_v2/`） |
| `t/arch-perf` 的本文件 | `spec/design/microarch/l1i_parallel_tag.md` | 3（可随任一合并进入） |

合并前/后的硬门：

```bash
# v1 未被改动：相对合并基的 models/model_v2/ 差异只能是 v1 结构旋钮提交本身
git diff <merge-base> -- models/model_v2/            # 人工核对，不允许出现 v2 试验代码
cd models/model_v2 && go run ./cmd/coremark --elf /tmp/newtest/coremark-hp10/coremark.elf --iters 10 --cfg openpif
#   ⇒ {"cycles":1007276,"cm_per_mhz":9.927765...,"crc_ok":true}
cd models/model_v2 && go run ./cmd/coremark --elf /tmp/newtest/coremark-hp10/coremark.elf --iters 10 --cfg openpif
#   ⇒ 必须与 v1 逐位一致；不一致 = v2 复制/改动出错
```

**绝不能变**：golden `openpif` 的所有结构旋钮默认值（上表）、`openpif` 的
1,007,276 拍 / 9.9278 / CRC ok、`openpif_real` 的 5,064,932 拍 / 1.9744（sanity
引用值）。v2 可以用环境变量/临时预设做消融，但不得写回 golden 预设。

## 12 后续 RTL 的验收门（本契约只定义，不执行）

并行 tag 真正施工时，每个 wave 必须同时满足：

| 门 | 判据 |
|---|---|
| 功能 | ITERS=1 PASS `tohost=2` / CRC `0xe714`（基线 483,414 拍）；hp10 PASS `tohost=11` / CRC `0xfcaf`（基线 5,129,615 拍） |
| 取指流 | `verification/tb/core/fe_stream_check.sv` 全严格检查 0 违规（含 §5 的 `PT-I1..I6` SIM 断言） |
| PRF/唤醒 | shadow-PRF、wake/write 断言 clean |
| 定向 TB | 8 个 way 各命中一次；no-hit/miss；同 set 不同 way 背靠背两请求；tag parity 翻转（匹配/非匹配 lane）；alias 重扫；12+4 拆包 |
| 单元 | `verification/tb/unit/frontend` 全套（`tb_f3_stitch` / `tb_f3_pred` / `tb_icache_miss` / `tb_fe_chk` …） |
| 固定窗口 | 200k × RUNS>=2 逐位一致；`way` 停拍应从 ~146k 降到接近 0 |
| Lint | 16-warning 基线不增 |
| 报告 | 每 wave 的 {change, expected metric, measured delta} 与模型对照；误预测率 >5% 时明确标记 9.0 不可达 |

## 13 风险与未决项

| ID | 风险 | 处置 |
|---|---|---|
| R-1 | F2 单拍闭合边缘（590 ps 估算 + 77 ps 余量） | 厂商宏 `.lib` + DC 复核；waySplit=2；比较分段；禁止加流水级除非重跑模型 |
| R-2 | 232 bit 宏宽超出编译器上限 | 默认 waySplit=2；单宏方案需厂商确认 `MAX_WIDTH` |
| R-3 | 8-way 并行 tag 让 F2 每拍换组，暴露 F3/F4 组归属缺陷 | §5 不变量 + 负例回归（0x8000379a / 0x800000f2）必须在 `WAY_PRED_EN=1` 与并行 tag 两种时序下都 clean |
| R-4 | 单读口下预取/fill 探测抢占 demand | 预取默认关；fill 只写不读；探测时分复用 |
| R-5 | 模型 v2 预测器保真度不达 5% 误预测 | 本契约不背书 9.0；等 v2 hold-out 报告与用户批准 |
| R-6 | 并行 tag 读功耗约 8×（组率 × 位宽） | 绝对量 0.17–0.35 mW，不改 TDP；loop/反压时 clock-gate；`area_power.md` 加注释 |
| R-7 | `WAY_PRED_EN` 在并行 tag 下的语义（数据读门控 + 重放）未实测 | 保持默认 0；作为可选加速单独 A/B，不阻塞主路径 |

## 14 实现记录（RTL 波次 1，`feat/v2b-tag`）

> 本节记录实际落地与契约正文的差异。契约正文的接口/不变量不变，差异只在
> 「data 读如何与 tag 比较同拍」和「fill 后旧 Q 的处理」两处。

### 14.1 文件

| 文件 | 变更 |
|---|---|
| `rtl/mem/tmpl/wrap_l1i_tagw.sv.tpl` | 新增模板；生成 `rtl/mem/openpif_sram_l1i_tagw.sv` / `_bb.sv` |
| `rtl/mem/sram_inventory.json` | 新增 `L1I_TAGW` 行（2 bank × 128 × 112 + 4 parity/宏）；`totals` 同步 |
| `rtl/mem/filelists/{sim,synth}.f`、`synth/openpif_core_top/filelist/*.f` | 由 `gen_sram.py` / 手工同步新增宏 |
| `rtl/frontend/openpif_fetch_pipe.sv` | 串行 way 扫描 → 单 set 并行 tag 字；删 `f2_way_q`/`f2_scan_cnt_q` |
| `verification/tb/unit/frontend/tb_l1i_tagw.sv` | 新增定向 TB（存储体 + 取指消费，26 项） |
| `verification/tb/unit/frontend/run.sh` | 各 TB 源列表换成 `openpif_sram_l1i_tagw.sv`；新增 `tb_l1i_tagw` |
| `verification/tb/unit/frontend/tb_fetch_top.sv` | T2 重定向快照点移到 flush 生效之后（flush 当拍仍可接收更老组） |

### 14.2 实现决定（与正文/风险的对应）

- **data 读仍在 F1 发**：`data_rd_addr = {f1_way_start, set}`（way 提示来自
  `WAY_PRED_EN` 表或端口）；F2 同拍做 8 路 tag 比较 + data 校验。命中 way 与
  在途 data way 不一致时，F2 补发一次 data 读、下一拍用新 Q —— 不新增流水级，
  hit latency 仍是 tag 1 拍 + data 1 拍。这是 R-7 描述的「预测 way 先读、比较后
  校正」混合模式的落地；`WAY_PRED_EN=0` 时退回端口提示，正确性不依赖预测。
- **删掉了扫描状态机**：`f2_way_q`/`f2_scan_cnt_q`/`f2_miss_q` 的「扫完 8 拍置
  miss」逻辑删除；无命中在整字比较当拍置 miss。`way_replay_o` 改报「data way
  重放」（PMU 口径变化，见 14.4）。
- **fill 后旧 Q**：宏 `WR_BYPASS=0`，fill 当拍与下一拍读出的 tag Q 都是 fill 前
  发出的旧值。RTL 用 `f2_fill_q`（任意 tag fill 都置 1，含组进入 F2 当拍的
  fill）抑制这两拍的 miss 判定；否则会把刚填好的行再判一次 miss、对同一 PA
  重复发请求（实测会造成同一 set 两份 tag，违反单副本）。复现/回归：SIM 断言
  `$onehot0(tag_raw_match)` 与 `tb_l1i_tagw` B3（fill 后不发第二次行请求）。
- **parity**：每 lane 偶校验由宏的 `CHK_MODE=1/CHK_GRAN=28` 生成，wrapper 输出
  `rd_par_err_o[7:0]`（逐 way）。匹配 lane 的错不产生命中（按 miss refill）；
  非匹配 lane 的错不影响命中，但照常经 `fe_cer_*` 上报（way = 最低错误 lane）。
- **别名**：一次 set 翻转重读整字，数据读同拍发 `{预测 way, 兄弟 set}`；不再有
  「从预测 way 起扫描」的语义。
- **写口**：保留 `{way[2:0], set[6:0]}` + `{tag,valid}` 的 fill 接口（core_top
  零改动）；wrapper 内按 way 选宏、按 4 个 28 bit strobe 只覆盖目标 lane。

### 14.3 定向 TB（`tb_l1i_tagw`，26 项全过）

| 组 | 检查 |
|---|---|
| A1/A2 | 8 way 填充后整字读回（lane = `{parity, valid, tag}`，校验 clean）；单 lane invalidate 只清目标 lane |
| A3 | 同 set 同拍读写（目标 way 在第 2 个宏）：读回旧值（WR_BYPASS=0），下一拍读回新值 |
| A4 | 相邻 set 的同一 way 互不影响 |
| A5 | `bit_flip` 注入匹配/非匹配 lane：只对应 lane 的 `rd_par_err_o` 置位，且不改阵列 |
| A6 | 背靠背换 set 读 |
| B1 | 8 set × 8 个不同 way 的组背靠背取指：128 条指令按序交付、无 refill、`WAY_PRED_EN=0` 下 7 次 data 重放 |
| B2 | 冷缺失只发 1 次 `l1i_req`、fill 前不交付、fill 后整行交付 |
| B3 | fill 后旧 Q 拍不重复发行请求、不卡 miss |

### 14.4 实测（波次 1，2026-11-19，`feat/v2b-tag`）

> 数据口径（provenance）：下表是**波次 1 树**的记录，绝对拍数已旧；当前 HEAD（`573566c3e`）
> hp10 为 `2,850,211 拍 / 3.5085`，见 `reports/experiment/openpif-perf-20261124.md`。
> 表中 `−0.70% / −0.56%` 的相对收益仍成立（同树 A/B）。

| 项 | 基线（main，way-pred ON + ROB_INFLIGHT_MAX=128） | 波次 1 | 结果 |
|---|---|---|---|
| i1 CoreMark | 342,819 拍 / CRC `0xe714` | **340,430 拍 / retired 359,298 / CRC `0xe714`** | PASS（-0.70% 拍） |
| hp10 CoreMark | 2,968,683 拍 / CRC `0xfcaf` | **2,952,035 拍 / retired 2,992,051 / CRC `0xfcaf`** | PASS（-0.56% 拍） |
| CoreMark 自测 ticks | — | i1 307,394 / hp10 2,919,965（IPC 1.055 / 1.014） | iterations×1e6/ticks：3.25 / 3.43 |
| `verification/tb/unit/frontend` | — | 14 个 TB 全过（含 `tb_l1i_tagw` 26、`tb_icache_miss` 34、`tb_f3_stitch` 35、`tb_redirect` 12、`tb_trap_split` 164） | ALL PASS |
| Lint | 16 warning | 16 warning、0 error（新增文件 0 warning） | 不增 |

- `WAY_PRED_EN` 默认值保持 1，但并行 tag 下它只影响 data 预读 way，不再影响
  正确性/命中延迟；`WAY_PRED_EN=0` 由 `tb_l1i_tagw` 的 B 组覆盖。
- PMU 口径变化：`way_replay_o` 从「串行扫描推进」改为「data way 重放」，历史
  计数不可直接对比；`stall_code=ST_WAY_REPLAY` 仍表示 F2 未解析且 ITLB 已响应。
- 未做：`spec/design/timing_budget.json` / `rtl_hierarchy.json` 的重生成归
  integration owner；200k 固定窗口的 `way` 停拍计数未单独统计（本波次以 CoreMark
  与单元/定向 TB 为门）。
