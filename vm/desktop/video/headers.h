// headers.c: the parts of a stream that VA-API doesn't hand over, which VideoToolbox needs, written again from what it does.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <va/va.h>

struct bytes { uint8_t *at; size_t size, room; bool failed; };
void add(struct bytes *b, const void *from, size_t size);
void add_u32(struct bytes *b, uint32_t v);       // as this processor has it
/// A NAL unit after its size, as MP4 files have them.
void add_nal(struct bytes *b, const uint8_t *nal, size_t size);

/// The parameter sets, each after its size, and how many. `defaults`: how many pictures lists 0 and 1 refer to if a slice
/// doesn't say so.
int h264_parameters(struct bytes *out, const VAPictureParameterBufferH264 *p, const VAIQMatrixBufferH264 *m, int profile_idc, unsigned pps, const int defaults[2]);
/// Reads a slice's PPS and, where it leaves that to the PPS, how many pictures it refers to.
bool h264_slice(const uint8_t *nal, size_t size, const VAPictureParameterBufferH264 *p, const VASliceParameterBufferH264 *s, unsigned *pps, int defaults[2]);

int hevc_parameters(struct bytes *out, const VAPictureParameterBufferHEVC *p, const VAIQMatrixBufferHEVC *m, unsigned pps);
/// Adds a slice that says itself which pictures it refers to, rather than by a set in the SPS. False if it can't.
bool hevc_slice(struct bytes *out, const uint8_t *nal, size_t size, const VAPictureParameterBufferHEVC *p, const VASliceParameterBufferHEVC *s, unsigned *pps);

int vp9_parameters(struct bytes *out, const VADecPictureParameterBufferVP9 *p);

/// Where the Mac's decoder has the pictures that others refer to: it's told where to keep each.
struct av1_slots { VASurfaceID surface[8]; unsigned order_hint[8]; int global[8][7][6]; };
int av1_parameters(struct bytes *out, const VADecPictureParameterBufferAV1 *p);
bool av1_has(const VASurfaceID places[8], VASurfaceID surface);
/// Adds the frame's header. Its tiles come after it, each through av1_tile. The decoder keeps the picture where none of
/// `needed` is; `kept` is false if that's nowhere. False if it refers to pictures that aren't there.
bool av1_frame(struct bytes *out, const VADecPictureParameterBufferAV1 *p, struct av1_slots *slots, const VASurfaceID needed[8], bool *kept);
void av1_tile(struct bytes *out, const VADecPictureParameterBufferAV1 *p, const uint8_t *tile, size_t size, unsigned number);
