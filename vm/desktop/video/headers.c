// VA-API gives a decoder the fields of a stream's headers, as graphics cards want them. VideoToolbox wants the stream. The
// names here are those of the standards: H.264 7.3, H.265 7.3, and the bitstream specifications of VP9 and AV1.
#include "headers.h"
#include <stdlib.h>
#include <string.h>

void add(struct bytes *b, const void *from, size_t size) {
    if (b->size + size > b->room) {
        size_t room = (b->size + size) * 2;
        uint8_t *at = realloc(b->at, room);
        if (!at) { b->failed = true; return; }
        b->at = at;
        b->room = room;
    }
    if (size) memcpy(b->at + b->size, from, size);
    b->size += size;
}

void add_u32(struct bytes *b, uint32_t v) { add(b, &v, 4); }

static void add_size(struct bytes *b, size_t size) {
    add(b, (uint8_t[]){size >> 24, size >> 16, size >> 8, size}, 4);
}

void add_nal(struct bytes *b, const uint8_t *nal, size_t size) {
    add_size(b, size);
    add(b, nal, size);
}

// MARK: Bits

struct writer { struct bytes b; unsigned bits; };  // `bits`: how many the last byte has

static void u(struct writer *w, int count, uint32_t v) {
    while (count--) {
        if (!w->bits) add(&w->b, "", 1);
        if (w->b.failed) return;
        w->b.at[w->b.size - 1] |= (v >> count & 1) << (7 - w->bits);
        w->bits = (w->bits + 1) % 8;
    }
}

static void ue(struct writer *w, uint32_t v) {
    int size = 31 - __builtin_clz(v + 1);
    u(w, size, 0);
    u(w, size + 1, v + 1);
}

static void se(struct writer *w, int32_t v) { ue(w, v > 0 ? 2 * v - 1 : -2 * v); }

static void align(struct writer *w) { w->bits = 0; }

static void trailing(struct writer *w) { u(w, 1, 1); align(w); }

struct reader { const uint8_t *at; size_t size, bit; };  // bits past the end are 0

static uint32_t get(struct reader *r, int count) {
    uint32_t v = 0;
    for (; count--; r->bit++) v = v << 1 | (r->bit / 8 < r->size ? r->at[r->bit / 8] >> (7 - r->bit % 8) & 1 : 0);
    return v;
}

static uint32_t get_ue(struct reader *r) {
    int zeros = 0;
    while (!get(r, 1)) if (++zeros > 31) return 0;
    return (1u << zeros) - 1 + get(r, zeros);
}

static int bits_for(uint32_t values) { return values > 1 ? 32 - __builtin_clz(values - 1) : 0; }

// A NAL unit without its emulation prevention: no 3 after two zeros. At most `most` bytes of it.
static struct bytes unescape(const uint8_t *nal, size_t size, size_t most) {
    struct bytes out = {malloc(size < most ? size : most), 0, size < most ? size : most, false};
    if (!out.at) return out.failed = true, out;
    int zeros = 0;
    for (size_t k = 0; k < size && out.size < most; k++) {
        if (zeros >= 2 && nal[k] == 3) { zeros = 0; continue; }
        zeros = nal[k] ? 0 : zeros + 1;
        out.at[out.size++] = nal[k];
    }
    return out;
}

// Adds a NAL unit with it, after its size: big-endian for a picture's, as MP4 has them, or as `video.m` reads parameter sets.
static void escape(struct bytes *out, const uint8_t *raw, size_t size, bool parameters) {
    const size_t start = out->size;
    add_u32(out, 0);
    // The most it can grow by, so that it needs no check for each byte.
    const size_t most = size + size / 2 + 1;
    if (out->room - out->size < most) {
        uint8_t *at = realloc(out->at, out->size + most);
        if (!at) { out->failed = true; return; }
        out->at = at;
        out->room = out->size + most;
    }
    int zeros = 0;
    for (size_t k = 0; k < size; k++) {
        if (zeros >= 2 && raw[k] <= 3) { out->at[out->size++] = 3; zeros = 0; }
        zeros = raw[k] ? 0 : zeros + 1;
        out->at[out->size++] = raw[k];
    }
    if (out->failed) return;
    const uint32_t n = out->size - start - 4;
    if (parameters) memcpy(out->at + start, &n, 4);
    else for (int k = 0; k < 4; k++) out->at[start + k] = n >> (24 - 8 * k);
}

static void end_parameters(struct bytes *out, struct writer *w) {
    trailing(w);
    if (w->b.failed) out->failed = true;
    else escape(out, w->b.at, w->b.size, true);
    free(w->b.at);
    *w = (struct writer){0};
}

// MARK: H.264

static const uint8_t zigzag4[16] = {0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15};
static const uint8_t zigzag8[64] = {0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
                                    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63};

static void scaling_list(struct writer *w, const uint8_t *list, const uint8_t *order, int count) {
    int last = 8;
    u(w, 1, 1);
    for (int k = 0; k < count; k++) {
        int8_t delta = list[order[k]] - last;
        se(w, delta);
        last = list[order[k]];
    }
}

static bool flat(const void *list, size_t size) {
    for (size_t k = 0; k < size; k++) if (((const uint8_t *)list)[k] != 16) return false;
    return true;
}

int h264_parameters(struct bytes *out, const VAPictureParameterBufferH264 *p, const VAIQMatrixBufferH264 *m, int profile_idc, unsigned pps, const int defaults[2]) {
    struct writer w = {0};
    const unsigned mbs = (p->picture_width_in_mbs_minus1 + 1) * (p->picture_height_in_mbs_minus1 + 1);
    u(&w, 8, 0x67);
    u(&w, 8, profile_idc);
    u(&w, 8, profile_idc == 66 ? 0xc0 : 0);
    u(&w, 8, mbs > 36864 ? 62 : 52);
    ue(&w, 0);
    if (profile_idc >= 100) {
        ue(&w, p->seq_fields.bits.chroma_format_idc);
        ue(&w, p->bit_depth_luma_minus8);
        ue(&w, p->bit_depth_chroma_minus8);
        u(&w, 2, 0);  // no lossless bypass, and the scaling lists are in the PPS
    }
    ue(&w, p->seq_fields.bits.log2_max_frame_num_minus4);
    ue(&w, p->seq_fields.bits.pic_order_cnt_type);
    if (p->seq_fields.bits.pic_order_cnt_type == 0) ue(&w, p->seq_fields.bits.log2_max_pic_order_cnt_lsb_minus4);
    else if (p->seq_fields.bits.pic_order_cnt_type == 1) {
        u(&w, 1, p->seq_fields.bits.delta_pic_order_always_zero_flag);
        ue(&w, 0), ue(&w, 0), ue(&w, 0);  // shortcut: VA-API doesn't say, and only the order B-frames predict from depends on it
    }
    ue(&w, p->num_ref_frames);
    u(&w, 1, p->seq_fields.bits.gaps_in_frame_num_value_allowed_flag);
    ue(&w, p->picture_width_in_mbs_minus1);
    const int interlaced = !p->seq_fields.bits.frame_mbs_only_flag;
    ue(&w, (p->picture_height_in_mbs_minus1 + 1) / (1 + interlaced) - 1);
    u(&w, 1, !interlaced);
    if (interlaced) u(&w, 1, p->seq_fields.bits.mb_adaptive_frame_field_flag);
    u(&w, 1, p->seq_fields.bits.direct_8x8_inference_flag);
    u(&w, 2, 0);  // no cropping, no VUI
    end_parameters(out, &w);

    u(&w, 8, 0x68);
    ue(&w, pps);
    ue(&w, 0);
    u(&w, 1, p->pic_fields.bits.entropy_coding_mode_flag);
    u(&w, 1, p->pic_fields.bits.pic_order_present_flag);
    ue(&w, 0);  // slice groups: only the Baseline profile, which isn't offered, has more
    ue(&w, defaults[0]);
    ue(&w, defaults[1]);
    u(&w, 1, p->pic_fields.bits.weighted_pred_flag);
    u(&w, 2, p->pic_fields.bits.weighted_bipred_idc);
    se(&w, p->pic_init_qp_minus26);
    se(&w, p->pic_init_qs_minus26);
    se(&w, p->chroma_qp_index_offset);
    u(&w, 1, p->pic_fields.bits.deblocking_filter_control_present_flag);
    u(&w, 1, p->pic_fields.bits.constrained_intra_pred_flag);
    u(&w, 1, p->pic_fields.bits.redundant_pic_cnt_present_flag);
    if (profile_idc >= 100) {
        const int large = p->pic_fields.bits.transform_8x8_mode_flag;
        const bool lists = m && !(flat(m->ScalingList4x4, sizeof m->ScalingList4x4) && (!large || flat(m->ScalingList8x8, sizeof m->ScalingList8x8)));
        u(&w, 1, large);
        u(&w, 1, lists);
        for (int k = 0; lists && k < 6; k++) scaling_list(&w, m->ScalingList4x4[k], zigzag4, 16);
        for (int k = 0; lists && large && k < 2; k++) scaling_list(&w, m->ScalingList8x8[k], zigzag8, 64);
        se(&w, p->second_chroma_qp_index_offset);
    }
    end_parameters(out, &w);
    return 2;
}

bool h264_slice(const uint8_t *nal, size_t size, const VAPictureParameterBufferH264 *p, const VASliceParameterBufferH264 *s, unsigned *pps, int defaults[2]) {
    struct bytes head = unescape(nal, size, 64);
    if (head.failed || head.size < 4) return free(head.at), false;
    struct reader r = {head.at, head.size, 0};
    get(&r, 3);
    const unsigned kind = get(&r, 5);
    get_ue(&r);  // first_mb_in_slice
    const unsigned type = get_ue(&r) % 5;
    *pps = get_ue(&r);
    get(&r, p->seq_fields.bits.log2_max_frame_num_minus4 + 4);
    bool field = false;
    if (!p->seq_fields.bits.frame_mbs_only_flag && (field = get(&r, 1))) get(&r, 1);
    if (kind == 5) get_ue(&r);
    if (p->seq_fields.bits.pic_order_cnt_type == 0) {
        get(&r, p->seq_fields.bits.log2_max_pic_order_cnt_lsb_minus4 + 4);
        if (p->pic_fields.bits.pic_order_present_flag && !field) get_ue(&r);
    } else if (p->seq_fields.bits.pic_order_cnt_type == 1 && !p->seq_fields.bits.delta_pic_order_always_zero_flag) {
        get_ue(&r);
        if (p->pic_fields.bits.pic_order_present_flag && !field) get_ue(&r);
    }
    if (p->pic_fields.bits.redundant_pic_cnt_present_flag) get_ue(&r);
    if (type == 1) get(&r, 1);
    if ((type == 0 || type == 1 || type == 3) && !get(&r, 1)) {
        defaults[0] = s->num_ref_idx_l0_active_minus1;
        if (type == 1) defaults[1] = s->num_ref_idx_l1_active_minus1;
    }
    free(head.at);
    return *pps < 256 && !field;  // shortcut: no fields that are pictures of their own (rare: old TV), until somebody needs them
}

// MARK: H.265

static void profile_tier_level(struct writer *w, const VAPictureParameterBufferHEVC *p) {
    const int profile = p->bit_depth_luma_minus8 || p->bit_depth_chroma_minus8 ? 2 : 1;
    u(w, 3, 0);
    u(w, 5, profile);
    u(w, 32, 1u << (31 - profile) | (profile == 1 ? 1u << 29 : 0));
    u(w, 4, 9);  // progressive, whole frames
    u(w, 32, 0), u(w, 12, 0);
    u(w, 8, (unsigned)p->pic_width_in_luma_samples * p->pic_height_in_luma_samples > 8912896 ? 186 : 153);
    u(w, 16, 0);  // of the six lower temporal layers: nothing
}

static void layers(struct writer *w, const VAPictureParameterBufferHEVC *p) {
    u(w, 1, 0);
    ue(w, p->sps_max_dec_pic_buffering_minus1);
    ue(w, p->pic_fields.bits.NoPicReorderingFlag ? 0 : p->sps_max_dec_pic_buffering_minus1);
    ue(w, 0);
}

static void hevc_scaling(struct writer *w, const VAIQMatrixBufferHEVC *m) {
    // VA-API has the lists row by row, the stream along diagonals that go up.
    uint8_t order[2][64];
    for (int large = 0; large < 2; large++)
        for (int side = large ? 8 : 4, n = 0, sum = 0; sum < 2 * side - 1; sum++)
            for (int x = sum < side ? 0 : sum - side + 1; x <= sum && x < side; x++) order[large][n++] = (sum - x) * side + x;
    for (int size = 0; size < 4; size++) {
        for (int k = 0; k < (size == 3 ? 2 : 6); k++) {
            const uint8_t *list = size == 0 ? m->ScalingList4x4[k] : size == 1 ? m->ScalingList8x8[k] : size == 2 ? m->ScalingList16x16[k] : m->ScalingList32x32[k];
            int last = 8;
            u(w, 1, 1);
            if (size > 1) {
                last = size == 2 ? m->ScalingListDC16x16[k] : m->ScalingListDC32x32[k];
                se(w, last - 8);
            }
            for (int c = 0; c < (size ? 64 : 16); c++) {
                const int now = list[order[size > 0][c]];
                se(w, (int8_t)(now - last));
                last = now;
            }
        }
    }
}

int hevc_parameters(struct bytes *out, const VAPictureParameterBufferHEVC *p, const VAIQMatrixBufferHEVC *m, unsigned pps) {
    struct writer w = {0};
    u(&w, 16, 0x4001);
    u(&w, 4, 0), u(&w, 2, 3), u(&w, 6, 0), u(&w, 3, 6), u(&w, 1, 0), u(&w, 16, 0xffff);
    profile_tier_level(&w, p);
    layers(&w, p);
    u(&w, 6, 0), ue(&w, 0);
    u(&w, 2, 0);
    end_parameters(out, &w);

    u(&w, 16, 0x4201);
    u(&w, 4, 0), u(&w, 3, 6), u(&w, 1, 0);
    profile_tier_level(&w, p);
    ue(&w, 0);
    ue(&w, p->pic_fields.bits.chroma_format_idc);
    ue(&w, p->pic_width_in_luma_samples);
    ue(&w, p->pic_height_in_luma_samples);
    u(&w, 1, 0);
    ue(&w, p->bit_depth_luma_minus8);
    ue(&w, p->bit_depth_chroma_minus8);
    ue(&w, p->log2_max_pic_order_cnt_lsb_minus4);
    layers(&w, p);
    ue(&w, p->log2_min_luma_coding_block_size_minus3);
    ue(&w, p->log2_diff_max_min_luma_coding_block_size);
    ue(&w, p->log2_min_transform_block_size_minus2);
    ue(&w, p->log2_diff_max_min_transform_block_size);
    ue(&w, p->max_transform_hierarchy_depth_inter);
    ue(&w, p->max_transform_hierarchy_depth_intra);
    u(&w, 1, p->pic_fields.bits.scaling_list_enabled_flag);
    if (p->pic_fields.bits.scaling_list_enabled_flag) {
        u(&w, 1, m != NULL);
        if (m) hevc_scaling(&w, m);
    }
    u(&w, 1, p->pic_fields.bits.amp_enabled_flag);
    u(&w, 1, p->slice_parsing_fields.bits.sample_adaptive_offset_enabled_flag);
    u(&w, 1, p->pic_fields.bits.pcm_enabled_flag);
    if (p->pic_fields.bits.pcm_enabled_flag) {
        u(&w, 4, p->pcm_sample_bit_depth_luma_minus1);
        u(&w, 4, p->pcm_sample_bit_depth_chroma_minus1);
        ue(&w, p->log2_min_pcm_luma_coding_block_size_minus3);
        ue(&w, p->log2_diff_max_min_pcm_luma_coding_block_size);
        u(&w, 1, p->pic_fields.bits.pcm_loop_filter_disabled_flag);
    }
    ue(&w, 0);  // each slice has its own set of reference pictures: hevc_slice
    u(&w, 1, p->slice_parsing_fields.bits.long_term_ref_pics_present_flag);
    if (p->slice_parsing_fields.bits.long_term_ref_pics_present_flag) ue(&w, 0);
    u(&w, 1, p->slice_parsing_fields.bits.sps_temporal_mvp_enabled_flag);
    u(&w, 1, p->pic_fields.bits.strong_intra_smoothing_enabled_flag);
    u(&w, 2, 0);
    end_parameters(out, &w);

    u(&w, 16, 0x4401);
    ue(&w, pps);
    ue(&w, 0);
    u(&w, 1, p->slice_parsing_fields.bits.dependent_slice_segments_enabled_flag);
    u(&w, 1, p->slice_parsing_fields.bits.output_flag_present_flag);
    u(&w, 3, p->num_extra_slice_header_bits);
    u(&w, 1, p->pic_fields.bits.sign_data_hiding_enabled_flag);
    u(&w, 1, p->slice_parsing_fields.bits.cabac_init_present_flag);
    ue(&w, p->num_ref_idx_l0_default_active_minus1);
    ue(&w, p->num_ref_idx_l1_default_active_minus1);
    se(&w, p->init_qp_minus26);
    u(&w, 1, p->pic_fields.bits.constrained_intra_pred_flag);
    u(&w, 1, p->pic_fields.bits.transform_skip_enabled_flag);
    u(&w, 1, p->pic_fields.bits.cu_qp_delta_enabled_flag);
    if (p->pic_fields.bits.cu_qp_delta_enabled_flag) ue(&w, p->diff_cu_qp_delta_depth);
    se(&w, p->pps_cb_qp_offset);
    se(&w, p->pps_cr_qp_offset);
    u(&w, 1, p->slice_parsing_fields.bits.pps_slice_chroma_qp_offsets_present_flag);
    u(&w, 1, p->pic_fields.bits.weighted_pred_flag);
    u(&w, 1, p->pic_fields.bits.weighted_bipred_flag);
    u(&w, 1, p->pic_fields.bits.transquant_bypass_enabled_flag);
    u(&w, 1, p->pic_fields.bits.tiles_enabled_flag);
    u(&w, 1, p->pic_fields.bits.entropy_coding_sync_enabled_flag);
    if (p->pic_fields.bits.tiles_enabled_flag) {
        ue(&w, p->num_tile_columns_minus1);
        ue(&w, p->num_tile_rows_minus1);
        u(&w, 1, 0);
        for (int k = 0; k < p->num_tile_columns_minus1 && k < 19; k++) ue(&w, p->column_width_minus1[k]);
        for (int k = 0; k < p->num_tile_rows_minus1 && k < 21; k++) ue(&w, p->row_height_minus1[k]);
        u(&w, 1, p->pic_fields.bits.loop_filter_across_tiles_enabled_flag);
    }
    u(&w, 1, p->pic_fields.bits.pps_loop_filter_across_slices_enabled_flag);
    u(&w, 1, 1);
    u(&w, 1, p->slice_parsing_fields.bits.deblocking_filter_override_enabled_flag);
    u(&w, 1, p->slice_parsing_fields.bits.pps_disable_deblocking_filter_flag);
    if (!p->slice_parsing_fields.bits.pps_disable_deblocking_filter_flag) {
        se(&w, p->pps_beta_offset_div2);
        se(&w, p->pps_tc_offset_div2);
    }
    u(&w, 1, 0);
    u(&w, 1, p->slice_parsing_fields.bits.lists_modification_present_flag);
    ue(&w, p->log2_parallel_merge_level_minus2);
    u(&w, 1, p->slice_parsing_fields.bits.slice_segment_header_extension_present_flag);
    u(&w, 1, 0);
    end_parameters(out, &w);
    return 3;
}

static int by_order(const void *a, const void *b) {
    return ((const VAPictureHEVC *)a)->pic_order_cnt - ((const VAPictureHEVC *)b)->pic_order_cnt;
}

static void short_term_ref_pic_set(struct writer *w, const VAPictureParameterBufferHEVC *p) {
    VAPictureHEVC before[15], after[15];
    int n = 0, m = 0;
    const int now = p->CurrPic.pic_order_cnt;
    for (int k = 0; k < 15; k++) {
        const VAPictureHEVC *r = &p->ReferenceFrames[k];
        if (r->picture_id == VA_INVALID_SURFACE || r->flags & (VA_PICTURE_HEVC_INVALID | VA_PICTURE_HEVC_LONG_TERM_REFERENCE) || r->pic_order_cnt == now) continue;
        if (r->pic_order_cnt < now) before[n++] = *r;
        else after[m++] = *r;
    }
    qsort(before, n, sizeof *before, by_order);
    qsort(after, m, sizeof *after, by_order);
    const uint32_t used = VA_PICTURE_HEVC_RPS_ST_CURR_BEFORE | VA_PICTURE_HEVC_RPS_ST_CURR_AFTER;
    ue(w, n);
    ue(w, m);
    for (int k = n - 1, last = now; k >= 0; last = before[k--].pic_order_cnt) ue(w, last - before[k].pic_order_cnt - 1), u(w, 1, !!(before[k].flags & used));
    for (int k = 0, last = now; k < m; last = after[k++].pic_order_cnt) ue(w, after[k].pic_order_cnt - last - 1), u(w, 1, !!(after[k].flags & used));
}

bool hevc_slice(struct bytes *out, const uint8_t *nal, size_t size, const VAPictureParameterBufferHEVC *p, const VASliceParameterBufferHEVC *s, unsigned *pps) {
    struct bytes raw = unescape(nal, size, size);
    struct reader r = {raw.at, raw.size, 0};
    if (raw.failed || raw.size < 4) return free(raw.at), false;
    const unsigned kind = get(&r, 16) >> 9 & 63;
    const bool first = get(&r, 1);
    if (kind >= 16 && kind <= 23) get(&r, 1);
    *pps = get_ue(&r);
    if (!first) {
        const bool dependent = p->slice_parsing_fields.bits.dependent_slice_segments_enabled_flag && get(&r, 1);
        const unsigned block = 1u << (p->log2_min_luma_coding_block_size_minus3 + 3 + p->log2_diff_max_min_luma_coding_block_size);
        get(&r, bits_for((p->pic_width_in_luma_samples + block - 1) / block * ((p->pic_height_in_luma_samples + block - 1) / block)));
        if (dependent) goto same;
    }
    if (kind == 19 || kind == 20) goto same;  // it refers to none
    get(&r, p->num_extra_slice_header_bits);
    get_ue(&r);
    if (p->slice_parsing_fields.bits.output_flag_present_flag) get(&r, 1);
    get(&r, p->log2_max_pic_order_cnt_lsb_minus4 + 4);
    const size_t set = r.bit;
    if (get(&r, 1)) get(&r, bits_for(p->num_short_term_ref_pic_sets));
    else r.bit += p->st_rps_bits;
    // The SPS's own long-term pictures aren't known, and the new one has none.
    if (p->slice_parsing_fields.bits.long_term_ref_pics_present_flag && p->num_long_term_ref_pic_sps && get_ue(&(struct reader){r.at, r.size, r.bit})) return free(raw.at), false;
    // The header ends with a 1 and zeros up to a whole byte.
    size_t end = s->slice_data_byte_offset;
    if (end > raw.size || end * 8 <= r.bit || !raw.at[end - 1]) return free(raw.at), false;
    const size_t stop = end * 8 - 1 - __builtin_ctz(raw.at[end - 1]);
    if (stop < r.bit) return free(raw.at), false;

    struct writer w = {0};
    struct reader from = {raw.at, raw.size, 0};
    while (from.bit < set) u(&w, 1, get(&from, 1));
    u(&w, 1, 0);
    short_term_ref_pic_set(&w, p);
    if (p->slice_parsing_fields.bits.long_term_ref_pics_present_flag && p->num_long_term_ref_pic_sps) get_ue(&r);  // num_long_term_sps: 0
    while (r.bit < stop) u(&w, 1, get(&r, 1));
    trailing(&w);
    add(&w.b, raw.at + end, raw.size - end);
    const bool ok = !w.b.failed;
    if (ok) escape(out, w.b.at, w.b.size, false);
    free(w.b.at);
    free(raw.at);
    return ok;
same:
    free(raw.at);
    add_nal(out, nal, size);
    return true;
}

// MARK: VP9

int vp9_parameters(struct bytes *out, const VADecPictureParameterBufferVP9 *p) {
    const unsigned depth = p->bit_depth ? p->bit_depth : 8;
    // A version and flags, the profile, the level (5.2), the depth with 4:2:0, unknown colors, and nothing more.
    const uint8_t box[] = {1, 0, 0, 0, p->profile, 52, depth << 4 | 1 << 1, 2, 2, 2, 0, 0};
    add_u32(out, sizeof box);
    add(out, box, sizeof box);
    return 1;
}

// MARK: AV1. Nothing of a frame's header reaches a driver as it was, so this writes one that means the same.

enum { obu_sequence = 1, obu_frame_header = 3, obu_tile_group = 4, key_frame = 0, intra_only = 2, switch_frame = 3, no_primary = 7 };

static void su(struct writer *w, int bits, int v) { u(w, bits, (uint32_t)v & ((1u << bits) - 1)); }

static void ns(struct writer *w, uint32_t n, uint32_t v) {
    const int size = 32 - __builtin_clz(n);
    const uint32_t m = (1u << size) - n;
    if (v < m) u(w, size - 1, v);
    else u(w, size, v + m);
}

static void obu(struct bytes *out, int type, struct writer *w) {
    if (w->b.failed) out->failed = true;
    add(out, (uint8_t[]){type << 3 | 2}, 1);
    size_t size = w->b.size;
    do add(out, (uint8_t[]){(size & 127) | (size > 127) << 7}, 1); while (size >>= 7);
    add(out, w->b.at, w->b.size);
    free(w->b.at);
    *w = (struct writer){0};
}

static void sequence_header(struct bytes *out, const VADecPictureParameterBufferAV1 *p) {
    struct writer w = {0};
    const bool order = p->seq_info_fields.fields.enable_order_hint;
    u(&w, 3, p->profile);
    u(&w, 1, p->seq_info_fields.fields.still_picture);
    u(&w, 3, 0);
    u(&w, 5, 0), u(&w, 12, 0);
    u(&w, 5, (p->frame_width_minus1 + 1) * (p->frame_height_minus1 + 1) > 8912896 ? 17 : 13);
    u(&w, 1, 0);
    u(&w, 4, 15), u(&w, 4, 15);
    u(&w, 16, p->frame_width_minus1);
    u(&w, 16, p->frame_height_minus1);
    u(&w, 1, 0);
    u(&w, 1, p->seq_info_fields.fields.use_128x128_superblock);
    u(&w, 1, p->seq_info_fields.fields.enable_filter_intra);
    u(&w, 1, p->seq_info_fields.fields.enable_intra_edge_filter);
    u(&w, 1, p->seq_info_fields.fields.enable_interintra_compound);
    u(&w, 1, p->seq_info_fields.fields.enable_masked_compound);
    u(&w, 1, 1);  // warped motion, which each frame has its own say in, as in what else is on here
    u(&w, 1, p->seq_info_fields.fields.enable_dual_filter);
    u(&w, 1, order);
    if (order) u(&w, 1, p->seq_info_fields.fields.enable_jnt_comp), u(&w, 1, 1);
    u(&w, 1, 1), u(&w, 1, 1);
    if (order) u(&w, 3, p->order_hint_bits_minus_1);
    u(&w, 1, 1);
    u(&w, 1, p->seq_info_fields.fields.enable_cdef);
    u(&w, 1, 1);
    u(&w, 1, p->bit_depth_idx > 0);
    u(&w, 1, p->seq_info_fields.fields.mono_chrome);
    u(&w, 1, 0);
    u(&w, 1, p->seq_info_fields.fields.color_range);
    if (!p->seq_info_fields.fields.mono_chrome) u(&w, 2, 0), u(&w, 1, 1);
    u(&w, 1, p->seq_info_fields.fields.film_grain_params_present);
    trailing(&w);
    obu(out, obu_sequence, &w);
}

int av1_parameters(struct bytes *out, const VADecPictureParameterBufferAV1 *p) {
    struct bytes sequence = {0};
    sequence_header(&sequence, p);
    const uint8_t box[4] = {0x81, p->profile << 5 | 13, (p->bit_depth_idx > 0) << 6 | p->seq_info_fields.fields.mono_chrome << 4 | 3 << 2, 0};
    add_u32(out, sizeof box + sequence.size);
    add(out, box, sizeof box);
    add(out, sequence.at, sequence.size);
    out->failed |= sequence.failed;
    free(sequence.at);
    return 1;
}

static int log2_up(int size, int target) {
    int k = 0;
    while (size << k < target) k++;
    return k;
}

static int coded_width(const VADecPictureParameterBufferAV1 *p) {
    const int width = p->frame_width_minus1 + 1, by = p->superres_scale_denominator;
    return p->pic_info_fields.bits.use_superres ? (width * 8 + by / 2) / by : width;
}

// One direction of a uniform layout: the bits that say how many tiles there are.
static bool uniform_tiles(struct writer *w, int blocks, int tiles, int least, int most) {
    int k = least;
    while (k < most && (blocks + (blocks + (1 << k) - 1 >> k) - 1) / (blocks + (1 << k) - 1 >> k) != tiles) k++;
    if ((blocks + (blocks + (1 << k) - 1 >> k) - 1) / (blocks + (1 << k) - 1 >> k) != tiles) return false;
    for (int n = least; n < k; n++) u(w, 1, 1);
    if (k < most) u(w, 1, 0);
    return true;
}

static bool tile_info(struct writer *w, const VADecPictureParameterBufferAV1 *p) {
    const int shift = p->seq_info_fields.fields.use_128x128_superblock ? 5 : 4;
    const int cols = 2 * (coded_width(p) + 7 >> 3), rows = 2 * (p->frame_height_minus1 + 8 >> 3);
    const int sb_cols = cols + (1 << shift) - 1 >> shift, sb_rows = rows + (1 << shift) - 1 >> shift;
    const int widest = 4096 >> (shift + 2);
    int area = 4096 * 2304 >> 2 * (shift + 2);
    const int least_cols = log2_up(widest, sb_cols), most_cols = log2_up(1, sb_cols < 64 ? sb_cols : 64), most_rows = log2_up(1, sb_rows < 64 ? sb_rows : 64);
    int least = log2_up(area, sb_rows * sb_cols);
    if (least < least_cols) least = least_cols;
    if (!p->tile_cols || !p->tile_rows || p->tile_cols > 64 || p->tile_rows > 64) return false;
    u(w, 1, p->pic_info_fields.bits.uniform_tile_spacing_flag);
    if (p->pic_info_fields.bits.uniform_tile_spacing_flag) {
        if (!uniform_tiles(w, sb_cols, p->tile_cols, least_cols, most_cols)) return false;
        int k = least_cols;
        while (k < most_cols && (sb_cols + (sb_cols + (1 << k) - 1 >> k) - 1) / (sb_cols + (1 << k) - 1 >> k) != p->tile_cols) k++;
        if (!uniform_tiles(w, sb_rows, p->tile_rows, least > k ? least - k : 0, most_rows)) return false;
    } else {
        int wide = 0;
        for (int k = 0, at = 0; k < p->tile_cols; k++) {
            const int most = sb_cols - at < widest ? sb_cols - at : widest, size = k < 63 && k + 1 < p->tile_cols ? p->width_in_sbs_minus_1[k] + 1 : sb_cols - at;
            if (size < 1 || size > most) return false;
            ns(w, most, size - 1);
            if (size > wide) wide = size;
            at += size;
        }
        area = least ? sb_rows * sb_cols >> (least + 1) : sb_rows * sb_cols;
        const int highest = area / wide > 1 ? area / wide : 1;
        for (int k = 0, at = 0; k < p->tile_rows; k++) {
            const int most = sb_rows - at < highest ? sb_rows - at : highest, size = k < 63 && k + 1 < p->tile_rows ? p->height_in_sbs_minus_1[k] + 1 : sb_rows - at;
            if (size < 1 || size > most) return false;
            ns(w, most, size - 1);
            at += size;
        }
    }
    const int bits = log2_up(1, p->tile_cols) + log2_up(1, p->tile_rows);
    if (bits) u(w, bits, p->context_update_tile_id), u(w, 2, 3);
    return true;
}

static void delta_q(struct writer *w, int v) {
    u(w, 1, v != 0);
    if (v) su(w, 7, v);
}

static int distance(const VADecPictureParameterBufferAV1 *p, int a, int b) {
    const int sign = 1 << p->order_hint_bits_minus_1, d = a - b;
    return (d & (sign - 1)) - (d & sign);
}

static bool skip_mode_allowed(const VADecPictureParameterBufferAV1 *p, const struct av1_slots *slots, const int *slot) {
    int before = -1, after = -1, before2 = -1;
    for (int k = 0; k < 7; k++) {
        const int hint = slots->order_hint[slot[k]], d = distance(p, hint, p->order_hint);
        if (d < 0 && (before < 0 || distance(p, hint, before) > 0)) before = hint;
        if (d > 0 && (after < 0 || distance(p, hint, after) < 0)) after = hint;
    }
    if (before < 0 || after >= 0) return before >= 0;
    for (int k = 0; k < 7; k++) {
        const int hint = slots->order_hint[slot[k]];
        if (distance(p, hint, before) < 0 && (before2 < 0 || distance(p, hint, before2) > 0)) before2 = hint;
    }
    return before2 >= 0;
}

static uint32_t recenter(uint32_t r, uint32_t v) { return v > 2 * r ? v : v >= r ? (v - r) * 2 : (r - v) * 2 - 1; }

static void global_param(struct writer *w, const VADecPictureParameterBufferAV1 *p, int type, int k, int now, int before) {
    int size = 12, precision = 15;
    if (k < 2) {
        const int coarse = !p->pic_info_fields.bits.allow_high_precision_mv;
        size = type == VAAV1TransformationTranslation ? 9 - coarse : 12;
        precision = type == VAAV1TransformationTranslation ? 3 - coarse : 6;
    }
    const int one = k % 3 == 2 ? 1 << precision : 0, most = 1 << size;
    const uint32_t range = 2 * most + 1, r = (before >> (16 - precision)) - one + most, v = (now >> (16 - precision)) - one + most;
    const uint32_t code = 2 * r <= range ? recenter(r, v) : recenter(range - 1 - r, range - 1 - v);
    for (uint32_t i = 0, from = 0;; i++) {
        const int bits = i ? 2 + i : 3;
        if (range <= from + (3u << bits)) { ns(w, range - from, code - from); return; }
        const bool more = code >= from + (1u << bits);
        u(w, 1, more);
        if (!more) { u(w, bits, code - from); return; }
        from += 1u << bits;
    }
}

static void film_grain(struct writer *w, const VADecPictureParameterBufferAV1 *p) {
    const VAFilmGrainStructAV1 *g = &p->film_grain_info;
    const bool mono = p->seq_info_fields.fields.mono_chrome, from_luma = !mono && g->film_grain_info_fields.bits.chroma_scaling_from_luma;
    u(w, 1, g->film_grain_info_fields.bits.apply_grain);
    if (!g->film_grain_info_fields.bits.apply_grain) return;
    u(w, 16, g->grain_seed);
    if (p->pic_info_fields.bits.frame_type == 1) u(w, 1, 1);
    u(w, 4, g->num_y_points);
    for (int k = 0; k < g->num_y_points && k < 14; k++) u(w, 8, g->point_y_value[k]), u(w, 8, g->point_y_scaling[k]);
    if (!mono) u(w, 1, from_luma);
    const bool chroma = !mono && !from_luma && g->num_y_points;
    const int cb = chroma ? g->num_cb_points : 0, cr = chroma ? g->num_cr_points : 0;
    if (chroma) {
        u(w, 4, cb);
        for (int k = 0; k < cb && k < 10; k++) u(w, 8, g->point_cb_value[k]), u(w, 8, g->point_cb_scaling[k]);
        u(w, 4, cr);
        for (int k = 0; k < cr && k < 10; k++) u(w, 8, g->point_cr_value[k]), u(w, 8, g->point_cr_scaling[k]);
    }
    u(w, 2, g->film_grain_info_fields.bits.grain_scaling_minus_8);
    const int lag = g->film_grain_info_fields.bits.ar_coeff_lag, count = 2 * lag * (lag + 1);
    u(w, 2, lag);
    for (int k = 0; g->num_y_points && k < count; k++) u(w, 8, g->ar_coeffs_y[k] + 128);
    for (int k = 0; (from_luma || cb) && k < count + (g->num_y_points > 0); k++) u(w, 8, g->ar_coeffs_cb[k] + 128);
    for (int k = 0; (from_luma || cr) && k < count + (g->num_y_points > 0); k++) u(w, 8, g->ar_coeffs_cr[k] + 128);
    u(w, 2, g->film_grain_info_fields.bits.ar_coeff_shift_minus_6);
    u(w, 2, g->film_grain_info_fields.bits.grain_scale_shift);
    if (cb) u(w, 8, g->cb_mult), u(w, 8, g->cb_luma_mult), u(w, 9, g->cb_offset);
    if (cr) u(w, 8, g->cr_mult), u(w, 8, g->cr_luma_mult), u(w, 9, g->cr_offset);
    u(w, 1, g->film_grain_info_fields.bits.overlap_flag);
    u(w, 1, g->film_grain_info_fields.bits.clip_to_restricted_range);
}

bool av1_has(const VASurfaceID places[8], VASurfaceID surface) {
    for (int k = 0; k < 8; k++) if (places[k] == surface) return true;
    return false;
}

bool av1_frame(struct bytes *out, const VADecPictureParameterBufferAV1 *p, struct av1_slots *slots, const VASurfaceID needed[8], bool *kept) {
    static const int identity[6] = {0, 0, 1 << 16, 0, 0, 1 << 16};
    const int type = p->pic_info_fields.bits.frame_type, hint_bits = p->seq_info_fields.fields.enable_order_hint ? p->order_hint_bits_minus_1 + 1 : 0;
    const bool intra = type == key_frame || type == intra_only, shown = p->pic_info_fields.bits.show_frame, mono = p->seq_info_fields.fields.mono_chrome;
    const bool resilient = type == switch_frame || (type == key_frame && shown) || p->pic_info_fields.bits.error_resilient_mode;
    const bool screen = p->pic_info_fields.bits.allow_screen_content_tools, intrabc = p->pic_info_fields.bits.allow_intrabc;

    // VA-API doesn't say which of its places the picture will take, only what's in them before it. The decoder's own
    // places needn't be the same: the picture goes where nothing is that others may still refer to.
    int slot[7] = {0}, refresh = 0;
    for (int k = 0; k < 8; k++) if (slots->surface[k] == p->current_frame) slots->surface[k] = VA_INVALID_SURFACE;
    for (int k = 0; !intra && k < 7; k++) {
        const VASurfaceID s = p->ref_frame_map[p->ref_frame_idx[k] & 7];
        while (slot[k] < 8 && slots->surface[slot[k]] != s) slot[k]++;
        if (s == VA_INVALID_SURFACE || slot[k] == 8) return false;
    }
    if (type == switch_frame || (type == key_frame && shown)) refresh = 255;
    for (int k = 0; !refresh && k < 8; k++) {
        bool taken = slots->surface[k] != VA_INVALID_SURFACE && av1_has(needed, slots->surface[k]);
        for (int n = 0; n < k; n++) taken &= slots->surface[k] != slots->surface[n];
        if (!taken) refresh = 1 << k;
    }
    *kept = refresh;

    struct writer w = {0};
    u(&w, 1, 0);
    u(&w, 2, type);
    u(&w, 1, shown);
    if (!shown) u(&w, 1, p->pic_info_fields.bits.showable_frame);
    if (type != switch_frame && !(type == key_frame && shown)) u(&w, 1, resilient);
    u(&w, 1, p->pic_info_fields.bits.disable_cdf_update);
    u(&w, 1, screen);
    if (screen) u(&w, 1, p->pic_info_fields.bits.force_integer_mv);
    if (type != switch_frame) u(&w, 1, 0);
    u(&w, hint_bits, p->order_hint);
    const int primary = intra || resilient ? no_primary : p->primary_ref_frame;
    if (!intra && !resilient) u(&w, 3, primary);
    if (refresh != 255) u(&w, 8, refresh);
    if ((!intra || refresh != 255) && resilient) for (int k = 0; k < 8 && hint_bits; k++) u(&w, hint_bits, slots->order_hint[k]);
    if (!intra) {
        if (hint_bits) u(&w, 1, 0);
        for (int k = 0; k < 7; k++) u(&w, 3, slot[k]);
    }
    if (type == switch_frame) u(&w, 16, p->frame_width_minus1), u(&w, 16, p->frame_height_minus1);
    u(&w, 1, p->pic_info_fields.bits.use_superres);
    if (p->pic_info_fields.bits.use_superres) u(&w, 3, p->superres_scale_denominator - 9);
    u(&w, 1, 0);
    if (intra) {
        if (screen && coded_width(p) == p->frame_width_minus1 + 1) u(&w, 1, intrabc);
    } else {
        if (!p->pic_info_fields.bits.force_integer_mv) u(&w, 1, p->pic_info_fields.bits.allow_high_precision_mv);
        u(&w, 1, p->interp_filter == 4);
        if (p->interp_filter != 4) u(&w, 2, p->interp_filter);
        u(&w, 1, p->pic_info_fields.bits.is_motion_mode_switchable);
        if (!resilient && hint_bits) u(&w, 1, p->pic_info_fields.bits.use_ref_frame_mvs);
    }
    if (!p->pic_info_fields.bits.disable_cdf_update) u(&w, 1, p->pic_info_fields.bits.disable_frame_end_update_cdf);
    if (!tile_info(&w, p)) return free(w.b.at), false;

    u(&w, 8, p->base_qindex);
    delta_q(&w, p->y_dc_delta_q);
    if (!mono) {
        const bool differ = p->u_dc_delta_q != p->v_dc_delta_q || p->u_ac_delta_q != p->v_ac_delta_q;
        u(&w, 1, differ);
        delta_q(&w, p->u_dc_delta_q), delta_q(&w, p->u_ac_delta_q);
        if (differ) delta_q(&w, p->v_dc_delta_q), delta_q(&w, p->v_ac_delta_q);
    }
    u(&w, 1, p->qmatrix_fields.bits.using_qmatrix);
    if (p->qmatrix_fields.bits.using_qmatrix) {
        u(&w, 4, p->qmatrix_fields.bits.qm_y), u(&w, 4, p->qmatrix_fields.bits.qm_u);
        u(&w, 4, p->qmatrix_fields.bits.qm_v);
    }

    const VASegmentationStructAV1 *seg = &p->seg_info;
    const bool segments = seg->segment_info_fields.bits.enabled;
    u(&w, 1, segments);
    if (segments) {
        if (primary != no_primary) {
            u(&w, 1, seg->segment_info_fields.bits.update_map);
            if (seg->segment_info_fields.bits.update_map) u(&w, 1, seg->segment_info_fields.bits.temporal_update);
            u(&w, 1, seg->segment_info_fields.bits.update_data);
        }
        static const uint8_t bits[8] = {8, 6, 6, 6, 6, 3, 0, 0};
        for (int k = 0; (primary == no_primary || seg->segment_info_fields.bits.update_data) && k < 64; k++) {
            const bool on = seg->feature_mask[k / 8] >> k % 8 & 1;
            u(&w, 1, on);
            if (on && k % 8 < 5) su(&w, bits[k % 8] + 1, seg->feature_data[k / 8][k % 8]);
            else if (on) u(&w, bits[k % 8], seg->feature_data[k / 8][k % 8]);
        }
    }
    bool lossless = !p->y_dc_delta_q && !p->u_dc_delta_q && !p->u_ac_delta_q && !p->v_dc_delta_q && !p->v_ac_delta_q;
    for (int k = 0; k < (segments ? 8 : 1); k++) lossless &= p->base_qindex + (segments && seg->feature_mask[k] & 1 ? seg->feature_data[k][0] : 0) <= 0;

    const bool changes_q = p->base_qindex && p->mode_control_fields.bits.delta_q_present_flag;
    if (p->base_qindex) u(&w, 1, changes_q);
    if (changes_q) {
        u(&w, 2, p->mode_control_fields.bits.log2_delta_q_res);
        if (!intrabc) u(&w, 1, p->mode_control_fields.bits.delta_lf_present_flag);
        if (!intrabc && p->mode_control_fields.bits.delta_lf_present_flag) u(&w, 2, p->mode_control_fields.bits.log2_delta_lf_res), u(&w, 1, p->mode_control_fields.bits.delta_lf_multi);
    }
    if (!lossless && !intrabc) {
        u(&w, 6, p->filter_level[0]), u(&w, 6, p->filter_level[1]);
        if (!mono && (p->filter_level[0] || p->filter_level[1])) u(&w, 6, p->filter_level_u), u(&w, 6, p->filter_level_v);
        u(&w, 3, p->loop_filter_info_fields.bits.sharpness_level);
        u(&w, 1, p->loop_filter_info_fields.bits.mode_ref_delta_enabled);
        if (p->loop_filter_info_fields.bits.mode_ref_delta_enabled) {
            u(&w, 1, 1);
            for (int k = 0; k < 8; k++) u(&w, 1, 1), su(&w, 7, p->ref_deltas[k]);
            for (int k = 0; k < 2; k++) u(&w, 1, 1), su(&w, 7, p->mode_deltas[k]);
        }
        if (p->seq_info_fields.fields.enable_cdef) {
            u(&w, 2, p->cdef_damping_minus_3), u(&w, 2, p->cdef_bits);
            for (int k = 0; k < 1 << (p->cdef_bits & 3); k++) {
                u(&w, 6, p->cdef_y_strengths[k]);
                if (!mono) u(&w, 6, p->cdef_uv_strengths[k]);
            }
        }
    }
    if (!(lossless && coded_width(p) == p->frame_width_minus1 + 1) && !intrabc) {
        static const uint8_t code[4] = {0, 2, 3, 1};
        const int y = p->loop_restoration_fields.bits.yframe_restoration_type, cb = p->loop_restoration_fields.bits.cbframe_restoration_type, cr = p->loop_restoration_fields.bits.crframe_restoration_type;
        const int shift = p->loop_restoration_fields.bits.lr_unit_shift;
        u(&w, 2, code[y]);
        if (!mono) u(&w, 2, code[cb]), u(&w, 2, code[cr]);
        if (y || (!mono && (cb || cr))) {
            if (p->seq_info_fields.fields.use_128x128_superblock) u(&w, 1, shift > 1);
            else {
                u(&w, 1, shift > 0);
                if (shift) u(&w, 1, shift > 1);
            }
            if (!mono && (cb || cr)) u(&w, 1, p->loop_restoration_fields.bits.lr_uv_shift);
        }
    }
    if (!lossless) u(&w, 1, p->mode_control_fields.bits.tx_mode == 2);
    if (!intra) {
        const bool two = p->mode_control_fields.bits.reference_select;
        u(&w, 1, two);
        if (two && hint_bits && skip_mode_allowed(p, slots, slot)) u(&w, 1, p->mode_control_fields.bits.skip_mode_present);
        if (!resilient) u(&w, 1, p->pic_info_fields.bits.allow_warped_motion);
    }
    u(&w, 1, p->mode_control_fields.bits.reduced_tx_set_used);

    int global[7][6];
    for (int k = 0; k < 7; k++) {
        memcpy(global[k], identity, sizeof identity);
        if (intra) continue;
        const int kind = p->wm[k].wmtype;
        const int *before = primary == no_primary ? identity : slots->global[slot[primary]][k];
        u(&w, 1, kind != VAAV1TransformationIdentity);
        if (kind == VAAV1TransformationIdentity) continue;
        u(&w, 1, kind == VAAV1TransformationRotzoom);
        if (kind != VAAV1TransformationRotzoom) u(&w, 1, kind == VAAV1TransformationTranslation);
        for (int n = 0; n < 6; n++) global[k][n] = p->wm[k].wmmat[n];
        static const uint8_t order[6] = {2, 3, 4, 5, 0, 1};
        for (int n = kind == VAAV1TransformationTranslation ? 4 : 0; n < 6; n++) {
            if (kind == VAAV1TransformationRotzoom && (n == 2 || n == 3)) continue;
            global_param(&w, p, kind, order[n], global[k][order[n]], before[order[n]]);
        }
    }
    if (p->seq_info_fields.fields.film_grain_params_present && (shown || p->pic_info_fields.bits.showable_frame)) film_grain(&w, p);
    trailing(&w);

    if (type == key_frame) sequence_header(out, p);
    obu(out, obu_frame_header, &w);
    for (int k = 0; k < 8; k++) {
        if (!(refresh >> k & 1)) continue;
        slots->surface[k] = p->current_frame;
        slots->order_hint[k] = p->order_hint;
        memcpy(slots->global[k], global, sizeof global);
    }
    return true;
}

// Each in a group of its own, which then needs no sizes.
void av1_tile(struct bytes *out, const VADecPictureParameterBufferAV1 *p, const uint8_t *tile, size_t size, unsigned number) {
    struct writer w = {0};
    const int bits = log2_up(1, p->tile_cols) + log2_up(1, p->tile_rows);
    if (p->tile_cols * p->tile_rows > 1) u(&w, 1, 1), u(&w, bits, number), u(&w, bits, number);
    align(&w);
    add(&w.b, tile, size);
    obu(out, obu_tile_group, &w);
}
