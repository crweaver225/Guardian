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
    -- * Generation with stop sequences
  , GenOptions (..)
  , generate
  , generateStream
  , sessionGenerate
  , modelMeta
  , modelBosText
  ) where

import           Control.Concurrent  (MVar, newMVar, withMVar)
import           Control.Exception   (Exception, bracket, throwIO)
import           Control.Monad       (when)
import qualified Data.ByteString     as BS
import           Data.Text           (Text)
import qualified Data.Text           as T
import qualified Data.Text.Encoding  as TE
import           Foreign.C.String    (CString, peekCString, withCString)
import           Foreign.C.Types     (CFloat (..), CInt)
import           Foreign.Marshal.Array (withArrayLen)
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

-- ---------------------------------------------------------------------------
-- Generation with stop sequences
-- ---------------------------------------------------------------------------

-- | Per-call generation settings.
data GenOptions = GenOptions
  { goMaxTokens   :: !Int
  , goTemperature :: !Double
  , goStops       :: ![Text]  -- ^ generation ends at the first of these (not returned)
  , goAddSpecial  :: !Bool    -- ^ let the tokenizer add BOS; False when the
                              --   prompt already carries its own special tokens
  } deriving (Show, Eq)

-- | One-shot generation on the model's shared context.
generate :: Model -> Text -> GenOptions -> IO Text
generate m prompt opts =
  withMVar (_lock m) $ \_ ->
  withUtf8 prompt $ \cPrompt ->
  withStops (goStops opts) $ \cStops nStops -> do
    result <- c_guardian_generate (_ptr m) cPrompt
                (fromIntegral (goMaxTokens opts)) (cfloat (goTemperature opts))
                cStops nStops (cbool (goAddSpecial opts))
    takeCString "guardian_generate" result

-- | Streaming generation. @onPiece@ receives whole UTF-8 characters only and
-- never any part of a stop string.
generateStream :: Model -> Text -> GenOptions -> (Text -> IO ()) -> IO ()
generateStream m prompt opts onPiece =
  withMVar (_lock m) $ \_ ->
  withUtf8 prompt $ \cPrompt ->
  withStops (goStops opts) $ \cStops nStops -> do
    cb <- mkTokenCallback $ \cPiece _ -> peekUtf8 cPiece >>= onPiece
    ret <- c_guardian_generate_stream (_ptr m) cPrompt
             (fromIntegral (goMaxTokens opts)) (cfloat (goTemperature opts))
             cStops nStops (cbool (goAddSpecial opts)) cb nullPtr
    freeHaskellFunPtr cb
    when (ret /= 0) $ throwIO (InferenceError "guardian_generate_stream returned -1")

-- | Generation on a KV-cache session. 'Left' on context overflow or a C-level
-- error; the caller should discard the session and fall back to 'generate'.
sessionGenerate :: Session -> Text -> GenOptions -> IO (Either String Text)
sessionGenerate s prompt opts =
  withMVar (_sLock s) $ \_ ->
  withUtf8 prompt $ \cPrompt ->
  withStops (goStops opts) $ \cStops nStops -> do
    result <- c_guardian_session_generate (_sPtr s) cPrompt
                (fromIntegral (goMaxTokens opts)) (cfloat (goTemperature opts))
                cStops nStops (cbool (goAddSpecial opts))
    if result == nullPtr
      then pure (Left "guardian_session_generate returned NULL (overflow or error)")
      else Right <$> takeCString "guardian_session_generate" result

-- | Read a GGUF metadata string such as @tokenizer.chat_template@.
modelMeta :: Model -> Text -> IO (Maybe Text)
modelMeta m key =
  withUtf8 key $ \cKey -> do
    result <- c_guardian_model_meta (_ptr m) cKey
    if result == nullPtr
      then pure Nothing
      else Just <$> takeCString "guardian_model_meta" result

-- | Text of the model's BOS token, e.g. @<s>@ or @<|begin_of_text|>@.
modelBosText :: Model -> IO (Maybe Text)
modelBosText m = do
  result <- c_guardian_model_bos_text (_ptr m)
  if result == nullPtr
    then pure Nothing
    else Just <$> takeCString "guardian_model_bos_text" result

-- Marshalling helpers. Text crosses the FFI as UTF-8 explicitly rather than
-- through the locale-dependent String conversions.

withUtf8 :: Text -> (CString -> IO a) -> IO a
withUtf8 t = BS.useAsCString (TE.encodeUtf8 t)

peekUtf8 :: CString -> IO Text
peekUtf8 c = TE.decodeUtf8Lenient <$> BS.packCString c

-- | Copy a malloc'd result into Text and free it; throw on NULL.
takeCString :: String -> CString -> IO Text
takeCString fn c
  | c == nullPtr = throwIO (InferenceError (fn <> " returned NULL"))
  | otherwise    = do
      t <- peekUtf8 c
      c_guardian_free_string c
      pure t

withStops :: [Text] -> (Ptr CString -> CInt -> IO a) -> IO a
withStops stops k = go stops []
  where
    go []     acc = withArrayLen (reverse acc) $ \n arr -> k arr (fromIntegral n)
    go (t:ts) acc = withUtf8 t $ \c -> go ts (c : acc)

cfloat :: Double -> CFloat
cfloat = CFloat . realToFrac

cbool :: Bool -> CInt
cbool b = if b then 1 else 0
