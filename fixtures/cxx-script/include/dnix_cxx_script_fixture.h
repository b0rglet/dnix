#ifndef DNIX_CXX_SCRIPT_FIXTURE_H
#define DNIX_CXX_SCRIPT_FIXTURE_H

#include <stdint.h>

#if defined(_WIN32)
#define DNIX_CXX_SCRIPT_FIXTURE_EXPORT __declspec(dllexport)
#else
#define DNIX_CXX_SCRIPT_FIXTURE_EXPORT __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* The square of `n`, from a table that a program built for the build
 * machine wrote, or -1 when the table does not reach that far. */
DNIX_CXX_SCRIPT_FIXTURE_EXPORT int32_t dnix_cxx_script_fixture_square(int32_t n);

/* The names the compiler recorded for this library's sources, to check
 * that none is the build host's. */
DNIX_CXX_SCRIPT_FIXTURE_EXPORT const char *dnix_cxx_script_fixture_describe(void);

#ifdef __cplusplus
}
#endif

#endif
