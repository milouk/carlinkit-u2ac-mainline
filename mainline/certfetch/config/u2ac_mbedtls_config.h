/* SPDX-License-Identifier: Apache-2.0 OR GPL-2.0-or-later */
/* u2ac_mbedtls_config.h: trimmed mbedTLS 3.6 config for u2ac-certfetch.
 * TLS 1.2 client with SNI, ECDHE (RSA/ECDSA) + AEAD only, X.509 parse/verify, PEM keys.
 * Replaces mbedtls_config.h entirely (MBEDTLS_CONFIG_FILE). */
#ifndef U2AC_MBEDTLS_CONFIG_H
#define U2AC_MBEDTLS_CONFIG_H

/* System. No MBEDTLS_HAVE_TIME / MBEDTLS_HAVE_TIME_DATE: the dongle has no RTC, so the library never
 * checks certificate dates. u2ac-certfetch checks them itself against --now (or a sane clock). */
#define MBEDTLS_HAVE_ASM
#define MBEDTLS_FS_IO
#define MBEDTLS_NET_C

/* TLS 1.2 client */
#define MBEDTLS_SSL_TLS_C
#define MBEDTLS_SSL_CLI_C
#define MBEDTLS_SSL_PROTO_TLS1_2
#define MBEDTLS_SSL_SERVER_NAME_INDICATION
#define MBEDTLS_SSL_EXTENDED_MASTER_SECRET
#define MBEDTLS_KEY_EXCHANGE_ECDHE_RSA_ENABLED
#define MBEDTLS_KEY_EXCHANGE_ECDHE_ECDSA_ENABLED
#define MBEDTLS_SSL_IN_CONTENT_LEN 16384 /* the server may send full 16 KiB records */
#define MBEDTLS_SSL_OUT_CONTENT_LEN 4096 /* we only send a ClientHello and one GET */
#define MBEDTLS_SSL_CIPHERSUITES                                                                  \
    MBEDTLS_TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256, MBEDTLS_TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256, \
        MBEDTLS_TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384,                                           \
        MBEDTLS_TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,                                             \
        MBEDTLS_TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256,                                     \
        MBEDTLS_TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256

/* Symmetric */
#define MBEDTLS_CIPHER_C
#define MBEDTLS_AES_C
#define MBEDTLS_AES_FEWER_TABLES
#define MBEDTLS_GCM_C
#define MBEDTLS_CHACHA20_C
#define MBEDTLS_POLY1305_C
#define MBEDTLS_CHACHAPOLY_C

/* Hashes (SHA-384 for the AES-256-GCM suites and P-384 ECDSA chains such as ISRG Root X2) */
#define MBEDTLS_MD_C
/* SHA-1 only so the Google Automotive Link root PARSES: its self-signature is sha1WithRSA, and mbedTLS
 * rejects a certificate whose signature OID it does not know. A trust anchor's own signature is never
 * checked, and the default X.509 profile still refuses SHA-1 for every signature that is checked. */
#define MBEDTLS_SHA1_C
#define MBEDTLS_SHA256_C
#define MBEDTLS_SHA384_C
#define MBEDTLS_SHA512_C

/* Public key */
#define MBEDTLS_BIGNUM_C
#define MBEDTLS_RSA_C
#define MBEDTLS_PKCS1_V15
#define MBEDTLS_ECP_C
#define MBEDTLS_ECP_NIST_OPTIM
#define MBEDTLS_ECP_DP_SECP256R1_ENABLED
#define MBEDTLS_ECP_DP_SECP384R1_ENABLED
#define MBEDTLS_ECP_DP_CURVE25519_ENABLED
#define MBEDTLS_ECDH_C
#define MBEDTLS_ECDSA_C
#define MBEDTLS_PK_C
#define MBEDTLS_PK_PARSE_C

/* X.509 and PEM */
#define MBEDTLS_ASN1_PARSE_C
#define MBEDTLS_ASN1_WRITE_C
#define MBEDTLS_OID_C
#define MBEDTLS_BASE64_C
#define MBEDTLS_PEM_PARSE_C
#define MBEDTLS_X509_USE_C
#define MBEDTLS_X509_CRT_PARSE_C

/* RNG (getrandom / /dev/urandom) */
#define MBEDTLS_ENTROPY_C
#define MBEDTLS_CTR_DRBG_C

/* Error text in the "fail ..." line. Optional: drop it to save space (numeric codes remain). */
#ifndef U2AC_NO_ERROR_TEXT
#define MBEDTLS_ERROR_C
#endif

#endif /* U2AC_MBEDTLS_CONFIG_H */
