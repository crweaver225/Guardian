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

/*
 * KV-cache session: keeps a dedicated llama_context alive between turns so the
 * inference server can skip re-evaluating conversation history that has already
 * been processed.
 *
 * Typical flow:
 *   1. guardian_session_new()         — allocate a fresh context (n_past = 0)
 *   2. guardian_session_complete() ×N — each call evaluates only the tokens
 *                                        beyond n_past and appends generated
 *                                        tokens to the KV cache
 *   3. guardian_session_free()        — release the context
 *
 * Thread safety: a single GuardianSession is NOT thread-safe.  The Haskell
 * layer must serialise calls per session with an MVar.
 */
typedef struct GuardianSession GuardianSession;

/*
 * Allocate an empty session tied to the given model.
 * n_ctx: context window size for this session's llama_context.
 *   Pass 0 to reuse the same n_ctx the model was loaded with.
 * Returns NULL on allocation failure.
 */
GuardianSession* guardian_session_new(GuardianModel* model, int n_ctx);

/*
 * Run a completion, reusing the KV cache already built for earlier turns.
 *
 * full_prompt must be the COMPLETE formatted prompt (all conversation turns
 * concatenated with chat-template tokens).  The function tokenises it and
 * evaluates only tokens beyond the session's current n_past, then generates
 * up to max_tokens new tokens.
 *
 * On context overflow or any C-level error, returns NULL.  The caller should
 * discard the session and fall back to guardian_complete() for fresh evaluation.
 *
 * The returned string is heap-allocated; free with guardian_free_string().
 */
char* guardian_session_complete(
    GuardianSession* session,
    const char*      full_prompt,
    int              max_tokens,
    float            temperature
);

/* Release the session and its llama_context. */
void guardian_session_free(GuardianSession* session);

/* ── Generation with stop sequences ────────────────────────────────────────
 *
 * The guardian_generate* functions are the general form of the
 * guardian_complete* functions above (which now call them with no stop
 * strings and add_special=1).
 *
 *   stops / n_stops — generation ends as soon as the output contains any of
 *                     these strings. The stop string and anything after it are
 *                     not returned. Pass NULL / 0 for none. Generation also
 *                     ends on the model's end-of-generation token(s).
 *   add_special     — 1: the tokenizer adds BOS if the model's vocab asks for
 *                     it. 0: the prompt already contains every special token
 *                     it needs (used with fully rendered chat prompts).
 *
 * Special tokens in the output are rendered as text (e.g. <think>), so stop
 * strings can match them.
 */

char* guardian_generate(
    GuardianModel*     model,
    const char*        prompt,
    int                max_tokens,
    float              temperature,
    const char* const* stops,
    int                n_stops,
    int                add_special
);

/*
 * Streaming form. The callback receives only complete UTF-8 characters, and
 * never any part of a stop string: text that could be the start of a stop
 * string is held back until it can't be.
 */
int guardian_generate_stream(
    GuardianModel*          model,
    const char*             prompt,
    int                     max_tokens,
    float                   temperature,
    const char* const*      stops,
    int                     n_stops,
    int                     add_special,
    guardian_token_callback cb,
    void*                   user_data
);

/*
 * Session form. Reuses the longest prefix of the KV cache whose tokens match
 * the new prompt's tokens, and re-evaluates everything after it, so the cache
 * stays correct even when the new prompt diverges from the previous turn.
 */
char* guardian_session_generate(
    GuardianSession*   session,
    const char*        full_prompt,
    int                max_tokens,
    float              temperature,
    const char* const* stops,
    int                n_stops,
    int                add_special
);

/*
 * Read a GGUF metadata string (e.g. "tokenizer.chat_template",
 * "general.name"). Returns a heap-allocated copy (free with
 * guardian_free_string), or NULL if the key is absent.
 */
char* guardian_model_meta(GuardianModel* model, const char* key);

/*
 * The text of the model's BOS token (e.g. "<s>", "<|begin_of_text|>"), as it
 * would appear in a rendered prompt. Returns a heap-allocated copy (free with
 * guardian_free_string), or NULL if the model has no BOS token.
 */
char* guardian_model_bos_text(GuardianModel* model);

#ifdef __cplusplus
}
#endif
