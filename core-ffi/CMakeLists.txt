cmake_minimum_required(VERSION 3.20)
project(guardian_ffi VERSION 0.1.0 LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

# ── llama.cpp ─────────────────────────────────────────────────────────────────
# Fetched at configure time via CMake FetchContent.
# Pin GIT_TAG to a specific commit/tag for reproducible builds.
# When Phase 7 arrives and we need to patch llama.cpp internals, convert this
# to a git submodule (git submodule add https://github.com/ggerganov/llama.cpp).
include(FetchContent)
FetchContent_Declare(
  llama_cpp
  GIT_REPOSITORY https://github.com/ggerganov/llama.cpp.git
  GIT_TAG        master    # TODO: pin to a specific tag before production
  GIT_SHALLOW    TRUE
)
set(LLAMA_BUILD_TESTS    OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_SERVER   OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_COMMON   OFF CACHE BOOL "" FORCE)
set(BUILD_SHARED_LIBS    ON  CACHE BOOL "" FORCE)

# Pass -DGUARDIAN_CUDA=ON to cmake to compile llama.cpp with CUDA support.
option(GUARDIAN_CUDA "Enable NVIDIA GPU acceleration via CUDA" OFF)
if(GUARDIAN_CUDA)
  set(GGML_CUDA ON CACHE BOOL "" FORCE)
endif()

FetchContent_MakeAvailable(llama_cpp)

# ── guardian_llama shared library ─────────────────────────────────────────────
# A thin C wrapper around llama.cpp's C API.  Haskell FFI binds to this;
# the C++ internals of llama.cpp are hidden behind the C boundary.
add_library(guardian_llama SHARED
  src/guardian_llama.cpp
)

target_include_directories(guardian_llama
  PUBLIC  ${CMAKE_CURRENT_SOURCE_DIR}/src
  PRIVATE $<TARGET_PROPERTY:llama,INTERFACE_INCLUDE_DIRECTORIES>
)

# PUBLIC so that the Haskell linker also pulls in libllama transitively.
target_link_libraries(guardian_llama PUBLIC llama)

# ── Install to a predictable prefix so Stack can find both .so files ──────────
# Default install prefix is set in the Makefile: cmake .. -DCMAKE_INSTALL_PREFIX=../install
install(TARGETS guardian_llama llama
  LIBRARY DESTINATION lib
)

# ── Tests (opt-in) ────────────────────────────────────────────────────────────
# Build with: cmake .. -DGUARDIAN_BUILD_TESTS=ON
# Run with:   make test-guardian-ffi  (or ctest)
option(GUARDIAN_BUILD_TESTS "Build guardian_ffi C++ unit tests" OFF)

if(GUARDIAN_BUILD_TESTS)
  FetchContent_Declare(
    googletest
    GIT_REPOSITORY https://github.com/google/googletest.git
    GIT_TAG        main
    GIT_SHALLOW    TRUE
  )
  # Do not install gtest alongside our own targets.
  set(INSTALL_GTEST OFF CACHE BOOL "" FORCE)
  FetchContent_MakeAvailable(googletest)

  enable_testing()

  add_executable(test-guardian-ffi
    test/test_guardian_llama.cpp
  )

  target_link_libraries(test-guardian-ffi
    PRIVATE guardian_llama GTest::gtest
  )

  target_include_directories(test-guardian-ffi
    PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/src
  )

  include(GoogleTest)
  gtest_discover_tests(test-guardian-ffi)
endif()
