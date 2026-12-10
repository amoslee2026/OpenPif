// boot_driver.cpp — tb_boot 的 Verilator DPI-C 驱动
//
// 职责
//   1) 解析 plusarg：+fw= +kernel= +dtb= +stub= +info= +initrd= 及各自的装载地址
//      （默认：fw ELF 自带 vaddr、kernel 0x8020_0000、dtb 0x8018_1000、
//       stub 0x8010_0000、info 0x8018_0000、initrd 0x81d0_0000）
//   2) 拼成**从 0x8000_0000 起**的稀疏 8 B 镜像（fw 按 ELF PT_LOAD 展开）
//   3) 串口字符回流：tb_boot_uart(ch) 打印 + 落盘 + 阶段匹配
//        1 = "OpenSBI v"、2 = "Linux version"、3 = "Run /init as init process"
//   4) tb_boot_done(...) 打一行机器可读摘要
//
// 与 verification/tb/integration/boot/tb_boot.sv 的 DPI 契约一一对应。
#include <verilated.h>

#include <cctype>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

namespace {

struct Args {
  std::string fw, kernel, dtb, stub, info, initrd;
  std::string uart_log;
  uint64_t kernel_addr = 0x80200000ull;
  uint64_t dtb_addr    = 0x80181000ull;
  uint64_t stub_addr   = 0x80100000ull;
  uint64_t info_addr   = 0x80180000ull;
  uint64_t initrd_addr = 0x81d00000ull;
  long long max_cycles = 40000000;
  int stage_num = 1;
};

Args g;
constexpr uint64_t kBase = 0x80000000ull;
std::vector<uint64_t> g_words;
std::string g_err;
FILE *g_ufd = nullptr;
int g_status = 0;
unsigned long long g_uart_bytes = 0;

bool parse_u64(const std::string &s, uint64_t &out) {
  char *end = nullptr;
  unsigned long long v = std::strtoull(s.c_str(), &end, 0);
  if (!end || *end) return false;
  out = v;
  return true;
}


bool load_file(const std::string &path, std::vector<uint8_t> &out) {
  FILE *f = std::fopen(path.c_str(), "rb");
  if (!f) return false;
  std::fseek(f, 0, SEEK_END);
  long n = std::ftell(f);
  std::fseek(f, 0, SEEK_SET);
  if (n < 0) { std::fclose(f); return false; }
  out.resize(static_cast<size_t>(n));
  size_t got = out.empty() ? 0 : std::fread(out.data(), 1, out.size(), f);
  std::fclose(f);
  return got == out.size();
}

void ensure(uint64_t addr_end) {
  if (addr_end <= kBase) return;
  size_t need = static_cast<size_t>((addr_end - kBase + 7) / 8);
  if (g_words.size() < need) g_words.resize(need, 0);
}

void put_bytes(uint64_t addr, const uint8_t *p, size_t n) {
  if (addr < kBase) { g_err = "image address below 0x8000_0000"; return; }
  ensure(addr + n);
  for (size_t i = 0; i < n; ++i) {
    const uint64_t a = addr + i;
    size_t w = static_cast<size_t>((a - kBase) / 8);
    unsigned lane = static_cast<unsigned>((a - kBase) % 8);
    g_words[w] = (g_words[w] & ~(0xffull << (lane * 8))) |
                 (static_cast<uint64_t>(p[i]) << (lane * 8));
  }
}

uint64_t rd64(const std::vector<uint8_t> &f, size_t off) {
  uint64_t v = 0;
  for (int i = 7; i >= 0; --i) v = (v << 8) | f[off + static_cast<size_t>(i)];
  return v;
}
uint32_t rd32(const std::vector<uint8_t> &f, size_t off) {
  uint32_t v = 0;
  for (int i = 3; i >= 0; --i) v = (v << 8) | f[off + static_cast<size_t>(i)];
  return v;
}
uint16_t rd16(const std::vector<uint8_t> &f, size_t off) {
  return static_cast<uint16_t>(f[off] | (f[off + 1] << 8));
}

bool load_elf(const std::string &path) {
  std::vector<uint8_t> f;
  if (!load_file(path, f)) { g_err = "cannot open ELF " + path; return false; }
  if (f.size() < 64 || f[0] != 0x7f || f[1] != 'E' || f[2] != 'L' || f[3] != 'F') {
    g_err = "not an ELF " + path;
    return false;
  }
  if (f[4] != 2) { g_err = "ELF not 64-bit"; return false; }
  const uint64_t phoff = rd64(f, 0x20);
  const uint16_t phentsize = rd16(f, 0x36);
  const uint16_t phnum = rd16(f, 0x38);
  for (uint16_t i = 0; i < phnum; ++i) {
    const size_t po = static_cast<size_t>(phoff) + i * phentsize;
    if (po + 56 > f.size()) break;
    const uint32_t p_type = rd32(f, po);
    if (p_type != 1) continue;  // PT_LOAD
    const uint64_t p_off = rd64(f, po + 8);
    const uint64_t p_vaddr = rd64(f, po + 16);
    const uint64_t p_filesz = rd64(f, po + 32);
    if (p_filesz == 0) continue;
    if (p_off + p_filesz > f.size()) { g_err = "ELF PT_LOAD beyond EOF"; return false; }
    put_bytes(p_vaddr, f.data() + p_off, static_cast<size_t>(p_filesz));
    if (!g_err.empty()) return false;
  }
  return true;
}

bool load_raw(const std::string &path, uint64_t addr) {
  std::vector<uint8_t> f;
  if (!load_file(path, f)) { g_err = "cannot open " + path; return false; }
  put_bytes(addr, f.data(), f.size());
  return g_err.empty();
}

// 串口阶段窗口：保留最近 64 字符，做后缀匹配
std::string g_win;
int g_stage_seen = 0;

int match_stage() {
  struct M { const char *pat; int id; };
  static const M kPat[] = {
      {"OpenSBI v", 1},
      {"Linux version", 2},
      {"Run /init as init process", 3},
  };
  for (const auto &m : kPat) {
    const size_t n = std::strlen(m.pat);
    if (g_win.size() >= n && g_win.compare(g_win.size() - n, n, m.pat) == 0) {
      if (m.id > g_stage_seen) g_stage_seen = m.id;
      return m.id;
    }
  }
  return 0;
}

}  // namespace

extern "C" void tb_boot_init(const char *fw, const char *kernel, const char *dtb,
                             const char *stub, const char *info, const char *initrd,
                             const char *uart_log, long long kernel_addr,
                             long long dtb_addr, long long stub_addr,
                             long long info_addr, long long initrd_addr,
                             long long max_cycles, int stage_num) {
  g.fw = fw ? fw : "";
  g.kernel = kernel ? kernel : "";
  g.dtb = dtb ? dtb : "";
  g.stub = stub ? stub : "";
  g.info = info ? info : "";
  g.initrd = initrd ? initrd : "";
  g.uart_log = uart_log ? uart_log : "";
  g.kernel_addr = static_cast<uint64_t>(kernel_addr);
  g.dtb_addr = static_cast<uint64_t>(dtb_addr);
  g.stub_addr = static_cast<uint64_t>(stub_addr);
  g.info_addr = static_cast<uint64_t>(info_addr);
  g.initrd_addr = static_cast<uint64_t>(initrd_addr);
  g.max_cycles = max_cycles;
  g.stage_num = stage_num;

  if (g.fw.empty())     { g_err = "missing +fw=";     g_status = 2; return; }
  if (g.kernel.empty()) { g_err = "missing +kernel="; g_status = 2; return; }

  if (!load_elf(g.fw)) { g_status = 3; return; }
  if (!g.stub.empty() && !load_raw(g.stub, g.stub_addr))   { g_status = 3; return; }
  if (!g.info.empty() && !load_raw(g.info, g.info_addr))   { g_status = 3; return; }
  if (!g.dtb.empty()  && !load_raw(g.dtb, g.dtb_addr))     { g_status = 3; return; }
  // stage_num<2（只等 OpenSBI banner）不需要 kernel/initrd：省 3.9M 字的预装时间
  if (g.stage_num >= 2) {
    if (!load_raw(g.kernel, g.kernel_addr))                    { g_status = 3; return; }
    if (!g.initrd.empty() && !load_raw(g.initrd, g.initrd_addr)) { g_status = 3; return; }
  }

  if (!g.uart_log.empty()) g_ufd = std::fopen(g.uart_log.c_str(), "wb");
  std::printf("[drv] image words=%zu (%.1f MiB) base=0x%llx stage=%d max_cycles=%lld\n",
              g_words.size(), g_words.size() * 8.0 / 1048576.0,
              static_cast<unsigned long long>(kBase), g.stage_num, g.max_cycles);
  std::fflush(stdout);
}

extern "C" int tb_boot_init_status() {
  if (g_status != 0) std::fprintf(stderr, "[drv] init failed: %s\n", g_err.c_str());
  return g_status;
}

extern "C" long long tb_boot_image_base() { return static_cast<long long>(kBase); }
extern "C" long long tb_boot_image_words() { return static_cast<long long>(g_words.size()); }
extern "C" long long tb_boot_image_word(long long idx) {
  if (idx < 0 || static_cast<size_t>(idx) >= g_words.size()) return 0;
  return static_cast<long long>(g_words[static_cast<size_t>(idx)]);
}

extern "C" int tb_boot_uart(int ch) {
  if (ch == '\r') return 0;  // 统一成 \n 输出（与 16550 的 \r\n 习惯一致）
  std::fputc(ch, stdout);
  std::fflush(stdout);
  if (g_ufd) { std::fputc(ch, g_ufd); std::fflush(g_ufd); }  // 长跑被 kill 也留证
  ++g_uart_bytes;
  if (ch == '\n') g_win.clear();
  if (ch >= 32 && ch < 127 && g_win.size() < 4096) g_win.push_back(static_cast<char>(ch));
  return match_stage();
}

extern "C" void tb_boot_done(int pass_, int stage_, long long cycles_,
                             long long instret_, int mcause_, int halted_) {
  if (g_ufd) { std::fflush(g_ufd); std::fclose(g_ufd); g_ufd = nullptr; }
  std::printf("[drv] done pass=%d stage=%d cycles=%lld instret=%lld mcause=0x%x "
              "halted=%d uart_bytes=%llu\n",
              pass_, stage_, cycles_, instret_, mcause_, halted_, g_uart_bytes);
  std::fflush(stdout);
}
