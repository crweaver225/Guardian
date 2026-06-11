module ChatTemplateSpec (spec) where

import           Data.Aeson   (decode)
import qualified Data.Text    as T
import           Test.Hspec

import           Proxy.ChatTemplate (ChatTemplate (..), applyChatTemplate)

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

    it "parses llama3" $
      decode "\"llama3\"" `shouldBe` Just Llama3

    it "parses phi4" $
      decode "\"phi4\"" `shouldBe` Just Phi4

    it "rejects unknown templates" $
      (decode "\"gpt4\"" :: Maybe ChatTemplate) `shouldBe` Nothing
