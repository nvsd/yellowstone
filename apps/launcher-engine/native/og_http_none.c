// Placeholder for platforms where libcurl is not wired into the build yet
// (macOS). Every request fails as "could not start" (-4).
#include <stdint.h>
#include <stddef.h>

int64_t og_http_get(const uint8_t *url, size_t url_len, const uint8_t *token, size_t token_len,
                    uint64_t max_bytes_per_sec, uint8_t *out, size_t out_cap,
                    uint32_t *status_out, uint8_t *location_out, size_t location_cap) {
    (void)url; (void)url_len; (void)token; (void)token_len; (void)max_bytes_per_sec; (void)out; (void)out_cap;
    if (status_out) *status_out = 0;
    if (location_cap) location_out[0] = 0;
    return -4;
}

int64_t og_http_post(const uint8_t *url, size_t url_len, const uint8_t *token, size_t token_len,
                     const uint8_t *body, size_t body_len, uint8_t *out, size_t out_cap,
                     uint32_t *status_out, uint8_t *location_out, size_t location_cap) {
    (void)url; (void)url_len; (void)token; (void)token_len; (void)body; (void)body_len; (void)out; (void)out_cap;
    if (status_out) *status_out = 0;
    if (location_cap) location_out[0] = 0;
    return -4;
}
