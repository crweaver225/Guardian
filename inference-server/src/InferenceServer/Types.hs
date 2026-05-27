{-# OPTIONS_GHC -Wno-unrecognised-pragmas #-}
{-# HLINT ignore "Use newtype instead of data" #-}
module InferenceServer.Types
  ( ModelRequest (..)
  , ModelResponse (..)
  , StreamToken (..)
  ) where

import Data.Aeson (FromJSON (..), ToJSON (..), camelTo2, defaultOptions, genericParseJSON,
                   genericToJSON, object, withObject, (.=), (.:))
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
  } deriving (Show, Eq, Generic)

instance FromJSON ModelRequest where parseJSON = genericParseJSON snakeOptions
instance ToJSON   ModelRequest where toJSON    = genericToJSON   snakeOptions

data ModelResponse = ModelResponse
  { responseText :: Text
  } deriving (Show, Eq, Generic)

instance FromJSON ModelResponse where
  parseJSON = withObject "ModelResponse" $ \o -> ModelResponse <$> o .: "text"

instance ToJSON ModelResponse where
  toJSON (ModelResponse t) = object ["text" .= t]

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
