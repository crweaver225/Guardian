module InferenceServer.Model
  ( Model (..)   -- constructor exported so tests can build a null model
  , Session (..) -- constructor exported so tests can build a null session
  , ModelError (..)
  , loadModel
  , freeModel
  , withModel
  , complete
  , completeStream
  , screenComplete
  , newSession
  , resumeSession
  , freeSession
  ) where

import           Control.Concurrent  (MVar, newMVar, withMVar)
import           Control.Exception   (Exception, bracket, throwIO)
import           Control.Monad       (when)
import           Data.Text           (Text)
import qualified Data.Text           as T
import           Foreign.C.String    (peekCString, withCString)
import           Foreign.C.Types     (CFloat (..))
import           Foreign.Ptr         (Ptr, freeHaskellFunPtr, nullPtr)

import           InferenceServer.FFI

-- | Safe handle to a loaded model.
-- The MVar serialises inference calls — llama_context is not thread-safe.
data Model = Model
  { _ptr  :: !(Ptr GuardianModel)
  , _lock :: !(MVar ())
  }

-- | Safe handle to a KV-cache session.
-- The MVar serialises per-session calls — a GuardianSession is not thread-safe.
data Session = Session
  { _sPtr  :: !(Ptr GuardianSession)
  , _sLock :: !(MVar ())
  }

data ModelError
  = ModelLoadError FilePath
  | InferenceError String
  deriving (Show)

instance Exception ModelError

loadModel :: FilePath -> Int -> Int -> IO Model
loadModel path nCtx gpuLayers = do
  ptr <- withCString path $ \p ->
    c_guardian_model_load p (fromIntegral nCtx) (fromIntegral gpuLayers)
  if ptr == nullPtr
    then throwIO (ModelLoadError path)
    else do
      lock <- newMVar ()
      pure Model { _ptr = ptr, _lock = lock }

freeModel :: Model -> IO ()
freeModel m = c_guardian_model_free (_ptr m)

withModel :: FilePath -> Int -> Int -> (Model -> IO a) -> IO a
withModel path nCtx gpuLayers = bracket (loadModel path nCtx gpuLayers) freeModel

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

-- | Classifier-mode completion for pre-formatted guard prompts.
-- Uses parse_special=true so that <|begin_of_text|> etc. are real tokens.
screenComplete :: Model -> Text -> Int -> IO Text
screenComplete m prompt maxTokens =
  withMVar (_lock m) $ \_ -> do
    result <- withCString (T.unpack prompt) $ \p ->
      c_guardian_screen
        (_ptr m)
        p
        (fromIntegral maxTokens)
        (CFloat 0.0)
    if result == nullPtr
      then throwIO (InferenceError "guardian_screen returned NULL")
      else do
        text <- peekCString result
        c_guardian_free_string result
        pure (T.pack text)

-- | Streaming completion: calls @onToken@ once per decoded token piece.
-- Holds the MVar lock for the full duration of inference (llama_context is
-- not thread-safe).  Throws 'InferenceError' if the C function returns -1.
completeStream :: Model -> Text -> Int -> Double -> (Text -> IO ()) -> IO ()
completeStream m prompt maxTokens temperature onToken =
  withMVar (_lock m) $ \_ ->
  withCString (T.unpack prompt) $ \cPrompt -> do
    cb <- mkTokenCallback $ \cPiece _ -> do
      piece <- peekCString cPiece
      onToken (T.pack piece)
    ret <- c_guardian_complete_stream
             (_ptr m)
             cPrompt
             (fromIntegral maxTokens)
             (CFloat (realToFrac temperature))
             cb
             nullPtr
    freeHaskellFunPtr cb
    when (ret /= 0) $ throwIO (InferenceError "guardian_complete_stream returned -1")

-- | Allocate a new empty KV-cache session tied to the given model.
-- Returns 'Nothing' if llama_context allocation fails (e.g. OOM).
-- Pass @nCtxSize = 0@ to reuse the model's configured context window.
newSession :: Model -> Int -> IO (Maybe Session)
newSession m nCtxSize =
  withMVar (_lock m) $ \_ -> do
    ptr <- c_guardian_session_new (_ptr m) (fromIntegral nCtxSize)
    if ptr == nullPtr
      then pure Nothing
      else do
        lk <- newMVar ()
        pure (Just Session { _sPtr = ptr, _sLock = lk })

-- | Resume completion from a cached session.
-- Returns 'Left' on context overflow or C-level error; the caller should
-- discard the session and fall back to a fresh 'complete' call.
resumeSession :: Session -> Text -> Int -> Double -> IO (Either String Text)
resumeSession s prompt maxTokens temperature =
  withMVar (_sLock s) $ \_ ->
  withCString (T.unpack prompt) $ \p -> do
    result <- c_guardian_session_complete
                (_sPtr s)
                p
                (fromIntegral maxTokens)
                (CFloat (realToFrac temperature))
    if result == nullPtr
      then pure (Left "guardian_session_complete returned NULL (overflow or error)")
      else do
        text <- peekCString result
        c_guardian_free_string result
        pure (Right (T.pack text))

-- | Release a session and its dedicated llama_context.
freeSession :: Session -> IO ()
freeSession s = c_guardian_session_free (_sPtr s)
