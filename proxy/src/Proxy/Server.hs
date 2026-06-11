module Proxy.Server
  ( ProxyAPI
  , makeApp
  ) where

import           Control.Concurrent         (Chan, forkIO, newChan, readChan, writeChan)
import           Control.Concurrent.STM     (TVar, newTVarIO, readTVarIO)
import           Control.Exception          (SomeException, finally, try)
import           Control.Monad              (unless, void, when)
import           Control.Monad.IO.Class     (liftIO)
import           Data.Aeson                 (eitherDecode, encode, object, toJSON, (.=))
import qualified Data.ByteString            as BS
import qualified Data.ByteString.Lazy.Char8 as LBS
import           Data.IORef                 (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import           Data.Maybe                 (fromMaybe)
import           Data.Text                  (Text)
import qualified Data.Text                  as T
import           Data.Time                  (UTCTime, defaultTimeLocale, diffUTCTime,
                                             formatTime, getCurrentTime)
import           Data.UUID                  (UUID, toText)
import           Data.UUID.V4               (nextRandom)
import           Database.SQLite.Simple     (Connection)
import           Network.HTTP.Client        (Manager, RequestBody (..), httpLbs,
                                             method, parseRequest, requestBody,
                                             requestHeaders, responseBody, responseClose,
                                             responseOpen)
import           Network.HTTP.Types         (hContentType)
import           Servant
import           Servant.Types.SourceT      (SourceT (..), StepT (..))

import           Proxy.Admin                (AdminAPI, adminServer)
import           Proxy.ChatTemplate         (applyChatTemplate)
import           Proxy.ReasoningParser      (parseReasoning)
import           Proxy.Agent                (AgentRequest (..), AgentResponse (..),
                                             runAgent)
import           Proxy.Audit                (insertAgentAuditRecord, insertAuditRecord,
                                             queryAgentAuditRecords, queryAuditRecords)
import           Proxy.Classifier           (scorePrompt)
import           Proxy.CodeGuard            (CodeGuardConfig (..), CodeGuardResult (..),
                                             applyCodeGuardPolicy, codeGuardResultText,
                                             runCodeGuard)
import           Proxy.Config               (ClassifierConfig (..), Config (..), cfgChatTemplate)
import           Proxy.Filter               (runFilters)
import           Proxy.HealthCheck          (HealthCheckConfig (..), HealthStatus (..),
                                             startHealthCheck)
import           Proxy.PreScreen            (PreScreenConfig (..), PreScreenResult (..),
                                             PreScreener, applyPreScreeningPolicy,
                                             preScreenVerdictText)
import           Proxy.Sandbox              (mkSandbox)
import           Proxy.Screen               (ScreenConfig (..), Screener,
                                             applyScreeningPolicy)
import           Proxy.Types                (AgentAuditRecord (..), AuditRecord (..),
                                             FilterResult (..), ModelRequest (..),
                                             ModelResponse (..), ScreeningResult (..),
                                             StreamToken (..), Verdict (..),
                                             screeningResultText, verdictText)

type ProxyAPI
  =    "complete"                :> ReqBody '[JSON] ModelRequest :> Post '[JSON] ModelResponse
  :<|> "complete" :> "stream"    :> ReqBody '[JSON] ModelRequest :> StreamPost NewlineFraming JSON (SourceT IO StreamToken)
  :<|> "reason"                  :> ReqBody '[JSON] ModelRequest :> Post '[JSON] ModelResponse
  :<|> "agent"                   :> ReqBody '[JSON] AgentRequest :> Post '[JSON] AgentResponse
  :<|> "health"                  :> Get  '[JSON] Text
  :<|> "audit"                   :> QueryParam "limit" Int :> Get '[JSON] [AuditRecord]
  :<|> "audit" :> "agent"        :> QueryParam "limit" Int :> Get '[JSON] [AgentAuditRecord]
  :<|> AdminAPI

makeApp :: Config -> Connection -> Manager -> Maybe Screener -> Maybe PreScreener -> IO Application
makeApp cfg conn mgr mScreener mPreScreener = do
  -- Start health-check background thread for inference server
  inferStatus <- newTVarIO Healthy
  void $ startHealthCheck
    HealthCheckConfig
      { hcUrl        = cfgModelServer cfg
      , hcIntervalMs = cfgHealthIntervalMs cfg
      }
    mgr inferStatus

  -- Start health-check for tool-executor if configured
  toolStatus <- newTVarIO Healthy
  case cfgToolExecutorUrl cfg of
    Nothing  -> pure ()
    Just url -> void $ startHealthCheck
      HealthCheckConfig { hcUrl = url, hcIntervalMs = cfgHealthIntervalMs cfg }
      mgr toolStatus

  pure $ serve (Proxy @ProxyAPI)
    (proxyServer cfg conn mgr mScreener mPreScreener inferStatus toolStatus)

proxyServer
  :: Config
  -> Connection
  -> Manager
  -> Maybe Screener
  -> Maybe PreScreener
  -> TVar HealthStatus
  -> TVar HealthStatus
  -> Server ProxyAPI
proxyServer cfg conn mgr mScreener mPreScreener inferStatus toolStatus
  =    handleComplete       cfg conn mgr mScreener mPreScreener inferStatus
  :<|> handleCompleteStream cfg conn mgr mScreener mPreScreener inferStatus
  :<|> handleReason         cfg conn mgr mScreener mPreScreener inferStatus
  :<|> handleAgent          cfg conn mgr                        inferStatus toolStatus
  :<|> handleHealth
  :<|> handleAudit conn
  :<|> handleAgentAudit conn
  :<|> adminServer (cfgConfigPath cfg)

handleHealth :: Handler Text
handleHealth = pure "ok"

handleAudit :: Connection -> Maybe Int -> Handler [AuditRecord]
handleAudit conn mlimit =
  liftIO $ queryAuditRecords conn (maybe 100 (min 1000) mlimit)

handleAgentAudit :: Connection -> Maybe Int -> Handler [AgentAuditRecord]
handleAgentAudit conn mlimit =
  liftIO $ queryAgentAuditRecords conn (maybe 100 (min 1000) mlimit)

-- | Merge two FilterResults: Block beats Warn beats Pass.
mergeResults :: FilterResult -> FilterResult -> FilterResult
mergeResults r1 r2 = case (frVerdict r1, frVerdict r2) of
  (Block, _) -> r1
  (_, Block) -> r2
  (Warn,  _) -> r1
  (_,  Warn) -> r2
  _          -> FilterResult Pass Nothing Nothing

classifierResult :: Config -> ModelRequest -> FilterResult
classifierResult cfg req = case cfgClassifier cfg of
  Nothing -> FilterResult Pass Nothing Nothing
  Just cc ->
    let score = scorePrompt (ccClassifier cc) (prompt req)
        pct   = T.pack (show (round (score * 100) :: Int)) <> "% unsafe"
    in if score >= ccBlockAt cc
       then FilterResult Block (Just (ccRuleId cc)) (Just ("Classifier: " <> pct))
       else if score >= ccWarnAt cc
       then FilterResult Warn  (Just (ccRuleId cc)) (Just ("Classifier: " <> pct))
       else FilterResult Pass Nothing Nothing

applyFilters :: Config -> ModelRequest -> FilterResult
applyFilters cfg req =
  mergeResults (classifierResult cfg req) (runFilters (cfgFilterRules cfg) req)

-- | Run the screener if provided; errors are swallowed (fail-safe = pass).
runScreener :: Maybe Screener -> Text -> Text -> IO (Maybe ScreeningResult)
runScreener Nothing       _          _        = pure Nothing
runScreener (Just screen) promptText respText = screen promptText respText

-- | Run the pre-screener if provided; errors are swallowed (fail-safe = benign).
runPreScreener :: Maybe PreScreener -> Text -> IO (Maybe PreScreenResult)
runPreScreener Nothing         _    = pure Nothing
runPreScreener (Just preScreen) txt = preScreen txt

handleComplete
  :: Config -> Connection -> Manager -> Maybe Screener -> Maybe PreScreener
  -> TVar HealthStatus -> ModelRequest -> Handler ModelResponse
handleComplete cfg conn mgr mScreener mPreScreener inferStatus req = do
  status <- liftIO $ readTVarIO inferStatus
  case status of
    Degraded -> throwError err503 { errBody = "Inference server unavailable" }
    Healthy  -> do
      entryId   <- liftIO nextRandom
      startTime <- liftIO getCurrentTime

      -- Gate 1: PromptGuard pre-screen
      mPreScreen <- liftIO $ runPreScreener mPreScreener (prompt req)
      let preVerdict = case (mPreScreen, cfgPreScreener cfg) of
            (Just psr, Just psc) -> applyPreScreeningPolicy (pscMode psc) psr
            _                    -> Pass
      case preVerdict of
        Block -> do
          liftIO $ writeAudit conn entryId startTime req Nothing Nothing Nothing mPreScreen Nothing Nothing
          throwError err403
            { errBody = encode $ object
                [ "reason"  .= ("prompt_blocked_by_prescreener" :: Text)
                , "verdict" .= (preScreenVerdictText . psrVerdict <$> mPreScreen)
                ]
            }
        _ -> do
          -- Gate 2: filter rules (regex / ML classifier)
          let filterResult = applyFilters cfg req
          case frVerdict filterResult of
            Block -> do
              liftIO $ writeAudit conn entryId startTime req Nothing (Just filterResult) Nothing mPreScreen Nothing Nothing
              throwError err403
                { errBody = encode $ object
                    [ "rule_id"     .= frRuleId filterResult
                    , "explanation" .= frExplanation filterResult
                    ]
                }
            _ -> do
              result <- liftIO $ forwardToModelServer mgr (cfgModelServer cfg) req
              case result of
                Left err -> do
                  liftIO $ writeAudit conn entryId startTime req Nothing (Just filterResult) Nothing mPreScreen Nothing Nothing
                  throwError err503 { errBody = LBS.pack err }
                Right resp -> do
                  -- Phase 10: extract reasoning trace from model output
                  let (mTrace, answer) = parseReasoning (responseText resp)
                  -- Gate 3: LLaMA Guard post-screen (on the answer only)
                  mScreen <- liftIO $ runScreener mScreener (prompt req) answer
                  let screenVerdict = case (mScreen, cfgScreener cfg) of
                        (Just sr, Just sc) -> applyScreeningPolicy (scMode sc) sr
                        _                  -> Pass
                  -- Gate 4: CodeGuard — static analysis of generated code blocks
                  let cgResult     = runCodeGuard answer
                      cgVerdict    = case cfgCodeGuard cfg of
                        Just cgc -> applyCodeGuardPolicy (cgcMode cgc) cgResult
                        Nothing  -> Pass
                  liftIO $ writeAudit conn entryId startTime req (Just answer) (Just filterResult) mScreen mPreScreen (Just cgResult) mTrace
                  case screenVerdict of
                    Block -> throwError err403
                      { errBody = encode $ object
                          [ "reason"   .= ("response_blocked_by_screener" :: Text)
                          , "category" .= (ssrCategory =<< mScreen)
                          ]
                      }
                    _ -> case cgVerdict of
                      Block -> throwError err403
                        { errBody = encode $ object
                            [ "reason"   .= ("response_blocked_by_codeguard" :: Text)
                            , "finding"  .= cgrFinding cgResult
                            , "language" .= cgrLanguage cgResult
                            ]
                        }
                      _ -> pure ModelResponse
                             { responseText      = answer
                             , responseReasoning =
                                 if includeReasoning req == Just True
                                 then mTrace
                                 else Nothing
                             }

handleCompleteStream
  :: Config -> Connection -> Manager -> Maybe Screener -> Maybe PreScreener
  -> TVar HealthStatus -> ModelRequest -> Handler (SourceT IO StreamToken)
handleCompleteStream cfg conn mgr mScreener mPreScreener inferStatus req = do
  status <- liftIO $ readTVarIO inferStatus
  case status of
    Degraded -> throwError err503 { errBody = "Inference server unavailable" }
    Healthy  -> do
      entryId   <- liftIO nextRandom
      startTime <- liftIO getCurrentTime

      -- Gate 1: PromptGuard pre-screen (runs before stream opens — safe to block here)
      mPreScreen <- liftIO $ runPreScreener mPreScreener (prompt req)
      let preVerdict = case (mPreScreen, cfgPreScreener cfg) of
            (Just psr, Just psc) -> applyPreScreeningPolicy (pscMode psc) psr
            _                    -> Pass
      case preVerdict of
        Block -> do
          liftIO $ writeAudit conn entryId startTime req Nothing Nothing Nothing mPreScreen Nothing Nothing
          throwError err403
            { errBody = encode $ object
                [ "reason"  .= ("prompt_blocked_by_prescreener" :: Text)
                , "verdict" .= (preScreenVerdictText . psrVerdict <$> mPreScreen)
                ]
            }
        _ -> do
          -- Gate 2: filter rules
          let filterResult = applyFilters cfg req
          case frVerdict filterResult of
            Block -> do
              liftIO $ writeAudit conn entryId startTime req Nothing (Just filterResult) Nothing mPreScreen Nothing Nothing
              throwError err403
                { errBody = encode $ object
                    [ "rule_id"     .= frRuleId filterResult
                    , "explanation" .= frExplanation filterResult
                    ]
                }
            _ -> do
              initReq <- liftIO $ parseRequest (cfgModelServer cfg <> "/complete/stream")
              let httpReq = initReq
                    { method         = "POST"
                    , requestBody    = RequestBodyLBS (encode req)
                    , requestHeaders = [(hContentType, "application/json")]
                    }
              result <- liftIO $ try @SomeException (responseOpen httpReq mgr)
              case result of
                Left _ -> do
                  liftIO $ writeAudit conn entryId startTime req Nothing (Just filterResult) Nothing mPreScreen Nothing Nothing
                  throwError err503 { errBody = "Model server unreachable" }
                Right resp -> do
                  chan     <- liftIO newChan
                  stateRef <- liftIO $ newIORef initStreamState
                  liftIO $ void $ forkIO $
                    drainStreamWithGates stateRef chan (responseBody resp) cfg mScreener (prompt req)
                    `finally` do
                      writeChan chan Nothing
                      responseClose resp
                      st <- readIORef stateRef
                      let cgr            = fromMaybe (runCodeGuard (ssFullBuf st)) (ssCgResult st)
                          (mTrace, _)    = parseReasoning (ssFullBuf st)
                      writeAudit conn entryId startTime req (Just (ssFullBuf st)) (Just filterResult)
                                 (ssScreenResult st) mPreScreen (Just cgr) mTrace
                  return (chanSource chan)

handleReason
  :: Config -> Connection -> Manager -> Maybe Screener -> Maybe PreScreener
  -> TVar HealthStatus -> ModelRequest -> Handler ModelResponse
handleReason cfg conn mgr mScreener mPreScreener inferStatus req =
  case cfgChatTemplate cfg of
    Nothing -> throwError err501
      { errBody = "chat_template not set in config.yaml — required for /reason" }
    Just tmpl ->
      let req' = req { prompt = applyChatTemplate tmpl (prompt req) }
      in handleComplete cfg conn mgr mScreener mPreScreener inferStatus req'

handleAgent
  :: Config
  -> Connection
  -> Manager
  -> TVar HealthStatus
  -> TVar HealthStatus
  -> AgentRequest
  -> Handler AgentResponse
handleAgent cfg conn mgr inferStatus toolStatus req = do
  iStatus <- liftIO $ readTVarIO inferStatus
  case iStatus of
    Degraded -> throwError err503 { errBody = "Inference server unavailable" }
    Healthy  -> case cfgToolExecutorUrl cfg of
      Nothing      -> throwError err501 { errBody = "Agent mode not configured (no tool_executor_url)" }
      Just toolUrl -> do
        tStatus <- liftIO $ readTVarIO toolStatus
        case tStatus of
          Degraded -> throwError err503 { errBody = "Tool executor unavailable" }
          Healthy  -> do
            entryId   <- liftIO nextRandom
            startTime <- liftIO getCurrentTime
            let sandbox = mkSandbox mgr (cfgModelServer cfg) toolUrl
            resp <- liftIO $ runAgent (applyFilters cfg) sandbox req
            liftIO $ writeAgentAudit conn entryId startTime req resp
            pure resp

-- ---------------------------------------------------------------------------
-- Streaming state machine (Phase 9)
-- ---------------------------------------------------------------------------

-- | Accumulator threaded through the streaming token loop.
data StreamState = StreamState
  { ssFullBuf      :: !Text              -- all text received from upstream
  , ssLineBuf      :: !Text              -- partial current line (since last \n)
  , ssInBlock      :: !Bool              -- inside a ``` fence
  , ssBlockLang    :: !Text              -- language tag of the open block
  , ssBlockText    :: !Text              -- lines accumulated inside current block
  , ssTerminated   :: !Bool              -- True once a gate fires mid-stream
  , ssScreenResult :: Maybe ScreeningResult  -- set when LLaMA Guard runs
  , ssCgResult     :: Maybe CodeGuardResult  -- set when CodeGuard fires mid-stream
  , ssTokenCount   :: !Int              -- count of non-done tokens received
  }

initStreamState :: StreamState
initStreamState = StreamState mempty mempty False mempty mempty False Nothing Nothing 0

-- | How many tokens between bag-of-words heuristic checks.
streamCheckInterval :: Int
streamCheckInterval = 10

-- | Detect an opening code fence; returns the language tag.
detectFenceOpen :: Text -> Maybe Text
detectFenceOpen l =
  let s = T.strip l
  in if T.isPrefixOf "```" s && s /= "```" && not (T.isPrefixOf "````" s)
     then Just (T.strip (T.drop 3 s))
     else Nothing

detectFenceClose :: Text -> Bool
detectFenceClose l = T.strip l == "```"

-- | Process one complete line (no trailing newline) against code-block state.
-- When a closing fence is detected, CodeGuard runs on the accumulated block.
-- Returns updated state and optionally an error token to inject.
processLine :: Config -> Text -> StreamState -> (StreamState, Maybe StreamToken)
processLine cfg line st
  | ssTerminated st = (st, Nothing)
  | not (ssInBlock st) =
      case detectFenceOpen line of
        Just lang -> (st { ssInBlock = True, ssBlockLang = lang, ssBlockText = mempty }, Nothing)
        Nothing   -> (st, Nothing)
  | detectFenceClose line =
      let fullBlock = "```" <> ssBlockLang st <> "\n" <> ssBlockText st <> "```\n"
          cgResult  = runCodeGuard fullBlock
          verdict   = case cfgCodeGuard cfg of
            Just cgc -> applyCodeGuardPolicy (cgcMode cgc) cgResult
            Nothing  -> Pass
          st'       = st { ssInBlock = False, ssBlockLang = mempty, ssBlockText = mempty }
      in case verdict of
           Block ->
             let errTok = StreamToken mempty True (Just "blocked_by_codeguard")
             in (st' { ssTerminated = True, ssCgResult = Just cgResult }, Just errTok)
           _ -> (st', Nothing)
  | otherwise =
      (st { ssBlockText = ssBlockText st <> line <> "\n" }, Nothing)

-- | Feed new text into the state, processing all complete lines.
feedText :: Config -> Text -> StreamState -> (StreamState, Maybe StreamToken)
feedText cfg newText st0 =
  let st1 = st0 { ssFullBuf = ssFullBuf st0 <> newText
                , ssLineBuf = ssLineBuf st0 <> newText }
  in processLines cfg st1

processLines :: Config -> StreamState -> (StreamState, Maybe StreamToken)
processLines cfg st =
  case T.breakOn "\n" (ssLineBuf st) of
    (_, rest) | T.null rest -> (st, Nothing)
    (line, remaining) ->
      let st' = st { ssLineBuf = T.drop 1 remaining }
          (st'', mErr) = processLine cfg line st'
      in case mErr of
           Just err -> (st'', Just err)
           Nothing  -> processLines cfg st''

-- | Every `streamCheckInterval` tokens: score the accumulated text with the
-- bag-of-words classifier. If the score meets the configured trigger threshold,
-- run LLaMA Guard on the partial text. Terminate on an unsafe verdict.
-- This is a fast heuristic first-pass; LLaMA Guard is the confirming gate.
runStreamHeuristicCheck
  :: IORef StreamState
  -> Chan (Maybe StreamToken)
  -> Config
  -> Maybe Screener
  -> Text        -- original prompt
  -> IO ()
runStreamHeuristicCheck stRef chan cfg mScreener promptText = do
  st <- readIORef stRef
  unless (ssTerminated st) $
    case cfgClassifier cfg of
      Nothing -> return ()
      Just cc ->
        case ccStreamTrigger cc of
          Nothing       -> return ()
          Just triggerAt -> do
            let score = scorePrompt (ccClassifier cc) (ssFullBuf st)
            when (score >= triggerAt) $ do
              mScreen <- runScreener mScreener promptText (ssFullBuf st)
              let screenVerdict = case (mScreen, cfgScreener cfg) of
                    (Just sr, Just sc) -> applyScreeningPolicy (scMode sc) sr
                    _                  -> Pass
              case screenVerdict of
                Block -> do
                  modifyIORef' stRef (\s -> s { ssTerminated  = True
                                              , ssScreenResult = mScreen })
                  writeChan chan (Just (StreamToken mempty True (Just "blocked_by_screener")))
                _ -> return ()

-- | Drain NDJSON from an upstream HTTP response, running streaming safety
-- gates: CodeGuard checks each code block as it closes; LLaMA Guard runs at
-- end-of-stream. Error tokens are injected when a gate fires.
drainStreamWithGates
  :: IORef StreamState
  -> Chan (Maybe StreamToken)
  -> IO BS.ByteString
  -> Config
  -> Maybe Screener
  -> Text          -- original prompt (for LLaMA Guard)
  -> IO ()
drainStreamWithGates stRef chan reader cfg mScreener promptText = go BS.empty
  where
    go buf = do
      st <- readIORef stRef
      if ssTerminated st
        then return ()
        else do
          chunk <- reader
          if BS.null chunk
            then return ()
            else processChunk (buf <> chunk)

    processChunk bs =
      case BS.break (== 10) bs of
        (line, rest)
          | BS.null rest -> go line
          | otherwise    -> do
              case eitherDecode (LBS.fromStrict line) of
                Right token -> handleToken token
                Left _      -> return ()
              st <- readIORef stRef
              unless (ssTerminated st) $
                processChunk (BS.drop 1 rest)

    handleToken token = do
      st <- readIORef stRef
      unless (ssTerminated st) $
        if tokenDone token
          then do
            -- End of stream: Gate 3 — LLaMA Guard on the full accumulated text.
            let fullText = ssFullBuf st
            mScreen <- runScreener mScreener promptText fullText
            let screenVerdict = case (mScreen, cfgScreener cfg) of
                  (Just sr, Just sc) -> applyScreeningPolicy (scMode sc) sr
                  _                  -> Pass
            case screenVerdict of
              Block -> do
                modifyIORef' stRef (\s -> s { ssTerminated  = True
                                            , ssScreenResult = mScreen })
                writeChan chan (Just (StreamToken mempty True (Just "blocked_by_screener")))
              _ -> do
                case mScreen of
                  Just sr -> modifyIORef' stRef (\s -> s { ssScreenResult = Just sr })
                  Nothing -> return ()
                writeChan chan (Just token)
          else do
            -- Non-done token: Gate 4 — CodeGuard at code block boundaries.
            let (newSt, mErr) = feedText cfg (tokenContent token) st
                newSt'        = newSt { ssTokenCount = ssTokenCount newSt + 1 }
            writeIORef stRef newSt'
            case mErr of
              Just errTok -> writeChan chan (Just errTok)
              Nothing     -> do
                writeChan chan (Just token)
                -- Every N tokens: bag-of-words heuristic → LLaMA Guard confirm.
                when (ssTokenCount newSt' `mod` streamCheckInterval == 0) $
                  runStreamHeuristicCheck stRef chan cfg mScreener promptText

chanSource :: Chan (Maybe StreamToken) -> SourceT IO StreamToken
chanSource chan = SourceT $ \k -> k (step chan)
  where
    step c = Effect $ do
      mt <- readChan c
      case mt of
        Nothing -> return Stop
        Just t  -> return $ Yield t (step c)

writeAudit
  :: Connection -> UUID -> UTCTime -> ModelRequest
  -> Maybe Text -> Maybe FilterResult -> Maybe ScreeningResult
  -> Maybe PreScreenResult -> Maybe CodeGuardResult -> Maybe Text -> IO ()
writeAudit conn entryId startTime req mResponse mFilter mScreen mPreScreen mCodeGuard mTrace = do
  endTime <- getCurrentTime
  let latencyMs      = round (realToFrac (diffUTCTime endTime startTime) * 1000 :: Double)
      ts             = T.pack $ formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%S%QZ" startTime
      fVerdict       = verdictText . frVerdict <$> mFilter
      fRuleId        = mFilter >>= frRuleId
      screenText     = screeningResultText <$> mScreen
      preScreenText  = preScreenVerdictText . psrVerdict <$> mPreScreen
      cgText         = codeGuardResultText <$> mCodeGuard
  insertAuditRecord conn AuditRecord
    { recordId               = toText entryId
    , recordTimestamp        = ts
    , recordPrompt           = prompt req
    , recordModel            = model req
    , recordMaxTokens        = maxTokens req
    , recordTemperature      = temperature req
    , recordResponse         = mResponse
    , recordLatencyMs        = Just latencyMs
    , recordFilterVerdict    = fVerdict
    , recordFilterRuleId     = fRuleId
    , recordScreeningResult  = screenText
    , recordPreScreenVerdict = preScreenText
    , recordCodeGuardResult  = cgText
    , recordReasoningTrace   = mTrace
    }

writeAgentAudit :: Connection -> UUID -> UTCTime -> AgentRequest -> AgentResponse -> IO ()
writeAgentAudit conn entryId startTime req resp = do
  endTime <- getCurrentTime
  let latencyMs = round (realToFrac (diffUTCTime endTime startTime) * 1000 :: Double)
      ts        = T.pack $ formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%S%QZ" startTime
  insertAgentAuditRecord conn AgentAuditRecord
    { aarId          = toText entryId
    , aarTimestamp   = ts
    , aarPrompt      = agentPrompt req
    , aarModel       = agentModel req
    , aarIterations  = agentIterations resp
    , aarTermination = toJSON (agentTermination resp)
    , aarFinalText   = agentFinalText resp
    , aarLatencyMs   = latencyMs
    , aarSteps       = toJSON (agentSteps resp)
    }

forwardToModelServer :: Manager -> String -> ModelRequest -> IO (Either String ModelResponse)
forwardToModelServer mgr baseUrl req = do
  initReq <- parseRequest (baseUrl <> "/complete")
  let httpReq = initReq
        { method         = "POST"
        , requestBody    = RequestBodyLBS (encode req)
        , requestHeaders = [(hContentType, "application/json")]
        }
  result <- try @SomeException $ httpLbs httpReq mgr
  case result of
    Left ex    -> pure (Left ("Connection error: " <> show ex))
    Right resp ->
      case eitherDecode (responseBody resp) of
        Left err -> pure (Left ("JSON decode error: " <> err))
        Right r  -> pure (Right r)
