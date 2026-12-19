#!/usr/bin/env python3
"""仿真输入内容哈希（ACT 证据新鲜度判据，`I-343`）。

判据本体：**仿真输入的内容**在跑批期间是否变过 —— 而不是「HEAD 是否变过」。
跑批期间补台账/文档/报告不该把 25 分钟的回归判死；反过来，任何人改了 RTL/TB/
testcase/参考模型（已提交或未提交），都必须判失效。

取文件方式：`git ls-files --cached --others --exclude-standard -- rtl verification testbenchs model`
  - 覆盖已跟踪文件 + 未忽略的新增文件；
  - **跳过被忽略的构建产物**（`verification/tb/core/build` 实测 155 GB / 8 万文件，绝不能进哈希）。
按 (相对路径, 内容 sha256) 聚合，输出 32 位 hex（与 `utils/rtl_fingerprint.sh` 的 64 位指纹互补）。

用法：
    python3 utils/sim_inputs_hash.py            # 打印哈希
    python3 utils/sim_inputs_hash.py --files    # 附加文件数

兼容 Python 3.6（本机默认解释器），不要引入 3.7+ 语法。
"""
import hashlib
import subprocess
import sys

ROOTS = ("rtl", "verification", "testbenchs", "model")
EXTS = (".sv", ".svh", ".v", ".vh", ".f", ".sh", ".go", ".json",
        ".S", ".s", ".ld", ".yaml", ".yml", ".py", ".c", ".cpp", ".h")


def tracked_files():
    p = subprocess.run(["git", "ls-files", "--cached", "--others", "--exclude-standard", "--"] + list(ROOTS),
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if p.returncode != 0:
        return []
    return sorted(f for f in p.stdout.decode("utf-8", "replace").splitlines() if f)


def main():
    files = [f for f in tracked_files() if f.endswith(EXTS)]
    h = hashlib.sha256()
    n = 0
    for p in files:
        try:
            with open(p, "rb") as fh:
                body = fh.read()
        except (IOError, OSError):
            continue        # 两次采样之间被删：跳过（rtl 一侧由指纹捕获）
        h.update(p.encode())
        h.update(b"\0")
        h.update(hashlib.sha256(body).digest())
        n += 1
    print(h.hexdigest()[:32])
    if "--files" in sys.argv:
        sys.stderr.write("files=%d roots=%s\n" % (n, ",".join(ROOTS)))


if __name__ == "__main__":
    main()
