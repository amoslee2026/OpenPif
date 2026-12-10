// 本文件测试 retire trace 的 JSONL 输出：逐行合法性、冻结字段名、
// nil Writer 的空操作语义与关闭后的写入保护。
//
// @spec-ref spec/design/iss_contract.md §4（trace schema）
package trace

import (
	"bufio"
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// TestNilWriterIsNoop 校验 Core 不必判空即可调用 trace。
func TestNilWriterIsNoop(t *testing.T) {
	var w *Writer
	if err := w.Emit(&Record{}); err != nil {
		t.Errorf("nil Writer Emit 返回错误: %v", err)
	}
	if err := w.Flush(); err != nil {
		t.Errorf("nil Writer Flush 返回错误: %v", err)
	}
	if err := w.Close(); err != nil {
		t.Errorf("nil Writer Close 返回错误: %v", err)
	}
	if w.Count() != 0 {
		t.Errorf("nil Writer Count=%d，期望 0", w.Count())
	}
}

// TestEmitJSONL 校验一行一条 JSON、字段名与 null 省略规则。
func TestEmitJSONL(t *testing.T) {
	var buf bytes.Buffer
	w := NewWriter(&buf)

	rd := uint8(10)
	wd := uint64(0x1234)
	recs := []*Record{
		{Seq: 0, Hart: 0, PC: 0x8000_0000, Insn: 0x00150513, Len: 4, Priv: 3},
		{
			Seq: 1, Hart: 0, PC: 0x8000_0004, Insn: 0x00a12023, Len: 4,
			Rd: &rd, Wdata: &wd,
			Mem:  &Mem{Addr: 0x8000_1000, Size: 4, We: true, Data: 0xa},
			Trap: &Trap{Cause: 2, Tval: 0x3007, Epc: 0x8000_0004, Mode: 3},
			Priv: 1,
		},
	}
	for _, r := range recs {
		if err := w.Emit(r); err != nil {
			t.Fatalf("Emit 失败: %v", err)
		}
	}
	if w.Count() != 2 {
		t.Errorf("Count=%d，期望 2", w.Count())
	}
	if err := w.Flush(); err != nil {
		t.Fatalf("Flush 失败: %v", err)
	}

	sc := bufio.NewScanner(&buf)
	var lines []string
	for sc.Scan() {
		lines = append(lines, sc.Text())
	}
	if len(lines) != 2 {
		t.Fatalf("行数=%d，期望 2", len(lines))
	}

	// 第 1 行：无 rd/wdata/mem/csr/trap，这些键必须被省略。
	var first map[string]any
	if err := json.Unmarshal([]byte(lines[0]), &first); err != nil {
		t.Fatalf("第 1 行不是合法 JSON: %v", err)
	}
	for _, k := range []string{"rd", "wdata", "mem", "csr", "trap"} {
		if _, ok := first[k]; ok {
			t.Errorf("第 1 行不应含键 %q：%s", k, lines[0])
		}
	}
	for _, k := range []string{"seq", "hart", "pc", "insn", "len", "priv"} {
		if _, ok := first[k]; !ok {
			t.Errorf("第 1 行缺少键 %q：%s", k, lines[0])
		}
	}

	// 第 2 行：rd/wdata/mem/trap 必须存在且值正确。
	var second struct {
		Rd    *uint8  `json:"rd"`
		Wdata *uint64 `json:"wdata"`
		Mem   *Mem    `json:"mem"`
		Trap  *Trap   `json:"trap"`
		Priv  uint8   `json:"priv"`
	}
	if err := json.Unmarshal([]byte(lines[1]), &second); err != nil {
		t.Fatalf("第 2 行不是合法 JSON: %v", err)
	}
	if second.Rd == nil || *second.Rd != 10 {
		t.Errorf("rd=%v，期望 10", second.Rd)
	}
	if second.Wdata == nil || *second.Wdata != 0x1234 {
		t.Errorf("wdata=%v，期望 0x1234", second.Wdata)
	}
	if second.Mem == nil || second.Mem.Addr != 0x8000_1000 || !second.Mem.We {
		t.Errorf("mem=%+v，期望 addr=0x80001000 we=true", second.Mem)
	}
	if second.Trap == nil || second.Trap.Cause != 2 || second.Trap.Mode != 3 {
		t.Errorf("trap=%+v，期望 cause=2 mode=3", second.Trap)
	}
	if second.Priv != 1 {
		t.Errorf("priv=%d，期望 1", second.Priv)
	}
}

// TestCreateAndClose 校验 Create 落盘、Close 后拒绝写入、重复 Close 安全。
func TestCreateAndClose(t *testing.T) {
	path := filepath.Join(t.TempDir(), "trace.jsonl")
	w, err := Create(path)
	if err != nil {
		t.Fatalf("Create 失败: %v", err)
	}
	if err := w.Emit(&Record{Seq: 0, PC: 0x1000, Insn: 0x13, Len: 4}); err != nil {
		t.Fatalf("Emit 失败: %v", err)
	}
	if err := w.Close(); err != nil {
		t.Fatalf("Close 失败: %v", err)
	}
	if err := w.Close(); err != nil {
		t.Errorf("重复 Close 应安全，实际: %v", err)
	}
	if err := w.Emit(&Record{}); err == nil {
		t.Error("关闭后 Emit 应返回错误")
	} else if !strings.Contains(err.Error(), os.ErrClosed.Error()) {
		t.Errorf("关闭后错误=%v，期望包含 %v", err, os.ErrClosed)
	}

	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("读回 trace 失败: %v", err)
	}
	if !strings.HasPrefix(string(data), `{"seq":0,`) {
		t.Errorf("trace 内容=%q，期望以 {\"seq\":0, 开头", data)
	}
}
