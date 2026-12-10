// 本文件测试向量状态层：vtype 解析/编码、VLMAX 与 EMUL、寄存器文件元素读写、
// 掩码位读写、Attach 幂等性，并提供全部 RVV 测试共用的编码辅助函数。
//
// 编码辅助按 riscv-opcodes 的字段布局手工拼装（与 tables_gen.go 一致）；
// TestVecDecodeSanity 逐条校验拼装结果确实译码成期望的指令名，避免测试
// 「自己编了一套错的机器码」而误判执行器。
//
// @spec-ref RVV 1.0 §4.2（vtype）、§4.4（寄存器分组）、§11.2（掩码寄存器）
package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
)

// ── 编码辅助 ──────────────────────────────────────────────────────

// OP-V / OP-VE 的 funct3 取值（§11 表）。
const (
	vecF3IVV uint32 = 0 // OPIVV：向量-向量整型
	vecF3MVV uint32 = 2 // OPMVV：向量-向量乘/归约
	vecF3IVI uint32 = 3 // OPIVI：向量-立即数
	vecF3IVX uint32 = 4 // OPIVX：向量-标量整型
	vecF3MVX uint32 = 6 // OPMVX：向量-标量乘
)

// encVec 拼装一条 OP-V 指令（opcode 0x57）。
func encVec(funct6, vm, vs2, vs1, funct3, vd uint32) uint32 {
	return funct6<<26 | vm<<25 | vs2<<20 | vs1<<15 | funct3<<12 | vd<<7 | 0x57
}

// encVecLoad 拼装一条向量 load（opcode 0x07）。lumop 落在 bits 24:20；
// vm 是掩码位（1=未屏蔽，0=使用 v0 掩码）。
func encVecLoad(funct3, vd, rs1, lumop, vm uint32) uint32 {
	return lumop<<20 | vm<<25 | rs1<<15 | funct3<<12 | vd<<7 | 0x07
}

// encVecStore 拼装一条向量 store（opcode 0x27），vm 语义同 encVecLoad。
func encVecStore(funct3, vs3, rs1, sumop, vm uint32) uint32 {
	return sumop<<20 | vm<<25 | rs1<<15 | funct3<<12 | vs3<<7 | 0x27
}

// encVecSetVli 拼装 vsetvli rd, rs1, vtypei。
func encVecSetVli(rd, rs1, vtypei uint32) uint32 {
	return (vtypei&0x7ff)<<20 | (rs1&0x1f)<<15 | 7<<12 | (rd&0x1f)<<7 | 0x57
}

// encVecSetIvli 拼装 vsetivli rd, uimm5, vtypei。
func encVecSetIvli(rd, uimm, vtypei uint32) uint32 {
	return 0xc0000000 | (vtypei&0x3ff)<<20 | (uimm&0x1f)<<15 | 7<<12 | (rd&0x1f)<<7 | 0x57
}

// encVecSetVl 拼装 vsetvl rd, rs1, rs2。
func encVecSetVl(rd, rs1, rs2 uint32) uint32 {
	return 0x80000000 | (rs2&0x1f)<<20 | (rs1&0x1f)<<15 | 7<<12 | (rd&0x1f)<<7 | 0x57
}

// vtEnc 拼装 vtypei：sew∈{8,16,32,64}，lmul∈{1,2,4,8,-2,-4,-8}。
func vtEnc(sew uint, lmul int, vta, vma bool) uint32 {
	var v uint32
	switch sew {
	case 16:
		v |= 1 << 3
	case 32:
		v |= 2 << 3
	case 64:
		v |= 3 << 3
	}
	switch {
	case lmul >= 8:
		v |= 3
	case lmul >= 4:
		v |= 2
	case lmul >= 2:
		v |= 1
	case lmul == -2:
		v |= 7
	case lmul == -4:
		v |= 6
	case lmul == -8:
		v |= 5
	}
	if vta {
		v |= 1 << 6
	}
	if vma {
		v |= 1 << 7
	}
	return v
}

// vecConfig 直接把 vtype/vl 落到状态（等价于已执行 vsetvli），
// 让只关心算术/访存语义的用例不必先跑配置指令。
func vecConfig(c *Core, sew uint, lmul int, vta, vma bool, vl uint64) {
	c.V.VTYPE = uint64(vtEnc(sew, lmul, vta, vma))
	c.V.VL = vl
	c.V.VStart = 0
	AttachVec(c)
}

// ── vtype 解析 ────────────────────────────────────────────────────

// TestVecVTypeParse 覆盖合法与非法 vtype 组合。
func TestVecVTypeParse(t *testing.T) {
	const vlen = 128
	legal := []struct {
		name  string
		v     uint64
		sew   uint
		lmul  int
		vlmax uint64
	}{
		{"e8,m1", uint64(vtEnc(8, 1, false, false)), 8, 1, 16},
		{"e8,m8", uint64(vtEnc(8, 8, false, false)), 8, 8, 128},
		{"e32,m1", uint64(vtEnc(32, 1, false, false)), 32, 1, 4},
		{"e64,m2", uint64(vtEnc(64, 2, false, false)), 64, 2, 4},
		{"e8,mf8", uint64(vtEnc(8, -8, false, false)), 8, -8, 2},
		{"e64,mf2", uint64(vtEnc(64, -2, false, false)), 64, -2, 1},
	}
	for _, tc := range legal {
		vt := ParseVType(tc.v, vlen)
		if vt.Vill {
			t.Fatalf("%s: 误判为 vill (vtype=0x%x)", tc.name, tc.v)
		}
		if vt.SEW != tc.sew || vt.LMUL != tc.lmul {
			t.Errorf("%s: SEW=%d LMUL=%d，期望 SEW=%d LMUL=%d", tc.name, vt.SEW, vt.LMUL, tc.sew, tc.lmul)
		}
		if got := vt.VLMAX(vlen); got != tc.vlmax {
			t.Errorf("%s: VLMAX=%d，期望 %d", tc.name, got, tc.vlmax)
		}
	}

	illegal := []struct {
		name string
		v    uint64
	}{
		{"vsew=4（SEW=128 超过 ELEN=64）", 4 << 3},
		{"vsew=7", 7 << 3},
		{"vlmul=4（保留编码）", 4},
		{"保留位 bit8 置位", 1 << 8},
		{"vill 已置位", 1 << 63},
		{"e64,mf4（VLMAX=0）", uint64(vtEnc(64, -4, false, false))},
		{"e64,mf8（VLMAX=0）", uint64(vtEnc(64, -8, false, false))},
	}
	for _, tc := range illegal {
		if vt := ParseVType(tc.v, vlen); !vt.Vill {
			t.Errorf("%s (vtype=0x%x)：应判为 vill", tc.name, tc.v)
		}
	}
}

// TestVecVTypeEncode 校验解析→编码的往返一致性，以及 vill 的编码。
func TestVecVTypeEncode(t *testing.T) {
	for _, v := range []uint64{
		uint64(vtEnc(8, 1, false, false)),
		uint64(vtEnc(16, 4, true, false)),
		uint64(vtEnc(32, -2, false, true)),
		uint64(vtEnc(64, 8, true, true)),
	} {
		vt := ParseVType(v, 128)
		if got := vt.Encode(); got != v {
			t.Errorf("vtype=0x%x 往返后为 0x%x", v, got)
		}
	}
	vt := ParseVType(1<<8, 128)
	if !vt.Vill || vt.Encode() != 1<<63 {
		t.Errorf("vill 编码错误：Vill=%v Encode=0x%x", vt.Vill, vt.Encode())
	}
}

// TestVecVTypeVLMAX 覆盖分割/整数 LMUL 的 VLMAX 计算边界。
func TestVecVTypeVLMAX(t *testing.T) {
	cases := []struct {
		vtypei uint32
		want   uint64
	}{
		{vtEnc(8, 1, false, false), 16},
		{vtEnc(8, 2, false, false), 32},
		{vtEnc(16, 4, false, false), 32},
		{vtEnc(32, 8, false, false), 32},
		{vtEnc(64, 1, false, false), 2},
		{vtEnc(8, -2, false, false), 8},
		{vtEnc(8, -4, false, false), 4},
		{vtEnc(8, -8, false, false), 2},
		{vtEnc(64, -2, false, false), 1},
	}
	for _, tc := range cases {
		vt := ParseVType(uint64(tc.vtypei), 128)
		if got := vt.VLMAX(128); got != tc.want {
			t.Errorf("vtype=0x%x: VLMAX=%d，期望 %d", tc.vtypei, got, tc.want)
		}
	}
}

// ── 寄存器文件 ────────────────────────────────────────────────────

// TestVecElemReadWrite 覆盖各 SEW / LMUL 下元素读写，含跨 limb 与跨寄存器。
func TestVecElemReadWrite(t *testing.T) {
	c := newTestCore(t)
	if f := AttachVec(c); f.VLEN() != 128 {
		t.Fatalf("VLEN=%d，期望 128", f.VLEN())
	}
	// 同一实例：重复 Attach 不重置寄存器文件。
	vecConfig(c, 16, 1, true, true, 8)
	c.VecWriteElem(3, 0, 0xdead)
	if AttachVec(c) != vecStateOf(c) {
		t.Fatal("AttachVec 应为幂等")
	}
	if got := c.VecReadElem(3, 0); got != 0xdead {
		t.Fatalf("重复 Attach 后元素丢失：0x%x", got)
	}

	cases := []struct {
		sew  uint
		lmul int
		reg  uint8
		idx  uint64
		val  uint64
	}{
		{8, 1, 1, 3, 0xab},
		{8, 8, 8, 100, 0x5a},  // 元素跨到第 7 个寄存器（100*8=800 bit → v8+6）
		{16, 2, 2, 9, 0xbeef}, // 9*16=144 bit → v3 内偏移 16
		{32, 1, 5, 3, 0xcafebabe},
		{64, 2, 4, 3, 0x0123456789abcdef}, // 3*64=192 bit → v5 内偏移 0... 组内第三个寄存器
		{64, 1, 6, 1, 0xffffffffffffffff}, // 跨 limb（bit 64）
	}
	for _, tc := range cases {
		vecConfig(c, tc.sew, tc.lmul, true, true, 128)
		c.VecWriteElem(tc.reg, tc.idx, tc.val)
		mask := elemMask(tc.sew)
		if got := c.VecReadElem(tc.reg, tc.idx); got != tc.val&mask {
			t.Errorf("sew=%d lmul=%d v%d[%d]=0x%x，期望 0x%x", tc.sew, tc.lmul, tc.reg, tc.idx, got, tc.val&mask)
		}
		// 相邻元素不应被污染：写 0 后读回 0。
		c.VecWriteElem(tc.reg, tc.idx+1, 0)
		if got := c.VecReadElem(tc.reg, tc.idx+1); got != 0 {
			t.Errorf("sew=%d: 相邻元素未清零（0x%x）", tc.sew, got)
		}
	}
}

// TestVecMaskBits 校验掩码寄存器 v0 的按位读写。
func TestVecMaskBits(t *testing.T) {
	c := newTestCore(t)
	vecConfig(c, 8, 1, true, true, 8)
	for i := uint64(0); i < 128; i += 2 {
		c.VecWriteMask(i, true)
	}
	for i := uint64(0); i < 128; i++ {
		if got, want := c.VecReadMask(i), i%2 == 0; got != want {
			t.Fatalf("mask[%d]=%v，期望 %v", i, got, want)
		}
	}
	// 掩码位是 v0 的一部分：按字节视角检查第 0 字节为 0x55。
	if got := c.VecReg(0)[0] & 0xff; got != 0x55 {
		t.Errorf("v0 低字节=0x%x，期望 0x55", got)
	}
}

// TestVecDecodeSanity 校验测试编码辅助拼出的机器码确实译码成期望的指令名。
// 这道检查保护后续用例：执行器注册键与译码表名字一旦不一致，这里先报错。
func TestVecDecodeSanity(t *testing.T) {
	cases := []struct {
		name string
		raw  uint32
	}{
		{"vsetvli", encVecSetVli(10, 0, vtEnc(32, 1, true, true))},
		{"vsetivli", encVecSetIvli(10, 4, vtEnc(16, 2, true, true))},
		{"vsetvl", encVecSetVl(10, 11, 12)},
		{"vle8.v", encVecLoad(0, 1, 10, 0, 1)},
		{"vle16.v", encVecLoad(5, 1, 10, 0, 1)},
		{"vle32.v", encVecLoad(6, 1, 10, 0, 1)},
		{"vle64.v", encVecLoad(7, 1, 10, 0, 1)},
		{"vle8ff.v", encVecLoad(0, 1, 10, 0x10, 1)},
		{"vse8.v", encVecStore(0, 1, 10, 0, 1)},
		{"vse16.v", encVecStore(5, 1, 10, 0, 1)},
		{"vse32.v", encVecStore(6, 1, 10, 0, 1)},
		{"vse64.v", encVecStore(7, 1, 10, 0, 1)},
		{"vlm.v", encVecLoad(0, 1, 10, 0x0b, 1)},
		{"vsm.v", encVecStore(0, 1, 10, 0x0b, 1)},
		{"vadd.vv", encVec(0x00, 1, 2, 3, vecF3IVV, 1)},
		{"vadd.vx", encVec(0x00, 1, 2, 10, vecF3IVX, 1)},
		{"vadd.vi", encVec(0x00, 1, 2, 5, vecF3IVI, 1)},
		{"vsub.vv", encVec(0x02, 1, 2, 3, vecF3IVV, 1)},
		{"vrsub.vx", encVec(0x03, 1, 2, 10, vecF3IVX, 1)},
		{"vand.vv", encVec(0x09, 1, 2, 3, vecF3IVV, 1)},
		{"vor.vi", encVec(0x0a, 1, 2, 1, vecF3IVI, 1)},
		{"vxor.vv", encVec(0x0b, 1, 2, 3, vecF3IVV, 1)},
		{"vsll.vv", encVec(0x25, 1, 2, 3, vecF3IVV, 1)},
		{"vsrl.vx", encVec(0x28, 1, 2, 10, vecF3IVX, 1)},
		{"vsra.vi", encVec(0x29, 1, 2, 1, vecF3IVI, 1)},
		{"vmin.vv", encVec(0x05, 1, 2, 3, vecF3IVV, 1)},
		{"vminu.vx", encVec(0x04, 1, 2, 10, vecF3IVX, 1)},
		{"vmax.vv", encVec(0x07, 1, 2, 3, vecF3IVV, 1)},
		{"vmaxu.vx", encVec(0x06, 1, 2, 10, vecF3IVX, 1)},
		{"vsaddu.vv", encVec(0x20, 1, 2, 3, vecF3IVV, 1)},
		{"vsadd.vx", encVec(0x21, 1, 2, 10, vecF3IVX, 1)},
		{"vssubu.vv", encVec(0x22, 1, 2, 3, vecF3IVV, 1)},
		{"vssub.vx", encVec(0x23, 1, 2, 10, vecF3IVX, 1)},
		{"vmul.vv", encVec(0x25, 1, 2, 3, vecF3MVV, 1)},
		{"vmulh.vv", encVec(0x27, 1, 2, 3, vecF3MVV, 1)},
		{"vmulhu.vx", encVec(0x24, 1, 2, 10, vecF3MVX, 1)},
		{"vmulhsu.vv", encVec(0x26, 1, 2, 3, vecF3MVV, 1)},
		{"vdiv.vv", encVec(0x21, 1, 2, 3, vecF3MVV, 1)},
		{"vrem.vv", encVec(0x23, 1, 2, 3, vecF3MVV, 1)},
		{"vremu.vx", encVec(0x22, 1, 2, 10, vecF3MVX, 1)},
		{"vmseq.vv", encVec(0x18, 1, 2, 3, vecF3IVV, 1)},
		{"vmsne.vi", encVec(0x19, 1, 2, 3, vecF3IVI, 1)},
		{"vmslt.vv", encVec(0x1b, 1, 2, 3, vecF3IVV, 1)},
		{"vmsltu.vx", encVec(0x1a, 1, 2, 10, vecF3IVX, 1)},
		{"vmsle.vv", encVec(0x1d, 1, 2, 3, vecF3IVV, 1)},
		{"vmsleu.vi", encVec(0x1c, 1, 2, 3, vecF3IVI, 1)},
		{"vmsgt.vx", encVec(0x1f, 1, 2, 10, vecF3IVX, 1)},
		{"vmsgtu.vi", encVec(0x1e, 1, 2, 3, vecF3IVI, 1)},
		{"vmand.mm", encVec(0x19, 1, 2, 3, vecF3MVV, 1)},
		{"vmandn.mm", encVec(0x18, 1, 2, 3, vecF3MVV, 1)},
		{"vmnand.mm", encVec(0x1d, 1, 2, 3, vecF3MVV, 1)},
		{"vmor.mm", encVec(0x1a, 1, 2, 3, vecF3MVV, 1)},
		{"vmnor.mm", encVec(0x1e, 1, 2, 3, vecF3MVV, 1)},
		{"vmorn.mm", encVec(0x1c, 1, 2, 3, vecF3MVV, 1)},
		{"vmxor.mm", encVec(0x1b, 1, 2, 3, vecF3MVV, 1)},
		{"vmxnor.mm", encVec(0x1f, 1, 2, 3, vecF3MVV, 1)},
		{"vmv.v.v", encVec(0x17, 1, 0, 3, vecF3IVV, 1)},
		{"vmv.v.x", encVec(0x17, 1, 0, 10, vecF3IVX, 1)},
		{"vmv.v.i", encVec(0x17, 1, 0, 3, vecF3IVI, 1)},
		{"vmv.x.s", encVec(0x10, 1, 2, 0, vecF3MVV, 10)},
		{"vmv.s.x", encVec(0x10, 1, 0, 11, vecF3MVX, 1)},
		{"vmerge.vvm", encVec(0x17, 0, 2, 3, vecF3IVV, 1)},
		{"vmerge.vxm", encVec(0x17, 0, 2, 10, vecF3IVX, 1)},
		{"vmerge.vim", encVec(0x17, 0, 2, 3, vecF3IVI, 1)},
		{"vid.v", encVec(0x14, 1, 0, 0x11, vecF3MVV, 1)},
	}
	for _, tc := range cases {
		e, _, ok := isa.Decode(tc.raw)
		if !ok {
			t.Errorf("%s: 编码 0x%08x 无法译码", tc.name, tc.raw)
			continue
		}
		if e.Name != tc.name {
			t.Errorf("编码 0x%08x 译码为 %s，期望 %s", tc.raw, e.Name, tc.name)
		}
	}
}
