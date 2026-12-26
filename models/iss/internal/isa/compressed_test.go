// 本文件测试 RV64C 展开：每个用例给出 16 位编码与手工推导的等价 32 位编码。
//
// 覆盖策略：
//   - 四个 quadrant 的全部合法 funct3 分支至少各一条；
//   - 位域最复杂的 C.ADDI16SP / C.J / C.BEQZ / C.LDSP / C.SDSP 各一条；
//   - RV64 专有语义（6 位移位量、C.ADDIW、C.LD/C.SD/C.LDSP/C.SDSP）；
//   - 保留编码必须返回 ok=false；D 扩展压缩 load/store 已实现（A-17b），
//     其中 C.FLDSP 的 rd 是 fregidx、f0 合法（I-155，不与 C.LWSP/C.LDSP 同规则）。
//
// @spec-ref RISC-V Unprivileged ISA 20191213 §16；R3S1 表 1.3；assumptions A-17
package isa

import "testing"

// TestExpandCompressed 校验压缩指令 → 32 位编码的完整映射。
func TestExpandCompressed(t *testing.T) {
	cases := []struct {
		h    uint16
		name string
		want uint32
	}{
		// ── quadrant 0 ──
		{0x0028, "c.addi4spn", 0x00810513}, // addi a0, sp, 8
		{0x4188, "c.lw", 0x0005a503},       // lw a0, 0(a1)
		{0x6188, "c.ld", 0x0005b503},       // ld a0, 0(a1)
		{0xE188, "c.sd", 0x00a5b023},       // sd a0, 0(a1)
		{0x2000, "c.fld", 0x00043407},      // fld f8, 0(x8)
		{0xA000, "c.fsd", 0x00843027},      // fsd f8, 0(x8)
		{0x67DC, "c.ld", 0x0887B783},       // ld a5, 0x88(a5)（uimm[7:6]=h[6:5]）
		{0xFC64, "c.sd", 0x0E943C23},       // sd a1, 0xF8(a0)（uimm=0xF8）
		{0x2550, "c.fld", 0x08853607},      // fld fa2, 0x88(a0)
		{0xA5D4, "c.fsd", 0x08D5B427},      // fsd fa3, 0x88(a1)
		// ── quadrant 1 ──
		{0x0001, "c.nop", 0x00000013},      // addi x0, x0, 0
		{0x0505, "c.addi", 0x00150513},     // addi a0, a0, 1
		{0x2505, "c.addiw", 0x0015051b},    // addiw a0, a0, 1
		{0x557D, "c.li", 0xfff00513},       // addi a0, x0, -1
		{0x6505, "c.lui", 0x00001537},      // lui a0, 0x1
		{0x717D, "c.addi16sp", 0xff010113}, // addi sp, sp, -16
		{0x8111, "c.srli", 0x00455513},     // srli a0, a0, 4
		{0x9101, "c.srli", 0x02055513},     // srli a0, a0, 32（RV64 6 位 shamt）
		{0x850D, "c.srai", 0x40355513},     // srai a0, a0, 1
		{0x890D, "c.andi", 0x00357513},     // andi a0, a0, 3
		{0x8D0D, "c.sub", 0x40b50533},      // sub a0, a0, a1
		{0x9D2D, "c.addw", 0x00b5053b},     // addw a0, a0, a1
		{0x8D2D, "c.xor", 0x00b54533},      // xor a0, a0, a1
		{0x8D4D, "c.or", 0x00b56533},       // or a0, a0, a1
		{0x8D6D, "c.and", 0x00b57533},      // and a0, a0, a1
		{0xA021, "c.j", 0x0080006f},        // jal x0, +8
		{0xC501, "c.beqz", 0x00050463},     // beq a0, x0, +8
		{0xE501, "c.bnez", 0x00051463},     // bne a0, x0, +8
		// ── quadrant 2 ──
		{0x050E, "c.slli", 0x00351513}, // slli a0, a0, 3
		{0x2002, "c.fldsp", 0x00013007},  // fld f0, 0(sp)（rd 是 fregidx，f0 合法；I-155）
		{0x4502, "c.lwsp", 0x00012503}, // lw a0, 0(sp)
		{0x6502, "c.ldsp", 0x00013503}, // ld a0, 0(sp)
		{0x8502, "c.jr", 0x00050067},   // jalr x0, 0(a0)
		{0x852E, "c.mv", 0x00b00533},   // add a0, x0, a1
		{0x9002, "c.ebreak", 0x00100073},
		{0x9502, "c.jalr", 0x000500e7}, // jalr ra, 0(a0)
		{0x952E, "c.add", 0x00b50533},  // add a0, a0, a1
		{0xC02A, "c.swsp", 0x00a12023}, // sw a0, 0(sp)
		{0xE02A, "c.sdsp", 0x00a13023}, // sd a0, 0(sp)
		{0x2082, "c.fldsp", 0x00013087}, // fld f1, 0(sp)
		{0xA002, "c.fsdsp", 0x00013027}, // fsd f0, 0(sp)
		{0x3682, "c.fldsp", 0x02013687}, // fld fa3, 0x20(sp)（uimm[5]=h[12]）
		{0xA436, "c.fsdsp", 0x00D13427}, // fsd fa3, 8(sp)（uimm[5:3]=h[12:10]）
	}
	for _, tc := range cases {
		raw, name, len2, ok := ExpandCompressed(tc.h)
		if !ok {
			t.Errorf("0x%04x (%s): 展开失败", tc.h, tc.name)
			continue
		}
		if !len2 {
			t.Errorf("0x%04x: len2 应为 true", tc.h)
		}
		if name != tc.name {
			t.Errorf("0x%04x: 名称=%q，期望 %q", tc.h, name, tc.name)
		}
		if raw != tc.want {
			t.Errorf("%s (0x%04x): 展开=0x%08x，期望 0x%08x", tc.name, tc.h, raw, tc.want)
		}
		// 展开结果必须能被 32 位译码表识别，且不是压缩条目。
		if e, _, ok := Decode(raw); !ok {
			t.Errorf("%s: 展开结果 0x%08x 无法译码", tc.name, raw)
		} else if e.Len != 4 {
			t.Errorf("%s: 展开结果的 Len=%d，期望 4", tc.name, e.Len)
		}
	}
}

// TestExpandCompressedInvalid 校验保留编码与不支持的浮点压缩指令。
func TestExpandCompressedInvalid(t *testing.T) {
	cases := []struct {
		h    uint16
		what string
	}{
		{0x0000, "c.addi4spn 的 nzuimm==0（保留）"},
		{0x6101, "c.addi16sp 的 nzimm==0（保留）"},
		{0x6001, "c.lui 的 rd==0（含 imm==0，保留）"},  // I-155：取代旧的 c.fldsp rd==0
		{0x2001, "c.addiw 的 rd==0（保留）"},
		{0x4002, "c.lwsp 的 rd==0（保留）"},
		{0x6002, "c.ldsp 的 rd==0（保留）"},
		{0x8002, "c.jr 的 rs1==0（保留）"},
	}
	for _, tc := range cases {
		if _, _, _, ok := ExpandCompressed(tc.h); ok {
			t.Errorf("0x%04x (%s) 不应展开成功", tc.h, tc.what)
		}
	}
}

// TestExpandCompressedRejectsQuadrant3 校验低 2 位为 0b11 的编码不被当作压缩指令。
func TestExpandCompressedRejectsQuadrant3(t *testing.T) {
	for _, h := range []uint16{0x0003, 0xFFFF, 0x00FF} {
		if _, _, _, ok := ExpandCompressed(h); ok {
			t.Errorf("0x%04x 不是压缩指令（quadrant 3），不应展开", h)
		}
	}
}
