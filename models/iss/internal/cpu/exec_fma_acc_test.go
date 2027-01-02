// th.fma.acc.{s,d,h} 的 ISS 单测（A-232）。
//
// 判据：
//   1) 三条编码逐条可译码（fmt=11 保留值不可译码），操作数字段正确；
//   2) 对 S/D/H 的确定性语料 + 伪随机语料，th.fma.acc 与 fmadd **结果和
//      fflags 逐位一致**（提示不改变任何架构状态）；
//   3) rm=101/110 保留值与 fadd/fmadd 同一判据（cause 2、mtval=编码）。
//
// @spec-ref spec/ip/isa.md §2.17；spec/design/assumptions.md#A-232
package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
)

// fmaAccInsn 编码 th.fma.acc：CUSTOM-2 (0x5b) + fmt[26:25] + R4 布局。
func fmaAccInsn(fmtField, rs3, rs2, rs1 uint32, round uint8, rd uint32) uint32 {
	return fmaInsn(0x5b, fmtField, rs3, rs2, rs1, round, rd)
}

// TestFmaAccDecode 校验三档格式的译码字段与保留 fmt=11。
func TestFmaAccDecode(t *testing.T) {
	cases := []struct {
		name string
		fmtField uint32
	}{
		{"th.fma.acc.s", 0},
		{"th.fma.acc.d", 1},
		{"th.fma.acc.h", 2},
	}
	for _, tc := range cases {
		enc := fmaAccInsn(tc.fmtField, 12, 11, 10, rmRNE, 5)
		e, in, ok := isa.Decode(enc)
		if !ok || e.Name != tc.name {
			t.Fatalf("%s 译码失败：ok=%v name=%v", tc.name, ok, e)
		}
		if in.Rd != 5 || in.Rs1 != 10 || in.Rs2 != 11 || in.Rs3 != 12 || in.Rm != rmRNE {
			t.Fatalf("%s 字段错：rd=%d rs1=%d rs2=%d rs3=%d rm=%d",
				tc.name, in.Rd, in.Rs1, in.Rs2, in.Rs3, in.Rm)
		}
	}
	// fmt=11 保留：不得被任何条目吞掉。
	if e, _, ok := isa.Decode(fmaAccInsn(3, 12, 11, 10, rmRNE, 5)); ok {
		t.Fatalf("fmt=11 不应译码，实际命中 %s", e.Name)
	}
}

// runFmaOne 在独立 core 上执行一条 FMA（fmadd 或 th.fma.acc），返回结果与 fflags。
func runFmaOne(t *testing.T, name string, enc uint32, f *fpFmt,
	a, b, c uint64) (uint64, uint64) {
	t.Helper()
	core := newTestCore(t, word(t, name, enc))
	enableFS(core)
	core.F[1] = f.box(a)
	core.F[2] = f.box(b)
	core.F[3] = f.box(c)
	stepN(t, core, 1)
	return core.F[4], fpFlags(core)
}

// checkFmaAcc 对同一条操作数比较 fmadd 与 th.fma.acc。
func checkFmaAcc(t *testing.T, label string, fmtField uint32, f *fpFmt,
	fmaddOpcode uint32, fmaddName, accName string, rm uint8,
	a, b, c uint64) {
	t.Helper()
	want, wantFl := runFmaOne(t, fmaddName,
		fmaInsn(fmaddOpcode, fmtField, 3, 2, 1, rm, 4), f, a, b, c)
	got, gotFl := runFmaOne(t, accName,
		fmaAccInsn(fmtField, 3, 2, 1, rm, 4), f, a, b, c)
	if got != want {
		t.Fatalf("%s: 结果 %#x != fmadd %#x (a=%#x b=%#x c=%#x rm=%d)",
			label, got, want, a, b, c, rm)
	}
	if gotFl != wantFl {
		t.Fatalf("%s: fflags %#x != fmadd %#x (a=%#x b=%#x c=%#x rm=%d)",
			label, gotFl, wantFl, a, b, c, rm)
	}
}

// TestFmaAccMatchesFmadd 覆盖特殊值、各 rm 与伪随机语料。
func TestFmaAccMatchesFmadd(t *testing.T) {
	specialsS := []uint64{
		0x3FC0_0000, // 1.5
		0x4000_0000, // 2.0
		0x3E80_0000, // 0.25
		0x7F80_0000, // +Inf
		0xFF80_0000, // -Inf
		0x7FC0_0000, // qNaN
		0x7F80_0001, // sNaN
		0x0000_0000, // +0
		0x8000_0000, // -0
		0x0000_0001, // 最小次正规
		0x7F7F_FFFF, // 最大规格化
		0x3F80_0001, // 1+2^-23
		0xBF80_0000, // -1
	}
	rmSet := []uint8{rmRNE, rmRTZ, rmRDN, rmRUP, rmRMM}
	// 确定性组合（含负数/特殊值），每个 rm 都过一遍。
	for _, rm := range rmSet {
		for i, a := range specialsS {
			b := specialsS[(i+3)%len(specialsS)]
			c := specialsS[(i+7)%len(specialsS)]
			checkFmaAcc(t, "spec.s", 0, fmtS, 0x43, "fmadd.s", "th.fma.acc.s",
				rm, a, b, c)
		}
	}

	// 伪随机（固定种子）：S 2000 组、D 800 组、H 800 组。随机位型天然覆盖
	// NaN/Inf/次正规与舍入边界；两边必须逐位一致。
	seed := uint64(0x9E3779B97F4A7C15)
	next := func() uint64 {
		seed ^= seed << 13
		seed ^= seed >> 7
		seed ^= seed << 17
		return seed
	}
	for i := 0; i < 2000; i++ {
		a := uint64(uint32(next()))
		b := uint64(uint32(next()))
		c := uint64(uint32(next()))
		rm := rmSet[int(next()%uint64(len(rmSet)))]
		checkFmaAcc(t, "rand.s", 0, fmtS, 0x43, "fmadd.s", "th.fma.acc.s",
			rm, a, b, c)
	}
	for i := 0; i < 800; i++ {
		a := next()
		b := next()
		c := next()
		rm := rmSet[int(next()%uint64(len(rmSet)))]
		checkFmaAcc(t, "rand.d", 1, fmtD, 0x43, "fmadd.d", "th.fma.acc.d",
			rm, a, b, c)
	}
	for i := 0; i < 800; i++ {
		a := next() & 0xFFFF
		b := next() & 0xFFFF
		c := next() & 0xFFFF
		rm := rmSet[int(next()%uint64(len(rmSet)))]
		checkFmaAcc(t, "rand.h", 2, fmtH, 0x43, "fmadd.h", "th.fma.acc.h",
			rm, a, b, c)
	}
}

// TestFmaAccIllegalRm 校验保留 rm（101/110）按 F 扩展同一判据 trap。
func TestFmaAccIllegalRm(t *testing.T) {
	for _, rm := range []uint8{5, 6} {
		c := newTestCore(t, fmaAccInsn(0, 3, 2, 1, rm, 4))
		enableFS(c)
		c.F[1] = fmtS.box(0x3FC0_0000)
		c.F[2] = fmtS.box(0x4000_0000)
		c.F[3] = fmtS.box(0x3E80_0000)
		if err := c.Step(); err != nil {
			t.Fatalf("rm=%d Step 失败: %v", rm, err)
		}
		if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
			t.Fatalf("rm=%d mcause=%d，期望 %d", rm, got, isa.CauseIllegalInsn)
		}
		if got := c.F[4]; got != 0 {
			t.Fatalf("rm=%d 非法 RM 不得写回：f4=%#x", rm, got)
		}
	}
}
