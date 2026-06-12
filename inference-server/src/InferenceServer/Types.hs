{-# OPTIONS_GHC -Wno-unrecognised-pragmas #-}
{-# HLINT ignore "Use newtype instead of data" #-}
module InferenceServer.Types
  ( ModelRequest (..)
  , ModelResponse (..)
  , StreamToken (..)
  , ScreenRequest (..)
  , ScreeningResult (..)
  ) where

import Data.Aeson (FromJSON (..), ToJSON (..), camelTo2, defaultOptions, genericParseJSON,
                   genericToJSON, object, withObject, (.=), (.:), (.:?))
import Data.Aeson.Types (Options (..))
import Data.Text (Text)
import GHC.Generics (Generic)

snakeOptions :: Options
snakeOptions = defaultOptions { fieldLabelModifier = camelTo2 '_' }

data ModelRequest = ModelRequest
  { prompt      :: Text
  , model       :: Maybe Text
  , maxTokens   :: Maybe Int
  , temperature :: Maybe Double
  , sessionId   :: Maybe Text  -- KV-cache session ID; Nothing = no session
  } deriving (Show, Eq, Generic)

instance FromJSON ModelRequest where parseJSON = genericParseJSON snakeOptions
instance ToJSON   ModelRequest where toJSON    = genericToJSON   snakeOptions

data ModelResponse = ModelResponse
  { responseText      :: Text
  , responseSessionId :: Maybe Text  -- session ID allocated/reused for this request
  } deriving (Show, Eq, Generic)

instance FromJSON ModelResponse where
  parseJSON = withObject "ModelResponse" $ \o ->
    ModelResponse <$> o .: "text" <*> o .:? "session_id"

instance ToJSON ModelResponse where
  toJSON r = object $
    [ "text" .= responseText r ]
    <> maybe [] (\s -> ["session_id" .= s]) (responseSessionId r)

data ScreenRequest = ScreenRequest
  { screenPrompt    :: Text
  , screenResponse  :: Text
  } deriving (Show, Eq, Generic)

instance FromJSON ScreenRequest where
  parseJSON = withObject "ScreenRequest" $ \o ->
    ScreenRequest <$> o .: "prompt" <*> o .: "response"

instance ToJSON ScreenRequest where
  toJSON r = object ["prompt" .= screenPrompt r, "response" .= screenResponse r]

data ScreeningResult = ScreeningResult
  { srSafe     :: Bool
  , srCategory :: Maybe Text
  } deriving (Show, Eq, Generic)

instance FromJSON ScreeningResult where
  parseJSON = withObject "ScreeningResult" $ \o ->
    ScreeningResult <$> o .: "safe" <*> o .:? "category"

instance ToJSON ScreeningResult where
  toJSON r = object ["safe" .= srSafe r, "category" .= srCategory r]

-- | One frame of a streaming completion response (NDJSON).
-- The final frame has @tokenDone = True@ and an empty @tokenContent@.
data StreamToken = StreamToken
  { tokenContent :: Text
  , tokenDone    :: Bool
  } deriving (Show, Eq, Generic)

instance ToJSON StreamToken where
  toJSON st = object ["token" .= tokenContent st, "done" .= tokenDone st]

instance FromJSON StreamToken where
  parseJSON = withObject "StreamToken" $ \o ->
    StreamToken <$> o .: "token" <*> o .: "done"
