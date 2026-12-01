/* SPDX-License-Identifier: Apache-2.0 */
/*
 * win_cmdline.h - Win32 CommandLineToArgvW argument quoting for argv[1+]
 *
 * Quotes a single wide argument so Windows CommandLineToArgvW
 * recovers it verbatim. On buffer overflow the prior NUL-terminated string
 * and position are restored.
 */
#ifndef BSB_WIN_CMDLINE_H
#define BSB_WIN_CMDLINE_H

#include <stddef.h>
#include <wchar.h>

static inline int bsb_cmdline_push_w(wchar_t *buf, size_t cap, size_t *pos, wchar_t c)
{
    if (*pos + 1 >= cap)
        return -1;
    buf[(*pos)++] = c;
    buf[*pos] = L'\0';
    return 0;
}

static inline int bsb_append_win_arg_w(wchar_t *buf,
                                       size_t cap,
                                       size_t *pos,
                                       const wchar_t *arg,
                                       int leading_space)
{
    if (!buf || !pos || !arg || cap == 0 || *pos >= cap)
        return -1;

    size_t saved = *pos;
    int needs_quotes = (arg[0] == L'\0');
    size_t backslashes = 0;

    if (leading_space && bsb_cmdline_push_w(buf, cap, pos, L' ') < 0)
        goto overflow;

    for (const wchar_t *p = arg; !needs_quotes && *p; p++) {
        if (*p == L' ' || *p == L'\t' || *p == L'"')
            needs_quotes = 1;
    }

    if (!needs_quotes) {
        for (const wchar_t *p = arg; *p; p++) {
            if (bsb_cmdline_push_w(buf, cap, pos, *p) < 0)
                goto overflow;
        }
        return 0;
    }

    if (bsb_cmdline_push_w(buf, cap, pos, L'"') < 0)
        goto overflow;

    for (const wchar_t *p = arg; *p; p++) {
        if (*p == L'\\') {
            backslashes++;
        } else if (*p == L'"') {
            for (size_t i = 0; i < backslashes * 2 + 1; i++) {
                if (bsb_cmdline_push_w(buf, cap, pos, L'\\') < 0)
                    goto overflow;
            }
            if (bsb_cmdline_push_w(buf, cap, pos, L'"') < 0)
                goto overflow;
            backslashes = 0;
        } else {
            for (size_t i = 0; i < backslashes; i++) {
                if (bsb_cmdline_push_w(buf, cap, pos, L'\\') < 0)
                    goto overflow;
            }
            backslashes = 0;
            if (bsb_cmdline_push_w(buf, cap, pos, *p) < 0)
                goto overflow;
        }
    }

    for (size_t i = 0; i < backslashes * 2; i++) {
        if (bsb_cmdline_push_w(buf, cap, pos, L'\\') < 0)
            goto overflow;
    }
    if (bsb_cmdline_push_w(buf, cap, pos, L'"') < 0)
        goto overflow;
    return 0;

overflow:
    *pos = saved;
    buf[saved] = L'\0';
    return -1;
}

#endif /* BSB_WIN_CMDLINE_H */
