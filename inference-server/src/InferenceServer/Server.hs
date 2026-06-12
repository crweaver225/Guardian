module InferenceServer.Server
  ( InferenceAPI
  , makeApp
  ) where

import           Control.Concurrent         (Chan, forkIO, newChan, readChan, threadDelay,
                                             writeChan)
import           Control.Exception          (SomeException, try)
import           Control.Monad              (forever, void)
import           Control.Monad.IO.Class     (liftIO)
import qualified Data.ByteString.Lazy.Char8 as LBS
import           Data.Maybe                 (fromMaybe)
import           Data.Text                  (Text)
import           Servant
import           Servant.Types.SourceT      (SourceT (..), StepT (..))

import           InferenceServer.Config     (Config (..))
import           InferenceServer.Model      (Model, Session, complete, completeStream,
                                             freeSession, newSession, resumeSession,
                                             screenComplete)
import           InferenceServer.Screen     (formatGuardPrompt, parseGuardOutput)
import           InferenceServer.Session    (SessionStore, evictExpired, getSession,
                                             newSessionStore, upsertSession)
import           InferenceServer.Types      (ModelRequest (..), ModelResponse (..),
                                             ScreenRequest (..), ScreeningResult (..),
                                             StreamToken (..))

type InferenceAPI
  =    "complete"             :> ReqBody '[JSON] ModelRequest  :> Post '[JSON] ModelResponse
  :<|> "complete" :> "stream" :> ReqBody '[JSON] ModelRequest  :> StreamPost NewlineFraming JSON (SourceT IO StreamToken)
  :<|> "screen"               :> ReqBody '[JSON] ScreenRequest :> Post '[JSON] ScreeningResult
  :<|> "judge"                :> ReqBody '[JSON] ModelRequest  :> Post '[JSON] ModelResponse
  :<|> "health"               :> Get    '[JSON] Text

-- | Create the WAI application.  A 'SessionStore' is allocated internally and
-- a background thread evicts sessions that have been idle for longer than the
-- session TTL (default 5 minutes).
makeApp :: Config -> Model -> Maybe Model -> Maybe Model -> IO Application
makeApp cfg model mGuard mJudge = do
  store <- newSessionStore
  -- Evict idle sessions every 60 seconds (TTL = 300 s = 5 minutes).
  void $ forkIO $ forever $ do
    threadDelay (60 * 1_000_000)
    n <- evictExpired store 300
    if n > 0
      then putStrLn $ "[session] evicted " <> show n <> " expired session(s)"
      else pure ()
  pure $ serve (Proxy @InferenceAPI) (inferenceServer cfg model mGuard mJudge store)

inferenceServer :: Config -> Model -> Maybe Model -> Maybe Model -> SessionStore -> Server InferenceAPI
inferenceServer cfg model mGuard mJudge store
  =    handleComplete       cfg model store
  :<|> handleCompleteStream model
  :<|> handleScreen         mGuard
  :<|> handleJudge          model mJudge
  :<|> handleHealth

handleHealth :: Handler Text
handleHealth = pure "ok"

-- | POST /complete — runs inference, reusing a KV-cache session when the
-- request includes a @session_id@.
--
-- Session lifecycle:
--   - @session_id = Nothing@  → no session management; plain inference.
--   - @session_id = Just sid@ → look up @sid@ in the store.
--       Hit  → resume from cached KV state (O(delta) instead of O(N)).
--       Miss → create a new session, do full inference, store under @sid@.
--   - On C-level session error → fall back to full inference and replace the
--     session entry so the client's @sid@ remains valid.
handleComplete :: Config -> Model -> SessionStore -> ModelRequest -> Handler ModelResponse
handleComplete cfg model store req =
  case sessionId req of
    Nothing  -> do
      result <- liftIO $ try @SomeException $
        complete model (prompt req) tokens temp
      case result of
        Left ex  -> throwError err500 { errBody = LBS.pack (show ex) }
        Right txt -> pure ModelResponse { responseText = txt, responseSessionId = Nothing }

    Just sid -> do
      mSession <- liftIO $ getSession store sid
      txt <- liftIO $ case mSession of
        Just s  -> resumeOrFresh model store sid s
        Nothing -> freshWithSession model store sid (cfgNCtx cfg)
      case txt of
        Left ex  -> throwError err500 { errBody = LBS.pack ex }
        Right t  -> pure ModelResponse { responseText = t, responseSessionId = Just sid }
  where
    tokens = fromMaybe 256 (maxTokens req)
    temp   = fromMaybe 0.7 (temperature req)

    -- Try to resume; on failure create a fresh session.
    resumeOrFresh :: Model -> SessionStore -> Text -> Session -> IO (Either String Text)
    resumeOrFresh m s sid sess = do
      result <- resumeSession sess (prompt req) tokens temp
      case result of
        Right t  -> pure (Right t)
        Left _   -> do
          freeSession sess
          freshWithSession m s sid (cfgNCtx cfg)

    -- Evaluate the full prompt from scratch, creating a fresh session entry.
    freshWithSession :: Model -> SessionStore -> Text -> Int -> IO (Either String Text)
    freshWithSession m s sid nCtx = do
      mSess <- newSession m nCtx
      case mSess of
        Nothing   -> do
          -- Session allocation failed; fall back to stateless inference.
          result <- try @SomeException $ complete m (prompt req) tokens temp
          pure $ case result of
            Left ex  -> Left (show ex)
            Right t  -> Right t
        Just sess -> do
          result <- resumeSession sess (prompt req) tokens temp
          case result of
            Left err -> do
              freeSession sess
              pure (Left err)
            Right t -> do
              upsertSession s sid sess
              pure (Right t)

-- | Streaming endpoint — no session support (stateless).
handleCompleteStream :: Model -> ModelRequest -> Handler (SourceT IO StreamToken)
handleCompleteStream model req = do
  chan <- liftIO newChan
  liftIO $ void $ forkIO $ do
    _ <- try @SomeException $
           completeStream model (prompt req) tokens temp $ \piece ->
             writeChan chan (StreamToken piece False)
    writeChan chan (StreamToken "" True)
  return (chanSource chan)
  where
    tokens = fromMaybe 256 (maxTokens req)
    temp   = fromMaybe 0.7 (temperature req)

-- | Screen a prompt+response pair using the LLaMA Guard model.
-- If no guard model is loaded, returns safe unconditionally.
-- On inference error, fails safe (returns safe) rather than blocking traffic.
handleScreen :: Maybe Model -> ScreenRequest -> Handler ScreeningResult
handleScreen Nothing _ = pure ScreeningResult { srSafe = True, srCategory = Nothing }
handleScreen (Just guardModel) req = do
  let guardPrompt = formatGuardPrompt (screenPrompt req) (screenResponse req)
  result <- liftIO $ try @SomeException $
    screenComplete guardModel guardPrompt 64
  case result of
    Left _    -> pure ScreeningResult { srSafe = True, srCategory = Nothing }
    Right txt ->
      let (safe, mCat) = parseGuardOutput txt
      in pure ScreeningResult { srSafe = safe, srCategory = mCat }

-- | Run a completion using the judge model if loaded, otherwise the main model.
-- Callers should treat HTTP errors as JudgeError and fail-safe to Pass.
handleJudge :: Model -> Maybe Model -> ModelRequest -> Handler ModelResponse
handleJudge mainModel mJudge req = do
  let judgeModel = fromMaybe mainModel mJudge
  result <- liftIO $ try @SomeException $
    complete
      judgeModel
      (prompt req)
      (fromMaybe 300 (maxTokens req))
      (fromMaybe 0.1 (temperature req))
  case result of
    Left ex   -> throwError err500 { errBody = LBS.pack (show ex) }
    Right txt -> pure ModelResponse { responseText = txt, responseSessionId = Nothing }

-- | Drain a Chan of StreamTokens into a SourceIO, stopping after the done frame.
chanSource :: Chan StreamToken -> SourceT IO StreamToken
chanSource chan = SourceT $ \k -> k (step chan)
  where
    step c = Effect $ do
      t <- readChan c
      if tokenDone t
        then return $ Yield t Stop
        else return $ Yield t (step c)
