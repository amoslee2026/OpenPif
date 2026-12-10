// Command openpifiss 是 OPENPIF ISS 的命令行入口：装载 ELF、运行到 tohost 退出、
// 可选输出 retire trace（JSONL）与 arch-test signature。
//
// 用法：
//
//	openpifiss --elf <file> [--trace out.jsonl] [--sig out.txt --sig-range b:e]
//	         [--max-insn N] [--mem-base 0x80000000] [--mem-size 0x10000000]
//	         [--boot-pc 0x...] [--tohost 0x...]
//
// 退出码约定（与 riscv-arch-test / riscv-tests 的跑批脚本对齐）：
//
//	0  : 程序通过（tohost 退出码 0 且无致命错误）
//	1  : 程序失败（tohost 退出码非 0）
//	2  : ISS 环境错误（ELF 装载失败、未映射地址、未实现指令等）
//	3  : 指令预算耗尽（--max-insn）
//
// @spec-ref spec/design/iss_contract.md §5
// @agent-caution 退出码语义被本地跑批脚本（未随仓分发）依赖（0 pass / 1 fail / 2 env / 3 timeout），改动需同步脚本。
package main

import (
	"errors"
	"flag"
	"fmt"
	"os"

	"openpif/iss/internal/cpu"
	"openpif/iss/internal/isa"
	"openpif/iss/internal/loader"
	"openpif/iss/internal/mem"
	"openpif/iss/internal/sig"
	"openpif/iss/internal/trace"
)

// 退出码常量，语义见文件头注释。
const (
	exitPass     = 0
	exitFail     = 1
	exitEnvError = 2
	exitTimeout  = 3
)

func main() { os.Exit(run(os.Args[1:])) }

// run 执行一次完整会话；抽出成函数以便测试与 os.Exit 隔离。
func run(argv []string) int {
	fs := flag.NewFlagSet("openpifiss", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)

	elfPath := fs.String("elf", "", "要装载的 RISC-V ELF32/64 可执行文件（必填）")
	tracePath := fs.String("trace", "", "retire trace 输出路径（JSON Lines）")
	sigPath := fs.String("sig", "", "signature 输出路径（arch-test 格式）")
	sigRange := fs.String("sig-range", "", "signature 物理区间 \"begin:end\"，缺省用 begin_signature/end_signature 符号")
	maxInsn := fs.Uint64("max-insn", 0, "指令预算（0 表示不限制）")
	memBase := fs.Uint64("mem-base", 0x8000_0000, "RAM 物理基址")
	memSize := fs.Uint64("mem-size", 0x1000_0000, "RAM 容量（字节，默认 256MiB）")
	bootPC := fs.Uint64("boot-pc", 0, "复位向量（0 表示使用 ELF entry）")
	toHost := fs.Uint64("tohost", 0, "tohost 退出寄存器地址（0 表示使用 tohost 符号）")
	traceStart := fs.Uint64("trace-start", 0, "trace 起始退休序号")
	traceCount := fs.Uint64("trace-count", 0, "trace 记录条数（0 表示从 trace-start 起全量）")
	quiet := fs.Bool("quiet", false, "只输出错误，不打印运行摘要")
	// --hart：本实例扮演的 hart 号（= `mhartid` 读值，也是 retire trace 的 hart
	// 字段）。单核运行固定 0；多核 golden 由上层按 hart 逐个跑（M4-C2 多核模型）。
	hartID := fs.Int("hart", 0, "本实例的 hart 号（mhartid 读值，默认 0）")

	if err := fs.Parse(argv); err != nil {
		return exitEnvError
	}
	if *elfPath == "" {
		fmt.Fprintln(os.Stderr, "openpifiss: 缺少 --elf 参数")
		fs.Usage()
		return exitEnvError
	}

	// ── 存储器 ──
	bus := mem.NewBus()
	ram := bus.AddRAM(*memBase, *memSize)
	if ram.Size == 0 {
		fmt.Fprintf(os.Stderr, "openpifiss: 无法分配 %#x 字节 RAM\n", *memSize)
		return exitEnvError
	}

	// ── 装载 ──
	img, err := loader.Load(*elfPath, bus)
	if err != nil {
		fmt.Fprintf(os.Stderr, "openpifiss: %v\n", err)
		return exitEnvError
	}

	// 复位向量：显式 --boot-pc 优先，否则用 ELF entry。
	entry := img.Entry
	if *bootPC != 0 {
		entry = *bootPC
	}

	// tohost：显式参数优先，否则查符号表（riscv-tests 链接脚本必导出该符号）。
	th := *toHost
	if th == 0 {
		if s, ok := img.Symbol("tohost"); ok {
			th = s.Addr
		}
	}

	cfg := cpu.DefaultConfig()
	cfg.BootPC = entry
	cfg.MaxCycles = *maxInsn
	cfg.ToHost = th
	cfg.TraceStart = *traceStart
	cfg.TraceCount = *traceCount
	cfg.HartID = *hartID

	// ── trace ──
	// 防护：同时开 trace 又不设指令上限时，死循环会把 trace 写成 GB 级文件
	// （2026-11-13 实测 m3_xt 用例上写出 5.9 GB）。给一条显式告警，不改默认行为。
	if *tracePath != "" && *maxInsn == 0 {
		fmt.Fprintf(os.Stderr, "openpifiss: 警告：已开 --trace 但 --max-insn=0（无上限）；"+
			"若程序死循环会持续写盘，建议同时给 --max-insn 或 --trace-count\n")
	}
	var tr *trace.Writer
	if *tracePath != "" {
		tr, err = trace.Create(*tracePath)
		if err != nil {
			fmt.Fprintf(os.Stderr, "openpifiss: 创建 trace 失败: %v\n", err)
			return exitEnvError
		}
		defer tr.Close() // 异常路径也要落盘
	}

	c := cpu.New(cfg, bus, tr)

	// ── 运行 ──
	code, runErr := c.Run()

	if tr != nil {
		// 这里显式 Close 一次（defer 内的第二次调用是安全的空操作），
		// 以便在打印摘要前确保文件已落盘。
		if cerr := tr.Close(); cerr != nil {
			fmt.Fprintf(os.Stderr, "openpifiss: 关闭 trace 失败: %v\n", cerr)
			if runErr == nil {
				runErr = cerr
			}
		}
	}

	// ── signature ──
	var sigWords int
	if *sigPath != "" {
		r, rerr := signatureRange(*sigRange, img)
		if rerr != nil {
			fmt.Fprintf(os.Stderr, "openpifiss: %v\n", rerr)
			return exitEnvError
		}
		n, derr := sig.DumpFile(bus, r, *sigPath)
		if derr != nil {
			fmt.Fprintf(os.Stderr, "openpifiss: signature 导出失败: %v\n", derr)
			return exitEnvError
		}
		sigWords = n
	}

	if !*quiet {
		printSummary(img, c, entry, th, sigWords, *sigPath)
	}

	// ── 退出码裁决 ──
	switch {
	case errors.Is(runErr, cpu.ErrMaxCycles):
		fmt.Fprintf(os.Stderr, "openpifiss: 指令预算耗尽（%d 条），PC=%#x\n", *maxInsn, c.PC)
		return exitTimeout
	case runErr != nil:
		fmt.Fprintf(os.Stderr, "openpifiss: 运行中止于 PC=%#x: %v\n", c.PC, runErr)
		return exitEnvError
	case code != 0:
		fmt.Fprintf(os.Stderr, "openpifiss: 测试失败，tohost 退出码 %d\n", code)
		return exitFail
	}
	return exitPass
}

// signatureRange 决定 signature 区间：显式参数优先，否则用 ELF 的
// begin_signature/end_signature 符号（riscv-arch-test 的固定约定）。
func signatureRange(spec string, img *loader.Image) (sig.Range, error) {
	if spec != "" {
		return sig.ParseRange(spec)
	}
	begin, okB := img.Symbol("begin_signature")
	end, okE := img.Symbol("end_signature")
	if !okB || !okE {
		return sig.Range{}, fmt.Errorf("镜像缺少 begin_signature/end_signature 符号，请用 --sig-range 显式指定")
	}
	if end.Addr <= begin.Addr {
		return sig.Range{}, fmt.Errorf("signature 符号区间非法：[%#x,%#x)", begin.Addr, end.Addr)
	}
	return sig.Range{Begin: begin.Addr, End: end.Addr}, nil
}

// printSummary 打印运行摘要（stderr，避免污染 stdout 上可能的 signature 输出）。
func printSummary(img *loader.Image, c *cpu.Core, entry, tohost uint64, sigWords int, sigPath string) {
	fmt.Fprintf(os.Stderr, "openpifiss: elf=%s entry=%#x tohost=%#x\n", img.Path, entry, tohost)
	for _, s := range img.Segments {
		fmt.Fprintf(os.Stderr, "  seg%d vaddr=%#x paddr=%#x filesz=%#x memsz=%#x flags=%v\n",
			s.Index, s.Vaddr, s.Paddr, s.Filesz, s.Memsz, s.Flags)
	}
	fmt.Fprintf(os.Stderr, "  priv=%s pc=%#x instret=%d cycles=%d exited=%v\n",
		c.Priv, c.PC, c.Instret, c.Cycles, c.Exited)
	if sigPath != "" {
		fmt.Fprintf(os.Stderr, "  signature: %s (%d words)\n", sigPath, sigWords)
	}
	if tr := c.Tr; tr != nil {
		fmt.Fprintf(os.Stderr, "  trace records=%d\n", tr.Count())
	}
	// 保留对 isa 包的引用：摘要里打印 ISA 表规模，便于确认生成表是否合入。
	fmt.Fprintf(os.Stderr, "  isa entries=%d (含 RV64D，见 assumptions A-17′)\n", len(isa.Entries))
}
