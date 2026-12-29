#include "dnix_cxx_script_fixture.h"

#include <string>

/* Written while the library builds, by src/generate.c. */
#include "table.h"

extern "C" {
/* From the static library: src/helper.c, and a file that reaches the
 * compiler on standard input. Neither is exported. */
int dnix_script_helper_add(int a, int b);
const char *dnix_script_piped_file(void);
}

extern "C" int32_t dnix_cxx_script_fixture_square(int32_t n) {
  if (n < 0 || n >= DNIX_SCRIPT_TABLE_SIZE) return -1;
  return dnix_script_helper_add(dnix_script_table[n], 0);
}

extern "C" const char *dnix_cxx_script_fixture_describe(void) {
  static const std::string text =
      std::string("built from ") + __FILE__ + " and " + dnix_script_piped_file();
  return text.c_str();
}
