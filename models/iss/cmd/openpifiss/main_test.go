// 本文件端到端测试 CLI：拼装一个最小 RISC-V ELF（写 tohost 后退出），
// 经 openpifiss 跑通「装载 → 执行 → tohost 退出 → signature 导出」全链路。
//
// 之所以在 cmd 层做端到端：loader/core/sig 各自的单元测试无法发现
// 「标志解析错、区间选择错、退出码映射错」这类接线问题。
//
// @spec-ref spec/design/iss_contract.md §5
package main

import (
	"encoding/binary"
	"os"
	"path/filepath"
	"testing"

	"openpif/iss/internal/loader"
)

const cliBase = 0x8000_0000

// buildTestELF 拼装单段 RISC-V ELF64：程序从 cliBase 开始，无符号表。
func buildTestELF(prog []uint32) []byte {
	const (
		ehdrSize = 64
		phdrSize = 56
	)
	phoff := uint64(ehdrSize)
	dataOff := uint64(ehdrSize + phdrSize)
	payload := make([]byte, len(prog)*4)
	for i, w := range prog {
		binary.LittleEndian.PutUint32(payload[i*4:], w)
	}
	buf := make([]byte, dataOff+uint64(len(payload)))
	le := binary.LittleEndian

	copy(buf[0:], []byte{0x7f, 'E', 'L', 'F', 2, 1, 1, 0})
	le.PutUint16(buf[16:], 2)        // ET_EXEC
	le.PutUint16(buf[18:], 243)      // EM_RISCV
	le.PutUint32(buf[20:], 1)        // EV_CURRENT
	le.PutUint64(buf[24:], cliBase)  // e_entry
	le.PutUint64(buf[32:], phoff)    // e_phoff
	le.PutUint16(buf[52:], ehdrSize) // e_ehsize
	le.PutUint16(buf[54:], phdrSize) // e_phentsize
	le.PutUint16(buf[56:], 1)        // e_phnum

	p := buf[phoff:]
	le.PutUint32(p[0:], 1)                     // PT_LOAD
	le.PutUint32(p[4:], 5)                     // R|X
	le.PutUint64(p[8:], dataOff)               // p_offset
	le.PutUint64(p[16:], cliBase)              // p_vaddr
	le.PutUint64(p[24:], cliBase)              // p_paddr
	le.PutUint64(p[32:], uint64(len(payload))) // p_filesz
	le.PutUint64(p[40:], uint64(len(payload))) // p_memsz
	le.PutUint64(p[48:], 0x1000)               // p_align

	copy(buf[dataOff:], payload)
	return buf
}

// TestRunEndToEnd 覆盖「写入 tohost → 退出码 0 → signature 落盘」。
//
// 程序：
//
//	0x00000597 auipc a1, 0             # a1 = 0x80000000
//	0x7f058593 addi  a1, a1, 0x7f0     # a1 = 0x800007f0（tohost）
//	0x00100513 addi  a0, x0, 1         # a0 = 1（最低位 1 表示结束）
//	0x00a5b023 sd    a0, 0(a1)         # 写 tohost → 退出
func TestRunEndToEnd(t *testing.T) {
	dir := t.TempDir()
	elfPath := filepath.Join(dir, "test.elf")
	sigPath := filepath.Join(dir, "signature.output")
	prog := []uint32{0x00000597, 0x7f058593, 0x00100513, 0x00a5b023}
	if err := os.WriteFile(elfPath, buildTestELF(prog), 0o644); err != nil {
		t.Fatalf("写测试 ELF 失败: %v", err)
	}

	code := run([]string{
		"--elf", elfPath,
		"--tohost", "0x800007f0",
		"--sig", sigPath,
		"--sig-range", "0x80000000:0x80000008",
		"--quiet",
	})
	if code != exitPass {
		t.Fatalf("退出码=%d，期望 %d", code, exitPass)
	}

	data, err := os.ReadFile(sigPath)
	if err != nil {
		t.Fatalf("读取 signature 失败: %v", err)
	}
	// 前两条指令字按小端取出即为 0x00000597 / 0x7f058593。
	want := "00000597\n7f058593\n"
	if string(data) != want {
		t.Errorf("signature=%q，期望 %q", data, want)
	}
}

// TestRunMaxInsnExitCode 校验 --max-insn 耗尽时返回 exitTimeout。
func TestRunMaxInsnExitCode(t *testing.T) {
	dir := t.TempDir()
	elfPath := filepath.Join(dir, "loop.elf")
	// jal x0, 0 —— 原地死循环。
	if err := os.WriteFile(elfPath, buildTestELF([]uint32{0x0000006f}), 0o644); err != nil {
		t.Fatalf("写测试 ELF 失败: %v", err)
	}
	code := run([]string{"--elf", elfPath, "--max-insn", "5", "--quiet"})
	if code != exitTimeout {
		t.Errorf("退出码=%d，期望 %d", code, exitTimeout)
	}
}

// TestRunUsageErrors 校验缺参数与坏文件的退出码。
func TestRunUsageErrors(t *testing.T) {
	if code := run(nil); code != exitEnvError {
		t.Errorf("缺 --elf 时退出码=%d，期望 %d", code, exitEnvError)
	}
	if code := run([]string{"--elf", filepath.Join(t.TempDir(), "nope.elf"), "--quiet"}); code != exitEnvError {
		t.Errorf("坏文件退出码=%d，期望 %d", code, exitEnvError)
	}
}

// TestRunSigRequiresRange 校验既无 --sig-range 又无符号时的报错路径。
func TestRunSigRequiresRange(t *testing.T) {
	dir := t.TempDir()
	elfPath := filepath.Join(dir, "p.elf")
	if err := os.WriteFile(elfPath, buildTestELF([]uint32{0x00000597}), 0o644); err != nil {
		t.Fatalf("写测试 ELF 失败: %v", err)
	}
	code := run([]string{
		"--elf", elfPath,
		"--sig", filepath.Join(dir, "sig.txt"),
		"--max-insn", "1",
		"--quiet",
	})
	if code != exitEnvError {
		t.Errorf("缺 signature 区间时退出码=%d，期望 %d", code, exitEnvError)
	}
}

// TestSignatureRange 校验区间选择的优先级（显式参数 > 符号表 > 报错）。
func TestSignatureRange(t *testing.T) {
	img := &loader.Image{Symbols: map[string]loader.Symbol{
		"begin_signature": {Name: "begin_signature", Addr: 0x80001000},
		"end_signature":   {Name: "end_signature", Addr: 0x80001010},
	}}

	r, err := signatureRange("", img)
	if err != nil {
		t.Fatalf("按符号推导区间失败: %v", err)
	}
	if r.Begin != 0x80001000 || r.End != 0x80001010 {
		t.Errorf("区间=%#x..%#x，期望 0x80001000..0x80001010", r.Begin, r.End)
	}

	// 显式区间优先于符号。
	r, err = signatureRange("0x1000:0x1008", img)
	if err != nil || r.Begin != 0x1000 || r.End != 0x1008 {
		t.Errorf("显式区间=%#x..%#x（err=%v），期望 0x1000..0x1008", r.Begin, r.End, err)
	}

	// 缺符号且无显式区间 → 报错。
	if _, err := signatureRange("", &loader.Image{Symbols: map[string]loader.Symbol{}}); err == nil {
		t.Error("缺 begin_signature/end_signature 时应报错")
	}
	// 区间反向（end <= begin）→ 报错。
	bad := &loader.Image{Symbols: map[string]loader.Symbol{
		"begin_signature": {Addr: 0x2000},
		"end_signature":   {Addr: 0x2000},
	}}
	if _, err := signatureRange("", bad); err == nil {
		t.Error("反向区间应报错")
	}
}
