module PromptGuard.FFI
  ( GuardianOnnx
  , c_guardian_onnx_load
  , c_guardian_onnx_classify
  , c_guardian_onnx_free
  ) where

import Foreign.C.String (CString)
import Foreign.C.Types  (CFloat (..), CInt (..))
import Foreign.Ptr      (Ptr)

-- Opaque C-side handle; Haskell only ever passes it back to C.
data GuardianOnnx

foreign import ccall "guardian_onnx_load"
  c_guardian_onnx_load :: CString -> CString -> IO (Ptr GuardianOnnx)

-- Writes two floats into probs_out: [benign_prob, malicious_prob].
-- Returns 0 on success, non-zero on error.
foreign import ccall "guardian_onnx_classify"
  c_guardian_onnx_classify :: Ptr GuardianOnnx -> CString -> Ptr CFloat -> IO CInt

foreign import ccall "guardian_onnx_free"
  c_guardian_onnx_free :: Ptr GuardianOnnx -> IO ()
