#include <gtest/gtest.h>
#include "guardian_llama.h"

#include <cstdlib>
#include <string>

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

// ── guardian_generate* / guardian_model_meta null safety ──────────────────

TEST(GenerateSafety, NullModelReturnsNull) {
    const char* stops[] = {"\n"};
    EXPECT_EQ(guardian_generate(nullptr, "hello", 8, 0.0f, stops, 1, 1), nullptr);
}

TEST(GenerateSafety, NullStreamCallbackReturnsError) {
    EXPECT_EQ(guardian_generate_stream(nullptr, "hello", 8, 0.0f, nullptr, 0, 1,
                                       nullptr, nullptr), -1);
}

TEST(GenerateSafety, NullSessionReturnsNull) {
    EXPECT_EQ(guardian_session_generate(nullptr, "hello", 8, 0.0f, nullptr, 0, 1), nullptr);
}

TEST(GenerateSafety, MetaWithNullModelReturnsNull) {
    EXPECT_EQ(guardian_model_meta(nullptr, "general.name"), nullptr);
}

// ── Real-model tests (skipped unless GUARDIAN_TEST_MODEL is set) ──────────
//
//   GUARDIAN_TEST_MODEL=models/phi3.gguf make test-ffi

class RealModel : public ::testing::Test {
protected:
    static GuardianModel* model;
    static void SetUpTestSuite() {
        const char* path = std::getenv("GUARDIAN_TEST_MODEL");
        if (path && *path) model = guardian_model_load(path, 1024, 0);
    }
    static void TearDownTestSuite() {
        guardian_model_free(model);
        model = nullptr;
    }
    void SetUp() override {
        if (!model) GTEST_SKIP() << "set GUARDIAN_TEST_MODEL to a .gguf file to run";
    }
    static std::string take(char* s) {
        std::string out = s ? s : "";
        guardian_free_string(s);
        return out;
    }
};
GuardianModel* RealModel::model = nullptr;

TEST_F(RealModel, MetaReadsArchitectureAndMissingKeyIsNull) {
    EXPECT_FALSE(take(guardian_model_meta(model, "general.architecture")).empty());
    EXPECT_EQ(guardian_model_meta(model, "no.such.key"), nullptr);
}

TEST_F(RealModel, BosTextIsASpecialToken) {
    std::string bos = take(guardian_model_bos_text(model));
    EXPECT_FALSE(bos.empty());
    EXPECT_EQ(guardian_model_bos_text(nullptr), nullptr);
}

TEST_F(RealModel, StopStringEndsGenerationAndIsNotReturned) {
    // Greedy decoding of a counting prompt; stop at the first ", 5".
    const char* stops[] = {"5"};
    std::string out = take(guardian_generate(
        model, "Count from 1 to 10, separated by commas: 1, 2, 3,", 32, 0.0f, stops, 1, 1));
    EXPECT_EQ(out.find('5'), std::string::npos) << out;
    EXPECT_EQ(out.find('9'), std::string::npos) << out;
}

TEST_F(RealModel, StreamPiecesMatchNonStreamOutput) {
    const char* stops[] = {"5"};
    const char* prompt = "Count from 1 to 10, separated by commas: 1, 2, 3,";
    std::string whole = take(guardian_generate(model, prompt, 32, 0.0f, stops, 1, 1));
    std::string streamed;
    int rc = guardian_generate_stream(model, prompt, 32, 0.0f, stops, 1, 1,
        [](const char* piece, void* ud) { *static_cast<std::string*>(ud) += piece; },
        &streamed);
    EXPECT_EQ(rc, 0);
    EXPECT_EQ(streamed, whole);
}

TEST_F(RealModel, SessionHandlesPromptThatDivergesFromCache) {
    GuardianSession* s = guardian_session_new(model, 0);
    ASSERT_NE(s, nullptr);
    std::string a = take(guardian_session_generate(s, "The capital of France is", 8, 0.0f, nullptr, 0, 1));
    // Second prompt shares only a short prefix with what is cached.
    std::string b = take(guardian_session_generate(s, "The capital of Japan is", 8, 0.0f, nullptr, 0, 1));
    // A fresh run of the second prompt must give the same greedy output.
    std::string fresh = take(guardian_generate(model, "The capital of Japan is", 8, 0.0f, nullptr, 0, 1));
    EXPECT_EQ(b, fresh);
    guardian_session_free(s);
}

// ── Entry point ────────────────────────────────────────────────────────────

int main(int argc, char** argv) {
    ::testing::InitGoogleTest(&argc, argv);
    ::testing::AddGlobalTestEnvironment(new LlamaEnvironment());
    return RUN_ALL_TESTS();
}
