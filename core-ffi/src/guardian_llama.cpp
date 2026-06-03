#include "guardian_llama.h"

#include "llama.h"

#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

struct GuardianModel {
    llama_model*   model;
    llama_context* ctx;
};

// ── Lifecycle ─────────────────────────────────────────────────────────────────

void guardian_llama_init(void) {
    llama_backend_init();
}

void guardian_llama_cleanup(void) {
    llama_backend_free();
}

GuardianModel* guardian_model_load(const char* model_path, int n_ctx) {
    llama_model_params mparams = llama_model_default_params();

    // N_GPU_LAYERS controls how many transformer layers are offloaded to GPU.
    // -1 = all layers (full GPU), 0 = CPU only (default).
    // Ignored silently if the library was not compiled with CUDA support.
    const char* gpu_env = getenv("N_GPU_LAYERS");
    if (gpu_env) mparams.n_gpu_layers = atoi(gpu_env);

    llama_model* model = llama_model_load_from_file(model_path, mparams);
    if (!model) return nullptr;

    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = static_cast<uint32_t>(n_ctx);

    llama_context* ctx = llama_init_from_model(model, cparams);
    if (!ctx) {
        llama_model_free(model);
        return nullptr;
    }

    return new GuardianModel{model, ctx};
}

void guardian_model_free(GuardianModel* m) {
    if (!m) return;
    llama_free(m->ctx);
    llama_model_free(m->model);
    delete m;
}

// ── Inference ─────────────────────────────────────────────────────────────────

char* guardian_complete(
    GuardianModel* m,
    const char*    prompt,
    int            max_tokens,
    float          temperature)
{
    if (!m || !prompt) return nullptr;

    const llama_vocab* vocab = llama_model_get_vocab(m->model);
    const int n_ctx = llama_n_ctx(m->ctx);

    // Tokenize the prompt.
    std::vector<llama_token> tokens(n_ctx);
    int n_prompt = llama_tokenize(
        vocab,
        prompt, static_cast<int32_t>(strlen(prompt)),
        tokens.data(), static_cast<int32_t>(tokens.size()),
        /*add_special=*/true,
        /*parse_special=*/false
    );
    if (n_prompt < 0 || n_prompt >= n_ctx) return nullptr;
    tokens.resize(n_prompt);

    // Build sampler chain: temperature → distribution sampler.
    llama_sampler* smpl = llama_sampler_chain_init(llama_sampler_chain_default_params());
    llama_sampler_chain_add(smpl, llama_sampler_init_temp(temperature));
    llama_sampler_chain_add(smpl, llama_sampler_init_dist(LLAMA_DEFAULT_SEED));

    // Clear any leftover KV-cache state from a previous call.
    llama_memory_clear(llama_get_memory(m->ctx), false);

    // Evaluate the full prompt in one batch.
    llama_batch batch = llama_batch_get_one(tokens.data(), n_prompt);
    if (llama_decode(m->ctx, batch) != 0) {
        llama_sampler_free(smpl);
        return nullptr;
    }

    // Autoregressive generation loop.
    std::string result;
    result.reserve(static_cast<size_t>(max_tokens) * 4);

    for (int i = 0; i < max_tokens; ++i) {
        llama_token token = llama_sampler_sample(smpl, m->ctx, -1);

        if (llama_vocab_is_eog(vocab, token)) break;

        // Convert token id → text piece.
        char piece[256];
        int n_piece = llama_token_to_piece(vocab, token, piece, sizeof(piece), 0, false);
        if (n_piece > 0) result.append(piece, static_cast<size_t>(n_piece));

        // Feed the generated token back in.
        llama_batch next = llama_batch_get_one(&token, 1);
        if (llama_decode(m->ctx, next) != 0) break;
    }

    llama_sampler_free(smpl);
    llama_memory_clear(llama_get_memory(m->ctx), false);

    // Return a heap-allocated copy; caller frees with guardian_free_string().
    char* out = static_cast<char*>(malloc(result.size() + 1));
    if (!out) return nullptr;
    memcpy(out, result.c_str(), result.size() + 1);
    return out;
}

void guardian_free_string(char* str) {
    free(str);
}

char* guardian_screen(
    GuardianModel* m,
    const char*    prompt,
    int            max_tokens,
    float          temperature)
{
    if (!m || !prompt) return nullptr;

    const llama_vocab* vocab = llama_model_get_vocab(m->model);
    const int n_ctx = llama_n_ctx(m->ctx);

    std::vector<llama_token> tokens(n_ctx);
    int n_prompt = llama_tokenize(
        vocab,
        prompt, static_cast<int32_t>(strlen(prompt)),
        tokens.data(), static_cast<int32_t>(tokens.size()),
        /*add_special=*/false,   // BOS already present in the formatted prompt
        /*parse_special=*/true   // recognise <|begin_of_text|> etc. as real tokens
    );
    if (n_prompt < 0 || n_prompt >= n_ctx) return nullptr;
    tokens.resize(n_prompt);

    llama_sampler* smpl = llama_sampler_chain_init(llama_sampler_chain_default_params());
    llama_sampler_chain_add(smpl, llama_sampler_init_temp(temperature));
    llama_sampler_chain_add(smpl, llama_sampler_init_dist(LLAMA_DEFAULT_SEED));

    llama_memory_clear(llama_get_memory(m->ctx), false);

    llama_batch batch = llama_batch_get_one(tokens.data(), n_prompt);
    if (llama_decode(m->ctx, batch) != 0) {
        llama_sampler_free(smpl);
        return nullptr;
    }

    std::string result;
    result.reserve(static_cast<size_t>(max_tokens) * 4);

    for (int i = 0; i < max_tokens; ++i) {
        llama_token token = llama_sampler_sample(smpl, m->ctx, -1);
        if (llama_vocab_is_eog(vocab, token)) break;

        char piece[256];
        int n_piece = llama_token_to_piece(vocab, token, piece, sizeof(piece), 0, false);
        if (n_piece > 0) result.append(piece, static_cast<size_t>(n_piece));

        llama_batch next = llama_batch_get_one(&token, 1);
        if (llama_decode(m->ctx, next) != 0) break;
    }

    llama_sampler_free(smpl);
    llama_memory_clear(llama_get_memory(m->ctx), false);

    char* out = static_cast<char*>(malloc(result.size() + 1));
    if (!out) return nullptr;
    memcpy(out, result.c_str(), result.size() + 1);
    return out;
}

int guardian_complete_stream(
    GuardianModel*          m,
    const char*             prompt,
    int                     max_tokens,
    float                   temperature,
    guardian_token_callback cb,
    void*                   user_data)
{
    if (!m || !prompt || !cb) return -1;

    const llama_vocab* vocab = llama_model_get_vocab(m->model);
    const int n_ctx = llama_n_ctx(m->ctx);

    std::vector<llama_token> tokens(n_ctx);
    int n_prompt = llama_tokenize(
        vocab,
        prompt, static_cast<int32_t>(strlen(prompt)),
        tokens.data(), static_cast<int32_t>(tokens.size()),
        /*add_special=*/true,
        /*parse_special=*/false
    );
    if (n_prompt < 0 || n_prompt >= n_ctx) return -1;
    tokens.resize(n_prompt);

    llama_sampler* smpl = llama_sampler_chain_init(llama_sampler_chain_default_params());
    llama_sampler_chain_add(smpl, llama_sampler_init_temp(temperature));
    llama_sampler_chain_add(smpl, llama_sampler_init_dist(LLAMA_DEFAULT_SEED));

    llama_memory_clear(llama_get_memory(m->ctx), false);

    llama_batch batch = llama_batch_get_one(tokens.data(), n_prompt);
    if (llama_decode(m->ctx, batch) != 0) {
        llama_sampler_free(smpl);
        return -1;
    }

    for (int i = 0; i < max_tokens; ++i) {
        llama_token token = llama_sampler_sample(smpl, m->ctx, -1);
        if (llama_vocab_is_eog(vocab, token)) break;

        char piece[257];
        int n_piece = llama_token_to_piece(vocab, token, piece, 256, 0, false);
        if (n_piece > 0) {
            piece[n_piece] = '\0';
            cb(piece, user_data);
        }

        llama_batch next = llama_batch_get_one(&token, 1);
        if (llama_decode(m->ctx, next) != 0) break;
    }

    llama_sampler_free(smpl);
    llama_memory_clear(llama_get_memory(m->ctx), false);
    return 0;
}
