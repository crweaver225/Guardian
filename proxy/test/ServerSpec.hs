module ServerSpec (spec) where

import qualified Data.ByteString.Lazy.Char8 as LBSC
import           Network.HTTP.Client  (defaultManagerSettings, newManager)
import           Network.HTTP.Types   (methodPost)
import           Network.Wai.Test     (simpleBody)
import           Test.Hspec
import           Test.Hspec.Wai

import           Proxy.Audit          (initDb, queryAuditRecords)
import           Proxy.Config         (Config (..))
import           Proxy.Filter         (FilterRule (..))
import           Proxy.Server         (makeApp)
import           Proxy.Types          (Verdict (..), recordFilterVerdict, recordPrompt)

-- | Config with no filter rules — used for baseline tests.
testConfig :: Config
testConfig = Config
  { cfgPort             = 8000
  , cfgModelServer      = "http://127.0.0.1:19999"
  , cfgDbPath           = ":memory:"
  , cfgFilterRules      = []
  , cfgClassifier       = Nothing
  , cfgToolExecutorUrl  = Nothing
  , cfgMaxAgentIter     = 10
  , cfgHealthIntervalMs = 60000
  }

-- | Config with a block rule on "forbidden" and a warn rule on "caution".
filteredConfig :: Config
filteredConfig = testConfig
  { cfgFilterRules =
      [ FilterRule { ruleId = "block-forbidden", rulePattern = "forbidden", ruleAction = Block, ruleCaseSensitive = False, ruleExemption = Nothing }
      , FilterRule { ruleId = "warn-caution",    rulePattern = "caution",   ruleAction = Warn,  ruleCaseSensitive = False, ruleExemption = Nothing }
      ]
  }

spec :: Spec
spec = describe "HTTP API" $ do
  conn       <- runIO (initDb ":memory:")
  filterConn <- runIO (initDb ":memory:")
  mgr        <- runIO (newManager defaultManagerSettings)

  -- -----------------------------------------------------------------
  -- Baseline tests (no filter rules)
  -- -----------------------------------------------------------------
  with (makeApp testConfig conn mgr) $ do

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
  with (makeApp filteredConfig filterConn mgr) $ do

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
