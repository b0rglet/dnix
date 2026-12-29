#include "dnix_cxx_fixture.h"

/* From the unpacked archive; sha256.c beside it in the build is the file
 * fetched on its own. Its BYTE and WORD are kept out of the C++ half, where
 * a platform header may define its own. */
#include "sha256.h"

void dnix_cxx_fixture_digest(const unsigned char *data, size_t length, unsigned char digest[32]) {
  SHA256_CTX context;
  sha256_init(&context);
  sha256_update(&context, data, length);
  sha256_final(&context, digest);
}
