---
title: 附录 C 寄存器位域图的 OCR 文本层抽取
type: list
purpose: checklist
status: draft
version: 0.1.0
created: 2026-11-12
audience: llm
direction: output
tags: [csr, bitfield, ocr]
related_docs:
  - ../spec/csr.md
  - assumptions.md
section_meta: []
---

# 附录 C 寄存器位域图的 OCR 文本层抽取

手册里 `图 19.x` 的寄存器位域图在 PDF 中是**位图**，文字只存在于转写的 OCR 文本层（R3S1 用户手册转写件的 drawio 图源，）。
本文件把每个位域图的文本单元按行聚类后原样列出，用于补齐 `spec/ip/csr.md` 里标 UNKNOWN 的位号。

> **使用约束**：OCR 会粘连/误识（如 `252423`、`PMDSPMDU`），**任何位号在写入 spec 或 RTL 前 MUST 对照原 PDF 图核对**（页码见各节标题后的括号）。

## 图 19.1

| 6362 | 3635 | 3433 | 32 |
| SD | 0 | SXL | UXL |
| Reset | 0 | 0 | 2 | 2 |
| 31 | 25242322212019181716 | 1514 | 1312 | 1110 | 9 | 8 | 1 | 6 | 5 | 4 | 3 | 2 | 1 | 0 |
| 0 | 0 | TSRTW | XS | FS | MPP | VS | SPP | 0 | 0 | MIE | 0 | SIE | 0 |
| TVM | SUM | MPIE | SPIE |
| MXR | MPRV |
| Reset | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 3 | 0 | 1 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

## 图 19.2

| 63 | 32 |
| 0 |
| Reset | 0 |
| 31 | 1716 | 15 | 141312 | 109 | 8 | 61 | 5 | 14 | 2 | 1 | 0 |
| 0 | 0 | 0 | 0 | 0 | 0 |
| MCIE DELEG | LCOFIE | SEIE DELEG | STIE DELEG | SSIE DELEG |
| Reset | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

## 图 19.3

| 63 | 32 |
| 0 |
| Reset | 0 |
| 31 | 171615 | 14 13  12 ↓ 11 10 | 6 | 8 | 7 | 6 | 5 | 4 | 3 | 2 | 1 | 0 |
| 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| MCIE | LCOFIE | MEIE | SEIE | MTIE | STIE | MSIE | SSIE |
| Reset | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

## 图 19.4

| 63 | 21 | 0 |
| Base |
| Mode |
| Reset | 0 | 0 |

## 图 19.6

| 63 | 32 |
| 0 |
| Reset | 0 |
| 31 | 17 | 16 | 15 | 1413 | 12 | 11 | 10 | 9 | 8 | 7 | 6 | S | 4 | 3 | 2 | 1 | 0 |
| 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| MCIP | LCOFIP | MEIP | SEIP | MTIP | STIP | MSIP | SSIP |
| Reset | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

## 图 19.7

| 63 | 62 | 61 | 8 | 7 | 6 | 5 | 43 | 1 | 0 |
| STCE | PBMTE | 0 | CBZE | CBCFE | CBIE | 0 | FIOM |
| Reset | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

## 图 19.8

| XLEN-1 | 3 | 2 | 1 | 0 |
| RLB | MML |
| XLEN-3 |
| MMWP |
| Reset | 0 | 1 | 0 | 0 |

## 图 19.9

| 63 | 4 | 3 | 0 |
| SELECT |
| Reset | 0 |

## 图 19.10

| 63 | 6059 | 58 | 0 |
| TYPE | DATA |
| DEMODE |
| Reset | 0x2/0x5 | 0 | 0 |

## 图 19.12

| 63 | 515049 | 3635 | 32 |
| MVALUE | 0 | SVALUE |
| MSELECT |
| Reset | 0 | 0 | 0 | 0 |
| 31 | 21 | 0 |
| SVALUE | SSELECT |
| Reset | 0 | 0 |

## 图 19.14

| 63 | 32 |
| 0 |
| Reset | 0 |
| 31 | 98 | 76 | 4 | 3 | 2 | 0 |
| MPTE | 0 | MTE | 0 |
| Reset | 0 | 0 | 0 | 0 | 0 |

## 图 19.16

| 31 | 28 | 27 | 16 15141312111098 | 6 | 5 | 4 | 3 | 2 | 1 | 0 |
| XDEBUGVER | 0 | 0 | CAUSE | 0 | PRV |
| EBREAKM | STOPTIME | STEP |
| EBREAKS | STOPCOUNT | NMIP |
| STEPIE | MPRVEN |
| EBREAKU |
| Reset | 0x4 | 0 |

## 图 19.17

| 63 | 62 | 36353433 | 32 |
| SD | 0 | 0 | UXL |
| Reset | 0 | 0 | 2 | 2 |
| 31 | 2322212019181716 | 1514 | 13:12 | 21110 | 9！ | 8 | 6 | 5 | 3 | 2 | 0 |
| 0 | 0 | 0 | 0 | 0 | XS | FS | 0 | VS | SPP | 0 | 0 | 0 | 0 | 0 | SIE | 0 |
| MXR | SUM | SPIE |
| Reset | 0 | Q | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 3 | 0 | 1 | 0 | 0 | 0 | 0 | Q | 0 | 0 | 0 |

## 图 19.18

| 63 | 32 |
| 0 |
| Reset | 0 |
| 31 | 1716 | 15141312 | 109 | 871615 | 4 | 3 | 2 | 1 | 0 |
| 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| SCIE | LCOFIE | SEIE | STIE | SSIE |
| Reset | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | Q |

## 图 19.21

| 63 | 32 |
| 0 |
| Reset | 0 |
| 31 | 1716 | 151413 | 12 | 109 | 8 | 7 | 6 | 5 | 4 | 3 | 2 | 1 | 0 |
| 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| MCIP | LCOFIP | SEIP | STIP | SSIP |
| Reset | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

## 图 19.23

| 63 | 0 |
| STIMECMP |
| Reset |

## 图 19.24

| 63 | 32 |
| Reset | 0 |
| 31 | 11:10 | 98 | 5 | 14 | 0 |
| Accrued |
| Rounding |
| Vxrm | Exceptions(fflags) |
| Mode(frm) |
| NV | DZ | OF | UF | NX |
| Vxsat |
| Reset | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

## 图 19.25

| 63 | 2 | 10 |
| Base | RM |
| Reset | 0 | 0 |

## 图 19.26

| 63 | 32 |
| Reserved |
| Reset | 0 |
| 31 | 32 | 10 |
| Reserved | VXRM |
| VXSAT |
| Reset | 0 | 0 | 0 |

## 图 19.28

| 63 | 32 |
| Reserved |
| Reset | 0 |
| 3130 | 29 | 252423 | 2221 | 2019 | 18 | 17 | 16 | 15 | 14 | 13 | 12 | 11 | 10 | 6 | 8 | 7 | 0 |
| PM | RES | RES | 0 | UCME\|MM | 1PMP4K | PMDM | RES | PMDSPMDU | SPCE | OFINT | Reserved |
| COPINSTEE |
| ZKTE |
| CUSTISAEE |
| INSDE |
| CLINTEE |
| Reset | 11 | 0 | 0 | 1 | 1 | 0 | 0 | 0 | 1 | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

## 图 19.29

| 63 | 32 |
| Reserved |
| Reset | 0 |
| 31 | 1918 | 1615 | 13 | 12 | 11 | 9 | 8 | 7 | 6 | 5 | 4 | 3 | 2 | 1 | 0 |
| Reserved | SCK | Reserved | Reserved | WBR | IBPE | BTB | BPE | RS | WB | WA | DE | IE |
| LOBTB |
| Reset | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 1 | 0 | 0 | 0 |

## 图 19.30

| 63 | 32 |
| Reserve |
| Reset | 0 |
| 31 | 2221201918171615 | 6 | 5 | 4 | 3 | 2 | 1 | 0 |
| Reserve | Reserve | Reserve |
| RAS INV |
| LOBTB_INV | BHT_INV |
| TLB_INV | BTB_INV | CLR | INV | CACHESEL |
| IBP_INV |
| Reset | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

## 图 19.31

| 63 | 33 | 32 |
| pae |
| Reset | 0 | 0 |
| 3130 | 2928 | 26 25 | 24 | 22212019 | 18 | 16 | 15 | 4 | 3 | 2 | 1 | 0 |
| IPRF | 0 | TLTNCY | 0 | DLTNCY | 0 |
| L2EN | RFE |
| TPRF | TSETUP | DSETUP | ECCEN |
| Reset | 0 | 0 | 0 | 0 | 0 | 0 | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 | 1 |

## 图 19.32

| 63 | 62 | 61 | 60 | 5655 | 53\|52 | 5150 | 32 |
| Res | FIX_CNT | RAMID | Res |
| ECC_FATAL |
| ERR_VLD |
| Reset | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| 31 | 2625 | 2120 | 0 |
| RES | ERR_WAY | ERR_INDEX |
| Reset | 0 | 0 | 0 |

## 图 19.33

| 63 |
| Reserve |
| Reset | 0 |
| 31 | 30 | 29 | 28 | 27 | 26 | 25 | 24 | 23 | 22 | 21 | 20 | 19 | 18 | 1716 | 15 | 14 | 13 | 12 | 11 | 10 | 9 | 8 | 6 | 5 | 4 | 3 | D |
| 0 | ECC | L2_DIS | D_DIS | 0 | SRE | IWPE | LPE | IPLD | 0 | AMR2 | 0 | AMR | DPLD | Reserved |
| CBCF |
| WRS_DIS | NO_SPEC | L2PLD |
| PCFIFO_FREEZE |
| TLBPLD |
| CORR_DIS |
| FENCEI_BROAD_DIS |
| TLB_BROAD_DIS |
| L2STPLD |
| Reset | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

## 图 19.34

| 63 | 32 |
| Reset | 0 |
| 31 | 43\|2\|1 | io |
| RRE3 |
| RRE2 |
| RRE1 | RREO |
| Reset | 0 | 0 | 0 | 0 | 1 |

## 图 19.36

| 63 | 6261 | 0 |
| BUS ERR |
| ECC_ERR |
| Reset |
| 31 | 3029 | 2423 | 21 | 20 | 1918 | 17 16 | 0 |
| FIX_CNT | RAMID | RES | ERR_WAY | ERR INDEX |
| ERR_FATAL |
| ERR_VLD |
| Reset | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

## 图 19.39

| 65 | 56 | 55 | 4847 | 4039 | 3231 | 24 | 23 | 16 | 15 | 87 | 0 |
| group7 | group6 | group5 | group4 | group3 | group2 | groupl | groupo |
| ff | ff | ff | ff | ff | ff | ff | ff |
| RW | RW | RW | RW | RW | RW | RW | RW |

## 图 19.41

| 63 | 4039 | 32 |
| Reserved | SBE_PA |
| Reset | 0 | 0 |
| 31 | 0 |
| SBE_PA |
| Reset | 0 |

## 图 19.44

| 63 | 0 |
| DATA |
| Reset | 0 |

## 图 19.45

| 63 | 32 |
| Reset | 0 |
| 31 | 29\|28 | 210 |
| RAMID |
| FATALINJ |
| INJ_EN |
| Reset | 0 | 0 | 0 | 0 |

## 图 19.46

| 63 | 32 |
| Reset | 0 |
| 31 | 30 | 29 | 28 | 2\|1 0 |
| L2 RAMID |
| FATAL_INJ |
| L2_INJ_EN |
| Reset | 0 | 0 | 0 | 0 | 0 |

## 图 19.48

| 31 | 1 | 0 |
| Reserved | sper |
| Reset | 0 | 0 |

## 图 19.49

| 63 | 43 | 0 |
| 0 | MHALTCAUSE |
| Reset | 0 | 0 |

## 图 19.50

| 63 | 32 |
| Reset | 0 |
| 3130 | 2726 | 2423 | 65 | 4 | 3 | 2 | 0 |
| RM | FE | NV | DZ | OF | UF | NX |
| BF16 |
| Reset | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

