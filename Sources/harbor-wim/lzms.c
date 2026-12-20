// Unpacks LZMS, the compression of the Windows images (ESD files) Microsoft hands out. A block has two streams of
// 16-bit units: an arithmetic code read from its start, and Huffman codes and plain bits read from its end.
#include "lzms.h"
#include <stdlib.h>
#include <string.h>

enum { offset_slots = 799, length_slots = 54, table_bits = 10, reps = 3 };

// The first value of each slot: runs of slots whose width doubles from one run to the next.
static uint32_t offset_base[offset_slots + 1], length_base[length_slots + 1];
static void slots(uint32_t *base, const uint8_t *runs, int count, uint32_t last) {
    uint32_t value = 0;
    for (int k = 0; k < count; k++) for (int n = runs[k]; n--;) *base++ = value += 1u << k;
    *base = last;
}
__attribute__((constructor)) static void make_slots(void) {
    slots(offset_base, (const uint8_t[]){9, 0, 9, 7, 10, 15, 15, 20, 20, 30, 33, 40, 42, 45, 60, 73, 80, 85, 95, 105, 6}, 21, 0x7fffffff);
    slots(length_base, (const uint8_t[]){27, 4, 6, 4, 5, 2, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 1}, 17, 0x400108ab);
}

static inline uint16_t le16(const uint8_t *p) { uint16_t v; memcpy(&v, p, 2); return v; }
static inline uint32_t le32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }

// The chance of a zero, from the last 64 bits seen in the same place.
struct chance { uint64_t recent; uint32_t zeros; };

// A Huffman code that's made again from how often each symbol came up.
struct code {
    int symbols, every, left;
    uint32_t count[offset_slots];
    uint16_t sorted[offset_slots], table[1 << table_bits];
    uint32_t limit[code_max + 2], first[code_max + 2];  // by length, as code_max bits
    int index[code_max + 2];
};

struct decoder {
    uint32_t range, value;
    const uint8_t *next, *end;        // arithmetic
    const uint8_t *begin, *back;      // bits, from the end
    uint64_t bits; int bit_count;
    uint32_t main_state, match_state, lz_state, delta_state, lz_rep_state[2], delta_rep_state[2];
    struct chance main[16], match[32], lz[64], delta[64], lz_rep[2][64], delta_rep[2][64];
    struct code literal, offset, length, delta_offset, delta_power;
    int32_t last_target[65536];
};

static inline int bit(struct decoder *d, uint32_t *state, uint32_t states, struct chance *chances) {
    struct chance *c = &chances[*state];
    uint32_t p = c->zeros == 0 ? 1 : c->zeros == 64 ? 63 : c->zeros;
    if (!(d->range & 0xffff0000)) {
        d->range <<= 16; d->value <<= 16;
        if (d->next < d->end) d->value |= le16(d->next), d->next += 2;
    }
    uint32_t bound = (d->range >> 6) * p;
    int b = d->value >= bound;
    if (b) d->range -= bound, d->value -= bound; else d->range = bound;
    c->zeros += (int)(c->recent >> 63) - b;
    c->recent = c->recent << 1 | b;
    *state = (*state << 1 | b) & (states - 1);
    return b;
}

static inline void fill(struct decoder *d) {
    while (d->bit_count <= 48 && d->back > d->begin) {
        d->back -= 2;
        d->bits |= (uint64_t)le16(d->back) << (48 - d->bit_count);
        d->bit_count += 16;
    }
}
static inline uint32_t take(struct decoder *d, int n) {
    if (!n) return 0;
    uint32_t v = (uint32_t)(d->bits >> (64 - n));
    d->bits <<= n; d->bit_count -= n;
    return v;
}

static int by_count(const void *a, const void *b) {
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;  // count and symbol in one number
    return x < y ? -1 : x > y;
}

// `lengths` gets how many symbols have each length, `length_of` the length of each symbol that comes up.
void code_lengths(const uint32_t *count, int symbols, int lengths[code_max + 2], uint8_t *length_of) {
    enum { symbol_bits = 10, symbol_mask = (1 << symbol_bits) - 1 };
    uint32_t leaf[offset_slots], weight[offset_slots];
    int parent[offset_slots], depth[offset_slots], n = 0;
    memset(lengths, 0, (code_max + 2) * sizeof *lengths);
    for (int k = 0; k < symbols; k++) if (count[k]) leaf[n++] = count[k] << symbol_bits | k;
    qsort(leaf, n, 4, by_count);
    if (n == 1) lengths[1] = 1;
    else if (n > 1) {
        // Join the two rarest until one is left. A single symbol goes before a joined pair that's as rare.
        int i = 0, b = 0, e = 0;
        for (; e < n - 1; e++) {
            weight[e] = 0;
            for (int two = 0; two < 2; two++) {
                if (i < n && (b == e || leaf[i] >> symbol_bits <= weight[b])) weight[e] += leaf[i++] >> symbol_bits;
                else parent[b] = e, weight[e] += weight[b++];
            }
        }
        // How many codes have each length, none above the longest allowed.
        lengths[1] = 2; depth[e - 1] = 0;
        for (int k = e - 2; k >= 0; k--) {
            int len = depth[k] = depth[parent[k]] + 1;
            if (len >= code_max) { len = code_max; do len--; while (!lengths[len]); }
            lengths[len]--; lengths[len + 1] += 2;
        }
    }
    int at = 0;  // the rarest get the longest
    for (int len = code_max; len > 0; len--) for (int k = lengths[len]; k--;) length_of[leaf[at++] & symbol_mask] = len;
}

static void make_code(struct code *c) {
    int n = c->symbols, lengths[code_max + 2], index = 0;
    uint8_t length_of[offset_slots];
    code_lengths(c->count, n, lengths, length_of);
    // Codes of one length are in the order of their symbols.
    uint32_t code = 0;
    for (int len = 1; len <= code_max; len++) {
        c->first[len] = code; c->index[len] = index;
        code += (uint32_t)lengths[len] << (code_max - len);
        c->limit[len] = code; index += lengths[len];
    }
    int fill_at[code_max + 2];
    memcpy(fill_at, c->index, sizeof fill_at);
    for (int s = 0; s < n; s++) c->sorted[fill_at[length_of[s]]++] = s;
    memset(c->table, 0, sizeof c->table);
    for (int len = 1; len <= table_bits; len++)
        for (int k = 0; k < lengths[len]; k++) {
            uint32_t from = (c->first[len] >> (code_max - table_bits)) + ((uint32_t)k << (table_bits - len));
            for (uint32_t j = 0; j < 1u << (table_bits - len); j++) c->table[from + j] = c->sorted[c->index[len] + k] << 4 | len;
        }
    for (int k = 0; k < n; k++) c->count[k] = (c->count[k] >> 1) + 1;
    c->left = c->every;
}

static void start_code(struct code *c, int symbols, int every) {
    c->symbols = symbols; c->every = every;
    for (int k = 0; k < symbols; k++) c->count[k] = 1;
    make_code(c);
}

static inline uint32_t symbol(struct decoder *d, struct code *c) {
    fill(d);
    uint32_t s, look = (uint32_t)(d->bits >> (64 - code_max)), t = c->table[look >> (code_max - table_bits)];
    if (t) { s = t >> 4; take(d, t & 15); }
    else {
        int len = 1;
        while (len < code_max && look >= c->limit[len]) len++;
        int k = c->index[len] + ((look - c->first[len]) >> (code_max - len));
        s = k < c->symbols ? c->sorted[k] : 0;
        take(d, len);
    }
    c->count[s]++;
    if (--c->left == 0) make_code(c);
    return s;
}
static inline uint32_t number(struct decoder *d, struct code *c, const uint32_t *base) {
    uint32_t s = symbol(d, c);
    fill(d);
    return base[s] + take(d, 31 - __builtin_clz(base[s + 1] - base[s]));
}

// The compressor makes the targets of x86 instructions absolute when it thinks the data is a program. This undoes it.
static void undo_x86(struct decoder *d, uint8_t *data, int32_t size) {
    enum { reach = 1023, window = 65535 };
    if (size <= 17) return;
    for (int k = 0; k < 65536; k++) d->last_target[k] = -window - 1;
    int32_t last_code = -reach - 1;
    for (int32_t i = 1; i < size - 16;) {
        const uint8_t *p = data + i;
        int n = 0, max = reach;
        switch (p[0]) {
        case 0x48: if (p[1] == 0x8b ? p[2] == 0x05 || p[2] == 0x0d : p[1] == 0x8d && (p[2] & 7) == 5) n = 3; break;
        case 0x4c: if (p[1] == 0x8d && (p[2] & 7) == 5) n = 3; break;
        case 0xe8: n = 1; max = reach / 2; break;
        case 0xe9: i += 4; break;
        case 0xf0: if (p[1] == 0x83 && p[2] == 0x05) n = 3; break;
        case 0xff: if (p[1] == 0x15) n = 2; break;
        }
        if (!n) { i++; continue; }
        if (i - last_code <= max) {
            uint32_t v = le32(p + n) - i;
            memcpy(data + i + n, &v, 4);
        }
        uint16_t target = i + le16(p + n);
        i += n + 3;
        if (i - d->last_target[target] <= window) last_code = i;
        d->last_target[target] = i++;
    }
}

// Takes the most recently used pair or distance number `k` to the front. One just used counts only after the next item.
#define USE_AGAIN(recent, k, skip) ({ typeof(*recent) v = recent[(k) + (skip)]; recent[(k) + (skip)] = recent[k]; \
    for (int j = (k); j > 0; j--) recent[j] = recent[j - 1]; v; })
#define USE_NEW(recent) for (int j = reps; j > 0; j--) recent[j] = recent[j - 1]

bool lzms_unpack(const uint8_t *in, size_t in_size, uint8_t *out, size_t out_size) {
    if (in_size < 4 || in_size & 1 || !out_size || out_size > 1u << 30) return false;
    struct decoder *d = malloc(sizeof *d);
    if (!d) return false;
    memset(d, 0, offsetof(struct decoder, main));
    d->range = 0xffffffff; d->value = (uint32_t)le16(in) << 16 | le16(in + 2);
    d->next = in + 4; d->begin = in; d->end = d->back = in + in_size;
    for (struct chance *c = d->main; c < (struct chance *)&d->literal; c++) *c = (struct chance){0x55555555, 48};
    int distances = 0;
    if (out_size > 1) while (offset_base[distances] <= out_size - 1) distances++;
    start_code(&d->literal, 256, 1024);
    start_code(&d->offset, distances, 1024);
    start_code(&d->length, length_slots, 512);
    start_code(&d->delta_offset, distances, 1024);
    start_code(&d->delta_power, 8, 512);

    uint32_t recent[reps + 1] = {1, 2, 3, 4};
    uint64_t recent_delta[reps + 1] = {1, 2, 3, 4};  // the power in the upper half
    int after_lz = 0, after_delta = 0;
    uint8_t *o = out, *end = out + out_size;
    bool ok = true;
    while (o < end) {
        if (!bit(d, &d->main_state, 16, d->main)) {
            *o++ = symbol(d, &d->literal);
            after_lz = after_delta = 0;
        } else if (!bit(d, &d->match_state, 32, d->match)) {
            uint32_t distance;
            if (!bit(d, &d->lz_state, 64, d->lz)) {
                distance = number(d, &d->offset, offset_base);
                USE_NEW(recent);
            } else {
                int k = !bit(d, &d->lz_rep_state[0], 64, d->lz_rep[0]) ? 0 : !bit(d, &d->lz_rep_state[1], 64, d->lz_rep[1]) ? 1 : 2;
                distance = USE_AGAIN(recent, k, after_lz);
            }
            recent[0] = distance;
            after_lz = 1; after_delta = 0;
            uint32_t n = number(d, &d->length, length_base);
            if (distance > (size_t)(o - out) || n > (size_t)(end - o)) { ok = false; break; }
            const uint8_t *from = o - distance;
            if (distance >= n) memcpy(o, from, n), o += n;
            else while (n--) *o++ = *from++;
        } else {
            uint64_t pair;
            if (!bit(d, &d->delta_state, 64, d->delta)) {
                pair = (uint64_t)symbol(d, &d->delta_power) << 32;
                pair |= number(d, &d->delta_offset, offset_base);
                USE_NEW(recent_delta);
            } else {
                int k = !bit(d, &d->delta_rep_state[0], 64, d->delta_rep[0]) ? 0 : !bit(d, &d->delta_rep_state[1], 64, d->delta_rep[1]) ? 1 : 2;
                pair = USE_AGAIN(recent_delta, k, after_delta);
            }
            recent_delta[0] = pair;
            after_lz = 0; after_delta = 1;
            uint32_t n = number(d, &d->length, length_base);
            size_t span = (size_t)1 << (pair >> 32), distance = (size_t)(uint32_t)pair << (pair >> 32);
            if (distance + span > (size_t)(o - out) || n > (size_t)(end - o)) { ok = false; break; }
            for (const uint8_t *from = o - distance; n--; o++, from++) *o = *from + *(o - span) - *(from - span);
        }
    }
    if (ok) undo_x86(d, out, (int32_t)out_size);
    free(d);
    return ok;
}
