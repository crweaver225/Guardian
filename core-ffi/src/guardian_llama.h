#pragma once

/*
 * guardian_llama.h — C API for Guardian's llama.cpp bridge.
 *
 * This header is the only surface Haskell FFI needs to see.  The C++ internals
 * of llama.cpp (llama.h, ggml.h, etc.) stay behind this boundary.
 *
 * Lifecycle:
 *   1. guardian_llama_init()          — once at process start
 *   2. guardian_model_load(...)       — once per model file
 *   3. guardian_complete(...) × N     — one call per inference request
 *   4. guardian_model_free(...)       — when done with the model
 *   5. guardian_llama_cleanup()       — once at process exit
 *
 * Thread safety:
 *   A single GuardianModel is NOT thread-safe.  The Haskell layer serialises
 *   calls with an MVar.
 */

#ifdef __cplusplus
extern "C" {
#endif

typedef struct GuardianModel GuardianModel;

/* Global backend init/cleanup (ggml, metal, cuda, etc.) */
void guardian_llama_init(void);
void guardian_llama_cleanup(void);

/*
 * Load a GGUF model from disk.
 * n_ctx:       context window size (e.g. 2048, 4096).
 * n_gpu_layers: number of transformer layers to offload to GPU.
 *              -1 = all layers, 0 = CPU only.
 * Returns NULL on failure.
 */
GuardianModel* guardian_model_load(const char* model_path, int n_ctx, int n_gpu_layers);
void           guardian_model_free(GuardianModel* model);

/*
 * Run a completion.
 * Returns a heap-allocated C string owned by the caller.
 * Free it with guardian_free_string().
 * Returns NULL on error.
 */
char* guardian_complete(
    GuardianModel* model,
    const char*    prompt,
    int            max_tokens,
    float          temperature
);

void guardian_free_string(char* str);

/*
 * Run a completion for a pre-formatted classifier prompt (e.g. LLaMA Guard 3).
 *
 * Differs from guardian_complete in two ways:
 *   - parse_special=true  so that <|begin_of_text|>, <|start_header_id|>, etc.
 *                         are tokenised as actual special tokens, not literal text.
 *   - add_special=false   because the caller's prompt already includes the BOS
 *                         token explicitly.
 *
 * Returns a heap-allocated C string owned by the caller.
 * Free it with guardian_free_string().  Returns NULL on error.
 */
char* guardian_screen(
    GuardianModel* model,
    const char*    prompt,
    int            max_tokens,
    float          temperature
);

/*
 * Token streaming callback.
 * piece     — null-terminated UTF-8 text of the decoded token fragment.
 * user_data — opaque pointer passed through from guardian_complete_stream.
 */
typedef void (*guardian_token_callback)(const char* piece, void* user_data);

/*
 * Run a completion, delivering tokens incrementally via callback.
 * The callback fires once per decoded token piece in generation order.
 * Returns 0 on success, -1 on error (null model/prompt/callback).
 * Not thread-safe; serialise calls with the MVar in Haskell.
 */
int guardian_complete_stream(
    GuardianModel*          model,
    const char*             prompt,
    int                     max_tokens,
    float                   temperature,
    guardian_token_callback cb,
    void*                   user_data
);

#ifdef __cplusplus
}
#endif
