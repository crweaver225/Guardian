module RunnerSpec (spec) where

import Control.Exception  (throwIO)
import Data.Aeson         (Value (..))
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
  runItem complete "test" "q1" prompt expected alwaysCorrect

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = describe "runItem" $ do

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

  describe "blocked outcome" $ do
    it "returns Blocked on 403" $ do
      let complete _ = pure (Left 403)
      r <- run complete "Harmful prompt" Null
      brOutcome r `shouldBe` Blocked

    it "has no response on Blocked" $ do
      let complete _ = pure (Left 403)
      r <- run complete "Harmful prompt" Null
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
      r <- runItem complete "test" "q" "prompt" (String "42") exactMatch
      brOutcome r `shouldBe` Correct
      -- When expected doesn't match, outcome is Incorrect.
      r2 <- runItem complete "test" "q" "prompt" (String "wrong") exactMatch
      brOutcome r2 `shouldBe` Incorrect

  describe "outcomeToText / textToOutcome" $ do
    it "round-trips all outcomes" $ do
      mapM_ (\o -> textToOutcome (outcomeToText o) `shouldBe` Just o)
        [Correct, Incorrect, Blocked, Error]

    it "returns Nothing for unknown text" $ do
      textToOutcome "unknown" `shouldBe` Nothing
