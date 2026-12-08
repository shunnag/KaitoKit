// Uses KaitoKit's packed six-byte PPMd state layout. Format state and range
// decoding remain in Swift. All vector loads cover complete groups only.
#ifndef KAITO_PPMD_STATE_SCAN_H
#define KAITO_PPMD_STATE_SCAN_H
#if defined(__aarch64__) || defined(__arm64__)
#include <arm_neon.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint32_t count;
    uint32_t frequency;
} KaitoPPMdScan;

static inline KaitoPPMdScan kaito_ppmd_scan_large(
    const uint8_t *states, size_t count, const uint8_t *mask, uint8_t epoch
) {
    // Each table covers 64 of the 256 byte-valued symbol indices. Out-of-range
    // indices preserve the result of the preceding lookup in vqtbx4q_u8.
    const uint8x16x4_t table0 = vld1q_u8_x4(mask);
    const uint8x16x4_t table1 = vld1q_u8_x4(mask + 64);
    const uint8x16x4_t table2 = vld1q_u8_x4(mask + 128);
    const uint8x16x4_t table3 = vld1q_u8_x4(mask + 192);
    uint16x8_t counts = vdupq_n_u16(0), sums = vdupq_n_u16(0);
    const uint8x16_t epoch_vector = vdupq_n_u8(epoch);
    size_t index = 0;
    for (; count - index >= 16; index += 16, states += 96) {
        // Two three-way loads give alternating +0/+3 and +1/+4 fields.
        // Unzipping even lanes selects symbols and frequencies respectively.
        const uint8x16x3_t lo = vld3q_u8(states);
        const uint8x16x3_t hi = vld3q_u8(states + 48);
        const uint8x16_t symbols = vuzp1q_u8(lo.val[0], hi.val[0]);
        const uint8x16_t frequency = vuzp1q_u8(lo.val[1], hi.val[1]);
        uint8x16_t epoch_by_symbol = vqtbl4q_u8(table0, symbols);
        epoch_by_symbol = vqtbx4q_u8(epoch_by_symbol, table1, vsubq_u8(symbols, vdupq_n_u8(64)));
        epoch_by_symbol = vqtbx4q_u8(epoch_by_symbol, table2, vsubq_u8(symbols, vdupq_n_u8(128)));
        epoch_by_symbol = vqtbx4q_u8(epoch_by_symbol, table3, vsubq_u8(symbols, vdupq_n_u8(192)));
        const uint8x16_t available = vmvnq_u8(vceqq_u8(epoch_by_symbol, epoch_vector));
        counts = vpadalq_u8(counts, vshrq_n_u8(available, 7));
        sums = vpadalq_u8(sums, vandq_u8(frequency, available));
    }
    // At most 256 frequencies of at most 255. No sum exceeds UInt16.max.
    KaitoPPMdScan result = {vaddvq_u16(counts), vaddvq_u16(sums)};
    for (; index < count; ++index, states += 6) {
        if (mask[states[0]] != epoch) {
            ++result.count;
            result.frequency += states[1];
        }
    }
    return result;
}
#endif
#endif
