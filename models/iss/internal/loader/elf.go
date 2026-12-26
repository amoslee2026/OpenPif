// Package loader 负责把 RISC-V ELF32/ELF64 可执行文件装载进 ISS 的内存总线，
// 并解析符号表（arch-test 需要 begin_signature/end_signature/tohost 等符号）。
//
// 语义要点：
//   - 只处理 PT_LOAD 段；段内 [0,filesz) 来自文件，[filesz,memsz) 按 BSS 清零。
//   - 装载走 Bus.Store（只写 RAM，不触发 MMIO 与写观察钩子），
//     避免把装载过程误判成设备写（例如误触 tohost 退出）。
//   - 目标地址优先使用 p_paddr；ELF 生成器把 p_paddr 置 0 时回退到 p_vaddr
//     （riscv-arch-test 的链接脚本通常两者相等）。
//
// @spec-ref ELF gABI（ELF32/ELF64 段与符号表）；R3S1 §1.3 启动地址约定
// @agent-caution 装载不做重定位（ISS 只跑静态链接的裸机镜像）；遇到 ET_DYN
// 或需要重定位的输入返回错误而不是静默跑错。
package loader

import (
	"bytes"
	"debug/elf"
	"fmt"
	"os"

	"openpif/iss/internal/mem"
)

// Segment 描述一个已装载的 PT_LOAD 段。
type Segment struct {
	Index  int
	Vaddr  uint64 // 链接/运行地址
	Paddr  uint64 // 实际装载地址（paddr 为 0 时等于 Vaddr）
	Filesz uint64 // 文件内容长度
	Memsz  uint64 // 内存占用长度（含 BSS）
	Flags  elf.ProgFlag
}

// Symbol 是精简后的符号信息（只保留 ISS 关心的字段）。
type Symbol struct {
	Name    string
	Addr    uint64
	Size    uint64
	Section elf.SectionIndex
	Bind    elf.SymBind
	Type    elf.SymType
}

// Image 是一次装载的结果。
type Image struct {
	Path     string
	Entry    uint64
	Machine  elf.Machine
	Class    elf.Class
	Segments []Segment
	// Symbols 以名字为键；同名符号保留符号表中第一次出现的条目
	// （riscv-arch-test 的链接脚本不会产生同名重定义）。
	Symbols map[string]Symbol
	// Ordered 按地址升序排列的具名符号，供 SymbolAt 二分查找。
	Ordered []Symbol
}

// Symbol 按名字查找符号。
func (im *Image) Symbol(name string) (Symbol, bool) {
	s, ok := im.Symbols[name]
	return s, ok
}

// SymbolAt 返回地址不超过 addr 且距离最近的符号（用于把故障地址翻译成
// "符号+偏移" 的可读报告）。未命中返回 false。
func (im *Image) SymbolAt(addr uint64) (Symbol, bool) {
	var best Symbol
	found := false
	for _, s := range im.Ordered {
		if s.Addr > addr {
			break
		}
		best, found = s, true
	}
	return best, found
}

// Load 从磁盘读取 ELF 并装载到 bus。
func Load(path string, bus *mem.Bus) (*Image, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("loader: 读取 %s 失败: %w", path, err)
	}
	im, err := LoadBytes(data, bus)
	if err != nil {
		return nil, err
	}
	im.Path = path
	return im, nil
}

// LoadBytes 从内存镜像装载 ELF。
func LoadBytes(data []byte, bus *mem.Bus) (*Image, error) {
	f, err := elf.NewFile(bytes.NewReader(data))
	if err != nil {
		return nil, fmt.Errorf("loader: ELF 解析失败: %w", err)
	}
	if f.Class != elf.ELFCLASS32 && f.Class != elf.ELFCLASS64 {
		return nil, fmt.Errorf("loader: 不支持的 ELF class %v", f.Class)
	}
	// ISS 只执行 RISC-V 代码；其它架构的输入几乎必然是弄错了文件。
	if f.Machine != elf.EM_RISCV {
		return nil, fmt.Errorf("loader: 不支持的目标架构 %v（需要 RISC-V）", f.Machine)
	}
	// ET_REL 需要链接、ET_DYN 需要重定位，二者都超出 ISS 的能力边界。
	if f.Type == elf.ET_REL || f.Type == elf.ET_DYN {
		return nil, fmt.Errorf("loader: 不支持 %v（只接受静态链接的可执行文件）", f.Type)
	}

	im := &Image{
		Entry:   f.Entry,
		Machine: f.Machine,
		Class:   f.Class,
		Symbols: make(map[string]Symbol),
	}

	for i, p := range f.Progs {
		if p.Type != elf.PT_LOAD {
			continue
		}
		dest := p.Paddr
		if dest == 0 {
			dest = p.Vaddr
		}
		if err := loadSegment(f, p, dest, bus); err != nil {
			return nil, fmt.Errorf("loader: 段 %d (@%#x) 装载失败: %w", i, dest, err)
		}
		im.Segments = append(im.Segments, Segment{
			Index:  i,
			Vaddr:  p.Vaddr,
			Paddr:  dest,
			Filesz: p.Filesz,
			Memsz:  p.Memsz,
			Flags:  p.Flags,
		})
	}
	if len(im.Segments) == 0 {
		return nil, fmt.Errorf("loader: 镜像中没有 PT_LOAD 段")
	}

	if err := loadSymbols(f, im); err != nil {
		return nil, err
	}
	return im, nil
}

// loadSegment 把一个 PT_LOAD 段写入总线：先整体清零 [0,memsz)，再写入 [0,filesz)。
func loadSegment(f *elf.File, p *elf.Prog, dest uint64, bus *mem.Bus) error {
	if p.Memsz == 0 {
		return nil
	}
	ram := bus.RamAt(dest)
	if ram == nil {
		return fmt.Errorf("目标地址 %#x 未映射到 RAM（请检查 --mem-base/--mem-size）", dest)
	}
	off := dest - ram.Base
	buf := ram.Slice(off, p.Memsz)
	if buf == nil {
		return fmt.Errorf("段大小 %#x 超出 RAM 剩余空间（RAM [%#x,%#x)）",
			p.Memsz, ram.Base, ram.Base+ram.Size)
	}

	// BSS 清零：ELF 不保存 .bss 内容，但它必须在内存中为 0。
	for i := range buf {
		buf[i] = 0
	}
	if p.Filesz == 0 {
		return nil
	}
	if p.Filesz > p.Memsz {
		return fmt.Errorf("p_filesz(%#x) > p_memsz(%#x)，镜像损坏", p.Filesz, p.Memsz)
	}

	sr := p.Open()
	if _, err := sr.Seek(0, 0); err != nil {
		return fmt.Errorf("段读取器不可 seek: %w", err)
	}
	if _, err := ioReadFull(sr, buf[:p.Filesz]); err != nil {
		return fmt.Errorf("读取段内容失败: %w", err)
	}
	return nil
}

// ioReadFull 是 io.ReadFull 的薄封装，单独列出来便于在注释里说明
// 「段内容必须完整读入，短读视为镜像损坏」这一语义。
func ioReadFull(r interface{ Read([]byte) (int, error) }, buf []byte) (int, error) {
	total := 0
	for total < len(buf) {
		n, err := r.Read(buf[total:])
		total += n
		if err != nil {
			if total == len(buf) {
				return total, nil
			}
			return total, err
		}
		if n == 0 {
			return total, fmt.Errorf("段内容短读：期望 %d 字节，实际 %d", len(buf), total)
		}
	}
	return total, nil
}

// loadSymbols 解析 .symtab/.dynsym。缺失符号表不算错误（裸机镜像可能 strip 过），
// 但 arch-test 需要符号，因此调用方应自行断言关键符号存在。
func loadSymbols(f *elf.File, im *Image) error {
	syms, err := f.Symbols()
	if err != nil {
		// 只有「没有符号表」这一种情况可以容忍。
		if err == elf.ErrNoSymbols {
			return nil
		}
		return fmt.Errorf("loader: 读取符号表失败: %w", err)
	}
	for _, s := range syms {
		if s.Name == "" || s.Section == elf.SHN_UNDEF {
			continue
		}
		if _, dup := im.Symbols[s.Name]; dup {
			continue
		}
		sym := Symbol{
			Name:    s.Name,
			Addr:    s.Value,
			Size:    s.Size,
			Section: s.Section,
			Bind:    elf.ST_BIND(s.Info),
			Type:    elf.ST_TYPE(s.Info),
		}
		im.Symbols[sym.Name] = sym
		im.Ordered = append(im.Ordered, sym)
	}
	// 按地址升序排序（SymbolAt 依赖该顺序）。
	sortSymbols(im.Ordered)
	return nil
}

// sortSymbols 用插入排序处理「通常 < 200 个符号」的规模，
// 避免为一次装载引入 sort 包的比较器分配。
func sortSymbols(s []Symbol) {
	for i := 1; i < len(s); i++ {
		for j := i; j > 0 && s[j-1].Addr > s[j].Addr; j-- {
			s[j-1], s[j] = s[j], s[j-1]
		}
	}
}
