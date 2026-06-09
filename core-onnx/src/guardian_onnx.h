#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct GuardianOnnx GuardianOnnx;

/* Load an ONNX classification model and its SentencePiece tokenizer from disk.
 * model_path     — path to model.onnx
 * spm_model_path — path to spm.model (ships with DeBERTa-v3 / PromptGuard 2)
 * Returns NULL on failure (bad path, corrupt model, unsupported format).
 * Caller owns the returned pointer; free with guardian_onnx_free(). */
GuardianOnnx* guardian_onnx_load(const char* model_path,
                                  const char* spm_model_path);

/* Classify text.  Writes [benign_prob, malicious_prob] into probs_out.
 * Input is truncated to 512 tokens (PromptGuard architecture limit).
 * Returns 0 on success, non-zero on error (null ctx, inference failure). */
int guardian_onnx_classify(GuardianOnnx* ctx,
                            const char*   text,
                            float*        probs_out);

/* Free resources allocated by guardian_onnx_load.
 * Safe to call with NULL. */
void guardian_onnx_free(GuardianOnnx* ctx);

#ifdef __cplusplus
}
#endif
