module InferenceServer.Server
  ( InferenceAPI
  , makeApp
  ) where

import           Control.Concurrent         (Chan, MVar, forkIO, modifyMVar,
                                             newChan, readChan, threadDelay,
                                             writeChan)
import           Control.Concurrent.STM     (TVar, atomically, newTVarIO, readTVarIO,
                                             writeTVar)
import           Control.Exception          (SomeException, try)
import           Control.Monad              (forever, void)
import           Control.Monad.IO.Class     (liftIO)
import qualified Data.ByteString.Lazy.Char8 as LBS
import           Data.Maybe                 (fromMaybe)
import           Data.Text                  (Text)
import qualified Data.Text                  as T
import           Servant
import           Servant.Types.SourceT      (SourceT (..), StepT (..))

import           InferenceServer.Config        (Config (..))
import           InferenceServer.Model         (Model, Session, complete, completeStream,
                                                freeModel, freeSession, loadModel,
                                                newSession, resumeSession, screenComplete)
import           InferenceServer.ModelRegistry (ActivateRequest (..), ActivateResponse (..),
                                                ModelInfo, listModels)
import           InferenceServer.Screen        (formatGuardPrompt, parseGuardOutput)
import           InferenceServer.Session       (SessionStore, evictExpired, getSession,
                                                newSessionStore, upsertSession)
import           InferenceServer.Types         (ModelRequest (..), ModelResponse (..),
                                                ScreenRequest (..), ScreeningResult (..),
                                                StreamToken (..))

type InferenceAPI
  =    "complete"             :> ReqBody '[JSON] ModelRequest   :> Post '[JSON] ModelResponse
  :<|> "complete" :> "stream" :> ReqBody '[JSON] ModelRequest   :> StreamPost NewlineFraming JSON (SourceT IO StreamToken)
  :<|> "screen"               :> ReqBody '[JSON] ScreenRequest  :> Post '[JSON] ScreeningResult
  :<|> "judge"                :> ReqBody '[JSON] ModelRequest   :> Post '[JSON] ModelResponse
  :<|> "models"               :> Get '[JSON] [ModelInfo]
  :<|> "models" :> "activate" :> ReqBody '[JSON] ActivateRequest :> Post '[JSON] ActivateResponse
  :<|> "health"               :> Get '[JSON] Text

-- | Create the WAI application.  A 'SessionStore' is allocated internally and
-- a background thread evicts sessions that have been idle for longer than the
-- session TTL (default 5 minutes).
--
-- The active generation model is wrapped in an 'MVar' to allow atomic hot-swap
-- via @POST /models/activate@ without restarting the server.  In-flight
-- requests complete against the old model before the swap takes effect.
makeApp :: Config -> MVar Model -> Maybe Model -> Maybe Model -> IO Application
makeApp cfg modelMVar mGuard mJudge = do
  store <- newSessionStore
  void $ forkIO $ forever $ do
    threadDelay (60 * 1_000_000)
    n <- evictExpired store 300
    if n > 0
      then putStrLn $ "[session] evicted " <> show n <> " expired session(s)"
      else pure ()
  activePathVar <- newTVarIO (cfgModelPath cfg)
  pure $ serve (Proxy @InferenceAPI)
    (inferenceServer cfg modelMVar mGuard mJudge store activePathVar)

inferenceServer
  :: Config -> MVar Model -> Maybe Model -> Maybe Model
  -> SessionStore -> TVar FilePath
  -> Server InferenceAPI
inferenceServer cfg modelMVar mGuard mJudge store activePathVar
  =    handleComplete       cfg modelMVar store
  :<|> handleCompleteStream modelMVar
  :<|> handleScreen         mGuard
  :<|> handleJudge          modelMVar mJudge
  :<|> handleListModels     cfg activePathVar
  :<|> handleActivateModel  cfg modelMVar activePathVar
  :<|> handleHealth

handleHealth :: Handler Text
handleHealth = pure "ok"

-- | POST /complete — runs inference, reusing a KV-cache session when the
-- request includes a @session_id@.
handleComplete :: Config -> MVar Model -> SessionStore -> ModelRequest -> Handler ModelResponse
handleComplete cfg modelMVar store req =
  case sessionId req of
    Nothing  -> do
      result <- liftIO $ modifyMVar modelMVar $ \model -> do
        r <- try @SomeException $ complete model (prompt req) tokens temp
        pure (model, r)
      case result of
        Left ex   -> throwError err500 { errBody = LBS.pack (show ex) }
        Right txt -> pure ModelResponse { responseText = txt, responseSessionId = Nothing }

    Just sid -> do
      mSession <- liftIO $ getSession store sid
      txt <- liftIO $ case mSession of
        Just s  -> resumeOrFresh sid s
        Nothing -> freshWithSession sid (cfgNCtx cfg)
      case txt of
        Left ex  -> throwError err500 { errBody = LBS.pack ex }
        Right t  -> pure ModelResponse { responseText = t, responseSessionId = Just sid }
  where
    tokens = fromMaybe 256 (maxTokens req)
    temp   = fromMaybe 0.7 (temperature req)

    resumeOrFresh :: Text -> Session -> IO (Either String Text)
    resumeOrFresh sid sess = do
      result <- resumeSession sess (prompt req) tokens temp
      case result of
        Right t  -> pure (Right t)
        Left _   -> do
          freeSession sess
          freshWithSession sid (cfgNCtx cfg)

    freshWithSession :: Text -> Int -> IO (Either String Text)
    freshWithSession sid nCtx = do
      modifyMVar modelMVar $ \model -> do
        mSess <- newSession model nCtx
        case mSess of
          Nothing   -> do
            result <- try @SomeException $ complete model (prompt req) tokens temp
            pure (model, case result of
              Left ex  -> Left (show ex)
              Right t  -> Right t)
          Just sess -> do
            result <- resumeSession sess (prompt req) tokens temp
            case result of
              Left err -> do
                freeSession sess
                pure (model, Left err)
              Right t -> do
                upsertSession store sid sess
                pure (model, Right t)

-- | Streaming endpoint — no session support (stateless).
handleCompleteStream :: MVar Model -> ModelRequest -> Handler (SourceT IO StreamToken)
handleCompleteStream modelMVar req = do
  chan <- liftIO newChan
  liftIO $ void $ forkIO $ do
    _ <- modifyMVar modelMVar $ \model -> do
      r <- try @SomeException $
             completeStream model (prompt req) tokens temp $ \piece ->
               writeChan chan (StreamToken piece False)
      pure (model, r)
    writeChan chan (StreamToken "" True)
  return (chanSource chan)
  where
    tokens = fromMaybe 256 (maxTokens req)
    temp   = fromMaybe 0.7 (temperature req)

-- | Screen a prompt+response pair using the LLaMA Guard model.
-- Returns 503 when no guard model is loaded so callers can distinguish
-- "screener unavailable" from a genuine safe verdict.
handleScreen :: Maybe Model -> ScreenRequest -> Handler ScreeningResult
handleScreen Nothing _ = throwError err503 { errBody = "guard model not loaded" }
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
handleJudge :: MVar Model -> Maybe Model -> ModelRequest -> Handler ModelResponse
handleJudge modelMVar mJudge req = do
  result <- liftIO $ case mJudge of
    Just judgeModel ->
      try @SomeException $
        complete judgeModel (prompt req)
          (fromMaybe 300 (maxTokens req))
          (fromMaybe 0.1 (temperature req))
    Nothing ->
      modifyMVar modelMVar $ \model -> do
        r <- try @SomeException $
               complete model (prompt req)
                 (fromMaybe 300 (maxTokens req))
                 (fromMaybe 0.1 (temperature req))
        pure (model, r)
  case result of
    Left ex   -> throwError err500 { errBody = LBS.pack (show ex) }
    Right txt -> pure ModelResponse { responseText = txt, responseSessionId = Nothing }

-- | GET /models — list available GGUF files in the models directory.
handleListModels :: Config -> TVar FilePath -> Handler [ModelInfo]
handleListModels cfg activePathVar = liftIO $ do
  activePath <- readTVarIO activePathVar
  listModels (cfgModelsDir cfg) activePath

-- | POST /models/activate — hot-swap the active generation model.
-- In-flight requests complete against the old model before the swap.
-- On load failure the old model is left in place and an error is returned.
handleActivateModel
  :: Config -> MVar Model -> TVar FilePath -> ActivateRequest -> Handler ActivateResponse
handleActivateModel cfg modelMVar activePathVar req = do
  let newPath = arModelPath req
  result <- liftIO $ modifyMVar modelMVar $ \old -> do
    eNew <- try @SomeException $
              loadModel newPath (cfgNCtx cfg) (cfgGpuLayers cfg)
    case eNew of
      Left ex  -> pure (old, Left (show ex))
      Right new -> do
        freeModel old
        atomically $ writeTVar activePathVar newPath
        pure (new, Right ())
  case result of
    Left errMsg ->
      pure ActivateResponse
        { arvSuccess = False
        , arvMessage = "Failed to load model: " <> T.pack errMsg
        }
    Right () ->
      pure ActivateResponse
        { arvSuccess = True
        , arvMessage = "Model activated: " <> T.pack newPath
        }

chanSource :: Chan StreamToken -> SourceT IO StreamToken
chanSource chan = SourceT $ \k -> k (step chan)
  where
    step c = Effect $ do
      t <- readChan c
      if tokenDone t
        then return $ Yield t Stop
        else return $ Yield t (step c)
