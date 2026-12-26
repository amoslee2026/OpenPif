package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
)

// TestMSMPRSmpen 覆盖 MSMPR（0x7F3）的 WARL 语义：只存 bit0。
func TestMSMPRSmpen(t *testing.T) {
	c := New(DefaultConfig(), nil, nil)
	if v, ok := c.CSRRead(isa.CSRMsmpr); !ok || v != 0 {
		t.Fatalf("复位值应为 0，得到 %#x ok=%v", v, ok)
	}
	if !c.CSRWrite(isa.CSRMsmpr, ^uint64(0)) {
		t.Fatalf("写 msmpr 应成功")
	}
	if v, _ := c.CSRRead(isa.CSRMsmpr); v != 1 {
		t.Fatalf("写全 1 后应读回 1（bit1 起被忽略），得到 %#x", v)
	}
	if !c.CSRWrite(isa.CSRMsmpr, 0) {
		t.Fatalf("写 0 应成功")
	}
	if v, _ := c.CSRRead(isa.CSRMsmpr); v != 0 {
		t.Fatalf("写 0 后应读回 0，得到 %#x", v)
	}
	// bit1..63 写不进
	if !c.CSRWrite(isa.CSRMsmpr, 0xFFFF_FFFF_FFFF_FFFE) {
		t.Fatalf("写 bit1+ 应成功但不生效")
	}
	if v, _ := c.CSRRead(isa.CSRMsmpr); v != 0 {
		t.Fatalf("只写 bit1+ 应读回 0，得到 %#x", v)
	}
}
