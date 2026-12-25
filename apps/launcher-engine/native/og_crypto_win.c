// Open Games launcher: Windows entry point for the crypto shim.
//
// If OpenSSL headers have been placed in native/vendor/openssl/include (see
// scripts/vendor-openssl-windows.ps1), this builds the real OpenSSL shim and
// links libcrypto statically. Otherwise it builds the placeholder that refuses every
// check, so a fresh clone still builds and still fails closed.
#if defined(__has_include) && __has_include(<openssl/evp.h>)
// Static libcrypto, so the launcher needs no OpenSSL DLL at run time.
#pragma comment(lib, "libcrypto_static.lib")
#pragma comment(lib, "ws2_32.lib")
#pragma comment(lib, "crypt32.lib")
#pragma comment(lib, "advapi32.lib")
#pragma comment(lib, "user32.lib")
#pragma comment(lib, "bcrypt.lib")
#include "og_crypto.c"
#else
#include "og_crypto_none.c"
#endif
