// 本文件测试 signature 导出：arch-test 的定宽十六进制格式、区间解析与越界报错。
//
// @spec-ref riscv-arch-test signature 输出格式；spec/design/iss_contract.md §5
package sig

import (
	"bytes"
	"os"
	"strings"
	"testing"

	"openpif/iss/internal/mem"
)

const sigBase = 0x8000_0000

// TestParseRange 校验 "b:e" 解析（十六进制/十进制、非法输入）。
func TestParseRange(t *testing.T) {
	r, err := ParseRange("0x80000000:0x80000010")
	if err != nil {
		t.Fatalf("解析失败: %v", err)
	}
	if r.Begin != 0x80000000 || r.End != 0x80000010 {
		t.Errorf("区间=%#x..%#x，期望 0x80000000..0x80000010", r.Begin, r.End)
	}
	if r.Words() != 4 {
		t.Errorf("字数=%d，期望 4", r.Words())
	}

	if r, err := ParseRange("1024:1040"); err != nil || r.Begin != 1024 {
		t.Errorf("十进制地址解析失败: %v %v", r, err)
	}
	// 非 4 字节对齐的区间按向上取整处理。
	if r, err := ParseRange("0x1000:0x1006"); err != nil || r.Words() != 2 {
		t.Errorf("非对齐区间字数=%d（err=%v），期望 2", r.Words(), err)
	}

	for _, bad := range []string{"", "0x1000", "0x1000:", "abc:def", "0x2000:0x1000"} {
		if _, err := ParseRange(bad); err == nil {
			t.Errorf("%q 应解析失败", bad)
		}
	}
}

// TestDumpAndFormat 校验小端取字与 "8 位小写十六进制 + 换行" 的输出格式。
func TestDumpAndFormat(t *testing.T) {
	bus := mem.NewBus()
	ram := bus.AddRAM(sigBase, 4096)

	// 0x12345678 与 0x0000000f 两字（小端字节序写入）。
	ram.Store(0, 1, 0x78)
	ram.Store(1, 1, 0x56)
	ram.Store(2, 1, 0x34)
	ram.Store(3, 1, 0x12)
	ram.Store(4, 1, 0x0f)

	words, err := Dump(bus, Range{Begin: sigBase, End: sigBase + 8})
	if err != nil {
		t.Fatalf("Dump 失败: %v", err)
	}
	if len(words) != 2 || words[0] != 0x12345678 || words[1] != 0x0f {
		t.Fatalf("words=%#x，期望 [0x12345678 0xf]", words)
	}

	var buf bytes.Buffer
	if err := Write(&buf, words); err != nil {
		t.Fatalf("Write 失败: %v", err)
	}
	want := "12345678\n0000000f\n"
	if got := buf.String(); got != want {
		t.Errorf("signature 输出=%q，期望 %q", got, want)
	}
}

// TestDumpOutOfRange 校验越界区间报错而不是静默补 0。
func TestDumpOutOfRange(t *testing.T) {
	bus := mem.NewBus()
	bus.AddRAM(sigBase, 64)
	if _, err := Dump(bus, Range{Begin: sigBase + 64, End: sigBase + 68}); err == nil {
		t.Fatal("越界区间应报错")
	}
	if _, err := Dump(bus, Range{Begin: sigBase, End: sigBase}); err == nil {
		t.Fatal("空区间应报错")
	}
}

// TestDumpFile 校验落盘路径与返回字数。
func TestDumpFile(t *testing.T) {
	bus := mem.NewBus()
	ram := bus.AddRAM(sigBase, 64)
	ram.Store(0, 4, 0xdeadbeef)

	path := t.TempDir() + "/signature.output"
	n, err := DumpFile(bus, Range{Begin: sigBase, End: sigBase + 8}, path)
	if err != nil {
		t.Fatalf("DumpFile 失败: %v", err)
	}
	if n != 2 {
		t.Errorf("字数=%d，期望 2", n)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("读回失败: %v", err)
	}
	if !strings.HasPrefix(string(data), "deadbeef\n") {
		t.Errorf("文件内容=%q，期望以 deadbeef 开头", data)
	}
}
