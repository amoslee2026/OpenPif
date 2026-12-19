// core_sim_driver.cpp — core 级 ELF 仿真的 C++ 驱动（Verilator DPI-C）
//
// 职责
//   1) 解析 plusarg：+elf= +max_cycles= +mem_latency= +tohost= +tohost_expect=
//      +result= +dut= +trace= +dump=（最后两个由 SV 用 $value$plusargs 读）；
//   2) 把 ELF64（EM_RISCV）的每个 PT_LOAD 段按 vaddr 拼成一块稀疏镜像，
//      以 64-bit 字序列交给 TB 预装（tb_core_image_word）；同时解析 `.symtab`
//      拿到 `tohost` 地址与 `e_entry`，算 ELF 的 SHA-256；
//   3) 仿真结束时写 result.json（status/exit_code/reason/retired/cycles/tohost/
//      crc/elf_sha256/...），并打印一行摘要；返回 0=pass、1=fail 给 TB 决定退出码。
//
// 与 SV 的契约见 verification/tb/core/README.md；本文件不依赖除 Verilator 运行时外的任何库。
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <ctime>
#include <fstream>
#include <string>
#include <vector>

#include "verilated.h"

namespace {

constexpr uint64_t kBase = 0x0000000080000000ull;   // RAM 起始（与 axi_ram 的 BASE 一致）
constexpr uint64_t kMaxBytes = 16ull * 1024 * 1024; // 与 TB 的 MEM_BYTES 一致

// ---------------------------------------------------------------------------
// plusarg
// ---------------------------------------------------------------------------
std::string arg_str(const char* name) {
    std::string m = Verilated::commandArgsPlusMatch(name);
    if (m.empty()) return std::string();
    size_t eq = m.find('=');
    if (eq == std::string::npos) return std::string();
    return m.substr(eq + 1);
}

bool arg_u64(const char* name, uint64_t& out) {
    std::string s = arg_str(name);
    if (s.empty()) return false;
    errno = 0;
    char* end = nullptr;
    unsigned long long v = std::strtoull(s.c_str(), &end, 0);
    if (errno != 0 || end == s.c_str() || *end != '\0') return false;
    out = static_cast<uint64_t>(v);
    return true;
}

// ---------------------------------------------------------------------------
// SHA-256
// ---------------------------------------------------------------------------
struct Sha256 {
    uint32_t h[8] = {0x6a09e667u, 0xbb67ae85u, 0x3c6ef372u, 0xa54ff53au,
                     0x510e527fu, 0x9b05688cu, 0x1f83d9abu, 0x5be0cd19u};
    uint64_t len = 0;
    uint8_t buf[64];
    size_t buflen = 0;

    static uint32_t rotr(uint32_t x, int n) { return (x >> n) | (x << (32 - n)); }

    void block(const uint8_t* p) {
        static const uint32_t k[64] = {
            0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu,
            0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u, 0xd807aa98u, 0x12835b01u,
            0x243185beu, 0x550c7dc3u, 0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u,
            0xc19bf174u, 0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu,
            0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau, 0x983e5152u,
            0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u,
            0x06ca6351u, 0x14292967u, 0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu,
            0x53380d13u, 0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
            0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u, 0xd192e819u,
            0xd6990624u, 0xf40e3585u, 0x106aa070u, 0x19a4c116u, 0x1e376c08u,
            0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu,
            0x682e6ff3u, 0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u,
            0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u};
        uint32_t w[64];
        for (int i = 0; i < 16; i++) {
            w[i] = (uint32_t(p[4 * i]) << 24) | (uint32_t(p[4 * i + 1]) << 16) |
                   (uint32_t(p[4 * i + 2]) << 8) | uint32_t(p[4 * i + 3]);
        }
        for (int i = 16; i < 64; i++) {
            uint32_t s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
            uint32_t s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16] + s0 + w[i - 7] + s1;
        }
        uint32_t a = h[0], b = h[1], c = h[2], d = h[3];
        uint32_t e = h[4], f = h[5], g = h[6], hh = h[7];
        for (int i = 0; i < 64; i++) {
            uint32_t S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
            uint32_t ch = (e & f) ^ (~e & g);
            uint32_t t1 = hh + S1 + ch + k[i] + w[i];
            uint32_t S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
            uint32_t mj = (a & b) ^ (a & c) ^ (b & c);
            uint32_t t2 = S0 + mj;
            hh = g; g = f; f = e; e = d + t1;
            d = c; c = b; b = a; a = t1 + t2;
        }
        h[0] += a; h[1] += b; h[2] += c; h[3] += d;
        h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
    }

    void update(const uint8_t* p, size_t n) {
        len += n;
        while (n > 0) {
            size_t take = 64 - buflen;
            if (take > n) take = n;
            std::memcpy(buf + buflen, p, take);
            buflen += take;
            p += take;
            n -= take;
            if (buflen == 64) { block(buf); buflen = 0; }
        }
    }

    std::string hex() {
        uint64_t bits = len * 8;
        uint8_t pad = 0x80;
        update(&pad, 1);
        uint8_t zero = 0;
        while (buflen != 56) update(&zero, 1);
        uint8_t lb[8];
        for (int i = 0; i < 8; i++) lb[i] = uint8_t(bits >> (56 - 8 * i));
        update(lb, 8);
        char out[65];
        for (int i = 0; i < 8; i++) std::snprintf(out + 8 * i, 9, "%08x", h[i]);
        return std::string(out, 64);
    }
};

// ---------------------------------------------------------------------------
// ELF64 装载
// ---------------------------------------------------------------------------
struct Image {
    bool ok = false;
    std::string err;
    uint64_t entry = kBase;
    uint64_t base = kBase;
    uint64_t bytes = 0;
    uint64_t tohost = 0;      // 0 = 未在符号表里找到
    int segments = 0;
    std::vector<uint64_t> words;
};

uint16_t rd16(const std::vector<uint8_t>& f, size_t off) {
    return uint16_t(f[off]) | (uint16_t(f[off + 1]) << 8);
}
uint32_t rd32(const std::vector<uint8_t>& f, size_t off) {
    return uint32_t(f[off]) | (uint32_t(f[off + 1]) << 8) | (uint32_t(f[off + 2]) << 16) |
           (uint32_t(f[off + 3]) << 24);
}
uint64_t rd64(const std::vector<uint8_t>& f, size_t off) {
    uint64_t lo = rd32(f, off), hi = rd32(f, off + 4);
    return lo | (hi << 32);
}

Image load_elf(const std::string& path) {
    Image img;
    std::ifstream in(path, std::ios::binary);
    if (!in) {
        img.err = "cannot open ELF: " + path;
        return img;
    }
    std::vector<uint8_t> f((std::istreambuf_iterator<char>(in)),
                           std::istreambuf_iterator<char>());
    if (f.size() < 64) {
        img.err = "ELF too small: " + path;
        return img;
    }
    if (f[0] != 0x7f || f[1] != 'E' || f[2] != 'L' || f[3] != 'F') {
        img.err = "not an ELF: " + path;
        return img;
    }
    if (f[4] != 2 || f[5] != 1) {
        img.err = "ELF must be ELFCLASS64/little-endian";
        return img;
    }
    if (rd16(f, 18) != 243) {  // EM_RISCV
        char m[64];
        std::snprintf(m, sizeof(m), "not a RISC-V ELF (e_machine=%u)", rd16(f, 18));
        img.err = m;
        return img;
    }
    const uint64_t phoff = rd64(f, 32);
    const uint64_t shoff = rd64(f, 40);
    const uint16_t phentsize = rd16(f, 54);
    const uint16_t phnum = rd16(f, 56);
    const uint16_t shentsize = rd16(f, 58);
    const uint16_t shnum = rd16(f, 60);
    img.entry = rd64(f, 24);

    uint64_t lo = UINT64_MAX, hi = 0;
    struct Seg { uint64_t vaddr, off, filesz, memsz; };
    std::vector<Seg> segs;
    for (uint16_t i = 0; i < phnum; i++) {
        size_t po = size_t(phoff) + size_t(i) * phentsize;
        if (po + 56 > f.size()) break;
        if (rd32(f, po) != 1) continue;  // PT_LOAD
        Seg s;
        s.off = rd64(f, po + 8);
        s.vaddr = rd64(f, po + 16);
        s.memsz = rd64(f, po + 40);
        s.filesz = rd64(f, po + 32);
        if (s.memsz == 0) continue;
        if (s.vaddr < kBase) {
            char m[128];
            std::snprintf(m, sizeof(m),
                          "PT_LOAD at 0x%llx is below the RAM base 0x%llx",
                          (unsigned long long)s.vaddr, (unsigned long long)kBase);
            img.err = m;
            return img;
        }
        if (s.vaddr - kBase + s.memsz > kMaxBytes) {
            img.err = "PT_LOAD exceeds the modeled DRAM (16 MiB)";
            return img;
        }
        if (s.off + s.filesz > f.size()) {
            img.err = "PT_LOAD file range exceeds the ELF file";
            return img;
        }
        segs.push_back(s);
        lo = std::min(lo, s.vaddr);
        hi = std::max(hi, s.vaddr + s.memsz);
    }
    if (segs.empty()) {
        img.err = "ELF has no PT_LOAD segment";
        return img;
    }

    img.base = lo;
    img.bytes = hi - lo;
    img.segments = int(segs.size());
    img.words.assign(size_t((img.bytes + 7) / 8), 0);
    for (const auto& s : segs) {
        for (uint64_t k = 0; k < s.filesz; k++) {
            uint64_t a = s.vaddr + k;
            uint64_t idx = (a - img.base) / 8;
            uint64_t sh = ((a - img.base) % 8) * 8;
            img.words[size_t(idx)] |= uint64_t(f[size_t(s.off + k)]) << sh;
        }
    }

    // ---- 符号表：找 tohost ----
    for (uint16_t i = 0; i < shnum; i++) {
        size_t so = size_t(shoff) + size_t(i) * shentsize;
        if (so + 64 > f.size()) break;
        if (rd32(f, so + 4) != 2) continue;  // SHT_SYMTAB
        const uint64_t symoff = rd64(f, so + 24);
        const uint64_t symsize = rd64(f, so + 32);
        const uint32_t link = rd32(f, so + 40);
        const uint64_t entsize = rd64(f, so + 56);
        if (entsize == 0 || link >= shnum) continue;
        size_t sto = size_t(shoff) + size_t(link) * shentsize;
        if (sto + 64 > f.size()) continue;
        const uint64_t stroff = rd64(f, sto + 24);
        const uint64_t strsize = rd64(f, sto + 32);
        if (stroff + strsize > f.size()) continue;
        for (uint64_t k = 0; k + entsize <= symsize; k += entsize) {
            size_t e = size_t(symoff + k);
            if (e + 24 > f.size()) break;
            const uint32_t nameoff = rd32(f, e);
            const uint64_t value = rd64(f, e + 8);
            if (nameoff >= strsize) continue;
            const char* nm = reinterpret_cast<const char*>(&f[size_t(stroff + nameoff)]);
            size_t maxlen = size_t(strsize - nameoff);
            if (std::strncmp(nm, "tohost", maxlen + 1) == 0) img.tohost = value;
        }
    }
    img.ok = true;
    return img;
}

// ---------------------------------------------------------------------------
// 全局驱动状态
// ---------------------------------------------------------------------------
struct Driver {
    bool inited = false;
    int status = 0;
    std::string err;
    std::string elf_path;
    std::string elf_sha;
    std::string dut_name = "stub";
    Image img;
    uint64_t max_cycles = 20'000'000;
    uint64_t mem_latency = 1;
    long long tohost_expect = -1;
    uint64_t tohost_addr = 0x0000000080001000ull;
    // 合理性下限：CoreMark 这类长程序若在很短的退休数上"报 pass"，一定是
    // 装载/桩/tohost 监视地址出错，不是真跑通。+min_retired=N 由脚本按 ELF 给定。
    long long min_retired = -1;
};

Driver g;

std::string json_escape(const std::string& s) {
    std::string o;
    for (unsigned char c : s) {
        switch (c) {
            case '"': o += "\\\""; break;
            case '\\': o += "\\\\"; break;
            case '\n': o += "\\n"; break;
            case '\r': o += "\\r"; break;
            case '\t': o += "\\t"; break;
            default:
                if (c < 0x20) {
                    char b[8];
                    std::snprintf(b, sizeof(b), "\\u%04x", c);
                    o += b;
                } else {
                    o += char(c);
                }
        }
    }
    return o;
}

long long parse_crc(const std::string& uart, bool& found) {
    found = false;
    const std::string key = "crcfinal";
    size_t p = uart.find(key);
    if (p == std::string::npos) return 0;
    size_t c = uart.find(':', p);
    if (c == std::string::npos) return 0;
    const char* s = uart.c_str() + c + 1;
    char* end = nullptr;
    unsigned long long v = std::strtoull(s, &end, 0);
    if (end == s) return 0;
    found = true;
    return static_cast<long long>(v);
}

int write_result(const std::string& path, bool pass, const std::string& reason,
                 long long cycles, long long retired, long long retire_events,
                 long long tohost, bool tohost_written, long long tohost_cycle,
                 long long mcause, const std::string& uart,
                 const std::string& trace_path) {
    bool crc_ok = false;
    long long crc = parse_crc(uart, crc_ok);

    std::FILE* fp = std::fopen(path.c_str(), "w");
    if (!fp) {
        std::fprintf(stderr, "[core] ERROR: 无法写 result.json: %s\n", path.c_str());
        return 1;
    }
    double ipc = (cycles > 0) ? double(retired) / double(cycles) : 0.0;
    std::fprintf(fp, "{\n");
    std::fprintf(fp, "  \"status\": \"%s\",\n", pass ? "pass" : "fail");
    std::fprintf(fp, "  \"exit_code\": %d,\n", pass ? 0 : 1);
    std::fprintf(fp, "  \"reason\": \"%s\",\n", json_escape(reason).c_str());
    std::fprintf(fp, "  \"retired\": %lld,\n", retired);
    std::fprintf(fp, "  \"retire_events\": %lld,\n", retire_events);
    std::fprintf(fp, "  \"trace_consistent\": %s,\n",
                 (retired == retire_events) ? "true" : "false");
    std::fprintf(fp, "  \"cycles\": %lld,\n", cycles);
    std::fprintf(fp, "  \"ipc\": %.4f,\n", ipc);
    std::fprintf(fp, "  \"tohost\": %lld,\n", tohost);
    std::fprintf(fp, "  \"tohost_hex\": \"0x%llx\",\n", (unsigned long long)tohost);
    std::fprintf(fp, "  \"tohost_written\": %s,\n", tohost_written ? "true" : "false");
    std::fprintf(fp, "  \"tohost_cycle\": %lld,\n", tohost_cycle);
    if (g.tohost_expect >= 0)
        std::fprintf(fp, "  \"tohost_expected\": %lld,\n", g.tohost_expect);
    else
        std::fprintf(fp, "  \"tohost_expected\": null,\n");
    if (crc_ok)
        std::fprintf(fp, "  \"crc\": \"0x%llx\",\n", (unsigned long long)crc);
    else
        std::fprintf(fp, "  \"crc\": null,\n");
    std::fprintf(fp, "  \"mcause\": %lld,\n", mcause);
    std::fprintf(fp, "  \"elf\": \"%s\",\n", json_escape(g.elf_path).c_str());
    std::fprintf(fp, "  \"elf_sha256\": \"%s\",\n", g.elf_sha.c_str());
    std::fprintf(fp, "  \"entry\": \"0x%llx\",\n", (unsigned long long)g.img.entry);
    std::fprintf(fp, "  \"image_base\": \"0x%llx\",\n", (unsigned long long)g.img.base);
    std::fprintf(fp, "  \"image_bytes\": %llu,\n", (unsigned long long)g.img.bytes);
    std::fprintf(fp, "  \"segments\": %d,\n", g.img.segments);
    std::fprintf(fp, "  \"max_cycles\": %llu,\n", (unsigned long long)g.max_cycles);
    std::fprintf(fp, "  \"mem_latency\": %llu,\n", (unsigned long long)g.mem_latency);
    std::fprintf(fp, "  \"dut\": \"%s\",\n", json_escape(g.dut_name).c_str());
    std::fprintf(fp, "  \"trace\": \"%s\",\n", json_escape(trace_path).c_str());
    std::fprintf(fp, "  \"uart\": \"%s\",\n", json_escape(uart).c_str());

    char date[32];
    std::time_t t = std::time(nullptr);
    std::tm tmv;
    localtime_r(&t, &tmv);
    std::strftime(date, sizeof(date), "%Y-%m-%dT%H:%M:%S", &tmv);
    std::fprintf(fp, "  \"date\": \"%s\"\n", date);
    std::fprintf(fp, "}\n");
    std::fclose(fp);

    std::printf("[core] %s reason=%s retired=%lld retire_events=%lld cycles=%lld "
                "ipc=%.4f tohost=%lld\n",
                pass ? "PASS" : "FAIL", reason.c_str(), retired, retire_events, cycles,
                ipc, tohost);
    std::printf("[core] elf_sha256=%s dut=%s -> %s\n", g.elf_sha.c_str(),
                g.dut_name.c_str(), path.c_str());
    return pass ? 0 : 1;
}

}  // namespace

extern "C" {

// ---------------------------------------------------------------------------
// golden retire stream（+gold=FILE）：ISS `--trace-stream` 的 R 记录，24 B/条
//   u64 pc | u32 inst | u8 rd | u8 rsvd | u16 rsvd | u64 wdata
//   mmap 只读；TB 逐条按程序序比较（见 tb_openpif_core.sv 的 +gold 段）。
// ---------------------------------------------------------------------------
#pragma pack(push, 1)
struct GoldRec {
    uint64_t pc;
    uint32_t inst;
    uint8_t  rd;
    uint8_t  rsvd0;
    uint16_t rsvd1;
    uint64_t wdata;
};
#pragma pack(pop)
static_assert(sizeof(GoldRec) == 24, "gold record must be 24 bytes");

const uint8_t* g_gold_map = nullptr;
long long      g_gold_n = 0;

static const GoldRec* gold_at(long long idx) {
    if (!g_gold_map || idx < 0 || idx >= g_gold_n) return nullptr;
    return reinterpret_cast<const GoldRec*>(g_gold_map + size_t(idx) * sizeof(GoldRec));
}

long long tb_gold_open(const char* path) {
    if (!path || !*path) return -1;
    int fd = ::open(path, O_RDONLY);
    if (fd < 0) return -1;
    struct stat st = {};
    if (::fstat(fd, &st) != 0 || st.st_size <= 0) {
        ::close(fd);
        return -1;
    }
    void* m = ::mmap(nullptr, size_t(st.st_size), PROT_READ, MAP_PRIVATE, fd, 0);
    ::close(fd);
    if (m == MAP_FAILED) return -1;
    g_gold_map = static_cast<const uint8_t*>(m);
    g_gold_n = static_cast<long long>(size_t(st.st_size) / sizeof(GoldRec));
    return g_gold_n;
}

long long tb_gold_pc(long long idx) {
    const GoldRec* r = gold_at(idx);
    return r ? static_cast<long long>(r->pc) : -1;
}
long long tb_gold_inst(long long idx) {
    const GoldRec* r = gold_at(idx);
    return r ? static_cast<long long>(r->inst) : -1;
}
long long tb_gold_rd(long long idx) {
    const GoldRec* r = gold_at(idx);
    return r ? static_cast<long long>(r->rd) : -1;
}
long long tb_gold_wdata(long long idx) {
    const GoldRec* r = gold_at(idx);
    return r ? static_cast<long long>(r->wdata) : -1;
}
long long tb_gold_flags(long long idx) {
    const GoldRec* r = gold_at(idx);
    return r ? static_cast<long long>(r->rsvd0) : -1;
}

// ---------------------------------------------------------------------------
// store golden（+sgold=FILE）：ISS S 记录，32 B/条
//   u64 pc | u64 addr | u32 size | u32 rsvd | u64 data
// ---------------------------------------------------------------------------
#pragma pack(push, 1)
struct SGoldRec {
    uint64_t pc;
    uint64_t addr;
    uint32_t size;
    uint32_t rsvd;
    uint64_t data;
};
#pragma pack(pop)
static_assert(sizeof(SGoldRec) == 32, "store gold record must be 32 bytes");

const uint8_t* g_sgold_map = nullptr;
long long      g_sgold_n = 0;

static const SGoldRec* sgold_at(long long idx) {
    if (!g_sgold_map || idx < 0 || idx >= g_sgold_n) return nullptr;
    return reinterpret_cast<const SGoldRec*>(g_sgold_map + size_t(idx) * sizeof(SGoldRec));
}

long long tb_sgold_open(const char* path) {
    if (!path || !*path) return -1;
    int fd = ::open(path, O_RDONLY);
    if (fd < 0) return -1;
    struct stat st = {};
    if (::fstat(fd, &st) != 0 || st.st_size <= 0) {
        ::close(fd);
        return -1;
    }
    void* m = ::mmap(nullptr, size_t(st.st_size), PROT_READ, MAP_PRIVATE, fd, 0);
    ::close(fd);
    if (m == MAP_FAILED) return -1;
    g_sgold_map = static_cast<const uint8_t*>(m);
    g_sgold_n = static_cast<long long>(size_t(st.st_size) / sizeof(SGoldRec));
    return g_sgold_n;
}

long long tb_sgold_pc(long long idx) {
    const SGoldRec* r = sgold_at(idx);
    return r ? static_cast<long long>(r->pc) : -1;
}
long long tb_sgold_addr(long long idx) {
    const SGoldRec* r = sgold_at(idx);
    return r ? static_cast<long long>(r->addr) : -1;
}
long long tb_sgold_size(long long idx) {
    const SGoldRec* r = sgold_at(idx);
    return r ? static_cast<long long>(r->size) : -1;
}
long long tb_sgold_data(long long idx) {
    const SGoldRec* r = sgold_at(idx);
    return r ? static_cast<long long>(r->data) : -1;
}
long long tb_sgold_flags(long long idx) {
    const SGoldRec* r = sgold_at(idx);
    return r ? static_cast<long long>(r->rsvd & 0xffu) : -1;
}

void tb_core_init() {
    if (g.inited) return;
    g.inited = true;

    g.elf_path = arg_str("elf=");
    if (g.elf_path.empty()) {
        g.status = 1;
        g.err = "+elf=FILE is required";
        return;
    }
    std::string d = arg_str("dut=");
    if (!d.empty()) g.dut_name = d;

    uint64_t v = 0;
    if (arg_u64("max_cycles=", v) && v > 0) g.max_cycles = v;
    if (arg_u64("mem_latency=", v)) g.mem_latency = (v > 1024) ? 1024 : v;
    if (arg_u64("tohost=", v)) g.tohost_addr = v;
    if (arg_u64("tohost_expect=", v)) g.tohost_expect = static_cast<long long>(v);
    if (arg_u64("min_retired=", v)) g.min_retired = static_cast<long long>(v);

    g.img = load_elf(g.elf_path);
    if (!g.img.ok) {
        g.status = 1;
        g.err = g.img.err;
        return;
    }
    if (g.img.tohost != 0) g.tohost_addr = g.img.tohost;

    // 计算 ELF 的 SHA-256
    std::ifstream in(g.elf_path, std::ios::binary);
    if (in) {
        Sha256 sha;
        char buf[8192];
        while (in.read(buf, sizeof(buf)) || in.gcount() > 0) {
            sha.update(reinterpret_cast<const uint8_t*>(buf), size_t(in.gcount()));
            if (!in) break;
        }
        g.elf_sha = sha.hex();
    }
}

int tb_core_init_status() { return g.status; }

const char* tb_core_init_error() { return g.err.c_str(); }

long long tb_core_entry() { return static_cast<long long>(g.img.entry); }

long long tb_core_image_base() { return static_cast<long long>(g.img.base); }

long long tb_core_image_words() { return static_cast<long long>(g.img.words.size()); }

long long tb_core_image_word(long long idx) {
    if (idx < 0 || size_t(idx) >= g.img.words.size()) return 0;
    return static_cast<long long>(g.img.words[size_t(idx)]);
}

long long tb_core_tohost_addr() { return static_cast<long long>(g.tohost_addr); }

long long tb_core_max_cycles() { return static_cast<long long>(g.max_cycles); }

int tb_core_mem_latency() { return static_cast<int>(g.mem_latency); }

int tb_core_finish(int reason_tohost, long long cycles, long long retired,
                   long long retire_events, long long tohost, int tohost_written,
                   long long tohost_cycle, long long mcause, const char* reason,
                   const char* uart, const char* trace_path, const char* result_path) {
    std::string r = reason ? reason : "";
    std::string u = uart ? uart : "";
    std::string tp = trace_path ? trace_path : "";
    std::string rp = (result_path && *result_path) ? result_path : "result.json";

    bool pass = false;
    if (reason_tohost && tohost_written) {
        if (g.tohost_expect >= 0) pass = (tohost == g.tohost_expect);
        else pass = (tohost == 1);
    }
    // 回归护栏：CoreMark 级程序跑到 tohost 也必须有量级合理的退休数。装载截断、
    // tohost 地址撞车、桩 DUT 之类的问题会让"pass"出现在几百条退休上。
    if (pass && g.min_retired >= 0 && retired < g.min_retired) {
        char m[96];
        std::snprintf(m, sizeof(m), "%s;implausible_retired(%lld<%lld)", r.c_str(), retired,
                      g.min_retired);
        r = m;
        pass = false;
    }
    return write_result(rp, pass, r, cycles, retired, retire_events, tohost,
                        tohost_written != 0, tohost_cycle, mcause, u, tp);
}

}  // extern "C"
