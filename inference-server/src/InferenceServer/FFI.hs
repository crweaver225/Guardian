module InferenceServer.FFI
  ( GuardianModel
  , c_guardian_llama_init
  , c_guardian_llama_cleanup
  , c_guardian_model_load
  , c_guardian_model_free
  , c_guardian_complete
  , c_guardian_free_string
  ) where

import           Foreign.C.String (CString)
import           Foreign.C.Types  (CFloat (..), CInt (..))
import           Foreign.Ptr      (Ptr)

-- Opaque handle to the C-side GuardianModel struct.
-- Haskell never looks inside; it only passes Ptr GuardianModel to C functions.
data GuardianModel

foreign import ccall "guardian_llama_init"
  c_guardian_llama_init :: IO ()

foreign import ccall "guardian_llama_cleanup"
  c_guardian_llama_cleanup :: IO ()

foreign import ccall "guardian_model_load"
  c_guardian_model_load :: CString -> CInt -> IO (Ptr GuardianModel)

foreign import ccall "guardian_model_free"
  c_guardian_model_free :: Ptr GuardianModel -> IO ()

-- Returns a malloc'd C string; must be freed with c_guardian_free_string.
foreign import ccall "guardian_complete"
  c_guardian_complete :: Ptr GuardianModel -> CString -> CInt -> CFloat -> IO CString

foreign import ccall "guardian_free_string"
  c_guardian_free_string :: CString -> IO ()
