// Opens an https page in the user's default browser on Linux and macOS.
// No shell is involved: the opener program is started directly with the URL
// as its single argument. Returns 1 started, 0 refused, -1 could not start.
#include "og_open_check.h"
#include <spawn.h>
#include <string.h>
#include <sys/types.h>

extern char **environ;

int32_t og_open_url_ok(const uint8_t *url, size_t len) { return og_open_check(url, len); }

int32_t og_open_url(const uint8_t *url, size_t len) {
    if (!og_open_check(url, len)) return 0;
    char buf[2049];
    memcpy(buf, url, len);
    buf[len] = 0;
#ifdef __APPLE__
    char *const argv[] = { "open", buf, NULL };
    const char *prog = "/usr/bin/open";
    pid_t pid;
    return posix_spawn(&pid, prog, NULL, NULL, argv, environ) == 0 ? 1 : -1;
#else
    char *const argv[] = { "xdg-open", buf, NULL };
    pid_t pid;
    return posix_spawnp(&pid, "xdg-open", NULL, NULL, argv, environ) == 0 ? 1 : -1;
#endif
}
