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
 * n_ctx: context window size (e.g. 2048, 4096).
 * Returns NULL on failure.
 */
GuardianModel* guardian_model_load(const char* model_path, int n_ctx);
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

#ifdef __cplusplus
}
#endif
