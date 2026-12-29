#include "dnix_cxx_fixture.h"

#include <algorithm>
#include <cstring>
#include <iomanip>
#include <memory>
#include <mutex>
#include <sstream>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

namespace {

struct Shape {
  virtual ~Shape() = default;
  virtual int32_t sides() const = 0;
};
struct Triangle : Shape {
  int32_t sides() const override { return 3; }
};
struct Square : Shape {
  int32_t sides() const override { return 4; }
};

int32_t require_positive(int32_t value) {
  if (value < 0) throw std::out_of_range("negative");
  return value;
}

}  // namespace

extern "C" {

int32_t dnix_cxx_fixture_sum(const int32_t *values, int32_t count) {
  std::vector<int32_t> sorted(values, values + count);
  std::sort(sorted.begin(), sorted.end());
  int32_t total = 0;
  std::mutex mutex;
  std::vector<std::thread> workers;
  for (int32_t value : sorted) {
    workers.emplace_back([&total, &mutex, value] {
      std::lock_guard<std::mutex> lock(mutex);
      total += value;
    });
  }
  for (std::thread &worker : workers) worker.join();
  return total;
}

int32_t dnix_cxx_fixture_checked(int32_t value) {
  try {
    return require_positive(value);
  } catch (const std::exception &error) {
    return std::strcmp(error.what(), "negative") == 0 ? -1 : -2;
  }
}

int32_t dnix_cxx_fixture_sides(int32_t sides) {
  std::unique_ptr<Shape> shape;
  if (sides == 3) {
    shape = std::make_unique<Triangle>();
  } else {
    shape = std::make_unique<Square>();
  }
  if (dynamic_cast<Triangle *>(shape.get()) != nullptr) return 3;
  return shape->sides();
}

const char *dnix_cxx_fixture_sha256(const char *text) {
  static thread_local std::string result;
  unsigned char digest[32];
  dnix_cxx_fixture_digest(reinterpret_cast<const unsigned char *>(text), std::strlen(text), digest);
  std::ostringstream hex;
  hex << std::hex << std::setfill('0');
  for (unsigned char byte : digest) hex << std::setw(2) << static_cast<int>(byte);
  result = hex.str();
  return result.c_str();
}

const char *dnix_cxx_fixture_describe(void) {
  static const std::string text = std::string(DNIX_CXX_FIXTURE_GREETING) + " built from " + __FILE__;
  return text.c_str();
}

}  // extern "C"
