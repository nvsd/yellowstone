// Open Games launcher: placeholder used on platforms where OpenSSL 3.5+ is
// not wired into the build yet (macOS, Windows). Every operation reports
// "unsupported" (-1), which the engine treats as a refusal: no install is
// written and no DRM game starts. Replace with og_crypto.c once libcrypto
// is linked on that platform.
#include <stdint.h>
#include <stddef.h>

int og_crypto_pq_ready(void) { return 0; }
uint64_t og_crypto_openssl_version(void) { return 0; }
int og_mldsa65_verify(const uint8_t *a, size_t al, const uint8_t *b, size_t bl, const uint8_t *c, size_t cl) {
    (void)a; (void)al; (void)b; (void)bl; (void)c; (void)cl; return -1;
}
int og_mldsa65_keygen_sign(const uint8_t *a, size_t al, uint8_t *b, size_t bl, uint8_t *c, size_t cl) {
    (void)a; (void)al; (void)b; (void)bl; (void)c; (void)cl; return -1;
}
int og_kem_keygen(uint8_t *a, size_t al, uint8_t *b, size_t bl) { (void)a; (void)al; (void)b; (void)bl; return -1; }
int og_kem_encap(const uint8_t *a, size_t al, uint8_t *b, size_t bl, uint8_t *c, size_t cl) {
    (void)a; (void)al; (void)b; (void)bl; (void)c; (void)cl; return -1;
}
int og_kem_decap(const uint8_t *a, size_t al, const uint8_t *b, size_t bl, uint8_t *c, size_t cl) {
    (void)a; (void)al; (void)b; (void)bl; (void)c; (void)cl; return -1;
}
int og_aes256gcm_open(const uint8_t *k, size_t kl, const uint8_t *n, size_t nl, const uint8_t *a, size_t al,
                      const uint8_t *i, size_t il, uint8_t *o, size_t ol) {
    (void)k; (void)kl; (void)n; (void)nl; (void)a; (void)al; (void)i; (void)il; (void)o; (void)ol; return -1;
}
int og_aes256gcm_seal(const uint8_t *k, size_t kl, const uint8_t *n, size_t nl, const uint8_t *a, size_t al,
                      const uint8_t *i, size_t il, uint8_t *o, size_t ol) {
    (void)k; (void)kl; (void)n; (void)nl; (void)a; (void)al; (void)i; (void)il; (void)o; (void)ol; return -1;
}
int og_sha256(const uint8_t *i, size_t il, uint8_t *o, size_t ol) { (void)i; (void)il; (void)o; (void)ol; return -1; }
