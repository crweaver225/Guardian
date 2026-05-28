module ToolsSpec (spec) where

import           Data.Aeson         (Value (..))
import           Data.Text          (Text)
import qualified Data.Text          as T
import           Test.Hspec

import           Proxy.Tools

spec :: Spec
spec = do
  describe "parseToolCall" $ do
    it "parses a valid TOOL: line" $ do
      let txt = "Let me calculate.\nTOOL: {\"name\": \"run_python\", \"args\": {\"code\": \"print(2+2)\"}}"
      case parseToolCall txt of
        Nothing -> expectationFailure "expected a tool call"
        Just tc -> tcName tc `shouldBe` RunPython

    it "returns Nothing when no TOOL: line present" $
      parseToolCall "This is a normal response." `shouldBe` Nothing

    it "returns Nothing for malformed JSON after TOOL:" $
      parseToolCall "TOOL: not valid json" `shouldBe` Nothing

    it "returns Nothing for an unknown tool name" $
      parseToolCall "TOOL: {\"name\": \"do_evil\", \"args\": {}}" `shouldBe` Nothing

    it "picks the first TOOL: line when multiple are present" $ do
      let txt = "TOOL: {\"name\": \"run_python\", \"args\": {\"code\": \"1\"}}\nTOOL: {\"name\": \"read_file\", \"args\": {\"path\": \"x\"}}"
      case parseToolCall txt of
        Nothing -> expectationFailure "expected a tool call"
        Just tc -> tcName tc `shouldBe` RunPython

    it "handles leading/trailing whitespace after TOOL:" $ do
      let txt = "TOOL:   {\"name\": \"write_file\", \"args\": {\"path\": \"f\", \"content\": \"hello\"}}  "
      case parseToolCall txt of
        Nothing -> expectationFailure "expected a tool call"
        Just tc -> tcName tc `shouldBe` WriteFile

  describe "toolNameText" $ do
    it "renders RunPython" $ toolNameText RunPython `shouldBe` "run_python"
    it "renders ReadFile"  $ toolNameText ReadFile  `shouldBe` "read_file"
    it "renders WriteFile" $ toolNameText WriteFile `shouldBe` "write_file"

  describe "renderToolCallForPrompt" $ do
    it "includes the tool name and output" $ do
      let tc = ToolCall RunPython Null
          tr = ToolResult RunPython "4\n" Nothing
          rendered = T.unpack (renderToolCallForPrompt tc tr)
      rendered `shouldContain` "run_python"
      rendered `shouldContain` "4"

    it "includes error text when present" $ do
      let tc = ToolCall RunPython Null
          tr = ToolResult RunPython "" (Just "SyntaxError: invalid syntax")
          rendered = T.unpack (renderToolCallForPrompt tc tr)
      rendered `shouldContain` "SyntaxError"

  describe "toolSystemPrompt" $ do
    it "mentions all three tools" $ do
      let p = T.unpack toolSystemPrompt
      p `shouldContain` "run_python"
      p `shouldContain` "read_file"
      p `shouldContain` "write_file"

    it "mentions the TOOL: sentinel format" $
      T.unpack toolSystemPrompt `shouldContain` "TOOL:"
