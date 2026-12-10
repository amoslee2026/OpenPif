// 本文件定义指令表的条目结构、合成与译码入口，并实现直接映射（direct-mapped）
// 译码缓存以消除每指令的线性扫描开销。
//
// 表来源：
//   - tables_core.go：手写 RV64I + system 条目（coreEntries）
//   - tables_gen.go ：riscv-opcodes 生成的全量表（generatedEntries，由 TOOLS 轨生成，
//     在自身 init 中调用 AddEntries 合入）
//
// @spec-ref RISC-V Unprivileged ISA §2 编码约定；R3S1 §1.2.1 指令集表
// @agent-caution Entries 是所有轨道的共享视图；AddEntries 只能在 init 阶段调用，
// 运行期追加会使已填充的译码缓存失效（AddEntries 内部会整体失效缓存，但
// 多 hart 并发运行期调用未做同步，禁止这样做）。
package isa

import (
	"math/bits"
	"sort"
)

// Entry 描述一条指令的位模式、操作数格式与归属扩展。
type Entry struct {
	Name  string // riscv-opcodes 指令名（小写，压缩为 "c.xxx"），= 执行器注册键
	Match uint32 // 匹配值（已左移到编码位置）
	Mask  uint32 // 必须关心的位；Match & Mask == Match
	Fmt   Format // 操作数格式
	Ext   string // "I" "M" "A" "F" "D" "C" "V" "Zfh" "Zfa" "Zc" "XThead" ...
	Len   uint8  // 2 或 4
}

// Entries 是全部已知指令条目，按「特化优先」顺序排列：
// 线性扫描时先命中更具体的条目（例如 fence.i 不会先命中 fence）。
// 该切片在 init 完成后只读。
var Entries []*Entry

// coreEntries 由 tables_core.go 提供。
func init() {
	// 手写核心表先入表，保证在同一 (Match,Mask) 冲突时核心条目优先。
	Entries = append(Entries, coreEntries...)
	sortEntries()
}

// sortEntries 按「掩码中固定位数从多到少」稳定排序，使更特化的条目先被扫描到。
//
// 必要性：压缩指令族里存在「通用条目覆盖特化条目」的重叠（例如 C.EBREAK 与
// C.JALR/C.ADD 同属 funct3=100，只是 rs1/rs2 为 0；C.NOP 与 C.ADDI 同理）。
// 若通用条目排在前面，Lookup 会把特化编码解释成通用指令。生成表（tables_gen.go）
// 自身也尽量按此排序，但两个表合并后仍需统一规整——排序放在合并处最可靠。
func sortEntries() {
	sort.SliceStable(Entries, func(i, j int) bool {
		pi := bits.OnesCount32(Entries[i].Mask)
		pj := bits.OnesCount32(Entries[j].Mask)
		if pi != pj {
			return pi > pj
		}
		// 固定位数相同时保持入表顺序（手写核心表在前，生成表在后）。
		return false
	})
}

// AddEntries 把一批条目追加进 Entries 并使译码缓存失效。
// 只允许在 init 阶段使用（例如 tables_gen.go 的分片注册）。
func AddEntries(es ...*Entry) {
	if len(es) == 0 {
		return
	}
	Entries = append(Entries, es...)
	// 合表后重新规整顺序：特化条目必须排在通用条目之前，否则会被遮蔽。
	sortEntries()
	invalidateCache()
}

// lookupCache 是直接映射译码缓存：下标取编码 bits14:2，槽位保存完整 key 以消除别名。
// 8192 个槽位足以覆盖任何实际工作负载的热点指令（典型程序 < 4K 条指令）。
const lookupCacheSize = 1 << 13

type cacheSlot struct {
	key   uint32 // 完整 32 位编码，用于确认命中
	ent   *Entry // nil 表示已确认「无匹配」
	valid bool
}

var lookupCache [lookupCacheSize]cacheSlot

// invalidateCache 清空全部缓存槽（合表后调用）。
func invalidateCache() {
	for i := range lookupCache {
		lookupCache[i] = cacheSlot{}
	}
}

// cacheIndex 把编码映射到缓存下标：去掉恒为 0b11 的低 2 位，取 bits14:2。
func cacheIndex(raw uint32) int {
	return int((raw >> 2) & (lookupCacheSize - 1))
}

// scan 线性扫描表，返回首个匹配条目。16 位编码只与 Len==2 的条目比较，
// 32 位编码只与 Len==4 的条目比较，避免两类条目互相误匹配。
func scan(raw uint32) *Entry {
	is16 := raw&3 != 0x3
	for _, e := range Entries {
		if (e.Len == 2) != is16 {
			continue
		}
		if raw&e.Mask == e.Match {
			return e
		}
	}
	return nil
}

// Lookup 返回编码对应的条目；无匹配返回 nil。命中路径为一次缓存查表。
func Lookup(raw uint32) *Entry {
	s := &lookupCache[cacheIndex(raw)]
	if s.valid && s.key == raw {
		return s.ent
	}
	e := scan(raw)
	// 仅当表不再增长时缓存才是安全的；AddEntries 会清空全部槽位保证这点。
	s.key, s.ent, s.valid = raw, e, true
	return e
}

// Decode 译码一个 32 位规范编码，返回条目、填充好的操作数与是否成功。
//
// 契约规定 Decode 只接受 32 位规范编码：低 2 位不是 0b11 的输入直接判失败。
// 压缩指令必须先用 ExpandCompressed 展开（tables_gen.go 里的 "c.*" 条目仅供
// 工具/矩阵查询使用，不参与执行路径），这样 Decode 的语义不会因表内容而漂移
// ——否则同一个 16 位数值可能被当成「16 位指令」或「32 位指令」两种解释。
//
// 失败时返回的 Insn 仍带有 Raw 与 Len=4，便于上层直接投递非法指令异常并把
// 原始编码写入 mtval。
func Decode(raw uint32) (*Entry, Insn, bool) {
	if raw&0x3 != 0x3 {
		// 非 32 位编码：不是 Decode 的输入域（压缩指令请走 ExpandCompressed）。
		return nil, Insn{Raw: raw, Len: 4}, false
	}
	e := Lookup(raw)
	if e == nil {
		return nil, Insn{Raw: raw, Len: 4}, false
	}
	return e, e.Fill(raw), true
}

// FindByName 按指令名查表，供调试与脚本使用（O(n)，不在执行热路径）。
func FindByName(name string) *Entry {
	for _, e := range Entries {
		if e.Name == name {
			return e
		}
	}
	return nil
}
