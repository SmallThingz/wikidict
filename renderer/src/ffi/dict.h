#ifndef DICT_FFI_H
#define DICT_FFI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct dict_handle dict_handle;
typedef struct dict_buffer {
    uint8_t *data;
    size_t len;
} dict_buffer;

typedef enum dict_status {
    DICT_OK = 0,
    DICT_NOT_FOUND = 1,
    DICT_INVALID_ARGUMENT = 2,
    DICT_IO_ERROR = 3,
    DICT_OUT_OF_MEMORY = 4,
    DICT_INTERNAL_ERROR = 5,
    DICT_CANCELED = 6
} dict_status;

// ABI 10 calling convention. This reader accepts KAI1 and the published Kaikki DPR2 subset.
#define DICT_ABI_VERSION 10u

uint32_t dict_abi_version(void);

dict_status dict_open(
    const char *root, size_t root_len,
    dict_handle **out_handle);
/* Clone a handle's current immutable dataset, without reopening or duplicating
 * its mapped title indexes. Call from the source handle's owning thread while
 * no call is using it. Each resulting handle has a separate error buffer and
 * selection; distinct handles may be used on different threads. */
dict_status dict_clone(const dict_handle *source, dict_handle **out_handle);
void dict_close(dict_handle *handle);

/* Additive ABI 2 operation: full semantic validation, no target resolution or I/O.
 * header is the exact blob header, not a complete blob. Binary input is borrowed
 * for this call only (header <= 2 MiB + 11, title <= 1 MiB, payload <= 64 MiB).
 * A validation worker must own its own handle, including its last-error storage. */
dict_status dict_validate_record(
    dict_handle *handle,
    const uint8_t *header, size_t header_len,
    const char *title, size_t title_len,
    const uint8_t *payload, size_t payload_len);

/* Use kind "library" with an empty language for merged title and language results. */
dict_status dict_select(
    dict_handle *handle,
    const char *language, size_t language_len,
    const char *kind, size_t kind_len);

dict_status dict_search_json(
    dict_handle *handle,
    const char *query, size_t query_len,
    size_t limit, size_t offset,
    dict_buffer *out);
/* Cooperative cancellation. The optional callback is invoked on the search
 * thread and returns nonzero to cancel. It must not reenter the handle.
 * Canceled calls return DICT_CANCELED and do not modify the output buffer. */
typedef int (*dict_cancel_fn)(void *context);
dict_status dict_search_cancelable_json(
    dict_handle *handle,
    const char *query, size_t query_len,
    size_t limit, size_t offset,
    dict_cancel_fn callback, void *context,
    dict_buffer *out);
dict_status dict_lookup_json(
    dict_handle *handle,
    const char *query, size_t query_len,
    dict_buffer *out);
dict_status dict_random_json(dict_handle *handle, dict_buffer *out);
dict_status dict_languages_json(dict_handle *handle, dict_buffer *out);
dict_status dict_stats_json(dict_handle *handle, dict_buffer *out);
void dict_buffer_free(dict_handle *handle, dict_buffer *buffer);
const char *dict_last_error(const dict_handle *handle, size_t *out_len);
const char *dict_status_name(dict_status status);

#ifdef __cplusplus
}
#endif

#endif
