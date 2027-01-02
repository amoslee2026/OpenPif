---
title: MXSTATUS 位图还原（图 19.28）
type: composite
purpose: spec
status: draft
version: 0.1.0
created: 2026-11-14
audience: both
direction: both
tags: [spec, mxstatus, csr, bitmap, r3s1]
related_docs:
  - csr.md
section_meta: []
---

# MXSTATUS (机器模式扩展状态寄存器) 位图还原

## 快速导航

| 我需要... | 章节 |
|---|---|
| 看整张 63..0 位框图与 reset 值 | [还原的位图](#还原的位图-630) |
| 查某字段的位号/reset/置信度 | [Tiling list](#tiling-list-name--msblsb) |
| 查 COPINSTEE 位与 reset 疑难点 | [Notes for RTL](#notes-for-rtl-a-31-unknown-closure) |
| 看 R2S1 第二张图的交叉验证与冲突报告 | [双图交叉验证](#双图交叉验证r2s1-图-1827) |

Source: `inputs_docs/user_manual_r3s1/images/厂商OpenPifR3S1用户手册.pdf-0393-03.png`
(图 19.28, page 394 / printed 367; raster 942x324).
Method: pixel-level analysis — full-width rules at y=24/48/72/119/143/258/281,
strict-black vertical separators in the field row (y119–143), per-glyph
connected-component extraction + RapidOCR on 8–12x upscaled crops, and
leader-line tracing for the five out-of-box annotations. The drawio OCR
overlay was NOT used for positions (scrambled).

## 还原的位图 (63..0)

```text
63                    32 31        25 24   23    22            20 19  18 17      16   15 14    13   12  11   10   9   8  7            0
+-----------------------+ +---------+ +--+---+---+ +------+ +--+--+ +---+--+----+----+---+----+---+--+----+----+---+---+--+-----------+
|       Reserved        | |  RES    | |CI| ZKTE| XUAE | | RES | |ID| 0|CLINTEE|UCME| MM|PMP4K|PMDM|RES|PMDS|PMDU|SPCE|OFINT| Reserved |
+-----------------------+ +---------+ +--+---+---+ +------+ +------+ +---+--+----+----+---+----+---+--+----+----+---+---+--+-----------+
   Reset: 0                  (glyph illegible)  1    1        0    ?   0   ?      1   1   0    0   0   0    0    0   0       0
```

## Tiling list (NAME = msb:lsb)

| Field | Bits | Reset | Confidence |
|---|---|---|---|
| Reserved | 63:32 | 0 | read directly ("Reserved" centered at x467 = exact middle of box x46..888; reset `0` below) |
| Reserved | 29:25 | UNKNOWN (reset glyph unreadable: 2-hole serif glyph, candidates 6/8/0 — never guessed) | inferred from neighbours: bit-index labels 29 (x~97) and 25 (x~195) both fall inside this box; labels 28:26 are absent from the figure, but cell pitch (~22.5 px/bit) and the separator at x204 landing between labels 25 and 24 fix the range |
| **COPINSTEE** | **24** | UNKNOWN (reset glyph present but illegible; candidates 5/6/8 — never guessed) | read directly: leader line at x215–216 rises from the "COPINSTEE*" annotation to the center of box x204–226; bit-index label 24 (x~217) sits inside the same box |
| ZKTE | 23 | 1 | read directly: leader line at x237 → box x226–249; index label 23 (x~239) inside; reset `1` matches prose "OpenPifV3 中固定为 1" |
| CUSTISAEE | 22 | 1 | read directly: leader line at x261 → box x249–271; index label 22 (x~261) inside |
| Reserved | 21:20 | 0 | read directly ("RES" at x284–312 in box x271–321; index labels 21 (x~280), 20 (x~313) inside) |
| INSDE | 19 | UNKNOWN (reset glyph present but illegible: candidates 8/0 — never guessed) | read directly: leader line at x331–332 → box x321–343; index label 19 (x~337) inside |
| 0 | 18 | 0 | read directly (box x343–366 contains literal field name `0`; index label 18 (x~360) inside; reset `0`) |
| CLINTEE | 17 | 0 (reset not printed; leader points here; small-font reset digits nearby are 0) | read directly: leader line at x377 → box x366–388; index label 17 (x~379) inside |
| UCME | 16 | 1 | read directly: name `UCME` in box x388–425 (OCR "JCMEH" fuzzy, ASCII-art confirms U-C-M-E); index label 16 (x~405) inside |
| MM | 15 | 1 | read directly: `MM` (two M glyphs, ASCII-art verified) in box x425–451; index label 15 (x~439) inside; reset `1` matches prose "OpenPifV3 默认值为 1"; **R2S1 图交叉验证一致**（见文末「双图交叉验证」） |
| PMP4K | 14 | 0 | read directly: `PMP4K` in box x451–494; index label 14 (x~473) inside |
| PMDM | 13 | 0 | read directly: `PMDM` in box x494–536 (double rule at x531/536 is one boundary); index label 13 (x~516) inside |
| Reserved | 12 | 0 | read directly: `RES` in box x536–561; index label 12 (x~549) inside |
| PMDS | 11 | 0 | read directly: `PMDS` in box x561–598; index label 11 (x~580) inside |
| PMDU | 10 | 0 | read directly: `PMDU` in box x598–635; index label 10 (x~618) inside |
| SPCE | 9 | 0 | read directly: `SPCE` (OCR 0.99) in box x635–671; index label 9 (x~660) inside |
| OFINT | 8 | 0 | read directly: `OFINT` in box x671–708; index label 8 (x~684) inside |
| Reserved | 7:0 | 0 | inferred from neighbours: box x708–888, boundary x708 falls between index labels 8 (x~684) and 7 (x~714); `Reserved` + reset `0` printed inside; label `0` at x884 = bit 0 |

## Tiling check

63:32 (32) + 29:25 (5) + 24 + 23 + 22 + 21:20 (2) + 19 + 18 + 17 + 16 + 15 + 14
+ 13 + 12 + 11 + 10 + 9 + 8 + 7:0 (8) = 64 bits, no overlap, no hole. ✓

## Notes for RTL (A-31 UNKNOWN closure)

- **COPINSTEE = mxstatus[24]** (bold per assignment).
- The figure's reset column for COPINSTEE (box x204–226, y258–280) contains a
  serif glyph that is degraded/ambiguous at native resolution (upscaled OCR and
  Liberation-Serif template matching disagree between 5/6/8/0). It is NOT
  recorded as a reset value. CUSTISAEE (bit 22) and ZKTE (bit 23) reset to 1;
  prose confirms ZKTE is fixed 1 and CUSTISAEE/COPINSTEE are mutually
  exclusive with hardware keeping the old value on a double-set attempt.
- Figure quirks (not errors in this map): bit-index labels for bits 28:26 and
  6:1 are omitted by the vendor drawing; field row cells are hand-drawn and not
  uniformly scaled (~22.5 px/bit left half, ~29 px/bit right half), so uniform
  26.3 px/bit interpolation is wrong in the middle — bit boundaries above were
  anchored to the per-cell index labels instead.

## 双图交叉验证（R2S1 图 18.27）

Second source: `inputs_docs/user_manual_r2s1/images/厂商OpenPifR2S1用户手册.pdf-0393-12.png`
(图 18.27, 976×379), same pixel-level method (row rules y32/65/98/162/195/343/376;
field row separators `[58,115,287,316,344,373,405,434,463,491,521,550,579,608,639,668,697,740,972]`;
per-glyph OCR of index labels; leader-line tracing).

### MM 判定：**bit 15，两图一致**

- R2S1 `MM` annotation (x522–552, y210) 连接线：竖线 x527（y196–222）→ 箱体
  x521–550；该箱体内位号标签 **15**（x528–542，中心 535）→ MM = bit 15。
- Reset 佐证：reset 行 x532–544 为 `1`，与散文「默认值为 1」一致。
- **RTL 原 `MXSTATUS_MM_BIT = 21`（openpif_core_defs_pkg.sv:245）与两图均矛盾：
  正确值为 15。**（R2S1 图中 bit 21 是一个无名箱体 x344–373，无引线、无名字、
  reset 为 0，不可能是 MM。）**2026-11-14 已按本结论改 RTL/ISS 为 bit 15**
  （复位值随之变为 `0x0000_8000`），bit21 不再建模。

### 其余字段

R2S1 与 R3S1 一致（逐项 leader/标签核对）：PM 31:30、ZKTE 23、CUSTISAEE 22、
INSDE 19、`0` 18、CLINTEE 17、UCME 16、PMP4K 14、PMDM 13、PMDS 11（R2S1 引线
x653→箱体 639–668，位号 11@653）、PMDU 10（引线 x682→箱体 668–697，位号 10@682）、
SPCE 9。

### 两图冲突区（不取舍，如实报告）

| bits | R3S1 图（本文正文采用） | R2S1 图 |
|---|---|---|
| 24 | COPINSTEE（引线 x215→箱体 204–226；位号 24@x217 在箱内；reset 字形无法辨认） | 并入 RES 箱体 x115–287（位号 24@x273 在箱内）；R2S1 图**没有 COPINSTEE 标注** |
| 21:20 | RES 一个箱体（x271–321，位号 21@280、20@313 均在箱内） | bit 21 = 无名箱体 x344–373（reset 0）；bit 20 = RES 箱体 x373–405（reset 0） |
| 8:0 | OFINT 8 + Reserved 7:0 两个箱体 | 单个箱体 x740–972，内仅印 `0`（位号 8@748、0@944 在箱内） |

结论：**MM = 15 为两图共同确证**；bit 24 与 21:20 的归属两图画法不同，
R3S1 图（本手册版本）为正文依据；COPINSTEE=24 仅 R3S1 图支持，R2S1 图
既未标注也未单列该位。
