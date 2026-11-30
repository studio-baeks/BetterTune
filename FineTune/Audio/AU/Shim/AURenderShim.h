// FineTune/Audio/AU/Shim/AURenderShim.h
// BetterTune: C shim that holds an AURenderBlock and its pull-input block so Swift
// real-time code can render an Audio Unit without ObjC messaging or ARC traffic.
//
// Design: docs/design/mix-bus.md section 5 (C shim) and 9.3 (render on the audio thread).
//
// Threading: `bt_au_context_create` / `bt_au_context_destroy` run on a control thread.
// `bt_au_set_input` and `bt_au_render` are real-time safe: no allocation, no locks, no
// retain/release. The stats readers are safe from any thread.

#ifndef BT_AU_RENDER_SHIM_H
#define BT_AU_RENDER_SHIM_H

#import <AudioToolbox/AudioToolbox.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque render context. Imports into Swift as `OpaquePointer`.
typedef struct BTAURenderContext BTAURenderContext;

/// Creates a context around `renderBlock` (copied to the heap). Returns NULL on failure.
/// A block that comes from a Swift closure allocates on each call (see below); this entry
/// point is for tests and fakes. Real plugins use `bt_au_context_create_for_unit`.
/// `maxFrames` bounds the frame count the pull block accepts.
BTAURenderContext *_Nullable bt_au_context_create(AURenderBlock _Nonnull renderBlock,
                                                  uint32_t maxFrames);

/// Creates a context around the render block of an allocated Audio Unit. The block is read
/// here, in Objective-C, so it is called as the plugin's own block. Passing `unit.renderBlock`
/// through Swift instead wraps it in a Swift closure whose reabstraction thunk allocates on
/// every call, which the real-time path must not do. Returns NULL when the unit has not
/// allocated its render resources.
BTAURenderContext *_Nullable bt_au_context_create_for_unit(AUAudioUnit *_Nonnull unit,
                                                           uint32_t maxFrames);

/// Releases the blocks and frees the context. Safe on NULL. The caller guarantees no render
/// is in flight.
void bt_au_context_destroy(BTAURenderContext *_Nullable ctx);

/// Sets the planar stereo input the pull block serves on the next render. The pointers must
/// stay valid until the render returns. A NULL plane is served as silence.
void bt_au_set_input(BTAURenderContext *_Nonnull ctx,
                     const float *_Nullable left,
                     const float *_Nullable right);

/// Renders `frames` frames. `abl` is a planar (non-interleaved) buffer list whose `mData`
/// pointers receive the output. Plugins may substitute their own pointers: callers must
/// re-read `abl->mBuffers[i].mData` after the call. Returns the AU's OSStatus.
OSStatus bt_au_render(BTAURenderContext *_Nonnull ctx,
                      uint32_t frames,
                      const AudioTimeStamp *_Nonnull timestamp,
                      AudioBufferList *_Nonnull abl);

/// Mach ticks the most recent `bt_au_render` took.
uint64_t bt_au_last_render_ticks(const BTAURenderContext *_Nonnull ctx);

/// Number of completed `bt_au_render` calls.
uint64_t bt_au_render_count(const BTAURenderContext *_Nonnull ctx);

/// Number of times the plugin pulled its input.
uint64_t bt_au_pull_count(const BTAURenderContext *_Nonnull ctx);

#ifdef __cplusplus
}
#endif

#endif /* BT_AU_RENDER_SHIM_H */
