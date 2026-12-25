// Open Games launcher: HTTPS GET over libcurl. TLS is done by libcurl's
// TLS backend with certificate and host verification on (the defaults, set
// explicitly below). Only https:// URLs are accepted, redirects are never
// followed automatically, and the session token is only sent when given.
//
// Returns the body length, or: -1 network/TLS error, -2 body larger than the
// buffer, -3 URL refused, -4 could not start.
#include <curl/curl.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint8_t *buf;
    size_t cap;
    size_t len;
    int overflow;
} og_sink;

static size_t og_write(char *data, size_t size, size_t nmemb, void *user) {
    og_sink *s = (og_sink *)user;
    size_t n = size * nmemb;
    if (n > s->cap - s->len) {
        s->overflow = 1;
        return 0; // abort the transfer
    }
    memcpy(s->buf + s->len, data, n);
    s->len += n;
    return n;
}

static char *og_cstr(const uint8_t *p, size_t n) {
    if (memchr(p, 0, n)) return NULL;
    char *s = (char *)malloc(n + 1);
    if (!s) return NULL;
    memcpy(s, p, n);
    s[n] = 0;
    return s;
}

static int64_t og_http_do(int is_post, const uint8_t *url, size_t url_len, const uint8_t *token, size_t token_len,
                          const uint8_t *body, size_t body_len,
                          uint64_t max_bytes_per_sec, uint8_t *out, size_t out_cap,
                          uint32_t *status_out, uint8_t *location_out, size_t location_cap) {
    if (status_out) *status_out = 0;
    if (location_cap) location_out[0] = 0;
    if (url_len < 9 || url_len > 4096 || memcmp(url, "https://", 8) != 0) return -3;
    char *curl_url = og_cstr(url, url_len);
    if (!curl_url) return -3;
    char *auth = NULL;
    struct curl_slist *headers = NULL;
    if (token_len > 0) {
        char *tok = og_cstr(token, token_len);
        if (!tok || strchr(tok, '\r') || strchr(tok, '\n')) { free(tok); free(curl_url); return -3; }
        auth = (char *)malloc(token_len + 32);
        if (auth) { strcpy(auth, "Authorization: Bearer "); strcat(auth, tok); headers = curl_slist_append(NULL, auth); }
        free(tok);
        if (!headers) { free(auth); free(curl_url); return -4; }
    }
    if (is_post) {
        struct curl_slist *more = curl_slist_append(headers, "Content-Type: application/json");
        if (!more) { curl_slist_free_all(headers); free(auth); free(curl_url); return -4; }
        headers = more;
    }
    CURL *c = curl_easy_init();
    if (!c) { curl_slist_free_all(headers); free(auth); free(curl_url); return -4; }
    og_sink sink = { out, out_cap, 0, 0 };
    curl_easy_setopt(c, CURLOPT_URL, curl_url);
    curl_easy_setopt(c, CURLOPT_PROTOCOLS_STR, "https");
    curl_easy_setopt(c, CURLOPT_FOLLOWLOCATION, 0L);
    curl_easy_setopt(c, CURLOPT_SSL_VERIFYPEER, 1L);
    curl_easy_setopt(c, CURLOPT_SSL_VERIFYHOST, 2L);
    curl_easy_setopt(c, CURLOPT_SSLVERSION, (long)CURL_SSLVERSION_TLSv1_2);
    curl_easy_setopt(c, CURLOPT_CONNECTTIMEOUT, 15L);
    curl_easy_setopt(c, CURLOPT_LOW_SPEED_LIMIT, 1L);
    curl_easy_setopt(c, CURLOPT_LOW_SPEED_TIME, 30L);
    curl_easy_setopt(c, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(c, CURLOPT_USERAGENT, "OpenGames-Launcher");
    curl_easy_setopt(c, CURLOPT_WRITEFUNCTION, og_write);
    curl_easy_setopt(c, CURLOPT_WRITEDATA, &sink);
    if (headers) curl_easy_setopt(c, CURLOPT_HTTPHEADER, headers);
    if (is_post) {
        curl_easy_setopt(c, CURLOPT_POST, 1L);
        curl_easy_setopt(c, CURLOPT_POSTFIELDS, (const char *)(body_len ? body : (const uint8_t *)""));
        curl_easy_setopt(c, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)body_len);
    }
    if (max_bytes_per_sec > 0) curl_easy_setopt(c, CURLOPT_MAX_RECV_SPEED_LARGE, (curl_off_t)max_bytes_per_sec);
    CURLcode rc = curl_easy_perform(c);
    int64_t result;
    if (sink.overflow) {
        result = -2;
    } else if (rc != CURLE_OK) {
        result = -1;
    } else {
        long code = 0;
        char *loc = NULL;
        curl_easy_getinfo(c, CURLINFO_RESPONSE_CODE, &code);
        if (status_out) *status_out = (uint32_t)code;
        if (curl_easy_getinfo(c, CURLINFO_REDIRECT_URL, &loc) == CURLE_OK && loc && location_cap > strlen(loc)) {
            strcpy((char *)location_out, loc);
        }
        result = (int64_t)sink.len;
    }
    curl_easy_cleanup(c);
    curl_slist_free_all(headers);
    free(auth);
    free(curl_url);
    return result;
}

int64_t og_http_get(const uint8_t *url, size_t url_len, const uint8_t *token, size_t token_len,
                    uint64_t max_bytes_per_sec, uint8_t *out, size_t out_cap,
                    uint32_t *status_out, uint8_t *location_out, size_t location_cap) {
    return og_http_do(0, url, url_len, token, token_len, NULL, 0, max_bytes_per_sec, out, out_cap, status_out, location_out, location_cap);
}

// POST with a JSON body (Content-Type: application/json). Same rules and
// return values as og_http_get.
int64_t og_http_post(const uint8_t *url, size_t url_len, const uint8_t *token, size_t token_len,
                     const uint8_t *body, size_t body_len, uint8_t *out, size_t out_cap,
                     uint32_t *status_out, uint8_t *location_out, size_t location_cap) {
    if (body_len > 1048576) return -3;
    return og_http_do(1, url, url_len, token, token_len, body, body_len, 0, out, out_cap, status_out, location_out, location_cap);
}
