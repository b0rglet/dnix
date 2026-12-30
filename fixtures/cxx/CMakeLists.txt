cmake_minimum_required(VERSION 3.20)
project(dnix_cxx_fixture LANGUAGES C CXX)

# A minimal library for exercising the dnix C++ driver on every target: C++
# that needs its runtime (containers, streams, exceptions, RTTI, threads),
# a C file of its own, and C from the two inputs dnix.json pins, one fetched
# as a file and one as an unpacked archive.
set(FIXTURE_GREETING "unconfigured" CACHE STRING "What the library says of itself")
set(sources "$ENV{DNIX_SOURCES}")

find_package(Threads REQUIRED)

# The pinned C is a static library, as a dependency built from source is,
# and nothing sets its visibility: its functions are exported from whatever
# links it unless the link says otherwise.
add_library(pinned STATIC "${sources}/sha256.c")
target_include_directories(pinned PUBLIC "${sources}/crypto-algorithms")
set_target_properties(pinned PROPERTIES POSITION_INDEPENDENT_CODE ON)

add_library(dnix_cxx_fixture SHARED
  src/fixture.cpp
  src/digest.c)
target_include_directories(dnix_cxx_fixture PRIVATE include)
target_compile_features(dnix_cxx_fixture PRIVATE cxx_std_17)
target_compile_definitions(dnix_cxx_fixture PRIVATE
  "DNIX_CXX_FIXTURE_GREETING=\"${FIXTURE_GREETING}\"")
set_target_properties(dnix_cxx_fixture PROPERTIES
  C_VISIBILITY_PRESET hidden
  CXX_VISIBILITY_PRESET hidden)
target_link_libraries(dnix_cxx_fixture PRIVATE Threads::Threads pinned)

if(APPLE)
  # Compile-only flags from dnix must not break a strict project's link.
  target_link_options(dnix_cxx_fixture PRIVATE -Werror)
elseif(NOT MSVC)
  # Hide symbols from static archives, including the C++ runtime.
  target_link_options(dnix_cxx_fixture PRIVATE -Wl,--exclude-libs,ALL)
endif()
