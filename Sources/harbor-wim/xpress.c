// Packs data as XPRESS Huffman: 256 bytes with the code lengths of 512 symbols, then codes and bits in 16-bit units, with
// the long lengths of matches as bytes in between.
#include "lzms.h"
#include <string.h>

enum { symbols = 512, end_mark = 256, match_min = 3, hash_bits = 13, tries = 24, good_match = 64 };

struct item { uint16_t length, distance; };  // a length of 0 is one byte as it is, which is then the distance

static inline uint32_t hash(const uint8_t *p) { return ((uint32_t)(p[0] | p[1] << 8 | p[2] << 16) * 0x9e3779b1u) >> (32 - hash_bits); }

static int symbol_of(struct item m) {
    if (!m.length) return m.distance;
    int n = m.length - match_min;
    return 256 + ((31 - __builtin_clz(m.distance)) << 4) + (n < 15 ? n : 15);
}

struct output { uint8_t *unit, *unit_after, *next, *end; uint32_t bits; int count; };
static void unit(uint8_t *at, uint32_t v) { at[0] = v; at[1] = v >> 8; }
static void put_bits(struct output *o, uint32_t v, int n) {
    o->bits = o->bits << n | v; o->count += n;
    if (o->count <= 16) return;
    o->count -= 16;
    unit(o->unit, o->bits >> o->count);
    o->unit = o->unit_after; o->unit_after = o->next; o->next += 2;
}

size_t xpress_pack(const uint8_t *in, size_t size, uint8_t out[xpress_chunk]) {
    if (size < 300 || size > xpress_chunk) return 0;
    struct item items[xpress_chunk];
    int16_t head[1 << hash_bits], before[xpress_chunk];
    uint32_t count[symbols] = {[end_mark] = 1};
    size_t n = 0;
    memset(head, -1, sizeof head);
    for (size_t at = 0; at < size;) {
        struct item best = {0, in[at]};
        size_t left = size - at;
        if (left >= match_min) {
            uint32_t h = hash(in + at);
            size_t length = match_min - 1;
            int from = head[h];
            for (int k = 0; from >= 0 && k < tries && length < good_match; k++, from = before[from]) {
                const uint8_t *a = in + from, *b = in + at;
                if (length < left && a[length] != b[length]) continue;
                size_t m = 0;
                while (m < left && a[m] == b[m]) m++;
                // A short match far away takes more bits than the bytes.
                if (m > length && (m > match_min || at - from < 4096)) length = m, best = (struct item){m, at - from};
                if (length == left) break;
            }
        }
        items[n++] = best;
        count[symbol_of(best)]++;
        for (size_t k = best.length ? best.length : 1; k--; at++) {
            if (size - at < match_min) { at += k + 1; break; }
            uint32_t h = hash(in + at);
            before[at] = head[h]; head[h] = at;
        }
    }

    int lengths[code_max + 2];
    uint8_t length_of[symbols] = {0};
    code_lengths(count, symbols, lengths, length_of);
    uint32_t next = 0, first[code_max + 1], code[symbols];
    for (int len = 1; len <= code_max; len++) { first[len] = next; next = (next + lengths[len]) << 1; }
    for (int s = 0; s < symbols; s++) if (length_of[s]) code[s] = first[length_of[s]]++;
    for (int k = 0; k < symbols / 2; k++) out[k] = length_of[2 * k] | length_of[2 * k + 1] << 4;

    struct output o = {out + 256, out + 258, out + 260, out + size, 0, 0};
    for (size_t k = 0; k < n; k++) {
        if (o.end - o.next < 16) return 0;
        int s = symbol_of(items[k]);
        put_bits(&o, code[s], length_of[s]);
        if (!items[k].length) continue;
        uint32_t len = items[k].length - match_min, distance = items[k].distance;
        if (len >= 15) {
            uint32_t rest = len - 15 < 255 ? len - 15 : 255;
            *o.next++ = rest;
            if (rest == 255) { unit(o.next, len); o.next += 2; }
        }
        int power = 31 - __builtin_clz(distance);
        put_bits(&o, distance - (1u << power), power);
    }
    put_bits(&o, code[end_mark], length_of[end_mark]);
    unit(o.unit, o.bits << (16 - o.count));
    unit(o.unit_after, 0);
    size_t packed = o.next - out;
    return packed < size ? packed : 0;
}
