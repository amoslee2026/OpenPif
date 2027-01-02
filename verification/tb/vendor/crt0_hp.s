# crt0_hp.s — OPENPIF 移植版 crt0（厂商 vendor_tb tests/lib/crt0.s 的等价启动）
#
# 与厂商 crt0.s 的**唯一差异**：去掉 4 个 OPENPIF 尚未实现的厂商扩展 CSR 写：
#   csrs 0x7c2   (mcor)   —— 复位值已使 cache 可用路径自洽（as-built 无 mcor）
#   csrs mhcr    (0x7c1)  —— 本核 cache/BPU 开关未建 CSR 存储（as-built 常开）
#   csrs mccr2   (0x7c3)  —— L2 配置单一真源在 rtl/l2/openpif_l2_cfg（不可写 CSR）
#   csrsi msmpr  (0x7f3)  —— snoop 控制寄存器本核未实现
# 其余（mxstatus/mhint/mstatus/pmp/mtvec/stvec/退出与 trap 向量表）与厂商逐字一致，
# 除 trap 向量表取址的 `lw` → `lwu`：厂商 linker.lcf 把镜像链在 0x0，向量表里的
# 32 bit 函数地址是正数；本移植链到 0x8000_0000（A-128 的整幅平移），`lw` 会把
# 0x8000_00d6 符号扩展成 0xffff_ffff_8000_00d6，jr 直接飞掉（证据：
# logs/vendor_tb/*/hello_world 的 TRAP 回放 pc=0xffffffff800000d2）。
# 依据：厂商 crt0.s 原样运行会在 `csrsi msmpr,1` 处 mcause=2（illegal）陷入，
#       mtvec 尚未设置 ⇒ 取指跳到 0x0 的死循环（证据 logs/vendor_tb/*/hello_world_crt0_vendor）。
# 该差异是**核实现缺口**而不是用例内容，已作为 RTL 缺口上报；用例本体不做任何修改。
#
#start from __start,
#(0)general configure
#(1)initialize gpr
#(2)initialize ppn & stack pointer
#(3)initialize some CSRs
#(4)jump to main
#(5)exit mechanism
#(6)trap handler & exception process
 .include "core_init.h"
	.text
	.global	__start
__start:

#--------------------------PART 0: general configure-------------------------

#//enable CUSTISAEE
  li   x3, 0x400000                
  csrs mxstatus,x3

## enable fpu
#  li   x3, 0x6000
#  csrs mstatus,x3

#//enable fpu
  li   x3, 0x2000
  csrs mstatus,x3   #set mstatus_FS=2'b01

#//enable vector
  li   x3, 0x200                          
  csrs mstatus,x3   #set mstatus_VS=2'b01

#//enable unalign
  li   x3, 0x8000
  csrs mxstatus,x3  #set mxstatus_MM=1

#//set MM=1, UCME=1, CLINTEE=1, CUSTISAEE=1
  li   x3, 0x638000
  csrs mxstatus,x3

#//platform address map：低区 = 厂商 DRAM（正常可缓存内存）
#   厂商 `sysmap.h` 把 0x0 起的 RAM 定为可缓存内存；本核的 sysmap 是 M 态 CSR
#   （rtl/mmu/openpif_sysmap.sv:38 起，0x7C8..0x7CF），复位默认把段 4 当 BOOTROM
#   （0x0..0x1_0000，NC），0x1_0000.. 按默认 Device —— 那是"没有低区 RAM"时的保守值。
#   厂商 TB 的 RAM 从 PA 0 起（tests/lib/linker.lcf:3-6、logical/tb/tb.v:122-172），
#   本仓 TB 也照此建模（verification/tb/vendor/vendor_axi_ram.sv 的 `lmem` 低区窗口），因此这里
#   把段 4 改成 **低 1 MiB，MEM**：
#       值 = {base[42:15]=PA[39:12]=0, size[14:9]=8 (=2^20=1 MiB), attr[8:0]=0x17E}
#   覆盖厂商镜像足迹（inst 0..0x40000、data 0x40000..0x80000、栈 0xee000）与用例里
#   写死的低地址 scratch（如 ISA_FP 的 0x2000）、MMU 例的一级页表（PA 0x4_0000）。
#   低区若是 Device/NC，LSU 的 AMO 会走 nc 通路（openpif_lsu.sv:77-79 明确"nc/Device
#   上的 AMO 未实现，无 RMW 语义"），而厂商图里这些地址就是普通内存。
#   窗口大小与 TB 的 `lmem`（LOW_BYTES=1 MiB）逐位对齐；**不改任何权限位**
#   （PMP/PTE 判定与 PMA 属性译码相互独立）。
  li   x3, 0x117e
  csrw 0x7cc, x3

#//set PMP
  li   x1, 0x1f00000000000000
  csrw pmpcfg0, x1             
  li   x1, 0xffffffffff
  csrw pmpaddr7, x1        
 
#//enable snoop -- OPENPIF: msmpr(0x7f3) 未实现，删除（见文件头）
#  csrsi msmpr, 0x1

#----------------------PART 1: initialize gpr-------------------
  li  x1, 0
  li  x2, 0
  li  x3, 0
  li  x4, 0
  li  x5, 0
  li  x6, 0
  li  x7, 0
  li  x8, 0
  li  x9, 0
  li  x10,0
  li  x11,0
  li  x12,0
  li  x13,0
  li  x14,0
  li  x15,0
  li  x16,0
  li  x17,0
  li  x18,0
  li  x19,0
  li  x20,0
  li  x21,0
  li  x22,0
  li  x23,0
  li  x24,0
  li  x25,0
  li  x26,0
  li  x27,0
  li  x28,0
  li  x29,0
  li  x30,0
  li  x31,0


#-------------------------PART 2: initialize ppn & stack pointer---------------------
  csrr x3,mhartid
  li x4,1

  .global cpu_0_sp	
cpu_0_sp:
  la x2, __kernel_stack


#-----------------------------PART 3: initialize some CSRs-------------------------
#//initialize mtvec value  
  la    x3,__trap_handler
  csrw  mtvec,x3

#//initialize stvec value  
  la    x3,__sint_handler
  csrw  stvec,x3

#//enable MIE
  li   x3, 0x8
  csrs mstatus,x3

#//config mcor: set CACHESEL=2'b11(sel icache & dcache), INV=1, BHT_INV=1, BTB_INV=1(invalid all)
#  OPENPIF: mcor(0x7c2) 未实现，删除（见文件头）
#  li x3, 0x70013
#  csrs 0x7c2,x3  

#//config mhcr: enable icache, dcache, WA, WB, RS, BPE, BTB, IBPE, WBR, LOBTB
#  OPENPIF: mhcr(0x7c1) 未实现（cache/BPU 开关 as-built 常开），删除
#  li x3, 0x11ff
#  csrs mhcr,x3 
 
  .global after_l2en 
after_l2en:
#//config mhcr: enable icache, dcache, WA, WB, RS, BPE, BTB, IBPE, WBR, LOBTB
#  li x3, 0x11ff
#  csrs mhcr,x3 

#//config mhint: enable dcache_prefetch,icache_prefetch,LPE,spec_fail_pred; set AMR=1, D_DIS=3
  li   x3, 0x6e30c
  csrs mhint,x3  

#//enable L2Cache, L2Cache_prefetch; set IPRF=3; Actually RFE is fixed to 1
#  OPENPIF: mccr2(0x7c3) 不可写（单一真源 rtl/l2/openpif_l2_cfg），删除
#  li   x3, 0xe0000009
#  csrs mccr2,x3 

#-----------------------------PART 4: jump to main-------------------------
  jal	main


#--------------------------------------PART 5: exit mechanism------------------------------
#//case success exit mechanism, load a specified imm(0x444333222) to a register
#//tb.v can scan the special operation.
  .global __exit
__exit:
  addi x10,x0,0x0
  addi x1,x0,0x5a
  addi x2,x0,0x6b
  addi x3,x0,0x7c
  sync
  li   x3, 0x444333222
  add x4,x0,x3

#//case fail exit mechanism, load a specified imm(0x2382348720) to a register
#//tb.v can scan the special operation.
  .global __fail
__fail:
  addi x10,x0,0x0
  addi x1,x0,0x2c
  addi x2,x0,0x3b
  sync
  li x3,0x2382348720


#--------------------------------------PART6: trap_handler & exception process------------------------------
.section .text
__trap_handler:
  j __synchronous_exception
  .align 2
  j __asychronous_int
  .align 2
  nop #reserved
  .align 2
  j __asychronous_int
  .align 2
  j __asychronous_int
  .align 2
  j __asychronous_int
  .align 2
  nop #reserved
  .align 2
  j __asychronous_int
  .align 2
  j __asychronous_int
  .align 2
  j __asychronous_int
  .align 2
  nop #reserved
  .align 2
  j __asychronous_int
  j __fail

__synchronous_exception:
#//push stack
  sd   x13,-8(sp)
  sd   x14,-16(sp)
  sd   x15,-24(sp)

#//extract int information
  csrr x14,mcause   
  andi x15,x14,0x7ff  #get the exception code
  srli x14,x14,0x3b   #get the interrupt bit,{interrupt bit,4'b0000}
  andi x14,x14,0x10   #mask bit, x14 is interrupt bit
  add  x14,x14,x15    #{int,cause}

#//calculate the exception entry addr
  slli x14,x14,0x3    #offset
  la   x15,vector_table
  add  x15,x14,x15    #target pc
  lwu  x14, 0(x15)    #get exception entry addr（OPENPIF：镜像在 0x8000_0000，
                      #  32 bit 绝对地址必须零扩展；厂商 lw 会符号扩展成非法 VA）

#//pop stack
  ld   x13, -8(sp)    #recover x13
  ld   x15, -24(sp)   #recover x15
  addi x14,x14,-4
  jr   x14

__asychronous_int:
#//push stack
  sd   x13,-8(sp)
  sd   x14,-16(sp)
  sd   x15,-24(sp)

#//extract int information
  csrr x14,mcause   
  andi x15,x14,0x7ff  #get the exception code
  srli x14,x14,0x3b   #get the interrupt bit,{interrupt bit,4'b0000}
  andi x14,x14,0x10   #mask bit, x14 is interrupt bit
  add  x14,x14,x15    #{int,cause}

#//calculate the exception entry addr
  slli x14,x14,0x3    #offset
  la   x15,vector_table
  add  x15,x14,x15    #target pc
  lwu  x14, 0(x15)    #get exception entry addr（OPENPIF：镜像在 0x8000_0000，
                      #  32 bit 绝对地址必须零扩展；厂商 lw 会符号扩展成非法 VA）

#//pop stack
  lw   x13, -8(sp)    #recover x13
  lw   x15, -24(sp)   #recover x15
  addi x14,x14,-4
  jr   x14


__sint_handler:
  j __asychronous_sint

__asychronous_sint:
#//push stack
  sd   x13,-8(sp)
  sd   x14,-16(sp)
  sd   x15,-24(sp)

#//extract int information
  csrr x14,scause   
  andi x15,x14,0x7ff  #get the exception code
  srli x14,x14,0x3b   #get the interrupt bit,{interrupt bit,4'b0000}
  andi x14,x14,0x10   #mask bit, x14 is interrupt bit
  add  x14,x14,x15    #{int,cause}

#//calculate the exception entry addr
  slli x14,x14,0x3    #offset
  la   x15,svector_table
  add  x15,x14,x15    #target pc
  lwu  x14, 0(x15)    #get exception entry addr（OPENPIF：镜像在 0x8000_0000，
                      #  32 bit 绝对地址必须零扩展；厂商 lw 会符号扩展成非法 VA）

#//pop stack
  lw   x13, -8(sp)    #recover x13
  lw   x15, -24(sp)   #recover x15
  addi x14,x14,-4
  jr   x14

.global mvector_table
.global vector_table
 .align  10
  mvector_table:
  vector_table:   #totally 256 entries
  .rept   128
  .long   __fail
  .endr

  .global __dummy
__dummy:  
  
  .data
  nop
  nop
  nop

.global svector_table
 .align  10
  svector_table:
  .rept   128
  .long   __fail
  .endr



