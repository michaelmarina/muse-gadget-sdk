/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
#include "avatar_jpeg.h"
#include "sdkconfig.h"

#include <string.h>
#include "esp_heap_caps.h"
#include "esp_log.h"

/* All of stb_image's memory in PSRAM: a progressive JPEG keeps every
 * coefficient until the end (2 bytes per sample), several MiB for 1024 px. */
#define STBI_MALLOC(n) heap_caps_malloc((n), MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT)
#define STBI_REALLOC(p, n) heap_caps_realloc((p), (n), MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT)
#define STBI_FREE(p) heap_caps_free(p)
#define STBI_ONLY_JPEG
#define STBI_NO_STDIO
#define STBI_NO_LINEAR
#define STBI_NO_HDR
#define STBI_NO_THREAD_LOCALS
#define STBI_MAX_DIMENSIONS 4096
#define STB_IMAGE_STATIC
#define STB_IMAGE_IMPLEMENTATION
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-function"
#pragma GCC diagnostic ignored "-Wunused-parameter"
#pragma GCC diagnostic ignored "-Wsign-compare"
#pragma GCC diagnostic ignored "-Wtype-limits"
#pragma GCC diagnostic ignored "-Wmisleading-indentation"
#pragma GCC diagnostic ignored "-Wunused-but-set-variable"
#include "stb_image.h"
#pragma GCC diagnostic pop

#if CONFIG_MUSE_CHARM
/* CHARM-POC: the paired Muse's still is a 3D render on a soft off-white
 * backdrop. Put it on black, like the clips (tools/muse/charm_pack.py uses
 * the same rule), so it blends into the round panel. The backdrop is bright
 * and neutral, the character warm or darker; only backdrop connected to the
 * image edge is removed, so neutral highlights inside the character stay. */
static uint8_t charm_alpha(const uint8_t *p)  /* 0..255 */
{
    int warm = (int)p[0] - p[2];
    int luma = (p[0] * 77 + p[1] * 150 + p[2] * 29) >> 8;
    int a = (warm - 5) * 255 / 14, b = (228 - luma) * 255 / 22;
    a = a > b ? a : b;
    return (uint8_t)(a < 0 ? 0 : a > 255 ? 255 : a);
}
static void charm_on_black(uint8_t *rgb, int w, int h)
{
    size_t n = (size_t)w * h;
    uint8_t *alpha = heap_caps_malloc(n, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    /* 1 backdrop, 2 its soft edge, 3 an enclosed patch that stays */
    uint8_t *mark = heap_caps_calloc(n, 1, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    uint32_t *queue = heap_caps_malloc(n * sizeof(uint32_t), MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    if (!alpha || !mark || !queue) goto out;
    for (size_t i = 0; i < n; i++) alpha[i] = charm_alpha(rgb + i * 3);
    size_t head = 0, tail = 0;
    for (int x = 0; x < w; x++) {
        size_t top = (size_t)x, bottom = (size_t)(h - 1) * w + x;
        if (alpha[top] < 128 && !mark[top]) { mark[top] = 1; queue[tail++] = top; }
        if (alpha[bottom] < 128 && !mark[bottom]) { mark[bottom] = 1; queue[tail++] = bottom; }
    }
    for (int y = 0; y < h; y++) {
        size_t left = (size_t)y * w, right = left + w - 1;
        if (alpha[left] < 128 && !mark[left]) { mark[left] = 1; queue[tail++] = left; }
        if (alpha[right] < 128 && !mark[right]) { mark[right] = 1; queue[tail++] = right; }
    }
    while (head < tail) {  /* flood fill through the backdrop */
        size_t i = queue[head++];
        int x = (int)(i % w), y = (int)(i / w);
        size_t nb[4]; int k = 0;
        if (x > 0) nb[k++] = i - 1;
        if (x < w - 1) nb[k++] = i + 1;
        if (y > 0) nb[k++] = i - w;
        if (y < h - 1) nb[k++] = i + w;
        for (int j = 0; j < k; j++)
            if (!mark[nb[j]] && alpha[nb[j]] < 128) { mark[nb[j]] = 1; queue[tail++] = nb[j]; }
    }
    /* Backdrop the character closes off (between the legs, above the feet's
     * shadow; between an arm and the body) isn't reached from the edge. An
     * enclosed patch goes too when it is more than a speck and the backdrop's
     * own colour; eye glints are specks, and darker or warmer patches stay. */
    uint64_t bs[3] = {0};
    for (size_t j = 0; j < tail; j++) for (int c = 0; c < 3; c++) bs[c] += rgb[queue[j] * 3 + c];
    int bd[3];
    for (int c = 0; c < 3; c++) bd[c] = tail ? (int)(bs[c] / tail) : 247;
    size_t speck = n / 1000;
    for (size_t s = 0; tail && s < n; s++) {
        if (mark[s] || alpha[s] >= 128) continue;
        size_t h0 = 0, t0 = 0; uint64_t cs[3] = {0};
        mark[s] = 3; queue[t0++] = s;
        while (h0 < t0) {
            size_t i = queue[h0++];
            for (int c = 0; c < 3; c++) cs[c] += rgb[i * 3 + c];
            int x = (int)(i % w), y = (int)(i / w);
            size_t nb[4]; int k = 0;
            if (x > 0) nb[k++] = i - 1;
            if (x < w - 1) nb[k++] = i + 1;
            if (y > 0) nb[k++] = i - w;
            if (y < h - 1) nb[k++] = i + w;
            for (int j = 0; j < k; j++)
                if (!mark[nb[j]] && alpha[nb[j]] < 128) { mark[nb[j]] = 3; queue[t0++] = nb[j]; }
        }
        int d = 0;
        for (int c = 0; c < 3; c++) { int e = (int)(cs[c] / t0) - bd[c]; d += e < 0 ? -e : e; }
        if (t0 > speck && d <= 30)
            for (size_t j = 0; j < t0; j++) mark[queue[j]] = 1;
    }
    /* A one-pixel band around the backdrop keeps its partial alpha. */
    for (size_t i = 0; i < n; i++) {
        if (mark[i] != 1) continue;
        int x = (int)(i % w), y = (int)(i / w);
        if (x > 0 && !mark[i - 1]) mark[i - 1] = 2;
        if (x < w - 1 && !mark[i + 1]) mark[i + 1] = 2;
        if (y > 0 && !mark[i - w]) mark[i - w] = 2;
        if (y < h - 1 && !mark[i + w]) mark[i + w] = 2;
    }
    for (size_t i = 0; i < n; i++) {
        unsigned a = mark[i] == 1 ? 0 : mark[i] == 2 ? alpha[i] : 255;
        if (a == 255) continue;
        uint8_t *p = rgb + i * 3;
        p[0] = (uint8_t)(p[0] * a / 255); p[1] = (uint8_t)(p[1] * a / 255); p[2] = (uint8_t)(p[2] * a / 255);
    }
out:
    heap_caps_free(alpha); heap_caps_free(mark); heap_caps_free(queue);
}
#endif

bool avatar_jpeg_decode(const uint8_t *bytes, size_t len, int max_edge, avatar_webp_result_t *out)
{
    *out = (avatar_webp_result_t){.error = "invalid_jpeg"};
    if (!bytes || len < 4 || len > 512 * 1024 || max_edge < 1 || max_edge > 466) return false;
    int sw = 0, sh = 0, n = 0;
    if (!stbi_info_from_memory(bytes, (int)len, &sw, &sh, &n)) {
        out->error = stbi_failure_reason() ? stbi_failure_reason() : "jpeg_header";
        return false;
    }
    /* stb_image has no scaled decode. A progressive JPEG holds every DCT
     * coefficient (2 bytes a sample, 1.5 samples a pixel at 4:2:0) until the
     * last scan, beside the RGB888 output: about 6 bytes a source pixel at
     * the peak, ~15 MiB for the stock 1600x1600 still. Refuse up front
     * rather than fail deep in the decoder. */
    size_t peak = (size_t)sw * sh * 6;
    if (peak > heap_caps_get_free_size(MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT)) {
        out->error = "no_memory";
        return false;
    }
    uint8_t *rgb = stbi_load_from_memory(bytes, (int)len, &sw, &sh, &n, 3);
    if (!rgb) {
        out->error = stbi_failure_reason() ? stbi_failure_reason() : "jpeg_decode";
        return false;
    }
    int longest = sw > sh ? sw : sh;
    int edge = longest < max_edge ? longest : max_edge;
    int w = sw * edge / longest, h = sh * edge / longest;
    if (w < 1) w = 1;
    if (h < 1) h = 1;
    uint16_t *px = muse_webp_malloc((size_t)w * h * 2);
    if (!px) {
        stbi_image_free(rgb);
        out->error = "no_memory";
        return false;
    }
#if CONFIG_MUSE_CHARM
    /* Downscaled RGB888 for the black-backdrop pass; without it, plain. */
    uint8_t *small = heap_caps_malloc((size_t)w * h * 3, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
#endif
    /* Area average over each output pixel's footprint: a 2-4x shrink without
     * the aliasing a bilinear sample would give. */
    for (int y = 0; y < h; y++) {
        int y0 = (int)((int64_t)y * sh / h), y1 = (int)((int64_t)(y + 1) * sh / h);
        if (y1 <= y0) y1 = y0 + 1;
        for (int x = 0; x < w; x++) {
            int x0 = (int)((int64_t)x * sw / w), x1 = (int)((int64_t)(x + 1) * sw / w);
            if (x1 <= x0) x1 = x0 + 1;
            uint32_t r = 0, g = 0, b = 0, k = 0;
            for (int yy = y0; yy < y1; yy++) {
                const uint8_t *p = rgb + ((size_t)yy * sw + x0) * 3;
                for (int xx = x0; xx < x1; xx++, p += 3, k++) { r += p[0]; g += p[1]; b += p[2]; }
            }
            r /= k; g /= k; b /= k;
#if CONFIG_MUSE_CHARM
            if (small) {
                uint8_t *q = small + ((size_t)y * w + x) * 3;
                q[0] = (uint8_t)r; q[1] = (uint8_t)g; q[2] = (uint8_t)b;
                continue;
            }
#endif
            px[(size_t)y * w + x] = (uint16_t)((r >> 3) << 11 | (g >> 2) << 5 | (b >> 3));
        }
    }
    stbi_image_free(rgb);
#if CONFIG_MUSE_CHARM
    if (small) {
        charm_on_black(small, w, h);
        for (size_t i = 0; i < (size_t)w * h; i++) {
            const uint8_t *q = small + i * 3;
            px[i] = (uint16_t)((q[0] >> 3) << 11 | (q[1] >> 2) << 5 | (q[2] >> 3));
        }
        heap_caps_free(small);
    }
#endif
    *out = (avatar_webp_result_t){px, w, h, peak + (size_t)w * h * 2, NULL};
    ESP_LOGI("link.avatar", "jpeg %dx%d (%d ch), shown %dx%d", sw, sh, n, w, h);
    return true;
}
