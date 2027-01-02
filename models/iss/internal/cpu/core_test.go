// 本文件测试 Core 骨架的胶水逻辑：压缩指令执行、trap/xret 状态搬移、
// trace 记录字段、以及契约 §5 的硬门「表内 in-scope 指令必须有 handler」。
//
// @spec-ref spec/design/iss_contract.md §3、§4、§5
package cpu

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"

	"openpif/iss/internal/isa"
	"openpif/iss/internal/mem"
	"openpif/iss/internal/trace"
)

// TestCompressedExecution 校验 16 位指令的取指、展开与 PC 推进（步长 2）。
func TestCompressedExecution(t *testing.T) {
	c := newTestCore(t)
	// c.li a0, 5 ; c.addi a0, 1 ; c.ebreak
	c.Bus.Store(testBase+0, 2, uint64(0x4515))
	c.Bus.Store(testBase+2, 2, uint64(0x0505))
	c.Bus.Store(testBase+4, 2, uint64(0x9002))

	if err := c.Step(); err != nil {
		t.Fatalf("c.li 失败: %v", err)
	}
	if c.X[10] != 5 {
		t.Errorf("c.li 后 a0=%d，期望 5", c.X[10])
	}
	if c.PC != testBase+2 {
		t.Errorf("c.li 后 PC=%#x，期望 %#x", c.PC, testBase+2)
	}
	if err := c.Step(); err != nil {
		t.Fatalf("c.addi 失败: %v", err)
	}
	if c.X[10] != 6 {
		t.Errorf("c.addi 后 a0=%d，期望 6", c.X[10])
	}
	if c.Instret != 2 {
		t.Errorf("instret=%d，期望 2", c.Instret)
	}

	// c.ebreak 展开为 ebreak，应投递断点异常且不计入退休。
	if err := c.Step(); err != nil {
		t.Fatalf("c.ebreak 失败: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseBreakpoint {
		t.Errorf("c.ebreak 的 mcause=%d，期望 %d", got, isa.CauseBreakpoint)
	}
	if c.Instret != 2 {
		t.Errorf("异常指令不应计入退休：instret=%d", c.Instret)
	}
}

// TestMRETRestoresState 校验 mret 的 mstatus 搬移与 PC 恢复。
func TestMRETRestoresState(t *testing.T) {
	c := newTestCore(t, 0x30200073) // mret
	// 构造：初始 M 模式，MPP=S，MPIE=1，MIE=0，mepc 指向一条 nop。
	c.csrPoke(isa.CSRMstatus, uint64(PrivS)<<isa.MstatusMPPShift|isa.MstatusMPIE)
	c.csrPoke(isa.CSRMepc, testBase+0x40)
	if err := c.Step(); err != nil {
		t.Fatalf("mret 失败: %v", err)
	}
	if c.Priv != PrivS {
		t.Errorf("mret 后特权级=%v，期望 S", c.Priv)
	}
	if c.PC != testBase+0x40 {
		t.Errorf("mret 后 PC=%#x，期望 %#x", c.PC, testBase+0x40)
	}
	ms := c.csrPeek(isa.CSRMstatus)
	if ms&isa.MstatusMIE == 0 {
		t.Error("mret 后 MIE 应恢复为 MPIE=1")
	}
	if ms&isa.MstatusMPIE == 0 {
		t.Error("mret 后 MPIE 应置 1")
	}
	if (ms&isa.MstatusMPP)>>isa.MstatusMPPShift != uint64(PrivU) {
		t.Errorf("mret 后 MPP=%d，期望 U(0)", (ms&isa.MstatusMPP)>>isa.MstatusMPPShift)
	}
}

// TestSRETRestoresState 校验 sret 的 sstatus 搬移与 PC 恢复。
func TestSRETRestoresState(t *testing.T) {
	c := newTestCore(t, 0x10200073) // sret
	c.Priv = PrivS
	c.csrPoke(isa.CSRMstatus, isa.MstatusSPP|isa.MstatusSPIE) // SPP=S，SPIE=1
	c.csrPoke(isa.CSRSepc, testBase+0x80)
	if err := c.Step(); err != nil {
		t.Fatalf("sret 失败: %v", err)
	}
	if c.Priv != PrivS {
		t.Errorf("sret 后特权级=%v，期望 S（SPP=1）", c.Priv)
	}
	if c.PC != testBase+0x80 {
		t.Errorf("sret 后 PC=%#x，期望 %#x", c.PC, testBase+0x80)
	}
	ms := c.csrPeek(isa.CSRMstatus)
	if ms&isa.MstatusSIE == 0 {
		t.Error("sret 后 SIE 应恢复为 SPIE=1")
	}
	if ms&isa.MstatusSPP != 0 {
		t.Error("sret 后 SPP 应清零（回到 U）")
	}
}

// TestTraceRecordFields 校验 trace JSONL 的字段名与内容（契约 §4 冻结 schema）。
func TestTraceRecordFields(t *testing.T) {
	bus := newBusWithRAM(t)
	ram := bus.RamAt(testBase)
	// addi a0, x0, 0x7f ; sd a0, 0(sp)（sp=0 → 越界写入，改用有效地址）
	ram.Store(0, 4, uint64(0x07f00513))
	ram.Store(4, 4, uint64(0x00013023)) // sd x0, 0(sp)? 仅用于产生访存记录

	var buf bytes.Buffer
	tr := trace.NewWriter(&buf)
	cfg := DefaultConfig()
	cfg.BootPC = testBase
	c := New(cfg, bus, tr)

	if err := c.Step(); err != nil {
		t.Fatalf("addi 失败: %v", err)
	}
	if err := tr.Flush(); err != nil {
		t.Fatalf("flush 失败: %v", err)
	}

	line := strings.TrimSpace(buf.String())
	if line == "" {
		t.Fatal("trace 为空")
	}
	var rec map[string]any
	if err := json.Unmarshal([]byte(line), &rec); err != nil {
		t.Fatalf("trace 不是合法 JSON: %v（内容 %q）", err, line)
	}
	// 契约字段必须存在（rd/wdata 存在且非 null，因为 addi 有写回）。
	for _, k := range []string{"seq", "hart", "pc", "insn", "len", "rd", "wdata", "priv"} {
		if _, ok := rec[k]; !ok {
			t.Errorf("trace 缺少字段 %q（记录：%s）", k, line)
		}
	}
	if rec["pc"].(float64) != float64(testBase) {
		t.Errorf("pc=%v，期望 %d", rec["pc"], testBase)
	}
	if rec["len"].(float64) != 4 {
		t.Errorf("len=%v，期望 4", rec["len"])
	}
	if rec["rd"].(float64) != 10 {
		t.Errorf("rd=%v，期望 10", rec["rd"])
	}
	if rec["wdata"].(float64) != 0x7f {
		t.Errorf("wdata=%v，期望 0x7f", rec["wdata"])
	}
	// 无访存/CSR/异常的指令不应出现这些键（null 字段省略）。
	for _, k := range []string{"mem", "csr", "trap"} {
		if _, ok := rec[k]; ok {
			t.Errorf("trace 不应包含 %q，实际记录：%s", k, line)
		}
	}
}

// TestTraceTrapRecord 校验异常记录的 trap 对象字段。
func TestTraceTrapRecord(t *testing.T) {
	bus := newBusWithRAM(t)
	ram := bus.RamAt(testBase)
	ram.Store(0, 4, uint64(0x00003007)) // fld（非法）

	var buf bytes.Buffer
	tr := trace.NewWriter(&buf)
	cfg := DefaultConfig()
	cfg.BootPC = testBase
	c := New(cfg, bus, tr)
	if err := c.Step(); err != nil {
		t.Fatalf("执行失败: %v", err)
	}
	tr.Flush()

	var rec struct {
		Trap *struct {
			Cause uint64 `json:"cause"`
			Tval  uint64 `json:"tval"`
			Epc   uint64 `json:"epc"`
			Mode  uint8  `json:"mode"`
		} `json:"trap"`
		Instret *uint64 `json:"instret"`
	}
	if err := json.Unmarshal([]byte(strings.TrimSpace(buf.String())), &rec); err != nil {
		t.Fatalf("trace 解析失败: %v", err)
	}
	if rec.Trap == nil {
		t.Fatal("异常指令的 trace 必须包含 trap 对象")
	}
	if rec.Trap.Cause != isa.CauseIllegalInsn {
		t.Errorf("trap.cause=%d，期望 %d", rec.Trap.Cause, isa.CauseIllegalInsn)
	}
	if rec.Trap.Tval != 0x00003007 {
		t.Errorf("trap.tval=0x%x，期望 0x3007", rec.Trap.Tval)
	}
	if rec.Trap.Epc != testBase {
		t.Errorf("trap.epc=0x%x，期望 0x%x", rec.Trap.Epc, testBase)
	}
	if rec.Trap.Mode != uint8(PrivM) {
		t.Errorf("trap.mode=%d，期望 %d", rec.Trap.Mode, PrivM)
	}
}

// newBusWithRAM 构造仅含测试 RAM 的总线。
func newBusWithRAM(t *testing.T) *mem.Bus {
	t.Helper()
	bus := mem.NewBus()
	if ram := bus.AddRAM(testBase, testSize); ram.Size != testSize {
		t.Fatalf("RAM 分配失败：期望 %d，实际 %d", testSize, ram.Size)
	}
	return bus
}

// TestAllInScopeHaveHandlers 是契约 §5 的硬门：isa.Entries 中每条 in-scope
// 指令必须有同名 handler，或显式归属到其它任务轨（OwnerTrack != ""）。
func TestAllInScopeHaveHandlers(t *testing.T) {
	var missing []string
	for _, e := range isa.Entries {
		if handlerFor(e.Name) != nil {
			continue
		}
		if OwnerTrack(e.Name) != "" {
			continue
		}
		missing = append(missing, e.Name+"("+e.Ext+")")
	}
	if len(missing) > 0 {
		t.Fatalf("%d 条 in-scope 指令缺少执行器且未登记豁免：%s",
			len(missing), strings.Join(missing, ", "))
	}
}

// TestRegisteredHandlersExistInTable 反向校验：注册的每个名字都必须在译码表中
// 存在，否则该执行器永远不会被触发（典型的拼写错误）。
func TestRegisteredHandlersExistInTable(t *testing.T) {
	for _, n := range RegisteredNames() {
		if isa.FindByName(n) == nil {
			t.Errorf("注册了译码表中不存在的执行器 %q", n)
		}
	}
}

// TestOwnerTrack 校验豁免归属判定的代表性样本。
func TestOwnerTrack(t *testing.T) {
	cases := map[string]string{
		"add":       "",       // CORE
		"ecall":     "",       // CORE
		"csrrw":     "CSR",    // Zicsr：靠名字前缀（生成表把它归在 "I" 下）
		"c.addi":    "EXPAND", // 压缩指令由 ExpandCompressed 展开，无 handler
		"mul":       "MA",
		"amoadd.w":  "MA",
		"flw":       "FP",
		"fadd.s":    "FP",
		"vadd.vv":   "VEC",
		"cbo.clean": "Zicbom", // 生成表带入但本波次未分配轨：返回扩展名作为豁免标签
		"slli.uw":   "",       // Zb* 已由 CORE 轨提供执行器，缺口必须报错
		"clz":       "",
		"bseti":     "",
		"clmul":     "",
		"pack":      "",
		"czero.eqz": "",
		// 注意：XThead 条目由 XT 轨自行注册（Ext="XThead"），生成表不含；
		// 合表后 OwnerTrack 会经 Ext 分支返回 "XT"。
	}
	for name, want := range cases {
		if got := OwnerTrack(name); got != want {
			t.Errorf("OwnerTrack(%q)=%q，期望 %q", name, got, want)
		}
	}
}
