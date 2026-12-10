// boot_main.cpp — tb_boot 的 Verilator C++ 主程序（--cc --no-timing，时钟由 C++ 驱动）
//
// 为什么不用 --timing：`--binary --timing` 在 311 文件的核上只有 ~8k 拍/s。
// Linux boot 到 init 需要 10^8 量级拍，时钟驱动方式是唯一可换的杠杆。
//
// 时序：
//   1) Verilated::commandArgs（让 SV 的 $value$plusargs 能取 +fw= 等）
//   2) 首拍 eval 让 SV 的 initial 跑完（DPI 镜像装载 + plusarg + 零时间预装 RAM）
//   3) 释放复位（rst_n_i=1），自由运行到 $finish
#include <cstdio>
#include <cstdlib>

#include "Vtb_boot.h"
#include "verilated.h"

extern "C" int       tb_boot_init_status(void);
extern "C" long long tb_boot_image_base(void);
extern "C" long long tb_boot_image_words(void);
extern "C" long long tb_boot_image_word(long long idx);

static inline void tick(Vtb_boot *tb) {
  tb->clk = 0;
  tb->eval();
  tb->clk = 1;
  tb->eval();
}

int main(int argc, char **argv) {
  // 行缓冲：长跑时进度行必须立刻可见（否则管道下要攒满 4 KiB 才出）
  std::setvbuf(stdout, nullptr, _IOLBF, 0);
  Verilated::commandArgs(argc, argv);
  Vtb_boot *tb = new Vtb_boot;

  // +slow_preload=1：TB 不经零时间直写装镜像，改由这里逐字逐拍装入（真实装载时序）
  bool slow_preload = false;
  for (int i = 1; i < argc; i++)
    if (std::strncmp(argv[i], "+slow_preload=1", 15) == 0) slow_preload = true;

  tb->clk = 0;
  tb->rst_n_i = 0;
  tb->pre_we_i = 0;
  tb->pre_addr_i = 0;
  tb->pre_data_i = 0;
  tb->eval();

  // 首拍让 initial 块执行（$value$plusargs + DPI 镜像装载 + 零时间预装）
  tick(tb);
  if (tb_boot_init_status() != 0) {
    std::fprintf(stderr, "boot_main: image load failed\n");
    delete tb;
    return 2;
  }

  if (slow_preload) {
    const long long base  = tb_boot_image_base();
    const long long words = tb_boot_image_words();
    std::printf("[main] preload slow %lld words (%.1f MiB) base=0x%llx\n", words,
                words * 8.0 / 1048576.0, static_cast<unsigned long long>(base));
    std::fflush(stdout);
    for (long long i = 0; i < words; ++i) {
      tb->pre_we_i   = 1;
      tb->pre_addr_i = static_cast<unsigned long long>(base + 8 * i);
      tb->pre_data_i = static_cast<unsigned long long>(tb_boot_image_word(i));
      tick(tb);
    }
    tb->pre_we_i = 0;
    tick(tb);
  }

  tb->rst_n_i = 1;
  while (!Verilated::gotFinish()) tick(tb);

  tb->final();
  delete tb;
  return 0;
}
