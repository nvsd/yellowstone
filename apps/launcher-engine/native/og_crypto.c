// Open Games launcher: thin shim over OpenSSL's EVP API (libcrypto 3.5+).
// This is the only place the engine touches cryptography. No algorithm is
// implemented here; every operation is delegated to OpenSSL.
//
// Return convention: 1 = success / verified, 0 = failed / rejected,
// -1 = this OpenSSL build cannot do it (callers must treat as rejected).
#include <openssl/evp.h>
#include <openssl/core_names.h>
#include <openssl/crypto.h>
#include <openssl/params.h>
#include <string.h>
#include <stdint.h>
#include <stddef.h>

#define OG_MLDSA "ML-DSA-65"
#define OG_KEM "X25519MLKEM768"

static int og_has_sig(const char *name) {
    EVP_SIGNATURE *s = EVP_SIGNATURE_fetch(NULL, name, NULL);
    if (!s) return 0;
    EVP_SIGNATURE_free(s);
    return 1;
}

static int og_has_kem(const char *name) {
    EVP_KEM *k = EVP_KEM_fetch(NULL, name, NULL);
    if (!k) return 0;
    EVP_KEM_free(k);
    return 1;
}

// 1 when ML-DSA-65 and X25519MLKEM768 are both available.
int og_crypto_pq_ready(void) {
    if (OpenSSL_version_num() < 0x30500000UL) return 0;
    return og_has_sig(OG_MLDSA) && og_has_kem(OG_KEM);
}

uint64_t og_crypto_openssl_version(void) {
    return (uint64_t)OpenSSL_version_num();
}

int og_mldsa65_verify(const uint8_t *pk, size_t pk_len, const uint8_t *msg, size_t msg_len,
                      const uint8_t *sig, size_t sig_len) {
    if (!og_crypto_pq_ready()) return -1;
    if (pk_len != 1952 || sig_len != 3309) return 0;
    int ok = 0;
    EVP_PKEY *key = EVP_PKEY_new_raw_public_key_ex(NULL, OG_MLDSA, NULL, pk, pk_len);
    EVP_MD_CTX *ctx = EVP_MD_CTX_new();
    if (key && ctx && EVP_DigestVerifyInit_ex(ctx, NULL, NULL, NULL, NULL, key, NULL) == 1) {
        ok = EVP_DigestVerify(ctx, sig, sig_len, msg, msg_len) == 1;
    }
    EVP_MD_CTX_free(ctx);
    EVP_PKEY_free(key);
    return ok;
}

// Publisher/server side, used by tests: makes a key and signs one message.
int og_mldsa65_keygen_sign(const uint8_t *msg, size_t msg_len, uint8_t *pk_out, size_t pk_cap,
                           uint8_t *sig_out, size_t sig_cap) {
    if (!og_crypto_pq_ready()) return -1;
    if (pk_cap < 1952 || sig_cap < 3309) return 0;
    int ok = 0;
    size_t pk_len = pk_cap, sig_len = sig_cap;
    EVP_PKEY *key = EVP_PKEY_Q_keygen(NULL, NULL, OG_MLDSA);
    EVP_MD_CTX *ctx = EVP_MD_CTX_new();
    if (key && ctx && EVP_PKEY_get_raw_public_key(key, pk_out, &pk_len) == 1 && pk_len == 1952 &&
        EVP_DigestSignInit_ex(ctx, NULL, NULL, NULL, NULL, key, NULL) == 1 &&
        EVP_DigestSign(ctx, sig_out, &sig_len, msg, msg_len) == 1 && sig_len == 3309) {
        ok = 1;
    }
    EVP_MD_CTX_free(ctx);
    EVP_PKEY_free(key);
    return ok;
}

// X25519MLKEM768 sizes: public 1216, private 2432, ciphertext 1120, secret 64.
#define OG_KEM_PUB 1216
#define OG_KEM_PRIV 2432
#define OG_KEM_CT 1120
#define OG_KEM_SS 64

static EVP_PKEY *og_kem_import(const uint8_t *pub, size_t pub_len, const uint8_t *priv, size_t priv_len) {
    OSSL_PARAM params[3];
    int n = 0;
    if (priv) params[n++] = OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_PRIV_KEY, (void *)priv, priv_len);
    if (pub) params[n++] = OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_PUB_KEY, (void *)pub, pub_len);
    params[n] = OSSL_PARAM_construct_end();
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new_from_name(NULL, OG_KEM, NULL);
    EVP_PKEY *key = NULL;
    if (ctx && EVP_PKEY_fromdata_init(ctx) == 1) {
        if (EVP_PKEY_fromdata(ctx, &key, priv ? EVP_PKEY_KEYPAIR : EVP_PKEY_PUBLIC_KEY, params) != 1) key = NULL;
    }
    EVP_PKEY_CTX_free(ctx);
    return key;
}

int og_kem_keygen(uint8_t *pub_out, size_t pub_cap, uint8_t *priv_out, size_t priv_cap) {
    if (!og_crypto_pq_ready()) return -1;
    if (pub_cap < OG_KEM_PUB || priv_cap < OG_KEM_PRIV) return 0;
    int ok = 0;
    size_t pub_len = 0, priv_len = 0;
    EVP_PKEY *key = EVP_PKEY_Q_keygen(NULL, NULL, OG_KEM);
    if (key && EVP_PKEY_get_octet_string_param(key, OSSL_PKEY_PARAM_ENCODED_PUBLIC_KEY, pub_out, pub_cap, &pub_len) == 1 &&
        EVP_PKEY_get_octet_string_param(key, OSSL_PKEY_PARAM_PRIV_KEY, priv_out, priv_cap, &priv_len) == 1 &&
        pub_len == OG_KEM_PUB && priv_len == OG_KEM_PRIV) {
        ok = 1;
    }
    EVP_PKEY_free(key);
    return ok;
}

// Server side, used by tests: wraps a fresh shared secret for a device key.
int og_kem_encap(const uint8_t *pub, size_t pub_len, uint8_t *ct_out, size_t ct_cap, uint8_t *ss_out, size_t ss_cap) {
    if (!og_crypto_pq_ready()) return -1;
    if (pub_len != OG_KEM_PUB || ct_cap < OG_KEM_CT || ss_cap < OG_KEM_SS) return 0;
    int ok = 0;
    size_t ct_len = ct_cap, ss_len = ss_cap;
    EVP_PKEY *key = og_kem_import(pub, pub_len, NULL, 0);
    EVP_PKEY_CTX *ctx = key ? EVP_PKEY_CTX_new_from_pkey(NULL, key, NULL) : NULL;
    if (ctx && EVP_PKEY_encapsulate_init(ctx, NULL) == 1 &&
        EVP_PKEY_encapsulate(ctx, ct_out, &ct_len, ss_out, &ss_len) == 1 && ct_len == OG_KEM_CT && ss_len == OG_KEM_SS) {
        ok = 1;
    }
    EVP_PKEY_CTX_free(ctx);
    EVP_PKEY_free(key);
    return ok;
}

int og_kem_decap(const uint8_t *priv, size_t priv_len, const uint8_t *ct, size_t ct_len, uint8_t *ss_out, size_t ss_cap) {
    if (!og_crypto_pq_ready()) return -1;
    if (priv_len != OG_KEM_PRIV || ct_len != OG_KEM_CT || ss_cap < OG_KEM_SS) return 0;
    int ok = 0;
    size_t ss_len = ss_cap;
    EVP_PKEY *key = og_kem_import(NULL, 0, priv, priv_len);
    EVP_PKEY_CTX *ctx = key ? EVP_PKEY_CTX_new_from_pkey(NULL, key, NULL) : NULL;
    if (ctx && EVP_PKEY_decapsulate_init(ctx, NULL) == 1 &&
        EVP_PKEY_decapsulate(ctx, ss_out, &ss_len, ct, ct_len) == 1 && ss_len == OG_KEM_SS) {
        ok = 1;
    }
    if (!ok) OPENSSL_cleanse(ss_out, ss_cap);
    EVP_PKEY_CTX_free(ctx);
    EVP_PKEY_free(key);
    return ok;
}

// AES-256-GCM, 12-byte nonce, 16-byte tag appended to the ciphertext.
// out must hold in_len - 16 bytes. Nothing is released unless the tag verifies.
int og_aes256gcm_open(const uint8_t *key, size_t key_len, const uint8_t *nonce, size_t nonce_len,
                      const uint8_t *aad, size_t aad_len, const uint8_t *in, size_t in_len,
                      uint8_t *out, size_t out_cap) {
    if (key_len != 32 || nonce_len != 12 || in_len < 16 || out_cap < in_len - 16) return 0;
    size_t ct_len = in_len - 16;
    int ok = 0, n = 0, fin = 0;
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    if (ctx && EVP_DecryptInit_ex(ctx, EVP_aes_256_gcm(), NULL, NULL, NULL) == 1 &&
        EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, 12, NULL) == 1 &&
        EVP_DecryptInit_ex(ctx, NULL, NULL, key, nonce) == 1 &&
        (aad_len == 0 || EVP_DecryptUpdate(ctx, NULL, &n, aad, (int)aad_len) == 1) &&
        EVP_DecryptUpdate(ctx, out, &n, in, (int)ct_len) == 1 &&
        EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_TAG, 16, (void *)(in + ct_len)) == 1 &&
        EVP_DecryptFinal_ex(ctx, out + n, &fin) == 1) {
        ok = 1;
    }
    if (!ok && out_cap) OPENSSL_cleanse(out, out_cap);
    EVP_CIPHER_CTX_free(ctx);
    return ok;
}

// Used by tests (the server seals chunks). out must hold in_len + 16 bytes.
int og_aes256gcm_seal(const uint8_t *key, size_t key_len, const uint8_t *nonce, size_t nonce_len,
                      const uint8_t *aad, size_t aad_len, const uint8_t *in, size_t in_len,
                      uint8_t *out, size_t out_cap) {
    if (key_len != 32 || nonce_len != 12 || out_cap < in_len + 16) return 0;
    int ok = 0, n = 0, fin = 0;
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    if (ctx && EVP_EncryptInit_ex(ctx, EVP_aes_256_gcm(), NULL, NULL, NULL) == 1 &&
        EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, 12, NULL) == 1 &&
        EVP_EncryptInit_ex(ctx, NULL, NULL, key, nonce) == 1 &&
        (aad_len == 0 || EVP_EncryptUpdate(ctx, NULL, &n, aad, (int)aad_len) == 1) &&
        EVP_EncryptUpdate(ctx, out, &n, in, (int)in_len) == 1 &&
        EVP_EncryptFinal_ex(ctx, out + n, &fin) == 1 &&
        EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_GET_TAG, 16, out + in_len) == 1) {
        ok = 1;
    }
    EVP_CIPHER_CTX_free(ctx);
    return ok;
}

int og_sha256(const uint8_t *in, size_t in_len, uint8_t *out, size_t out_cap) {
    unsigned int n = 0;
    if (out_cap < 32) return 0;
    return EVP_Digest(in, in_len, out, &n, EVP_sha256(), NULL) == 1 && n == 32;
}
