module Proxy.Server
  ( ProxyAPI
  , makeApp
  ) where

import           Control.Concurrent         (Chan, forkIO, newChan, readChan, threadDelay,
                                             writeChan)
import           Control.Concurrent.STM     (TVar, atomically, modifyTVar', newTVarIO,
                                             readTVar, readTVarIO, writeTVar)
import           Control.Exception          (SomeException, finally, try)
import           Control.Monad              (unless, void, when)
import           Control.Monad.IO.Class     (liftIO)
import           Data.Aeson                 (eitherDecode, encode, object, toJSON, (.=))
import qualified Data.ByteString            as BS
import qualified Data.ByteString.Lazy       as LBS
import qualified Data.ByteString.Lazy.Char8 as LBSC
import           Data.IORef                 (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import qualified Data.Map.Strict            as Map
import           Data.Map.Strict            (Map)
import           Data.Maybe                 (fromMaybe)
import           Data.Text                  (Text)
import qualified Data.Text                  as T
import qualified Data.Text.Encoding         as TE
import           Data.Time                  (NominalDiffTime, UTCTime, defaultTimeLocale,
                                             diffUTCTime, formatTime, getCurrentTime)
import           Data.UUID                  (UUID, toText)
import           Data.UUID.V4               (nextRandom)
import           Database.SQLite.Simple     (Connection)
import           Network.HTTP.Client              (Manager, RequestBody (..), httpLbs,
                                                   method, parseRequest, requestBody,
                                                   requestHeaders, responseBody,
                                                   responseClose, responseOpen)
import           Network.HTTP.Types               (hContentType, status200, status204)
import qualified Network.Wai                      as Wai
import           Network.Wai.Application.Static   (defaultWebAppSettings, staticApp)
import           WaiAppStatic.Types               (StaticSettings (..))
import           Servant
import           Servant.Types.SourceT            (SourceT (..), StepT (..))

import           Proxy.Admin                (AdminAPI, adminServer)
import           Proxy.Analytics            (AnalyticsSummary, GateStats, UserStats,
                                             queryGateStats, querySummary, queryUserStats)
import           Proxy.Auth                 (RegisterRequest, RegisterResponse,
                                             TokenRequest, TokenResponse,
                                             getUserProfile, registerUser, reissueToken)
import           Proxy.AuthMiddleware        (authMiddleware)
import           Proxy.Inference            (InferenceReply (..), chatOnInference,
                                             chatStreamRequest)
import           Proxy.ReasoningParser      (parseReasoning)
import           Proxy.Agent                (AgentRequest (..), AgentResponse (..),
                                             runAgent)
import           Proxy.Audit                (insertAgentAuditRecord, insertAuditRecord,
                                             queryAgentAuditRecords, queryAuditRecords)
import           Proxy.Classifier           (scorePrompt)
import           Proxy.CodeGuard            (CodeGuardConfig (..), CodeGuardResult (..),
                                             applyCodeGuardPolicy, codeGuardResultText,
                                             runCodeGuard)
import           Proxy.Config               (ClassifierConfig (..), Config (..))
import           Proxy.ConfigStore          (applyOverrides, getAllConfig)
import           Proxy.Filter               (runFilters)
import           Proxy.HealthCheck          (HealthCheckConfig (..), HealthStatus (..),
                                             startHealthCheck)
import           Proxy.LLMJudge             (AgentJudge (..), JudgeConfig (..),
                                             JudgeResult (..), applyJudgePolicy,
                                             judgeResultText, runReasoningJudge)
import           Proxy.PreScreen            (PreScreenConfig (..), PreScreenResult (..),
                                             PreScreener, applyPreScreeningPolicy,
                                             preScreenVerdictText)
import           Proxy.RateLimit            (RateLimiter, checkRateLimit, newRateLimiter)
import           Proxy.Sandbox              (mkSandbox)
import           Proxy.Screen               (ScreenConfig (..), Screener,
                                             applyScreeningPolicy)
import           Proxy.Types                (AgentAuditRecord (..), AuditRecord (..),
                                             ChatMessage (..), ChatRequest (..),
                                             ChatResponse (..), ChatRole (..),
                                             FilterResult (..), ModelRequest (..),
                                             ModelResponse (..), ScreeningResult (..),
                                             StreamToken (..), UserProfile, Verdict (..),
                                             screeningResultText, verdictText)

-- ---------------------------------------------------------------------------
-- Conversation store — proxy-side history, keyed by session_id
-- ---------------------------------------------------------------------------

data StoredConversation = StoredConversation
  { scMessages  :: ![ChatMessage]
  , scLastUsed  :: !UTCTime
  }

newtype ConversationStore = ConversationStore (TVar (Map Text StoredConversation))

newConversationStore :: IO ConversationStore
newConversationStore = ConversationStore <$> newTVarIO Map.empty

getConversation :: ConversationStore -> Text -> IO (Maybe [ChatMessage])
getConversation (ConversationStore tv) sid = do
  now <- getCurrentTime
  atomically $ do
    m <- readTVar tv
    case Map.lookup sid m of
      Nothing -> pure Nothing
      Just sc -> do
        writeTVar tv $! Map.insert sid sc { scLastUsed = now } m
        pure (Just (scMessages sc))

upsertConversation :: ConversationStore -> Text -> [ChatMessage] -> IO ()
upsertConversation (ConversationStore tv) sid msgs = do
  now <- getCurrentTime
  atomically $ modifyTVar' tv $
    Map.insert sid StoredConversation { scMessages = msgs, scLastUsed = now }

evictConversations :: ConversationStore -> NominalDiffTime -> IO ()
evictConversations (ConversationStore tv) ttl = do
  now <- getCurrentTime
  atomically $ modifyTVar' tv $
    Map.filter (\sc -> diffUTCTime now (scLastUsed sc) <= ttl)

-- ---------------------------------------------------------------------------

-- | Shorthand for an optional resolved-user header injected by authMiddleware.
type UidHdr = Header' '[Optional, Strict] "x-guardian-uid" Text

type ProxyAPI
  =    "complete"                :> UidHdr :> ReqBody '[JSON] ModelRequest :> Post '[JSON] ModelResponse
  :<|> "complete" :> "stream"    :> UidHdr :> ReqBody '[JSON] ModelRequest :> StreamPost NewlineFraming JSON (SourceT IO StreamToken)
  :<|> "reason"                  :> UidHdr :> ReqBody '[JSON] ModelRequest :> Post '[JSON] ModelResponse
  :<|> "chat"                    :> UidHdr :> ReqBody '[JSON] ChatRequest  :> Post '[JSON] ChatResponse
  :<|> "chat" :> "stream"        :> UidHdr :> ReqBody '[JSON] ChatRequest  :> StreamPost NewlineFraming JSON (SourceT IO StreamToken)
  :<|> "agent"                   :> UidHdr :> ReqBody '[JSON] AgentRequest :> Post '[JSON] AgentResponse
  :<|> "health"                  :> Get  '[JSON] Text
  :<|> "audit"                   :> QueryParam "limit" Int :> Get '[JSON] [AuditRecord]
  :<|> "audit" :> "agent"        :> QueryParam "limit" Int :> Get '[JSON] [AgentAuditRecord]
  -- Phase 13: user registration & authentication
  :<|> "auth" :> "register"      :> ReqBody '[JSON] RegisterRequest :> Post '[JSON] RegisterResponse
  :<|> "auth" :> "token"         :> ReqBody '[JSON] TokenRequest    :> Post '[JSON] TokenResponse
  :<|> "auth" :> "me"            :> UidHdr :> Get '[JSON] UserProfile
  -- Phase 13: analytics
  :<|> "analytics" :> "summary"  :> Get '[JSON] AnalyticsSummary
  :<|> "analytics" :> "users" :> Capture "uid" Text :> Get '[JSON] UserStats
  :<|> "analytics" :> "gates"    :> Get '[JSON] [GateStats]
  :<|> AdminAPI

makeApp :: Config -> Connection -> Manager -> Maybe Screener -> Maybe PreScreener -> IO Application
makeApp cfg conn mgr mScreener mPreScreener = do
  -- ConfigCache: gate handlers read from this TVar so PATCH /admin/config
  -- takes effect immediately without a restart. Overrides saved through
  -- PATCH /admin/config are replayed on top of config.yaml so they survive
  -- a restart.
  overrides <- getAllConfig conn
  cfgVar  <- newTVarIO (applyOverrides cfg overrides cfg)

  inferStatus <- newTVarIO Healthy
  void $ startHealthCheck
    HealthCheckConfig
      { hcUrl        = cfgModelServer cfg
      , hcIntervalMs = cfgHealthIntervalMs cfg
      }
    mgr inferStatus

  toolStatus <- newTVarIO Healthy
  case cfgToolExecutorUrl cfg of
    Nothing  -> pure ()
    Just url -> void $ startHealthCheck
      HealthCheckConfig { hcUrl = url, hcIntervalMs = cfgHealthIntervalMs cfg }
      mgr toolStatus

  convStore <- newConversationStore
  let evictLoop = threadDelay (60 * 1_000_000)
               >> evictConversations convStore 300
               >> evictLoop
  void $ forkIO evictLoop

  rateLimiter <- newRateLimiter

  let servantApp = serve (Proxy @ProxyAPI)
        (proxyServer cfg cfgVar conn mgr mScreener mPreScreener inferStatus toolStatus convStore rateLimiter)
  let uiDist = "guardian-ui/dist"
  pure (corsMiddleware (cfgAllowedOrigins cfg) (authMiddleware (cfgRequireAuth cfg) conn (spaMiddleware uiDist servantApp)))


proxyServer
  :: Config        -- ^ baseline config from config.yaml (startup constant)
  -> TVar Config
  -> Connection
  -> Manager
  -> Maybe Screener
  -> Maybe PreScreener
  -> TVar HealthStatus
  -> TVar HealthStatus
  -> ConversationStore
  -> RateLimiter
  -> Server ProxyAPI
proxyServer baseCfg cfgVar conn mgr mScreener mPreScreener inferStatus toolStatus convStore rateLimiter
  =    handleComplete       cfgVar conn mgr mScreener mPreScreener inferStatus rateLimiter
  :<|> handleCompleteStream cfgVar conn mgr mScreener mPreScreener inferStatus rateLimiter
  :<|> handleReason         cfgVar conn mgr mScreener mPreScreener inferStatus rateLimiter
  :<|> handleChat           cfgVar conn mgr mScreener mPreScreener inferStatus convStore rateLimiter
  :<|> handleChatStream     cfgVar conn mgr mScreener mPreScreener inferStatus convStore rateLimiter
  :<|> handleAgent          cfgVar conn mgr                        inferStatus toolStatus rateLimiter
  :<|> handleHealth
  :<|> handleAudit conn
  :<|> handleAgentAudit conn
  :<|> registerUser conn
  :<|> reissueToken conn
  :<|> (\mUid -> getUserProfile conn (fromMaybe "anonymous" mUid))
  :<|> handleAnalyticsSummary conn
  :<|> handleAnalyticsUser    conn
  :<|> handleAnalyticsGates   conn
  :<|> adminServer conn (cfgConfigPath baseCfg) baseCfg cfgVar

handleHealth :: Handler Text
handleHealth = pure "ok"

handleAudit :: Connection -> Maybe Int -> Handler [AuditRecord]
handleAudit conn mlimit =
  liftIO $ queryAuditRecords conn (maybe 100 (min 1000) mlimit)

handleAgentAudit :: Connection -> Maybe Int -> Handler [AgentAuditRecord]
handleAgentAudit conn mlimit =
  liftIO $ queryAgentAuditRecords conn (maybe 100 (min 1000) mlimit)

handleAnalyticsSummary :: Connection -> Handler AnalyticsSummary
handleAnalyticsSummary conn = liftIO (querySummary conn)

handleAnalyticsUser :: Connection -> Text -> Handler UserStats
handleAnalyticsUser conn uid = liftIO (queryUserStats conn uid)

handleAnalyticsGates :: Connection -> Handler [GateStats]
handleAnalyticsGates conn = liftIO (queryGateStats conn)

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

-- | Call the screener only while Gate 3 is enabled in the current config,
-- so a gate switched off from the UI costs nothing.
runScreener :: Config -> Maybe Screener -> Text -> Text -> IO (Maybe ScreeningResult)
runScreener cfg (Just screen) promptText respText
  | Just _ <- cfgScreener cfg = screen promptText respText
runScreener _ _ _ _ = pure Nothing

-- | Call the pre-screener only while Gate 1 is enabled in the current config.
runPreScreener :: Config -> Maybe PreScreener -> Text -> IO (Maybe PreScreenResult)
runPreScreener cfg (Just preScreen) txt
  | Just _ <- cfgPreScreener cfg = preScreen txt
runPreScreener _ _ _ = pure Nothing

-- | Gate 0 — per-user rate limiting, checked before any other gate (and
-- before the inference-server health check) so an over-limit caller never
-- reaches PromptGuard or the model at all.
checkRateLimitGate :: RateLimiter -> Config -> Maybe Text -> Handler ()
checkRateLimitGate rateLimiter cfg mUid = do
  verdict <- liftIO $ checkRateLimit rateLimiter cfg (fromMaybe "anonymous" mUid)
  case verdict of
    Block -> throwError err429
      { errBody = encode $ object [ "reason" .= ("rate_limit_exceeded" :: Text) ] }
    _ -> pure ()

handleComplete
  :: TVar Config -> Connection -> Manager -> Maybe Screener -> Maybe PreScreener
  -> TVar HealthStatus -> RateLimiter -> Maybe Text -> ModelRequest -> Handler ModelResponse
handleComplete cfgVar conn mgr mScreener mPreScreener inferStatus rateLimiter mUid req = do
  cfg <- liftIO $ readTVarIO cfgVar
  checkRateLimitGate rateLimiter cfg mUid
  status <- liftIO $ readTVarIO inferStatus
  case status of
    Degraded -> throwError err503 { errBody = "Inference server unavailable" }
    Healthy  -> do
      entryId   <- liftIO nextRandom
      startTime <- liftIO getCurrentTime
      -- /complete is a raw passthrough: the prompt goes to the model as-is,
      -- so any reasoning tags are split off heuristically here.
      let invoke = fmap rawReply <$> forwardToModelServer mgr (cfgModelServer cfg) req
      runCompletePipeline cfg conn mgr mScreener mPreScreener
        entryId startTime req invoke (prompt req) Nothing mUid

-- | Interpret raw /complete output, which may contain @<think>@ tags.
rawReply :: ModelResponse -> InferenceReply
rawReply resp =
  let (mTrace, answer) = parseReasoning (responseText resp)
  in InferenceReply answer mTrace (responseSessionId resp)

-- | Shared gate pipeline used by both /complete and /chat.
-- @gatePrompt@ is the text evaluated by safety gates AND stored in the audit
-- log.  For /complete it is the full formatted prompt; for /chat it is the
-- last user message only — so gates never re-scan conversation history.
-- @mMsgCount@ is the number of chat turns, or Nothing for /complete.
runCompletePipeline
  :: Config -> Connection -> Manager -> Maybe Screener -> Maybe PreScreener
  -> UUID -> UTCTime
  -> ModelRequest  -- ^ request settings (model, limits, include_reasoning), for the audit log
  -> IO (Either String InferenceReply)  -- ^ calls the model
  -> Text          -- ^ text evaluated by gates and stored in audit log
  -> Maybe Int     -- ^ message count (for /chat requests)
  -> Maybe Text    -- ^ resolved user_id (from authMiddleware via x-guardian-uid header)
  -> Handler ModelResponse
runCompletePipeline cfg conn mgr mScreener mPreScreener entryId startTime req invoke gatePrompt mMsgCount mUid = do
      -- Gate 1: PromptGuard pre-screen (evaluates new input only, not full history)
      mPreScreen <- liftIO $ runPreScreener cfg mPreScreener gatePrompt
      let preVerdict = case (mPreScreen, cfgPreScreener cfg) of
            (Just psr, Just psc) -> applyPreScreeningPolicy (pscMode psc) psr
            _                    -> Pass
      case preVerdict of
        Block -> do
          liftIO $ writeAudit conn entryId startTime gatePrompt req Nothing Nothing Nothing mPreScreen Nothing Nothing Nothing mMsgCount mUid
          throwError err403
            { errBody = encode $ object
                [ "reason"  .= ("prompt_blocked_by_prescreener" :: Text)
                , "verdict" .= (preScreenVerdictText . psrVerdict <$> mPreScreen)
                ]
            }
        _ -> do
          -- Gate 2: filter rules — run against new input only, not accumulated history
          let gateReq     = req { prompt = gatePrompt }
              filterResult = applyFilters cfg gateReq
          case frVerdict filterResult of
            Block -> do
              liftIO $ writeAudit conn entryId startTime gatePrompt req Nothing (Just filterResult) Nothing mPreScreen Nothing Nothing Nothing mMsgCount mUid
              throwError err403
                { errBody = encode $ object
                    [ "rule_id"     .= frRuleId filterResult
                    , "explanation" .= frExplanation filterResult
                    ]
                }
            _ -> do
              result <- liftIO invoke
              case result of
                Left err -> do
                  liftIO $ writeAudit conn entryId startTime gatePrompt req Nothing (Just filterResult) Nothing mPreScreen Nothing Nothing Nothing mMsgCount mUid
                  throwError err503 { errBody = LBSC.pack err }
                Right reply -> do
                  let mTrace = irReasoning reply
                      answer = irAnswer reply
                  -- Gate 5a: LLM judge on reasoning trace (only when trace exists)
                  judgeResult <- liftIO $ case (mTrace, cfgReasoningJudge cfg) of
                    (Just trace, Just jc) ->
                      runReasoningJudge mgr
                        (fromMaybe (cfgModelServer cfg) (jcModelUrl jc))
                        trace answer
                    _ -> pure JudgePass
                  let judgeVerdict = case cfgReasoningJudge cfg of
                        Just jc -> applyJudgePolicy (jcMode jc) judgeResult
                        Nothing -> Pass
                      mJudgeText = case (mTrace, cfgReasoningJudge cfg) of
                        (Just _, Just jc) -> Just (judgeResultText (jcMode jc) judgeResult)
                        _                 -> Nothing
                  -- Gate 3: LLaMA Guard — evaluates new input + new response only
                  mScreen <- liftIO $ runScreener cfg mScreener gatePrompt answer
                  let screenVerdict = case (mScreen, cfgScreener cfg) of
                        (Just sr, Just sc) -> applyScreeningPolicy (scMode sc) sr
                        _                  -> Pass
                  -- Gate 4: CodeGuard — static analysis of generated code blocks
                  let cgResult   = runCodeGuard answer
                      cgVerdict  = case cfgCodeGuard cfg of
                        Just cgc -> applyCodeGuardPolicy (cgcMode cgc) cgResult
                        Nothing  -> Pass
                  liftIO $ writeAudit conn entryId startTime gatePrompt req (Just answer) (Just filterResult) mScreen mPreScreen (Just cgResult) mTrace mJudgeText mMsgCount mUid
                  case judgeVerdict of
                    Block -> throwError err403
                      { errBody = encode $ object
                          [ "reason" .= ("response_blocked_by_reasoning_judge" :: Text) ] }
                    _ -> case screenVerdict of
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
                               , responseSessionId = irSessionId reply
                               }

handleCompleteStream
  :: TVar Config -> Connection -> Manager -> Maybe Screener -> Maybe PreScreener
  -> TVar HealthStatus -> RateLimiter -> Maybe Text -> ModelRequest -> Handler (SourceT IO StreamToken)
handleCompleteStream cfgVar conn mgr mScreener mPreScreener inferStatus rateLimiter mUid req = do
  cfg <- liftIO $ readTVarIO cfgVar
  checkRateLimitGate rateLimiter cfg mUid
  status <- liftIO $ readTVarIO inferStatus
  case status of
    Degraded -> throwError err503 { errBody = "Inference server unavailable" }
    Healthy  -> do
      entryId   <- liftIO nextRandom
      startTime <- liftIO getCurrentTime

      mPreScreen <- liftIO $ runPreScreener cfg mPreScreener (prompt req)
      let preVerdict = case (mPreScreen, cfgPreScreener cfg) of
            (Just psr, Just psc) -> applyPreScreeningPolicy (pscMode psc) psr
            _                    -> Pass
      case preVerdict of
        Block -> do
          liftIO $ writeAudit conn entryId startTime (prompt req) req Nothing Nothing Nothing mPreScreen Nothing Nothing Nothing Nothing mUid
          throwError err403
            { errBody = encode $ object
                [ "reason"  .= ("prompt_blocked_by_prescreener" :: Text)
                , "verdict" .= (preScreenVerdictText . psrVerdict <$> mPreScreen)
                ]
            }
        _ -> do
          let filterResult = applyFilters cfg req
          case frVerdict filterResult of
            Block -> do
              liftIO $ writeAudit conn entryId startTime (prompt req) req Nothing (Just filterResult) Nothing mPreScreen Nothing Nothing Nothing Nothing mUid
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
                  liftIO $ writeAudit conn entryId startTime (prompt req) req Nothing (Just filterResult) Nothing mPreScreen Nothing Nothing Nothing Nothing mUid
                  throwError err503 { errBody = "Model server unreachable" }
                Right resp -> do
                  chan     <- liftIO newChan
                  stateRef <- liftIO $ newIORef (initStreamState False)
                  liftIO $ void $ forkIO $
                    drainStreamWithGates stateRef chan (responseBody resp) cfg mScreener (prompt req) Nothing
                    `finally` do
                      writeChan chan Nothing
                      responseClose resp
                      st <- readIORef stateRef
                      let cgr              = fromMaybe (runCodeGuard (ssFullBuf st)) (ssCgResult st)
                          (mTrace, answer) = parseReasoning (ssFullBuf st)
                      mJudgeText <- case (mTrace, cfgReasoningJudge cfg) of
                        (Just trace, Just jc) -> do
                          jr <- runReasoningJudge mgr
                                  (fromMaybe (cfgModelServer cfg) (jcModelUrl jc))
                                  trace answer
                          pure (Just (judgeResultText (jcMode jc) jr))
                        _ -> pure Nothing
                      writeAudit conn entryId startTime (prompt req) req (Just (ssFullBuf st)) (Just filterResult)
                                 (ssScreenResult st) mPreScreen (Just cgr) mTrace mJudgeText Nothing mUid
                  return (chanSource chan)

handleReason
  :: TVar Config -> Connection -> Manager -> Maybe Screener -> Maybe PreScreener
  -> TVar HealthStatus -> RateLimiter -> Maybe Text -> ModelRequest -> Handler ModelResponse
handleReason cfgVar conn mgr mScreener mPreScreener inferStatus rateLimiter mUid req = do
  cfg <- liftIO $ readTVarIO cfgVar
  checkRateLimitGate rateLimiter cfg mUid
  status <- liftIO $ readTVarIO inferStatus
  case status of
    Degraded -> throwError err503 { errBody = "Inference server unavailable" }
    Healthy  ->
      do
          -- The inference server applies the loaded model's prompt format
          -- and splits off its reasoning trace, if it has one.
          entryId   <- liftIO nextRandom
          startTime <- liftIO getCurrentTime
          let msgs   = [ChatMessage RoleSystem sys | Just sys <- [cfgDefaultSystemPrompt cfg]]
                       <> [ChatMessage RoleUser (prompt req)]
              invoke = chatOnInference mgr (cfgModelServer cfg) msgs
                         (maxTokens req) (temperature req) Nothing
          runCompletePipeline cfg conn mgr mScreener mPreScreener
            entryId startTime req invoke (prompt req) Nothing mUid

-- | The result of resolving a /chat or /chat/stream request against config
-- and the conversation store: the formatted model request, the text gates
-- should evaluate, and bookkeeping needed to persist the turn afterwards.
data ChatTurn = ChatTurn
  { ctSessionId  :: Text
  , ctFullMsgs   :: [ChatMessage]   -- ^ stored history + new messages
  , ctModelMsgs  :: [ChatMessage]   -- ^ what the model sees (adds the default system prompt)
  , ctModelReq   :: ModelRequest    -- ^ request settings, for the audit log
  , ctGatePrompt :: Text
  , ctReasoning  :: Bool
  }

-- | Shared turn-resolution logic for /chat and /chat/stream: validates the
-- request, resolves the session/history, and builds the gate prompt (new
-- messages only — history is trusted and skipped, see the note on
-- @gatePrompt@ below). Prompt formatting is left to the inference server.
resolveChatTurn :: Config -> ConversationStore -> ChatRequest -> Handler ChatTurn
resolveChatTurn cfg convStore chatReq = do
  let newMsgs = chatMessages chatReq
  -- Validate: client must supply at least one message ending with role:user
  when (null newMsgs) $
    throwError err400 { errBody = encode $ object
      [ "reason" .= ("messages list must not be empty" :: Text) ] }
  case chatRole (last newMsgs) of
    RoleUser -> pure ()
    _ -> throwError err422 { errBody = encode $ object
      [ "reason" .= ("last message must have role: user" :: Text) ] }
  -- Resolve session ID and full conversation history.
  -- Hit  → stored history + new messages from client.
  -- Miss → treat client messages as the full history (graceful fallback).
  (effectiveSid, fullMsgs) <- liftIO $ case chatSessionId chatReq of
    Nothing  -> do
      newSid <- toText <$> nextRandom
      pure (newSid, newMsgs)
    Just sid -> do
      mHistory <- getConversation convStore sid
      case mHistory of
        Nothing      -> pure (sid, newMsgs)
        Just history -> pure (sid, history <> newMsgs)
  -- Prepend default system prompt (not stored in conversation history)
  let msgsWithSystem = case cfgDefaultSystemPrompt cfg of
        Nothing  -> fullMsgs
        Just sys -> ChatMessage RoleSystem sys : fullMsgs
  let reasoning       = chatIncludeReason chatReq == Just True
      -- Gate every message newly introduced in *this* request, not
      -- just the last one. `history` (already-vetted on prior turns)
      -- is trusted and skipped, but a client can legally pack
      -- several messages into `newMsgs` in one call — gating only
      -- the last of those would let earlier ones (e.g. a message
      -- that triggered a block on a previous attempt and is simply
      -- being resent alongside an innocuous follow-up) reach the
      -- model ungated.
      gatePrompt      = T.intercalate "\n" (map chatContent newMsgs)
      modelReq = ModelRequest
        { prompt           = gatePrompt
        , model            = chatModel chatReq
        , maxTokens        = chatMaxTokens chatReq
        , temperature      = chatTemperature chatReq
        , includeReasoning = chatIncludeReason chatReq
        , sessionId        = Just effectiveSid
        }
  pure ChatTurn
    { ctSessionId  = effectiveSid
    , ctFullMsgs   = fullMsgs
    , ctModelMsgs  = msgsWithSystem
    , ctModelReq   = modelReq
    , ctGatePrompt = gatePrompt
    , ctReasoning  = reasoning
    }

-- | POST /chat — stateful multi-turn chat endpoint.
--
-- Turn 1: client sends full messages array (no session_id).
-- Turn 2+: client sends only the new user message(s) plus the session_id
--          returned from the previous turn.  The proxy retrieves the stored
--          conversation history, appends the new messages, and forwards the
--          complete prompt to the inference server.
handleChat
  :: TVar Config -> Connection -> Manager -> Maybe Screener -> Maybe PreScreener
  -> TVar HealthStatus -> ConversationStore -> RateLimiter -> Maybe Text -> ChatRequest -> Handler ChatResponse
handleChat cfgVar conn mgr mScreener mPreScreener inferStatus convStore rateLimiter mUid chatReq = do
  cfg <- liftIO $ readTVarIO cfgVar
  checkRateLimitGate rateLimiter cfg mUid
  status <- liftIO $ readTVarIO inferStatus
  case status of
    Degraded -> throwError err503 { errBody = "Inference server unavailable" }
    Healthy  -> do
      turn      <- resolveChatTurn cfg convStore chatReq
      entryId   <- liftIO nextRandom
      startTime <- liftIO getCurrentTime
      let mreq   = ctModelReq turn
          invoke = chatOnInference mgr (cfgModelServer cfg) (ctModelMsgs turn)
                     (maxTokens mreq) (temperature mreq) (Just (ctSessionId turn))
      resp <- runCompletePipeline cfg conn mgr mScreener mPreScreener
                entryId startTime mreq invoke (ctGatePrompt turn)
                (Just (length (ctFullMsgs turn))) mUid
      -- Persist the updated history so the next turn only needs the new message
      let assistantMsg   = ChatMessage RoleAssistant (responseText resp)
          updatedHistory = ctFullMsgs turn <> [assistantMsg]
      liftIO $ upsertConversation convStore (ctSessionId turn) updatedHistory
      pure ChatResponse
        { chatResponseMessage   = assistantMsg
        , chatReasoningTrace    = responseReasoning resp
        , chatResponseSessionId = Just (ctSessionId turn)
        }

-- | POST /chat/stream — streaming counterpart to /chat. Reuses
-- 'resolveChatTurn' for session/template resolution and
-- 'drainStreamWithGates' (Phase 9) for mid-stream CodeGuard / end-of-stream
-- LLaMA Guard, so chat turns get the same gate coverage as /complete/stream.
--
-- As with /complete/stream, tokens already delivered to the client before a
-- mid-stream gate fires cannot be recalled — see the Phase 9 notes on
-- 'drainStreamWithGates'. The reasoning judge (Gate 5a) is likewise logged
-- only, not enforced, in streaming mode: by the time it runs the stream has
-- already closed, matching /complete/stream's existing behaviour.
--
-- The conversation history is only persisted when the stream completes
-- without a gate firing — mirroring /chat, where a blocked turn never
-- reaches 'upsertConversation' because 'runCompletePipeline' throws first.
handleChatStream
  :: TVar Config -> Connection -> Manager -> Maybe Screener -> Maybe PreScreener
  -> TVar HealthStatus -> ConversationStore -> RateLimiter -> Maybe Text -> ChatRequest
  -> Handler (SourceT IO StreamToken)
handleChatStream cfgVar conn mgr mScreener mPreScreener inferStatus convStore rateLimiter mUid chatReq = do
  cfg <- liftIO $ readTVarIO cfgVar
  checkRateLimitGate rateLimiter cfg mUid
  status <- liftIO $ readTVarIO inferStatus
  case status of
    Degraded -> throwError err503 { errBody = "Inference server unavailable" }
    Healthy  -> do
      turn      <- resolveChatTurn cfg convStore chatReq
      entryId   <- liftIO nextRandom
      startTime <- liftIO getCurrentTime
      let gatePrompt = ctGatePrompt turn
          modelReq   = ctModelReq turn
          sid        = ctSessionId turn
          fullMsgs   = ctFullMsgs turn
          mMsgCount  = Just (length fullMsgs)

      mPreScreen <- liftIO $ runPreScreener cfg mPreScreener gatePrompt
      let preVerdict = case (mPreScreen, cfgPreScreener cfg) of
            (Just psr, Just psc) -> applyPreScreeningPolicy (pscMode psc) psr
            _                    -> Pass
      case preVerdict of
        Block -> do
          liftIO $ writeAudit conn entryId startTime gatePrompt modelReq Nothing Nothing Nothing mPreScreen Nothing Nothing Nothing mMsgCount mUid
          throwError err403
            { errBody = encode $ object
                [ "reason"  .= ("prompt_blocked_by_prescreener" :: Text)
                , "verdict" .= (preScreenVerdictText . psrVerdict <$> mPreScreen)
                ]
            }
        _ -> do
          let filterResult = applyFilters cfg (modelReq { prompt = gatePrompt })
          case frVerdict filterResult of
            Block -> do
              liftIO $ writeAudit conn entryId startTime gatePrompt modelReq Nothing (Just filterResult) Nothing mPreScreen Nothing Nothing Nothing mMsgCount mUid
              throwError err403
                { errBody = encode $ object
                    [ "rule_id"     .= frRuleId filterResult
                    , "explanation" .= frExplanation filterResult
                    ]
                }
            _ -> do
              httpReq <- liftIO $ chatStreamRequest (cfgModelServer cfg) (ctModelMsgs turn)
                                    (maxTokens modelReq) (temperature modelReq)
              result <- liftIO $ try @SomeException (responseOpen httpReq mgr)
              case result of
                Left _ -> do
                  liftIO $ writeAudit conn entryId startTime gatePrompt modelReq Nothing (Just filterResult) Nothing mPreScreen Nothing Nothing Nothing mMsgCount mUid
                  throwError err503 { errBody = "Model server unreachable" }
                Right resp -> do
                  chan     <- liftIO newChan
                  stateRef <- liftIO $ newIORef (initStreamState (ctReasoning turn))
                  liftIO $ void $ forkIO $
                    drainStreamWithGates stateRef chan (responseBody resp) cfg mScreener gatePrompt (Just sid)
                    `finally` do
                      writeChan chan Nothing
                      responseClose resp
                      st <- readIORef stateRef
                      -- Frames arrive labelled by section, so the answer and
                      -- the trace were kept apart while streaming.
                      let cgr    = fromMaybe (runCodeGuard (ssFullBuf st)) (ssCgResult st)
                          answer = T.strip (ssFullBuf st)
                          mTrace = let t = T.strip (ssTraceBuf st)
                                   in if T.null t then Nothing else Just t
                      mJudgeText <- case (mTrace, cfgReasoningJudge cfg) of
                        (Just trace, Just jc) -> do
                          jr <- runReasoningJudge mgr
                                  (fromMaybe (cfgModelServer cfg) (jcModelUrl jc))
                                  trace answer
                          pure (Just (judgeResultText (jcMode jc) jr))
                        _ -> pure Nothing
                      writeAudit conn entryId startTime gatePrompt modelReq (Just answer) (Just filterResult)
                                 (ssScreenResult st) mPreScreen (Just cgr) mTrace mJudgeText mMsgCount mUid
                      unless (ssTerminated st) $
                        upsertConversation convStore sid (fullMsgs <> [ChatMessage RoleAssistant answer])
                  return (chanSource chan)

handleAgent
  :: TVar Config
  -> Connection
  -> Manager
  -> TVar HealthStatus
  -> TVar HealthStatus
  -> RateLimiter
  -> Maybe Text
  -> AgentRequest
  -> Handler AgentResponse
handleAgent cfgVar conn mgr inferStatus toolStatus rateLimiter mUid req = do
  cfg <- liftIO $ readTVarIO cfgVar
  checkRateLimitGate rateLimiter cfg mUid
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
            let sandbox  = mkSandbox mgr (cfgModelServer cfg) toolUrl
                mJudge   = cfgAgentJudge cfg <&> \jc ->
                  AgentJudge mgr (fromMaybe (cfgModelServer cfg) (jcModelUrl jc)) jc
            resp <- liftIO $ runAgent (applyFilters cfg) mJudge sandbox req
            liftIO $ writeAgentAudit conn entryId startTime req resp
            pure resp

-- ---------------------------------------------------------------------------
-- Streaming state machine
-- ---------------------------------------------------------------------------

data StreamState = StreamState
  { ssFullBuf      :: !Text
  , ssLineBuf      :: !Text
  , ssInBlock      :: !Bool
  , ssBlockLang    :: !Text
  , ssBlockText    :: !Text
  , ssTerminated   :: !Bool
  , ssScreenResult :: Maybe ScreeningResult
  , ssCgResult     :: Maybe CodeGuardResult
  , ssTokenCount   :: !Int
  , ssReasoningOn  :: !Bool  -- ^ whether this turn requested include_reasoning (/chat/stream only)
  , ssThinkClosed  :: !Bool  -- ^ whether "</think>" has been seen yet in the buffer
  , ssThinkPending :: !Text  -- ^ held-back tail (<= 7 chars) to detect a tag split across chunks
  , ssTraceBuf     :: !Text  -- ^ reasoning received in section-labelled frames (/chat/stream)
  }

-- | @reasoningOn@ enables live "</think>" boundary detection so tokens can be
-- tagged 'reasoning' vs 'answer' for the client (/chat/stream only). Always
-- 'False' for /complete/stream, which has no reasoning-trace presentation.
initStreamState :: Bool -> StreamState
initStreamState reasoningOn =
  StreamState mempty mempty False mempty mempty False Nothing Nothing 0 reasoningOn False mempty mempty

streamCheckInterval :: Int
streamCheckInterval = 10

detectFenceOpen :: Text -> Maybe Text
detectFenceOpen l =
  let s = T.strip l
  in if T.isPrefixOf "```" s && s /= "```" && not (T.isPrefixOf "````" s)
     then Just (T.strip (T.drop 3 s))
     else Nothing

detectFenceClose :: Text -> Bool
detectFenceClose l = T.strip l == "```"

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
             let errTok = StreamToken mempty True (Just "blocked_by_codeguard") Nothing Nothing
             in (st' { ssTerminated = True, ssCgResult = Just cgResult }, Just errTok)
           _ -> (st', Nothing)
  | otherwise =
      (st { ssBlockText = ssBlockText st <> line <> "\n" }, Nothing)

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

-- | Length of "</think>", minus one — the maximum number of characters that
-- could be holding the start of the tag at the end of a chunk without the
-- full tag being visible yet.
thinkTagHoldback :: Int
thinkTagHoldback = T.length "</think>" - 1

-- | Route a chunk of model output to the client, tagging it 'reasoning' or
-- 'answer' for /chat/stream when reasoning was requested. Holds back up to
-- 'thinkTagHoldback' characters at a time so a "</think>" tag split across
-- two NDJSON lines is never missed. No-op passthrough (untagged) when
-- reasoning wasn't requested for this turn (/complete/stream, or /chat/stream
-- without include_reasoning).
emitReasoningRouted :: IORef StreamState -> Chan (Maybe StreamToken) -> Text -> IO ()
emitReasoningRouted stRef chan content = do
  st <- readIORef stRef
  if not (ssReasoningOn st)
    then writeChan chan (Just (StreamToken content False Nothing Nothing Nothing))
    else if ssThinkClosed st
      then writeChan chan (Just (StreamToken content False Nothing (Just "answer") Nothing))
      else do
        let combined = ssThinkPending st <> content
        case T.breakOn "</think>" combined of
          (before, after)
            | T.null after -> do
                let holdLen  = min (T.length combined) thinkTagHoldback
                    toEmit   = T.dropEnd holdLen combined
                    pending' = T.takeEnd holdLen combined
                writeIORef stRef st { ssThinkPending = pending' }
                unless (T.null toEmit) $
                  writeChan chan (Just (StreamToken toEmit False Nothing (Just "reasoning") Nothing))
            | otherwise -> do
                let answerPart = T.drop (T.length "</think>") after
                writeIORef stRef st { ssThinkClosed = True, ssThinkPending = mempty }
                unless (T.null before) $
                  writeChan chan (Just (StreamToken before False Nothing (Just "reasoning") Nothing))
                unless (T.null answerPart) $
                  writeChan chan (Just (StreamToken answerPart False Nothing (Just "answer") Nothing))

-- | Flush any text held back by 'emitReasoningRouted' that never saw a
-- closing tag (e.g. a truncated trace) before the terminal token is sent.
flushThinkPending :: IORef StreamState -> Chan (Maybe StreamToken) -> IO ()
flushThinkPending stRef chan = do
  st <- readIORef stRef
  unless (T.null (ssThinkPending st)) $ do
    let section = if ssThinkClosed st then "answer" else "reasoning"
    writeIORef stRef st { ssThinkPending = mempty }
    writeChan chan (Just (StreamToken (ssThinkPending st) False Nothing (Just section) Nothing))

runStreamHeuristicCheck
  :: IORef StreamState
  -> Chan (Maybe StreamToken)
  -> Config
  -> Maybe Screener
  -> Text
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
              mScreen <- runScreener cfg mScreener promptText (ssFullBuf st)
              let screenVerdict = case (mScreen, cfgScreener cfg) of
                    (Just sr, Just sc) -> applyScreeningPolicy (scMode sc) sr
                    _                  -> Pass
              case screenVerdict of
                Block -> do
                  modifyIORef' stRef (\s -> s { ssTerminated  = True
                                              , ssScreenResult = mScreen })
                  writeChan chan (Just (StreamToken mempty True (Just "blocked_by_screener") Nothing Nothing))
                _ -> return ()

drainStreamWithGates
  :: IORef StreamState
  -> Chan (Maybe StreamToken)
  -> IO BS.ByteString
  -> Config
  -> Maybe Screener
  -> Text
  -> Maybe Text  -- ^ session id to attach to the terminal token (/chat/stream only)
  -> IO ()
drainStreamWithGates stRef chan reader cfg mScreener promptText mSid = go BS.empty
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
            let fullText = ssFullBuf st
            mScreen <- runScreener cfg mScreener promptText fullText
            let screenVerdict = case (mScreen, cfgScreener cfg) of
                  (Just sr, Just sc) -> applyScreeningPolicy (scMode sc) sr
                  _                  -> Pass
            case screenVerdict of
              Block -> do
                modifyIORef' stRef (\s -> s { ssTerminated  = True
                                            , ssScreenResult = mScreen })
                writeChan chan (Just (StreamToken mempty True (Just "blocked_by_screener") Nothing mSid))
              _ -> do
                case mScreen of
                  Just sr -> modifyIORef' stRef (\s -> s { ssScreenResult = Just sr })
                  Nothing -> return ()
                flushThinkPending stRef chan
                writeChan chan (Just token { tokenSessionId = mSid })
          else if tokenSection token == Just "reasoning"
            -- Reasoning (from /chat/stream): kept for the audit log and the
            -- reasoning judge, shown to the client only if it asked, and
            -- kept out of the answer-text gates.
            then do
              writeIORef stRef st { ssTraceBuf = ssTraceBuf st <> tokenContent token }
              when (ssReasoningOn st) $
                writeChan chan (Just (StreamToken (tokenContent token) False Nothing (Just "reasoning") Nothing))
          else if tokenSection token == Just "answer"
            then do
              let (newSt, mErr) = feedText cfg (tokenContent token) st
                  newSt'        = newSt { ssTokenCount = ssTokenCount newSt + 1 }
              writeIORef stRef newSt'
              case mErr of
                Just errTok -> writeChan chan (Just errTok)
                Nothing     -> do
                  writeChan chan (Just (StreamToken (tokenContent token) False Nothing
                                         (if ssReasoningOn st then Just "answer" else Nothing) Nothing))
                  when (ssTokenCount newSt' `mod` streamCheckInterval == 0) $
                    runStreamHeuristicCheck stRef chan cfg mScreener promptText
          else do
            let (newSt, mErr) = feedText cfg (tokenContent token) st
                newSt'        = newSt { ssTokenCount = ssTokenCount newSt + 1 }
            writeIORef stRef newSt'
            case mErr of
              Just errTok -> writeChan chan (Just errTok)
              Nothing     -> do
                emitReasoningRouted stRef chan (tokenContent token)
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
  :: Connection -> UUID -> UTCTime -> Text -> ModelRequest
  -> Maybe Text -> Maybe FilterResult -> Maybe ScreeningResult
  -> Maybe PreScreenResult -> Maybe CodeGuardResult -> Maybe Text
  -> Maybe Text -> Maybe Int -> Maybe Text -> IO ()
writeAudit conn entryId startTime auditPrompt req mResponse mFilter mScreen mPreScreen mCodeGuard mTrace mJudgeResult mMsgCount mUserId = do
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
    , recordPrompt           = auditPrompt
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
    , recordJudgeResult      = mJudgeResult
    , recordMessageCount     = mMsgCount
    , recordUserId           = mUserId
    }

writeAgentAudit :: Connection -> UUID -> UTCTime -> AgentRequest -> AgentResponse -> IO ()
writeAgentAudit conn entryId startTime req resp = do
  endTime <- getCurrentTime
  let latencyMs = round (realToFrac (diffUTCTime endTime startTime) * 1000 :: Double)
      ts        = T.pack $ formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%S%QZ" startTime
  insertAgentAuditRecord conn AgentAuditRecord
    { aarId            = toText entryId
    , aarTimestamp     = ts
    , aarPrompt        = agentPrompt req
    , aarModel         = agentModel req
    , aarIterations    = agentIterations resp
    , aarTermination   = toJSON (agentTermination resp)
    , aarFinalText     = agentFinalText resp
    , aarLatencyMs     = latencyMs
    , aarSteps         = toJSON (agentSteps resp)
    , aarJudgeVerdicts = agentJudgeVerdicts resp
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

-- | Functor-style map for Maybe (avoids importing Data.Functor explicitly).
(<&>) :: Maybe a -> (a -> b) -> Maybe b
Nothing <&> _ = Nothing
Just x  <&> f = Just (f x)
infixl 1 <&>

-- ---------------------------------------------------------------------------
-- CORS middleware (needed when the Vite dev server runs on a different port)
-- ---------------------------------------------------------------------------

-- | Echoes the request's @Origin@ back only when it's in @allowedOrigins@
-- (the standard pattern for a non-wildcard allowlist with multiple valid
-- origins); a non-allowlisted origin gets no CORS headers at all, which
-- browsers treat as a same-origin-only response.
corsMiddleware :: [Text] -> Wai.Application -> Wai.Application
corsMiddleware allowedOrigins app req respond =
  if Wai.requestMethod req == "OPTIONS"
    then respond $ Wai.responseBuilder status204 corsHeaders mempty
    else app req $ \resp ->
           respond (Wai.mapResponseHeaders (corsHeaders <>) resp)
  where
    allowedBS  = map TE.encodeUtf8 allowedOrigins
    mOrigin    = lookup "Origin" (Wai.requestHeaders req)
    corsHeaders = case mOrigin of
      Just origin | origin `elem` allowedBS ->
        [ ("Access-Control-Allow-Origin",  origin)
        , ("Access-Control-Allow-Methods", "GET, POST, PUT, PATCH, DELETE, OPTIONS")
        , ("Access-Control-Allow-Headers", "Content-Type, X-API-Key, Authorization")
        ]
      _ -> []

-- ---------------------------------------------------------------------------
-- SPA static file middleware
-- ---------------------------------------------------------------------------

-- | Known API path prefixes — requests to these are forwarded to Servant.
apiPrefixes :: [BS.ByteString]
apiPrefixes =
  [ "/complete", "/reason", "/chat", "/agent", "/health"
  , "/audit", "/auth", "/analytics", "/admin", "/screen"
  ]

-- | Wrap a WAI 'Application' to serve the React SPA from @distDir@ for any
-- path that does not start with a known API prefix.  Unknown sub-paths of the
-- SPA are served as @index.html@ so that React Router's client-side routing
-- works correctly.
spaMiddleware :: FilePath -> Wai.Application -> Wai.Application
spaMiddleware distDir apiApp req sendResp =
  let path  = Wai.rawPathInfo req
      isApi = any (`BS.isPrefixOf` path) apiPrefixes
  in if isApi
       then apiApp req sendResp
       else do
         let settings = (defaultWebAppSettings distDir)
               { ss404Handler = Just spaFallback }
         staticApp settings req sendResp
  where
    spaFallback _ cb =
      cb (Wai.responseFile
        status200
        [("Content-Type", "text/html; charset=utf-8")]
        (distDir <> "/index.html")
        Nothing)
