// 本文件测试非对齐访存：mxstatus.MM 门控、按字节拆分的各宽度 load/store、
// 跨 8B/cacheline/RAM 边界，以及 MM=0 与 MMIO 目标仍报 cause 4/6 的回归。
//
// @spec-ref R3S1 §19.4.1.1（PDF p393，mxstatus.MM 复位为 1）；riscv-tests
// rv64ui-p-ma_data（非对齐 ld/st 的宽度、跨 octword 与 cacheline 用例）
// @agent-caution 测试以 mxstatus.MM 的位号（bit 15，双图交叉验证定案）为准；
// 若位号再变，只需同步 mxstatusMMShift 与本文件的 TestMxstatusMM。
package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
	"openpif/iss/internal/mem"
)

// 访存指令的 funct3 编码。
const (
	f3LB  uint32 = 0
	f3LH  uint32 = 1
	f3LW  uint32 = 2
	f3LD  uint32 = 3
	f3LBU uint32 = 4
	f3LHU uint32 = 5
	f3LWU uint32 = 6
)

// encLoad 编码 load 指令：imm 为 12 位有符号偏移。
func encLoad(funct3 uint32, rd, rs1 uint8, imm int32) uint32 {
	return uint32(imm&0xfff)<<20 | uint32(rs1)<<15 | funct3<<12 | uint32(rd)<<7 | 0x03
}

// encStore 编码 store 指令：S 型立即数拆成 imm[11:5]/imm[4:0]。
func encStore(funct3 uint32, rs1, rs2 uint8, imm int32) uint32 {
	u := uint32(imm & 0xfff)
	return u>>5<<25 | uint32(rs2)<<20 | uint32(rs1)<<15 | funct3<<12 | u&0x1f<<7 | 0x23
}

const (
	misDataBase uint64 = testBase + 0x800 // 测试数据区
	misBaseReg  uint8  = 5                // x5 指向数据区
	misResReg   uint8  = 10               // x10 接收 load 结果
	misSrcReg   uint8  = 11               // x11 提供 store 数据
)

// setupData 把 data 逐字节写入 addr 开始的 RAM。
func setupData(t *testing.T, c *Core, addr uint64, data []byte) {
	t.Helper()
	ram := c.Bus.RamAt(addr)
	if ram == nil {
		t.Fatalf("地址 %#x 不在 RAM 中", addr)
	}
	for i, b := range data {
		if !ram.Store(addr-ram.Base+uint64(i), 1, uint64(b)) {
			t.Fatalf("写入数据字节 %d 失败", i)
		}
	}
}

// leVal 按小端把 data[off:off+size] 组装成整数。
func leVal(data []byte, off, size int) uint64 {
	var v uint64
	for i := range size {
		v |= uint64(data[off+i]) << (8 * i)
	}
	return v
}

// sext 把 size 字节的值符号扩展到 64 位。
func sext(v uint64, size int) uint64 {
	sh := uint(64 - 8*size)
	return uint64(int64(v<<sh) >> sh)
}

// runLoad 在数据区执行一条 load，返回读出的值。
func runLoad(t *testing.T, data []byte, word uint32) uint64 {
	t.Helper()
	c := newTestCore(t, word)
	setupData(t, c, misDataBase, data)
	c.X[misBaseReg] = misDataBase
	if err := c.Step(); err != nil {
		t.Fatalf("load 执行失败: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != 0 {
		t.Fatalf("load 意外取异常 mcause=%d（MM=%v）", got, c.csrPeek(isa.CSRMxstatus)&mxstatusMM != 0)
	}
	return c.X[misResReg]
}

// runStore 在数据区执行一条 store，返回数据区内容。
func runStore(t *testing.T, data []byte, word uint32, val uint64) []byte {
	t.Helper()
	c := newTestCore(t, word)
	setupData(t, c, misDataBase, data)
	c.X[misBaseReg] = misDataBase
	c.X[misSrcReg] = val
	if err := c.Step(); err != nil {
		t.Fatalf("store 执行失败: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != 0 {
		t.Fatalf("store 意外取异常 mcause=%d", got)
	}
	out := make([]byte, len(data))
	ram := c.Bus.RamAt(misDataBase)
	for i := range out {
		out[i] = byte(ram.Read(misDataBase-ram.Base+uint64(i), 1))
	}
	return out
}

// TestUnalignedLoadWidths 校验各宽度非对齐 load 的取值与符号扩展。
func TestUnalignedLoadWidths(t *testing.T) {
	data := []byte{
		0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
		0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x10,
	}
	cases := []struct {
		name string
		f3   uint32
		size int
		off  int32
		sgn  bool
	}{
		{"lh+1", f3LH, 2, 1, true},
		{"lhu+1", f3LHU, 2, 1, false},
		{"lhu+7", f3LHU, 2, 7, false},
		{"lw+1", f3LW, 4, 1, true},
		{"lw+2", f3LW, 4, 2, true},
		{"lw+3", f3LW, 4, 3, true},
		{"lwu+1", f3LWU, 4, 1, false},
		{"ld+1", f3LD, 8, 1, false},
		{"ld+3", f3LD, 8, 3, false},
		{"ld+7", f3LD, 8, 7, false},
		// 负值符号扩展：数据区首位改为 0x80 段。
		{"lh neg", f3LH, 2, 1, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			d := data
			if tc.name == "lh neg" {
				d = []byte{0x7f, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
					0x88, 0x89, 0x8a, 0x8b, 0x8c, 0x8d, 0x8e, 0x8f}
			}
			want := leVal(d, int(tc.off), tc.size)
			if tc.sgn {
				want = sext(want, tc.size)
			}
			if tc.size == 8 {
				want = leVal(d, int(tc.off), 8)
			}
			got := runLoad(t, d, encLoad(tc.f3, misResReg, misBaseReg, tc.off))
			if got != want {
				t.Errorf("%s: 得到 %#x，期望 %#x", tc.name, got, want)
			}
		})
	}
}

// TestUnalignedStoreWidths 校验各宽度非对齐 store 写入的字节布局。
func TestUnalignedStoreWidths(t *testing.T) {
	blank := make([]byte, 16) // 全 0，便于比对写入结果
	cases := []struct {
		name string
		f3   uint32
		size int
		off  int32
		val  uint64
	}{
		{"sh+1", 1, 2, 1, 0x8180},
		{"sw+1", 2, 4, 1, 0x87868584},
		{"sw+3", 2, 4, 3, 0x8f8e8d8c},
		{"sd+1", 3, 8, 1, 0xa3a2a1a09f9e9d9c},
		{"sd+6", 3, 8, 6, 0xcbcac9c8c7c6c5c4},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			want := make([]byte, len(blank))
			for i := range tc.size {
				want[int(tc.off)+i] = byte(tc.val >> (8 * i))
			}
			got := runStore(t, blank, encStore(tc.f3, misBaseReg, misSrcReg, tc.off), tc.val)
			for i := range want {
				if got[i] != want[i] {
					t.Fatalf("%s: 第 %d 字节=%#x，期望 %#x（完整 %x vs %x）",
						tc.name, i, got[i], want[i], got, want)
				}
			}
		})
	}
}

// TestUnalignedBoundaries 校验跨 8B（quadword）、64B（cacheline）与 RAM 末尾的行为。
func TestUnalignedBoundaries(t *testing.T) {
	// 跨 8B 边界：sd 落在 8B 对齐基址 +6。
	d := make([]byte, 16)
	c := newTestCore(t, encStore(3, misBaseReg, misSrcReg, 6))
	setupData(t, c, misDataBase, d)
	c.X[misBaseReg] = misDataBase
	c.X[misSrcReg] = 0x0706050403020100 + 0x0807_0605_0403_0201 // 任意两字节模式
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != 0 {
		t.Fatalf("跨 8B 边界的 sd 不应异常，mcause=%d", got)
	}
	ram := c.Bus.RamAt(misDataBase)
	for i := range 8 {
		want := byte(c.X[misSrcReg] >> (8 * i))
		if got := byte(ram.Read(misDataBase-ram.Base+uint64(6+i), 1)); got != want {
			t.Fatalf("跨 8B 边界第 %d 字节=%#x，期望 %#x", i, got, want)
		}
	}

	// 跨 64B cacheline：sd 落在 64B 对齐基址 +63。
	lineBase := misDataBase + 0x40
	c = newTestCore(t, encStore(3, misBaseReg, misSrcReg, 63))
	setupData(t, c, lineBase, make([]byte, 16))
	setupData(t, c, lineBase+64, make([]byte, 16))
	// 数据区跨 cacheline，需保证两端都在 RAM（本测试的 RAM 足够）。
	c.X[misBaseReg] = lineBase
	c.X[misSrcReg] = 0x8877665544332211
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != 0 {
		t.Fatalf("跨 cacheline 的 sd 不应异常，mcause=%d", got)
	}

	// 跨 RAM 末尾：MM=1 时非对齐访问由硬件按字节拆分（A/§19.4.1.1），
	// 后段字节落在未映射地址 → 正确结果是 **access fault(7)**，而非 misaligned(6)。
	// 2026-11-13 随 MMU 接入更新期望（此前未接 MMU，拆分走 Bus 判界返回 6）。
	va := testBase + testSize - 4
	w := encStore(3, misBaseReg, misSrcReg, 0)
	c = newTestCore(t, w)
	c.X[misBaseReg] = va
	c.X[misSrcReg] = 1
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseStoreAccessFault {
		t.Errorf("跨 RAM 末尾的 sd mcause=%d，期望 %d（拆分后越界字节 → 访问错误）",
			got, isa.CauseStoreAccessFault)
	}
	if got := c.csrPeek(isa.CSRMtval); got != va {
		t.Errorf("mtval=%#x，期望 %#x", got, va)
	}
}

// TestUnalignedDisabledByMM 校验 mxstatus.MM=0 时回到 cause 4/6。
func TestUnalignedDisabledByMM(t *testing.T) {
	// load：lw at data+1
	c := newTestCore(t, encLoad(f3LW, misResReg, misBaseReg, 1))
	setupData(t, c, misDataBase, make([]byte, 16))
	c.X[misBaseReg] = misDataBase
	if !c.CSRWrite(isa.CSRMxstatus, 0) {
		t.Fatal("清 mxstatus.MM 失败")
	}
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseLoadAddrMisalign {
		t.Errorf("MM=0 的非对齐 load mcause=%d，期望 %d", got, isa.CauseLoadAddrMisalign)
	}
	if got := c.csrPeek(isa.CSRMtval); got != misDataBase+1 {
		t.Errorf("mtval=%#x，期望 %#x", got, misDataBase+1)
	}

	// store：sw at data+1
	c = newTestCore(t, encStore(2, misBaseReg, misSrcReg, 1))
	setupData(t, c, misDataBase, make([]byte, 16))
	c.X[misBaseReg] = misDataBase
	c.X[misSrcReg] = 0xdead_beef
	c.CSRWrite(isa.CSRMxstatus, 0)
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseStoreAddrMisalign {
		t.Errorf("MM=0 的非对齐 store mcause=%d，期望 %d", got, isa.CauseStoreAddrMisalign)
	}
}

// TestUnalignedMMIOTraps 校验 MMIO（Device）目标的非对齐访问仍然 trap，
// 且对齐访问不受影响。
func TestUnalignedMMIOTraps(t *testing.T) {
	const mmioBase uint64 = 0x1000_0000
	bus := mem.NewBus()
	bus.AddRAM(testBase, testSize)
	var writes int
	bus.AddMMIO(mmioBase, 0x1000,
		func(uint64, uint) uint64 { return 0x1122_3344 },
		func(uint64, uint, uint) { writes++ })
	cfg := DefaultConfig()
	cfg.BootPC = testBase
	c := New(cfg, bus, nil)

	// 对齐的 MMIO 读写正常。
	if _, err := c.loadMem(mmioBase+4, 4); err != nil {
		t.Fatalf("对齐 MMIO load 不应异常: %v", err)
	}
	if err := c.storeMem(mmioBase+4, 4, 1); err != nil {
		t.Fatalf("对齐 MMIO store 不应异常: %v", err)
	}
	if writes != 1 {
		t.Errorf("MMIO 写次数=%d，期望 1", writes)
	}

	// 非对齐 MMIO load/store 保持 cause 4/6。
	if _, err := c.loadMem(mmioBase+2, 4); err != ErrTrap {
		t.Errorf("非对齐 MMIO load 应 trap，err=%v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseLoadAddrMisalign {
		t.Errorf("非对齐 MMIO load mcause=%d，期望 %d", got, isa.CauseLoadAddrMisalign)
	}
	if err := c.storeMem(mmioBase+2, 8, 1); err != ErrTrap {
		t.Errorf("非对齐 MMIO store 应 trap，err=%v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseStoreAddrMisalign {
		t.Errorf("非对齐 MMIO store mcause=%d，期望 %d", got, isa.CauseStoreAddrMisalign)
	}
	if writes != 1 {
		t.Errorf("trap 的 MMIO 写不应落地，写次数=%d", writes)
	}
}

// TestMxstatusMM 校验 mxstatus 的复位值、可写位与 PM 只读派生（A-155）。
func TestMxstatusMM(t *testing.T) {
	// PM[31:30] 是当前特权级的只读派生（RTL openpif_csr 同口径）。
	pmOf := func(c *Core) uint64 { return uint64(c.Priv) << mxstatusPMLsb }
	c := newTestCore(t)
	if v, _ := c.CSRRead(isa.CSRMxstatus); v&mxstatusMM == 0 {
		t.Error("复位后 mxstatus.MM 应为 1（PDF p393）")
	}
	if !c.CSRWrite(isa.CSRMxstatus, 0) {
		t.Fatal("写 mxstatus 失败")
	}
	// ZKTE(bit23) 是只读常量 1（UM R3S1 p394「OpenPifV3 中固定为 1」）⇒ 期望值
	// 恒含 mxstatusZKTE。
	if v, _ := c.CSRRead(isa.CSRMxstatus); v != pmOf(c)|mxstatusZKTE {
		t.Errorf("清 MM 后 mxstatus=%#x，期望 %#x（PM 派生位 | ZKTE）", v,
			pmOf(c)|mxstatusZKTE)
	}
	// 未建模位不落库：写入 ^mxstatusModeledMask 只保留 PM 派生位。
	c.CSRWrite(isa.CSRMxstatus, ^mxstatusModeledMask)
	if v, _ := c.CSRRead(isa.CSRMxstatus); v != pmOf(c)|mxstatusZKTE {
		t.Errorf("非建模位不应落库，mxstatus=%#x，期望 %#x", v, pmOf(c)|mxstatusZKTE)
	}
	// CUSTISAEE 可写：厂商扩展门控经 CSR 开关。
	c.CSRWrite(isa.CSRMxstatus, mxstatusCustISAEE)
	if v, _ := c.CSRRead(isa.CSRMxstatus); v != mxstatusCustISAEE|pmOf(c)|mxstatusZKTE {
		t.Errorf("CUSTISAEE 不可写或位号不一致：mxstatus=%#x，期望 %#x",
			v, mxstatusCustISAEE|pmOf(c)|mxstatusZKTE)
	}
	c.CSRWrite(isa.CSRMxstatus, mxstatusMM)
	if v, _ := c.CSRRead(isa.CSRMxstatus); v != mxstatusMM|pmOf(c)|mxstatusZKTE {
		t.Errorf("mxstatus=%#x，期望 %#x", v, mxstatusMM|pmOf(c)|mxstatusZKTE)
	}
}

// TestUnalignedTraceRecord 校验拆分访问的 trace 记录以原始 (va,size) 记账。
func TestUnalignedTraceRecord(t *testing.T) {
	c := newTestCore(t, encLoad(f3LW, misResReg, misBaseReg, 3))
	setupData(t, c, misDataBase, []byte{1, 2, 3, 4, 5, 6, 7, 8})
	c.X[misBaseReg] = misDataBase
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if c.lastMem == nil {
		t.Fatal("trace 缺少访存记录")
	}
	if c.lastMem.Addr != misDataBase+3 || c.lastMem.Size != 4 || c.lastMem.We {
		t.Errorf("trace mem=%+v，期望 addr=%#x size=4 we=false", *c.lastMem, misDataBase+3)
	}
	if want := leVal([]byte{1, 2, 3, 4, 5, 6, 7, 8}, 3, 4); c.lastMem.Data != want {
		t.Errorf("trace mem.data=%#x，期望 %#x", c.lastMem.Data, want)
	}
}
