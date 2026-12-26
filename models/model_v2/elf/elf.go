// Package elf loads bare-metal RV64 ELF64 executables into a mem.Memory.
package elf

import (
	"debug/elf"
	"fmt"

	"openpif/modelv2/mem"
)

// Info describes the loaded image.
type Info struct {
	Entry    uint64
	Symbols  map[string]uint64
	Segments int
	Bytes    uint64
}

// Load maps every PT_LOAD segment at its virtual address, copies filesz bytes
// and zeroes the remainder of memsz (the .bss part).  A symbol table is read
// when present so the harness counters (g_start_instret, ...) can be located.
func Load(path string, m *mem.Memory) (*Info, error) {
	f, err := elf.Open(path)
	if err != nil {
		return nil, fmt.Errorf("elf: open %s: %w", path, err)
	}
	defer f.Close()

	if f.Class != elf.ELFCLASS64 || f.Machine != elf.EM_RISCV {
		return nil, fmt.Errorf("elf: %s is not a 64-bit RISC-V ELF", path)
	}

	info := &Info{Entry: f.Entry, Symbols: map[string]uint64{}}
	for _, p := range f.Progs {
		if p.Type != elf.PT_LOAD || p.Memsz == 0 {
			continue
		}
		data := make([]byte, p.Filesz)
		if p.Filesz > 0 {
			if _, err := p.ReadAt(data, 0); err != nil {
				return nil, fmt.Errorf("elf: read segment %#x: %w", p.Vaddr, err)
			}
			if err := m.LoadBytes(p.Vaddr, data); err != nil {
				return nil, err
			}
		}
		if p.Memsz > p.Filesz {
			if err := m.ZeroBytes(p.Vaddr+p.Filesz, p.Memsz-p.Filesz); err != nil {
				return nil, err
			}
		}
		info.Segments++
		info.Bytes += p.Memsz
	}

	syms, err := f.Symbols()
	if err == nil {
		for _, s := range syms {
			if s.Section != elf.SHN_UNDEF {
				info.Symbols[s.Name] = s.Value
			}
		}
	}
	return info, nil
}
