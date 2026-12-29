/* Nothing sets this function's visibility, so a library that links it from
 * an archive exports it unless the link says otherwise. */
int dnix_script_helper_add(int a, int b) { return a + b; }
