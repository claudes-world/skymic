// SPDX-License-Identifier: MIT

#include "CMicLinkRT.h"
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/semaphore.h>
#include <mach/thread_policy.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define CMIC_RING_CAP 4096U
#define CMIC_RING_MASK (CMIC_RING_CAP - 1U)
#define CMIC_MAX_CH 2U
#define CMIC_TS_CAP 256U
#define CMIC_TS_MASK (CMIC_TS_CAP - 1U)
#define CMIC_REQ_SECS 4U
#define CMIC_MIN_LW 256U
#define CMIC_MAX_LW (CMIC_RING_CAP - 480U)
#define CMIC_MAX_WAIT_NS 5000000000ULL
#define CMIC_DEFAULT_CA_STALL_NS 50000000ULL
#define SC memory_order_seq_cst

static pthread_once_t g_tb_once = PTHREAD_ONCE_INIT;
static mach_timebase_info_data_t g_tb = { 1, 1 };
static void cmic_init_tb(void) { mach_timebase_info(&g_tb); if (!g_tb.denom) { g_tb.numer = 1; g_tb.denom = 1; } }
static inline mach_timebase_info_data_t cmic_tb(void) { pthread_once(&g_tb_once, cmic_init_tb); return g_tb; }

uint64_t cmic_monotonic_now_ns(void) { mach_timebase_info_data_t tb = cmic_tb(); return (uint64_t)(((__uint128_t)mach_absolute_time() * (__uint128_t)tb.numer) / (__uint128_t)tb.denom); }
static inline uint64_t cmic_ns_to_ticks(uint64_t ns) { mach_timebase_info_data_t tb = cmic_tb(); return (uint64_t)(((__uint128_t)ns * (__uint128_t)tb.denom) / (__uint128_t)tb.numer); }
uint64_t cmic_ns_to_host_ticks(uint64_t ns) { return cmic_ns_to_ticks(ns); }
uint64_t cmic_host_ticks_to_ns(uint64_t ticks) { mach_timebase_info_data_t tb = cmic_tb(); return (uint64_t)(((__uint128_t)ticks * (__uint128_t)tb.numer) / (__uint128_t)tb.denom); }
uint64_t cmic_current_thread_id(void) { uint64_t tid = 0; (void)pthread_threadid_np(NULL, &tid); return tid; }

bool cmic_set_realtime_thread_policy(uint32_t period_ms, uint32_t comp_ms, uint32_t cons_ms, bool simulate_refusal, kern_return_t *out_status) {
    if (simulate_refusal) { if (out_status) *out_status = KERN_FAILURE; pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0); return false; }
    thread_time_constraint_policy_data_t p = {
        (uint32_t)cmic_ns_to_ticks((uint64_t)period_ms * 1000000ULL),
        (uint32_t)cmic_ns_to_ticks((uint64_t)comp_ms * 1000000ULL),
        (uint32_t)cmic_ns_to_ticks((uint64_t)cons_ms * 1000000ULL), 1
    };
    mach_port_t self_thread = mach_thread_self();
    kern_return_t kr = thread_policy_set(self_thread, THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    mach_port_deallocate(mach_task_self(), self_thread);
    if (out_status) *out_status = kr;
    if (kr == KERN_SUCCESS) return true;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    return false;
}

struct CMicAtomicBool { _Atomic bool val; };
CMicAtomicBoolRef cmic_atomic_bool_create(bool initial) { CMicAtomicBoolRef r = calloc(1, sizeof(*r)); atomic_init(&r->val, initial); return r; }
void cmic_atomic_bool_destroy(CMicAtomicBoolRef ref) { free(ref); }
bool cmic_atomic_bool_load(CMicAtomicBoolRef ref) { return atomic_load_explicit(&ref->val, SC); }
void cmic_atomic_bool_store(CMicAtomicBoolRef ref, bool v) { atomic_store_explicit(&ref->val, v, SC); }
bool cmic_atomic_bool_exchange(CMicAtomicBoolRef ref, bool v) { return atomic_exchange_explicit(&ref->val, v, SC); }

#define CMIC_DEF_INT_ATOMIC(Struct, Ref, CType, Tag) \
struct Struct { _Atomic CType val; }; \
Ref cmic_atomic_##Tag##_create(CType initial) { Ref r = calloc(1, sizeof(*r)); atomic_init(&r->val, initial); return r; } \
void cmic_atomic_##Tag##_destroy(Ref ref) { free(ref); } \
CType cmic_atomic_##Tag##_load(Ref ref) { return atomic_load_explicit(&ref->val, SC); } \
void cmic_atomic_##Tag##_store(Ref ref, CType v) { atomic_store_explicit(&ref->val, v, SC); } \
CType cmic_atomic_##Tag##_add_fetch(Ref ref, CType d) { return atomic_fetch_add_explicit(&ref->val, d, SC) + d; } \
bool cmic_atomic_##Tag##_cas(Ref ref, CType exp, CType des) { CType e = exp; return atomic_compare_exchange_strong_explicit(&ref->val, &e, des, SC, SC); }

CMIC_DEF_INT_ATOMIC(CMicAtomicInt32, CMicAtomicInt32Ref, int32_t, i32)
CMIC_DEF_INT_ATOMIC(CMicAtomicInt64, CMicAtomicInt64Ref, int64_t, i64)
CMIC_DEF_INT_ATOMIC(CMicAtomicUInt64, CMicAtomicUInt64Ref, uint64_t, u64)

struct CMicBindingDispatch { _Atomic bool active; _Atomic uintptr_t ring; _Atomic int32_t in_flight; };
CMicBindingDispatchRef cmic_binding_dispatch_create(void *ring) { CMicBindingDispatchRef d = calloc(1, sizeof(*d)); atomic_init(&d->active, true); atomic_init(&d->ring, (uintptr_t)ring); atomic_init(&d->in_flight, 0); return d; }
void cmic_binding_dispatch_destroy(CMicBindingDispatchRef ref) { free(ref); }
void cmic_binding_dispatch_deactivate(CMicBindingDispatchRef ref) { atomic_store_explicit(&ref->active, false, SC); atomic_store_explicit(&ref->ring, 0, SC); }
void cmic_binding_dispatch_deactivate_and_quiesce(CMicBindingDispatchRef ref) {
    cmic_binding_dispatch_deactivate(ref);
    while (atomic_load_explicit(&ref->in_flight, SC) > 0) { sched_yield(); }
}
bool cmic_binding_dispatch_is_active(CMicBindingDispatchRef ref) { return atomic_load_explicit(&ref->active, SC); }
void *cmic_binding_dispatch_enter(CMicBindingDispatchRef ref) {
    atomic_fetch_add_explicit(&ref->in_flight, 1, SC);
    if (!atomic_load_explicit(&ref->active, SC)) { atomic_fetch_sub_explicit(&ref->in_flight, 1, SC); return NULL; }
    void *r = (void *)atomic_load_explicit(&ref->ring, SC);
    if (!r) { atomic_fetch_sub_explicit(&ref->in_flight, 1, SC); return NULL; }
    return r;
}
void cmic_binding_dispatch_exit(CMicBindingDispatchRef ref) { atomic_fetch_sub_explicit(&ref->in_flight, 1, SC); }

static inline void cmic_signal_if_waiting(_Atomic bool *w, semaphore_t sem, _Atomic uint64_t *errs) {
    if (atomic_load_explicit(w, SC) && atomic_exchange_explicit(w, false, SC)) {
        if (semaphore_signal(sem) != KERN_SUCCESS) atomic_fetch_add_explicit(errs, 1, SC);
    }
}
static inline void cmic_atomic_max_u64(_Atomic uint64_t *t, uint64_t v) {
    uint64_t cur = atomic_load_explicit(t, SC);
    while (v > cur && !atomic_compare_exchange_weak_explicit(t, &cur, v, SC, SC)) {}
}
static inline void cmic_wait_bounded(semaphore_t sem, uint64_t timeout_ns) {
    if (timeout_ns == 0) timeout_ns = 1000000ULL;
    if (timeout_ns > CMIC_MAX_WAIT_NS) timeout_ns = CMIC_MAX_WAIT_NS;
    mach_timespec_t ts = { (unsigned int)(timeout_ns / 1000000000ULL), (clock_res_t)(timeout_ns % 1000000000ULL) };
    (void)semaphore_timedwait(sem, ts);
}
static inline void cmic_ring_copy_in(int16_t *pcm, uint64_t pos, const int16_t *src, uint32_t frames, uint32_t ch) {
    uint32_t idx = (uint32_t)(pos & CMIC_RING_MASK), first = CMIC_RING_CAP - idx;
    if (first > frames) first = frames;
    memcpy(&pcm[idx * ch], src, (size_t)first * ch * sizeof(int16_t));
    if (frames > first) memcpy(&pcm[0], &src[first * ch], (size_t)(frames - first) * ch * sizeof(int16_t));
}
static inline void cmic_ring_copy_out(const int16_t *pcm, uint64_t pos, int16_t *dst, uint32_t frames, uint32_t ch) {
    uint32_t idx = (uint32_t)(pos & CMIC_RING_MASK), first = CMIC_RING_CAP - idx;
    if (first > frames) first = frames;
    memcpy(dst, &pcm[idx * ch], (size_t)first * ch * sizeof(int16_t));
    if (frames > first) memcpy(&dst[first * ch], &pcm[0], (size_t)(frames - first) * ch * sizeof(int16_t));
}

typedef struct { uint64_t start_pos; uint32_t frame_count; uint32_t sample_rate_hz; uint64_t host_time; uint64_t auth_epoch; } cmic_ts_chunk_t;

struct CMicCaptureRing {
    _Atomic uint64_t reserve_pos, write_pos, read_pos, ts_write_idx, ts_read_idx, auth_epoch;
    _Atomic bool capture_accepting, overrun_pending, worker_waiting, mailbox_pending;
    _Atomic uint32_t exp_sr, exp_ch, frame_step;
    semaphore_t wake_sem;
    cmic_ts_chunk_t ts[CMIC_TS_CAP];
    _Atomic uint64_t total_cb, total_fr, fmt_err, overruns, sig_err;
    int16_t pcm[CMIC_RING_CAP * CMIC_MAX_CH];
};

CMicCaptureRingRef cmic_capture_ring_create(uint32_t sr, uint32_t ch) {
    (void)cmic_tb();
    CMicCaptureRingRef r = calloc(1, sizeof(*r));
    uint32_t s = sr ? sr : 48000U, c = (ch >= 1 && ch <= CMIC_MAX_CH) ? ch : 1U;
    atomic_init(&r->exp_sr, s); atomic_init(&r->exp_ch, c); atomic_init(&r->frame_step, s / 100U ? s / 100U : 480U);
    atomic_init(&r->auth_epoch, 1ULL);
    semaphore_create(mach_task_self(), &r->wake_sem, SYNC_POLICY_FIFO, 0);
    return r;
}
void cmic_capture_ring_destroy(CMicCaptureRingRef r) { if (!r) return; semaphore_destroy(mach_task_self(), r->wake_sem); free(r); }
void cmic_capture_ring_set_format(CMicCaptureRingRef r, uint32_t sr, uint32_t ch) {
    uint32_t s = sr ? sr : 48000U, c = (ch >= 1 && ch <= CMIC_MAX_CH) ? ch : 1U;
    atomic_store_explicit(&r->exp_sr, s, SC); atomic_store_explicit(&r->exp_ch, c, SC);
    atomic_store_explicit(&r->frame_step, s / 100U ? s / 100U : 480U, SC);
}
void cmic_capture_ring_set_accepting(CMicCaptureRingRef r, bool a) { atomic_store_explicit(&r->capture_accepting, a, SC); }

void cmic_capture_ring_push(CMicCaptureRingRef r, const int16_t *samples, uint32_t frames, uint32_t sr, uint32_t ch, uint64_t ht) {
    if (!frames || !ch) return;
    uint64_t chunk_epoch = atomic_load_explicit(&r->auth_epoch, SC);
    atomic_fetch_add_explicit(&r->total_cb, 1, SC);
    atomic_fetch_add_explicit(&r->total_fr, frames, SC);
    if (!atomic_load_explicit(&r->capture_accepting, SC)) return;
    if (sr != atomic_load_explicit(&r->exp_sr, SC) || ch != atomic_load_explicit(&r->exp_ch, SC) || ch > CMIC_MAX_CH) {
        atomic_fetch_add_explicit(&r->fmt_err, 1, SC); return;
    }
    uint64_t w = atomic_load_explicit(&r->write_pos, SC), rd = atomic_load_explicit(&r->read_pos, SC);
    uint64_t used = (w >= rd) ? (w - rd) : CMIC_RING_CAP;
    uint64_t tw = atomic_load_explicit(&r->ts_write_idx, SC), tr = atomic_load_explicit(&r->ts_read_idx, SC);
    uint64_t ts_used = (tw >= tr) ? (tw - tr) : CMIC_TS_CAP;
    if (frames > CMIC_RING_CAP || (CMIC_RING_CAP - used) < frames || ts_used >= CMIC_TS_CAP) {
        atomic_fetch_add_explicit(&r->overruns, 1, SC);
        atomic_store_explicit(&r->overrun_pending, true, SC);
        cmic_signal_if_waiting(&r->worker_waiting, r->wake_sem, &r->sig_err);
        return;
    }
    uint64_t nw = w + frames;
    atomic_store_explicit(&r->reserve_pos, nw, SC);
    cmic_ring_copy_in(r->pcm, w, samples, frames, ch);
    r->ts[tw & CMIC_TS_MASK] = (cmic_ts_chunk_t){ w, frames, sr, ht, chunk_epoch };
    atomic_store_explicit(&r->ts_write_idx, tw + 1, SC);
    atomic_store_explicit(&r->write_pos, nw, SC);
    if ((nw - rd) >= atomic_load_explicit(&r->frame_step, SC)) cmic_signal_if_waiting(&r->worker_waiting, r->wake_sem, &r->sig_err);
}

bool cmic_capture_ring_pop(CMicCaptureRingRef r, int16_t *out, uint32_t frames, uint32_t ch, uint64_t *out_pos, uint64_t *out_ht, uint64_t *out_min_epoch) {
    if (!frames || frames > CMIC_RING_CAP || !ch || ch > CMIC_MAX_CH) return false;
    uint64_t rd = atomic_load_explicit(&r->read_pos, SC), w = atomic_load_explicit(&r->write_pos, SC);
    if (w < rd || (w - rd) < frames) return false;
    cmic_ring_copy_out(r->pcm, rd, out, frames, ch);
    uint64_t frame_end = rd + frames, tw = atomic_load_explicit(&r->ts_write_idx, SC), tr = atomic_load_explicit(&r->ts_read_idx, SC);
    uint64_t resolved = 0, min_epoch = UINT64_MAX, new_tr = tr;
    bool got_ht = false, any_missing_ht = false, locked_new_tr = false;
    while (tr < tw) {
        cmic_ts_chunk_t c = r->ts[tr & CMIC_TS_MASK];
        uint64_t c_end = c.start_pos + c.frame_count;
        if (c_end <= rd) { tr++; if (!locked_new_tr) new_tr = tr; continue; }
        if (c.start_pos >= frame_end) break;
        if (c.host_time == 0) any_missing_ht = true;
        if (!got_ht && c.start_pos <= rd && rd < c_end && c.sample_rate_hz) {
            if (c.host_time != 0) {
                uint64_t ns = (uint64_t)(((__uint128_t)(rd - c.start_pos) * 1000000000ULL) / c.sample_rate_hz);
                resolved = c.host_time + cmic_ns_to_ticks(ns);
            }
            got_ht = true;
        } else if (got_ht && c.host_time != 0 && c.host_time < resolved) {
            resolved = c.host_time;
        }
        if (c.auth_epoch < min_epoch) min_epoch = c.auth_epoch;
        if (c_end <= frame_end && !locked_new_tr) { new_tr = tr + 1; } else { locked_new_tr = true; }
        tr++;
    }
    atomic_store_explicit(&r->ts_read_idx, new_tr, SC);
    atomic_store_explicit(&r->read_pos, frame_end, SC);
    *out_pos = rd; *out_ht = (got_ht && !any_missing_ht) ? resolved : 0ULL; *out_min_epoch = (min_epoch == UINT64_MAX) ? 0ULL : min_epoch;
    return true;
}

void cmic_capture_ring_discard_to(CMicCaptureRingRef r, uint64_t target) {
    uint64_t w = atomic_load_explicit(&r->write_pos, SC), rd = atomic_load_explicit(&r->read_pos, SC), c = (target < w) ? target : w;
    if (c > rd) {
        uint64_t tw = atomic_load_explicit(&r->ts_write_idx, SC), tr = atomic_load_explicit(&r->ts_read_idx, SC);
        while (tr < tw && r->ts[tr & CMIC_TS_MASK].start_pos + r->ts[tr & CMIC_TS_MASK].frame_count <= c) tr++;
        atomic_store_explicit(&r->ts_read_idx, tr, SC);
        atomic_store_explicit(&r->read_pos, c, SC);
    }
}
bool cmic_capture_ring_consume_overrun_pending(CMicCaptureRingRef r) { return atomic_exchange_explicit(&r->overrun_pending, false, SC); }
uint64_t cmic_capture_ring_reserve_pos(CMicCaptureRingRef r) { return atomic_load_explicit(&r->reserve_pos, SC); }
uint64_t cmic_capture_ring_write_pos(CMicCaptureRingRef r) { return atomic_load_explicit(&r->write_pos, SC); }
uint64_t cmic_capture_ring_read_pos(CMicCaptureRingRef r) { return atomic_load_explicit(&r->read_pos, SC); }
uint64_t cmic_capture_ring_available(CMicCaptureRingRef r) { uint64_t w = atomic_load_explicit(&r->write_pos, SC), rd = atomic_load_explicit(&r->read_pos, SC); return w > rd ? w - rd : 0; }
uint64_t cmic_capture_ring_bump_auth_epoch(CMicCaptureRingRef r) { return atomic_fetch_add_explicit(&r->auth_epoch, 1ULL, SC) + 1ULL; }
uint64_t cmic_capture_ring_auth_epoch(CMicCaptureRingRef r) { return atomic_load_explicit(&r->auth_epoch, SC); }
uint64_t cmic_capture_ring_ts_used(CMicCaptureRingRef r) { uint64_t tw = atomic_load_explicit(&r->ts_write_idx, SC), tr = atomic_load_explicit(&r->ts_read_idx, SC); return tw > tr ? tw - tr : 0; }
void cmic_capture_ring_notify_mailbox(CMicCaptureRingRef r) { atomic_store_explicit(&r->mailbox_pending, true, SC); cmic_signal_if_waiting(&r->worker_waiting, r->wake_sem, &r->sig_err); }
bool cmic_capture_ring_clear_mailbox_pending(CMicCaptureRingRef r) { return atomic_exchange_explicit(&r->mailbox_pending, false, SC); }
void cmic_capture_ring_wait(CMicCaptureRingRef r, uint32_t min_fr, uint64_t timeout_ns) {
    atomic_store_explicit(&r->worker_waiting, true, SC);
    bool wake = atomic_load_explicit(&r->mailbox_pending, SC) || atomic_load_explicit(&r->overrun_pending, SC) || (min_fr && cmic_capture_ring_available(r) >= min_fr);
    if (!wake) cmic_wait_bounded(r->wake_sem, timeout_ns);
    atomic_store_explicit(&r->worker_waiting, false, SC);
}
uint64_t cmic_capture_ring_total_callbacks(CMicCaptureRingRef r) { return atomic_load_explicit(&r->total_cb, SC); }
uint64_t cmic_capture_ring_total_frames(CMicCaptureRingRef r) { return atomic_load_explicit(&r->total_fr, SC); }
uint64_t cmic_capture_ring_format_mismatches(CMicCaptureRingRef r) { return atomic_load_explicit(&r->fmt_err, SC); }
uint64_t cmic_capture_ring_overrun_count(CMicCaptureRingRef r) { return atomic_load_explicit(&r->overruns, SC); }
uint64_t cmic_capture_ring_signal_errors(CMicCaptureRingRef r) { return atomic_load_explicit(&r->sig_err, SC); }

typedef struct { _Atomic uint64_t sec_index; _Atomic uint32_t max_frames; } cmic_req_bucket_t;
typedef struct { uint64_t start_pos; uint32_t frame_count; uint64_t discontinuity_epoch; } cmic_play_span_t;

struct CMicPlayoutRing {
    _Atomic uint64_t write_pos, read_pos, flush_pos, span_write_idx, span_read_idx;
    _Atomic uint64_t active_route_id, suspend_epoch, authorized_suspend_epoch, discontinuity_epoch;
    _Atomic uint64_t device_start_ns, last_pop_ns, buffer_origin_ns, ca_stall_ns;
    _Atomic bool device_running, worker_waiting, mailbox_pending;
    _Atomic uint32_t exp_sr, exp_ch;
    cmic_req_bucket_t req[CMIC_REQ_SECS];
    cmic_play_span_t spans[CMIC_TS_CAP];
    semaphore_t wake_sem;
    _Atomic uint64_t underruns, fmt_err, sig_err;
    _Atomic int32_t conc_pulls, max_conc_pulls;
    _Atomic uintptr_t hook_before_pub, hook_after_pub, hook_after_copy, hook_ctx;
    int16_t pcm[CMIC_RING_CAP * CMIC_MAX_CH];
};

CMicPlayoutRingRef cmic_playout_ring_create(uint32_t sr, uint32_t ch) {
    (void)cmic_tb();
    CMicPlayoutRingRef r = calloc(1, sizeof(*r));
    atomic_init(&r->exp_sr, sr ? sr : 48000U); atomic_init(&r->exp_ch, (ch >= 1 && ch <= CMIC_MAX_CH) ? ch : 2U);
    atomic_init(&r->ca_stall_ns, CMIC_DEFAULT_CA_STALL_NS);
    atomic_init(&r->discontinuity_epoch, 1ULL);
    semaphore_create(mach_task_self(), &r->wake_sem, SYNC_POLICY_FIFO, 0);
    return r;
}
void cmic_playout_ring_destroy(CMicPlayoutRingRef r) { if (!r) return; semaphore_destroy(mach_task_self(), r->wake_sem); free(r); }

static inline void cmic_record_req(CMicPlayoutRingRef r, uint32_t frames, uint64_t now_ns) {
    uint64_t sec = (now_ns / 1000000000ULL) + 1ULL;
    cmic_req_bucket_t *b = &r->req[sec & (CMIC_REQ_SECS - 1U)];
    if (atomic_load_explicit(&b->sec_index, SC) != sec) {
        atomic_store_explicit(&b->max_frames, frames, SC);
        atomic_store_explicit(&b->sec_index, sec, SC);
    } else {
        uint32_t cur = atomic_load_explicit(&b->max_frames, SC);
        while (frames > cur && !atomic_compare_exchange_weak_explicit(&b->max_frames, &cur, frames, SC, SC)) {}
    }
}

uint32_t cmic_playout_ring_low_water(CMicPlayoutRingRef r, uint64_t now_ns) {
    uint64_t sec = (now_ns / 1000000000ULL) + 1ULL;
    uint32_t best = CMIC_MIN_LW;
    for (uint32_t i = 0; i < CMIC_REQ_SECS; i++) {
        uint64_t bs = atomic_load_explicit(&r->req[i].sec_index, SC);
        if (bs > 0 && bs <= sec && (sec - bs) < CMIC_REQ_SECS) {
            uint32_t mf = atomic_load_explicit(&r->req[i].max_frames, SC);
            if (mf > best) best = mf;
        }
    }
    return best > CMIC_MAX_LW ? CMIC_MAX_LW : best;
}

uint64_t cmic_playout_ring_flush(CMicPlayoutRingRef r) {
    uint64_t w = atomic_load_explicit(&r->write_pos, SC);
    uint64_t next = atomic_fetch_add_explicit(&r->discontinuity_epoch, 1ULL, SC) + 1ULL;
    cmic_atomic_max_u64(&r->flush_pos, w);
    atomic_store_explicit(&r->buffer_origin_ns, 0ULL, SC);
    return next;
}

static inline void cmic_playout_advance_read(CMicPlayoutRingRef r, uint64_t new_rd) {
    if (new_rd <= atomic_load_explicit(&r->read_pos, SC)) return;
    uint64_t sw = atomic_load_explicit(&r->span_write_idx, SC), sidx = atomic_load_explicit(&r->span_read_idx, SC);
    while (sidx < sw && r->spans[sidx & CMIC_TS_MASK].start_pos + r->spans[sidx & CMIC_TS_MASK].frame_count <= new_rd) sidx++;
    atomic_store_explicit(&r->span_read_idx, sidx, SC); atomic_store_explicit(&r->read_pos, new_rd, SC);
}
static inline void cmic_playout_ack_flush(CMicPlayoutRingRef r) { cmic_playout_advance_read(r, atomic_load_explicit(&r->flush_pos, SC)); }

bool cmic_playout_ring_is_ca_stalled(CMicPlayoutRingRef r, uint64_t now_ns) {
    if (!atomic_load_explicit(&r->device_running, SC)) return false;
    uint64_t lp = atomic_load_explicit(&r->last_pop_ns, SC), ref = lp ? lp : atomic_load_explicit(&r->device_start_ns, SC);
    uint64_t thr = atomic_load_explicit(&r->ca_stall_ns, SC);
    return ref > 0 && now_ns > ref && (now_ns - ref) > thr;
}

bool cmic_playout_ring_pop(CMicPlayoutRingRef r, int16_t *out, uint32_t frames, uint32_t sr, uint32_t ch, uint64_t now_ns) {
    if (!frames || !ch) return false;
    size_t bytes = (size_t)frames * ch * sizeof(int16_t);
    int32_t cur = atomic_fetch_add_explicit(&r->conc_pulls, 1, SC) + 1;
    int32_t mx = atomic_load_explicit(&r->max_conc_pulls, SC);
    while (cur > mx && !atomic_compare_exchange_weak_explicit(&r->max_conc_pulls, &mx, cur, SC, SC)) {}

    bool running = atomic_load_explicit(&r->device_running, SC);
    uint64_t prev_pop = atomic_load_explicit(&r->last_pop_ns, SC), buf_ns = atomic_load_explicit(&r->buffer_origin_ns, SC), thr = atomic_load_explicit(&r->ca_stall_ns, SC);
    bool stale_gap = running && ((prev_pop > 0 && now_ns > prev_pop && (now_ns - prev_pop) > thr) || (prev_pop == 0 && buf_ns > 0 && now_ns > buf_ns && (now_ns - buf_ns) > thr));
    if (running) { atomic_store_explicit(&r->last_pop_ns, now_ns ? now_ns : 1ULL, SC); cmic_record_req(r, frames, now_ns); }
    if (stale_gap) {
        (void)cmic_playout_ring_flush(r); cmic_playout_ack_flush(r); memset(out, 0, bytes);
        if (atomic_load_explicit(&r->active_route_id, SC) != 0) cmic_signal_if_waiting(&r->worker_waiting, r->wake_sem, &r->sig_err);
        atomic_fetch_sub_explicit(&r->conc_pulls, 1, SC); return false;
    }
    if (sr != atomic_load_explicit(&r->exp_sr, SC) || ch != atomic_load_explicit(&r->exp_ch, SC) || ch > CMIC_MAX_CH) {
        cmic_playout_ack_flush(r); atomic_fetch_add_explicit(&r->fmt_err, 1, SC); memset(out, 0, bytes); atomic_fetch_sub_explicit(&r->conc_pulls, 1, SC); return false;
    }
    uint64_t rid = atomic_load_explicit(&r->active_route_id, SC), ep = atomic_load_explicit(&r->suspend_epoch, SC), aep = atomic_load_explicit(&r->authorized_suspend_epoch, SC);
    if (!running || !rid || aep != ep) { cmic_playout_ack_flush(r); memset(out, 0, bytes); atomic_fetch_sub_explicit(&r->conc_pulls, 1, SC); return false; }

    uint64_t disc = atomic_load_explicit(&r->discontinuity_epoch, SC), w = atomic_load_explicit(&r->write_pos, SC), sw = atomic_load_explicit(&r->span_write_idx, SC);
    uint64_t rd = atomic_load_explicit(&r->read_pos, SC), sidx = atomic_load_explicit(&r->span_read_idx, SC), f = atomic_load_explicit(&r->flush_pos, SC);
    uint64_t eff_r = (f > rd) ? f : rd;
    bool dropped_stale = false;
    while (sidx < sw) {
        cmic_play_span_t s = r->spans[sidx & CMIC_TS_MASK]; uint64_t s_end = s.start_pos + s.frame_count;
        if (s_end <= eff_r) { sidx++; continue; }
        if (s.start_pos >= w || s.discontinuity_epoch == disc) break;
        uint64_t drop_to = (s_end < w) ? s_end : w;
        if (drop_to > eff_r) eff_r = drop_to;
        dropped_stale = true;
        if (s_end <= w) { sidx++; continue; }
        break;
    }
    uint64_t avail = (w > eff_r) ? (w - eff_r) : 0, limit = eff_r + ((avail < frames) ? avail : frames), valid_end = eff_r;
    for (uint64_t scan = sidx; scan < sw && valid_end < limit; scan++) {
        cmic_play_span_t s = r->spans[scan & CMIC_TS_MASK]; uint64_t s_end = s.start_pos + s.frame_count;
        if (s.start_pos > valid_end || s.discontinuity_epoch != disc) break;
        valid_end = (s_end < limit) ? s_end : limit;
    }
    uint32_t n = (uint32_t)(valid_end - eff_r);
    if (n) cmic_ring_copy_out(r->pcm, eff_r, out, n, ch);
    cmic_playout_test_hook_t after_copy = (cmic_playout_test_hook_t)atomic_load_explicit(&r->hook_after_copy, SC);
    if (after_copy && n) after_copy((void *)atomic_load_explicit(&r->hook_ctx, SC));
    if (n < frames) { memset(&out[n * ch], 0, (size_t)(frames - n) * ch * sizeof(int16_t)); if (!dropped_stale || n > 0) atomic_fetch_add_explicit(&r->underruns, 1, SC); }
    uint64_t nr = eff_r + n;
    cmic_playout_advance_read(r, nr);
    if (nr >= w) atomic_store_explicit(&r->buffer_origin_ns, 0ULL, SC);

    uint64_t rid2 = atomic_load_explicit(&r->active_route_id, SC), ep2 = atomic_load_explicit(&r->suspend_epoch, SC), disc2 = atomic_load_explicit(&r->discontinuity_epoch, SC);
    if (rid2 != rid || ep2 != ep || disc2 != disc) {
        memset(out, 0, bytes); cmic_playout_ack_flush(r);
        if (rid2 != 0) cmic_signal_if_waiting(&r->worker_waiting, r->wake_sem, &r->sig_err);
        atomic_fetch_sub_explicit(&r->conc_pulls, 1, SC); return false;
    }
    if (((w > nr) ? (w - nr) : 0) < cmic_playout_ring_low_water(r, now_ns)) cmic_signal_if_waiting(&r->worker_waiting, r->wake_sem, &r->sig_err);
    atomic_fetch_sub_explicit(&r->conc_pulls, 1, SC);
    return n > 0;
}

static inline bool cmic_playout_guard_ok(CMicPlayoutRingRef r, uint64_t rid, CMicAtomicBoolRef rev, CMicAtomicUInt64Ref sseq, uint64_t eseq, uint64_t edisc) {
    if (atomic_load_explicit(&r->active_route_id, SC) != rid) return false;
    if (atomic_load_explicit(&r->authorized_suspend_epoch, SC) != atomic_load_explicit(&r->suspend_epoch, SC)) return false;
    if (atomic_load_explicit(&r->discontinuity_epoch, SC) != edisc) return false;
    if (rev && atomic_load_explicit(&rev->val, SC)) return false;
    if (sseq && atomic_load_explicit(&sseq->val, SC) != eseq) return false;
    return true;
}

bool cmic_playout_ring_push(CMicPlayoutRingRef r, const int16_t *samples, uint32_t frames, uint32_t ch, uint64_t rid, CMicAtomicBoolRef rev, CMicAtomicUInt64Ref sseq, uint64_t eseq, uint64_t edisc, uint64_t pull_start_ns, uint64_t now_ns) {
    if (!frames || frames > CMIC_RING_CAP || !ch || ch > CMIC_MAX_CH || !rid) return false;
    uint64_t thr = atomic_load_explicit(&r->ca_stall_ns, SC);
    if (pull_start_ns > 0 && now_ns > pull_start_ns && (now_ns - pull_start_ns) > thr) return false;
    if (!cmic_playout_guard_ok(r, rid, rev, sseq, eseq, edisc)) return false;
    uint64_t w = atomic_load_explicit(&r->write_pos, SC), rd = atomic_load_explicit(&r->read_pos, SC), f = atomic_load_explicit(&r->flush_pos, SC);
    uint64_t sw = atomic_load_explicit(&r->span_write_idx, SC), sidx = atomic_load_explicit(&r->span_read_idx, SC);
    uint64_t phys_used = (w >= rd) ? (w - rd) : CMIC_RING_CAP, span_used = (sw >= sidx) ? (sw - sidx) : CMIC_TS_CAP;
    if (CMIC_RING_CAP - phys_used < frames || span_used >= CMIC_TS_CAP) return false;
    uint64_t eff_r = (f > rd) ? f : rd, avail = (w > eff_r) ? (w - eff_r) : 0;
    cmic_ring_copy_in(r->pcm, w, samples, frames, ch);
    r->spans[sw & CMIC_TS_MASK] = (cmic_play_span_t){ w, frames, edisc };
    uint64_t origin_ns = pull_start_ns ? pull_start_ns : (now_ns ? now_ns : 1ULL);
    if (avail == 0 || atomic_load_explicit(&r->buffer_origin_ns, SC) == 0ULL) atomic_store_explicit(&r->buffer_origin_ns, origin_ns, SC);
    atomic_store_explicit(&r->span_write_idx, sw + 1, SC);
    cmic_playout_test_hook_t pre = (cmic_playout_test_hook_t)atomic_load_explicit(&r->hook_before_pub, SC);
    if (pre) pre((void *)atomic_load_explicit(&r->hook_ctx, SC));
    atomic_store_explicit(&r->write_pos, w + frames, SC);
    cmic_playout_test_hook_t post = (cmic_playout_test_hook_t)atomic_load_explicit(&r->hook_after_pub, SC);
    if (post) post((void *)atomic_load_explicit(&r->hook_ctx, SC));
    return true;
}

void cmic_playout_ring_set_format(CMicPlayoutRingRef r, uint32_t sr, uint32_t ch) { atomic_store_explicit(&r->exp_sr, sr ? sr : 48000U, SC); atomic_store_explicit(&r->exp_ch, (ch >= 1 && ch <= CMIC_MAX_CH) ? ch : 2U, SC); }
void cmic_playout_ring_set_stall_threshold_ns(CMicPlayoutRingRef r, uint64_t thr) { atomic_store_explicit(&r->ca_stall_ns, thr ? thr : CMIC_DEFAULT_CA_STALL_NS, SC); }
uint64_t cmic_playout_ring_stall_threshold_ns(CMicPlayoutRingRef r) { return atomic_load_explicit(&r->ca_stall_ns, SC); }
void cmic_playout_ring_set_device_running(CMicPlayoutRingRef r, bool run, uint64_t now_ns) {
    atomic_store_explicit(&r->last_pop_ns, 0ULL, SC); (void)cmic_playout_ring_flush(r);
    atomic_store_explicit(&r->device_start_ns, run ? (now_ns ? now_ns : 1ULL) : 0ULL, SC);
    atomic_store_explicit(&r->device_running, run, SC);
}
void cmic_playout_ring_sync_route(CMicPlayoutRingRef r, uint64_t rid, CMicAtomicBoolRef rev, CMicAtomicUInt64Ref sseq, uint64_t eseq, uint64_t now_ns) {
    if (!rid) { atomic_store_explicit(&r->active_route_id, 0ULL, SC); return; }
    uint64_t prev_rid = atomic_load_explicit(&r->active_route_id, SC), ep = atomic_load_explicit(&r->suspend_epoch, SC);
    atomic_store_explicit(&r->active_route_id, rid, SC);
    if ((rev && atomic_load_explicit(&rev->val, SC)) || (sseq && atomic_load_explicit(&sseq->val, SC) != eseq)) {
        atomic_store_explicit(&r->active_route_id, 0ULL, SC); (void)cmic_playout_ring_flush(r); return;
    }
    if (prev_rid == 0ULL && atomic_load_explicit(&r->last_pop_ns, SC) == 0ULL && atomic_load_explicit(&r->device_running, SC)) {
        atomic_store_explicit(&r->device_start_ns, now_ns ? now_ns : 1ULL, SC);
    }
    atomic_store_explicit(&r->authorized_suspend_epoch, ep, SC);
}
void cmic_playout_ring_suspend(CMicPlayoutRingRef r, uint64_t id) {
    if (id == 0ULL || atomic_load_explicit(&r->active_route_id, SC) == id) { atomic_fetch_add_explicit(&r->suspend_epoch, 1ULL, SC); (void)cmic_playout_ring_flush(r); }
}
bool cmic_playout_ring_is_route_open(CMicPlayoutRingRef r, uint64_t rid) {
    return rid != 0ULL && atomic_load_explicit(&r->active_route_id, SC) == rid && atomic_load_explicit(&r->authorized_suspend_epoch, SC) == atomic_load_explicit(&r->suspend_epoch, SC);
}
uint64_t cmic_playout_ring_active_route(CMicPlayoutRingRef r) { return atomic_load_explicit(&r->active_route_id, SC); }
uint64_t cmic_playout_ring_discontinuity_epoch(CMicPlayoutRingRef r) { return atomic_load_explicit(&r->discontinuity_epoch, SC); }
uint64_t cmic_playout_ring_effective_available(CMicPlayoutRingRef r) { uint64_t w = atomic_load_explicit(&r->write_pos, SC), rd = atomic_load_explicit(&r->read_pos, SC), f = atomic_load_explicit(&r->flush_pos, SC), er = (f > rd) ? f : rd; return w > er ? w - er : 0; }
uint64_t cmic_playout_ring_last_pop_ns(CMicPlayoutRingRef r) { return atomic_load_explicit(&r->last_pop_ns, SC); }
void cmic_playout_ring_notify_mailbox(CMicPlayoutRingRef r) { atomic_store_explicit(&r->mailbox_pending, true, SC); cmic_signal_if_waiting(&r->worker_waiting, r->wake_sem, &r->sig_err); }
bool cmic_playout_ring_clear_mailbox_pending(CMicPlayoutRingRef r) { return atomic_exchange_explicit(&r->mailbox_pending, false, SC); }
void cmic_playout_ring_wait(CMicPlayoutRingRef r, bool watch_lw, uint32_t lw, uint64_t timeout_ns) {
    atomic_store_explicit(&r->worker_waiting, true, SC);
    bool wake = atomic_load_explicit(&r->mailbox_pending, SC) || (watch_lw && cmic_playout_ring_effective_available(r) < lw);
    if (!wake) cmic_wait_bounded(r->wake_sem, timeout_ns);
    atomic_store_explicit(&r->worker_waiting, false, SC);
}
uint64_t cmic_playout_ring_underrun_count(CMicPlayoutRingRef r) { return atomic_load_explicit(&r->underruns, SC); }
uint64_t cmic_playout_ring_format_mismatches(CMicPlayoutRingRef r) { return atomic_load_explicit(&r->fmt_err, SC); }
uint64_t cmic_playout_ring_signal_errors(CMicPlayoutRingRef r) { return atomic_load_explicit(&r->sig_err, SC); }
void cmic_playout_ring_set_test_hooks(CMicPlayoutRingRef r, cmic_playout_test_hook_t pre, cmic_playout_test_hook_t post, cmic_playout_test_hook_t after_copy, void *ctx) {
    if (pre || post || after_copy) atomic_store_explicit(&r->hook_ctx, (uintptr_t)ctx, SC);
    atomic_store_explicit(&r->hook_before_pub, (uintptr_t)pre, SC); atomic_store_explicit(&r->hook_after_pub, (uintptr_t)post, SC); atomic_store_explicit(&r->hook_after_copy, (uintptr_t)after_copy, SC);
    if (!pre && !post && !after_copy) atomic_store_explicit(&r->hook_ctx, 0, SC);
}
uint64_t cmic_playout_ring_span_used(CMicPlayoutRingRef r) { uint64_t sw = atomic_load_explicit(&r->span_write_idx, SC), sr = atomic_load_explicit(&r->span_read_idx, SC); return sw > sr ? sw - sr : 0; }
int32_t cmic_playout_ring_concurrent_pulls(CMicPlayoutRingRef r) { return atomic_load_explicit(&r->conc_pulls, SC); }
int32_t cmic_playout_ring_max_concurrent_pulls(CMicPlayoutRingRef r) { return atomic_load_explicit(&r->max_conc_pulls, SC); }
void cmic_playout_ring_reset_max_concurrent_pulls(CMicPlayoutRingRef r) { atomic_store_explicit(&r->max_conc_pulls, atomic_load_explicit(&r->conc_pulls, SC), SC); }
