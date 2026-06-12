module TypesSpec (spec) where

import           Data.Aeson           (Value (..), decode, encode, eitherDecode)
import qualified Data.Aeson.KeyMap    as KM
import           Data.Either          (isLeft)
import           Test.Hspec

import InferenceServer.Types

spec :: Spec
spec = describe "InferenceServer.Types" $ do

  describe "ModelRequest" $ do
    it "roundtrips a minimal request (prompt only)" $ do
      let req = ModelRequest "hello" Nothing Nothing Nothing Nothing
      decode (encode req) `shouldBe` Just req

    it "roundtrips a fully populated request" $ do
      let req = ModelRequest "hello" (Just "phi3") (Just 256) (Just 0.7) (Just "sid-123")
      decode (encode req) `shouldBe` Just req

    it "deserialises snake_case fields from JSON" $ do
      let raw = "{\"prompt\":\"hi\",\"max_tokens\":64,\"temperature\":0.5}"
      eitherDecode raw `shouldBe`
        Right (ModelRequest "hi" Nothing (Just 64) (Just 0.5) Nothing)

    it "deserialises session_id when present" $ do
      let raw = "{\"prompt\":\"hi\",\"session_id\":\"abc\"}"
      eitherDecode raw `shouldBe`
        Right (ModelRequest "hi" Nothing Nothing Nothing (Just "abc"))

    it "rejects JSON missing the required prompt field" $ do
      (eitherDecode "{\"max_tokens\":64}" :: Either String ModelRequest)
        `shouldSatisfy` isLeft

  describe "ModelResponse" $ do
    it "roundtrips correctly (no session_id)" $ do
      let r = ModelResponse "The answer is 42." Nothing
      decode (encode r) `shouldBe` Just r

    it "roundtrips correctly (with session_id)" $ do
      let r = ModelResponse "hi" (Just "sess-abc")
      decode (encode r) `shouldBe` Just r

    it "uses 'text' as the JSON key" $ do
      encode (ModelResponse "hi" Nothing) `shouldBe` "{\"text\":\"hi\"}"

    it "includes session_id in JSON when present" $ do
      let encoded = encode (ModelResponse "hi" (Just "s1"))
      eitherDecode encoded `shouldBe` Right (ModelResponse "hi" (Just "s1"))

  describe "StreamToken" $ do
    it "roundtrips a mid-stream token" $ do
      let t = StreamToken "hello" False
      decode (encode t) `shouldBe` Just t

    it "roundtrips the done sentinel" $ do
      let t = StreamToken "" True
      decode (encode t) `shouldBe` Just t

    it "uses 'token' and 'done' as JSON keys" $ do
      case decode (encode (StreamToken "hi" False)) of
        Just (Object m) -> do
          KM.lookup "token" m `shouldBe` Just (String "hi")
          KM.lookup "done"  m `shouldBe` Just (Bool False)
        _ -> expectationFailure "expected JSON object"
