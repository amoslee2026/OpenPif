// 本文件锁定 XTheadSync 四条屏障（sync / sync.s / sync.i / sync.is）的 ISS 语义。
//
// 判据与 RTL 同源（rtl/core/pkg/openpif_core_defs_pkg.sv::openpif_xt_is_sync）：
//   - 编码：custom-0、funct3=000、bits31:25=0、rd=rs1=0、bits24:20 = 选择子
//     （24/25/26/27）→ 整条 32 bit 全固定，四条互不重叠；
//   - 执行体：功能级 ISS 是严格顺序执行且没有 I-cache，四条都是 nop
//     （与 fence / fence.i 同款）；
//   - 门控：与其它厂商指令一致受 mxstatus.CUSTISAEE 门控（RegisterGated），
//     关闭时必须投递非法指令 cause=2、mtval=原始编码、不退休；
//   - 特权：M/S/U 全开（sync 族**不属** Cache 维护类，没有 U 态非法限制）。
package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
)

// syncEnc 是本波冻结的四条 XTheadSync 编码（厂商 A binutils 2.35 双向取证）。
var syncEnc = []struct {
	name string
	raw  uint32
}{
	{"th.sync", 0x0180000b},
	{"th.sync.s", 0x0190000b},
	{"th.sync.i", 0x01a0000b},
	{"th.sync.is", 0x01b0000b},
}

// TestXTheadSyncDecode 校验四条编码都能译码到各自的条目（不允许落到 ori/其它条目）。
func TestXTheadSyncDecode(t *testing.T) {
	for _, tc := range syncEnc {
		e, in, ok := isa.Decode(tc.raw)
		if !ok || e == nil {
			t.Fatalf("%s (0x%08x) 译码失败", tc.name, tc.raw)
		}
		if e.Name != tc.name {
			t.Fatalf("0x%08x 译到 %q，期望 %q", tc.raw, e.Name, tc.name)
		}
		if in.Raw != tc.raw {
			t.Fatalf("%s: Insn.Raw=%#x，期望 %#x", tc.name, in.Raw, tc.raw)
		}
	}
}

// TestXTheadSyncGateOffIsIllegal 校验门控关闭时四条都是非法指令
// （cause=2、mtval=原始编码、不退休、不改架构状态）。
func TestXTheadSyncGateOffIsIllegal(t *testing.T) {
	for _, tc := range syncEnc {
		t.Run(tc.name, func(t *testing.T) {
			c := newTestCore(t, tc.raw)
			if CustExtEnabled(c) {
				t.Fatalf("前置条件不成立：复位后 CUSTISAEE 应为 0")
			}
			before := c.X
			if err := c.Step(); err != nil {
				t.Fatalf("Step 失败：%v", err)
			}
			if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
				t.Fatalf("mcause=%d，期望 %d（非法指令）", got, isa.CauseIllegalInsn)
			}
			if got := c.csrPeek(isa.CSRMtval); got != uint64(tc.raw) {
				t.Fatalf("mtval=%#x，期望 %#x", got, uint64(tc.raw))
			}
			if c.Instret != 0 {
				t.Fatalf("非法指令不得退休：instret=%d", c.Instret)
			}
			if c.X != before {
				t.Fatalf("非法指令不得改变架构状态")
			}
		})
	}
}

// TestXTheadSyncRetiresAsNOP 校验门控打开后四条在 M/S/U 三态都正常退休且无状态变化。
func TestXTheadSyncRetiresAsNOP(t *testing.T) {
	privs := []struct {
		name string
		priv Priv
	}{
		{"M", PrivM},
		{"S", PrivS},
		{"U", PrivU},
	}
	for _, p := range privs {
		for _, tc := range syncEnc {
			t.Run(p.name+"/"+tc.name, func(t *testing.T) {
				c := newTestCore(t, tc.raw)
				c.CSRWrite(isa.CSRMxstatus, 1<<uint(MXStatusCustISAEEBit))
				if !CustExtEnabled(c) {
					t.Fatalf("前置条件不成立：写完 mxstatus 后门控应为开")
				}
				c.Priv = p.priv
				before := c.X
				if err := c.Step(); err != nil {
					t.Fatalf("%s: Step 失败：%v", tc.name, err)
				}
				if got := c.csrPeek(isa.CSRMcause); got != 0 {
					t.Fatalf("%s: 不得产生异常（mcause=%d）", tc.name, got)
				}
				if c.Instret != 1 {
					t.Fatalf("%s: instret=%d，期望 1", tc.name, c.Instret)
				}
				if c.X != before {
					t.Fatalf("%s: 屏障不得改变 GPR", tc.name)
				}
				if c.PC != testBase+4 {
					t.Fatalf("%s: pc=%#x，期望 %#x", tc.name, c.PC, testBase+4)
				}
			})
		}
	}
}
