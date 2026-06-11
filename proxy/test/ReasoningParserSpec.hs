module ReasoningParserSpec (spec) where

import Test.Hspec

import Proxy.ReasoningParser (parseReasoning)

spec :: Spec
spec = describe "Proxy.ReasoningParser" $ do

  describe "parseReasoning" $ do

    it "returns (Nothing, input) when there is no <think> tag" $ do
      let raw = "The answer is 42."
      parseReasoning raw `shouldBe` (Nothing, raw)

    it "preserves the original text unchanged when no <think> tag" $ do
      let raw = "  leading space answer"
      parseReasoning raw `shouldBe` (Nothing, raw)

    it "splits a normal <think>...</think> block from the answer" $ do
      let raw = "<think>step 1: consider the question\nstep 2: derive the answer</think>\nThe answer is 42."
      parseReasoning raw `shouldBe`
        ( Just "step 1: consider the question\nstep 2: derive the answer"
        , "The answer is 42."
        )

    it "strips leading/trailing whitespace from the trace" $ do
      let raw = "<think>\n  reasoning here  \n</think>answer"
      let (mTrace, _) = parseReasoning raw
      mTrace `shouldBe` Just "reasoning here"

    it "strips leading/trailing whitespace from the answer" $ do
      let raw = "<think>trace</think>\n\nThe final answer."
      let (_, answer) = parseReasoning raw
      answer `shouldBe` "The final answer."

    it "handles leading whitespace before <think>" $ do
      let raw = "  \n<think>trace</think>answer"
      parseReasoning raw `shouldBe` (Just "trace", "answer")

    it "treats unclosed <think> as the entire trace, empty answer" $ do
      let raw = "<think>partial reasoning that was cut off"
      parseReasoning raw `shouldBe` (Just "partial reasoning that was cut off", "")

    it "handles an empty <think> block" $ do
      let raw = "<think></think>the answer"
      parseReasoning raw `shouldBe` (Just "", "the answer")

    it "handles a multi-line trace correctly" $ do
      let raw = "<think>\nLine one.\nLine two.\nLine three.\n</think>\nFinal answer."
      let (mTrace, answer) = parseReasoning raw
      mTrace  `shouldBe` Just "Line one.\nLine two.\nLine three."
      answer  `shouldBe` "Final answer."

    it "returns (Nothing, text) for plain model output without reasoning" $ do
      let raw = "Paris is the capital of France."
      fst (parseReasoning raw) `shouldBe` Nothing
      snd (parseReasoning raw) `shouldBe` raw

    -- Close-only pattern: llama_token_to_piece(special=false) suppresses <think>
    -- but still emits </think>, so we see "[trace]</think>[answer]".
    it "handles close-only pattern (no opening tag, has closing tag)" $ do
      let raw = "Let me think step by step.\n1+1=2.\n</think>\nThe answer is 2."
      parseReasoning raw `shouldBe`
        ( Just "Let me think step by step.\n1+1=2."
        , "The answer is 2."
        )

    it "returns (Nothing, input) for close-only with empty trace before </think>" $ do
      let raw = "</think>answer"
      parseReasoning raw `shouldBe` (Nothing, raw)

    it "close-only: strips whitespace from trace and answer" $ do
      let raw = "  reasoning here  \n</think>\n\n  final answer  "
      let (mTrace, answer) = parseReasoning raw
      mTrace `shouldBe` Just "reasoning here"
      answer `shouldBe` "final answer"
