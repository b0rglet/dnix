/* Runs on the machine that builds and writes the table the library is
 * compiled with, as a code generator does. */
#include <stdio.h>

int main(void) {
  int n;
  printf("#define DNIX_SCRIPT_TABLE_SIZE 16\n");
  printf("static const int dnix_script_table[DNIX_SCRIPT_TABLE_SIZE] = {");
  for (n = 0; n < 16; n++) printf("%s%d", n ? ", " : "", n * n);
  printf("};\n");
  return 0;
}
