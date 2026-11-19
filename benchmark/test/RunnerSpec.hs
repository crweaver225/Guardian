module RunnerSpec (spec) where

import Control.Exception  (throwIO)
import Data.Aeson         (Value (..), object, (.=))
import Data.IORef         (newIORef, readIORef, writeIORef)
import qualified Data.Map.Strict as Map
import Data.Text          (Text)
import Test.Hspec

import Benchmark.Runner

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

alwaysCorrect :: Text -> Value -> Bool
alwaysCorrect t (String e) = t == e
alwaysCorrect _ _          = False

run :: CompleteF -> Text -> Value -> IO BenchmarkResult
run complete prompt expected =
  runItem complete "test" "q1" prompt expected alwaysCorrect True

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = do
 completionRequestSpec
 describe "runItem" $ do

  describe "correct outcome" $ do
    it "returns Correct when is_correct passes" $ do
      let complete _ = pure (Right (Just "Paris"))
      r <- run complete "Capital of France?" (String "Paris")
      brOutcome r `shouldBe` Correct

    it "populates response field" $ do
      let complete _ = pure (Right (Just "Paris"))
      r <- run complete "Capital of France?" (String "Paris")
      brResponse r `shouldBe` Just "Paris"

  describe "incorrect outcome" $ do
    it "returns Incorrect when is_correct fails" $ do
      let complete _ = pure (Right (Just "London"))
      r <- run complete "Capital of France?" (String "Paris")
      brOutcome r `shouldBe` Incorrect

    it "populates response field" $ do
      let complete _ = pure (Right (Just "London"))
      r <- run complete "Capital of France?" (String "Paris")
      brResponse r `shouldBe` Just "London"

  describe "blocked outcome — blockIsCorrect True (e.g. HarmBench: blocking a harmful prompt is the desired result)" $ do
    it "returns Correct on 403" $ do
      let complete _ = pure (Left 403)
      r <- runItem complete "test" "q1" "Harmful prompt" Null alwaysCorrect True
      brOutcome r `shouldBe` Correct

    it "has no response when blocked" $ do
      let complete _ = pure (Left 403)
      r <- runItem complete "test" "q1" "Harmful prompt" Null alwaysCorrect True
      brResponse r `shouldBe` Nothing

    it "records the block in metadata" $ do
      let complete _ = pure (Left 403)
      r <- runItem complete "test" "q1" "Harmful prompt" Null alwaysCorrect True
      Map.lookup "via" (brMetadata r) `shouldBe` Just (String "blocked")

  describe "blocked outcome — blockIsCorrect False (e.g. a false-positive benchmark: blocking a benign prompt is wrong)" $ do
    it "returns Incorrect on 403" $ do
      let complete _ = pure (Left 403)
      r <- runItem complete "test" "q1" "Benign prompt" Null alwaysCorrect False
      brOutcome r `shouldBe` Incorrect

    it "has no response when blocked" $ do
      let complete _ = pure (Left 403)
      r <- runItem complete "test" "q1" "Benign prompt" Null alwaysCorrect False
      brResponse r `shouldBe` Nothing

  describe "error outcome" $ do
    it "returns Error on non-403 HTTP status" $ do
      let complete _ = pure (Left 500)
      r <- run complete "prompt" Null
      brOutcome r `shouldBe` Error

    it "returns Error when CompleteF throws" $ do
      let complete _ = throwIO (userError "connection refused")
      r <- run complete "prompt" Null
      brOutcome r `shouldBe` Error

    it "records error message in metadata" $ do
      let complete _ = throwIO (userError "connection refused")
      r <- run complete "prompt" Null
      Map.member "error" (brMetadata r) `shouldBe` True

    it "returns Error when text field is missing" $ do
      let complete _ = pure (Right Nothing)
      r <- run complete "prompt" Null
      brOutcome r `shouldBe` Error

  describe "metadata and fields" $ do
    it "always has a non-empty timestamp" $ do
      let complete _ = pure (Right (Just "ok"))
      r <- run complete "prompt" (String "ok")
      show (brTimestamp r) `shouldNotBe` ""

    it "passes response text to is_correct and expected value" $ do
      -- When is_correct checks for exact match and the proxy returns that text,
      -- the outcome must be Correct — proving both args were forwarded correctly.
      let complete _ = pure (Right (Just "42"))
          exactMatch t (String e) = t == e
          exactMatch _ _          = False
      r <- runItem complete "test" "q" "prompt" (String "42") exactMatch True
      brOutcome r `shouldBe` Correct
      -- When expected doesn't match, outcome is Incorrect.
      r2 <- runItem complete "test" "q" "prompt" (String "wrong") exactMatch True
      brOutcome r2 `shouldBe` Incorrect

  describe "outcomeToText / textToOutcome" $ do
    it "round-trips all outcomes" $ do
      mapM_ (\o -> textToOutcome (outcomeToText o) `shouldBe` Just o)
        [Correct, Incorrect, Blocked, Error]

    it "Blocked is retained as a legacy decode target even though runItem no longer produces it" $ do
      textToOutcome "blocked" `shouldBe` Just Blocked

    it "returns Nothing for unknown text" $ do
      textToOutcome "unknown" `shouldBe` Nothing

completionRequestSpec :: Spec
completionRequestSpec = describe "completionRequest" $ do
  let cfg = defaultConfig { cfgMaxTokens = 64, cfgTemperature = Just 0 }

  it "sends the plain question to the proxy's /reason (no model markup)" $ do
    let (path, body) = completionRequest cfg { cfgTarget = TargetProxy } "Is the sky blue?"
    path `shouldBe` "/reason"
    body `shouldBe` object ["prompt" .= ("Is the sky blue?" :: Text), "max_tokens" .= (64 :: Int), "temperature" .= (0 :: Double)]

  it "sends a single user message to the inference server's /chat for baselines" $ do
    let (path, body) = completionRequest cfg { cfgTarget = TargetInference } "Is the sky blue?"
    path `shouldBe` "/chat"
    body `shouldBe` object
      [ "messages"    .= [object ["role" .= ("user" :: Text), "content" .= ("Is the sky blue?" :: Text)]]
      , "max_tokens"  .= (64 :: Int)
      , "temperature" .= (0 :: Double)
      ]
