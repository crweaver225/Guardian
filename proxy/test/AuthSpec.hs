module AuthSpec (spec) where

import qualified Data.ByteString         as BS
import qualified Data.CaseInsensitive    as CI
import           Data.Text               (Text)
import qualified Data.Text               as T
import qualified Data.Text.Encoding      as TE
import           Database.SQLite.Simple  (close, open)
import           Network.Wai             (Request, defaultRequest, requestHeaders)
import           Servant                 (Handler, ServerError, runHandler)
import           Test.Hspec

import           Proxy.Auth
import           Proxy.Migrate           (allMigrations, runMigrations)

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

encodeUtf8T :: Text -> BS.ByteString
encodeUtf8T = TE.encodeUtf8

execHandler :: Handler a -> IO a
execHandler h = do
  result <- runHandler h
  case result of
    Left e  -> fail ("Handler threw: " ++ show e)
    Right a -> return a

tryHandler :: Handler a -> IO (Either ServerError a)
tryHandler = runHandler

mkReq :: [(CI.CI BS.ByteString, BS.ByteString)] -> Request
mkReq hdrs = defaultRequest { requestHeaders = hdrs }

-- ---------------------------------------------------------------------------
-- Specs
-- ---------------------------------------------------------------------------

spec :: Spec
spec = describe "Proxy.Auth" $ do

  describe "generateApiKey" $ do
    it "produces a non-empty string" $ do
      key <- generateApiKey
      T.null key `shouldBe` False

    it "produces a key longer than 30 characters" $ do
      key <- generateApiKey
      T.length key `shouldSatisfy` (> 30)

    it "produces different keys each call" $ do
      k1 <- generateApiKey
      k2 <- generateApiKey
      k1 `shouldNotBe` k2

  describe "hashApiKey / verifyApiKey" $ do
    it "round-trips: verify succeeds for correct key" $ do
      key  <- generateApiKey
      hash <- hashApiKey key
      verifyApiKey key hash `shouldBe` True

    it "verify fails for wrong key" $ do
      key   <- generateApiKey
      other <- generateApiKey
      hash  <- hashApiKey key
      verifyApiKey other hash `shouldBe` False

    it "verify fails for tampered hash" $ do
      key <- generateApiKey
      verifyApiKey key "not_a_real_hash" `shouldBe` False

  describe "authenticateRequest" $ do
    it "returns Just 'anonymous' when no auth header present" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      result <- authenticateRequest conn (mkReq [])
      result `shouldBe` Just "anonymous"
      close conn

    it "returns Nothing for an invalid X-API-Key" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      let req = mkReq [(CI.mk "x-api-key", "totally-invalid-key")]
      result <- authenticateRequest conn req
      result `shouldBe` Nothing
      close conn

    it "resolves a valid X-API-Key to the user's id" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      rr <- execHandler (registerUser conn (RegisterRequest "alice" "alice@x.com" "pw"))
      let req = mkReq [(CI.mk "x-api-key", encodeUtf8T (rrApiKey rr))]
      result <- authenticateRequest conn req
      result `shouldBe` Just (rrUserId rr)
      close conn

    it "resolves a valid Authorization: Bearer key" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      rr <- execHandler (registerUser conn (RegisterRequest "bob" "bob@x.com" "pw"))
      let bearerVal = encodeUtf8T ("Bearer " <> rrApiKey rr)
          req       = mkReq [(CI.mk "authorization", bearerVal)]
      result <- authenticateRequest conn req
      result `shouldBe` Just (rrUserId rr)
      close conn

    it "returns Nothing for a tampered key" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      rr <- execHandler (registerUser conn (RegisterRequest "carol" "carol@x.com" "pw"))
      let tampered = rrApiKey rr <> "X"
          req      = mkReq [(CI.mk "x-api-key", encodeUtf8T tampered)]
      result <- authenticateRequest conn req
      result `shouldBe` Nothing
      close conn

  describe "registerUser" $ do
    it "fails with 409 when username already taken" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      _ <- execHandler (registerUser conn (RegisterRequest "dave" "dave@x.com" "pw"))
      result <- tryHandler (registerUser conn (RegisterRequest "dave" "dave2@x.com" "pw"))
      result `shouldSatisfy` isLeft
      close conn

    it "fails with 409 when email already taken" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      _ <- execHandler (registerUser conn (RegisterRequest "eve" "eve@x.com" "pw"))
      result <- tryHandler (registerUser conn (RegisterRequest "eve2" "eve@x.com" "pw"))
      result `shouldSatisfy` isLeft
      close conn

  describe "reissueToken" $ do
    it "returns a new key when old key is valid" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      rr     <- execHandler (registerUser conn (RegisterRequest "frank" "frank@x.com" "pw"))
      tokRes <- execHandler (reissueToken conn (TokenRequest "frank" (rrApiKey rr)))
      tokApiKey tokRes `shouldNotBe` rrApiKey rr
      close conn

    it "new key actually works for auth" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      rr     <- execHandler (registerUser conn (RegisterRequest "grace" "grace@x.com" "pw"))
      tokRes <- execHandler (reissueToken conn (TokenRequest "grace" (rrApiKey rr)))
      let req = mkReq [(CI.mk "x-api-key", encodeUtf8T (tokApiKey tokRes))]
      result <- authenticateRequest conn req
      result `shouldBe` Just (rrUserId rr)
      close conn

    it "old key no longer works after re-issue" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      rr <- execHandler (registerUser conn (RegisterRequest "henry" "henry@x.com" "pw"))
      _  <- execHandler (reissueToken conn (TokenRequest "henry" (rrApiKey rr)))
      let req = mkReq [(CI.mk "x-api-key", encodeUtf8T (rrApiKey rr))]
      result <- authenticateRequest conn req
      result `shouldBe` Nothing
      close conn

    it "rejects re-issue with wrong old key" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      _ <- execHandler (registerUser conn (RegisterRequest "ida" "ida@x.com" "pw"))
      result <- tryHandler (reissueToken conn (TokenRequest "ida" "wrong-key"))
      result `shouldSatisfy` isLeft
      close conn

-- ---------------------------------------------------------------------------
-- Utility
-- ---------------------------------------------------------------------------

isLeft :: Either a b -> Bool
isLeft (Left _) = True
isLeft _        = False
