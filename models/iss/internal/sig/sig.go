// 本文件实现 arch-test / riscv-tests 的 signature（签名）导出。
//
// 格式（冻结，必须与 riscv-arch-test 的参考模型输出逐字节一致）：
//   - 每行一个 32 位字，小写十六进制、8 位定宽、行尾 "\n"；
//   - 字的取值为从内存按小端序读出的 uint32；
//   - signature 区间由测试 ELF 的 begin_signature/end_signature 符号界定。
//
// 为什么需要这个格式：riscv-arch-test 的比对脚本按行解析并做文本 diff，
// 任何空格、大小写或字节序偏差都会导致误报失败。
//
// @spec-ref riscv-arch-test signature 格式；spec/design/iss_contract.md §5
// @agent-caution 十六进制必须小写 8 位（含前导零），不得输出 "0x" 前缀。
package sig

import (
	"bufio"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"

	"openpif/iss/internal/mem"
)

// WordSize 是 signature 的字宽（字节）。
const WordSize = 4

// Range 是 signature 的内存区间 [Begin, End)。
type Range struct {
	Begin uint64
	End   uint64
}

// ParseRange 解析 "begin:end" 形式的区间字符串，两侧支持 0x 十六进制与十进制。
func ParseRange(s string) (Range, error) {
	parts := strings.SplitN(strings.TrimSpace(s), ":", 2)
	if len(parts) != 2 {
		return Range{}, fmt.Errorf("sig: 区间格式应为 b:e，实际为 %q", s)
	}
	b, err := parseAddr(parts[0])
	if err != nil {
		return Range{}, fmt.Errorf("sig: 起始地址非法: %w", err)
	}
	e, err := parseAddr(parts[1])
	if err != nil {
		return Range{}, fmt.Errorf("sig: 结束地址非法: %w", err)
	}
	if e <= b {
		return Range{}, fmt.Errorf("sig: 区间 [%#x,%#x) 为空", b, e)
	}
	return Range{Begin: b, End: e}, nil
}

// parseAddr 解析单个地址字面量。
func parseAddr(s string) (uint64, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return 0, fmt.Errorf("空地址")
	}
	return strconv.ParseUint(s, 0, 64) // base=0 自动识别 0x 前缀
}

// Words 返回区间覆盖的字数（向上取整到 4 字节）。
func (r Range) Words() uint64 {
	n := r.End - r.Begin
	return (n + WordSize - 1) / WordSize
}

// Dump 从总线上读取区间内容，返回 32 位字序列（小端）。
// 任何未映射字节都会返回错误：signature 区间必须完整落在 RAM 内，
// 否则说明测试 ELF 的符号或存储器配置有误，静默补 0 会掩盖问题。
func Dump(bus *mem.Bus, r Range) ([]uint32, error) {
	if r.End <= r.Begin {
		return nil, fmt.Errorf("sig: 区间 [%#x,%#x) 为空", r.Begin, r.End)
	}
	words := make([]uint32, 0, r.Words())
	for a := r.Begin; a < r.End; a += WordSize {
		v, ok := bus.Load(a, WordSize)
		if !ok {
			return nil, fmt.Errorf("sig: 地址 %#x 处无法读取 4 字节（未映射或超出 RAM）", a)
		}
		words = append(words, uint32(v))
	}
	return words, nil
}

// Write 把字序列按 arch-test 格式写到 w。
func Write(w io.Writer, words []uint32) error {
	bw := bufio.NewWriterSize(w, 1<<16)
	for _, v := range words {
		// 定宽小写十六进制（前导零补齐），行尾单个 '\n'。
		if _, err := fmt.Fprintf(bw, "%08x\n", v); err != nil {
			return err
		}
	}
	return bw.Flush()
}

// WriteFile 把字序列写入 path（覆盖创建）。
func WriteFile(path string, words []uint32) error {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	if err := Write(f, words); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}

// DumpFile 是 Dump + WriteFile 的组合便捷入口。
func DumpFile(bus *mem.Bus, r Range, path string) (int, error) {
	words, err := Dump(bus, r)
	if err != nil {
		return 0, err
	}
	if err := WriteFile(path, words); err != nil {
		return 0, err
	}
	return len(words), nil
}
