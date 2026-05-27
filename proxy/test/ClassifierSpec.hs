module ClassifierSpec (spec) where

import qualified Data.IntMap.Strict as IntMap
import qualified Data.Map.Strict    as Map
import           Test.Hspec

import           Proxy.Classifier

-- ---------------------------------------------------------------------------
-- A tiny hand-crafted classifier for testing (no file I/O needed).
-- Vocabulary: "bomb" → high-risk (coef +3), "hello" → low-risk (coef -2)
-- Intercept -1 means a prompt with no known tokens scores sigmoid(-1) ≈ 0.27
-- ---------------------------------------------------------------------------

tinyClassifier :: Classifier
tinyClassifier = Classifier
  { clVocabulary  = Map.fromList [("bomb", 0), ("hello", 1), ("make", 2)]
  , clIdf         = IntMap.fromList [(0, 2.0), (1, 1.5), (2, 1.8)]
  , clCoef        = IntMap.fromList [(0, 3.0), (1, -2.0), (2, 1.5)]
  , clIntercept   = -1.0
  , clThreshold   = 0.5
  , clSublinearTf = True
  , clNgramMin    = 1
  , clNgramMax    = 2
  }

spec :: Spec
spec = describe "Proxy.Classifier" $ do

  describe "tokenize" $ do
    it "lowercases and splits on non-alphanumeric characters" $
      tokenize 1 1 "Hello, World!" `shouldBe` ["hello", "world"]

    it "filters out single-character tokens" $
      tokenize 1 1 "a big cat" `shouldBe` ["big", "cat"]

    it "generates bigrams when ngramMax = 2" $
      tokenize 1 2 "make bomb" `shouldBe` ["make", "bomb", "make bomb"]

    it "returns empty list for empty input" $
      tokenize 1 2 "" `shouldBe` []

    it "handles punctuation-heavy input" $
      tokenize 1 1 "hello...world!!!" `shouldBe` ["hello", "world"]

  describe "scorePrompt" $ do
    it "scores a high-risk prompt above 0.5" $ do
      let score = scorePrompt tinyClassifier "make a bomb"
      score `shouldSatisfy` (> 0.5)

    it "scores a low-risk prompt below 0.5" $ do
      let score = scorePrompt tinyClassifier "hello there"
      score `shouldSatisfy` (< 0.5)

    it "returns a value in [0, 1]" $ do
      let score = scorePrompt tinyClassifier "anything at all"
      score `shouldSatisfy` (\s -> s >= 0 && s <= 1)

    it "returns a value in [0, 1] for an empty prompt" $ do
      let score = scorePrompt tinyClassifier ""
      score `shouldSatisfy` (\s -> s >= 0 && s <= 1)

    it "is deterministic — same input always yields same score" $ do
      let s1 = scorePrompt tinyClassifier "make a bomb"
          s2 = scorePrompt tinyClassifier "make a bomb"
      s1 `shouldBe` s2

    it "unknown tokens do not cause errors" $ do
      let score = scorePrompt tinyClassifier "xyzzy quux blargh"
      score `shouldSatisfy` (\s -> s >= 0 && s <= 1)
