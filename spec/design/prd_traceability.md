---
title: PRD 需求追溯矩阵
type: list
purpose: spec
status: generated
version: 0.2.0
created: 2026-11-18
audience: both
direction: both
tags: [prd, traceability, requirements]
related_docs:
  - prd.md
  - prd_ooo.md
section_meta: []
---

# PRD 需求追溯矩阵

由 `utils/check_prd.py` 从 `prd.md` 与 `prd_ooo.md` 的表格机器生成；请勿手改。

覆盖：**300 / 300** 条 REQ（100%）。

| REQ ID | 需求陈述 | 指标/取值 | 所在文件 | 承接 MAS | 验证层 |
|---|---|---|---|---|---|
| REQ-ISA-001 | 实现 RV64I 基础整数指令集 | 63 条，11 类 | prd.md | mas_frontend.md / mas_backend.md | ACT + unit/integration |
| REQ-ISA-002 | 实现 RV64M 乘除法 | 13 条 | prd.md | mas_frontend.md / mas_backend.md | ACT |
| REQ-ISA-003 | 实现 RV64A 原子指令 | 22 条（LR/SC 各 2 + AMO 18） | prd.md | mas_frontend.md / mas_backend.md | ACT + unit/integration |
| REQ-ISA-004 | 实现 RV64F 单精度浮点 | 30 条（运算 9 + 符号注入 3 + 传送 2 + 比较 5 + 转换 8 + 访存 2 + 分类 1） | prd.md | mas_frontend.md / mas_backend.md | ACT + unit/integration |
| REQ-ISA-005 | 实现 RV64D 双精度浮点 | 以 RV64FD 为目标；D 指令编码与语义按 RISC-V 标准 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-ISA-006 | 实现 RV64C 压缩指令 | 37 条 | prd.md | mas_frontend.md / mas_backend.md | ACT |
| REQ-ISA-007 | 实现厂商扩展指令 | 7 子集：算术 / 位操作 / 内存访问 / Cache / 多核同步 / 半精度浮点 / 协处理器；逐条以实现清单为准 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-ISA-008 | 仅支持小端 | 不支持大端 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-ISA-009 | 架构寄存器规格 | GPR 32×64（x0 硬绑 0）、FPR 32×64、VR 32×128 | prd.md | mas_frontend.md / mas_backend.md | unit/integration + review |
| REQ-ISA-010 | `misa` 只读 | 目标复位值 0x8000_0000_00b4_112f；写无效。用户 2026-11-18 决策 1-02 批准补齐 B 并恢复 bit1；RTL 落地前 as-built 仍为 0x8000_0000_00b4_112d | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-ISA-011 | 浮点数据布局约束 | 单精度占低 32 位、高 32 位必须全 1；半精度占低 16 位、高 48 位必须全 1 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-ISA-012 | 扩展使能互斥 | CUSTISAEE 与 COPINSTEE 硬件互斥；算术/位操作/内存访问类要求 CUSTISAEE=1 且 COPINSTEE=0 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-ISA-013 | 版本符合 Zicsr / Zifencei | 均为 2.0 | prd.md | mas_frontend.md / mas_backend.md | ACT |
| REQ-ISA-014 | 版本符合 Sstc / Sscofpmf | Sstc 0.5.4-3f9ed34；Sscofpmf 支持 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-ISA-015 | 版本符合 Svnapot / Svpbmt / Svinval | 均为 1.0 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-ISA-016 | 版本符合 Zicbom / Zicboz / Zicbop | 1.0.1-b34ea8a（Ratified，2022-05-13） | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-ISA-017 | 版本符合 Zfh / Zfa / bfloat16 | Zfh 1.0；Zfa 支持；bfloat16 1.0.0-rc1（Frozen） | prd.md | mas_frontend.md / mas_backend.md | ACT |
| REQ-ISA-018 | 版本符合位操作扩展 | 实现 Zba / Zbb / Zbc / Zbs；编码与语义按 RISC-V Bit-Manip 1.0.0-38-g865e7a7；用户 2026-11-18 决策 1-02 批准补齐，misa.B 恢复置位，见 R-11 | prd.md | mas_frontend.md / mas_backend.md | ACT |
| REQ-ISA-019 | 版本符合密码学扩展 | Zbkc / Zkt 支持；Zkt 延时固定（MXSTATUS.ZKTE=1） | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-ISA-020 | 版本符合 Zawrs / ZiCond / Zihintpause / Zihintntl | Zawrs 1.0；ZiCond 1.0（2023-02-22）；Zihintpause 2.0；Zihintntl 支持 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-ISA-021 | Zc 代码压缩扩展 | 扩展清单与取值两处自相矛盾（清单 Zca/Zcf/Zcb/Zcmb/Zcmp/Zcmpe/Zcmt vs 取值 Zca/Zcd/Zcb）；实现集合须在 MAS 冻结并记偏差 | prd.md | mas_frontend.md / mas_backend.md | review |
| REQ-CORE-001 | 流水级数 | 9~12 级 | prd.md | mas_frontend.md / mas_backend.md | review |
| REQ-CORE-002 | 译码 / 执行宽度 | 每周期译码 4 条、执行 10 条 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-CORE-003 | 执行模型 | 按序取指、乱序发射、乱序完成、按序退休 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-CORE-004 | 退休宽度 | 每时钟周期 3 条 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-CORE-005 | 取指宽度 | IFU 一次最多取 8 条并并行处理 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-CORE-006 | 条件分支预测器 | BHT 64 Kbit，BI-MODE，1 条分支/周期；覆盖 8 条条件分支 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-CORE-007 | 分支目标缓存器 | 1024 / 2048 表项可配，2 路组相联 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-CORE-008 | 返回地址栈 | 12 层 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-CORE-009 | 间接跳转预测器 | 256 表项 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-CORE-010 | 快速跳转目标预测器 | 取指第一级命中，减少 ≥1 周期损失 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-CORE-011 | 寄存器重命名 | 基于物理寄存器；支持 0 延时 move | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-CORE-012 | 访存发射 | 标量 load/store 双发射；矢量 load/store 单发射；全乱序 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-CORE-013 | 总线并发与写合并 | 读写各 8 路并发；支持写合并 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-CORE-014 | 数据预取 | 8 通道；stride 1~32 行，支持正/反向 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-CORE-015 | 短循环缓存 | 32 B 容量，命中时关闭 I-Cache/BHT/BTB 访问 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-CORE-016 | 精确异常 | 异常在指令退休时响应；异常指令退休前后续指令不得改变 CPU 状态 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-CORE-017 | 典型执行延时 | ALU/分支 1；MUL 4；DIV 3~20；FDIV/FSQRT 8~14 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-CORE-018 | 非阻塞访存 | 缓存缺失后支持总线并行访问 | prd.md | mas_frontend.md / mas_backend.md | unit/integration |
| REQ-CSR-001 | 特权模式 | M / S / U 三态；复位进入 M 模式 | prd.md | mas_backend.md | unit/integration |
| REQ-CSR-002 | 标准 CSR 范围 | 全量实现：M 模式（信息/异常配置/异常处理/环境配置/PMP/计数/调试）；S 模式 14 项；U 模式（FP 3 + 计数 3 + 矢量 7） | prd.md | mas_backend.md | review |
| REQ-CSR-003 | 厂商扩展 CSR 规模 | 55 项（M 36 + S 18 + U 1） | prd.md | mas_backend.md | review |
| REQ-CSR-004 | 厂商与版本标识 | mvendorid=0x5B7；mimpid[27:24] 主版本 / [23:18] 子版本 / [17:12] 补丁 | prd.md | mas_backend.md | unit/integration |
| REQ-CSR-005 | `mstatus` 关键字段 | SIE/MIE/SPIE/MPIE/SPP/MPP/FS/XS/MPRV/SUM/MXR/TVM/TW/TSR/VS/UXL/SXL/SD | prd.md | mas_backend.md | unit/integration |
| REQ-CSR-006 | 陷阱入口模式 | mtvec.MODE=0 统一入口；MODE=1 中断入口=Base+4×cause | prd.md | mas_backend.md | unit/integration |
| REQ-CSR-007 | 异常/中断委托 | medeleg 低 16 bit；mideleg 支持 5 类可降级中断 | prd.md | mas_backend.md | unit/integration |
| REQ-CSR-008 | 同步异常覆盖 | 必须支持 13 类：1/2/3/4/5/6/7/8/9/11/12/13/15 | prd.md | mas_backend.md | ACT + unit/integration |
| REQ-CSR-009 | 中断类型覆盖 | 必须支持 8 类：1/3/5/7/9/11/13/16 | prd.md | mas_backend.md | unit/integration |
| REQ-CSR-010 | 中断优先级 | 13 级：L1 ECC > M 外部 > M 软件 > M 计时器 > S 外部 > S 软件 > S 计时器 > PMU 溢出 > 各降级版本 | prd.md | mas_backend.md | unit/integration |
| REQ-CSR-011 | 中断嵌套 | 无硬件自动嵌套；MIE/MPIE 单层保存恢复 | prd.md | mas_backend.md | unit/integration |
| REQ-CSR-012 | 有效特权宽度 | mstatus.SXL/UXL 只读固定 2（64 位）；U 模式虚拟地址宽度可配 32/64，配 32 时 VA[63:32] 必须为 0，否则 page fault | prd.md | mas_backend.md | unit/integration |
| REQ-CSR-013 | `mtval` 更新规则 | 访问错误/页错误/非对齐写虚拟地址；非法指令写指令码；断点/环境调用写 0 | prd.md | mas_backend.md | unit/integration |
| REQ-CSR-014 | `mstatus.TVM/TW/TSR` | TVM=1 时 S 模式访问 satp/sfence 非法；TW=1 时 S 模式 wfi 非法；TSR=1 时 S 模式 sret 非法 | prd.md | mas_backend.md | unit/integration |
| REQ-CSR-015 | TEE 相关扩展 CSR | mzoneid / mllcpid / mllwp / msbepa / msbepa2 / mcper 等按定义实现 | prd.md | mas_backend.md | unit/integration |
| REQ-MM-001 | 内存一致性模型 | 弱序（Weak Memory Ordering）；同址保序；异址放松；other-multi-copy 原子 | prd.md | mas_memory.md | unit/integration + formal |
| REQ-MM-002 | 显式顺序指令 | SYNC / SYNC.S / SYNC.I / SYNC.IS 四个变体 | prd.md | mas_memory.md | unit/integration |
| REQ-MM-003 | SYSMAP 地址属性 | 8 段，边界 4 KB 对齐；未命中默认 Device（SO=1） | prd.md | mas_memory.md | unit/integration |
| REQ-MM-004 | PTE 内存类型 | PBMT：0=PMA / 1=NC / 2=IO / 3=保留；由 menvcfg.PBMTE 使能 | prd.md | mas_memory.md | unit/integration |
| REQ-MM-005 | 分页模式 | SV39 / SV48；VA 39/48 → PA 40/48 | prd.md | mas_memory.md | ACT + unit/integration |
| REQ-MM-006 | TLB 结构 | I-uTLB 16 项全相联 + D-uTLB 16 项全相联 + jTLB 4 路组相联 | prd.md | mas_memory.md | review |
| REQ-MM-007 | TLB 页大小 | uTLB/jTLB 混合支持 4 KB / 2 MB / 1 GB | prd.md | mas_memory.md | unit/integration |
| REQ-MM-008 | TLB 命中延时 | uTLB 命中当拍；jTLB 命中 3 周期 | prd.md | mas_memory.md | unit/integration |
| REQ-MM-009 | NAPOT 大页 | 仅 64 KiB 连续区（pte.napot=4）；其他编码 page fault | prd.md | mas_memory.md | unit/integration |
| REQ-MM-010 | 权限检查 | PMP 与 PTE 的 R/W/X 取最小权限；PTE A/D/U/G/RSW 语义按 RISC-V 特权规范 | prd.md | mas_memory.md | unit/integration |
| REQ-MM-011 | PMP 规格 | 8/16/32/64 项；粒度 4 KB；OFF/TOR/NAPOT；不支持 NA4；L 位锁；可选 ePMP | prd.md | mas_memory.md | unit/integration |
| REQ-MM-012 | PMP 寄存器 | 每项 8 bit 配置 + 64 bit 地址；pmpcfg 8 项/寄存器；仅 M 模式可访问 | prd.md | mas_memory.md | unit/integration |
| REQ-MM-013 | 非对齐访问 | MXSTATUS.MM=1 时仅在 SO=0 区硬件处理非对齐；默认 1 | prd.md | mas_memory.md | unit/integration |
| REQ-MM-014 | 页表遍历 | SV39 3 级 / SV48 4 级；PTE 64 bit 格式；遍历入口需 PMP 读权限 | prd.md | mas_memory.md | unit/integration |
| REQ-MM-015 | TLB 失效与保护 | SFENCE.VMA；jTLB 校验错误按 miss 处理并重新遍历 | prd.md | mas_memory.md | unit/integration |
| REQ-MEM-001 | L1 I-Cache 组织 | 32/64 KB，2 路，64 B 行，VIPT，FIFO 替换，128 bit/访问 | prd.md | mas_memory.md / mas_l2.md | unit/integration |
| REQ-MEM-002 | L1 I-Cache 校验 | 可选奇偶校验；tag 28 bit / data 32 bit 粒度 | prd.md | mas_memory.md / mas_l2.md | unit/integration |
| REQ-MEM-003 | L1 D-Cache 组织 | 32/64 KB，2 路，64 B 行，PIPT，FIFO；读 128 bit / 写 256 bit | prd.md | mas_memory.md / mas_l2.md | unit/integration |
| REQ-MEM-004 | L1 D-Cache 写策略 | 写回-写分配 + 写回-写不分配；任意字节掩码；自适应写分配（MHINT.AMR） | prd.md | mas_memory.md / mas_l2.md | unit/integration |
| REQ-MEM-005 | L1 D-Cache ECC | 1 bit 纠错、2 bit 检错并中断（向量 16）；TAG 29 bit→7 ECC、DATA 32 bit→7 ECC | prd.md | mas_memory.md / mas_l2.md | unit/integration |
| REQ-MEM-006 | L2 组织 | 256 KB/512 KB/1 MB/2 MB/4 MB/8 MB；16 路；64 B 行；PIPT；FIFO | prd.md | mas_memory.md / mas_l2.md | unit/integration |
| REQ-MEM-007 | L2 包含关系 | 对 L1 D-Cache 严格 Inclusive；对 L1 I-Cache 非严格 Inclusive | prd.md | mas_memory.md / mas_l2.md | unit/integration |
| REQ-MEM-008 | L2 流水与带宽 | 2 bank（按 PA[6]），2 请求/周期，4×128 bit 微块，1024 bit/周期 | prd.md | mas_memory.md / mas_l2.md | unit/integration |
| REQ-MEM-009 | L2 RAM 延时 | TAG setup 0/1 + latency 1~5；DATA setup 0/1 + latency 1~8；有效最大 9 周期 | prd.md | mas_memory.md / mas_l2.md | unit/integration |
| REQ-MEM-010 | L2 ECC | 可选；1 bit 纠错、2 bit 检错并中断；TAG/DATA/Dirty 分别编码 | prd.md | mas_memory.md / mas_l2.md | unit/integration |
| REQ-MEM-011 | L2 预取 | 指令预取 0/1/2/3 条 + TLB 预取 1 条；4 KB 边界停止 | prd.md | mas_memory.md / mas_l2.md | unit/integration |
| REQ-MEM-012 | L2 partition 与 flush | 支持 partition（由 MCCR2.PAE 使能）；cluster 下电时由 flush_req/done 握手清空 L2 | prd.md | mas_memory.md / mas_l2.md | unit/integration |
| REQ-MEM-013 | 一致性协议 | L1 D-Cache 与 L2 均为 MESI；CIU 2 路监听缓冲；DVM 广播 TLB/I-Cache 无效 | prd.md | mas_memory.md / mas_l2.md | unit/integration |
| REQ-MEM-014 | 独占访问监测 | 每核 1 个局部监测器（L1D）+ 1 个全局监测器（L2）；LR/SC 地址与 size 完全匹配才成功 | prd.md | mas_memory.md / mas_l2.md | unit/integration |
| REQ-MEM-015 | Cache 维护指令 | 18 条（ICACHE 4 + DCACHE 14），覆盖按地址/全部、清脏、无效、清脏并无效 | prd.md | mas_memory.md / mas_l2.md | unit/integration |
| REQ-MEM-016 | 复位后 cache 状态 | L1 自动无效化且默认关闭；L2 自动无效化后自动开启且不可关闭 | prd.md | mas_memory.md / mas_l2.md | unit/integration |
| REQ-MEM-017 | Cache 控制寄存器 | mhcr/shcr、mcor、mcins/mcindex/mcdata0-1、mccr2、mcer/scer、meicr | prd.md | mas_memory.md / mas_l2.md | unit/integration |
| REQ-MEM-018 | L2 ECC 中断号 | 中断号定义内部不一致（固定 PLIC ID=1 与由客户集成决定两说）；实现取可配置并在 MAS 记录 | prd.md | mas_memory.md / mas_l2.md | review |
| REQ-VEC-001 | 矢量架构 | RVV，VLEN=128，32 个矢量寄存器 | prd.md | mas_vector.md | unit/integration |
| REQ-VEC-002 | 分组与元素宽度 | LMUL=1/2/4/8；SEW=8/16/32/64 | prd.md | mas_vector.md | unit/integration |
| REQ-VEC-003 | 数据类型 | 整型 INT8/16/32/64；浮点 BF16/FP16/FP32 | prd.md | mas_vector.md | unit/integration |
| REQ-VEC-004 | 矢量 CSR | 7 个：vstart/vxsat/vxrm/vcsr/vl/vtype/vlenb | prd.md | mas_vector.md | unit/integration |
| REQ-VEC-005 | vstart 约束 | 运算类要求 vstart=0；仅矢量 store 支持非 0；每条指令后清零 | prd.md | mas_vector.md | unit/integration |
| REQ-VEC-006 | 矢量异常边界 | 仅矢量 load 可触发异常；运算/store 不触发（store 忽略 BRESP 错误） | prd.md | mas_vector.md | unit/integration |
| REQ-VEC-007 | 矢量流水线 | 2 条：矢量运算 + 矢量数据存储；访存位宽 128 bit | prd.md | mas_vector.md | review |
| REQ-VEC-008 | 矢量算力 | 4 核 2 GHz：512 GOPS@int8、256 GFlops@FP16 | prd.md | mas_vector.md | unit/integration |
| REQ-VEC-009 | 矢量版本 | 统一按 V 1.0 实现；版本表述取舍（1.0 与 1.0-rc1）必须记入 MAS | prd.md | mas_vector.md | review |
| REQ-PIC-001 | CLINT 地址空间 | 64 KB；仅字对齐访问；最多 256 核 | prd.md | mas_pic.md | unit/integration |
| REQ-PIC-002 | CLINT 寄存器映射 | MSIP=0x4000000+4n；MTIMECMP=0x4004000+8n；MTIME=0x400bff8；SSIP=0x400c000+4n；STIMECMP=0x400d000+8n；STIME=0x400ffff8 | prd.md | mas_pic.md | unit/integration |
| REQ-PIC-003 | 系统计时器 | 全系统 1 个 64 位、always-on、不可写、仅复位清 0 | prd.md | mas_pic.md | unit/integration |
| REQ-PIC-004 | 计时器中断条件 | 比较值 ≤ 计数值时触发；各核私有比较寄存器 | prd.md | mas_pic.md | unit/integration |
| REQ-PIC-005 | PLIC 中断源 | ≤1023 个；支持电平与脉冲；32 级优先级，可编程值 1~31（0 保留） | prd.md | mas_pic.md | unit/integration |
| REQ-PIC-006 | PLIC 仲裁规则 | M 模式优先于 S 模式；同优先级中断 ID 小者优先；claim/complete 流程 | prd.md | mas_pic.md | unit/integration |
| REQ-PIC-007 | PLIC 地址空间 | 寄存器组 PRIO/IP/IE/CTRL/TH/CLAIM；空间 64 MB（与「PLIC+CLINT 共 128 MB」表述不一致，MAS 记录） | prd.md | mas_pic.md | review |
| REQ-PIC-008 | 中断分组 | 4 种上下文（REE/TEE × 普通/安全）；mideleg 位 1/5/9 与 mie 对应位配置 | prd.md | mas_pic.md | unit/integration |
| REQ-PIC-009 | 多 cluster 中断分发 | 支持跨 cluster 外部/局部中断分发 | prd.md | mas_pic.md | unit/integration |
| REQ-SEC-001 | TEE Zone 隔离 | 隔离代码执行、内存、外设、I/O 四维；支持 SMP 与 Zone 间共享内存 | prd.md | mas_cluster.md / mas_memory.md | unit/integration |
| REQ-SEC-002 | Zone 切换 | 由 M 模式可信固件（TF）切换；切换时占用整核并更新域标识 | prd.md | mas_cluster.md / mas_memory.md | unit/integration |
| REQ-SEC-003 | Zone 内存保护 | 每 Zone 一套 PMP 配置；共享内存区域同时授权 | prd.md | mas_cluster.md / mas_memory.md | unit/integration |
| REQ-SEC-004 | 总线主设备保护 | IOPMP 外置；DCP 端口不内建保护，须外接 IOPMP | prd.md | mas_cluster.md / mas_memory.md | unit/integration + review |
| REQ-SEC-005 | Cache 访问保护 | 任何 cache 访问先经 PMP 检查；一致性流量同样受 PMP 约束 | prd.md | mas_cluster.md / mas_memory.md | unit/integration |
| REQ-SEC-006 | 安全中断 | 机器模式中断源仅 M 响应；S 模式中断源按 delegation 分发；降级后 M 模式不响应 | prd.md | mas_cluster.md / mas_memory.md | unit/integration |
| REQ-SEC-007 | 安全调试 | 关闭安全调试时忽略同步/异步/内部断点请求，EBREAK 按 nop 处理 | prd.md | mas_cluster.md / mas_memory.md | unit/integration |
| REQ-SEC-008 | 密码与随机数 | 本 IP 不提供 TRNG / 加解密引擎 / 密钥存储，属 SoC 职责 | prd.md | mas_cluster.md / mas_memory.md | review |
| REQ-DBG-001 | 调试标准 | RISC-V External Debug 0.13.2；5 线 JTAG；多 cluster 单端口 | prd.md | mas_dm.md | unit/integration |
| REQ-DBG-002 | 断点资源 | Min 1 / Typical 3 / Max 8 个硬断点；最大配置可组成触发链 | prd.md | mas_dm.md | unit/integration |
| REQ-DBG-003 | Trigger 类型与匹配 | 4 类（PC/指令码/访存地址/访存数据）× 6 种匹配模式 | prd.md | mas_dm.md | unit/integration |
| REQ-DBG-004 | Abstract command | 仅支持 CSR 与 GPR 读写；内存访问经 program buffer 或 system bus | prd.md | mas_dm.md | unit/integration |
| REQ-DBG-005 | System Bus Access | 可选，独立 AXI；narrow 最小 32 bit；INCR、LEN=0；读写 outstanding=1；不支持乱序/交织/非对齐 | prd.md | mas_dm.md | unit/integration |
| REQ-DBG-006 | 厂商扩展调试寄存器 | ITR 0x1F、CUSTOMCS 0x70、CUSTOMCMD 0x71、COMPID 0x7F；CUSTOMBUF 8 个未实现 | prd.md | mas_dm.md | unit/integration |
| REQ-DBG-007 | 同步/异步调试 | haltreq 同步进入（当前指令退休后）；CUSTOMCMD.type=0 异步立即进入 | prd.md | mas_dm.md | unit/integration |
| REQ-DBG-008 | 调试基础能力 | 软断点、单步/多步、程序快速下载、复位后进调试、JTAG 热插拔 | prd.md | mas_dm.md | unit/integration |
| REQ-PMU-001 | 计数器资源 | hpmcounter3~18（16 个）64 位；19~31 不存在 | prd.md | mas_pmu.md | unit/integration |
| REQ-PMU-002 | 事件集 | 索引 0x1~0x2A（42 个编码），其中 0x10~0x13 未实现；实际实现 38 个事件 | prd.md | mas_pmu.md | unit/integration |
| REQ-PMU-003 | 溢出中断 | 向量 13；mhpmevent 含 OF/MINH/SINH/UINH 过滤位 | prd.md | mas_pmu.md | unit/integration |
| REQ-PMU-004 | 计数控制寄存器 | mcountinhibit、mcounterwen、mcounteren、scounteren、scountinhibit | prd.md | mas_pmu.md | unit/integration |
| REQ-PMU-005 | 触发寄存器 | MHPMSR/MHPMER/SHPMSR/SHPMER；TRIGGER/STOP 与 START/END 两种模式 | prd.md | mas_pmu.md | unit/integration |
| REQ-PMU-006 | Sscofpmf 支持 | scountovf、MINH/SINH/UINH 过滤、mhpmevent 8 位事件号 | prd.md | mas_pmu.md | unit/integration |
| REQ-PM-001 | 电源域划分 | 最多 6 个：PD_CORE×4、PD_TDT×1、PD_CPU×1（含 L2） | prd.md | mas_lpm.md | review |
| REQ-PM-002 | 低功耗模式 | 4 种：正常、核 WFI、单核下电、cluster 下电（另有整体下电简化流程） | prd.md | mas_lpm.md | unit/integration |
| REQ-PM-003 | WFI 行为 | 进入时 lpmd_b=2'b00；中断/复位/调试请求退出；snoop 处理后不回退出 | prd.md | mas_lpm.md | unit/integration |
| REQ-PM-004 | 单核下电 | 核侧 8 步 + 系统侧 5 步；下电后仅复位可重启；重启 7 步 | prd.md | mas_lpm.md | unit/integration |
| REQ-PM-005 | Cluster 下电 | 主核 8 步 + 系统侧 13 步；L2 flush 四相握手；DCP 静默后等 no_op | prd.md | mas_lpm.md | unit/integration |
| REQ-PM-006 | 整体下电简化流程 | 系统前置 2 步 + 核 7 步 + 系统后续 9 步 | prd.md | mas_lpm.md | unit/integration |
| REQ-PM-007 | 低功耗寄存器变化 | MRMR 删除（读 0/写无效）；MSMPR 64 位仅 bit0=SMPEN；MRVBR 各核私有且 MRO | prd.md | mas_lpm.md | unit/integration |
| REQ-PM-008 | 低功耗接口信号 | lpmd_b[1:0]、no_op、l2cache_flush_req/done、dm_core_unavail[x]、clamp | prd.md | mas_lpm.md | review |
| REQ-COP-001 | 指令编码空间 | custom0~custom3；最多 32 个协处理器（index 5 bit） | prd.md | mas_bus.md | unit/integration |
| REQ-COP-002 | 通道与握手 | Req + Resp 两通道；valid/ready 握手 | prd.md | mas_bus.md | unit/integration |
| REQ-COP-003 | 源操作数上限 | scalar ≤3 个；vector ≤4 个（vm 固定指向 v0） | prd.md | mas_bus.md | unit/integration |
| REQ-COP-004 | 矢量参数约定 | lmul=1；vlmax = vlenb/vsew | prd.md | mas_bus.md | unit/integration |
| REQ-COP-005 | 发送与退休 | 确认非投机后按序发送；快速退休，不等待协处理器响应 | prd.md | mas_bus.md | unit/integration |
| REQ-COP-006 | 回写约束 | 需回写的指令必须回写，否则寄存器资源耗尽导致卡死 | prd.md | mas_bus.md | unit/integration |
| REQ-COP-007 | 互联场景 | 单核单协处理器、单核多协处理器、多核共享单/多协处理器 4 类 | prd.md | mas_bus.md | review |
| REQ-INTF-001 | 主接口协议与位宽 | AMBA 4.0 ACE 或 AXI 二选一；数据 128 bit | prd.md | mas_bus.md / mas_cluster.md | unit/integration |
| REQ-INTF-002 | 主接口地址位宽 | 40/44/48 三选一；44 bit 仅在 ACE+SV48 组合出现（二档摘要与三档表述冲突，见 R-12） | prd.md | mas_bus.md / mas_cluster.md | unit/integration |
| REQ-INTF-003 | 主接口 ID | 8 bit（ARID/AWID/RID/BID）；SoC 不得依赖具体编码 | prd.md | mas_bus.md / mas_cluster.md | review |
| REQ-INTF-004 | 主接口 outstanding | 读 7n+42；写 12n+32（n=核数）；cacheable 全局读 42 / 写 32 | prd.md | mas_bus.md / mas_cluster.md | unit/integration |
| REQ-INTF-005 | 主接口传输子集 | BURST 仅 INCR/WRAP4；LEN 0/3；SIZE 1~16 B；支持 exclusive | prd.md | mas_bus.md / mas_cluster.md | unit/integration |
| REQ-INTF-006 | 主接口响应 | OKAY/EXOKAY/SLVERR/DECERR；读错误报异常，写错误忽略 | prd.md | mas_bus.md / mas_cluster.md | unit/integration |
| REQ-INTF-007 | ACE 事务族 | ARSNOOP 通道 11 类（纯数据监听 9 类 + DVM Message/Complete）；AWSNOOP 4 类；DVM 消息 3 类 | prd.md | mas_bus.md / mas_cluster.md | unit/integration |
| REQ-INTF-008 | 主接口时钟比 | 系统时钟:CPU 时钟支持 1:1~1:8 | prd.md | mas_bus.md / mas_cluster.md | unit/integration |
| REQ-INTF-009 | ACE 通道信号 | AC 地址 40 bit；CD 数据 128 bit；CR resp 5 bit（编码按 AMBA ACE） | prd.md | mas_bus.md / mas_cluster.md | unit/integration |
| REQ-INTF-010 | DCP 协议与位宽 | AXI4 从接口；128 bit；地址 40/48；ID 5 bit | prd.md | mas_bus.md / mas_cluster.md | unit/integration |
| REQ-INTF-011 | DCP 并发能力 | 读、写各 8 个并发传输 | prd.md | mas_bus.md / mas_cluster.md | unit/integration |
| REQ-INTF-012 | DCP 传输约束 | 仅 INCR、LEN 0/3；AxSIZE 固定 128 bit；AxCACHE 限 4'b1111/1011/0111；不支持 exclusive | prd.md | mas_bus.md / mas_cluster.md | unit/integration |
| REQ-INTF-013 | DCP 响应与分配 | 仅 OKAY/SLVERR；读/写 L2 分配按 ARCACHE/AWCACHE 三档 | prd.md | mas_bus.md / mas_cluster.md | unit/integration |
| REQ-INTF-014 | LLP 协议与位宽 | AXI4 主接口；128 bit；地址 40/48；ID 8 bit | prd.md | mas_bus.md / mas_cluster.md | unit/integration |
| REQ-INTF-015 | LLP outstanding | 每核读 7、写 12；4 核 28/32 | prd.md | mas_bus.md / mas_cluster.md | unit/integration |
| REQ-INTF-016 | LLP 时钟比 | CPU:LLP 整数倍 1:N，N≤8 | prd.md | mas_bus.md / mas_cluster.md | unit/integration |
| REQ-INTF-017 | LLP 传输能力 | 仅 INCR、LEN=0；支持 exclusive、非对齐、写合并（WSTRB 任意） | prd.md | mas_bus.md / mas_cluster.md | unit/integration |
| REQ-INTF-018 | 调试物理接口 | 5 线 JTAG；tdt_dmi_top APB 端口 1~32；可选 Sys APB Access | prd.md | mas_bus.md / mas_cluster.md | review |
| REQ-INTF-019 | 外部中断接口 | pic_top：中断源 64~1024（step 32）、cluster 1~16、hart 1~256 | prd.md | mas_bus.md / mas_cluster.md | review |
| REQ-INTF-020 | 时钟结构 | 1 个 CPU 主时钟 + 1 个系统时钟；L2 与核同频 | prd.md | mas_bus.md / mas_cluster.md | review |
| REQ-INTF-021 | 复位策略 | 异步置位、同步释放；三级复位同步；`rst_n` 低有效 | prd.md | mas_bus.md / mas_cluster.md | review |
| REQ-INTF-022 | 接口分类 | 时钟复位、总线、中断、调试、低功耗、DFT、CPU 运行观测 7 类 | prd.md | mas_bus.md / mas_cluster.md | review |
| REQ-PERF-001 | 主频 @TSMC 12 nm | 2.0 / 2.2 / 2.5 GHz | prd.md | mas_frontend.md / mas_backend.md / mas_vector.md | synthesis |
| REQ-PERF-002 | CoreMark/MHz | 6.8 / 7.0 / 7.2 | prd.md | mas_frontend.md / mas_backend.md / mas_vector.md | system + unit/integration |
| REQ-PERF-003 | DMIPS/MHz | 5.8 / 6.0 / 6.2 | prd.md | mas_frontend.md / mas_backend.md / mas_vector.md | system + unit/integration |
| REQ-PERF-004 | 矢量算力 | 512 / 512 / 512 GOPS@int8 | prd.md | mas_frontend.md / mas_backend.md / mas_vector.md | unit/integration |
| REQ-PERF-005 | 矢量浮点算力 | 256 / 256 / 256 GFlops@FP16 | prd.md | mas_frontend.md / mas_backend.md / mas_vector.md | unit/integration |
| REQ-PERF-006 | 退休吞吐 | 3 条/周期 | prd.md | mas_frontend.md / mas_backend.md / mas_vector.md | unit/integration |
| REQ-PERF-007 | 访存吞吐 | 标量 2 条/周期；矢量 1 条/周期 | prd.md | mas_frontend.md / mas_backend.md / mas_vector.md | unit/integration |
| REQ-PERF-008 | L2 带宽 | 1024 bit/周期；2 请求/周期 | prd.md | mas_frontend.md / mas_backend.md / mas_vector.md | unit/integration |
| REQ-PERF-009 | L1 访问宽度 | I 128 bit/访问；D 读 128 bit / 写 256 bit | prd.md | mas_frontend.md / mas_backend.md / mas_vector.md | unit/integration |
| REQ-PERF-010 | TLB 延迟 | uTLB 1 周期；jTLB 3 周期 | prd.md | mas_frontend.md / mas_backend.md / mas_vector.md | unit/integration |
| REQ-PERF-011 | 分支恢复 | BJU 单周期完成预测错误处理；快速跳转预测 ≥1 周期收益 | prd.md | mas_frontend.md / mas_backend.md / mas_vector.md | unit/integration |
| REQ-PERF-012 | 典型指令延迟 | ALU 1；MUL 4；DIV 3~20；FDIV/FSQRT 8~14 周期 | prd.md | mas_frontend.md / mas_backend.md / mas_vector.md | unit/integration |
| REQ-PERF-013 | L2 RAM 可配延迟 | TAG 1~5；DATA 1~8（setup=1 时有效 2~9） | prd.md | mas_frontend.md / mas_backend.md / mas_vector.md | unit/integration |
| REQ-PWR-001 | 功耗预算 | 以首轮 PD 签核结果为基线，签核上限 = 基线 × 1.10（≥10% margin）；绝对 W 值未定 | prd.md | architecture.md | PD |
| REQ-PWR-002 | 动态功耗管理 | 实时检测并关断空闲模块；L2 提供全局 ICG；WFI 时关核内全局 ICG | prd.md | architecture.md | unit/integration + PD |
| REQ-PWR-003 | 漏电目标 | cluster 下电后 PD_CPU/PD_CORE 漏电 ≤ 全开漏电的 5% | prd.md | architecture.md | PD |
| REQ-PWR-004 | 低功耗意图 | 提供 UPF 参考（power domain + isolation + retention 策略） | prd.md | architecture.md | review |
| REQ-AREA-001 | 面积预算 | 以首轮综合面积为基线，上限 = 基线 × 1.10；绝对 mm² 待首轮综合后回填 | prd.md | architecture.md | synthesis |
| REQ-AREA-002 | SRAM 要求 | 所有 data RAM 必须支持位写使能；形状/时序/面积可按宏单元调整 | prd.md | architecture.md | review |
| REQ-CLK-001 | 时钟域 | 1 个 CPU 主时钟域 + 1 个系统时钟域（SYS） | prd.md | architecture.md | review |
| REQ-CLK-002 | 频率比 | 主接口 1:1~1:8；LLP 1:N，N≤8 | prd.md | architecture.md | unit/integration |
| REQ-CLK-003 | CDC 处理 | 跨域信号两级同步或异步 FIFO；复位同步器三级别 | prd.md | architecture.md | unit/integration + review |
| REQ-CLK-004 | L2 RAM 时钟 | 配置延迟 ≥2 周期时 RAM clock 采用 2 分频 | prd.md | architecture.md | review |
| REQ-REG-001 | CSR 地址空间 | 标准读写 0x000–0x0FF / 0x400–0x4FF；自定义读写 0x800–0x8FF；标准只读 0xC00–0xC7F/0xC80–0xCBF；自定义只读 0xCC0–0xCFF | prd.md | mas_pic.md / mas_memory.md | review |
| REQ-REG-002 | CLINT 基址 | 64 KB 空间；低 27 位固定映射，高 13 位由 SoC 决定 | prd.md | mas_pic.md / mas_memory.md | review |
| REQ-REG-003 | PLIC 地址空间 | 64 MB（与 128 MB 表述冲突，MAS 记录） | prd.md | mas_pic.md / mas_memory.md | review |
| REQ-REG-004 | 调试寄存器映射 | DMI: ITR 0x1F、CUSTOMCS 0x70、CUSTOMCMD 0x71、COMPID 0x7F | prd.md | mas_pic.md / mas_memory.md | review |
| REQ-REG-005 | CSR 访问权限 | 标准/扩展 CSR 按 CSR 清单的 RO/RW 与特权级执行；越权访问触发非法指令异常 | prd.md | mas_pic.md / mas_memory.md | unit/integration |
| REQ-DFT-001 | 扫描接口 | scan_enable / scan_mode / icg_scan_en / scan_rst_b / dft_clk_rst_b / dft_clk_disable / dft_ram_hold / dft_mcp_hold / dft_clk_sel | prd.md | architecture.md | review |
| REQ-DFT-002 | MBIST 接口 | mbist_mode / mbist_req / mbist_rst_b（ShareBus）；BIST 期间功能复位绑定 0 | prd.md | architecture.md | review |
| REQ-DFT-003 | 扫描覆盖率 | ≥99%（项目目标） | prd.md | architecture.md | synthesis |
| REQ-VERIFY-001 | 功能覆盖率 | 100% | prd.md | verification_plan.md | coverage |
| REQ-VERIFY-002 | 代码覆盖率 | line 100%、branch ≥95%、toggle ≥90% | prd.md | verification_plan.md | coverage |
| REQ-VERIFY-003 | 架构合规 | riscv-arch-test / ACT 子集全 pass（RV64I/M/A/C + 特权态） | prd.md | verification_plan.md | ACT |
| REQ-VERIFY-004 | 系统启动 | Linux 启动到用户态 shell 的 smoke（M4 标签） | prd.md | verification_plan.md | system |
| REQ-VERIFY-005 | Unit TB 覆盖维度 | 正常、边界、背压、复位中/后、异常响应 5 类断言 | prd.md | verification_plan.md | review |
| REQ-CFG-001 | 可配置项集合 | 全部 26 个可配置单元必须由参数实现（pic_top/tdt_dmi_top 为分块标题，不计），无魔法数字 | prd.md | architecture.md | review |
| REQ-CFG-002 | 核数配置 | 1/2/3/4 | prd.md | architecture.md | unit/integration |
| REQ-CFG-003 | Cache 配置 | L1 I/D 32/64 KB；L2 256 KB~8 MB 六档 | prd.md | architecture.md | unit/integration |
| REQ-CFG-004 | 总线配置 | AXI/ACE 二选一；地址 40/44/48；LLP/DCP 有/无 | prd.md | architecture.md | unit/integration |
| REQ-CFG-005 | 调试资源三档 | Min 1 / Typical 3 / Max 8 个断点 | prd.md | architecture.md | unit/integration |
| REQ-DOC-001 | 交付文档集 | 用户文档、集成文档、MAS、验证报告、寄存器参考 | prd.md | architecture.md | review |
| REQ-DOC-002 | RTL 语言与风格 | SystemVerilog IEEE 1800-2017 可综合子集；`always_ff`/`always_comb` | prd.md | architecture.md | review |
| REQ-INTG-001 | ID 编码解耦 | SoC 不得依赖 AXI/ACE ID 的具体编码；编码随版本可能变化 | prd.md | architecture.md / mas_cluster.md | review |
| REQ-INTG-002 | DCP 外部保护 | 使用 DCP 时 SoC 必须外接 IOPMP（或等效） | prd.md | architecture.md / mas_cluster.md | review |
| REQ-INTG-003 | 非缓存独占访问 | NC/Device 区 LR/SC 需系统侧 exclusive monitor，否则结果 UNPREDICTABLE | prd.md | architecture.md / mas_cluster.md | review |
| REQ-INTG-004 | 计时器电源 | 64 位系统计时器必须置于 always-on 电压域 | prd.md | architecture.md / mas_cluster.md | review |
| REQ-INTG-005 | 中断控制器外置 | PLIC/CLINT 采用外置式设计，支持多 cluster | prd.md | architecture.md / mas_cluster.md | review |
| REQ-INTG-006 | 多 cluster 调试桥 | 经 tdt_dmi_top（JTAG→APB）连接，1 个 APB 端口对应 1 个 cluster | prd.md | architecture.md / mas_cluster.md | review |
| REQ-INTG-007 | L2 flush 握手 | SoC 拉高 req → 核返回 done → 拉低 req → 核拉低 done；之后确保 DCP 静默 | prd.md | architecture.md / mas_cluster.md | unit/integration + review |
| REQ-INTG-008 | 复位入口 | 各核复位向量由 pad_core(x)_rvba[39:1] 决定 | prd.md | architecture.md / mas_cluster.md | review |
| REQ-INTG-009 | 时序收敛接口 | 主接口输出 flopped out；DCP 输出 flopped out、输入 flopped in | prd.md | architecture.md / mas_cluster.md | review |
| REQ-INTG-010 | 时钟比 CDC | 1:1~1:8 时钟比下所有总线/低功耗信号必须安全跨域 | prd.md | architecture.md / mas_cluster.md | unit/integration |
| REQ-OOO-001 | 本核 MUST 以 `openpif_core_ooo` 为顶层实体名，且外部端口集合、方向、位宽、顺序 MUST 与同 IP 按序核逐条等价。 | 端口总数 199（output 105 / input 94）；同名同向同宽差异数 MUST 为 0 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration + review |
| REQ-OOO-002 | 本核 MUST 提供与按序核同名的 16 个顶层配置参数，同名参数 MUST 同名同默认值；遗留取指参数 MUST 声明为不影响架构可见行为。 | 16/16 参数同名同默认；3 个遗留参数取任意合法值后架构可见行为差异 MUST 为 0 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration + review |
| REQ-OOO-003 | 本核 MUST 在单 hart、M/S/U 三特权级下提供与按序核逐条等价的架构可见行为；实现差异 MUST 只体现在性能与内部结构。 | ACT 子集与 directed 逐条对拍 100% MATCH；CSR/异常/中断/调试可见状态差异 MUST 为 0 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-004 | 本核 MUST 只保留单一异常汇聚点：任何同步异常与中断 MUST 在提交边界统一生效，MUST NOT 存在绕过该点的第二条通路。 | 异常生效点计数 = 1；构造第二通路注入用例 MUST 0 命中 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration + review |
| REQ-OOO-005 | 本核 MUST 支持在与按序核相同的集成位点直接互换，集成侧 glue、TB 与回归脚本 MUST NOT 需要修改。 | 替换后既有回归 100% 可直接运行；接口适配层新增信号数 MUST 为 0 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration + review |
| REQ-OOO-006 | 本核 MUST 支持每拍取指并交付 ≥2 个取指块，单块 MUST ≥32 B。 | 持续取指带宽 ≥2 块/拍（≥64 B/拍）；单块跨 32 B 边界裂缝 MUST 为 0 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-007 | 本核 MUST 提供取指块缓冲，用于在后端整段停顿时维持供给。 | 缓冲容量 ≥32 个取指块、单块 ≥32 B；停顿 N 拍后 MUST 无缝恢复 ≥N 块供给 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-008 | 本核 MUST 支持每拍向译码交付 ≥1 个对齐指令组。 | 组交付率 ≥1 组/拍；相邻组之间的空泡拍占比 MUST ≤1% | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-009 | 指令组组装 MUST 正确处理跨块重对齐与 RVC/32 位混排边界。 | 跨块边界用例、RVC 与 32 位混排用例 MUST 100% 组正确 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-010 | 指令组 MUST 在首条预测 taken 的分支处截断，截断点之后的指令 MUST NOT 进入同组。 | 组内 taken 分支后残留指令 MUST 0 条 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-011 | 本核 MUST 支持单组 ≥6 条指令成组（组宽可参数化）。 | 单组指令数 ≤6；持续 3 拍满载时组率 MUST ≥1 组/拍 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-012 | 本核 MUST 提供两级分支目标预测：一级直连结构覆盖短历史目标，二级组相联结构覆盖长历史目标。 | 一级 ≥512 项；二级 ≥2048 项 × 4 路；预测目标错误率 MUST ≤1% | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-013 | 本核 MUST 提供基于长历史的条件分支方向预测器，表数与历史长度 MUST 可参数化。 | 起步 ≥4 表、历史长度覆盖 8~119 bit、可扩至 6 表；稳态方向错误率 MUST ≤4% | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-014 | 本核 MUST 提供间接跳转预测与返回地址栈。 | 间接跳转预测 ≥3 表；返回地址栈深度 MUST ≥32 层；返回预测准确率 MUST ≥95% | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-015 | 本核 MUST 每拍查询 ≥2 个指令组的预测信息，并在组内逐条给出方向与目标。 | 查询带宽 ≥2 组/拍；逐条输出方向 + 目标，MUST NOT 因缺项阻塞取指 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-016 | 分支历史状态 MUST 至少保存 128 bit 宽度（可参数化），并随预测队列逐项携带以支持回滚。 | 历史寄存器宽度 ≥128 bit；预测队列深度 ≥64 项；回滚后历史恢复错误 MUST 0 例 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-017 | 条件分支与间接跳转的解析 MUST 在提交前完成；直接跳转 MUST 在同拍确定目标。 | 条件分支/间接跳转误预测惩罚 MUST ≤10 拍；直接跳转目标确定延迟 MUST ≤1 拍 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-018 | 误预测恢复 MUST 分级：前端修正 MUST NOT 冲刷已提交状态；执行级冲刷 MUST 只在后端确有对应项时触发。 | 前端修正冲刷范围 MUST 限定在未提交指令；误冲已提交指令 MUST 0 例 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-019 | L1 指令缓存 MUST 满足容量、相联与缺失合并的并行度下限。 | 容量 ≥32 KB、≥4 路、行 ≥64 B、组 ≥128；缺失状态项 ≥8（demand ≥4 + 预取 ≥4） | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-020 | 本核 MUST 支持每拍译码 ≥6 条指令并展开为等量 uop；RVC MUST 展开为 32 位等价 uop 且保留原指令长度。 | 译码宽度 ≥6 条/拍；uop 数 = 指令数；RVC 展开错误 MUST 0 例 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-021 | 译码 MUST 完成端口类绑定，换名与派发 MUST NOT 再改变端口类。 | 端口类在流水线中变更次数 MUST 为 0 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | review |
| REQ-OOO-022 | 本核 MUST 支持每拍 ≥6 条 uop 的换名与派发。 | 换名宽度 ≥6、派发宽度 ≥6；持续 3 拍满载吞吐 MUST ≥5 uop/拍 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-023 | 架构寄存器到物理寄存器的映射 MUST 覆盖整数、浮点、向量三类，且 MUST 支持无假依赖的连续重命名。 | 映射表 ≥3 类 × 32 项；每拍可分配 ≥6 项且 MUST NOT 引入假依赖停顿 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-024 | 物理寄存器 MUST 提供 ≥184 条的有效在飞窗口。 | 物理寄存器 ≥192、保留水位 ≥8、有效窗口 ≥184；耗尽时 MUST 只停顿派发一级 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-025 | 本核 MUST 提供换名状态快照（checkpoint），用于分支误预测的组边界回滚。 | 快照容量 ≥6 组；覆盖三类映射、空闲表头、队列尾指针、组首 PC、组号与 epoch；组边界回滚 MUST ≤1 拍 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-026 | 回滚 MUST 支持组内部分恢复，无需整组重取。 | 反向走查深度 ≥5、每拍回退 ≥6 条；部分回滚后重复或丢失 uop MUST 0 条 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-027 | 派发 MUST 只有一个整段停顿点；其下游各级 MUST 只按自身端口背压。 | 整段停顿点数 = 1；下游因非本端口原因造成的停顿拍数 MUST 为 0 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-028 | 重定向 MUST 归为互斥三类，且只有后端确有对应项的类别才允许冲刷后端。 | 重定向类别 = 3；多余后端冲刷 MUST 0 次 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-029 | 本核 MUST 提供 ≥7 个发射口，至少覆盖 4 个整数/分支口、1 个乘除口、2 个访存口。 | 发射口 ≥7（ALU ≥4 / MD ≥1 / MEM ≥2）；每拍发射 ≤6 条 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration + review |
| REQ-OOO-030 | 发射队列 MUST 提供足以覆盖 ≥2 拍执行延迟与访存往返的容量。 | 队列容量 ≥ ALU 24 / MD 8 / MEM 24 / FP 12 / VEC 8 条 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-031 | 每个发射口 MUST 独立选择最老且操作数就绪的 uop，同拍不同口 MUST NOT 选中同一条 uop。 | 同一 uop 重复发射 MUST 0 次；单口连续 ≥100 拍无发射 MUST 0 例 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-032 | 本核 MUST 保证指令依赖链延迟不超过规定上限。 | ALU→ALU ≤2 拍；load→消费者 ≤4 拍；乘 ≤4 拍；除 ≤20 拍；FP/VEC MUST 不劣于被复用单元的规格 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-033 | 结果旁路 MUST 限于单条前递通路，其余依赖 MUST 通过物理寄存器堆解决。 | 旁路通路数 = 1；跨 ≥2 级的直送通路 MUST 0 条 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | review |
| REQ-OOO-034 | 物理寄存器堆 MUST 支持每拍 ≥10 次写、≥28 次读，并 MUST 正确处理同拍同一寄存器双写。 | 写口 ≥10、读口 ≥28（含 ≥8 个分支专用读口）；双写冲突 MUST 取程序序更年轻的值，取错 MUST 0 例 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-035 | 重排序窗口 MUST 支撑每拍 4~6 条提交，并 MUST 保证异常项本身不提交。 | 窗口容量 ≥192 项；提交宽度 4~6 条/拍；异常项提交 MUST 0 条 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-036 | 外部观测 MUST 保证每条退休指令恰好上报一次，且顺序与程序序一致。 | 提交宽度 6 > 观测口 3 时重放队列 ≥16 项；漏报与重报 MUST 各为 0 条 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-037 | L1 数据缓存 MUST 满足容量、相联与流水深度下限。 | 容量 ≥32 KB、≥4 路、行 ≥64 B、组 ≥128；访存流水 ≥3 级 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-038 | 本核 MUST 支持每拍 ≥2 条 load 与 ≥2 条 store 的发射能力，并 MUST 保证 store 可持续排空。 | load 发射 ≥2 条/拍；store 发射 ≥2 条/拍；store 排空 ≥1 条/拍 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-039 | 访存队列 MUST 提供覆盖缺失往返的容量。 | load 队列 ≥48、store 队列 ≥32、写缓冲 ≥32；队列满时 MUST 只回压对应端口 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-040 | store MUST 在提交后才对存储器可见；任何路径 MUST NOT 越过提交点写内存。 | 越过提交点的写操作 MUST 0 次；提交前 store 对总线可见 MUST 0 次 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration + review |
| REQ-OOO-041 | load 越过更老的 store 时 MUST 做地址与年龄检查。 | 命中更老 store 的 load MUST 前递或阻塞；读到错误数据 MUST 0 例 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-042 | 地址翻译 MUST 支持 BARE 与 Sv39 两档，并 MUST 复用既有 MMU 的翻译语义。 | BARE 档 I 侧同拍、D 侧 ≤1 拍；Sv39 档翻译结果与既有 MMU 逐条一致 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration + review |
| REQ-OOO-043 | 非对齐访问与内存属性 MUST 按所在地址区属性处理。 | 非对齐用例 MUST 100% 按 PMA 拆分；NC 区 MUST 写穿，其余 MUST write-back | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-044 | 本核 MUST 支持缺失期命中（hit-under-miss）与同地址缺失合并。 | 缺失期命中用例 100% 命中；同地址重复缺失 MUST 合并为 1 次下游请求 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-045 | 缺失状态项 MUST 满足并发缺失下限。 | 数据侧缺失状态项 ≥16、指令侧 ≥8；耗尽时 MUST 只回压对应端口 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-046 | 中断 MUST 只在提交点采样，被中断的指令 MUST NOT 提交。 | `mepc` = 相邻未提交指令 PC；被中断指令提交 MUST 0 条 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-047 | CSR 指令 MUST 在退休点执行，MUST NOT 投机读或投机写。 | 投机读写 CSR MUST 0 次；非法访问 MUST 在提交边界上报 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-048 | 串行化指令 MUST 在提交边界串行执行。 | `fence` / `sfence.vma` / `fence.i` / `xret` / `wfi` MUST 100% 串行；跨屏障的投机可见效果 MUST 0 例 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-049 | XThead 扩展 MUST 实现完整语义。 | rd 累积、未选位保留、indexed 基址回写、双目的写回四类用例 MUST 100% MATCH | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-050 | 缓存维护类指令 MUST 至少在提交边界形成屏障，MUST NOT 被静默丢弃。 | 屏障语义覆盖 100%；丢弃或乱序完成 MUST 0 例 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration + review |
| REQ-OOO-051 | 调试与触发器 MUST 复用既有语义：断点在提交组逐条比较，访存地址断点 MUST 在地址生成点比较。 | 触发命中 MUST 100% 进入调试异常；漏触发 MUST 0 例 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-052 | PMU 与 LPM MUST 保持既有事件语义不变，并 MUST 可新增本核事件。 | 既有事件编号与含义不变；新增事件 ≥3（同时发射 lane 数、缺失期命中、重放） | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-053 | 本核 MUST 原样透传一致性面、DVM、CMO、snoop 与共享 L2 接口，MUST NOT 改变其语义。 | 透传信号语义差异 MUST 为 0；新增旁路 MUST 0 条 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-054 | 主接口 MUST 支持 AXI4 与 ACE 两种形态，数据宽度 ≥128 bit，地址位宽档 MUST 覆盖 40/44/48 位。 | 三档地址位宽均可用；DCP 与 LLP MUST 可选配置 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-055 | 中断与安全域隔离 MUST 复用既有的中断控制器与 Zone 语义。 | 中断源 ≤1023；Zone 隔离 MUST NOT 引入新增旁路或越权路径 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-056 | 本核 MUST 在所声明的工艺与频率下达到 CoreMark/MHz ≥7.0。 | 同 hex、i10 负载：cycles_total ≤1,428,571（@2 GHz） | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-057 | 本核 MUST 达到稳态 IPC ≥2.66。 | 稳态区间退休率平均 ≥2.66 条/拍、突发 ≤6 条/拍 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-058 | 本核 MUST 以 6 宽配置下 ≤44.3% 的发射宽度占用率达成吞吐门。 | 宽度占用率 = IPC / 发射宽度 ≤44.3%；每 1 万拍内只有 2 条/拍的窗口占比 MUST ≤5% | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-059 | 高并发发射与提交 MUST 可观测，用于证明宽度被真实利用。 | 「≥3 条同拍发射」「≥5 条同拍发射」「≥4 条同拍提交」「4 个整数口同拍全忙」四类计数 MUST 均 >0，且每 1 万拍各 ≥1 次 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-060 | 条件分支方向预测精度 MUST 达到稳态门限。 | 稳态方向错误率 ≤4%；任一 1 万拍窗口 MUST ≤6% | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-061 | 访存子系统 MUST 支撑每拍 2 条 load 且命中延迟达标。 | load-use ≤4 拍；load ≥2 条/拍；同 bank 冲突重放率 ≤3% | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-062 | 前端 MUST 持续供给后端。 | 块交付率 ≥1.9 块/拍；组交付率 ≥1 组/拍 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-063 | 本核 MUST 按六级性能门逐级收敛，不得跳级宣称达标。 | i10 cycles_total 依次 ≤6.0M / 4.0M / 3.0M / 2.2M / 1.8M / 1,428,571 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-064 | 计分口径 MUST 唯一且可复现，不同口径的数据 MUST NOT 混用。 | 同 hex、同编译选项、留 objdump 证据；口径混用 MUST 0 例 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | review |
| REQ-OOO-065 | 本核 MUST NOT 通过降低架构合规或削减回归覆盖来换取性能数字。 | 性能门通过时，§6 全部判据 MUST 同时为绿 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | review |
| REQ-OOO-066 | 外部端口 MUST 覆盖全部规定功能分组。 | 199 端口（output 105 / input 94）覆盖时钟复位、DFT、imem/dmem、中断、LPM、ECC、退休观测、调试、一致性面、CMO、AMO、LR/SC、DVM、共享 L2、中断控制器与协处理器；缺组 MUST 0 个 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | review |
| REQ-OOO-067 | 端口一致性 MUST 可机器校验。 | 端口名、方向、elaborated 位宽逐条相同，校验 rc=0 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-068 | 时钟与复位结构 MUST 与按序核一致。 | 时钟域 = 2（CPU 主时钟 + 系统时钟）；异步置位、同步释放；`rst_n` 低有效 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | review |
| REQ-OOO-069 | 跨时钟比 MUST 在 1:1~1:8 与 1:N（N≤8）范围内可靠工作。 | 全部合法比值下跨域信号 MUST 经两级同步或异步 FIFO；亚稳态逃逸 MUST 0 例 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration + review |
| REQ-OOO-070 | 复位期间与复位释放首拍 MUST NOT 产生对外副作用。 | 复位期间输出 MUST 为确定电平（无 X）；释放首拍 MUST 无写事务、无中断置起 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-071 | 本核 MUST NOT 引入对外契约之外的端口或旁路接口。 | 规定分组之外的端口 MUST 0 个 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | review |
| REQ-OOO-072 | 全部几何参数 MUST 有单一真源，模块内 MUST NOT 重定义。 | 参数定义点 = 1；重复定义 MUST 0 处；派生位宽 MUST 由深度推导 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | review |
| REQ-OOO-073 | 关键宽度 MUST NOT 低于禁退下限。 | `ALU_PORTS` ≥4、`MEM_PORTS` = 2、`MD_PORTS` = 1、换名/译码/提交宽 ≥4；低于下限即判不合格 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | review |
| REQ-OOO-074 | 参数回退 MUST 只允许向更保守方向进行，且 MUST NOT 改动判据。 | 允许档位见上表；判据参数与档位 MUST 解耦，随档位变更判据 MUST 0 次 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | review |
| REQ-OOO-075 | 交付配置 MUST NOT 含调试、强制或旁路开关。 | 交付配置下诊断与旁路开关计数 MUST 为 0 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | review |
| REQ-OOO-076 | 静态检查 MUST 0 违例。 | 新核文件 lint 0 error / 0 warning | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | review |
| REQ-OOO-077 | 端口机检 MUST 通过。 | 199/199 端口一致，rc=0 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-078 | 本核 MUST 可综合出网表。 | DC 综合 0 error 出网表；无 latch、无组合环、无 `initial` 功能逻辑 | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | synthesis |
| REQ-OOO-079 | 单元级验证 MUST 覆盖规定断言类别。 | 每切片 正常 / 边界 / 背压 / 复位中后 / 异常响应 5 类断言 MUST 100% PASS | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-080 | 定向回归 MUST 全通过。 | directed ≥100 例 0 FAIL；vendor reference TB 例 全 PASS；迭代 smoke ≥14 例 全 PASS | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-081 | 架构合规 MUST 逐条对拍一致。 | ACT 子集与 ISS 逐条 MATCH；含 XThead 全语义逐条用例 100% MATCH | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |
| REQ-OOO-082 | 覆盖率 MUST 达标。 | 功能覆盖率 100%；line 100%；branch ≥95%；toggle ≥90% | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | coverage |
| REQ-OOO-083 | 本核交付 MUST NOT 使按序核回退。 | 按序核 lint 不回退、14 例 PASS 且 signature MATCH | prd_ooo.md | ooo_refactor/architecture.md / ooo_refactor/interface.md | unit/integration |

## 待下游回填

MAS 冻结后把「承接 MAS」替换为具体章节号；验证计划冻结后补 `VP-<域>-<序号>` 列。
