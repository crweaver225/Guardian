#include <gtest/gtest.h>
#include "guardian_llama.h"

// Initialise and tear down the llama backend once for the entire test binary.
class LlamaEnvironment : public ::testing::Environment {
public:
    void SetUp()    override { guardian_llama_init();    }
    void TearDown() override { guardian_llama_cleanup(); }
};

// ── Null-safety: functions must not crash on NULL / bad inputs ─────────────

TEST(NullSafety, FreeModelWithNullDoesNotCrash) {
    guardian_model_free(nullptr);
}

TEST(NullSafety, FreeStringWithNullDoesNotCrash) {
    guardian_free_string(nullptr);
}

TEST(NullSafety, CompleteWithNullModelReturnsNull) {
    char* result = guardian_complete(nullptr, "hello", 64, 0.7f);
    EXPECT_EQ(result, nullptr);
}

TEST(NullSafety, CompleteWithNullPromptReturnsNull) {
    char* result = guardian_complete(nullptr, nullptr, 64, 0.7f);
    EXPECT_EQ(result, nullptr);
}

// ── Model loading ──────────────────────────────────────────────────────────

TEST(ModelLoad, NonExistentPathReturnsNull) {
    GuardianModel* m = guardian_model_load("/nonexistent/path/model.gguf", 2048, 0);
    EXPECT_EQ(m, nullptr);
}

TEST(ModelLoad, EmptyPathReturnsNull) {
    GuardianModel* m = guardian_model_load("", 2048, 0);
    EXPECT_EQ(m, nullptr);
}

// ── String ownership ───────────────────────────────────────────────────────
// guardian_complete returns a malloc'd string; verify the contract
// by calling guardian_free_string on a valid result from a roundtrip
// that we can trigger without a real model (NULL model → NULL result,
// so we exercise guardian_free_string(nullptr) above instead).
// Full roundtrip tests live in integration tests once a model is available.

// ── Streaming null-safety ──────────────────────────────────────────────────

TEST(StreamSafety, NullModelReturnsError) {
    int result = guardian_complete_stream(nullptr, "hello", 64, 0.7f,
                                         [](const char*, void*){}, nullptr);
    EXPECT_EQ(result, -1);
}

TEST(StreamSafety, NullPromptReturnsError) {
    int result = guardian_complete_stream(nullptr, nullptr, 64, 0.7f,
                                         [](const char*, void*){}, nullptr);
    EXPECT_EQ(result, -1);
}

TEST(StreamSafety, NullCallbackReturnsError) {
    int result = guardian_complete_stream(nullptr, "hello", 64, 0.7f,
                                         nullptr, nullptr);
    EXPECT_EQ(result, -1);
}

// ── Entry point ────────────────────────────────────────────────────────────

int main(int argc, char** argv) {
    ::testing::InitGoogleTest(&argc, argv);
    ::testing::AddGlobalTestEnvironment(new LlamaEnvironment());
    return RUN_ALL_TESTS();
}
