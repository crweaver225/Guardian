module PromptGuard.Model
  ( OnnxModel (..)
  , ModelError (..)
  , loadOnnxModel
  , freeOnnxModel
  , classify
  ) where

import Control.Concurrent  (MVar, newMVar, withMVar)
import Control.Exception   (Exception, throwIO)
import Data.Text           (Text)
import qualified Data.Text as T
import Foreign.C.String    (withCString)
import Foreign.C.Types     (CFloat (..))
import Foreign.Marshal.Array (allocaArray, peekArray)
import Foreign.Ptr         (Ptr, nullPtr)

import PromptGuard.FFI

data OnnxModel = OnnxModel
  { _ptr  :: !(Ptr GuardianOnnx)
  , _lock :: !(MVar ())        -- ONNX Runtime sessions are not thread-safe
  }

data ModelError = ModelLoadError FilePath | ClassifyError String
  deriving (Show)

instance Exception ModelError

loadOnnxModel :: FilePath -> FilePath -> IO OnnxModel
loadOnnxModel modelPath tokPath = do
  ptr <- withCString modelPath $ \mp ->
           withCString tokPath  $ \tp ->
             c_guardian_onnx_load mp tp
  if ptr == nullPtr
    then throwIO (ModelLoadError modelPath)
    else OnnxModel ptr <$> newMVar ()

freeOnnxModel :: OnnxModel -> IO ()
freeOnnxModel m = c_guardian_onnx_free (_ptr m)

-- | Classify text, returning (benign_prob, malicious_prob).
classify :: OnnxModel -> Text -> IO (Double, Double)
classify m text =
  withMVar (_lock m) $ \_ ->
  withCString (T.unpack text) $ \cText ->
  allocaArray 2 $ \probsPtr -> do
    ret <- c_guardian_onnx_classify (_ptr m) cText probsPtr
    if ret /= 0
      then throwIO (ClassifyError "guardian_onnx_classify returned non-zero")
      else do
        [CFloat benign, CFloat malicious] <- peekArray 2 probsPtr
        pure (realToFrac benign, realToFrac malicious)
