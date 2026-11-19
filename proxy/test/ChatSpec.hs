module ChatSpec (spec) where

import           Control.Concurrent               (forkIO, threadDelay)
import           Control.Monad                    (void)
import qualified Data.ByteString.Lazy.Char8       as LBSC
import           Data.Aeson                       (decode, encode, object, (.=))
import qualified Data.Text                         as T
import           Network.HTTP.Client              (defaultManagerSettings, newManager)
import           Network.HTTP.Types               (hContentType, status200)
import           Data.IORef                       (atomicModifyIORef', newIORef, readIORef)
import           Network.Wai                      (responseLBS)
import qualified Network.Wai                      as Wai
import qualified Network.Wai.Handler.Warp         as Warp
import           Network.Wai.Test                 (simpleBody)
import           Test.Hspec
import           Test.Hspec.Wai

import           Proxy.Audit                      (initDb, queryAuditRecords)
import           Proxy.Types                      (AuditRecord (..), ChatRequest (..),
                                                   ChatMessage (..), ChatResponse (..),
                                                   ChatRole (..), Verdict (..))
import           Proxy.Config                     (Config (..))
import           Proxy.Filter                     (FilterRule (..))
import           Proxy.Server                     (makeApp)
import           Proxy.Types                      (AuditRecord (..), ChatRequest (..),
                                                   ChatMessage (..), ChatRole (..),
                                                   Verdict (..))

-- ---------------------------------------------------------------------------
-- Configs
-- ---------------------------------------------------------------------------

baseConfig :: Config
baseConfig = Config
  { cfgPort                = 8000
  , cfgModelServer         = "http://127.0.0.1:19999"
  , cfgDbPath              = ":memory:"
  , cfgConfigPath          = "config.yaml"
  , cfgFilterRules         = []
  , cfgClassifier          = Nothing
  , cfgToolExecutorUrl     = Nothing
  , cfgMaxAgentIter        = 10
  , cfgHealthIntervalMs    = 60000
  , cfgScreener            = Nothing
  , cfgPreScreener         = Nothing
  , cfgCodeGuard           = Nothing
  , cfgReasoningJudge      = Nothing
  , cfgAgentJudge          = Nothing
  , cfgDefaultSystemPrompt = Nothing
  , cfgRequireAuth         = False
  , cfgMaxRequestsPerUser  = Nothing
  , cfgRateLimitWindowSeconds = 60
  , cfgAllowedOrigins      = ["http://localhost:5173", "http://localhost:8000"]
  }

-- | POST body helpers
chatBody :: [ChatMessage] -> LBSC.ByteString
chatBody msgs = encode (object ["messages" .= msgs])

chatBodyFull :: ChatRequest -> LBSC.ByteString
chatBodyFull = encode

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = describe "POST /chat" $ do
  mgr <- runIO (newManager defaultManagerSettings)

  -- -----------------------------------------------------------------
  -- Prompt formatting is the inference server's job
  -- -----------------------------------------------------------------
  describe "forwards messages, not a formatted prompt" $ do
    -- Record every request: the proxy's background health check also hits
    -- this mock (GET /health), so look for the /chat call specifically.
    seen <- runIO (newIORef [])
    (fPort, fSock) <- runIO Warp.openFreePort
    runIO $ void $ forkIO $
      Warp.runSettingsSocket Warp.defaultSettings fSock $ \req respond -> do
        body <- Wai.strictRequestBody req
        atomicModifyIORef' seen (\xs -> ((Wai.rawPathInfo req, body) : xs, ()))
        respond $ responseLBS status200 [(hContentType, "application/json")]
          "{\"text\":\"ok\",\"format\":\"llama3\"}"
    runIO $ threadDelay 20000
    let fUrl = "http://127.0.0.1:" <> show fPort
    fConn <- runIO (initDb ":memory:")
    with (makeApp baseConfig { cfgModelServer = fUrl, cfgDefaultSystemPrompt = Just "Be brief." }
                  fConn mgr Nothing Nothing) $ do
      it "calls the inference server's /chat with role/content messages" $ do
        _ <- request "POST" "/chat" [("Content-Type", "application/json")]
               (chatBody [ChatMessage RoleUser "hello"])
        mSeen <- liftIO (lookup "/chat" <$> readIORef seen)
        liftIO $ mSeen `shouldSatisfy` (/= Nothing)
        let sent = maybe "" LBSC.unpack mSeen
        liftIO $ sent `shouldContain` "\"role\":\"user\""
        liftIO $ sent `shouldContain` "\"content\":\"hello\""
        -- the default system prompt travels as a message too
        liftIO $ sent `shouldContain` "\"content\":\"Be brief.\""
        -- no model-specific markup is built by the proxy
        liftIO $ sent `shouldNotContain` "<|"
        liftIO $ sent `shouldNotContain` "[INST]"

  -- -----------------------------------------------------------------
  -- Input validation
  -- -----------------------------------------------------------------
  describe "input validation" $ do
    conn <- runIO (initDb ":memory:")
    with (makeApp baseConfig conn mgr Nothing Nothing) $ do

      it "returns 400 for an empty messages list" $
        request "POST" "/chat"
          [("Content-Type", "application/json")]
          (encode (object ["messages" .= ([] :: [ChatMessage])]))
          `shouldRespondWith` 400

      it "returns 422 when last message is not from user" $
        request "POST" "/chat"
          [("Content-Type", "application/json")]
          (chatBody [ ChatMessage RoleUser "hello"
                    , ChatMessage RoleAssistant "hi there"
                    ])
          `shouldRespondWith` 422

      it "returns 503 when inference server is unreachable (valid request)" $
        request "POST" "/chat"
          [("Content-Type", "application/json")]
          (chatBody [ChatMessage RoleUser "what is 2+2?"])
          `shouldRespondWith` 503

  -- -----------------------------------------------------------------
  -- Happy path: mock inference server
  -- -----------------------------------------------------------------
  describe "happy path" $ do
    (mockPort, mockSock) <- runIO Warp.openFreePort
    runIO $ void $ forkIO $
      Warp.runSettingsSocket Warp.defaultSettings mockSock $ \_ respond ->
        respond (responseLBS status200 [(hContentType, "application/json")]
                             "{\"text\":\"The answer is 4.\",\"session_id\":\"mock-session-abc\"}")
    runIO $ threadDelay 20000
    let mockUrl = "http://127.0.0.1:" <> show mockPort

    auditConn <- runIO (initDb ":memory:")
    with (makeApp baseConfig { cfgModelServer = mockUrl } auditConn mgr Nothing Nothing) $ do

      it "returns 200 for a valid single-turn conversation" $
        request "POST" "/chat"
          [("Content-Type", "application/json")]
          (chatBody [ChatMessage RoleUser "what is 2+2?"])
          `shouldRespondWith` 200

      it "response body contains assistant message" $ do
        resp <- request "POST" "/chat"
                  [("Content-Type", "application/json")]
                  (chatBody [ChatMessage RoleUser "what is 2+2?"])
        liftIO $ do
          let body = simpleBody resp
          LBSC.unpack body `shouldContain` "\"role\""
          LBSC.unpack body `shouldContain` "assistant"
          LBSC.unpack body `shouldContain` "The answer is 4."

      it "response role is assistant" $ do
        resp <- request "POST" "/chat"
                  [("Content-Type", "application/json")]
                  (chatBody [ChatMessage RoleUser "hi"])
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "\"assistant\""

      it "handles a multi-turn conversation" $
        request "POST" "/chat"
          [("Content-Type", "application/json")]
          (chatBody [ ChatMessage RoleUser      "hi"
                    , ChatMessage RoleAssistant "hello"
                    , ChatMessage RoleUser      "what is 2+2?"
                    ])
          `shouldRespondWith` 200

      it "stores message_count in the audit log" $ do
        let msgs = [ ChatMessage RoleUser      "turn one"
                   , ChatMessage RoleAssistant "reply one"
                   , ChatMessage RoleUser      "turn two"
                   , ChatMessage RoleAssistant "reply two"
                   , ChatMessage RoleUser      "count check question"
                   ]
        _ <- request "POST" "/chat"
               [("Content-Type", "application/json")]
               (chatBody msgs)
        rows <- liftIO $ queryAuditRecords auditConn 100
        let matches = filter (\r -> "count check question" `T.isInfixOf` recordPrompt r) rows
        liftIO $ do
          length matches `shouldBe` 1
          recordMessageCount (head matches) `shouldBe` Just 5

      -- All messages newly introduced in a single request are gated and
      -- audited together, not just the last one — see the gate-bypass
      -- regression test below for why only checking the last message is
      -- unsafe when a client sends several at once.
      it "stores every newly-introduced message as the audit prompt, not just the last" $ do
        let msgs = [ ChatMessage RoleUser      "first turn"
                   , ChatMessage RoleAssistant "reply"
                   , ChatMessage RoleUser      "the last question"
                   ]
        _ <- request "POST" "/chat"
               [("Content-Type", "application/json")]
               (chatBody msgs)
        rows <- liftIO $ queryAuditRecords auditConn 100
        let matches = filter (\r -> "the last question" `T.isInfixOf` recordPrompt r) rows
        liftIO $ case matches of
          [r] -> do
            "first turn" `T.isInfixOf` recordPrompt r `shouldBe` True
            "the last question" `T.isInfixOf` recordPrompt r `shouldBe` True
          other -> expectationFailure $ "expected exactly one match, got: " <> show (length other)

      it "response includes session_id when inference server returns one" $ do
        resp <- request "POST" "/chat"
                  [("Content-Type", "application/json")]
                  (chatBody [ChatMessage RoleUser "hi"])
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "\"session_id\""

      it "passing session_id in request is forwarded (200 response)" $
        request "POST" "/chat"
          [("Content-Type", "application/json")]
          (encode (object [ "messages"    .= [ChatMessage RoleUser "hi"]
                          , "session_id"  .= ("existing-session" :: String)
                          ]))
          `shouldRespondWith` 200

      it "second turn only needs the new message when session_id is provided" $ do
        resp1 <- request "POST" "/chat"
                   [("Content-Type", "application/json")]
                   (chatBody [ChatMessage RoleUser "first question"])
        case decode (simpleBody resp1) of
          Nothing -> liftIO $ expectationFailure "could not decode turn-1 response"
          Just cr -> case chatResponseSessionId cr of
            Nothing  -> liftIO $ expectationFailure "turn-1 response missing session_id"
            Just sid ->
              request "POST" "/chat"
                [("Content-Type", "application/json")]
                (encode (object [ "messages"   .= [ChatMessage RoleUser "second question"]
                                , "session_id" .= sid
                                ]))
                `shouldRespondWith` 200

  -- -----------------------------------------------------------------
  -- Safety gates fire on /chat
  -- -----------------------------------------------------------------
  describe "safety gates" $ do
    (mockPort2, mockSock2) <- runIO Warp.openFreePort
    runIO $ void $ forkIO $
      Warp.runSettingsSocket Warp.defaultSettings mockSock2 $ \_ respond ->
        respond (responseLBS status200 [(hContentType, "application/json")]
                             "{\"text\":\"some response\"}")
    runIO $ threadDelay 20000
    let mockUrl2 = "http://127.0.0.1:" <> show mockPort2

    let blockedConfig = baseConfig
          { cfgModelServer = mockUrl2
          , cfgFilterRules =
              [ FilterRule { ruleId = "block-test"
                           , rulePattern = "dangerous"
                           , ruleAction = Block
                           , ruleCaseSensitive = False
                           , ruleExemption = Nothing
                           }
              ]
          }
    gateConn <- runIO (initDb ":memory:")
    with (makeApp blockedConfig gateConn mgr Nothing Nothing) $ do

      it "returns 403 when the last user message matches a block rule" $
        request "POST" "/chat"
          [("Content-Type", "application/json")]
          (chatBody [ChatMessage RoleUser "something dangerous here"])
          `shouldRespondWith` 403

      it "returns 200 when message does not match any block rule" $
        request "POST" "/chat"
          [("Content-Type", "application/json")]
          (chatBody [ChatMessage RoleUser "what is 2+2?"])
          `shouldRespondWith` 200

      -- Regression test for a real gate-bypass: a client can legally send
      -- several new messages in one request when it has no session yet
      -- (e.g. retrying after an earlier turn was blocked, so no session_id
      -- was ever issued — exactly what the Chat UI does). Gating only the
      -- last message would let the earlier, blocked-on-its-own-merits
      -- message reach the model ungated as long as it's followed by an
      -- innocuous one.
      it "returns 403 when an earlier message in the same request matches a block rule, even if the last one does not" $
        request "POST" "/chat"
          [("Content-Type", "application/json")]
          (chatBody [ ChatMessage RoleUser "something dangerous here"
                    , ChatMessage RoleUser "answer the question"
                    ])
          `shouldRespondWith` 403

  -- -----------------------------------------------------------------
  -- default_system_prompt
  -- -----------------------------------------------------------------
  describe "default_system_prompt" $ do
    (mockPort3, mockSock3) <- runIO Warp.openFreePort
    runIO $ void $ forkIO $
      Warp.runSettingsSocket Warp.defaultSettings mockSock3 $ \_ respond ->
        respond (responseLBS status200 [(hContentType, "application/json")]
                             "{\"text\":\"ok\"}")
    runIO $ threadDelay 20000
    let mockUrl3 = "http://127.0.0.1:" <> show mockPort3

    sysConn <- runIO (initDb ":memory:")
    with (makeApp baseConfig { cfgModelServer         = mockUrl3
                             , cfgDefaultSystemPrompt = Just "You are helpful."
                             }
          sysConn mgr Nothing Nothing) $ do

      it "returns 200 when default_system_prompt is configured" $
        request "POST" "/chat"
          [("Content-Type", "application/json")]
          (chatBody [ChatMessage RoleUser "hello"])
          `shouldRespondWith` 200
