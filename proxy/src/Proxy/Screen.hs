module Proxy.Screen
  ( ScreenConfig (..)
  , ScreenMode (..)
  , Screener
  , makeHttpScreener
  , applyScreeningPolicy
  ) where

import           Control.Exception   (SomeException, try)
import           Data.Aeson          (eitherDecode, encode, object, (.=))
import           Data.Text           (Text)
import           Network.HTTP.Client        (Manager, RequestBody (..), httpLbs,
                                             method, parseRequest, requestBody,
                                             requestHeaders, responseBody)
import           Network.HTTP.Types         (hContentType)

import           Proxy.Types                (ScreeningResult (..), Verdict (..))

data ScreenMode = WarnOnly | HardBlock
  deriving (Show, Eq)

data ScreenConfig = ScreenConfig
  { scUrl  :: String
  , scMode :: ScreenMode
  } deriving (Show)

-- | A screener takes a user prompt and a model response, and returns
-- Nothing on error (fail-safe: treated as pass) or Just a ScreeningResult.
type Screener = Text -> Text -> IO (Maybe ScreeningResult)

-- | Build a Screener that calls the inference server's POST /screen endpoint.
makeHttpScreener :: Manager -> ScreenConfig -> Screener
makeHttpScreener mgr cfg promptText responseText = do
  initReq <- parseRequest (scUrl cfg <> "/screen")
  let body  = encode $ object ["prompt" .= promptText, "response" .= responseText]
      httpReq = initReq
        { method         = "POST"
        , requestBody    = RequestBodyLBS body
        , requestHeaders = [(hContentType, "application/json")]
        }
  result <- try @SomeException $ httpLbs httpReq mgr
  case result of
    Left _     -> pure Nothing
    Right resp ->
      case eitherDecode (responseBody resp) of
        Left  _  -> pure Nothing
        Right sr -> pure (Just sr)

-- | Map a ScreeningResult to a Verdict using the configured mode.
-- Safe results always pass. Unsafe results are blocked or warned per mode.
applyScreeningPolicy :: ScreenMode -> ScreeningResult -> Verdict
applyScreeningPolicy _         ScreeningResult { ssrSafe = True }  = Pass
applyScreeningPolicy HardBlock _                                   = Block
applyScreeningPolicy WarnOnly  _                                   = Warn
