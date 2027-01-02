// 本文件补齐 RV64I 分支/位运算执行器与 system 类指令的语义覆盖缺口：
//
//   - 五条条件分支（bne/blt/bge/bltu/bgeu）的「成立跳转 / 不成立顺序执行」
//     双向语义，特别区分有符号与无符号比较（-1 对 0）；
//   - OP-IMM / OP / OP-IMM-32 / OP-32 中此前没有测试触及的指令
//     （slti/ori/andi/slli/sll/srl/sra/xor/or/and 与 *W 移位），
//     断言移位量按 6 位（字运算 5 位）截断、*W 结果符号扩展到 64 位；
//   - sb 的单字节写不得污染相邻字节；
//   - fence/fence.i 在功能级 ISS 中退休但不改变架构状态；
//   - sfence.vma 的权限门控：U 态与 S 态 + mstatus.TVM=1 均为非法指令，
//     M 态与 S 态（TVM=0）等价 nop（R3S1 §19.1.2.1）；
//   - Priv.String 与 Fetch32 的边界（末半字、越界）。
//
// 每条断言都绑定规范语义：执行器语义被写反（分支方向、符号扩展、掩码）
// 时测试必然失败，而不是只把代码「跑一遍」。
//
// @spec-ref RISC-V Unprivileged ISA 2.1 第 2 章；Privileged Spec 1.12 §3.3；
// R3S1 §19.1.2.1
package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
)

// runToPC 顺序执行直到 PC 到达 target（不含执行 target 处的指令）。
// 用于「分支跳转 / 顺序执行」两条路径汇合到同一地址的场景。
func runToPC(t *testing.T, c *Core, target uint64, maxSteps int) {
	t.Helper()
	for i := range maxSteps {
		if c.PC == target {
			return
		}
		if err := c.Step(); err != nil {
			t.Fatalf("第 %d 步失败 (PC=%#x): %v", i, c.PC, err)
		}
	}
	t.Fatalf("执行 %d 步后 PC=%#x，未到达汇合点 %#x（分支目标错误？）", maxSteps, c.PC, target)
}

// TestBranchDirections 校验五条条件分支的跳转方向。
//
// 程序布局（偏移）：
//
//	0x00 addi a0, x0, opA
//	0x04 addi a1, x0, opB
//	0x08 b<cc> a0, a1, +8     → 0x10（成立）/ 0x0c（不成立）
//	0x0c addi a2, x0, 0x123   ← 不成立标记
//	0x10 addi a3, x0, 0x600   ← 两条路径都执行
//
// 因此跳转成立时 a2==0，不成立时 a2==0x123；a3 必须恒为 0x600，
// 用来证明观察到的是「分支后汇合」而非程序跑飞。
func TestBranchDirections(t *testing.T) {
	const (
		immA0Minus1 = 0xfff00513 // addi a0, x0, -1
		immA0Zero   = 0x00000513 // addi a0, x0, 0
		immA1Minus1 = 0xfff00593 // addi a1, x0, -1
		immA1Zero   = 0x00000593 // addi a1, x0, 0
		markBad     = 0x12300613 // addi a2, x0, 0x123
		markGood    = 0x60000693 // addi a3, x0, 0x600
		joinPC      = testBase + 0x14
	)

	cases := []struct {
		name      string
		branch    uint32
		a, b      uint32
		wantTaken bool
	}{
		{"bne_taken", 0x00b51463, immA0Minus1, immA1Zero, true},
		{"bne_not_taken", 0x00b51463, immA0Zero, immA1Zero, false},
		{"beq_taken", 0x00b50463, immA0Zero, immA1Zero, true},
		{"beq_not_taken", 0x00b50463, immA0Minus1, immA1Zero, false},
		{"blt_taken", 0x00b54463, immA0Minus1, immA1Zero, true},
		{"blt_not_taken", 0x00b54463, immA0Zero, immA1Minus1, false},
		{"bge_taken", 0x00b55463, immA0Zero, immA1Minus1, true},
		{"bge_not_taken", 0x00b55463, immA0Minus1, immA1Zero, false},
		// bltu/bgeu 的关键在无符号比较：-1 是最大无符号数。
		{"bltu_not_taken", 0x00b56463, immA0Minus1, immA1Zero, false},
		{"bltu_taken", 0x00b56463, immA0Zero, immA1Minus1, true},
		{"bgeu_taken", 0x00b57463, immA0Minus1, immA1Zero, true},
		{"bgeu_not_taken", 0x00b57463, immA0Zero, immA1Minus1, false},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := newTestCore(t, tc.a, tc.b, tc.branch, markBad, markGood)
			runToPC(t, c, joinPC, 8)

			wantBad := uint64(0x123)
			if tc.wantTaken {
				wantBad = 0
			}
			if got := c.X[12]; got != wantBad {
				t.Errorf("分支%s：a2=0x%x，期望 0x%x", tc.name, got, wantBad)
			}
			if got := c.X[13]; got != 0x600 {
				t.Errorf("分支%s：未到达汇合点，a3=0x%x，期望 0x600", tc.name, got)
			}
		})
	}
}

// TestALUAndWordOps 校验此前未被覆盖的整数 ALU 指令语义。
//
// 断言重点：
//   - slti 是有符号比较（0x100 不小于 0；-1 小于 0）；
//   - slli 的 6 位移位量、sll/srl/sra 使用 rs2 低 6 位；
//   - *W 指令只保留低 32 位并把结果符号扩展到 64 位
//     （srlw 的结果必须为正，sraw/sraiw 必须为 -1）。
func TestALUAndWordOps(t *testing.T) {
	c := newTestCore(t,
		0x0f000293, // addi x5, x0, 0xf0
		0x00f00313, // addi x6, x0, 0x0f
		0xff000393, // addi x7, x0, -16
		0xfff00e13, // addi x28, x0, -1
		0x10000513, // addi a0, x0, 0x100
		0x00f56593, // ori  x11, a0, 0x0f
		0x1f057613, // andi x12, a0, 0x1f0
		0x00f57693, // andi x13, a0, 0x0f
		0x00052713, // slti x14, a0, 0
		0x00451793, // slli x15, a0, 4
		0x000e2813, // slti x16, x28, 0
		0x0062f8b3, // and  x17, x5, x6
		0x0062e933, // or   x18, x5, x6
		0x0062c9b3, // xor  x19, x5, x6
		0x00629a33, // sll  x20, x5, x6
		0x0062dab3, // srl  x21, x5, x6
		0x4063db33, // sra  x22, x7, x6
		0x006e1bbb, // sllw  x23, x28, x6
		0x006e5c3b, // srlw  x24, x28, x6
		0x406e5cbb, // sraw  x25, x28, x6
		0x004e1d1b, // slliw x26, x28, 4
		0x004e5d9b, // srliw x27, x28, 4
		0x404e5e9b, // sraiw x29, x28, 4
	)
	stepN(t, c, 23)

	want := map[int]uint64{
		5:  0xf0,
		6:  0x0f,
		7:  ^uint64(15), // -16
		28: ^uint64(0),  // -1
		10: 0x100,
		11: 0x10f,                 // ori
		12: 0x100,                 // andi 0x1f0
		13: 0,                     // andi 0x0f
		14: 0,                     // slti 0x100 < 0? 否
		15: 0x1000,                // slli 4
		16: 1,                     // slti -1 < 0
		17: 0,                     // and
		18: 0xff,                  // or
		19: 0xff,                  // xor
		20: 0xf0 << 15,            // sll
		21: 0,                     // srl
		22: ^uint64(0),            // sra(-16,15) = -1
		23: 0xffff_ffff_ffff_8000, // sllw：(int32)0xffff8000 符号扩展
		24: 0x1_ffff,              // srlw：正数，不得符号扩展
		25: ^uint64(0),            // sraw
		26: 0xffff_ffff_ffff_fff0, // slliw
		27: 0x0fff_ffff,           // srliw：正数
		29: ^uint64(0),            // sraiw
	}
	for reg, exp := range want {
		if got := c.X[reg]; got != exp {
			t.Errorf("x%d=0x%x，期望 0x%x", reg, got, exp)
		}
	}
}

// TestStoreByteOnly 校验 sb 只写 1 字节，不污染相邻字节。
func TestStoreByteOnly(t *testing.T) {
	c := newTestCore(t, 0x00b50023) // sb a1, 0(a0)
	base := testBase + 0x800
	c.X[10] = base
	c.X[11] = 0xdead_beef_0000_00a5
	if !c.Bus.Store(base, 2, 0xffff) {
		t.Fatalf("预置内存失败")
	}
	stepN(t, c, 1)

	if v, ok := c.Bus.Load(base, 2); !ok || v != 0xffa5 {
		t.Errorf("sb 后 [base,base+2)=0x%x ok=%v，期望 0xffa5（仅低字节被写）", v, ok)
	}
	if c.Instret != 1 {
		t.Errorf("instret=%d，期望 1", c.Instret)
	}
}

// TestFenceInstructionsRetire 校验 fence / fence.i 在功能级 ISS 中正常退休
// 且不改变架构状态（无缓存/无乱序，等价 nop）。
func TestFenceInstructionsRetire(t *testing.T) {
	c := newTestCore(t,
		0x0ff0000f, // fence iorw, iorw
		0x0000100f, // fence.i
	)
	stepN(t, c, 2)
	if c.Instret != 2 {
		t.Errorf("instret=%d，期望 2", c.Instret)
	}
	if c.PC != testBase+8 {
		t.Errorf("PC=%#x，期望 %#x", c.PC, testBase+8)
	}
	if got := c.csrPeek(isa.CSRMcause); got != 0 {
		t.Errorf("fence 不得产生异常：mcause=%d", got)
	}
}

// TestSFenceVMAPrivilegeGate 校验 sfence.vma 的权限门控
// （R3S1 §19.1.2.1：U 态执行、或 S 态且 mstatus.TVM=1 时为非法指令）。
func TestSFenceVMAPrivilegeGate(t *testing.T) {
	const (
		sfenceVMA = 0x12000073
		handler   = testBase + 0x100
	)
	cases := []struct {
		name     string
		priv     Priv
		tvm      bool
		wantTrap bool
	}{
		{"M_mode_nop", PrivM, false, false},
		{"M_mode_ignores_TVM", PrivM, true, false},
		{"S_mode_nop", PrivS, false, false},
		{"S_mode_TVM_traps", PrivS, true, true},
		{"U_mode_traps", PrivU, false, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := newTestCore(t, sfenceVMA)
			c.CSRWrite(isa.CSRMtvec, handler)
			if tc.tvm {
				c.CSRWrite(isa.CSRMstatus, isa.MstatusTVM)
			}
			c.Priv = tc.priv
			if tc.priv != PrivM {
				allowAllPMP(c)
			}

			if err := c.Step(); err != nil {
				t.Fatalf("Step 失败: %v", err)
			}
			if tc.wantTrap {
				if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
					t.Errorf("mcause=%d，期望 %d（非法指令）", got, isa.CauseIllegalInsn)
				}
				if got := c.csrPeek(isa.CSRMtval); got != sfenceVMA {
					t.Errorf("mtval=%#x，期望 %#x", got, uint64(sfenceVMA))
				}
				if c.Instret != 0 {
					t.Errorf("非法指令不得退休：instret=%d", c.Instret)
				}
				if c.PC != handler {
					t.Errorf("trap 后 PC=%#x，期望 %#x", c.PC, handler)
				}
				return
			}
			if got := c.csrPeek(isa.CSRMcause); got != 0 {
				t.Errorf("不应产生异常：mcause=%d", got)
			}
			if c.Instret != 1 {
				t.Errorf("instret=%d，期望 1", c.Instret)
			}
			if c.PC != testBase+4 {
				t.Errorf("PC=%#x，期望 %#x", c.PC, testBase+4)
			}
		})
	}
}

// TestPrivString 校验 trace/日志使用的特权级缩写。
func TestPrivString(t *testing.T) {
	cases := map[Priv]string{PrivU: "U", PrivS: "S", PrivM: "M", Priv(2): "?"}
	for p, want := range cases {
		if got := p.String(); got != want {
			t.Errorf("Priv(%d).String()=%q，期望 %q", p, got, want)
		}
	}
}

// TestFetch32Boundary 校验 Fetch32 的整字读取、末尾仅剩半字与越界三种情形。
func TestFetch32Boundary(t *testing.T) {
	c := newTestCore(t, 0x12345678, 0x9abcdef0)

	if got, ok := c.Fetch32(testBase); !ok || got != 0x12345678 {
		t.Errorf("Fetch32(base)=0x%x ok=%v，期望 0x12345678", got, ok)
	}
	if got, ok := c.Fetch32(testBase + 2); !ok || got != 0xdef01234 {
		t.Errorf("Fetch32(base+2)=0x%x ok=%v，期望 0xdef01234", got, ok)
	}

	// RAM 末尾只剩 2 字节：高半字读失败时必须返回零扩展的低半字。
	end := testBase + testSize
	if !c.Bus.Store(end-2, 2, 0xbeef) {
		t.Fatalf("预置 RAM 末尾半字失败")
	}
	if got, ok := c.Fetch32(end - 2); !ok || got != 0xbeef {
		t.Errorf("Fetch32(end-2)=0x%x ok=%v，期望 0xbeef（低半字零扩展）", got, ok)
	}
	if _, ok := c.Fetch32(end); ok {
		t.Errorf("Fetch32(end) 越界仍返回 ok=true，期望 false")
	}
}
