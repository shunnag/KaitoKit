#ifndef KAITO_CRC32C_H
#define KAITO_CRC32C_H

#include "CRC16Folding.h"
#include "ZipCryptoCRC.h"

#if defined(__aarch64__)
#define KK_CRC32C_TARGET __attribute__((target("crc")))
#define KK_CRC32C_FOLD __attribute__((target("aes,crc")))
#define KK_CRC32C_WORD __crc32cd
#define KK_CRC32C_BYTE __crc32cb
static inline int kk_crc32c_supported(void) { return kk_zipcrypto_has_crc32(); }
#elif defined(__x86_64__)
#define KK_CRC32C_TARGET __attribute__((target("sse4.2")))
#define KK_CRC32C_FOLD __attribute__((target("pclmul,sse4.2")))
#define KK_CRC32C_WORD __builtin_ia32_crc32di
#define KK_CRC32C_BYTE __builtin_ia32_crc32qi
static inline int kk_crc32c_supported(void) { return __builtin_cpu_supports("sse4.2"); }
#endif

#if defined(__aarch64__) || defined(__x86_64__)
static inline KK_CRC32C_FOLD uint32_t kk_crc32c_fold(const uint8_t *bytes, size_t count) {
    const kk_crc_vec shift512 = kk_crc_pair(0x740eef02, 0x9e4addf8);
    const kk_crc_vec shift128 = kk_crc_pair(0xf20c0dfe, 0x493c7d27);
    const kk_crc_vec folded = kk_crc_fold_lanes(bytes, count, UINT32_MAX, shift512, shift128);
    uint64_t words[2];
    memcpy(words, &folded, sizeof(words));
    return (uint32_t)KK_CRC32C_WORD(KK_CRC32C_WORD(0, words[0]), words[1]);
}

static __inline__ KK_CRC32C_TARGET __attribute__((noinline))
uint32_t kk_crc32c(const uint8_t *bytes, size_t count, int folding) {
    uint32_t crc = UINT32_MAX;
    if (count >= 128 && folding) {
        size_t blocks = count & ~(size_t)15;
        crc = kk_crc32c_fold(bytes, blocks);
        bytes += blocks;
        count -= blocks;
    }
    while (count >= 8) {
        uint64_t word;
        memcpy(&word, bytes, sizeof(word));
        crc = (uint32_t)KK_CRC32C_WORD(crc, word);
        bytes += 8;
        count -= 8;
    }
    while (count > 0) {
        crc = KK_CRC32C_BYTE(crc, *bytes++);
        --count;
    }
    return ~crc;
}
#undef KK_CRC32C_TARGET
#undef KK_CRC32C_FOLD
#undef KK_CRC32C_WORD
#undef KK_CRC32C_BYTE
#endif
#endif
