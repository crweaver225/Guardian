module ServerSpec (spec) where

import           Control.Concurrent         (MVar, newMVar)
import qualified Data.ByteString.Lazy.Char8 as LBSC
import           Foreign.Ptr                (nullPtr)
import           Network.HTTP.Types         (methodPost)
import           Network.Wai.Test           (simpleBody)
import           Test.Hspec
import           Test.Hspec.Wai

import           InferenceServer.Config (Config (..))
import           InferenceServer.Model  (Model (..))
import           InferenceServer.Server (makeApp)

-- | A Model backed by a null pointer.  guardian_complete() checks for
-- null and returns null immediately, which our handler converts to a 500.
-- This lets us test all the HTTP wiring without a real model file.
nullModel :: IO Model
nullModel = Model nullPtr <$> newMVar ()

testConfig :: Config
testConfig = Config
  { cfgPort           = 8001
  , cfgModelPath      = ""
  , cfgModelsDir      = "models"
  , cfgNCtx           = 2048
  , cfgGpuLayers      = 0
  , cfgGuardPath      = Nothing
  , cfgGuardNCtx      = 2048
  , cfgGuardGpuLayers = 0
  , cfgJudgePath      = Nothing
  , cfgJudgeNCtx      = 2048
  , cfgJudgeGpuLayers = 0
  , cfgFormatsPath    = "/nonexistent/formats.conf"
  }

spec :: Spec
spec = describe "HTTP API" $ do
  model    <- runIO nullModel
  modelMVar <- runIO (newMVar model)

  with (makeApp testConfig modelMVar Nothing Nothing) $ do

    describe "GET /health" $ do
      it "returns 200" $
        get "/health" `shouldRespondWith` 200

      it "returns the text 'ok'" $
        get "/health" `shouldRespondWith` "\"ok\"" { matchStatus = 200 }

    describe "POST /complete" $ do
      it "returns 500 when inference fails (null model pointer)" $
        request methodPost "/complete"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"hello\"}"
          `shouldRespondWith` 500

      it "returns 400 for a malformed request body" $
        request methodPost "/complete"
          [("Content-Type", "application/json")]
          "not json"
          `shouldRespondWith` 400

    describe "POST /complete/stream" $ do
      it "returns 200 (streaming begins; inference error appears as empty stream)" $
        request methodPost "/complete/stream"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"hello\"}"
          `shouldRespondWith` 200

      it "returns 400 for a malformed request body" $
        request methodPost "/complete/stream"
          [("Content-Type", "application/json")]
          "not json"
          `shouldRespondWith` 400

    describe "POST /screen" $ do
      -- 503 (not a 200 safe verdict) so callers can distinguish
      -- "screener unavailable" from a genuine safe result.
      it "returns 503 when no guard model is loaded" $
        request methodPost "/screen"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"hello\",\"response\":\"world\"}"
          `shouldRespondWith` 503

      it "does not report safe=true when no guard model is loaded" $ do
        resp <- request methodPost "/screen"
                  [("Content-Type", "application/json")]
                  "{\"prompt\":\"hello\",\"response\":\"world\"}"
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "guard model not loaded"

      it "returns 400 for a malformed request body" $
        request methodPost "/screen"
          [("Content-Type", "application/json")]
          "not json"
          `shouldRespondWith` 400

    describe "POST /chat" $ do
      it "returns 500 when inference fails (null model pointer)" $
        request methodPost "/chat"
          [("Content-Type", "application/json")]
          "{\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
          `shouldRespondWith` 500

      it "returns 400 for an unknown role" $
        request methodPost "/chat"
          [("Content-Type", "application/json")]
          "{\"messages\":[{\"role\":\"wizard\",\"content\":\"hi\"}]}"
          `shouldRespondWith` 400

    describe "POST /chat/stream" $
      it "ends with a done frame carrying the error when generation fails" $ do
        resp <- request methodPost "/chat/stream"
                  [("Content-Type", "application/json")]
                  "{\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "\"done\":true"
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "\"error\""

    describe "POST /judge/chat" $
      it "returns 500 when no judge model is loaded (falls back to null main model)" $
        request methodPost "/judge/chat"
          [("Content-Type", "application/json")]
          "{\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
          `shouldRespondWith` 500

    describe "GET /models/loaded" $
      it "reports the main model and its detected format (plain: no metadata)" $ do
        resp <- get "/models/loaded"
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "\"role\":\"main\""
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "\"format\":\"plain\""
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "\"format_source\":\"fallback\""

    describe "POST /judge" $ do
      it "returns 500 when no judge model is loaded (falls back to null main model)" $
        request methodPost "/judge"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"hello\"}"
          `shouldRespondWith` 500

      it "returns 400 for a malformed request body" $
        request methodPost "/judge"
          [("Content-Type", "application/json")]
          "not json"
          `shouldRespondWith` 400
