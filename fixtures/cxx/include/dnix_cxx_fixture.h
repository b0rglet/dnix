#ifndef DNIX_CXX_FIXTURE_H
#define DNIX_CXX_FIXTURE_H

#include <stddef.h>
#include <stdint.h>

#if defined(_WIN32)
#define DNIX_CXX_FIXTURE_EXPORT __declspec(dllexport)
#else
#define DNIX_CXX_FIXTURE_EXPORT __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* The sum of `count` values, each added on a thread of its own. */
DNIX_CXX_FIXTURE_EXPORT int32_t dnix_cxx_fixture_sum(const int32_t *values, int32_t count);

/* `value`, or -1 when it is negative: an exception is thrown and caught. */
DNIX_CXX_FIXTURE_EXPORT int32_t dnix_cxx_fixture_checked(int32_t value);

/* The number of sides of the shape with that many, found through RTTI. */
DNIX_CXX_FIXTURE_EXPORT int32_t dnix_cxx_fixture_sides(int32_t sides);

/* The SHA-256 of a string in hex, computed by the pinned C source. */
DNIX_CXX_FIXTURE_EXPORT const char *dnix_cxx_fixture_sha256(const char *text);

/* The greeting the build was configured with and the path the compiler
 * recorded for this file, to check that neither names the build host. */
DNIX_CXX_FIXTURE_EXPORT const char *dnix_cxx_fixture_describe(void);

/* Not exported: the C half, which alone sees the pinned header. */
void dnix_cxx_fixture_digest(const unsigned char *data, size_t length, unsigned char digest[32]);

#ifdef __cplusplus
}
#endif

#endif
