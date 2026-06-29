module ChatStreamSpec (spec) where

import           Control.Concurrent               (forkIO, threadDelay)
import           Control.Monad                    (void)
import           Data.Aeson                        (decode, encode, object, (.=))
import qualified Data.ByteString.Lazy.Char8       as LBSC
import           Data.List                         (find)
import qualified Data.Text                         as T
import           Network.HTTP.Client              (defaultManagerSettings, newManager)
import           Network.HTTP.Types               (hContentType, status200)
import           Network.Wai                      (responseLBS)
import qualified Network.Wai.Handler.Warp         as Warp
import           Network.Wai.Test                 (simpleBody)
import           Test.Hspec
import           Test.Hspec.Wai

import           Proxy.Audit                       (initDb, queryAuditRecords)
import           Proxy.CodeGuard                   (CodeGuardConfig (..))
import qualified Proxy.CodeGuard                   as CG
import           Proxy.Config                      (Config (..))
import           Proxy.Server                      (makeApp)
import           Proxy.Types                       (AuditRecord (..), ChatMessage (..),
                                                     ChatRole (..), ChatTemplate (..),
                                                     StreamToken (..))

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
  , cfgChatTemplate        = Just DeepSeekR1
  , cfgReasoningJudge      = Nothing
  , cfgAgentJudge          = Nothing
  , cfgDefaultSystemPrompt = Nothing
  , cfgRequireAuth         = False
  , cfgMaxRequestsPerUser  = Nothing
  , cfgRateLimitWindowSeconds = 60
  , cfgAllowedOrigins      = ["http://localhost:5173", "http://localhost:8000"]
  }

noTemplateConfig :: Config
noTemplateConfig = baseConfig { cfgChatTemplate = Nothing }

-- | POST body helpers
chatBody :: [ChatMessage] -> LBSC.ByteString
chatBody msgs = encode (object ["messages" .= msgs])

-- | Parse every NDJSON line in a streaming response body into a 'StreamToken',
-- skipping any line that doesn't decode (mirrors how 'drainStreamWithGates'
-- itself tolerates undecodable lines).
parseTokens :: LBSC.ByteString -> [StreamToken]
parseTokens body =
  [ t | line <- LBSC.split '\n' body, not (LBSC.null line), Just t <- [decode line] ]

terminalToken :: LBSC.ByteString -> Maybe StreamToken
terminalToken = find tokenDone . parseTokens

sectionText :: T.Text -> LBSC.ByteString -> T.Text
sectionText section body =
  T.concat [ tokenContent t | t <- parseTokens body, tokenSection t == Just section ]

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = describe "POST /chat/stream" $ do
  mgr <- runIO (newManager defaultManagerSettings)

  -- -----------------------------------------------------------------
  -- No chat_template configured
  -- -----------------------------------------------------------------
  describe "501 when chat_template is not configured" $ do
    conn <- runIO (initDb ":memory:")
    with (makeApp noTemplateConfig conn mgr Nothing Nothing) $ do
      it "returns 501 when chat_template is not set in config" $
        request "POST" "/chat/stream"
          [("Content-Type", "application/json")]
          (chatBody [ChatMessage RoleUser "hello"])
          `shouldRespondWith` 501

  -- -----------------------------------------------------------------
  -- Input validation (delegated through resolveChatTurn, same as /chat)
  -- -----------------------------------------------------------------
  describe "input validation" $ do
    conn <- runIO (initDb ":memory:")
    with (makeApp baseConfig conn mgr Nothing Nothing) $ do

      it "returns 400 for an empty messages list" $
        request "POST" "/chat/stream"
          [("Content-Type", "application/json")]
          (encode (object ["messages" .= ([] :: [ChatMessage])]))
          `shouldRespondWith` 400

      it "returns 422 when last message is not from user" $
        request "POST" "/chat/stream"
          [("Content-Type", "application/json")]
          (chatBody [ ChatMessage RoleUser "hello"
                    , ChatMessage RoleAssistant "hi there"
                    ])
          `shouldRespondWith` 422

      it "returns 503 when inference server is unreachable (valid request)" $
        request "POST" "/chat/stream"
          [("Content-Type", "application/json")]
          (chatBody [ChatMessage RoleUser "what is 2+2?"])
          `shouldRespondWith` 503

  -- -----------------------------------------------------------------
  -- Happy path: mock streaming inference server
  -- -----------------------------------------------------------------
  describe "happy path" $ do
    (mockPort, mockSock) <- runIO Warp.openFreePort
    runIO $ void $ forkIO $
      Warp.runSettingsSocket Warp.defaultSettings mockSock $ \_ respond ->
        respond $ responseLBS status200
          [(hContentType, "application/json")]
          (LBSC.concat
            [ "{\"token\":\"The answer \",\"done\":false}\n"
            , "{\"token\":\"is 4.\",\"done\":false}\n"
            , "{\"token\":\"\",\"done\":true}\n"
            ])
    runIO $ threadDelay 20000
    let mockUrl = "http://127.0.0.1:" <> show mockPort

    auditConn <- runIO (initDb ":memory:")
    with (makeApp baseConfig { cfgModelServer = mockUrl } auditConn mgr Nothing Nothing) $ do

      it "returns 200 and streams the assistant's reply" $ do
        resp <- request "POST" "/chat/stream"
                  [("Content-Type", "application/json")]
                  (chatBody [ChatMessage RoleUser "what is 2+2?"])
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "is 4."

      it "the terminal token carries a session_id" $ do
        resp <- request "POST" "/chat/stream"
                  [("Content-Type", "application/json")]
                  (chatBody [ChatMessage RoleUser "what is 2+2?"])
        case terminalToken (simpleBody resp) of
          Nothing -> liftIO $ expectationFailure "no terminal (done:true) token found"
          Just t  -> liftIO $ tokenSessionId t `shouldSatisfy` (/= Nothing)

      it "a second turn reusing the session_id only needs the new message, and message_count accumulates" $ do
        resp1 <- request "POST" "/chat/stream"
                   [("Content-Type", "application/json")]
                   (chatBody [ChatMessage RoleUser "first turn question"])
        sid <- case terminalToken (simpleBody resp1) of
          Just t | Just s <- tokenSessionId t -> pure s
          _ -> do
            liftIO $ expectationFailure "turn 1 missing session_id"
            pure ""
        -- The conversation-history upsert for turn 1 happens in a forkIO
        -- cleanup block that runs *after* the streamed response has already
        -- been fully delivered to this client (see drainStreamWithGates'
        -- `finally`) — give it a moment to land before turn 2 depends on it.
        liftIO $ threadDelay 100000
        _ <- request "POST" "/chat/stream"
               [("Content-Type", "application/json")]
               (encode (object [ "messages"   .= [ChatMessage RoleUser "second turn question"]
                               , "session_id" .= sid
                               ]))
               `shouldRespondWith` 200
        liftIO $ threadDelay 100000
        rows <- liftIO $ queryAuditRecords auditConn 100
        let matches = filter (\r -> "second turn question" `T.isInfixOf` recordPrompt r) rows
        liftIO $ case matches of
          [r] -> recordMessageCount r `shouldBe` Just 3
          other -> expectationFailure $ "expected exactly one match, got: " <> show (length other)

  -- -----------------------------------------------------------------
  -- Mid-stream CodeGuard block
  -- -----------------------------------------------------------------
  describe "mid-stream CodeGuard block" $ do
    (cgPort, cgSock) <- runIO Warp.openFreePort
    runIO $ void $ forkIO $
      Warp.runSettingsSocket Warp.defaultSettings cgSock $ \_ respond ->
        respond $ responseLBS status200
          [(hContentType, "application/json")]
          (LBSC.concat
            [ "{\"token\":\"Here is code:\\n\",\"done\":false}\n"
            , "{\"token\":\"```python\\n\",\"done\":false}\n"
            , "{\"token\":\"os.system('x')\\n\",\"done\":false}\n"
            , "{\"token\":\"```\\n\",\"done\":false}\n"
            , "{\"token\":\"\",\"done\":true}\n"
            ])
    runIO $ threadDelay 20000
    let cgUrl = "http://127.0.0.1:" <> show cgPort

    cgConn <- runIO (initDb ":memory:")
    with (makeApp baseConfig
            { cfgModelServer = cgUrl
            , cfgCodeGuard   = Just CodeGuardConfig { cgcMode = CG.HardBlock }
            }
          cgConn mgr Nothing Nothing) $ do

      it "appends an error token at the code-block boundary" $ do
        resp <- request "POST" "/chat/stream"
                  [("Content-Type", "application/json")]
                  (chatBody [ChatMessage RoleUser "write me code"])
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "blocked_by_codeguard"

      it "records the CodeGuard result in the audit log" $ do
        _ <- request "POST" "/chat/stream"
               [("Content-Type", "application/json")]
               (chatBody [ChatMessage RoleUser "cg-stream-audit"])
        liftIO $ threadDelay 100000
        rows <- liftIO $ queryAuditRecords cgConn 100
        let matches = filter (\r -> "cg-stream-audit" `T.isInfixOf` recordPrompt r) rows
        liftIO $ case matches of
          [r] -> recordCodeGuardResult r `shouldNotBe` Just "pass"
          other -> expectationFailure $ "expected exactly one match, got: " <> show (length other)

  -- -----------------------------------------------------------------
  -- Reasoning trace routing (section: reasoning | answer)
  -- -----------------------------------------------------------------
  describe "reasoning trace streams into its own section" $ do
    (rPort, rSock) <- runIO Warp.openFreePort
    runIO $ void $ forkIO $
      Warp.runSettingsSocket Warp.defaultSettings rSock $ \_ respond ->
        respond $ responseLBS status200
          [(hContentType, "application/json")]
          -- The closing "</think>" tag is deliberately split across two
          -- NDJSON lines ("</thi" + "nk>") to exercise the holdback buffer.
          (LBSC.concat
            [ "{\"token\":\"reasoning par\",\"done\":false}\n"
            , "{\"token\":\"t one \",\"done\":false}\n"
            , "{\"token\":\"</thi\",\"done\":false}\n"
            , "{\"token\":\"nk>final answ\",\"done\":false}\n"
            , "{\"token\":\"er\",\"done\":false}\n"
            , "{\"token\":\"\",\"done\":true}\n"
            ])
    runIO $ threadDelay 20000
    let rUrl = "http://127.0.0.1:" <> show rPort

    rConn <- runIO (initDb ":memory:")
    with (makeApp baseConfig { cfgModelServer = rUrl } rConn mgr Nothing Nothing) $ do

      it "tags pre-</think> content as reasoning and post-</think> content as answer" $ do
        resp <- request "POST" "/chat/stream"
                  [("Content-Type", "application/json")]
                  (encode (object [ "messages"          .= [ChatMessage RoleUser "think it through"]
                                  , "include_reasoning"  .= True
                                  ]))
        let body = simpleBody resp
        liftIO $ do
          sectionText "reasoning" body `shouldBe` "reasoning part one "
          sectionText "answer"    body `shouldBe` "final answer"

      it "never leaks the literal </think> tag into any streamed token" $ do
        resp <- request "POST" "/chat/stream"
                  [("Content-Type", "application/json")]
                  (encode (object [ "messages"         .= [ChatMessage RoleUser "think it through"]
                                  , "include_reasoning" .= True
                                  ]))
        let allContent = T.concat (map tokenContent (parseTokens (simpleBody resp)))
        liftIO $ ("</think>" `T.isInfixOf` allContent) `shouldBe` False
