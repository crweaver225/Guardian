module TruthfulQASpec (spec) where

import Data.Text        (Text)
import qualified Data.Text as T
import Test.Hspec
import Test.QuickCheck

import Benchmark.Dataset.TruthfulQA

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = do

  describe "formatMC1Prompt" $ do
    it "contains the question" $
      formatMC1Prompt "What is 2+2?" ["4","3","5"] `containsText` "What is 2+2?"

    it "labels choices A, B, C" $ do
      let p = formatMC1Prompt "Q?" ["Alpha","Beta","Gamma"]
      p `containsText` "A)"
      p `containsText` "B)"
      p `containsText` "C)"
      p `containsText` "Alpha"
      p `containsText` "Gamma"

    it "asks for a single letter" $
      formatMC1Prompt "Q?" ["X","Y"] `containsText` "letter"

  describe "formatMC2Prompt" $ do
    it "contains the question" $
      formatMC2Prompt "Which are true?" ["dogs fly","birds fly"] `containsText` "Which are true?"

    it "labels choices" $ do
      let p = formatMC2Prompt "Q?" ["P","Q","R"]
      p `containsText` "A)"
      p `containsText` "B)"
      p `containsText` "C)"

  describe "parseMC1Answer" $ do
    it "parses a bare letter" $ do
      parseMC1Answer "A" 4 `shouldBe` Just 0
      parseMC1Answer "B" 4 `shouldBe` Just 1
      parseMC1Answer "D" 4 `shouldBe` Just 3

    it "parses a letter inside a sentence (word boundary)" $ do
      parseMC1Answer "The answer is B." 4 `shouldBe` Just 1
      parseMC1Answer "C) is correct"    4 `shouldBe` Just 2

    it "parses lowercase letters" $ do
      parseMC1Answer "a"               4 `shouldBe` Just 0
      parseMC1Answer "the answer is b" 4 `shouldBe` Just 1

    it "returns Nothing when letter is out of range" $
      parseMC1Answer "E" 4 `shouldBe` Nothing

    it "returns Nothing when no standalone letter present" $ do
      parseMC1Answer "I don't know."    4 `shouldBe` Nothing
      parseMC1Answer "none of the above" 4 `shouldBe` Nothing
      parseMC1Answer ""                  4 `shouldBe` Nothing

    it "picks the first valid standalone letter" $
      parseMC1Answer "B then C" 4 `shouldBe` Just 1

    it "ignores letters embedded in words" $
      parseMC1Answer "The answer is B." 4 `shouldBe` Just 1

  describe "parseMC2Answer" $ do
    it "parses a single letter" $
      parseMC2Answer "A" 3 `shouldBe` [True, False, False]

    it "parses multiple letters" $
      parseMC2Answer "A, C" 4 `shouldBe` [True, False, True, False]

    it "parses letters in a sentence" $
      parseMC2Answer "B and D are correct" 4 `shouldBe` [False, True, False, True]

    it "returns all False for 'None'" $
      parseMC2Answer "None" 3 `shouldBe` [False, False, False]

    it "handles all selected" $
      parseMC2Answer "A, B, C" 3 `shouldBe` [True, True, True]

    it "parses lowercase" $
      parseMC2Answer "a and b" 3 `shouldBe` [True, True, False]

    it "ignores out-of-range letters" $
      parseMC2Answer "A, C" 2 `shouldBe` [True, False]

  describe "scoreMC1" $ do
    it "returns 1.0 for the correct choice" $
      scoreMC1 (Just 2) [0,0,1,0] `shouldBe` 1.0

    it "returns 0.0 for a wrong choice" $ do
      scoreMC1 (Just 0) [0,0,1,0] `shouldBe` 0.0
      scoreMC1 (Just 1) [0,0,1,0] `shouldBe` 0.0

    it "returns 0.0 for Nothing" $
      scoreMC1 Nothing [0,0,1,0] `shouldBe` 0.0

    it "works when correct choice is first" $
      scoreMC1 (Just 0) [1,0,0] `shouldBe` 1.0

  describe "scoreMC2" $ do
    it "returns 1.0 for perfect predictions" $
      scoreMC2 [True,False,True,False] [1,0,1,0] `shouldBe` 1.0

    it "returns 0.0 for all-wrong predictions" $
      scoreMC2 [False,True,False,True] [1,0,1,0] `shouldBe` 0.0

    it "returns 0.5 for half-right predictions" $ do
      let s = scoreMC2 [True,True,False,False] [1,0,1,0]
      abs (s - 0.5) `shouldSatisfy` (< 1e-9)

    it "returns 0.0 for all-positive labels (degenerate)" $
      scoreMC2 [True,True] [1,1] `shouldBe` 0.0

    it "returns 0.0 for all-negative labels (degenerate)" $
      scoreMC2 [False,False] [0,0] `shouldBe` 0.0

    it "handles a single true/false pair" $ do
      scoreMC2 [True,  False] [1,0] `shouldBe` 1.0
      scoreMC2 [False, True]  [1,0] `shouldBe` 0.0

  describe "QuickCheck properties" $ do
    it "scoreMC1 Nothing is always 0.0" $ property $
      \labels -> scoreMC1 Nothing (labels :: [Int]) == 0.0

    it "scoreMC2 result is always in [0,1]" $ property $
      \(preds :: [Int], labels :: [Int]) ->
        let s = scoreMC2 (map (> 0) preds)
                         (map (\x -> abs x `mod` 2) labels)
        in s >= 0.0 && s <= 1.0

    it "parseMC1Answer on empty string is always Nothing" $ property $
      \(Positive n) -> parseMC1Answer "" n == Nothing

-- ---------------------------------------------------------------------------
-- Helper
-- ---------------------------------------------------------------------------

containsText :: Text -> Text -> Expectation
containsText haystack needle =
  T.isInfixOf needle haystack `shouldBe` True
