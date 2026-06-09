cmake_minimum_required(VERSION 3.20)
project(guardian_onnx VERSION 0.1.0 LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

include(FetchContent)

# ── ONNX Runtime (pre-built Linux x64 release) ───────────────────────────────
# Downloads the pre-built binary release — no need to compile from source.
# Bump the tag and hash when upgrading.
set(ORT_VERSION "1.19.2")
FetchContent_Declare(
  onnxruntime
  URL      "https://github.com/microsoft/onnxruntime/releases/download/v${ORT_VERSION}/onnxruntime-linux-x64-${ORT_VERSION}.tgz"
  DOWNLOAD_EXTRACT_TIMESTAMP TRUE
)
FetchContent_MakeAvailable(onnxruntime)

set(ORT_ROOT "${onnxruntime_SOURCE_DIR}")
set(ORT_INCLUDE_DIR "${ORT_ROOT}/include")
set(ORT_LIB_DIR     "${ORT_ROOT}/lib")

add_library(onnxruntime_imported SHARED IMPORTED)
set_target_properties(onnxruntime_imported PROPERTIES
  IMPORTED_LOCATION         "${ORT_LIB_DIR}/libonnxruntime.so.${ORT_VERSION}"
  INTERFACE_INCLUDE_DIRECTORIES "${ORT_INCLUDE_DIR}"
)

# ── SentencePiece (Google) ────────────────────────────────────────────────────
# Pure C++ — no Rust required.  PromptGuard 2 (DeBERTa-v3-base) ships spm.model.
# Use FetchContent_Populate + manual add_subdirectory(EXCLUDE_FROM_ALL) so that
# sentencepiece's own install() rules don't run — we only need it at link time.
FetchContent_Declare(
  sentencepiece
  GIT_REPOSITORY https://github.com/google/sentencepiece.git
  GIT_TAG        v0.2.0
  GIT_SHALLOW    TRUE
)
set(SPM_ENABLE_SHARED   OFF CACHE BOOL "" FORCE)
set(SPM_ENABLE_TCMALLOC OFF CACHE BOOL "" FORCE)
set(SPM_BUILD_TEST      OFF CACHE BOOL "" FORCE)
FetchContent_GetProperties(sentencepiece)
if(NOT sentencepiece_POPULATED)
  FetchContent_Populate(sentencepiece)
  add_subdirectory(
    ${sentencepiece_SOURCE_DIR}
    ${sentencepiece_BINARY_DIR}
    EXCLUDE_FROM_ALL      # don't run sentencepiece's own install() rules
  )
endif()

# ── guardian_onnx shared library ─────────────────────────────────────────────
add_library(guardian_onnx SHARED
  src/guardian_onnx.cpp
)

target_include_directories(guardian_onnx
  PUBLIC  ${CMAKE_CURRENT_SOURCE_DIR}/src
  PRIVATE ${ORT_INCLUDE_DIR}
          ${sentencepiece_SOURCE_DIR}/src
)

target_link_libraries(guardian_onnx
  PUBLIC  onnxruntime_imported
  PRIVATE sentencepiece-static
)

# ── Install ───────────────────────────────────────────────────────────────────
install(TARGETS guardian_onnx
  LIBRARY DESTINATION lib
)
install(DIRECTORY "${ORT_LIB_DIR}/"
  DESTINATION lib
  FILES_MATCHING PATTERN "libonnxruntime*.so*"
)

# ── Tests (opt-in) ────────────────────────────────────────────────────────────
option(GUARDIAN_BUILD_TESTS "Build guardian_onnx C++ unit tests" OFF)

if(GUARDIAN_BUILD_TESTS)
  FetchContent_Declare(
    googletest
    GIT_REPOSITORY https://github.com/google/googletest.git
    GIT_TAG        main
    GIT_SHALLOW    TRUE
  )
  set(INSTALL_GTEST OFF CACHE BOOL "" FORCE)
  FetchContent_MakeAvailable(googletest)

  enable_testing()

  add_executable(test-guardian-onnx
    test/test_guardian_onnx.cpp
  )

  target_link_libraries(test-guardian-onnx
    PRIVATE guardian_onnx GTest::gtest GTest::gtest_main
  )

  target_include_directories(test-guardian-onnx
    PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/src
  )

  include(GoogleTest)
  gtest_discover_tests(test-guardian-onnx)
endif()
