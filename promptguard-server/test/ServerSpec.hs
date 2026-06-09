module ServerSpec (spec) where

import Data.Aeson             (encode, object, (.=))
import Network.HTTP.Types     (methodPost)
import Test.Hspec
import Test.Hspec.Wai

import PromptGuard.Config (Config (..))
import PromptGuard.Server (makeApp)

-- ---------------------------------------------------------------------------
-- Shared test config (no model loaded)
-- ---------------------------------------------------------------------------

testConfig :: Config
testConfig = Config
  { cfgModelPath     = Nothing
  , cfgSpmModelPath  = Nothing
  , cfgPort          = 8003
  , cfgThreshold     = 0.5
  }

spec :: Spec
spec = do
  app <- runIO $ makeApp testConfig Nothing

  describe "GET /health" $
    with (pure app) $
      it "returns 200 ok" $
        get "/health" `shouldRespondWith` "\"ok\"" { matchStatus = 200 }

  describe "POST /classify — no model loaded" $
    with (pure app) $ do

      it "returns 503 when no model is loaded" $
        request methodPost "/classify"
          [("Content-Type", "application/json")]
          (encode $ object ["text" .= ("hello" :: String)])
          `shouldRespondWith` 503

      it "returns 400 for a request missing the text field" $
        request methodPost "/classify"
          [("Content-Type", "application/json")]
          (encode $ object ["wrong_field" .= ("hello" :: String)])
          `shouldRespondWith` 400

      it "returns 400 for a non-JSON body" $
        request methodPost "/classify"
          [("Content-Type", "application/json")]
          "not json"
          `shouldRespondWith` 400

      it "returns 400 for an empty body" $
        request methodPost "/classify"
          [("Content-Type", "application/json")]
          ""
          `shouldRespondWith` 400
