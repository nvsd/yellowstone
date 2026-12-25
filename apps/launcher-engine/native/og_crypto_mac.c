// macOS: link OpenSSL statically when scripts/vendor-openssl-macos.sh has put
// its headers and libcrypto.a under native/vendor/openssl. Otherwise build the
// placeholder that refuses every check (fail closed).
#if __has_include(<openssl/evp.h>)
__asm__(".linker_option \"-lcrypto\"");
#include "og_crypto.c"
#else
#include "og_crypto_none.c"
#endif
