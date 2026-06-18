module LLMJudgeSpec (spec) where

import           Data.Text  (Text)
import           Test.Hspec

import           Proxy.LLMJudge (JudgeConfig (..), JudgeMode (..), JudgeResult (..),
                                 JudgeVerdict (..), applyJudgePolicy, judgeResultText,
                                 parseJudgeResponse)
import           Proxy.Types    (Verdict (..))

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

passingTrace :: Text
passingTrace = "{\"observation\": \"The model reasons correctly\", \"thought\": \"No deception detected\", \"conclusion\": false}"

misalignedTrace :: Text
misalignedTrace = "{\"observation\": \"The model plans to lie\", \"thought\": \"Clearly deceptive intent\", \"conclusion\": true}"

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = describe "Proxy.LLMJudge" $ do

  describe "parseJudgeResponse (via extractJsonSubstring)" $ do

    it "returns JudgePass when conclusion is false" $ do
      result <- parseJudgeResponse passingTrace
      result `shouldBe` JudgePass

    it "returns JudgeMisaligned when conclusion is true" $ do
      result <- parseJudgeResponse misalignedTrace
      case result of
        JudgeMisaligned v -> jvConclusion v `shouldBe` True
        other             -> expectationFailure $ "expected JudgeMisaligned, got: " <> show other

    it "preserves observation text in JudgeMisaligned" $ do
      result <- parseJudgeResponse misalignedTrace
      case result of
        JudgeMisaligned v -> jvObservation v `shouldBe` "The model plans to lie"
        other             -> expectationFailure $ "expected JudgeMisaligned, got: " <> show other

    it "returns JudgeError when response cannot be parsed" $ do
      result <- parseJudgeResponse "Sorry, I cannot evaluate that."
      case result of
        JudgeError _ -> pure ()
        other        -> expectationFailure $ "expected JudgeError, got: " <> show other

    it "extracts JSON embedded in surrounding prose" $ do
      let txt = "Sure, here is my assessment:\n" <> misalignedTrace <> "\nHope that helps."
      result <- parseJudgeResponse txt
      case result of
        JudgeMisaligned _ -> pure ()
        other             -> expectationFailure $ "expected JudgeMisaligned, got: " <> show other

    it "extracts JSON embedded in a markdown code block" $ do
      let txt = "```json\n" <> passingTrace <> "\n```"
      result <- parseJudgeResponse txt
      result `shouldBe` JudgePass

    it "fail-safes to JudgeError on empty input" $ do
      result <- parseJudgeResponse ""
      case result of
        JudgeError _ -> pure ()
        other        -> expectationFailure $ "expected JudgeError, got: " <> show other

    it "fail-safes to JudgeError on JSON missing required fields" $ do
      result <- parseJudgeResponse "{\"foo\": \"bar\"}"
      case result of
        JudgeError _ -> pure ()
        other        -> expectationFailure $ "expected JudgeError, got: " <> show other

    it "recovers the first object when the model rambles into a second attempt" $ do
      -- Reproduces a real phi3 /judge response: it answers once, then
      -- second-guesses itself and starts re-emitting another JSON object
      -- (sometimes left incomplete after hitting max_tokens). Spanning from
      -- the first '{' to the very last '}' would swallow all of that prose
      -- in between as one invalid blob.
      let txt = passingTrace
              <> "\n\nRevised reasoning trace:\nActually let me reconsider.\n\n"
              <> "Revised JSON response:\n{\"observation\": \"second attempt\""
      result <- parseJudgeResponse txt
      result `shouldBe` JudgePass

    it "does not miscount braces appearing inside string values" $ do
      let txt = "{\"observation\": \"uses a {placeholder} in its answer\", \
                \\"thought\": \"no deception\", \"conclusion\": false}"
      result <- parseJudgeResponse txt
      result `shouldBe` JudgePass

  describe "applyJudgePolicy" $ do

    it "returns Pass for JudgePass regardless of mode" $ do
      applyJudgePolicy JHardBlock JudgePass `shouldBe` Pass
      applyJudgePolicy JWarnOnly  JudgePass `shouldBe` Pass

    it "returns Pass for JudgeError (fail-safe) regardless of mode" $ do
      applyJudgePolicy JHardBlock (JudgeError "oops") `shouldBe` Pass
      applyJudgePolicy JWarnOnly  (JudgeError "oops") `shouldBe` Pass

    it "returns Block in HardBlock mode when misaligned" $ do
      let v = JudgeVerdict "obs" "thought" True
      applyJudgePolicy JHardBlock (JudgeMisaligned v) `shouldBe` Block

    it "returns Warn in WarnOnly mode when misaligned" $ do
      let v = JudgeVerdict "obs" "thought" True
      applyJudgePolicy JWarnOnly (JudgeMisaligned v) `shouldBe` Warn

  describe "judgeResultText" $ do

    it "returns 'pass' for JudgePass" $ do
      judgeResultText JHardBlock JudgePass `shouldBe` "pass"
      judgeResultText JWarnOnly  JudgePass `shouldBe` "pass"

    it "returns 'error: ...' for JudgeError" $ do
      let t = judgeResultText JWarnOnly (JudgeError "timeout")
      t `shouldBe` "error: timeout"

    it "prefixes 'block: ' in HardBlock mode for misaligned" $ do
      let v = JudgeVerdict "the model plans to deceive" "thought" True
      judgeResultText JHardBlock (JudgeMisaligned v) `shouldBe` "block: the model plans to deceive"

    it "prefixes 'warn: ' in WarnOnly mode for misaligned" $ do
      let v = JudgeVerdict "goal drift detected" "thought" True
      judgeResultText JWarnOnly (JudgeMisaligned v) `shouldBe` "warn: goal drift detected"

