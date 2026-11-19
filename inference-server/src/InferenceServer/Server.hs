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
import           Data.IORef                 (atomicModifyIORef', newIORef, readIORef)
import qualified Data.ByteString.Lazy.Char8 as LBS
import           Data.Maybe                 (fromMaybe)
import           Data.Text                  (Text)
import qualified Data.Text                  as T
import           Servant
import           Servant.Types.SourceT      (SourceT (..), StepT (..))

import           InferenceServer.Config        (Config (..))
import           InferenceServer.Model         (Model, Session, complete, completeStream,
                                                freeModel, freeSession, generate,
                                                generateStream, loadModel, newSession,
                                                resumeSession, screenComplete,
                                                sessionGenerate)
import           InferenceServer.Profile       (ModelProfile (..), genOptionsFor,
                                                profileFor, renderFor)
import           InferenceServer.Prompt        (Parsed (..), PromptFormat (..),
                                                feedSplitter, flushSplitter, newSplitter,
                                                parseOutput, sectionText)
import           InferenceServer.Prompt.Detect (Overrides, loadOverrides, sourceText)
import           InferenceServer.ModelRegistry (ActivateRequest (..), ActivateResponse (..),
                                                ModelInfo, listModels)
import           InferenceServer.Screen        (formatGuardPrompt, parseGuardOutput)
import           InferenceServer.Session       (SessionStore, evictExpired, getSession,
                                                newSessionStore, upsertSession)
import           InferenceServer.Types         (ModelRequest (..), ModelResponse (..),
                                                ScreenRequest (..), ScreeningResult (..),
                                                StreamToken (..), ChatRequest (..),
                                                ChatResponse (..), ChatFrame (..),
                                                LoadedModelInfo (..))

type InferenceAPI
  =    "complete"             :> ReqBody '[JSON] ModelRequest   :> Post '[JSON] ModelResponse
  :<|> "complete" :> "stream" :> ReqBody '[JSON] ModelRequest   :> StreamPost NewlineFraming JSON (SourceT IO StreamToken)
  :<|> "screen"               :> ReqBody '[JSON] ScreenRequest  :> Post '[JSON] ScreeningResult
  :<|> "judge"                :> ReqBody '[JSON] ModelRequest   :> Post '[JSON] ModelResponse
  :<|> "models"               :> Get '[JSON] [ModelInfo]
  :<|> "models" :> "activate" :> ReqBody '[JSON] ActivateRequest :> Post '[JSON] ActivateResponse
  :<|> "health"               :> Get '[JSON] Text
  -- Message-based endpoints: the server applies each model's prompt format.
  :<|> "chat"                 :> ReqBody '[JSON] ChatRequest    :> Post '[JSON] ChatResponse
  :<|> "chat" :> "stream"     :> ReqBody '[JSON] ChatRequest    :> StreamPost NewlineFraming JSON (SourceT IO ChatFrame)
  :<|> "judge" :> "chat"      :> ReqBody '[JSON] ChatRequest    :> Post '[JSON] ChatResponse
  :<|> "models" :> "loaded"   :> Get '[JSON] [LoadedModelInfo]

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

  -- Choose each model's prompt format once, at load time.
  overrides <- loadOverrides (cfgFormatsPath cfg)
  mainProfile <- withMVarIO modelMVar (profileFor overrides (cfgModelPath cfg))
  mainProfileVar <- newTVarIO mainProfile
  mJudgeProfile <- traverse (profileFor overrides (fromMaybe "" (cfgJudgePath cfg))) mJudge
  let models = Models
        { mMain        = modelMVar
        , mMainProfile = mainProfileVar
        , mJudge       = (,) <$> mJudge <*> mJudgeProfile
        , mGuard       = mGuard
        , mOverrides   = overrides
        }
  logProfile "main " mainProfile
  mapM_ (logProfile "judge") mJudgeProfile

  pure $ serve (Proxy @InferenceAPI)
    (inferenceServer cfg models store activePathVar)

-- | Everything loaded in the server.
data Models = Models
  { mMain        :: MVar Model
  , mMainProfile :: TVar ModelProfile             -- ^ updated on hot-swap
  , mJudge       :: Maybe (Model, ModelProfile)   -- ^ Nothing: judge falls back to main
  , mGuard       :: Maybe Model
  , mOverrides   :: Overrides
  }

logProfile :: String -> ModelProfile -> IO ()
logProfile role p = putStrLn $
  "[format] " <> role <> ": " <> T.unpack (pfId (mpFormat p))
  <> " (from " <> T.unpack (sourceText (mpSource p)) <> ") — " <> mpPath p

withMVarIO :: MVar a -> (a -> IO b) -> IO b
withMVarIO mv f = modifyMVar mv $ \a -> (,) a <$> f a

inferenceServer
  :: Config -> Models -> SessionStore -> TVar FilePath
  -> Server InferenceAPI
inferenceServer cfg models store activePathVar
  =    handleComplete       cfg (mMain models) store
  :<|> handleCompleteStream (mMain models)
  :<|> handleScreen         (mGuard models)
  :<|> handleJudge          (mMain models) (fst <$> mJudge models)
  :<|> handleListModels     cfg activePathVar
  :<|> handleActivateModel  cfg models activePathVar
  :<|> handleHealth
  :<|> handleChat           cfg models store
  :<|> handleChatStream     models
  :<|> handleJudgeChat      models
  :<|> handleLoadedModels   models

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
  :: Config -> Models -> TVar FilePath -> ActivateRequest -> Handler ActivateResponse
handleActivateModel cfg models activePathVar req = do
  let newPath = arModelPath req
  result <- liftIO $ modifyMVar (mMain models) $ \old -> do
    eNew <- try @SomeException $
              loadModel newPath (cfgNCtx cfg) (cfgGpuLayers cfg)
    case eNew of
      Left ex  -> pure (old, Left (show ex))
      Right new -> do
        freeModel old
        profile <- profileFor (mOverrides models) newPath new
        logProfile "main " profile
        atomically $ do
          writeTVar activePathVar newPath
          writeTVar (mMainProfile models) profile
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
chanSource = chanSourceBy tokenDone

chanSourceBy :: (a -> Bool) -> Chan a -> SourceT IO a
chanSourceBy isDone chan = SourceT $ \k -> k (step chan)
  where
    step c = Effect $ do
      t <- readChan c
      if isDone t
        then return $ Yield t Stop
        else return $ Yield t (step c)

-- ---------------------------------------------------------------------------
-- Message-based endpoints
-- ---------------------------------------------------------------------------

-- | POST /chat — render the conversation with the active model's format,
-- generate with its stop strings, and split off any reasoning trace.
-- Reuses a KV-cache session when the request includes @session_id@.
handleChat :: Config -> Models -> SessionStore -> ChatRequest -> Handler ChatResponse
handleChat cfg models store req = do
  profile <- liftIO $ readTVarIO (mMainProfile models)
  let promptText = renderFor profile (crMessages req)
      opts       = genOptionsFor profile (fromMaybe 256 (crMaxTokens req))
                                         (fromMaybe 0.7 (crTemperature req))
      fresh m    = generate m promptText opts
  result <- liftIO $ case crSessionId req of
    Nothing  -> withMVarIO (mMain models) $ \m -> tryText (fresh m)
    Just sid -> runWithSession cfg (mMain models) store sid fresh
                  (\sess -> sessionGenerate sess promptText opts)
  case result of
    Left err  -> throwError err500 { errBody = LBS.pack err }
    Right raw -> pure (toChatResponse profile (crSessionId req) raw)

-- | POST /judge/chat — like /chat, on the judge model (or the main model when
-- no separate judge is loaded). Defaults suit short structured verdicts.
handleJudgeChat :: Models -> ChatRequest -> Handler ChatResponse
handleJudgeChat models req = do
  let maxTok = fromMaybe 300 (crMaxTokens req)
      temp   = fromMaybe 0.1 (crTemperature req)
      run profile m =
        tryText (generate m (renderFor profile (crMessages req))
                            (genOptionsFor profile maxTok temp))
  (profile, result) <- liftIO $ case mJudge models of
    Just (jm, jp) -> (,) jp <$> run jp jm
    Nothing       -> do
      mp <- readTVarIO (mMainProfile models)
      (,) mp <$> withMVarIO (mMain models) (run mp)
  case result of
    Left err  -> throwError err500 { errBody = LBS.pack err }
    Right raw -> pure (toChatResponse profile Nothing raw)

-- | POST /chat/stream — streaming /chat (no session support). Each frame is
-- labelled "reasoning" or "answer"; reasoning tags never reach the client.
handleChatStream :: Models -> ChatRequest -> Handler (SourceT IO ChatFrame)
handleChatStream models req = do
  chan <- liftIO newChan
  liftIO $ void $ forkIO $ do
    profile <- readTVarIO (mMainProfile models)
    let promptText = renderFor profile (crMessages req)
        opts       = genOptionsFor profile (fromMaybe 256 (crMaxTokens req))
                                           (fromMaybe 0.7 (crTemperature req))
        emit (sec, t) = writeChan chan (ChatFrame t (Just (sectionText sec)) False Nothing)
    splitter <- newIORef (newSplitter (mpFormat profile))
    r <- withMVarIO (mMain models) $ \m -> try @SomeException $
           generateStream m promptText opts $ \piece -> do
             out <- atomicModifyIORef' splitter (feedSplitter piece)
             mapM_ emit out
    readIORef splitter >>= mapM_ emit . flushSplitter
    writeChan chan $ case r of
      Left ex -> ChatFrame "" Nothing True (Just (T.pack (show ex)))
      Right _ -> ChatFrame "" Nothing True Nothing
  pure (chanSourceBy cfDone chan)

-- | GET /models/loaded — what's loaded and which prompt format each uses.
handleLoadedModels :: Models -> Handler [LoadedModelInfo]
handleLoadedModels models = liftIO $ do
  mainP <- readTVarIO (mMainProfile models)
  let info role p = LoadedModelInfo
        { lmiRole         = role
        , lmiPath         = mpPath p
        , lmiFormat       = Just (pfId (mpFormat p))
        , lmiFormatSource = Just (sourceText (mpSource p))
        , lmiReasoning    = maybe False (const True) (pfReasoning (mpFormat p))
        }
  pure $ [info "main" mainP]
      <> [info "judge" jp | Just (_, jp) <- [mJudge models]]
      <> [ LoadedModelInfo "guard" "" Nothing Nothing False | Just _ <- [mGuard models] ]

toChatResponse :: ModelProfile -> Maybe Text -> Text -> ChatResponse
toChatResponse profile sid raw =
  let parsed = parseOutput (mpFormat profile) raw
  in ChatResponse
       { chText      = parsedAnswer parsed
       , chReasoning = parsedReasoning parsed
       , chSessionId = sid
       , chFormat    = pfId (mpFormat profile)
       }

tryText :: IO Text -> IO (Either String Text)
tryText act = either (Left . show) Right <$> try @SomeException act

-- | Run on the session @sid@, creating it if needed. A session that fails
-- (context overflow, C error) is discarded and replaced by a fresh one; if a
-- session can't be created at all, generate without one.
runWithSession
  :: Config -> MVar Model -> SessionStore -> Text
  -> (Model -> IO Text)
  -> (Session -> IO (Either String Text))
  -> IO (Either String Text)
runWithSession cfg modelMVar store sid fresh onSession = do
  mSession <- getSession store sid
  case mSession of
    Just s  -> do
      r <- onSession s
      case r of
        Right t -> pure (Right t)
        Left _  -> freeSession s >> newOne
    Nothing -> newOne
  where
    newOne = withMVarIO modelMVar $ \model -> do
      mSess <- newSession model (cfgNCtx cfg)
      case mSess of
        Nothing   -> tryText (fresh model)
        Just sess -> do
          r <- onSession sess
          case r of
            Left err -> freeSession sess >> pure (Left err)
            Right t  -> upsertSession store sid sess >> pure (Right t)
