// Video that Linux has the Mac's media engine decode, scale and encode, with VideoToolbox. Its driver, vm/desktop/video/driver.c,
// makes each picture a job in memory both share (vm/desktop/video/protocol.h). All of that memory is Linux's to change at
// any time, so sizes come from the command, are checked, and what's decoded is a copy.
#import "desktop.h"
#import <VideoToolbox/VideoToolbox.h>
#include <pthread.h>
#include <stdatomic.h>
#include "../../vm/desktop/video/protocol.h"

enum { largest_side = 8192, most_sessions = 64 };

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t unused = PTHREAD_COND_INITIALIZER;
static NSCountedSet<NSNumber *> *in_use;  // addresses of the memory that jobs have

@interface Job : NSObject {
@public
    struct video_command c;
    struct video_job *job;
    size_t job_size;
    uint8_t *plane[4];  // of its picture, then of the one to scale
}
@end

@implementation Job
- (void)end:(enum video_state)state size:(uint32_t)size {
    pthread_mutex_lock(&lock);
    if (job) {
        job->size = size;
        atomic_store_explicit((_Atomic uint32_t *)&job->state, state, memory_order_release);
        [in_use removeObject:@((uintptr_t)job)];
        for (int p = 0; p < 4; p++) [in_use removeObject:@((uintptr_t)plane[p])];
        job = NULL;
        pthread_cond_broadcast(&unused);
    }
    pthread_mutex_unlock(&lock);
}
// Whatever drops a job, Linux must not wait for it, nor its memory stay.
- (void)dealloc { [self end:VIDEO_FAILED size:0]; }
@end

@interface Session : NSObject {
@public
    dispatch_queue_t queue;
    struct video_command c;  // what it was made for
    NSData *parameters;
    CMFormatDescriptionRef format;
    VTDecompressionSessionRef decoder;
    VTCompressionSessionRef encoder;
    VTPixelTransferSessionRef scaler;
    CVPixelBufferRef from, to;  // what it scales, and makes
    int64_t frames;
    _Atomic int waiting;  // pictures to encode that Linux has already given
}
@end

@implementation Session
- (void)stop {
    if (decoder) {
        VTDecompressionSessionWaitForAsynchronousFrames(decoder);
        VTDecompressionSessionInvalidate(decoder);
        CFRelease(decoder);
        decoder = NULL;
    }
    if (encoder) {
        VTCompressionSessionCompleteFrames(encoder, kCMTimeInvalid);
        VTCompressionSessionInvalidate(encoder);
        CFRelease(encoder);
        encoder = NULL;
    }
    if (scaler) {
        VTPixelTransferSessionInvalidate(scaler);
        CFRelease(scaler);
        scaler = NULL;
    }
    if (from) CFRelease(from);
    if (to) CFRelease(to);
    from = to = NULL;
}
- (void)dealloc {
    [self stop];
    if (format) CFRelease(format);
}
@end

static NSMutableDictionary<NSNumber *, Session *> *sessions;  // by context and number

static OSType pixels(bool ten_bit) { return ten_bit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange; }

// The bytes in a row of a picture's planes: UV has a pair for each two of Y.
static size_t row_of(uint32_t width, bool ten_bit) { return ((size_t)width + (width & 1)) * (ten_bit ? 2 : 1); }

// Between a picture of VideoToolbox's and Linux's planes.
static bool copy(CVPixelBufferRef image, uint8_t *const plane[2], uint32_t width, uint32_t height, uint32_t linux_pitch, bool ten_bit, bool to_linux) {
    if (CVPixelBufferGetPixelFormatType(image) != pixels(ten_bit)) return false;
    if (CVPixelBufferLockBaseAddress(image, to_linux ? kCVPixelBufferLock_ReadOnly : 0)) return false;
    for (int p = 0; p < 2; p++) {
        uint8_t *at = CVPixelBufferGetBaseAddressOfPlane(image, p);
        const size_t pitch = CVPixelBufferGetBytesPerRowOfPlane(image, p);
        const size_t rows = MIN(CVPixelBufferGetHeightOfPlane(image, p), p ? (height + 1) / 2 : height);
        const size_t row = MIN(pitch, row_of(width, ten_bit));
        for (size_t y = 0; y < rows; y++) {
            uint8_t *mac = at + y * pitch, *linux_ = plane[p] + y * linux_pitch;
            if (to_linux) memcpy(linux_, mac, row);
            else memcpy(mac, linux_, row);
        }
    }
    CVPixelBufferUnlockBaseAddress(image, to_linux ? kCVPixelBufferLock_ReadOnly : 0);
    return true;
}

static bool copy_picture(CVPixelBufferRef image, const Job *j, bool to_linux) { return copy(image, j->plane, j->c.width, j->c.height, j->c.pitch, j->c.ten_bit, to_linux); }

// MARK: Decoding

static void decoded(void *session, void *frame, OSStatus err, VTDecodeInfoFlags flags, CVImageBufferRef image, CMTime at, CMTime duration) {
    Job *j = CFBridgingRelease(frame);
    bool ok = !err && image && copy_picture(image, j, true);
    if (!ok) fprintf(stderr, "harbor-desktop: a picture (codec %u) wasn't decoded (%d)\n", j->c.codec, (int)err);
    [j end:ok ? VIDEO_DONE : VIDEO_FAILED size:0];
}

static CMFormatDescriptionRef describe(const struct video_command *c, NSData *parameters) {
    const uint8_t *sets[8];
    size_t sizes[8], count = 0;
    const uint8_t *p = parameters.bytes, *end = p + parameters.length;
    for (; count < c->parameters && count < 8; count++) {
        uint32_t size;
        if (end - p < 4) return NULL;
        memcpy(&size, p, 4);
        if (!size || size > (size_t)(end - p - 4)) return NULL;
        sets[count] = p + 4;
        sizes[count] = size;
        p += 4 + size;
    }
    CMFormatDescriptionRef f = NULL;
    if (c->codec == VIDEO_H264 && count >= 2) CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, count, sets, sizes, 4, &f);
    else if (c->codec == VIDEO_HEVC && count >= 3) CMVideoFormatDescriptionCreateFromHEVCParameterSets(NULL, count, sets, sizes, 4, NULL, &f);
    else if ((c->codec == VIDEO_VP9 || c->codec == VIDEO_AV1) && count == 1) {
        NSString *box = c->codec == VIDEO_VP9 ? @"vpcC" : @"av1C";
        NSDictionary *more = @{(id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms : @{box : [NSData dataWithBytes:sets[0] length:sizes[0]]}};
        CMVideoFormatDescriptionCreate(NULL, c->codec == VIDEO_VP9 ? kCMVideoCodecType_VP9 : kCMVideoCodecType_AV1, (int)c->width, (int)c->height, (__bridge CFDictionaryRef)more, &f);
    }
    return f;
}

static bool prepare_decoder(Session *s, const Job *j, NSData *parameters) {
    if (s->decoder && [parameters isEqual:s->parameters] && s->c.width == j->c.width && s->c.height == j->c.height && s->c.ten_bit == j->c.ten_bit) return true;
    CMFormatDescriptionRef f = describe(&j->c, parameters);
    if (!f) return false;
    if (s->format) CFRelease(s->format);
    s->format = f;
    s->parameters = parameters;
    bool same = s->decoder && s->c.width == j->c.width && s->c.height == j->c.height && s->c.ten_bit == j->c.ten_bit;
    s->c = j->c;
    // Pictures that others refer to are in the decoder: it's only replaced when it has to be.
    if (same && VTDecompressionSessionCanAcceptFormatDescription(s->decoder, f)) return true;
    [s stop];
    // On the video chip where that can: it can't for interlaced H.264, which macOS then decodes itself.
    NSDictionary *want = @{(id)kCVPixelBufferPixelFormatTypeKey : @(pixels(j->c.ten_bit)), (id)kCVPixelBufferIOSurfacePropertiesKey : @{}};
    VTDecompressionOutputCallbackRecord done = {decoded, NULL};
    OSStatus err = VTDecompressionSessionCreate(NULL, f, NULL, (__bridge CFDictionaryRef)want, &done, &s->decoder);
    if (err) fprintf(stderr, "harbor-desktop: no decoder for codec %u, %ux%u (%d)\n", j->c.codec, j->c.width, j->c.height, (int)err);
    else VTSessionSetProperty(s->decoder, kVTDecompressionPropertyKey_RealTime, kCFBooleanFalse);
    return !err;
}

static void decode(Session *s, Job *j, NSData *parameters, NSData *picture) {
    if (!prepare_decoder(s, j, parameters)) return;
    CMBlockBufferRef block = NULL;
    CMSampleBufferRef sample = NULL;
    const size_t size = picture.length;
    OSStatus err = CMBlockBufferCreateWithMemoryBlock(NULL, NULL, size, NULL, NULL, 0, size, kCMBlockBufferAssureMemoryNowFlag, &block);
    if (!err) err = CMBlockBufferReplaceDataBytes(picture.bytes, block, 0, size);
    if (!err) err = CMSampleBufferCreateReady(NULL, block, s->format, 1, 0, NULL, 1, &size, &sample);
    // VideoToolbox calls `decoded` for each frame it's given, those it fails to decode included, unless this fails.
    if (!err) {
        void *frame = (void *)CFBridgingRetain(j);
        err = VTDecompressionSessionDecodeFrame(s->decoder, sample, kVTDecodeFrame_EnableAsynchronousDecompression, frame, NULL);
        if (err) {
            fprintf(stderr, "harbor-desktop: decoding failed (%d)\n", (int)err);
            [j end:VIDEO_FAILED size:0];
        }
        if (err == kVTInvalidSessionErr) [s stop];
    }
    if (sample) CFRelease(sample);
    if (block) CFRelease(block);
}

// MARK: Encoding

// As Linux's programs want it: every NAL unit after a start code, and a keyframe with its parameter sets first.
static NSData *annex_b(CMSampleBufferRef sample, bool hevc) {
    static const uint8_t start[4] = {0, 0, 0, 1};
    NSMutableData *out = [NSMutableData new];
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
    bool key = !attachments || !CFArrayGetCount(attachments) || !CFDictionaryContainsKey(CFArrayGetValueAtIndex(attachments, 0), kCMSampleAttachmentKey_NotSync);
    int prefix = 4;
    size_t sets = 0;
    CMFormatDescriptionRef f = CMSampleBufferGetFormatDescription(sample);
    if (hevc) CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(f, 0, NULL, NULL, &sets, &prefix);
    else CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, 0, NULL, NULL, &sets, &prefix);
    for (size_t k = 0; key && k < sets; k++) {
        const uint8_t *set;
        size_t size;
        if (hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(f, k, &set, &size, NULL, NULL) : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, k, &set, &size, NULL, NULL)) return nil;
        [out appendBytes:start length:4];
        [out appendBytes:set length:size];
    }
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    if (!block || prefix != 4) return nil;
    NSMutableData *in = [NSMutableData dataWithLength:CMBlockBufferGetDataLength(block)];
    if (CMBlockBufferCopyDataBytes(block, 0, in.length, in.mutableBytes)) return nil;
    const uint8_t *p = in.bytes;
    for (size_t at = 0; at + 4 <= in.length;) {
        size_t size = (size_t)p[at] << 24 | p[at + 1] << 16 | p[at + 2] << 8 | p[at + 3];
        at += 4;
        if (size > in.length - at) return nil;
        [out appendBytes:start length:4];
        [out appendBytes:p + at length:size];
        at += size;
    }
    return out;
}

static void encoded(void *session, void *frame, OSStatus err, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
    Job *j = CFBridgingRelease(frame);
    NSData *out = !err && sample && !(flags & kVTEncodeInfo_FrameDropped) ? annex_b(sample, j->c.codec == VIDEO_HEVC) : nil;
    if (!out || out.length > j->job_size - sizeof *j->job) {
        fprintf(stderr, "harbor-desktop: a picture wasn't encoded (%d, %lu bytes)\n", (int)err, (unsigned long)out.length);
        [j end:VIDEO_FAILED size:0];
        return;
    }
    memcpy(j->job->data, out.bytes, out.length);
    [j end:VIDEO_DONE size:(uint32_t)out.length];
}

static CFStringRef profile(const struct video_command *c) {
    if (c->codec == VIDEO_HEVC) return c->ten_bit ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel;
    return c->profile == 66 ? kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel : c->profile == 77 ? kVTProfileLevel_H264_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel;
}

static bool prepare_encoder(Session *s, const Job *j) {
    const struct video_command *c = &j->c;
    struct video_command same = *c;
    same.keyframe = s->c.keyframe;
    if (s->encoder && !memcmp(&same, &s->c, sizeof same)) return true;
    bool fits = s->encoder && s->c.width == c->width && s->c.height == c->height && s->c.ten_bit == c->ten_bit && s->c.codec == c->codec && s->c.profile == c->profile && !s->c.bitrate == !c->bitrate;
    if (!fits) {
        [s stop];
        NSDictionary *spec = @{(id)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder : @YES};
        NSDictionary *from = @{(id)kCVPixelBufferPixelFormatTypeKey : @(pixels(c->ten_bit)), (id)kCVPixelBufferIOSurfacePropertiesKey : @{}};
        OSStatus err = VTCompressionSessionCreate(NULL, (int)c->width, (int)c->height, c->codec == VIDEO_HEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264, (__bridge CFDictionaryRef)spec, (__bridge CFDictionaryRef)from, NULL, encoded, NULL, &s->encoder);
        if (err) {
            fprintf(stderr, "harbor-desktop: no encoder for codec %u, %ux%u (%d)\n", c->codec, c->width, c->height, (int)err);
            return false;
        }
        VTSessionSetProperty(s->encoder, kVTCompressionPropertyKey_ProfileLevel, profile(c));
        // Linux's programs say which pictures are keyframes, and expect the others in the order they gave them.
        VTSessionSetProperty(s->encoder, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
        VTSessionSetProperty(s->encoder, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFNumberRef)@(INT32_MAX));
        VTSessionSetProperty(s->encoder, kVTCompressionPropertyKey_MaxFrameDelayCount, (__bridge CFNumberRef)@1);
    }
    s->c = *c;
    void (^set)(CFStringRef, id) = ^(CFStringRef key, id value) {
        OSStatus err = VTSessionSetProperty(s->encoder, key, (__bridge CFTypeRef)value);
        if (err) fprintf(stderr, "harbor-desktop: the encoder refuses %s (%d)\n", ((__bridge NSString *)key).UTF8String, (int)err);
    };
    if (c->fps_num && c->fps_den) set(kVTCompressionPropertyKey_ExpectedFrameRate, @((double)c->fps_num / c->fps_den));
    if (!c->bitrate) {
        set(kVTCompressionPropertyKey_MinAllowedFrameQP, @(c->qp));
        set(kVTCompressionPropertyKey_MaxAllowedFrameQP, @(c->qp));
    } else set(c->constant_bitrate ? kVTCompressionPropertyKey_ConstantBitRate : kVTCompressionPropertyKey_AverageBitRate, @(c->bitrate));
    return true;
}

static void encode(Session *s, Job *j) {
    if (!prepare_encoder(s, j)) return;
    CVPixelBufferRef image = NULL;
    CVPixelBufferPoolRef pool = VTCompressionSessionGetPixelBufferPool(s->encoder);
    if (!pool || CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &image) || !copy_picture(image, j, false)) {
        if (image) CFRelease(image);
        return;
    }
    const int64_t num = j->c.fps_num ?: 30, den = j->c.fps_den ?: 1;
    NSDictionary *how = j->c.keyframe ? @{(id)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nil;
    void *frame = (void *)CFBridgingRetain(j);
    OSStatus err = VTCompressionSessionEncodeFrame(s->encoder, image, CMTimeMake(s->frames++ * den, (int32_t)num), CMTimeMake(den, (int32_t)num), (__bridge CFDictionaryRef)how, frame, NULL);
    CFRelease(image);
    if (err) {
        CFRelease(frame);
        fprintf(stderr, "harbor-desktop: encoding failed (%d)\n", (int)err);
        if (err == kVTInvalidSessionErr) [s stop];
        return;
    }
    // It may keep pictures back, and Linux waits for the last it gave.
    if (!s->waiting) VTCompressionSessionCompleteFrames(s->encoder, kCMTimeInvalid);
}

// MARK: Scaling

// The same colors for both of its pictures, so that it only scales them.
static CVPixelBufferRef picture(uint32_t width, uint32_t height, bool ten_bit) {
    CVPixelBufferRef image = NULL;
    if (CVPixelBufferCreate(NULL, width, height, pixels(ten_bit), (__bridge CFDictionaryRef)@{(id)kCVPixelBufferIOSurfacePropertiesKey : @{}}, &image)) return NULL;
    CVBufferSetAttachment(image, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(image, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(image, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    return image;
}

static void scale(Session *s, Job *j) {
    const struct video_command *c = &j->c;
    if (!s->scaler || s->c.width != c->width || s->c.height != c->height || s->c.ten_bit != c->ten_bit || s->c.from_width != c->from_width || s->c.from_height != c->from_height || s->c.from_ten_bit != c->from_ten_bit) {
        [s stop];
        s->c = *c;
        s->from = picture(c->from_width, c->from_height, c->from_ten_bit);
        s->to = picture(c->width, c->height, c->ten_bit);
        OSStatus err = VTPixelTransferSessionCreate(NULL, &s->scaler);
        if (err || !s->from || !s->to) {
            fprintf(stderr, "harbor-desktop: can't scale %ux%u to %ux%u (%d)\n", c->from_width, c->from_height, c->width, c->height, (int)err);
            [s stop];
            return;
        }
    }
    const size_t start = (size_t)c->from_x * (c->from_ten_bit ? 2 : 1);
    uint8_t *const from[2] = {j->plane[2] + (size_t)c->from_y * c->from_pitch + start, j->plane[3] + (size_t)c->from_y / 2 * c->from_pitch + start};
    if (!copy(s->from, from, c->from_width, c->from_height, c->from_pitch, c->from_ten_bit, false)) return;
    OSStatus err = VTPixelTransferSessionTransferImage(s->scaler, s->from, s->to);
    if (err) fprintf(stderr, "harbor-desktop: scaling failed (%d)\n", (int)err);
    else if (copy_picture(s->to, j, true)) [j end:VIDEO_DONE size:0];
}

// MARK: Linux's commands. All of these are called on the GPU's thread, so they leave the work to the session's queue.

static NSNumber *name(uint32_t context, uint32_t session) { return @((uint64_t)context << 32 | session); }

// Whether a picture of this size, that starts at `x` and `y`, is within the memory of its planes.
static bool fits(const struct memory planes[2], uint32_t x, uint32_t y, uint32_t width, uint32_t height, uint32_t pitch, bool ten_bit) {
    if (!width || !height || width > largest_side || height > largest_side || x > largest_side || y > largest_side || (x | y) & 1 || pitch > 4 * largest_side) return false;
    return row_of(x + width, ten_bit) <= pitch && planes[0].size >= (size_t)pitch * (y + height) && planes[1].size >= (size_t)pitch * ((y + height + 1) / 2);
}

static void submit(uint32_t context, const struct memory *memory, size_t count, const uint8_t *command, size_t size) {
    @autoreleasepool {
        struct video_command c;
        if (size != sizeof c) return;
        memcpy(&c, command, sizeof c);
        Session *s = sessions[name(context, c.session)];
        if (c.op == VIDEO_CLOSE) {
            [sessions removeObjectForKey:name(context, c.session)];
            if (s) dispatch_async(s->queue, ^{ [s stop]; });
            return;
        }
        if (!count || memory[0].size < sizeof(struct video_job)) return;
        if (c.op == VIDEO_HELLO) {
            struct video_job *hello = (struct video_job *)memory[0].at;
            hello->size = 1 << VIDEO_NONE | VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) << VIDEO_H264 | VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) << VIDEO_HEVC |
                          VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9) << VIDEO_VP9 | VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) << VIDEO_AV1;
            atomic_store_explicit((_Atomic uint32_t *)&hello->state, VIDEO_DONE, memory_order_release);
            return;
        }
        if (count != (c.op == VIDEO_SCALE ? 5 : 3)) return;
        Job *j = [Job new];
        j->c = c;
        pthread_mutex_lock(&lock);
        j->job = (struct video_job *)memory[0].at;
        j->job_size = memory[0].size;
        for (size_t k = 0; k < count; k++) [in_use addObject:@((uintptr_t)memory[k].at)];
        for (size_t p = 0; p < count - 1; p++) j->plane[p] = memory[p + 1].at;
        pthread_mutex_unlock(&lock);

        const size_t room = memory[0].size - sizeof(struct video_job);
        if (!fits(memory + 1, 0, 0, c.width, c.height, c.pitch, c.ten_bit)) return;  // the job fails as it goes
        if (c.op == VIDEO_SCALE ? !fits(memory + 3, c.from_x, c.from_y, c.from_width, c.from_height, c.from_pitch, c.from_ten_bit) : c.fps_num > INT32_MAX) return;
        if (!s) {
            if (sessions.count >= most_sessions) return;
            s = [Session new];
            s->queue = dispatch_queue_create("video", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
            sessions[name(context, c.session)] = s;
        }
        if (c.op == VIDEO_DECODE) {
            if (c.parameters_size > room || !c.picture_size || c.picture_size > room - c.parameters_size) return;
            NSData *parameters = [NSData dataWithBytes:j->job->data length:c.parameters_size];
            NSData *picture = [NSData dataWithBytes:j->job->data + c.parameters_size length:c.picture_size];
            dispatch_async(s->queue, ^{ @autoreleasepool { decode(s, j, parameters, picture); } });
        } else if (c.op == VIDEO_ENCODE && (c.codec == VIDEO_H264 || c.codec == VIDEO_HEVC)) {
            s->waiting++;
            dispatch_async(s->queue, ^{ @autoreleasepool { s->waiting--; encode(s, j); } });
        } else if (c.op == VIDEO_SCALE) dispatch_async(s->queue, ^{ @autoreleasepool { scale(s, j); } });
    }
}

static void release_memory(const uint8_t *memory) {
    @autoreleasepool {
        pthread_mutex_lock(&lock);
        while ([in_use countForObject:@((uintptr_t)memory)]) pthread_cond_wait(&unused, &lock);
        pthread_mutex_unlock(&lock);
    }
}

static void end_context(uint32_t context) {
    @autoreleasepool {
        for (NSNumber *n in sessions.allKeys) {
            if (n.unsignedLongLongValue >> 32 != context) continue;
            Session *s = sessions[n];
            [sessions removeObjectForKey:n];
            dispatch_async(s->queue, ^{ [s stop]; });
        }
    }
}

void video_start(void) {
    in_use = [NSCountedSet new];
    sessions = [NSMutableDictionary new];
    VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9);
    VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_AV1);
    krun_gpu_set_host_video((struct host_video){submit, release_memory, end_context});
}
