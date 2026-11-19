#include "guardian_llama.h"

#include "llama.h"

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

struct GuardianModel {
    llama_model*   model;
    llama_context* ctx;
};

// A session holds a dedicated llama_context whose KV cache accumulates across
// turns.  `cached` mirrors the tokens currently in the KV cache (prompt and
// generated tokens, in order) so the next call can reuse the longest prefix
// that still matches and discard the rest.
struct GuardianSession {
    llama_model*             model;   // NOT owned — shared with the GuardianModel
    llama_context*           ctx;     // owned by this session
    std::vector<llama_token> cached;  // tokens in the KV cache, in position order
    int                      n_ctx;   // context window size (for overflow checking)
};

// ── Lifecycle ─────────────────────────────────────────────────────────────────

void guardian_llama_init(void) {
    llama_backend_init();
}

void guardian_llama_cleanup(void) {
    llama_backend_free();
}

GuardianModel* guardian_model_load(const char* model_path, int n_ctx, int n_gpu_layers) {
    llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = n_gpu_layers;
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

// ── Helpers ───────────────────────────────────────────────────────────────────

namespace {

char* to_heap_string(const std::string& s) {
    char* out = static_cast<char*>(malloc(s.size() + 1));
    if (!out) return nullptr;
    memcpy(out, s.c_str(), s.size() + 1);
    return out;
}

// Largest end <= `end` such that buf[0, end) does not finish with an
// incomplete UTF-8 sequence (and does not split one).
size_t utf8_safe_end(const std::string& buf, size_t end) {
    if (end == 0) return 0;
    // Walk back over continuation bytes (10xxxxxx) to the lead byte.
    size_t lead = end;
    int conts = 0;
    while (lead > 0 && conts < 4 &&
           (static_cast<unsigned char>(buf[lead - 1]) & 0xC0) == 0x80) {
        --lead; ++conts;
    }
    if (lead == 0) return end;  // only continuation bytes: nothing better to do
    unsigned char c = static_cast<unsigned char>(buf[lead - 1]);
    size_t need = (c & 0x80) == 0x00 ? 1
                : (c & 0xE0) == 0xC0 ? 2
                : (c & 0xF0) == 0xE0 ? 3
                : (c & 0xF8) == 0xF0 ? 4 : 1;
    size_t have = end - (lead - 1);
    return have >= need ? end : lead - 1;
}

// Accumulates generated text, cuts it at the first stop string, and tells the
// caller how much of it is safe to release to a streaming client.
class StopFilter {
public:
    StopFilter(const char* const* stops, int n_stops) {
        for (int i = 0; i < n_stops; ++i) {
            if (stops && stops[i] && stops[i][0] != '\0') {
                stops_.emplace_back(stops[i]);
                holdback_ = std::max(holdback_, stops_.back().size() - 1);
            }
        }
    }

    // Append a piece. Returns true once a stop string has been seen; the
    // buffer is then truncated just before it.
    bool push(const char* piece, size_t n) {
        if (stopped_) return true;
        buf_.append(piece, n);
        size_t best = std::string::npos;
        for (const auto& st : stops_) {
            size_t pos = buf_.find(st, emitted_);
            if (pos < best) best = pos;
        }
        if (best != std::string::npos) {
            buf_.resize(best);
            stopped_ = true;
        }
        return stopped_;
    }

    // Text that can be released now (complete UTF-8, can't be part of a
    // stop string). `final` releases everything that's left.
    std::string take_ready(bool final) {
        size_t end = buf_.size();
        if (!final && !stopped_) {
            end = end > holdback_ ? end - holdback_ : 0;
            end = utf8_safe_end(buf_, end);
        }
        if (end <= emitted_) return {};
        std::string out = buf_.substr(emitted_, end - emitted_);
        emitted_ = end;
        return out;
    }

    const std::string& text() const { return buf_; }

private:
    std::vector<std::string> stops_;
    size_t                   holdback_ = 0;
    std::string              buf_;
    size_t                   emitted_  = 0;
    bool                     stopped_  = false;
};

bool tokenize(const llama_vocab* vocab, const char* text, int n_ctx,
              bool add_special, std::vector<llama_token>& out) {
    out.assign(static_cast<size_t>(n_ctx), 0);
    int n = llama_tokenize(vocab, text, static_cast<int32_t>(strlen(text)),
                           out.data(), static_cast<int32_t>(out.size()),
                           add_special, /*parse_special=*/true);
    if (n < 0 || n >= n_ctx) return false;
    out.resize(static_cast<size_t>(n));
    return true;
}

llama_sampler* make_sampler(float temperature) {
    llama_sampler* smpl = llama_sampler_chain_init(llama_sampler_chain_default_params());
    llama_sampler_chain_add(smpl, llama_sampler_init_temp(temperature));
    llama_sampler_chain_add(smpl, llama_sampler_init_dist(LLAMA_DEFAULT_SEED));
    return smpl;
}

// Sample up to max_tokens tokens from `ctx`, whose logits are already set by
// the prompt evaluation. Stops on end-of-generation or a stop string.
// Every token fed back into the context is appended to `fed` if non-null.
void generate_loop(llama_context* ctx, const llama_vocab* vocab, int max_tokens,
                   float temperature, StopFilter& filter,
                   guardian_token_callback cb, void* user_data,
                   std::vector<llama_token>* fed) {
    llama_sampler* smpl = make_sampler(temperature);
    for (int i = 0; i < max_tokens; ++i) {
        llama_token token = llama_sampler_sample(smpl, ctx, -1);
        if (llama_vocab_is_eog(vocab, token)) break;

        // special=true so <think>, <|im_end|> etc. appear and can be matched.
        char piece[256];
        int n_piece = llama_token_to_piece(vocab, token, piece, sizeof(piece), 0, true);
        bool hit = n_piece > 0 && filter.push(piece, static_cast<size_t>(n_piece));
        if (cb) {
            std::string ready = filter.take_ready(false);
            if (!ready.empty()) cb(ready.c_str(), user_data);
        }
        if (hit) break;

        llama_batch next = llama_batch_get_one(&token, 1);
        if (llama_decode(ctx, next) != 0) break;
        if (fed) fed->push_back(token);
    }
    if (cb) {
        std::string rest = filter.take_ready(true);
        if (!rest.empty()) cb(rest.c_str(), user_data);
    }
    llama_sampler_free(smpl);
}

// One-shot generation on the model's shared context (cleared before and after).
bool run_fresh(GuardianModel* m, const char* prompt, int max_tokens, float temperature,
               const char* const* stops, int n_stops, int add_special,
               guardian_token_callback cb, void* user_data, std::string* out) {
    if (!m || !prompt) return false;
    const llama_vocab* vocab = llama_model_get_vocab(m->model);

    std::vector<llama_token> tokens;
    if (!tokenize(vocab, prompt, static_cast<int>(llama_n_ctx(m->ctx)),
                  add_special != 0, tokens)) return false;
    if (tokens.empty()) return false;

    llama_memory_clear(llama_get_memory(m->ctx), false);
    llama_batch batch = llama_batch_get_one(tokens.data(), static_cast<int32_t>(tokens.size()));
    if (llama_decode(m->ctx, batch) != 0) {
        llama_memory_clear(llama_get_memory(m->ctx), false);
        return false;
    }

    StopFilter filter(stops, n_stops);
    generate_loop(m->ctx, vocab, max_tokens, temperature, filter, cb, user_data, nullptr);
    llama_memory_clear(llama_get_memory(m->ctx), false);
    if (out) *out = filter.text();
    return true;
}

} // namespace

// ── Inference ─────────────────────────────────────────────────────────────────

char* guardian_generate(
    GuardianModel* m, const char* prompt, int max_tokens, float temperature,
    const char* const* stops, int n_stops, int add_special)
{
    std::string result;
    if (!run_fresh(m, prompt, max_tokens, temperature, stops, n_stops, add_special,
                   nullptr, nullptr, &result)) return nullptr;
    return to_heap_string(result);
}

int guardian_generate_stream(
    GuardianModel* m, const char* prompt, int max_tokens, float temperature,
    const char* const* stops, int n_stops, int add_special,
    guardian_token_callback cb, void* user_data)
{
    if (!cb) return -1;
    return run_fresh(m, prompt, max_tokens, temperature, stops, n_stops, add_special,
                     cb, user_data, nullptr) ? 0 : -1;
}

char* guardian_complete(GuardianModel* m, const char* prompt, int max_tokens, float temperature) {
    return guardian_generate(m, prompt, max_tokens, temperature, nullptr, 0, 1);
}

int guardian_complete_stream(
    GuardianModel* m, const char* prompt, int max_tokens, float temperature,
    guardian_token_callback cb, void* user_data)
{
    return guardian_generate_stream(m, prompt, max_tokens, temperature, nullptr, 0, 1,
                                    cb, user_data);
}

void guardian_free_string(char* str) {
    free(str);
}

char* guardian_model_meta(GuardianModel* m, const char* key) {
    if (!m || !key) return nullptr;
    int32_t n = llama_model_meta_val_str(m->model, key, nullptr, 0);
    if (n < 0) return nullptr;
    std::string val(static_cast<size_t>(n) + 1, '\0');
    llama_model_meta_val_str(m->model, key, val.data(), val.size());
    val.resize(static_cast<size_t>(n));
    return to_heap_string(val);
}

char* guardian_model_bos_text(GuardianModel* m) {
    if (!m) return nullptr;
    const llama_vocab* vocab = llama_model_get_vocab(m->model);
    llama_token bos = llama_vocab_bos(vocab);
    if (bos == LLAMA_TOKEN_NULL) return nullptr;
    char piece[256];
    int n = llama_token_to_piece(vocab, bos, piece, sizeof(piece), 0, /*special=*/true);
    if (n <= 0) return nullptr;
    return to_heap_string(std::string(piece, static_cast<size_t>(n)));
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

// ── KV-cache sessions ────────────────────────────────────────────────────────

GuardianSession* guardian_session_new(GuardianModel* m, int n_ctx_size) {
    if (!m) return nullptr;

    if (n_ctx_size <= 0) n_ctx_size = static_cast<int>(llama_n_ctx(m->ctx));

    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = static_cast<uint32_t>(n_ctx_size);

    llama_context* ctx = llama_init_from_model(m->model, cparams);
    if (!ctx) return nullptr;

    return new GuardianSession{m->model, ctx, {}, n_ctx_size};
}

char* guardian_session_generate(
    GuardianSession* session, const char* full_prompt, int max_tokens, float temperature,
    const char* const* stops, int n_stops, int add_special)
{
    if (!session || !full_prompt) return nullptr;
    const llama_vocab* vocab = llama_model_get_vocab(session->model);

    std::vector<llama_token> tokens;
    if (!tokenize(vocab, full_prompt, session->n_ctx, add_special != 0, tokens)) return nullptr;
    if (tokens.empty()) return nullptr;
    if (static_cast<int>(tokens.size()) + max_tokens >= session->n_ctx) return nullptr;

    // Reuse the longest cached prefix that matches the new prompt. Always
    // leave at least one prompt token to evaluate so its logits are fresh.
    size_t keep = 0;
    const size_t limit = std::min(session->cached.size(), tokens.size() - 1);
    while (keep < limit && session->cached[keep] == tokens[keep]) ++keep;

    llama_memory_t mem = llama_get_memory(session->ctx);
    if (keep < session->cached.size()) {
        if (!llama_memory_seq_rm(mem, 0, static_cast<llama_pos>(keep), -1)) {
            // Partial removal unsupported: start from an empty cache.
            llama_memory_clear(mem, false);
            keep = 0;
        }
        session->cached.resize(keep);
    }

    llama_batch batch = llama_batch_get_one(tokens.data() + keep,
                                            static_cast<int32_t>(tokens.size() - keep));
    if (llama_decode(session->ctx, batch) != 0) return nullptr;
    session->cached.insert(session->cached.end(), tokens.begin() + keep, tokens.end());

    StopFilter filter(stops, n_stops);
    generate_loop(session->ctx, vocab, max_tokens, temperature, filter,
                  nullptr, nullptr, &session->cached);
    return to_heap_string(filter.text());
}

// When llama_batch.pos == nullptr, llama.cpp assigns positions starting from
// seq_pos_max(seq_id) + 1, so a batch continues from wherever the KV cache
// currently ends.
char* guardian_session_complete(
    GuardianSession* session, const char* full_prompt, int max_tokens, float temperature)
{
    return guardian_session_generate(session, full_prompt, max_tokens, temperature,
                                     nullptr, 0, 1);
}

void guardian_session_free(GuardianSession* session) {
    if (!session) return;
    llama_free(session->ctx);
    delete session;
}
