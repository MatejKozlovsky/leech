// macOS FSEvents collector for Leech incremental scans.
#import <CoreServices/CoreServices.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <sys/param.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum {
    LEECH_FSE_OK = 0,
    LEECH_FSE_UNSUPPORTED = 1,
    LEECH_FSE_ERR = 2,
};

int leech_fsevents_current_event_id(uint64_t *out_id) {
    if (!out_id) return LEECH_FSE_ERR;
    *out_id = FSEventsGetCurrentEventId();
    return LEECH_FSE_OK;
}

int leech_fsevents_volume_uuid(const char *path, char out_uuid[37]) {
    struct stat st;
    if (!path || !out_uuid || stat(path, &st) != 0) return LEECH_FSE_ERR;
    CFUUIDRef uuid = FSEventsCopyUUIDForDevice(st.st_dev);
    if (!uuid) {
        out_uuid[0] = '\0';
        return LEECH_FSE_ERR;
    }
    CFStringRef s = CFUUIDCreateString(kCFAllocatorDefault, uuid);
    CFRelease(uuid);
    if (!s) {
        out_uuid[0] = '\0';
        return LEECH_FSE_ERR;
    }
    Boolean ok = CFStringGetCString(s, out_uuid, 37, kCFStringEncodingUTF8);
    CFRelease(s);
    return ok ? LEECH_FSE_OK : LEECH_FSE_ERR;
}

static int fs_supports_persistent(const char *path) {
    struct statfs sfs;
    if (statfs(path, &sfs) != 0) return 0;
    if ((sfs.f_flags & MNT_LOCAL) == 0) return 0;
    if (strcmp(sfs.f_fstypename, "apfs") == 0 || strcmp(sfs.f_fstypename, "hfs") == 0) return 1;
    return 0;
}

int leech_fsevents_volume_persistent(const char *path, int *persistent_out) {
    if (!path || !persistent_out) return LEECH_FSE_ERR;
    *persistent_out = fs_supports_persistent(path);
    return LEECH_FSE_OK;
}

typedef struct {
    uint64_t since;
    uint64_t last_id;
    uint32_t aggregate_flags;
    char *paths;
    size_t paths_cap;
    uint32_t *path_lens;
    uint32_t *event_flags;
    size_t max_events;
    size_t count;
    volatile int done;
    int overflow;
} CollectCtx;

static void fse_callback(
    ConstFSEventStreamRef stream,
    void *info,
    size_t num,
    void *paths,
    const FSEventStreamEventFlags flags[],
    const FSEventStreamEventId ids[]) {
    (void)stream;
    CollectCtx *ctx = (CollectCtx *)info;
    if (!ctx) return;
    char **cpaths = (char **)paths;
    for (size_t i = 0; i < num; i++) {
        ctx->aggregate_flags |= flags[i];
        if (ids[i] > ctx->last_id) ctx->last_id = ids[i];
        if ((flags[i] & kFSEventStreamEventFlagHistoryDone) != 0) {
            ctx->done = 1;
            continue;
        }
        if (!cpaths || !cpaths[i] || !ctx->paths || !ctx->path_lens) continue;
        if (ctx->count >= ctx->max_events) {
            ctx->overflow = 1;
            continue;
        }
        size_t off = 0;
        for (size_t j = 0; j < ctx->count; j++) off += (size_t)ctx->path_lens[j] + 1;
        size_t len = strlen(cpaths[i]);
        if (len > UINT32_MAX - 1) continue;
        if (off + len + 1 > ctx->paths_cap) {
            ctx->overflow = 1;
            continue;
        }
        memcpy(ctx->paths + off, cpaths[i], len + 1);
        ctx->path_lens[ctx->count] = (uint32_t)len;
        if (ctx->event_flags) ctx->event_flags[ctx->count] = flags[i];
        ctx->count++;
    }
}

int leech_fsevents_collect(
    const char *root,
    uint64_t since_id,
    uint64_t *out_last_id,
    uint32_t *out_flags,
    char *out_paths,
    uint64_t out_paths_cap,
    uint32_t *out_path_lens,
    uint64_t max_events,
    uint64_t *out_event_count,
    uint32_t *out_event_flags) {
    if (!root || !out_last_id || !out_flags || !out_paths || !out_path_lens || !out_event_count || !out_event_flags)
        return LEECH_FSE_ERR;
    if (root[0] == '\0' || out_paths_cap == 0 || max_events == 0) return LEECH_FSE_ERR;
    if (max_events > 8192) return LEECH_FSE_ERR;

    *out_event_count = 0;
    *out_flags = 0;
    *out_last_id = since_id;
    out_paths[0] = '\0';

    CFStringRef path = CFStringCreateWithCString(kCFAllocatorDefault, root, kCFStringEncodingUTF8);
    if (!path) return LEECH_FSE_ERR;
    const void *path_ref = path;
    CFArrayRef arr = CFArrayCreate(kCFAllocatorDefault, &path_ref, 1, &kCFTypeArrayCallBacks);
    CFRelease(path);
    if (!arr) return LEECH_FSE_ERR;

    CollectCtx ctx = {
        .since = since_id,
        .last_id = since_id,
        .paths = out_paths,
        .paths_cap = (size_t)out_paths_cap,
        .path_lens = out_path_lens,
        .event_flags = out_event_flags,
        .max_events = (size_t)max_events,
        .count = 0,
        .done = 0,
        .overflow = 0,
    };

    FSEventStreamContext fctx = {.version = 0, .info = &ctx, .retain = NULL, .release = NULL, .copyDescription = NULL};
    FSEventStreamRef stream = FSEventStreamCreate(
        kCFAllocatorDefault,
        fse_callback,
        &fctx,
        arr,
        since_id,
        0.0,
        kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer);
    CFRelease(arr);
    if (!stream) return LEECH_FSE_ERR;

    dispatch_queue_t queue = dispatch_queue_create("com.github.cyriltovena.leech.fsevents", DISPATCH_QUEUE_SERIAL);
    if (!queue) {
        FSEventStreamInvalidate(stream);
        FSEventStreamRelease(stream);
        return LEECH_FSE_ERR;
    }
    FSEventStreamSetDispatchQueue(stream, queue);
    if (!FSEventStreamStart(stream)) {
        queue = NULL;
        FSEventStreamInvalidate(stream);
        FSEventStreamRelease(stream);
        return LEECH_FSE_ERR;
    }

    const CFTimeInterval deadline = CFAbsoluteTimeGetCurrent() + 30.0;
    while (!ctx.done && CFAbsoluteTimeGetCurrent() < deadline) {
        usleep(50 * 1000);
    }

    FSEventStreamStop(stream);
    FSEventStreamInvalidate(stream);
    FSEventStreamRelease(stream);
    queue = NULL;

    if (!ctx.done) return LEECH_FSE_ERR;
    if (ctx.overflow) ctx.aggregate_flags |= kFSEventStreamEventFlagMustScanSubDirs;

    *out_last_id = ctx.last_id;
    *out_flags = ctx.aggregate_flags;
    *out_event_count = ctx.count;
    return LEECH_FSE_OK;
}