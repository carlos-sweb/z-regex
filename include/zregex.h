/*
 * zregex.h - C ABI header for z-regex (src/c_api.zig)
 *
 * Declares the 40 exported zregex_* symbols, ZRegexOptions, ZRegexError and
 * ZREGEXP_NO_CAPTURE matching docs/API.md.
 *
 * License: MIT
 */

#ifndef ZREGEX_H
#define ZREGEX_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ========================================================================= */
/* Opaque handles                                                            */
/* ========================================================================= */

typedef struct ZRegex ZRegex;
typedef struct ZMatch ZMatch;
typedef struct ZMatchList ZMatchList;

/* Sentinel for a capture group that does not exist or did not participate. */
#define ZREGEXP_NO_CAPTURE SIZE_MAX

/* ========================================================================= */
/* Error codes (docs/API.md, section 3)                                      */
/* ========================================================================= */

typedef enum ZRegexError {
    ZREGEXP_OK = 0,
    ZREGEXP_ERROR_SYNTAX = 1,
    ZREGEXP_ERROR_OUT_OF_MEMORY = 2,
    ZREGEXP_ERROR_RECURSION_LIMIT = 3,
    ZREGEXP_ERROR_STEP_LIMIT = 4,
    ZREGEXP_ERROR_INVALID_GROUP = 5,
    ZREGEXP_ERROR_UNMATCHED_PAREN = 6,
    ZREGEXP_ERROR_INVALID_RANGE = 7,
    ZREGEXP_ERROR_UNKNOWN = 8,
    ZREGEXP_ERROR_UNSUPPORTED = 9
} ZRegexError;

/* ========================================================================= */
/* Compilation and execution options                                         */
/* ========================================================================= */

typedef struct ZRegexOptions {
    bool case_insensitive;
    bool multiline;
    bool dot_all;
    bool sticky;
    bool unicode;
    bool v;
    /* Reserved: no effect since v0.4.0 (heap-allocated backtracker stack). */
    uint32_t max_recursion_depth;
    /* Backtracker step budget per start position (0 keeps the default). */
    uint64_t max_steps;
    uint32_t reserved[4];
} ZRegexOptions;

/* ========================================================================= */
/* Version & options                                                         */
/* ========================================================================= */

const char *zregex_version(void);
ZRegexOptions zregex_default_options(void);

/* ========================================================================= */
/* Compilation & destruction                                                 */
/* ========================================================================= */

ZRegex *zregex_compile(const char *pattern, const ZRegexOptions *options);
ZRegex *zregex_compile_n(const uint8_t *pattern, size_t len, const ZRegexOptions *options);
void zregex_free(ZRegex *re);

/* ========================================================================= */
/* Group metadata                                                            */
/* ========================================================================= */

size_t zregex_group_count(ZRegex *re);
size_t zregex_named_group_count(ZRegex *re);
/* Caller must free the returned string with zregex_string_free(). */
char *zregex_named_group_name(ZRegex *re, size_t index);
size_t zregex_named_group_index(ZRegex *re, size_t index);

/* ========================================================================= */
/* Matching (NUL-terminated & length-taking)                                 */
/* ========================================================================= */

ZMatch *zregex_find(ZRegex *re, const char *input);
ZMatch *zregex_find_at(ZRegex *re, const char *input, size_t start_byte_offset);
ZMatchList *zregex_find_all(ZRegex *re, const char *input);
bool zregex_is_match(ZRegex *re, const char *input);

ZMatch *zregex_match_at_n(ZRegex *re, const uint8_t *input, size_t len, size_t start);
ZMatch *zregex_search_n(ZRegex *re, const uint8_t *input, size_t len, size_t start);

/* ========================================================================= */
/* Low-level execution over WTF-8 or UTF-16                                  */
/* ========================================================================= */

/*
 * Fill `slots` (`nslots` >= 2 * (zregex_group_count(re) + 1)) with [start, end)
 * pairs (group 0 first; ZREGEXP_NO_CAPTURE for non-participating groups).
 * Returns 1 on match, 0 on no match, -1 on error (check zregex_last_error()).
 */
int zregex_exec_wtf8(ZRegex *re, const uint8_t *input, size_t len, size_t index, bool sticky, size_t *slots, size_t nslots);
int zregex_exec_utf16(ZRegex *re, const uint16_t *input, size_t len, size_t index, bool sticky, size_t *slots, size_t nslots);

size_t zregex_advance_index_wtf8(ZRegex *re, const uint8_t *input, size_t len, size_t index);
size_t zregex_advance_index_utf16(ZRegex *re, const uint16_t *input, size_t len, size_t index);

/* ========================================================================= */
/* Match results                                                             */
/* ========================================================================= */

/* Caller must free returned strings with zregex_string_free(). */
char *zregex_match_slice(ZMatch *match);
size_t zregex_match_start(ZMatch *match);
size_t zregex_match_end(ZMatch *match);
char *zregex_match_group(ZMatch *match, size_t group_index);
size_t zregex_match_capture_start(ZMatch *match, size_t group_index);
size_t zregex_match_capture_end(ZMatch *match, size_t group_index);
size_t zregex_match_named_capture_start(ZMatch *match, const char *name);
size_t zregex_match_named_capture_end(ZMatch *match, const char *name);
void zregex_match_free(ZMatch *match);

/* ========================================================================= */
/* Match lists                                                               */
/* ========================================================================= */

size_t zregex_match_list_count(ZMatchList *list);
/* Borrowed pointer owned by `list`; do not pass to zregex_match_free(). */
ZMatch *zregex_match_list_get(ZMatchList *list, size_t index);
void zregex_match_list_free(ZMatchList *list);

/* ========================================================================= */
/* Replacement & utilities                                                   */
/* ========================================================================= */

/* Caller must free returned strings with zregex_string_free(). */
char *zregex_replace(ZRegex *re, const char *input, const char *replacement);
char *zregex_replace_all(ZRegex *re, const char *input, const char *replacement);
char *zregex_escape(const char *input);
bool zregex_is_valid_pattern(const char *pattern);
void zregex_string_free(char *str);

/* ========================================================================= */
/* Thread-local error inspection                                             */
/* ========================================================================= */

ZRegexError zregex_last_error(void);
/* Static string; do not free. */
const char *zregex_last_error_name(void);
/* Static string; do not free. */
const char *zregex_error_message(ZRegexError err);
void zregex_clear_error(void);

#ifdef __cplusplus
}
#endif

#endif /* ZREGEX_H */
