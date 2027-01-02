# Included by the CMake build dnix runs, after the project's first project()
# call. A shared library is named lib<library>.so, lib<library>.dylib, or
# <library>.dll whichever toolchain builds it; CMake follows MinGW in
# calling the last lib<library>.dll.
if(WIN32)
  set(CMAKE_SHARED_LIBRARY_PREFIX "")
endif()

# nixpkgs' CMake adds the build host's C library to its system search
# paths, so on a Linux host a find_library() would hand the host's own
# library to the target. Nothing on those paths in the sandbox belongs to
# the target, so they are left out of every find. Apple targets keep them:
# the SDK's libraries and frameworks are found there.
if(NOT APPLE)
  set(CMAKE_FIND_USE_CMAKE_SYSTEM_PATH FALSE)
endif()
