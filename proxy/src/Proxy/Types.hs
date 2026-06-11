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
  } deriving (Show, Eq, Generic)

instance FromJSON ModelRequest where
  parseJSON = genericParseJSON snakeOptions
instance ToJSON   ModelRequest where
  toJSON    = genericToJSON   snakeOptions

data ModelResponse = ModelResponse
  { responseText      :: Text
  , responseReasoning :: Maybe Text  -- chain-of-thought trace, only when requested
  } deriving (Show, Eq, Generic)

instance FromJSON ModelResponse where
  parseJSON = withObject "ModelResponse" $ \o ->
    ModelResponse <$> o .: "text" <*> o .:? "reasoning_trace"

instance ToJSON ModelResponse where
  toJSON r = object $
    ["text" .= responseText r]
    <> maybe [] (\t -> ["reasoning_trace" .= t]) (responseReasoning r)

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
  { tokenContent :: Text
  , tokenDone    :: Bool
  , tokenError   :: Maybe Text   -- set when a safety gate terminates the stream mid-flight
  } deriving (Show, Eq, Generic)

instance FromJSON StreamToken where
  parseJSON = withObject "StreamToken" $ \o ->
    StreamToken <$> o .: "token" <*> o .: "done" <*> o .:? "error"

instance ToJSON StreamToken where
  toJSON st = object $
    [ "token" .= tokenContent st
    , "done"  .= tokenDone st
    ] <> maybe [] (\e -> ["error" .= e]) (tokenError st)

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
  } deriving (Show, Eq, Generic)

instance ToJSON AuditRecord where
  toJSON = genericToJSON snakeOptions { fieldLabelModifier = drop 6 . camelTo2 '_' }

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
aarOptions = defaultOptions { fieldLabelModifier = drop 4 . camelTo2 '_' }
-- aarId → "aar_id" → drop 4 → "id"
-- aarFinalText → "aar_final_text" → drop 4 → "final_text"

instance ToJSON AgentAuditRecord where
  toJSON = genericToJSON aarOptions
