// Open Games launcher: HTTPS GET on Windows through WinHTTP. TLS is done by
// the operating system (Schannel) with certificate and host verification on
// (WinHTTP's default; no SECURITY_FLAG_IGNORE_* flag is ever set). Only
// https:// URLs are accepted, redirects are never followed automatically,
// and the session token is only sent when given.
//
// Same contract as og_http.c. Returns the body length, or: -1 network/TLS
// error, -2 body larger than the buffer, -3 URL refused, -4 could not start.
#include <windows.h>
#include <winhttp.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

static wchar_t *og_wide(const uint8_t *p, size_t n) {
    if (n == 0 || n > 8192 || memchr(p, 0, n)) return NULL;
    int need = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, (const char *)p, (int)n, NULL, 0);
    if (need <= 0) return NULL;
    wchar_t *w = (wchar_t *)calloc((size_t)need + 1, sizeof(wchar_t));
    if (!w) return NULL;
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, (const char *)p, (int)n, w, need) != need) { free(w); return NULL; }
    return w;
}

static int64_t og_http_do(int is_post, const uint8_t *url, size_t url_len, const uint8_t *token, size_t token_len,
                          const uint8_t *body, size_t body_len,
                          uint64_t max_bytes_per_sec, uint8_t *out, size_t out_cap,
                          uint32_t *status_out, uint8_t *location_out, size_t location_cap) {
    if (status_out) *status_out = 0;
    if (location_cap) location_out[0] = 0;
    if (url_len < 9 || url_len > 4096 || memcmp(url, "https://", 8) != 0) return -3;
    for (size_t i = 0; i < token_len; i++) {
        if (token[i] == '\r' || token[i] == '\n' || token[i] == 0) return -3;
    }
    int64_t result = -4;
    wchar_t *wurl = og_wide(url, url_len);
    wchar_t *wtok = token_len ? og_wide(token, token_len) : NULL;
    wchar_t *header = NULL;
    wchar_t host[512];
    wchar_t *path = NULL;
    HINTERNET session = NULL, conn = NULL, req = NULL;
    if (!wurl || (token_len && !wtok)) { result = -3; goto done; }

    URL_COMPONENTS uc;
    memset(&uc, 0, sizeof(uc));
    uc.dwStructSize = sizeof(uc);
    uc.lpszHostName = host;
    uc.dwHostNameLength = (DWORD)(sizeof(host) / sizeof(host[0]));
    uc.dwUrlPathLength = (DWORD)-1;
    uc.dwExtraInfoLength = (DWORD)-1;
    if (!WinHttpCrackUrl(wurl, 0, 0, &uc) || uc.nScheme != INTERNET_SCHEME_HTTPS) { result = -3; goto done; }
    size_t path_len = (size_t)uc.dwUrlPathLength + (size_t)uc.dwExtraInfoLength;
    path = (wchar_t *)calloc(path_len + 2, sizeof(wchar_t));
    if (!path) goto done;
    if (uc.dwUrlPathLength) memcpy(path, uc.lpszUrlPath, uc.dwUrlPathLength * sizeof(wchar_t));
    if (uc.dwExtraInfoLength) memcpy(path + uc.dwUrlPathLength, uc.lpszExtraInfo, uc.dwExtraInfoLength * sizeof(wchar_t));
    if (path_len == 0) { path[0] = L'/'; }

    session = WinHttpOpen(L"OpenGames-Launcher", WINHTTP_ACCESS_TYPE_DEFAULT_PROXY, WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
    if (!session) goto done;
    DWORD protocols = WINHTTP_FLAG_SECURE_PROTOCOL_TLS1_2 | 0x00002000 /* TLS 1.3 */;
    if (!WinHttpSetOption(session, WINHTTP_OPTION_SECURE_PROTOCOLS, &protocols, sizeof(protocols))) {
        protocols = WINHTTP_FLAG_SECURE_PROTOCOL_TLS1_2;
        if (!WinHttpSetOption(session, WINHTTP_OPTION_SECURE_PROTOCOLS, &protocols, sizeof(protocols))) goto done;
    }
    WinHttpSetTimeouts(session, 10000, 10000, 20000, 20000);
    conn = WinHttpConnect(session, host, uc.nPort, 0);
    if (!conn) goto done;
    req = WinHttpOpenRequest(conn, is_post ? L"POST" : L"GET", path, NULL, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, WINHTTP_FLAG_SECURE);
    if (!req) goto done;
    DWORD no_redirect = WINHTTP_DISABLE_REDIRECTS;
    if (!WinHttpSetOption(req, WINHTTP_OPTION_DISABLE_FEATURE, &no_redirect, sizeof(no_redirect))) goto done;
    if (wtok) {
        size_t n = wcslen(wtok) + 32;
        header = (wchar_t *)calloc(n, sizeof(wchar_t));
        if (!header) goto done;
        wcscpy(header, L"Authorization: Bearer ");
        wcscat(header, wtok);
        if (!WinHttpAddRequestHeaders(req, header, (DWORD)-1, WINHTTP_ADDREQ_FLAG_ADD)) goto done;
    }
    if (is_post && !WinHttpAddRequestHeaders(req, L"Content-Type: application/json", (DWORD)-1, WINHTTP_ADDREQ_FLAG_ADD)) goto done;
    result = -1;
    if (!WinHttpSendRequest(req, WINHTTP_NO_ADDITIONAL_HEADERS, 0,
                            is_post && body_len ? (LPVOID)body : WINHTTP_NO_REQUEST_DATA,
                            is_post ? (DWORD)body_len : 0, is_post ? (DWORD)body_len : 0, 0)) goto done;
    if (!WinHttpReceiveResponse(req, NULL)) goto done;

    DWORD code = 0, code_len = sizeof(code);
    if (!WinHttpQueryHeaders(req, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, WINHTTP_HEADER_NAME_BY_INDEX, &code, &code_len, WINHTTP_NO_HEADER_INDEX)) goto done;

    wchar_t wloc[4097];
    DWORD loc_len = sizeof(wloc) - sizeof(wchar_t);
    if (WinHttpQueryHeaders(req, WINHTTP_QUERY_LOCATION, WINHTTP_HEADER_NAME_BY_INDEX, wloc, &loc_len, WINHTTP_NO_HEADER_INDEX) && location_cap > 1) {
        wloc[loc_len / sizeof(wchar_t)] = 0;
        int n = WideCharToMultiByte(CP_UTF8, 0, wloc, -1, (char *)location_out, (int)location_cap, NULL, NULL);
        if (n <= 0) location_out[0] = 0;
    }

    size_t total = 0;
    ULONGLONG started = GetTickCount64();
    for (;;) {
        DWORD avail = 0, got = 0;
        if (!WinHttpQueryDataAvailable(req, &avail)) goto done;
        if (avail == 0) break;
        if (avail > out_cap - total) { result = -2; goto done; }
        if (!WinHttpReadData(req, out + total, avail, &got)) goto done;
        if (got == 0) break;
        total += got;
        if (max_bytes_per_sec > 0) {
            // Bandwidth cap: wait until the average rate is back under the cap.
            ULONGLONG due_ms = (ULONGLONG)total * 1000ULL / max_bytes_per_sec;
            ULONGLONG spent = GetTickCount64() - started;
            if (due_ms > spent) Sleep((DWORD)(due_ms - spent > 5000 ? 5000 : due_ms - spent));
        }
    }
    if (status_out) *status_out = (uint32_t)code;
    result = (int64_t)total;

done:
    if (req) WinHttpCloseHandle(req);
    if (conn) WinHttpCloseHandle(conn);
    if (session) WinHttpCloseHandle(session);
    free(header);
    free(path);
    free(wtok);
    free(wurl);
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
