// 本文件测试物理地址总线与 RAM 模型：宽度/字节序、越界行为、
// MMIO 回调、写观察钩子，以及 Load/Store 只作用于 RAM 的约定。
//
// @spec-ref R3S1 第 6 章（存储器映射）；LE 字节序见 RISC-V Unprivileged ISA §1.4
package mem

import "testing"

const ramBase = 0x8000_0000

// TestRamWidths 校验 1/2/4/8 字节访问的小端语义与非对齐访问。
func TestRamWidths(t *testing.T) {
	r := NewRam(ramBase, 64)
	if r.Size != 64 {
		t.Fatalf("容量=%d，期望 64", r.Size)
	}

	r.Store(0, 8, 0x8877_6655_4433_2211)
	if got := r.Read(0, 1); got != 0x11 {
		t.Errorf("byte0=0x%x，期望 0x11", got)
	}
	if got := r.Read(1, 2); got != 0x3322 { // 非对齐 2 字节读（总线层允许）
		t.Errorf("halfword@1=0x%x，期望 0x3322", got)
	}
	if got := r.Read(4, 4); got != 0x8877_6655 {
		t.Errorf("word@4=0x%x，期望 0x88776655", got)
	}
	if got := r.Read(0, 8); got != 0x8877_6655_4433_2211 {
		t.Errorf("dword@0=0x%x，期望 0x8877665544332211", got)
	}
}

// TestRamBounds 校验越界访问不 panic 且给出 ok=false。
func TestRamBounds(t *testing.T) {
	r := NewRam(ramBase, 8)
	if _, ok := r.Load(8, 1); ok {
		t.Error("越界 load 应返回 ok=false")
	}
	if _, ok := r.Load(4, 8); ok {
		t.Error("跨边界 load 应返回 ok=false")
	}
	if r.Store(8, 1, 0xff) {
		t.Error("越界 store 应返回 false")
	}
	if got := r.Read(8, 1); got != 0 {
		t.Errorf("越界 read=%d，期望 0", got)
	}
	if r.Slice(8, 1) != nil {
		t.Error("越界 Slice 应返回 nil")
	}
}

// TestBusRAMAndMMIO 校验区间分派、MMIO 回调与写观察钩子。
func TestBusRAMAndMMIO(t *testing.T) {
	b := NewBus()
	ram := b.AddRAM(ramBase, 4096)
	if ram == nil {
		t.Fatal("AddRAM 返回 nil")
	}

	const mmioBase = 0x1000_0000
	var lastAddr uint64
	var lastVal uint
	b.AddNamedMMIO("clint", mmioBase, 0x1000,
		func(addr uint64, size uint) uint64 { return 0x5a5a },
		func(addr uint64, size uint, val uint) { lastAddr, lastVal = addr, val },
	)

	// RAM 读写。
	b.Write(ramBase+8, 4, 0xdeadbeef)
	if got := b.Read(ramBase+8, 4); got != 0xdeadbeef {
		t.Errorf("RAM 读=0x%x，期望 0xdeadbeef", got)
	}

	// MMIO 读写。
	if got := b.Read(mmioBase+4, 4); got != 0x5a5a {
		t.Errorf("MMIO 读=0x%x，期望 0x5a5a", got)
	}
	b.Write(mmioBase+4, 4, 0x77)
	if lastAddr != mmioBase+4 || lastVal != 0x77 {
		t.Errorf("MMIO 写回调 addr=0x%x val=0x%x，期望 0x%x/0x77", lastAddr, lastVal, mmioBase+4)
	}

	// 未映射区域：Read 返回 0，Write 被丢弃，Mapped 为 false。
	if b.Mapped(mmioBase+0x2000, 4) {
		t.Error("未映射地址 Mapped 应为 false")
	}
	if got := b.Read(mmioBase+0x2000, 4); got != 0 {
		t.Errorf("未映射读=%d，期望 0", got)
	}
}

// TestBusObserve 校验写观察钩子（tohost 检测的基础）在 RAM 与 MMIO 上都触发。
func TestBusObserve(t *testing.T) {
	b := NewBus()
	b.AddRAM(ramBase, 4096)
	b.AddMMIO(0x1000_0000, 0x100, nil, nil)

	var seen []uint64
	b.Observe = func(addr uint64, size uint, val uint) { seen = append(seen, addr) }

	b.Write(ramBase, 8, 1)
	b.Write(0x1000_0000, 4, 2)
	if len(seen) != 2 || seen[0] != ramBase || seen[1] != 0x1000_0000 {
		t.Errorf("观察到的地址=%#x，期望 [%#x 0x10000000]", seen, ramBase)
	}
}

// TestBusLoadStoreSkipMMIO 校验 Load/Store 只作用于 RAM 且不触发观察钩子
// （loader 与 signature dump 的正确性依赖这一点）。
func TestBusLoadStoreSkipMMIO(t *testing.T) {
	b := NewBus()
	b.AddRAM(ramBase, 4096)
	b.AddMMIO(0x1000_0000, 0x100, func(uint64, uint) uint64 { return 0xff }, nil)

	observed := 0
	b.Observe = func(uint64, uint, uint) { observed++ }

	if _, ok := b.Load(0x1000_0000, 4); ok {
		t.Error("Load 不应读 MMIO")
	}
	if b.Store(0x1000_0000, 4, 1) {
		t.Error("Store 不应写 MMIO")
	}
	if observed != 0 {
		t.Errorf("Load/Store 触发了 %d 次观察钩子，期望 0", observed)
	}

	if !b.Store(ramBase, 4, 0x1234) {
		t.Error("RAM Store 应成功")
	}
	if v, ok := b.Load(ramBase, 4); !ok || v != 0x1234 {
		t.Errorf("RAM Load=%#x ok=%v，期望 0x1234/true", v, ok)
	}
	if b.RamAt(0x1000_0000) != nil {
		t.Error("RamAt 对 MMIO 应返回 nil")
	}
}
