// C ABI of the Rust session core for iOS (core/src/ffi.rs). Mirrors the JNI
// contract in INTERFACE.md one function for one. Strings are NUL-terminated UTF-8.
#ifndef SIGIL_CORE_H
#define SIGIL_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// headless: 0 mirror, 1 private output. output: NULL for auto (mirror only).
int64_t sigil_open_session(const char *host, int port, const char *user,
                           const char *private_key, const char *passphrase,
                           const char *fingerprint, int max_width, int max_height,
                           int headless, const char *output);
// Returns NULL when no event is queued; otherwise release with sigil_buffer_free.
uint8_t *sigil_poll_event(int64_t handle, size_t *out_len);
bool sigil_send_control(int64_t handle, int kind, double a, double b, int c, int d);
bool sigil_set_clipboard(int64_t handle, const char *text);
bool sigil_request_clipboard(int64_t handle);
bool sigil_remote_action(int64_t handle, int kind, const char *identity);
void sigil_close_session(int64_t handle);
bool sigil_open_input(int64_t handle);
int sigil_send_input(int64_t handle, const uint8_t *packet, size_t len);
int sigil_set_audio(int64_t handle, bool on);
uint8_t *sigil_poll_audio(int64_t handle, size_t *out_len);
void sigil_buffer_free(uint8_t *pointer, size_t len);

#endif
