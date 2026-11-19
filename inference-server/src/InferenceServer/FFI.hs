module InferenceServer.FFI
  ( GuardianModel
  , GuardianSession
  , CTokenCallback
  , c_guardian_llama_init
  , c_guardian_llama_cleanup
  , c_guardian_model_load
  , c_guardian_model_free
  , c_guardian_complete
  , c_guardian_screen
  , c_guardian_free_string
  , mkTokenCallback
  , c_guardian_complete_stream
  , c_guardian_session_new
  , c_guardian_session_complete
  , c_guardian_session_free
  , c_guardian_generate
  , c_guardian_generate_stream
  , c_guardian_session_generate
  , c_guardian_model_meta
  , c_guardian_model_bos_text
  ) where

import           Foreign.C.String (CString)
import           Foreign.C.Types  (CFloat (..), CInt (..))
import           Foreign.Ptr      (FunPtr, Ptr)

-- Opaque handles to C-side structs.
-- Haskell never looks inside; it only passes Ptr X to C functions.
data GuardianModel
data GuardianSession

foreign import ccall "guardian_llama_init"
  c_guardian_llama_init :: IO ()

foreign import ccall "guardian_llama_cleanup"
  c_guardian_llama_cleanup :: IO ()

foreign import ccall "guardian_model_load"
  c_guardian_model_load :: CString -> CInt -> CInt -> IO (Ptr GuardianModel)

foreign import ccall "guardian_model_free"
  c_guardian_model_free :: Ptr GuardianModel -> IO ()

-- Returns a malloc'd C string; must be freed with c_guardian_free_string.
foreign import ccall "guardian_complete"
  c_guardian_complete :: Ptr GuardianModel -> CString -> CInt -> CFloat -> IO CString

-- | Classifier-mode completion: parse_special=true, add_special=false.
-- Use this for pre-formatted guard prompts (LLaMA Guard 3).
foreign import ccall "guardian_screen"
  c_guardian_screen :: Ptr GuardianModel -> CString -> CInt -> CFloat -> IO CString

foreign import ccall "guardian_free_string"
  c_guardian_free_string :: CString -> IO ()

-- | Haskell type matching the C guardian_token_callback signature.
type CTokenCallback = CString -> Ptr () -> IO ()

-- | Allocate a C function pointer wrapping a Haskell callback.
-- Free with freeHaskellFunPtr when no longer needed.
foreign import ccall "wrapper"
  mkTokenCallback :: CTokenCallback -> IO (FunPtr CTokenCallback)

-- | Streaming completion: fires the callback once per decoded token piece.
-- Returns 0 on success, -1 on error.
-- Must use 'safe' because the C function calls back into Haskell.
foreign import ccall safe "guardian_complete_stream"
  c_guardian_complete_stream
    :: Ptr GuardianModel
    -> CString
    -> CInt
    -> CFloat
    -> FunPtr CTokenCallback
    -> Ptr ()
    -> IO CInt

-- | Allocate an empty KV-cache session.  Pass 0 for n_ctx to reuse the
-- model's context window size.  Returns nullPtr on failure.
foreign import ccall unsafe "guardian_session_new"
  c_guardian_session_new :: Ptr GuardianModel -> CInt -> IO (Ptr GuardianSession)

-- | Resume completion from a saved session.  Returns nullPtr on overflow or
-- any C-level error; the caller should discard the session on NULL.
foreign import ccall unsafe "guardian_session_complete"
  c_guardian_session_complete
    :: Ptr GuardianSession -> CString -> CInt -> CFloat -> IO CString

-- | Free a session and its llama_context.
foreign import ccall unsafe "guardian_session_free"
  c_guardian_session_free :: Ptr GuardianSession -> IO ()

-- ---------------------------------------------------------------------------
-- Generation with stop sequences (see guardian_llama.h)
-- ---------------------------------------------------------------------------

-- | model, prompt, max_tokens, temperature, stops, n_stops, add_special.
-- Returns a malloc'd string (free with c_guardian_free_string) or NULL.
foreign import ccall safe "guardian_generate"
  c_guardian_generate
    :: Ptr GuardianModel -> CString -> CInt -> CFloat
    -> Ptr CString -> CInt -> CInt -> IO CString

-- | Streaming form; the callback only ever receives whole UTF-8 characters
-- and never part of a stop string. Returns 0 on success, -1 on error.
foreign import ccall safe "guardian_generate_stream"
  c_guardian_generate_stream
    :: Ptr GuardianModel -> CString -> CInt -> CFloat
    -> Ptr CString -> CInt -> CInt
    -> FunPtr CTokenCallback -> Ptr () -> IO CInt

-- | Session form; reuses the longest matching KV-cache prefix.
foreign import ccall safe "guardian_session_generate"
  c_guardian_session_generate
    :: Ptr GuardianSession -> CString -> CInt -> CFloat
    -> Ptr CString -> CInt -> CInt -> IO CString

-- | Read a GGUF metadata string; NULL when the key is absent.
foreign import ccall unsafe "guardian_model_meta"
  c_guardian_model_meta :: Ptr GuardianModel -> CString -> IO CString

-- | Text of the model's BOS token; NULL when it has none.
foreign import ccall unsafe "guardian_model_bos_text"
  c_guardian_model_bos_text :: Ptr GuardianModel -> IO CString
