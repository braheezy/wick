// Private compatibility surface for libslirp v4.9.8 src/{util,ip,ip6,tcp}.h.
// The library's public libslirp.h has no GLib types. Never install this header.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>

#define G_OS_UNIX 1
#define G_BIG_ENDIAN __ORDER_BIG_ENDIAN__
#define G_LITTLE_ENDIAN __ORDER_LITTLE_ENDIAN__
#define G_BYTE_ORDER __BYTE_ORDER__
#define GLIB_SIZEOF_VOID_P __SIZEOF_POINTER__
#define G_N_ELEMENTS(a) (sizeof(a) / sizeof((a)[0]))
#define G_STATIC_ASSERT(expr) _Static_assert((expr), #expr)
#define G_GNUC_PRINTF(f, a) __attribute__((format(printf, f, a)))
#define G_UNLIKELY(expr) __builtin_expect(!!(expr), 0)

#define g_debug(...) do { fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); } while (0)
#define g_warning g_debug
#define g_critical g_debug
#define g_error(...) do { g_critical(__VA_ARGS__); abort(); } while (0)
#define g_assert(expr) do { if (!(expr)) g_error("libslirp: %s", #expr); } while (0)
#define g_assert_not_reached() g_error("libslirp: unreachable")
#define g_warn_if_fail(expr) do { if (!(expr)) g_warning("libslirp: %s", #expr); } while (0)
#define g_warn_if_reached() g_warning("libslirp: unexpected path")
#define g_return_if_fail(expr) do { if (!(expr)) return; } while (0)
#define g_return_val_if_fail(expr, value) do { if (!(expr)) return (value); } while (0)

#define g_snprintf snprintf
#define g_vsnprintf vsnprintf
#define g_strlcpy strlcpy
#define g_strerror strerror
#define g_ascii_strcasecmp strcasecmp
#define g_str_has_prefix(s, prefix) (strncmp((s), (prefix), strlen(prefix)) == 0)
#define g_strstr_len(s, len, needle) strnstr((s), (needle), (len))
#define g_free free
#define g_getenv getenv

void *wick_slirp_realloc(void *ptr, size_t size);
void *wick_slirp_calloc(size_t count, size_t size);
char *wick_slirp_strdup(const char *s);
#define g_malloc(n) wick_slirp_realloc(NULL, (n))
#define g_malloc0(n) wick_slirp_calloc(1, (n))
#define g_realloc wick_slirp_realloc
#define g_strdup wick_slirp_strdup
#define g_new(type, n) ((type *)wick_slirp_calloc((n), sizeof(type)))
#define g_new0 g_new

// Darwin's generator needs no per-stack state. All ranges in socket.c and
// ip6_icmp.c have constant positive bounds and an exclusive upper bound.
typedef void GRand;
#define g_rand_new() NULL
#define g_rand_free(rng) ((void)(rng))
#define g_rand_int_range(rng, low, high) ((low) + arc4random_uniform((high) - (low)))

typedef char **GStrv;
typedef struct { const char *key; unsigned int value; } GDebugKey;
size_t wick_slirp_strv_length(GStrv strings);
unsigned int wick_slirp_debug(const char *s, const GDebugKey *keys, size_t count);
#define g_strv_length wick_slirp_strv_length
#define g_parse_debug_string wick_slirp_debug
