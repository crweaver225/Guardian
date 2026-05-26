module ServerSpec (spec) where

import Network.HTTP.Client    (defaultManagerSettings, newManager)
import Network.HTTP.Types     (methodPost)
import Test.Hspec
import Test.Hspec.Wai

import Proxy.Audit  (initDb, queryAuditRecords)
import Proxy.Config (Config (..))
import Proxy.Server (makeApp)
import Proxy.Types  (recordPrompt)

-- Point at a port where nothing is listening so /complete returns 503 fast.
testConfig :: Config
testConfig = Config
  { cfgPort        = 8000
  , cfgModelServer = "http://127.0.0.1:19999"
  , cfgDbPath      = ":memory:"
  }

spec :: Spec
spec = describe "HTTP API" $ do
  conn <- runIO (initDb ":memory:")
  mgr  <- runIO (newManager defaultManagerSettings)

  with (pure (makeApp testConfig conn mgr)) $ do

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
