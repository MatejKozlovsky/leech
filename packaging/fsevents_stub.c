// Non-macOS stub for FSEvents helpers (incremental scan falls back to full scan).
#include <stddef.h>
#include <stdint.h>
#include <string.h>

enum {
    LEECH_FSE_OK = 0,
    LEECH_FSE_UNSUPPORTED = 1,
    LEECH_FSE_ERR = 2,
};

int leech_fsevents_current_event_id(uint64_t *out_id) {
    if (!out_id) return LEECH_FSE_ERR;
    *out_id = 0;
    return LEECH_FSE_UNSUPPORTED;
}

int leech_fsevents_volume_uuid(const char *path, char out_uuid[37]) {
    (void)path;
    if (out_uuid) out_uuid[0] = '\0';
    return LEECH_FSE_UNSUPPORTED;
}

int leech_fsevents_volume_persistent(const char *path, int *persistent_out) {
    (void)path;
    if (persistent_out) *persistent_out = 0;
    return LEECH_FSE_UNSUPPORTED;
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
    (void)root;
    (void)out_paths;
    (void)out_paths_cap;
    (void)out_path_lens;
    (void)max_events;
    (void)out_event_flags;
    if (out_last_id) *out_last_id = since_id;
    if (out_flags) *out_flags = 0;
    if (out_event_count) *out_event_count = 0;
    return LEECH_FSE_UNSUPPORTED;
}