{-# OPTIONS_GHC -Wno-orphans #-}
module Proxy.Audit
  ( initDb
  , insertAuditRecord
  , queryAuditRecords
  , insertAgentAuditRecord
  , queryAgentAuditRecords
  ) where

import           Data.Aeson                  (Value (..), decode, encode, toJSON)
import qualified Data.ByteString.Lazy        as LBS
import           Data.Maybe                  (fromMaybe)
import           Data.Text                   (Text)
import qualified Data.Text.Encoding          as TE
import           Database.SQLite.Simple      (Connection, FromRow (..), Only (..),
                                              execute, field, open, query,
                                              (:.)(..))

import           Proxy.Migrate               (allMigrations, runMigrations)
import           Proxy.Types                 (AgentAuditRecord (..), AuditRecord (..))

-- ---------------------------------------------------------------------------
-- Schema — all DDL managed by the migration runner
-- ---------------------------------------------------------------------------

initDb :: FilePath -> IO Connection
initDb path = do
  conn <- open path
  runMigrations conn allMigrations
  pure conn

-- ---------------------------------------------------------------------------
-- audit_log (single-turn completions)
-- ---------------------------------------------------------------------------

instance FromRow AuditRecord where
  fromRow =
    AuditRecord
      <$> field <*> field <*> field <*> field
      <*> field <*> field <*> field <*> field
      <*> field <*> field <*> field <*> field <*> field
      <*> field <*> field <*> field <*> field

insertAuditRecord :: Connection -> AuditRecord -> IO ()
insertAuditRecord conn r =
  execute conn
    "INSERT INTO audit_log \
    \(id, timestamp, prompt, model, max_tokens, temperature, response, latency_ms, \
    \filter_verdict, filter_rule_id, screening_result, pre_screen_verdict, \
    \code_guard_result, reasoning_trace, judge_result, message_count, user_id) \
    \VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
    ( ( recordId r, recordTimestamp r, recordPrompt r, recordModel r
      , recordMaxTokens r, recordTemperature r, recordResponse r
      , recordLatencyMs r, recordFilterVerdict r, recordFilterRuleId r
      ) :. ( recordScreeningResult r, recordPreScreenVerdict r
           , recordCodeGuardResult r, recordReasoningTrace r
           , recordJudgeResult r, recordMessageCount r
           , recordUserId r )
    )

queryAuditRecords :: Connection -> Int -> IO [AuditRecord]
queryAuditRecords conn limit =
  query conn
    "SELECT id, timestamp, prompt, model, max_tokens, temperature, response, \
    \latency_ms, filter_verdict, filter_rule_id, screening_result, pre_screen_verdict, \
    \code_guard_result, reasoning_trace, judge_result, message_count, user_id \
    \FROM audit_log ORDER BY timestamp DESC LIMIT ?"
    (Only limit)

-- ---------------------------------------------------------------------------
-- agent_runs
-- ---------------------------------------------------------------------------

instance FromRow AgentAuditRecord where
  fromRow = do
    id'  <- field
    ts   <- field
    p    <- field
    m    <- field
    i    <- field
    t    <- field   -- TEXT → Value
    ft   <- field
    lm   <- field
    s    <- field   -- TEXT → Value
    jv   <- field   -- Maybe Text (NULL for old rows)
    pure AgentAuditRecord
      { aarId            = id'
      , aarTimestamp     = ts
      , aarPrompt        = p
      , aarModel         = m
      , aarIterations    = i
      , aarTermination   = decodeJsonText t
      , aarFinalText     = ft
      , aarLatencyMs     = lm
      , aarSteps         = decodeJsonText s
      , aarJudgeVerdicts = decodeJsonTextList jv
      }

insertAgentAuditRecord :: Connection -> AgentAuditRecord -> IO ()
insertAgentAuditRecord conn r =
  execute conn
    "INSERT INTO agent_runs \
    \(id, timestamp, prompt, model, iterations, termination, final_text, latency_ms, \
    \steps, judge_verdicts) \
    \VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
    ( aarId r
    , aarTimestamp r
    , aarPrompt r
    , aarModel r
    , aarIterations r
    , encodeJsonText (aarTermination r)
    , aarFinalText r
    , aarLatencyMs r
    , encodeJsonText (aarSteps r)
    , encodeJsonText (toJSON (aarJudgeVerdicts r))
    )

queryAgentAuditRecords :: Connection -> Int -> IO [AgentAuditRecord]
queryAgentAuditRecords conn limit =
  query conn
    "SELECT id, timestamp, prompt, model, iterations, termination, final_text, \
    \latency_ms, steps, judge_verdicts \
    \FROM agent_runs ORDER BY timestamp DESC LIMIT ?"
    (Only limit)

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

encodeJsonText :: Value -> Text
encodeJsonText = TE.decodeUtf8 . LBS.toStrict . encode

decodeJsonText :: Text -> Value
decodeJsonText t =
  case decode (LBS.fromStrict (TE.encodeUtf8 t)) of
    Just v  -> v
    Nothing -> Null

decodeJsonTextList :: Maybe Text -> [Text]
decodeJsonTextList Nothing  = []
decodeJsonTextList (Just t) =
  fromMaybe [] $ decode (LBS.fromStrict (TE.encodeUtf8 t))
