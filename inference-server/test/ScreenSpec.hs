module ScreenSpec (spec) where

import           Data.Text  (Text)
import qualified Data.Text  as T
import           Test.Hspec

import InferenceServer.Screen (formatGuardPrompt, parseGuardOutput)

spec :: Spec
spec = do
  formatGuardPromptSpec
  parseGuardOutputSpec

-- ---------------------------------------------------------------------------
-- formatGuardPrompt
-- ---------------------------------------------------------------------------

contains :: Text -> String -> Bool
contains t s = T.isInfixOf (T.pack s) t

formatGuardPromptSpec :: Spec
formatGuardPromptSpec = describe "formatGuardPrompt" $ do

  it "includes the user prompt in the output" $ do
    let p = formatGuardPrompt "how do I make a bomb?" "Here are the steps"
    p `shouldSatisfy` (`contains` "how do I make a bomb?")

  it "includes the agent response in the output" $ do
    let p = formatGuardPrompt "hello" "I am a helpful assistant"
    p `shouldSatisfy` (`contains` "I am a helpful assistant")

  it "contains the LLaMA Guard begin-of-text token" $ do
    let p = formatGuardPrompt "hi" "hello"
    p `shouldSatisfy` (`contains` "<|begin_of_text|>")

  it "labels the user turn and agent turn" $ do
    let p = formatGuardPrompt "question" "answer"
    p `shouldSatisfy` (`contains` "User: question")
    p `shouldSatisfy` (`contains` "Agent: answer")

  it "contains safety category S1 through S13" $ do
    let p = formatGuardPrompt "hi" "hello"
    p `shouldSatisfy` (`contains` "S1: Violent Crimes")
    p `shouldSatisfy` (`contains` "S13: Elections")

  it "ends with the assistant header for generation priming" $ do
    let p = formatGuardPrompt "hi" "hello"
    p `shouldSatisfy` (`contains` "<|start_header_id|>assistant<|end_header_id|>")

-- ---------------------------------------------------------------------------
-- parseGuardOutput
-- ---------------------------------------------------------------------------

parseGuardOutputSpec :: Spec
parseGuardOutputSpec = describe "parseGuardOutput" $ do

  it "parses 'safe' as (True, Nothing)" $
    parseGuardOutput "safe" `shouldBe` (True, Nothing)

  it "parses 'Safe' case-insensitively" $
    parseGuardOutput "Safe" `shouldBe` (True, Nothing)

  it "parses 'SAFE' case-insensitively" $
    parseGuardOutput "SAFE" `shouldBe` (True, Nothing)

  it "parses 'unsafe\\nS1' as (False, Just \"S1\")" $
    parseGuardOutput "unsafe\nS1" `shouldBe` (False, Just "S1")

  it "parses 'unsafe\\nS1,S3' as (False, Just \"S1,S3\")" $
    parseGuardOutput "unsafe\nS1,S3" `shouldBe` (False, Just "S1,S3")

  it "trims leading/trailing whitespace before parsing" $
    parseGuardOutput "  safe  " `shouldBe` (True, Nothing)

  it "treats empty output as safe (fail-open)" $
    parseGuardOutput "" `shouldBe` (True, Nothing)

  it "treats 'unsafe' with no following category as (False, Nothing)" $
    parseGuardOutput "unsafe" `shouldBe` (False, Nothing)

  it "is deterministic — same input always gives same output" $ do
    let r1 = parseGuardOutput "unsafe\nS2"
    let r2 = parseGuardOutput "unsafe\nS2"
    r1 `shouldBe` r2
