// What Linux's video driver (driver.c) and harbor-desktop (video.m) say to each other. A command goes to the Mac in a
// Venus context, after "HARBORV1", the number of its resources and their ids (libkrun.patch: host_video.rs).
#pragma once
#include <stdint.h>

enum video_op { VIDEO_DECODE = 1, VIDEO_ENCODE, VIDEO_CLOSE, VIDEO_HELLO };
enum video_codec { VIDEO_H264 = 1, VIDEO_HEVC, VIDEO_VP9, VIDEO_AV1 };
enum video_state { VIDEO_PENDING = 0, VIDEO_DONE, VIDEO_FAILED };

// Its resources are a job, then the picture's Y plane and its UV plane; a close has none.
// A hello has a job, whose size becomes what the Mac can decode: a bit for each codec.
struct video_command {
    uint32_t op, session, codec;
    uint32_t width, height;    // of the picture
    uint32_t ten_bit;          // P010 rather than NV12
    uint32_t pitch;            // of both planes
    // To decode: what the job holds, the codec's parameter sets first, each after its size, then the picture.
    uint32_t parameters, parameters_size, picture_size;
    // To encode. A bitrate of 0 stands for a constant quality, by `qp`.
    uint32_t profile;          // H.264: its profile_idc
    uint32_t keyframe, qp, bitrate, constant_bitrate, fps_num, fps_den;
};

// Memory of both. The Mac sets `state` last, once the picture (or what's in `data`, when it encodes) is there.
struct video_job {
    uint32_t state, size;
    uint32_t reserved[14];
    uint8_t data[];
};
