/*
 * C11 ABI verification test for include/zregex.h against libzregex.
 * Exercises all 40 exported zregex_* symbols, ZRegexOptions layout,
 * ZRegexError codes and ZREGEXP_NO_CAPTURE.
 */

#include "zregex.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>

static void test_version_and_options(void) {
    const char *ver = zregex_version();
    assert(ver != NULL && strlen(ver) > 0);

    ZRegexOptions opts = zregex_default_options();
    assert(!opts.case_insensitive);
    assert(!opts.multiline);
    assert(!opts.dot_all);
    assert(!opts.sticky);
    assert(!opts.unicode);
    assert(!opts.v);
    assert(opts.max_recursion_depth == 1000u);
    assert(opts.max_steps == 1000000ull);
    for (size_t i = 0; i < 4; i++) {
        assert(opts.reserved[i] == 0u);
    }
}

static void test_find_captures_and_named_groups(void) {
    ZRegexOptions opts = zregex_default_options();
    ZRegex *re = zregex_compile("(?<area>\\d{3})-(?<num>\\d{4})", &opts);
    assert(re != NULL);
    assert(zregex_last_error() == ZREGEXP_OK);
    assert(zregex_group_count(re) == 2);
    assert(zregex_named_group_count(re) == 2);

    char *name0 = zregex_named_group_name(re, 0);
    assert(name0 != NULL && strcmp(name0, "area") == 0);
    zregex_string_free(name0);
    assert(zregex_named_group_index(re, 0) == 1);

    char *name1 = zregex_named_group_name(re, 1);
    assert(name1 != NULL && strcmp(name1, "num") == 0);
    zregex_string_free(name1);
    assert(zregex_named_group_index(re, 1) == 2);

    assert(zregex_is_match(re, "Call 555-1234 today"));
    assert(!zregex_is_match(re, "no phone here"));

    ZMatch *m = zregex_find(re, "Call 555-1234 today");
    assert(m != NULL);
    assert(zregex_match_start(m) == 5);
    assert(zregex_match_end(m) == 13);

    char *slice = zregex_match_slice(m);
    assert(slice != NULL && strcmp(slice, "555-1234") == 0);
    zregex_string_free(slice);

    char *g1 = zregex_match_group(m, 1);
    assert(g1 != NULL && strcmp(g1, "555") == 0);
    zregex_string_free(g1);

    assert(zregex_match_capture_start(m, 2) == 9);
    assert(zregex_match_capture_end(m, 2) == 13);
    assert(zregex_match_named_capture_start(m, "area") == 5);
    assert(zregex_match_named_capture_end(m, "area") == 8);
    assert(zregex_match_named_capture_start(m, "missing") == ZREGEXP_NO_CAPTURE);
    assert(zregex_match_named_capture_end(m, "missing") == ZREGEXP_NO_CAPTURE);
    zregex_match_free(m);

    ZMatch *m_at = zregex_find_at(re, "Call 555-1234", 5);
    assert(m_at != NULL && zregex_match_start(m_at) == 5 && zregex_match_end(m_at) == 13);
    zregex_match_free(m_at);
    assert(zregex_find_at(re, "Call 555-1234", 0) == NULL);

    ZMatchList *list = zregex_find_all(re, "a 111-2222 b 333-4444");
    assert(list != NULL);
    assert(zregex_match_list_count(list) == 2);
    ZMatch *item1 = zregex_match_list_get(list, 1);
    assert(item1 != NULL && zregex_match_start(item1) == 13 && zregex_match_end(item1) == 21);
    assert(zregex_match_list_get(list, 2) == NULL);
    zregex_match_list_free(list);

    char *rep1 = zregex_replace(re, "111-2222 and 333-4444", "($1) $2");
    assert(rep1 != NULL && strcmp(rep1, "(111) 2222 and 333-4444") == 0);
    zregex_string_free(rep1);

    char *rep_all = zregex_replace_all(re, "111-2222 and 333-4444", "$<area>.$<num>");
    assert(rep_all != NULL && strcmp(rep_all, "111.2222 and 333.4444") == 0);
    zregex_string_free(rep_all);

    zregex_free(re);
}

static void test_nul_and_low_level_exec(void) {
    const uint8_t pat[3] = { 'a', 0, 'b' };
    ZRegex *re = zregex_compile_n(pat, sizeof(pat), NULL);
    assert(re != NULL);

    const uint8_t subj[7] = { 'x', 'x', 'a', 0, 'b', 'x', 'x' };
    ZMatch *s = zregex_search_n(re, subj, sizeof(subj), 0);
    assert(s != NULL && zregex_match_start(s) == 2 && zregex_match_end(s) == 5);
    zregex_match_free(s);

    assert(zregex_match_at_n(re, subj, sizeof(subj), 0) == NULL);
    ZMatch *a = zregex_match_at_n(re, subj, sizeof(subj), 2);
    assert(a != NULL && zregex_match_start(a) == 2 && zregex_match_end(a) == 5);
    zregex_match_free(a);
    zregex_free(re);

    /* WTF-8 & UTF-16 exec + advance_index with an astral code point (U+1F600). */
    ZRegexOptions uopts = zregex_default_options();
    uopts.unicode = true;
    ZRegex *re_u = zregex_compile("(b)|x", &uopts);
    assert(re_u != NULL);

    const uint8_t wtf8[6] = { 'a', 0xF0, 0x9F, 0x98, 0x80, 'b' };
    size_t slots[4] = { 0, 0, 0, 0 };
    assert(zregex_exec_wtf8(re_u, wtf8, sizeof(wtf8), 0, false, slots, 4) == 1);
    assert(slots[0] == 5 && slots[1] == 6 && slots[2] == 5 && slots[3] == 6);
    assert(zregex_advance_index_wtf8(re_u, wtf8, sizeof(wtf8), 1) == 5);

    const uint16_t utf16[4] = { 'a', 0xD83D, 0xDE00, 'b' };
    assert(zregex_exec_utf16(re_u, utf16, 4, 0, false, slots, 4) == 1);
    assert(slots[0] == 3 && slots[1] == 4 && slots[2] == 3 && slots[3] == 4);
    assert(zregex_exec_utf16(re_u, utf16, 4, 0, true, slots, 4) == 0);
    assert(zregex_advance_index_utf16(re_u, utf16, 4, 1) == 3);

    const uint8_t x[1] = { 'x' };
    assert(zregex_exec_wtf8(re_u, x, 1, 0, false, slots, 4) == 1);
    assert(slots[0] == 0 && slots[1] == 1);
    assert(slots[2] == ZREGEXP_NO_CAPTURE && slots[3] == ZREGEXP_NO_CAPTURE);
    zregex_free(re_u);
}

static void test_utilities_and_errors(void) {
    char *esc = zregex_escape("a+b.(c)?");
    assert(esc != NULL && strcmp(esc, "a\\+b\\.\\(c\\)\\?") == 0);
    zregex_string_free(esc);

    assert(zregex_is_valid_pattern("\\d+"));
    assert(!zregex_is_valid_pattern("(unclosed"));

    ZRegexOptions iv_opts = {0};
    iv_opts.v = true;
    iv_opts.case_insensitive = true;
    ZRegex *re_iv = zregex_compile("\\P{Lu}", &iv_opts);
    assert(re_iv != NULL);
    size_t iv_slots[2] = {0};
    assert(zregex_exec_wtf8(re_iv, (const uint8_t *)"a", 1, 0, false, iv_slots, 2) == 0);
    assert(zregex_exec_wtf8(re_iv, (const uint8_t *)"1", 1, 0, false, iv_slots, 2) == 1);
    zregex_free(re_iv);

    const char *msg = zregex_error_message(ZREGEXP_ERROR_UNSUPPORTED);
    assert(msg != NULL && strlen(msg) > 0);

    zregex_clear_error();
    assert(zregex_last_error() == ZREGEXP_OK);
    assert(strcmp(zregex_last_error_name(), "") == 0);
}

int main(void) {
    test_version_and_options();
    test_find_captures_and_named_groups();
    test_nul_and_low_level_exec();
    test_utilities_and_errors();
    return 0;
}
