// SPDX-License-Identifier: MIT

#ifndef CMIC_LINK_RT_H
#define CMIC_LINK_RT_H

#include <mach/kern_return.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

uint64_t cmic_monotonic_now_ns(void);
uint64_t cmic_ns_to_host_ticks(uint64_t ns);
uint64_t cmic_host_ticks_to_ns(uint64_t ticks);
bool cmic_set_realtime_thread_policy(uint32_t period_ms, uint32_t computation_ms, uint32_t constraint_ms, bool simulate_refusal, kern_return_t * _Nullable out_status);
uint64_t cmic_current_thread_id(void);

typedef struct CMicAtomicBool *CMicAtomicBoolRef;
typedef struct CMicAtomicInt32 *CMicAtomicInt32Ref;
typedef struct CMicAtomicInt64 *CMicAtomicInt64Ref;
typedef struct CMicAtomicUInt64 *CMicAtomicUInt64Ref;
typedef struct CMicBindingDispatch *CMicBindingDispatchRef;
typedef struct CMicCaptureRing *CMicCaptureRingRef;
typedef struct CMicPlayoutRing *CMicPlayoutRingRef;

CMicAtomicBoolRef _Nonnull cmic_atomic_bool_create(bool initial);
void cmic_atomic_bool_destroy(CMicAtomicBoolRef _Nullable ref);
bool cmic_atomic_bool_load(CMicAtomicBoolRef _Nonnull ref);
void cmic_atomic_bool_store(CMicAtomicBoolRef _Nonnull ref, bool value);
bool cmic_atomic_bool_exchange(CMicAtomicBoolRef _Nonnull ref, bool value);

CMicAtomicInt32Ref _Nonnull cmic_atomic_i32_create(int32_t initial);
void cmic_atomic_i32_destroy(CMicAtomicInt32Ref _Nullable ref);
int32_t cmic_atomic_i32_load(CMicAtomicInt32Ref _Nonnull ref);
void cmic_atomic_i32_store(CMicAtomicInt32Ref _Nonnull ref, int32_t value);
int32_t cmic_atomic_i32_add_fetch(CMicAtomicInt32Ref _Nonnull ref, int32_t delta);
bool cmic_atomic_i32_cas(CMicAtomicInt32Ref _Nonnull ref, int32_t expected, int32_t desired);

CMicAtomicInt64Ref _Nonnull cmic_atomic_i64_create(int64_t initial);
void cmic_atomic_i64_destroy(CMicAtomicInt64Ref _Nullable ref);
int64_t cmic_atomic_i64_load(CMicAtomicInt64Ref _Nonnull ref);
void cmic_atomic_i64_store(CMicAtomicInt64Ref _Nonnull ref, int64_t value);
int64_t cmic_atomic_i64_add_fetch(CMicAtomicInt64Ref _Nonnull ref, int64_t delta);
bool cmic_atomic_i64_cas(CMicAtomicInt64Ref _Nonnull ref, int64_t expected, int64_t desired);

CMicAtomicUInt64Ref _Nonnull cmic_atomic_u64_create(uint64_t initial);
void cmic_atomic_u64_destroy(CMicAtomicUInt64Ref _Nullable ref);
uint64_t cmic_atomic_u64_load(CMicAtomicUInt64Ref _Nonnull ref);
void cmic_atomic_u64_store(CMicAtomicUInt64Ref _Nonnull ref, uint64_t value);
uint64_t cmic_atomic_u64_add_fetch(CMicAtomicUInt64Ref _Nonnull ref, uint64_t delta);
bool cmic_atomic_u64_cas(CMicAtomicUInt64Ref _Nonnull ref, uint64_t expected, uint64_t desired);

CMicBindingDispatchRef _Nonnull cmic_binding_dispatch_create(void * _Nullable ring);
void cmic_binding_dispatch_destroy(CMicBindingDispatchRef _Nullable ref);
void cmic_binding_dispatch_deactivate(CMicBindingDispatchRef _Nonnull ref);
void cmic_binding_dispatch_deactivate_and_quiesce(CMicBindingDispatchRef _Nonnull ref);
bool cmic_binding_dispatch_is_active(CMicBindingDispatchRef _Nonnull ref);
void * _Nullable cmic_binding_dispatch_enter(CMicBindingDispatchRef _Nonnull ref);
void cmic_binding_dispatch_exit(CMicBindingDispatchRef _Nonnull ref);

CMicCaptureRingRef _Nonnull cmic_capture_ring_create(uint32_t sample_rate_hz, uint32_t channels);
void cmic_capture_ring_destroy(CMicCaptureRingRef _Nullable ring);
void cmic_capture_ring_push(CMicCaptureRingRef _Nonnull ring, const int16_t * _Nonnull samples, uint32_t frames, uint32_t sample_rate_hz, uint32_t channels, uint64_t host_time);
bool cmic_capture_ring_pop(CMicCaptureRingRef _Nonnull ring, int16_t * _Nonnull out_samples, uint32_t frame_count, uint32_t channels, uint64_t * _Nonnull out_start_pos, uint64_t * _Nonnull out_host_time, uint64_t * _Nonnull out_min_auth_epoch);
void cmic_capture_ring_set_format(CMicCaptureRingRef _Nonnull ring, uint32_t sample_rate_hz, uint32_t channels);
void cmic_capture_ring_set_accepting(CMicCaptureRingRef _Nonnull ring, bool accepting);
void cmic_capture_ring_discard_to(CMicCaptureRingRef _Nonnull ring, uint64_t target_pos);
bool cmic_capture_ring_consume_overrun_pending(CMicCaptureRingRef _Nonnull ring);
uint64_t cmic_capture_ring_reserve_pos(CMicCaptureRingRef _Nonnull ring);
uint64_t cmic_capture_ring_write_pos(CMicCaptureRingRef _Nonnull ring);
uint64_t cmic_capture_ring_read_pos(CMicCaptureRingRef _Nonnull ring);
uint64_t cmic_capture_ring_available(CMicCaptureRingRef _Nonnull ring);
uint64_t cmic_capture_ring_bump_auth_epoch(CMicCaptureRingRef _Nonnull ring);
uint64_t cmic_capture_ring_auth_epoch(CMicCaptureRingRef _Nonnull ring);
uint64_t cmic_capture_ring_ts_used(CMicCaptureRingRef _Nonnull ring);
void cmic_capture_ring_notify_mailbox(CMicCaptureRingRef _Nonnull ring);
bool cmic_capture_ring_clear_mailbox_pending(CMicCaptureRingRef _Nonnull ring);
void cmic_capture_ring_wait(CMicCaptureRingRef _Nonnull ring, uint32_t min_frames_to_wake, uint64_t timeout_ns);
uint64_t cmic_capture_ring_total_callbacks(CMicCaptureRingRef _Nonnull ring);
uint64_t cmic_capture_ring_total_frames(CMicCaptureRingRef _Nonnull ring);
uint64_t cmic_capture_ring_format_mismatches(CMicCaptureRingRef _Nonnull ring);
uint64_t cmic_capture_ring_overrun_count(CMicCaptureRingRef _Nonnull ring);
uint64_t cmic_capture_ring_signal_errors(CMicCaptureRingRef _Nonnull ring);

CMicPlayoutRingRef _Nonnull cmic_playout_ring_create(uint32_t sample_rate_hz, uint32_t channels);
void cmic_playout_ring_destroy(CMicPlayoutRingRef _Nullable ring);
bool cmic_playout_ring_pop(CMicPlayoutRingRef _Nonnull ring, int16_t * _Nonnull out_samples, uint32_t frames, uint32_t sample_rate_hz, uint32_t channels, uint64_t now_ns);
bool cmic_playout_ring_push(CMicPlayoutRingRef _Nonnull ring, const int16_t * _Nonnull samples, uint32_t frames, uint32_t channels, uint64_t expected_route_id, CMicAtomicBoolRef _Nullable consumer_revoked, CMicAtomicUInt64Ref _Nullable consumer_suspend_seq, uint64_t expected_suspend_seq, uint64_t expected_discontinuity_epoch, uint64_t pull_start_ns, uint64_t now_ns);
void cmic_playout_ring_set_format(CMicPlayoutRingRef _Nonnull ring, uint32_t sample_rate_hz, uint32_t channels);
void cmic_playout_ring_set_device_running(CMicPlayoutRingRef _Nonnull ring, bool running, uint64_t now_ns);
void cmic_playout_ring_set_stall_threshold_ns(CMicPlayoutRingRef _Nonnull ring, uint64_t threshold_ns);
uint64_t cmic_playout_ring_stall_threshold_ns(CMicPlayoutRingRef _Nonnull ring);
bool cmic_playout_ring_is_ca_stalled(CMicPlayoutRingRef _Nonnull ring, uint64_t now_ns);
void cmic_playout_ring_sync_route(CMicPlayoutRingRef _Nonnull ring, uint64_t route_id, CMicAtomicBoolRef _Nullable consumer_revoked, CMicAtomicUInt64Ref _Nullable consumer_suspend_seq, uint64_t expected_suspend_seq, uint64_t now_ns);
void cmic_playout_ring_suspend(CMicPlayoutRingRef _Nonnull ring, uint64_t consumer_id);
bool cmic_playout_ring_is_route_open(CMicPlayoutRingRef _Nonnull ring, uint64_t expected_route_id);
uint64_t cmic_playout_ring_active_route(CMicPlayoutRingRef _Nonnull ring);
uint64_t cmic_playout_ring_discontinuity_epoch(CMicPlayoutRingRef _Nonnull ring);
uint64_t cmic_playout_ring_flush(CMicPlayoutRingRef _Nonnull ring);
uint64_t cmic_playout_ring_effective_available(CMicPlayoutRingRef _Nonnull ring);
uint32_t cmic_playout_ring_low_water(CMicPlayoutRingRef _Nonnull ring, uint64_t now_ns);
uint64_t cmic_playout_ring_last_pop_ns(CMicPlayoutRingRef _Nonnull ring);
void cmic_playout_ring_notify_mailbox(CMicPlayoutRingRef _Nonnull ring);
bool cmic_playout_ring_clear_mailbox_pending(CMicPlayoutRingRef _Nonnull ring);
void cmic_playout_ring_wait(CMicPlayoutRingRef _Nonnull ring, bool watch_low_water, uint32_t low_water_frames, uint64_t timeout_ns);
uint64_t cmic_playout_ring_underrun_count(CMicPlayoutRingRef _Nonnull ring);
uint64_t cmic_playout_ring_format_mismatches(CMicPlayoutRingRef _Nonnull ring);
uint64_t cmic_playout_ring_signal_errors(CMicPlayoutRingRef _Nonnull ring);
typedef void (*cmic_playout_test_hook_t)(void * _Nullable ctx);
void cmic_playout_ring_set_test_hooks(CMicPlayoutRingRef _Nonnull ring, cmic_playout_test_hook_t _Nullable before_publish, cmic_playout_test_hook_t _Nullable after_publish, cmic_playout_test_hook_t _Nullable after_copy, void * _Nullable ctx);
uint64_t cmic_playout_ring_span_used(CMicPlayoutRingRef _Nonnull ring);
int32_t cmic_playout_ring_concurrent_pulls(CMicPlayoutRingRef _Nonnull ring);
int32_t cmic_playout_ring_max_concurrent_pulls(CMicPlayoutRingRef _Nonnull ring);
void cmic_playout_ring_reset_max_concurrent_pulls(CMicPlayoutRingRef _Nonnull ring);

#ifdef __cplusplus
}
#endif
#endif
