---
title: "OpenPif（原 OPENPIF）ISS 共享契约（Go，冻结项）"
type: reference
purpose: api
audience: llm
direction: output
status: draft
version: "1.0.0"
created: 2026-11-12
related_docs:
  - ../../idea/design_doc.md
section_meta: "@meta"
---

# OpenPif（原 OPENPIF）ISS 共享契约

本文件是 ISS 各并行任务之间的**唯一接口契约**。改动本文件必须由集成方（主 session）执行；实现方不得修改此处定义的签名、字段名、包路径与文件归属。

基线：规格 = R3S1 用户手册（Rev.11，442 页，引用一律按该册 PDF 页序）+ RISC-V 官方规范；ISA = RV64GCV（RVV 1.0）+ 手册声明的厂商扩展。golden 参照 = Spike，判据 = arch-test / riscv-tests signature。

## 1. 包布局与文件归属

module `openpif/iss`，Go 1.22，无 cgo，无第三方依赖。

| 路径 | 内容 | 归属任务 |
|---|---|---|
| `models/iss/go.mod` | module 声明 | CORE |
| `models/iss/internal/isa/insn.go` | `Insn`、`Format`、字段提取辅助 | CORE |
| `models/iss/internal/isa/const.go` | cause/CSR 地址/mstatus 位/扩展位掩码常量 | CORE |
| `models/iss/internal/isa/table.go` | `Entry`、`Entries`、`Decode`、`Lookup`、直接映射缓存 | CORE |
| `models/iss/internal/isa/tables_core.go` | 手写 RV64I + system 条目（`coreEntries`） | CORE |
| `models/iss/internal/isa/tables_gen.go` | riscv-opcodes 生成的全量表（`generatedEntries`） | TOOLS |
| `models/iss/internal/isa/compressed.go` | 16 位压缩指令 → 等价 32 位展开 | CORE |
| `models/iss/internal/cpu/core.go` | `Core`、`Config`、`Step`、`Run`、取指、退休、trace 发射 | CORE |
| `models/iss/internal/cpu/handlers.go` | `ExecFn` 注册表 `Register(name, fn)`、`handlerFor` | CORE |
| `models/iss/internal/cpu/exec_rv64i.go` | RV64I 执行器 | CORE |
| `models/iss/internal/cpu/exec_system.go` | ecall/ebreak/mret/sret/wfi/sfence/fence.i | CORE |
| `models/iss/internal/cpu/csr.go` | CSR 框架（注册表、读写、mask/WARL 钩子） | CSR |
| `models/iss/internal/cpu/csr_defs.go` | 手册第 4 章 + 附录 C/D 的 CSR 实例与位域 | CSR |
| `models/iss/internal/cpu/trap.go` | 异常/中断入口、优先级、委托（medeleg/mideleg）、xret 恢复 | CSR |
| `models/iss/internal/cpu/exec_csr.go` | csrrw/csrrs/csrrc/csrrwi/csrrsi/csrrci | CSR |
| `models/iss/internal/cpu/mmu.go` | Sv39/Sv48 翻译、TLB（功能级）、A/D 位更新、页错误 | MMU |
| `models/iss/internal/cpu/pmp.go` | PMP/ePMP 检查、Smepmp 规则 | MMU |
| `models/iss/internal/cpu/exec_rv64m.go` | M 扩展 | MA |
| `models/iss/internal/cpu/exec_rv64a.go` | A 扩展（含 LR/SC 保留集） | MA |
| `models/iss/internal/cpu/softfloat.go` | 软浮点内核（half/single/**double**，含 Zfh/Zfa；D 自 2026-11-13，A-17b） | FP |
| `models/iss/internal/cpu/exec_rv64f.go` | 单精度 + 半精度指令 | FP |
| `models/iss/internal/cpu/exec_rv64d.go` | 双精度执行器（30 条，全部复用 F 轨执行器工厂 + `fmtD`；2026-11-13，A-17b） | FP |
| `models/iss/internal/cpu/vstate.go` | `VState` 元素读写、vtype 解析（SEW/LMUL/VTA/VMA） | VEC |
| `models/iss/internal/cpu/exec_rvv*.go` | RVV 1.0 各指令族（arith/fp/perm/reduce/mem/vset） | VEC |
| `models/iss/internal/cpu/exec_cust_ext.go` | 厂商扩展（门控 `MXSTATUS.CUSTISAEE`，契约旧名 `CUSTISAEE` 为同义；位号 UNKNOWN，见 `iss_matrix.md`） | XT |
| `models/iss/internal/mem/bus.go`、`ram.go` | `Bus`/`Region`/`Ram`/MMIO 挂载 | CORE |
| `models/iss/internal/loader/elf.go` | ELF32/64 加载、符号解析 | CORE |
| `models/iss/internal/trace/trace.go` | retire trace JSONL writer | CORE |
| `models/iss/internal/sig/sig.go` | arch-test signature dump | CORE |
| `models/iss/cmd/openpifiss/main.go` | CLI | CORE |
| `models/iss/scripts/gen_decode.py` | riscv-opcodes → `tables_gen.go` | TOOLS |
| `models/iss/scripts/run_arch_test.sh` | arch-test 批量跑 + 汇总 | TOOLS |
| `models/iss/scripts/lockstep_cmp.py` | ISS/RTL trace 对齐 | LOCKSTEP |
| `spec/design/iss_matrix.md` | I0 索引 | 集成方 |
| `spec/design/iss_matrix_isa.md` | 指令矩阵 | MATRIX-ISA |
| `spec/design/iss_matrix_csr.md` | CSR 矩阵 | MATRIX-CSR |
| `spec/design/iss_matrix_mem.md` | 内存映射 + trap/中断表 | MATRIX-MEM |

## 2. `isa` 包类型（冻结）

```go
type Format uint8
const (
    FmtNone Format = iota
    FmtR      // rd, rs1, rs2
    FmtI      // rd, rs1, imm[11:0] 符号扩展
    FmtIShift // rd, rs1, shamt（RV64 6 位）
    FmtS      // rs1, rs2, simm[11:0]
    FmtB      // rs1, rs2, simm[12:1]
    FmtU      // rd, imm[31:12]
    FmtJ      // rd, jimm[20:1]
    FmtR4     // rd, rs1, rs2, rs3, rm（FMA）
    FmtFence  // rd, rs1, imm（fence/fence.i）
    FmtCSR    // rd, rs1, csr 地址
    FmtAmo    // rd, rs1, rs2, aq/rl
    FmtV      // vd/rd, vs2, vs1, vm
    FmtVImm   // vd, rs1, zimm5/6
    FmtVSet   // vd, rs1, zimm11
    FmtVLoad  // vd, rs1, nf/mop/mew/lumop, vm
    FmtVStore // vs3, rs1, rs2, nf/mop/sumop, vm
    FmtVAMO   // vd, rs1, rs2, wd, vm
    FmtCustom
)

type Insn struct {
    Raw  uint32 // 32 位规范编码（压缩指令已展开）
    Len  uint8  // 原始长度 2 或 4
    Rd   uint8  // bits 11:7
    Rs1  uint8  // bits 19:15
    Rs2  uint8  // bits 24:20
    Rs3  uint8  // bits 31:27
    Imm  int64  // 按 Format 解码后的立即数（FmtS/B/J/U 已符号扩展；FmtIShift 为无符号 shamt）
    Rm   uint8  // 浮点舍入模式 bits 14:12
    Vm   bool   // 向量：bit25==0 时 true（未屏蔽）
    Nf   uint8  // 向量 load/store 字段数 bits 31:29
    Mop  uint8  // 向量 load/store mop bits 27:26
    Eew  uint8  // 向量 mew/eeW bits 28
    Lop  uint8  // 向量 load/store 低 5 位（lumop/sumop/bits 24:20）
}

type Entry struct {
    Name  string  // riscv-opcodes 指令名（小写，压缩为 "c.xxx"），= 执行器注册键
    Match uint32
    Mask  uint32
    Fmt   Format
    Ext   string  // "I" "M" "A" "F" "D" "C" "V" "Zfh" "Zfa" "Zc" "XThead" ...
    Len   uint8   // 2 或 4
}

func Decode(raw uint32) (*Entry, Insn, bool)   // 32 位编码查表
func (e *Entry) Fill(raw uint32) Insn          // 按 Fmt 填操作数
```

压缩指令：`func ExpandCompressed(h uint16) (raw32 uint32, name string, len2 bool, ok bool)`，失败返回 ok=false（→ 非法指令）。执行器只见 32 位规范操作与 `Insn.Len=2`。

## 3. `cpu` 包类型（冻结）

```go
type Priv uint8
const (PrivU Priv = 0; PrivS Priv = 1; PrivM Priv = 3)

type Config struct {
    Harts     int
    VLEN      int    // 128（手册 §8）
    MaxCycles uint64
    BootPC    uint64
    ToHost    uint64
    TraceStart, TraceCount uint64
    XThead    bool   // MXSTATUS.CUSTISAEE 初值（旧名 CUSTISAEE）
}

type Core struct {
    Cfg      Config
    HartID   int
    Bus      *mem.Bus
    Tr       *trace.Writer
    PC       uint64
    NextPC   uint64
    PCSet    bool
    X        [32]uint64
    F        [32]uint64 // NaN-boxed 64 位原始位型
    V        VState
    Priv     Priv
    CSR      CSRFile
    Cycles   uint64
    Instret  uint64
    Reservation uint64 // LR 地址，0 表示无保留
    ExitCode int
    Exited   bool
}

type ExecFn func(c *Core, in *isa.Insn) error

var ErrTrap = errors.New("trap taken") // 控制流标记；Step 据此跳过 PC 自增

func Register(name string, fn ExecFn)                 // init() 中调用
func (c *Core) SetNextPC(pc uint64)                   // 跳转统一出口
func (c *Core) Trap(cause, tval uint64) error         // 取异常并返回 ErrTrap
func (c *Core) Step() error
func (c *Core) Run() (int, error)
```

规则：
- 执行器禁止直接改 `c.PC`；跳转/异常一律经 `SetNextPC`。
- 执行器不得 `panic`；未实现指令返回 `fmt.Errorf("unimplemented: %s", name)`。
- `Step` 负责：取指（16 位对齐检查）、压缩展开、查表、查 handler、执行、退休计数、trace 发射、写 tohost 退出检测。
- 每次执行前 `PCSet=false`；`ErrTrap` 时 PC 已由 `Trap` 设置，不再自增。

### CSR 框架（CSR 任务实现，签名冻结）

```go
type CSRDef struct {
    Name  string
    Mask  uint64                              // 可写位；^uint64(0) 表示全可写
    Read  func(c *Core, v uint64) uint64      // 返回读值（含计算型 CSR）
    Write func(c *Core, old, in uint64) uint64 // 返回落库值（WARL 钩子）
    RO    bool
}

type CSRFile struct { Val [4096]uint64 }
var CSRDefs = map[uint16]*CSRDef{}
func RegisterCSR(addr uint16, d *CSRDef)
func (c *Core) CSRRead(addr uint16) (uint64, bool)  // 未实现 → ok=false → 非法指令
func (c *Core) CSRWrite(addr uint16, v uint64) bool
func (c *Core) CheckCSRPriv(addr uint16) bool       // bits 9:8 特权级 + 只读位

// 扩展状态置脏：FS/VS 写成 11b，SD(bit63) 由 FS/VS/XS 在读路径汇总（只读）。
func (c *Core) MarkFSDirty()  // 浮点指令退休时由 FP/core 执行路径调用
func (c *Core) MarkVSDirty()  // 向量指令退休时由 VEC/core 执行路径调用
```

### MMU / PMP（MMU 任务实现，签名冻结）

```go
type AccessType uint8
const (AccessFetch AccessType = iota; AccessLoad; AccessStore)

// Translate 返回物理地址；非 nil 时 fault cause 已由调用方经 Trap 投递。
func (c *Core) Translate(vaddr uint64, acc AccessType) (paddr uint64, fault *MemFault)
type MemFault struct { Cause, Tval uint64 }
func (c *Core) PMPCheck(paddr uint64, size uint, acc AccessType) bool
```

### 内存（CORE 实现，签名冻结）

```go
type Bus struct{ /* 区间表 */ }
func NewBus() *Bus
func (b *Bus) AddRAM(base, size uint64) *Ram
func (b *Bus) AddMMIO(base, size uint64, r func(addr uint64, size uint) uint64, w func(addr uint64, size, val uint)) 
func (b *Bus) Read(addr uint64, size uint) uint64   // size ∈ {1,2,4,8}
func (b *Bus) Write(addr uint64, size, val uint)    // 同时触发 tohost 观察钩子
func (b *Bus) Load(addr uint64, size uint) (uint64, bool) // 越界返回 ok=false
func (c *Core) Fetch32(pc uint64) (uint32, bool)          // 经 MMU + PMP
```

`Load` 用于 loader 写内存与 sig dump 读内存，不触发 MMIO。

## 4. trace schema（冻结字段名）

每行一个 JSON 对象，`encoding/json` 直出，null 字段省略。

| 字段 | 类型 | 语义 |
|---|---|---|
| `seq` | uint64 | hart 内退役序号，从 0 递增 |
| `hart` | int | hart id |
| `pc` | uint64 | 指令地址 |
| `insn` | uint32 | 原始指令字（压缩指令为 16 位值） |
| `len` | uint8 | 2 或 4 |
| `rd` | *uint8 | 目的寄存器号，无写回为 null |
| `wdata` | *uint64 | 写回值（浮点为原始位型） |
| `mem` | object | `{addr,size,we,data}` 或 null |
| `csr` | object | `{addr,old,new,we}` 或 null |
| `trap` | object | `{cause,tval,epc,mode}` 或 null |
| `priv` | uint8 | 执行时特权级（0/1/3） |

## 5. 验证入口

```bash
cd models/iss && go build ./... && go vet ./... && go test ./...
go run ./cmd/openpifiss --elf <elf> [--trace out.jsonl] [--sig out.txt --sig-range b:e]
```

`go test ./internal/cpu -run TestAllInScopeHaveHandlers` 为硬门：`isa.Entries` 中每个 in-scope 条目必须有同名 handler 或显式列于豁免表。

## 6. 并行分工纪律

- 只改本任务所有权内的文件；需要改契约 → 停止并在报告里提出，不自行改契约。
- 不执行 `go mod tidy`，不引入第三方依赖；标准库 + `math`/`math/bits`/`debug/elf` 足够。
- 全部注释中文、术语英文原文；文件头写功能、`@spec-ref`、`@agent-caution`。
- 提交前只跑本包 `go build ./...`/`go test ./<本包>`；不跑全量回归（集成方统一跑）。
