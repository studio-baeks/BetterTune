// FineTune/Audio/AU/Shim/AURenderShim.m
// BetterTune: see AURenderShim.h.
//
// The blocks are stored as retained `const void *` and called through `__unsafe_unretained`
// locals, so the render path emits no retain or release.

#import "AURenderShim.h"
#import <mach/mach_time.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>

struct BTAURenderContext {
    const void *renderBlock;   // retained AURenderBlock
    const void *pullBlock;     // retained AURenderPullInputBlock
    uint32_t maxFrames;
    const float *input[2];
    _Atomic uint64_t lastTicks;
    _Atomic uint64_t renderCount;
    _Atomic uint64_t pullCount;
};

static BTAURenderContext *bt_au_context_make(AURenderBlock renderBlock, uint32_t maxFrames);

BTAURenderContext *bt_au_context_create(AURenderBlock renderBlock, uint32_t maxFrames) {
    return bt_au_context_make(renderBlock, maxFrames);
}

BTAURenderContext *bt_au_context_create_for_unit(AUAudioUnit *unit, uint32_t maxFrames) {
    if (!unit.renderResourcesAllocated) return NULL;
    return bt_au_context_make(unit.renderBlock, maxFrames);
}

static BTAURenderContext *bt_au_context_make(AURenderBlock renderBlock, uint32_t maxFrames) {
    if (renderBlock == NULL || maxFrames == 0) return NULL;
    BTAURenderContext *ctx = calloc(1, sizeof(BTAURenderContext));
    if (ctx == NULL) return NULL;
    ctx->maxFrames = maxFrames;
    ctx->renderBlock = (__bridge_retained const void *)[renderBlock copy];

    AURenderPullInputBlock pull = ^AUAudioUnitStatus(AudioUnitRenderActionFlags *flags,
                                                     const AudioTimeStamp *timestamp,
                                                     AUAudioFrameCount frameCount,
                                                     NSInteger inputBusNumber,
                                                     AudioBufferList *inputData) {
        (void)flags; (void)timestamp;
        atomic_fetch_add_explicit(&ctx->pullCount, 1, memory_order_relaxed);
        if (inputBusNumber != 0 || inputData == NULL || frameCount > ctx->maxFrames) {
            return kAudio_ParamError;
        }
        const UInt32 bytes = frameCount * (UInt32)sizeof(float);
        const UInt32 n = inputData->mNumberBuffers < 2 ? inputData->mNumberBuffers : 2;
        for (UInt32 i = 0; i < n; i++) {
            const float *src = ctx->input[i];
            AudioBuffer *buf = &inputData->mBuffers[i];
            if (buf->mData != NULL) {
                if (src != NULL) memcpy(buf->mData, src, bytes);
                else memset(buf->mData, 0, bytes);
            } else if (src != NULL) {
                buf->mData = (void *)src;
            } else {
                return kAudio_ParamError;
            }
            buf->mDataByteSize = bytes;
            buf->mNumberChannels = 1;
        }
        return noErr;
    };
    ctx->pullBlock = (__bridge_retained const void *)[pull copy];
    return ctx;
}

void bt_au_context_destroy(BTAURenderContext *ctx) {
    if (ctx == NULL) return;
    if (ctx->renderBlock != NULL) {
        id released = (__bridge_transfer id)ctx->renderBlock;
        (void)released;
    }
    if (ctx->pullBlock != NULL) {
        id released = (__bridge_transfer id)ctx->pullBlock;
        (void)released;
    }
    free(ctx);
}

void bt_au_set_input(BTAURenderContext *ctx, const float *left, const float *right) {
    ctx->input[0] = left;
    ctx->input[1] = right;
}

OSStatus bt_au_render(BTAURenderContext *ctx,
                      uint32_t frames,
                      const AudioTimeStamp *timestamp,
                      AudioBufferList *abl) {
    __unsafe_unretained AURenderBlock render = (__bridge AURenderBlock)ctx->renderBlock;
    __unsafe_unretained AURenderPullInputBlock pull = (__bridge AURenderPullInputBlock)ctx->pullBlock;
    AudioUnitRenderActionFlags flags = 0;
    const uint64_t start = mach_absolute_time();
    const OSStatus status = render(&flags, timestamp, frames, 0, abl, pull);
    atomic_store_explicit(&ctx->lastTicks, mach_absolute_time() - start, memory_order_relaxed);
    atomic_fetch_add_explicit(&ctx->renderCount, 1, memory_order_relaxed);
    return status;
}

uint64_t bt_au_last_render_ticks(const BTAURenderContext *ctx) {
    return atomic_load_explicit(&((BTAURenderContext *)ctx)->lastTicks, memory_order_relaxed);
}

uint64_t bt_au_render_count(const BTAURenderContext *ctx) {
    return atomic_load_explicit(&((BTAURenderContext *)ctx)->renderCount, memory_order_relaxed);
}

uint64_t bt_au_pull_count(const BTAURenderContext *ctx) {
    return atomic_load_explicit(&((BTAURenderContext *)ctx)->pullCount, memory_order_relaxed);
}
