// Implementation of the narrow PeerCam SPAKE2 wrapper.
//
// The wrapper binds three things into every exchange:
//   1. a fixed protocol label, "PeerCam-v3", so this pairing cannot be replayed
//      against a different protocol version;
//   2. the SPAKE2 role, so the two sides cannot be swapped;
//   3. the caller's `context` bytes, which carry the server and client nonces.
//
// The label and role are encoded as each side's SPAKE2 name. BoringSSL mixes
// both names into the transcript hash, so a mismatched role or a mismatched
// context produces a different shared key on each side and the confirmation
// step fails closed.

#include "include/PeerCamCrypto.h"

#include <stdlib.h>
#include <string.h>

#include <openssl/curve25519.h>
#include <openssl/mem.h>

struct peercam_spake2_ctx {
  SPAKE2_CTX *spake;
  // SPAKE2 password bytes: the ASCII pairing code followed by the caller's
  // context. Retained so the single generate call can consume it, then wiped.
  uint8_t *password;
  size_t password_len;
  // Set once the local message has been produced; SPAKE2 forbids regenerating.
  int generated;
  // Set once the exchange completed. Further use is rejected rather than
  // silently reusing spent key material.
  int spent;
};

// Length of the fixed "PeerCam-v3" label before the role suffix.
static const char kLabelPrefix[] = "PeerCam-v3";

// Builds "<prefix>-<role>" into `out`. `out` must hold at least
// sizeof(kLabelPrefix) + 16 bytes.
static size_t build_name(int role, char *out, size_t out_capacity) {
  const char *suffix;
  switch (role) {
    case PEERCAM_ROLE_RECEIVER:
      suffix = "-receiver";
      break;
    case PEERCAM_ROLE_SENDER:
      suffix = "-sender";
      break;
    default:
      return 0;
  }

  const size_t prefix_len = sizeof(kLabelPrefix) - 1;
  const size_t suffix_len = strlen(suffix);
  if (prefix_len + suffix_len > out_capacity) {
    return 0;
  }
  memcpy(out, kLabelPrefix, prefix_len);
  memcpy(out + prefix_len, suffix, suffix_len);
  return prefix_len + suffix_len;
}

// The peer's name is the counterpart role. SPAKE2 requires both sides to pass
// the same pair of names in mirrored order.
static int peer_role(int role) {
  return role == PEERCAM_ROLE_RECEIVER ? PEERCAM_ROLE_SENDER
                                       : PEERCAM_ROLE_RECEIVER;
}

peercam_spake2_ctx *peercam_spake2_new(int role, const uint8_t *code,
                                       size_t code_len, const uint8_t *context,
                                       size_t context_len) {
  if (code == NULL || code_len == 0) {
    return NULL;
  }
  if (context_len > 0 && context == NULL) {
    return NULL;
  }
  if (role != PEERCAM_ROLE_RECEIVER && role != PEERCAM_ROLE_SENDER) {
    return NULL;
  }

  // The SPAKE2 password is the pairing code bound to the caller's context.
  // Concatenating the context here (rather than in Swift) keeps the exact bytes
  // that reach BoringSSL identical on both endpoints.
  const size_t password_len = code_len + context_len;
  uint8_t *password = (uint8_t *)malloc(password_len);
  if (password == NULL) {
    return NULL;
  }
  memcpy(password, code, code_len);
  if (context_len > 0) {
    memcpy(password + code_len, context, context_len);
  }

  char my_name[32];
  char their_name[32];
  const size_t my_name_len = build_name(role, my_name, sizeof(my_name));
  const size_t their_name_len =
      build_name(peer_role(role), their_name, sizeof(their_name));

  peercam_spake2_ctx *wrapper = NULL;
  SPAKE2_CTX *spake = NULL;
  if (my_name_len != 0 && their_name_len != 0) {
    spake = SPAKE2_CTX_new(role == PEERCAM_ROLE_RECEIVER ? spake2_role_alice
                                                         : spake2_role_bob,
                           (const uint8_t *)my_name, my_name_len,
                           (const uint8_t *)their_name, their_name_len);
  }

  if (spake != NULL) {
    wrapper = (peercam_spake2_ctx *)calloc(1, sizeof(peercam_spake2_ctx));
    if (wrapper != NULL) {
      wrapper->spake = spake;
      // Ownership of the password moves to the wrapper so the single
      // generate call can consume it.
      wrapper->password = password;
      wrapper->password_len = password_len;
      spake = NULL;
      password = NULL;
    }
  }

  if (spake != NULL) {
    SPAKE2_CTX_free(spake);
  }
  if (password != NULL) {
    OPENSSL_cleanse(password, password_len);
    free(password);
  }
  return wrapper;
}

int peercam_spake2_generate(peercam_spake2_ctx *ctx, uint8_t *out,
                            size_t out_capacity, size_t *out_len) {
  if (ctx == NULL || out == NULL || out_len == NULL) {
    return 0;
  }
  if (ctx->generated || ctx->spent) {
    return 0;
  }
  if (out_capacity < PEERCAM_SPAKE2_MAX_MSG) {
    return 0;
  }
  // The password was already folded into the context at construction time, so
  // reuse the stored password here without re-deriving it.
  if (!SPAKE2_generate_msg(ctx->spake, out, out_len, out_capacity,
                           ctx->password, ctx->password_len)) {
    return 0;
  }
  // BoringSSL has folded the password into the SPAKE2 state; the plaintext copy
  // is no longer needed and is wiped immediately.
  OPENSSL_cleanse(ctx->password, ctx->password_len);
  free(ctx->password);
  ctx->password = NULL;
  ctx->password_len = 0;
  ctx->generated = 1;
  return 1;
}

int peercam_spake2_process(peercam_spake2_ctx *ctx, const uint8_t *peer,
                           size_t peer_len, uint8_t *out_key,
                           size_t out_key_capacity, size_t *out_key_len) {
  if (ctx == NULL || peer == NULL || out_key == NULL || out_key_len == NULL) {
    return 0;
  }
  if (!ctx->generated || ctx->spent) {
    return 0;
  }
  // Reject non-canonical message sizes before handing them to BoringSSL so a
  // truncated or padded message fails here rather than inside the point parser.
  if (peer_len != PEERCAM_SPAKE2_MAX_MSG) {
    return 0;
  }
  if (out_key_capacity < PEERCAM_SPAKE2_MAX_KEY) {
    return 0;
  }
  if (!SPAKE2_process_msg(ctx->spake, out_key, out_key_len, out_key_capacity,
                          peer, peer_len)) {
    return 0;
  }
  ctx->spent = 1;
  return 1;
}

void peercam_spake2_free(peercam_spake2_ctx *ctx) {
  if (ctx == NULL) {
    return;
  }
  if (ctx->spake != NULL) {
    SPAKE2_CTX_free(ctx->spake);
    ctx->spake = NULL;
  }
  if (ctx->password != NULL) {
    OPENSSL_cleanse(ctx->password, ctx->password_len);
    free(ctx->password);
    ctx->password = NULL;
    ctx->password_len = 0;
  }
  free(ctx);
}
