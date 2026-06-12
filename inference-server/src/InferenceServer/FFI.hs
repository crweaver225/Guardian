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
