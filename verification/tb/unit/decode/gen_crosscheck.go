// gen_crosscheck.go — 用 Go ISS（models/model_v2/isa）生成 decode 交叉比对语料
//
// 用法（由 verification/tb/unit/decode/run.sh 调用）
//   go run gen_crosscheck.go -out build/crosscheck.txt
//
// 产出
//   每行 36 个 token，UTF-8 文本；`#` 开头的行是注释。字段顺序见 fileHeader。
//   期望值来自两处，且**不做静默替换**：
//     1. Go ISS `isa.Decode` 的 rd/rs1/rs2/imm/class/mem/amo/csr/fp 字段（权威）；
//     2. RTL 自己的规则（fu/imm 口径/serializing/lat_class/pred_lat/cmo/fence），
//        这些在 uop_t 里没有 ISS 对应字段，由 `rtl_expect` 按 openpif_decode_pkg
//        的口径计算，并用 ISS 的 class 做一致性断言（例如 fu==LSU ⇔ class==load/store）。
//
// 交叉比对的**文档化子集**
//   ISS 只实现 RV64I + M + A + C + Zb* + Zfh（models/model_v2/isa/isa.go 头注释、
//   requirements.md §2.5 的 ISS-GAP）：F/D 的 OP-FP/FMA/FLW/FLD/FSW/FSD、
//   C.FLD/C.FSD/C.FLDSP/C.FSDSP、DRET、SINVAL/SFENCE.W.INVAL/INVAL.IR 在 ISS 里
//   是 illegal。这些族由 `tb_decode_directed.sv` 用人工期望覆盖，不进入本语料，
//   以免把「ISS 缺失」误判成 RTL 缺陷。
//
// 语料构成（确定性）
//   - RVC：穷举全部 65536 个半字，按 (quadrant, funct3, legal) 分桶，每桶取前 8 个
//     合法/前 4 个非法编码 —— 覆盖所有 C.* 形式的边界；
//   - 32 bit：固定种子（0x920）的 math/rand 生成全家族随机语料 + 保留编码反例。
//
// 退出码：0 = 语料生成成功且每条都与 ISS 自洽；1 = ISS 与请求的族不符（生成器 bug）。
package main

import (
	"flag"
	"fmt"
	"math/rand/v2"
	"os"
	"sort"

	"openpif/modelv2/isa"
)

const pcBase = 0x8000_0000

// fu 编码（与 rtl/common/openpif_types_pkg.sv 的 fu_e 一致）
const (
	fuALU  = 0
	fuBR   = 1
	fuMUL  = 2
	fuDIV  = 3
	fuLSU  = 4
	fuAMO  = 5
	fuFPU  = 6
	fuFMA  = 7
	fuFDIV = 8
	fuCSR  = 9
	fuSYS  = 10
	fuNOP  = 12
)

// lat_class / pred_lat（与 openpif_decode_pkg 一致）
const (
	latFIX1 = 0
	latMUL  = 1
	latVARLD = 2
	latVARDIV = 3
	latFIXFP = 4
	latFDIV = 5
	latSER  = 6
)

// btype（与 openpif_bpu_pkg / openpif_decode_pkg 一致）
const (
	btNone = 0
	btCond = 1
	btJal  = 2
	btJalr = 3
	btRet  = 4
)

type exp struct {
	Inst       uint32
	Fu         int
	Valid      int
	Rd         int
	Rs1        int
	Rs2        int
	Imm        uint64
	ImmChk     int
	IsLoad     int
	IsStore    int
	MemSize    int
	MemUns     int
	Amo        int
	Aq         int
	Rl         int
	CsrAddr    int
	CsrOp      int
	IsBranch   int
	IsIndirect int
	IsCall     int
	IsRet      int
	Btype      int
	FpRm       int
	RVC        int
	Len        int
	Serial     int
	Wfi        int
	Ebreak     int
	Dret       int
	IsCmo      int
	CboOp      int
	FenceI     int
	FenceTso   int
	LatClass   int
	PredLat    int
}

const fileHeader = `# 每行 35 个 token（空白分隔）：
# inst(hex) fu valid rd rs1 rs2 imm(hex,16) imm_chk is_load is_store mem_size
# mem_unsigned amo_op amo_aq amo_rl csr_addr(hex) csr_op is_branch is_indirect
# is_call is_ret btype fp_rm rvc len serializing is_wfi is_ebreak is_dret
# is_cmo cbo_op fence_i fence_tso lat_class pred_lat
`

func main() {
	out := flag.String("out", "build/crosscheck.txt", "output vector file")
	flag.Parse()

	var lines []string
	rnd := rand.New(rand.NewPCG(0x920, 0x0920))

	// ---------------------------------------------------------------
	// 1) RVC：穷举 + 分桶取样（确定性）
	// ---------------------------------------------------------------
	type bucket struct{ legal, illegal []uint32 }
	buckets := map[int]*bucket{}
	for h := range 0x10000 {
		hw := uint32(h)
		if hw&0x3 == 0x3 {
			continue // q=11 不是压缩槽
		}
		key := int((hw>>13)&0x7)*4 + int(hw&0x3)
		b := buckets[key]
		if b == nil {
			b = &bucket{}
			buckets[key] = b
		}
		_, err := isa.Decode(pcBase, hw)
		if err == nil {
			if len(b.legal) < 8 && !issGapLegal(hw) {
				b.legal = append(b.legal, hw)
			}
		} else if len(b.illegal) < 4 && !issGapRVC(hw) {
			// ISS-GAP / HINT 编码不能当 "期望非法" 语料（RTL 按契约接受）。
			b.illegal = append(b.illegal, hw)
		}
	}
	keys := make([]int, 0, len(buckets))
	for k := range buckets {
		keys = append(keys, k)
	}
	sort.Ints(keys)
	for _, k := range keys {
		b := buckets[k]
		for _, hw := range b.legal {
			lines = append(lines, mustLine(hw))
		}
		for _, hw := range b.illegal {
			lines = append(lines, mustLine(hw))
		}
	}

	// ---------------------------------------------------------------
	// 2) 32 bit 全家族随机语料
	// ---------------------------------------------------------------
	rd := func() uint32 { return uint32(1 + rnd.IntN(31)) }
	rs := func() uint32 { return uint32(1 + rnd.IntN(31)) }
	anyrd := func() uint32 { return uint32(rnd.IntN(32)) }
	imm12 := func() uint32 { return uint32(rnd.IntN(0x1000)) }
	// off 返回 bits 位、低位为 0 的随机有符号偏移（B/J 型的 pc 相对偏移）。
	off := func(bits uint) uint32 {
		lim := int32(1) << (bits - 1)
		v := int32(rnd.IntN(int(2*lim))) - lim
		return uint32(v) & (1<<bits - 1) &^ 1
	}
	add := func(w uint32, want ...isa.Class) { lines = append(lines, mustLineWant(w, want...)) }

	for range 24 {
		add(encU(0x37, rd(), imm12()<<12), isa.ClassLui)
		add(encU(0x17, anyrd(), imm12()<<12), isa.ClassAuipc)
		add(encJ(0x6f, anyrd(), off(20)), isa.ClassJal)
		add(encI(0x67, anyrd(), 0, rs(), imm12()), isa.ClassJalr)
		// 链接寄存器族（call/ret 判定）
		add(encJ(0x6f, uint32([]int{0, 1, 5, 6}[rnd.IntN(4)]), off(20)), isa.ClassJal)
		add(encI(0x67, uint32([]int{0, 1, 5}[rnd.IntN(3)]), 0,
			uint32([]int{0, 1, 5, 6}[rnd.IntN(4)]), 0), isa.ClassJalr)
		// 条件分支
		for _, f3 := range []uint32{0, 1, 4, 5, 6, 7} {
			add(encB(0x63, f3, rs(), rs(), off(12)), isa.ClassBranch)
		}
		// load/store
		for _, f3 := range []uint32{0, 1, 2, 3, 4, 5, 6} {
			add(encI(0x03, rd(), f3, rs(), imm12()), isa.ClassLoad)
		}
		for _, f3 := range []uint32{0, 1, 2, 3} {
			add(encS(0x23, f3, rs(), rs(), imm12()), isa.ClassStore)
		}
		// OP / M / Zb*
		for _, c := range []struct{ f7, f3 uint32 }{
			{0x00, 0}, {0x00, 1}, {0x00, 2}, {0x00, 3}, {0x00, 4},
			{0x00, 5}, {0x00, 6}, {0x00, 7},
			{0x20, 0}, {0x20, 5}, {0x20, 6}, {0x20, 7},
			{0x10, 2}, {0x10, 4}, {0x10, 6},
			{0x05, 4}, {0x05, 5}, {0x05, 6}, {0x05, 7},
			{0x30, 1}, {0x30, 5},
			{0x14, 1}, {0x24, 1}, {0x24, 5}, {0x34, 1},
			{0x07, 5}, {0x07, 7},
		} {
			add(encR(0x33, rd(), c.f3, rs(), rs(), c.f7), isa.ClassOp)
		}
		for _, f3 := range []uint32{0, 1, 2, 3} {
			add(encR(0x33, rd(), f3, rs(), rs(), 0x01), isa.ClassMul)
		}
		for _, f3 := range []uint32{4, 5, 6, 7} {
			add(encR(0x33, rd(), f3, rs(), rs(), 0x01), isa.ClassDiv)
		}
		for _, f3 := range []uint32{1, 2, 3} {
			add(encR(0x33, rd(), f3, rs(), rs(), 0x05), isa.ClassMul)
		}
		// OP-IMM（含 Zbb/Zbs 立即数形式）
		for _, f3 := range []uint32{0, 2, 3, 4, 6, 7} {
			add(encI(0x13, rd(), f3, rs(), imm12()), isa.ClassOpImm)
		}
		for _, c := range []struct{ imm, f3 uint32 }{
			{uint32(rnd.IntN(64)), 1},              // slli
			{0x600 | uint32(rnd.IntN(3)), 1},       // clz/ctz/cpop（f6=0x18）
			{0x604, 1}, {0x605, 1},                 // sext.b / sext.h
			{0x280 | uint32(rnd.IntN(64)), 1},      // bseti
			{0x480 | uint32(rnd.IntN(64)), 1},      // bclri
			{0x680 | uint32(rnd.IntN(64)), 1},      // binvi
			{0x000 | uint32(rnd.IntN(64)), 5},      // srli
			{0x400 | uint32(rnd.IntN(64)), 5},      // srai
			{0x600 | uint32(rnd.IntN(64)), 5},      // rori
			{0x287, 5}, {0x6b8, 5},                 // orc.b / rev8
			{0x480 | uint32(rnd.IntN(64)), 5},      // bexti
		} {
			add(encI(0x13, rd(), c.f3, rs(), c.imm), isa.ClassOpImm)
		}
		// OP-IMM-32
		add(encI(0x1b, rd(), 0, rs(), imm12()), isa.ClassOpImm32)
		add(encI(0x1b, rd(), 1, rs(), uint32(rnd.IntN(32))), isa.ClassOpImm32)
		add(encI(0x1b, rd(), 1, rs(), 0x080|uint32(rnd.IntN(64))), isa.ClassOpImm32) // slli.uw
		add(encI(0x1b, rd(), 1, rs(), 0x600|uint32(rnd.IntN(3))), isa.ClassOpImm32)  // clzw/ctzw/cpopw
		add(encI(0x1b, rd(), 5, rs(), uint32(rnd.IntN(32))), isa.ClassOpImm32)
		add(encI(0x1b, rd(), 5, rs(), 0x400|uint32(rnd.IntN(32))), isa.ClassOpImm32)
		add(encI(0x1b, rd(), 5, rs(), 0x600|uint32(rnd.IntN(32))), isa.ClassOpImm32)
		// OP-32 / M / Zba
		for _, c := range []struct{ f7, f3 uint32 }{
			{0x00, 0}, {0x00, 1}, {0x00, 5}, {0x20, 0}, {0x20, 5},
			{0x30, 1}, {0x30, 5}, {0x10, 2}, {0x10, 4}, {0x10, 6},
		} {
			add(encR(0x3b, rd(), c.f3, rs(), rs(), c.f7), isa.ClassOp32)
		}
		add(encR(0x3b, rd(), 0, rs(), 0, 0x04), isa.ClassOp32)   // add.uw
		add(encR(0x3b, rd(), 4, rs(), 0, 0x04), isa.ClassOp32)   // zext.h
		add(encR(0x3b, rd(), 0, rs(), rs(), 0x01), isa.ClassMul)  // mulw
		for _, f3 := range []uint32{4, 5, 6, 7} {
			add(encR(0x3b, rd(), f3, rs(), rs(), 0x01), isa.ClassDiv)
		}
		// AMO / LR / SC（W/D）
		for _, f3 := range []uint32{2, 3} {
			for _, f5 := range []uint32{0x00, 0x01, 0x04, 0x08, 0x0c, 0x10, 0x14, 0x18, 0x1c} {
				w := encR(0x2f, rd(), f3, rs(), rs(), f5<<2)
				add(w|uint32(rnd.IntN(2))<<26|uint32(rnd.IntN(2))<<25, isa.ClassAmo)
			}
			add(encR(0x2f, rd(), f3, rs(), 0, 0x02<<2), isa.ClassLrSc)
			add(encR(0x2f, rd(), f3, rs(), rs(), 0x03<<2), isa.ClassLrSc)
		}
		// FENCE / FENCE.I
		add(0x0ff0000f, isa.ClassFence)
		add(0x0330000f, isa.ClassFence)
		add(0x0000000f, isa.ClassFence)
		add(0x8330000f, isa.ClassFence) // fence.tso
		add(0x0000100f, isa.ClassFence) // fence.i
		// SYSTEM
		for _, w := range []uint32{0x00000073, 0x00100073, 0x30200073,
			0x10200073, 0x10500073} {
			add(w, isa.ClassSystem)
		}
		add(encR(0x73, 0, 0, rs(), rs(), 0x09), isa.ClassSystem) // sfence.vma
		// CSR
		for _, f3 := range []uint32{1, 2, 3, 5, 6, 7} {
			add(encI(0x73, anyrd(), f3, rs(), imm12()), isa.ClassCsr)
		}
		// Zfh：FLH/FSH + OP-FP + FMA（fmt = H）
		add(encI(0x07, rd(), 1, rs(), imm12()), isa.ClassLoad)
		add(encS(0x27, 1, rs(), rs(), imm12()), isa.ClassStore)
		for _, f5 := range []uint32{0x00, 0x01, 0x02, 0x03} {
			add(encR(0x53, rd(), uint32(rnd.IntN(5)), rs(), rs(), f5<<2|2), isa.ClassOp)
		}
		for _, f3 := range []uint32{0, 1, 2} {
			add(encR(0x53, rd(), f3, rs(), rs(), 0x04<<2|2), isa.ClassOp) // fsgnj.h
		}
		for _, f3 := range []uint32{0, 1} {
			add(encR(0x53, rd(), f3, rs(), rs(), 0x05<<2|2), isa.ClassOp) // fmin/fmax.h
		}
		add(encR(0x53, rd(), 0, rs(), 0, 0x0b<<2|2), isa.ClassOp)  // fsqrt.h
		add(encR(0x53, rd(), 0, rs(), 0, 0x1c<<2|2), isa.ClassOp)  // fmv.x.h
		add(encR(0x53, rd(), 1, rs(), 0, 0x1c<<2|2), isa.ClassOp)  // fclass.h
		add(encR(0x53, rd(), 0, rs(), 0, 0x1e<<2|2), isa.ClassOp)  // fmv.h.x
		for _, f3 := range []uint32{0, 1, 2} {
			add(encR(0x53, rd(), f3, rs(), rs(), 0x14<<2|2), isa.ClassOp) // fle/flt/feq.h
		}
		// fcvt.h.{s,d}：源格式只能是 S/D（rs2!=H）；fcvt.{w,wu,l,lu}.h 与
		// fcvt.h.{w,wu,l,lu} 的 rs2 是整数格式选择子 0..3。
		for _, f5 := range []uint32{0x08} {
			for _, r2 := range []uint32{0, 1} {
				add(encR(0x53, rd(), uint32(rnd.IntN(5)), rs(), r2, f5<<2|2), isa.ClassOp)
			}
		}
		for _, f5 := range []uint32{0x18, 0x1a} {
			for r2 := range uint32(4) {
				add(encR(0x53, rd(), uint32(rnd.IntN(5)), rs(), r2, f5<<2|2), isa.ClassOp)
			}
		}
		for _, opc := range []uint32{0x43, 0x47, 0x4b, 0x4f} {
			w := opc | rd()<<7 | uint32(rnd.IntN(5))<<12 | rs()<<15 | rs()<<20 |
				2<<25 | rs()<<27
			add(w, isa.ClassMul)
		}
	}

	// ---------------------------------------------------------------
	// 3) 保留/非法编码反例（ISS 与 RTL 必须都判 illegal）
	// ---------------------------------------------------------------
	bad := []uint32{
		encI(0x03, 1, 7, 2, 0),        // load funct3=7
		encS(0x23, 4, 2, 3, 0),        // store funct3=4
		encB(0x63, 2, 2, 3, 0),        // branch funct3=2
		encB(0x63, 3, 2, 3, 0),        // branch funct3=3
		encR(0x33, 1, 3, 2, 3, 0x20),  // sub 家族 funct3=3
		encR(0x33, 1, 0, 2, 3, 0x02),  // OP funct7=0x02
		encR(0x3b, 1, 1, 2, 3, 0x01),  // OP-32 funct7=1 funct3=1
		encR(0x3b, 1, 2, 2, 3, 0x01),  // OP-32 funct7=1 funct3=2
		encR(0x2f, 1, 0, 2, 3, 0x00),  // AMO funct3=0
		encR(0x2f, 1, 2, 2, 3, 0x05<<2),  // AMO 保留 funct5
		encR(0x33, 1, 0, 2, 3, 0x10),  // sh1add 的 funct3=0 保留
		encI(0x13, 1, 1, 2, 0x610),    // OP-IMM f6=0x18 rs2=3 保留
		encI(0x1b, 1, 3, 2, 0),        // OP-IMM-32 funct3=3
		encR(0x53, 1, 0, 2, 3, 0x1f<<2|2), // OP-FP 保留 funct5
		encR(0x53, 1, 0, 2, 3, 0x00<<2|3), // OP-FP fmt=Q
		0xffffffff,
		0x00000000,
	}
	for _, w := range bad {
		add(w, isa.ClassIllegal)
	}

	f, err := os.Create(*out)
	if err != nil {
		fmt.Fprintf(os.Stderr, "create %s: %v\n", *out, err)
		os.Exit(1)
	}
	defer f.Close()
	fmt.Fprint(f, fileHeader)
	for _, l := range lines {
		fmt.Fprintln(f, l)
	}
	fmt.Printf("crosscheck vectors: %d (from Go ISS isa.Decode)\n", len(lines))
}

// ---------------------------------------------------------------------------
// 编码器：生成语料用（与 ISS 的 enc* 同构）
// ---------------------------------------------------------------------------
func encI(op, rd, f3, rs1, imm uint32) uint32 {
	return op | rd<<7 | f3<<12 | rs1<<15 | (imm&0xfff)<<20
}
func encR(op, rd, f3, rs1, rs2, f7 uint32) uint32 {
	return op | rd<<7 | f3<<12 | rs1<<15 | rs2<<20 | f7<<25
}
func encS(op, f3, rs1, rs2, imm uint32) uint32 {
	return op | (imm&0x1f)<<7 | f3<<12 | rs1<<15 | rs2<<20 | (imm>>5)<<25
}
func encB(op, f3, rs1, rs2, imm uint32) uint32 {
	return op | (imm>>11&1)<<7 | (imm>>1&0xf)<<8 | f3<<12 | rs1<<15 |
		rs2<<20 | (imm>>5&0x3f)<<25 | (imm>>12&1)<<31
}
func encU(op, rd, imm uint32) uint32 { return op | rd<<7 | (imm & 0xfffff000) }
func encJ(op, rd, imm uint32) uint32 {
	return op | rd<<7 | (imm>>12&0xff)<<12 | (imm>>11&1)<<20 |
		(imm>>1&0x3ff)<<21 | (imm>>20&1)<<31
}

// ---------------------------------------------------------------------------
// 期望值引擎
// ---------------------------------------------------------------------------

func fatal(format string, a ...any) {
	fmt.Fprintf(os.Stderr, "gen_crosscheck: "+format+"\n", a...)
	os.Exit(1)
}

func b2i(b bool) int {
	if b {
		return 1
	}
	return 0
}

// mustLine 生成一行，ISS 必须是 legal，且期望值与 ISS 分类自洽。
func mustLine(w uint32) string {
	return mustLineWant(w)
}

// mustLineWant 生成一行；want 非空时断言 ISS 的分类（非法时为 ClassIllegal）。
// issGapRVC 报告 RTL 按契约接受、但 Go ISS 拒绝的压缩编码：
//   - C.FLD/C.FSD/C.FLDSP/C.FSDSP（D 扩展压缩浮点，ISS 未实现）；
//   - C.ADDI/C.LI/C.SLLI/C.MV/C.ADD 的 rd=x0 形式（RISC-V 定义为 HINT，ISS 判非法）；
//   - Zcb 访存/一元算术与 C.SUBW/C.ADDW（设计 `ENABLE_ZC=1` 且 Zbb 已开，RTL 的
//     `openpif_decode_pkg::dec_rvc` 按契约接受；ISS 模型的 Decode 未实现这两组）。
// 定向语料覆盖这些点的 RTL 语义，交叉语料里必须跳过，否则会把 ISS 的缺口
// 当成 RTL bug。
func issGapRVC(h uint32) bool {
	q := h & 3
	f3 := (h >> 13) & 7
	rd := (h >> 7) & 0x1f
	bit12 := (h >> 12) & 1
	rs2 := (h >> 2) & 0x1f
	f2 := (h >> 10) & 3      // q=1,f3=4：MISC-ALU 的 funct2
	f6 := (h >> 5) & 3       // q=1,f3=4,f2=3：C.SUBW/ADDW 或 Zcb（[12]=1）
	f3b := (h >> 10) & 7     // q=0,f3=4：Zcb 访存的 [12:10]
	zc := (h >> 2) & 7       // Zcb 一元：op 选择
	switch {
	case q == 0 && (f3 == 1 || f3 == 5):
		return true
	case q == 2 && (f3 == 1 || f3 == 5):
		return true
	case q == 1 && f3 == 0 && rd == 0:
		return true
	case q == 1 && f3 == 2 && rd == 0:
		return true
	case q == 2 && f3 == 4 && bit12 == 0 && rd == 0 && rs2 != 0:
		return true
	case q == 2 && f3 == 0 && rd == 0:
		return true
	case q == 2 && f3 == 4 && bit12 == 1 && rd == 0 && rs2 != 0:
		return true
	// Zcb 访存：C.LBU / C.LHU,C.LH / C.SB（[12:10]=000/001/010）
	case q == 0 && f3 == 4 && f3b <= 0b010:
		return true
	// C.SH（[12:10]=011）仅 h[6]=0 合法；h[6]=1 是保留编码，两边都判非法
	case q == 0 && f3 == 4 && f3b == 0b011 && ((h >> 6) & 1) == 0:
		return true
	// C.SUBW / C.ADDW（[6:5]=00/01，Zbb）
	case q == 1 && f3 == 4 && bit12 == 1 && f2 == 3 && f6 <= 1:
		return true
	// C.MUL（[6:5]=10）与 Zcb 一元（[6:5]=11，[4:2]<=5）
	case q == 1 && f3 == 4 && bit12 == 1 && f2 == 3 && f6 == 2:
		return true
	case q == 1 && f3 == 4 && bit12 == 1 && f2 == 3 && f6 == 3 && zc <= 5:
		return true
	}
	return false
}

// issGapLegal：ISS **接受**但架构规范**保留**的编码。这类编码不能进「期望合法」
// 语料，否则会把 ISS 的缺口当成 RTL 缺陷。
//   C.FLDSP rd=0（q=2,f3=1,rd=0）：ISA 保留编码，ISS 的 Decode 未判。
//   RTL（openpif_decode_pkg::dec_rvc）判非法 —— legacy m1_rvc 的 NEG16 0x2002
//   （C.FLDSP rd=0 保留）也是这个口径。
func issGapLegal(h uint32) bool {
	q := h & 3
	f3 := (h >> 13) & 7
	rd := (h >> 7) & 0x1f
	return q == 2 && f3 == 1 && rd == 0
}

func mustLineWant(w uint32, want ...isa.Class) string {
	in, err := isa.Decode(pcBase, w)
	got := in.Class
	if err != nil {
		got = isa.ClassIllegal
	}
	if len(want) > 0 {
		ok := false
		for _, c := range want {
			if got == c {
				ok = true
			}
		}
		if !ok {
			fatal("ISS class %v for %#08x, want %v", got, w, want)
		}
	}
	if got == isa.ClassIllegal {
		return render(illegalExp(w))
	}
	e, cerr := expect(w, in)
	if cerr != nil {
		fatal("%#08x: %v", w, cerr)
	}
	return render(e)
}

func illegalExp(w uint32) exp {
	e := exp{Inst: w, Fu: fuNOP, Valid: 0, LatClass: latFIX1, PredLat: 1}
	if w&0x3 != 0x3 {
		e.RVC = 1
		e.Len = 2
	}
	return e
}

// expect 把 ISS 的 Inst 翻译成 RTL uop_t 的期望值，并在两处做交叉校验：
//   - 语义字段（rd/rs1/rs2/imm/class/mem/amo/csr）以 ISS 为准；
//   - RTL 私有字段（fu/lat_class/pred_lat/serializing/cmo/fence/round-mode）按
//     openpif_decode_pkg 的口径计算，再用 ISS 的 class 断言二者一致。
func expect(w uint32, in isa.Inst) (exp, error) {
	ew := in.Raw // 压缩指令 = 展开后的 32 bit 编码
	isRVC := in.Len == 2
	opc := ew & 0x7f
	f3 := (ew >> 12) & 7
	rdE := (ew >> 7) & 0x1f
	rs1E := (ew >> 15) & 0x1f

	e := exp{Inst: w, Valid: 1, RVC: b2i(isRVC), LatClass: latFIX1, PredLat: 1}
	if isRVC {
		e.Len = 2
	}

	// 语义字段（ISS 权威）
	e.Rd = int(in.Rd)
	e.Rs1 = int(in.Rs1)
	e.Rs2 = int(in.Rs2)
	e.CsrAddr = int(in.CsrAddr)
	e.CsrOp = int(in.CsrOp)
	e.Amo = int(in.AmoOp)
	if opc == 0x2f { // aq/rl 只有 AMO 编码有意义（其它 opcode 的 bit26/25 是立即数）
		e.Aq = int(ew >> 26 & 1)
		e.Rl = int(ew >> 25 & 1)
	}

	// SFENCE.VMA / SINVAL.VMA 的 rs1/rs2 是真实源寄存器；ISS 不报，按编码填。
	if opc == 0x73 && f3 == 0 && (ew>>25 == 0x09 || ew>>25 == 0x0b) {
		e.Rs1 = int(rs1E)
		e.Rs2 = int((ew >> 20) & 0x1f)
	}

	csrImm := opc == 0x73 && f3 >= 5
	if csrImm {
		// ISS 把 zimm 放在 Rs1；RTL 把它放在 imm 且 rs1=0。
		e.Rs1 = 0
	}

	// ---- 立即数 ----
	switch in.Class {
	case isa.ClassLui, isa.ClassAuipc, isa.ClassJal, isa.ClassJalr,
		isa.ClassBranch, isa.ClassLoad, isa.ClassStore:
		e.Imm = uint64(in.Imm)
		e.ImmChk = 1
	case isa.ClassOpImm, isa.ClassOpImm32, isa.ClassNop:
		if unaryOpImm(ew) {
			e.Imm = 0
			e.ImmChk = 0 // ISS 把选择子字段当 Imm，RTL 定义为 0（见 pkg 头）
		} else {
			e.Imm = uint64(in.Imm)
			e.ImmChk = 1
		}
	case isa.ClassCsr:
		if csrImm {
			e.Imm = uint64(rs1E)
		} else {
			e.Imm = 0
		}
		e.ImmChk = 1
	default:
		e.Imm = 0
		e.ImmChk = 1
	}

	// ---- 访存 ----
	e.IsLoad = b2i(in.Class == isa.ClassLoad)
	e.IsStore = b2i(in.Class == isa.ClassStore)
	if in.Class == isa.ClassAmo || in.Class == isa.ClassLrSc {
		// AMO 读改写：LR 只读、SC 只写、其余读写兼有（RTL 口径）。
		switch in.AmoOp {
		case isa.AmoLr:
			e.IsLoad = 1
		case isa.AmoSc:
			e.IsStore = 1
		default:
			e.IsLoad, e.IsStore = 1, 1
		}
	}
	if e.IsLoad == 1 || e.IsStore == 1 {
		switch in.MemSize {
		case 1:
			e.MemSize = 0
		case 2:
			e.MemSize = 1
		case 4:
			e.MemSize = 2
		case 8:
			e.MemSize = 3
		default:
			return e, fmt.Errorf("ISS MemSize=%d for %#08x", in.MemSize, w)
		}
		if e.IsLoad == 1 && in.Class == isa.ClassLoad {
			// 只有整数 load 有符号扩展语义；store/AMO/FP load 恒 0（RTL 口径）
			e.MemUns = b2i(!in.Signed)
		}
		if opc == 0x07 || opc == 0x27 {
			e.MemUns = 0 // FP load/store 不做符号扩展（RTL 口径）
		}
	}

	// ---- 分支/跳转 ----
	e.IsBranch = b2i(in.Class == isa.ClassJal || in.Class == isa.ClassJalr ||
		in.Class == isa.ClassBranch)
	e.IsIndirect = b2i(in.Class == isa.ClassJalr)
	e.IsCall = b2i((in.Class == isa.ClassJal || in.Class == isa.ClassJalr) &&
		(rdE == 1 || rdE == 5))
	e.IsRet = b2i(in.Class == isa.ClassJalr && rdE == 0 &&
		(rs1E == 1 || rs1E == 5))
	switch {
	case in.Class == isa.ClassBranch:
		e.Btype = btCond
	case in.Class == isa.ClassJal:
		e.Btype = btJal
	case in.Class == isa.ClassJalr && e.IsRet == 1:
		e.Btype = btRet
	case in.Class == isa.ClassJalr:
		e.Btype = btJalr
	}

	// ---- RTL 私有字段 ----
	e.Fu = ruleFu(ew)
	if err := fuConsistent(e.Fu, in); err != nil {
		return e, err
	}
	e.FpRm = ruleFpRm(ew)
	e.Serial = ruleSerial(ew)
	e.Wfi = b2i(ew == 0x10500073)
	e.Ebreak = b2i(ew == 0x00100073)
	e.Dret = b2i(ew == 0x7b200073)
	if opc == 0x0f && f3 == 2 {
		e.IsCmo = 1
		switch ew >> 20 {
		case 0x000:
			e.CboOp = 0
		case 0x001:
			e.CboOp = 1
		case 0x002:
			e.CboOp = 2
		case 0x004:
			e.CboOp = 4
		}
	}
	e.FenceI = b2i(opc == 0x0f && f3 == 1)
	e.FenceTso = b2i(opc == 0x0f && f3 == 0 && ew>>28 == 8)

	switch e.Fu {
	case fuMUL:
		e.LatClass, e.PredLat = latMUL, 4
	case fuDIV:
		e.LatClass = latVARDIV
		if opc == 0x3b {
			e.PredLat = 12
		} else {
			e.PredLat = 15
		}
	case fuLSU:
		if e.IsLoad == 1 {
			e.LatClass, e.PredLat = latVARLD, 4
		} else {
			e.LatClass, e.PredLat = latFIX1, 1
		}
	case fuAMO:
		e.LatClass, e.PredLat = latVARLD, 4
	case fuFPU:
		e.LatClass, e.PredLat = latFIXFP, 3
	case fuFMA:
		e.LatClass, e.PredLat = latFIXFP, 4
	case fuFDIV:
		e.LatClass, e.PredLat = latFDIV, 8
	case fuCSR, fuSYS:
		e.LatClass, e.PredLat = latSER, 0
	default:
		e.LatClass, e.PredLat = latFIX1, 1
	}
	return e, nil
}

// unaryOpImm：Zbb/Zbs 的一元 OP-IMM 形式（clz/ctz/cpop/sext.b/sext.h/orc.b/rev8），
// 这些编码的 imm 字段是“选择子”，RTL 把 imm 定义为 0。
func unaryOpImm(w uint32) bool {
	opc := w & 0x7f
	f3 := (w >> 12) & 7
	f6 := (w >> 26) & 0x3f
	if opc != 0x13 {
		return false
	}
	if f3 == 1 && f6 == 0x18 {
		return true // clz/ctz/cpop/sext.b/sext.h
	}
	if f3 == 5 && (f6 == 0x0a || f6 == 0x1a) {
		return true // orc.b / rev8
	}
	return false
}

// ruleFu：RTL 的 fu 编码规则（与 openpif_decode_pkg::dec32 一一对应）。
func ruleFu(w uint32) int {
	opc := w & 0x7f
	f3 := (w >> 12) & 7
	f7 := w >> 25
	switch opc {
	case 0x37, 0x17, 0x13, 0x1b:
		return fuALU
	case 0x33:
		if f7 == 0x01 {
			if f3 <= 3 {
				return fuMUL
			}
			return fuDIV
		}
		if f7 == 0x05 && f3 >= 1 && f3 <= 3 {
			return fuMUL
		}
		return fuALU
	case 0x3b:
		if f7 == 0x01 {
			if f3 == 0 {
				return fuMUL
			}
			if f3 >= 4 {
				return fuDIV
			}
		}
		return fuALU
	case 0x6f, 0x67, 0x63:
		return fuBR
	case 0x03, 0x23, 0x07, 0x27:
		return fuLSU
	case 0x2f:
		return fuAMO
	case 0x0f:
		return fuSYS
	case 0x73:
		if f3 == 0 {
			return fuSYS
		}
		return fuCSR
	case 0x43, 0x47, 0x4b, 0x4f:
		return fuFMA
	case 0x53:
		f5 := w >> 27
		if f5 == 3 || f5 == 0x0b {
			return fuFDIV
		}
		return fuFPU
	}
	return fuNOP
}

// fuConsistent：用 ISS 的 class 断言 fu 分类正确。
func fuConsistent(fu int, in isa.Inst) error {
	c := in.Class
	bad := func() error {
		return fmt.Errorf("fu=%d inconsistent with ISS class %v (%#08x)", fu, c, in.Raw)
	}
	switch fu {
	case fuBR:
		if c != isa.ClassJal && c != isa.ClassJalr && c != isa.ClassBranch {
			return bad()
		}
	case fuLSU:
		if c != isa.ClassLoad && c != isa.ClassStore {
			return bad()
		}
	case fuAMO:
		if c != isa.ClassAmo && c != isa.ClassLrSc {
			return bad()
		}
	case fuCSR:
		if c != isa.ClassCsr {
			return bad()
		}
	case fuSYS:
		if c != isa.ClassSystem && c != isa.ClassFence {
			return bad()
		}
	case fuMUL, fuDIV:
		if c == isa.ClassMul || c == isa.ClassDiv {
			return nil
		}
		if in.FpOp == isa.FpNone {
			return bad()
		}
	case fuFPU, fuFMA, fuFDIV:
		if in.FpOp == isa.FpNone {
			if c != isa.ClassLoad && c != isa.ClassStore && c != isa.ClassOp &&
				c != isa.ClassMul {
				return bad()
			}
		}
	}
	return nil
}

// ruleFpRm：只有“舍入类”形式把 funct3 当 round-mode（其余是子操作选择子，RTL 填 0）。
func ruleFpRm(w uint32) int {
	opc := w & 0x7f
	f3 := (w >> 12) & 7
	switch opc {
	case 0x43, 0x47, 0x4b, 0x4f:
		return int(f3)
	case 0x53:
		f5 := w >> 27
		switch f5 {
		case 0x00, 0x01, 0x02, 0x03, 0x08, 0x0b, 0x18, 0x1a:
			return int(f3)
		}
	}
	return 0
}

// ruleSerial：serializing 的 RTL 口径（fence/fence.i/cbo/csr/system）。
func ruleSerial(w uint32) int {
	switch w & 0x7f {
	case 0x0f, 0x73:
		return 1
	}
	return 0
}

func render(e exp) string {
	return fmt.Sprintf("%08x %d %d %d %d %d %016x %d %d %d %d %d %d %d %d %03x %d "+
		"%d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d",
		e.Inst, e.Fu, e.Valid, e.Rd, e.Rs1, e.Rs2, e.Imm, e.ImmChk,
		e.IsLoad, e.IsStore, e.MemSize, e.MemUns, e.Amo, e.Aq, e.Rl,
		e.CsrAddr, e.CsrOp, e.IsBranch, e.IsIndirect, e.IsCall, e.IsRet,
		e.Btype, e.FpRm, e.RVC, e.Len, e.Serial, e.Wfi, e.Ebreak, e.Dret,
		e.IsCmo, e.CboOp, e.FenceI, e.FenceTso, e.LatClass, e.PredLat)
}
