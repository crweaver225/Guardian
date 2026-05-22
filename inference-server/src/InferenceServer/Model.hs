module InferenceServer.Model
  ( Model (..)   -- constructor exported so tests can build a null model
  , ModelError (..)
  , loadModel
  , freeModel
  , withModel
  , complete
  ) where

import           Control.Concurrent  (MVar, newMVar, withMVar)
import           Control.Exception   (Exception, bracket, throwIO)
import           Data.Text           (Text)
import qualified Data.Text           as T
import           Foreign.C.String    (peekCString, withCString)
import           Foreign.C.Types     (CFloat (..))
import           Foreign.Ptr         (Ptr, nullPtr)

import           InferenceServer.FFI

-- | Safe handle to a loaded model.
-- The MVar serialises inference calls — llama_context is not thread-safe.
data Model = Model
  { _ptr  :: !(Ptr GuardianModel)
  , _lock :: !(MVar ())
  }

data ModelError
  = ModelLoadError FilePath
  | InferenceError String
  deriving (Show)

instance Exception ModelError

loadModel :: FilePath -> Int -> IO Model
loadModel path nCtx = do
  ptr <- withCString path $ \p -> c_guardian_model_load p (fromIntegral nCtx)
  if ptr == nullPtr
    then throwIO (ModelLoadError path)
    else do
      lock <- newMVar ()
      pure Model { _ptr = ptr, _lock = lock }

freeModel :: Model -> IO ()
freeModel m = c_guardian_model_free (_ptr m)

withModel :: FilePath -> Int -> (Model -> IO a) -> IO a
withModel path nCtx = bracket (loadModel path nCtx) freeModel

complete :: Model -> Text -> Int -> Double -> IO Text
complete m prompt maxTokens temperature =
  withMVar (_lock m) $ \_ -> do
    result <- withCString (T.unpack prompt) $ \p ->
      c_guardian_complete
        (_ptr m)
        p
        (fromIntegral maxTokens)
        (CFloat (realToFrac temperature))
    if result == nullPtr
      then throwIO (InferenceError "guardian_complete returned NULL")
      else do
        text <- peekCString result
        c_guardian_free_string result
        pure (T.pack text)
