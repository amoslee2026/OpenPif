// 本文件实现扁平字节数组 RAM 模型。
//
// 访问语义（与 OPENPIF 总线一致）：
//   - 小端序；
//   - 支持非对齐访问（总线层面按字节拼接，未对齐异常由执行器/MMU 负责投递）；
//   - 越界访问不 panic：Load/Store 返回 ok=false，Read/Write 返回 0/丢弃。
//     这样 Bus 可以把「越界」翻译成访问错误异常，而不是让 ISS 崩溃。
//
// @spec-ref R3S1 第 6 章（存储器子系统）；LE 字节序见 RISC-V Unprivileged ISA §1.4
// @agent-caution Ram 不负责 MMIO（tohost/CLINT 等），那些走 Bus.Region 的函数回调。
package mem

import "math"

// Ram 是一段从 Base 开始的连续物理内存。
type Ram struct {
	Base uint64 // 该 RAM 在物理地址空间中的起始地址
	Size uint64 // 字节容量
	Data []byte // 实际存储；小端序
}

// NewRam 分配一段 size 字节的零初始化 RAM，物理基址为 base。
// size 为 0 或超出平台可分配范围时返回一个容量为 0 的空模型（调用方可通过
// Size 判断），避免 panic。
func NewRam(base, size uint64) *Ram {
	r := &Ram{Base: base, Size: 0}
	if size == 0 || size > uint64(math.MaxInt) {
		return r
	}
	// Go 的 make 在内存不足时 panic，用 recover 降级为空 RAM，
	// 让上层以「访问错误」而非 ISS 崩溃的方式暴露配置问题。
	defer func() {
		if recover() != nil {
			r.Data, r.Size = nil, 0
		}
	}()
	r.Data = make([]byte, size)
	r.Size = uint64(len(r.Data))
	return r
}

// inRange 判断 [off, off+size) 是否完整落在本 RAM 内。
func (r *Ram) inRange(off uint64, size uint) bool {
	if size == 0 || size > 8 {
		return false
	}
	end := off + uint64(size)
	if end < off { // 溢出
		return false
	}
	return end <= r.Size
}

// Load 从偏移 off 读 size 字节（小端），越界返回 ok=false。
func (r *Ram) Load(off uint64, size uint) (uint64, bool) {
	if !r.inRange(off, size) {
		return 0, false
	}
	// 逐字节拼接：天然支持非对齐访问，且不依赖 unsafe/encoding/binary 的额外开销。
	var v uint64
	for i := uint(0); i < size; i++ {
		v |= uint64(r.Data[off+uint64(i)]) << (8 * i)
	}
	return v, true
}

// Store 向偏移 off 写 size 字节（小端），越界返回 false。
func (r *Ram) Store(off uint64, size uint, val uint64) bool {
	if !r.inRange(off, size) {
		return false
	}
	for i := uint(0); i < size; i++ {
		r.Data[off+uint64(i)] = byte(val >> (8 * i))
	}
	return true
}

// Read 读偏移 off 的 size 字节；越界返回 0（总线层已判定过合法性）。
func (r *Ram) Read(off uint64, size uint) uint64 {
	v, _ := r.Load(off, size)
	return v
}

// Write 写偏移 off 的 size 字节；越界写被丢弃。
func (r *Ram) Write(off uint64, size uint, val uint64) { r.Store(off, size, val) }

// Slice 返回 [off, off+n) 的字节视图，用于批量加载（loader 写段）与
// signature dump 的快速读取。越界时返回 nil。
func (r *Ram) Slice(off, n uint64) []byte {
	if off > r.Size || n > r.Size-off {
		return nil
	}
	return r.Data[off : off+n]
}
