// 自研 th.crcu8（custom-3 0x7B）的 ISS 单测：译码、全 2^16 CRC × 采样字节、
// 上位透传、rd=x0、保留格非法。参考实现是独立的「表生成 + 查表」。
//
// @spec-ref spec/ip/isa.md §2.18
package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
)

func encCrcu8(rd, rs1, rs2 uint32) uint32 {
	return 0x7b | rd<<7 | rs1<<15 | rs2<<20
}

func crcu8RefTab() [256]uint16 {
	var tab [256]uint16
	for i := range tab {
		l := uint16(i)
		for range 8 {
			if l&1 != 0 {
				l = (l >> 1) ^ 0xA001
			} else {
				l >>= 1
			}
		}
		tab[i] = l
	}
	return tab
}

func crcu8Ref(tab *[256]uint16, d byte, c uint16) uint16 {
	return c>>8 ^ tab[byte(c)^d]
}

func TestCrcu8Decode(t *testing.T) {
	raw := encCrcu8(10, 11, 12)
	e, in, ok := isa.Decode(raw)
	if !ok {
		t.Fatalf("th.crcu8 0x%08x 译码失败", raw)
	}
	if e.Name != "th.crcu8" {
		t.Fatalf("译码为 %s，期望 th.crcu8", e.Name)
	}
	if in.Raw != raw || in.Len != 4 {
		t.Fatalf("Insn 字段异常：raw=0x%08x len=%d", in.Raw, in.Len)
	}

	// 保留格：funct3≠0 / funct7≠0 必须译码失败（不许静默成其它指令）。
	for _, bad := range []uint32{
		raw | 1<<12,
		raw | 7<<12,
		raw | 1<<25,
		raw | 0x7f<<25,
	} {
		if _, _, ok := isa.Decode(bad); ok {
			t.Errorf("保留格 0x%08x 译码成功", bad)
		}
	}
}

func TestCrcu8ExecuteExhaustive(t *testing.T) {
	tab := crcu8RefTab()
	bytes := []byte{0x00, 0x01, 0x7f, 0x80, 0x55, 0xaa, 0xfe, 0xff}
	c := newTestCore(t)
	raw := encCrcu8(10, 11, 12)
	in := &isa.Insn{Raw: raw, Len: 4}
	for crc := 0; crc < 1<<16; crc++ {
		for _, d := range bytes {
			c.X[11] = uint64(crc)
			c.X[12] = uint64(d)
			if err := execThCrcu8(c, in); err != nil {
				t.Fatalf("crc=%#04x d=%#02x: %v", crc, d, err)
			}
			if want := uint64(crcu8Ref(&tab, d, uint16(crc))); c.X[10] != want {
				t.Fatalf("crc=%#04x d=%#02x: got %#x want %#x", crc, d, c.X[10], want)
			}
		}
	}
}

func TestCrcu8Edges(t *testing.T) {
	tab := crcu8RefTab()
	// 集成路径也走一次完整 Step（译码 → 执行 → 退休）。
	c := xtStep(t, encCrcu8(10, 11, 12), func(c *Core) {
		c.X[11] = 0xffff
		c.X[12] = 0xff
	})
	if want := uint64(crcu8Ref(&tab, 0xff, 0xffff)); c.X[10] != want {
		t.Errorf("Step crc=ffff d=ff: got %#x want %#x", c.X[10], want)
	}

	// 上位透传：rs1[63:16] 原样进入 rd[55:8]。
	c = xtStep(t, encCrcu8(10, 11, 12), func(c *Core) {
		c.X[11] = 0xdead_beef_1234_5678
		c.X[12] = 0x0000_0000_0000_00a5
	})
	l := crc8Table(0x78 ^ 0xa5)
	if want := (uint64(0xdead_beef_1234_5678) >> 8) ^ uint64(l); c.X[10] != want {
		t.Errorf("上位透传: got %#x want %#x", c.X[10], want)
	}

	// rd = x0 合法 HINT：x0 保持 0。
	c = xtStep(t, encCrcu8(0, 11, 12), func(c *Core) {
		c.X[11], c.X[12] = 0x1234, 0x56
	})
	if c.X[0] != 0 {
		t.Errorf("rd=x0 写了 x0 = %#x", c.X[0])
	}
}
