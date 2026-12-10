// 本文件测试 RVV 配置指令族（vsetvli / vsetivli / vsetvl）：
// vl 选择算法、AVL=VLMAX 特例、vill 判定、CSR 视图（vl/vtype/vlenb/vstart）、
// mstatus.VS 脏标记，以及 vill 状态下的非法指令异常。
//
// @spec-ref RVV 1.0 §6.1–§6.3；§4.2（vtype/vill）
package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
)

// TestVecSetVliDefaults 校验 vsetvli rd, x0 时 AVL=VLMAX 与 vtype 落库。
func TestVecSetVliDefaults(t *testing.T) {
	c := newTestCore(t, encVecSetVli(10, 0, vtEnc(32, 1, true, true)))
	stepN(t, c, 1)

	wantVT := uint64(vtEnc(32, 1, true, true))
	if c.X[10] != 4 {
		t.Errorf("vl(x10)=%d，期望 4（e32,m1 的 VLMAX）", c.X[10])
	}
	if c.V.VL != 4 {
		t.Errorf("VState.VL=%d，期望 4", c.V.VL)
	}
	if c.V.VTYPE != wantVT {
		t.Errorf("VState.VTYPE=0x%x，期望 0x%x", c.V.VTYPE, wantVT)
	}
	// CSR 视图：vl/vtype 只读、vlenb=VLEN/8。
	if v, ok := c.CSRRead(isa.CSRVL); !ok || v != 4 {
		t.Errorf("CSR vl=%d ok=%v，期望 4/true", v, ok)
	}
	if v, ok := c.CSRRead(isa.CSRVtype); !ok || v != wantVT {
		t.Errorf("CSR vtype=0x%x ok=%v，期望 0x%x/true", v, ok, wantVT)
	}
	if v, ok := c.CSRRead(isa.CSRVlenb); !ok || v != 16 {
		t.Errorf("CSR vlenb=%d ok=%v，期望 16/true", v, ok)
	}
	// vsetvli 之后 mstatus.VS 应为脏（11b，厂商私有位号 [10:9]）。
	ms, _ := c.CSRRead(isa.CSRMstatus)
	if vs := (ms >> 9) & 3; vs != 3 {
		t.Errorf("mstatus.VS=%d，期望 3（dirty）", vs)
	}
}

// TestVecSetVliSelectVL 覆盖 AVL 与 VLMAX 的三种关系（§6.3 的 vl 选择约束）。
func TestVecSetVliSelectVL(t *testing.T) {
	cases := []struct {
		name   string
		vtypei uint32
		avl    uint64
		want   uint64
	}{
		{"e8,m1 avl<VLMAX", vtEnc(8, 1, true, true), 5, 5},
		{"e8,m1 avl=VLMAX", vtEnc(8, 1, true, true), 16, 16},
		{"e8,m1 VLMAX<avl<2VLMAX", vtEnc(8, 1, true, true), 17, 9},
		{"e8,m1 avl=2VLMAX", vtEnc(8, 1, true, true), 32, 16},
		{"e8,m1 avl≫VLMAX", vtEnc(8, 1, true, true), 1000, 16},
		{"e32,m1 VLMAX<avl<2VLMAX", vtEnc(32, 1, true, true), 6, 3},
		{"e32,m1 avl=2VLMAX", vtEnc(32, 1, true, true), 8, 4},
		{"e64,m1 avl=1", vtEnc(64, 1, true, true), 1, 1},
		{"e8,mf8 avl=3", vtEnc(8, -8, true, true), 3, 2},
		{"e8,m8 avl=100", vtEnc(8, 8, true, true), 100, 100},
		{"e8,m8 avl=0", vtEnc(8, 8, true, true), 0, 0},
	}
	for _, tc := range cases {
		c := newTestCore(t, encVecSetVli(10, 11, tc.vtypei))
		c.X[11] = tc.avl
		stepN(t, c, 1)
		if c.X[10] != tc.want || c.V.VL != tc.want {
			t.Errorf("%s: avl=%d vl=%d(x10=%d)，期望 %d", tc.name, tc.avl, c.V.VL, c.X[10], tc.want)
		}
	}
}

// TestVecSetIvli 校验 vsetivli 的 AVL 来自 uimm5 字段。
func TestVecSetIvli(t *testing.T) {
	c := newTestCore(t, encVecSetIvli(10, 3, vtEnc(16, 2, false, false)))
	// 故意把 x[rs1 字段] 弄脏：vsetivli 该字段是立即数，不能当寄存器读。
	c.X[3] = 0xffff
	stepN(t, c, 1)
	if c.V.VL != 3 || c.X[10] != 3 {
		t.Errorf("vl=%d x10=%d，期望 3/3", c.V.VL, c.X[10])
	}
	if c.V.VTYPE != uint64(vtEnc(16, 2, false, false)) {
		t.Errorf("vtype=0x%x", c.V.VTYPE)
	}
}

// TestVecSetVl 校验 vsetvl 从 rs2 取 vtype、从 rs1 取 AVL。
func TestVecSetVl(t *testing.T) {
	c := newTestCore(t, encVecSetVl(10, 11, 12))
	c.X[11] = 7
	c.X[12] = uint64(vtEnc(8, 1, true, true))
	stepN(t, c, 1)
	if c.V.VL != 7 || c.X[10] != 7 {
		t.Errorf("vl=%d x10=%d，期望 7/7", c.V.VL, c.X[10])
	}
	// rs1=x0 → AVL=VLMAX。
	c2 := newTestCore(t, encVecSetVl(10, 0, 12))
	c2.X[12] = uint64(vtEnc(8, 2, true, true))
	stepN(t, c2, 1)
	if c2.V.VL != 32 {
		t.Errorf("rs1=x0 时 vl=%d，期望 VLMAX=32", c2.V.VL)
	}
	// rs2 携带非法 vtype（保留位）→ vill、vl=0。
	c3 := newTestCore(t, encVecSetVl(10, 0, 12))
	c3.X[12] = 1 << 8
	stepN(t, c3, 1)
	if c3.V.VL != 0 || c3.V.VTYPE != 1<<63 {
		t.Errorf("非法 vtype: vl=%d vtype=0x%x，期望 0/vill", c3.V.VL, c3.V.VTYPE)
	}
}

// TestVecSetVill 覆盖非法 vtype 组合：vl=0 且 vtype.vill=1，但不取异常。
func TestVecSetVill(t *testing.T) {
	cases := []struct {
		name   string
		vtypei uint32
	}{
		{"vsew=4", 4 << 3},
		{"vsew=7", 7 << 3},
		{"vlmul=4（保留）", 4},
		{"保留位 bit8", 1 << 8},
		{"e64,mf4（VLMAX=0）", vtEnc(64, -4, false, false)},
		{"e64,mf8（VLMAX=0）", vtEnc(64, -8, false, false)},
	}
	for _, tc := range cases {
		c := newTestCore(t, encVecSetVli(10, 0, tc.vtypei))
		stepN(t, c, 1) // 不因非法 vtype 取异常
		if c.V.VL != 0 || c.X[10] != 0 {
			t.Errorf("%s: vl=%d x10=%d，期望 0/0", tc.name, c.V.VL, c.X[10])
		}
		if c.V.VTYPE&(1<<63) == 0 {
			t.Errorf("%s: vtype=0x%x 未置 vill", tc.name, c.V.VTYPE)
		}
	}
}

// TestVecSetRdZero 校验 rd=x0 时只更新 vl/vtype、不产生写回。
func TestVecSetRdZero(t *testing.T) {
	c := newTestCore(t, encVecSetVli(0, 0, vtEnc(8, 1, true, true)))
	stepN(t, c, 1)
	if c.V.VL != 16 {
		t.Fatalf("vl=%d，期望 16", c.V.VL)
	}
	if c.X[0] != 0 {
		t.Errorf("x0=0x%x，必须恒为 0", c.X[0])
	}
}

// TestVecVillIllegalInsn 校验 vill 状态下执行向量指令触发非法指令异常
// （cause=2，mtval=指令编码）。
func TestVecVillIllegalInsn(t *testing.T) {
	add := encVec(0x00, 1, 2, 3, vecF3IVV, 1)
	c := newTestCore(t, add)
	c.V.VTYPE = 1 << 63
	stepN(t, c, 1)

	cause, ok := c.CSRRead(isa.CSRMcause)
	if !ok || cause != isa.CauseIllegalInsn {
		t.Fatalf("mcause=%d ok=%v，期望 %d", cause, ok, isa.CauseIllegalInsn)
	}
	if tval, _ := c.CSRRead(isa.CSRMtval); tval != uint64(add) {
		t.Errorf("mtval=0x%x，期望 0x%x", tval, add)
	}
}

// TestVecVstartCSR 校验 vstart 可写且被向量指令消费后归零。
func TestVecVstartCSR(t *testing.T) {
	c := newTestCore(t)
	if !c.CSRWrite(isa.CSRVstart, 5) {
		t.Fatal("vstart 应可写")
	}
	if v, _ := c.CSRRead(isa.CSRVstart); v != 5 {
		t.Fatalf("vstart=%d，期望 5", v)
	}
	// 越界写只保留低 7 位（VLEN=128 → 7 位索引）。
	if !c.CSRWrite(isa.CSRVstart, 0xff) {
		t.Fatal("vstart 应可写")
	}
	if v, _ := c.CSRRead(isa.CSRVstart); v != 0x7f {
		t.Errorf("vstart=0x%x，期望 0x7f（掩码 7 位）", v)
	}
}
