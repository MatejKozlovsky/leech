// Standalone smoke test for packaging/fsevents.m (run on macOS only).
//
// Build (from repo root):
//   clang -std=c23 -fobjc-arc -Wall -Wextra -framework CoreServices \
//     tools/fsevents_smoke.m packaging/fsevents.m -o /tmp/fsevents_smoke
//
// Run:
//   /tmp/fsevents_smoke /Volumes/BotScratch/some-tiny-dir
//   /tmp/fsevents_smoke /Volumes/BotScratch/some-tiny-dir <since_id>
//
// Starting from current_event_id-128 only replays the last 128 volume-wide
// event ids. If those ids belong to other paths, collect prints count=0 even
// when the watched root changed earlier. Pass an explicit since_id captured
// before the mutation to see the events for that root.
//
// The collect call layout matches leech FseventsNative.collect (see fsevents.blood).
#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum {
    LEECH_FSE_OK = 0,
    LEECH_FSE_ERR = 2,
};

extern int leech_fsevents_current_event_id(uint64_t *out_id);
extern int leech_fsevents_volume_uuid(const char *path, char out_uuid[37]);
extern int leech_fsevents_volume_persistent(const char *path, int *persistent_out);
extern int leech_fsevents_collect(
    const char *root,
    uint64_t since_id,
    uint64_t *out_last_id,
    uint32_t *out_flags,
    char *out_paths,
    uint64_t out_paths_cap,
    uint32_t *out_path_lens,
    uint64_t max_events,
    uint64_t *out_event_count,
    uint32_t *out_event_flags);

static const size_t PATH_BUF = 4 * 1024 * 1024;
static const size_t MAX_EVENTS = 8192;

static void print_flag_names(uint32_t flags) {
    struct {
        uint32_t bit;
        const char *name;
    } bits[] = {
        {0x00000001, "MustScanSubDirs"},
        {0x00000002, "UserDropped"},
        {0x00000004, "KernelDropped"},
        {0x00000008, "EventIdsWrapped"},
        {0x00000010, "HistoryDone"},
        {0x00000020, "RootChanged"},
        {0x00000040, "Mount"},
        {0x00000080, "Unmount"},
        {0x00000100, "ItemCreated"},
        {0x00000200, "ItemRemoved"},
        {0x00000400, "ItemInodeMetaMod"},
        {0x00000800, "ItemRenamed"},
        {0x00001000, "ItemModified"},
        {0x00002000, "ItemFinderInfoMod"},
        {0x00004000, "ItemChangeOwner"},
        {0x00008000, "ItemXattrMod"},
        {0x00010000, "ItemIsFile"},
        {0x00020000, "ItemIsDir"},
        {0x00040000, "ItemIsSymlink"},
        {0x00080000, "OwnEvent"},
        {0x00100000, "ItemIsHardlink"},
        {0x00200000, "ItemIsLastHardlink"},
        {0x00400000, "ItemCloned"},
    };
    int first = 1;
    for (size_t i = 0; i < sizeof(bits) / sizeof(bits[0]); i++) {
        if ((flags & bits[i].bit) == 0) continue;
        printf("%s%s", first ? "" : "|", bits[i].name);
        first = 0;
    }
    if (first) printf("-");
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: %s <scan-root> [since_id]\n", argv[0]);
        return 2;
    }
    const char *root = argv[1];

    uint64_t cur = 0;
    if (leech_fsevents_current_event_id(&cur) != LEECH_FSE_OK) {
        fprintf(stderr, "current_event_id failed\n");
        return 1;
    }
    printf("current_event_id=%llu\n", (unsigned long long)cur);

    char uuid[37] = {0};
    if (leech_fsevents_volume_uuid(root, uuid) != LEECH_FSE_OK) {
        fprintf(stderr, "volume_uuid failed for %s\n", root);
        return 1;
    }
    printf("volume_uuid=%s\n", uuid);

    int persistent = 0;
    if (leech_fsevents_volume_persistent(root, &persistent) != LEECH_FSE_OK) {
        fprintf(stderr, "volume_persistent failed\n");
        return 1;
    }
    printf("volume_persistent=%d\n", persistent);

    char *paths = calloc(1, PATH_BUF);
    uint32_t *lens = calloc(MAX_EVENTS, sizeof(uint32_t));
    uint32_t *eflags = calloc(MAX_EVENTS, sizeof(uint32_t));
    if (!paths || !lens || !eflags) {
        fprintf(stderr, "allocation failed\n");
        free(paths);
        free(lens);
        free(eflags);
        return 1;
    }

    uint64_t since = 0;
    if (argc >= 3) {
        since = strtoull(argv[2], NULL, 10);
    } else {
        since = cur > 128 ? cur - 128 : 0;
        printf("since_id defaulted to current-128=%llu (volume-wide window; count=0 is expected if those ids are outside this root)\n",
               (unsigned long long)since);
    }
    uint64_t last_id = since;
    uint32_t flags = 0;
    uint64_t count = 0;
    int rc = leech_fsevents_collect(root, since, &last_id, &flags, paths, PATH_BUF, lens, MAX_EVENTS, &count, eflags);
    printf("collect rc=%d since_id=%llu last_id=%llu flags=0x%x count=%zu\n",
           rc, (unsigned long long)since, (unsigned long long)last_id, flags, (size_t)count);
    if (rc != LEECH_FSE_OK) {
        free(paths);
        free(lens);
        free(eflags);
        return 1;
    }

    size_t off = 0;
    for (size_t i = 0; i < count; i++) {
        uint32_t len = lens[i];
        printf("  event[%zu] len=%u flags=0x%x (", i, len, eflags[i]);
        print_flag_names(eflags[i]);
        printf(") path=%.*s\n", (int)len, paths + off);
        off += (size_t)len + 1;
    }

    free(paths);
    free(lens);
    free(eflags);
    return 0;
}
