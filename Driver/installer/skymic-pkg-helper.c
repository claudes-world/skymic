// SPDX-License-Identifier: GPL-3.0-only
// Privileged helper packaged inside SkyMic installer and uninstaller .pkg scripts.
// Universal (arm64 + x86_64) macOS 14+ binary; zero non-system dependencies.

#include <CommonCrypto/CommonDigest.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <libproc.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <membership.h>
#include <pwd.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;
enum { PROBE_READY = 0, PROBE_PRESENT_NOT_READY = 1, PROBE_ABSENT = 2, PROBE_UNKNOWN = 3, PROBE_FLOODED = 4 };
typedef struct { pid_t pid; uint64_t sec, usec; } DaemonId;
typedef struct { const char *path; uid_t uid; } DaemonFilter;
typedef struct { const char *name, *label, *id; bool admin; const char *anc[5]; } TargetSpec;
typedef struct { char id[256], ver[128], build[128], exec[64]; } BundleInfo;

static const TargetSpec kTargets[2] = {
    { "SkyMic.app", "/Applications/SkyMic.app", "do.claude.skymic.mac", true, {"Applications", NULL} },
    { "SkyMic.driver", "/Library/Audio/Plug-Ins/HAL/SkyMic.driver", "do.claude.skymic.driver", false,
      {"Library", "Audio", "Plug-Ins", "HAL", NULL} },
};
static const char *kDevUID = "do.claude.skymic_UID", *kAudioPath = "/usr/sbin/coreaudiod";
static const char *kAudioUser = "_coreaudiod", *kAppExec = "/Applications/SkyMic.app/Contents/MacOS/SkyMic";
static const AudioObjectPropertyScope kGlob = kAudioObjectPropertyScopeGlobal;

static double mono_sec(void) { struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts); return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9; }

static bool is_trusted_owner(uid_t uid, bool allow_admin) {
    if (uid == 0) return true;
    if (!allow_admin) return false;
    struct group *ag = getgrnam("admin"); uuid_t u, g; int m = 0;
    return ag && mbr_uid_to_uuid(uid, u) == 0 && mbr_gid_to_uuid(ag->gr_gid, g) == 0 &&
           mbr_check_membership(u, g, &m) == 0 && m != 0;
}

static int open_safe(int pfd, const char *name, bool want_dir, bool allow_admin, bool chk_dev, dev_t dev, struct stat *out) {
    if (pfd < 0) { errno = EBADF; return -1; }
    int fd = openat(pfd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (want_dir ? O_DIRECTORY : 0));
    struct stat st;
    if (fd < 0) return -1;
    if (fstat(fd, &st) != 0 || !(want_dir ? S_ISDIR(st.st_mode) : (S_ISREG(st.st_mode) && st.st_size > 0)) ||
        !is_trusted_owner(st.st_uid, allow_admin) || (st.st_mode & S_IWOTH) || (chk_dev && st.st_dev != dev))
        { close(fd); errno = EPERM; return -1; }
    if (out) *out = st;
    return fd;
}

static bool sha256_fd_eq(int fd, const char *want) {
    if (fd < 0 || !want || strlen(want) != 64) return false;
    CC_SHA256_CTX ctx; CC_SHA256_Init(&ctx);
    uint8_t buf[16384], dig[CC_SHA256_DIGEST_LENGTH]; ssize_t r;
    while ((r = read(fd, buf, sizeof(buf))) > 0 || (r < 0 && errno == EINTR))
        if (r > 0) CC_SHA256_Update(&ctx, buf, (CC_LONG)r);
    if (r < 0) return false;
    char hex[65]; CC_SHA256_Final(dig, &ctx);
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) snprintf(hex + i * 2, 3, "%02x", dig[i]);
    return strcmp(hex, want) == 0;
}

static int open_parent(const TargetSpec *t) {
    const char *root = "/";
#ifdef SKYMIC_HELPER_TEST
    const char *ov = getenv("SKYMIC_TEST_ROOT"); if (ov && *ov) root = ov;
#endif
    int fd = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NONBLOCK);
    for (int i = 0; fd >= 0 && t->anc[i]; i++) {
        int next = open_safe(fd, t->anc[i], true, false, false, 0, NULL); close(fd);
        if (next < 0) fprintf(stderr, "ERROR: Refusing ancestor '%s': symlink, missing, or untrusted.\n", t->anc[i]);
        fd = next;
    }
    return fd;
}

static int walk_tree(int dir_fd, dev_t root_dev, bool do_unlink) {
    int dfd = dup(dir_fd), rc = 0;
    DIR *dir = (dfd >= 0) ? fdopendir(dfd) : NULL;
    if (!dir) { if (dfd >= 0) close(dfd); return -1; }
    rewinddir(dir);
    for (struct dirent *e; (e = readdir(dir)) != NULL && rc == 0; ) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
#ifdef SKYMIC_HELPER_TEST
        const char *fm = getenv("SKYMIC_TEST_FAKE_MOUNT");
        if (fm && *fm && !strcmp(e->d_name, fm)) { errno = EXDEV; rc = -1; break; }
#endif
        struct stat st;
        if (fstatat(dir_fd, e->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0) { if (!do_unlink || errno != ENOENT) rc = -1; continue; }
        if (st.st_dev != root_dev) { errno = EXDEV; rc = -1; break; }
        if (S_ISDIR(st.st_mode)) {
            int sub = openat(dir_fd, e->d_name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
            struct stat sst;
            if (sub < 0 || fstat(sub, &sst) != 0 || sst.st_dev != root_dev || walk_tree(sub, root_dev, do_unlink) != 0) rc = -1;
            if (sub >= 0) close(sub);
            if (!rc && do_unlink && unlinkat(dir_fd, e->d_name, AT_REMOVEDIR) != 0 && errno != ENOENT) rc = -1;
        } else if (do_unlink && unlinkat(dir_fd, e->d_name, 0) != 0 && errno != ENOENT) rc = -1;
    }
    closedir(dir); return rc;
}

static bool cf_copy(CFTypeRef v, char *b, size_t n) { return v && CFGetTypeID(v) == CFStringGetTypeID() && CFStringGetCString((CFStringRef)v, b, (CFIndex)n, kCFStringEncodingUTF8); }

// Returns 0 = absent, 1 = verified SkyMic bundle, -1 = refused/error.
static int inspect_bundle(int pfd, const char *name, const TargetSpec *t, const char *want_sha, BundleInfo *out, int *out_fd, struct stat *out_st) {
    if (out_fd) *out_fd = -1; if (out_st) memset(out_st, 0, sizeof(*out_st));
    struct stat bst, pst;
    int bfd = open_safe(pfd, name, true, t->admin, false, 0, &bst);
    if (bfd < 0) { if (errno == ENOENT) return 0; fprintf(stderr, "ERROR: Refusing %s: symlink, non-directory, or untrusted owner (%s).\n", t->label, strerror(errno)); return -1; }
    int cfd = open_safe(bfd, "Contents", true, t->admin, true, bst.st_dev, NULL);
    int plfd = open_safe(cfd, "Info.plist", false, t->admin, true, bst.st_dev, &pst), efd = -1;
    if (want_sha) {
        int mfd = open_safe(cfd, "MacOS", true, t->admin, true, bst.st_dev, NULL);
        efd = open_safe(mfd, "SkyMic", false, t->admin, true, bst.st_dev, NULL);
        if (mfd >= 0) close(mfd);
    }
    if (cfd >= 0) close(cfd);
    if (plfd < 0 || pst.st_size > 1048576) {
        fprintf(stderr, "ERROR: Refusing %s: Contents/Info.plist missing, non-regular, or untrusted.\n", t->label);
        if (efd >= 0) close(efd); if (plfd >= 0) close(plfd); close(bfd); return -1;
    }
    uint8_t *buf = malloc((size_t)pst.st_size); ssize_t got = 0, r;
    while (buf && got < pst.st_size && (r = read(plfd, buf + got, (size_t)(pst.st_size - got))) > 0) got += r;
    close(plfd);
    CFDataRef data = (buf && got == pst.st_size) ? CFDataCreateWithBytesNoCopy(NULL, buf, (CFIndex)got, kCFAllocatorNull) : NULL;
    CFPropertyListRef pl = data ? CFPropertyListCreateWithData(NULL, data, kCFPropertyListImmutable, NULL, NULL) : NULL;
    if (data) CFRelease(data); free(buf);
    BundleInfo info = {0}; bool ok = false;
    if (pl && CFGetTypeID(pl) == CFDictionaryGetTypeID()) {
        CFDictionaryRef d = (CFDictionaryRef)pl;
        ok = cf_copy(CFDictionaryGetValue(d, CFSTR("CFBundleIdentifier")), info.id, sizeof(info.id));
        cf_copy(CFDictionaryGetValue(d, CFSTR("CFBundleShortVersionString")), info.ver, sizeof(info.ver));
        cf_copy(CFDictionaryGetValue(d, CFSTR("CFBundleVersion")), info.build, sizeof(info.build));
        cf_copy(CFDictionaryGetValue(d, CFSTR("CFBundleExecutable")), info.exec, sizeof(info.exec));
    }
    if (pl) CFRelease(pl);
    bool exec_ok = !want_sha || (!strcmp(info.exec, "SkyMic") && sha256_fd_eq(efd, want_sha));
    if (efd >= 0) close(efd);
    if (!ok || strcmp(info.id, t->id) != 0 || !exec_ok || walk_tree(bfd, bst.st_dev, false) != 0) {
        fprintf(stderr, "ERROR: Refusing %s: invalid bundle ID '%s', executable, or cross-volume tree.\n", t->label, info.id);
        close(bfd); return -1;
    }
    if (out) *out = info; if (out_st) *out_st = bst; if (out_fd) *out_fd = bfd; else close(bfd);
    return 1;
}

static int cmp_ver(const char *a, const char *b) {
    for (a = a ? a : "", b = b ? b : ""; *a || *b; ) {
        char *ea = (char *)a, *eb = (char *)b;
        unsigned long va = *a ? strtoul(a, &ea, 10) : 0, vb = *b ? strtoul(b, &eb, 10) : 0;
        if (va != vb) return (va < vb) ? -1 : 1;
        a = (*ea == '.') ? ea + 1 : ea; b = (*eb == '.') ? eb + 1 : eb;
        while (*a && (*a < '0' || *a > '9')) a++;
        while (*b && (*b < '0' || *b > '9')) b++;
    }
    return 0;
}

static int check_dest(int idx, const char *ver, const char *build, const char *sha) {
    const TargetSpec *t = &kTargets[idx]; int pfd = open_parent(t); if (pfd < 0) return 1;
    BundleInfo info; int rc = inspect_bundle(pfd, t->name, t, sha, &info, NULL, NULL); close(pfd);
    if (rc <= 0) { if (rc == 0 && sha) fprintf(stderr, "ERROR: Expected %s %s (%s) missing.\n", t->label, ver, build); return (rc < 0 || sha) ? 1 : 0; }
    if (sha && (strcmp(info.ver, ver) || strcmp(info.build, build)))
        { fprintf(stderr, "ERROR: Installed %s %s (%s) != package %s (%s).\n", t->label, info.ver, info.build, ver, build); return 1; }
    if (!sha && ver) {
        int c = cmp_ver(info.ver, ver);
        if (c > 0 || (c == 0 && cmp_ver(info.build, build) > 0))
            { fprintf(stderr, "ERROR: Refusing downgrade: %s %s (%s) > installer %s (%s).\n", t->label, info.ver, info.build, ver, build); return 1; }
    }
    return 0;
}

static int cmd_remove_bundle(const char *kind) {
    int idx = !strcmp(kind, "app") ? 0 : (!strcmp(kind, "driver") ? 1 : -1); if (idx < 0) return 2;
    const TargetSpec *t = &kTargets[idx]; int pfd = open_parent(t), orig_fd = -1, qfd = -1, qbfd = -1, ret = 1;
    if (pfd < 0) return 1;
    struct stat orig_st = {0}, qst_b = {0}, qst;
    int rc = inspect_bundle(pfd, t->name, t, NULL, NULL, &orig_fd, &orig_st);
    if (rc <= 0) { close(pfd); if (rc == 0) printf("STATUS=ABSENT\n"); return rc < 0; }
    char qname[64]; snprintf(qname, sizeof(qname), ".skymic-rm-%d-%u", (int)getpid(), arc4random());
    if (mkdirat(pfd, qname, 0700) != 0) { close(orig_fd); close(pfd); fprintf(stderr, "ERROR: mkdir quarantine failed.\n"); return 1; }
    qfd = openat(pfd, qname, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (qfd < 0 || fchmod(qfd, 0700) != 0 || fstat(qfd, &qst) != 0 || qst.st_uid != geteuid() || qst.st_dev != orig_st.st_dev)
        { fprintf(stderr, "ERROR: Cannot secure private quarantine folder for %s.\n", t->label); goto cleanup; }
#ifdef SKYMIC_HELPER_TEST
    const char *swap = getenv("SKYMIC_TEST_PRE_RENAME_CMD"); if (swap && *swap) (void)system(swap);
#endif
    if (renameat(pfd, t->name, qfd, "target") != 0) {
        if (errno == ENOENT) { printf("STATUS=ABSENT\n"); ret = 0; }
        else fprintf(stderr, "ERROR: Failed to quarantine %s: %s\n", t->label, strerror(errno));
        goto cleanup;
    }
    if (inspect_bundle(qfd, "target", t, NULL, NULL, &qbfd, &qst_b) != 1 || qst_b.st_dev != orig_st.st_dev || qst_b.st_ino != orig_st.st_ino) {
        int rb = renameatx_np(qfd, "target", pfd, t->name, RENAME_EXCL);
        fprintf(stderr, rb == 0 ? "ERROR: Quarantine identity mismatch for %s; renamed back.\n"
                                : "ERROR: Quarantine mismatch and rename-back failed for %s.\n", t->label);
        goto cleanup;
    }
    close(orig_fd); orig_fd = -1;
    if (walk_tree(qbfd, qst_b.st_dev, true) != 0 || unlinkat(qfd, "target", AT_REMOVEDIR) != 0)
        { fprintf(stderr, "ERROR: Failed deleting verified %s: %s\n", t->label, strerror(errno)); goto cleanup; }
    printf("STATUS=REMOVED\n"); ret = 0;
cleanup:
    if (orig_fd >= 0) close(orig_fd); if (qbfd >= 0) close(qbfd); if (qfd >= 0) close(qfd);
    (void)unlinkat(pfd, qname, AT_REMOVEDIR); close(pfd); return ret;
}

static int find_pids(bool (*pred)(pid_t, const char *, void *), void *ctx, pid_t **out) {
    *out = NULL; int est = proc_listallpids(NULL, 0), cap = est * 2 + 256, n = 0, found = 0;
    if (est <= 0) return -1;
    pid_t *all = NULL;
    for (int t = 0; t < 3; t++, cap *= 2) {
        free(all); if (!(all = calloc((size_t)cap, sizeof(pid_t)))) return -1;
        if ((n = proc_listallpids(all, cap * (int)sizeof(pid_t))) < 0) { free(all); return -1; }
        if (n < cap) break;
    }
    pid_t *res = (n < cap) ? calloc((size_t)(n + 1), sizeof(pid_t)) : NULL;
    if (!res) { free(all); return -1; }
    for (int i = 0; i < n; i++) {
        char path[PROC_PIDPATHINFO_MAXSIZE];
        if (all[i] > 0 && proc_pidpath(all[i], path, sizeof(path)) > 0 && pred(all[i], path, ctx)) res[found++] = all[i];
    }
    free(all); *out = res; return found;
}

static bool match_path(pid_t pid, const char *p, void *ctx) { (void)pid; return !strcmp(p, (const char *)ctx); }

static int cmd_stop_app(void) {
    const char *exec_path = kAppExec;
#ifdef SKYMIC_HELPER_TEST
    const char *ov = getenv("SKYMIC_TEST_APP_EXEC"); if (ov && *ov) exec_path = ov;
#endif
    pid_t *pids = NULL; int n = find_pids(match_path, (void *)exec_path, &pids);
    for (int round = 0; n > 0 && round < 2; round++) {
        for (int i = 0; i < n; i++) {
            char cur[PROC_PIDPATHINFO_MAXSIZE];
            if (proc_pidpath(pids[i], cur, sizeof(cur)) > 0 && !strcmp(cur, exec_path) &&
                kill(pids[i], round ? SIGKILL : SIGTERM) != 0 && errno != ESRCH)
                fprintf(stderr, "ERROR: Failed to signal pid %d: %s\n", (int)pids[i], strerror(errno));
        }
        for (int p = 0; n > 0 && p < (round ? 10 : 20); p++) {
            free(pids); pids = NULL; usleep(200000); n = find_pids(match_path, (void *)exec_path, &pids);
        }
    }
    if (n < 0) fprintf(stderr, "ERROR: Process enumeration failed.\n");
    else if (n > 0) fprintf(stderr, "ERROR: %d SkyMic process(es) still running (e.g. pid %d).\n", n, (int)pids[0]);
    free(pids); return n != 0;
}

static bool ca_prop(AudioObjectID o, AudioObjectPropertySelector s, AudioObjectPropertyScope sc, UInt32 *sz, void *buf) {
    AudioObjectPropertyAddress a = { s, sc, kAudioObjectPropertyElementMain };
    return (buf ? AudioObjectGetPropertyData(o, &a, 0, NULL, sz, buf) : AudioObjectGetPropertyDataSize(o, &a, 0, NULL, sz)) == noErr;
}
static bool ca_ids(AudioObjectID o, AudioObjectPropertySelector s, AudioObjectPropertyScope sc, UInt32 max_n, UInt32 *cnt, AudioObjectID **out) {
    UInt32 bytes = 0; *cnt = 0; if (out) *out = NULL;
    if (!ca_prop(o, s, sc, &bytes, NULL) || (bytes % sizeof(AudioObjectID))) return false;
    UInt32 n = bytes / sizeof(AudioObjectID); *cnt = n;
    if (n == 0 || n > max_n) return true;
    AudioObjectID *buf = calloc(n, sizeof(AudioObjectID));
    if (!buf || !ca_prop(o, s, sc, &bytes, buf)) { free(buf); return false; }
    *cnt = bytes / sizeof(AudioObjectID);
    if (out) *out = buf; else free(buf);
    return true;
}

static bool scope_ready(AudioObjectID dev, AudioObjectPropertyScope sc) {
    UInt32 sz = 0, ch = 0, scnt = 0;
    if (!ca_prop(dev, kAudioDevicePropertyStreamConfiguration, sc, &sz, NULL) || sz < sizeof(AudioBufferList)) return false;
    AudioBufferList *abl = malloc(sz);
    UInt32 maxb = (UInt32)((sz - offsetof(AudioBufferList, mBuffers)) / sizeof(AudioBuffer));
    if (!abl || !ca_prop(dev, kAudioDevicePropertyStreamConfiguration, sc, &sz, abl) || abl->mNumberBuffers > maxb) { free(abl); return false; }
    for (UInt32 i = 0; i < abl->mNumberBuffers; i++) ch += abl->mBuffers[i].mNumberChannels;
    free(abl);
    AudioObjectID *st = NULL;
    if (ch != 2 || !ca_ids(dev, kAudioDevicePropertyStreams, sc, 256, &scnt, &st) || scnt == 0 || !st) { free(st); return false; }
    AudioStreamBasicDescription fmt; UInt32 fsz = sizeof(fmt);
    bool ok = ca_prop(st[0], kAudioStreamPropertyVirtualFormat, kGlob, &fsz, &fmt) && fmt.mSampleRate > 0.0 && fmt.mChannelsPerFrame > 0;
    free(st); return ok;
}

static int cmd_probe_device(void) {
    UInt32 plg = 0, count = 0; AudioObjectID *ids = NULL;
    if (!ca_ids(kAudioObjectSystemObject, kAudioHardwarePropertyPlugInList, kGlob, 199, &plg, NULL)) { printf("DEVICE=UNKNOWN PLUGINS=-1\n"); return PROBE_UNKNOWN; }
    if (plg >= 200) { printf("DEVICE=FLOODED PLUGINS=%u\n", (unsigned)plg); return PROBE_FLOODED; }
    if (plg < 2 || !ca_ids(kAudioObjectSystemObject, kAudioHardwarePropertyDevices, kGlob, 4096, &count, &ids) || (count > 0 && !ids))
        { free(ids); printf("DEVICE=UNKNOWN PLUGINS=%u\n", (unsigned)plg); return PROBE_UNKNOWN; }
    AudioObjectID found = kAudioObjectUnknown; bool unread = false;
    for (UInt32 i = 0; i < count; i++) {
        CFStringRef uid = NULL; UInt32 sz = sizeof(uid); char buf[256];
        if (!ca_prop(ids[i], kAudioDevicePropertyDeviceUID, kGlob, &sz, &uid) || !uid) { unread = true; continue; }
        bool ok = CFStringGetCString(uid, buf, sizeof(buf), kCFStringEncodingUTF8); CFRelease(uid);
        if (!ok) unread = true; else if (!strcmp(buf, kDevUID)) { found = ids[i]; break; }
    }
    free(ids);
    if (found == kAudioObjectUnknown) { printf("DEVICE=%s PLUGINS=%u\n", unread ? "UNKNOWN" : "ABSENT", (unsigned)plg); return unread ? PROBE_UNKNOWN : PROBE_ABSENT; }
    UInt32 alive = 0, asz = sizeof(alive), rsz = sizeof(Float64); Float64 rate = 0.0;
    bool ready = ca_prop(found, kAudioDevicePropertyDeviceIsAlive, kGlob, &asz, &alive) && alive &&
                 ca_prop(found, kAudioDevicePropertyNominalSampleRate, kGlob, &rsz, &rate) && rate > 0.0 &&
                 scope_ready(found, kAudioObjectPropertyScopeInput) && scope_ready(found, kAudioObjectPropertyScopeOutput);
    printf("DEVICE=%s PLUGINS=%u\n", ready ? "READY" : "PRESENT_NOT_READY", (unsigned)plg);
    return ready ? PROBE_READY : PROBE_PRESENT_NOT_READY;
}

static int run_probe_bounded(int timeout_ms, int *out_plg) {
    if (out_plg) *out_plg = -1;
    char self[PATH_MAX], out[256] = {0}; uint32_t sz = sizeof(self);
    const char *bin = self; char *argv[4] = { self, "probe-device", NULL, NULL };
#ifdef SKYMIC_HELPER_TEST
    const char *ov = getenv("SKYMIC_TEST_PROBE_CMD");
    if (ov && *ov) { bin = "/bin/sh"; argv[0] = "/bin/sh"; argv[1] = "-c"; argv[2] = (char *)ov; } else
#endif
    if (_NSGetExecutablePath(self, &sz) != 0) return PROBE_UNKNOWN;
    int pfd[2]; if (pipe(pfd) != 0) return PROBE_UNKNOWN;
    fcntl(pfd[0], F_SETFD, FD_CLOEXEC); fcntl(pfd[1], F_SETFD, FD_CLOEXEC); fcntl(pfd[0], F_SETFL, O_NONBLOCK);
    posix_spawn_file_actions_t fa; posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, pfd[1], STDOUT_FILENO);
    posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addclose(&fa, pfd[0]); posix_spawn_file_actions_addclose(&fa, pfd[1]);
    pid_t child = -1; int sp = posix_spawn(&child, bin, &fa, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&fa); close(pfd[1]);
    if (sp != 0 || child <= 0) { close(pfd[0]); return PROBE_UNKNOWN; }
    size_t olen = 0; int st = 0; bool done = false;
    double end = mono_sec() + (double)(timeout_ms > 100 ? timeout_ms : 100) / 1000.0;
    for (ssize_t r; mono_sec() < end; usleep(25000)) {
        while (olen + 1 < sizeof(out) && (r = read(pfd[0], out + olen, sizeof(out) - 1 - olen)) > 0) olen += (size_t)r;
        pid_t w = waitpid(child, &st, WNOHANG);
        if (w == child) { done = true; break; }
        if (w < 0 && errno != EINTR) { close(pfd[0]); return PROBE_UNKNOWN; }
    }
    if (!done) {
        (void)kill(child, SIGKILL);
        for (double rend = mono_sec() + 0.5; mono_sec() < rend; usleep(15000)) { pid_t w = waitpid(child, &st, WNOHANG); if (w == child || (w < 0 && errno == ECHILD)) break; }
        close(pfd[0]); return PROBE_UNKNOWN;
    }
    for (ssize_t r; olen + 1 < sizeof(out) && (r = read(pfd[0], out + olen, sizeof(out) - 1 - olen)) > 0; ) olen += (size_t)r;
    close(pfd[0]);
    if (!WIFEXITED(st)) return PROBE_UNKNOWN;
    const char *p = strstr(out, "PLUGINS=");
    if (out_plg && p) { char *ep = NULL; long v = strtol(p + 8, &ep, 10); if (ep != p + 8 && v >= -1 && v <= INT_MAX) *out_plg = (int)v; }
    return WEXITSTATUS(st);
}

static bool get_daemon_id(pid_t pid, const DaemonFilter *f, DaemonId *out) {
    char path[PROC_PIDPATHINFO_MAXSIZE]; struct proc_bsdinfo b;
    if (pid <= 0 || proc_pidpath(pid, path, sizeof(path)) <= 0 || strcmp(path, f->path) != 0) return false;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &b, sizeof(b)) != (int)sizeof(b) || b.pbi_uid != f->uid) return false;
    if (out) { out->pid = pid; out->sec = b.pbi_start_tvsec; out->usec = b.pbi_start_tvusec; }
    return true;
}
static bool daemon_same(DaemonId d, const DaemonFilter *f) { DaemonId c; return get_daemon_id(d.pid, f, &c) && c.sec == d.sec && c.usec == d.usec; }
static bool match_daemon(pid_t pid, const char *p, void *ctx) { (void)p; return get_daemon_id(pid, (const DaemonFilter *)ctx, NULL); }
static bool any_old_alive(const DaemonId *old, int n, const DaemonFilter *f) { for (int i = 0; i < n; i++) if (daemon_same(old[i], f)) return true; return false; }
static bool signal_old(const DaemonId *old, int n, const DaemonFilter *f, int sig) {
    for (int i = 0; i < n; i++)
        if (daemon_same(old[i], f) && kill(old[i].pid, sig) != 0 && errno != ESRCH)
            { fprintf(stderr, "ERROR: Failed sig %d on %s (pid %d): %s\n", sig, f->path, (int)old[i].pid, strerror(errno)); return false; }
    return true;
}

static int cmd_restart_coreaudiod(const char *mode, int timeout_sec) {
    bool exp_present = !strcmp(mode, "expect-present");
    if (!exp_present && strcmp(mode, "expect-absent")) return 2;
    double deadline = mono_sec() + (double)(timeout_sec > 0 ? timeout_sec : 75);
    DaemonFilter df = { kAudioPath, 0 }; DaemonId new_d = { 0, 0, 0 }; bool skip_daemon = false;
#ifdef SKYMIC_HELPER_TEST
    const char *dov = getenv("SKYMIC_TEST_DAEMON_EXEC");
    if (dov && *dov) { df.path = dov; df.uid = geteuid(); }
    else if (getenv("SKYMIC_TEST_SKIP_DAEMON_KILL")) { skip_daemon = true; new_d.pid = 1; }
#endif
    if (!skip_daemon) {
        if (df.path == kAudioPath) { struct passwd *pw = getpwnam(kAudioUser); if (!pw) { fprintf(stderr, "ERROR: System user '%s' not found.\n", kAudioUser); return 1; } df.uid = pw->pw_uid; }
        pid_t *op = NULL; int raw_n = find_pids(match_daemon, &df, &op), old_n = 0;
        DaemonId *old = (raw_n > 0) ? calloc((size_t)raw_n, sizeof(DaemonId)) : NULL;
        for (int i = 0; old && i < raw_n; i++) if (get_daemon_id(op[i], &df, &old[old_n])) old_n++;
        free(op);
        if (old_n <= 0) { free(old); fprintf(stderr, "ERROR: Verified %s not found.\n", df.path); return 1; }
        if (!signal_old(old, old_n, &df, SIGTERM)) { free(old); return 1; }
        double grace = mono_sec() + 5.0; if (grace > deadline) grace = deadline;
        while (mono_sec() < grace && any_old_alive(old, old_n, &df)) usleep(100000);
        if (!signal_old(old, old_n, &df, SIGKILL)) { free(old); return 1; }
        while (mono_sec() < deadline && new_d.pid <= 0) {
            if (!any_old_alive(old, old_n, &df)) {
                pid_t *cur = NULL; int cn = find_pids(match_daemon, &df, &cur);
                for (int i = 0; i < cn && new_d.pid <= 0; i++) {
                    DaemonId c; if (!get_daemon_id(cur[i], &df, &c)) continue;
                    bool was = false; for (int j = 0; j < old_n; j++) if (c.pid == old[j].pid && c.sec == old[j].sec && c.usec == old[j].usec) was = true;
                    if (!was) new_d = c;
                }
                free(cur);
            }
            if (new_d.pid <= 0) usleep(200000);
        }
        free(old);
        if (new_d.pid <= 0) { fprintf(stderr, "ERROR: Timed out waiting for %s respawn.\n", df.path); return 1; }
    }
    int target_rc = exp_present ? PROBE_READY : PROBE_ABSENT, stable = 0, stable_plg = -1, cap_ms = 25000;
#ifdef SKYMIC_HELPER_TEST
    const char *cm = getenv("SKYMIC_TEST_CHILD_MS"); if (cm && atoi(cm) > 0) cap_ms = atoi(cm);
#endif
    while (mono_sec() < deadline) {
        if (!skip_daemon && !daemon_same(new_d, &df)) { fprintf(stderr, "ERROR: %s (pid %d) changed during verification.\n", df.path, (int)new_d.pid); return 1; }
        int rem = (int)((deadline - mono_sec()) * 1000.0), plg = -1; if (rem <= 0) break;
        int rc = run_probe_bounded(rem > cap_ms ? cap_ms : rem, &plg);
        if (!skip_daemon && !daemon_same(new_d, &df)) { fprintf(stderr, "ERROR: %s (pid %d) changed during verification.\n", df.path, (int)new_d.pid); return 1; }
        if (plg >= 200) { printf("macOS audio is overloaded by another system service. Restart your Mac to finish.\n"); return PROBE_FLOODED; }
        if (plg >= 2 && rc == target_rc) {
            if (stable == 0 || plg != stable_plg) { stable_plg = plg; stable = 1; } else stable++;
            if (stable >= 3) { printf("Core Audio restarted (pid %d, plugins=%d); SkyMic %s.\n", (int)new_d.pid, stable_plg, exp_present ? "ready" : "absent"); return 0; }
        } else { stable = 0; stable_plg = -1; }
        double left = deadline - mono_sec(), w = (stable > 0 || plg >= 0) ? 1.0 : 0.5;
        if (left <= 0.0) break; if (w > left) w = left;
        struct timespec ts = { (time_t)w, (long)((w - (double)(time_t)w) * 1e9) }; nanosleep(&ts, NULL);
    }
    fprintf(stderr, "ERROR: Timed out waiting for SkyMic to be %s (pid %d).\n", exp_present ? "ready" : "absent", (int)new_d.pid);
    return 1;
}

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    const char *c = argv[1];
    if (!strcmp(c, "preflight-install") && argc >= 4) return check_dest(0, argv[2], argv[3], NULL) || check_dest(1, argv[2], argv[3], NULL);
    if (!strcmp(c, "preflight-uninstall")) return check_dest(0, NULL, NULL, NULL) || check_dest(1, NULL, NULL, NULL);
    if (!strcmp(c, "verify-installed") && argc >= 6) return check_dest(0, argv[2], argv[3], argv[4]) || check_dest(1, argv[2], argv[3], argv[5]);
    if (!strcmp(c, "postinstall") && argc >= 6) {
        int rc = cmd_restart_coreaudiod("expect-present", argc >= 7 ? atoi(argv[6]) : 75);
        return (rc == 0 || rc == PROBE_FLOODED) ? (check_dest(0, argv[2], argv[3], argv[4]) || check_dest(1, argv[2], argv[3], argv[5])) : 1;
    }
    if (!strcmp(c, "stop-app")) return cmd_stop_app();
    if (!strcmp(c, "remove-bundle") && argc >= 3) return cmd_remove_bundle(argv[2]);
    if (!strcmp(c, "probe-device")) return cmd_probe_device();
    if (!strcmp(c, "probe-bounded")) return run_probe_bounded(argc >= 3 ? atoi(argv[2]) : 2000, NULL);
    if (!strcmp(c, "restart-coreaudiod") && argc >= 3) return cmd_restart_coreaudiod(argv[2], argc >= 4 ? atoi(argv[3]) : 75);
    return 2;
}
