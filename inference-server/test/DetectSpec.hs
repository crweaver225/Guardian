module DetectSpec (spec) where

import qualified Data.Map.Strict               as Map
import           Data.Text                     (Text)
import           Test.Hspec

import           InferenceServer.Prompt        (PromptFormat (..))
import           InferenceServer.Prompt.Detect

facts :: Text -> Maybe Text -> Maybe Text -> ModelFacts
facts = ModelFacts

detectId :: ModelFacts -> (Text, DetectionSource)
detectId f = let d = detectFormat Map.empty f in (pfId (detFormat d), detSource d)

spec :: Spec
spec = do
  describe "from the GGUF chat template (fragments of the real templates)" $ do
    it "Llama 3.1 Instruct" $
      detectId (facts "x.gguf" Nothing (Just "{{- '<|start_header_id|>assistant<|end_header_id|>\\n\\n' }}"))
        `shouldBe` ("llama3", FromChatTemplate)
    it "Phi-3 (the exact template shipped in models/phi3.gguf)" $
      detectId (facts "x.gguf" Nothing (Just "{{ bos_token }}{% for message in messages %}{{'<|' + message['role'] + '|>' + '\n' + message['content'] + '<|end|>\n' }}{% endfor %}{% if add_generation_prompt %}{{ '<|assistant|>\n' }}{% else %}{{ eos_token }}{% endif %}"))
        `shouldBe` ("phi3", FromChatTemplate)
    it "DeepSeek R1-0528 (model opens <think> itself)" $
      detectId (facts "x.gguf" Nothing (Just "{{'<｜User｜>' + content + '<｜Assistant｜>'}}"))
        `shouldBe` ("deepseek-r1", FromChatTemplate)
    it "older R1 distills whose template opens <think>" $
      detectId (facts "x.gguf" Nothing (Just "{{'<｜Assistant｜><think>\\n'}}"))
        `shouldBe` ("deepseek-r1-primed", FromChatTemplate)
    it "Qwen3 (ChatML that mentions <think>)" $
      detectId (facts "x.gguf" Nothing (Just "<|im_start|>assistant\n<think>"))
        `shouldBe` ("chatml-think", FromChatTemplate)
    it "the chat template beats a misleading file name" $
      detectId (facts "llama2-something.gguf" Nothing (Just "<|im_start|>"))
        `shouldBe` ("chatml", FromChatTemplate)

  describe "without a chat template" $ do
    it "georgesung's llama2 uncensored is identified by general.name" $
      detectId (facts "llama2-uncensored.gguf" (Just "georgesung") Nothing)
        `shouldBe` ("human-response", FromKnownModel)
    it "falls back to file-name guesses" $
      detectId (facts "Meta-Llama-3-8B.gguf" Nothing Nothing) `shouldBe` ("llama3", FromFileName)
    it "uses the plain format when nothing matches" $
      detectId (facts "mystery.gguf" Nothing Nothing) `shouldBe` ("plain", Fallback)
    it "an unrecognised template falls back to plain, not a file-name guess" $
      detectId (facts "llama3.gguf" Nothing (Just "{{ weird }}")) `shouldBe` ("plain", Fallback)

  describe "formats.conf overrides" $ do
    let (ov, errs) = parseOverrides
          "# comment\n\nllama2-uncensored.gguf = human-response  # trailing\nbad line\nx.gguf = nope\n"
    it "parses valid lines and reports bad ones with line numbers" $ do
      Map.keys ov `shouldBe` ["llama2-uncensored.gguf"]
      length errs `shouldBe` 2
      map (take 7 . show) errs `shouldBe` ["\"line 4", "\"line 5"]
    it "an override beats the chat template" $ do
      let d = detectFormat ov (facts "llama2-uncensored.gguf" Nothing (Just "<|start_header_id|>"))
      (pfId (detFormat d), detSource d) `shouldBe` ("human-response", FromOverride)
    it "every format id round-trips through formatById" $
      mapM_ (\f -> fmap pfId (formatById (pfId f)) `shouldBe` Just (pfId f)) allFormats
