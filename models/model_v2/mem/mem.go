// Package mem provides the flat byte-addressed memory of the OPENPIF model:
// demand-allocated 4 KiB pages, ELF segment loading and the two MMIO registers
// used by the bare-metal harness (UART TX and tohost).
package mem

import (
	"encoding/binary"
	"fmt"
)

const (
	PageShift = 12
	PageSize  = 1 << PageShift

	// UARTBase is a write-only byte port that appends to Out.
	UARTBase = 0x1000_0000
	// ToHostAddr is the default halt address.  A bare-metal image may place its
	// tohost word elsewhere; the runner overrides HaltAddr from the ELF symbol
	// table when a `tohost` symbol exists.
	ToHostAddr = 0x8000_1000

	// LowLimit is the lowest address a program may touch.  Everything below
	// it is treated as an unmapped access so null-pointer bugs surface.
	LowLimit = 0x8000_0000
	// HighLimit bounds auto-allocated memory (1 GiB of address space).
	HighLimit = 0xC000_0000
)

// Memory is a sparse flat memory plus the harness MMIO registers.
type Memory struct {
	pages map[uint64][]byte

	// HaltAddr is the MMIO word that ends the run when written (tohost).
	HaltAddr uint64

	Out          []byte
	ToHost       uint64
	ToHostSet    bool
	ToHostWrites []uint64

	Reads  uint64
	Writes uint64
}

// New returns an empty memory.
func New() *Memory {
	return &Memory{pages: make(map[uint64][]byte), HaltAddr: ToHostAddr}
}

func pageOf(addr uint64) uint64 { return addr >> PageShift }

func (m *Memory) page(addr uint64, alloc bool) ([]byte, bool) {
	p := pageOf(addr)
	if b, ok := m.pages[p]; ok {
		return b, true
	}
	if !alloc || addr < LowLimit || addr >= HighLimit {
		return nil, false
	}
	b := make([]byte, PageSize)
	m.pages[p] = b
	return b, true
}

// MapPage ensures the page containing addr exists (used by the ELF loader).
func (m *Memory) MapPage(addr uint64) []byte {
	b, _ := m.page(addr, true)
	if b == nil {
		panic(fmt.Sprintf("mem: cannot map address %#x", addr))
	}
	return b
}

// Read reads size bytes little-endian.
func (m *Memory) Read(addr uint64, size uint8) (uint64, error) {
	if size == 0 || size > 8 {
		return 0, fmt.Errorf("mem: bad access size %d at %#x", size, addr)
	}
	if addr&(uint64(size)-1) != 0 {
		return 0, fmt.Errorf("mem: misaligned read size %d at %#x", size, addr)
	}
	m.Reads++
	var v uint64
	for i := uint8(0); i < size; i++ {
		b, err := m.readByte(addr + uint64(i))
		if err != nil {
			return 0, err
		}
		v |= uint64(b) << (8 * i)
	}
	return v, nil
}

func (m *Memory) readByte(addr uint64) (byte, error) {
	if addr == m.HaltAddr && m.ToHostSet {
		return byte(m.ToHost), nil
	}
	b, ok := m.page(addr, false)
	if !ok {
		return 0, fmt.Errorf("mem: unmapped read at %#x", addr)
	}
	return b[addr&(PageSize-1)], nil
}

// Write writes size bytes little-endian, honouring the MMIO registers.
func (m *Memory) Write(addr uint64, size uint8, val uint64) error {
	if size == 0 || size > 8 {
		return fmt.Errorf("mem: bad access size %d at %#x", size, addr)
	}
	if addr&(uint64(size)-1) != 0 {
		return fmt.Errorf("mem: misaligned write size %d at %#x", size, addr)
	}
	m.Writes++
	if addr == UARTBase && size == 1 {
		m.Out = append(m.Out, byte(val))
		return nil
	}
	if addr == m.HaltAddr && size <= 8 {
		m.ToHost = val
		m.ToHostSet = true
		m.ToHostWrites = append(m.ToHostWrites, val)
		return nil
	}
	if addr >= LowLimit && addr < UARTBase+0x1000 && addr < LowLimit+0x1000 {
		return fmt.Errorf("mem: write to MMIO hole at %#x", addr)
	}
	for i := uint8(0); i < size; i++ {
		b, ok := m.page(addr+uint64(i), true)
		if !ok {
			return fmt.Errorf("mem: unmapped write at %#x", addr+uint64(i))
		}
		b[(addr+uint64(i))&(PageSize-1)] = byte(val >> (8 * i))
	}
	return nil
}

// LoadBytes copies data at addr (ELF loader path; creates pages as needed).
func (m *Memory) LoadBytes(addr uint64, data []byte) error {
	for i := 0; i < len(data); i++ {
		a := addr + uint64(i)
		b, ok := m.page(a, true)
		if !ok {
			return fmt.Errorf("mem: segment byte outside mappable range at %#x", a)
		}
		b[a&(PageSize-1)] = data[i]
	}
	m.Writes += uint64(len(data))
	return nil
}

// ZeroBytes zeroes n bytes at addr (ELF memsz > filesz part).
func (m *Memory) ZeroBytes(addr uint64, n uint64) error {
	for i := uint64(0); i < n; i++ {
		a := addr + i
		b, ok := m.page(a, true)
		if !ok {
			return fmt.Errorf("mem: zero range outside mappable range at %#x", a)
		}
		b[a&(PageSize-1)] = 0
	}
	return nil
}

// ReadWord reads a 32-bit little-endian instruction word.  PC may be 2-byte
// aligned (compressed instructions), so the alignment check is skipped.
func (m *Memory) ReadWord(addr uint64) (uint32, error) {
	b, err := m.ReadBytes(addr, 4)
	if err != nil {
		return 0, err
	}
	return uint32(b[0]) | uint32(b[1])<<8 | uint32(b[2])<<16 | uint32(b[3])<<24, nil
}

// ReadInst reads the instruction word at addr.  Only 2 bytes are fetched when
// the low halfword is compressed, so a compressed instruction at the very end
// of a mapped region does not fault on the following bytes.
func (m *Memory) ReadInst(addr uint64) (uint32, error) {
	lo, err := m.Read(addr, 2)
	if err != nil {
		return 0, err
	}
	if lo&0x3 != 0x3 {
		return uint32(lo), nil
	}
	hi, err := m.Read(addr+2, 2)
	if err != nil {
		return 0, err
	}
	return uint32(lo) | uint32(hi)<<16, nil
}

// ReadBytes returns n bytes starting at addr.
func (m *Memory) ReadBytes(addr uint64, n int) ([]byte, error) {
	out := make([]byte, n)
	for i := 0; i < n; i++ {
		b, err := m.readByte(addr + uint64(i))
		if err != nil {
			return nil, err
		}
		out[i] = b
	}
	return out, nil
}

// ReadU64 reads a symbol value stored in memory (harness counters).
func (m *Memory) ReadU64(addr uint64) (uint64, error) {
	return m.Read(addr, 8)
}

// PutU32 is a little-endian helper used by tests.
func (m *Memory) PutU32(addr uint64, v uint32) {
	var b [4]byte
	binary.LittleEndian.PutUint32(b[:], v)
	_ = m.LoadBytes(addr, b[:])
}
