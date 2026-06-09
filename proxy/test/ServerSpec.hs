module ServerSpec (spec) where

import           Control.Concurrent               (forkIO, threadDelay)
import           Control.Monad                    (void)
import qualified Data.ByteString.Lazy.Char8       as LBSC
import           Network.HTTP.Client              (defaultManagerSettings, newManager)
import           Network.HTTP.Types               (hContentType, methodPost, status200)
import           Network.Wai                      (responseLBS)
import qualified Network.Wai.Handler.Warp         as Warp
import           Network.Wai.Test                 (simpleBody)
import           Test.Hspec
import           Test.Hspec.Wai

import           Proxy.Audit                      (initDb, queryAuditRecords)
import           Proxy.Config                     (Config (..))
import           Proxy.Filter                     (FilterRule (..))
import qualified Proxy.PreScreen                  as PS
import           Proxy.PreScreen                  (PreScreenConfig (..), PreScreenResult (..),
                                                   PreScreenVerdict (..), PreScreener)
import           Proxy.Screen                     (ScreenConfig (..), ScreenMode (..), Screener)
import           Proxy.Server                     (makeApp)
import           Proxy.Types                      (ScreeningResult (..), Verdict (..),
                                                   recordFilterVerdict, recordPreScreenVerdict,
                                                   recordPrompt, recordScreeningResult)

-- ---------------------------------------------------------------------------
-- Configs
-- ---------------------------------------------------------------------------

testConfig :: Config
testConfig = Config
  { cfgPort             = 8000
  , cfgModelServer      = "http://127.0.0.1:19999"
  , cfgDbPath           = ":memory:"
  , cfgConfigPath       = "config.yaml"
  , cfgFilterRules      = []
  , cfgClassifier       = Nothing
  , cfgToolExecutorUrl  = Nothing
  , cfgMaxAgentIter     = 10
  , cfgHealthIntervalMs = 60000
  , cfgScreener         = Nothing
  , cfgPreScreener      = Nothing
  , cfgCodeGuard        = Nothing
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
