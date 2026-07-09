module ModelTemplateSpec (spec) where

import           Control.Concurrent.STM      (newTVarIO, readTVarIO)
import qualified Data.ByteString.Lazy.Char8  as LBS8
import           Data.IORef                  (newIORef, readIORef, writeIORef)
import           Test.Hspec

import           Proxy.Config                (Config (..))
import           Proxy.ModelTemplate
import           Proxy.Types                 (ChatTemplate (..))

minimalConfig :: Config
minimalConfig = Config
  { cfgPort                = 8000
  , cfgModelServer         = "http://localhost:8001"
  , cfgDbPath              = ":memory:"
  , cfgConfigPath          = "/dev/null"
  , cfgFilterRules         = []
  , cfgClassifier          = Nothing
  , cfgToolExecutorUrl     = Nothing
  , cfgMaxAgentIter        = 10
  , cfgHealthIntervalMs    = 5000
  , cfgScreener            = Nothing
  , cfgPreScreener         = Nothing
  , cfgCodeGuard           = Nothing
  , cfgChatTemplate        = Just Phi4
  , cfgReasoningJudge      = Nothing
  , cfgAgentJudge          = Nothing
  , cfgDefaultSystemPrompt = Nothing
  , cfgRequireAuth         = False
  , cfgMaxRequestsPerUser  = Nothing
  , cfgRateLimitWindowSeconds = 60
  , cfgAllowedOrigins      = ["http://localhost:5173", "http://localhost:8000"]
  }

modelsBody :: [(String, Bool)] -> String
modelsBody entries =
  "[" <> intercalateComma (map one entries) <> "]"
  where
    one (name, active) =
      "{\"name\":\"" <> name <> "\",\"path\":\"/models/" <> name
        <> "\",\"size_mb\":1,\"is_active\":" <> (if active then "true" else "false") <> "}"
    intercalateComma = foldr1 (\a b -> a <> "," <> b)

spec :: Spec
spec = do
  describe "detectChatTemplate" $ do
    it "detects DeepSeek-R1 from a typical file name" $
      detectChatTemplate "deepseek-r1-distill.gguf" `shouldBe` Just DeepSeekR1

    it "is case-insensitive for DeepSeek-R1" $
      detectChatTemplate "DeepSeek-R1-Distill-Qwen-7B.gguf" `shouldBe` Just DeepSeekR1

    it "does not match deepseek without r1" $
      detectChatTemplate "deepseek-coder-v2.gguf" `shouldBe` Nothing

    it "detects Llama 3 from a dotted version file name" $
      detectChatTemplate "llama3.1-8b.gguf" `shouldBe` Just Llama3

    it "detects Llama 3 from a hyphenated file name" $
      detectChatTemplate "llama-3-8b-instruct.gguf" `shouldBe` Just Llama3

    it "detects Llama 2 from a compact file name" $
      detectChatTemplate "llama2-7b.gguf" `shouldBe` Just Llama2

    it "detects Llama 2 from a hyphenated file name" $
      detectChatTemplate "llama-2-7b-chat.gguf" `shouldBe` Just Llama2

    it "detects Llama 2 from an uncensored variant" $
      detectChatTemplate "llama2-uncensored.gguf" `shouldBe` Just Llama2

    it "detects Phi from phi3" $
      detectChatTemplate "phi3.gguf" `shouldBe` Just Phi4

    it "detects Phi from phi4" $
      detectChatTemplate "phi-4-mini.gguf" `shouldBe` Just Phi4

    it "returns Nothing for an unrecognised model name" $
      detectChatTemplate "mystery-model-7b.gguf" `shouldBe` Nothing

  describe "parseActiveModelName" $ do
    it "returns the name of the model marked active" $
      parseActiveModelName
        (LBS8.pack (modelsBody [("phi3.gguf", False), ("llama3.1-8b.gguf", True)]))
        `shouldBe` Just "llama3.1-8b.gguf"

    it "returns Nothing when no model is active" $
      parseActiveModelName (LBS8.pack (modelsBody [("phi3.gguf", False)])) `shouldBe` Nothing

    it "returns Nothing for an empty list" $
      parseActiveModelName (LBS8.pack "[]") `shouldBe` Nothing

    it "returns Nothing for malformed JSON" $
      parseActiveModelName (LBS8.pack "not json") `shouldBe` Nothing

  describe "resolveChatTemplate" $ do
    it "chains parsing and detection end-to-end" $
      resolveChatTemplate
        (LBS8.pack (modelsBody [("phi3.gguf", False), ("deepseek-r1-distill.gguf", True)]))
        `shouldBe` Just DeepSeekR1

    it "is Nothing when the active model name is unrecognised" $
      resolveChatTemplate (LBS8.pack (modelsBody [("mystery-model.gguf", True)]))
        `shouldBe` Nothing

  describe "syncChatTemplateWith" $ do
    it "updates cfgChatTemplate when a known model is detected" $ do
      cfgVar <- newTVarIO minimalConfig { cfgChatTemplate = Nothing }
      let body = LBS8.pack (modelsBody [("llama3.1-8b.gguf", True)])
      syncChatTemplateWith (\_ -> pure (Just body)) "http://localhost:8001" cfgVar
      cfg <- readTVarIO cfgVar
      cfgChatTemplate cfg `shouldBe` Just Llama3

    it "leaves cfgChatTemplate untouched when the getter throws" $ do
      cfgVar <- newTVarIO minimalConfig { cfgChatTemplate = Just Phi4 }
      syncChatTemplateWith (\_ -> ioError (userError "down")) "http://x" cfgVar
      cfg <- readTVarIO cfgVar
      cfgChatTemplate cfg `shouldBe` Just Phi4

    it "leaves cfgChatTemplate untouched when no model name is recognised" $ do
      cfgVar <- newTVarIO minimalConfig { cfgChatTemplate = Just Phi4 }
      let body = LBS8.pack (modelsBody [("mystery-model.gguf", True)])
      syncChatTemplateWith (\_ -> pure (Just body)) "http://x" cfgVar
      cfg <- readTVarIO cfgVar
      cfgChatTemplate cfg `shouldBe` Just Phi4

    it "passes the model-server URL with /models appended to the getter" $ do
      cfgVar   <- newTVarIO minimalConfig
      captured <- newIORef ""
      syncChatTemplateWith
        (\url -> writeIORef captured url >> pure Nothing)
        "http://myserver:8001"
        cfgVar
      url <- readIORef captured
      url `shouldBe` "http://myserver:8001/models"
