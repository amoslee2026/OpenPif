// 本文件实现执行器注册表：指令名 → ExecFn 的全局映射。
//
// 为什么用「指令名」做键：译码表（isa.Entry.Name）来自 riscv-opcodes，
// 与执行器实现文件天然一一对应；新增扩展只需在自己的 init 中 Register，
// 无需修改本文件或译码表结构（契约 §3 的 Register/handlerFor 冻结签名）。
//
// 约束：
//   - Register 只能在 init 阶段调用；重复注册同一名字是编程错误，直接 panic
//     （运行期不会发生，因此不影响「执行器不得 panic」的规则）。
//   - 未注册的指令由 Step 返回 "unimplemented: xxx" 致命错误，而不是静默 trap，
//     以免把「ISS 覆盖缺口」伪装成「程序非法指令」。
//
// @spec-ref spec/design/iss_contract.md §3、§5（硬门测试）
// @agent-caution 各扩展轨新增执行器时必须使用与 isa.Entry.Name 完全一致的名字。
package cpu

import (
	"sort"

	"openpif/iss/internal/isa"
)

// ExecFn 是单条指令的执行器签名。
// 约定：正常的控制流改道必须经 c.SetNextPC；异常必须经 c.Trap（返回 ErrTrap）；
// 不得 panic，未实现的情况返回 fmt.Errorf("unimplemented: %s", name)。
type ExecFn func(c *Core, in *isa.Insn) error

// handlers 是全局注册表。map 读取在 init 完成后是只读的，因此并发多 hart 安全。
var handlers = map[string]ExecFn{}

// Register 注册一个执行器。name 必须与 isa.Entry.Name 逐字一致（含 "c." 前缀
// 的压缩指令除外——压缩指令展开后按基础指令名注册）。
func Register(name string, fn ExecFn) {
	if name == "" {
		panic("cpu: Register 的指令名为空")
	}
	if fn == nil {
		panic("cpu: Register(" + name + ") 的执行器为 nil")
	}
	if _, dup := handlers[name]; dup {
		panic("cpu: 重复注册执行器: " + name)
	}
	handlers[name] = fn
}

// handlerFor 返回指令名对应的执行器；未注册返回 nil。
func handlerFor(name string) ExecFn { return handlers[name] }

// RegisteredNames 返回已注册的指令名（升序），用于调试与测试报告。
func RegisteredNames() []string {
	names := make([]string, 0, len(handlers))
	for n := range handlers {
		names = append(names, n)
	}
	sort.Strings(names)
	return names
}

// OwnerTrack 返回「不由 CORE 轨提供执行器」的指令归属：
//   - 已分配到其它任务轨的扩展 → 轨道名（"CSR"/"MA"/"FP"/"VEC"/"XT"/"EXPAND"）；
//   - 生成表带入但当前波次未分配任务轨的扩展 → 扩展名本身（"Zbb"、"Zicbom" …）；
//   - 空字符串 → 必须由 CORE 轨注册执行器。
//
// 该函数是硬门测试 TestAllInScopeHaveHandlers 的豁免依据：译码表里出现的每条
// in-scope 指令，要么有同名 handler，要么在此显式列出归属。这样当生成表
// （tables_gen.go）合入后，缺口会以「测试列出缺失项」的方式暴露，而不是靠人眼。
//
// 判定顺序说明：Zicsr 指令在 riscv-opcodes 中归在 "I" 扩展下，因此 csrr* 必须
// 靠名字前缀识别；其余一律按 Entry.Ext 判定，避免维护一份易腐的名字清单。
func OwnerTrack(name string) string {
	// 1) 名字前缀优先：处理「扩展标签不足以区分」的两类。
	switch {
	case hasAnyPrefix(name, "csrr"):
		return "CSR"
	case hasAnyPrefix(name, "c."):
		// 压缩指令由 isa.ExpandCompressed 展开为 32 位等价指令，不注册执行器。
		return "EXPAND"
	}

	// 2) 按生成表给出的扩展标签判定归属。
	e := isa.FindByName(name)
	if e == nil {
		// 表中不存在（例如 D 扩展已被生成器按 A-17 剔除）：交给硬门测试报告缺口。
		return ""
	}
	switch e.Ext {
	case isa.ExtNameI, isa.ExtNameS, isa.ExtNameSystem, isa.ExtNameC,
		isa.ExtNameZba, isa.ExtNameZbb, isa.ExtNameZbc, isa.ExtNameZbs,
		isa.ExtNameZbkb, isa.ExtNameZbkx, isa.ExtNameZicond, "":
		return "" // 基础整数 / 特权 / system / Zb* / Zicond：由 CORE 提供执行器
	case isa.ExtNameM, isa.ExtNameA:
		return "MA"
	case isa.ExtNameF, isa.ExtNameD, isa.ExtNameZfa, isa.ExtNameZfh:
		return "FP"
	case isa.ExtNameV:
		return "VEC"
	case isa.ExtNameXThead:
		return "XT"
	}
	// 3) 其余扩展（Zawrs/Zicbom/Zicboz/
	// Zihintpause …）由生成表带入，但当前波次未分配任务轨：返回扩展名作为
	// 显式豁免标签。执行到这些指令时 Step 仍返回 "unimplemented: <name>"，
	// 覆盖缺口不会被静默吞掉。
	return e.Ext
}

// hasAnyPrefix 判断 s 是否以任一前缀开头。
func hasAnyPrefix(s string, prefixes ...string) bool {
	for _, p := range prefixes {
		if len(s) >= len(p) && s[:len(p)] == p {
			return true
		}
	}
	return false
}
