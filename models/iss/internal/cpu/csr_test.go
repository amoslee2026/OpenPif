// 本文件测试 CSR 框架与 6 条 CSR 指令：特权级检查、只读拒绝、WARL 归一、
// 计算型寄存器视图、计数器授权链，以及非法 CSR 访问的异常报告。
//
// 约定：指令以机器码形式直接铺进 RAM（与 exec_rv64i_test.go 一致），
// 从而同时覆盖「编码 → 译码 → 执行 → CSR 落库」整条链路。
//
// @spec-ref R3S1 §4.6、§19.1–§19.3；spec/design/iss_matrix_csr.md；
// spec/design/assumptions.md#A-29、#A-30、#A-32、#A-33
package cpu

import (
	"testing"

	"openpif/iss/internal/isa"
)

// encCSR 编码一条 CSR 指令。funct3 区分指令：1=csrrw、2=csrrs、3=csrrc、
// 5=csrrwi、6=csrrsi、7=csrrci；rs1 在立即数形式下同时携带 5 位 zimm。
func encCSR(funct3 uint32, rd, rs1 uint8, csr uint16) uint32 {
	return uint32(csr)<<20 | uint32(rs1)<<15 | funct3<<12 | uint32(rd)<<7 | 0x73
}

// TestCSRMatrixReadyCoverage 校验矩阵中所有 READY 的 CSR 都已登记。
// 未登记 = 合法程序访问会被误判为非法指令异常（A-30 的反面）。
func TestCSRMatrixReadyCoverage(t *testing.T) {
	addrs := map[string]uint16{
		// M 模式（表 4.3）
		"mvendorid": isa.CSRMvendorid, "marchid": isa.CSRMarchid,
		"mimpid": isa.CSRMimpid, "mhartid": isa.CSRMhartid,
		"mconfigptr": csrMconfigptr, "mstatus": isa.CSRMstatus,
		"misa": isa.CSRMisa, "medeleg": isa.CSRMedeleg,
		"mideleg": isa.CSRMideleg, "mie": isa.CSRMie, "mtvec": isa.CSRMtvec,
		"mcounteren": isa.CSRMcounteren, "mscratch": isa.CSRMscratch,
		"mepc": isa.CSRMepc, "mcause": isa.CSRMcause, "mtval": isa.CSRMtval,
		"mip": isa.CSRMip, "menvcfg": isa.CSRMenvcfg, "mseccfg": csrMseccfg,
		"mcycle": isa.CSRMcycle, "minstret": isa.CSRMinstret,
		"mcountinhibit": isa.CSRMcountinhibit, "mrvbr": csrMrvbr,
		"mxstatus": isa.CSRMxstatus,
		// S 模式（表 4.4）
		"sstatus": isa.CSRSstatus, "sie": isa.CSRSie, "stvec": isa.CSRStvec,
		"scounteren": isa.CSRScounteren, "senvcfg": csrSenvcfg,
		"sscratch": isa.CSRSscratch, "sepc": isa.CSRSepc,
		"scause": isa.CSRScause, "stval": isa.CSRStval, "sip": isa.CSRSip,
		"satp": isa.CSRSatp, "stimecmp": csrStimecmp,
		"scycle": csrScycle, "sinstret": csrSinstret,
		// U 模式（表 4.5）
		"fflags": isa.CSRFflags, "frm": isa.CSRFrm, "fcsr": isa.CSRFcsr,
		"cycle": isa.CSRCycle, "time": isa.CSRTime, "instret": isa.CSRInstret,
		"vstart": isa.CSRVstart, "vxsat": isa.CSRVxsat, "vxrm": isa.CSRVxrm,
		"vcsr": isa.CSRVcsr, "vl": isa.CSRVL, "vtype": isa.CSRVtype,
		"vlenb": isa.CSRVlenb,
	}
	for name, a := range addrs {
		if _, ok := CSRDefs[a]; !ok {
			t.Errorf("%s（%#03x）未登记", name, a)
		}
	}
	// pmpcfg 只实现偶数号（RV64 无奇数号影子）且只到表项数为止、
	// pmpaddr 只实现 0..PMP_ENTRIES-1（A-157/A-217）；越界地址必须**不登记**
	// （不登记 ⇒ 读写都投递非法指令，与 RTL f_is_pmpcfg/f_is_pmpaddr 一致）。
	// mhpmcounter/mhpmevent 3..31、hpmcounter 3..31 全范围必须登记。
	pmpEntries := DefaultPMPConfig().Entries
	for a := range pmpEntries / 8 {
		if _, ok := CSRDefs[csrPmpcfgBase+2*uint16(a)]; !ok {
			t.Errorf("pmpcfg%d（%#03x）未登记", 2*a, csrPmpcfgBase+2*uint16(a))
		}
	}
	if _, ok := CSRDefs[csrPmpcfgBase+2*uint16(pmpEntries/8)]; ok {
		t.Errorf("pmpcfg%d 超出实现表项数却已登记", pmpEntries/8)
	}
	if _, ok := CSRDefs[csrPmpcfgBase+1]; ok {
		t.Error("pmpcfg1（0x3a1）在 RV64 下不存在，不应登记")
	}
	for a := range pmpEntries {
		if _, ok := CSRDefs[csrPmpaddrBase+uint16(a)]; !ok {
			t.Errorf("pmpaddr%d 未登记", a)
		}
	}
	if _, ok := CSRDefs[csrPmpaddrBase+uint16(pmpEntries)]; ok {
		t.Errorf("pmpaddr%d 超出实现表项数却已登记", pmpEntries)
	}
	for i := uint16(3); i < 32; i++ {
		if _, ok := CSRDefs[csrMhpmcounter3+i-3]; !ok {
			t.Errorf("mhpmcounter%d 未登记", i)
		}
		if _, ok := CSRDefs[csrMhpmevent3+i-3]; !ok {
			t.Errorf("mhpmevent%d 未登记", i)
		}
		if _, ok := CSRDefs[isa.CSRCycle+i]; !ok {
			t.Errorf("hpmcounter%d 未登记", i)
		}
	}
}

// TestCSRPrivilegeLevels 校验 M/S/U 三模式对 CSR 的访问边界。
func TestCSRPrivilegeLevels(t *testing.T) {
	t.Run("S 访问 M CSR", func(t *testing.T) {
		w := encCSR(2, 10, 0, isa.CSRMscratch) // csrrs a0, mscratch, x0
		c := newTestCore(t, w)
		c.Priv = PrivS
		if err := c.Step(); err != nil {
			t.Fatalf("Step: %v", err)
		}
		if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
			t.Fatalf("mcause=%d，期望 2（非法指令）", got)
		}
		if got := c.csrPeek(isa.CSRMtval); got != uint64(w) {
			t.Errorf("mtval=%#x，期望指令编码 %#x", got, w)
		}
		if c.Priv != PrivM {
			t.Errorf("非法访问应进 M 模式，实际 %v", c.Priv)
		}
	})

	t.Run("U 访问 S CSR", func(t *testing.T) {
		w := encCSR(1, 10, 0, isa.CSRSscratch) // csrrw a0, sscratch, x0
		c := newTestCore(t, w)
		c.Priv = PrivU
		if err := c.Step(); err != nil {
			t.Fatalf("Step: %v", err)
		}
		if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
			t.Errorf("mcause=%d，期望 2", got)
		}
	})

	t.Run("U 访问 M CSR", func(t *testing.T) {
		w := encCSR(1, 10, 0, isa.CSRMstatus)
		c := newTestCore(t, w)
		c.Priv = PrivU
		if err := c.Step(); err != nil {
			t.Fatalf("Step: %v", err)
		}
		if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
			t.Errorf("mcause=%d，期望 2", got)
		}
	})

	t.Run("M 访问 S CSR 合法", func(t *testing.T) {
		w := encCSR(1, 10, 11, isa.CSRSscratch) // csrrw a0, sscratch, a1
		c := newTestCore(t, w)
		c.X[11] = 0x1234
		if err := c.Step(); err != nil {
			t.Fatalf("Step: %v", err)
		}
		if got := c.csrPeek(isa.CSRSscratch); got != 0x1234 {
			t.Errorf("sscratch=%#x，期望 0x1234", got)
		}
		if c.X[10] != 0 {
			t.Errorf("csrrw 的读回值=%#x，期望 0", c.X[10])
		}
	})

	t.Run("U 访问 fflags 受 FS 约束", func(t *testing.T) {
		w := encCSR(2, 10, 0, isa.CSRFflags) // csrrs a0, fflags, x0
		c := newTestCore(t, w)
		c.Priv = PrivU
		if err := c.Step(); err != nil {
			t.Fatalf("Step: %v", err)
		}
		if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
			t.Fatalf("FS=0 时访问 fflags 应非法，mcause=%d", got)
		}

		c2 := newTestCore(t, w)
		c2.Priv = PrivU
		if !c2.CSRWrite(isa.CSRMstatus, 1<<13) { // FS=01（Initial）
			t.Fatal("写 mstatus.FS 失败")
		}
		if err := c2.Step(); err != nil {
			t.Fatalf("Step: %v", err)
		}
		if got := c2.csrPeek(isa.CSRMcause); got != 0 {
			t.Errorf("FS≠0 时访问 fflags 不应异常，mcause=%d", got)
		}
	})
}

// TestCSRReadOnly 校验只读 CSR：读合法（含 csrrs 源为 0 的读路径），写非法。
func TestCSRReadOnly(t *testing.T) {
	// csrrs a0, mvendorid, x0：只读不写，不得报异常。
	w := encCSR(2, 10, 0, isa.CSRMvendorid)
	c := newTestCore(t, w)
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if got := c.X[10]; got != mvendoridValue {
		t.Errorf("mvendorid=%#x，期望 %#x", got, mvendoridValue)
	}
	if got := c.csrPeek(isa.CSRMcause); got != 0 {
		t.Errorf("只读 CSR 的读不应异常，mcause=%d", got)
	}

	// csrrw a0, mvendorid, a1：写只读 CSR → 非法指令。
	w = encCSR(1, 10, 11, isa.CSRMvendorid)
	c = newTestCore(t, w)
	c.X[11] = 0xdead
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
		t.Errorf("写只读 CSR 应非法，mcause=%d", got)
	}

	// misa 是 M-RW 编码但"写无效、不报异常"（手册 §19.1.2.2，A-32）。
	if !c.CSRWrite(isa.CSRMisa, 0) {
		t.Error("写 misa 应合法（无效果）")
	}
	if v, _ := c.CSRRead(isa.CSRMisa); v != misaValue {
		t.Errorf("misa=%#x，期望常量 %#x", v, misaValue)
	}
	// cycle 地址编码为只读（bits[11:10]=11b）：写必须被拒。
	if c.CSRWrite(isa.CSRCycle, 1) {
		t.Error("写 cycle 应被拒绝（地址只读）")
	}
}

// TestCSRNoWritebackOnTrap 校验写失败（只读 CSR）时 rd 不被修改：
// 异常指令不得改变架构状态，trace 也不应出现写回记录。
func TestCSRNoWritebackOnTrap(t *testing.T) {
	for _, w := range []uint32{
		encCSR(1, 10, 11, isa.CSRMvendorid), // csrrw：写只读
		encCSR(2, 10, 11, isa.CSRMvendorid), // csrrs：源非 0 → 需要写
	} {
		c := newTestCore(t, w)
		c.X[10] = 0xAAAA
		c.X[11] = 1
		if err := c.Step(); err != nil {
			t.Fatalf("Step: %v", err)
		}
		if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
			t.Fatalf("指令 %#x：mcause=%d，期望 2", w, got)
		}
		if c.X[10] != 0xAAAA {
			t.Errorf("指令 %#x：rd=%#x，异常指令不应写回", w, c.X[10])
		}
		if c.lastRdValid {
			t.Errorf("指令 %#x：trace 不应记录写回", w)
		}
	}
}

// TestCSRWARL 校验 WARL 归一：mepc[0]、mstatus 只读位与 MPP 保留编码、pmpcfg 的 A 字段。
func TestCSRWARL(t *testing.T) {
	c := newTestCore(t)

	// mepc bit0 恒 0（16 位对齐，PDF p372）。
	c.CSRWrite(isa.CSRMepc, 0x8000_0001)
	if got := c.csrPeek(isa.CSRMepc); got != 0x8000_0000 {
		t.Errorf("mepc=%#x，期望 bit0 被清零", got)
	}

	// mstatus：UXL/SXL 恒 2、XS 恒 0（只读位不落库，由 Read 钩子拼装）。
	c.CSRWrite(isa.CSRMstatus, 1<<32|3<<15|isa.MstatusSIE)
	arch, _ := c.CSRRead(isa.CSRMstatus)
	if arch&(3<<32) != 2<<32 {
		t.Errorf("UXL=%b，期望 2", (arch>>32)&3)
	}
	if arch&(3<<34) != 2<<34 {
		t.Errorf("SXL=%b，期望 2", (arch>>34)&3)
	}
	if arch&isa.MstatusXS != 0 {
		t.Errorf("XS=%b，期望 0", (arch>>15)&3)
	}
	if arch&isa.MstatusSIE == 0 {
		t.Error("SIE 应写入成功")
	}
	if c.csrPeek(isa.CSRMstatus)&(3<<32) != 0 {
		t.Error("只读 UXL 不应落库")
	}

	// MPP=2'b10 是保留编码：保持原值（复位值 M）。
	c.csrPoke(isa.CSRMstatus, uint64(PrivS)<<isa.MstatusMPPShift)
	c.CSRWrite(isa.CSRMstatus, 2<<isa.MstatusMPPShift)
	if mpp := (c.csrPeek(isa.CSRMstatus) & isa.MstatusMPP) >> isa.MstatusMPPShift; mpp != uint64(PrivS) {
		t.Errorf("MPP=%b，期望保持 S（1）", mpp)
	}

	// SD 是只读计算位：FS=dirty 时读回置位，写入 SD 无效。
	c.CSRWrite(isa.CSRMstatus, isa.FSDirty<<13)
	c.CSRWrite(isa.CSRMstatus, isa.FSDirty<<13|mstatusSDMask)
	if v, _ := c.CSRRead(isa.CSRMstatus); v&mstatusSDMask == 0 {
		t.Error("FS=dirty 时 SD 应置位")
	}
	if got := c.csrPeek(isa.CSRMstatus); got&mstatusSDMask != 0 {
		t.Error("SD 不应被落库（只读计算位）")
	}

	// pmpcfg：A=2'b10（NA4）不被支持，归一为 OFF（表 6.7）；A=2'b11（NAPOT）保留。
	c.CSRWrite(isa.CSRPmpcfg0, 0x10) // A=2'b10（NA4）
	if got := c.csrPeek(isa.CSRPmpcfg0); got != 0 {
		t.Errorf("pmpcfg0=%#x，期望 NA4 归一为 OFF", got)
	}
	c.CSRWrite(isa.CSRPmpcfg0, 0x1f) // L=0,A=NAPOT,R/W/X=1
	if got := c.csrPeek(isa.CSRPmpcfg0); got != 0x1f {
		t.Errorf("pmpcfg0=%#x，期望 0x1f", got)
	}

	// pmpaddr：仅低 38 位（PA[39:2]，与 RTL `openpif_pmp` 的 PMP_ADDR_W 一致）有效；
	// 写 -1 读回 0x3F_FFFF_FFFF。
	const want38 = uint64(1)<<38 - 1
	c.CSRWrite(isa.CSRPmpaddr0, ^uint64(0))
	if got := c.csrPeek(isa.CSRPmpaddr0); got != want38 {
		t.Errorf("pmpaddr0=%#x，期望 %#x（38 bit 全 1）", got, want38)
	}
	if pmpaddrMask != want38 {
		t.Errorf("pmpaddrMask=%#x，必须与 RTL PMP_ADDR_W=38 一致", pmpaddrMask)
	}
}

// TestCSRViews 校验计算型寄存器视图：sstatus 映射 mstatus、sie/sip 受 mideleg 约束。
func TestCSRViews(t *testing.T) {
	c := newTestCore(t)

	// sstatus 是 mstatus 的投影：写 sstatus.SIE 影响 mstatus.SIE。
	c.CSRWrite(isa.CSRSstatus, isa.MstatusSIE|isa.MstatusSPP)
	if c.csrPeek(isa.CSRMstatus)&isa.MstatusSIE == 0 {
		t.Error("写 sstatus.SIE 未传播到 mstatus")
	}
	if v, _ := c.CSRRead(isa.CSRSstatus); v&isa.MstatusSPP == 0 {
		t.Error("sstatus.SPP 读回应为 1")
	}
	if v, _ := c.CSRRead(isa.CSRSstatus); v&(3<<32) != 2<<32 {
		t.Errorf("sstatus.UXL=%b，期望 2", (v>>32)&3)
	}

	// sie 只暴露被 mideleg 委托的位，写入未委托位无效。
	if !c.CSRWrite(isa.CSRMideleg, 1<<intrBitSSI) {
		t.Fatal("写 mideleg 失败")
	}
	c.CSRWrite(isa.CSRSie, 1<<intrBitSSI|1<<intrBitMEI)
	if v, _ := c.CSRRead(isa.CSRSie); v != 1<<intrBitSSI {
		t.Errorf("sie=%#x，期望仅 SSIE 位（%#x）", v, 1<<intrBitSSI)
	}
	if c.csrPeek(isa.CSRMie)&(1<<intrBitMEI) != 0 {
		t.Error("未委托的 MEIE 不应被 sie 写入")
	}

	// sip 同理：只有被委托的中断位可经 sip 写入。
	c.CSRWrite(isa.CSRSip, 1<<intrBitSSI|1<<intrBitSTI)
	if v, _ := c.CSRRead(isa.CSRSip); v != 1<<intrBitSSI {
		t.Errorf("sip=%#x，期望仅 SSIP 位", v)
	}
}

// TestCSRCounters 校验 cycle/instret 的读值与计数器授权链（A-33）。
func TestCSRCounters(t *testing.T) {
	w := encCSR(2, 10, 0, isa.CSRCycle) // csrrs a0, cycle, x0
	c := newTestCore(t, w)
	c.Priv = PrivU
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
		t.Fatalf("U 态未授权访问 cycle 应非法，mcause=%d", got)
	}

	// mcounteren[0]=1 但 scounteren[0]=0：U 态仍非法。
	c = newTestCore(t, w)
	c.Priv = PrivU
	c.CSRWrite(isa.CSRMcounteren, 1)
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
		t.Fatalf("scounteren 未授权时应非法，mcause=%d", got)
	}

	// 两级都授权：读值等于 hart 的周期计数。
	c = newTestCore(t, w)
	c.Priv = PrivU
	c.CSRWrite(isa.CSRMcounteren, 1)
	c.CSRWrite(isa.CSRScounteren, 1)
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if c.X[10] != c.Cycles {
		t.Errorf("cycle=%d，期望 %d", c.X[10], c.Cycles)
	}

	// S 态只需 mcounteren 授权。
	c = newTestCore(t, encCSR(2, 10, 0, isa.CSRInstret))
	c.Priv = PrivS
	c.CSRWrite(isa.CSRMcounteren, 1<<2)
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if c.csrPeek(isa.CSRMcause) != 0 {
		t.Errorf("S 态授权后访问 instret 不应异常，mcause=%d", c.csrPeek(isa.CSRMcause))
	}
}

// TestCSRInvalidAddress 校验未登记地址（含 pmpcfg 奇数号）产生非法指令异常。
func TestCSRInvalidAddress(t *testing.T) {
	for _, addr := range []uint16{0x7ab, 0x3a1, 0x3a3, 0x5ce, 0x10b} {
		w := encCSR(2, 10, 0, addr)
		c := newTestCore(t, w)
		if err := c.Step(); err != nil {
			t.Fatalf("地址 %#03x：Step: %v", addr, err)
		}
		if got := c.csrPeek(isa.CSRMcause); got != isa.CauseIllegalInsn {
			t.Errorf("地址 %#03x：mcause=%d，期望 2", addr, got)
		}
		if got := c.csrPeek(isa.CSRMtval); got != uint64(w) {
			t.Errorf("地址 %#03x：mtval=%#x，期望 %#x", addr, got, w)
		}
	}
}

// TestCSRInstructionSemantics 校验 6 条 CSR 指令的读写两半规则与 trace 记录。
func TestCSRInstructionSemantics(t *testing.T) {
	// csrrw a0, mscratch, a1：写新值并把旧值读回 a0。
	w := encCSR(1, 10, 11, isa.CSRMscratch)
	c := newTestCore(t, w)
	c.csrPoke(isa.CSRMscratch, 0xAA)
	c.X[11] = 0x55
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if c.X[10] != 0xAA || c.csrPeek(isa.CSRMscratch) != 0x55 {
		t.Errorf("csrrw 结果 a0=%#x mscratch=%#x，期望 0xAA/0x55",
			c.X[10], c.csrPeek(isa.CSRMscratch))
	}
	if c.lastCSR == nil {
		t.Fatal("trace 缺少 CSR 记录")
	}
	if c.lastCSR.Addr != isa.CSRMscratch || c.lastCSR.Old != 0xAA ||
		c.lastCSR.New != 0x55 || !c.lastCSR.We {
		t.Errorf("trace CSR 记录不符：%+v", *c.lastCSR)
	}

	// csrrw x0, mscratch, a1：不读 CSR，但必须写。
	c = newTestCore(t, encCSR(1, 0, 11, isa.CSRMscratch))
	c.X[11] = 0x77
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if c.csrPeek(isa.CSRMscratch) != 0x77 {
		t.Errorf("csrrw rd=x0 未写入，mscratch=%#x", c.csrPeek(isa.CSRMscratch))
	}

	// csrrs a0, mscratch, x0：只读，不改变 mscratch 且 trace 标 we=false。
	c = newTestCore(t, encCSR(2, 10, 0, isa.CSRMscratch))
	c.csrPoke(isa.CSRMscratch, 0x1234)
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if c.X[10] != 0x1234 || c.csrPeek(isa.CSRMscratch) != 0x1234 {
		t.Errorf("csrrs 只读路径错误：a0=%#x mscratch=%#x", c.X[10], c.csrPeek(isa.CSRMscratch))
	}
	if c.lastCSR == nil || c.lastCSR.We {
		t.Errorf("只读访问的 trace 应标 we=false：%+v", c.lastCSR)
	}

	// csrrc a0, mscratch, a1：清除位。
	c = newTestCore(t, encCSR(3, 10, 11, isa.CSRMscratch))
	c.csrPoke(isa.CSRMscratch, 0xFF)
	c.X[11] = 0x0F
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if c.csrPeek(isa.CSRMscratch) != 0xF0 {
		t.Errorf("csrrc 结果=%#x，期望 0xF0", c.csrPeek(isa.CSRMscratch))
	}

	// csrrwi a0, mscratch, 5：立即数形式写入 5。
	c = newTestCore(t, encCSR(5, 10, 5, isa.CSRMscratch))
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if c.csrPeek(isa.CSRMscratch) != 5 || c.X[10] != 0 {
		t.Errorf("csrrwi 结果 a0=%#x mscratch=%#x，期望 0/5", c.X[10], c.csrPeek(isa.CSRMscratch))
	}

	// csrrsi a0, mscratch, 0：立即数为 0 → 不写。
	c = newTestCore(t, encCSR(6, 10, 0, isa.CSRMscratch))
	c.csrPoke(isa.CSRMscratch, 0x10)
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if c.csrPeek(isa.CSRMscratch) != 0x10 {
		t.Errorf("csrrsi uimm=0 不应写，mscratch=%#x", c.csrPeek(isa.CSRMscratch))
	}

	// csrrci a0, mscratch, 3：清除低两位。
	c = newTestCore(t, encCSR(7, 10, 3, isa.CSRMscratch))
	c.csrPoke(isa.CSRMscratch, 0xFF)
	if err := c.Step(); err != nil {
		t.Fatalf("Step: %v", err)
	}
	if c.csrPeek(isa.CSRMscratch) != 0xFC {
		t.Errorf("csrrci 结果=%#x，期望 0xFC", c.csrPeek(isa.CSRMscratch))
	}
}

// TestCSRMcorPulse 校验 mcor 操作位的 as-built 语义：写入值不落库（读回恒 0），
// 写 1 只在**下一拍**产生一次单拍脉冲（RTL `o_mcor_pulse`；I-119），写 0 不产生
// 脉冲，且脉冲只维持一个 Step。
func TestCSRMcorPulse(t *testing.T) {
	c := newTestCore(t,
		0x00100293,                // addi t0, x0, 1
		encCSR(1, 0, 5, csrMcor),  // csrw mcor, t0
		encCSR(2, 10, 0, csrMcor), // csrr a0, mcor
		0x00700593,                // addi a1, x0, 7
		encCSR(1, 0, 0, csrMcor),  // csrw mcor, x0
		encCSR(2, 12, 0, csrMcor), // csrr a2, mcor
	)
	if v, _ := c.CSRRead(csrMcor); v != 0 {
		t.Fatalf("mcor 复位值=%#x，期望 0", v)
	}

	// 每条指令执行后的脉冲采样：只有写 1 的指令之后的下一拍为 1。
	pulses := make([]uint64, 0, 6)
	for range 6 {
		stepN(t, c, 1)
		pulses = append(pulses, c.McorPulse)
	}
	want := []uint64{0, 1, 0, 0, 0, 0}
	for i := range want {
		if pulses[i] != want[i] {
			t.Fatalf("第 %d 条指令后的 mcor 脉冲=%#x，期望 %d（脉冲序列 %v）",
				i, pulses[i], want[i], pulses)
		}
	}
	if c.X[10] != 0 {
		t.Errorf("写 1 后 csrr a0, mcor=%#x，期望读回 0", c.X[10])
	}
	if c.X[12] != 0 {
		t.Errorf("csrw 0 后 csrr a2, mcor=%#x，期望读回 0", c.X[12])
	}
	if v, _ := c.CSRRead(csrMcor); v != 0 {
		t.Errorf("mcor 落库=%#x，期望恒 0（操作位自清）", v)
	}
	if got := c.csrPeek(csrMcor); got != 0 {
		t.Errorf("mcor 存储=%#x，期望不存储写入值", got)
	}
}

// TestCSRVectorState 校验矢量 CSR 与 VState 的双向映射。
func TestCSRVectorState(t *testing.T) {
	c := newTestCore(t)
	c.CSRWrite(isa.CSRVxrm, 0x2)
	c.CSRWrite(isa.CSRVxsat, 0x1)
	if v, _ := c.CSRRead(isa.CSRVcsr); v != 0x5 {
		t.Errorf("vcsr=%#x，期望 0x5（vxrm=2、vxsat=1）", v)
	}
	c.CSRWrite(isa.CSRVcsr, 0x6) // vxrm=3、vxsat=0
	if v, _ := c.CSRRead(isa.CSRVxrm); v != 3 {
		t.Errorf("vxrm=%d，期望 3", v)
	}
	c.CSRWrite(isa.CSRVstart, 0xFF)
	if v, _ := c.CSRRead(isa.CSRVstart); v != vstartMask {
		t.Errorf("vstart=%#x，期望 %#x（VLEN=128 → 7 位）", v, vstartMask)
	}
	if v, _ := c.CSRRead(isa.CSRVlenb); v != 16 {
		t.Errorf("vlenb=%d，期望 16", v)
	}
	if c.CSRWrite(isa.CSRVL, 4) {
		t.Error("vl 只读，写应被拒绝")
	}
}

// TestCSRStatusDirtyAggregation 校验 FS/VS 置脏与 SD 的只读汇总（csr.md §2.1）：
//
//   - MarkFSDirty/MarkVSDirty 把对应 2 位字段写成 Dirty(11b)，且不改动其它字段；
//   - SD(bit63) 是 FS/VS/XS 的只读汇总，在 mstatus 与 sstatus 读值上同步可见；
//   - SD 不可写：直接写 mstatus/sstatus 的 SD 位既不落库也不影响读值；
//   - 清 FS 后若 VS 仍 Dirty，SD 保持为 1；两者都清掉后 SD 归零。
//
// 置脏入口由 core.go 的浮点/向量执行路径调用（见 MarkFSDirty 的注释）。
func TestCSRStatusDirtyAggregation(t *testing.T) {
	c := newTestCore(t)
	read := func(a uint16) uint64 { v, _ := c.CSRRead(a); return v }

	// 复位：FS/VS/XS 全 Off，SD=0。
	if v := read(isa.CSRMstatus); v&mstatusSDMask != 0 ||
		v&isa.MstatusFS != 0 || v&mstatusVS != 0 || v&isa.MstatusXS != 0 {
		t.Fatalf("复位 mstatus=%#x，期望 FS/VS/XS=0 且 SD=0", v)
	}

	// MarkFSDirty：FS=11b，mstatus/sstatus 的 SD 同时置位，MPP 不受影响。
	mpp := read(isa.CSRMstatus) & isa.MstatusMPP
	c.MarkFSDirty()
	v := read(isa.CSRMstatus)
	if got := (v & isa.MstatusFS) >> mstatusFSShift; got != stateDirty {
		t.Errorf("MarkFSDirty 后 FS=%b，期望 %b", got, stateDirty)
	}
	if v&mstatusSDMask == 0 {
		t.Error("FS=Dirty 时 mstatus.SD 应为 1")
	}
	if v := read(isa.CSRSstatus); v&mstatusSDMask == 0 {
		t.Error("FS=Dirty 时 sstatus.SD 应为 1")
	}
	if got := read(isa.CSRMstatus) & isa.MstatusMPP; got != mpp {
		t.Errorf("MarkFSDirty 改动了 MPP：%#x → %#x", mpp, got)
	}

	// 幂等：已是 Dirty 时重复调用不改变落库值（避免每条指令都走一次 CSR 写）。
	before := c.csrPeek(isa.CSRMstatus)
	c.MarkFSDirty()
	if after := c.csrPeek(isa.CSRMstatus); after != before {
		t.Errorf("重复 MarkFSDirty 改变落库值：%#x → %#x", before, after)
	}

	// MarkVSDirty：VS 占用厂商私有位 [10:9]，XS 恒 0。
	c.MarkVSDirty()
	v = read(isa.CSRMstatus)
	if got := (v & mstatusVS) >> mstatusVSShift; got != stateDirty {
		t.Errorf("MarkVSDirty 后 VS=%b，期望 %b", got, stateDirty)
	}
	if v&isa.MstatusXS != 0 {
		t.Errorf("XS=%b，手册规定恒 0", (v>>mstatusXSShift)&3)
	}

	// 只清 FS：VS 仍 Dirty → SD 保持 1；再清 VS → SD 归零。
	c.CSRWrite(isa.CSRMstatus, c.csrPeek(isa.CSRMstatus)&^isa.MstatusFS)
	if v := read(isa.CSRMstatus); v&mstatusSDMask == 0 {
		t.Error("仅清 FS 时（VS 仍 Dirty）SD 应保持 1")
	}
	c.CSRWrite(isa.CSRMstatus, c.csrPeek(isa.CSRMstatus)&^mstatusVS)
	if v := read(isa.CSRMstatus); v&mstatusSDMask != 0 {
		t.Error("FS/VS 都清掉后 SD 应归零")
	}

	// SD 只读：写 mstatus 或 sstatus 的 SD 位都无效（不落库、读回 0）。
	c.CSRWrite(isa.CSRMstatus, mstatusSDMask)
	if c.csrPeek(isa.CSRMstatus)&mstatusSDMask != 0 {
		t.Error("SD 不应被落库（只读计算位）")
	}
	c.CSRWrite(isa.CSRSstatus, mstatusSDMask)
	if v := read(isa.CSRMstatus); v&mstatusSDMask != 0 {
		t.Error("经 sstatus 也不能置 SD（FS/VS=0 时读值必须为 0）")
	}
}

// TestCSRStatusReadOnlyView 锁定 rv64mi/rv64si-p-csr 依赖的只读视图：
// misa 常量（含 F 位，A-32）、UXL/SXL 恒 2、SPP 复位值 1（A-97）与 SPP 可写性。
func TestCSRStatusReadOnlyView(t *testing.T) {
	c := newTestCore(t)
	read := func(a uint16) uint64 { v, _ := c.CSRRead(a); return v }

	// misa 是手册复位值常量；F 位（'F'-'A'=5）为 1 是该常量的组成部分（A-32）。
	// rv64mi-p-csr 第 13 项要求：misa.F=1 时测试二进制必须带 F 编译，属测试侧约束。
	if v := read(isa.CSRMisa); v != misaValue {
		t.Errorf("misa=%#x，期望 %#x", v, misaValue)
	}
	if read(isa.CSRMisa)&(1<<('F'-'A')) == 0 {
		t.Error("misa.F 应为 1（A-32：misa.D/F 为信息性字段）")
	}

	// UXL/SXL 只读常量 2（RV64）：写不进去，mstatus 与 sstatus 的投影一致。
	c.CSRWrite(isa.CSRMstatus, 1<<32|1<<34)
	v := read(isa.CSRMstatus)
	if v&mstatusUXLMask != mstatusUXLValue {
		t.Errorf("UXL=%b，期望 2", (v>>32)&3)
	}
	if v&mstatusSXLMask != mstatusSXLValue {
		t.Errorf("SXL=%b，期望 2", (v>>34)&3)
	}
	if v := read(isa.CSRSstatus); v&mstatusUXLMask != mstatusUXLValue {
		t.Errorf("sstatus.UXL=%b，期望 2", (v>>32)&3)
	}

	// SPP 复位值 = 1（A-97：手册 p367 明示，偏离规范默认 0）。
	// 用全新的 hart 检查：上面的 mstatus 写已经把 SPP 清掉了。
	fresh := newTestCore(t)
	if fresh.csrPeek(isa.CSRMstatus)&isa.MstatusSPP == 0 {
		t.Error("mstatus.SPP 复位应为 1（A-97）")
	}
	// SPP 可写：csr 测试用 csrc sstatus,SPP 选择 mret 的返回模式。
	c.CSRWrite(isa.CSRSstatus, 0)
	if c.csrPeek(isa.CSRMstatus)&isa.MstatusSPP != 0 {
		t.Error("清 sstatus.SPP 后 mstatus.SPP 应为 0")
	}
	c.CSRWrite(isa.CSRSstatus, isa.MstatusSPP)
	if v := read(isa.CSRMstatus); v&isa.MstatusSPP == 0 {
		t.Error("写 sstatus.SPP 应传播到 mstatus.SPP")
	}
}

// TestCSRTimeAdvances 校验 `time`（A-152）随执行推进（ISS 侧与 `cycle` 同源）。
//
// 只断言「单调递增 + 首读非 0」，不断言具体值：RTL 的 `time` 来自 TB 的
// mtime 计数器（`openpif_core.i_mtime`），两侧数值本就不同步，因此 `rdtime`
// 的**值不参与 lockstep 比对**（plan/lockstep.md）。
func TestCSRTimeAdvances(t *testing.T) {
	c := newTestCore(t,
		encCSR(2, 5, 0, isa.CSRTime), // csrr t0, time
		encCSR(2, 6, 0, isa.CSRTime), // csrr t1, time
		encCSR(2, 7, 0, isa.CSRTime), // csrr t2, time
	)
	for i := 0; i < 3; i++ {
		if err := c.Step(); err != nil {
			t.Fatalf("第 %d 条执行失败: %v", i+1, err)
		}
	}
	first, second, third := c.X[5], c.X[6], c.X[7]
	if first == 0 {
		t.Errorf("time 首读为 0（应已随执行推进）")
	}
	if !(first < second && second < third) {
		t.Errorf("time 未单调递增：%d, %d, %d", first, second, third)
	}
}
