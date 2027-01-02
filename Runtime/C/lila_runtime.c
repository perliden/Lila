#define _POSIX_C_SOURCE 200809L

#include "lila_runtime.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

/* ========================================================================= */
/* Global Runtime State                                                      */
/* ========================================================================= */

static int g_lila_argc = 0;
static char** g_lila_argv = NULL;

static const LilaGcGlobalRoot* g_lila_gc_globals = NULL;
static size_t g_lila_gc_global_count = 0;

static _Atomic uint64_t g_lila_gc_epoch = 1;

static pthread_mutex_t g_lila_globals_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_lila_env_lock = PTHREAD_MUTEX_INITIALIZER;

typedef struct LilaRegionStackNode {
    LilaRegion* region;
    struct LilaRegionStackNode* prev;
} LilaRegionStackNode;

static _Thread_local LilaRegionStackNode* tls_region_stack = NULL;
static _Thread_local LilaGcRootFrame* tls_gc_root_stack = NULL;
static _Thread_local LilaTrapFrame* tls_trap_frame = NULL;

static char* lila_dup_cstr(const char* s) {
    if (!s) s = "trap";
    size_t len = strlen(s);
    char* copy = (char*)malloc(len + 1);
    if (!copy) return NULL;
    memcpy(copy, s, len + 1);
    return copy;
}

void lila_trap_push(LilaTrapFrame* frame) {
    if (!frame) return;
    frame->message = NULL;
    frame->prev = tls_trap_frame;
    tls_trap_frame = frame;
}

void lila_trap_pop(LilaTrapFrame* frame) {
    if (!frame) return;
    if (tls_trap_frame == frame) {
        tls_trap_frame = frame->prev;
    }
    frame->prev = NULL;
}

char* lila_trap_detach(LilaTrapFrame* frame) {
    if (!frame) return NULL;
    if (tls_trap_frame == frame) {
        tls_trap_frame = frame->prev;
    }
    frame->prev = NULL;
    char* message = frame->message;
    frame->message = NULL;
    return message;
}

void lila_drop_guards_unwind(LilaDropGuard* guards, int64_t count) {
    if (!guards || count <= 0) return;
    for (int64_t i = count; i > 0; --i) {
        LilaDropGuard guard = guards[i - 1];
        if (guard.drop_fn && (!guard.moved_flag || !*guard.moved_flag)) {
            guard.drop_fn(guard.slot);
        }
    }
}

void lila_runtime_init(int argc, char** argv) {
    g_lila_argc = argc;
    g_lila_argv = argv;
}

int lila_runtime_argc(void) {
    return g_lila_argc;
}

char** lila_runtime_argv(void) {
    return g_lila_argv;
}

void lila_globals_lock(void) {
    pthread_mutex_lock(&g_lila_globals_lock);
}

void lila_globals_unlock(void) {
    pthread_mutex_unlock(&g_lila_globals_lock);
}

_Noreturn void lila_panic(const char* msg) {
    if (tls_trap_frame) {
        free(tls_trap_frame->message);
        tls_trap_frame->message = lila_dup_cstr(msg ? msg : "trap");
        longjmp(tls_trap_frame->env, 1);
    }
    fprintf(stderr, "runtime error: %s\n", msg ? msg : "trap");
    fflush(stderr);
    exit(1);
}

_Noreturn void lila_trap_raise_owned(char* message) {
    if (tls_trap_frame) {
        free(tls_trap_frame->message);
        tls_trap_frame->message = message ? message : lila_dup_cstr("trap");
        longjmp(tls_trap_frame->env, 1);
    }
    fprintf(stderr, "runtime error: %s\n", message ? message : "trap");
    fflush(stderr);
    free(message);
    exit(1);
}

static void* lila_xmalloc(size_t size) {
    void* ptr = malloc(size == 0 ? 1 : size);
    if (!ptr) {
        lila_panic("out of memory");
    }
    return ptr;
}

static void* lila_xcalloc(size_t count, size_t size) {
    void* ptr = calloc(count == 0 ? 1 : count, size == 0 ? 1 : size);
    if (!ptr) {
        lila_panic("out of memory");
    }
    return ptr;
}

static void* lila_xrealloc(void* old_ptr, size_t size) {
    void* ptr = realloc(old_ptr, size == 0 ? 1 : size);
    if (!ptr) {
        lila_panic("out of memory");
    }
    return ptr;
}

/* ========================================================================= */
/* Strings & UTF-8 Scalar Helpers                                            */
/* ========================================================================= */

static bool lila_utf8_decode_next(const char* data, size_t len, size_t* pos, uint32_t* out_cp) {
    if (*pos >= len) return false;
    uint8_t b0 = (uint8_t)data[*pos];
    if (b0 < 0x80u) {
        *out_cp = b0;
        *pos += 1;
        return true;
    }
    if ((b0 & 0xE0u) == 0xC0u && *pos + 1 < len) {
        uint8_t b1 = (uint8_t)data[*pos + 1];
        if ((b1 & 0xC0u) == 0x80u) {
            uint32_t cp = ((uint32_t)(b0 & 0x1Fu) << 6) | (uint32_t)(b1 & 0x3Fu);
            if (cp >= 0x80u) {
                *out_cp = cp;
                *pos += 2;
                return true;
            }
        }
    } else if ((b0 & 0xF0u) == 0xE0u && *pos + 2 < len) {
        uint8_t b1 = (uint8_t)data[*pos + 1];
        uint8_t b2 = (uint8_t)data[*pos + 2];
        if ((b1 & 0xC0u) == 0x80u && (b2 & 0xC0u) == 0x80u) {
            uint32_t cp = ((uint32_t)(b0 & 0x0Fu) << 12)
                        | ((uint32_t)(b1 & 0x3Fu) << 6)
                        | (uint32_t)(b2 & 0x3Fu);
            if (cp >= 0x800u && !(cp >= 0xD800u && cp <= 0xDFFFu)) {
                *out_cp = cp;
                *pos += 3;
                return true;
            }
        }
    } else if ((b0 & 0xF8u) == 0xF0u && *pos + 3 < len) {
        uint8_t b1 = (uint8_t)data[*pos + 1];
        uint8_t b2 = (uint8_t)data[*pos + 2];
        uint8_t b3 = (uint8_t)data[*pos + 3];
        if ((b1 & 0xC0u) == 0x80u && (b2 & 0xC0u) == 0x80u && (b3 & 0xC0u) == 0x80u) {
            uint32_t cp = ((uint32_t)(b0 & 0x07u) << 18)
                        | ((uint32_t)(b1 & 0x3Fu) << 12)
                        | ((uint32_t)(b2 & 0x3Fu) << 6)
                        | (uint32_t)(b3 & 0x3Fu);
            if (cp >= 0x10000u && cp <= 0x10FFFFu) {
                *out_cp = cp;
                *pos += 4;
                return true;
            }
        }
    }
    /* Invalid byte: advance 1 byte and emit U+FFFD replacement character. */
    *out_cp = 0xFFFDu;
    *pos += 1;
    return true;
}

bool lila_utf8_validate(const char* bytes, size_t len) {
    size_t pos = 0;
    while (pos < len) {
        uint8_t b0 = (uint8_t)bytes[pos];
        if (b0 < 0x80u) {
            pos += 1;
        } else if ((b0 & 0xE0u) == 0xC0u) {
            if (pos + 1 >= len) return false;
            uint8_t b1 = (uint8_t)bytes[pos + 1];
            if ((b1 & 0xC0u) != 0x80u) return false;
            uint32_t cp = ((uint32_t)(b0 & 0x1Fu) << 6) | (uint32_t)(b1 & 0x3Fu);
            if (cp < 0x80u) return false;
            pos += 2;
        } else if ((b0 & 0xF0u) == 0xE0u) {
            if (pos + 2 >= len) return false;
            uint8_t b1 = (uint8_t)bytes[pos + 1];
            uint8_t b2 = (uint8_t)bytes[pos + 2];
            if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u) return false;
            uint32_t cp = ((uint32_t)(b0 & 0x0Fu) << 12)
                        | ((uint32_t)(b1 & 0x3Fu) << 6)
                        | (uint32_t)(b2 & 0x3Fu);
            if (cp < 0x800u || (cp >= 0xD800u && cp <= 0xDFFFu)) return false;
            pos += 3;
        } else if ((b0 & 0xF8u) == 0xF0u) {
            if (pos + 3 >= len) return false;
            uint8_t b1 = (uint8_t)bytes[pos + 1];
            uint8_t b2 = (uint8_t)bytes[pos + 2];
            uint8_t b3 = (uint8_t)bytes[pos + 3];
            if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u || (b3 & 0xC0u) != 0x80u) return false;
            uint32_t cp = ((uint32_t)(b0 & 0x07u) << 18)
                        | ((uint32_t)(b1 & 0x3Fu) << 12)
                        | ((uint32_t)(b2 & 0x3Fu) << 6)
                        | (uint32_t)(b3 & 0x3Fu);
            if (cp < 0x10000u || cp > 0x10FFFFu) return false;
            pos += 4;
        } else {
            return false;
        }
    }
    return true;
}

static size_t lila_utf8_encode_cp(uint32_t cp, char out[4]) {
    if (cp < 0x80u) {
        out[0] = (char)cp;
        return 1;
    } else if (cp < 0x800u) {
        out[0] = (char)(0xC0u | (cp >> 6));
        out[1] = (char)(0x80u | (cp & 0x3Fu));
        return 2;
    } else if (cp < 0x10000u) {
        out[0] = (char)(0xE0u | (cp >> 12));
        out[1] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
        out[2] = (char)(0x80u | (cp & 0x3Fu));
        return 3;
    } else {
        out[0] = (char)(0xF0u | (cp >> 18));
        out[1] = (char)(0x80u | ((cp >> 12) & 0x3Fu));
        out[2] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
        out[3] = (char)(0x80u | (cp & 0x3Fu));
        return 4;
    }
}

static bool lila_is_unicode_ws(uint32_t cp) {
    switch (cp) {
    case 0x0009u: case 0x000Au: case 0x000Bu: case 0x000Cu: case 0x000Du:
    case 0x0020u: case 0x0085u: case 0x00A0u: case 0x1680u:
    case 0x2028u: case 0x2029u: case 0x202Fu: case 0x205Fu: case 0x3000u:
        return true;
    default:
        return (cp >= 0x2000u && cp <= 0x200Au);
    }
}

static uint32_t lila_unicode_to_lower(uint32_t cp) {
    if (cp >= 'A' && cp <= 'Z') return cp + 32u;
    if ((cp >= 0x00C0u && cp <= 0x00D6u) || (cp >= 0x00D8u && cp <= 0x00DEu)) return cp + 32u;
    return cp;
}

static uint32_t lila_unicode_to_upper(uint32_t cp) {
    if (cp >= 'a' && cp <= 'z') return cp - 32u;
    if ((cp >= 0x00E0u && cp <= 0x00F6u) || (cp >= 0x00F8u && cp <= 0x00FEu)) return cp - 32u;
    return cp;
}

static uint32_t* lila_decode_all_scalars(const LilaString* s, size_t* out_count) {
    if (!s || s->byte_len <= 0) {
        *out_count = 0;
        return NULL;
    }
    size_t blen = (size_t)s->byte_len;
    uint32_t* cps = (uint32_t*)lila_xmalloc(blen * sizeof(uint32_t));
    size_t pos = 0;
    size_t n = 0;
    uint32_t cp = 0;
    while (lila_utf8_decode_next(s->data, blen, &pos, &cp)) {
        cps[n++] = cp;
    }
    *out_count = n;
    return cps;
}

LilaString* lila_string_from_bytes(const char* bytes, int64_t len) {
    if (len < 0) {
        lila_panic("negative string length");
    }
    size_t ulen = (size_t)len;
    LilaString* s = (LilaString*)lila_xmalloc(sizeof(LilaString) + ulen + 1);
    atomic_init(&s->rc, 1u);
    s->byte_len = len;
    if (ulen > 0 && bytes) {
        memcpy(s->data, bytes, ulen);
    }
    s->data[ulen] = '\0';
    return s;
}

LilaString* lila_string_from_cstr(const char* cstr) {
    if (!cstr) {
        return lila_string_from_bytes("", 0);
    }
    return lila_string_from_bytes(cstr, (int64_t)strlen(cstr));
}

LilaString* lila_string_retain(LilaString* s) {
    if (!s) return NULL;
    uint32_t cur = atomic_load_explicit(&s->rc, memory_order_relaxed);
    if (cur == LILA_RC_IMMORTAL) return s;
    atomic_fetch_add_explicit(&s->rc, 1u, memory_order_relaxed);
    return s;
}

void lila_string_release(LilaString* s) {
    if (!s) return;
    uint32_t cur = atomic_load_explicit(&s->rc, memory_order_relaxed);
    if (cur == LILA_RC_IMMORTAL) return;
    if (atomic_fetch_sub_explicit(&s->rc, 1u, memory_order_acq_rel) == 1u) {
        free(s);
    }
}

LilaString* lila_string_concat(const LilaString* a, const LilaString* b) {
    int64_t alen = a ? a->byte_len : 0;
    int64_t blen = b ? b->byte_len : 0;
    if (alen > INT64_MAX - blen) {
        lila_panic("string length overflow");
    }
    int64_t total = alen + blen;
    LilaString* out = (LilaString*)lila_xmalloc(sizeof(LilaString) + (size_t)total + 1);
    atomic_init(&out->rc, 1u);
    out->byte_len = total;
    if (alen > 0) memcpy(out->data, a->data, (size_t)alen);
    if (blen > 0) memcpy(out->data + alen, b->data, (size_t)blen);
    out->data[total] = '\0';
    return out;
}

bool lila_string_eq(const LilaString* a, const LilaString* b) {
    if (a == b) return true;
    int64_t alen = a ? a->byte_len : 0;
    int64_t blen = b ? b->byte_len : 0;
    if (alen != blen) return false;
    if (alen == 0) return true;
    return memcmp(a->data, b->data, (size_t)alen) == 0;
}

int64_t lila_string_cmp(const LilaString* a, const LilaString* b) {
    int64_t alen = a ? a->byte_len : 0;
    int64_t blen = b ? b->byte_len : 0;
    int64_t min_len = alen < blen ? alen : blen;
    if (min_len > 0) {
        int c = memcmp(a->data, b->data, (size_t)min_len);
        if (c < 0) return -1;
        if (c > 0) return 1;
    }
    if (alen < blen) return -1;
    if (alen > blen) return 1;
    return 0;
}

int64_t lila_str_len(const LilaString* s) {
    if (!s || s->byte_len <= 0) return 0;
    size_t blen = (size_t)s->byte_len;
    size_t pos = 0;
    int64_t count = 0;
    uint32_t cp = 0;
    while (lila_utf8_decode_next(s->data, blen, &pos, &cp)) {
        count++;
    }
    return count;
}

int64_t lila_str_byte_len(const LilaString* s) {
    return s ? s->byte_len : 0;
}

void lila_str_validate_utf8_range(const LilaString* s, int64_t start, int64_t end) {
    int64_t blen = s ? s->byte_len : 0;
    if (start < 0 || end < start || end > blen) {
        char msg[160];
        snprintf(msg, sizeof(msg),
            "StringSlice range %" PRId64 "..<%" PRId64 " out of bounds for string of byte length %" PRId64,
            start, end, blen);
        lila_panic(msg);
    }
    if (start > 0 && start < blen && (((uint8_t)s->data[start]) & 0xC0u) == 0x80u) {
        char msg[160];
        snprintf(msg, sizeof(msg),
            "StringSlice start byte offset %" PRId64 " does not lie on a UTF-8 scalar boundary",
            start);
        lila_panic(msg);
    }
    if (end > 0 && end < blen && (((uint8_t)s->data[end]) & 0xC0u) == 0x80u) {
        char msg[160];
        snprintf(msg, sizeof(msg),
            "StringSlice end byte offset %" PRId64 " does not lie on a UTF-8 scalar boundary",
            end);
        lila_panic(msg);
    }
}

LilaString* lila_str_byte_slice(const LilaString* s, int64_t start, int64_t end) {
    lila_str_validate_utf8_range(s, start, end);
    if (!s || start == end) {
        return lila_string_from_bytes("", 0);
    }
    return lila_string_from_bytes(s->data + start, end - start);
}

bool lila_str_eq_range(const LilaString* a, int64_t off_a, const LilaString* b, int64_t off_b, int64_t len) {
    int64_t alen = a ? a->byte_len : 0;
    int64_t blen = b ? b->byte_len : 0;
    if (off_a < 0 || off_b < 0 || len < 0) return false;
    if (off_a > alen || len > alen - off_a) return false;
    if (off_b > blen || len > blen - off_b) return false;
    if (len == 0) return true;
    return memcmp(a->data + off_a, b->data + off_b, (size_t)len) == 0;
}

LilaString* lila_str_char_at(const LilaString* s, int64_t index) {
    size_t blen = (s && s->byte_len > 0) ? (size_t)s->byte_len : 0;
    size_t pos = 0;
    int64_t cur = 0;
    while (pos < blen) {
        size_t start_pos = pos;
        uint32_t cp = 0;
        lila_utf8_decode_next(s->data, blen, &pos, &cp);
        if (cur == index) {
            char enc[4];
            size_t n = lila_utf8_encode_cp(cp, enc);
            (void)start_pos;
            return lila_string_from_bytes(enc, (int64_t)n);
        }
        cur++;
    }
    char msg[128];
    snprintf(msg, sizeof(msg),
        "__strCharAt index %" PRId64 " out of bounds for string of length %" PRId64,
        index, cur);
    lila_panic(msg);
}

LilaString* lila_str_slice(const LilaString* s, int64_t start, int64_t end) {
    size_t count = 0;
    uint32_t* cps = lila_decode_all_scalars(s, &count);
    if (start < 0 || end < start || end > (int64_t)count) {
        free(cps);
        char msg[160];
        snprintf(msg, sizeof(msg),
            "__strSlice range %" PRId64 "..<%" PRId64 " out of bounds for string of length %zu",
            start, end, count);
        lila_panic(msg);
    }
    LilaStrBuilder sb;
    lila_sb_init(&sb);
    for (int64_t i = start; i < end; i++) {
        char enc[4];
        size_t n = lila_utf8_encode_cp(cps[i], enc);
        lila_sb_append_bytes(&sb, enc, n);
    }
    free(cps);
    return lila_sb_finish(&sb);
}

int64_t lila_str_code_point_at(const LilaString* s, int64_t index) {
    size_t blen = (s && s->byte_len > 0) ? (size_t)s->byte_len : 0;
    size_t pos = 0;
    int64_t cur = 0;
    while (pos < blen) {
        uint32_t cp = 0;
        lila_utf8_decode_next(s->data, blen, &pos, &cp);
        if (cur == index) {
            return (int64_t)cp;
        }
        cur++;
    }
    char msg[128];
    snprintf(msg, sizeof(msg),
        "__strCodePointAt index %" PRId64 " out of bounds for string of length %" PRId64,
        index, cur);
    lila_panic(msg);
}

LilaString* lila_str_from_code_point(int64_t cp) {
    if (cp < 0 || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) {
        char msg[96];
        snprintf(msg, sizeof(msg), "invalid Unicode scalar code point: %" PRId64, cp);
        lila_panic(msg);
    }
    char enc[4];
    size_t n = lila_utf8_encode_cp((uint32_t)cp, enc);
    return lila_string_from_bytes(enc, (int64_t)n);
}

static bool lila_scalars_match(const uint32_t* hay, const uint32_t* needle, size_t nlen, size_t at) {
    for (size_t i = 0; i < nlen; i++) {
        if (hay[at + i] != needle[i]) return false;
    }
    return true;
}

int64_t lila_str_index_of(const LilaString* s, const LilaString* needle, int64_t start) {
    size_t hlen = 0, nlen = 0;
    uint32_t* hay = lila_decode_all_scalars(s, &hlen);
    uint32_t* ndl = lila_decode_all_scalars(needle, &nlen);
    int64_t clamped = start < 0 ? 0 : start;
    if ((uint64_t)clamped > (uint64_t)hlen) {
        free(hay);
        free(ndl);
        return -1;
    }
    size_t start_idx = (size_t)clamped;
    if (nlen == 0) {
        free(hay);
        free(ndl);
        return (int64_t)start_idx;
    }
    if (nlen > hlen - start_idx) {
        free(hay);
        free(ndl);
        return -1;
    }
    size_t limit = hlen - nlen;
    for (size_t i = start_idx; i <= limit; i++) {
        if (lila_scalars_match(hay, ndl, nlen, i)) {
            free(hay);
            free(ndl);
            return (int64_t)i;
        }
    }
    free(hay);
    free(ndl);
    return -1;
}

int64_t lila_str_last_index_of(const LilaString* s, const LilaString* needle) {
    size_t hlen = 0, nlen = 0;
    uint32_t* hay = lila_decode_all_scalars(s, &hlen);
    uint32_t* ndl = lila_decode_all_scalars(needle, &nlen);
    if (nlen == 0) {
        free(hay);
        free(ndl);
        return (int64_t)hlen;
    }
    if (nlen > hlen) {
        free(hay);
        free(ndl);
        return -1;
    }
    for (size_t k = hlen - nlen + 1; k > 0; k--) {
        size_t i = k - 1;
        if (lila_scalars_match(hay, ndl, nlen, i)) {
            free(hay);
            free(ndl);
            return (int64_t)i;
        }
    }
    free(hay);
    free(ndl);
    return -1;
}

LilaString* lila_str_to_lower(const LilaString* s) {
    if (!s || s->byte_len <= 0) return lila_string_from_bytes("", 0);
    size_t blen = (size_t)s->byte_len;
    size_t pos = 0;
    LilaStrBuilder sb;
    lila_sb_init(&sb);
    uint32_t cp = 0;
    while (lila_utf8_decode_next(s->data, blen, &pos, &cp)) {
        char enc[4];
        size_t n = lila_utf8_encode_cp(lila_unicode_to_lower(cp), enc);
        lila_sb_append_bytes(&sb, enc, n);
    }
    return lila_sb_finish(&sb);
}

LilaString* lila_str_to_upper(const LilaString* s) {
    if (!s || s->byte_len <= 0) return lila_string_from_bytes("", 0);
    size_t blen = (size_t)s->byte_len;
    size_t pos = 0;
    LilaStrBuilder sb;
    lila_sb_init(&sb);
    uint32_t cp = 0;
    while (lila_utf8_decode_next(s->data, blen, &pos, &cp)) {
        char enc[4];
        size_t n = lila_utf8_encode_cp(lila_unicode_to_upper(cp), enc);
        lila_sb_append_bytes(&sb, enc, n);
    }
    return lila_sb_finish(&sb);
}

static LilaString* lila_str_trim_impl(const LilaString* s, bool trim_start, bool trim_end) {
    if (!s || s->byte_len <= 0) return lila_string_from_bytes("", 0);
    size_t blen = (size_t)s->byte_len;
    size_t start_byte = 0;
    size_t end_byte = blen;

    if (trim_start) {
        size_t pos = 0;
        while (pos < blen) {
            size_t before = pos;
            uint32_t cp = 0;
            lila_utf8_decode_next(s->data, blen, &pos, &cp);
            if (!lila_is_unicode_ws(cp)) {
                start_byte = before;
                break;
            }
            start_byte = pos;
        }
    }
    if (trim_end && start_byte < blen) {
        size_t pos = start_byte;
        size_t last_non_ws_end = start_byte;
        while (pos < blen) {
            uint32_t cp = 0;
            lila_utf8_decode_next(s->data, blen, &pos, &cp);
            if (!lila_is_unicode_ws(cp)) {
                last_non_ws_end = pos;
            }
        }
        end_byte = last_non_ws_end;
    }
    return lila_string_from_bytes(s->data + start_byte, (int64_t)(end_byte - start_byte));
}

LilaString* lila_str_trim(const LilaString* s) { return lila_str_trim_impl(s, true, true); }
LilaString* lila_str_trim_start(const LilaString* s) { return lila_str_trim_impl(s, true, false); }
LilaString* lila_str_trim_end(const LilaString* s) { return lila_str_trim_impl(s, false, true); }

/* ========================================================================= */
/* Float Parsing                                                             */
/* ========================================================================= */

static bool lila_parse_double_internal(const LilaString* s, double* out_val) {
    if (!s || s->byte_len <= 0) return false;
    LilaString* trimmed = lila_str_trim(s);
    int64_t len = trimmed->byte_len;
    const char* p = trimmed->data;
    if (len == 0) {
        lila_string_release(trimmed);
        return false;
    }
    if ((len >= 2 && p[0] == '0' && (p[1] == 'x' || p[1] == 'X')) ||
        (len >= 3 && (p[0] == '+' || p[0] == '-') && p[1] == '0' && (p[2] == 'x' || p[2] == 'X'))) {
        lila_string_release(trimmed);
        return false;
    }
    if (memchr(p, '_', (size_t)len) != NULL) {
        lila_string_release(trimmed);
        return false;
    }
    /* Reject leading/trailing whitespace already trimmed; ensure strtod consumes all bytes. */
    char* end = NULL;
    errno = 0;
    double val = strtod(p, &end);
    bool ok = (end != p && end == p + len);
    lila_string_release(trimmed);
    if (ok && out_val) *out_val = val;
    return ok;
}

bool lila_parse_float_valid(const LilaString* s) {
    return lila_parse_double_internal(s, NULL);
}

double lila_parse_float_value(const LilaString* s) {
    double val = 0.0;
    if (!lila_parse_double_internal(s, &val)) {
        lila_panic("__parseFloatValue called on invalid float string");
    }
    return val;
}

/* ========================================================================= */
/* String Builder                                                            */
/* ========================================================================= */

void lila_sb_init(LilaStrBuilder* sb) {
    sb->cap = 64;
    sb->len = 0;
    sb->data = (char*)lila_xmalloc(sb->cap);
    sb->data[0] = '\0';
}

static void lila_sb_reserve(LilaStrBuilder* sb, size_t extra) {
    size_t needed = sb->len + extra + 1;
    if (needed <= sb->cap) return;
    size_t new_cap = sb->cap;
    while (new_cap < needed) {
        new_cap *= 2;
    }
    sb->data = (char*)lila_xrealloc(sb->data, new_cap);
    sb->cap = new_cap;
}

void lila_sb_append_bytes(LilaStrBuilder* sb, const char* bytes, size_t len) {
    if (len == 0) return;
    lila_sb_reserve(sb, len);
    memcpy(sb->data + sb->len, bytes, len);
    sb->len += len;
    sb->data[sb->len] = '\0';
}

void lila_sb_append_cstr(LilaStrBuilder* sb, const char* cstr) {
    if (!cstr) return;
    lila_sb_append_bytes(sb, cstr, strlen(cstr));
}

void lila_sb_append_str(LilaStrBuilder* sb, const LilaString* s) {
    if (!s || s->byte_len <= 0) return;
    lila_sb_append_bytes(sb, s->data, (size_t)s->byte_len);
}

void lila_sb_append_str_owned(LilaStrBuilder* sb, LilaString* s) {
    lila_sb_append_str(sb, s);
    lila_string_release(s);
}

LilaString* lila_sb_finish(LilaStrBuilder* sb) {
    LilaString* out = lila_string_from_bytes(sb->data, (int64_t)sb->len);
    free(sb->data);
    sb->data = NULL;
    sb->len = 0;
    sb->cap = 0;
    return out;
}

/* ========================================================================= */
/* Primitive Formatting                                                      */
/* ========================================================================= */

LilaString* lila_fmt_i8(int8_t v) {
    char buf[16];
    int n = snprintf(buf, sizeof(buf), "%" PRId8, v);
    return lila_string_from_bytes(buf, (int64_t)n);
}

LilaString* lila_fmt_i16(int16_t v) {
    char buf[16];
    int n = snprintf(buf, sizeof(buf), "%" PRId16, v);
    return lila_string_from_bytes(buf, (int64_t)n);
}

LilaString* lila_fmt_i32(int32_t v) {
    char buf[32];
    int n = snprintf(buf, sizeof(buf), "%" PRId32, v);
    return lila_string_from_bytes(buf, (int64_t)n);
}

LilaString* lila_fmt_i64(int64_t v) {
    char buf[32];
    int n = snprintf(buf, sizeof(buf), "%" PRId64, v);
    return lila_string_from_bytes(buf, (int64_t)n);
}

LilaString* lila_fmt_u8(uint8_t v) {
    char buf[16];
    int n = snprintf(buf, sizeof(buf), "%" PRIu8, v);
    return lila_string_from_bytes(buf, (int64_t)n);
}

LilaString* lila_fmt_u16(uint16_t v) {
    char buf[16];
    int n = snprintf(buf, sizeof(buf), "%" PRIu16, v);
    return lila_string_from_bytes(buf, (int64_t)n);
}

LilaString* lila_fmt_u32(uint32_t v) {
    char buf[32];
    int n = snprintf(buf, sizeof(buf), "%" PRIu32, v);
    return lila_string_from_bytes(buf, (int64_t)n);
}

LilaString* lila_fmt_u64(uint64_t v) {
    char buf[32];
    int n = snprintf(buf, sizeof(buf), "%" PRIu64, v);
    return lila_string_from_bytes(buf, (int64_t)n);
}

LilaString* lila_fmt_bool(bool v) {
    return lila_string_from_cstr(v ? "true" : "false");
}

static void lila_ensure_decimal_suffix(char* buf, size_t cap) {
    if (strchr(buf, '.') == NULL && strchr(buf, 'e') == NULL && strchr(buf, 'E') == NULL) {
        size_t len = strlen(buf);
        if (len + 2 < cap) {
            buf[len] = '.';
            buf[len + 1] = '0';
            buf[len + 2] = '\0';
        }
    }
}

LilaString* lila_fmt_f32(float v) {
    if (isnan(v)) return lila_string_from_cstr("nan");
    if (isinf(v)) return lila_string_from_cstr(v < 0 ? "-inf" : "inf");
    char buf[64];
    int n = 0;
    for (int prec = 6; prec <= 9; prec++) {
        n = snprintf(buf, sizeof(buf), "%.*g", prec, (double)v);
        char* end = NULL;
        float parsed = strtof(buf, &end);
        if (end && *end == '\0' && parsed == v) {
            break;
        }
    }
    if (n <= 0) {
        snprintf(buf, sizeof(buf), "%.9g", (double)v);
    }
    lila_ensure_decimal_suffix(buf, sizeof(buf));
    return lila_string_from_cstr(buf);
}

LilaString* lila_fmt_f64(double v) {
    if (isnan(v)) return lila_string_from_cstr("nan");
    if (isinf(v)) return lila_string_from_cstr(v < 0 ? "-inf" : "inf");
    char buf[64];
    int n = 0;
    for (int prec = 15; prec <= 17; prec++) {
        n = snprintf(buf, sizeof(buf), "%.*g", prec, v);
        char* end = NULL;
        double parsed = strtod(buf, &end);
        if (end && *end == '\0' && parsed == v) {
            break;
        }
    }
    if (n <= 0) {
        snprintf(buf, sizeof(buf), "%.17g", v);
    }
    lila_ensure_decimal_suffix(buf, sizeof(buf));
    return lila_string_from_cstr(buf);
}

/* ========================================================================= */
/* Console I/O                                                               */
/* ========================================================================= */

void lila_io_write(const LilaString* s) {
    if (s && s->byte_len > 0) {
        fwrite(s->data, 1, (size_t)s->byte_len, stdout);
    }
}

void lila_io_write_line(const LilaString* s) {
    if (s && s->byte_len > 0) {
        fwrite(s->data, 1, (size_t)s->byte_len, stdout);
    }
    fputc('\n', stdout);
}

void lila_io_write_err(const LilaString* s) {
    if (s && s->byte_len > 0) {
        fwrite(s->data, 1, (size_t)s->byte_len, stderr);
    }
}

void lila_io_write_err_line(const LilaString* s) {
    if (s && s->byte_len > 0) {
        fwrite(s->data, 1, (size_t)s->byte_len, stderr);
    }
    fputc('\n', stderr);
}

LilaString* lila_io_read_line(void) {
    char* line = NULL;
    size_t cap = 0;
    ssize_t n = getline(&line, &cap, stdin);
    if (n < 0) {
        free(line);
        return NULL;
    }
    while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r')) {
        n--;
    }
    LilaString* s = lila_string_from_bytes(line, (int64_t)n);
    free(line);
    return s;
}

void lila_io_flush(void) {
    fflush(stdout);
}

/* ========================================================================= */
/* Built-in FNV-1a Hash                                                      */
/* ========================================================================= */

static inline uint64_t lila_fnv_mix_byte(uint64_t h, uint8_t b) {
    h ^= (uint64_t)b;
    h *= 0x100000001b3ULL;
    return h;
}

static inline uint64_t lila_fnv_mix_u64_le(uint64_t h, uint64_t v, size_t byte_count) {
    for (size_t i = 0; i < byte_count; i++) {
        h = lila_fnv_mix_byte(h, (uint8_t)((v >> (i * 8)) & 0xFFu));
    }
    return h;
}

uint64_t lila_hash_i8(int8_t v) {
    uint64_t h = lila_fnv_mix_byte(0xcbf29ce484222325ULL, 11);
    return lila_fnv_mix_u64_le(h, (uint64_t)(uint8_t)v, 1);
}
uint64_t lila_hash_i16(int16_t v) {
    uint64_t h = lila_fnv_mix_byte(0xcbf29ce484222325ULL, 1);
    return lila_fnv_mix_u64_le(h, (uint64_t)(uint16_t)v, 2);
}
uint64_t lila_hash_i32(int32_t v) {
    uint64_t h = lila_fnv_mix_byte(0xcbf29ce484222325ULL, 2);
    return lila_fnv_mix_u64_le(h, (uint64_t)(uint32_t)v, 4);
}
uint64_t lila_hash_i64(int64_t v) {
    uint64_t h = lila_fnv_mix_byte(0xcbf29ce484222325ULL, 3);
    return lila_fnv_mix_u64_le(h, (uint64_t)v, 8);
}
uint64_t lila_hash_u8(uint8_t v) {
    uint64_t h = lila_fnv_mix_byte(0xcbf29ce484222325ULL, 12);
    return lila_fnv_mix_u64_le(h, (uint64_t)v, 1);
}
uint64_t lila_hash_u16(uint16_t v) {
    uint64_t h = lila_fnv_mix_byte(0xcbf29ce484222325ULL, 4);
    return lila_fnv_mix_u64_le(h, (uint64_t)v, 2);
}
uint64_t lila_hash_u32(uint32_t v) {
    uint64_t h = lila_fnv_mix_byte(0xcbf29ce484222325ULL, 5);
    return lila_fnv_mix_u64_le(h, (uint64_t)v, 4);
}
uint64_t lila_hash_u64(uint64_t v) {
    uint64_t h = lila_fnv_mix_byte(0xcbf29ce484222325ULL, 6);
    return lila_fnv_mix_u64_le(h, v, 8);
}
uint64_t lila_hash_f32(float v) {
    uint64_t h = lila_fnv_mix_byte(0xcbf29ce484222325ULL, 7);
    uint32_t bits = 0;
    if (isnan(v)) {
        bits = 0x7fc00000u;
    } else if (v == 0.0f) {
        bits = 0u;
    } else {
        memcpy(&bits, &v, sizeof(bits));
    }
    return lila_fnv_mix_u64_le(h, (uint64_t)bits, 4);
}
uint64_t lila_hash_f64(double v) {
    uint64_t h = lila_fnv_mix_byte(0xcbf29ce484222325ULL, 8);
    uint64_t bits = 0;
    if (isnan(v)) {
        bits = 0x7ff8000000000000ULL;
    } else if (v == 0.0) {
        bits = 0ULL;
    } else {
        memcpy(&bits, &v, sizeof(bits));
    }
    return lila_fnv_mix_u64_le(h, bits, 8);
}
uint64_t lila_hash_bool(bool v) {
    uint64_t h = lila_fnv_mix_byte(0xcbf29ce484222325ULL, 10);
    return lila_fnv_mix_byte(h, v ? 1u : 0u);
}
uint64_t lila_hash_str(const LilaString* s) {
    uint64_t h = lila_fnv_mix_byte(0xcbf29ce484222325ULL, 9);
    if (s && s->byte_len > 0) {
        for (int64_t i = 0; i < s->byte_len; i++) {
            h = lila_fnv_mix_byte(h, (uint8_t)s->data[i]);
        }
    }
    return h;
}

/* ========================================================================= */
/* Capture Cells & Closures                                                  */
/* ========================================================================= */

LilaCellHeader* lila_cell_alloc(
    size_t total_size,
    uint32_t payload_offset,
    void (*drop_fn)(void* value_ptr),
    void (*trace_fn)(void* value_ptr, LilaRegion* target, uint64_t epoch)
) {
    LilaCellHeader* cell = (LilaCellHeader*)lila_xcalloc(1, total_size);
    atomic_init(&cell->rc, 1u);
    cell->value_dropped = 0;
    cell->is_owned_move = 0;
    cell->payload_offset = payload_offset;
    cell->drop_fn = drop_fn;
    cell->trace_fn = trace_fn;
    return cell;
}

LilaCellHeader* lila_cell_retain(LilaCellHeader* cell) {
    if (!cell) return NULL;
    atomic_fetch_add_explicit(&cell->rc, 1u, memory_order_relaxed);
    return cell;
}

void lila_cell_release(LilaCellHeader* cell) {
    if (!cell) return;
    if (atomic_fetch_sub_explicit(&cell->rc, 1u, memory_order_acq_rel) == 1u) {
        if (!cell->value_dropped && cell->drop_fn) {
            cell->value_dropped = 1;
            cell->drop_fn((void*)((char*)cell + cell->payload_offset));
        }
        free(cell);
    }
}

LilaClosureEnv* lila_closure_env_alloc(size_t count) {
    LilaClosureEnv* env = (LilaClosureEnv*)lila_xcalloc(
        1, sizeof(LilaClosureEnv) + count * sizeof(LilaCellHeader*)
    );
    atomic_init(&env->rc, 1u);
    env->count = count;
    return env;
}

LilaClosure lila_closure_retain(LilaClosure c) {
    if (c.env) {
        atomic_fetch_add_explicit(&c.env->rc, 1u, memory_order_relaxed);
    }
    return c;
}

void lila_closure_release(LilaClosure* c, bool drop_owned_cells) {
    if (!c || !c->env) return;
    LilaClosureEnv* env = c->env;
    c->env = NULL;
    if (atomic_fetch_sub_explicit(&env->rc, 1u, memory_order_acq_rel) == 1u) {
        for (size_t i = env->count; i-- > 0; ) {
            LilaCellHeader* cell = env->cells[i];
            if (!cell) continue;
            if (drop_owned_cells && !cell->value_dropped && cell->drop_fn) {
                cell->value_dropped = 1;
                cell->drop_fn((void*)((char*)cell + cell->payload_offset));
            }
            lila_cell_release(cell);
        }
        free(env);
    }
}

void lila_closure_release_unique(LilaClosure* c, bool drop_owned_cells) {
    if (!c || !c->env) return;
    LilaClosureEnv* env = c->env;
    c->env = NULL;
    for (size_t i = env->count; i-- > 0; ) {
        LilaCellHeader* cell = env->cells[i];
        if (!cell) continue;
        if (drop_owned_cells && !cell->value_dropped && cell->drop_fn) {
            cell->value_dropped = 1;
            cell->drop_fn((void*)((char*)cell + cell->payload_offset));
        }
        lila_cell_release(cell);
    }
    free(env);
}

void lila_closure_trace(const LilaClosure* c, LilaRegion* target, uint64_t epoch) {
    if (!c || !c->env) return;
    for (size_t i = 0; i < c->env->count; i++) {
        LilaCellHeader* cell = c->env->cells[i];
        if (cell && !cell->value_dropped && cell->trace_fn) {
            cell->trace_fn((void*)((char*)cell + cell->payload_offset), target, epoch);
        }
    }
}

/* ========================================================================= */
/* Per-Instance Region Heap & Mark-and-Sweep GC                              */
/* ========================================================================= */

LilaRegion* lila_region_create(void) {
    return (LilaRegion*)lila_xcalloc(1, sizeof(LilaRegion));
}

void lila_region_push(LilaRegion* r) {
    if (!r) return;
    LilaRegionStackNode* node = (LilaRegionStackNode*)lila_xmalloc(sizeof(LilaRegionStackNode));
    node->region = r;
    node->prev = tls_region_stack;
    tls_region_stack = node;
}

void lila_region_pop(void) {
    if (!tls_region_stack) return;
    LilaRegionStackNode* top = tls_region_stack;
    tls_region_stack = top->prev;
    free(top);
}

int64_t lila_region_stack_depth(void) {
    int64_t depth = 0;
    for (LilaRegionStackNode* node = tls_region_stack; node; node = node->prev) {
        depth += 1;
    }
    return depth;
}

void lila_region_stack_restore(int64_t depth) {
    if (depth < 0) depth = 0;
    int64_t current = lila_region_stack_depth();
    while (current > depth && tls_region_stack) {
        LilaRegionStackNode* top = tls_region_stack;
        tls_region_stack = top->prev;
        free(top);
        current -= 1;
    }
}

LilaRegion* lila_region_top(void) {
    if (!tls_region_stack || !tls_region_stack->region) {
        lila_panic("cannot allocate internal 'link' outside an isolated object");
    }
    return tls_region_stack->region;
}

LilaRegionSlotHeader* lila_region_alloc_slot(
    LilaRegion* r,
    size_t total_size,
    uint32_t payload_offset,
    void (*trace_fn)(void* payload, LilaRegion* target, uint64_t epoch),
    void (*drop_fn)(void* payload)
) {
    if (!r) {
        lila_panic("cannot allocate internal 'link' outside an isolated object");
    }
    LilaRegionSlotHeader* hdr = (LilaRegionSlotHeader*)lila_xcalloc(1, total_size);
    hdr->next = r->slots;
    hdr->owner_region = r;
    hdr->payload_offset = payload_offset;
    hdr->alive = 1;
    hdr->mark_epoch = 0;
    hdr->trace_fn = trace_fn;
    hdr->drop_fn = drop_fn;
    r->slots = hdr;
    r->live_count += 1;
    r->allocations_since_gc += 1;
    return hdr;
}

void lila_region_check_alive(const LilaRegionSlotHeader* hdr) {
    if (!hdr || !hdr->alive) {
        lila_panic("internal link target is no longer live");
    }
}

void lila_gc_push_frame(LilaGcRootFrame* frame) {
    frame->prev = tls_gc_root_stack;
    tls_gc_root_stack = frame;
}

void lila_gc_pop_frame(void) {
    if (tls_gc_root_stack) {
        tls_gc_root_stack = tls_gc_root_stack->prev;
    }
}

void lila_gc_register_globals(const LilaGcGlobalRoot* globals, size_t count) {
    g_lila_gc_globals = globals;
    g_lila_gc_global_count = count;
}

void lila_region_mark_slot(LilaRegionSlotHeader* hdr, LilaRegion* target, uint64_t epoch) {
    if (!hdr || !hdr->alive || hdr->mark_epoch == epoch) {
        return;
    }
    hdr->mark_epoch = epoch;
    if (hdr->trace_fn) {
        hdr->trace_fn(lila_slot_payload(hdr), target, epoch);
    }
}

void lila_region_collect(LilaRegion* target) {
    if (!target) return;
    target->allocations_since_gc = 0;

    uint64_t epoch = atomic_fetch_add_explicit(&g_lila_gc_epoch, 1u, memory_order_relaxed);
    if (epoch == 0) {
        epoch = atomic_fetch_add_explicit(&g_lila_gc_epoch, 1u, memory_order_relaxed);
    }

    for (LilaGcRootFrame* f = tls_gc_root_stack; f != NULL; f = f->prev) {
        for (size_t i = 0; i < f->count; i++) {
            LilaGcRootEntry* entry = &f->entries[i];
            if (entry->addr && entry->trace_fn) {
                entry->trace_fn(entry->addr, target, epoch);
            }
        }
    }

    for (size_t i = 0; i < g_lila_gc_global_count; i++) {
        const LilaGcGlobalRoot* g = &g_lila_gc_globals[i];
        if (g->moved_flag && *g->moved_flag) continue;
        if (g->addr && g->trace_fn) {
            g->trace_fn(g->addr, target, epoch);
        }
    }

    /* Sweep: unlink unreachable slots first so drop_fn cannot observe half-swept lists. */
    LilaRegionSlotHeader* evicted = NULL;
    LilaRegionSlotHeader** link = &target->slots;
    while (*link) {
        LilaRegionSlotHeader* cur = *link;
        if (cur->alive && cur->mark_epoch != epoch) {
            *link = cur->next;
            cur->alive = 0;
            cur->next = evicted;
            evicted = cur;
            if (target->live_count > 0) {
                target->live_count -= 1;
            }
        } else {
            link = &cur->next;
        }
    }

    while (evicted) {
        LilaRegionSlotHeader* cur = evicted;
        evicted = cur->next;
        if (cur->drop_fn) {
            cur->drop_fn(lila_slot_payload(cur));
        }
        free(cur);
    }
}

void lila_region_maybe_gc(LilaRegion* r) {
    if (r && r->allocations_since_gc >= LILA_REGION_GC_THRESHOLD) {
        lila_region_collect(r);
    }
}

void lila_region_dispose(LilaRegion* r) {
    if (!r) return;
    LilaRegionSlotHeader* slots = r->slots;
    r->slots = NULL;
    r->live_count = 0;
    for (LilaRegionSlotHeader* cur = slots; cur != NULL; cur = cur->next) {
        cur->alive = 0;
    }
    while (slots) {
        LilaRegionSlotHeader* cur = slots;
        slots = cur->next;
        if (cur->drop_fn) {
            cur->drop_fn(lila_slot_payload(cur));
        }
        free(cur);
    }
    free(r);
}

/* ========================================================================= */
/* Refcounted Buffer Container (Atomic RC + COW + Sparse Init Flags)         */
/* ========================================================================= */

static LilaBuffer g_lila_empty_buffer = {
    .rc = LILA_RC_IMMORTAL,
    .capacity = 0,
    .elem_size = 0,
    .init_flags = NULL,
    .data = NULL,
    .elem_retain_fn = NULL,
    .elem_drop_fn = NULL,
    .elem_trace_fn = NULL
};

static LilaBuffer* g_lila_empty_buffer_ptr = &g_lila_empty_buffer;

LilaBuffer* lila_buffer_empty(void) {
    return &g_lila_empty_buffer;
}

LilaBuffer** lila_buffer_empty_ref(void) {
    return &g_lila_empty_buffer_ptr;
}

LilaBuffer* lila_buffer_alloc(
    int64_t capacity,
    size_t elem_size,
    void (*elem_retain_fn)(void* elem_ptr),
    void (*elem_drop_fn)(void* elem_ptr),
    void (*elem_trace_fn)(void* elem_ptr, LilaRegion* target, uint64_t epoch)
) {
    if (capacity < 0) {
        lila_panic("negative buffer capacity");
    }
    LilaBuffer* buf = (LilaBuffer*)lila_xcalloc(1, sizeof(LilaBuffer));
    atomic_init(&buf->rc, 1u);
    buf->capacity = capacity;
    buf->elem_size = elem_size;
    buf->elem_retain_fn = elem_retain_fn;
    buf->elem_drop_fn = elem_drop_fn;
    buf->elem_trace_fn = elem_trace_fn;
    if (capacity > 0) {
        buf->init_flags = (uint8_t*)lila_xcalloc((size_t)capacity, sizeof(uint8_t));
        buf->data = lila_xcalloc((size_t)capacity, elem_size == 0 ? 1 : elem_size);
    }
    return buf;
}

LilaBuffer* lila_buffer_retain(LilaBuffer* buf) {
    if (!buf) return NULL;
    uint32_t cur = atomic_load_explicit(&buf->rc, memory_order_relaxed);
    if (cur == LILA_RC_IMMORTAL) return buf;
    atomic_fetch_add_explicit(&buf->rc, 1u, memory_order_relaxed);
    return buf;
}

void lila_buffer_release(LilaBuffer* buf) {
    if (!buf) return;
    uint32_t cur = atomic_load_explicit(&buf->rc, memory_order_relaxed);
    if (cur == LILA_RC_IMMORTAL) return;
    if (atomic_fetch_sub_explicit(&buf->rc, 1u, memory_order_acq_rel) == 1u) {
        if (buf->elem_drop_fn && buf->data && buf->init_flags) {
            for (int64_t i = buf->capacity; i > 0; i--) {
                int64_t idx = i - 1;
                if (buf->init_flags[idx]) {
                    buf->elem_drop_fn((void*)((char*)buf->data + (size_t)idx * buf->elem_size));
                }
            }
        }
        free(buf->init_flags);
        free(buf->data);
        free(buf);
    }
}

void lila_buffer_trace(LilaBuffer* buf, LilaRegion* target, uint64_t epoch) {
    if (!buf || !buf->elem_trace_fn || !buf->data || !buf->init_flags) return;
    for (int64_t i = 0; i < buf->capacity; i++) {
        if (buf->init_flags[i]) {
            buf->elem_trace_fn((void*)((char*)buf->data + (size_t)i * buf->elem_size), target, epoch);
        }
    }
}

static LilaBuffer* lila_buffer_clone(const LilaBuffer* src, int64_t copy_len, int64_t new_cap) {
    LilaBuffer* dst = lila_buffer_alloc(
        new_cap,
        src ? src->elem_size : 0,
        src ? src->elem_retain_fn : NULL,
        src ? src->elem_drop_fn : NULL,
        src ? src->elem_trace_fn : NULL
    );
    if (src && copy_len > 0 && src->data && src->init_flags && dst->data && dst->init_flags) {
        size_t es = src->elem_size;
        memcpy(dst->init_flags, src->init_flags, (size_t)copy_len);
        memcpy(dst->data, src->data, (size_t)copy_len * es);
        if (src->elem_retain_fn) {
            for (int64_t i = 0; i < copy_len; i++) {
                if (dst->init_flags[i]) {
                    src->elem_retain_fn((void*)((char*)dst->data + (size_t)i * es));
                }
            }
        }
    }
    return dst;
}

LilaBuffer* lila_buffer_ensure_unique(LilaBuffer** buf_ptr) {
    if (!buf_ptr || !*buf_ptr) {
        lila_panic("null buffer pointer");
    }
    LilaBuffer* buf = *buf_ptr;
    uint32_t rc = atomic_load_explicit(&buf->rc, memory_order_acquire);
    if (rc == 1u) {
        return buf;
    }
    if (rc == LILA_RC_IMMORTAL) {
        return buf;
    }
    LilaBuffer* copy = lila_buffer_clone(buf, buf->capacity, buf->capacity);
    *buf_ptr = copy;
    lila_buffer_release(buf);
    return copy;
}

int64_t lila_buffer_len(const LilaBuffer* buf) {
    return buf ? buf->capacity : 0;
}

static void lila_buffer_check_index(const LilaBuffer* buf, int64_t idx) {
    int64_t cap = buf ? buf->capacity : 0;
    if (idx < 0 || idx >= cap) {
        char msg[96];
        snprintf(msg, sizeof(msg), "buffer index %" PRId64 " out of bounds", idx);
        lila_panic(msg);
    }
}

const void* lila_buffer_get_ptr(const LilaBuffer* buf, int64_t idx) {
    lila_buffer_check_index(buf, idx);
    if (!buf->init_flags[idx]) {
        char msg[96];
        snprintf(msg, sizeof(msg), "read of uninitialized buffer element at index %" PRId64, idx);
        lila_panic(msg);
    }
    return (const void*)((const char*)buf->data + (size_t)idx * buf->elem_size);
}

void* lila_buffer_at_mut_ptr(LilaBuffer** buf_ptr, int64_t idx) {
    if (!buf_ptr || !*buf_ptr) lila_panic("null buffer pointer");
    lila_buffer_check_index(*buf_ptr, idx);
    if (!(*buf_ptr)->init_flags[idx]) {
        char msg[96];
        snprintf(msg, sizeof(msg), "borrow of uninitialized buffer element at index %" PRId64, idx);
        lila_panic(msg);
    }
    LilaBuffer* buf = lila_buffer_ensure_unique(buf_ptr);
    return (void*)((char*)buf->data + (size_t)idx * buf->elem_size);
}

static void lila_buffer_set_slot_unique(LilaBuffer* buf, int64_t idx, const void* elem_ptr, bool retain_new) {
    size_t es = buf->elem_size;
    void* tmp = lila_xmalloc(es == 0 ? 1 : es);
    if (es > 0 && elem_ptr) {
        memcpy(tmp, elem_ptr, es);
    }
    if (retain_new && buf->elem_retain_fn) {
        buf->elem_retain_fn(tmp);
    }
    void* slot = (void*)((char*)buf->data + (size_t)idx * es);
    if (buf->init_flags[idx] && buf->elem_drop_fn) {
        buf->elem_drop_fn(slot);
    }
    if (es > 0) {
        memcpy(slot, tmp, es);
    }
    buf->init_flags[idx] = 1;
    free(tmp);
}

void lila_buffer_set_mut(LilaBuffer** buf_ptr, int64_t idx, const void* elem_ptr, bool retain_new) {
    if (!buf_ptr || !*buf_ptr) lila_panic("null buffer pointer");
    lila_buffer_check_index(*buf_ptr, idx);
    LilaBuffer* buf = lila_buffer_ensure_unique(buf_ptr);
    lila_buffer_set_slot_unique(buf, idx, elem_ptr, retain_new);
}

LilaBuffer* lila_buffer_set_val(LilaBuffer* buf, int64_t idx, const void* elem_ptr, bool retain_new) {
    if (!buf) lila_panic("null buffer pointer");
    lila_buffer_check_index(buf, idx);
    LilaBuffer* copy = lila_buffer_clone(buf, buf->capacity, buf->capacity);
    lila_buffer_set_slot_unique(copy, idx, elem_ptr, retain_new);
    return copy;
}

void lila_buffer_clear_mut(LilaBuffer** buf_ptr, int64_t idx) {
    if (!buf_ptr || !*buf_ptr) lila_panic("null buffer pointer");
    lila_buffer_check_index(*buf_ptr, idx);
    LilaBuffer* buf = lila_buffer_ensure_unique(buf_ptr);
    if (buf->init_flags[idx]) {
        void* slot = (void*)((char*)buf->data + (size_t)idx * buf->elem_size);
        buf->init_flags[idx] = 0;
        if (buf->elem_drop_fn) {
            buf->elem_drop_fn(slot);
        }
    }
}

LilaBuffer* lila_buffer_clear_val(LilaBuffer* buf, int64_t idx) {
    if (!buf) lila_panic("null buffer pointer");
    lila_buffer_check_index(buf, idx);
    LilaBuffer* copy = lila_buffer_clone(buf, buf->capacity, buf->capacity);
    if (copy->init_flags[idx]) {
        void* slot = (void*)((char*)copy->data + (size_t)idx * copy->elem_size);
        copy->init_flags[idx] = 0;
        if (copy->elem_drop_fn) {
            copy->elem_drop_fn(slot);
        }
    }
    return copy;
}

void lila_buffer_swap(LilaBuffer** buf_ptr, int64_t i, int64_t j) {
    if (!buf_ptr || !*buf_ptr) lila_panic("null buffer pointer");
    LilaBuffer* cur = *buf_ptr;
    if (i < 0 || i >= cur->capacity || j < 0 || j >= cur->capacity) {
        char msg[128];
        snprintf(msg, sizeof(msg), "buffer swap indices %" PRId64 ", %" PRId64 " out of bounds", i, j);
        lila_panic(msg);
    }
    if (i == j) return;
    LilaBuffer* buf = lila_buffer_ensure_unique(buf_ptr);
    size_t es = buf->elem_size;
    if (es > 0) {
        void* tmp = lila_xmalloc(es);
        void* pi = (void*)((char*)buf->data + (size_t)i * es);
        void* pj = (void*)((char*)buf->data + (size_t)j * es);
        memcpy(tmp, pi, es);
        memcpy(pi, pj, es);
        memcpy(pj, tmp, es);
        free(tmp);
    }
    uint8_t tf = buf->init_flags[i];
    buf->init_flags[i] = buf->init_flags[j];
    buf->init_flags[j] = tf;
}

void lila_buffer_resize(LilaBuffer** buf_ptr, int64_t len, int64_t new_cap) {
    if (!buf_ptr || !*buf_ptr) lila_panic("null buffer pointer");
    LilaBuffer* buf = *buf_ptr;
    if (new_cap < 0 || len < 0 || len > buf->capacity || len > new_cap) {
        char msg[128];
        snprintf(msg, sizeof(msg), "invalid __bufResize parameters len=%" PRId64 " newCap=%" PRId64, len, new_cap);
        lila_panic(msg);
    }
    uint32_t rc = atomic_load_explicit(&buf->rc, memory_order_acquire);
    if (rc == 1u) {
        size_t es = buf->elem_size;
        if (buf->elem_drop_fn && buf->data && buf->init_flags) {
            for (int64_t i = buf->capacity; i > len; i--) {
                int64_t idx = i - 1;
                if (buf->init_flags[idx]) {
                    buf->init_flags[idx] = 0;
                    buf->elem_drop_fn((void*)((char*)buf->data + (size_t)idx * es));
                }
            }
        }
        uint8_t* new_flags = NULL;
        void* new_data = NULL;
        if (new_cap > 0) {
            new_flags = (uint8_t*)lila_xcalloc((size_t)new_cap, sizeof(uint8_t));
            new_data = lila_xcalloc((size_t)new_cap, es == 0 ? 1 : es);
            if (len > 0 && buf->data && buf->init_flags) {
                memcpy(new_flags, buf->init_flags, (size_t)len);
                memcpy(new_data, buf->data, (size_t)len * es);
            }
        }
        free(buf->init_flags);
        free(buf->data);
        buf->init_flags = new_flags;
        buf->data = new_data;
        buf->capacity = new_cap;
    } else {
        LilaBuffer* copy = lila_buffer_clone(buf, len, new_cap);
        *buf_ptr = copy;
        lila_buffer_release(buf);
    }
}

void lila_buffer_take(LilaBuffer** buf_ptr, int64_t idx, void* out_elem) {
    if (!buf_ptr || !*buf_ptr) lila_panic("null buffer pointer");
    LilaBuffer* cur = *buf_ptr;
    if (idx < 0 || idx >= cur->capacity || !cur->init_flags[idx]) {
        char msg[128];
        snprintf(msg, sizeof(msg), "buffer take index %" PRId64 " out of bounds or uninitialized", idx);
        lila_panic(msg);
    }
    LilaBuffer* buf = lila_buffer_ensure_unique(buf_ptr);
    size_t es = buf->elem_size;
    if (es > 0 && out_elem) {
        memcpy(out_elem, (const char*)buf->data + (size_t)idx * es, es);
    }
    buf->init_flags[idx] = 0;
}

void lila_buffer_shift_right(LilaBuffer** buf_ptr, int64_t from_idx, int64_t len) {
    if (!buf_ptr || !*buf_ptr) lila_panic("null buffer pointer");
    LilaBuffer* cur = *buf_ptr;
    if (from_idx < 0 || len < from_idx || len >= cur->capacity) {
        char msg[128];
        snprintf(msg, sizeof(msg), "buffer shiftRight range %" PRId64 "..%" PRId64 " out of bounds", from_idx, len);
        lila_panic(msg);
    }
    LilaBuffer* buf = lila_buffer_ensure_unique(buf_ptr);
    size_t es = buf->elem_size;
    if (buf->init_flags[len] && buf->elem_drop_fn) {
        buf->init_flags[len] = 0;
        buf->elem_drop_fn((void*)((char*)buf->data + (size_t)len * es));
    }
    if (len > from_idx) {
        size_t count = (size_t)(len - from_idx);
        if (es > 0) {
            memmove(
                (char*)buf->data + (size_t)(from_idx + 1) * es,
                (char*)buf->data + (size_t)from_idx * es,
                count * es
            );
        }
        memmove(buf->init_flags + from_idx + 1, buf->init_flags + from_idx, count);
    }
    buf->init_flags[from_idx] = 0;
}

void lila_buffer_shift_left(LilaBuffer** buf_ptr, int64_t from_idx, int64_t len) {
    if (!buf_ptr || !*buf_ptr) lila_panic("null buffer pointer");
    LilaBuffer* cur = *buf_ptr;
    if (from_idx < 0 || len <= from_idx || len > cur->capacity) {
        char msg[128];
        snprintf(msg, sizeof(msg), "buffer shiftLeft range %" PRId64 "..%" PRId64 " out of bounds", from_idx, len);
        lila_panic(msg);
    }
    LilaBuffer* buf = lila_buffer_ensure_unique(buf_ptr);
    size_t es = buf->elem_size;
    if (buf->init_flags[from_idx] && buf->elem_drop_fn) {
        buf->init_flags[from_idx] = 0;
        buf->elem_drop_fn((void*)((char*)buf->data + (size_t)from_idx * es));
    }
    size_t count = (size_t)(len - from_idx - 1);
    if (count > 0) {
        if (es > 0) {
            memmove(
                (char*)buf->data + (size_t)from_idx * es,
                (char*)buf->data + (size_t)(from_idx + 1) * es,
                count * es
            );
        }
        memmove(buf->init_flags + from_idx, buf->init_flags + from_idx + 1, count);
    }
    buf->init_flags[len - 1] = 0;
}

LilaBuffer** lila_buffer_mut_dup(LilaBuffer** buf_ptr) {
    return buf_ptr;
}

LilaBuffer* lila_move_root_detach(LilaBuffer** storage_ptr, int64_t* len_ptr, int64_t* cap_ptr, LilaBuffer* replacement) {
    if (!storage_ptr || !*storage_ptr) lila_panic("null Array storage");
    if (!replacement) lila_panic("null replacement Array storage");
    LilaBuffer* old = *storage_ptr;
    LilaBuffer* root;
    uint32_t rc = atomic_load_explicit(&old->rc, memory_order_acquire);
    if (rc == LILA_RC_IMMORTAL) {
        if (old->capacity == 0) {
            root = old;
        } else {
            root = lila_buffer_clone(old, old->capacity, old->capacity);
        }
    } else if (rc == 1u) {
        root = old;
    } else {
        root = lila_buffer_clone(old, old->capacity, old->capacity);
        lila_buffer_release(old);
    }
    *storage_ptr = replacement;
    if (len_ptr) *len_ptr = 0;
    if (cap_ptr) *cap_ptr = 0;
    return root;
}

static void lila_move_root_check(const LilaBuffer* buf, int64_t idx) {
    if (!buf || idx < 0 || idx >= buf->capacity || !buf->init_flags || !buf->init_flags[idx]) {
        lila_panic("move root index out of bounds or uninitialized");
    }
}

static void lila_move_root_check_bounds(const LilaBuffer* buf, int64_t idx) {
    if (!buf || idx < 0 || idx >= buf->capacity || !buf->init_flags) {
        lila_panic("move root index out of bounds or uninitialized");
    }
}

void lila_move_root_take(LilaBuffer* buf, int64_t idx, void* out_elem) {
    lila_move_root_check(buf, idx);
    size_t es = buf->elem_size;
    if (es > 0 && out_elem) {
        memcpy(out_elem, (const char*)buf->data + (size_t)idx * es, es);
    }
    buf->init_flags[idx] = 0;
}

void lila_move_root_clear(LilaBuffer* buf, int64_t idx) {
    lila_move_root_check_bounds(buf, idx);
    if (!buf->init_flags[idx]) {
        return;
    }
    buf->init_flags[idx] = 0;
    if (buf->elem_drop_fn) {
        size_t es = buf->elem_size;
        uint8_t dummy = 0;
        void* slot = (es > 0 && buf->data) ? (void*)((char*)buf->data + (size_t)idx * es) : (void*)&dummy;
        buf->elem_drop_fn(slot);
    }
}

const void* lila_move_root_at(LilaBuffer* buf, int64_t idx) {
    lila_move_root_check(buf, idx);
    static const uint8_t dummy = 0;
    size_t es = buf->elem_size;
    if (es == 0 || !buf->data) return (const void*)&dummy;
    return (const void*)((const char*)buf->data + (size_t)idx * es);
}

LilaString* lila_buffer_format_window(
    const LilaBuffer* buf,
    int64_t offset,
    int64_t len,
    LilaString* (*fmt_elem)(const void* elem_ptr)
) {
    int64_t cap = buf ? buf->capacity : 0;
    if (offset < 0 || len < 0 || offset > cap || len > cap - offset) {
        lila_panic("slice active window out of bounds");
    }
    LilaStrBuilder sb;
    lila_sb_init(&sb);
    lila_sb_append_cstr(&sb, "[");
    for (int64_t i = 0; i < len; i++) {
        if (i > 0) lila_sb_append_cstr(&sb, ", ");
        int64_t idx = offset + i;
        if (buf && buf->init_flags && buf->init_flags[idx]) {
            const void* ptr = (const char*)buf->data + (size_t)idx * buf->elem_size;
            lila_sb_append_str_owned(&sb, fmt_elem(ptr));
        } else {
            lila_sb_append_cstr(&sb, "<uninit>");
        }
    }
    lila_sb_append_cstr(&sb, "]");
    return lila_sb_finish(&sb);
}

bool lila_buffer_eq_window(
    const LilaBuffer* a,
    int64_t off_a,
    const LilaBuffer* b,
    int64_t off_b,
    int64_t len,
    bool (*eq_elem)(const void* a_ptr, const void* b_ptr)
) {
    int64_t cap_a = a ? a->capacity : 0;
    int64_t cap_b = b ? b->capacity : 0;
    if (off_a < 0 || off_b < 0 || len < 0) return false;
    if (off_a > cap_a || len > cap_a - off_a) return false;
    if (off_b > cap_b || len > cap_b - off_b) return false;
    for (int64_t i = 0; i < len; i++) {
        int64_t ia = off_a + i;
        int64_t ib = off_b + i;
        uint8_t fa = (a && a->init_flags) ? a->init_flags[ia] : 0;
        uint8_t fb = (b && b->init_flags) ? b->init_flags[ib] : 0;
        if (fa != fb) return false;
        if (fa) {
            const void* pa = (const char*)a->data + (size_t)ia * a->elem_size;
            const void* pb = (const char*)b->data + (size_t)ib * b->elem_size;
            if (!eq_elem(pa, pb)) return false;
        }
    }
    return true;
}

/* ========================================================================= */
/* POSIX Host OS Intrinsics (fs, env, time, random)                          */
/* ========================================================================= */

static LilaFsErrorCode lila_map_errno(int err) {
    switch (err) {
    case ENOENT: return LILA_FS_ERR_NOT_FOUND;
    case EACCES:
    case EPERM: return LILA_FS_ERR_PERMISSION_DENIED;
    case EEXIST: return LILA_FS_ERR_ALREADY_EXISTS;
    case EISDIR: return LILA_FS_ERR_IS_DIRECTORY;
    case ENOTDIR: return LILA_FS_ERR_NOT_DIRECTORY;
    default: return LILA_FS_ERR_IO_FAILURE;
    }
}

static LilaString* lila_fs_err_detail_str(LilaFsErrorCode code, const char* path, int err) {
    if (code == LILA_FS_ERR_IO_FAILURE) {
        return lila_string_from_cstr(strerror(err));
    }
    return lila_string_from_cstr(path ? path : "");
}

static bool lila_stat_path(const char* path, struct stat* out_st) {
    return stat(path, out_st) == 0;
}

bool lila_fs_exists(const LilaString* path) {
    if (!path) return false;
    struct stat st;
    return lila_stat_path(path->data, &st);
}

bool lila_fs_is_file(const LilaString* path) {
    if (!path) return false;
    struct stat st;
    return lila_stat_path(path->data, &st) && !S_ISDIR(st.st_mode);
}

bool lila_fs_is_dir(const LilaString* path) {
    if (!path) return false;
    struct stat st;
    return lila_stat_path(path->data, &st) && S_ISDIR(st.st_mode);
}

static LilaFsVoidRes lila_fs_void_err(LilaFsErrorCode code, const char* path, int err) {
    LilaFsVoidRes r;
    r.ok = false;
    r.err_code = code;
    r.err_detail = lila_fs_err_detail_str(code, path, err);
    return r;
}

LilaFsTextRes lila_fs_read_text(const LilaString* path) {
    LilaFsTextRes res = { false, LILA_FS_ERR_NOT_FOUND, NULL };
    const char* p = path ? path->data : "";
    struct stat st;
    if (stat(p, &st) != 0) {
        int e = errno;
        res.err_code = lila_map_errno(e);
        res.value = lila_fs_err_detail_str(res.err_code, p, e);
        return res;
    }
    if (S_ISDIR(st.st_mode)) {
        res.err_code = LILA_FS_ERR_IS_DIRECTORY;
        res.value = lila_string_from_cstr(p);
        return res;
    }
    int fd = open(p, O_RDONLY);
    if (fd < 0) {
        int e = errno;
        res.err_code = lila_map_errno(e);
        res.value = lila_fs_err_detail_str(res.err_code, p, e);
        return res;
    }
    size_t cap = 4096;
    size_t len = 0;
    char* buf = (char*)lila_xmalloc(cap);
    for (;;) {
        if (len == cap) {
            cap *= 2;
            buf = (char*)lila_xrealloc(buf, cap);
        }
        ssize_t n = read(fd, buf + len, cap - len);
        if (n < 0) {
            if (errno == EINTR) continue;
            int e = errno;
            close(fd);
            free(buf);
            res.err_code = lila_map_errno(e);
            res.value = lila_fs_err_detail_str(res.err_code, p, e);
            return res;
        }
        if (n == 0) break;
        len += (size_t)n;
    }
    close(fd);
    if (!lila_utf8_validate(buf, len)) {
        free(buf);
        res.err_code = LILA_FS_ERR_INVALID_UTF8;
        res.value = lila_string_from_cstr(p);
        return res;
    }
    res.ok = true;
    res.err_code = LILA_FS_ERR_NOT_FOUND;
    res.value = lila_string_from_bytes(buf, (int64_t)len);
    free(buf);
    return res;
}

static LilaFsVoidRes lila_fs_write_all_fd(int fd, const char* data, size_t len, const char* path) {
    size_t written = 0;
    while (written < len) {
        ssize_t n = write(fd, data + written, len - written);
        if (n < 0) {
            if (errno == EINTR) continue;
            int e = errno;
            return lila_fs_void_err(lila_map_errno(e), path, e);
        }
        written += (size_t)n;
    }
    LilaFsVoidRes ok = { true, LILA_FS_ERR_NOT_FOUND, NULL };
    return ok;
}

LilaFsVoidRes lila_fs_write_text(const LilaString* path, const LilaString* contents) {
    const char* p = path ? path->data : "";
    struct stat st;
    if (stat(p, &st) == 0 && S_ISDIR(st.st_mode)) {
        return lila_fs_void_err(LILA_FS_ERR_IS_DIRECTORY, p, EISDIR);
    }
    int fd = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        int e = errno;
        return lila_fs_void_err(lila_map_errno(e), p, e);
    }
    size_t len = (contents && contents->byte_len > 0) ? (size_t)contents->byte_len : 0;
    LilaFsVoidRes res = lila_fs_write_all_fd(fd, contents ? contents->data : "", len, p);
    if (close(fd) != 0 && res.ok) {
        int e = errno;
        res = lila_fs_void_err(lila_map_errno(e), p, e);
    }
    return res;
}

LilaFsVoidRes lila_fs_append_text(const LilaString* path, const LilaString* contents) {
    const char* p = path ? path->data : "";
    struct stat st;
    if (stat(p, &st) == 0 && S_ISDIR(st.st_mode)) {
        return lila_fs_void_err(LILA_FS_ERR_IS_DIRECTORY, p, EISDIR);
    }
    int fd = open(p, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) {
        int e = errno;
        return lila_fs_void_err(lila_map_errno(e), p, e);
    }
    size_t len = (contents && contents->byte_len > 0) ? (size_t)contents->byte_len : 0;
    LilaFsVoidRes res = lila_fs_write_all_fd(fd, contents ? contents->data : "", len, p);
    if (close(fd) != 0 && res.ok) {
        int e = errno;
        res = lila_fs_void_err(lila_map_errno(e), p, e);
    }
    return res;
}

LilaFsVoidRes lila_fs_remove_file(const LilaString* path) {
    const char* p = path ? path->data : "";
    struct stat st;
    if (stat(p, &st) != 0) {
        int e = errno;
        return lila_fs_void_err(lila_map_errno(e), p, e);
    }
    if (S_ISDIR(st.st_mode)) {
        return lila_fs_void_err(LILA_FS_ERR_IS_DIRECTORY, p, EISDIR);
    }
    if (unlink(p) != 0) {
        int e = errno;
        return lila_fs_void_err(lila_map_errno(e), p, e);
    }
    LilaFsVoidRes ok = { true, LILA_FS_ERR_NOT_FOUND, NULL };
    return ok;
}

static LilaFsVoidRes lila_fs_remove_dir_recursive(const char* path) {
    DIR* dir = opendir(path);
    if (!dir) {
        int e = errno;
        return lila_fs_void_err(lila_map_errno(e), path, e);
    }
    struct dirent* ent = NULL;
    while ((ent = readdir(dir)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) {
            continue;
        }
        size_t plen = strlen(path);
        size_t nlen = strlen(ent->d_name);
        char* child = (char*)lila_xmalloc(plen + nlen + 2);
        memcpy(child, path, plen);
        if (plen > 0 && path[plen - 1] != '/') {
            child[plen++] = '/';
        }
        memcpy(child + plen, ent->d_name, nlen + 1);
        struct stat st;
        if (lstat(child, &st) == 0 && S_ISDIR(st.st_mode)) {
            LilaFsVoidRes sub = lila_fs_remove_dir_recursive(child);
            free(child);
            if (!sub.ok) {
                closedir(dir);
                return sub;
            }
        } else {
            if (unlink(child) != 0) {
                int e = errno;
                LilaFsVoidRes err = lila_fs_void_err(lila_map_errno(e), child, e);
                free(child);
                closedir(dir);
                return err;
            }
            free(child);
        }
    }
    closedir(dir);
    if (rmdir(path) != 0) {
        int e = errno;
        return lila_fs_void_err(lila_map_errno(e), path, e);
    }
    LilaFsVoidRes ok = { true, LILA_FS_ERR_NOT_FOUND, NULL };
    return ok;
}

LilaFsVoidRes lila_fs_remove_dir(const LilaString* path) {
    const char* p = path ? path->data : "";
    struct stat st;
    if (stat(p, &st) != 0) {
        int e = errno;
        return lila_fs_void_err(lila_map_errno(e), p, e);
    }
    if (!S_ISDIR(st.st_mode)) {
        return lila_fs_void_err(LILA_FS_ERR_NOT_DIRECTORY, p, ENOTDIR);
    }
    return lila_fs_remove_dir_recursive(p);
}

LilaFsVoidRes lila_fs_create_dir_all(const LilaString* path) {
    const char* p = path ? path->data : "";
    struct stat st;
    if (stat(p, &st) == 0) {
        if (S_ISDIR(st.st_mode)) {
            LilaFsVoidRes ok = { true, LILA_FS_ERR_NOT_FOUND, NULL };
            return ok;
        }
        return lila_fs_void_err(LILA_FS_ERR_NOT_DIRECTORY, p, ENOTDIR);
    }
    size_t len = strlen(p);
    if (len == 0) {
        return lila_fs_void_err(LILA_FS_ERR_IO_FAILURE, p, EINVAL);
    }
    char* tmp = (char*)lila_xmalloc(len + 1);
    memcpy(tmp, p, len + 1);
    for (size_t i = 1; i <= len; i++) {
        if (tmp[i] == '/' || tmp[i] == '\0') {
            char saved = tmp[i];
            tmp[i] = '\0';
            if (tmp[0] != '\0' && mkdir(tmp, 0755) != 0) {
                int e = errno;
                if (e != EEXIST) {
                    LilaFsVoidRes err = lila_fs_void_err(lila_map_errno(e), tmp, e);
                    free(tmp);
                    return err;
                }
                struct stat cst;
                if (stat(tmp, &cst) != 0 || !S_ISDIR(cst.st_mode)) {
                    LilaFsVoidRes err = lila_fs_void_err(LILA_FS_ERR_NOT_DIRECTORY, tmp, ENOTDIR);
                    free(tmp);
                    return err;
                }
            }
            tmp[i] = saved;
        }
    }
    free(tmp);
    LilaFsVoidRes ok = { true, LILA_FS_ERR_NOT_FOUND, NULL };
    return ok;
}

static void lila_str_elem_retain(void* ptr) {
    LilaString** sp = (LilaString**)ptr;
    if (*sp) lila_string_retain(*sp);
}

static void lila_str_elem_drop(void* ptr) {
    LilaString** sp = (LilaString**)ptr;
    if (*sp) {
        lila_string_release(*sp);
        *sp = NULL;
    }
}

static int lila_qsort_str_cmp(const void* a, const void* b) {
    const LilaString* sa = *(const LilaString* const*)a;
    const LilaString* sb = *(const LilaString* const*)b;
    int64_t c = lila_string_cmp(sa, sb);
    return (c < 0) ? -1 : ((c > 0) ? 1 : 0);
}

LilaFsListRes lila_fs_list_dir(const LilaString* path) {
    LilaFsListRes res = { false, LILA_FS_ERR_NOT_FOUND, NULL, NULL };
    const char* p = path ? path->data : "";
    struct stat st;
    if (stat(p, &st) != 0) {
        int e = errno;
        res.err_code = lila_map_errno(e);
        res.err_detail = lila_fs_err_detail_str(res.err_code, p, e);
        return res;
    }
    if (!S_ISDIR(st.st_mode)) {
        res.err_code = LILA_FS_ERR_NOT_DIRECTORY;
        res.err_detail = lila_string_from_cstr(p);
        return res;
    }
    DIR* dir = opendir(p);
    if (!dir) {
        int e = errno;
        res.err_code = lila_map_errno(e);
        res.err_detail = lila_fs_err_detail_str(res.err_code, p, e);
        return res;
    }
    size_t count = 0, cap = 16;
    LilaString** items = (LilaString**)lila_xmalloc(cap * sizeof(LilaString*));
    struct dirent* ent = NULL;
    while ((ent = readdir(dir)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) {
            continue;
        }
        if (count == cap) {
            cap *= 2;
            items = (LilaString**)lila_xrealloc(items, cap * sizeof(LilaString*));
        }
        items[count++] = lila_string_from_cstr(ent->d_name);
    }
    closedir(dir);
    if (count > 1) {
        qsort(items, count, sizeof(LilaString*), lila_qsort_str_cmp);
    }
    LilaBuffer* buf = lila_buffer_alloc(
        (int64_t)count, sizeof(LilaString*), lila_str_elem_retain, lila_str_elem_drop, NULL
    );
    for (size_t i = 0; i < count; i++) {
        ((LilaString**)buf->data)[i] = items[i];
        buf->init_flags[i] = 1;
    }
    free(items);
    res.ok = true;
    res.entries = buf;
    return res;
}

/* Environment */

static bool lila_valid_env_name(const LilaString* name) {
    if (!name || name->byte_len <= 0) return false;
    return memchr(name->data, '=', (size_t)name->byte_len) == NULL;
}

LilaString* lila_env_get(const LilaString* name) {
    if (!lila_valid_env_name(name)) return NULL;
    pthread_mutex_lock(&g_lila_env_lock);
    const char* val = getenv(name->data);
    LilaString* out = val ? lila_string_from_cstr(val) : NULL;
    pthread_mutex_unlock(&g_lila_env_lock);
    return out;
}

bool lila_env_set(const LilaString* name, const LilaString* value) {
    if (!lila_valid_env_name(name)) return false;
    pthread_mutex_lock(&g_lila_env_lock);
    int rc = setenv(name->data, value ? value->data : "", 1);
    pthread_mutex_unlock(&g_lila_env_lock);
    return rc == 0;
}

bool lila_env_unset(const LilaString* name) {
    if (!lila_valid_env_name(name)) return false;
    pthread_mutex_lock(&g_lila_env_lock);
    int rc = unsetenv(name->data);
    pthread_mutex_unlock(&g_lila_env_lock);
    return rc == 0;
}

LilaBuffer* lila_env_args(void) {
    int count = (g_lila_argc > 1) ? (g_lila_argc - 1) : 0;
    LilaBuffer* buf = lila_buffer_alloc(
        (int64_t)count, sizeof(LilaString*), lila_str_elem_retain, lila_str_elem_drop, NULL
    );
    for (int i = 0; i < count; i++) {
        ((LilaString**)buf->data)[i] = lila_string_from_cstr(g_lila_argv[i + 1]);
        buf->init_flags[i] = 1;
    }
    return buf;
}

LilaString* lila_env_cwd(void) {
    pthread_mutex_lock(&g_lila_env_lock);
    size_t cap = 512;
    char* buf = (char*)lila_xmalloc(cap);
    while (getcwd(buf, cap) == NULL) {
        if (errno == ERANGE) {
            cap *= 2;
            buf = (char*)lila_xrealloc(buf, cap);
            continue;
        }
        pthread_mutex_unlock(&g_lila_env_lock);
        free(buf);
        return lila_string_from_cstr("");
    }
    pthread_mutex_unlock(&g_lila_env_lock);
    LilaString* out = lila_string_from_cstr(buf);
    free(buf);
    return out;
}

LilaFsVoidRes lila_env_set_cwd(const LilaString* path) {
    const char* p = path ? path->data : "";
    pthread_mutex_lock(&g_lila_env_lock);
    int rc = chdir(p);
    int e = errno;
    pthread_mutex_unlock(&g_lila_env_lock);
    if (rc == 0) {
        LilaFsVoidRes ok = { true, LILA_FS_ERR_NOT_FOUND, NULL };
        return ok;
    }
    char msg[512];
    snprintf(msg, sizeof(msg), "failed to change directory to '%s': %s", p, strerror(e));
    LilaFsVoidRes err = { false, LILA_FS_ERR_IO_FAILURE, lila_string_from_cstr(msg) };
    return err;
}

/* Time & Random */

int64_t lila_time_now_unix_nanos(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (int64_t)((uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec);
}

int64_t lila_time_monotonic_nanos(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)((uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec);
}

void lila_time_sleep_millis(int64_t ms) {
    if (ms < 0) {
        char msg[96];
        snprintf(msg, sizeof(msg), "sleep duration cannot be negative (%" PRId64 " ms)", ms);
        lila_panic(msg);
    }
    if (ms == 0) return;
    struct timespec req;
    req.tv_sec = (time_t)(ms / 1000);
    req.tv_nsec = (long)((ms % 1000) * 1000000LL);
    struct timespec rem;
    while (nanosleep(&req, &rem) == -1 && errno == EINTR) {
        req = rem;
    }
}

uint64_t lila_rand_u64(void) {
    uint64_t out = 0;
    int fd = open("/dev/urandom", O_RDONLY);
    if (fd >= 0) {
        uint8_t* dst = (uint8_t*)&out;
        size_t got = 0;
        while (got < sizeof(out)) {
            ssize_t n = read(fd, dst + got, sizeof(out) - got);
            if (n <= 0) {
                if (n < 0 && errno == EINTR) continue;
                break;
            }
            got += (size_t)n;
        }
        close(fd);
        if (got == sizeof(out)) return out;
    }
    uint64_t seed = (uint64_t)lila_time_monotonic_nanos()
                  ^ ((uint64_t)lila_time_now_unix_nanos() * 0x9E3779B97F4A7C15ULL)
                  ^ ((uint64_t)getpid() << 32);
    return lila_rng_mix(seed);
}

/* ========================================================================= */
/* Concurrency Runtime: Synchronized Objects                                 */
/* ========================================================================= */

void lila_sync_init_header(
    LilaSyncHeader* hdr,
    void (*drop_fn)(void* self),
    void (*trace_fn)(void* self, LilaRegion* target, uint64_t epoch)
) {
    atomic_init(&hdr->rc, 1u);
    pthread_mutexattr_t attr;
    pthread_mutexattr_init(&attr);
    pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&hdr->monitor, &attr);
    pthread_mutexattr_destroy(&attr);
    pthread_mutex_init(&hdr->fields_lock, NULL);
    hdr->drop_fn = drop_fn;
    hdr->trace_fn = trace_fn;
}

void* lila_sync_retain(void* sync_obj) {
    if (!sync_obj) return NULL;
    LilaSyncHeader* hdr = (LilaSyncHeader*)sync_obj;
    atomic_fetch_add_explicit(&hdr->rc, 1u, memory_order_relaxed);
    return sync_obj;
}

void lila_sync_release(void* sync_obj) {
    if (!sync_obj) return;
    LilaSyncHeader* hdr = (LilaSyncHeader*)sync_obj;
    if (atomic_fetch_sub_explicit(&hdr->rc, 1u, memory_order_acq_rel) == 1u) {
        if (hdr->drop_fn) {
            hdr->drop_fn(sync_obj);
        }
        pthread_mutex_destroy(&hdr->fields_lock);
        pthread_mutex_destroy(&hdr->monitor);
        free(sync_obj);
    }
}

void lila_monitor_enter(void* sync_obj) {
    if (!sync_obj) lila_panic("null synchronized object in lockMonitor");
    LilaSyncHeader* hdr = (LilaSyncHeader*)sync_obj;
    pthread_mutex_lock(&hdr->monitor);
}

void lila_monitor_exit(void* sync_obj) {
    if (!sync_obj) lila_panic("null synchronized object in unlockMonitor");
    LilaSyncHeader* hdr = (LilaSyncHeader*)sync_obj;
    pthread_mutex_unlock(&hdr->monitor);
}

void lila_sync_fields_lock(void* sync_obj) {
    if (!sync_obj) lila_panic("null synchronized object");
    LilaSyncHeader* hdr = (LilaSyncHeader*)sync_obj;
    pthread_mutex_lock(&hdr->fields_lock);
}

void lila_sync_fields_unlock(void* sync_obj) {
    if (!sync_obj) lila_panic("null synchronized object");
    LilaSyncHeader* hdr = (LilaSyncHeader*)sync_obj;
    pthread_mutex_unlock(&hdr->fields_lock);
}

/* ========================================================================= */
/* Concurrency Runtime: Invocations & Threads                                */
/* ========================================================================= */

LilaInvocation* lila_invocation_create(
    void* payload,
    void (*run_fn)(void* payload, void* out_result),
    void (*drop_unconsumed_fn)(void* payload),
    void (*drop_result_fn)(void* result_ptr),
    size_t result_size
) {
    LilaInvocation* inv = (LilaInvocation*)lila_xcalloc(1, sizeof(LilaInvocation));
    pthread_mutex_init(&inv->lock, NULL);
    inv->consumed = false;
    inv->payload = payload;
    inv->run_fn = run_fn;
    inv->drop_unconsumed_fn = drop_unconsumed_fn;
    inv->drop_result_fn = drop_result_fn;
    inv->result_size = result_size;
    return inv;
}

static void lila_invocation_consume_locked(
    LilaInvocation* inv,
    void** out_payload,
    void (**out_run_fn)(void*, void*),
    void (**out_drop_result_fn)(void*),
    size_t* out_result_size
) {
    if (!inv) lila_panic("null invocation");
    pthread_mutex_lock(&inv->lock);
    if (inv->consumed) {
        pthread_mutex_unlock(&inv->lock);
        lila_panic("invocation has already been consumed");
    }
    inv->consumed = true;
    *out_payload = inv->payload;
    *out_run_fn = inv->run_fn;
    *out_drop_result_fn = inv->drop_result_fn;
    *out_result_size = inv->result_size;
    inv->payload = NULL;
    pthread_mutex_unlock(&inv->lock);
}

void lila_invocation_execute(LilaInvocation* inv, void* out_result) {
    void* payload = NULL;
    void (*run_fn)(void*, void*) = NULL;
    void (*drop_res)(void*) = NULL;
    size_t res_size = 0;
    lila_invocation_consume_locked(inv, &payload, &run_fn, &drop_res, &res_size);
    (void)drop_res;
    (void)res_size;
    run_fn(payload, out_result);
}

void lila_invocation_drop(LilaInvocation* inv) {
    if (!inv) return;
    pthread_mutex_lock(&inv->lock);
    bool was_consumed = inv->consumed;
    void* payload = inv->payload;
    void (*drop_unconsumed)(void*) = inv->drop_unconsumed_fn;
    inv->consumed = true;
    inv->payload = NULL;
    pthread_mutex_unlock(&inv->lock);
    if (!was_consumed && payload && drop_unconsumed) {
        drop_unconsumed(payload);
    }
    pthread_mutex_destroy(&inv->lock);
    free(inv);
}

struct LilaThreadHandle {
    pthread_t thread;
    pthread_mutex_t lock;
    bool done;
    bool joined;
    bool detached;
    void* payload;
    void (*run_fn)(void* payload, void* out_result);
    void (*drop_result_fn)(void* result_ptr);
    void* result_buf;
    size_t result_size;
};

static void* lila_thread_entry(void* arg) {
    LilaThreadHandle* h = (LilaThreadHandle*)arg;
    h->run_fn(h->payload, h->result_buf);
    h->payload = NULL;

    pthread_mutex_lock(&h->lock);
    h->done = true;
    bool should_cleanup = h->detached;
    pthread_mutex_unlock(&h->lock);

    if (should_cleanup) {
        if (h->drop_result_fn && h->result_buf) {
            h->drop_result_fn(h->result_buf);
        }
        free(h->result_buf);
        pthread_mutex_destroy(&h->lock);
        free(h);
    }
    return NULL;
}

LilaThreadHandle* lila_thread_spawn(LilaInvocation* inv) {
    void* payload = NULL;
    void (*run_fn)(void*, void*) = NULL;
    void (*drop_res)(void*) = NULL;
    size_t res_size = 0;
    lila_invocation_consume_locked(inv, &payload, &run_fn, &drop_res, &res_size);

    LilaThreadHandle* h = (LilaThreadHandle*)lila_xcalloc(1, sizeof(LilaThreadHandle));
    pthread_mutex_init(&h->lock, NULL);
    h->payload = payload;
    h->run_fn = run_fn;
    h->drop_result_fn = drop_res;
    h->result_size = res_size;
    h->result_buf = lila_xcalloc(1, res_size == 0 ? 1 : res_size);

    if (pthread_create(&h->thread, NULL, lila_thread_entry, h) != 0) {
        free(h->result_buf);
        pthread_mutex_destroy(&h->lock);
        free(h);
        lila_panic("failed to spawn OS thread");
    }
    return h;
}

LilaThreadHandle* lila_thread_spawn_task(
    void* payload,
    void (*run_fn)(void* payload, void* out_result),
    void (*drop_unconsumed_fn)(void* payload),
    void (*drop_result_fn)(void* result_ptr),
    size_t result_size
) {
    LilaThreadHandle* h = (LilaThreadHandle*)lila_xcalloc(1, sizeof(LilaThreadHandle));
    pthread_mutex_init(&h->lock, NULL);
    h->payload = payload;
    h->run_fn = run_fn;
    h->drop_result_fn = drop_result_fn;
    h->result_size = result_size;
    h->result_buf = lila_xcalloc(1, result_size == 0 ? 1 : result_size);

    if (pthread_create(&h->thread, NULL, lila_thread_entry, h) != 0) {
        if (drop_unconsumed_fn) drop_unconsumed_fn(payload);
        free(h->result_buf);
        pthread_mutex_destroy(&h->lock);
        free(h);
        lila_panic("failed to spawn OS thread");
    }
    return h;
}

void lila_thread_join(LilaThreadHandle* handle, void* out_result) {
    if (!handle) lila_panic("null thread handle in join");
    pthread_mutex_lock(&handle->lock);
    if (handle->joined || handle->detached) {
        pthread_mutex_unlock(&handle->lock);
        lila_panic("thread handle already joined or detached");
    }
    handle->joined = true;
    pthread_mutex_unlock(&handle->lock);

    if (pthread_join(handle->thread, NULL) != 0) {
        lila_panic("pthread_join failed");
    }
    if (out_result && handle->result_size > 0 && handle->result_buf) {
        memcpy(out_result, handle->result_buf, handle->result_size);
    }
    free(handle->result_buf);
    pthread_mutex_destroy(&handle->lock);
    free(handle);
}

void lila_thread_handle_drop(LilaThreadHandle* handle) {
    if (!handle) return;
    pthread_mutex_lock(&handle->lock);
    if (handle->joined || handle->detached) {
        pthread_mutex_unlock(&handle->lock);
        return;
    }
    handle->detached = true;
    bool already_done = handle->done;
    pthread_mutex_unlock(&handle->lock);

    if (already_done) {
        pthread_join(handle->thread, NULL);
        if (handle->drop_result_fn && handle->result_buf) {
            handle->drop_result_fn(handle->result_buf);
        }
        free(handle->result_buf);
        pthread_mutex_destroy(&handle->lock);
        free(handle);
    } else {
        pthread_detach(handle->thread);
    }
}

/* ========================================================================= */
/* Concurrency Runtime: Channels (OneShot, SPSC, MPSC)                       */
/* ========================================================================= */

typedef enum {
    LILA_CHAN_ROLE_SENDER = 0,
    LILA_CHAN_ROLE_RECEIVER = 1
} LilaChanRole;

typedef enum {
    LILA_ONESHOT_EMPTY = 0,
    LILA_ONESHOT_FULL = 1,
    LILA_ONESHOT_SPENT = 2,
    LILA_ONESHOT_CLOSED = 3
} LilaOneShotPhase;

typedef struct LilaChanSendWaiter {
    struct LilaChanSendWaiter* next;
    pthread_cond_t cond;
    bool resolved;
    LilaChanSendStatus outcome;
    uint8_t* payload; /* points to caller's elem_size buffer while parked */
} LilaChanSendWaiter;

typedef struct LilaChanRecvWaiter {
    struct LilaChanRecvWaiter* next;
    pthread_cond_t cond;
    bool resolved;
    bool aborted;
    bool enqueued;
    LilaChanRecvStatus outcome;
    uint8_t* out_elem; /* points to caller's elem_size buffer while parked */
} LilaChanRecvWaiter;

typedef struct LilaChannelState {
    _Atomic uint32_t rc;
    pthread_mutex_t lock;
    LilaChanFamily family;
    int64_t capacity;
    size_t elem_size;
    void (*drop_elem_fn)(void* elem_ptr);

    int64_t sender_count;
    int64_t receiver_count;
    bool sender_closed;
    bool receiver_closed;
    bool aborted;
    LilaPipeControl* on_last_receiver_drop;

    /* Bounded ring buffer (capacity > 0). */
    uint8_t* ring;
    int64_t head;
    int64_t buffered_count;

    /* OneShot state. */
    LilaOneShotPhase oneshot_phase;
    uint8_t* oneshot_buf;

    /* FIFO waiter queues. */
    LilaChanSendWaiter* send_head;
    LilaChanSendWaiter* send_tail;
    LilaChanRecvWaiter* recv_head;
    LilaChanRecvWaiter* recv_tail;
} LilaChannelState;

struct LilaChannelEndpoint {
    _Atomic uint32_t rc;
    LilaChanFamily family;
    LilaChanRole role;
    bool is_alive; /* guarded by state->lock */
    LilaChannelState* state;
};

static void lila_channel_state_retain(LilaChannelState* st) {
    atomic_fetch_add_explicit(&st->rc, 1u, memory_order_relaxed);
}

static void lila_channel_state_release(LilaChannelState* st) {
    if (!st) return;
    if (atomic_fetch_sub_explicit(&st->rc, 1u, memory_order_acq_rel) == 1u) {
        if (st->drop_elem_fn) {
            if (st->family == LILA_CHAN_FAMILY_ONESHOT) {
                if (st->oneshot_phase == LILA_ONESHOT_FULL && st->oneshot_buf) {
                    st->drop_elem_fn(st->oneshot_buf);
                }
            } else {
                uint8_t dummy = 0;
                while (st->buffered_count > 0) {
                    void* slot = (st->elem_size > 0 && st->ring)
                        ? (void*)(st->ring + (size_t)st->head * st->elem_size)
                        : (void*)&dummy;
                    st->drop_elem_fn(slot);
                    st->head = (st->head + 1) % st->capacity;
                    st->buffered_count--;
                }
            }
        }
        free(st->ring);
        free(st->oneshot_buf);
        if (st->on_last_receiver_drop) {
            lila_pipe_control_release(st->on_last_receiver_drop);
            st->on_last_receiver_drop = NULL;
        }
        pthread_mutex_destroy(&st->lock);
        free(st);
    }
}

static void lila_chan_copy_elem(size_t elem_size, void* dst, const void* src) {
    if (elem_size > 0 && dst && src) {
        memcpy(dst, src, elem_size);
    }
}

static void lila_chan_push_ring(LilaChannelState* st, const void* src) {
    int64_t idx = (st->head + st->buffered_count) % st->capacity;
    if (st->elem_size > 0 && st->ring) {
        lila_chan_copy_elem(st->elem_size, st->ring + (size_t)idx * st->elem_size, src);
    }
    st->buffered_count++;
}

static void lila_chan_pop_ring(LilaChannelState* st, void* dst) {
    if (st->elem_size > 0 && st->ring) {
        lila_chan_copy_elem(st->elem_size, dst, st->ring + (size_t)st->head * st->elem_size);
    }
    st->head = (st->head + 1) % st->capacity;
    st->buffered_count--;
}

static void lila_chan_enqueue_sender(LilaChannelState* st, LilaChanSendWaiter* w) {
    w->next = NULL;
    if (st->send_tail) {
        st->send_tail->next = w;
    } else {
        st->send_head = w;
    }
    st->send_tail = w;
}

static LilaChanSendWaiter* lila_chan_dequeue_sender(LilaChannelState* st) {
    LilaChanSendWaiter* w = st->send_head;
    if (!w) return NULL;
    st->send_head = w->next;
    if (!st->send_head) st->send_tail = NULL;
    w->next = NULL;
    return w;
}

static void lila_chan_enqueue_receiver(LilaChannelState* st, LilaChanRecvWaiter* w) {
    w->next = NULL;
    if (st->recv_tail) {
        st->recv_tail->next = w;
    } else {
        st->recv_head = w;
    }
    st->recv_tail = w;
}

static LilaChanRecvWaiter* lila_chan_dequeue_receiver(LilaChannelState* st) {
    LilaChanRecvWaiter* w = st->recv_head;
    if (!w) return NULL;
    st->recv_head = w->next;
    if (!st->recv_head) st->recv_tail = NULL;
    w->next = NULL;
    return w;
}

static LilaChannelEndpoint* lila_chan_new_endpoint(LilaChannelState* st, LilaChanRole role) {
    LilaChannelEndpoint* ep = (LilaChannelEndpoint*)lila_xcalloc(1, sizeof(LilaChannelEndpoint));
    atomic_init(&ep->rc, 1u);
    ep->family = st->family;
    ep->role = role;
    ep->is_alive = true;
    ep->state = st;
    lila_channel_state_retain(st);
    if (role == LILA_CHAN_ROLE_SENDER) {
        st->sender_count++;
    } else {
        st->receiver_count++;
    }
    return ep;
}

LilaChannelPair lila_channel_create_pair(
    LilaChanFamily family,
    int64_t capacity,
    size_t elem_size,
    void (*drop_elem_fn)(void* elem_ptr)
) {
    if (capacity < 0) {
        char msg[96];
        snprintf(msg, sizeof(msg), "channel capacity must be non-negative, found %" PRId64, capacity);
        lila_panic(msg);
    }
    LilaChannelState* st = (LilaChannelState*)lila_xcalloc(1, sizeof(LilaChannelState));
    atomic_init(&st->rc, 1u);
    pthread_mutex_init(&st->lock, NULL);
    st->family = family;
    st->capacity = capacity;
    st->elem_size = elem_size;
    st->drop_elem_fn = drop_elem_fn;
    if (family == LILA_CHAN_FAMILY_ONESHOT) {
        st->oneshot_buf = (uint8_t*)lila_xcalloc(1, elem_size == 0 ? 1 : elem_size);
    } else if (capacity > 0 && elem_size > 0) {
        st->ring = (uint8_t*)lila_xcalloc((size_t)capacity, elem_size);
    }
    LilaChannelPair pair;
    pair.sender = lila_chan_new_endpoint(st, LILA_CHAN_ROLE_SENDER);
    pair.receiver = lila_chan_new_endpoint(st, LILA_CHAN_ROLE_RECEIVER);
    lila_channel_state_release(st); /* ownership held by the two endpoints */
    return pair;
}

LilaChannelEndpoint* lila_channel_endpoint_retain(LilaChannelEndpoint* ep) {
    if (!ep) return NULL;
    atomic_fetch_add_explicit(&ep->rc, 1u, memory_order_relaxed);
    return ep;
}

void lila_channel_endpoint_release(LilaChannelEndpoint* ep) {
    if (!ep) return;
    if (atomic_fetch_sub_explicit(&ep->rc, 1u, memory_order_acq_rel) == 1u) {
        LilaChannelState* st = ep->state;
        free(ep);
        lila_channel_state_release(st);
    }
}

LilaChannelEndpoint* lila_channel_mpsc_clone_sender(LilaChannelEndpoint* ep) {
    if (!ep || !ep->state) lila_panic("cannot clone null channel sender endpoint");
    LilaChannelState* st = ep->state;
    pthread_mutex_lock(&st->lock);
    if (ep->family != LILA_CHAN_FAMILY_MPSC || ep->role != LILA_CHAN_ROLE_SENDER || !ep->is_alive) {
        pthread_mutex_unlock(&st->lock);
        lila_panic("cannot clone a closed or non-MPSC sender endpoint");
    }
    LilaChannelEndpoint* cloned = lila_chan_new_endpoint(st, LILA_CHAN_ROLE_SENDER);
    pthread_mutex_unlock(&st->lock);
    return cloned;
}

LilaChannelEndpoint* lila_channel_mpmc_clone_sender(LilaChannelEndpoint* ep) {
    if (!ep || !ep->state) lila_panic("cannot clone null channel sender endpoint");
    LilaChannelState* st = ep->state;
    pthread_mutex_lock(&st->lock);
    if (ep->family != LILA_CHAN_FAMILY_MPMC || ep->role != LILA_CHAN_ROLE_SENDER || !ep->is_alive) {
        pthread_mutex_unlock(&st->lock);
        lila_panic("cannot clone a closed or non-MPMC sender endpoint");
    }
    LilaChannelEndpoint* cloned = lila_chan_new_endpoint(st, LILA_CHAN_ROLE_SENDER);
    pthread_mutex_unlock(&st->lock);
    return cloned;
}

LilaChannelEndpoint* lila_channel_mpmc_clone_receiver(LilaChannelEndpoint* ep) {
    if (!ep || !ep->state) lila_panic("cannot clone null channel receiver endpoint");
    LilaChannelState* st = ep->state;
    pthread_mutex_lock(&st->lock);
    if (ep->family != LILA_CHAN_FAMILY_MPMC || ep->role != LILA_CHAN_ROLE_RECEIVER || !ep->is_alive) {
        pthread_mutex_unlock(&st->lock);
        lila_panic("cannot clone a closed or non-MPMC receiver endpoint");
    }
    LilaChannelEndpoint* cloned = lila_chan_new_endpoint(st, LILA_CHAN_ROLE_RECEIVER);
    pthread_mutex_unlock(&st->lock);
    return cloned;
}

LilaChanSendStatus lila_channel_oneshot_send(LilaChannelEndpoint* ep, const void* elem_ptr) {
    if (!ep || !ep->state) lila_panic("invalid one-shot sender endpoint");
    LilaChannelState* st = ep->state;
    pthread_mutex_lock(&st->lock);
    if (st->family != LILA_CHAN_FAMILY_ONESHOT || ep->role != LILA_CHAN_ROLE_SENDER || !ep->is_alive) {
        pthread_mutex_unlock(&st->lock);
        lila_panic("invalid one-shot sender endpoint");
    }
    if (st->receiver_closed || st->oneshot_phase != LILA_ONESHOT_EMPTY) {
        pthread_mutex_unlock(&st->lock);
        return LILA_CHAN_SEND_DISCONNECTED;
    }
    LilaChanRecvWaiter* rx = lila_chan_dequeue_receiver(st);
    if (rx) {
        st->oneshot_phase = LILA_ONESHOT_SPENT;
        lila_chan_copy_elem(st->elem_size, rx->out_elem, elem_ptr);
        rx->outcome = LILA_CHAN_RECV_VALUE;
        rx->resolved = true;
        pthread_cond_signal(&rx->cond);
    } else {
        st->oneshot_phase = LILA_ONESHOT_FULL;
        lila_chan_copy_elem(st->elem_size, st->oneshot_buf, elem_ptr);
    }
    pthread_mutex_unlock(&st->lock);
    return LILA_CHAN_SEND_SENT;
}

LilaChanSendStatus lila_channel_send(LilaChannelEndpoint* ep, const void* elem_ptr) {
    if (!ep || !ep->state) lila_panic("invalid channel sender endpoint");
    LilaChannelState* st = ep->state;
    pthread_mutex_lock(&st->lock);
    if (st->family == LILA_CHAN_FAMILY_ONESHOT || ep->role != LILA_CHAN_ROLE_SENDER || !ep->is_alive) {
        pthread_mutex_unlock(&st->lock);
        lila_panic("invalid or closed channel sender endpoint");
    }
    if (st->receiver_closed || st->aborted) {
        pthread_mutex_unlock(&st->lock);
        return LILA_CHAN_SEND_DISCONNECTED;
    }
    if (st->capacity == 0) {
        LilaChanRecvWaiter* rx = lila_chan_dequeue_receiver(st);
        if (rx) {
            lila_chan_copy_elem(st->elem_size, rx->out_elem, elem_ptr);
            rx->outcome = LILA_CHAN_RECV_VALUE;
            rx->resolved = true;
            pthread_cond_signal(&rx->cond);
            pthread_mutex_unlock(&st->lock);
            return LILA_CHAN_SEND_SENT;
        }
    } else if (st->buffered_count < st->capacity) {
        LilaChanRecvWaiter* rx = lila_chan_dequeue_receiver(st);
        if (rx) {
            lila_chan_copy_elem(st->elem_size, rx->out_elem, elem_ptr);
            rx->outcome = LILA_CHAN_RECV_VALUE;
            rx->resolved = true;
            pthread_cond_signal(&rx->cond);
        } else {
            lila_chan_push_ring(st, elem_ptr);
        }
        pthread_mutex_unlock(&st->lock);
        return LILA_CHAN_SEND_SENT;
    }

    /* Park until a receiver takes our payload or disconnects. */
    LilaChanSendWaiter w;
    w.next = NULL;
    pthread_cond_init(&w.cond, NULL);
    w.resolved = false;
    w.outcome = LILA_CHAN_SEND_DISCONNECTED;
    w.payload = (uint8_t*)elem_ptr;
    lila_chan_enqueue_sender(st, &w);
    while (!w.resolved) {
        pthread_cond_wait(&w.cond, &st->lock);
    }
    LilaChanSendStatus out = w.outcome;
    pthread_mutex_unlock(&st->lock);
    pthread_cond_destroy(&w.cond);
    return out;
}

LilaChanTrySendStatus lila_channel_try_send(LilaChannelEndpoint* ep, const void* elem_ptr) {
    if (!ep || !ep->state) lila_panic("invalid channel sender endpoint");
    LilaChannelState* st = ep->state;
    pthread_mutex_lock(&st->lock);
    if (st->family == LILA_CHAN_FAMILY_ONESHOT || ep->role != LILA_CHAN_ROLE_SENDER) {
        pthread_mutex_unlock(&st->lock);
        lila_panic("invalid channel sender endpoint");
    }
    if (st->receiver_closed || st->aborted) {
        pthread_mutex_unlock(&st->lock);
        return LILA_CHAN_TRYSEND_DISCONNECTED;
    }
    if (st->capacity == 0) {
        LilaChanRecvWaiter* rx = lila_chan_dequeue_receiver(st);
        if (rx) {
            lila_chan_copy_elem(st->elem_size, rx->out_elem, elem_ptr);
            rx->outcome = LILA_CHAN_RECV_VALUE;
            rx->resolved = true;
            pthread_cond_signal(&rx->cond);
            pthread_mutex_unlock(&st->lock);
            return LILA_CHAN_TRYSEND_SENT;
        }
        pthread_mutex_unlock(&st->lock);
        return LILA_CHAN_TRYSEND_FULL;
    }
    if (st->buffered_count < st->capacity) {
        LilaChanRecvWaiter* rx = lila_chan_dequeue_receiver(st);
        if (rx) {
            lila_chan_copy_elem(st->elem_size, rx->out_elem, elem_ptr);
            rx->outcome = LILA_CHAN_RECV_VALUE;
            rx->resolved = true;
            pthread_cond_signal(&rx->cond);
        } else {
            lila_chan_push_ring(st, elem_ptr);
        }
        pthread_mutex_unlock(&st->lock);
        return LILA_CHAN_TRYSEND_SENT;
    }
    pthread_mutex_unlock(&st->lock);
    return LILA_CHAN_TRYSEND_FULL;
}

static void lila_chan_admit_waiting_sender_locked(LilaChannelState* st) {
    LilaChanSendWaiter* tx = lila_chan_dequeue_sender(st);
    if (!tx) return;
    lila_chan_push_ring(st, tx->payload);
    tx->outcome = LILA_CHAN_SEND_SENT;
    tx->resolved = true;
    pthread_cond_signal(&tx->cond);
}

LilaChanRecvStatus lila_channel_recv(LilaChannelEndpoint* ep, void* out_elem) {
    if (!ep || !ep->state) lila_panic("invalid channel receiver endpoint");
    LilaChannelState* st = ep->state;
    pthread_mutex_lock(&st->lock);
    if (ep->role != LILA_CHAN_ROLE_RECEIVER || !ep->is_alive) {
        pthread_mutex_unlock(&st->lock);
        lila_panic("invalid or closed channel receiver endpoint");
    }
    if (st->aborted) {
        pthread_mutex_unlock(&st->lock);
        return LILA_CHAN_RECV_CLOSED;
    }
    if (st->family == LILA_CHAN_FAMILY_ONESHOT) {
        if (st->oneshot_phase == LILA_ONESHOT_FULL) {
            st->oneshot_phase = LILA_ONESHOT_SPENT;
            lila_chan_copy_elem(st->elem_size, out_elem, st->oneshot_buf);
            pthread_mutex_unlock(&st->lock);
            return LILA_CHAN_RECV_VALUE;
        }
        if (st->oneshot_phase == LILA_ONESHOT_SPENT || st->oneshot_phase == LILA_ONESHOT_CLOSED) {
            pthread_mutex_unlock(&st->lock);
            return LILA_CHAN_RECV_CLOSED;
        }
    } else if (st->capacity == 0) {
        LilaChanSendWaiter* tx = lila_chan_dequeue_sender(st);
        if (tx) {
            lila_chan_copy_elem(st->elem_size, out_elem, tx->payload);
            tx->outcome = LILA_CHAN_SEND_SENT;
            tx->resolved = true;
            pthread_cond_signal(&tx->cond);
            pthread_mutex_unlock(&st->lock);
            return LILA_CHAN_RECV_VALUE;
        }
        if (st->sender_closed) {
            pthread_mutex_unlock(&st->lock);
            return LILA_CHAN_RECV_CLOSED;
        }
    } else if (st->buffered_count > 0) {
        lila_chan_pop_ring(st, out_elem);
        lila_chan_admit_waiting_sender_locked(st);
        pthread_mutex_unlock(&st->lock);
        return LILA_CHAN_RECV_VALUE;
    } else if (st->sender_closed) {
        pthread_mutex_unlock(&st->lock);
        return LILA_CHAN_RECV_CLOSED;
    }

    LilaChanRecvWaiter w;
    w.next = NULL;
    pthread_cond_init(&w.cond, NULL);
    w.resolved = false;
    w.aborted = false;
    w.enqueued = true;
    w.outcome = LILA_CHAN_RECV_CLOSED;
    w.out_elem = (uint8_t*)out_elem;
    lila_chan_enqueue_receiver(st, &w);
    while (!w.resolved) {
        pthread_cond_wait(&w.cond, &st->lock);
    }
    LilaChanRecvStatus out = w.outcome;
    pthread_mutex_unlock(&st->lock);
    pthread_cond_destroy(&w.cond);
    return out;
}

LilaChanTryRecvStatus lila_channel_try_recv(LilaChannelEndpoint* ep, void* out_elem) {
    if (!ep || !ep->state) lila_panic("invalid channel receiver endpoint");
    LilaChannelState* st = ep->state;
    pthread_mutex_lock(&st->lock);
    if (ep->role != LILA_CHAN_ROLE_RECEIVER) {
        pthread_mutex_unlock(&st->lock);
        lila_panic("invalid channel receiver endpoint");
    }
    LilaChanTryRecvStatus out = LILA_CHAN_TRYRECV_EMPTY;
    if (st->aborted) {
        out = LILA_CHAN_TRYRECV_CLOSED;
    } else if (st->family == LILA_CHAN_FAMILY_ONESHOT) {
        if (st->oneshot_phase == LILA_ONESHOT_FULL) {
            st->oneshot_phase = LILA_ONESHOT_SPENT;
            lila_chan_copy_elem(st->elem_size, out_elem, st->oneshot_buf);
            out = LILA_CHAN_TRYRECV_VALUE;
        } else if (st->oneshot_phase == LILA_ONESHOT_SPENT || st->oneshot_phase == LILA_ONESHOT_CLOSED) {
            out = LILA_CHAN_TRYRECV_CLOSED;
        }
    } else if (st->capacity == 0) {
        LilaChanSendWaiter* tx = lila_chan_dequeue_sender(st);
        if (tx) {
            lila_chan_copy_elem(st->elem_size, out_elem, tx->payload);
            tx->outcome = LILA_CHAN_SEND_SENT;
            tx->resolved = true;
            pthread_cond_signal(&tx->cond);
            out = LILA_CHAN_TRYRECV_VALUE;
        } else if (st->sender_closed) {
            out = LILA_CHAN_TRYRECV_CLOSED;
        }
    } else if (st->buffered_count > 0) {
        lila_chan_pop_ring(st, out_elem);
        lila_chan_admit_waiting_sender_locked(st);
        out = LILA_CHAN_TRYRECV_VALUE;
    } else if (st->sender_closed) {
        out = LILA_CHAN_TRYRECV_CLOSED;
    }
    pthread_mutex_unlock(&st->lock);
    return out;
}

static void lila_chan_wake_receivers_closed_locked(LilaChannelState* st) {
    LilaChanRecvWaiter* rx = NULL;
    while ((rx = lila_chan_dequeue_receiver(st)) != NULL) {
        rx->outcome = LILA_CHAN_RECV_CLOSED;
        rx->resolved = true;
        pthread_cond_signal(&rx->cond);
    }
}

static void lila_chan_wake_senders_disconnected_locked(LilaChannelState* st) {
    LilaChanSendWaiter* tx = NULL;
    while ((tx = lila_chan_dequeue_sender(st)) != NULL) {
        tx->outcome = LILA_CHAN_SEND_DISCONNECTED;
        tx->resolved = true;
        pthread_cond_signal(&tx->cond);
    }
}

void lila_channel_close_sender(LilaChannelEndpoint* ep) {
    if (!ep || !ep->state) return;
    LilaChannelState* st = ep->state;
    pthread_mutex_lock(&st->lock);
    if (ep->role != LILA_CHAN_ROLE_SENDER || !ep->is_alive) {
        pthread_mutex_unlock(&st->lock);
        return;
    }
    ep->is_alive = false;
    if (st->family == LILA_CHAN_FAMILY_ONESHOT) {
        st->sender_count = 0;
        st->sender_closed = true;
        if (st->oneshot_phase == LILA_ONESHOT_EMPTY) {
            st->oneshot_phase = LILA_ONESHOT_CLOSED;
            lila_chan_wake_receivers_closed_locked(st);
        }
    } else {
        st->sender_count -= 1;
        if (st->sender_count <= 0) {
            st->sender_count = 0;
            st->sender_closed = true;
            lila_chan_wake_receivers_closed_locked(st);
        }
    }
    pthread_mutex_unlock(&st->lock);
}

void lila_channel_close_receiver(LilaChannelEndpoint* ep) {
    if (!ep || !ep->state) return;
    LilaChannelState* st = ep->state;
    uint8_t* detached_ring = NULL;
    uint8_t* oneshot_drained = NULL;
    int64_t detached_head = 0;
    int64_t detached_cap = 0;
    int64_t drained_count = 0;
    size_t es = 0;
    void (*drop_fn)(void*) = NULL;

    pthread_mutex_lock(&st->lock);
    if (ep->role != LILA_CHAN_ROLE_RECEIVER || !ep->is_alive) {
        pthread_mutex_unlock(&st->lock);
        return;
    }
    ep->is_alive = false;
    st->receiver_count -= 1;
    if (st->family == LILA_CHAN_FAMILY_MPMC && st->receiver_count > 0) {
        pthread_mutex_unlock(&st->lock);
        return;
    }
    st->receiver_count = 0;
    st->receiver_closed = true;
    LilaPipeControl* cancel_ctrl = st->on_last_receiver_drop;
    st->on_last_receiver_drop = NULL;
    es = st->elem_size;
    drop_fn = st->drop_elem_fn;
    if (st->family == LILA_CHAN_FAMILY_ONESHOT) {
        if (st->oneshot_phase == LILA_ONESHOT_FULL && drop_fn) {
            drained_count = 1;
            oneshot_drained = (uint8_t*)lila_xmalloc(es == 0 ? 1 : es);
            lila_chan_copy_elem(es, oneshot_drained, st->oneshot_buf);
        }
        st->oneshot_phase = LILA_ONESHOT_CLOSED;
        lila_chan_wake_receivers_closed_locked(st);
        lila_chan_wake_senders_disconnected_locked(st);
    } else {
        if (st->buffered_count > 0 && drop_fn) {
            drained_count = st->buffered_count;
            if (es > 0) {
                /* Zero-allocation detach: steal the ring buffer under lock so no malloc can fail
                   and unread items are destroyed deterministically after releasing st->lock. */
                detached_ring = st->ring;
                detached_head = st->head;
                detached_cap = st->capacity;
                st->ring = NULL;
            }
        }
        st->buffered_count = 0;
        st->head = 0;
        /* Signal all parked waiters while still holding st->lock. */
        lila_chan_wake_senders_disconnected_locked(st);
        lila_chan_wake_receivers_closed_locked(st);
    }
    pthread_mutex_unlock(&st->lock);
    /* Do not dereference `st` after unlocking: dropping a detached item may drop the last
       sender referencing this channel and free `st` inside `drop_fn`. */

    if (drop_fn && drained_count > 0) {
        if (oneshot_drained) {
            drop_fn(oneshot_drained);
        } else if (es == 0) {
            uint8_t dummy = 0;
            for (int64_t i = 0; i < drained_count; i++) {
                drop_fn(&dummy);
            }
        } else if (detached_ring) {
            for (int64_t i = 0; i < drained_count; i++) {
                int64_t idx = (detached_head + i) % detached_cap;
                drop_fn(detached_ring + (size_t)idx * es);
            }
        }
    }
    free(oneshot_drained);
    free(detached_ring);
    if (cancel_ctrl) {
        lila_pipe_control_cancel(cancel_ctrl);
        lila_pipe_control_release(cancel_ctrl);
    }
}

bool lila_channel_sender_is_closed(LilaChannelEndpoint* ep) {
    if (!ep || !ep->state) lila_panic("invalid channel sender endpoint");
    LilaChannelState* st = ep->state;
    pthread_mutex_lock(&st->lock);
    if (ep->role != LILA_CHAN_ROLE_SENDER) {
        pthread_mutex_unlock(&st->lock);
        lila_panic("invalid channel sender endpoint");
    }
    bool closed = st->receiver_closed;
    pthread_mutex_unlock(&st->lock);
    return closed;
}

bool lila_channel_receiver_is_closed(LilaChannelEndpoint* ep) {
    if (!ep || !ep->state) lila_panic("invalid channel receiver endpoint");
    LilaChannelState* st = ep->state;
    pthread_mutex_lock(&st->lock);
    if (ep->role != LILA_CHAN_ROLE_RECEIVER) {
        pthread_mutex_unlock(&st->lock);
        lila_panic("invalid channel receiver endpoint");
    }
    bool closed = (st->family == LILA_CHAN_FAMILY_MPMC)
        ? ((st->sender_closed || st->aborted) && st->buffered_count == 0)
        : (st->sender_closed || st->aborted);
    pthread_mutex_unlock(&st->lock);
    return closed;
}

/* ========================================================================= */
/* Concurrency Runtime: Parallel Pipelines (`std.parallel.pipe`)             */
/* ========================================================================= */

typedef struct LilaPipeAbortNode {
    struct LilaPipeAbortNode* next;
    LilaChannelState* state;
    LilaChanRecvWaiter* waiter;
} LilaPipeAbortNode;

struct LilaPipeControl {
    _Atomic uint32_t rc;
    pthread_mutex_t lock;
    bool cancelled;
    char* first_trap;
    char* sink_trap;
    LilaChannelState** channels;
    size_t channel_count;
    size_t channel_cap;
    LilaPipeAbortNode* waiters_head;
};

static void lila_chan_unlink_receiver(LilaChannelState* st, LilaChanRecvWaiter* target) {
    LilaChanRecvWaiter* prev = NULL;
    LilaChanRecvWaiter* cur = st->recv_head;
    while (cur) {
        if (cur == target) {
            if (prev) {
                prev->next = cur->next;
            } else {
                st->recv_head = cur->next;
            }
            if (st->recv_tail == cur) {
                st->recv_tail = prev;
            }
            cur->next = NULL;
            cur->enqueued = false;
            return;
        }
        prev = cur;
        cur = cur->next;
    }
}

static void lila_chan_abort_state(LilaChannelState* st) {
    pthread_mutex_lock(&st->lock);
    st->aborted = true;
    lila_chan_wake_senders_disconnected_locked(st);
    lila_chan_wake_receivers_closed_locked(st);
    pthread_mutex_unlock(&st->lock);
}

LilaPipeControl* lila_pipe_control_create(void) {
    LilaPipeControl* ctrl = (LilaPipeControl*)lila_xcalloc(1, sizeof(LilaPipeControl));
    atomic_init(&ctrl->rc, 1u);
    pthread_mutex_init(&ctrl->lock, NULL);
    return ctrl;
}

LilaPipeControl* lila_pipe_control_retain(LilaPipeControl* ctrl) {
    if (!ctrl) return NULL;
    atomic_fetch_add_explicit(&ctrl->rc, 1u, memory_order_relaxed);
    return ctrl;
}

void lila_pipe_control_release(LilaPipeControl* ctrl) {
    if (!ctrl) return;
    if (atomic_fetch_sub_explicit(&ctrl->rc, 1u, memory_order_acq_rel) == 1u) {
        for (size_t i = 0; i < ctrl->channel_count; i++) {
            lila_channel_state_release(ctrl->channels[i]);
        }
        free(ctrl->channels);
        free(ctrl->first_trap);
        free(ctrl->sink_trap);
        pthread_mutex_destroy(&ctrl->lock);
        free(ctrl);
    }
}

void lila_pipe_control_cancel(LilaPipeControl* ctrl) {
    if (!ctrl) return;
    /* Strict lock hierarchy: ctrl->lock -> st->lock. */
    pthread_mutex_lock(&ctrl->lock);
    ctrl->cancelled = true;
    for (size_t i = 0; i < ctrl->channel_count; i++) {
        lila_chan_abort_state(ctrl->channels[i]);
    }
    LilaPipeAbortNode* node = ctrl->waiters_head;
    while (node) {
        LilaChannelState* st = node->state;
        LilaChanRecvWaiter* w = node->waiter;
        pthread_mutex_lock(&st->lock);
        w->aborted = true;
        if (!w->resolved && w->enqueued) {
            lila_chan_unlink_receiver(st, w);
            w->outcome = LILA_CHAN_RECV_CLOSED;
            w->resolved = true;
            pthread_cond_signal(&w->cond);
        }
        pthread_mutex_unlock(&st->lock);
        node = node->next;
    }
    pthread_mutex_unlock(&ctrl->lock);
}

bool lila_pipe_control_is_cancelled(LilaPipeControl* ctrl) {
    if (!ctrl) return false;
    pthread_mutex_lock(&ctrl->lock);
    bool c = ctrl->cancelled;
    pthread_mutex_unlock(&ctrl->lock);
    return c;
}

void lila_pipe_control_record_trap(LilaPipeControl* ctrl, const char* msg) {
    if (!ctrl) return;
    pthread_mutex_lock(&ctrl->lock);
    if (!ctrl->first_trap) {
        ctrl->first_trap = lila_dup_cstr(msg ? msg : "trap");
    }
    pthread_mutex_unlock(&ctrl->lock);
}

void lila_pipe_control_record_sink_trap(LilaPipeControl* ctrl, const char* msg) {
    if (!ctrl) return;
    pthread_mutex_lock(&ctrl->lock);
    if (!ctrl->sink_trap) {
        ctrl->sink_trap = lila_dup_cstr(msg ? msg : "trap");
    }
    pthread_mutex_unlock(&ctrl->lock);
}

void lila_pipe_control_throw_if_trapped(LilaPipeControl* ctrl) {
    if (!ctrl) return;
    pthread_mutex_lock(&ctrl->lock);
    const char* src = ctrl->sink_trap ? ctrl->sink_trap : ctrl->first_trap;
    char* copy = src ? lila_dup_cstr(src) : NULL;
    pthread_mutex_unlock(&ctrl->lock);
    if (copy) {
        /* Copy message to a stack buffer before panicking so trap frames never dangle. */
        char buf[512];
        snprintf(buf, sizeof(buf), "%s", copy);
        free(copy);
        lila_panic(buf);
    }
}

void lila_pipe_control_drain_aborted(LilaPipeControl* ctrl) {
    if (!ctrl) return;
    pthread_mutex_lock(&ctrl->lock);
    size_t count = ctrl->channel_count;
    LilaChannelState** snap = NULL;
    if (count > 0) {
        snap = (LilaChannelState**)lila_xmalloc(count * sizeof(LilaChannelState*));
        for (size_t i = 0; i < count; i++) {
            snap[i] = ctrl->channels[i];
            lila_channel_state_retain(snap[i]);
        }
    }
    pthread_mutex_unlock(&ctrl->lock);

    for (size_t i = 0; i < count; i++) {
        LilaChannelState* st = snap[i];
        uint8_t* detached_ring = NULL;
        uint8_t* oneshot_drained = NULL;
        int64_t detached_head = 0;
        int64_t detached_cap = 0;
        int64_t drained_count = 0;
        size_t es = 0;
        void (*drop_fn)(void*) = NULL;

        pthread_mutex_lock(&st->lock);
        if (st->aborted) {
            es = st->elem_size;
            drop_fn = st->drop_elem_fn;
            if (st->family == LILA_CHAN_FAMILY_ONESHOT) {
                if (st->oneshot_phase == LILA_ONESHOT_FULL && drop_fn) {
                    drained_count = 1;
                    oneshot_drained = (uint8_t*)lila_xmalloc(es == 0 ? 1 : es);
                    lila_chan_copy_elem(es, oneshot_drained, st->oneshot_buf);
                }
                st->oneshot_phase = LILA_ONESHOT_CLOSED;
            } else {
                if (st->buffered_count > 0 && drop_fn) {
                    drained_count = st->buffered_count;
                    if (es > 0) {
                        detached_ring = st->ring;
                        detached_head = st->head;
                        detached_cap = st->capacity;
                        st->ring = NULL;
                    }
                }
                st->buffered_count = 0;
                st->head = 0;
            }
        }
        pthread_mutex_unlock(&st->lock);

        if (drop_fn && drained_count > 0) {
            if (oneshot_drained) {
                drop_fn(oneshot_drained);
            } else if (es == 0) {
                uint8_t dummy = 0;
                for (int64_t j = 0; j < drained_count; j++) {
                    drop_fn(&dummy);
                }
            } else if (detached_ring) {
                for (int64_t j = 0; j < drained_count; j++) {
                    int64_t idx = (detached_head + j) % detached_cap;
                    drop_fn(detached_ring + (size_t)idx * es);
                }
            }
        }
        free(oneshot_drained);
        free(detached_ring);
        lila_channel_state_release(st);
    }
    free(snap);
}

void lila_pipe_control_register_channel(LilaPipeControl* ctrl, LilaChannelEndpoint* ep) {
    if (!ctrl || !ep || !ep->state) return;
    LilaChannelState* st = ep->state;
    pthread_mutex_lock(&ctrl->lock);
    bool exists = false;
    for (size_t i = 0; i < ctrl->channel_count; i++) {
        if (ctrl->channels[i] == st) {
            exists = true;
            break;
        }
    }
    if (!exists) {
        if (ctrl->channel_count >= ctrl->channel_cap) {
            size_t new_cap = ctrl->channel_cap < 8 ? 8 : ctrl->channel_cap * 2;
            ctrl->channels = (LilaChannelState**)lila_xrealloc(ctrl->channels, new_cap * sizeof(LilaChannelState*));
            ctrl->channel_cap = new_cap;
        }
        lila_channel_state_retain(st);
        ctrl->channels[ctrl->channel_count++] = st;
    }
    if (ctrl->cancelled) {
        lila_chan_abort_state(st);
    }
    pthread_mutex_unlock(&ctrl->lock);
}

void lila_pipe_control_attach_last_receiver_cancel(LilaPipeControl* ctrl, LilaChannelEndpoint* ep) {
    if (!ctrl || !ep || !ep->state) return;
    LilaChannelState* st = ep->state;
    pthread_mutex_lock(&st->lock);
    bool already_closed = st->receiver_closed;
    if (!already_closed) {
        if (st->on_last_receiver_drop) {
            lila_pipe_control_release(st->on_last_receiver_drop);
        }
        st->on_last_receiver_drop = lila_pipe_control_retain(ctrl);
    }
    pthread_mutex_unlock(&st->lock);
    if (already_closed) {
        lila_pipe_control_cancel(ctrl);
    }
}

static void lila_pipe_unlink_waiter_locked(LilaPipeControl* ctrl, LilaPipeAbortNode* target) {
    LilaPipeAbortNode* prev = NULL;
    LilaPipeAbortNode* cur = ctrl->waiters_head;
    while (cur) {
        if (cur == target) {
            if (prev) {
                prev->next = cur->next;
            } else {
                ctrl->waiters_head = cur->next;
            }
            cur->next = NULL;
            return;
        }
        prev = cur;
        cur = cur->next;
    }
}

LilaChanRecvStatus lila_channel_recv_abortable(
    LilaPipeControl* ctrl,
    LilaChannelEndpoint* ep,
    void* out_elem
) {
    if (!ep || !ep->state) lila_panic("invalid channel receiver endpoint");
    if (!ctrl) return lila_channel_recv(ep, out_elem);
    LilaChannelState* st = ep->state;

    LilaChanRecvWaiter w;
    w.next = NULL;
    pthread_cond_init(&w.cond, NULL);
    w.resolved = false;
    w.aborted = false;
    w.enqueued = false;
    w.outcome = LILA_CHAN_RECV_CLOSED;
    w.out_elem = (uint8_t*)out_elem;

    LilaPipeAbortNode node;
    node.state = st;
    node.waiter = &w;

    pthread_mutex_lock(&ctrl->lock);
    if (ctrl->cancelled) {
        pthread_mutex_unlock(&ctrl->lock);
        pthread_cond_destroy(&w.cond);
        return LILA_CHAN_RECV_CLOSED;
    }
    node.next = ctrl->waiters_head;
    ctrl->waiters_head = &node;
    pthread_mutex_unlock(&ctrl->lock);

    LilaChanRecvStatus out = LILA_CHAN_RECV_CLOSED;
    bool parked = false;
    pthread_mutex_lock(&st->lock);
    if (ep->role != LILA_CHAN_ROLE_RECEIVER || !ep->is_alive) {
        pthread_mutex_unlock(&st->lock);
        pthread_mutex_lock(&ctrl->lock);
        lila_pipe_unlink_waiter_locked(ctrl, &node);
        pthread_mutex_unlock(&ctrl->lock);
        pthread_cond_destroy(&w.cond);
        lila_panic("invalid or closed channel receiver endpoint");
    }
    if (w.aborted || st->aborted) {
        out = LILA_CHAN_RECV_CLOSED;
    } else if (st->family == LILA_CHAN_FAMILY_ONESHOT) {
        if (st->oneshot_phase == LILA_ONESHOT_FULL) {
            st->oneshot_phase = LILA_ONESHOT_SPENT;
            lila_chan_copy_elem(st->elem_size, out_elem, st->oneshot_buf);
            out = LILA_CHAN_RECV_VALUE;
        } else if (st->oneshot_phase == LILA_ONESHOT_SPENT || st->oneshot_phase == LILA_ONESHOT_CLOSED) {
            out = LILA_CHAN_RECV_CLOSED;
        } else {
            parked = true;
        }
    } else if (st->capacity == 0) {
        LilaChanSendWaiter* tx = lila_chan_dequeue_sender(st);
        if (tx) {
            lila_chan_copy_elem(st->elem_size, out_elem, tx->payload);
            tx->outcome = LILA_CHAN_SEND_SENT;
            tx->resolved = true;
            pthread_cond_signal(&tx->cond);
            out = LILA_CHAN_RECV_VALUE;
        } else if (st->sender_closed) {
            out = LILA_CHAN_RECV_CLOSED;
        } else {
            parked = true;
        }
    } else if (st->buffered_count > 0) {
        lila_chan_pop_ring(st, out_elem);
        lila_chan_admit_waiting_sender_locked(st);
        out = LILA_CHAN_RECV_VALUE;
    } else if (st->sender_closed) {
        out = LILA_CHAN_RECV_CLOSED;
    } else {
        parked = true;
    }

    if (parked) {
        w.enqueued = true;
        lila_chan_enqueue_receiver(st, &w);
        while (!w.resolved) {
            pthread_cond_wait(&w.cond, &st->lock);
        }
        out = w.outcome;
    }
    pthread_mutex_unlock(&st->lock);

    /* Unlink stack node under ctrl->lock before destroying w.cond and returning. */
    pthread_mutex_lock(&ctrl->lock);
    lila_pipe_unlink_waiter_locked(ctrl, &node);
    pthread_mutex_unlock(&ctrl->lock);
    pthread_cond_destroy(&w.cond);
    return out;
}

typedef struct {
    LilaPipeControl* ctrl;
    void* inner_payload;
    void (*inner_run)(void* payload, void* out_result);
} LilaPipeWorkerCtx;

static void lila_pipe_worker_run(void* raw_ctx, void* out_result) {
    LilaPipeWorkerCtx* ctx = (LilaPipeWorkerCtx*)raw_ctx;
    LilaPipeControl* ctrl = ctx->ctrl;
    void* inner_payload = ctx->inner_payload;
    void (*inner_run)(void*, void*) = ctx->inner_run;
    free(ctx);

    LilaTrapFrame trap;
    lila_trap_push(&trap);
    if (setjmp(trap.env) == 0) {
        inner_run(inner_payload, out_result);
        lila_trap_pop(&trap);
    } else {
        lila_trap_pop(&trap);
        lila_pipe_control_record_trap(ctrl, trap.message ? trap.message : "trap");
        free(trap.message);
        lila_pipe_control_cancel(ctrl);
    }
    lila_pipe_control_release(ctrl);
}

LilaThreadHandle* lila_pipe_spawn(LilaPipeControl* ctrl, LilaInvocation* inv) {
    void* payload = NULL;
    void (*run_fn)(void*, void*) = NULL;
    void (*drop_res)(void*) = NULL;
    size_t res_size = 0;
    lila_invocation_consume_locked(inv, &payload, &run_fn, &drop_res, &res_size);

    LilaPipeWorkerCtx* wctx = (LilaPipeWorkerCtx*)lila_xcalloc(1, sizeof(LilaPipeWorkerCtx));
    wctx->ctrl = lila_pipe_control_retain(ctrl);
    wctx->inner_payload = payload;
    wctx->inner_run = run_fn;

    LilaThreadHandle* h = (LilaThreadHandle*)lila_xcalloc(1, sizeof(LilaThreadHandle));
    pthread_mutex_init(&h->lock, NULL);
    h->payload = wctx;
    h->run_fn = lila_pipe_worker_run;
    h->drop_result_fn = drop_res;
    h->result_size = res_size;
    h->result_buf = lila_xcalloc(1, res_size == 0 ? 1 : res_size);

    if (pthread_create(&h->thread, NULL, lila_thread_entry, h) != 0) {
        lila_pipe_control_release(wctx->ctrl);
        free(wctx);
        free(h->result_buf);
        pthread_mutex_destroy(&h->lock);
        free(h);
        lila_panic("failed to spawn pipe worker OS thread");
    }
    return h;
}

/* ========================================================================= */
/* Non-Ambient Parallel Worker Pool & Scoped Runner (std.parallel)           */
/* ========================================================================= */

typedef enum {
    LILA_PAR_TASK_QUEUED = 0,
    LILA_PAR_TASK_RUNNING = 1,
    LILA_PAR_TASK_COMPLETED = 2,
    LILA_PAR_TASK_COLLECTED = 3,
    LILA_PAR_TASK_CANCELLED = 4
} LilaParallelTaskState;

typedef struct LilaBatchControl {
    _Atomic int64_t min_decisive;
} LilaBatchControl;

static _Thread_local LilaBatchControl* g_lila_batch_ctrl = NULL;
static _Thread_local int64_t g_lila_batch_chunk_idx = 0;

bool lila_parallel_batch_should_stop(void) {
    if (!g_lila_batch_ctrl) return false;
    int64_t min_dec = atomic_load_explicit(&g_lila_batch_ctrl->min_decisive, memory_order_acquire);
    return g_lila_batch_chunk_idx > min_dec;
}

void lila_parallel_batch_mark_decisive(void) {
    if (!g_lila_batch_ctrl) return;
    int64_t idx = g_lila_batch_chunk_idx;
    int64_t cur = atomic_load_explicit(&g_lila_batch_ctrl->min_decisive, memory_order_relaxed);
    while (idx < cur) {
        if (atomic_compare_exchange_weak_explicit(
                &g_lila_batch_ctrl->min_decisive, &cur, idx,
                memory_order_release, memory_order_relaxed)) {
            break;
        }
    }
}

struct LilaParallelTask {
    _Atomic uint32_t rc;
    pthread_mutex_t lock;
    pthread_cond_t cond;
    LilaParallelTaskState state;
    bool is_scoped;
    /* Invocation task fields */
    void* payload;
    void (*run_fn)(void* payload, void* out_result);
    void (*drop_unconsumed_fn)(void* payload);
    void (*drop_result_fn)(void* result_ptr);
    size_t result_size;
    void* result_buf;
    /* Scoped chunk fields */
    void (*run_chunk_fn)(void* ctx, int64_t chunk_idx);
    void* chunk_ctx;
    int64_t chunk_idx;
    LilaBatchControl* batch_ctrl;
    /* Trap capture */
    bool has_trap;
    char* trap_msg;
};

typedef struct {
    pthread_mutex_t lock;
    pthread_cond_t not_empty;
    bool initialized;
    int64_t worker_count;
    size_t queue_cap;
    size_t head;
    size_t count;
    LilaParallelTask** queue;
} LilaParallelPool;

static LilaParallelPool g_lila_par_pool = {
    .lock = PTHREAD_MUTEX_INITIALIZER,
    .not_empty = PTHREAD_COND_INITIALIZER,
    .initialized = false,
    .worker_count = 0,
    .queue_cap = 0,
    .head = 0,
    .count = 0,
    .queue = NULL
};

static int64_t lila_parallel_detect_cores(void) {
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    return (n > 0) ? (int64_t)n : 1;
}

static char* lila_parallel_strdup(const char* s) {
    size_t len = strlen(s);
    char* copy = (char*)lila_xmalloc(len + 1u);
    memcpy(copy, s, len + 1u);
    return copy;
}

static void lila_parallel_execute_task(LilaParallelTask* task) {
    LilaTrapFrame trap;
    bool failed = false;
    char* msg = NULL;
    LilaBatchControl* prev_batch_ctrl = g_lila_batch_ctrl;
    int64_t prev_batch_idx = g_lila_batch_chunk_idx;
    if (task->batch_ctrl) {
        g_lila_batch_ctrl = task->batch_ctrl;
        g_lila_batch_chunk_idx = task->chunk_idx;
    }

    lila_trap_push(&trap);
    if (setjmp(trap.env) == 0) {
        if (task->is_scoped) {
            task->run_chunk_fn(task->chunk_ctx, task->chunk_idx);
        } else {
            task->run_fn(task->payload, task->result_buf);
        }
        lila_trap_pop(&trap);
    } else {
        lila_trap_pop(&trap);
        failed = true;
        msg = trap.message ? trap.message : lila_parallel_strdup("trap");
    }
    g_lila_batch_ctrl = prev_batch_ctrl;
    g_lila_batch_chunk_idx = prev_batch_idx;

    pthread_mutex_lock(&task->lock);
    task->payload = NULL;
    task->run_fn = NULL;
    task->drop_unconsumed_fn = NULL;
    task->has_trap = failed;
    task->trap_msg = msg;
    task->state = LILA_PAR_TASK_COMPLETED;
    pthread_cond_broadcast(&task->cond);
    pthread_mutex_unlock(&task->lock);
}

static bool lila_parallel_claim_task(LilaParallelTask* task) {
    pthread_mutex_lock(&task->lock);
    if (task->state != LILA_PAR_TASK_QUEUED) {
        pthread_mutex_unlock(&task->lock);
        return false;
    }
    task->state = LILA_PAR_TASK_RUNNING;
    pthread_mutex_unlock(&task->lock);
    return true;
}

static void* lila_parallel_worker_loop(void* unused) {
    (void)unused;
    for (;;) {
        pthread_mutex_lock(&g_lila_par_pool.lock);
        while (g_lila_par_pool.count == 0) {
            pthread_cond_wait(&g_lila_par_pool.not_empty, &g_lila_par_pool.lock);
        }
        LilaParallelTask* task = g_lila_par_pool.queue[g_lila_par_pool.head];
        g_lila_par_pool.queue[g_lila_par_pool.head] = NULL;
        g_lila_par_pool.head = (g_lila_par_pool.head + 1) % g_lila_par_pool.queue_cap;
        g_lila_par_pool.count--;
        pthread_mutex_unlock(&g_lila_par_pool.lock);

        if (lila_parallel_claim_task(task)) {
            lila_parallel_execute_task(task);
        }
        lila_parallel_task_release(task);
    }
    return NULL;
}

static void lila_parallel_pool_ensure_started(void) {
    pthread_mutex_lock(&g_lila_par_pool.lock);
    if (g_lila_par_pool.initialized) {
        pthread_mutex_unlock(&g_lila_par_pool.lock);
        return;
    }
    int64_t cores = lila_parallel_detect_cores();
    size_t cap = (size_t)cores * 16u;
    if (cap < 64u) cap = 64u;
    g_lila_par_pool.worker_count = cores;
    g_lila_par_pool.queue_cap = cap;
    g_lila_par_pool.head = 0;
    g_lila_par_pool.count = 0;
    g_lila_par_pool.queue = (LilaParallelTask**)lila_xcalloc(cap, sizeof(LilaParallelTask*));
    g_lila_par_pool.initialized = true;

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    for (int64_t i = 0; i < cores; ++i) {
        pthread_t tid;
        if (pthread_create(&tid, &attr, lila_parallel_worker_loop, NULL) != 0) {
            pthread_attr_destroy(&attr);
            pthread_mutex_unlock(&g_lila_par_pool.lock);
            lila_panic("failed to spawn std.parallel worker thread");
        }
    }
    pthread_attr_destroy(&attr);
    pthread_mutex_unlock(&g_lila_par_pool.lock);
}

static bool lila_parallel_pool_try_enqueue(LilaParallelTask* task) {
    lila_parallel_pool_ensure_started();
    pthread_mutex_lock(&g_lila_par_pool.lock);
    if (g_lila_par_pool.count >= g_lila_par_pool.queue_cap) {
        pthread_mutex_unlock(&g_lila_par_pool.lock);
        return false;
    }
    size_t slot = (g_lila_par_pool.head + g_lila_par_pool.count) % g_lila_par_pool.queue_cap;
    g_lila_par_pool.queue[slot] = lila_parallel_task_retain(task);
    g_lila_par_pool.count++;
    pthread_cond_signal(&g_lila_par_pool.not_empty);
    pthread_mutex_unlock(&g_lila_par_pool.lock);
    return true;
}

int64_t lila_parallel_worker_count(void) {
    return lila_parallel_detect_cores();
}

LilaParallelTask* lila_parallel_task_retain(LilaParallelTask* task) {
    if (task) {
        atomic_fetch_add_explicit(&task->rc, 1u, memory_order_relaxed);
    }
    return task;
}

void lila_parallel_task_release(LilaParallelTask* task) {
    if (!task) return;
    if (atomic_fetch_sub_explicit(&task->rc, 1u, memory_order_acq_rel) == 1u) {
        if (task->trap_msg) {
            free(task->trap_msg);
            task->trap_msg = NULL;
        }
        if (task->result_buf) {
            free(task->result_buf);
            task->result_buf = NULL;
        }
        pthread_cond_destroy(&task->cond);
        pthread_mutex_destroy(&task->lock);
        free(task);
    }
}

static LilaParallelTask* lila_parallel_create_inv_task(LilaInvocation* inv) {
    if (!inv) lila_panic("null invocation");
    pthread_mutex_lock(&inv->lock);
    if (inv->consumed) {
        pthread_mutex_unlock(&inv->lock);
        lila_panic("invocation has already been consumed");
    }
    inv->consumed = true;
    void* payload = inv->payload;
    void (*run_fn)(void*, void*) = inv->run_fn;
    void (*drop_unconsumed_fn)(void*) = inv->drop_unconsumed_fn;
    void (*drop_result_fn)(void*) = inv->drop_result_fn;
    size_t res_size = inv->result_size;
    inv->payload = NULL;
    pthread_mutex_unlock(&inv->lock);

    LilaParallelTask* task = (LilaParallelTask*)lila_xcalloc(1, sizeof(LilaParallelTask));
    atomic_init(&task->rc, 1u);
    pthread_mutex_init(&task->lock, NULL);
    pthread_cond_init(&task->cond, NULL);
    task->state = LILA_PAR_TASK_QUEUED;
    task->is_scoped = false;
    task->payload = payload;
    task->run_fn = run_fn;
    task->drop_unconsumed_fn = drop_unconsumed_fn;
    task->drop_result_fn = drop_result_fn;
    task->result_size = res_size;
    task->result_buf = lila_xcalloc(1, res_size == 0 ? 1 : res_size);
    return task;
}

LilaParallelTask* lila_parallel_offload(LilaInvocation* inv) {
    LilaParallelTask* task = lila_parallel_create_inv_task(inv);
    if (!lila_parallel_pool_try_enqueue(task)) {
        if (lila_parallel_claim_task(task)) {
            lila_parallel_execute_task(task);
        }
    }
    return task;
}

LilaParallelTask* lila_parallel_run_inline(LilaInvocation* inv) {
    LilaParallelTask* task = lila_parallel_create_inv_task(inv);
    if (lila_parallel_claim_task(task)) {
        lila_parallel_execute_task(task);
    }
    return task;
}

static LilaParallelTask* lila_parallel_create_task(
    void* payload,
    void (*run_fn)(void* payload, void* out_result),
    void (*drop_unconsumed_fn)(void* payload),
    void (*drop_result_fn)(void* result_ptr),
    size_t result_size
) {
    LilaParallelTask* task = (LilaParallelTask*)lila_xcalloc(1, sizeof(LilaParallelTask));
    atomic_init(&task->rc, 1u);
    pthread_mutex_init(&task->lock, NULL);
    pthread_cond_init(&task->cond, NULL);
    task->state = LILA_PAR_TASK_QUEUED;
    task->is_scoped = false;
    task->payload = payload;
    task->run_fn = run_fn;
    task->drop_unconsumed_fn = drop_unconsumed_fn;
    task->drop_result_fn = drop_result_fn;
    task->result_size = result_size;
    task->result_buf = lila_xcalloc(1, result_size == 0 ? 1 : result_size);
    return task;
}

LilaParallelTask* lila_parallel_offload_task(
    void* payload,
    void (*run_fn)(void* payload, void* out_result),
    void (*drop_unconsumed_fn)(void* payload),
    void (*drop_result_fn)(void* result_ptr),
    size_t result_size
) {
    LilaParallelTask* task = lila_parallel_create_task(payload, run_fn, drop_unconsumed_fn, drop_result_fn, result_size);
    if (!lila_parallel_pool_try_enqueue(task)) {
        if (lila_parallel_claim_task(task)) {
            lila_parallel_execute_task(task);
        }
    }
    return task;
}

LilaParallelTask* lila_parallel_run_inline_task(
    void* payload,
    void (*run_fn)(void* payload, void* out_result),
    void (*drop_unconsumed_fn)(void* payload),
    void (*drop_result_fn)(void* result_ptr),
    size_t result_size
) {
    LilaParallelTask* task = lila_parallel_create_task(payload, run_fn, drop_unconsumed_fn, drop_result_fn, result_size);
    if (lila_parallel_claim_task(task)) {
        lila_parallel_execute_task(task);
    }
    return task;
}

void lila_parallel_wait(LilaParallelTask* task) {
    if (!task) lila_panic("null parallel task");
    if (lila_parallel_claim_task(task)) {
        lila_parallel_execute_task(task);
        return;
    }
    pthread_mutex_lock(&task->lock);
    while (task->state == LILA_PAR_TASK_RUNNING) {
        pthread_cond_wait(&task->cond, &task->lock);
    }
    pthread_mutex_unlock(&task->lock);
}

bool lila_parallel_has_trap(LilaParallelTask* task) {
    if (!task) return false;
    pthread_mutex_lock(&task->lock);
    bool flag = task->has_trap;
    pthread_mutex_unlock(&task->lock);
    return flag;
}

_Noreturn void lila_parallel_rethrow(LilaParallelTask* task) {
    char* msg = NULL;
    if (task) {
        pthread_mutex_lock(&task->lock);
        if (task->trap_msg) {
            msg = task->trap_msg;
            task->trap_msg = NULL;
        }
        task->has_trap = false;
        if (task->state == LILA_PAR_TASK_COMPLETED) {
            task->state = LILA_PAR_TASK_COLLECTED;
        }
        pthread_mutex_unlock(&task->lock);
    }
    if (msg) {
        char buf[512];
        snprintf(buf, sizeof(buf), "%s", msg);
        free(msg);
        lila_panic(buf);
    }
    lila_panic("parallel task trapped");
}

void lila_parallel_take_result(LilaParallelTask* task, void* out_result) {
    if (!task) lila_panic("null parallel task");
    pthread_mutex_lock(&task->lock);
    if (task->state != LILA_PAR_TASK_COMPLETED || task->has_trap) {
        pthread_mutex_unlock(&task->lock);
        lila_panic("parallel task result already collected or trapped");
    }
    if (task->result_size > 0 && out_result && task->result_buf) {
        memcpy(out_result, task->result_buf, task->result_size);
        memset(task->result_buf, 0, task->result_size);
    }
    task->state = LILA_PAR_TASK_COLLECTED;
    pthread_mutex_unlock(&task->lock);
}

void lila_parallel_pending_drop(LilaParallelTask* task) {
    if (!task) return;
    void* unconsumed_payload = NULL;
    void (*drop_unconsumed)(void*) = NULL;
    void (*drop_result)(void*) = NULL;
    void* res_buf = NULL;
    bool need_drop_result = false;

    pthread_mutex_lock(&task->lock);
    switch (task->state) {
    case LILA_PAR_TASK_QUEUED:
        unconsumed_payload = task->payload;
        drop_unconsumed = task->drop_unconsumed_fn;
        task->payload = NULL;
        task->run_fn = NULL;
        task->drop_unconsumed_fn = NULL;
        task->state = LILA_PAR_TASK_CANCELLED;
        pthread_cond_broadcast(&task->cond);
        pthread_mutex_unlock(&task->lock);
        if (drop_unconsumed && unconsumed_payload) {
            drop_unconsumed(unconsumed_payload);
        }
        return;

    case LILA_PAR_TASK_RUNNING:
        while (task->state == LILA_PAR_TASK_RUNNING) {
            pthread_cond_wait(&task->cond, &task->lock);
        }
        /* fall through to COMPLETED cleanup */
        if (task->state == LILA_PAR_TASK_COMPLETED) {
            if (!task->has_trap) {
                drop_result = task->drop_result_fn;
                res_buf = task->result_buf;
                need_drop_result = (drop_result != NULL && res_buf != NULL);
            }
            if (task->trap_msg) {
                free(task->trap_msg);
                task->trap_msg = NULL;
            }
            task->has_trap = false;
            task->state = LILA_PAR_TASK_COLLECTED;
        }
        pthread_mutex_unlock(&task->lock);
        if (need_drop_result) {
            drop_result(res_buf);
        }
        return;

    case LILA_PAR_TASK_COMPLETED:
        if (!task->has_trap) {
            drop_result = task->drop_result_fn;
            res_buf = task->result_buf;
            need_drop_result = (drop_result != NULL && res_buf != NULL);
        }
        if (task->trap_msg) {
            free(task->trap_msg);
            task->trap_msg = NULL;
        }
        task->has_trap = false;
        task->state = LILA_PAR_TASK_COLLECTED;
        pthread_mutex_unlock(&task->lock);
        if (need_drop_result) {
            drop_result(res_buf);
        }
        return;

    case LILA_PAR_TASK_COLLECTED:
    case LILA_PAR_TASK_CANCELLED:
        pthread_mutex_unlock(&task->lock);
        return;
    }
}

static bool lila_parallel_scoped_has_error_before(LilaParallelTask** tasks, int64_t limit) {
    for (int64_t j = 0; j < limit; ++j) {
        if (lila_parallel_has_trap(tasks[j])) {
            return true;
        }
    }
    return false;
}

void lila_parallel_scoped_run(
    int64_t chunk_count,
    void (*run_chunk_fn)(void* ctx, int64_t chunk_idx),
    void (*drop_chunk_fn)(void* ctx, int64_t chunk_idx),
    void* ctx
) {
    if (chunk_count <= 0) return;
    if (chunk_count == 1) {
        LilaTrapFrame trap;
        lila_trap_push(&trap);
        if (setjmp(trap.env) == 0) {
            run_chunk_fn(ctx, 0);
            lila_trap_pop(&trap);
            return;
        }
        lila_trap_pop(&trap);
        char msg_buf[512];
        snprintf(msg_buf, sizeof(msg_buf), "%s", trap.message ? trap.message : "trap");
        free(trap.message);
        if (drop_chunk_fn) {
            drop_chunk_fn(ctx, 0);
        }
        lila_panic(msg_buf);
    }

    LilaParallelTask** tasks = (LilaParallelTask**)lila_xcalloc((size_t)chunk_count, sizeof(LilaParallelTask*));
    for (int64_t i = 0; i < chunk_count; ++i) {
        LilaParallelTask* t = (LilaParallelTask*)lila_xcalloc(1, sizeof(LilaParallelTask));
        atomic_init(&t->rc, 1u);
        pthread_mutex_init(&t->lock, NULL);
        pthread_cond_init(&t->cond, NULL);
        t->state = LILA_PAR_TASK_QUEUED;
        t->is_scoped = true;
        t->run_chunk_fn = run_chunk_fn;
        t->chunk_ctx = ctx;
        t->chunk_idx = i;
        tasks[i] = t;
    }

    for (int64_t i = 0; i < chunk_count - 1; ++i) {
        if (!lila_parallel_pool_try_enqueue(tasks[i])) {
            if (lila_parallel_claim_task(tasks[i])) {
                lila_parallel_execute_task(tasks[i]);
            }
        }
    }

    /* Run final chunk inline on calling thread under trap capture. */
    if (lila_parallel_claim_task(tasks[chunk_count - 1])) {
        lila_parallel_execute_task(tasks[chunk_count - 1]);
    }

    /* Unconditionally join every running worker before returning or re-raising. */
    for (int64_t i = 0; i < chunk_count - 1; ++i) {
        LilaParallelTask* t = tasks[i];
        if (lila_parallel_scoped_has_error_before(tasks, i)) {
            pthread_mutex_lock(&t->lock);
            if (t->state == LILA_PAR_TASK_QUEUED) {
                t->state = LILA_PAR_TASK_CANCELLED;
                pthread_cond_broadcast(&t->cond);
                pthread_mutex_unlock(&t->lock);
                continue;
            }
            while (t->state == LILA_PAR_TASK_RUNNING) {
                pthread_cond_wait(&t->cond, &t->lock);
            }
            pthread_mutex_unlock(&t->lock);
        } else {
            lila_parallel_wait(t);
        }
    }

    int64_t first_err = -1;
    for (int64_t i = 0; i < chunk_count; ++i) {
        if (lila_parallel_has_trap(tasks[i])) {
            first_err = i;
            break;
        }
    }

    if (first_err >= 0) {
        char msg_buf[512];
        pthread_mutex_lock(&tasks[first_err]->lock);
        snprintf(msg_buf, sizeof(msg_buf), "%s", tasks[first_err]->trap_msg ? tasks[first_err]->trap_msg : "trap");
        pthread_mutex_unlock(&tasks[first_err]->lock);

        if (drop_chunk_fn) {
            for (int64_t i = chunk_count - 1; i >= 0; --i) {
                drop_chunk_fn(ctx, i);
            }
        }
        for (int64_t i = 0; i < chunk_count; ++i) {
            lila_parallel_task_release(tasks[i]);
        }
        free(tasks);
        lila_panic(msg_buf);
    }

    for (int64_t i = 0; i < chunk_count; ++i) {
        lila_parallel_task_release(tasks[i]);
    }
    free(tasks);
}

int64_t lila_parallel_batch_run_scoped(
    int64_t chunk_count,
    void (*run_chunk_fn)(void* ctx, int64_t chunk_idx),
    void (*drop_chunk_fn)(void* ctx, int64_t chunk_idx),
    void (*destroy_fn)(void* ctx),
    void* ctx
) {
    if (chunk_count <= 0) return 0;
    LilaBatchControl ctrl;
    atomic_init(&ctrl.min_decisive, chunk_count);

    LilaParallelTask** tasks = (LilaParallelTask**)lila_xcalloc((size_t)chunk_count, sizeof(LilaParallelTask*));
    for (int64_t i = 0; i < chunk_count; ++i) {
        LilaParallelTask* t = (LilaParallelTask*)lila_xcalloc(1, sizeof(LilaParallelTask));
        atomic_init(&t->rc, 1u);
        pthread_mutex_init(&t->lock, NULL);
        pthread_cond_init(&t->cond, NULL);
        t->state = LILA_PAR_TASK_QUEUED;
        t->is_scoped = true;
        t->run_chunk_fn = run_chunk_fn;
        t->chunk_ctx = ctx;
        t->chunk_idx = i;
        t->batch_ctrl = &ctrl;
        tasks[i] = t;
    }

    for (int64_t i = 0; i < chunk_count - 1; ++i) {
        if (!lila_parallel_pool_try_enqueue(tasks[i])) {
            if (lila_parallel_claim_task(tasks[i])) {
                lila_parallel_execute_task(tasks[i]);
            }
        }
    }
    if (lila_parallel_claim_task(tasks[chunk_count - 1])) {
        lila_parallel_execute_task(tasks[chunk_count - 1]);
    }

    for (int64_t i = 0; i < chunk_count; ++i) {
        lila_parallel_wait(tasks[i]);
    }

    int64_t min_dec = atomic_load_explicit(&ctrl.min_decisive, memory_order_acquire);
    int64_t effective = (min_dec < chunk_count) ? (min_dec + 1) : chunk_count;
    int64_t first_err = -1;
    for (int64_t i = 0; i < effective; ++i) {
        if (lila_parallel_has_trap(tasks[i])) {
            first_err = i;
            break;
        }
    }

    if (first_err >= 0) {
        char msg_buf[512];
        pthread_mutex_lock(&tasks[first_err]->lock);
        snprintf(msg_buf, sizeof(msg_buf), "%s", tasks[first_err]->trap_msg ? tasks[first_err]->trap_msg : "trap");
        pthread_mutex_unlock(&tasks[first_err]->lock);
        if (drop_chunk_fn) {
            for (int64_t i = chunk_count - 1; i >= 0; --i) {
                drop_chunk_fn(ctx, i);
            }
        }
        if (destroy_fn) destroy_fn(ctx);
        for (int64_t i = 0; i < chunk_count; ++i) {
            lila_parallel_task_release(tasks[i]);
        }
        free(tasks);
        lila_panic(msg_buf);
    }

    if (drop_chunk_fn) {
        for (int64_t i = chunk_count - 1; i >= effective; --i) {
            drop_chunk_fn(ctx, i);
        }
    }
    if (destroy_fn) destroy_fn(ctx);
    for (int64_t i = 0; i < chunk_count; ++i) {
        lila_parallel_task_release(tasks[i]);
    }
    free(tasks);
    return effective;
}
