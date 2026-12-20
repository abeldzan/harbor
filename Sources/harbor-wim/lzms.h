#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum { code_max = 15 };  // bits of the longest Huffman code, here and in XPRESS

/// The best lengths for a Huffman code, for at most 799 symbols that come up `count` times. See lzms.c.
void code_lengths(const uint32_t *count, int symbols, int lengths[code_max + 2], uint8_t *length_of);

/// False if `in` can't be LZMS. Data that's wrong in another way gives wrong output: compare its checksum.
bool lzms_unpack(const uint8_t *in, size_t in_size, uint8_t *out, size_t out_size);

enum { xpress_chunk = 32768 };
/// Packs up to xpress_chunk bytes with XPRESS Huffman, which Windows' boot loader reads. 0 if they don't get smaller.
size_t xpress_pack(const uint8_t *in, size_t size, uint8_t out[xpress_chunk]);
