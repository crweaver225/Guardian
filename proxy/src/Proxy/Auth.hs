module Proxy.Auth
  ( RegisterRequest (..)
  , RegisterResponse (..)
  , TokenRequest (..)
  , TokenResponse (..)
  , generateApiKey
  , hashApiKey
  , verifyApiKey
  , authenticateRequest
  , registerUser
  , reissueToken
  , getUserProfile
  ) where

import           Control.Exception           (SomeException, try)
import           Control.Monad.IO.Class      (liftIO)
import qualified Crypto.Hash                 as Hash
import qualified Crypto.KDF.BCrypt           as BCrypt
import           Data.Aeson                  (FromJSON (..), ToJSON (..), object,
                                              withObject, (.:), (.=))
import qualified Data.ByteArray              as BA
import qualified Data.ByteString             as BS
import qualified Data.ByteString.Base64.URL  as Base64URL
import qualified Data.CaseInsensitive        as CI
import           Data.Text                   (Text)
import qualified Data.Text                   as T
import qualified Data.Text.Encoding          as TE
import           Data.Time                   (getCurrentTime, formatTime,
                                              defaultTimeLocale)
import           Database.SQLite.Simple      (Connection, FromRow (..), Only (..),
                                              execute, field, query)
import           Data.UUID.V4                (nextRandom)
import           Data.UUID                   (toText)
import           Network.HTTP.Types          (RequestHeaders)
import           Network.Wai                 (Request, requestHeaders)
import           Servant                     (Handler, err401, err404, err409,
                                              throwError)

import           Proxy.Types                 (UserProfile (..), UserId)

-- ---------------------------------------------------------------------------
-- Request / response types
-- ---------------------------------------------------------------------------

data RegisterRequest = RegisterRequest
  { regUsername :: Text
  , regEmail    :: Text
  , regPassword :: Text   -- stored as bcrypt hash of the *api_key*, not the password;
                          -- used only to authenticate /auth/token re-issue requests
  } deriving (Show, Eq)

instance FromJSON RegisterRequest where
  parseJSON = withObject "RegisterRequest" $ \o ->
    RegisterRequest <$> o .: "username" <*> o .: "email" <*> o .: "password"

data RegisterResponse = RegisterResponse
  { rrUserId :: Text
  , rrApiKey :: Text
  } deriving (Show, Eq)

instance ToJSON RegisterResponse where
  toJSON r = object ["user_id" .= rrUserId r, "api_key" .= rrApiKey r]

data TokenRequest = TokenRequest
  { trUsername :: Text
  , trApiKey   :: Text   -- existing API key used to authenticate the re-issue
  } deriving (Show, Eq)

instance FromJSON TokenRequest where
  parseJSON = withObject "TokenRequest" $ \o ->
    TokenRequest <$> o .: "username" <*> o .: "api_key"

data TokenResponse = TokenResponse
  { tokApiKey :: Text
  } deriving (Show, Eq)

instance ToJSON TokenResponse where
  toJSON r = object ["api_key" .= tokApiKey r]

-- ---------------------------------------------------------------------------
-- Internal stored-user row
-- ---------------------------------------------------------------------------

data StoredUser = StoredUser
  { suId         :: Text
  , suUsername   :: Text
  , suEmail      :: Text
  , suApiKeyHash :: Text
  , suTier       :: Text
  , suCreatedAt  :: Text
  }

instance FromRow StoredUser where
  fromRow = StoredUser <$> field <*> field <*> field <*> field <*> field <*> field

-- ---------------------------------------------------------------------------
-- Key generation and hashing
-- ---------------------------------------------------------------------------

-- | Generate a 32-byte cryptographically random API key, base64url-encoded.
-- Combines two UUID v4 values (each from OS entropy) for simplicity —
-- the resulting string is 86+ chars of high entropy.
generateApiKey :: IO Text
generateApiKey = do
  uid1 <- nextRandom
  uid2 <- nextRandom
  let raw     = TE.encodeUtf8 (toText uid1 <> toText uid2)
      encoded = Base64URL.encodeUnpadded raw
  pure (TE.decodeUtf8 encoded)

-- | Bcrypt-hash an API key at cost factor 10.
-- We SHA-256 the key before BCrypt to avoid the 72-byte truncation issue.
hashApiKey :: Text -> IO Text
hashApiKey key = do
  let sha256 = sha256Bytes key
  hashed <- BCrypt.hashPassword 10 sha256
  pure (TE.decodeUtf8 (BA.convert (hashed :: BS.ByteString)))

-- | Verify a plaintext API key against a stored bcrypt hash.
verifyApiKey :: Text -> Text -> Bool
verifyApiKey provided storedHash =
  BCrypt.validatePassword
    (sha256Bytes provided)
    (BA.convert (TE.encodeUtf8 storedHash) :: BS.ByteString)

sha256Bytes :: Text -> BS.ByteString
sha256Bytes t =
  BA.convert (Hash.hashWith Hash.SHA256 (TE.encodeUtf8 t) :: Hash.Digest Hash.SHA256)

-- ---------------------------------------------------------------------------
-- Request authentication
-- ---------------------------------------------------------------------------

-- | Extract and verify the API key from request headers.
-- Accepts X-API-Key or Authorization: Bearer <key>.
-- Returns (Just "anonymous") when no key is present (caller decides whether to allow).
-- Returns Nothing when a key is present but invalid (caller should 401).
authenticateRequest :: Connection -> Request -> IO (Maybe UserId)
authenticateRequest conn req =
  case extractKey (requestHeaders req) of
    Nothing  -> pure (Just "anonymous")
    Just key -> lookupByKey conn key

extractKey :: RequestHeaders -> Maybe Text
extractKey headers =
  case lookup (CI.mk "x-api-key") headers of
    Just v  -> Just (TE.decodeUtf8 v)
    Nothing ->
      case lookup (CI.mk "authorization") headers of
        Just v | "Bearer " `BS.isPrefixOf` v -> Just (TE.decodeUtf8 (BS.drop 7 v))
        _                                    -> Nothing

-- Linear scan over all users — fine for a local single-operator deployment.
lookupByKey :: Connection -> Text -> IO (Maybe UserId)
lookupByKey conn key = do
  rows <- query conn
    "SELECT id, username, email, api_key_hash, tier, created_at FROM users" ()
  pure $ case filter (\u -> verifyApiKey key (suApiKeyHash u)) rows of
    (u:_) -> Just (suId u)
    []    -> Nothing

-- ---------------------------------------------------------------------------
-- Auth handlers (called from Proxy.Server)
-- ---------------------------------------------------------------------------

-- | Create a new account; return the user_id and a fresh API key.
registerUser :: Connection -> RegisterRequest -> Handler RegisterResponse
registerUser conn _req = do
  userId <- liftIO (toText <$> nextRandom)
  apiKey <- liftIO generateApiKey
  keyHash <- liftIO (hashApiKey apiKey)
  now    <- liftIO getCurrentTime
  let ts = T.pack (formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ" now)
  result <- liftIO $ (try :: IO () -> IO (Either SomeException ())) $
    execute conn
      "INSERT INTO users (id, username, email, api_key_hash, tier, created_at) \
      \VALUES (?, ?, ?, ?, 'free', ?)"
      (userId, regUsername _req, regEmail _req, keyHash, ts)
  case result of
    Left _  -> throwError err409   -- UNIQUE constraint: username or email taken
    Right _ -> pure RegisterResponse { rrUserId = userId, rrApiKey = apiKey }

-- | Verify the existing API key and issue a fresh one.
reissueToken :: Connection -> TokenRequest -> Handler TokenResponse
reissueToken conn req = do
  rows <- liftIO $ query conn
    "SELECT id, username, email, api_key_hash, tier, created_at FROM users \
    \WHERE username = ?"
    (Only (trUsername req))
  case rows of
    [] -> throwError err401
    (u:_) ->
      if verifyApiKey (trApiKey req) (suApiKeyHash u)
        then do
          newKey  <- liftIO generateApiKey
          newHash <- liftIO (hashApiKey newKey)
          liftIO $ execute conn
            "UPDATE users SET api_key_hash = ? WHERE id = ?"
            (newHash, suId u)
          pure TokenResponse { tokApiKey = newKey }
        else throwError err401

-- | Return the public profile for the authenticated user.
getUserProfile :: Connection -> UserId -> Handler UserProfile
getUserProfile conn uid
  | uid == "anonymous" = throwError err401
  | otherwise = do
      rows <- liftIO $ query conn
        "SELECT id, username, email, api_key_hash, tier, created_at FROM users WHERE id = ?"
        (Only uid)
      case rows of
        [] -> throwError err404
        (u:_) -> pure UserProfile
          { upUserId    = suId u
          , upUsername  = suUsername u
          , upEmail     = suEmail u
          , upTier      = suTier u
          , upCreatedAt = suCreatedAt u
          }
