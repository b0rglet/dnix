# Included by the CMake build dnix runs, after the project's first project()
# call. A shared library is named lib<library>.so, lib<library>.dylib, or
# <library>.dll whichever toolchain builds it; CMake follows MinGW in
# calling the last lib<library>.dll.
if(WIN32)
  set(CMAKE_SHARED_LIBRARY_PREFIX "")
endif()
