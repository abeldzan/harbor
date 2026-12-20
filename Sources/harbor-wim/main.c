// Takes images out of a WIM or ESD file, the way Windows is handed out.
//
// harbor-wim extract FILE IMAGE DIR                 writes the image's files to DIR: names and contents only
// harbor-wim boot FILE IMAGE OUT [HOST=PATH]...     writes OUT, a WIM with only that image, which Windows' boot loader
//                                                   can start, with the HOST files added (or replaced) at PATH in it
//
// Every file is checked against the checksum in the WIM.
#include "lzms.h"
#include <CommonCrypto/CommonDigest.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

enum { hash_size = 20, header_size = 208, entry_size = 50, name_at = 102, stream_name_at = 38, attr_dir = 0x10, attr_link = 0x400,
       res_metadata = 2, res_packed = 4, res_solid = 16, format_lzms = 3 };

static _Noreturn void die(const char *format, ...) {
    va_list a;
    va_start(a, format);
    fprintf(stderr, "harbor-wim: ");
    vfprintf(stderr, format, a);
    fputc('\n', stderr);
    exit(1);
}
static void *need(void *p) { if (!p) die("out of memory"); return p; }

static uint64_t get(const uint8_t *p, int n) { uint64_t v = 0; memcpy(&v, p, n); return v; }
static void put(uint8_t *p, uint64_t v, int n) { memcpy(p, &v, n); }

// Where data is in the file, and how big it is packed and unpacked.
struct res { uint64_t packed, at, size; int flags; };
static struct res res(const uint8_t *p) { return (struct res){get(p, 7), get(p + 8, 8), get(p + 16, 8), p[7]}; }
static void put_res(uint8_t *p, struct res r) { put(p, r.packed, 7); p[7] = r.flags; put(p + 8, r.at, 8); put(p + 16, r.size, 8); }

static const uint8_t *file;
static uint64_t file_size;
static const uint8_t *part(uint64_t at, uint64_t size) {
    if (at > file_size || size > file_size - at) die("the file is cut short or damaged");
    return file + at;
}

// Solid data: many files packed as one, in large chunks.
struct solid { struct res where; uint64_t start, size; uint32_t chunk; const uint8_t *sizes, *data; uint64_t count; };
static struct solid *solids;
static int solid_count;

struct blob {
    uint8_t hash[hash_size];
    int solid;             // where its data is: in solids[], or if -1, in `where`
    uint64_t at, size;
    struct res where;
    const char *host;      // an added file, instead
    bool wanted;
    uint64_t out;          // where it goes in the new WIM
};
static struct blob *blobs;
static size_t blob_count;
static struct res *metadata;
static int image_count;
static uint32_t file_chunk;

static int by_hash(const void *a, const void *b) { return memcmp(a, b, hash_size); }
static struct blob *find(const uint8_t *hash) { return bsearch(hash, blobs, blob_count, sizeof *blobs, by_hash); }
static bool no_hash(const uint8_t *hash) { static const uint8_t zero[hash_size]; return !memcmp(hash, zero, hash_size); }

static void unpack(const uint8_t *in, uint64_t packed, uint8_t *out, uint64_t size) {
    if (packed == size) memcpy(out, in, size);
    else if (!lzms_unpack(in, packed, out, size)) die("can't unpack the file: it's damaged or compressed in an unknown way");
}

// A whole resource that isn't solid.
static uint8_t *unpack_res(struct res r) {
    uint8_t *out = need(malloc(r.size + 1));
    const uint8_t *in = part(r.at, r.packed);
    if (!(r.flags & res_packed)) {
        if (r.packed != r.size) die("the file is damaged");
        memcpy(out, in, r.size);
        return out;
    }
    uint64_t count = (r.size + file_chunk - 1) / file_chunk;
    int width = r.size > UINT32_MAX ? 8 : 4;
    uint64_t table = (count - 1) * width;
    if (!count || table > r.packed) die("the file is damaged");
    for (uint64_t k = 0; k < count; k++) {
        uint64_t from = k ? get(in + (k - 1) * width, width) : 0, to = k + 1 < count ? get(in + k * width, width) : r.packed - table;
        if (from > to || to > r.packed - table) die("the file is damaged");
        unpack(in + table + from, to - from, out + k * file_chunk, k + 1 < count ? file_chunk : r.size - k * file_chunk);
    }
    return out;
}

static char *xml;  // of the WIM, as UTF-8 without what isn't ASCII
static void open_wim(const char *path) {
    int fd = open(path, O_RDONLY);
    struct stat s;
    if (fd < 0 || fstat(fd, &s)) die("%s: %s", path, strerror(errno));
    file_size = s.st_size;
    file = mmap(NULL, file_size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (file == MAP_FAILED) die("%s: %s", path, strerror(errno));
    close(fd);
    const uint8_t *h = part(0, header_size);
    if (memcmp(h, "MSWIM\0\0", 8)) die("%s isn't a WIM or ESD file", path);
    if (get(h + 42, 2) != 1) die("%s is in several parts", path);
    file_chunk = (uint32_t)get(h + 20, 4);
    struct res table = res(h + 48), info = res(h + 72);
    if (table.flags & res_packed || info.flags & res_packed || (!file_chunk && get(h + 16, 4) & 2)) die("%s has an unknown layout", path);
    const uint8_t *t = part(table.at, table.packed), *x = part(info.at, info.packed);
    size_t entries = table.packed / entry_size;
    blobs = need(calloc(entries + 1, sizeof *blobs));
    solids = need(calloc(entries + 1, sizeof *solids));
    metadata = need(calloc(entries + 1, sizeof *metadata));
    for (size_t k = 0; k < entries; k++, t += entry_size) {
        struct res r = res(t);
        if (r.flags & res_solid && r.size == 1ull << 32) {
            const uint8_t *p = part(r.at, 16);
            struct solid v = {.where = r, .size = get(p, 8), .chunk = (uint32_t)get(p + 8, 4), .sizes = p + 16};
            if (solid_count) v.start = solids[solid_count - 1].start + solids[solid_count - 1].size;
            if (get(p + 12, 4) != format_lzms || !v.chunk || v.chunk > 1u << 30) die("%s is compressed in an unknown way", path);
            v.count = (v.size + v.chunk - 1) / v.chunk;
            if (v.count > r.packed / 4) die("%s is damaged", path);
            v.data = part(r.at, r.packed) + 16 + 4 * v.count;
            solids[solid_count++] = v;
            continue;
        }
        if (r.flags & res_metadata) { metadata[image_count++] = r; continue; }
        struct blob b = {.solid = -1, .at = r.at, .size = r.size, .where = r};
        memcpy(b.hash, t + 30, hash_size);
        blobs[blob_count++] = b;
    }
    // A solid file's place is counted through all the solids, as if they were one, and some of those are listed after it.
    for (struct blob *b = blobs; b < blobs + blob_count; b++) {
        if (!(b->where.flags & res_solid)) continue;
        b->size = b->where.packed;
        for (b->solid = 0; b->solid < solid_count && b->at >= solids[b->solid].start + solids[b->solid].size; b->solid++) {}
        if (b->solid == solid_count || b->size > solids[b->solid].start + solids[b->solid].size - b->at) die("%s has an unknown layout", path);
        b->at -= solids[b->solid].start;
    }
    qsort(blobs, blob_count, sizeof *blobs, by_hash);
    xml = need(calloc(info.packed / 2 + 1, 1));
    char *to = xml;
    for (uint64_t k = 2; k + 1 < info.packed; k += 2) if (!x[k + 1]) *to++ = x[k];
}

// The tree of an image.
struct node {
    uint8_t *raw; size_t raw_size;  // its entry, and those of its other streams
    struct node *first, *next;
    bool has_list;                  // of files in it, even if that's empty
};
static uint8_t *meta; static uint64_t meta_size;
static uint64_t round8(uint64_t n) { return (n + 7) & ~7ull; }

static struct node *read_list(uint64_t at, int depth) {
    struct node *first = NULL, **last = &first;
    if (depth > 200) die("the image is damaged");
    for (;;) {
        if (at + 8 > meta_size) die("the image is damaged");
        uint64_t size = get(meta + at, 8), from = at;
        if (size <= 8) return first;
        if (size < name_at || size > meta_size - at) die("the image is damaged");
        const uint8_t *e = meta + at;
        if (name_at + get(e + 100, 2) > size) die("the image is damaged");
        at += round8(size);
        for (int k = (int)get(e + 96, 2); k--;) {
            uint64_t n = at + 8 <= meta_size ? get(meta + at, 8) : 0;
            if (n < stream_name_at || n > meta_size - at) die("the image is damaged");
            at += round8(n);
        }
        if (at > meta_size) die("the image is damaged");
        struct node *v = need(calloc(1, sizeof *v));
        v->raw_size = at - from;
        v->raw = need(malloc(v->raw_size));
        memcpy(v->raw, e, v->raw_size);
        uint64_t list = get(e + 16, 8);
        if ((v->has_list = list != 0)) v->first = read_list(list, depth + 1);
        *last = v; last = &v->next;
    }
}

static uint64_t tree_at;  // where the image's files start, after its security descriptors
static struct node *open_image(int image) {
    if (image < 1 || image > image_count) die("the file has no image %d", image);
    struct res r = metadata[image - 1];
    meta = unpack_res(r); meta_size = r.size;
    if (meta_size < 8) die("the image is damaged");
    tree_at = round8(get(meta, 4) ? get(meta, 4) : 8);
    struct node *root = read_list(tree_at, 0);
    if (!root) die("the image is empty");
    return root;
}

static void each_hash(struct node *v, void (^use)(uint8_t *hash, bool named)) {
    use(v->raw + 64, false);
    uint8_t *s = v->raw + round8(get(v->raw, 8));
    for (int k = (int)get(v->raw + 96, 2); k--; s += round8(get(s, 8))) use(s + 16, get(s + 36, 2));
}
static void each_node(struct node *v, void (^use)(struct node *)) {
    for (; v; v = v->next) { use(v); each_node(v->first, use); }
}
static void want(struct node *root) {
    each_node(root, ^(struct node *v) {
        each_hash(v, ^(uint8_t *hash, bool named) {
            if (no_hash(hash)) return;
            struct blob *b = find(hash);
            if (!b) die("the file lacks part of the image");
            b->wanted = true;
        });
    });
}

static int by_place(const void *a, const void *b) {
    const struct blob *x = *(struct blob *const *)a, *y = *(struct blob *const *)b;
    return x->solid != y->solid ? (x->solid < y->solid ? -1 : 1) : x->at < y->at ? -1 : x->at > y->at;
}

// Unpacks all the wanted blobs, several chunks at a time, and gives their data in pieces, in no order.
static void unpack_wanted(void (^use)(struct blob *b, uint64_t at, const uint8_t *data, size_t size)) {
    struct blob **list = need(malloc((blob_count + 1) * sizeof *list));
    size_t count = 0;
    for (size_t k = 0; k < blob_count; k++) if (blobs[k].wanted && blobs[k].size) list[count++] = &blobs[k];
    qsort(list, count, sizeof *list, by_place);
    size_t next = 0;
    for (; next < count && list[next]->solid < 0; next++) {
        uint8_t *data = unpack_res(list[next]->where);
        use(list[next], 0, data, list[next]->size);
        free(data);
    }
    struct job { const struct solid *s; uint64_t chunk, in; size_t from; } *jobs = NULL;
    size_t job_count = 0;
    while (next < count) {
        const struct solid *s = &solids[list[next]->solid];
        size_t end = next;
        while (end < count && list[end]->solid == list[next]->solid) end++;
        uint64_t in = 0;
        jobs = need(realloc(jobs, (job_count + s->count) * sizeof *jobs));
        for (uint64_t c = 0; c < s->count; in += get(s->sizes + 4 * c, 4), c++) {
            uint64_t start = c * s->chunk;
            while (next < end && list[next]->at + list[next]->size <= start) next++;
            if (next < end && list[next]->at < start + s->chunk) jobs[job_count++] = (struct job){s, c, in, next};
        }
        next = end;
    }
    // shortcut: up to 8 chunks of 64 MiB in memory at once, fewer if Macs with 8 GB turn out to struggle
    dispatch_semaphore_t room = dispatch_semaphore_create(8);
    dispatch_apply(job_count, DISPATCH_APPLY_AUTO, ^(size_t k) {
        struct job j = jobs[k];
        const struct solid *s = j.s;
        uint64_t start = j.chunk * s->chunk, size = s->size - start < s->chunk ? s->size - start : s->chunk, packed = get(s->sizes + 4 * j.chunk, 4);
        if (j.in + packed > s->where.packed - 16 - 4 * s->count) die("the file is damaged");
        dispatch_semaphore_wait(room, DISPATCH_TIME_FOREVER);
        uint8_t *data = need(malloc(size));
        unpack(s->data + j.in, packed, data, size);
        for (size_t n = j.from; n < count && &solids[list[n]->solid] == s && list[n]->at < start + size; n++) {
            struct blob *b = list[n];
            uint64_t from = b->at > start ? b->at : start, to = b->at + b->size < start + size ? b->at + b->size : start + size;
            if (to > from) use(b, from - b->at, data + (from - start), to - from);
        }
        free(data);
        dispatch_semaphore_signal(room);
    });
    free(jobs); free(list);
}

static void write_at(int fd, const void *data, size_t size, uint64_t at) {
    for (const uint8_t *p = data; size;) {
        ssize_t n = pwrite(fd, p, size, at);
        if (n <= 0) die("can't write: %s", strerror(errno));
        p += n; size -= n; at += n;
    }
}

// Writes a resource in chunks, with a table of where each but the first starts. One that doesn't get smaller stays as it is.
static struct res write_packed(int fd, const uint8_t *data, uint64_t size, uint64_t at) {
    size_t count = (size + xpress_chunk - 1) / xpress_chunk;
    uint32_t *sizes = need(malloc(count * sizeof *sizes + 1));
    uint8_t *packed = need(malloc(count * xpress_chunk + 1));
    if (size > UINT32_MAX) die("a file in the image is too large");
    dispatch_apply(count, DISPATCH_APPLY_AUTO, ^(size_t k) {
        size_t from = k * xpress_chunk, n = size - from < xpress_chunk ? size - from : xpress_chunk;
        if (!(sizes[k] = (uint32_t)xpress_pack(data + from, n, packed + from))) memcpy(packed + from, data + from, sizes[k] = (uint32_t)n);
    });
    uint8_t *table = need(malloc(4 * count + 1));
    uint64_t done = 0, head = count ? 4 * (count - 1) : 0;
    for (size_t k = 0; k < count; k++) {
        if (k) put(table + 4 * (k - 1), done, 4);
        memmove(packed + done, packed + k * xpress_chunk, sizes[k]);
        done += sizes[k];
    }
    struct res r = {size, at, size, 0};
    if (head + done < size) {
        r.packed = head + done; r.flags = res_packed;
        write_at(fd, table, head, at);
        write_at(fd, packed, done, at + head);
    } else write_at(fd, data, size, at);
    free(table); free(packed); free(sizes);
    return r;
}

static void write_xml(int fd, uint64_t at, int image, uint64_t total, struct res *r) {
    char mark[40];
    snprintf(mark, sizeof mark, "<IMAGE INDEX=\"%d\">", image);
    char *from = strstr(xml, mark), *to = from ? strstr(from, "</IMAGE>") : NULL, *text;
    if (!to) die("the file doesn't describe image %d", image);
    from += strlen(mark);
    int n = asprintf(&text, "<WIM><TOTALBYTES>%llu</TOTALBYTES><IMAGE INDEX=\"1\">%.*s</IMAGE></WIM>", total, (int)(to - from), from);
    uint8_t *wide = need(calloc(n + 1, 2));
    wide[0] = 0xff; wide[1] = 0xfe;
    for (int k = 0; k < n; k++) wide[2 + 2 * k] = text[k];
    write_at(fd, wide, 2 + 2 * n, at);
    *r = (struct res){2 + 2 * n, at, 2 + 2 * n, 0};
    free(wide); free(text);
}

static uint8_t *read_host(const char *path, uint64_t *size) {
    int fd = open(path, O_RDONLY);
    struct stat s;
    if (fd < 0 || fstat(fd, &s)) die("%s: %s", path, strerror(errno));
    uint8_t *data = need(malloc(s.st_size + 1));
    if (read(fd, data, s.st_size) != s.st_size) die("can't read %s", path);
    close(fd);
    *size = s.st_size;
    return data;
}

static int compare_name(const struct node *v, const char *name, size_t n) {  // as Windows sorts them, for ASCII
    size_t m = get(v->raw + 100, 2) / 2;
    for (size_t k = 0; k < n && k < m; k++) {
        int a = (int)get(v->raw + name_at + 2 * k, 2), b = (uint8_t)name[k];
        if (a >= 'a' && a <= 'z') a -= 32;
        if (b >= 'a' && b <= 'z') b -= 32;
        if (a != b) return a < b ? -1 : 1;
    }
    return m < n ? -1 : m > n;
}

// The file or folder at `path` of the image, made if it isn't there.
static struct node *make_node(struct node *root, const char *path) {
    struct node *dir = root;
    for (;;) {
        path += strspn(path, "/");
        size_t n = strcspn(path, "/");
        if (!n) die("a file to add needs a name");
        bool is_dir = path[n] == '/';
        struct node *v = dir->first;  // all of them: they aren't quite in the order of compare_name
        while (v && compare_name(v, path, n)) v = v->next;
        if (!v) {
            struct node **at = &dir->first;
            while (*at && compare_name(*at, path, n) < 0) at = &(*at)->next;
            size_t size = round8(name_at + 2 * n + 2);
            v = need(calloc(1, sizeof *v));
            v->raw_size = size; v->raw = need(calloc(1, v->raw_size));
            memcpy(v->raw, dir->raw, name_at);  // the times and permissions of its folder
            memset(v->raw + 16, 0, 24); memset(v->raw + 64, 0, 38);
            put(v->raw, size, 8);
            put(v->raw + 8, is_dir ? attr_dir : 0x80, 4);
            put(v->raw + 100, 2 * n, 2);
            for (size_t k = 0; k < n; k++) v->raw[name_at + 2 * k] = path[k];
            v->has_list = is_dir;
            v->next = *at; *at = v;
        }
        if (!is_dir) {
            if (v->has_list) die("a folder is where the file %s should go", path);
            return v;
        }
        dir = v; path += n;
    }
}

static void add_file(struct node *root, const char *host, const char *path) {
    struct node *v = make_node(root, path);
    uint64_t size;
    uint8_t *data = read_host(host, &size), hash[hash_size] = {0};
    if (size) CC_SHA1(data, (CC_LONG)size, hash);
    free(data);
    if (get(v->raw + 96, 2)) {  // only its contents, not its other streams
        put(v->raw + 96, 0, 2);
        v->raw_size = round8(get(v->raw, 8));
    }
    memset(v->raw + 88, 0, 8);  // no longer one file under several names
    memcpy(v->raw + 64, hash, hash_size);
    if (!size || find(hash)) return;
    struct blob b = {.solid = -1, .size = size, .host = host};
    memcpy(b.hash, hash, hash_size);
    blobs[blob_count++] = b;
    qsort(blobs, blob_count, sizeof *blobs, by_hash);
}

static uint64_t list_size(const struct node *v) { uint64_t n = 8; for (; v; v = v->next) n += v->raw_size; return n; }
static void write_list(uint8_t *out, struct node *v, uint64_t at, uint64_t *end) {
    for (; v; v = v->next) {
        uint64_t list = 0;
        if (v->has_list) { list = *end; *end += list_size(v->first); }
        put(v->raw + 16, list, 8);
        memcpy(out + at, v->raw, v->raw_size);
        at += v->raw_size;
        if (list) write_list(out, v->first, list, end);
    }
}

static void boot(int image, const char *path, char **added, int added_count) {
    struct node *root = open_image(image);
    blobs = need(realloc(blobs, (blob_count + added_count + 1) * sizeof *blobs));
    for (int k = 0; k < added_count; k++) {
        char *to = strchr(added[k], '=');
        if (!to) die("a file to add is HOST=PATH");
        *to = 0;
        add_file(root, added[k], to + 1);
    }
    want(root);
    __block uint64_t size = tree_at + list_size(root);
    each_node(root, ^(struct node *v) { if (v->has_list) size += list_size(v->first); });
    uint8_t *tree = need(calloc(1, size));
    memcpy(tree, meta, tree_at);
    uint64_t end = tree_at + list_size(root);
    write_list(tree, root, tree_at, &end);
    struct res tree_res = {0};

    // All of it unpacked, in a file that's gone afterwards; then packed into the new one.
    char *scratch;
    asprintf(&scratch, "%s.unpacked", path);
    int loose = open(need(scratch), O_RDWR | O_CREAT | O_TRUNC, 0600), fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0644);
    if (loose < 0 || fd < 0) die("%s: %s", path, strerror(errno));
    unlink(scratch); free(scratch);
    uint64_t at = 0;
    size_t count = 0;
    for (size_t k = 0; k < blob_count; k++) if (blobs[k].wanted) { blobs[k].out = at; at += blobs[k].size; count++; }
    struct blob **list = need(malloc((count + 1) * sizeof *list));
    count = 0;
    for (size_t k = 0; k < blob_count; k++) {
        struct blob *b = &blobs[k];
        if (b->wanted) list[count++] = b;
        if (!b->wanted || !b->host) continue;
        uint64_t n;
        uint8_t *data = read_host(b->host, &n);
        if (n != b->size) die("%s changed", b->host);
        write_at(loose, data, n, b->out);
        free(data);
        b->wanted = false;  // done
    }
    unpack_wanted(^(struct blob *b, uint64_t from, const uint8_t *data, size_t n) { write_at(loose, data, n, b->out + from); });
    const uint8_t *data = mmap(NULL, at + 1, PROT_READ, MAP_SHARED, loose, 0);
    if (data == MAP_FAILED) die("can't check %s: %s", path, strerror(errno));
    dispatch_apply(count, DISPATCH_APPLY_AUTO, ^(size_t k) {
        uint8_t hash[hash_size];
        CC_SHA1(data + list[k]->out, (CC_LONG)list[k]->size, hash);
        if (memcmp(hash, list[k]->hash, hash_size)) die("a file in the image doesn't match its checksum");
    });

    uint64_t total = header_size;
    uint8_t *table = need(calloc(count + 1, entry_size)), *t = table;
    for (size_t k = 0; k <= count; k++, t += entry_size) {
        struct res r = k < count ? write_packed(fd, data + list[k]->out, list[k]->size, total) : write_packed(fd, tree, size, total);
        if (k == count) { r.flags |= res_metadata; tree_res = r; CC_SHA1(tree, (CC_LONG)size, t + 30); }
        else memcpy(t + 30, list[k]->hash, hash_size);
        total += r.packed;
        put_res(t, r);
        put(t + 24, 1, 2);
        put(t + 26, 1, 4);  // shortcut: one use each, count them if anything other than setup reads the file
    }
    struct res table_res = {(count + 1) * entry_size, total, (count + 1) * entry_size, 0}, xml_res;
    write_at(fd, table, table_res.packed, table_res.at);
    write_xml(fd, table_res.at + table_res.packed, image, total, &xml_res);
    uint8_t h[header_size] = "MSWIM";
    put(h + 8, header_size, 4); put(h + 12, 0x10d00, 4); put(h + 16, 0x20082, 4);  // XPRESS; links are relative
    put(h + 20, xpress_chunk, 4);
    arc4random_buf(h + 24, 16);
    put(h + 40, 1, 2); put(h + 42, 1, 2); put(h + 44, 1, 4);
    put_res(h + 48, table_res); put_res(h + 72, xml_res); put_res(h + 96, tree_res);
    put(h + 120, 1, 4);
    write_at(fd, h, header_size, 0);
    if (close(fd)) die("can't write %s: %s", path, strerror(errno));
    close(loose);
    printf("%s: %zu files' data, %llu bytes from %llu\n", path, count, xml_res.at + xml_res.packed, at);
}

// Writes files next to each other, so a name may not lead out of the folder.
static void extract_list(struct node *v, int dir, void (^found)(int dir, const char *name, uint8_t *hash)) {
    for (; v; v = v->next) {
        size_t n = get(v->raw + 100, 2) / 2;
        char name[1024];
        if (!n || n * 3 >= sizeof name) die("a file in the image has an impossible name");
        char *to = name;
        for (size_t k = 0; k < n; k++) {
            uint32_t c = (uint32_t)get(v->raw + name_at + 2 * k, 2);
            if (c >= 0xd800 && c < 0xe000) die("a file in the image has a name that can't be written yet");
            if (c < 0x80) *to++ = c;
            else if (c < 0x800) *to++ = 0xc0 | c >> 6, *to++ = 0x80 | (c & 63);
            else *to++ = 0xe0 | c >> 12, *to++ = 0x80 | (c >> 6 & 63), *to++ = 0x80 | (c & 63);
        }
        *to = 0;
        if (strchr(name, '/') || strlen(name) != (size_t)(to - name) || !strcmp(name, ".") || !strcmp(name, "..")) die("a file in the image has an impossible name");
        if (get(v->raw + 8, 4) & attr_link) continue;
        if (get(v->raw + 8, 4) & attr_dir) {
            if (mkdirat(dir, name, 0755) && errno != EEXIST) die("%s: %s", name, strerror(errno));
            int inner = openat(dir, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
            if (inner < 0) die("%s: %s", name, strerror(errno));
            extract_list(v->first, inner, found);
            close(inner);
            continue;
        }
        __block uint8_t *hash = NULL;
        each_hash(v, ^(uint8_t *h, bool named) { if (!named && !no_hash(h)) hash = h; });
        found(dir, name, hash);
    }
}

static void extract(int image, const char *path) {
    struct node *root = open_image(image);
    if (mkdir(path, 0755) && errno != EEXIST) die("%s: %s", path, strerror(errno));
    int dir = open(path, O_RDONLY | O_DIRECTORY);
    if (dir < 0) die("%s: %s", path, strerror(errno));
    // shortcut: all of it in memory, fine for the few hundred megabytes of setup's own files
    extract_list(root->first, dir, ^(int d, const char *name, uint8_t *hash) {
        if (!hash) return;
        struct blob *b = find(hash);
        if (!b) die("the file lacks part of the image");
        b->wanted = true;
    });
    uint8_t **data = need(calloc(blob_count + 1, sizeof *data));
    for (size_t k = 0; k < blob_count; k++) if (blobs[k].wanted) data[k] = need(malloc(blobs[k].size + 1));
    unpack_wanted(^(struct blob *b, uint64_t from, const uint8_t *p, size_t n) { memcpy(data[b - blobs] + from, p, n); });
    dispatch_apply(blob_count, DISPATCH_APPLY_AUTO, ^(size_t k) {
        uint8_t hash[hash_size];
        if (!data[k]) return;
        CC_SHA1(data[k], (CC_LONG)blobs[k].size, hash);
        if (memcmp(hash, blobs[k].hash, hash_size)) die("a file in the image doesn't match its checksum");
    });
    __block int count = 0;
    extract_list(root->first, dir, ^(int d, const char *name, uint8_t *hash) {
        int fd = openat(d, name, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0644);
        if (fd < 0) die("%s: %s", name, strerror(errno));
        struct blob *b = hash ? find(hash) : NULL;
        if (b) write_at(fd, data[b - blobs], b->size, 0);
        if (close(fd)) die("%s: %s", name, strerror(errno));
        count++;
    });
    printf("%s: %d files\n", path, count);
}

int main(int count, char **v) {
    if (count == 5 && !strcmp(v[1], "extract")) { open_wim(v[2]); extract(atoi(v[3]), v[4]); }
    else if (count >= 5 && !strcmp(v[1], "boot")) { open_wim(v[2]); boot(atoi(v[3]), v[4], v + 5, count - 5); }
    else die("usage: harbor-wim extract FILE IMAGE DIR | boot FILE IMAGE OUT [HOST=PATH]...");
    return 0;
}
