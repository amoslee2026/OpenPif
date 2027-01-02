// 本文件测试 RV64I 执行器：算术/逻辑/字运算、分支与跳转、load/store 边界、
// 以及异常（未对齐、越界、非法指令）的 cause/tval 报告。
//
// 测试用程序直接以机器码形式铺进 RAM（不经 isa 编码辅助），
// 这样能同时验证「编码 → 译码 → 执行」整条链路。
//
// @spec-ref RISC-V Unprivileged ISA 2.1 第 2 章；R3S1 §1.2.2
package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
	"openpif/iss/internal/mem"
)

const (
	testBase   uint64 = 0x8000_0000 // 测试程序基址
	testSize   uint64 = 1 << 20     // 1 MiB 足够容纳所有测试程序
	testToHost uint64 = testBase + 0x7f0
)

// newTestCore 构造一个只含单块 RAM 的 hart，并把 words 依次铺在 testBase。
func newTestCore(t *testing.T, words ...uint32) *Core {
	t.Helper()
	bus := mem.NewBus()
	ram := bus.AddRAM(testBase, testSize)
	if ram.Size != testSize {
		t.Fatalf("RAM 分配失败：期望 %d，实际 %d", testSize, ram.Size)
	}
	for i, w := range words {
		if !ram.Store(uint64(i)*4, 4, uint64(w)) {
			t.Fatalf("装载第 %d 条指令 (0x%08x) 失败", i, w)
		}
	}
	cfg := DefaultConfig()
	cfg.BootPC = testBase
	cfg.ToHost = testToHost
	c := New(cfg, bus, nil)
	// New 默认挂接 MMU+PMP；未编程表项时 S/U 取指按规范被拒，而大量用例
	// 直接改 c.Priv 构造 S/U 场景。这里装一条覆盖 [testBase, +testSize) 的
	// NAPOT RWX 表项（等价 riscv-tests env 的 INIT_PMP）：
	// pmpaddr = (base>>2)|(size>>3 - 1)，napotRange 解码见 pmp.go。
	c.CSRWrite(isa.CSRPmpaddr0, (testBase>>2)|((testSize>>3)-1))
	c.CSRWrite(isa.CSRPmpcfg0, uint64(PMPAddrNapot|PMPR|PMPW|PMPX))
	return c
}

// stepN 连跑 n 条指令，任何 Step 错误都直接失败。
func stepN(t *testing.T, c *Core, n int) {
	t.Helper()
	for i := range n {
		if err := c.Step(); err != nil {
			t.Fatalf("第 %d 步失败 (PC=%#x): %v", i, c.PC, err)
		}
	}
}

// TestArithmeticRV64I 校验基本算术/逻辑与有符号比较。
func TestArithmeticRV64I(t *testing.T) {
	c := newTestCore(t,
		0x00500513, // addi a0, x0, 5
		0xffd00593, // addi a1, x0, -3
		0x00b50633, // add a2, a0, a1
		0x40b506b3, // sub a3, a0, a1
		0x00b53733, // sltu a4, a0, a1
		0x0015d793, // srli a5, a1, 1
	)
	stepN(t, c, 6)

	want := map[int]uint64{
		10: 5,                     // a0
		11: ^uint64(2),            // a1 = -3
		12: 2,                     // a2 = 5 + (-3)
		13: 8,                     // a3 = 5 - (-3)
		14: 1,                     // a4 = 5 < 巨大的无符号数
		15: 0x7fff_ffff_ffff_fffe, // a5 = 0xffff_ffff_ffff_fffd >> 1
	}
	for reg, exp := range want {
		if c.X[reg] != exp {
			t.Errorf("x%d=0x%x，期望 0x%x", reg, c.X[reg], exp)
		}
	}
	// x0 必须恒为 0（写 x0 被丢弃）。
	if c.X[0] != 0 {
		t.Errorf("x0=0x%x，必须恒为 0", c.X[0])
	}
	if c.Instret != 6 {
		t.Errorf("instret=%d，期望 6", c.Instret)
	}
}

// TestSignedCompare 校验 slt/sltu/sltiu/xori 的有符号与无符号语义。
func TestSignedCompare(t *testing.T) {
	c := newTestCore(t,
		0xfff00513, // addi a0, x0, -1
		0x00100593, // addi a1, x0, 1
		0x00b52633, // slt a2, a0, a1  → 1（有符号）
		0x00b536b3, // sltu a3, a0, a1 → 0（无符号）
		0xfff5b713, // sltiu a4, a1, -1 → 1（0xffff... > 1）
		0x00f54793, // xori a5, a0, 0x0f
	)
	stepN(t, c, 6)
	if c.X[12] != 1 {
		t.Errorf("slt 结果=%d，期望 1", c.X[12])
	}
	if c.X[13] != 0 {
		t.Errorf("sltu 结果=%d，期望 0", c.X[13])
	}
	if c.X[14] != 1 {
		t.Errorf("sltiu 结果=%d，期望 1", c.X[14])
	}
	if c.X[15] != 0xffff_ffff_ffff_fff0 {
		t.Errorf("xori 结果=0x%x，期望 0xfffffffffffffff0", c.X[15])
	}
}

// TestBranchesAndJAL 校验条件分支 + jal 回跳构成的三次循环。
//
// 程序：
//
//	0x00 addi a0, x0, 0
//	0x04 addi a1, x0, 3
//	0x08 addi a0, a0, 1      <- loop
//	0x0c beq  a0, a1, +8     -> 0x14
//	0x10 jal  x0, -8         -> 0x08
//	0x14 addi a2, x0, 0x7f
func TestBranchesAndJAL(t *testing.T) {
	c := newTestCore(t,
		0x00000513,
		0x00300593,
		0x00150513,
		0x00b50463,
		0xff9ff06f,
		0x07f00613,
	)
	// 跑到越过最后一条指令；上限保护防止死循环把测试挂住。
	steps := 0
	for c.PC < testBase+6*4 {
		if steps > 100 {
			t.Fatalf("程序未在 100 步内结束（PC=%#x, a0=%d）", c.PC, c.X[10])
		}
		if err := c.Step(); err != nil {
			t.Fatalf("执行失败 (PC=%#x): %v", c.PC, err)
		}
		steps++
	}
	if c.X[10] != 3 {
		t.Errorf("a0=%d，期望 3（循环三次）", c.X[10])
	}
	if c.X[12] != 0x7f {
		t.Errorf("a2=0x%x，期望 0x7f（beq 命中后跳过 jal）", c.X[12])
	}
	// 2 条初始化 + 3 轮 (addi,beq,jal|beq) + 最后 addi = 11 条。
	if c.Instret != 11 {
		t.Errorf("instret=%d，期望 11", c.Instret)
	}
}

// TestJALRRoundTrip 校验 jalr 的目标地址 bit0 清零与返回地址写入。
func TestJALRRoundTrip(t *testing.T) {
	c := newTestCore(t,
		0x00000517, // auipc a0, 0 → a0 = testBase
		0x00950513, // addi a0, a0, 9 → a0 = testBase+9
		0x000500e7, // jalr ra, 0(a0) —— bit0 被清零，目标 = testBase+8
		0x00000013, // nop（被跳过）
	)
	stepN(t, c, 3)
	if c.PC != testBase+8 {
		t.Errorf("jalr 后 PC=%#x，期望 %#x", c.PC, testBase+8)
	}
	if c.X[1] != testBase+12 {
		t.Errorf("ra=0x%x，期望 0x%x（返回地址为下一条指令）", c.X[1], testBase+12)
	}
}

// TestWordOps 校验 RV64 的 *W 指令把 32 位结果符号扩展到 64 位。
func TestWordOps(t *testing.T) {
	c := newTestCore(t,
		0x0000051b, // addiw a0, x0, 0
		0xfff00513, // addi a0, x0, -1
		0x00a505bb, // addw a1, a0, a0
		0x40a5063b, // subw a2, a0, a0
		0x0015169b, // slliw a3, a0, 1
		0x40155713, // srai a4, a0, 1
	)
	stepN(t, c, 6)
	if c.X[10] != ^uint64(0) {
		t.Errorf("a0=0x%x，期望 0xffffffffffffffff", c.X[10])
	}
	if c.X[11] != ^uint64(1) {
		t.Errorf("addw 结果=0x%x，期望 0xfffffffffffffffe", c.X[11])
	}
	if c.X[12] != 0 {
		t.Errorf("subw 结果=0x%x，期望 0", c.X[12])
	}
	if c.X[13] != ^uint64(1) {
		t.Errorf("slliw 结果=0x%x，期望 0xfffffffffffffffe", c.X[13])
	}
	if c.X[14] != ^uint64(0) {
		t.Errorf("srai 结果=0x%x，期望 0xffffffffffffffff", c.X[14])
	}
}

// TestLoadStoreAllWidths 校验 sd/sb..ld 的宽度、符号扩展与字节序（小端）。
func TestLoadStoreAllWidths(t *testing.T) {
	c := newTestCore(t)
	base := testBase + 0x800
	c.X[10] = base
	c.X[11] = 0x8877_6655_4433_2211

	// 依次铺 7 条访存指令：sd a1,0(a0) / lb a2 / lbu a3 / lh a4 / lhu a5 /
	// lw t0 / ld t2。
	c.Bus.Store(testBase+0, 4, uint64(0x00b53023))
	c.Bus.Store(testBase+4, 4, uint64(0x00050603))
	c.Bus.Store(testBase+8, 4, uint64(0x00054683))
	c.Bus.Store(testBase+12, 4, uint64(0x00251703))
	c.Bus.Store(testBase+16, 4, uint64(0x00255783))
	c.Bus.Store(testBase+20, 4, uint64(0x00452283))
	c.Bus.Store(testBase+24, 4, uint64(0x00053383))

	stepN(t, c, 7)

	if v, _ := c.Bus.Load(base, 8); v != 0x8877_6655_4433_2211 {
		t.Errorf("sd 后内存=0x%x，期望 0x8877665544332211", v)
	}
	if c.X[12] != 0x11 {
		t.Errorf("lb a2=0x%x，期望 0x11", c.X[12])
	}
	if c.X[13] != 0x11 {
		t.Errorf("lbu a3=0x%x，期望 0x11", c.X[13])
	}
	if c.X[14] != 0x4433 {
		t.Errorf("lh a4=0x%x，期望 0x4433", c.X[14])
	}
	if c.X[15] != 0x4433 {
		t.Errorf("lhu a5=0x%x，期望 0x4433", c.X[15])
	}
	if c.X[5] != 0xffff_ffff_8877_6655 {
		t.Errorf("lw t0=0x%x，期望 0xffffffff88776655", c.X[5])
	}
	if c.X[7] != 0x8877_6655_4433_2211 {
		t.Errorf("ld t2=0x%x，期望 0x8877665544332211", c.X[7])
	}
}

// TestLoadMisalignedTraps 校验非对齐 load 投递 cause=4 且 mtval 为有效地址。
func TestLoadMisalignedTraps(t *testing.T) {
	c := newTestCore(t,
		0x00100513, // addi a0, x0, 1
		0x00052583, // lw a1, 0(a0) —— 地址 1 未按 4 字节对齐
	)
	stepN(t, c, 1)
	if err := c.Step(); err != nil {
		t.Fatalf("非对齐 load 不应产生致命错误: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseLoadAddrMisalign {
		t.Errorf("mcause=%d，期望 %d", got, isa.CauseLoadAddrMisalign)
	}
	if got := c.csrPeek(isa.CSRMtval); got != 1 {
		t.Errorf("mtval=%d，期望 1", got)
	}
}

// TestLoadOutOfRangeTraps 校验访问未映射地址投递 cause=5。
func TestLoadOutOfRangeTraps(t *testing.T) {
	c := newTestCore(t,
		0x00001537, // lui a0, 0x1 → 0x1000（未映射）
		0x00052583, // lw a1, 0(a0)
	)
	stepN(t, c, 1)
	if err := c.Step(); err != nil {
		t.Fatalf("越界 load 不应产生致命错误: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseLoadAccessFault {
		t.Errorf("mcause=%d，期望 %d", got, isa.CauseLoadAccessFault)
	}
	if got := c.csrPeek(isa.CSRMtval); got != 0x1000 {
		t.Errorf("mtval=0x%x，期望 0x1000", got)
	}
}

// TestStoreMisalignedTraps 校验非对齐 store 投递 cause=6。
func TestStoreMisalignedTraps(t *testing.T) {
	c := newTestCore(t,
		0x00200513, // addi a0, x0, 2
		0x00a52023, // sw a0, 0(a0) —— 地址 2 未按 4 字节对齐
	)
	stepN(t, c, 1)
	if err := c.Step(); err != nil {
		t.Fatalf("非对齐 store 不应产生致命错误: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseStoreAddrMisalign {
		t.Errorf("mcause=%d，期望 %d", got, isa.CauseStoreAddrMisalign)
	}
}

// TestIllegalInstruction 校验非法编码（全 0 与 D 扩展）投递 cause=2，
// 且 mtval 记录原始编码。
func TestIllegalInstruction(t *testing.T) {
	c := newTestCore(t,
		0x00000000, // 全 0：非法
		0x00003007, // fld：D 扩展不实现（assumptions A-17）
	)
	if err := c.Step(); err != nil {
		t.Fatalf("非法指令不应产生致命错误: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
		t.Errorf("全 0 的 mcause=%d，期望 2", got)
	}
	if got := c.csrPeek(isa.CSRMtval); got != 0 {
		t.Errorf("全 0 的 mtval=0x%x，期望 0", got)
	}

	// trap 后 PC 已指向 mtvec（默认 0），手动定位到 fld 处再执行一次。
	c.PC = testBase + 4
	c.NextPC = c.PC
	if err := c.Step(); err != nil {
		t.Fatalf("fld 不应产生致命错误: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
		t.Errorf("fld 的 mcause=%d，期望 2", got)
	}
	if got := c.csrPeek(isa.CSRMtval); got != 0x00003007 {
		t.Errorf("fld 的 mtval=0x%x，期望 0x00003007", got)
	}
}

// TestECallUsesPrivCause 校验 ecall 按特权级选择 cause，且 trap 后进入 M 模式。
func TestECallUsesPrivCause(t *testing.T) {
	c := newTestCore(t, 0x00000073) // ecall
	c.Priv = PrivS
	if err := c.Step(); err != nil {
		t.Fatalf("ecall 不应产生致命错误: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseEcallS {
		t.Errorf("S 模式 ecall 的 mcause=%d，期望 %d", got, isa.CauseEcallS)
	}
	if c.Priv != PrivM {
		t.Errorf("trap 后特权级=%v，期望 M", c.Priv)
	}
}

// TestToHostExit 校验 tohost 写触发退出并解析退出码。
func TestToHostExit(t *testing.T) {
	c := newTestCore(t,
		0x00000597, // auipc a1, 0 → a1 = testBase
		0x7f058593, // addi a1, a1, 0x7f0 → a1 = testToHost
		0x00100513, // addi a0, x0, 1
		0x00a5b023, // sd a0, 0(a1)
	)
	stepN(t, c, 4)
	if !c.Exited {
		t.Fatal("写 tohost 后 Exited 应为 true")
	}
	if c.ExitCode != 0 {
		t.Errorf("退出码=%d，期望 0（tohost=1 表示通过）", c.ExitCode)
	}
}

// TestRunMaxCycles 校验指令预算耗尽返回 ErrMaxCycles 而非挂死。
func TestRunMaxCycles(t *testing.T) {
	c := newTestCore(t,
		0x0000006f, // jal x0, 0 —— 原地死循环
	)
	c.Cfg.MaxCycles = 10
	code, err := c.Run()
	if err == nil {
		t.Fatalf("死循环应返回错误，实际 code=%d", code)
	}
	if err != ErrMaxCycles {
		t.Fatalf("err=%v，期望 ErrMaxCycles", err)
	}
	if c.Cycles != 10 {
		t.Errorf("cycles=%d，期望 10", c.Cycles)
	}
}
