#ifndef TANDEM_WIRE_H
#define TANDEM_WIRE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define TANDEM_WIRE_MAX_BYTES 65536

typedef struct {
  uint32_t line_start;  // Byte offsets into input. LF excluded, CR retained.
  uint32_t line_length;
  uint32_t kind;        // 0 = parse original line, 1 = agent, 2 = command, 3 = plan
  uint32_t thread_length;
  uint32_t turn_length;
  uint32_t item_length;
  uint32_t text_length;
} TandemWireRow;

// Decode complete LF-terminated JSON lines, up to TANDEM_WIRE_MAX_BYTES.
// Caller owns three disjoint buffers, valid and aligned for the stated sizes
// during this call. Outputs may be uninitialized. No pointers are retained.
// Returns one row per line (including blanks), or -1: discard all output and
// reparse the original input. Capacity is measured in rows, utf8_capacity in
// bytes. Nonzero kinds append threadId, turnId, itemId and delta to utf8 in
// wire order, without separators or terminators. All lengths count bytes.
// A utf8_capacity of length is always sufficient. Empty input returns 0.
int32_t tandem_decode(const uint8_t *input, size_t length,
                      TandemWireRow *rows, size_t capacity,
                      uint8_t *utf8, size_t utf8_capacity);

#ifdef __cplusplus
}
#endif
#endif
