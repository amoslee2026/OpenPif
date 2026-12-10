---
title: OpenPif（原 OPENPIF）ISS I0 指令矩阵
type: list
purpose: checklist
status: draft
version: "1.0.0"
created: 2026-11-12
audience: both
direction: output
tags: [iss, isa, matrix, openpif]
related_docs:
  - iss_contract.md
  - iss_matrix_csr.md
  - iss_matrix_mem.md
  - assumptions.md
section_meta: []
---

# 指令矩阵（ISS I0）
范围：RV64IMAFC + RVV 1.0-rc1-20210608 + 厂商扩展。**RV64D 自 2026-11-13 起由 `models/iss/internal/isa/tables_d.go` 手写合入**（A-17b），本矩阵（按 R3S1 取证）未逐行展开 D，D 条目以 riscv-opcodes 与 `exec_rv64d.go` 为准。逐行取证自 R3S1 用户手册，「表」列为第三章指令表，「PDF 页」为该表所在页，「术语页」为附录 A/B 中该指令的术语条目页。「PDF pNNN」均指 PDF 页序（1-based）。

状态定义：`READY` = 手册已给语义与编码，可直接进 `isa.Entries` 与执行器；`NEEDS_SPEC` = 在范围内但手册缺编码/缺细节，实现前须补证；`OUT_OF_SCOPE` = 不实现，理由见 §3。

## 0 快速导航
| 我需要... | 章节 |
|---|---|
| 按扩展查指令与页码 | §1、§2 |
| 看状态为 NEEDS_SPEC 的清单 | §3.1 |
| 看不实现的指令及理由 | §3.2 |
| 看手册自身笔误与命名差异 | §3.3 |

## 1 RV 基础指令（RV64I / M / A / F / C）
| 助记符 | 扩展 | 表 | PDF 页 | 术语页 | 状态 |
|---|---|---|---|---|---|
| `ADD` | RV64I | 表3.1 | 42 | 182 | READY |
| `ADDW` | RV64I | 表3.1 | 42 | 183 | READY |
| `ADDI` | RV64I | 表3.1 | 42 | 182 | READY |
| `ADDIW` | RV64I | 表3.1 | 42 | 183 | READY |
| `SUB` | RV64I | 表3.1 | 43 | 208 | READY |
| `SUBW` | RV64I | 表3.1 | 43 | 209 | READY |
| `AND` | RV64I | 表3.1 | 43 | 184 | READY |
| `ANDI` | RV64I | 表3.1 | 43 | 184 | READY |
| `OR` | RV64I | 表3.1 | 43 | 198 | READY |
| `ORI` | RV64I | 表3.1 | 43 | 199 | READY |
| `XOR` | RV64I | 表3.1 | 43 | 210 | READY |
| `XORI` | RV64I | 表3.1 | 43 | 210 | READY |
| `SLL` | RV64I | 表3.1 | 43 | 201 | READY |
| `SLLW` | RV64I | 表3.1 | 43 | 202 | READY |
| `SLLI` | RV64I | 表3.1 | 43 | 201 | READY |
| `SLLIW` | RV64I | 表3.1 | 43 | 202 | READY |
| `SRL` | RV64I | 表3.1 | 43 | 207 | READY |
| `SRLW` | RV64I | 表3.1 | 43 | 208 | READY |
| `SRLI` | RV64I | 表3.1 | 43 | 207 | READY |
| `SRLIW` | RV64I | 表3.1 | 43 | 208 | READY |
| `SRA` | RV64I | 表3.1 | 43 | 205 | READY |
| `SRAW` | RV64I | 表3.1 | 43 | 206 | READY |
| `SRAI` | RV64I | 表3.1 | 43 | 205 | READY |
| `SRAIW` | RV64I | 表3.1 | 43 | 205 | READY |
| `SLT` | RV64I | 表3.1 | 43 | 203 | READY |
| `SLTU` | RV64I | 表3.1 | 43 | 204 | READY |
| `SLTI` | RV64I | 表3.1 | 43 | 203 | READY |
| `SLTIU` | RV64I | 表3.1 | 43 | 204 | READY |
| `LUI` | RV64I | 表3.1 | 43 | 197 | READY |
| `AUIPC` | RV64I | 表3.1 | 43 | 184 | READY |
| `BEQ` | RV64I | 表3.1 | 43 | 185 | READY |
| `BNE` | RV64I | 表3.1 | 43 | 188 | READY |
| `BLT` | RV64I | 表3.1 | 44 | 187 | READY |
| `BGE` | RV64I | 表3.1 | 44 | 186 | READY |
| `BLTU` | RV64I | 表3.1 | 44 | 187 | READY |
| `BGEU` | RV64I | 表3.1 | 44 | 186 | READY |
| `JAL` | RV64I | 表3.1 | 44 | 193 | READY |
| `JALR` | RV64I | 表3.1 | 44 | 194 | READY |
| `LB` | RV64I | 表3.1 | 44 | 194 | READY |
| `LBU` | RV64I | 表3.1 | 44 | 195 | READY |
| `LH` | RV64I | 表3.1 | 44 | 196 | READY |
| `LHU` | RV64I | 表3.1 | 44 | 196 | READY |
| `LW` | RV64I | 表3.1 | 44 | 197 | READY |
| `LWU` | RV64I | 表3.1 | 44 | 197 | READY |
| `LD` | RV64I | 表3.1 | 44 | 195 | READY |
| `SB` | RV64I | 表3.1 | 44 | 199 | READY |
| `SH` | RV64I | 表3.1 | 44 | 200 | READY |
| `SW` | RV64I | 表3.1 | 44 | 209 | READY |
| `SD` | RV64I | 表3.1 | 44 | 199 | READY |
| `CSRRW` | RV64I | 表3.1 | 44 | 191 | READY |
| `CSRRS` | RV64I | 表3.1 | 44 | 190 | READY |
| `CSRRC` | RV64I | 表3.1 | 44 | 189 | READY |
| `CSRRWI` | RV64I | 表3.1 | 44 | 191 | READY |
| `CSRRSI` | RV64I | 表3.1 | 44 | 190 | READY |
| `CSRRCI` | RV64I | 表3.1 | 44 | 189 | READY |
| `WFI` | RV64I | 表3.1 | 44 | 210 | READY |
| `MRET` | RV64I | 表3.1 | 45 | 198 | READY |
| `SRET` | RV64I | 表3.1 | 45 | 206 | READY |
| `FENCE` | RV64I | 表3.1 | 45 | 193 | READY |
| `FENCE.I` | RV64I | 表3.1 | 45 | 193 | READY |
| `SFENCE.VMA` | RV64I | 表3.1 | 45 | 200 | READY |
| `ECALL` | RV64I | 表3.1 | 45 | 192 | READY |
| `EBREAK` | RV64I | 表3.1 | 45 | 192 | READY |
| `MUL` | RV64M | 表3.2 | 45 | 213 | READY |
| `MULW` | RV64M | 表3.2 | 45 | 215 | READY |
| `MULH` | RV64M | 表3.2 | 45 | 213 | READY |
| `MULHS` | RV64M | 表3.2 | 45 | A-2 p214 | READY |
| `MULHU` | RV64M | 表3.2 | 45 | 214 | READY |
| `DIV` | RV64M | 表3.2 | 45 | 211 | READY |
| `DIVW` | RV64M | 表3.2 | 45 | 212 | READY |
| `DIVU` | RV64M | 表3.2 | 45 | 211 | READY |
| `DIVUW` | RV64M | 表3.2 | 45 | 212 | READY |
| `REM` | RV64M | 表3.2 | 45 | 215 | READY |
| `REMW` | RV64M | 表3.2 | 45 | 216 | READY |
| `REMU` | RV64M | 表3.2 | 45 | 215 | READY |
| `REMUW` | RV64M | 表3.2 | 45 | 216 | READY |
| `LR.W` | RV64A | 表3.3 | 46 | 231 | READY |
| `LR.D` | RV64A | 表3.3 | 46 | 231 | READY |
| `SC.W` | RV64A | 表3.3 | 46 | 233 | READY |
| `SC.D` | RV64A | 表3.3 | 46 | 232 | READY |
| `AMOSWAP.W` | RV64A | 表3.3 | 46 | 228 | READY |
| `AMOSWAP.D` | RV64A | 表3.3 | 46 | 228 | READY |
| `AMOADD.W` | RV64A | 表3.3 | 46 | 218 | READY |
| `AMOADD.D` | RV64A | 表3.3 | 46 | 217 | READY |
| `AMOXOR.W` | RV64A | 表3.3 | 46 | 230 | READY |
| `AMOXOR.D` | RV64A | 表3.3 | 46 | 229 | READY |
| `AMOAND.W` | RV64A | 表3.3 | 46 | 219 | READY |
| `AMOAND.D` | RV64A | 表3.3 | 46 | 219 | READY |
| `AMOOR.W` | RV64A | 表3.3 | 46 | 227 | READY |
| `AMOOR.D` | RV64A | 表3.3 | 46 | 226 | READY |
| `AMOMIN.W` | RV64A | 表3.3 | 46 | 224 | READY |
| `AMOMIN.D` | RV64A | 表3.3 | 46 | 223 | READY |
| `AMOMAX.W` | RV64A | 表3.3 | 46 | 221 | READY |
| `AMOMAX.D` | RV64A | 表3.3 | 46 | 220 | READY |
| `AMOMINU.W` | RV64A | 表3.3 | 46 | 225 | READY |
| `AMOMINU.D` | RV64A | 表3.3 | 46 | 225 | READY |
| `AMOMAXU.W` | RV64A | 表3.3 | 46 | 222 | READY |
| `AMOMAXU.D` | RV64A | 表3.3 | 46 | 222 | READY |
| `FADD.S` | RV64F | 表3.4 | 47 | 234 | READY |
| `FSUB.S` | RV64F | 表3.4 | 47 | 254 | READY |
| `FMUL.S` | RV64F | 表3.4 | 47 | 248 | READY |
| `FMADD.S` | RV64F | 表3.4 | 47 | 245 | READY |
| `FMSUB.S` | RV64F | 表3.4 | 47 | 247 | READY |
| `FNMADD.S` | RV64F | 表3.4 | 47 | 250 | READY |
| `FNMSUB.S` | RV64F | 表3.4 | 47 | 250 | READY |
| `FDIV.S` | RV64F | 表3.4 | 47 | 242 | READY |
| `FSQRT.S` | RV64F | 表3.4 | 47 | 253 | READY |
| `FSGNJ.S` | RV64F | 表3.4 | 47 | 251 | READY |
| `FSGNJN.S` | RV64F | 表3.4 | 47 | 252 | READY |
| `FSGNJX.S` | RV64F | 表3.4 | 47 | 252 | READY |
| `FMV.X.W` | RV64F | 表3.4 | 47 | 249 | READY |
| `FMV.W.X` | RV64F | 表3.4 | 47 | 249 | READY |
| `FMIN.S` | RV64F | 表3.4 | 47 | 247 | READY |
| `FMAX.S` | RV64F | 表3.4 | 47 | 246 | READY |
| `FEQ.S` | RV64F | 表3.4 | 47 | 243 | READY |
| `FLT.S` | RV64F | 表3.4 | 47 | 244 | READY |
| `FLE.S` | RV64F | 表3.4 | 47 | 244 | READY |
| `FCVT.W.S` | RV64F | 表3.4 | 47 | 241 | READY |
| `FCVT.WU.S` | RV64F | 表3.4 | 47 | 241 | READY |
| `FCVT.S.W` | RV64F | 表3.4 | 47 | 239 | READY |
| `FCVT.S.WU` | RV64F | 表3.4 | 47 | 240 | READY |
| `FCVT.L.S` | RV64F | 表3.4 | 47 | 236 | READY |
| `FCVT.LU.S` | RV64F | 表3.4 | 48 | 237 | READY |
| `FCVT.S.L` | RV64F | 表3.4 | 48 | 237 | READY |
| `FCVT.S.LU` | RV64F | 表3.4 | 48 | 238 | READY |
| `FLW` | RV64F | 表3.4 | 48 | 245 | READY |
| `FSW` | RV64F | 表3.4 | 48 | 254 | READY |
| `FCLASS.S` | RV64F | 表3.4 | 48 | 235 | READY |
| `C.ADD` | RV64C | 表3.5 | 48 | 255 | READY |
| `C.ADDW` | RV64C | 表3.5 | 48 | 258 | READY |
| `C.ADDI` | RV64C | 表3.5 | 48 | 255 | READY |
| `C.ADDIW` | RV64C | 表3.5 | 48 | 256 | READY |
| `C.SUB` | RV64C | 表3.5 | 48 | 277 | READY |
| `C.SUBW` | RV64C | 表3.5 | 48 | 277 | READY |
| `C.ADDI16SP` | RV64C | 表3.5 | 49 | 257 | READY |
| `C.ADDI4SPN` | RV64C | 表3.5 | 49 | 256 | READY |
| `C.AND` | RV64C | 表3.5 | 49 | 258 | READY |
| `C.ANDI` | RV64C | 表3.5 | 49 | 259 | READY |
| `C.OR` | RV64C | 表3.5 | 49 | 271 | READY |
| `C.XOR` | RV64C | 表3.5 | 49 | 278 | READY |
| `C.SLLI` | RV64C | 表3.5 | 49 | 273 | READY |
| `C.SRLI` | RV64C | 表3.5 | 49 | 275 | READY |
| `C.SRAI` | RV64C | 表3.5 | 49 | 274 | READY |
| `C.MV` | RV64C | 表3.5 | 49 | 270 | READY |
| `C.LI` | RV64C | 表3.5 | 49 | 268 | READY |
| `C.LUI` | RV64C | 表3.5 | 49 | 269 | READY |
| `C.BEQZ` | RV64C | 表3.5 | 49 | 260 | READY |
| `C.BNEZ` | RV64C | 表3.5 | 49 | 261 | READY |
| `C.J` | RV64C | 表3.5 | 49 | 265 | READY |
| `C.JR` | RV64C | 表3.5 | 49 | 266 | READY |
| `C.JALR` | RV64C | 表3.5 | 49 | 266 | READY |
| `C.LW` | RV64C | 表3.5 | 49 | 269 | READY |
| `C.SW` | RV64C | 表3.5 | 49 | 275 | READY |
| `C.LWSP` | RV64C | 表3.5 | 49 | 270 | READY |
| `C.SWSP` | RV64C | 表3.5 | 49 | 276 | READY |
| `C.LD` | RV64C | 表3.5 | 49 | 267 | READY |
| `C.SD` | RV64C | 表3.5 | 49 | 272 | READY |
| `C.LDSP` | RV64C | 表3.5 | 49 | 268 | READY |
| `C.SDSP` | RV64C | 表3.5 | 50 | 273 | READY |
| `C.FLD` | RV64C | 表3.5 | 50 | 262 | OUT_OF_SCOPE |
| `C.FSD` | RV64C | 表3.5 | 50 | 264 | OUT_OF_SCOPE |
| `C.FLDSP` | RV64C | 表3.5 | 50 | 263 | OUT_OF_SCOPE |
| `C.FSDSP` | RV64C | 表3.5 | 50 | 265 | OUT_OF_SCOPE |
| `C.NOP` | RV64C | 表3.5 | 50 | 271 | READY |
| `C.EBREAK` | RV64C | 表3.5 | 50 | 262 | READY |

## 2 厂商扩展指令（含 RV64V 与协处理器预定义指令）
厂商扩展门控：算术/位操作/访存类需 `MXSTATUS.CUSTISAEE==1` 且 `COPINSTEE==0`；Cache 与多核同步类需上述二者之一为 1；协处理器指令需 `CUSTISAEE==0` 且 `COPINSTEE==1`，否则非法指令异常（PDF p50、p282）。半精度浮点不受门控（PDF p50）。

| 助记符 | 扩展 | 表 | PDF 页 | 术语页 | 状态 |
|---|---|---|---|---|---|
| `ADDSL` | XTheadArith | 表3.6 | 51 | 282 | READY |
| `MULA` | XTheadArith | 表3.6 | 51 | 283 | READY |
| `MULS` | XTheadArith | 表3.6 | 51 | 284 | READY |
| `MULAW` | XTheadArith | 表3.6 | 51 | 284 | READY |
| `MULSW` | XTheadArith | 表3.6 | 51 | 285 | READY |
| `MULAH` | XTheadArith | 表3.6 | 51 | 283 | READY |
| `MULSH` | XTheadArith | 表3.6 | 51 | 284 | READY |
| `SRRI` | XTheadArith | 表3.6 | 51 | 286 | NEEDS_SPEC |
| `SRRIW` | XTheadArith | 表3.6 | 51 | 287 | READY |
| `MVEQZ` | XTheadArith | 表3.6 | 51 | 285 | READY |
| `MVNEZ` | XTheadArith | 表3.6 | 51 | 286 | READY |
| `TST` | XTheadBit | 表3.7 | 51 | 290 | READY |
| `TSTNBZ` | XTheadBit | 表3.7 | 51 | 291 | NEEDS_SPEC |
| `REV` | XTheadBit | 表3.7 | 51 | 289 | READY |
| `REVW` | XTheadBit | 表3.7 | 51 | 290 | NEEDS_SPEC |
| `FF0` | XTheadBit | 表3.7 | 51 | 288 | READY |
| `FF1` | XTheadBit | 表3.7 | 51 | 289 | NEEDS_SPEC |
| `EXT` | XTheadBit | 表3.7 | 51 | 287 | READY |
| `EXTU` | XTheadBit | 表3.7 | 51 | 288 | READY |
| `FLRD` | XTheadMem | 表3.8 | 52 | 291 | NEEDS_SPEC |
| `FLRW` | XTheadMem | 表3.8 | 52 | 292 | READY |
| `FLURD` | XTheadMem | 表3.8 | 52 | 292 | READY |
| `FLURW` | XTheadMem | 表3.8 | 52 | 293 | READY |
| `LRB` | XTheadMem | 表3.8 | 52 | 301 | READY |
| `LRH` | XTheadMem | 表3.8 | 52 | 302 | NEEDS_SPEC |
| `LRW` | XTheadMem | 表3.8 | 52 | 303 | READY |
| `LRD` | XTheadMem | 表3.8 | 52 | 301 | NEEDS_SPEC |
| `LRBU` | XTheadMem | 表3.8 | 52 | 301 | READY |
| `LRHU` | XTheadMem | 表3.8 | 52 | 302 | NEEDS_SPEC |
| `LRWU` | XTheadMem | 表3.8 | 52 | 303 | NEEDS_SPEC |
| `LURB` | XTheadMem | 表3.8 | 52 | 303 | READY |
| `LURH` | XTheadMem | 表3.8 | 52 | 305 | NEEDS_SPEC |
| `LURW` | XTheadMem | 表3.8 | 52 | 306 | NEEDS_SPEC |
| `LURD` | XTheadMem | 表3.8 | 52 | 304 | NEEDS_SPEC |
| `LURBU` | XTheadMem | 表3.8 | 52 | 304 | READY |
| `LURHU` | XTheadMem | 表3.8 | 52 | 305 | NEEDS_SPEC |
| `LURWU` | XTheadMem | 表3.8 | 52 | 306 | READY |
| `LBIA` | XTheadMem | 表3.8 | 52 | 295 | READY |
| `LBIB` | XTheadMem | 表3.8 | 52 | 296 | READY |
| `LHIA` | XTheadMem | 表3.8 | 52 | 299 | READY |
| `LHIB` | XTheadMem | 表3.8 | 52 | 299 | NEEDS_SPEC |
| `LWIA` | XTheadMem | 表3.8 | 52 | 307 | NEEDS_SPEC |
| `LWIB` | XTheadMem | 表3.8 | 52 | 308 | READY |
| `LDIA` | XTheadMem | 表3.8 | 52 | 298 | NEEDS_SPEC |
| `LDIB` | XTheadMem | 表3.8 | 52 | 298 | NEEDS_SPEC |
| `LBUIA` | XTheadMem | 表3.8 | 52 | 296 | READY |
| `LBUIB` | XTheadMem | 表3.8 | 52 | 297 | READY |
| `LHUIA` | XTheadMem | 表3.8 | 52 | 300 | READY |
| `LHUIB` | XTheadMem | 表3.8 | 52 | 300 | READY |
| `LWUIA` | XTheadMem | 表3.8 | 52 | 309 | READY |
| `LWUIB` | XTheadMem | 表3.8 | 53 | 309 | NEEDS_SPEC |
| `LDD` | XTheadMem | 表3.8 | 53 | 297 | READY |
| `LWD` | XTheadMem | 表3.8 | 53 | 307 | NEEDS_SPEC |
| `LWUD` | XTheadMem | 表3.8 | 53 | 308 | READY |
| `FSRD` | XTheadMem | 表3.8 | 53 | 293 | NEEDS_SPEC |
| `FSRW` | XTheadMem | 表3.8 | 53 | 294 | NEEDS_SPEC |
| `FSURD` | XTheadMem | 表3.8 | 53 | 294 | READY |
| `FSURW` | XTheadMem | 表3.8 | 53 | 295 | READY |
| `SRB` | XTheadMem | 表3.8 | 53 | 313 | READY |
| `SRW` | XTheadMem | 表3.8 | 53 | 314 | NEEDS_SPEC |
| `SRD` | XTheadMem | 表3.8 | 53 | 313 | READY |
| `SURB` | XTheadMem | 表3.8 | 53 | 314 | READY |
| `SURH` | XTheadMem | 表3.8 | 53 | 315 | NEEDS_SPEC |
| `SURW` | XTheadMem | 表3.8 | 53 | 315 | NEEDS_SPEC |
| `SURD` | XTheadMem | 表3.8 | 53 | 315 | NEEDS_SPEC |
| `SBIA` | XTheadMem | 表3.8 | 53 | 310 | READY |
| `SBIB` | XTheadMem | 表3.8 | 53 | 310 | READY |
| `SHIA` | XTheadMem | 表3.8 | 53 | 312 | NEEDS_SPEC |
| `SHIB` | XTheadMem | 表3.8 | 53 | 312 | NEEDS_SPEC |
| `SWIA` | XTheadMem | 表3.8 | 53 | 316 | READY |
| `SWIB` | XTheadMem | 表3.8 | 53 | 316 | READY |
| `SDIA` | XTheadMem | 表3.8 | 53 | 311 | READY |
| `SDIB` | XTheadMem | 表3.8 | 53 | 311 | NEEDS_SPEC |
| `SDD` | XTheadMem | 表3.8 | 53 | 310 | READY |
| `SWD` | XTheadMem | 表3.8 | 53 | 317 | NEEDS_SPEC |
| `DCACHE.CALL` | XTheadCache | 表3.9 | 54 | 317 | NEEDS_SPEC |
| `DCACHE.CIALL` | XTheadCache | 表3.9 | 54 | 318 | NEEDS_SPEC |
| `DCACHE.CIPA` | XTheadCache | 表3.9 | 54 | 318 | NEEDS_SPEC |
| `DCACHE.CISW` | XTheadCache | 表3.9 | 54 | 319 | READY（编码冻结：official_compat.h） |
| `DCACHE.CIVA` | XTheadCache | 表3.9 | 54 | 319 | NEEDS_SPEC |
| `DCACHE.CPA` | XTheadCache | 表3.9 | 54 | 320 | READY |
| `DCACHE.CPAL1` | XTheadCache | 表3.9 | 54 | 320 | NEEDS_SPEC |
| `DCACHE.CSW` | XTheadCache | 表3.9 | 54 | 326 | READY（编码冻结：official_compat.h） |
| `DCACHE.CVA` | XTheadCache | 表3.9 | 54 | 321 | NEEDS_SPEC |
| `DCACHE.CVAL1` | XTheadCache | 表3.9 | 54 | 321 | NEEDS_SPEC |
| `DCACHE.IPA` | XTheadCache | 表3.9 | 54 | 322 | READY（编码冻结：official_compat.h） |
| `DCACHE.ISW` | XTheadCache | 表3.9 | 54 | 322 | READY（编码冻结：official_compat.h） |
| `DCACHE.IVA` | XTheadCache | 表3.9 | 54 | 323 | READY（编码冻结：official_compat.h） |
| `DCACHE.IALL` | XTheadCache | 表3.9 | 54 | 323 | NEEDS_SPEC |
| `ICACHE.IALL` | XTheadCache | 表3.9 | 54 | 324 | NEEDS_SPEC |
| `ICACHE.IALLS` | XTheadCache | 表3.9 | 54 | 324 | NEEDS_SPEC |
| `ICACHE.IPA` | XTheadCache | 表3.9 | 54 | 325 | READY（编码冻结：official_compat.h） |
| `ICACHE.IVA` | XTheadCache | 表3.9 | 54 | 325 | NEEDS_SPEC |
| `SYNC` | XTheadSync | 表3.10 | 55 | 327 | READY（编码冻结 `0x0180_000b`；RTL+ISS 已实现） |
| `SYNC.S` | XTheadSync | 表3.10 | 55 | 328 | READY（编码冻结 `0x0190_000b`；RTL+ISS 已实现） |
| `SYNC.I` | XTheadSync | 表3.10 | 55 | 327 | READY（编码冻结 `0x01a0_000b`；RTL+ISS 已实现） |
| `SYNC.IS` | XTheadSync | 表3.10 | 55 | 327 | READY（编码冻结 `0x01b0_000b`；RTL+ISS 已实现） |
| `FADD.H` | XTheadFp16 | 表3.11 | 55 | 329 | READY |
| `FSUB.H` | XTheadFp16 | 表3.11 | 55 | 350 | READY |
| `FMUL.H` | XTheadFp16 | 表3.11 | 55 | 344 | READY |
| `FMADD.H` | XTheadFp16 | 表3.11 | 55 | 341 | NEEDS_SPEC |
| `FMSUB.H` | XTheadFp16 | 表3.11 | 55 | 343 | NEEDS_SPEC |
| `FNMADD.H` | XTheadFp16 | 表3.11 | 55 | 345 | READY |
| `FNMSUB.H` | XTheadFp16 | 表3.11 | 55 | 346 | READY |
| `FDIV.H` | XTheadFp16 | 表3.11 | 55 | 338 | NEEDS_SPEC |
| `FSQRT.H` | XTheadFp16 | 表3.11 | 55 | 349 | READY |
| `FSGNJ.H` | XTheadFp16 | 表3.11 | 55 | 347 | NEEDS_SPEC |
| `FSGNJN.H` | XTheadFp16 | 表3.11 | 55 | 348 | READY |
| `FSGNJX.H` | XTheadFp16 | 表3.11 | 55 | 348 | READY |
| `FMV.X.H` | XTheadFp16 | 表3.11 | 55 | 345 | READY |
| `FMV.H.X` | XTheadFp16 | 表3.11 | 55 | 344 | READY |
| `FMIN.H` | XTheadFp16 | 表3.11 | 55 | 342 | READY |
| `FMAX.H` | XTheadFp16 | 表3.11 | 55 | 342 | NEEDS_SPEC |
| `FEQ.H` | XTheadFp16 | 表3.11 | 55 | 339 | NEEDS_SPEC |
| `FLT.H` | XTheadFp16 | 表3.11 | 55 | 340 | NEEDS_SPEC |
| `FLE.H` | XTheadFp16 | 表3.11 | 55 | 339 | READY |
| `FCVT.S.H` | XTheadFp16 | 表3.11 | 56 | 336 | NEEDS_SPEC |
| `FCVT.H.S` | XTheadFp16 | 表3.11 | 56 | 332 | NEEDS_SPEC |
| `FCVT.W.H` | XTheadFp16 | 表3.11 | 56 | 336 | NEEDS_SPEC |
| `FCVT.WU.H` | XTheadFp16 | 表3.11 | 56 | 337 | READY |
| `FCVT.H.W` | XTheadFp16 | 表3.11 | 56 | 333 | READY |
| `FCVT.H.WU` | XTheadFp16 | 表3.11 | 56 | 334 | NEEDS_SPEC |
| `FCVT.L.H` | XTheadFp16 | 表3.11 | 56 | 334 | READY |
| `FCVT.LU.H` | XTheadFp16 | 表3.11 | 56 | 335 | NEEDS_SPEC |
| `FCVT.H.L` | XTheadFp16 | 表3.11 | 56 | 330 | READY |
| `FCVT.H.LU` | XTheadFp16 | 表3.11 | 56 | 331 | NEEDS_SPEC |
| `FLH` | XTheadFp16 | 表3.11 | 56 | 340 | READY |
| `FSH` | XTheadFp16 | 表3.11 | 56 | 349 | READY |
| `FCLASS.H` | XTheadFp16 | 表3.11 | 56 | 329 | READY |
| `vsetvli/vsetvl/vsetivli` | RV64V | 3.1.6 | 50 | 390–392 | **READY（P1，2026-12-02）**：编码/语义冻结（RVV 1.0 §6.2–§6.4 + xPack 汇编器实测），`rtl/vector/openpif_vec_ctrl.sv` 实现、`verification/tb/unit/vector` 218 checks；数据通路未接 ⇒ `VEC_EXEC_READY=0` 期间译码仍判非法（见 `spec/design/microarch/rvv.md`） |
| `vle*/vse*（含 unit-stride/strided/indexed/whole-register）` | RV64V | 3.1.6 | 50 | — | NEEDS_SPEC（P1：显式非法，`dec_vec_space` 已登记） |
| `vadd/vsub/…（整数算术族）` | RV64V | 3.1.6 | 50 | — | NEEDS_SPEC |
| `vsadd/vssub/…（定点饱和族）` | RV64V | 3.1.6 | 50 | — | NEEDS_SPEC |
| `vfadd/vfsub/…（浮点族 SEW=16/32）` | RV64V | 3.1.6 | 50 | — | NEEDS_SPEC |
| `vmseq/vmslt/…（比较与掩码族）` | RV64V | 3.1.6 | 50 | — | NEEDS_SPEC |
| `vmv.x.s/vmv.s.x/vfmv.*（标量-向量传送）` | RV64V | 3.1.6 | 50 | — | NEEDS_SPEC |
| `vslideup/vslidedown/vrgather（移位/重排）` | RV64V | 3.1.6 | 50 | — | NEEDS_SPEC |
| `vredsum/…（归约族）` | RV64V | 3.1.6 | 50 | — | NEEDS_SPEC |
| `vamoswap/vamoadd/…（向量原子）` | RV64V | 3.1.6 | 50 | — | NEEDS_SPEC |
| `vlm.v/vsm.v/vsew/vleff.v（掩码与 fault-only-first）` | RV64V | 3.1.6 | 50 | — | NEEDS_SPEC |
| `vcpop.m/vfirst.m/vmsbf.m（掩码位处理）` | RV64V | 3.1.6 | 50 | — | NEEDS_SPEC |
| `vwadd/vnsrl/…（扩展/窄化族）` | RV64V | 3.1.6 | 50 | — | NEEDS_SPEC |
| `vfwnmul/vfwmaccbf16（BF16 宽化乘加）` | RV64V | 3.1.6 | 50 | — | NEEDS_SPEC |
| `cpx0` | XTheadCop | 表3.12 | 57 | 351 | OUT_OF_SCOPE |
| `cpx1` | XTheadCop | 表3.12 | 57 | 352 | OUT_OF_SCOPE |
| `cpx2` | XTheadCop | 表3.12 | 57 | 352 | OUT_OF_SCOPE |
| `cpx3` | XTheadCop | 表3.12 | 57 | 352 | OUT_OF_SCOPE |
| `cpx4` | XTheadCop | 表3.12 | 57 | 353 | OUT_OF_SCOPE |
| `cpx5` | XTheadCop | 表3.12 | 57 | 353 | OUT_OF_SCOPE |
| `cpx6` | XTheadCop | 表3.12 | 57 | 354 | OUT_OF_SCOPE |
| `cpx7` | XTheadCop | 表3.12 | 57 | 354 | OUT_OF_SCOPE |
| `cpx8` | XTheadCop | 表3.12 | 57 | 355 | OUT_OF_SCOPE |
| `cpx9` | XTheadCop | 表3.12 | 57 | 355 | OUT_OF_SCOPE |
| `cpx10` | XTheadCop | 表3.12 | 57 | 355 | OUT_OF_SCOPE |
| `vcpx0` | XTheadCop | 表3.12 | 57 | 356 | OUT_OF_SCOPE |
| `vcpx1` | XTheadCop | 表3.12 | 57 | 356 | OUT_OF_SCOPE |
| `vcpx2` | XTheadCop | 表3.12 | 57 | 357 | OUT_OF_SCOPE |
| `vcpx3` | XTheadCop | 表3.12 | 57 | 357 | OUT_OF_SCOPE |
| `vcpx4` | XTheadCop | 表3.12 | 57 | 358 | OUT_OF_SCOPE |
| `vcpx5` | XTheadCop | 表3.12 | 57 | 358 | OUT_OF_SCOPE |
| `vcpx6` | XTheadCop | 表3.12 | 57 | 359 | OUT_OF_SCOPE |
| `vcpx7` | XTheadCop | 表3.12 | 57 | 359 | OUT_OF_SCOPE |
| `vcpx8` | XTheadCop | 表3.12 | 57 | 360 | OUT_OF_SCOPE |
| `vcpx9` | XTheadCop | 表3.12 | 57 | 360 | OUT_OF_SCOPE |
| `vcpx10` | XTheadCop | 表3.12 | 57 | 360 | OUT_OF_SCOPE |
| `fcpx0` | XTheadCop | 表3.12 | 58 | 361 | OUT_OF_SCOPE |
| `fcpx1` | XTheadCop | 表3.12 | 58 | 361 | OUT_OF_SCOPE |
| `fcpx2` | XTheadCop | 表3.12 | 58 | 362 | OUT_OF_SCOPE |
| `fcpx3` | XTheadCop | 表3.12 | 58 | 362 | OUT_OF_SCOPE |
| `fcpx4` | XTheadCop | 表3.12 | 58 | 363 | OUT_OF_SCOPE |
| `fcpx5` | XTheadCop | 表3.12 | 58 | 363 | OUT_OF_SCOPE |
| `fcpx6` | XTheadCop | 表3.12 | 58 | 364 | OUT_OF_SCOPE |

## 3 状态说明与缺口

### 3.1 NEEDS_SPEC 与 UNKNOWN 汇总
| 项 | 数量 | 缺口 | 取证 |
|---|---|---|---|
| 厂商扩展指令编码仅存位图 | 55 | 附录 B 的「指令格式」在转写中为图片（OCR 不可靠），编码域需目视原 PDF 后才能写入 `tables_gen.go` | 附录 B-1 至 B-6，PDF p282–350 |
| 厂商扩展指令未给编码 | 3 | `MULS`/`MVEQZ`/`REVW` 的条目无「指令格式」段；**`MULS`/`MVEQZ`/`MVNEZ` 已由两处独立证据冻结**（xPack 15.2 汇编器 `-march=…_xtheadcondmov_xtheadmac` 编出 `0x2233138b/0x4033138b/0x4233138b`，与 `spec/ip/isa.md` §2.7 的 `0xfe00_707f` 表逐位一致；执行级见 `reports/experiment/cust-ext-condmac-20261202.md`）⇒ 状态置 READY | 附录 B-1 PDF p284、B-2 PDF p290、B-1 PDF p285；`tests/cust_ext/ops.S` |
| `DCACHE.IPA`/`ICACHE.IPA` 等 15 条 Cache 指令 | 15 | 语义（作用域含 L2）明确，但 ISS 无 Cache，只按架构可见效果建模，等价 no-op 需验证 | 表3.9，PDF p54 |
| `th.l2cache.call`/`iall`/`ciall` | 3 | R3S1 附录 B-4 **未收录**（手册止于 `DCACHE.CSW`/`ICACHE.IPA`）；编码按扩展空间同布局推定（`11'b0_10101/10110/10111_00000`，与本表其余 CMO 同布局 `{inst[25]=有 rs1, inst[24:20]=操作号, inst[19:15]=rs1}`） | 本仓冻结编码 + A-125 directed 用例；`spec/ip/isa.md §2.10` |

> **状态列口径**：上表的 `NEEDS_SPEC` 指「手册正文未给编码/指令格式（转写为位图）」，
> **不代表未实现**。Cache 维护子集已有 **11 条**按公开规范/厂商 RTL 冻结编码并在 ISS + RTL
> 实现（`th.dcache.call` 本波补齐，编码 `0x0010_000b`）：`icache.iall/iva`、
> `dcache.call/ciall/civa/cipa/cpal1/cval1/cpa/ipa`、`l2cache.call/iall/ciall`；其中 6 条
> （`dcache.cpa/ipa/cipa`、`l2cache.call/iall/ciall`）在 RTL 侧经 CIU 向 L2 发 `type=3`
> CMO（A-126）并沿用 L2 flush 引擎做整表 clean，其余（含 `dcache.call/ciall`）是 L1 本地
> 维护、功能级 ISS 为 no-op（数据不丢，golden 不变），见 `spec/design/mas_l2.md §7`。
>
> **双寄存器访存（XTheadMemPair）**：`LDD/LWD/LWUD/SDD/SWD` 的编码与语义已按
> thead-extension-spec 第 10 章（= R3S1 §18.3.13/34/37/42/57）冻结，ISS 执行器与
> `verification/testcases/directed/m3_xt_pair` 已落地；RTL 侧译码/双写口/MEM 两次访问 FSM 的补丁见
> `设计计划文档（）`。`th.swud` 在规范中不存在（不分配编码）。
| RV64V 逐条清单 | 14 族 | 手册只声明 RVV 1.0-rc1-20210608 并转引官方规范，未给指令表 | §3.1.6，PDF p50；§8.1，PDF p101 |
| `MULHS` | 1 | 表 3.2 写作 MULHS，附录 A-2 与 RISC-V 标准为 `MULHSU`，按 MULHSU 实现 | 表3.2 PDF p45；附录 A-2 PDF p214 |
| `vstart` 非 0 的运算类矢量指令 | 1 | 手册规定运算类矢量指令要求 vstart=0，否则非法指令；fault-only-first 与 store 例外须与官方规范对齐 | §8.3，PDF p101 |

### 3.2 不实现（OUT_OF_SCOPE）
| 项 | 理由 | 取证 |
|---|---|---|
| `C.FLD`/`C.FSD`/`C.FLDSP`/`C.FSDSP` | RV64D 本体已实现（`assumptions.md#A-17b`），但**压缩 D 档不在本波次**，仍按非法指令处理 | 表3.5，PDF p50 |
| `CPX0` 至 `CPX10`、`VCPX0` 至 `VCPX10`、`FCPX0` 至 `FCPX6` | 协处理器指令功能由用户自定义，仅约定编码域与握手；无架构可见语义，ISS 不执行，遇编码即报非法指令 | 表3.12 PDF p57–58；§18.7 PDF p351 |
| Zc/Zcd 系列 | GCV 声明不含 Zc，手册无 Zc 指令表；仅 §1.5 版本表列 Zc v1.0 且残留 Zcd | §1.5，PDF p32–33 |
| XTheadVdot 14 条（`th.vmaqa/vmaqau/vmaqasu/vmaqaus` 的 `.vv/.vx` × {掩码, 非掩码}） | R3S1 第 3 章**无条目**（仅工具链 `-march` 出现）；属 厂商 A 独立规范（`custom-0`、`funct3=110`）。读写向量寄存器，需先有 RVV——本树 `misa.V=0`、`rtl/vector/` 为空 ⇒ 不可实现也不可当合法 no-op；RTL 判非法并逐编码钉死（`verification/tb/unit/decode/tb_decode.sv`），状态 `OUT_OF_SCOPE`/`NEEDS_RVV`，依赖清单与编码表见 `spec/ip/isa.md` §2.16 | LLVM `llvm/test/MC/RISCV/XTHeadVdot-valid.s`；binutils XTheadVdot 同源；`spec/ip/isa.md` §2.16 |

### 3.3 手册内部差异
| 差异 | 处置 | 取证 |
|---|---|---|
| 表 3.5 列 C.FLD/C.FSD 等 D 扩展压缩指令，而附录 A 分节序号跳过 A-5（D）、全文无 RV64D 条目 | D 本体按 A-17b 实现；4 条压缩 D 仍判 OUT_OF_SCOPE | PDF p50、p255；`assumptions.md#A-17b` |
| 表 3.12 中 `FCPX5` 与 `FCPX6` 挤在同一单元格 | 按两条指令处理，页面同 PDF p58 | 表3.12，PDF p58 |
| `C.FSDSP` 描述为「双精度堆栈加载指令」（应为存储） | 以助记符语义为准 | 表3.5，PDF p50 |
| 表 3.11 的 FCLASS.H 描述写「单精度浮点分类指令」 | 按半精度实现 | 表3.11，PDF p56 |
