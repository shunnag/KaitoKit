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

static inline size_t kaito_ppmd_index_large(const uint8_t *states, size_t count, uint8_t symbol) {
    const uint8x16_t indices = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15};
    const uint8x16_t target = vdupq_n_u8(symbol);
    size_t index = 0;
    for (; count - index >= 16; index += 16, states += 96) {
        const uint8x16x3_t low = vld3q_u8(states);
        const uint8x16x3_t high = vld3q_u8(states + 48);
        const uint8x16_t symbols = vuzp1q_u8(low.val[0], high.val[0]);
        const uint8x16_t different = vmvnq_u8(vceqq_u8(symbols, target));
        const uint8_t first = vminvq_u8(vorrq_u8(indices, different));
        if (first != 255) return index + first;
    }
    for (; index < count; ++index, states += 6) {
        if (*states == symbol) return index;
    }
    return count;
}

static inline KaitoPPMdScan kaito_ppmd_scan_large(
    const uint8_t *states, size_t count, const uint8_t *mask, uint8_t epoch, uint8_t *weights
) {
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
        const uint8x16_t first = vqtbl4q_u8(table0, symbols);
        const uint8x16_t second = vqtbl4q_u8(table1, vsubq_u8(symbols, vdupq_n_u8(64)));
        const uint8x16_t third = vqtbl4q_u8(table2, vsubq_u8(symbols, vdupq_n_u8(128)));
        const uint8x16_t fourth = vqtbl4q_u8(table3, vsubq_u8(symbols, vdupq_n_u8(192)));
        const uint8x16_t epoch_by_symbol = vorrq_u8(vorrq_u8(first, second), vorrq_u8(third, fourth));
        const uint8x16_t available = vmvnq_u8(vceqq_u8(epoch_by_symbol, epoch_vector));
        counts = vpadalq_u8(counts, vshrq_n_u8(available, 7));
        const uint8x16_t unmasked = vandq_u8(frequency, available);
        vst1q_u8(weights + index, unmasked);
        sums = vpadalq_u8(sums, unmasked);
    }
    // At most 256 frequencies of at most 255. No sum exceeds UInt16.max.
    KaitoPPMdScan result = {vaddvq_u16(counts), vaddvq_u16(sums)};
    for (; index < count; ++index, states += 6) {
        weights[index] = 0;
        if (mask[states[0]] != epoch) {
            weights[index] = states[1];
            ++result.count;
            result.frequency += states[1];
        }
    }
    return result;
}

static inline KaitoPPMdScan kaito_ppmd_skip_groups(const uint8_t *weights, size_t count, uint32_t threshold) {
    KaitoPPMdScan skipped = {0, 0};
    while (count - skipped.count >= 16) {
        const uint32_t next = skipped.frequency + vaddlvq_u8(vld1q_u8(weights + skipped.count));
        if (threshold < next) break;
        skipped.frequency = next;
        skipped.count += 16;
    }
    return skipped;
}
#endif
#endif
