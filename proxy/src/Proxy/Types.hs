{-# LANGUAGE LambdaCase #-}
{-# OPTIONS_GHC -Wno-unrecognised-pragmas #-}
{-# HLINT ignore "Use newtype instead of data" #-}
module Proxy.Types
  ( ModelRequest (..)
  , ModelResponse (..)
  , AuditRecord (..)
  , AgentAuditRecord (..)
  , StreamToken (..)
  , Verdict (..)
  , FilterResult (..)
  , ScreeningResult (..)
  , ChatTemplate (..)
  , ChatRole (..)
  , ChatMessage (..)
  , ChatRequest (..)
  , ChatResponse (..)
  , UserId
  , UserProfile (..)
  , verdictText
  , screeningResultText
  ) where

import           Data.Aeson       (FromJSON (..), ToJSON (..), Value, camelTo2,
                                   defaultOptions, genericParseJSON, genericToJSON,
                                   object, withObject, withText, (.:), (.:?), (.=))
import           Data.Aeson.Types (Options (..))
import           Data.Text        (Text)
import qualified Data.Text        as T
import           GHC.Generics     (Generic)

snakeOptions :: Options
snakeOptions = defaultOptions { fieldLabelModifier = camelTo2 '_' }

data ModelRequest = ModelRequest
  { prompt           :: Text
  , model            :: Maybe Text
  , maxTokens        :: Maybe Int
  , temperature      :: Maybe Double
  , includeReasoning :: Maybe Bool   -- include <think> trace in response
  , sessionId        :: Maybe Text   -- KV-cache session ID forwarded to inference server
  } deriving (Show, Eq, Generic)

instance FromJSON ModelRequest where
  parseJSON = genericParseJSON snakeOptions
instance ToJSON   ModelRequest where
  toJSON    = genericToJSON   snakeOptions

data ModelResponse = ModelResponse
  { responseText      :: Text
  , responseReasoning :: Maybe Text  -- chain-of-thought trace, only when requested
  , responseSessionId :: Maybe Text  -- KV-cache session ID returned by inference server
  } deriving (Show, Eq, Generic)

instance FromJSON ModelResponse where
  parseJSON = withObject "ModelResponse" $ \o ->
    ModelResponse
      <$> o .:  "text"
      <*> o .:? "reasoning_trace"
      <*> o .:? "session_id"

instance ToJSON ModelResponse where
  toJSON r = object $
    ["text" .= responseText r]
    <> maybe [] (\t -> ["reasoning_trace" .= t]) (responseReasoning r)
    <> maybe [] (\s -> ["session_id"      .= s]) (responseSessionId r)

data Verdict = Pass | Block | Warn
  deriving (Show, Eq, Ord, Generic)

instance ToJSON Verdict where
  toJSON Pass  = "pass"
  toJSON Block = "block"
  toJSON Warn  = "warn"

instance FromJSON Verdict where
  parseJSON = withText "Verdict" $ \t -> case t of
    "pass"  -> pure Pass
    "block" -> pure Block
    "warn"  -> pure Warn
    v       -> fail ("unknown verdict: " <> T.unpack v)

verdictText :: Verdict -> Text
verdictText Pass  = "pass"
verdictText Block = "block"
verdictText Warn  = "warn"

data FilterResult = FilterResult
  { frVerdict     :: Verdict
  , frRuleId      :: Maybe Text
  , frExplanation :: Maybe Text
  } deriving (Show, Eq, Generic)

instance ToJSON FilterResult where
  toJSON fr = object
    [ "verdict"     .= frVerdict fr
    , "rule_id"     .= frRuleId fr
    , "explanation" .= frExplanation fr
    ]

data ScreeningResult = ScreeningResult
  { ssrSafe     :: Bool
  , ssrCategory :: Maybe Text
  } deriving (Show, Eq, Generic)

instance FromJSON ScreeningResult where
  parseJSON = withObject "ScreeningResult" $ \o ->
    ScreeningResult <$> o .: "safe" <*> o .:? "category"

instance ToJSON ScreeningResult where
  toJSON r = object ["safe" .= ssrSafe r, "category" .= ssrCategory r]

-- | "safe" or "unsafe:S1"
screeningResultText :: ScreeningResult -> Text
screeningResultText sr
  | ssrSafe sr = "safe"
  | otherwise  = "unsafe" <> maybe "" (":" <>) (ssrCategory sr)

-- | One frame of a streaming completion response (NDJSON).
data StreamToken = StreamToken
  { tokenContent   :: Text
  , tokenDone      :: Bool
  , tokenError     :: Maybe Text   -- set when a safety gate terminates the stream mid-flight
  , tokenSection   :: Maybe Text   -- "reasoning" | "answer"; set on /chat/stream when reasoning requested
  , tokenSessionId :: Maybe Text   -- set on the terminal token of /chat/stream only
  } deriving (Show, Eq, Generic)

instance FromJSON StreamToken where
  parseJSON = withObject "StreamToken" $ \o ->
    StreamToken <$> o .: "token" <*> o .: "done" <*> o .:? "error"
                <*> o .:? "section" <*> o .:? "session_id"

instance ToJSON StreamToken where
  toJSON st = object $
    [ "token" .= tokenContent st
    , "done"  .= tokenDone st
    ] <> maybe [] (\e -> ["error"      .= e]) (tokenError st)
      <> maybe [] (\s -> ["section"    .= s]) (tokenSection st)
      <> maybe [] (\s -> ["session_id" .= s]) (tokenSessionId st)

-- | Caller identity — "anonymous" for unauthenticated requests.
type UserId = Text

-- | Public user profile returned by GET /auth/me.
data UserProfile = UserProfile
  { upUserId    :: Text
  , upUsername  :: Text
  , upEmail     :: Text
  , upTier      :: Text
  , upCreatedAt :: Text
  } deriving (Show, Eq, Generic)

instance ToJSON UserProfile where
  toJSON p = object
    [ "user_id"    .= upUserId p
    , "username"   .= upUsername p
    , "email"      .= upEmail p
    , "tier"       .= upTier p
    , "created_at" .= upCreatedAt p
    ]

-- | A row in the audit log, also returned by GET /audit.
data AuditRecord = AuditRecord
  { recordId               :: Text
  , recordTimestamp        :: Text
  , recordPrompt           :: Text
  , recordModel            :: Maybe Text
  , recordMaxTokens        :: Maybe Int
  , recordTemperature      :: Maybe Double
  , recordResponse         :: Maybe Text
  , recordLatencyMs        :: Maybe Int
  , recordFilterVerdict    :: Maybe Text
  , recordFilterRuleId     :: Maybe Text
  , recordScreeningResult  :: Maybe Text
  , recordPreScreenVerdict :: Maybe Text
  , recordCodeGuardResult  :: Maybe Text
  , recordReasoningTrace   :: Maybe Text  -- <think> trace extracted from model output
  , recordJudgeResult      :: Maybe Text  -- Gate 5 LLM judge verdict
  , recordMessageCount     :: Maybe Int   -- number of turns for /chat requests
  , recordUserId           :: Maybe Text  -- authenticated caller (Phase 13)
  } deriving (Show, Eq, Generic)

instance ToJSON AuditRecord where
  toJSON = genericToJSON snakeOptions { fieldLabelModifier = camelTo2 '_' . drop 6 }

-- ---------------------------------------------------------------------------
-- Chat types (Phase 12)
-- ---------------------------------------------------------------------------

-- | Which model family's special tokens to use when formatting chat turns.
data ChatTemplate
  = DeepSeekR1   -- ^ DeepSeek-R1 and its distills (Qwen / Llama base)
  | Llama2       -- ^ Meta Llama 2 chat models ([INST]/[/INST] format)
  | Llama3       -- ^ Meta Llama 3.x instruction-tuned models
  | Phi4         -- ^ Microsoft Phi-4 Reasoning
  deriving (Show, Eq)

instance FromJSON ChatTemplate where
  parseJSON = withText "ChatTemplate" $ \case
    "deepseek-r1" -> pure DeepSeekR1
    "llama2"      -> pure Llama2
    "llama3"      -> pure Llama3
    "phi4"        -> pure Phi4
    other         -> fail $ "Unknown chat_template: " <> T.unpack other
                         <> " (supported: deepseek-r1, llama2, llama3, phi4)"

instance ToJSON ChatTemplate where
  toJSON DeepSeekR1 = "deepseek-r1"
  toJSON Llama2     = "llama2"
  toJSON Llama3     = "llama3"
  toJSON Phi4       = "phi4"

data ChatRole = RoleUser | RoleAssistant | RoleSystem
  deriving (Show, Eq, Generic)

instance FromJSON ChatRole where
  parseJSON = withText "ChatRole" $ \case
    "user"      -> pure RoleUser
    "assistant" -> pure RoleAssistant
    "system"    -> pure RoleSystem
    other       -> fail $ "Unknown role: " <> T.unpack other

instance ToJSON ChatRole where
  toJSON RoleUser      = "user"
  toJSON RoleAssistant = "assistant"
  toJSON RoleSystem    = "system"

data ChatMessage = ChatMessage
  { chatRole    :: ChatRole
  , chatContent :: Text
  } deriving (Show, Eq, Generic)

instance FromJSON ChatMessage where
  parseJSON = withObject "ChatMessage" $ \o ->
    ChatMessage <$> o .: "role" <*> o .: "content"

instance ToJSON ChatMessage where
  toJSON m = object [ "role" .= chatRole m, "content" .= chatContent m ]

data ChatRequest = ChatRequest
  { chatMessages         :: [ChatMessage]
  , chatModel            :: Maybe Text
  , chatMaxTokens        :: Maybe Int
  , chatTemperature      :: Maybe Double
  , chatIncludeReason    :: Maybe Bool
  , chatTemplateOverride :: Maybe ChatTemplate  -- overrides chat_template in config.yaml
  , chatSessionId        :: Maybe Text          -- KV-cache session ID for turn resumption
  } deriving (Show, Eq, Generic)

instance FromJSON ChatRequest where
  parseJSON = withObject "ChatRequest" $ \o ->
    ChatRequest
      <$> o .:  "messages"
      <*> o .:? "model"
      <*> o .:? "max_tokens"
      <*> o .:? "temperature"
      <*> o .:? "include_reasoning"
      <*> o .:? "chat_template"
      <*> o .:? "session_id"

instance ToJSON ChatRequest where
  toJSON r = object
    [ "messages"          .= chatMessages r
    , "model"             .= chatModel r
    , "max_tokens"        .= chatMaxTokens r
    , "temperature"       .= chatTemperature r
    , "include_reasoning" .= chatIncludeReason r
    , "chat_template"     .= chatTemplateOverride r
    , "session_id"        .= chatSessionId r
    ]

data ChatResponse = ChatResponse
  { chatResponseMessage    :: ChatMessage
  , chatReasoningTrace     :: Maybe Text
  , chatResponseSessionId  :: Maybe Text  -- KV-cache session ID; include in next request to resume
  } deriving (Show, Eq, Generic)

instance FromJSON ChatResponse where
  parseJSON = withObject "ChatResponse" $ \o ->
    ChatResponse
      <$> o .:  "message"
      <*> o .:? "reasoning_trace"
      <*> o .:? "session_id"

instance ToJSON ChatResponse where
  toJSON r = object $
    [ "message" .= chatResponseMessage r ]
    <> maybe [] (\t -> ["reasoning_trace" .= t]) (chatReasoningTrace r)
    <> maybe [] (\s -> ["session_id"      .= s]) (chatResponseSessionId r)

-- | A row in the agent_runs audit table.
-- steps and termination are JSON Values — stored as TEXT in SQLite,
-- returned as embedded JSON objects/arrays in the API response.
data AgentAuditRecord = AgentAuditRecord
  { aarId             :: Text
  , aarTimestamp      :: Text
  , aarPrompt         :: Text
  , aarModel          :: Maybe Text
  , aarIterations     :: Int
  , aarTermination    :: Value
  , aarFinalText      :: Maybe Text
  , aarLatencyMs      :: Int
  , aarSteps          :: Value
  , aarJudgeVerdicts  :: [Text]  -- per-step LLM judge results
  } deriving (Show, Eq, Generic)

aarOptions :: Options
aarOptions = defaultOptions { fieldLabelModifier = camelTo2 '_' . drop 3 }
-- aarId → drop 3 → "Id" → camelTo2 '_' → "id"
-- aarFinalText → drop 3 → "FinalText" → camelTo2 '_' → "final_text"

instance ToJSON AgentAuditRecord where
  toJSON = genericToJSON aarOptions
