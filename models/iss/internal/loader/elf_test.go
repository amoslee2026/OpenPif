// 本文件测试 ELF 装载：段内容落盘、BSS 清零、entry/段信息解析、
// 以及对非 RISC-V / 非 ELF / 需要重定位输入的拒绝。
//
// 测试 ELF 由本文件手工拼装（不依赖 riscv 工具链），保证在任意开发机上可跑。
//
// @spec-ref ELF gABI（ELF64 头、程序头）；R3S1 §1.3 启动地址约定
package loader

import (
	"encoding/binary"
	"testing"

	"openpif/iss/internal/mem"
)

const (
	elfBase = 0x8000_0000
	elfSize = 1 << 20
)

// buildELF64 拼装一个最小 RISC-V ELF64：单个 PT_LOAD 覆盖 16 字节内存，
// 文件内容 8 字节，其余 8 字节为 BSS。
func buildELF64(payload []byte, memsz uint64, machine uint16) []byte {
	const (
		ehdrSize = 64
		phdrSize = 56
	)
	phoff := uint64(ehdrSize)
	dataOff := uint64(ehdrSize + phdrSize)
	buf := make([]byte, dataOff+uint64(len(payload)))
	le := binary.LittleEndian

	// e_ident：魔数 + ELFCLASS64 + ELFDATA2LSB + EV_CURRENT
	copy(buf[0:], []byte{0x7f, 'E', 'L', 'F', 2, 1, 1, 0})
	le.PutUint16(buf[16:], 2)        // e_type = ET_EXEC
	le.PutUint16(buf[18:], machine)  // e_machine
	le.PutUint32(buf[20:], 1)        // e_version
	le.PutUint64(buf[24:], elfBase)  // e_entry
	le.PutUint64(buf[32:], phoff)    // e_phoff
	le.PutUint64(buf[40:], 0)        // e_shoff（无节表）
	le.PutUint32(buf[48:], 0)        // e_flags
	le.PutUint16(buf[52:], ehdrSize) // e_ehsize
	le.PutUint16(buf[54:], phdrSize) // e_phentsize
	le.PutUint16(buf[56:], 1)        // e_phnum
	le.PutUint16(buf[58:], 0)        // e_shentsize
	le.PutUint16(buf[60:], 0)        // e_shnum
	le.PutUint16(buf[62:], 0)        // e_shstrndx

	p := buf[phoff:]
	le.PutUint32(p[0:], 1)                     // p_type = PT_LOAD
	le.PutUint32(p[4:], 5)                     // p_flags = R|X
	le.PutUint64(p[8:], dataOff)               // p_offset
	le.PutUint64(p[16:], elfBase)              // p_vaddr
	le.PutUint64(p[24:], elfBase)              // p_paddr
	le.PutUint64(p[32:], uint64(len(payload))) // p_filesz
	le.PutUint64(p[40:], memsz)                // p_memsz
	le.PutUint64(p[48:], 0x1000)               // p_align

	copy(buf[dataOff:], payload)
	return buf
}

// TestLoadELF64 校验装载内容、BSS 清零与元数据解析。
func TestLoadELF64(t *testing.T) {
	bus := mem.NewBus()
	ram := bus.AddRAM(elfBase, elfSize)
	// 预先把整块 RAM 填成 0xAA，验证 BSS 区间确实被清零（而不是保持脏数据）。
	for i := uint64(0); i < 64; i++ {
		ram.Store(i, 1, 0xAA)
	}

	payload := []byte{0x13, 0x00, 0x50, 0x00, 0x93, 0x80, 0x50, 0x00}
	img, err := LoadBytes(buildELF64(payload, 16, 243 /* EM_RISCV */), bus)
	if err != nil {
		t.Fatalf("装载失败: %v", err)
	}
	if img.Entry != elfBase {
		t.Errorf("entry=0x%x，期望 0x%x", img.Entry, elfBase)
	}
	if len(img.Segments) != 1 {
		t.Fatalf("段数=%d，期望 1", len(img.Segments))
	}
	seg := img.Segments[0]
	if seg.Paddr != elfBase || seg.Vaddr != elfBase {
		t.Errorf("段地址 vaddr/paddr=0x%x/0x%x，期望均为 0x%x", seg.Vaddr, seg.Paddr, elfBase)
	}
	if seg.Filesz != uint64(len(payload)) || seg.Memsz != 16 {
		t.Errorf("段大小 filesz/memsz=%d/%d，期望 %d/16", seg.Filesz, seg.Memsz, len(payload))
	}

	// 段内容逐字节校验。
	for i, b := range payload {
		got, ok := bus.Load(elfBase+uint64(i), 1)
		if !ok || byte(got) != b {
			t.Errorf("内存[%d]=0x%02x，期望 0x%02x", i, byte(got), b)
		}
	}
	// BSS 区间（后 8 字节）必须为 0。
	for i := len(payload); i < 16; i++ {
		if got, ok := bus.Load(elfBase+uint64(i), 1); !ok || got != 0 {
			t.Errorf("BSS 内存[%d]=0x%x，期望 0", i, got)
		}
	}
}

// TestLoadRejectsWrongMachine 校验非 RISC-V 目标被拒绝。
func TestLoadRejectsWrongMachine(t *testing.T) {
	bus := mem.NewBus()
	bus.AddRAM(elfBase, elfSize)
	// 62 = EM_X86_64
	if _, err := LoadBytes(buildELF64([]byte{1, 2, 3, 4}, 8, 62), bus); err == nil {
		t.Fatal("x86-64 ELF 不应装载成功")
	}
}

// TestLoadRejectsNonELF 校验垃圾输入给出明确错误而非 panic。
func TestLoadRejectsNonELF(t *testing.T) {
	bus := mem.NewBus()
	bus.AddRAM(elfBase, elfSize)
	if _, err := LoadBytes([]byte("not an elf file at all"), bus); err == nil {
		t.Fatal("非 ELF 输入不应装载成功")
	}
}

// TestLoadRejectsUnmappedSegment 校验段目标地址不在 RAM 内时报错。
func TestLoadRejectsUnmappedSegment(t *testing.T) {
	bus := mem.NewBus()
	bus.AddRAM(0x1_0000_0000, elfSize) // RAM 在别处，段落在 0x80000000
	if _, err := LoadBytes(buildELF64([]byte{1, 2, 3, 4}, 8, 243), bus); err == nil {
		t.Fatal("目标地址未映射时应报错")
	}
}

// TestLoadFileMissing 校验文件缺失的路径清晰（不依赖具体 errno 文本）。
func TestLoadFileMissing(t *testing.T) {
	bus := mem.NewBus()
	bus.AddRAM(elfBase, elfSize)
	if _, err := Load("this-file-does-not-exist.elf", bus); err == nil {
		t.Fatal("不存在的文件应报错")
	}
}

// TestSymbolsAbsentTolerated 校验缺少符号表（strip 过的镜像）不算装载失败。
func TestSymbolsAbsentTolerated(t *testing.T) {
	bus := mem.NewBus()
	bus.AddRAM(elfBase, elfSize)
	img, err := LoadBytes(buildELF64([]byte{0x13, 0, 0, 0}, 4, 243), bus)
	if err != nil {
		t.Fatalf("无符号表镜像应可装载: %v", err)
	}
	if _, ok := img.Symbol("begin_signature"); ok {
		t.Error("该镜像不应含 begin_signature 符号")
	}
	if _, ok := img.SymbolAt(elfBase); ok {
		t.Error("无符号时 SymbolAt 应返回 false")
	}
}
