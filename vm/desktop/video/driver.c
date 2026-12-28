// Harbor's VA-API driver: gives Linux desktops' programs (Firefox, mpv, FFmpeg, GStreamer, OBS) the Mac's media engine.
// It writes the streams' headers again (headers.c), and harbor-desktop decodes, scales and encodes them (video.m).
//
// It talks through the virtual GPU, which browsers' sandboxes let their video processes use. Pictures are the memory
// Venus shares with the Mac: the Mac writes them there, and what draws them imports them, so nothing copies them in Linux.
// Each plane has memory of its own, because Venus only imports images that start where their memory does.
//
// Build: scripts/build-video-driver.sh. It needs no library but the C one, so one file works in every distribution.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <va/va_backend.h>
#include <va/va_backend_vpp.h>
#include <va/va_drmcommon.h>
#include <va/va_enc_h264.h>
#include <va/va_enc_hevc.h>
#include <drm/drm_fourcc.h>
#include <drm/virtgpu_drm.h>
#include "headers.h"
#include "protocol.h"

enum { venus = 4, page = 16384, jobs = 16, largest = 8192 };
#define COUNT(a) (sizeof(a) / sizeof *(a))
#define ROUND(v, to) (((v) + (to) - 1) / (to) * (to))

enum kind { CONFIG = 1, SURFACE, CONTEXT, BUFFER, IMAGE };

struct blob { uint32_t handle, resource; size_t size; void *at; };

struct surface;
// Memory for one picture's stream, on its way to the Mac or back.
struct job { struct blob blob; struct surface *surface, *source; bool busy; };  // `source`: what it scales

struct config { VAProfile profile; VAEntrypoint entrypoint; uint32_t format, rate_control; };
struct surface { struct blob plane[2]; unsigned width, height, pitch; bool ten_bit, failed; struct job *job; };
struct buffer { VABufferType type; size_t size; unsigned count; void *data; struct job job; VACodedBufferSegment coded; };
struct image { VAImage image; };

struct context {
    struct config config;
    enum video_codec codec;
    unsigned width, height, session, next;
    struct job jobs[jobs];
    struct surface *target;
    VASurfaceID target_id;
    // The picture that's being put together.
    struct bytes picture;
    bool failed;
    union { VAPictureParameterBufferH264 h264; VAPictureParameterBufferHEVC hevc; VADecPictureParameterBufferVP9 vp9; VADecPictureParameterBufferAV1 av1; } p;
    union { VAIQMatrixBufferH264 h264; VAIQMatrixBufferHEVC hevc; } matrix;
    bool has_matrix;
    struct bytes slices;  // parameters of those whose data hasn't come yet
    size_t slice_size;
    unsigned pps, tiles;
    int defaults[2];
    struct av1_slots slots;
    // An AV1 picture that the decoder hasn't kept, as it wasn't known yet which other could go.
    struct { bool any; VADecPictureParameterBufferAV1 p; struct bytes tiles; } unkept;
    // Encoding.
    struct video_command encode;
    VABufferID coded;
    int qp;
};

struct object { enum kind kind; void *it; };

struct driver {
    int fd;
    unsigned codecs, sessions, count;
    struct object *objects;
    pthread_mutex_t lock;
};

#define DRIVER struct driver *d = ctx->pDriverData
#define LOCKED __attribute__((cleanup(unlock))) pthread_mutex_t *locked = &d->lock; pthread_mutex_lock(locked)
static void unlock(pthread_mutex_t **m) { pthread_mutex_unlock(*m); }

// MARK: Objects

static void *find(struct driver *d, enum kind kind, uint32_t id) {
    const uint32_t k = id & 0xffffff;
    return id >> 24 == kind && k < d->count && d->objects[k].kind == kind ? d->objects[k].it : NULL;
}

static void *make(struct driver *d, enum kind kind, size_t size, uint32_t *id) {
    unsigned k = 0;
    while (k < d->count && d->objects[k].kind) k++;
    if (k == d->count) {
        struct object *more = realloc(d->objects, (k * 2 + 64) * sizeof *more);
        if (!more) return NULL;
        memset(more + k, 0, (k + 64) * sizeof *more);
        d->objects = more;
        d->count = k * 2 + 64;
    }
    void *it = calloc(1, size);
    if (!it) return NULL;
    d->objects[k] = (struct object){kind, it};
    *id = (uint32_t)kind << 24 | k;
    return it;
}

static void drop(struct driver *d, uint32_t id) {
    struct object *o = &d->objects[id & 0xffffff];
    free(o->it);
    *o = (struct object){0};
}

// MARK: The Mac

static int ask(int fd, unsigned long request, void *arg) {
    int r;
    do r = ioctl(fd, request, arg); while (r < 0 && (errno == EINTR || errno == EAGAIN));
    return r;
}

static bool blob_make(struct driver *d, struct blob *b, size_t size) {
    struct drm_virtgpu_resource_create_blob c = {.blob_mem = VIRTGPU_BLOB_MEM_HOST3D, .blob_flags = VIRTGPU_BLOB_FLAG_USE_MAPPABLE, .size = ROUND(size, page)};
    if (ask(d->fd, DRM_IOCTL_VIRTGPU_RESOURCE_CREATE_BLOB, &c)) return false;
    *b = (struct blob){c.bo_handle, c.res_handle, c.size, NULL};
    return true;
}

static void *blob_map(struct driver *d, struct blob *b) {
    if (b->at) return b->at;
    struct drm_virtgpu_map m = {.handle = b->handle};
    if (ask(d->fd, DRM_IOCTL_VIRTGPU_MAP, &m)) return NULL;
    void *at = mmap(NULL, b->size, PROT_READ | PROT_WRITE, MAP_SHARED, d->fd, m.offset);
    return b->at = at == MAP_FAILED ? NULL : at;
}

static void blob_free(struct driver *d, struct blob *b) {
    if (b->at) munmap(b->at, b->size);
    if (b->handle) ask(d->fd, DRM_IOCTL_GEM_CLOSE, &(struct drm_gem_close){.handle = b->handle});
    *b = (struct blob){0};
}

static bool tell(struct driver *d, const struct video_command *c, const struct blob *const *blobs, unsigned count) {
    struct { char magic[8]; uint32_t words[6 + sizeof *c / 4]; } m = {.magic = "HARBORV1"};
    m.words[0] = count;
    for (unsigned k = 0; k < count; k++) m.words[1 + k] = blobs[k]->resource;
    memcpy(m.words + 1 + count, c, sizeof *c);
    struct drm_virtgpu_execbuffer e = {.size = 8 + 4 + count * 4 + sizeof *c, .command = (uintptr_t)&m};
    return !ask(d->fd, DRM_IOCTL_VIRTGPU_EXECBUFFER, &e);
}

static struct video_job *shared(const struct job *j) { return j->blob.at; }

// Waits for the Mac. shortcut: looks at the memory now and then, and other calls wait meanwhile; a fence that completes
// with the picture would spare that, if it ever shows.
static bool finish(struct job *j) {
    if (!j->busy) return shared(j) && shared(j)->state == VIDEO_DONE;
    _Atomic uint32_t *state = (_Atomic uint32_t *)&shared(j)->state;
    for (int k = 0; k < 10000 && atomic_load_explicit(state, memory_order_acquire) == VIDEO_PENDING; k++) usleep(k < 40 ? 50 : 500);
    const bool ok = atomic_load_explicit(state, memory_order_acquire) == VIDEO_DONE;
    j->busy = false;
    if (j->surface) {
        j->surface->failed = !ok;
        j->surface->job = NULL;
        j->surface = NULL;
    }
    if (j->source) j->source->job = NULL, j->source = NULL;
    return ok;
}

static void job_free(struct driver *d, struct job *j) {
    if (j->blob.handle) finish(j);
    blob_free(d, &j->blob);
}

static bool start(struct driver *d, struct job *j, struct surface *s, struct surface *source, const struct video_command *c) {
    if (s->job) finish(s->job);
    if (source && source->job) finish(source->job);
    shared(j)->size = 0;
    atomic_store_explicit((_Atomic uint32_t *)&shared(j)->state, VIDEO_PENDING, memory_order_release);
    if (!tell(d, c, (const struct blob *[]){&j->blob, &s->plane[0], &s->plane[1], source ? &source->plane[0] : NULL, source ? &source->plane[1] : NULL}, source ? 5 : 3)) {
        shared(j)->state = VIDEO_FAILED;
        s->failed = true;
        return false;
    }
    j->busy = true;
    j->surface = s;
    s->job = j;
    if ((j->source = source)) source->job = j;
    return true;
}

// MARK: What it can do

static const struct { VAProfile profile; enum video_codec codec; int idc; bool encodes; uint32_t formats; } profiles[] = {
    {VAProfileH264ConstrainedBaseline, VIDEO_H264, 66, true, VA_RT_FORMAT_YUV420},
    {VAProfileH264Main, VIDEO_H264, 77, true, VA_RT_FORMAT_YUV420},
    {VAProfileH264High, VIDEO_H264, 100, true, VA_RT_FORMAT_YUV420},
    {VAProfileHEVCMain, VIDEO_HEVC, 1, true, VA_RT_FORMAT_YUV420},
    {VAProfileHEVCMain10, VIDEO_HEVC, 2, true, VA_RT_FORMAT_YUV420_10},
    {VAProfileVP9Profile0, VIDEO_VP9, 0, false, VA_RT_FORMAT_YUV420},
    {VAProfileVP9Profile2, VIDEO_VP9, 2, false, VA_RT_FORMAT_YUV420_10},
    {VAProfileAV1Profile0, VIDEO_AV1, 0, false, VA_RT_FORMAT_YUV420 | VA_RT_FORMAT_YUV420_10},
    {VAProfileNone, VIDEO_NONE, 0, false, VA_RT_FORMAT_YUV420 | VA_RT_FORMAT_YUV420_10},  // scaling
};

static int profile_of(const struct driver *d, VAProfile p) {
    for (unsigned k = 0; k < COUNT(profiles); k++) if (profiles[k].profile == p && d->codecs >> profiles[k].codec & 1) return k;
    return -1;
}

static VAStatus query_profiles(VADriverContextP ctx, VAProfile *list, int *count) {
    DRIVER;
    *count = 0;
    for (unsigned k = 0; k < COUNT(profiles); k++) if (profile_of(d, profiles[k].profile) >= 0) list[(*count)++] = profiles[k].profile;
    return VA_STATUS_SUCCESS;
}

static VAStatus query_entrypoints(VADriverContextP ctx, VAProfile profile, VAEntrypoint *list, int *count) {
    DRIVER;
    const int k = profile_of(d, profile);
    if (k < 0) return VA_STATUS_ERROR_UNSUPPORTED_PROFILE;
    list[0] = profile == VAProfileNone ? VAEntrypointVideoProc : VAEntrypointVLD;
    list[1] = VAEntrypointEncSlice;
    *count = profiles[k].encodes ? 2 : 1;
    return VA_STATUS_SUCCESS;
}

static VAStatus check_config(const struct driver *d, VAProfile profile, VAEntrypoint e) {
    const int k = profile_of(d, profile);
    if (k < 0) return VA_STATUS_ERROR_UNSUPPORTED_PROFILE;
    return e == (profile == VAProfileNone ? VAEntrypointVideoProc : VAEntrypointVLD) || (e == VAEntrypointEncSlice && profiles[k].encodes) ? VA_STATUS_SUCCESS : VA_STATUS_ERROR_UNSUPPORTED_ENTRYPOINT;
}

static uint32_t attribute(const struct driver *d, VAProfile profile, VAEntrypoint e, VAConfigAttribType type) {
    const int k = profile_of(d, profile);
    switch (type) {
    case VAConfigAttribRTFormat: return profiles[k].formats;
    case VAConfigAttribMaxPictureWidth:
    case VAConfigAttribMaxPictureHeight: return e != VAEntrypointVLD && profiles[k].codec == VIDEO_H264 ? 4096 : largest;
    case VAConfigAttribDecSliceMode: return e == VAEntrypointVLD ? VA_DEC_SLICE_MODE_NORMAL : VA_ATTRIB_NOT_SUPPORTED;
    default: break;
    }
    if (e != VAEntrypointEncSlice) return VA_ATTRIB_NOT_SUPPORTED;
    switch (type) {
    case VAConfigAttribRateControl: return VA_RC_CQP | VA_RC_CBR | VA_RC_VBR;
    // VideoToolbox writes the headers, and predicts pictures from the one before.
    case VAConfigAttribEncPackedHeaders: return VA_ENC_PACKED_HEADER_NONE;
    case VAConfigAttribEncMaxRefFrames:
    case VAConfigAttribEncMaxSlices: return 1;
    default: return VA_ATTRIB_NOT_SUPPORTED;
    }
}

static VAStatus get_config_attributes(VADriverContextP ctx, VAProfile profile, VAEntrypoint e, VAConfigAttrib *list, int count) {
    DRIVER;
    const VAStatus err = check_config(d, profile, e);
    for (int k = 0; !err && k < count; k++) list[k].value = attribute(d, profile, e, list[k].type);
    return err;
}

static VAStatus create_config(VADriverContextP ctx, VAProfile profile, VAEntrypoint e, VAConfigAttrib *list, int count, VAConfigID *id) {
    DRIVER;
    LOCKED;
    const VAStatus err = check_config(d, profile, e);
    if (err) return err;
    struct config made = {profile, e, attribute(d, profile, e, VAConfigAttribRTFormat), VA_RC_CQP};
    for (int k = 0; k < count; k++) {
        if (list[k].type == VAConfigAttribRTFormat) {
            if (!(made.format & list[k].value)) return VA_STATUS_ERROR_UNSUPPORTED_RT_FORMAT;
            made.format &= list[k].value;
        }
        if (list[k].type == VAConfigAttribRateControl && e != VAEntrypointVLD) made.rate_control = list[k].value;
    }
    struct config *c = make(d, CONFIG, sizeof *c, id);
    if (!c) return VA_STATUS_ERROR_ALLOCATION_FAILED;
    *c = made;
    return VA_STATUS_SUCCESS;
}

static VAStatus destroy_config(VADriverContextP ctx, VAConfigID id) {
    DRIVER;
    LOCKED;
    if (!find(d, CONFIG, id)) return VA_STATUS_ERROR_INVALID_CONFIG;
    drop(d, id);
    return VA_STATUS_SUCCESS;
}

static VAStatus query_config_attributes(VADriverContextP ctx, VAConfigID id, VAProfile *profile, VAEntrypoint *e, VAConfigAttrib *list, int *count) {
    DRIVER;
    LOCKED;
    const struct config *c = find(d, CONFIG, id);
    if (!c) return VA_STATUS_ERROR_INVALID_CONFIG;
    *profile = c->profile;
    *e = c->entrypoint;
    list[0] = (VAConfigAttrib){VAConfigAttribRTFormat, c->format};
    *count = 1;
    return VA_STATUS_SUCCESS;
}

// MARK: Surfaces

static void surface_free(struct driver *d, struct surface *s) {
    if (s->job) finish(s->job);
    blob_free(d, &s->plane[0]);
    blob_free(d, &s->plane[1]);
}

static VAStatus destroy_surfaces(VADriverContextP ctx, VASurfaceID *list, int count) {
    DRIVER;
    LOCKED;
    for (int k = 0; k < count; k++) {
        struct surface *s = find(d, SURFACE, list[k]);
        if (!s) return VA_STATUS_ERROR_INVALID_SURFACE;
        for (unsigned n = 0; n < d->count; n++) {
            struct context *c = d->objects[n].kind == CONTEXT ? d->objects[n].it : NULL;
            if (c && c->target == s) c->target = NULL;
            // Another one may get its number.
            for (int slot = 0; c && slot < 8; slot++) if (c->slots.surface[slot] == list[k]) c->slots.surface[slot] = VA_INVALID_SURFACE;
        }
        surface_free(d, s);
        drop(d, list[k]);
    }
    return VA_STATUS_SUCCESS;
}

static VAStatus create_surfaces2(VADriverContextP ctx, unsigned format, unsigned width, unsigned height, VASurfaceID *list, unsigned count, VASurfaceAttrib *attributes, unsigned attribute_count) {
    DRIVER;
    bool ten_bit = format == VA_RT_FORMAT_YUV420_10;
    if (format != VA_RT_FORMAT_YUV420 && !ten_bit) return VA_STATUS_ERROR_UNSUPPORTED_RT_FORMAT;
    if (!width || !height || width > largest || height > largest) return VA_STATUS_ERROR_RESOLUTION_NOT_SUPPORTED;
    for (unsigned k = 0; k < attribute_count; k++) {
        if (!(attributes[k].flags & VA_SURFACE_ATTRIB_SETTABLE)) continue;
        if (attributes[k].type == VASurfaceAttribPixelFormat) {
            const int f = attributes[k].value.value.i;
            if (f != VA_FOURCC_NV12 && f != VA_FOURCC_P010) return VA_STATUS_ERROR_INVALID_IMAGE_FORMAT;
            ten_bit = f == VA_FOURCC_P010;
        }
        // shortcut: programs can't bring memory of their own; those that would copy it, or show the picture from here
        if (attributes[k].type == VASurfaceAttribMemoryType && attributes[k].value.value.i != VA_SURFACE_ATTRIB_MEM_TYPE_VA) return VA_STATUS_ERROR_UNSUPPORTED_MEMORY_TYPE;
    }
    for (unsigned k = 0; k < count; k++) {
        pthread_mutex_lock(&d->lock);
        struct surface *s = make(d, SURFACE, sizeof *s, &list[k]);
        bool ok = s;
        if (s) {
            *s = (struct surface){.width = width, .height = height, .pitch = ROUND(width * (ten_bit ? 2 : 1), 256), .ten_bit = ten_bit};
            const size_t rows = ROUND(height, 16);
            ok = blob_make(d, &s->plane[0], s->pitch * rows) && blob_make(d, &s->plane[1], s->pitch * rows / 2);
        }
        pthread_mutex_unlock(&d->lock);
        if (!ok) {
            destroy_surfaces(ctx, list, s ? k + 1 : k);
            return VA_STATUS_ERROR_ALLOCATION_FAILED;
        }
    }
    return VA_STATUS_SUCCESS;
}

static VAStatus create_surfaces(VADriverContextP ctx, int width, int height, int format, int count, VASurfaceID *list) {
    return create_surfaces2(ctx, format, width, height, list, count, NULL, 0);
}

static VAStatus query_surface_attributes(VADriverContextP ctx, VAConfigID id, VASurfaceAttrib *list, unsigned *count) {
    DRIVER;
    LOCKED;
    const struct config *c = find(d, CONFIG, id);
    if (!c) return VA_STATUS_ERROR_INVALID_CONFIG;
    VASurfaceAttrib all[8];
    unsigned n = 0;
#define SAY(what, how, v) all[n++] = (VASurfaceAttrib){.type = what, .flags = how, .value = {.type = VAGenericValueTypeInteger, .value.i = v}}
    if (c->format & VA_RT_FORMAT_YUV420) SAY(VASurfaceAttribPixelFormat, VA_SURFACE_ATTRIB_GETTABLE | VA_SURFACE_ATTRIB_SETTABLE, VA_FOURCC_NV12);
    if (c->format & VA_RT_FORMAT_YUV420_10) SAY(VASurfaceAttribPixelFormat, VA_SURFACE_ATTRIB_GETTABLE | VA_SURFACE_ATTRIB_SETTABLE, VA_FOURCC_P010);
    SAY(VASurfaceAttribMinWidth, VA_SURFACE_ATTRIB_GETTABLE, 16);
    SAY(VASurfaceAttribMinHeight, VA_SURFACE_ATTRIB_GETTABLE, 16);
    SAY(VASurfaceAttribMaxWidth, VA_SURFACE_ATTRIB_GETTABLE, attribute(d, c->profile, c->entrypoint, VAConfigAttribMaxPictureWidth));
    SAY(VASurfaceAttribMaxHeight, VA_SURFACE_ATTRIB_GETTABLE, attribute(d, c->profile, c->entrypoint, VAConfigAttribMaxPictureHeight));
    SAY(VASurfaceAttribMemoryType, VA_SURFACE_ATTRIB_GETTABLE | VA_SURFACE_ATTRIB_SETTABLE, VA_SURFACE_ATTRIB_MEM_TYPE_VA);
#undef SAY
    const unsigned room = *count;
    *count = n;
    if (!list) return VA_STATUS_SUCCESS;
    if (room < n) return VA_STATUS_ERROR_MAX_NUM_EXCEEDED;
    memcpy(list, all, n * sizeof *all);
    return VA_STATUS_SUCCESS;
}

static VAStatus sync_surface(VADriverContextP ctx, VASurfaceID id) {
    DRIVER;
    LOCKED;
    struct surface *s = find(d, SURFACE, id);
    if (!s) return VA_STATUS_ERROR_INVALID_SURFACE;
    if (s->job) finish(s->job);
    return s->failed ? VA_STATUS_ERROR_DECODING_ERROR : VA_STATUS_SUCCESS;
}

static VAStatus sync_surface2(VADriverContextP ctx, VASurfaceID id, uint64_t timeout) { return sync_surface(ctx, id); }

static VAStatus query_surface_status(VADriverContextP ctx, VASurfaceID id, VASurfaceStatus *status) {
    DRIVER;
    LOCKED;
    const struct surface *s = find(d, SURFACE, id);
    if (!s) return VA_STATUS_ERROR_INVALID_SURFACE;
    *status = s->job && shared(s->job)->state == VIDEO_PENDING ? VASurfaceRendering : VASurfaceReady;
    return VA_STATUS_SUCCESS;
}

static VAStatus query_surface_error(VADriverContextP ctx, VASurfaceID id, VAStatus status, void **info) {
    static VASurfaceDecodeMBErrors none = {.status = -1};
    *info = &none;
    return VA_STATUS_SUCCESS;
}

static VAStatus export_surface(VADriverContextP ctx, VASurfaceID id, uint32_t type, uint32_t flags, void *descriptor) {
    DRIVER;
    LOCKED;
    const struct surface *s = find(d, SURFACE, id);
    if (!s) return VA_STATUS_ERROR_INVALID_SURFACE;
    if (type != VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2) return VA_STATUS_ERROR_UNSUPPORTED_MEMORY_TYPE;
    VADRMPRIMESurfaceDescriptor *out = descriptor;
    *out = (VADRMPRIMESurfaceDescriptor){.fourcc = s->ten_bit ? VA_FOURCC_P010 : VA_FOURCC_NV12, .width = s->width, .height = s->height, .num_objects = 2};
    for (int p = 0; p < 2; p++) {
        struct drm_prime_handle h = {.handle = s->plane[p].handle, .flags = DRM_CLOEXEC | DRM_RDWR};
        if (ask(d->fd, DRM_IOCTL_PRIME_HANDLE_TO_FD, &h)) {
            if (p) close(out->objects[0].fd);
            return VA_STATUS_ERROR_OPERATION_FAILED;
        }
        out->objects[p].fd = h.fd;
        out->objects[p].size = s->plane[p].size;
        out->objects[p].drm_format_modifier = DRM_FORMAT_MOD_LINEAR;
    }
    if (flags & VA_EXPORT_SURFACE_COMPOSED_LAYERS) {
        out->num_layers = 1;
        out->layers[0].drm_format = s->ten_bit ? DRM_FORMAT_P010 : DRM_FORMAT_NV12;
        out->layers[0].num_planes = 2;
        out->layers[0].object_index[1] = 1;
        out->layers[0].pitch[0] = out->layers[0].pitch[1] = s->pitch;
        return VA_STATUS_SUCCESS;
    }
    out->num_layers = 2;
    for (int p = 0; p < 2; p++) {
        out->layers[p].drm_format = p ? (s->ten_bit ? DRM_FORMAT_GR1616 : DRM_FORMAT_GR88) : (s->ten_bit ? DRM_FORMAT_R16 : DRM_FORMAT_R8);
        out->layers[p].num_planes = 1;
        out->layers[p].object_index[0] = p;
        out->layers[p].pitch[0] = s->pitch;
    }
    return VA_STATUS_SUCCESS;
}

// MARK: Images: copies of surfaces for programs that want the pixels

static const VAImageFormat formats[] = {{.fourcc = VA_FOURCC_NV12, .byte_order = VA_LSB_FIRST, .bits_per_pixel = 12}, {.fourcc = VA_FOURCC_P010, .byte_order = VA_LSB_FIRST, .bits_per_pixel = 24}};

static VAStatus query_image_formats(VADriverContextP ctx, VAImageFormat *list, int *count) {
    memcpy(list, formats, sizeof formats);
    *count = COUNT(formats);
    return VA_STATUS_SUCCESS;
}

static VAStatus create_image(VADriverContextP ctx, VAImageFormat *format, int width, int height, VAImage *out) {
    DRIVER;
    LOCKED;
    if (format->fourcc != VA_FOURCC_NV12 && format->fourcc != VA_FOURCC_P010) return VA_STATUS_ERROR_INVALID_IMAGE_FORMAT;
    if (width <= 0 || height <= 0 || width > largest || height > largest) return VA_STATUS_ERROR_RESOLUTION_NOT_SUPPORTED;
    const unsigned pitch = ROUND(width * (format->fourcc == VA_FOURCC_P010 ? 2 : 1), 64), rows = ROUND(height, 2);
    VAImageID id;
    VABufferID buffer;
    struct image *i = make(d, IMAGE, sizeof *i, &id);
    struct buffer *b = i ? make(d, BUFFER, sizeof *b, &buffer) : NULL;
    if (b) b->data = malloc((size_t)pitch * rows * 3 / 2);
    if (!b || !b->data) {
        if (b) drop(d, buffer);
        if (i) drop(d, id);
        return VA_STATUS_ERROR_ALLOCATION_FAILED;
    }
    b->type = VAImageBufferType;
    b->size = (size_t)pitch * rows * 3 / 2;
    b->count = 1;
    i->image = (VAImage){.image_id = id, .format = *format, .buf = buffer, .width = width, .height = height, .data_size = b->size, .num_planes = 2, .pitches = {pitch, pitch}, .offsets = {0, pitch * rows}};
    *out = i->image;
    return VA_STATUS_SUCCESS;
}

static VAStatus destroy_image(VADriverContextP ctx, VAImageID id) {
    DRIVER;
    LOCKED;
    const struct image *i = find(d, IMAGE, id);
    if (!i) return VA_STATUS_ERROR_INVALID_IMAGE;
    struct buffer *b = find(d, BUFFER, i->image.buf);
    if (b) {
        free(b->data);
        drop(d, i->image.buf);
    }
    drop(d, id);
    return VA_STATUS_SUCCESS;
}

static VAStatus copy_image(struct driver *d, VASurfaceID surface, VAImageID image, unsigned sx, unsigned sy, unsigned ix, unsigned iy, unsigned width, unsigned height, bool to_image) {
    struct surface *s = find(d, SURFACE, surface);
    const struct image *i = find(d, IMAGE, image);
    const struct buffer *b = i ? find(d, BUFFER, i->image.buf) : NULL;
    if (!s) return VA_STATUS_ERROR_INVALID_SURFACE;
    if (!b) return VA_STATUS_ERROR_INVALID_IMAGE;
    if ((i->image.format.fourcc == VA_FOURCC_P010) != s->ten_bit) return VA_STATUS_ERROR_INVALID_IMAGE_FORMAT;
    if (width > largest || height > largest || sx > s->width || width > s->width - sx || sy > s->height || height > s->height - sy ||
        ix > i->image.width || width > i->image.width - ix || iy > i->image.height || height > i->image.height - iy) return VA_STATUS_ERROR_INVALID_PARAMETER;
    if (s->job) finish(s->job);
    const unsigned size = s->ten_bit ? 2 : 1;
    for (int p = 0; p < 2; p++) {
        uint8_t *at = blob_map(d, &s->plane[p]);
        if (!at) return VA_STATUS_ERROR_OPERATION_FAILED;
        const unsigned half = p ? 2 : 1;
        const size_t row = (p ? ROUND(width, 2) : width) * size;
        for (unsigned y = 0; y < (height + half - 1) / half; y++) {
            uint8_t *mine = at + (size_t)(sy / half + y) * s->pitch + sx / half * half * size;
            uint8_t *theirs = (uint8_t *)b->data + i->image.offsets[p] + (size_t)(iy / half + y) * i->image.pitches[p] + ix / half * half * size;
            if (to_image) memcpy(theirs, mine, row);
            else memcpy(mine, theirs, row);
        }
    }
    if (!to_image) s->failed = false;
    return to_image && s->failed ? VA_STATUS_ERROR_DECODING_ERROR : VA_STATUS_SUCCESS;
}

static VAStatus get_image(VADriverContextP ctx, VASurfaceID surface, int x, int y, unsigned width, unsigned height, VAImageID image) {
    DRIVER;
    LOCKED;
    return copy_image(d, surface, image, x, y, 0, 0, width, height, true);
}

static VAStatus put_image(VADriverContextP ctx, VASurfaceID surface, VAImageID image, int ix, int iy, unsigned iw, unsigned ih, int sx, int sy, unsigned sw, unsigned sh) {
    DRIVER;
    LOCKED;
    if (iw != sw || ih != sh) return VA_STATUS_ERROR_UNIMPLEMENTED;  // it doesn't scale
    return copy_image(d, surface, image, sx, sy, ix, iy, iw, ih, false);
}

// MARK: Buffers

static VAStatus create_buffer(VADriverContextP ctx, VAContextID context, VABufferType type, unsigned size, unsigned count, void *data, VABufferID *id) {
    DRIVER;
    LOCKED;
    struct buffer *b = make(d, BUFFER, sizeof *b, id);
    if (!b) return VA_STATUS_ERROR_ALLOCATION_FAILED;
    b->type = type;
    b->size = size;
    b->count = count;
    bool ok = !__builtin_mul_overflow((size_t)size, count, &(size_t){0});
    if (ok && type == VAEncCodedBufferType) {
        ok = blob_make(d, &b->job.blob, size + sizeof(struct video_job)) && blob_map(d, &b->job.blob);
        if (!ok) blob_free(d, &b->job.blob);
    } else if (ok) {
        ok = (b->data = calloc(count ? count : 1, size ? size : 1));
        if (ok && data) memcpy(b->data, data, (size_t)size * count);
    }
    if (!ok) drop(d, *id);
    return ok ? VA_STATUS_SUCCESS : VA_STATUS_ERROR_ALLOCATION_FAILED;
}

static VAStatus set_buffer_count(VADriverContextP ctx, VABufferID id, unsigned count) {
    DRIVER;
    LOCKED;
    struct buffer *b = find(d, BUFFER, id);
    if (!b) return VA_STATUS_ERROR_INVALID_BUFFER;
    if (count > b->count) return VA_STATUS_ERROR_INVALID_PARAMETER;
    b->count = count;
    return VA_STATUS_SUCCESS;
}

static VAStatus map_buffer(VADriverContextP ctx, VABufferID id, void **at) {
    DRIVER;
    LOCKED;
    struct buffer *b = find(d, BUFFER, id);
    if (!b) return VA_STATUS_ERROR_INVALID_BUFFER;
    *at = b->data;
    if (b->type != VAEncCodedBufferType) return VA_STATUS_SUCCESS;
    if (!finish(&b->job)) return VA_STATUS_ERROR_ENCODING_ERROR;
    b->coded = (VACodedBufferSegment){.size = shared(&b->job)->size, .buf = shared(&b->job)->data};
    *at = &b->coded;
    return VA_STATUS_SUCCESS;
}

static VAStatus unmap_buffer(VADriverContextP ctx, VABufferID id) { return VA_STATUS_SUCCESS; }

static VAStatus sync_buffer(VADriverContextP ctx, VABufferID id, uint64_t timeout) {
    DRIVER;
    LOCKED;
    struct buffer *b = find(d, BUFFER, id);
    if (!b) return VA_STATUS_ERROR_INVALID_BUFFER;
    return b->type != VAEncCodedBufferType || finish(&b->job) ? VA_STATUS_SUCCESS : VA_STATUS_ERROR_ENCODING_ERROR;
}

static VAStatus destroy_buffer(VADriverContextP ctx, VABufferID id) {
    DRIVER;
    LOCKED;
    struct buffer *b = find(d, BUFFER, id);
    if (!b) return VA_STATUS_ERROR_INVALID_BUFFER;
    job_free(d, &b->job);
    free(b->data);
    drop(d, id);
    return VA_STATUS_SUCCESS;
}

static VAStatus buffer_info(VADriverContextP ctx, VABufferID id, VABufferType *type, unsigned *size, unsigned *count) {
    DRIVER;
    LOCKED;
    const struct buffer *b = find(d, BUFFER, id);
    if (!b) return VA_STATUS_ERROR_INVALID_BUFFER;
    *type = b->type;
    *size = b->size;
    *count = b->count;
    return VA_STATUS_SUCCESS;
}

// MARK: Pictures

static VAStatus create_context(VADriverContextP ctx, VAConfigID config, int width, int height, int flag, VASurfaceID *targets, int count, VAContextID *id) {
    DRIVER;
    LOCKED;
    const struct config *made_for = find(d, CONFIG, config);
    if (!made_for) return VA_STATUS_ERROR_INVALID_CONFIG;
    struct context *c = make(d, CONTEXT, sizeof *c, id);
    if (!c) return VA_STATUS_ERROR_ALLOCATION_FAILED;
    c->config = *made_for;
    c->width = width;
    c->height = height;
    c->session = ++d->sessions;
    c->qp = 26;
    c->codec = c->encode.codec = profiles[profile_of(d, made_for->profile)].codec;
    for (int k = 0; k < 8; k++) c->slots.surface[k] = VA_INVALID_SURFACE;
    return VA_STATUS_SUCCESS;
}

static void context_free(struct driver *d, struct context *c) {
    for (int k = 0; k < jobs; k++) job_free(d, &c->jobs[k]);
    tell(d, &(struct video_command){.op = VIDEO_CLOSE, .session = c->session}, NULL, 0);
    free(c->picture.at);
    free(c->slices.at);
    free(c->unkept.tiles.at);
}

static VAStatus destroy_context(VADriverContextP ctx, VAContextID id) {
    DRIVER;
    LOCKED;
    struct context *c = find(d, CONTEXT, id);
    if (!c) return VA_STATUS_ERROR_INVALID_CONTEXT;
    context_free(d, c);
    drop(d, id);
    return VA_STATUS_SUCCESS;
}

static VAStatus begin_picture(VADriverContextP ctx, VAContextID id, VASurfaceID target) {
    DRIVER;
    LOCKED;
    struct context *c = find(d, CONTEXT, id);
    struct surface *s = find(d, SURFACE, target);
    if (!c) return VA_STATUS_ERROR_INVALID_CONTEXT;
    if (!s) return VA_STATUS_ERROR_INVALID_SURFACE;
    c->target = s;
    c->target_id = target;
    c->picture.size = c->slices.size = 0;
    c->picture.failed = c->slices.failed = c->failed = c->has_matrix = false;
    c->tiles = 0;
    c->coded = VA_INVALID_ID;
    return VA_STATUS_SUCCESS;
}

static bool add_slice(struct context *c, enum video_codec codec, const void *parameters, const uint8_t *data, size_t size) {
    const VASliceParameterBufferBase *base = parameters;
    if (base->slice_data_flag != VA_SLICE_DATA_FLAG_ALL || base->slice_data_offset > size || base->slice_data_size > size - base->slice_data_offset || !base->slice_data_size) return false;
    data += base->slice_data_offset;
    size = base->slice_data_size;
    switch (codec) {
    case VIDEO_H264:
        if (!h264_slice(data, size, &c->p.h264, parameters, &c->pps, c->defaults)) return false;
        add_nal(&c->picture, data, size);
        return true;
    case VIDEO_HEVC: return hevc_slice(&c->picture, data, size, &c->p.hevc, parameters, &c->pps);
    case VIDEO_VP9: return add(&c->picture, data, size), true;
    case VIDEO_AV1:
        av1_tile(&c->picture, &c->p.av1, data, size, c->tiles++);
        return true;
    case VIDEO_NONE: break;
    }
    return false;
}

static bool take(void *to, size_t room, const struct buffer *b) {
    if (b->size > room || !b->count) return false;
    memcpy(to, b->data, b->size);
    return true;
}

static void render_decode(struct context *c, const struct buffer *b) {
    switch ((int)b->type) {
    case VAPictureParameterBufferType: c->failed |= !take(&c->p, sizeof c->p, b); break;
    case VAIQMatrixBufferType: c->has_matrix = take(&c->matrix, sizeof c->matrix, b); break;
    case VASliceParameterBufferType:
        if (b->size < sizeof(VASliceParameterBufferBase) || (c->slices.size && c->slice_size != b->size)) { c->failed = true; break; }
        c->slice_size = b->size;
        add(&c->slices, b->data, b->size * b->count);
        break;
    case VASliceDataBufferType:
        for (size_t at = 0; !c->failed && at < c->slices.size; at += c->slice_size) c->failed = c->slices.failed || !add_slice(c, c->codec, c->slices.at + at, b->data, b->size * b->count);
        c->slices.size = 0;
        break;
    default: break;
    }
}

static void render_encode(struct context *c, const struct buffer *b) {
    struct video_command *e = &c->encode;
    const bool hevc = e->codec == VIDEO_HEVC;
    unsigned width = 0, height = 0;
    switch ((int)b->type) {
    case VAEncSequenceParameterBufferType:
        if (hevc) {
            const VAEncSequenceParameterBufferHEVC *q = b->data;
            if (b->size < sizeof *q) { c->failed = true; return; }
            width = q->pic_width_in_luma_samples, height = q->pic_height_in_luma_samples;
            if (q->bits_per_second) e->bitrate = q->bits_per_second;
            if (q->vui_num_units_in_tick && q->vui_time_scale) e->fps_num = q->vui_time_scale, e->fps_den = q->vui_num_units_in_tick;
        } else {
            const VAEncSequenceParameterBufferH264 *q = b->data;
            if (b->size < sizeof *q) { c->failed = true; return; }
            width = q->picture_width_in_mbs * 16, height = q->picture_height_in_mbs * 16;
            if (q->frame_cropping_flag) {
                width -= 2 * (q->frame_crop_left_offset + q->frame_crop_right_offset);
                height -= 2 * (q->frame_crop_top_offset + q->frame_crop_bottom_offset);
            }
            if (q->bits_per_second) e->bitrate = q->bits_per_second;
            if (q->num_units_in_tick && q->time_scale) e->fps_num = q->time_scale, e->fps_den = q->num_units_in_tick * 2;
        }
        // Both can be the size of whole blocks, which only a header of the program's would cut to the picture's.
        e->width = width < c->target->width ? width : c->target->width;
        e->height = height < c->target->height ? height : c->target->height;
        break;
    case VAEncPictureParameterBufferType:
        if (b->size < (hevc ? sizeof(VAEncPictureParameterBufferHEVC) : sizeof(VAEncPictureParameterBufferH264))) { c->failed = true; return; }
        if (hevc) {
            const VAEncPictureParameterBufferHEVC *q = b->data;
            c->coded = q->coded_buf, c->qp = q->pic_init_qp, e->keyframe = q->pic_fields.bits.idr_pic_flag;
        } else {
            const VAEncPictureParameterBufferH264 *q = b->data;
            c->coded = q->coded_buf, c->qp = q->pic_init_qp, e->keyframe = q->pic_fields.bits.idr_pic_flag;
        }
        e->qp = c->qp;
        break;
    case VAEncSliceParameterBufferType:
        if (b->size < (hevc ? sizeof(VAEncSliceParameterBufferHEVC) : sizeof(VAEncSliceParameterBufferH264))) { c->failed = true; return; }
        e->qp = c->qp + (hevc ? ((const VAEncSliceParameterBufferHEVC *)b->data)->slice_qp_delta : ((const VAEncSliceParameterBufferH264 *)b->data)->slice_qp_delta);
        break;
    case VAEncMiscParameterBufferType: {
        const VAEncMiscParameterBuffer *m = b->data;
        if (b->size < sizeof *m) return;
        if (m->type == VAEncMiscParameterTypeRateControl && b->size >= sizeof *m + sizeof(VAEncMiscParameterRateControl)) {
            const VAEncMiscParameterRateControl *r = (const void *)m->data;
            const unsigned percent = r->target_percentage && c->config.rate_control != VA_RC_CBR ? r->target_percentage : 100;
            e->bitrate = (uint64_t)r->bits_per_second * percent / 100;
        } else if (m->type == VAEncMiscParameterTypeFrameRate && b->size >= sizeof *m + sizeof(VAEncMiscParameterFrameRate)) {
            const uint32_t f = ((const VAEncMiscParameterFrameRate *)m->data)->framerate;
            if (f & 0xffff) e->fps_num = f & 0xffff, e->fps_den = f >> 16 ? f >> 16 : 1;
        }
        break;
    }
    default: break;
    }
}

// A job of the context's, with the memory it needs. If that has to be made, it's of `size`.
static struct job *next_job(struct driver *d, struct context *c, size_t need, size_t size) {
    struct job *j = &c->jobs[c->next++ % jobs];
    if (j->busy) finish(j);
    if (j->blob.size >= need) return j;
    blob_free(d, &j->blob);
    if (blob_make(d, &j->blob, size) && blob_map(d, &j->blob)) return j;
    blob_free(d, &j->blob);
    return NULL;
}

// shortcut: a picture is only scaled, between 8 and 10 bits too, and fills the other. Filters, turning, blending and other
// colors are refused; the Mac could do some of them, if a program that matters asks for them
static VAStatus scale(struct driver *d, struct context *c, const struct buffer *b) {
    const VAProcPipelineParameterBuffer *p = b->data;
    if (b->type != VAProcPipelineParameterBufferType || b->size < sizeof *p || !b->count) return VA_STATUS_ERROR_INVALID_BUFFER;
    struct surface *s = c->target, *source = find(d, SURFACE, p->surface);
    if (!source || source == s) return VA_STATUS_ERROR_INVALID_SURFACE;
    const VARectangle from = p->surface_region ? *p->surface_region : (VARectangle){0, 0, source->width, source->height};
    const VARectangle to = p->output_region ? *p->output_region : (VARectangle){0, 0, s->width, s->height};
    if (from.x < 0 || from.y < 0 || !from.width || !from.height || from.x + from.width > source->width || from.y + from.height > source->height ||
        !to.width || !to.height || to.width > s->width || to.height > s->height) return VA_STATUS_ERROR_INVALID_PARAMETER;
    // What's beyond a picture that fills it is what programs add to a surface to round its size.
    if (p->num_filters || p->rotation_state != VA_ROTATION_NONE || p->mirror_state != VA_MIRROR_NONE || p->blend_state || to.x || to.y || s->width - to.width >= 64 || s->height - to.height >= 64) return VA_STATUS_ERROR_UNIMPLEMENTED;
    struct job *j = next_job(d, c, sizeof(struct video_job), sizeof(struct video_job));
    if (!j) return VA_STATUS_ERROR_ALLOCATION_FAILED;
    return start(d, j, s, source, &(struct video_command){.op = VIDEO_SCALE, .session = c->session, .width = to.width, .height = to.height, .ten_bit = s->ten_bit, .pitch = s->pitch,
                 .from_x = from.x & ~1, .from_y = from.y & ~1, .from_width = from.width, .from_height = from.height, .from_ten_bit = source->ten_bit, .from_pitch = source->pitch}) ? VA_STATUS_SUCCESS : VA_STATUS_ERROR_OPERATION_FAILED;
}

static VAStatus query_filters(VADriverContextP ctx, VAContextID id, VAProcFilterType *list, unsigned *count) { *count = 0; return VA_STATUS_SUCCESS; }
static VAStatus query_filter_caps(VADriverContextP ctx, VAContextID id, VAProcFilterType type, void *caps, unsigned *count) { return VA_STATUS_ERROR_UNSUPPORTED_FILTER; }
static VAStatus query_pipeline_caps(VADriverContextP ctx, VAContextID id, VABufferID *filters, unsigned count, VAProcPipelineCaps *caps) {
    if (count) return VA_STATUS_ERROR_UNSUPPORTED_FILTER;
    *caps = (VAProcPipelineCaps){.rotation_flags = 1 << VA_ROTATION_NONE, .max_input_width = largest, .max_input_height = largest, .min_input_width = 16, .min_input_height = 16,
                                 .max_output_width = largest, .max_output_height = largest, .min_output_width = 16, .min_output_height = 16};
    return VA_STATUS_SUCCESS;
}

static VAStatus render_picture(VADriverContextP ctx, VAContextID id, VABufferID *list, int count) {
    DRIVER;
    LOCKED;
    struct context *c = find(d, CONTEXT, id);
    if (!c) return VA_STATUS_ERROR_INVALID_CONTEXT;
    if (!c->target) return VA_STATUS_ERROR_INVALID_SURFACE;
    for (int k = 0; k < count; k++) {
        const struct buffer *b = find(d, BUFFER, list[k]);
        if (!b) return VA_STATUS_ERROR_INVALID_BUFFER;
        if (c->config.entrypoint == VAEntrypointVideoProc) {
            const VAStatus err = scale(d, c, b);
            if (err) return err;
        } else if (c->config.entrypoint == VAEntrypointVLD) render_decode(c, b);
        else render_encode(c, b);
    }
    return VA_STATUS_SUCCESS;
}

// Has the Mac decode a picture, whose stream is `head`, then `rest`.
static bool decode(struct driver *d, struct context *c, struct surface *s, unsigned parameters, const struct bytes *sets, const struct bytes *head, const struct bytes *rest) {
    struct video_command m = {.op = VIDEO_DECODE, .session = c->session, .codec = c->codec, .width = c->width, .height = c->height, .ten_bit = s->ten_bit, .pitch = s->pitch,
                              .parameters = parameters, .parameters_size = sets->size, .picture_size = head->size + rest->size};
    if (m.width > s->width) m.width = s->width;
    if (m.height > s->height) m.height = s->height;
    if (sets->failed || head->failed || rest->failed || !rest->size) return false;
    const size_t need = sizeof(struct video_job) + sets->size + m.picture_size;
    struct job *j = next_job(d, c, need, need * 3 / 2 + (256 << 10));
    if (!j) return false;
    uint8_t *to = shared(j)->data;
    memcpy(to, sets->at, sets->size);
    if (head->size) memcpy(to + sets->size, head->at, head->size);
    memcpy(to + sets->size + head->size, rest->at, rest->size);
    return start(d, j, s, NULL, &m);
}

static bool decode_av1(struct driver *d, struct context *c, const VADecPictureParameterBufferAV1 *p, const struct bytes *tiles, const VASurfaceID needed[8], bool *kept) {
    // With film grain, which the Mac adds, the picture to show is another than the one others refer to.
    struct surface *s = find(d, SURFACE, p->film_grain_info.film_grain_info_fields.bits.apply_grain ? p->current_display_picture : p->current_frame);
    struct bytes sets = {0}, head = {0};
    const int count = av1_parameters(&sets, p);
    const bool ok = s && av1_frame(&head, p, &c->slots, needed, kept) && decode(d, c, s, count, &sets, &head, tiles);
    free(sets.at);
    free(head.at);
    return ok;
}

static VAStatus end_decode(struct driver *d, struct context *c) {
    struct bytes sets = {0}, none = {0};
    int count = 0;
    bool ok = !c->failed;
    switch (c->codec) {
    case VIDEO_H264: count = h264_parameters(&sets, &c->p.h264, c->has_matrix ? &c->matrix.h264 : NULL, profiles[profile_of(d, c->config.profile)].idc, c->pps, c->defaults); break;
    case VIDEO_HEVC: count = hevc_parameters(&sets, &c->p.hevc, c->has_matrix ? &c->matrix.hevc : NULL, c->pps); break;
    case VIDEO_VP9: count = vp9_parameters(&sets, &c->p.vp9); break;
    case VIDEO_AV1: {
        const VADecPictureParameterBufferAV1 *p = &c->p.av1;
        bool kept = true;
        // This picture's list tells whether the one before was to be kept, and instead of which. If so it's decoded again,
        // the same, since all it depends on is still there.
        if (ok && c->unkept.any && av1_has(p->ref_frame_map, c->unkept.p.current_frame)) decode_av1(d, c, &c->unkept.p, &c->unkept.tiles, p->ref_frame_map, &kept);
        ok = ok && decode_av1(d, c, p, &c->picture, p->ref_frame_map, &kept);
        c->unkept.any = ok && !kept;
        if (c->unkept.any) {
            const struct bytes spare = c->unkept.tiles;
            c->unkept.p = *p;
            c->unkept.tiles = c->picture;
            c->picture = spare;
        }
        if (!ok) c->target->failed = true;
        return ok ? VA_STATUS_SUCCESS : VA_STATUS_ERROR_DECODING_ERROR;
    }
    case VIDEO_NONE: break;
    }
    ok = ok && decode(d, c, c->target, count, &sets, &none, &c->picture);
    if (!ok) c->target->failed = true;
    free(sets.at);
    return ok ? VA_STATUS_SUCCESS : VA_STATUS_ERROR_DECODING_ERROR;
}

static VAStatus end_encode(struct driver *d, struct context *c) {
    struct buffer *b = find(d, BUFFER, c->coded);
    struct video_command *e = &c->encode;
    if (c->failed || !b || b->type != VAEncCodedBufferType || !e->width || !e->height) return VA_STATUS_ERROR_ENCODING_ERROR;
    e->op = VIDEO_ENCODE;
    e->session = c->session;
    e->ten_bit = c->target->ten_bit;
    e->pitch = c->target->pitch;
    e->profile = profiles[profile_of(d, c->config.profile)].idc;
    e->constant_bitrate = c->config.rate_control == VA_RC_CBR;
    if (c->config.rate_control == VA_RC_CQP) e->bitrate = 0;
    if (!e->qp || e->qp > 51) e->qp = e->qp ? 51 : 1;
    if (b->job.busy) finish(&b->job);
    return start(d, &b->job, c->target, NULL, e) ? VA_STATUS_SUCCESS : VA_STATUS_ERROR_ENCODING_ERROR;
}

static VAStatus end_picture(VADriverContextP ctx, VAContextID id) {
    DRIVER;
    LOCKED;
    struct context *c = find(d, CONTEXT, id);
    if (!c) return VA_STATUS_ERROR_INVALID_CONTEXT;
    if (!c->target) return VA_STATUS_ERROR_INVALID_SURFACE;
    const VAStatus err = c->config.entrypoint == VAEntrypointVideoProc ? VA_STATUS_SUCCESS : c->config.entrypoint == VAEntrypointVLD ? end_decode(d, c) : end_encode(d, c);
    c->target = NULL;
    return err;
}

// MARK: What it can't do. Surfaces are shown by whatever draws the program's window.

static VAStatus put_surface(VADriverContextP ctx, VASurfaceID s, void *draw, short sx, short sy, unsigned short sw, unsigned short sh, short dx, short dy, unsigned short dw, unsigned short dh, VARectangle *clips, unsigned count, unsigned flags) { return VA_STATUS_ERROR_UNIMPLEMENTED; }
static VAStatus derive_image(VADriverContextP ctx, VASurfaceID s, VAImage *i) { return VA_STATUS_ERROR_OPERATION_FAILED; }  // an image is one buffer
static VAStatus set_palette(VADriverContextP ctx, VAImageID i, unsigned char *p) { return VA_STATUS_ERROR_UNIMPLEMENTED; }
static VAStatus subpicture_formats(VADriverContextP ctx, VAImageFormat *l, unsigned *f, unsigned *count) { *count = 0; return VA_STATUS_SUCCESS; }
static VAStatus create_subpicture(VADriverContextP ctx, VAImageID i, VASubpictureID *s) { return VA_STATUS_ERROR_UNIMPLEMENTED; }
static VAStatus destroy_subpicture(VADriverContextP ctx, VASubpictureID s) { return VA_STATUS_ERROR_UNIMPLEMENTED; }
static VAStatus set_subpicture_image(VADriverContextP ctx, VASubpictureID s, VAImageID i) { return VA_STATUS_ERROR_UNIMPLEMENTED; }
static VAStatus set_subpicture_chromakey(VADriverContextP ctx, VASubpictureID s, unsigned a, unsigned b, unsigned c) { return VA_STATUS_ERROR_UNIMPLEMENTED; }
static VAStatus set_subpicture_alpha(VADriverContextP ctx, VASubpictureID s, float a) { return VA_STATUS_ERROR_UNIMPLEMENTED; }
static VAStatus associate_subpicture(VADriverContextP ctx, VASubpictureID s, VASurfaceID *t, int n, short sx, short sy, unsigned short sw, unsigned short sh, short dx, short dy, unsigned short dw, unsigned short dh, unsigned f) { return VA_STATUS_ERROR_UNIMPLEMENTED; }
static VAStatus deassociate_subpicture(VADriverContextP ctx, VASubpictureID s, VASurfaceID *t, int n) { return VA_STATUS_ERROR_UNIMPLEMENTED; }
static VAStatus query_display(VADriverContextP ctx, VADisplayAttribute *l, int *count) { *count = 0; return VA_STATUS_SUCCESS; }
static VAStatus display_attributes(VADriverContextP ctx, VADisplayAttribute *l, int count) { return VA_STATUS_ERROR_UNIMPLEMENTED; }

// MARK: Start and end

static VAStatus terminate(VADriverContextP ctx) {
    DRIVER;
    for (int kind = CONTEXT; kind; kind = kind == CONTEXT ? BUFFER : kind == BUFFER ? SURFACE : 0) {
        for (unsigned k = 0; k < d->count; k++) {
            if ((int)d->objects[k].kind != kind) continue;
            if (kind == CONTEXT) context_free(d, d->objects[k].it);
            if (kind == SURFACE) surface_free(d, d->objects[k].it);
            if (kind == BUFFER) {
                struct buffer *b = d->objects[k].it;
                job_free(d, &b->job);
                free(b->data);
            }
        }
    }
    for (unsigned k = 0; k < d->count; k++) free(d->objects[k].it);
    free(d->objects);
    close(d->fd);
    pthread_mutex_destroy(&d->lock);
    free(d);
    ctx->pDriverData = NULL;
    return VA_STATUS_SUCCESS;
}

// A file of its own, since the program's may draw, and a file has one context.
static int open_gpu(void) {
    for (int k = 128; k < 136; k++) {
        char path[32], name[16] = "";
        snprintf(path, sizeof path, "/dev/dri/renderD%d", k);
        const int fd = open(path, O_RDWR | O_CLOEXEC);
        if (fd < 0) continue;
        struct drm_version v = {.name_len = sizeof name - 1, .name = name};
        struct drm_virtgpu_context_set_param p = {VIRTGPU_CONTEXT_PARAM_CAPSET_ID, venus};
        struct drm_virtgpu_context_init init = {.num_params = 1, .ctx_set_params = (uintptr_t)&p};
        if (!ask(fd, DRM_IOCTL_VERSION, &v) && !strcmp(name, "virtio_gpu") && !ask(fd, DRM_IOCTL_VIRTGPU_CONTEXT_INIT, &init)) return fd;
        close(fd);
    }
    return -1;
}

static bool greet(struct driver *d) {
    struct job j = {0};
    if (!blob_make(d, &j.blob, sizeof(struct video_job))) return false;
    bool ok = blob_map(d, &j.blob) && tell(d, &(struct video_command){.op = VIDEO_HELLO}, (const struct blob *[]){&j.blob}, 1);
    if (ok) {
        j.busy = true;
        for (int k = 0; k < 2000 && atomic_load((_Atomic uint32_t *)&shared(&j)->state) == VIDEO_PENDING; k++) usleep(500);
        ok = shared(&j)->state == VIDEO_DONE;
        d->codecs = shared(&j)->size;
    }
    blob_free(d, &j.blob);
    return ok;
}

__attribute__((visibility("default"))) VAStatus __vaDriverInit_1_0(VADriverContextP ctx) {
    struct driver *d = calloc(1, sizeof *d);
    if (!d) return VA_STATUS_ERROR_ALLOCATION_FAILED;
    d->fd = open_gpu();
    if (d->fd < 0 || !greet(d)) {
        if (d->fd >= 0) close(d->fd);
        free(d);
        return VA_STATUS_ERROR_UNKNOWN;
    }
    pthread_mutex_init(&d->lock, NULL);
    ctx->pDriverData = d;
    ctx->version_major = 1;
    ctx->version_minor = 0;
    ctx->max_profiles = COUNT(profiles);
    ctx->max_entrypoints = 2;
    ctx->max_attributes = 1;
    ctx->max_image_formats = COUNT(formats);
    ctx->max_subpic_formats = 1;
    ctx->max_display_attributes = 1;
    ctx->str_vendor = "Harbor, with the Mac's media engine";
    struct VADriverVTable *t = ctx->vtable;
    t->vaTerminate = terminate;
    t->vaQueryConfigProfiles = query_profiles;
    t->vaQueryConfigEntrypoints = query_entrypoints;
    t->vaGetConfigAttributes = get_config_attributes;
    t->vaCreateConfig = create_config;
    t->vaDestroyConfig = destroy_config;
    t->vaQueryConfigAttributes = query_config_attributes;
    t->vaCreateSurfaces = create_surfaces;
    t->vaCreateSurfaces2 = create_surfaces2;
    t->vaDestroySurfaces = destroy_surfaces;
    t->vaQuerySurfaceAttributes = query_surface_attributes;
    t->vaCreateContext = create_context;
    t->vaDestroyContext = destroy_context;
    t->vaCreateBuffer = create_buffer;
    t->vaBufferSetNumElements = set_buffer_count;
    t->vaMapBuffer = map_buffer;
    t->vaUnmapBuffer = unmap_buffer;
    t->vaDestroyBuffer = destroy_buffer;
    t->vaBufferInfo = buffer_info;
    t->vaSyncBuffer = sync_buffer;
    t->vaBeginPicture = begin_picture;
    t->vaRenderPicture = render_picture;
    t->vaEndPicture = end_picture;
    t->vaSyncSurface = sync_surface;
    t->vaSyncSurface2 = sync_surface2;
    t->vaQuerySurfaceStatus = query_surface_status;
    t->vaQuerySurfaceError = query_surface_error;
    t->vaExportSurfaceHandle = export_surface;
    t->vaPutSurface = put_surface;
    t->vaQueryImageFormats = query_image_formats;
    t->vaCreateImage = create_image;
    t->vaDeriveImage = derive_image;
    t->vaDestroyImage = destroy_image;
    t->vaSetImagePalette = set_palette;
    t->vaGetImage = get_image;
    t->vaPutImage = put_image;
    t->vaQuerySubpictureFormats = subpicture_formats;
    t->vaCreateSubpicture = create_subpicture;
    t->vaDestroySubpicture = destroy_subpicture;
    t->vaSetSubpictureImage = set_subpicture_image;
    t->vaSetSubpictureChromakey = set_subpicture_chromakey;
    t->vaSetSubpictureGlobalAlpha = set_subpicture_alpha;
    t->vaAssociateSubpicture = associate_subpicture;
    t->vaDeassociateSubpicture = deassociate_subpicture;
    t->vaQueryDisplayAttributes = query_display;
    t->vaGetDisplayAttributes = display_attributes;
    t->vaSetDisplayAttributes = display_attributes;
    struct VADriverVTableVPP *v = ctx->vtable_vpp;
    v->vaQueryVideoProcFilters = query_filters;
    v->vaQueryVideoProcFilterCaps = query_filter_caps;
    v->vaQueryVideoProcPipelineCaps = query_pipeline_caps;
    return VA_STATUS_SUCCESS;
}
