---
title: "FTQ 组计数账本：去反射钳位（net-clamp）语义规格"
type: composite
purpose: spec
audience: both
direction: output
status: draft
version: "1.0.0"
created: "2026-12-02"
updated: "2026-12-02"
tags: [ftq, rename, ledger, semantics, spec, i-184]
section_meta:
  - {section: "0 范围", note: "FTQ 每组 uop 计数 cnt 的更新语义（rename_top 的 ftq_cnt_*）"}
  - {section: "1 旧语义", note: "6-lane 反射游走（walk）"}
  - {section: "2 新语义", note: "net-clamp：cnt' = clamp0(cnt + 派发 − 退休)"}
  - {section: "3 分歧态穷举", note: "1,578/262144 三元组；M<0 ∧ P6>M ∧ cnt<−M"}
  - {section: "4 正确性论证", note: "分歧态要求『退休 > 已记账在飞』；由不变量排除"}
  - {section: "5 对探针/门禁的影响", note: "[ftqchk] 逐字节退休；换 参考模型+不变量+core trace"}
  - {section: "6 验证计划", note: "组级参考模型接口 + 1M 拍 + 穷举"}
---

# FTQ 组计数账本：去反射钳位（net-clamp）语义规格

> **状态：已撤回（`D-FTQ-184-RB`）。** 本文 §2 的 net-clamp 语义在 i10 实测命中真实断言
> （cycle≈190,246，`FTQ ledger: zero-uop head group ... not released`）⇒ 分歧态**可达且影响
> 功能**，§4 的"可达态旧≡新"论证被实测推翻。RTL 已恢复 §1 的反射钳位游走；本文保留为
> 历史规格与证据链（分歧态穷举 1,578/262,144 仍然有效），重开条件见 `变更记录.md`。

## 0 范围

本文规定 FTQ 每组「已派发未退休 uop 数」`cnt[g]`（6 bit）的更新语义，以及由它派生的
`net_cnt`/`keep`/`keep_clr`/`ftq_ready` 读数。实现位于
`rtl/rename/openpif_rename_top.sv`（`ftq_cnt_q` / `ftq_cnt_eff` / `ftq_pmin_q` / `ftq_ptot_q`）。

## 1 旧语义（反射游走，walk）

记 6 条 lane（l=0..5）的派发/退休事件为 `d_l, r_l ∈ {0,1}`，前缀
`P_j = Σ_{l<j}(d_l − r_l)`（`P_0 = 0`，`P_6 = 总净量`），`M = min_{0≤j≤6} P_j`。
旧式（`wv` 加 +8 偏置）逐位等价于

```text
cnt' = ( cnt + M < 0 ) ? ( P_6 − M ) : ( cnt + P_6 )      // 再取 6 bit（模 64）
```

语义："逐 lane 反射"——某前缀上退休超过计数时，欠额被**钳到 0 并遗忘**，后续派发从 0
继续加。

## 2 新语义（net-clamp）

```text
net  = Σ_l d_l − Σ_l r_l                      （= P_6，与 lane 顺序无关）
cnt' = 6'( max(0, cnt + net) )
```

语义："按拍净增量"——同拍的派发与退休先相消，再对结果钳到 0；**不再**从逐 lane 前缀
反推。`keep`/`net_cnt` 的定义不变（`net_cnt = clamp(cnt + 本拍派发 − 本拍退休)`，
`keep_clr = min(keep, net_cnt)`），只是其中的 `cnt` 按本语义更新。

## 3 分歧态穷举

**精确刻画（穷举验证，0 反例）**：

```text
divergent  ⇔  M < 0   ∧   P_6 > M   ∧   cnt < −M
```

（`P_6 = M` 即"最小前缀落在第 6 拍"——全组同拍全退休一类——此时两式同为 0，不分歧；
`M = −6` 只可能是这类，故实际分歧 `M ∈ [−5,−1]`。）

穷举 `(cnt ∈ [0,63], d ∈ 2^6, r ∈ 2^6)` = 262,144：

| `M` | 事件模式数（`P_6 > M`） | 分歧 `cnt` 取值 | 分歧三元组数 |
|---|---|---|---|
| −1 | 715 | 0 | 715 |
| −2 | 286 | 0–1 | 572 |
| −3 | 78 | 0–2 | 234 |
| −4 | 13 | 0–3 | 52 |
| −5 | 1 | 0–4 | 5 |
| **合计** | **1,093** | | **1,578 / 262,144** |

- `M ≥ 0` 与 `P_6 = M` 的事件模式**无分歧**。
- `cnt=63` 边界**无分歧**：两者都对 `cnt+net` 取 6 bit 模 64（新式只在负侧钳 0）。
- 最小反例：`cnt=0, d=0b10, r=0b01`（lane0 退休、lane1 派发）⇒ 旧 **1**、新 **0**。

## 4 正确性论证（新语义为何在该态是正确的）

**命题**：分歧态要求"某前缀上的退休数 > 该前缀上已记账的在飞 uop 数（含同前缀派发）"，
即账本**已经**丢过一次派发（`retire > accounted`）。这类状态由账本不变量排除：

| 清账事件 | 之后是否可能还有该组退休 |
|---|---|
| `flush_full_fire`（整冲刷） | 否——ROB 同拍整清，被清组的 uop 全部作废 |
| `ftq_kill_mask_i` / mispredict 截断 | 否——被截断 uop 不退休；**若仍会退休即为 `miskill` 断言**（设计保证 0 次） |
| `ftq_rel_clr`（归还） | 否——归还前提是该组已空（`cnt_eff ≤ ret_cur+pend`） |
| `idle_clear`（ROB 空兜底） | 否——ROB 空 ⇒ 本拍无 `ret_valid`，且该组无在飞项 |
| 6-bit 回绕 | 否——组内 uop ≤32（64 B/2 B），`cnt+net ∈ [0,69]`，回绕态不可达 |

因此**在所有满足不变量的可达状态上，新旧语义逐位相同**；分歧只出现在"账本已经不一致"
的恢复态。在那个态里，新语义的定义是：**本拍净增量是唯一可辩护的增量**——退休的是账本
未记账的 uop（旧式凭空把同拍派发补成 1），新式不给这笔"凭空计数"，并把纠正交给
`sum(cnt)⇔ROB` 不变量与 `idle_clear`。这条规则也避免旧式在恢复态**虚增**计数、
进而延迟释放（死锁方向）的行为。

**契约（新语义下必须逐拍成立）**：
1. `sum(cnt) == ROB 在飞条数`（0 的充要，容差 8 拍沿用）；
2. **无泄漏**：每组恰清零一次（组离开窗口时 cnt=0）；
3. **无超退**：任意前缀退休数 ≤ 该前缀已派发数 + cnt；
4. `keep ⊆ in-flight`：`keep_clr ≤ net_cnt`，且截断不保留未派发 uop。

## 5 对探针/门禁的影响

- `[ftqchk]` 的 `miskill/leak/episode/episode_max/noid` 由 `cnt_eff`/`keep_after` 派生。
  在可达态两者相同 ⇒ 计数不变；在分歧态**允许不同**（旧判据失去意义）。
- **门禁替换（更强）**：
  - 组级参考模型对拍：**1M 拍 + 1,578 个分歧三元组穷举，0 mismatch**；
  - 四条不变量**逐拍**检查；
  - **core 级逐位**：i10 `cycles=1,591,936`、`crc=0xfcaf`、core trace 逐位；VCS 两档参考 TB 19 `19/0/0`；TIMING 97 例 95/2。
  - 任一条不成立 ⇒ 分歧态**真的可达且影响功能** ⇒ 退回旧语义（方案 1/3）。

## 6 组级参考模型接口

```python
# ftq_ledger_model.py（逐拍组级核对模型）
class FtqGroupModel:
    def __init__(self, cnt=0, tag_lo=None): ...
    def step(self, disp_mask: int, ret_mask: int,
             ret_cur_mask: int = 0) -> dict:
        """按新语义推进一拍。
        返回 {"cnt_next", "net", "net_cnt", "keep", "keep_clr", "ready"}
        - disp_mask/ret_mask: 6-lane 位图（本拍事件；ret_mask 为已记账的退休事件）
        - ret_cur_mask: 本拍正在退休（只影响 ready 节奏口）
        语义与 §2/§1 的 keep/net_cnt 定义逐位一致。"""

def exhaustive_divergence():
    """返回 1,578 个 (cnt,d,r) 分歧三元组，并断言 old!=new。"""
```

RTL 侧对拍点：`ftq_cnt_q/ftq_cnt_eff/ftq_net_cnt/ftq_keep_after/ftq_ready`（SIM 探针，
`ifndef SYNTHESIS`）；TB 每拍把模型输出与探针比较，mismatch 即 `$error` 并打印拍号/状态。
