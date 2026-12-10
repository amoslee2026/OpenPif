// Package trace 输出 OPENPIF ISS 的 retire trace（JSON Lines，每行一条退休记录）。
//
// schema 字段名由 spec/design/iss_contract.md §4 冻结，lockstep 对拍脚本
// （models/iss/scripts/lockstep_cmp.py）与 RTL 侧 trace 解析器都依赖这些名字：
//
//	seq/hart/pc/insn/len/rd/wdata/mem/csr/trap/priv
//
// 约定：
//   - 一行一个 JSON 对象，`encoding/json` 直出，null 字段省略（omitempty）；
//   - 未启用的 Writer（nil）上调用 Emit 是安全的空操作，Core 无需分支判断。
//
// @spec-ref spec/design/iss_contract.md §4
// @agent-caution 字段名/类型一经冻结不得修改；新增字段必须追加在末尾并同步
// lockstep 脚本，否则对拍会静默错列。
package trace

import (
	"bufio"
	"encoding/json"
	"io"
	"os"
	"sync"
)

// Mem 描述一条访存退休记录。
type Mem struct {
	Addr uint64 `json:"addr"` // 有效地址（虚拟地址）
	Size uint   `json:"size"` // 访问宽度 1/2/4/8
	We   bool   `json:"we"`   // true=store，false=load
	Data uint64 `json:"data"` // 写入值（load 时为读出的值）
}

// CSR 描述一条 CSR 访问记录。
type CSR struct {
	Addr uint16 `json:"addr"`
	Old  uint64 `json:"old"`
	New  uint64 `json:"new"`
	We   bool   `json:"we"`
}

// Trap 描述一条进入异常/中断的记录。
type Trap struct {
	Cause uint64 `json:"cause"` // mcause 值（中断最高位为 1）
	Tval  uint64 `json:"tval"`  // mtval
	Epc   uint64 `json:"epc"`   // 触发异常的指令地址
	Mode  uint8  `json:"mode"`  // 触发时的特权级
}

// Record 是一条退休记录。
type Record struct {
	Seq   uint64  `json:"seq"`
	Hart  int     `json:"hart"`
	PC    uint64  `json:"pc"`
	Insn  uint32  `json:"insn"` // 原始指令字（压缩指令为 16 位值）
	Len   uint8   `json:"len"`  // 2 或 4
	Rd    *uint8  `json:"rd,omitempty"`
	Wdata *uint64 `json:"wdata,omitempty"`
	Mem   *Mem    `json:"mem,omitempty"`
	CSR   *CSR    `json:"csr,omitempty"`
	Trap  *Trap   `json:"trap,omitempty"`
	Priv  uint8   `json:"priv"`
}

// Writer 是带缓冲的 JSONL 写出器，并发安全（多 hart 共用一个文件时按记录加锁）。
type Writer struct {
	mu     sync.Mutex
	f      *os.File
	bw     *bufio.Writer
	enc    *json.Encoder
	closed bool
	n      uint64 // 已写记录数
}

// NewWriter 在给定 io.Writer 上构造 trace 写出器（不负责关闭底层 writer）。
func NewWriter(w io.Writer) *Writer {
	bw := bufio.NewWriterSize(w, 1<<16)
	enc := json.NewEncoder(bw)
	// trace 内容不含 HTML 敏感字符，关闭转义以减小体积、便于 diff 阅读。
	enc.SetEscapeHTML(false)
	return &Writer{bw: bw, enc: enc}
}

// Create 创建（截断）path 指定的 trace 文件。
func Create(path string) (*Writer, error) {
	f, err := os.Create(path)
	if err != nil {
		return nil, err
	}
	w := NewWriter(f)
	w.f = f
	return w, nil
}

// Emit 写出一条记录。nil Writer 是合法的空操作。
func (w *Writer) Emit(r *Record) error {
	if w == nil {
		return nil
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return os.ErrClosed
	}
	if err := w.enc.Encode(r); err != nil {
		return err
	}
	w.n++
	return nil
}

// Count 返回已写出的记录数。
func (w *Writer) Count() uint64 {
	if w == nil {
		return 0
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.n
}

// Flush 把缓冲内容刷到底层 writer。
func (w *Writer) Flush() error {
	if w == nil {
		return nil
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return nil
	}
	return w.bw.Flush()
}

// Close 刷新并关闭（若由 Create 打开则同时关闭文件）。重复调用安全。
func (w *Writer) Close() error {
	if w == nil {
		return nil
	}
	w.mu.Lock()
	if w.closed {
		w.mu.Unlock()
		return nil
	}
	w.closed = true
	err := w.bw.Flush()
	if w.f != nil {
		if cerr := w.f.Close(); err == nil {
			err = cerr
		}
	}
	w.mu.Unlock()
	return err
}
