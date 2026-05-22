module ConfigSpec (spec) where

import System.Environment (setEnv, unsetEnv)
import Test.Hspec

import InferenceServer.Config

-- | Clear all config env vars before each test so defaults are predictable.
clearEnv :: IO ()
clearEnv = mapM_ unsetEnv ["INFERENCE_PORT", "MODEL_PATH", "N_CTX"]

spec :: Spec
spec = describe "InferenceServer.Config" $
  before_ clearEnv $ do

    it "defaults port to 8001" $ do
      cfg <- loadConfig
      cfgPort cfg `shouldBe` 8001

    it "defaults model path to empty string" $ do
      cfg <- loadConfig
      cfgModelPath cfg `shouldBe` ""

    it "defaults n_ctx to 2048" $ do
      cfg <- loadConfig
      cfgNCtx cfg `shouldBe` 2048

    it "reads INFERENCE_PORT from the environment" $ do
      setEnv "INFERENCE_PORT" "9001"
      cfg <- loadConfig
      cfgPort cfg `shouldBe` 9001

    it "reads MODEL_PATH from the environment" $ do
      setEnv "MODEL_PATH" "/models/phi3.gguf"
      cfg <- loadConfig
      cfgModelPath cfg `shouldBe` "/models/phi3.gguf"

    it "reads N_CTX from the environment" $ do
      setEnv "N_CTX" "4096"
      cfg <- loadConfig
      cfgNCtx cfg `shouldBe` 4096

    it "ignores a non-numeric INFERENCE_PORT and falls back to default" $ do
      setEnv "INFERENCE_PORT" "not-a-number"
      cfg <- loadConfig
      cfgPort cfg `shouldBe` 8001
