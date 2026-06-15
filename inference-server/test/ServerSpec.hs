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
      it "returns 200 with safe=true when no guard model is loaded" $
        request methodPost "/screen"
          [("Content-Type", "application/json")]
          "{\"prompt\":\"hello\",\"response\":\"world\"}"
          `shouldRespondWith` 200

      it "returns safe=true body when no guard model is loaded" $ do
        resp <- request methodPost "/screen"
                  [("Content-Type", "application/json")]
                  "{\"prompt\":\"hello\",\"response\":\"world\"}"
        liftIO $ LBSC.unpack (simpleBody resp) `shouldContain` "\"safe\":true"

      it "returns 400 for a malformed request body" $
        request methodPost "/screen"
          [("Content-Type", "application/json")]
          "not json"
          `shouldRespondWith` 400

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
