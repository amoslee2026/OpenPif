---
title: "台账探针断言清单（I-99 / I-100 / I-101）"
type: composite
purpose: test-plan
audience: both
direction: output
status: draft
version: "1.0.0"
date: 2026-11-24
tags: [vendor_tb, probe, i99, i100, i101, assertion]
section_meta: []
---

# 台账探针断言清单（I-99 / I-100 / I-101）

对象：`verification/tb/vendor/cases/{i99_csr_ext,i100_unalign,i101_rev,i101_cmo}`。
判据统一为**两条同时成立**：

1. 报告文件（`+report=`，内容 `TEST PASS`）为 PASS ⇔ 程序走 `__exit`（magic `0x4_4433_3222`）；
2. TB `+print=` 落下的 `print.log` **逐字节等于**下表「期望流」。

两条不满足即 FAIL，且 `print.log` 的**内容本身**定位失败项（不需要人读 printf/反汇编）。
唯一例外：程序在打印任何字符前就 cause=2（CSR/指令译码缺失）时 `print.log` 为空，
此时用 TB 的 `TRAP ... fault_pc=0x...` 反查（见每张表的「trap 定位」列）。

运行（单条命令，~1 秒/例）：

```bash
bash utils/run_vendor_tb.sh --local --cases i99_csr_ext,i100_unalign,i101_rev,i101_cmo --max-cycles 50000
# 结果：logs/vendor_tb/probes/latest/summary.md
#       logs/vendor_tb/probes/<probe>.print.log         ← 判据文件
#       logs/vendor_tb/probes/<probe>.sim.log           ← TRAP 行（含 fault_pc/cause）
```

机器判绿的最小脚本（CI 用）：

```bash
for c in i99_csr_ext i101_rev i101_cmo i100_unalign; do
  exp=$(case $c in
        i99_csr_ext) echo ABCD;; i101_rev) echo VW;; i101_cmo) echo M;; i100_unalign) echo 111111;; esac)
  got=$(< "logs/vendor_tb/probes/$c.print.log")
  grep -q "^RESULT $c PASS" "logs/vendor_tb/probes/$c.sim.log" && [ "$got" = "$exp" ] \
    && echo "PASS $c" || echo "FAIL $c (got [$got] want [$exp])"
done
```

---

## 1 `i99_csr_ext` — I-99（缺 mhcr/mcor/mccr2/fxcr CSR）

| 项 | 要求 | 期望流 |
|---|---|---|
| 全部 | 4 个 CSR 可读可写、RW 位可写回 | **`print.log == "ABCD"`** 且 `RESULT ... PASS` |

| 标记 | 含义 | 失败时的表现 |
|---|---|---|
| `A` | 进入 mhcr(0x7C1) 块 | 流中缺 `A`（空流）⇒ `csrw mhcr` 处 trap，`fault_pc` 指向 `csrw 0x7c1` |
| `B` | 进入 mcor(0x7C2) 块 | 流为 `"A"` ⇒ `csrr/csrw mcor` trap |
| `C` | 进入 mccr2(0x7C3) 块 | 流为 `"AB"` ⇒ mccr2 trap |
| `D` | 进入 fxcr(0x800) 块 | 流为 `"ABC"` ⇒ fxcr trap |

值不匹配（CSR 存在但 RW 位不可写）：

| 流 | 含义 | 判据细节 |
|---|---|---|
| `"A1"` | `mhcr` bit1(DE) 写 1→读 0 或写 0→读 1 | 期望写 `0x3`→bit1=1、写 `0x1`→bit1=0 |
| `"ABC3"` | `mccr2` bit0(L2EN) 不跟随写入 | 期望 0→0、1→1（A-210 的 MCCR2_WMASK） |
| `"ABCD4"` | `fxcr` bit31(BP16) 不跟随写入 | 期望 1→1、0→0（A-145） |
| `"A2"` | `mcor` 读回异常（当前探针只做存在性，不产出该字符） | 保留 |

调整点：若实现采用更窄的 WARL 掩码，只改源文件头注释处的位选择（`mhcr` DE、
`mccr2` L2EN、`fxcr` BP16）。

**`mcor` 语义（as-built，2026-11-24 改）**：操作位**自清 + 单拍脉冲** `o_mcor_pulse[63:0]`
（写 1 后下一拍出脉冲、读回恒 0），不再是 W1S 粘滞。汇编层因此**只能验存在性与读回 0**，
无法通过寄存器读回观测"已触发"——脉冲消费方是 RTL 内部（cache 操作/失效），
不在本探针覆盖范围；断言流保持 `ABCD` 不变。

## 1.5 `i106_csr_dbg` — I-106（触发器组 + Cache 访问组 CSR）

| 项 | 要求 | 期望流 |
|---|---|---|
| 全部 | `tselect/tdata1-3/tcontrol`（0x7A0–0x7A3/0x7A5）与 `mcins/mcindex/mcdata0-1`（0x7D2–0x7D5）可访问、寄存器面与 as-built 一致 | **`print.log == "ABCDEFGH"`** 且 `RESULT ... PASS` |

| 标记 | 含义 | as-built 判据 |
|---|---|---|
| `A` | `tcontrol` 全宽回读 | 写 `0x8000_0B50` 读回同值（图 19.14 字段位号 OCR 不唯一 ⇒ 全宽存储） |
| `B` | `tselect.SELECT=[4:0]` | 写全 1 读 `0x1F`，高位读 0，写 0 读 0（图 19.9） |
| `C` | `tdata1` | 写 `0x2100_0000_0000_005C` 读回同值（图 19.10；无触发器引擎 ⇒ 全宽） |
| `D` | `tdata2` | 写 `0x8000_0B50` 读回同值（图 19.11） |
| `E` | `tdata3` | 写 `0x1234_5678_9ABC_DEF0` 读回同值（图 19.12） |
| `F` | `mcins.R=bit0` | 写 1 读 1（图 19.42） |
| `G` | `mcindex` RID/WAY/INDEX | 写 `0x3000_3FC0` 读回同值（图 19.43；厂商 `ct_idcache_oper.s` 同值） |
| `H` | `mcdata0/1` | 手册 M-RO ⇒ 读 0（图 19.44）；不做写测试（E1 只读拦截未覆盖 0x7D4/5） |

缺字符即该块 trap（空流 ⇒ `csrw tcontrol`）；小写字符 ⇒ 该块值不匹配。

## 2 `i101_rev` — I-101（XTheadBs `rev` / `revw`）

| 项 | 要求 | 期望流 |
|---|---|---|
| 全部 | `rev`/`revw` 译码正确、语义正确 | **`print.log == "VW"`** 且 PASS |

| 流 | 含义 |
|---|---|
| `""` | `rev` 前即失败（不会发生；`V` 在 `rev` 之前打印） |
| `"V"` | `rev` trap（未实现）⇒ `fault_pc` 指向 `rev` |
| `"VW"` | 两条都执行完（进入值比较）：随后若 PASS 即全对 |
| `"VR"` | `rev` 值错：期望 `rev(0x0123456789abcdef) == 0xefcdab8967452301` |
| `"VWr"` | `revw` 值错：期望 `revw(0x01234567)` 低 32 bit = `0x67452301`、高 32 bit = 0 |

## 3 `i101_cmo` — I-101（XTheadCmo）

| 项 | 要求 | 期望流 |
|---|---|---|
| 全部 | `dcache.call` / `dcache.ciall` / `icache.iall` 可译码、可退休，CMO 后数据仍正确 | **`print.log == "M"`** 且 PASS |

| 流 | 含义 |
|---|---|
| `"M"` + FAIL | 某条 CMO trap ⇒ `fault_pc` 指向该 CMO（第一条是 `dcache.call`） |
| `"MC"` | CMO 后 `lw` 读回非 0（CMO 误清了数据/写回失败） |

## 4 `i100_unalign` — I-100（非对齐访存 + mxstatus.MM）

期望流 **`print.log == "111111"`** 且 PASS。六位依次为：

| 位 | 要求 | 失败含义 |
|---|---|---|
| [0] | `mxstatus.MM`(bit15) 可写：`csrc` 后读回 0 | `0` = MM 位不可写/读回不为 0（探针无法区分阶段，其它位不可信） |
| [1] | **MM=0 时 `ld` 非对齐（sp+22）必须 trap，cause=4，mtval=该地址** | `0` = 未 trap 或 cause/mtval 不符（判定依据见下「`MM=0` 的判定依据」） |
| [2] | **MM=0 时 `sd` 非对齐必须 trap，cause=6，mtval=该地址** | 同上（cause=6，见「`MM=0` 的判定依据」） |
| [3] | MM=1 时 `ld(buf+4)` 跨 8B 边界拆分正确 | 值错：期望 `0xDDEE_FF00_1122_3344` |
| [4] | MM=1 时 `sd(buf+4)` 后对齐读回正确 | 值错：期望 `buf[0]=0x89AB_CDEF_5566_7788`、`buf[8]=0x99AA_BBCC_0123_4567` |
| [5] | **MM=1 时跨 4 KiB 页的非对齐 `sd`/`ld` 必须完成**（`p = pagebuf+0xFFE`） | `0` = cause=6；这正是厂商 `plic_int`/`sleep` handler（`sd gp,22(sp)`，sp=`__kernel_stack-24`）的直接替代判据 |

### `MM=0` 的判定依据（已定案，期望固定 `111111`）

`spec/ip/csr.md:157`：`mxstatus.MM` = **非对齐访问使能**，默认 1 —— 即 `MM=0` 时非对齐
`ld/sd` **必须** trap `cause 4`（load）/`6`（store）。`spec/design/microarch/memory.md` 里
"允许任意非对齐"的记录属本核 **as-built 偏离**，已改判为 RTL 要修（台账 `I-128`：
"LSU 必须按 `mm_i` 门 trap"），**不是**改判据。

因此：位[1]/[2] 保持要求为 `1`，`i100_unalign` 的期望流**固定为 `111111`**，不做放宽；
位[5]（`MM=1` 跨 4 KiB 页）在任何口径下都必须为 `1`。若实现日后真的改成宽松语义，
必须先改 spec 并新立台账，再同步本文件与 `utils/run_vendor_tb.sh` 的
`PROBE_EXPECT[i100_unalign]`——本轮不做该变更。

### 今日实测（树快照 2026-11-24 ~05:50，`logs/vendor_tb/probes/i100_unalign.print.log`）

```text
print.log = "100110"
```

| 位 | 实测 | 结论 |
|---|---|---|
| [0] | 1 | MM 位可写、可清零（已排除"MM 没清掉"） |
| [1] | 0 | **MM=0 的 `ld` 未 trap**：当前 RTL 无条件拆分非对齐访问，未按 MM 位判定（严格口径下是 I-100a；宽松口径下需显式记 as-built） |
| [2] | 0 | **MM=0 的 `sd` 未 trap**：同上 |
| [3] | 1 | MM=1 的跨 8B 拆分读值正确 |
| [4] | 1 | MM=1 的跨 8B 拆分写 + 对齐读回正确 |
| [5] | 0 | **MM=1 的跨 4 KiB 页访问 fault（cause=6）**，`fault_pc=0x80000808`（`sd`）/`0x8000080c`（`ld`）；这是 `plic_int`(cycle 643) 与 `sleep` 的直接阻塞点 |

即 I-100 拆两条：**I-100a** = 位[1]/[2]（MM=0 未 trap，严格/宽松口径见上）；
**I-100b** = 位[5]（MM=1 跨 4 KiB 页未拆分，确定 bug，卡 `plic_int`/`sleep`）。
