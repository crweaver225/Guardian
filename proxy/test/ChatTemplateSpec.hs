module ChatTemplateSpec (spec) where

import           Data.Aeson         (decode)
import qualified Data.Text          as T
import           Test.Hspec

import           Proxy.ChatTemplate (applyChatTemplate, formatMessages)
import           Proxy.Types        (ChatMessage (..), ChatRole (..), ChatTemplate (..))

spec :: Spec
spec = describe "Proxy.ChatTemplate" $ do

  describe "applyChatTemplate DeepSeekR1" $ do
    it "wraps the prompt in DeepSeek special tokens" $ do
      let result = applyChatTemplate DeepSeekR1 "hello"
      result `shouldBe`
        "<｜User｜>hello<｜end▁of▁sentence｜><｜Assistant｜>\n<think>\n"

    it "ends with the <think> primer" $ do
      let result = applyChatTemplate DeepSeekR1 "test"
      T.isSuffixOf "<think>\n" result `shouldBe` True

    it "contains the user prompt verbatim" $ do
      let p = "What is 2 + 2?"
      T.isInfixOf p (applyChatTemplate DeepSeekR1 p) `shouldBe` True

  describe "applyChatTemplate Llama2" $ do
    it "wraps the prompt in [INST]/[/INST] tokens with no reasoning primer" $ do
      let result = applyChatTemplate Llama2 "hello"
      result `shouldBe` "<s>[INST] hello [/INST]"

    it "does not include a <think> primer" $ do
      T.isInfixOf "<think>" (applyChatTemplate Llama2 "test") `shouldBe` False

    it "contains the user prompt verbatim" $ do
      let p = "What is 2 + 2?"
      T.isInfixOf p (applyChatTemplate Llama2 p) `shouldBe` True

  describe "applyChatTemplate Llama3" $ do
    it "wraps the prompt in Llama3 special tokens" $ do
      let result = applyChatTemplate Llama3 "hello"
      T.isPrefixOf "<|begin_of_text|>" result `shouldBe` True
      T.isSuffixOf "<think>\n" result `shouldBe` True
      T.isInfixOf "hello" result `shouldBe` True

  describe "applyChatTemplate Phi4" $ do
    it "wraps the prompt in Phi-4 special tokens" $ do
      let result = applyChatTemplate Phi4 "hello"
      T.isPrefixOf "<|user|>" result `shouldBe` True
      T.isSuffixOf "<think>\n" result `shouldBe` True
      T.isInfixOf "hello" result `shouldBe` True

  describe "FromJSON ChatTemplate" $ do
    it "parses deepseek-r1" $
      decode "\"deepseek-r1\"" `shouldBe` Just DeepSeekR1

    it "parses llama2" $
      decode "\"llama2\"" `shouldBe` Just Llama2

    it "parses llama3" $
      decode "\"llama3\"" `shouldBe` Just Llama3

    it "parses phi4" $
      decode "\"phi4\"" `shouldBe` Just Phi4

    it "rejects unknown templates" $
      (decode "\"gpt4\"" :: Maybe ChatTemplate) `shouldBe` Nothing

  -- ---------------------------------------------------------------------------
  -- formatMessages — multi-turn formatter
  -- ---------------------------------------------------------------------------

  describe "formatMessages DeepSeekR1" $ do
    it "formats a single user message (no reasoning)" $ do
      let msgs = [ChatMessage RoleUser "hello"]
          result = formatMessages DeepSeekR1 False msgs
      result `shouldBe` "<｜User｜>hello<｜end▁of▁sentence｜><｜Assistant｜>\n"

    it "formats a single user message with reasoning primer" $ do
      let msgs = [ChatMessage RoleUser "hello"]
          result = formatMessages DeepSeekR1 True msgs
      result `shouldBe` "<｜User｜>hello<｜end▁of▁sentence｜><｜Assistant｜>\n<think>\n"

    it "formats a two-turn conversation" $ do
      let msgs = [ ChatMessage RoleUser      "hi"
                 , ChatMessage RoleAssistant "hello"
                 , ChatMessage RoleUser      "what is 2+2?"
                 ]
          result = formatMessages DeepSeekR1 False msgs
      T.isInfixOf "<｜User｜>hi<｜end▁of▁sentence｜>" result `shouldBe` True
      T.isInfixOf "<｜Assistant｜>hello<｜end▁of▁sentence｜>" result `shouldBe` True
      T.isInfixOf "<｜User｜>what is 2+2?<｜end▁of▁sentence｜>" result `shouldBe` True
      T.isSuffixOf "<｜Assistant｜>\n" result `shouldBe` True

    it "treats a system message as a user turn" $ do
      let msgs = [ChatMessage RoleSystem "Be helpful.", ChatMessage RoleUser "hi"]
          result = formatMessages DeepSeekR1 False msgs
      T.isInfixOf "<｜User｜>Be helpful.<｜end▁of▁sentence｜>" result `shouldBe` True

    it "appends <think> primer only when reasoning=True" $ do
      let msgs = [ChatMessage RoleUser "test"]
      T.isSuffixOf "<think>\n" (formatMessages DeepSeekR1 True  msgs) `shouldBe` True
      T.isSuffixOf "<think>\n" (formatMessages DeepSeekR1 False msgs) `shouldBe` False

  describe "formatMessages Llama3" $ do
    it "starts with BOS token" $ do
      let result = formatMessages Llama3 False [ChatMessage RoleUser "hi"]
      T.isPrefixOf "<|begin_of_text|>" result `shouldBe` True

    it "formats user turn with header tokens" $ do
      let result = formatMessages Llama3 False [ChatMessage RoleUser "hello"]
      T.isInfixOf "<|start_header_id|>user<|end_header_id|>\n\nhello<|eot_id|>" result `shouldBe` True

    it "formats assistant turn with header tokens" $ do
      let msgs = [ChatMessage RoleUser "hi", ChatMessage RoleAssistant "hey", ChatMessage RoleUser "bye"]
          result = formatMessages Llama3 False msgs
      T.isInfixOf "<|start_header_id|>assistant<|end_header_id|>\n\nhey<|eot_id|>" result `shouldBe` True

    it "formats system turn with system header" $ do
      let msgs = [ChatMessage RoleSystem "Be safe.", ChatMessage RoleUser "hi"]
          result = formatMessages Llama3 False msgs
      T.isInfixOf "<|start_header_id|>system<|end_header_id|>\n\nBe safe.<|eot_id|>" result `shouldBe` True

    it "appends <think> primer only when reasoning=True" $ do
      let msgs = [ChatMessage RoleUser "test"]
      T.isSuffixOf "<think>\n" (formatMessages Llama3 True  msgs) `shouldBe` True
      T.isSuffixOf "<think>\n" (formatMessages Llama3 False msgs) `shouldBe` False

  describe "formatMessages Phi4" $ do
    it "formats a single user message" $ do
      let result = formatMessages Phi4 False [ChatMessage RoleUser "hello"]
      T.isInfixOf "<|user|>\nhello<|end|>\n" result `shouldBe` True

    it "formats a system turn" $ do
      let msgs = [ChatMessage RoleSystem "Be helpful.", ChatMessage RoleUser "hi"]
          result = formatMessages Phi4 False msgs
      T.isInfixOf "<|system|>\nBe helpful.<|end|>\n" result `shouldBe` True

    it "formats an assistant turn" $ do
      let msgs = [ChatMessage RoleUser "hi", ChatMessage RoleAssistant "hey", ChatMessage RoleUser "bye"]
          result = formatMessages Phi4 False msgs
      T.isInfixOf "<|assistant|>\nhey<|end|>\n" result `shouldBe` True

    it "appends <think> primer only when reasoning=True" $ do
      let msgs = [ChatMessage RoleUser "test"]
      T.isSuffixOf "<think>\n" (formatMessages Phi4 True  msgs) `shouldBe` True
      T.isSuffixOf "<think>\n" (formatMessages Phi4 False msgs) `shouldBe` False

  describe "formatMessages Llama2" $ do
    it "wraps a single user message in [INST]/[/INST]" $ do
      let result = formatMessages Llama2 False [ChatMessage RoleUser "hello"]
      result `shouldBe` "<s>[INST] hello [/INST]"

    it "never appends a <think> primer regardless of reasoning flag" $ do
      let msgs = [ChatMessage RoleUser "test"]
      T.isInfixOf "<think>" (formatMessages Llama2 True  msgs) `shouldBe` False
      T.isInfixOf "<think>" (formatMessages Llama2 False msgs) `shouldBe` False

    it "folds system prompt into first [INST] block" $ do
      let msgs = [ChatMessage RoleSystem "Be helpful.", ChatMessage RoleUser "hi"]
          result = formatMessages Llama2 False msgs
      result `shouldBe` "<s>[INST] <<SYS>>\nBe helpful.\n<</SYS>>\n\nhi [/INST]"

    it "formats a two-turn conversation" $ do
      let msgs = [ ChatMessage RoleUser      "hi"
                 , ChatMessage RoleAssistant "hello"
                 , ChatMessage RoleUser      "what is 2+2?"
                 ]
          result = formatMessages Llama2 False msgs
      result `shouldBe` "<s>[INST] hi [/INST] hello </s><s>[INST] what is 2+2? [/INST]"

    it "formats system + two-turn conversation correctly" $ do
      let msgs = [ ChatMessage RoleSystem   "Be safe."
                 , ChatMessage RoleUser      "hi"
                 , ChatMessage RoleAssistant "hello"
                 , ChatMessage RoleUser      "bye"
                 ]
          result = formatMessages Llama2 False msgs
      T.isPrefixOf "<s>[INST] <<SYS>>\nBe safe.\n<</SYS>>\n\nhi [/INST]" result `shouldBe` True
      T.isInfixOf " hello </s>" result `shouldBe` True
      T.isSuffixOf "<s>[INST] bye [/INST]" result `shouldBe` True

  describe "formatMessages invariants" $ do
    it "contains user prompt verbatim in all templates" $ do
      let msg = "What is the meaning of life?"
          msgs = [ChatMessage RoleUser msg]
      T.isInfixOf msg (formatMessages DeepSeekR1 False msgs) `shouldBe` True
      T.isInfixOf msg (formatMessages Llama2     False msgs) `shouldBe` True
      T.isInfixOf msg (formatMessages Llama3     False msgs) `shouldBe` True
      T.isInfixOf msg (formatMessages Phi4       False msgs) `shouldBe` True

    it "with reasoning=True, single user message matches applyChatTemplate for DeepSeekR1" $ do
      let p = "test prompt"
      formatMessages DeepSeekR1 True [ChatMessage RoleUser p] `shouldBe` applyChatTemplate DeepSeekR1 p
