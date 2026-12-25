// Opens an https page in the user's default browser on Windows with
// ShellExecuteW. The URL is checked first and passed as the file to open,
// never through a command line. Returns 1 started, 0 refused, -1 failed.
#include "og_open_check.h"
#include <windows.h>
#include <shellapi.h>
#pragma comment(lib, "shell32.lib")

int32_t og_open_url_ok(const uint8_t *url, size_t len) { return og_open_check(url, len); }

int32_t og_open_url(const uint8_t *url, size_t len) {
    if (!og_open_check(url, len)) return 0;
    wchar_t wide[2049];
    for (size_t i = 0; i < len; i++) wide[i] = (wchar_t)url[i];
    wide[len] = 0;
    HINSTANCE r = ShellExecuteW(NULL, L"open", wide, NULL, NULL, SW_SHOWNORMAL);
    return ((INT_PTR)r > 32) ? 1 : -1;
}
