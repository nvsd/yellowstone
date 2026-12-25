// Open Games launcher: Windows entry point for the crypto shim.
//
// If OpenSSL headers have been placed in native/vendor/openssl/include (see
// scripts/vendor-openssl-windows.ps1), this builds the real OpenSSL shim and
// links libcrypto. Otherwise it builds the placeholder that refuses every
// check, so a fresh clone still builds and still fails closed.
#if defined(__has_include) && __has_include(<openssl/evp.h>)
#pragma comment(lib, "libcrypto.lib")
#include "og_crypto.c"
#else
#include "og_crypto_none.c"
#endif
