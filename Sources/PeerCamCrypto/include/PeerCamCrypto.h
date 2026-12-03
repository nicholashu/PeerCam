// Narrow C wrapper over BoringSSL SPAKE2 (curve25519) used for six-digit
// PeerCam pairing.
//
// This header is the only crypto surface exported to Swift. BoringSSL headers
// are intentionally not re-exported: the wrapper keeps the SPAKE2 context
// opaque and exposes allocate / generate / process / free only.

#ifndef PEERCAM_CRYPTO_H
#define PEERCAM_CRYPTO_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Maximum SPAKE2 message length in bytes (one curve25519 point).
#define PEERCAM_SPAKE2_MAX_MSG 32
// Maximum SPAKE2 shared key length in bytes.
#define PEERCAM_SPAKE2_MAX_KEY 64

// Opaque single-use SPAKE2 state.
typedef struct peercam_spake2_ctx peercam_spake2_ctx;

// Role codes. The receiver drives the pairing UI, so it takes SPAKE2 "Alice"
// and the sender takes SPAKE2 "Bob".
#define PEERCAM_ROLE_RECEIVER 0
#define PEERCAM_ROLE_SENDER 1

// Creates a single-use context.
//
//   role        one of PEERCAM_ROLE_RECEIVER / PEERCAM_ROLE_SENDER
//   code        the six ASCII digit pairing code (may not be NULL)
//   context     caller-provided binding data; may be NULL when context_len == 0
//
// Both peers must pass identical `context` bytes. Returns NULL on failure.
peercam_spake2_ctx *peercam_spake2_new(int role,
                                       const uint8_t *code, size_t code_len,
                                       const uint8_t *context, size_t context_len);

// Generates this side's SPAKE2 message into `out`.
//
// Writes at most `out_capacity` bytes and sets `*out_len` on success. The call
// may only be made once per context. Returns 1 on success, 0 on failure.
int peercam_spake2_generate(peercam_spake2_ctx *ctx,
                            uint8_t *out, size_t out_capacity, size_t *out_len);

// Completes the exchange against the peer's message and writes the raw SPAKE2
// shared key into `out_key`.
//
// The peer message must be exactly PEERCAM_SPAKE2_MAX_MSG bytes. Writes at most
// `out_key_capacity` bytes and sets `*out_key_len` on success. After a
// successful call the context is spent: only peercam_spake2_free is valid.
// Returns 1 on success, 0 on failure.
int peercam_spake2_process(peercam_spake2_ctx *ctx,
                           const uint8_t *peer, size_t peer_len,
                           uint8_t *out_key, size_t out_key_capacity,
                           size_t *out_key_len);

// Releases a context. Safe to call with NULL.
void peercam_spake2_free(peercam_spake2_ctx *ctx);

#ifdef __cplusplus
}  // extern "C"
#endif

#endif  // PEERCAM_CRYPTO_H
