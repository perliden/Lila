#ifndef LILA_RUNTIME_H
#define LILA_RUNTIME_H

#include <inttypes.h>
#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <setjmp.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Zero-sized type placeholder (Void, empty structs, unit union payloads). */
typedef struct {
    uint8_t _dummy;
} LilaUnit;

#define LILA_RC_IMMORTAL UINT32_MAX
#define LILA_REGION_GC_THRESHOLD 256u

/* Forward declarations. */
typedef struct LilaRegion LilaRegion;
typedef struct LilaRegionSlotHeader LilaRegionSlotHeader;

/* Runtime lifecycle & traps. */
void lila_runtime_init(int argc, char** argv);
int lila_runtime_argc(void);
char** lila_runtime_argv(void);
_Noreturn void lila_panic(const char* msg);
static inline void lila_check_not_moved(bool is_moved, const char* name) {
    if (is_moved) {
        fprintf(stderr, "runtime error: use of moved variable '%s' after 'take'\n", name);
        fflush(stderr);
        exit(1);
    }
}

/* Global variable serialization lock for multi-threaded execution (Stage 4). */
void lila_globals_lock(void);
void lila_globals_unlock(void);

/* ========================================================================= */
/* Strings (immutable, atomic RC, NUL-terminated UTF-8)                      */
/* ========================================================================= */

typedef struct LilaString {
    _Atomic uint32_t rc;
    int64_t byte_len;
    char data[];
} LilaString;

/* Static literal backing helper (flexible array member cannot be statically initialized portably in C11). */
#define LILA_DEFINE_STR_LIT(sym, lit_bytes, lit_len) \
    static struct {                                   \
        _Atomic uint32_t rc;                          \
        int64_t byte_len;                             \
        char data[(lit_len) + 1];                     \
    } sym##_storage = { LILA_RC_IMMORTAL, (int64_t)(lit_len), lit_bytes }; \
    static LilaString* const sym = (LilaString*)&sym##_storage

LilaString* lila_string_from_bytes(const char* bytes, int64_t len);
LilaString* lila_string_from_cstr(const char* cstr);
LilaString* lila_string_retain(LilaString* s);
void lila_string_release(LilaString* s);
LilaString* lila_string_concat(const LilaString* a, const LilaString* b);
bool lila_string_eq(const LilaString* a, const LilaString* b);
int64_t lila_string_cmp(const LilaString* a, const LilaString* b);
bool lila_utf8_validate(const char* bytes, size_t len);

/* Unicode-scalar String intrinsics (matching LilaStdlibIntrinsics). */
int64_t lila_str_len(const LilaString* s);
int64_t lila_str_byte_len(const LilaString* s);
void lila_str_validate_utf8_range(const LilaString* s, int64_t start, int64_t end);
LilaString* lila_str_byte_slice(const LilaString* s, int64_t start, int64_t end);
LilaString* lila_str_char_at(const LilaString* s, int64_t index);
LilaString* lila_str_slice(const LilaString* s, int64_t start, int64_t end);
int64_t lila_str_code_point_at(const LilaString* s, int64_t index);
LilaString* lila_str_from_code_point(int64_t cp);
int64_t lila_str_index_of(const LilaString* s, const LilaString* needle, int64_t start);
int64_t lila_str_last_index_of(const LilaString* s, const LilaString* needle);
LilaString* lila_str_to_lower(const LilaString* s);
LilaString* lila_str_to_upper(const LilaString* s);
LilaString* lila_str_trim(const LilaString* s);
LilaString* lila_str_trim_start(const LilaString* s);
LilaString* lila_str_trim_end(const LilaString* s);
bool lila_str_eq_range(const LilaString* a, int64_t off_a, const LilaString* b, int64_t off_b, int64_t len);

/* Float parsing intrinsics (matching LilaStdlibIntrinsics). */
bool lila_parse_float_valid(const LilaString* s);
double lila_parse_float_value(const LilaString* s);

/* Small growable string builder used by compiler-synthesized lila_fmt_* helpers. */
typedef struct {
    char* data;
    size_t len;
    size_t cap;
} LilaStrBuilder;

void lila_sb_init(LilaStrBuilder* sb);
void lila_sb_append_bytes(LilaStrBuilder* sb, const char* bytes, size_t len);
void lila_sb_append_cstr(LilaStrBuilder* sb, const char* cstr);
void lila_sb_append_str(LilaStrBuilder* sb, const LilaString* s);
void lila_sb_append_str_owned(LilaStrBuilder* sb, LilaString* s);
LilaString* lila_sb_finish(LilaStrBuilder* sb);

/* Primitive formatting (matching LilaVM VMValuesAndBoxes.format). */
LilaString* lila_fmt_i8(int8_t v);
LilaString* lila_fmt_i16(int16_t v);
LilaString* lila_fmt_i32(int32_t v);
LilaString* lila_fmt_i64(int64_t v);
LilaString* lila_fmt_u8(uint8_t v);
LilaString* lila_fmt_u16(uint16_t v);
LilaString* lila_fmt_u32(uint32_t v);
LilaString* lila_fmt_u64(uint64_t v);
LilaString* lila_fmt_f32(float v);
LilaString* lila_fmt_f64(double v);
LilaString* lila_fmt_bool(bool v);

/* Math intrinsics (Float64). */
static inline double lila_math_sqrt(double x) { return sqrt(x); }
static inline double lila_math_cbrt(double x) { return cbrt(x); }
static inline double lila_math_pow(double b, double e) { return pow(b, e); }
static inline double lila_math_sin(double x) { return sin(x); }
static inline double lila_math_cos(double x) { return cos(x); }
static inline double lila_math_tan(double x) { return tan(x); }
static inline double lila_math_asin(double x) { return asin(x); }
static inline double lila_math_acos(double x) { return acos(x); }
static inline double lila_math_atan(double x) { return atan(x); }
static inline double lila_math_atan2(double y, double x) { return atan2(y, x); }
static inline double lila_math_hypot(double x, double y) { return hypot(x, y); }
static inline double lila_math_exp(double x) { return exp(x); }
static inline double lila_math_ln(double x) { return log(x); }
static inline double lila_math_log10(double x) { return log10(x); }
static inline double lila_math_log2(double x) { return log2(x); }
static inline double lila_math_floor(double x) { return floor(x); }
static inline double lila_math_ceil(double x) { return ceil(x); }
static inline double lila_math_round(double x) { return round(x); }
static inline double lila_math_trunc(double x) { return trunc(x); }
static inline double lila_math_fmod(double a, double b) { return fmod(a, b); }
static inline bool lila_math_is_nan(double x) { return isnan(x) != 0; }
static inline bool lila_math_is_infinite(double x) { return isinf(x) != 0; }
static inline bool lila_math_is_finite(double x) { return isfinite(x) != 0; }

/* Deterministic SplitMix64 PRNG intrinsics. */
static inline uint64_t lila_rng_next(uint64_t state) {
    return state + 0x9E3779B97F4A7C15ULL;
}
static inline uint64_t lila_rng_mix(uint64_t state) {
    uint64_t z = state;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
    return z ^ (z >> 31);
}
static inline double lila_rng_to_unit_float(uint64_t bits) {
    return (double)(bits >> 11) * (1.0 / 9007199254740992.0);
}

/* Console I/O. */
void lila_io_write(const LilaString* s);
void lila_io_write_line(const LilaString* s);
void lila_io_write_err(const LilaString* s);
void lila_io_write_err_line(const LilaString* s);
LilaString* lila_io_read_line(void);
void lila_io_flush(void);

/* Built-in compare (matching VMValue.builtInCompare). */
static inline int64_t lila_cmp_i8(int8_t a, int8_t b) { return (a > b) - (a < b); }
static inline int64_t lila_cmp_i16(int16_t a, int16_t b) { return (a > b) - (a < b); }
static inline int64_t lila_cmp_i32(int32_t a, int32_t b) { return (a > b) - (a < b); }
static inline int64_t lila_cmp_i64(int64_t a, int64_t b) { return (a > b) - (a < b); }
static inline int64_t lila_cmp_u8(uint8_t a, uint8_t b) { return (a > b) - (a < b); }
static inline int64_t lila_cmp_u16(uint16_t a, uint16_t b) { return (a > b) - (a < b); }
static inline int64_t lila_cmp_u32(uint32_t a, uint32_t b) { return (a > b) - (a < b); }
static inline int64_t lila_cmp_u64(uint64_t a, uint64_t b) { return (a > b) - (a < b); }
static inline int64_t lila_cmp_bool(bool a, bool b) { return (a == b) ? 0 : (a ? 1 : -1); }
static inline int64_t lila_cmp_f32(float a, float b) {
    if (a == b) return 0;
    if (isnan(a)) return isnan(b) ? 0 : 1;
    if (isnan(b)) return -1;
    return a < b ? -1 : 1;
}
static inline int64_t lila_cmp_f64(double a, double b) {
    if (a == b) return 0;
    if (isnan(a)) return isnan(b) ? 0 : 1;
    if (isnan(b)) return -1;
    return a < b ? -1 : 1;
}

/* Built-in FNV-1a 64-bit hash (exact discriminant tags from VMValue.builtInHash). */
uint64_t lila_hash_i8(int8_t v);
uint64_t lila_hash_i16(int16_t v);
uint64_t lila_hash_i32(int32_t v);
uint64_t lila_hash_i64(int64_t v);
uint64_t lila_hash_u8(uint8_t v);
uint64_t lila_hash_u16(uint16_t v);
uint64_t lila_hash_u32(uint32_t v);
uint64_t lila_hash_u64(uint64_t v);
uint64_t lila_hash_f32(float v);
uint64_t lila_hash_f64(double v);
uint64_t lila_hash_bool(bool v);
uint64_t lila_hash_str(const LilaString* s);

/* ========================================================================= */
/* Checked Arithmetic, Shifts, and Numeric Conversions                       */
/* ========================================================================= */

#define LILA_DEFINE_INT_ARITH(suffix, T)                                          \
    static inline T lila_add_##suffix(T a, T b) {                                 \
        T r;                                                                      \
        if (__builtin_add_overflow(a, b, &r)) {                                   \
            lila_panic("integer arithmetic overflow");                            \
        }                                                                         \
        return r;                                                                 \
    }                                                                             \
    static inline T lila_sub_##suffix(T a, T b) {                                 \
        T r;                                                                      \
        if (__builtin_sub_overflow(a, b, &r)) {                                   \
            lila_panic("integer arithmetic overflow");                            \
        }                                                                         \
        return r;                                                                 \
    }                                                                             \
    static inline T lila_mul_##suffix(T a, T b) {                                 \
        T r;                                                                      \
        if (__builtin_mul_overflow(a, b, &r)) {                                   \
            lila_panic("integer arithmetic overflow");                            \
        }                                                                         \
        return r;                                                                 \
    }

#define LILA_DEFINE_SINT_EXTRA(suffix, T, UT, bits, min_val)                      \
    static inline T lila_shl_##suffix(T a, T shift) {                             \
        if (shift < 0 || shift >= (T)(bits)) {                                    \
            lila_panic("shift amount out of range");                              \
        }                                                                         \
        return (T)((UT)a << (unsigned)shift);                                     \
    }                                                                             \
    static inline T lila_shr_##suffix(T a, T shift) {                             \
        if (shift < 0 || shift >= (T)(bits)) {                                    \
            lila_panic("shift amount out of range");                              \
        }                                                                         \
        return (T)((UT)a >> (unsigned)shift);                                     \
    }                                                                             \
    static inline T lila_neg_##suffix(T a) {                                      \
        if (a == (min_val)) {                                                     \
            lila_panic("integer arithmetic overflow");                            \
        }                                                                         \
        return (T)(-a);                                                           \
    }                                                                             \
    static inline T lila_div_##suffix(T a, T b) {                                 \
        if (b == 0) {                                                             \
            lila_panic("division by zero");                                       \
        }                                                                         \
        if (a == (min_val) && b == (T)(-1)) {                                     \
            lila_panic("integer arithmetic overflow");                            \
        }                                                                         \
        return (T)(a / b);                                                        \
    }                                                                             \
    static inline T lila_mod_##suffix(T a, T b) {                                 \
        if (b == 0) {                                                             \
            lila_panic("division by zero");                                       \
        }                                                                         \
        if (a == (min_val) && b == (T)(-1)) {                                     \
            lila_panic("integer arithmetic overflow");                            \
        }                                                                         \
        return (T)(a % b);                                                        \
    }

#define LILA_DEFINE_UINT_EXTRA(suffix, T, bits)                                   \
    static inline T lila_shl_##suffix(T a, T shift) {                             \
        if (shift >= (T)(bits)) {                                                 \
            lila_panic("shift amount out of range");                              \
        }                                                                         \
        return (T)(a << (unsigned)shift);                                         \
    }                                                                             \
    static inline T lila_shr_##suffix(T a, T shift) {                             \
        if (shift >= (T)(bits)) {                                                 \
            lila_panic("shift amount out of range");                              \
        }                                                                         \
        return (T)(a >> (unsigned)shift);                                         \
    }                                                                             \
    static inline T lila_div_##suffix(T a, T b) {                                 \
        if (b == 0) {                                                             \
            lila_panic("division by zero");                                       \
        }                                                                         \
        return (T)(a / b);                                                        \
    }                                                                             \
    static inline T lila_mod_##suffix(T a, T b) {                                 \
        if (b == 0) {                                                             \
            lila_panic("division by zero");                                       \
        }                                                                         \
        return (T)(a % b);                                                        \
    }

LILA_DEFINE_INT_ARITH(i8, int8_t)
LILA_DEFINE_INT_ARITH(i16, int16_t)
LILA_DEFINE_INT_ARITH(i32, int32_t)
LILA_DEFINE_INT_ARITH(i64, int64_t)
LILA_DEFINE_INT_ARITH(u8, uint8_t)
LILA_DEFINE_INT_ARITH(u16, uint16_t)
LILA_DEFINE_INT_ARITH(u32, uint32_t)
LILA_DEFINE_INT_ARITH(u64, uint64_t)

LILA_DEFINE_SINT_EXTRA(i8, int8_t, uint8_t, 8, INT8_MIN)
LILA_DEFINE_SINT_EXTRA(i16, int16_t, uint16_t, 16, INT16_MIN)
LILA_DEFINE_SINT_EXTRA(i32, int32_t, uint32_t, 32, INT32_MIN)
LILA_DEFINE_SINT_EXTRA(i64, int64_t, uint64_t, 64, INT64_MIN)

LILA_DEFINE_UINT_EXTRA(u8, uint8_t, 8)
LILA_DEFINE_UINT_EXTRA(u16, uint16_t, 16)
LILA_DEFINE_UINT_EXTRA(u32, uint32_t, 32)
LILA_DEFINE_UINT_EXTRA(u64, uint64_t, 64)

static inline float lila_fdiv_f32(float a, float b) {
    if (b == 0.0f) {
        lila_panic("division by zero");
    }
    return a / b;
}

static inline double lila_fdiv_f64(double a, double b) {
    if (b == 0.0) {
        lila_panic("division by zero");
    }
    return a / b;
}

/* Checked integer-to-integer conversions (warning-free under -Wtype-limits). */
#define LILA_DEFINE_ICONV_EXACT(from_s, FT, to_s, TT)          \
    static inline TT lila_conv_##from_s##_to_##to_s(FT v) {    \
        return (TT)v;                                          \
    }

#define LILA_DEFINE_ICONV_NARROW_S(from_s, FT, to_s, TT, tmin, tmax) \
    static inline TT lila_conv_##from_s##_to_##to_s(FT v) {          \
        if (v < (FT)(tmin) || v > (FT)(tmax)) {                      \
            lila_panic("numeric conversion overflowed");             \
        }                                                            \
        return (TT)v;                                                \
    }

#define LILA_DEFINE_ICONV_NONNEG(from_s, FT, to_s, TT)         \
    static inline TT lila_conv_##from_s##_to_##to_s(FT v) {    \
        if (v < 0) {                                           \
            lila_panic("numeric conversion overflowed");       \
        }                                                      \
        return (TT)v;                                          \
    }

#define LILA_DEFINE_ICONV_SU_NARROW(from_s, FT, to_s, TT, tmax) \
    static inline TT lila_conv_##from_s##_to_##to_s(FT v) {     \
        if (v < 0 || v > (FT)(tmax)) {                          \
            lila_panic("numeric conversion overflowed");        \
        }                                                       \
        return (TT)v;                                           \
    }

#define LILA_DEFINE_ICONV_MAX(from_s, FT, to_s, TT, tmax)      \
    static inline TT lila_conv_##from_s##_to_##to_s(FT v) {    \
        if (v > (FT)(tmax)) {                                  \
            lila_panic("numeric conversion overflowed");       \
        }                                                      \
        return (TT)v;                                          \
    }

/* From Int8 */
LILA_DEFINE_ICONV_EXACT(i8, int8_t, i8, int8_t)
LILA_DEFINE_ICONV_EXACT(i8, int8_t, i16, int16_t)
LILA_DEFINE_ICONV_EXACT(i8, int8_t, i32, int32_t)
LILA_DEFINE_ICONV_EXACT(i8, int8_t, i64, int64_t)
LILA_DEFINE_ICONV_NONNEG(i8, int8_t, u8, uint8_t)
LILA_DEFINE_ICONV_NONNEG(i8, int8_t, u16, uint16_t)
LILA_DEFINE_ICONV_NONNEG(i8, int8_t, u32, uint32_t)
LILA_DEFINE_ICONV_NONNEG(i8, int8_t, u64, uint64_t)

/* From Int16 */
LILA_DEFINE_ICONV_NARROW_S(i16, int16_t, i8, int8_t, INT8_MIN, INT8_MAX)
LILA_DEFINE_ICONV_EXACT(i16, int16_t, i16, int16_t)
LILA_DEFINE_ICONV_EXACT(i16, int16_t, i32, int32_t)
LILA_DEFINE_ICONV_EXACT(i16, int16_t, i64, int64_t)
LILA_DEFINE_ICONV_SU_NARROW(i16, int16_t, u8, uint8_t, UINT8_MAX)
LILA_DEFINE_ICONV_NONNEG(i16, int16_t, u16, uint16_t)
LILA_DEFINE_ICONV_NONNEG(i16, int16_t, u32, uint32_t)
LILA_DEFINE_ICONV_NONNEG(i16, int16_t, u64, uint64_t)

/* From Int32 */
LILA_DEFINE_ICONV_NARROW_S(i32, int32_t, i8, int8_t, INT8_MIN, INT8_MAX)
LILA_DEFINE_ICONV_NARROW_S(i32, int32_t, i16, int16_t, INT16_MIN, INT16_MAX)
LILA_DEFINE_ICONV_EXACT(i32, int32_t, i32, int32_t)
LILA_DEFINE_ICONV_EXACT(i32, int32_t, i64, int64_t)
LILA_DEFINE_ICONV_SU_NARROW(i32, int32_t, u8, uint8_t, UINT8_MAX)
LILA_DEFINE_ICONV_SU_NARROW(i32, int32_t, u16, uint16_t, UINT16_MAX)
LILA_DEFINE_ICONV_NONNEG(i32, int32_t, u32, uint32_t)
LILA_DEFINE_ICONV_NONNEG(i32, int32_t, u64, uint64_t)

/* From Int64 */
LILA_DEFINE_ICONV_NARROW_S(i64, int64_t, i8, int8_t, INT8_MIN, INT8_MAX)
LILA_DEFINE_ICONV_NARROW_S(i64, int64_t, i16, int16_t, INT16_MIN, INT16_MAX)
LILA_DEFINE_ICONV_NARROW_S(i64, int64_t, i32, int32_t, INT32_MIN, INT32_MAX)
LILA_DEFINE_ICONV_EXACT(i64, int64_t, i64, int64_t)
LILA_DEFINE_ICONV_SU_NARROW(i64, int64_t, u8, uint8_t, UINT8_MAX)
LILA_DEFINE_ICONV_SU_NARROW(i64, int64_t, u16, uint16_t, UINT16_MAX)
LILA_DEFINE_ICONV_SU_NARROW(i64, int64_t, u32, uint32_t, UINT32_MAX)
LILA_DEFINE_ICONV_NONNEG(i64, int64_t, u64, uint64_t)

/* From UInt8 */
LILA_DEFINE_ICONV_MAX(u8, uint8_t, i8, int8_t, INT8_MAX)
LILA_DEFINE_ICONV_EXACT(u8, uint8_t, i16, int16_t)
LILA_DEFINE_ICONV_EXACT(u8, uint8_t, i32, int32_t)
LILA_DEFINE_ICONV_EXACT(u8, uint8_t, i64, int64_t)
LILA_DEFINE_ICONV_EXACT(u8, uint8_t, u8, uint8_t)
LILA_DEFINE_ICONV_EXACT(u8, uint8_t, u16, uint16_t)
LILA_DEFINE_ICONV_EXACT(u8, uint8_t, u32, uint32_t)
LILA_DEFINE_ICONV_EXACT(u8, uint8_t, u64, uint64_t)

/* From UInt16 */
LILA_DEFINE_ICONV_MAX(u16, uint16_t, i8, int8_t, INT8_MAX)
LILA_DEFINE_ICONV_MAX(u16, uint16_t, i16, int16_t, INT16_MAX)
LILA_DEFINE_ICONV_EXACT(u16, uint16_t, i32, int32_t)
LILA_DEFINE_ICONV_EXACT(u16, uint16_t, i64, int64_t)
LILA_DEFINE_ICONV_MAX(u16, uint16_t, u8, uint8_t, UINT8_MAX)
LILA_DEFINE_ICONV_EXACT(u16, uint16_t, u16, uint16_t)
LILA_DEFINE_ICONV_EXACT(u16, uint16_t, u32, uint32_t)
LILA_DEFINE_ICONV_EXACT(u16, uint16_t, u64, uint64_t)

/* From UInt32 */
LILA_DEFINE_ICONV_MAX(u32, uint32_t, i8, int8_t, INT8_MAX)
LILA_DEFINE_ICONV_MAX(u32, uint32_t, i16, int16_t, INT16_MAX)
LILA_DEFINE_ICONV_MAX(u32, uint32_t, i32, int32_t, INT32_MAX)
LILA_DEFINE_ICONV_EXACT(u32, uint32_t, i64, int64_t)
LILA_DEFINE_ICONV_MAX(u32, uint32_t, u8, uint8_t, UINT8_MAX)
LILA_DEFINE_ICONV_MAX(u32, uint32_t, u16, uint16_t, UINT16_MAX)
LILA_DEFINE_ICONV_EXACT(u32, uint32_t, u32, uint32_t)
LILA_DEFINE_ICONV_EXACT(u32, uint32_t, u64, uint64_t)

/* From UInt64 */
LILA_DEFINE_ICONV_MAX(u64, uint64_t, i8, int8_t, INT8_MAX)
LILA_DEFINE_ICONV_MAX(u64, uint64_t, i16, int16_t, INT16_MAX)
LILA_DEFINE_ICONV_MAX(u64, uint64_t, i32, int32_t, INT32_MAX)
LILA_DEFINE_ICONV_MAX(u64, uint64_t, i64, int64_t, INT64_MAX)
LILA_DEFINE_ICONV_MAX(u64, uint64_t, u8, uint8_t, UINT8_MAX)
LILA_DEFINE_ICONV_MAX(u64, uint64_t, u16, uint16_t, UINT16_MAX)
LILA_DEFINE_ICONV_MAX(u64, uint64_t, u32, uint32_t, UINT32_MAX)
LILA_DEFINE_ICONV_EXACT(u64, uint64_t, u64, uint64_t)

/* Checked float-to-integer conversions (matches VMIntrinsicsAndArithmetic.convertFloatToInt). */
static inline int8_t lila_conv_f64_to_i8(double d) {
    if (!isfinite(d)) lila_panic("numeric conversion overflowed");
    double t = trunc(d);
    if (t < -128.0 || t > 127.0) lila_panic("numeric conversion overflowed");
    return (int8_t)t;
}
static inline int16_t lila_conv_f64_to_i16(double d) {
    if (!isfinite(d)) lila_panic("numeric conversion overflowed");
    double t = trunc(d);
    if (t < -32768.0 || t > 32767.0) lila_panic("numeric conversion overflowed");
    return (int16_t)t;
}
static inline int32_t lila_conv_f64_to_i32(double d) {
    if (!isfinite(d)) lila_panic("numeric conversion overflowed");
    double t = trunc(d);
    if (t < -2147483648.0 || t > 2147483647.0) lila_panic("numeric conversion overflowed");
    return (int32_t)t;
}
static inline int64_t lila_conv_f64_to_i64(double d) {
    if (!isfinite(d)) lila_panic("numeric conversion overflowed");
    double t = trunc(d);
    if (t < -9223372036854775808.0 || t >= 9223372036854775808.0) lila_panic("numeric conversion overflowed");
    return (int64_t)t;
}
static inline uint8_t lila_conv_f64_to_u8(double d) {
    if (!isfinite(d)) lila_panic("numeric conversion overflowed");
    double t = trunc(d);
    if (d < 0.0 || t > 255.0) lila_panic("numeric conversion overflowed");
    return (uint8_t)t;
}
static inline uint16_t lila_conv_f64_to_u16(double d) {
    if (!isfinite(d)) lila_panic("numeric conversion overflowed");
    double t = trunc(d);
    if (d < 0.0 || t > 65535.0) lila_panic("numeric conversion overflowed");
    return (uint16_t)t;
}
static inline uint32_t lila_conv_f64_to_u32(double d) {
    if (!isfinite(d)) lila_panic("numeric conversion overflowed");
    double t = trunc(d);
    if (d < 0.0 || t > 4294967295.0) lila_panic("numeric conversion overflowed");
    return (uint32_t)t;
}
static inline uint64_t lila_conv_f64_to_u64(double d) {
    if (!isfinite(d)) lila_panic("numeric conversion overflowed");
    double t = trunc(d);
    if (d < 0.0 || t >= 18446744073709551616.0) lila_panic("numeric conversion overflowed");
    return (uint64_t)t;
}
static inline float lila_conv_f64_to_f32(double d) {
    float f = (float)d;
    if (isfinite(d) && !isfinite(f)) {
        lila_panic("numeric conversion overflowed");
    }
    return f;
}

static inline int8_t lila_conv_f32_to_i8(float f) { return lila_conv_f64_to_i8((double)f); }
static inline int16_t lila_conv_f32_to_i16(float f) { return lila_conv_f64_to_i16((double)f); }
static inline int32_t lila_conv_f32_to_i32(float f) { return lila_conv_f64_to_i32((double)f); }
static inline int64_t lila_conv_f32_to_i64(float f) { return lila_conv_f64_to_i64((double)f); }
static inline uint8_t lila_conv_f32_to_u8(float f) { return lila_conv_f64_to_u8((double)f); }
static inline uint16_t lila_conv_f32_to_u16(float f) { return lila_conv_f64_to_u16((double)f); }
static inline uint32_t lila_conv_f32_to_u32(float f) { return lila_conv_f64_to_u32((double)f); }
static inline uint64_t lila_conv_f32_to_u64(float f) { return lila_conv_f64_to_u64((double)f); }

/* ========================================================================= */
/* Heap Boxes, Capture Cells, and Closures                                   */
/* ========================================================================= */

typedef struct LilaBoxHeader {
    _Atomic uint32_t rc;
    uint8_t cleaned_up;
} LilaBoxHeader;

typedef struct LilaCellHeader {
    _Atomic uint32_t rc;
    uint8_t value_dropped;
    uint8_t is_owned_move;
    uint32_t payload_offset;
    void (*drop_fn)(void* value_ptr);
    void (*trace_fn)(void* value_ptr, LilaRegion* target, uint64_t epoch);
} LilaCellHeader;

LilaCellHeader* lila_cell_alloc(
    size_t total_size,
    uint32_t payload_offset,
    void (*drop_fn)(void* value_ptr),
    void (*trace_fn)(void* value_ptr, LilaRegion* target, uint64_t epoch)
);
LilaCellHeader* lila_cell_retain(LilaCellHeader* cell);
void lila_cell_release(LilaCellHeader* cell);

typedef struct LilaClosureEnv {
    _Atomic uint32_t rc;
    size_t count;
    LilaCellHeader* cells[];
} LilaClosureEnv;

typedef struct LilaClosure {
    void* fn;
    LilaClosureEnv* env;
} LilaClosure;

LilaClosureEnv* lila_closure_env_alloc(size_t count);
LilaClosure lila_closure_retain(LilaClosure c);
void lila_closure_release(LilaClosure* c, bool drop_owned_cells);
void lila_closure_release_unique(LilaClosure* c, bool drop_owned_cells);
void lila_closure_trace(const LilaClosure* c, LilaRegion* target, uint64_t epoch);

/* ========================================================================= */
/* Per-Instance Isolated Object Region Heap & Shadow-Root Mark-Sweep GC      */
/* ========================================================================= */

struct LilaRegionSlotHeader {
    struct LilaRegionSlotHeader* next;
    LilaRegion* owner_region;
    uint32_t payload_offset;
    uint8_t alive;
    uint64_t mark_epoch;
    void (*trace_fn)(void* payload, LilaRegion* target, uint64_t epoch);
    void (*drop_fn)(void* payload);
};

struct LilaRegion {
    LilaRegionSlotHeader* slots;
    size_t live_count;
    size_t allocations_since_gc;
};

static inline void* lila_slot_payload(LilaRegionSlotHeader* hdr) {
    return (void*)((char*)hdr + hdr->payload_offset);
}

typedef struct LilaGcRootEntry {
    void* addr;
    void (*trace_fn)(void* addr, LilaRegion* target, uint64_t epoch);
} LilaGcRootEntry;

typedef struct LilaGcRootFrame {
    struct LilaGcRootFrame* prev;
    size_t count;
    LilaGcRootEntry* entries;
} LilaGcRootFrame;

typedef struct LilaGcGlobalRoot {
    void* addr;
    bool* moved_flag;
    void (*trace_fn)(void* addr, LilaRegion* target, uint64_t epoch);
} LilaGcGlobalRoot;

LilaRegion* lila_region_create(void);
void lila_region_push(LilaRegion* r);
void lila_region_pop(void);
int64_t lila_region_stack_depth(void);
void lila_region_stack_restore(int64_t depth);
LilaRegion* lila_region_top(void);
LilaRegionSlotHeader* lila_region_alloc_slot(
    LilaRegion* r,
    size_t total_size,
    uint32_t payload_offset,
    void (*trace_fn)(void* payload, LilaRegion* target, uint64_t epoch),
    void (*drop_fn)(void* payload)
);
void lila_region_check_alive(const LilaRegionSlotHeader* hdr);
void lila_region_maybe_gc(LilaRegion* r);
void lila_region_mark_slot(LilaRegionSlotHeader* hdr, LilaRegion* target, uint64_t epoch);
void lila_region_collect(LilaRegion* target);
void lila_region_dispose(LilaRegion* r);

void lila_gc_push_frame(LilaGcRootFrame* frame);
void lila_gc_pop_frame(void);
void lila_gc_register_globals(const LilaGcGlobalRoot* globals, size_t count);

/* ========================================================================= */
/* Refcounted Buffer Container (Atomic RC + COW + Sparse Init Flags)         */
/* ========================================================================= */

typedef struct LilaBuffer {
    _Atomic uint32_t rc;
    int64_t capacity;
    size_t elem_size;
    uint8_t* init_flags;
    void* data;
    void (*elem_retain_fn)(void* elem_ptr);
    void (*elem_drop_fn)(void* elem_ptr);
    void (*elem_trace_fn)(void* elem_ptr, LilaRegion* target, uint64_t epoch);
} LilaBuffer;

LilaBuffer* lila_buffer_alloc(
    int64_t capacity,
    size_t elem_size,
    void (*elem_retain_fn)(void* elem_ptr),
    void (*elem_drop_fn)(void* elem_ptr),
    void (*elem_trace_fn)(void* elem_ptr, LilaRegion* target, uint64_t epoch)
);
LilaBuffer* lila_buffer_empty(void);
LilaBuffer** lila_buffer_empty_ref(void);
LilaBuffer* lila_buffer_retain(LilaBuffer* buf);
void lila_buffer_release(LilaBuffer* buf);
void lila_buffer_trace(LilaBuffer* buf, LilaRegion* target, uint64_t epoch);

LilaBuffer* lila_buffer_ensure_unique(LilaBuffer** buf_ptr);
int64_t lila_buffer_len(const LilaBuffer* buf);
const void* lila_buffer_get_ptr(const LilaBuffer* buf, int64_t idx);
void* lila_buffer_at_mut_ptr(LilaBuffer** buf_ptr, int64_t idx);
void lila_buffer_set_mut(LilaBuffer** buf_ptr, int64_t idx, const void* elem_ptr, bool retain_new);
LilaBuffer* lila_buffer_set_val(LilaBuffer* buf, int64_t idx, const void* elem_ptr, bool retain_new);
void lila_buffer_clear_mut(LilaBuffer** buf_ptr, int64_t idx);
LilaBuffer* lila_buffer_clear_val(LilaBuffer* buf, int64_t idx);
void lila_buffer_swap(LilaBuffer** buf_ptr, int64_t i, int64_t j);
void lila_buffer_resize(LilaBuffer** buf_ptr, int64_t len, int64_t new_cap);
void lila_buffer_take(LilaBuffer** buf_ptr, int64_t idx, void* out_elem);
void lila_buffer_shift_right(LilaBuffer** buf_ptr, int64_t from_idx, int64_t len);
void lila_buffer_shift_left(LilaBuffer** buf_ptr, int64_t from_idx, int64_t len);
LilaBuffer** lila_buffer_mut_dup(LilaBuffer** buf_ptr);

/* Shared move-root range operations (disjoint MoveSlice ranges; no COW). */
LilaBuffer* lila_move_root_detach(LilaBuffer** storage_ptr, int64_t* len_ptr, int64_t* cap_ptr, LilaBuffer* replacement);
void lila_move_root_take(LilaBuffer* buf, int64_t idx, void* out_elem);
void lila_move_root_clear(LilaBuffer* buf, int64_t idx);
const void* lila_move_root_at(LilaBuffer* buf, int64_t idx);

LilaString* lila_buffer_format_window(
    const LilaBuffer* buf,
    int64_t offset,
    int64_t len,
    LilaString* (*fmt_elem)(const void* elem_ptr)
);
bool lila_buffer_eq_window(
    const LilaBuffer* a,
    int64_t off_a,
    const LilaBuffer* b,
    int64_t off_b,
    int64_t len,
    bool (*eq_elem)(const void* a_ptr, const void* b_ptr)
);

/* ========================================================================= */
/* POSIX Host OS Intrinsics (Stage 3b: fs, env, time, random)                */
/* ========================================================================= */

typedef enum {
    LILA_FS_ERR_NOT_FOUND = 0,
    LILA_FS_ERR_PERMISSION_DENIED = 1,
    LILA_FS_ERR_ALREADY_EXISTS = 2,
    LILA_FS_ERR_IS_DIRECTORY = 3,
    LILA_FS_ERR_NOT_DIRECTORY = 4,
    LILA_FS_ERR_INVALID_UTF8 = 5,
    LILA_FS_ERR_IO_FAILURE = 6
} LilaFsErrorCode;

typedef struct {
    bool ok;
    LilaFsErrorCode err_code;
    LilaString* value; /* ok ? text : detail/path */
} LilaFsTextRes;

typedef struct {
    bool ok;
    LilaFsErrorCode err_code;
    LilaString* err_detail; /* !ok ? detail/path : NULL */
} LilaFsVoidRes;

typedef struct {
    bool ok;
    LilaFsErrorCode err_code;
    LilaString* err_detail; /* !ok ? detail/path : NULL */
    LilaBuffer* entries;    /* ok ? Buffer<LilaString*> : NULL */
} LilaFsListRes;

LilaFsTextRes lila_fs_read_text(const LilaString* path);
LilaFsVoidRes lila_fs_write_text(const LilaString* path, const LilaString* contents);
LilaFsVoidRes lila_fs_append_text(const LilaString* path, const LilaString* contents);
bool lila_fs_exists(const LilaString* path);
bool lila_fs_is_file(const LilaString* path);
bool lila_fs_is_dir(const LilaString* path);
LilaFsVoidRes lila_fs_remove_file(const LilaString* path);
LilaFsVoidRes lila_fs_remove_dir(const LilaString* path);
LilaFsVoidRes lila_fs_create_dir_all(const LilaString* path);
LilaFsListRes lila_fs_list_dir(const LilaString* path);

LilaString* lila_env_get(const LilaString* name);
bool lila_env_set(const LilaString* name, const LilaString* value);
bool lila_env_unset(const LilaString* name);
LilaBuffer* lila_env_args(void);
LilaString* lila_env_cwd(void);
LilaFsVoidRes lila_env_set_cwd(const LilaString* path);

int64_t lila_time_now_unix_nanos(void);
int64_t lila_time_monotonic_nanos(void);
void lila_time_sleep_millis(int64_t ms);
uint64_t lila_rand_u64(void);

/* ========================================================================= */
/* Concurrency Runtime: Synchronized Objects, Invocations, Threads, Channels */
/* ========================================================================= */

typedef struct LilaSyncHeader {
    _Atomic uint32_t rc;
    pthread_mutex_t monitor;
    pthread_mutex_t fields_lock;
    void (*drop_fn)(void* self);
    void (*trace_fn)(void* self, LilaRegion* target, uint64_t epoch);
} LilaSyncHeader;

void lila_sync_init_header(
    LilaSyncHeader* hdr,
    void (*drop_fn)(void* self),
    void (*trace_fn)(void* self, LilaRegion* target, uint64_t epoch)
);
void* lila_sync_retain(void* sync_obj);
void lila_sync_release(void* sync_obj);
void lila_monitor_enter(void* sync_obj);
void lila_monitor_exit(void* sync_obj);
void lila_sync_fields_lock(void* sync_obj);
void lila_sync_fields_unlock(void* sync_obj);

typedef struct LilaInvocation {
    pthread_mutex_t lock;
    bool consumed;
    void* payload;
    void (*run_fn)(void* payload, void* out_result);
    void (*drop_unconsumed_fn)(void* payload);
    void (*drop_result_fn)(void* result_ptr);
    size_t result_size;
} LilaInvocation;

LilaInvocation* lila_invocation_create(
    void* payload,
    void (*run_fn)(void* payload, void* out_result),
    void (*drop_unconsumed_fn)(void* payload),
    void (*drop_result_fn)(void* result_ptr),
    size_t result_size
);
void lila_invocation_execute(LilaInvocation* inv, void* out_result);
void lila_invocation_drop(LilaInvocation* inv);

typedef struct LilaThreadHandle LilaThreadHandle;

LilaThreadHandle* lila_thread_spawn(LilaInvocation* inv);
LilaThreadHandle* lila_thread_spawn_task(
    void* payload,
    void (*run_fn)(void* payload, void* out_result),
    void (*drop_unconsumed_fn)(void* payload),
    void (*drop_result_fn)(void* result_ptr),
    size_t result_size
);
void lila_thread_join(LilaThreadHandle* handle, void* out_result);
void lila_thread_handle_drop(LilaThreadHandle* handle);

/* Channels (std.channels: OneShot, SPSC, MPSC, MPMC). */
typedef enum {
    LILA_CHAN_FAMILY_ONESHOT = 0,
    LILA_CHAN_FAMILY_SPSC = 1,
    LILA_CHAN_FAMILY_MPSC = 2,
    LILA_CHAN_FAMILY_MPMC = 3
} LilaChanFamily;

typedef enum {
    LILA_CHAN_SEND_SENT = 0,
    LILA_CHAN_SEND_DISCONNECTED = 1
} LilaChanSendStatus;

typedef enum {
    LILA_CHAN_TRYSEND_SENT = 0,
    LILA_CHAN_TRYSEND_FULL = 1,
    LILA_CHAN_TRYSEND_DISCONNECTED = 2
} LilaChanTrySendStatus;

typedef enum {
    LILA_CHAN_RECV_VALUE = 0,
    LILA_CHAN_RECV_CLOSED = 1
} LilaChanRecvStatus;

typedef enum {
    LILA_CHAN_TRYRECV_VALUE = 0,
    LILA_CHAN_TRYRECV_EMPTY = 1,
    LILA_CHAN_TRYRECV_CLOSED = 2
} LilaChanTryRecvStatus;

typedef struct LilaChannelEndpoint LilaChannelEndpoint;

typedef struct {
    LilaChannelEndpoint* sender;
    LilaChannelEndpoint* receiver;
} LilaChannelPair;

LilaChannelPair lila_channel_create_pair(
    LilaChanFamily family,
    int64_t capacity,
    size_t elem_size,
    void (*drop_elem_fn)(void* elem_ptr)
);
LilaChannelEndpoint* lila_channel_endpoint_retain(LilaChannelEndpoint* ep);
void lila_channel_endpoint_release(LilaChannelEndpoint* ep);
LilaChannelEndpoint* lila_channel_mpsc_clone_sender(LilaChannelEndpoint* ep);
LilaChannelEndpoint* lila_channel_mpmc_clone_sender(LilaChannelEndpoint* ep);
LilaChannelEndpoint* lila_channel_mpmc_clone_receiver(LilaChannelEndpoint* ep);

LilaChanSendStatus lila_channel_oneshot_send(LilaChannelEndpoint* ep, const void* elem_ptr);
LilaChanSendStatus lila_channel_send(LilaChannelEndpoint* ep, const void* elem_ptr);
LilaChanTrySendStatus lila_channel_try_send(LilaChannelEndpoint* ep, const void* elem_ptr);
LilaChanRecvStatus lila_channel_recv(LilaChannelEndpoint* ep, void* out_elem);
LilaChanTryRecvStatus lila_channel_try_recv(LilaChannelEndpoint* ep, void* out_elem);
void lila_channel_close_sender(LilaChannelEndpoint* ep);
void lila_channel_close_receiver(LilaChannelEndpoint* ep);
bool lila_channel_sender_is_closed(LilaChannelEndpoint* ep);
bool lila_channel_receiver_is_closed(LilaChannelEndpoint* ep);

/* Thread-local trap frame (used by runtime trap capture and generated function unwinding). */
typedef struct LilaTrapFrame {
    jmp_buf env;
    struct LilaTrapFrame* prev;
    char* message;
} LilaTrapFrame;

void lila_trap_push(LilaTrapFrame* frame);
void lila_trap_pop(LilaTrapFrame* frame);
char* lila_trap_detach(LilaTrapFrame* frame);
_Noreturn void lila_trap_raise_owned(char* message);

/* Per-function guarded-drop stack entries used to unwind generated C frames on trap. */
typedef struct LilaDropGuard {
    void* slot;
    void (*drop_fn)(void*);
    bool* moved_flag;
} LilaDropGuard;

void lila_drop_guards_unwind(LilaDropGuard* guards, int64_t count);

/* Parallel pipeline control (std.parallel.pipe). */
typedef struct LilaPipeControl LilaPipeControl;

LilaPipeControl* lila_pipe_control_create(void);
LilaPipeControl* lila_pipe_control_retain(LilaPipeControl* ctrl);
void lila_pipe_control_release(LilaPipeControl* ctrl);
void lila_pipe_control_cancel(LilaPipeControl* ctrl);
bool lila_pipe_control_is_cancelled(LilaPipeControl* ctrl);
void lila_pipe_control_record_trap(LilaPipeControl* ctrl, const char* msg);
void lila_pipe_control_record_sink_trap(LilaPipeControl* ctrl, const char* msg);
void lila_pipe_control_throw_if_trapped(LilaPipeControl* ctrl);
void lila_pipe_control_drain_aborted(LilaPipeControl* ctrl);
void lila_pipe_control_register_channel(LilaPipeControl* ctrl, LilaChannelEndpoint* ep);
void lila_pipe_control_attach_last_receiver_cancel(LilaPipeControl* ctrl, LilaChannelEndpoint* ep);
LilaChanRecvStatus lila_channel_recv_abortable(LilaPipeControl* ctrl, LilaChannelEndpoint* ep, void* out_elem);
LilaThreadHandle* lila_pipe_spawn(LilaPipeControl* ctrl, LilaInvocation* inv);

/* Non-ambient parallel worker pool & scoped runner (std.parallel Core & Layers 1-2). */
typedef struct LilaParallelTask LilaParallelTask;

int64_t lila_parallel_worker_count(void);
LilaParallelTask* lila_parallel_task_retain(LilaParallelTask* task);
void lila_parallel_task_release(LilaParallelTask* task);
LilaParallelTask* lila_parallel_offload(LilaInvocation* inv);
LilaParallelTask* lila_parallel_run_inline(LilaInvocation* inv);
LilaParallelTask* lila_parallel_offload_task(
    void* payload,
    void (*run_fn)(void* payload, void* out_result),
    void (*drop_unconsumed_fn)(void* payload),
    void (*drop_result_fn)(void* result_ptr),
    size_t result_size
);
LilaParallelTask* lila_parallel_run_inline_task(
    void* payload,
    void (*run_fn)(void* payload, void* out_result),
    void (*drop_unconsumed_fn)(void* payload),
    void (*drop_result_fn)(void* result_ptr),
    size_t result_size
);
void lila_parallel_wait(LilaParallelTask* task);
bool lila_parallel_has_trap(LilaParallelTask* task);
_Noreturn void lila_parallel_rethrow(LilaParallelTask* task);
void lila_parallel_take_result(LilaParallelTask* task, void* out_result);
void lila_parallel_pending_drop(LilaParallelTask* task);
void lila_parallel_scoped_run(
    int64_t chunk_count,
    void (*run_chunk_fn)(void* ctx, int64_t chunk_idx),
    void (*drop_chunk_fn)(void* ctx, int64_t chunk_idx),
    void* ctx
);

/* Batch-pipeline chunk runner (std.parallel.batch). */
bool lila_parallel_batch_should_stop(void);
void lila_parallel_batch_mark_decisive(void);
int64_t lila_parallel_batch_run_scoped(
    int64_t chunk_count,
    void (*run_chunk_fn)(void* ctx, int64_t chunk_idx),
    void (*drop_chunk_fn)(void* ctx, int64_t chunk_idx),
    void (*destroy_fn)(void* ctx),
    void* ctx
);

#ifdef __cplusplus
}
#endif

#endif /* LILA_RUNTIME_H */
