// Stub for Blood UI material registration on Linux when the UI package lacks the symbol.
#include <stdint.h>

uint32_t blood_linux_register_material(uint64_t host, uint32_t slot, const uint8_t *src, uint64_t len, const uint8_t *entry, uint64_t entry_len) {
    (void)host;
    (void)slot;
    (void)src;
    (void)len;
    (void)entry;
    (void)entry_len;
    return 0;
}