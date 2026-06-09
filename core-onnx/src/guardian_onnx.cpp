#include "guardian_onnx.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

#include <onnxruntime_cxx_api.h>
#include <sentencepiece_processor.h>

// ---------------------------------------------------------------------------
// DeBERTa-v3 special token IDs
// These are fixed for all DeBERTa-v3 derivatives (including PromptGuard 2).
// [CLS]=1  [SEP]=2  [PAD]=0  as defined in the SentencePiece vocabulary.
// ---------------------------------------------------------------------------
static constexpr int64_t SP_CLS = 1;
static constexpr int64_t SP_SEP = 2;

// ---------------------------------------------------------------------------
// Internal struct
// ---------------------------------------------------------------------------

struct GuardianOnnx {
    Ort::Env                          env;
    Ort::SessionOptions               session_opts;
    Ort::Session                      session;
    sentencepiece::SentencePieceProcessor sp;

    static constexpr int kMaxSeqLen = 512;

    GuardianOnnx(const std::string& model_path,
                 const std::string& spm_path)
        : env(ORT_LOGGING_LEVEL_WARNING, "guardian_onnx")
        , session_opts()
        , session(env, model_path.c_str(), session_opts)
    {
        auto status = sp.Load(spm_path);
        if (!status.ok()) {
            throw std::runtime_error(
                "Failed to load SentencePiece model: " + status.ToString());
        }
    }
};

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

static void softmax2(const float* logits, float* probs) {
    float max_val = std::max(logits[0], logits[1]);
    float e0 = std::exp(logits[0] - max_val);
    float e1 = std::exp(logits[1] - max_val);
    float sum = e0 + e1;
    probs[0] = e0 / sum;
    probs[1] = e1 / sum;
}

// ---------------------------------------------------------------------------
// Public C API
// ---------------------------------------------------------------------------

GuardianOnnx* guardian_onnx_load(const char* model_path,
                                  const char* spm_model_path)
{
    if (!model_path     || model_path[0]     == '\0') return nullptr;
    if (!spm_model_path || spm_model_path[0] == '\0') return nullptr;

    try {
        return new GuardianOnnx(model_path, spm_model_path);
    } catch (const std::exception& e) {
        std::fprintf(stderr, "[guardian_onnx] load error: %s\n", e.what());
        return nullptr;
    }
}

int guardian_onnx_classify(GuardianOnnx* ctx,
                             const char*   text,
                             float*        probs_out)
{
    if (!ctx || !text || !probs_out) return -1;

    try {
        // Tokenize via SentencePiece
        std::vector<int> piece_ids;
        auto status = ctx->sp.Encode(text, &piece_ids);
        if (!status.ok()) {
            std::fprintf(stderr, "[guardian_onnx] encode error: %s\n",
                         status.ToString().c_str());
            return -1;
        }

        // Build DeBERTa input: [CLS] tokens [SEP], truncated to kMaxSeqLen
        std::vector<int64_t> input_ids;
        input_ids.reserve(GuardianOnnx::kMaxSeqLen);
        input_ids.push_back(SP_CLS);
        for (int id : piece_ids) {
            if (static_cast<int>(input_ids.size()) >= GuardianOnnx::kMaxSeqLen - 1)
                break;
            input_ids.push_back(static_cast<int64_t>(id));
        }
        input_ids.push_back(SP_SEP);

        const int64_t seq_len = static_cast<int64_t>(input_ids.size());
        std::vector<int64_t> attention_mask(seq_len, 1);
        std::vector<int64_t> token_type_ids(seq_len, 0);
        std::vector<int64_t> shape = {1, seq_len};

        auto mem_info = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator,
                                                    OrtMemTypeDefault);

        std::vector<Ort::Value> inputs;
        inputs.push_back(Ort::Value::CreateTensor<int64_t>(
            mem_info, input_ids.data(),     input_ids.size(),
            shape.data(), shape.size()));
        inputs.push_back(Ort::Value::CreateTensor<int64_t>(
            mem_info, attention_mask.data(), attention_mask.size(),
            shape.data(), shape.size()));
        inputs.push_back(Ort::Value::CreateTensor<int64_t>(
            mem_info, token_type_ids.data(), token_type_ids.size(),
            shape.data(), shape.size()));

        // Discover input/output names at runtime so we adapt to different
        // model exports (some omit token_type_ids).
        Ort::AllocatorWithDefaultOptions allocator;
        const size_t num_inputs = ctx->session.GetInputCount();

        std::vector<std::string> name_strs;
        std::vector<const char*> input_names_c;
        name_strs.reserve(num_inputs);
        for (size_t i = 0; i < num_inputs; ++i) {
            name_strs.push_back(
                ctx->session.GetInputNameAllocated(i, allocator).get());
            input_names_c.push_back(name_strs.back().c_str());
        }

        auto out_name = ctx->session.GetOutputNameAllocated(0, allocator);
        const char* output_names[] = { out_name.get() };

        // Slice inputs vector to match how many inputs the model declares
        auto out_tensors = ctx->session.Run(
            Ort::RunOptions{nullptr},
            input_names_c.data(),
            inputs.data(),
            std::min(num_inputs, inputs.size()),
            output_names, 1);

        float* logits = out_tensors[0].GetTensorMutableData<float>();
        softmax2(logits, probs_out);
        return 0;

    } catch (const std::exception& e) {
        std::fprintf(stderr, "[guardian_onnx] classify error: %s\n", e.what());
        return -1;
    }
}

void guardian_onnx_free(GuardianOnnx* ctx) {
    delete ctx;
}
