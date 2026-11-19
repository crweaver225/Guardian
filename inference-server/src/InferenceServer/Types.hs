{-# OPTIONS_GHC -Wno-unrecognised-pragmas #-}
{-# HLINT ignore "Use newtype instead of data" #-}
module InferenceServer.Types
  ( ModelRequest (..)
  , ModelResponse (..)
  , StreamToken (..)
  , ScreenRequest (..)
  , ScreeningResult (..)
  , ChatRequest (..)
  , ChatResponse (..)
  , ChatFrame (..)
  , LoadedModelInfo (..)
  ) where

import Data.Aeson (FromJSON (..), ToJSON (..), camelTo2, defaultOptions, genericParseJSON,
                   genericToJSON, object, withObject, (.=), (.:), (.:?))
import Data.Aeson.Types (Options (..))
import Data.Text (Text)
import GHC.Generics (Generic)

import InferenceServer.Prompt (Message)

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

-- ---------------------------------------------------------------------------
-- Message-based endpoints (/chat, /chat/stream, /judge/chat)
-- ---------------------------------------------------------------------------

-- | A conversation to continue. The server renders it with the model's own
-- prompt format; callers never send special tokens.
data ChatRequest = ChatRequest
  { crMessages    :: [Message]
  , crMaxTokens   :: Maybe Int
  , crTemperature :: Maybe Double
  , crSessionId   :: Maybe Text  -- ^ KV-cache session (/chat only)
  } deriving (Show, Eq)

instance FromJSON ChatRequest where
  parseJSON = withObject "ChatRequest" $ \o ->
    ChatRequest
      <$> o .:  "messages"
      <*> o .:? "max_tokens"
      <*> o .:? "temperature"
      <*> o .:? "session_id"

instance ToJSON ChatRequest where
  toJSON r = object $
    [ "messages" .= crMessages r ]
    <> maybe [] (\v -> ["max_tokens"  .= v]) (crMaxTokens r)
    <> maybe [] (\v -> ["temperature" .= v]) (crTemperature r)
    <> maybe [] (\v -> ["session_id"  .= v]) (crSessionId r)

-- | The model's reply, already split into answer and reasoning trace.
data ChatResponse = ChatResponse
  { chText      :: Text        -- ^ the answer, reasoning removed
  , chReasoning :: Maybe Text  -- ^ the reasoning trace, for reasoning models
  , chSessionId :: Maybe Text
  , chFormat    :: Text        -- ^ id of the prompt format used
  } deriving (Show, Eq)

instance ToJSON ChatResponse where
  toJSON r = object $
    [ "text" .= chText r, "format" .= chFormat r ]
    <> maybe [] (\v -> ["reasoning"  .= v]) (chReasoning r)
    <> maybe [] (\v -> ["session_id" .= v]) (chSessionId r)

instance FromJSON ChatResponse where
  parseJSON = withObject "ChatResponse" $ \o ->
    ChatResponse
      <$> o .:  "text"
      <*> o .:? "reasoning"
      <*> o .:? "session_id"
      <*> o .:  "format"

-- | One NDJSON frame of /chat/stream. @section@ is "reasoning" or "answer".
-- The last frame has @done = true@ and, if generation failed, an @error@.
data ChatFrame = ChatFrame
  { cfToken   :: Text
  , cfSection :: Maybe Text
  , cfDone    :: Bool
  , cfError   :: Maybe Text
  } deriving (Show, Eq)

instance ToJSON ChatFrame where
  toJSON f = object $
    [ "token" .= cfToken f, "done" .= cfDone f ]
    <> maybe [] (\v -> ["section" .= v]) (cfSection f)
    <> maybe [] (\v -> ["error"   .= v]) (cfError f)

instance FromJSON ChatFrame where
  parseJSON = withObject "ChatFrame" $ \o ->
    ChatFrame
      <$> o .:  "token"
      <*> o .:? "section"
      <*> o .:  "done"
      <*> o .:? "error"

-- | A model currently loaded in the server, as reported by GET /models/loaded.
data LoadedModelInfo = LoadedModelInfo
  { lmiRole         :: Text        -- ^ "main", "judge" or "guard"
  , lmiPath         :: FilePath
  , lmiFormat       :: Maybe Text  -- ^ prompt format id (not used for the guard)
  , lmiFormatSource :: Maybe Text  -- ^ how the format was chosen
  , lmiReasoning    :: Bool        -- ^ whether the format has a reasoning block
  } deriving (Show, Eq)

instance ToJSON LoadedModelInfo where
  toJSON i = object
    [ "role"          .= lmiRole i
    , "path"          .= lmiPath i
    , "format"        .= lmiFormat i
    , "format_source" .= lmiFormatSource i
    , "reasoning"     .= lmiReasoning i
    ]
