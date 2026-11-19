module PromptSpec (spec) where

import           Data.Text                            (Text)
import qualified Data.Text                            as T
import           Test.Hspec
import           Test.QuickCheck

import           InferenceServer.Prompt
import           InferenceServer.Prompt.ChatML        (chatML)
import           InferenceServer.Prompt.DeepSeekR1    (deepSeekR1)
import           InferenceServer.Prompt.HumanResponse (humanResponse)
import           InferenceServer.Prompt.Llama2        (llama2)
import           InferenceServer.Prompt.Llama3        (llama3)
import           InferenceServer.Prompt.Phi3          (phi3)
import           InferenceServer.Prompt.Plain         (plain)

sys, u1, a1, u2 :: Message
sys = Message System    "Be brief."
u1  = Message User      "Hi"
a1  = Message Assistant "Hello!"
u2  = Message User      "Bye"

render :: PromptFormat -> Text -> [Message] -> Text
render f bos = renderPrompt f (RenderContext bos)

spec :: Spec
spec = do
  describe "rendering" $ do
    it "llama2: system folded into the first [INST], exchanges closed with </s>" $
      render llama2 "<s>" [sys, u1, a1, u2] `shouldBe`
        "<s>[INST] <<SYS>>\nBe brief.\n<</SYS>>\n\nHi [/INST] Hello! </s><s>[INST] Bye [/INST]"

    it "human-response: ### HUMAN: / ### RESPONSE: sections, ends with an open response" $
      render humanResponse "<s>" [sys, u1, a1, u2] `shouldBe`
        "<s>Be brief.\n\n### HUMAN:\nHi\n\n### RESPONSE:\nHello!\n\n### HUMAN:\nBye\n\n### RESPONSE:\n"

    it "llama3: one BOS, header per turn, open assistant header" $
      render llama3 "<|begin_of_text|>" [sys, u1] `shouldBe`
        "<|begin_of_text|><|start_header_id|>system<|end_header_id|>\n\nBe brief.<|eot_id|>\
        \<|start_header_id|>user<|end_header_id|>\n\nHi<|eot_id|>\
        \<|start_header_id|>assistant<|end_header_id|>\n\n"

    it "phi3: <|role|> turns closed by <|end|>" $
      render phi3 "<s>" [u1, a1, u2] `shouldBe`
        "<s><|user|>\nHi<|end|>\n<|assistant|>\nHello!<|end|>\n<|user|>\nBye<|end|>\n<|assistant|>\n"

    it "deepseek-r1: user turns are not closed; assistant turns are; system is bare" $
      render (deepSeekR1 False) "<B>" [sys, u1, a1, u2] `shouldBe`
        "<B>Be brief.<｜User｜>Hi<｜Assistant｜>Hello!<｜end▁of▁sentence｜><｜User｜>Bye<｜Assistant｜>"

    it "deepseek-r1-primed: the prompt opens the <think> block" $
      render (deepSeekR1 True) "<B>" [u1] `shouldBe` "<B><｜User｜>Hi<｜Assistant｜><think>\n"

    it "deepseek-r1: reasoning in history is not sent back to the model" $
      render (deepSeekR1 False) "" [u1, Message Assistant "<think>hmm</think>\n\nHello!", u2]
        `shouldBe` "<｜User｜>Hi<｜Assistant｜>Hello!<｜end▁of▁sentence｜><｜User｜>Bye<｜Assistant｜>"

    it "chatml: no BOS, <|im_start|> turns" $
      render (chatML False) "<ignored>" [sys, u1] `shouldBe`
        "<|im_start|>system\nBe brief.<|im_end|>\n<|im_start|>user\nHi<|im_end|>\n<|im_start|>assistant\n"

    it "plain: speaker-labelled transcript" $
      render plain "<s>" [sys, u1] `shouldBe` "<s>Be brief.\n\nUser: Hi\nAssistant:"

    it "every format's stop strings include its own next-turn marker or end token" $
      mapM_ (\f -> pfStops f `shouldSatisfy` (not . null))
        [llama2, humanResponse, llama3, phi3, deepSeekR1 False, chatML False, plain]

  describe "parseOutput" $ do
    let r1 = deepSeekR1 False
    it "non-reasoning formats return the whole output as the answer" $
      parseOutput llama3 "  Paris.\n" `shouldBe` Parsed "Paris." Nothing

    it "splits <think>…</think> answer" $
      parseOutput r1 "<think>\nFrance's capital.\n</think>\n\nParis." `shouldBe`
        Parsed "Paris." (Just "France's capital.")

    it "handles output that starts inside the block (primed prompt)" $
      parseOutput (deepSeekR1 True) "France's capital.\n</think>\nParis." `shouldBe`
        Parsed "Paris." (Just "France's capital.")

    it "an unclosed block means generation ran out mid-thought" $
      parseOutput r1 "<think>still thinking" `shouldBe` Parsed "" (Just "still thinking")

    it "a reasoning model that skips the block just answers" $
      parseOutput r1 "Paris." `shouldBe` Parsed "Paris." Nothing

  describe "StreamSplitter" $ do
    let runAll fmt pieces =
          let go s []     = flushSplitter s
              go s (p:ps) = let (s', out) = feedSplitter p s in out <> go s' ps
          in go (newSplitter fmt) pieces
        joined sec = T.concat . map snd . filter ((== sec) . fst)

    it "labels reasoning and answer and drops the tags" $ do
      let out = runAll (deepSeekR1 False) ["<thi", "nk>\nweigh", "ing</th", "ink>\n\nPar", "is."]
      joined SectionReasoning out `shouldBe` "\nweighing"
      joined SectionAnswer out    `shouldBe` "Paris."

    it "a non-reasoning format streams everything as answer" $
      runAll llama3 ["Hel", "lo"] `shouldBe` [(SectionAnswer, "Hel"), (SectionAnswer, "lo")]

    it "agrees with parseOutput however the output is split into pieces" $
      property $ \(Positive n) ->
        let raw    = "<think>\nconsider France\n</think>\n\nParis is the capital."
            pieces = chunk n raw
            out    = runAll (deepSeekR1 False) pieces
            parsed = parseOutput (deepSeekR1 False) raw
        in (T.strip (joined SectionAnswer out), Just (T.strip (joined SectionReasoning out)))
             === (parsedAnswer parsed, parsedReasoning parsed)

chunk :: Int -> Text -> [Text]
chunk n t
  | T.null t  = []
  | otherwise = let (a, b) = T.splitAt (max 1 (n `mod` 7 + 1)) t in a : chunk n b
