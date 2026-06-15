module Proxy.AuthMiddleware
  ( authMiddleware
  ) where

import           Data.Aeson              (encode, object, (.=))
import qualified Data.CaseInsensitive    as CI
import           Data.Maybe              (fromMaybe)
import           Data.Text               (Text)
import qualified Data.Text.Encoding      as TE
import           Database.SQLite.Simple  (Connection)
import           Network.HTTP.Types      (hContentType, status401)
import           Network.Wai             (Application, requestHeaders, responseLBS)

import           Proxy.Auth              (authenticateRequest)

-- | WAI middleware that resolves API key → user_id and injects it as the
-- "x-guardian-uid" response header consumed by servant's UidHdr combinator.
-- When require_auth is True, requests with no key or an invalid key get 401.
authMiddleware :: Bool -> Connection -> Application -> Application
authMiddleware requireAuth conn app req respond = do
  mUid <- authenticateRequest conn req
  case mUid of
    Nothing | requireAuth ->
      -- Key provided but not found in DB, and auth is enforced — 401
      reject401 "invalid API key"
    Just uid | uid == "anonymous" && requireAuth ->
      -- No key provided and auth is enforced — 401
      reject401 "authentication required"
    _ -> do
      -- Auth not enforced, or key resolved successfully — pass through.
      -- Unrecognised keys fall back to "anonymous" when require_auth is false.
      let uid    = fromMaybe "anonymous" mUid
          hdrVal = TE.encodeUtf8 uid
          req'   = req { requestHeaders = (CI.mk "x-guardian-uid", hdrVal) : requestHeaders req }
      app req' respond
  where
    reject401 msg =
      respond $ responseLBS status401
        [(hContentType, "application/json")]
        (encode (object ["error" .= (msg :: Text)]))
