{-# OPTIONS_GHC -Wno-unrecognised-pragmas #-}
{-# HLINT ignore "Use newtype instead of data" #-}
module Proxy.Types
  ( ModelRequest (..)
  , ModelResponse (..)
  , AuditRecord (..)
  , StreamToken (..)
  ) where

import           Data.Aeson       (FromJSON (..), ToJSON (..), camelTo2, defaultOptions,
                                   genericParseJSON, genericToJSON, object, withObject, (.:), (.=))
import           Data.Aeson.Types (Options (..))
import           Data.Text        (Text)
import           GHC.Generics     (Generic)

snakeOptions :: Options
snakeOptions = defaultOptions { fieldLabelModifier = camelTo2 '_' }

-- | Incoming request from a caller, forwarded to the model server.
data ModelRequest = ModelRequest
  { prompt      :: Text
  , model       :: Maybe Text
  , maxTokens   :: Maybe Int
  , temperature :: Maybe Double
  } deriving (Show, Eq, Generic)

instance FromJSON ModelRequest where
  parseJSON = genericParseJSON snakeOptions
instance ToJSON   ModelRequest where
  toJSON    = genericToJSON   snakeOptions

-- | Response returned by the model server and passed back to the caller.
data ModelResponse = ModelResponse { responseText :: Text }
  deriving (Show, Eq, Generic)

instance FromJSON ModelResponse where
  parseJSON = withObject "ModelResponse" $ \o -> ModelResponse <$> o .: "text"

instance ToJSON ModelResponse where
  toJSON (ModelResponse t) = object ["text" .= t]

-- | A row in the audit log, also returned by GET /audit.
data AuditRecord = AuditRecord
  { recordId          :: Text
  , recordTimestamp   :: Text
  , recordPrompt      :: Text
  , recordModel       :: Maybe Text
  , recordMaxTokens   :: Maybe Int
  , recordTemperature :: Maybe Double
  , recordResponse    :: Maybe Text
  , recordLatencyMs   :: Maybe Int
  } deriving (Show, Eq, Generic)

instance ToJSON AuditRecord where
  toJSON = genericToJSON snakeOptions { fieldLabelModifier = drop 6 . camelTo2 '_' }

-- | One frame of a streaming completion response (NDJSON).
-- The final frame has @tokenDone = True@ and an empty @tokenContent@.
data StreamToken = StreamToken
  { tokenContent :: Text
  , tokenDone    :: Bool
  } deriving (Show, Eq, Generic)

instance FromJSON StreamToken where
  parseJSON = withObject "StreamToken" $ \o ->
    StreamToken <$> o .: "token" <*> o .: "done"

instance ToJSON StreamToken where
  toJSON st = object ["token" .= tokenContent st, "done" .= tokenDone st]
