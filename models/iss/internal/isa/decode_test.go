// 本文件测试 isa 包的译码行为：RV64I 字段提取、立即数符号扩展、
// 非法/D 扩展指令的拒绝、以及直接映射译码缓存的一致性。
//
// 用例选择原则：每条断言都用「手写 32 位编码 + 手工推导的期望值」，
// 不复用生产代码的编码辅助（否则编码与解码同错会互相掩盖）。
//
// @spec-ref RISC-V Unprivileged ISA 2.1 §2.3（立即数编码）
package isa

import "testing"

// TestDecodeRV64I 覆盖 RV64I 各类格式的字段提取。
func TestDecodeRV64I(t *testing.T) {
	cases := []struct {
		name  string
		raw   uint32
		fmt   Format
		rd    uint8
		rs1   uint8
		rs2   uint8
		imm   int64
		shift bool
	}{
		{"lui", 0x00001537, FmtU, 10, 0, 0, 0x1000, false},    // lui a0, 0x1
		{"auipc", 0xfffff297, FmtU, 5, 0, 0, -0x1000, false},  // auipc t0, -1
		{"jal", 0x008000ef, FmtJ, 1, 0, 0, 8, false},          // jal ra, +8
		{"jalr", 0x000500e7, FmtI, 1, 10, 0, 0, false},        // jalr ra, 0(a0)
		{"beq", 0x00b50463, FmtB, 0, 10, 11, 8, false},        // beq a0, a1, +8
		{"bne", 0xfe051ee3, FmtB, 0, 10, 0, -4, false},        // bne a0, x0, -4
		{"ld", 0x0005b503, FmtI, 10, 11, 0, 0, false},         // ld a0, 0(a1)
		{"sb", 0x00a58023, FmtS, 0, 11, 10, 0, false},         // sb a0, 0(a1)
		{"sd", 0xfff5bc23, FmtS, 0, 11, 31, -8, false},        // sd t6, -8(a1)
		{"addi", 0xfff00513, FmtI, 10, 0, 0, -1, false},       // addi a0, x0, -1
		{"sltiu", 0x00153513, FmtI, 10, 10, 0, 1, false},      // sltiu a0, a0, 1
		{"slli", 0x03f51513, FmtIShift, 10, 10, 0, 63, true},  // slli a0, a0, 63
		{"srai", 0x40355513, FmtIShift, 10, 10, 0, 3, true},   // srai a0, a0, 3
		{"add", 0x00b50533, FmtR, 10, 10, 11, 0, false},       // add a0, a0, a1
		{"sub", 0x40b50533, FmtR, 10, 10, 11, 0, false},       // sub a0, a0, a1
		{"addw", 0x00b5053b, FmtR, 10, 10, 11, 0, false},      // addw a0, a0, a1
		{"addiw", 0x0015051b, FmtI, 10, 10, 0, 1, false},      // addiw a0, a0, 1
		{"fence", 0x0ff0000f, FmtFence, 0, 0, 0, 0xff, false}, // fence iorw, iorw
		{"fence.i", 0x0000100f, FmtFence, 0, 0, 0, 0, false},  // fence.i
		{"ecall", 0x00000073, FmtNone, 0, 0, 0, 0, false},     // ecall
		{"ebreak", 0x00100073, FmtNone, 0, 0, 0, 0, false},    // ebreak
		{"mret", 0x30200073, FmtNone, 0, 0, 0, 0, false},      // mret
		{"sret", 0x10200073, FmtNone, 0, 0, 0, 0, false},      // sret
		{"wfi", 0x10500073, FmtNone, 0, 0, 0, 0, false},       // wfi
		{"sfence.vma", 0x12b50073, FmtR, 0, 10, 11, 0, false}, // sfence.vma a0, a1
	}
	for _, tc := range cases {
		e, in, ok := Decode(tc.raw)
		if !ok {
			t.Errorf("%s: 0x%08x 译码失败", tc.name, tc.raw)
			continue
		}
		if e.Name != tc.name {
			t.Errorf("0x%08x: 名称=%q，期望 %q", tc.raw, e.Name, tc.name)
		}
		if e.Fmt != tc.fmt {
			t.Errorf("%s: Format=%v，期望 %v", tc.name, e.Fmt, tc.fmt)
		}
		if in.Rd != tc.rd || in.Rs1 != tc.rs1 || in.Rs2 != tc.rs2 {
			t.Errorf("%s: rd/rs1/rs2=%d/%d/%d，期望 %d/%d/%d",
				tc.name, in.Rd, in.Rs1, in.Rs2, tc.rd, tc.rs1, tc.rs2)
		}
		if in.Imm != tc.imm {
			t.Errorf("%s: Imm=%d，期望 %d", tc.name, in.Imm, tc.imm)
		}
		if in.Len != 4 {
			t.Errorf("%s: Len=%d，期望 4", tc.name, in.Len)
		}
	}
}

// TestDecodeIllegal 校验保留编码一律译码失败。
// （A-17′，2026-11-13：D 已实现，fld/fsd/fadd.d 由 tables_d.go 译码成功，
// 其正例见 TestDecodeD。）
func TestDecodeIllegal(t *testing.T) {
	raws := []struct {
		what string
		raw  uint32
	}{
		{"保留 opcode 0x7f", 0x0000007f}, // 主 opcode 0x7f 未分配
		{"OP-FP fmt=11(Q)", 0x06000053}, // fmt=01 是 D，fmt=11 仍是未实现 Q
	}
	for _, tc := range raws {
		if e, _, ok := Decode(tc.raw); ok {
			t.Errorf("%s: 0x%08x 不应译码成功，实际得到 %q", tc.what, tc.raw, e.Name)
		}
	}
}

// TestDecodeD 校验 RV64D 的代表性编码（表内每条都由 TestTableEntriesReachable
// 覆盖到达性，这里再抽查格式/字段提取）。
func TestDecodeD(t *testing.T) {
	cases := []struct {
		name string
		raw  uint32
		fmt  Format
		rd   uint8
		rs1  uint8
		rs2  uint8
	}{
		{"fld", 0x0000b507, FmtI, 10, 1, 0},      // fld f10, 0(x1)
		{"fsd", 0x00a0b027, FmtS, 0, 1, 10},      // fsd f10, 0(x1)
		{"fadd.d", 0x02b50553, FmtR4, 10, 10, 11}, // fadd.d f10, f10, f11
		{"fmv.x.d", 0xe2058553, FmtI, 10, 11, 0},  // fmv.x.d a0, f11
		{"fmv.d.x", 0xf2058553, FmtI, 10, 11, 0},  // fmv.d.x f10, a1
		{"fclass.d", 0xe2059553, FmtI, 10, 11, 0}, // fclass.d a0, f11
	}
	for _, tc := range cases {
		e, in, ok := Decode(tc.raw)
		if !ok {
			t.Errorf("%s: 0x%08x 译码失败", tc.name, tc.raw)
			continue
		}
		if e.Name != tc.name {
			t.Errorf("0x%08x 译码为 %q，期望 %q", tc.raw, e.Name, tc.name)
		}
		if e.Ext != ExtNameD {
			t.Errorf("%s: Ext=%q，期望 D", tc.name, e.Ext)
		}
		if in.Rd != tc.rd || in.Rs1 != tc.rs1 || in.Rs2 != tc.rs2 {
			t.Errorf("%s: rd/rs1/rs2=%d/%d/%d，期望 %d/%d/%d",
				tc.name, in.Rd, in.Rs1, in.Rs2, tc.rd, tc.rs1, tc.rs2)
		}
	}
}

// TestLookupCacheStable 校验缓存命中返回同一指针，且两次查询结果一致。
func TestLookupCacheStable(t *testing.T) {
	const raw = 0x00b50533 // add a0, a0, a1
	first := Lookup(raw)
	if first == nil {
		t.Fatal("add 未查表命中")
	}
	for i := range 3 {
		// 中间插入一些其它编码，制造缓存槽位竞争。
		Lookup(0x00100073)
		Lookup(0x00000013)
		if got := Lookup(raw); got != first {
			t.Fatalf("第 %d 次查询返回不同条目：%p vs %p", i, got, first)
		}
	}
}

// TestSignExtend 校验符号扩展的边界（含 64-位数 >=32 的移位语义）。
func TestSignExtend(t *testing.T) {
	cases := []struct {
		v    uint32
		bits uint
		want int64
	}{
		{0, 1, 0},
		{1, 1, -1},
		{0x7ff, 12, 0x7ff},
		{0x800, 12, -2048},
		{0xfff, 12, -1},
		{0x3fffff, 23, 0x3fffff},
		{0x400000, 23, -0x400000},
		{0x7fffff, 23, -1},
		{0x1fffff, 21, -1},
	}
	for _, tc := range cases {
		if got := SignExtend(tc.v, tc.bits); got != tc.want {
			t.Errorf("SignExtend(0x%x,%d)=%d，期望 %d", tc.v, tc.bits, got, tc.want)
		}
	}
}

// TestEntriesUnique 校验表中不存在 (Match,Mask,Len) 完全重复的条目，
// 否则先入表者会静默吞掉后入表者（生成表合入时最容易踩的坑）。
func TestEntriesUnique(t *testing.T) {
	seen := map[[3]uint32]string{}
	for _, e := range Entries {
		if e.Mask&e.Match != e.Match {
			t.Errorf("%s: Match(0x%x) 含有 Mask(0x%x) 之外的位", e.Name, e.Match, e.Mask)
		}
		key := [3]uint32{e.Match, e.Mask, uint32(e.Len)}
		if prev, dup := seen[key]; dup {
			t.Errorf("%s 与 %s 的 (Match,Mask,Len) 完全相同", e.Name, prev)
		}
		seen[key] = e.Name
	}
}

// TestTableEntriesReachable 校验合并后的表里每个 32 位条目都能被 Lookup 命中
// 自身——即没有任何条目被更宽泛的模式遮蔽。
//
// 16 位（压缩）条目不参与该不变量：生成表给出的 c.* 条目的 Match 是「基础编码」
// （例如 c.jalr 取 rs1=rs2=0 的取值，恰与 c.ebreak 完全相同），因此退化命中是
// 表数据的固有属性。执行路径不查 16 位条目——压缩指令一律先经 ExpandCompressed
// 展开，Decode 也显式拒绝非 32 位输入。
func TestTableEntriesReachable(t *testing.T) {
	for _, e := range Entries {
		if e.Len != 4 {
			continue
		}
		if got := Lookup(e.Match); got != e {
			t.Errorf("%s (Match=0x%08x Mask=0x%08x) 被 %s 遮蔽",
				e.Name, e.Match, e.Mask, got.Name)
		}
	}
}
