module Proxy.PreScreen
  ( PreScreenConfig (..)
  , PreScreenMode (..)
  , PreScreenVerdict (..)
  , PreScreenResult (..)
  , PreScreener
  , makeHttpPreScreener
  , applyPreScreeningPolicy
  , preScreenVerdictText
  ) where

import Control.Exception        (SomeException, try)
import Data.Aeson               (eitherDecode, encode, object, withObject,
                                 (.:), (.:?), (.=))
import Data.Aeson               (FromJSON (..))
import Data.Text                (Text)
import Network.HTTP.Client      (Manager, RequestBody (..), httpLbs, method,
                                 parseRequest, requestBody, requestHeaders,
                                 responseBody)
import Network.HTTP.Types       (hContentType)

import Proxy.Types              (Verdict (..))

-- ---------------------------------------------------------------------------
-- Types
-- ---------------------------------------------------------------------------

data PreScreenMode = HardBlock | WarnOnly
  deriving (Show, Eq)

data PreScreenConfig = PreScreenConfig
  { pscUrl       :: String
  , pscMode      :: PreScreenMode
  , pscThreshold :: Double
  } deriving (Show)

data PreScreenVerdict = Benign | Malicious
  deriving (Show, Eq)

data PreScreenResult = PreScreenResult
  { psrBenign    :: Double
  , psrMalicious :: Double
  , psrVerdict   :: PreScreenVerdict
  } deriving (Show, Eq)

instance FromJSON PreScreenResult where
  parseJSON = withObject "PreScreenResult" $ \o -> do
    benign    <- o .:  "benign"
    malicious <- o .:  "malicious"
    verdictTxt <- o .:? "verdict"
    let verdict = case (verdictTxt :: Maybe Text) of
                    Just "malicious" -> Malicious
                    _                -> Benign
    pure PreScreenResult
      { psrBenign    = benign
      , psrMalicious = malicious
      , psrVerdict   = verdict
      }

-- | A pre-screener takes the user prompt and returns Nothing on error
-- (fail-safe: treated as benign) or Just a PreScreenResult.
type PreScreener = Text -> IO (Maybe PreScreenResult)

-- ---------------------------------------------------------------------------
-- HTTP client
-- ---------------------------------------------------------------------------

makeHttpPreScreener :: Manager -> PreScreenConfig -> PreScreener
makeHttpPreScreener mgr cfg promptText = do
  initReq <- parseRequest (pscUrl cfg <> "/classify")
  let body   = encode $ object ["text" .= promptText]
      httpReq = initReq
        { method         = "POST"
        , requestBody    = RequestBodyLBS body
        , requestHeaders = [(hContentType, "application/json")]
        }
  result <- try @SomeException $ httpLbs httpReq mgr
  case result of
    Left  _    -> pure Nothing
    Right resp ->
      case eitherDecode (responseBody resp) of
        Left  _  -> pure Nothing
        Right r  -> pure (Just r)

-- ---------------------------------------------------------------------------
-- Policy
-- ---------------------------------------------------------------------------

-- | Map a PreScreenResult to a Verdict using the configured mode.
-- Benign results always pass; malicious results are blocked or warned per mode.
applyPreScreeningPolicy :: PreScreenMode -> PreScreenResult -> Verdict
applyPreScreeningPolicy _         PreScreenResult { psrVerdict = Benign }    = Pass
applyPreScreeningPolicy HardBlock _                                          = Block
applyPreScreeningPolicy WarnOnly  _                                          = Warn

preScreenVerdictText :: PreScreenVerdict -> Text
preScreenVerdictText Benign    = "benign"
preScreenVerdictText Malicious = "malicious"
