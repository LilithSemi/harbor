/// The host side DRAM model for a Verilator build of [HarborDdr3].
library;

/// A Wishbone B4 single-cycle slave backed by an anonymous mmap, so only the
/// pages that firmware touches are resident. The harness ticks it on the
/// primary clock. It takes the bus clock as an argument and advances the
/// handshake once per bus clock rising edge.
const String harborDramStoreHeader = r'''
#pragma once
// Behavioral DRAM for the Verilator harness. It presents the whole address
// space as host memory backed by an anonymous mmap.
//
// A Wishbone B4 single-cycle slave. It mirrors the RTL it stands in for:
//   ack   <= stb & ~ack;   (registered; the master drops stb on the ack)
//   dat_r <= mem[widx];    (registered read, one memory word per access)
// The harness ticks every model on the primary clock (its fastest), but the
// bus runs on the peripheral's own domain, handed in as `clk`. The model
// edge-detects it and advances the handshake once per bus rising edge.
#include <cstdio>
#include <cstdint>
#include <sys/mman.h>

struct DramStore {
  const char* tag;
  uint64_t bytes;   // size of the address space (a power of two)
  int lanes;        // byte lanes in one bus word
  uint8_t* base;    // mmap-backed store, or nullptr on failure
  int prev_clk = 0; // last bus-clock level, for rising-edge detection
  uint8_t ack = 0;  // registered outputs to the bus
  uint64_t dat_r = 0;

  DramStore(const char* t, uint64_t sz, int l) : tag(t), bytes(sz), lanes(l) {
    base = (uint8_t*)mmap(nullptr, bytes, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (base == MAP_FAILED) {
      fprintf(stderr, "[dram] %s: mmap of %llu bytes failed\n", tag,
              (unsigned long long)bytes);
      base = nullptr;
    }
  }

  // Load a raw image at the base of the store (offset 0).
  void open_image(const char* path) {
    if (!base) return;
    FILE* f = fopen(path, "rb");
    if (!f) {
      fprintf(stderr, "[dram] %s: cannot open %s\n", tag, path);
      return;
    }
    size_t n = fread(base, 1, bytes, f);
    fclose(f);
    fprintf(stderr, "[dram] %s: loaded %zu bytes from %s\n", tag, n, path);
  }

  void tick(uint8_t clk, uint8_t stb, uint8_t we, uint64_t adr, uint64_t dat_w,
            uint8_t sel) {
    if (!base) return;
    int rising = clk && !prev_clk;
    prev_clk = clk;
    if (!rising) return;
    if (!stb) {
      ack = 0;
      return;
    }
    uint8_t prev_ack = ack;
    ack = prev_ack ? 0 : 1;
    uint64_t off = (adr & (bytes - 1)) & ~(uint64_t)(lanes - 1);
    uint8_t* word = base + off;
    uint64_t old = 0;
    for (int l = 0; l < lanes; l++) old |= (uint64_t)word[l] << (8 * l);
    if (!prev_ack && we) {
      for (int l = 0; l < lanes; l++)
        if (sel & (1u << l)) word[l] = (dat_w >> (8 * l)) & 0xff;
    }
    dat_r = old;
  }
};
''';
