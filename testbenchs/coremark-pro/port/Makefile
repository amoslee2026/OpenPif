# OPENPIF bare-metal CoreMark-PRO trial build (xpack riscv64-unknown-elf-gcc 15.2).
# 上游源码: ../upstream (github.com/eembc/coremark-pro @4832cc6, 浅克隆);
# 移植层:   ./crt0.S ./syscalls.c ./link.ld ./th_al.c (timing->rdcycle, exit->tohost)。
#
# 用法（仓根）:
#   . utils/paths.sh && export PATH="$QY_XPACK_TOOLCHAIN:$PATH"
#   make -C testbenchs/coremark-pro/port            # 全部 3 workload x 2 mode
#   make -C testbenchs/coremark-pro/port sha-perf   # 单个
# 产物: ../build/<wl>-<mode>.elf
#   verify = -v1 (1 次迭代 + veri_func 全量校验)
#   perf   = -i1 -v0 (1 次迭代性能口径, CRC 自检)

DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
UP  := $(DIR)/../upstream
BIN := $(DIR)/../build

CC   := riscv64-unknown-elf-gcc
ARCH := -march=rv64gc_zba_zbb_zbc_zbs_zicsr_zifencei -mabi=lp64d -mcmodel=medany
OPT  := -O2 -std=gnu99 -ffunction-sections -fdata-sections -fno-common
DEFS := -DHOST_EXAMPLE_CODE=1 -DEE_SIZEOF_PTR=8 -DEE_PTR_ALIGN=8 -DEE_SIZEOF_LONG=8 \
        -DEE_SIZEOF_INT=4 -DUSE_SINGLE_CONTEXT=1 -DHAVE_SYS_STAT_H=0 -DSTUB_STAT=1 \
        -DNO_ALIGNED_ALLOC=1 -DHAVE_DIRENT_H=0 -DGCC_INLINE_MACRO=1 \
        -DNO_RESTRICT_QUALIFIER=1 -DNDEBUG \
        -DHAVE_FILEIO=0 -DFAKE_FILEIO=1 -DHAVE_VSSCANF=0 -DHAVE_VFSCANF=0
INC  := -I$(DIR) -I$(UP)/mith/al/include -I$(UP)/mith/include
# 本目录 th_cfg.h（HAVE_FILEIO=0 口径）优先于 upstream 同名文件（#ifndef 语义下首个生效）。

MITH := $(UP)/mith/src/md5.c $(UP)/mith/src/mith_lib.c $(UP)/mith/src/mith_workload.c \
        $(UP)/mith/src/th_bignum.c $(UP)/mith/src/th_encode.c $(UP)/mith/src/th_getopt.c \
        $(UP)/mith/src/th_lib.c $(UP)/mith/src/th_math.c $(UP)/mith/src/th_rand.c
AL   := $(UP)/mith/al/src/al_single.c $(UP)/mith/al/src/al_smp.c $(UP)/mith/al/src/al_file.c $(DIR)/th_al.c

vpath %.c $(DIR) $(UP)/mith/src $(UP)/mith/al/src \
          $(UP)/workloads/sha-test $(UP)/benchmarks/darkmark/sha \
          $(UP)/workloads/linear_alg-mid-100x100-sp $(UP)/benchmarks/fp/linpack $(UP)/benchmarks/fp/linpack/ref \
          $(UP)/workloads/parser-125k $(UP)/benchmarks/darkmark/parser

MITH_O := $(notdir $(MITH:.c=.o))
AL_O   := $(notdir $(AL:.c=.o))


# $(1)=tag  $(2)=progname  $(3)=mode argv defs  $(4)=workload .c  $(5)=kernel .c
#           $(6)=tag extra defs            $(7)=tag extra inc
define TAG_RULES
$(BIN)/$(1)/%.o: %.c
	@mkdir -p $$(@D)
	$$(CC) $$(ARCH) $$(OPT) $$(DEFS) $$(INC) $(7) $(6) -c -o $$@ $$<

$(BIN)/$(1)/crt0.o: $(DIR)/crt0.S
	@mkdir -p $$(@D)
	$$(CC) $$(ARCH) -c -o $$@ $$<

$(BIN)/$(1)/syscalls.o: $(DIR)/syscalls.c
	@mkdir -p $$(@D)
	$$(CC) $$(ARCH) $$(OPT) $$(DEFS) $$(INC) $(6) -DBM_PROGNAME=\"$(2)\" $(3) -c -o $$@ $$<

$(BIN)/$(1).elf: $(BIN)/$(1)/crt0.o $(BIN)/$(1)/syscalls.o $(addprefix $(BIN)/$(1)/,$(MITH_O) $(AL_O) $(notdir $(4:.c=.o)) $(notdir $(5:.c=.o)))
	$$(CC) $$(ARCH) -nostartfiles -T $(DIR)/link.ld -Wl,--gc-sections \
	    -Wl,-Map,$(BIN)/$(1).map -o $$@ $$^ -lc -lm -lgcc

$(1): $(BIN)/$(1).elf
ALL_TAGS += $(1)
endef

DEFS_V := -DBM_ARGV1=\"-v1\"
DEFS_P := -DBM_ARGV1=\"-i1\" -DBM_ARGV2=\"-v0\"

$(eval $(call TAG_RULES,sha-ver,sha-test,$(DEFS_V),$(UP)/workloads/sha-test/sha-test.c,\
  $(UP)/benchmarks/darkmark/sha/sha256.c $(UP)/benchmarks/darkmark/sha/shabench.c,,\
  -I$(UP)/benchmarks/darkmark/sha))
$(eval $(call TAG_RULES,sha-perf,sha-test,$(DEFS_P),$(UP)/workloads/sha-test/sha-test.c,\
  $(UP)/benchmarks/darkmark/sha/sha256.c $(UP)/benchmarks/darkmark/sha/shabench.c,,\
  -I$(UP)/benchmarks/darkmark/sha))

$(eval $(call TAG_RULES,lin-ver,linear_alg-mid-100x100-sp,$(DEFS_V),\
  $(UP)/workloads/linear_alg-mid-100x100-sp/linear_alg-mid-100x100-sp.c,\
  $(UP)/benchmarks/fp/linpack/linpack.c $(UP)/benchmarks/fp/linpack/ref/inputs_f32.c,\
  -DUSE_FP32=1,-I$(UP)/benchmarks/fp/linpack))
$(eval $(call TAG_RULES,lin-perf,linear_alg-mid-100x100-sp,$(DEFS_P),\
  $(UP)/workloads/linear_alg-mid-100x100-sp/linear_alg-mid-100x100-sp.c,\
  $(UP)/benchmarks/fp/linpack/linpack.c $(UP)/benchmarks/fp/linpack/ref/inputs_f32.c,\
  -DUSE_FP32=1,-I$(UP)/benchmarks/fp/linpack))

# FP64 变体：ISS 侧 decode 只支持 D 的 F[N]MADD（models/model_v2/isa/decode.go fmt 门），
# SP 版只能 RTL 验证；DP 版供 ISS 正确性对拍。
$(eval $(call TAG_RULES,lin64-ver,linear_alg-mid-100x100-sp,$(DEFS_V),\
  $(UP)/workloads/linear_alg-mid-100x100-sp/linear_alg-mid-100x100-sp.c,\
  $(UP)/benchmarks/fp/linpack/linpack.c $(UP)/benchmarks/fp/linpack/ref/inputs_f64.c,\
  -DUSE_FP64=1,-I$(UP)/benchmarks/fp/linpack))
$(eval $(call TAG_RULES,lin64-perf,linear_alg-mid-100x100-sp,$(DEFS_P),\
  $(UP)/workloads/linear_alg-mid-100x100-sp/linear_alg-mid-100x100-sp.c,\
  $(UP)/benchmarks/fp/linpack/linpack.c $(UP)/benchmarks/fp/linpack/ref/inputs_f64.c,\
  -DUSE_FP64=1,-I$(UP)/benchmarks/fp/linpack))

$(eval $(call TAG_RULES,par-ver,parser-125k,$(DEFS_V),$(UP)/workloads/parser-125k/parser-125k.c,\
  $(UP)/benchmarks/darkmark/parser/parser.c $(UP)/benchmarks/darkmark/parser/ezxml.c,,\
  -I$(UP)/benchmarks/darkmark/parser -include stdio.h))
$(eval $(call TAG_RULES,par-perf,parser-125k,$(DEFS_P),$(UP)/workloads/parser-125k/parser-125k.c,\
  $(UP)/benchmarks/darkmark/parser/parser.c $(UP)/benchmarks/darkmark/parser/ezxml.c,,\
  -I$(UP)/benchmarks/darkmark/parser -include stdio.h))

all: $(ALL_TAGS)
.PHONY: all $(ALL_TAGS)
