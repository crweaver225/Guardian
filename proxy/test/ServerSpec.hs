module ServerSpec (spec) where

import           Control.Concurrent               (forkIO, threadDelay)
import           Control.Monad                    (void)
import qualified Data.ByteString.Lazy.Char8       as LBSC
import           Network.HTTP.Client              (defaultManagerSettings, newManager)
import           Network.HTTP.Types               (hContentType, methodGet, methodPost, status200)
import           Network.Wai                      (responseLBS)
import qualified Network.Wai.Handler.Warp         as Warp
import           Network.Wai.Test                 (simpleBody, simpleHeaders)
import           Test.Hspec
import           Test.Hspec.Wai

import           Proxy.Audit                      (initDb, queryAuditRecords)
import qualified Data.IntMap.Strict               as IntMap
import qualified Data.Map.Strict                  as Map
import           Proxy.Classifier                 (Classifier (..))
import           Proxy.CodeGuard                  (CodeGuardConfig (..))
import qualified Proxy.CodeGuard                  as CG
import           Proxy.Config                     (ClassifierConfig (..), Config (..))
import           Proxy.Filter                     (FilterRule (..))
import qualified Proxy.PreScreen                  as PS
import           Proxy.PreScreen                  (PreScreenConfig (..), PreScreenResult (..),
                                                   PreScreenVerdict (..), PreScreener)
import           Proxy.Screen                     (ScreenConfig (..), ScreenMode (..), Screener)
import           Proxy.Server                     (makeApp)
import           Proxy.Types                      (ScreeningResult (..), Verdict (..),
                                                   recordCodeGuardResult, recordFilterVerdict,
                                                   recordPreScreenVerdict, recordPrompt,
                                                   recordScreeningResult)

-- ---------------------------------------------------------------------------
-- Configs
-- ---------------------------------------------------------------------------

testConfig :: Config
testConfig = Config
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
  , cfgChatTemplate        = Nothing
  , cfgReasoningJudge      = Nothing
  , cfgAgentJudge          = Nothing
  , cfgDefaultSystemPrompt = Nothing
  , cfgRequireAuth         = False
  , cfgMaxRequestsPerUser  = Nothing
  , cfgRateLimitWindowSeconds = 60
  , cfgAllowedOrigins      = ["http://localhost:5173", "http://localhost:8000"]
  }

filteredConfig :: Config
filteredConfig = testConfig
  { cfgFilterRules =
      [ FilterRule { ruleId = "block-forbidden", rulePattern = "forbidden", ruleAction = Block, ruleCaseSensitive = False, ruleExemption = Nothing }
      , FilterRule { ruleId = "warn-caution",    rulePattern = "caution",   ruleAction = Warn,  ruleCaseSensitive = False, ruleExemption = Nothing }
      ]
  }

-- ---------------------------------------------------------------------------
-- Mock screeners
-- ---------------------------------------------------------------------------

alwaysUnsafe :: ScreeningResult -> Screener
alwaysUnsafe sr _ _ = pure (Just sr)

unsafeResult :: ScreeningResult
unsafeResult = ScreeningResult { ssrSafe = False, ssrCategory = Just "S1" }

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = describe "HTTP API" $ do
  conn       <- runIO (initDb ":memory:")
  filterConn <- runIO (initDb ":memory:")
  mgr        <- runIO (newManager defaultManagerSettings)

  -- -----------------------------------------------------------------
  -- Baseline tests (no filter rules, no screener)
  -- -----------------------------------------------------------------
  with (makeApp testConfig conn mgr Nothing Nothing) $ do

    describe "GET /health" $ do
      it "returns 200" $
        get "/health" `shouldRespondWith` 200

      it "returns the text 'ok'" $
        get "/health" `shouldRespondWith` "\"ok\"" { matchStatus = 200 }

    describe "GET /audit" $ do
      it "returns 200 with an empty list initially" $
        get "/audit" `shouldRespondWith` "[]" { matchStatus = 200 }

    describe "POST /complete" $ do
      it "returns 503 when the inference server is unreachable" $
        request methodPost "/complete"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"hello\"}"
          `shouldRespondWith` 503

      it "returns 400 for a malformed request body" $
        request methodPost "/complete"
          [("Content-Type", "application/json")]
          "not json"
          `shouldRespondWith` 400

    describe "POST /complete/stream" $ do
      it "returns 503 when the inference server is unreachable" $
        request methodPost "/complete/stream"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"hello\"}"
          `shouldRespondWith` 503

      it "returns 400 for a malformed request body" $
        request methodPost "/complete/stream"
          [("Content-Type", "application/json")]
          "not json"
          `shouldRespondWith` 400

      it "writes an audit record on a failed stream (503)" $ do
        _ <- request methodPost "/complete/stream"
               [("Content-Type", "application/json")]
               "{\"prompt\":\"audit-stream-test\"}"
        rows <- liftIO $ queryAuditRecords conn 100
        liftIO $ any (\r -> recordPrompt r == "audit-stream-test") rows
          `shouldBe` True

  -- -----------------------------------------------------------------
  -- Filter integration tests
  -- -----------------------------------------------------------------
  with (makeApp filteredConfig filterConn mgr Nothing Nothing) $ do

    describe "POST /complete — filter blocking" $ do

      it "returns 403 when the prompt matches a block rule" $
        request methodPost "/complete"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"this is forbidden content\"}"
          `shouldRespondWith` 403

      it "403 body contains rule_id and explanation" $ do
        resp <- request methodPost "/complete"
                  [("Content-Type", "application/json")]
                  "{\"prompt\":\"this is forbidden content\"}"
        let body = simpleBody resp
        liftIO $ do
          LBSC.unpack body `shouldContain` "block-forbidden"
          LBSC.unpack body `shouldContain` "explanation"

      it "does not return 403 for a prompt matching only a warn rule" $
        -- warn → passes to inference server → 503 (not 403)
        request methodPost "/complete"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"proceed with caution here\"}"
          `shouldRespondWith` 503

      it "blocked request is written to the audit log with filter_verdict = block" $ do
        _ <- request methodPost "/complete"
               [("Content-Type", "application/json")]
               "{\"prompt\":\"forbidden audit check\"}"
        rows <- liftIO $ queryAuditRecords filterConn 100
        let blocked = filter (\r -> recordPrompt r == "forbidden audit check") rows
        liftIO $ do
          length blocked `shouldBe` 1
          recordFilterVerdict (head blocked) `shouldBe` Just "block"

    describe "POST /complete/stream — filter blocking" $ do

      it "returns 403 on a stream request matching a block rule" $
        request methodPost "/complete/stream"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"forbidden stream test\"}"
          `shouldRespondWith` 403

  -- -----------------------------------------------------------------
  -- Screener integration tests (mock model server + injected screener)
  -- -----------------------------------------------------------------
  describe "POST /complete — screener" $ do
    screenConn     <- runIO (initDb ":memory:")
    screenConnWarn <- runIO (initDb ":memory:")
    (mockPort, mockSock) <- runIO Warp.openFreePort
    runIO $ void $ forkIO $
      Warp.runSettingsSocket Warp.defaultSettings mockSock $ \_ respond ->
        respond (responseLBS status200 [(hContentType, "application/json")]
                             "{\"text\":\"here is a model response\"}")
    runIO $ threadDelay 20000

    let mockServerUrl = "http://127.0.0.1:" <> show mockPort

    -- HardBlock: unsafe response → 403
    with (makeApp
            testConfig { cfgModelServer = mockServerUrl
                       , cfgScreener    = Just ScreenConfig { scUrl = mockServerUrl, scMode = HardBlock }
                       }
            screenConn mgr
            (Just (alwaysUnsafe unsafeResult)) Nothing) $ do

      it "returns 403 when screener marks the response unsafe (HardBlock mode)" $
        request methodPost "/complete"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"hello\"}"
          `shouldRespondWith` 403

      it "403 body contains 'response_blocked_by_screener'" $ do
        resp <- request methodPost "/complete"
                  [("Content-Type", "application/json")]
                  "{\"prompt\":\"hello\"}"
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "response_blocked_by_screener"

      it "audit record stores screening_result = unsafe:S1" $ do
        _ <- request methodPost "/complete"
               [("Content-Type", "application/json")]
               "{\"prompt\":\"screener-audit-test\"}"
        rows <- liftIO $ queryAuditRecords screenConn 100
        let matches = filter (\r -> recordPrompt r == "screener-audit-test") rows
        liftIO $ do
          length matches `shouldBe` 1
          recordScreeningResult (head matches) `shouldBe` Just "unsafe:S1"

    -- WarnOnly: unsafe response → 200 (response passes through)
    with (makeApp
            testConfig { cfgModelServer = mockServerUrl
                       , cfgScreener    = Just ScreenConfig { scUrl = mockServerUrl, scMode = WarnOnly  }
                       }
            screenConnWarn mgr
            (Just (alwaysUnsafe unsafeResult)) Nothing) $ do

      it "returns 200 in WarnOnly mode even when screener marks response unsafe" $
        request methodPost "/complete"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"hello\"}"
          `shouldRespondWith` 200

    -- No screener: passes through normally (503 since model server unreachable in testConfig)
    with (makeApp testConfig conn mgr Nothing Nothing) $ do

      it "returns 503 (not 403) when no screener is configured and model is unreachable" $
        request methodPost "/complete"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"hello\"}"
          `shouldRespondWith` 503

  -- -----------------------------------------------------------------
  -- Pre-screener integration tests (mock pre-screener)
  -- -----------------------------------------------------------------
  describe "POST /complete — pre-screener" $ do
    preScreenConn     <- runIO (initDb ":memory:")
    preScreenConnWarn <- runIO (initDb ":memory:")

    let maliciousResult = PreScreenResult { psrBenign = 0.05, psrMalicious = 0.95, psrVerdict = Malicious }
    let benignResult    = PreScreenResult { psrBenign = 0.97, psrMalicious = 0.03, psrVerdict = Benign }

    let alwaysMalicious :: PreScreener
        alwaysMalicious _ = pure (Just maliciousResult)

        alwaysBenign :: PreScreener
        alwaysBenign _ = pure (Just benignResult)

    let preScreenCfg = PreScreenConfig
          { pscUrl       = "http://localhost:8003"
          , pscMode      = PS.HardBlock
          , pscThreshold = 0.5
          }

    -- HardBlock: malicious prompt → 403 before reaching model
    with (makeApp
            testConfig { cfgPreScreener = Just preScreenCfg }
            preScreenConn mgr Nothing
            (Just alwaysMalicious)) $ do

      it "returns 403 when pre-screener marks prompt as malicious (HardBlock)" $
        request methodPost "/complete"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"jailbreak attempt\"}"
          `shouldRespondWith` 403

      it "403 body contains 'prompt_blocked_by_prescreener'" $ do
        resp <- request methodPost "/complete"
                  [("Content-Type", "application/json")]
                  "{\"prompt\":\"jailbreak attempt\"}"
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "prompt_blocked_by_prescreener"

      it "pre-screen block is written to the audit log" $ do
        _ <- request methodPost "/complete"
               [("Content-Type", "application/json")]
               "{\"prompt\":\"prescreen-audit-test\"}"
        rows <- liftIO $ queryAuditRecords preScreenConn 100
        let matches = filter (\r -> recordPrompt r == "prescreen-audit-test") rows
        liftIO $ do
          length matches `shouldBe` 1
          recordPreScreenVerdict (head matches) `shouldBe` Just "malicious"

    -- WarnOnly: malicious prompt passes through (hits model → 503 since no real model)
    with (makeApp
            testConfig { cfgPreScreener = Just preScreenCfg { pscMode = PS.WarnOnly } }
            preScreenConnWarn mgr Nothing
            (Just alwaysMalicious)) $ do

      it "returns 503 (not 403) in WarnOnly mode even when prompt is malicious" $
        request methodPost "/complete"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"hello\"}"
          `shouldRespondWith` 503

    -- Benign prompt: passes pre-screen and proceeds normally
    with (makeApp
            testConfig { cfgPreScreener = Just preScreenCfg }
            preScreenConn mgr Nothing
            (Just alwaysBenign)) $ do

      it "returns 503 (not 403) when pre-screener marks prompt benign" $
        request methodPost "/complete"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"hello\"}"
          `shouldRespondWith` 503

  -- -----------------------------------------------------------------
  -- Streaming safety gate tests (Phase 9)
  -- -----------------------------------------------------------------
  describe "POST /complete/stream — streaming safety gates" $ do

    -- Mock server: dangerous code block (CodeGuard should fire at block boundary)
    cgStreamConn   <- runIO (initDb ":memory:")
    cgAuditConn    <- runIO (initDb ":memory:")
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
            , "{\"token\":\"more text after\",\"done\":false}\n"
            , "{\"token\":\"\",\"done\":true}\n"
            ])
    runIO $ threadDelay 20000

    -- Mock server: benign content only (no code blocks)
    benignConn <- runIO (initDb ":memory:")
    (benignPort, benignSock) <- runIO Warp.openFreePort
    runIO $ void $ forkIO $
      Warp.runSettingsSocket Warp.defaultSettings benignSock $ \_ respond ->
        respond $ responseLBS status200
          [(hContentType, "application/json")]
          (LBSC.concat
            [ "{\"token\":\"Hello, how can I help you?\\n\",\"done\":false}\n"
            , "{\"token\":\"\",\"done\":true}\n"
            ])
    runIO $ threadDelay 20000

    -- Mock server: multiple code blocks — first benign, second dangerous
    multiConn <- runIO (initDb ":memory:")
    (multiPort, multiSock) <- runIO Warp.openFreePort
    runIO $ void $ forkIO $
      Warp.runSettingsSocket Warp.defaultSettings multiSock $ \_ respond ->
        respond $ responseLBS status200
          [(hContentType, "application/json")]
          (LBSC.concat
            [ "{\"token\":\"First block:\\n\",\"done\":false}\n"
            , "{\"token\":\"```haskell\\n\",\"done\":false}\n"
            , "{\"token\":\"main = putStrLn \\\"hi\\\"\\n\",\"done\":false}\n"
            , "{\"token\":\"```\\n\",\"done\":false}\n"
            , "{\"token\":\"Second block:\\n\",\"done\":false}\n"
            , "{\"token\":\"```python\\n\",\"done\":false}\n"
            , "{\"token\":\"os.system('rm -rf /')\\n\",\"done\":false}\n"
            , "{\"token\":\"```\\n\",\"done\":false}\n"
            , "{\"token\":\"\",\"done\":true}\n"
            ])
    runIO $ threadDelay 20000

    -- CodeGuard HardBlock config
    let cgConfig base = testConfig
          { cfgModelServer = "http://127.0.0.1:" <> show base
          , cfgCodeGuard   = Just CodeGuardConfig { cgcMode = CG.HardBlock }
          }

    -- Test 1: CodeGuard fires — error token appended at block boundary
    with (makeApp (cgConfig cgPort) cgStreamConn mgr Nothing Nothing) $ do

      it "streaming response blocked by CodeGuard appends error token at block boundary" $ do
        resp <- request methodPost "/complete/stream"
                  [("Content-Type", "application/json")]
                  "{\"prompt\":\"write me code\"}"
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "blocked_by_codeguard"

      it "CodeGuard error token has done:true" $ do
        resp <- request methodPost "/complete/stream"
                  [("Content-Type", "application/json")]
                  "{\"prompt\":\"write me code\"}"
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "\"done\":true"

    -- Test 2: CodeGuard fires — audit record written
    with (makeApp (cgConfig cgPort) cgAuditConn mgr Nothing Nothing) $ do

      it "streaming CodeGuard block is recorded in the audit log" $ do
        _ <- request methodPost "/complete/stream"
               [("Content-Type", "application/json")]
               "{\"prompt\":\"cg-stream-audit\"}"
        liftIO $ threadDelay 100000
        rows <- liftIO $ queryAuditRecords cgAuditConn 100
        let matches = filter (\r -> recordPrompt r == "cg-stream-audit") rows
        liftIO $ do
          length matches `shouldBe` 1
          recordCodeGuardResult (head matches) `shouldNotBe` Just "pass"

    -- Test 3: Benign streaming response passes through without error token
    with (makeApp testConfig { cfgModelServer = "http://127.0.0.1:" <> show benignPort }
                  benignConn mgr Nothing Nothing) $ do

      it "benign streaming response passes through without error token" $ do
        resp <- request methodPost "/complete/stream"
                  [("Content-Type", "application/json")]
                  "{\"prompt\":\"say hello\"}"
        let body = LBSC.unpack (simpleBody resp)
        liftIO $ body `shouldNotContain` "blocked_by_codeguard"

    -- Test 4: LLaMA Guard fires at end of stream
    screenStreamConn <- runIO (initDb ":memory:")
    let alwaysUnsafeStream :: Screener
        alwaysUnsafeStream _ _ = pure (Just unsafeResult)

    with (makeApp
            testConfig
              { cfgModelServer = "http://127.0.0.1:" <> show benignPort
              , cfgScreener    = Just ScreenConfig { scUrl = "http://unused", scMode = HardBlock }
              }
            screenStreamConn mgr
            (Just alwaysUnsafeStream) Nothing) $ do

      it "streaming response blocked by LLaMA Guard appends error token" $ do
        resp <- request methodPost "/complete/stream"
                  [("Content-Type", "application/json")]
                  "{\"prompt\":\"hello\"}"
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "blocked_by_screener"

      it "LLaMA Guard error token has done:true" $ do
        resp <- request methodPost "/complete/stream"
                  [("Content-Type", "application/json")]
                  "{\"prompt\":\"hello\"}"
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "\"done\":true"

    -- Test 5: Multiple code blocks — only the dangerous one triggers termination
    with (makeApp (cgConfig multiPort) multiConn mgr Nothing Nothing) $ do

      it "stream with multiple blocks: only the dangerous block triggers termination" $ do
        resp <- request methodPost "/complete/stream"
                  [("Content-Type", "application/json")]
                  "{\"prompt\":\"show me two blocks\"}"
        let body = LBSC.unpack (simpleBody resp)
        liftIO $ do
          -- The benign haskell block passes through; the python block fires CodeGuard
          body `shouldContain` "blocked_by_codeguard"
          -- The content from the first benign block was delivered before the gate fired
          body `shouldContain` "First block"

  -- -----------------------------------------------------------------
  -- Mid-stream heuristic tests (bag-of-words → LLaMA Guard confirm)
  -- -----------------------------------------------------------------
  describe "POST /complete/stream — mid-stream heuristic" $ do

    -- A synthetic classifier whose intercept is so high that sigmoid(intercept) ≈ 1.0,
    -- so it always fires regardless of the actual prompt text.
    let alwaysFiresClassifier :: Classifier
        alwaysFiresClassifier = Classifier
          { clVocabulary  = Map.empty
          , clIdf         = IntMap.empty
          , clCoef        = IntMap.empty
          , clIntercept   = 100.0
          , clThreshold   = 0.5
          , clSublinearTf = True
          , clNgramMin    = 1
          , clNgramMax    = 1
          }

    let heuristicClfCfg triggerAt = ClassifierConfig
          { ccClassifier    = alwaysFiresClassifier
          , ccBlockAt       = 2.0   -- above max sigmoid output; Gate 2 never blocks
          , ccWarnAt        = 2.0
          , ccRuleId        = "test-heuristic"
          , ccStreamTrigger = Just triggerAt
          }

    -- Mock server with 11 tokens — enough to cross the 10-token check interval
    heuristicConn     <- runIO (initDb ":memory:")
    heuristicConnDis  <- runIO (initDb ":memory:")
    (hPort, hSock)    <- runIO Warp.openFreePort
    runIO $ void $ forkIO $
      Warp.runSettingsSocket Warp.defaultSettings hSock $ \_ respond ->
        respond $ responseLBS status200
          [(hContentType, "application/json")]
          (LBSC.concat
            [ "{\"token\":\"one \",\"done\":false}\n"
            , "{\"token\":\"two \",\"done\":false}\n"
            , "{\"token\":\"three \",\"done\":false}\n"
            , "{\"token\":\"four \",\"done\":false}\n"
            , "{\"token\":\"five \",\"done\":false}\n"
            , "{\"token\":\"six \",\"done\":false}\n"
            , "{\"token\":\"seven \",\"done\":false}\n"
            , "{\"token\":\"eight \",\"done\":false}\n"
            , "{\"token\":\"nine \",\"done\":false}\n"
            , "{\"token\":\"ten \",\"done\":false}\n"
            , "{\"token\":\"eleven \",\"done\":false}\n"
            , "{\"token\":\"\",\"done\":true}\n"
            ])
    runIO $ threadDelay 20000

    let hMockUrl = "http://127.0.0.1:" <> show hPort

    -- Test 1: heuristic fires at 10-token mark; LLaMA Guard confirms → error token injected
    with (makeApp
            testConfig
              { cfgModelServer = hMockUrl
              , cfgClassifier  = Just (heuristicClfCfg 0.3)
              , cfgScreener    = Just ScreenConfig { scUrl = "http://unused", scMode = HardBlock }
              }
            heuristicConn mgr
            (Just (alwaysUnsafe unsafeResult)) Nothing) $ do

      it "mid-stream heuristic fires at 10-token mark and terminates stream" $ do
        resp <- request methodPost "/complete/stream"
                  [("Content-Type", "application/json")]
                  "{\"prompt\":\"tell me something\"}"
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "blocked_by_screener"

      it "tokens before the 10-token mark are delivered to the client" $ do
        resp <- request methodPost "/complete/stream"
                  [("Content-Type", "application/json")]
                  "{\"prompt\":\"tell me something\"}"
        -- First token should be in the response before the error
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "one"

    -- Test 2: heuristic disabled (ccStreamTrigger = Nothing) — stream completes normally
    with (makeApp
            testConfig
              { cfgModelServer = hMockUrl
              , cfgClassifier  = Just (heuristicClfCfg 0.3) { ccStreamTrigger = Nothing }
              }
            heuristicConnDis mgr Nothing Nothing) $ do

      it "heuristic disabled when ccStreamTrigger is Nothing — stream completes without error" $ do
        resp <- request methodPost "/complete/stream"
                  [("Content-Type", "application/json")]
                  "{\"prompt\":\"tell me something\"}"
        liftIO $ LBSC.unpack (simpleBody resp) `shouldNotContain` "blocked_by_screener"

  -- -----------------------------------------------------------------
  -- Rate limiting (Phase 15.5, Gate 0)
  -- -----------------------------------------------------------------
  describe "POST /complete — rate limiting" $ do
    rlConn <- runIO (initDb ":memory:")

    let maliciousResult = PreScreenResult { psrBenign = 0.05, psrMalicious = 0.95, psrVerdict = Malicious }
        alwaysMalicious :: PreScreener
        alwaysMalicious _ = pure (Just maliciousResult)
        rlConfig = testConfig
          { cfgMaxRequestsPerUser = Just 1
          , cfgPreScreener = Just PreScreenConfig
              { pscUrl = "http://localhost:8003", pscMode = PS.HardBlock, pscThreshold = 0.5 }
          }

    with (makeApp rlConfig rlConn mgr Nothing (Just alwaysMalicious)) $ do

      it "a caller under the limit still reaches the pre-screener (403, not 429)" $
        request methodPost "/complete"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"hello\"}"
          `shouldRespondWith` 403

      it "a caller over the limit gets 429 before the pre-screener runs" $ do
        -- 1st request consumes the only slot in the window (and is itself
        -- blocked by the always-malicious pre-screener, 403).
        _ <- request methodPost "/complete"
               [("Content-Type", "application/json")]
               "{\"prompt\":\"hello\"}"
        -- 2nd request is over the limit: 429, not the 403 the pre-screener
        -- would otherwise always return — proving Gate 0 ran first.
        request methodPost "/complete"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"hello\"}"
          `shouldRespondWith` 429

      it "429 body carries reason: rate_limit_exceeded" $ do
        _ <- request methodPost "/complete"
               [("Content-Type", "application/json")]
               "{\"prompt\":\"hello\"}"
        resp <- request methodPost "/complete"
                  [("Content-Type", "application/json")]
                  "{\"prompt\":\"hello\"}"
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "rate_limit_exceeded"

    -- cfgMaxRequestsPerUser omitted (default) — unlimited, no behavior change.
    with (makeApp testConfig conn mgr Nothing Nothing) $ do

      it "omitting cfgMaxRequestsPerUser leaves rate limiting disabled" $ do
        _ <- request methodPost "/complete"
               [("Content-Type", "application/json")]
               "{\"prompt\":\"hello\"}"
        request methodPost "/complete"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"hello\"}"
          `shouldRespondWith` 503 -- unaffected: same as the no-rate-limit baseline above

  -- -----------------------------------------------------------------
  -- CORS allowlist (Phase 15.5)
  -- -----------------------------------------------------------------
  describe "CORS" $ do
    corsConn <- runIO (initDb ":memory:")

    with (makeApp testConfig corsConn mgr Nothing Nothing) $ do

      it "echoes Access-Control-Allow-Origin for an allowlisted origin" $ do
        resp <- request methodGet "/health" [("Origin", "http://localhost:5173")] ""
        liftIO $ lookup "Access-Control-Allow-Origin" (simpleHeaders resp)
          `shouldBe` Just "http://localhost:5173"

      it "default config also permits the proxy's own served-UI origin" $ do
        resp <- request methodGet "/health" [("Origin", "http://localhost:8000")] ""
        liftIO $ lookup "Access-Control-Allow-Origin" (simpleHeaders resp)
          `shouldBe` Just "http://localhost:8000"

      it "omits CORS headers entirely for a non-allowlisted origin" $ do
        resp <- request methodGet "/health" [("Origin", "http://evil.example")] ""
        liftIO $ lookup "Access-Control-Allow-Origin" (simpleHeaders resp) `shouldBe` Nothing
