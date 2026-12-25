// Shared URL check for og_open_url: https only, at most 2048 bytes, and only
// printable ASCII with no quotes, backslashes, spaces or control bytes.
#include <stddef.h>
#include <stdint.h>

static int og_open_check(const uint8_t *url, size_t len) {
    static const char prefix[] = "https://";
    if (!url || len <= 8 || len > 2048) return 0;
    for (size_t i = 0; i < 8; i++) if (url[i] != (uint8_t)prefix[i]) return 0;
    for (size_t i = 0; i < len; i++) {
        uint8_t b = url[i];
        if (b <= 0x20 || b >= 0x7f) return 0;
        if (b == '"' || b == '\'' || b == '\\' || b == '`' || b == '<' || b == '>' || b == '^' || b == '|') return 0;
    }
    return 1;
}
