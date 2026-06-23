module TypesSpec (spec) where

import           Data.Aeson           (Value (..), decode, encode, eitherDecode)
import qualified Data.Aeson.KeyMap    as KM
import           Data.Either          (isLeft)
import           Test.Hspec

import Proxy.Types

spec :: Spec
spec = describe "Proxy.Types" $ do

  describe "ModelRequest" $ do
    it "roundtrips a minimal request (prompt only)" $ do
      let req = ModelRequest "hello" Nothing Nothing Nothing Nothing Nothing
      decode (encode req) `shouldBe` Just req

    it "roundtrips a fully populated request" $ do
      let req = ModelRequest "hello" (Just "phi3") (Just 256) (Just 0.7) Nothing Nothing
      decode (encode req) `shouldBe` Just req

    it "roundtrips include_reasoning field" $ do
      let req = ModelRequest "hello" Nothing Nothing Nothing (Just True) Nothing
      decode (encode req) `shouldBe` Just req

    it "roundtrips session_id field" $ do
      let req = ModelRequest "hello" Nothing Nothing Nothing Nothing (Just "sess-abc")
      decode (encode req) `shouldBe` Just req

    it "deserialises snake_case fields from JSON" $ do
      let raw = "{\"prompt\":\"hi\",\"max_tokens\":64,\"temperature\":0.5}"
      eitherDecode raw `shouldBe`
        Right (ModelRequest "hi" Nothing (Just 64) (Just 0.5) Nothing Nothing)

    it "rejects JSON missing the required prompt field" $ do
      let raw = "{\"max_tokens\":64}"
      (eitherDecode raw :: Either String ModelRequest)
        `shouldSatisfy` isLeft

  describe "ModelResponse" $ do
    it "roundtrips correctly (no extras)" $ do
      let r = ModelResponse "The answer is 42." Nothing Nothing
      decode (encode r) `shouldBe` Just r

    it "uses 'text' as the JSON key" $ do
      let r = ModelResponse "hi" Nothing Nothing
      encode r `shouldBe` "{\"text\":\"hi\"}"

    it "includes reasoning_trace in JSON when present" $ do
      let r = ModelResponse "answer" (Just "chain of thought") Nothing
      case decode (encode r) of
        Just (Object m) -> do
          KM.lookup "text"            m `shouldBe` Just (String "answer")
          KM.lookup "reasoning_trace" m `shouldBe` Just (String "chain of thought")
        _ -> expectationFailure "expected JSON object"

    it "omits reasoning_trace key when Nothing" $ do
      case decode (encode (ModelResponse "hi" Nothing Nothing)) of
        Just (Object m) -> KM.lookup "reasoning_trace" m `shouldBe` Nothing
        _               -> expectationFailure "expected JSON object"

    it "includes session_id in JSON when present" $ do
      let r = ModelResponse "hi" Nothing (Just "s1")
      case decode (encode r) of
        Just (Object m) -> KM.lookup "session_id" m `shouldBe` Just (String "s1")
        _               -> expectationFailure "expected JSON object"

    it "omits session_id key when Nothing" $ do
      case decode (encode (ModelResponse "hi" Nothing Nothing)) of
        Just (Object m) -> KM.lookup "session_id" m `shouldBe` Nothing
        _               -> expectationFailure "expected JSON object"

  describe "Verdict" $ do
    it "serialises Pass to \"pass\"" $ do
      encode Pass `shouldBe` "\"pass\""

    it "serialises Block to \"block\"" $ do
      encode Block `shouldBe` "\"block\""

    it "serialises Warn to \"warn\"" $ do
      encode Warn `shouldBe` "\"warn\""

    it "roundtrips all three verdicts" $ do
      decode (encode Pass)  `shouldBe` Just Pass
      decode (encode Block) `shouldBe` Just Block
      decode (encode Warn)  `shouldBe` Just Warn

    it "rejects an unknown verdict string" $ do
      (eitherDecode "\"unknown\"" :: Either String Verdict) `shouldSatisfy` isLeft

  describe "AuditRecord" $ do
    it "serialises without error" $ do
      let r = AuditRecord
                "uuid-1" "2025-01-01T00:00:00Z"
                "hello" Nothing Nothing Nothing Nothing Nothing
                Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing
      encode r `shouldNotBe` ""

  describe "StreamToken" $ do
    it "roundtrips a mid-stream token" $ do
      let t = StreamToken "hello" False Nothing Nothing Nothing
      decode (encode t) `shouldBe` Just t

    it "roundtrips the done sentinel" $ do
      let t = StreamToken "" True Nothing Nothing Nothing
      decode (encode t) `shouldBe` Just t

    it "uses 'token' and 'done' as JSON keys" $ do
      case decode (encode (StreamToken "hi" False Nothing Nothing Nothing)) of
        Just (Object m) -> do
          KM.lookup "token" m `shouldBe` Just (String "hi")
          KM.lookup "done"  m `shouldBe` Just (Bool False)
        _ -> expectationFailure "expected JSON object"

    it "roundtrips an error token" $ do
      let t = StreamToken "" True (Just "blocked_by_codeguard") Nothing Nothing
      decode (encode t) `shouldBe` Just t

    it "error token JSON contains 'error' key" $ do
      case decode (encode (StreamToken "" True (Just "blocked_by_screener") Nothing Nothing)) of
        Just (Object m) -> do
          KM.lookup "error" m `shouldBe` Just (String "blocked_by_screener")
          KM.lookup "done"  m `shouldBe` Just (Bool True)
        _ -> expectationFailure "expected JSON object"

    it "omits 'error' key when tokenError is Nothing" $ do
      case decode (encode (StreamToken "hi" False Nothing Nothing Nothing)) of
        Just (Object m) -> KM.lookup "error" m `shouldBe` Nothing
        _ -> expectationFailure "expected JSON object"

    it "roundtrips a token tagged with a reasoning section" $ do
      let t = StreamToken "thinking..." False Nothing (Just "reasoning") Nothing
      decode (encode t) `shouldBe` Just t

    it "roundtrips a terminal token carrying a session_id" $ do
      let t = StreamToken "" True Nothing Nothing (Just "sess-123")
      decode (encode t) `shouldBe` Just t

    it "omits 'section' and 'session_id' keys when both are Nothing" $ do
      case decode (encode (StreamToken "hi" False Nothing Nothing Nothing)) of
        Just (Object m) -> do
          KM.lookup "section"    m `shouldBe` Nothing
          KM.lookup "session_id" m `shouldBe` Nothing
        _ -> expectationFailure "expected JSON object"
