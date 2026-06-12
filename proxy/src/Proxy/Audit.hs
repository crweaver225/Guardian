{-# OPTIONS_GHC -Wno-orphans #-}
module Proxy.Audit
  ( initDb
  , insertAuditRecord
  , queryAuditRecords
  , insertAgentAuditRecord
  , queryAgentAuditRecords
  ) where

import           Control.Exception           (SomeException, catch)
import           Data.Aeson                  (Value (..), decode, encode, toJSON)
import qualified Data.ByteString.Lazy        as LBS
import           Data.Maybe                  (fromMaybe)
import           Data.Text                   (Text)
import qualified Data.Text.Encoding          as TE
import           Database.SQLite.Simple      (Connection, FromRow (..), Only (..),
                                              Query, execute, execute_, field,
                                              open, query, (:.)(..))

import           Proxy.Types                 (AgentAuditRecord (..), AuditRecord (..))

-- ---------------------------------------------------------------------------
-- Schema
-- ---------------------------------------------------------------------------

initDb :: FilePath -> IO Connection
initDb path = do
  conn <- open path
  execute_ conn
    "CREATE TABLE IF NOT EXISTS audit_log \
    \( id                  TEXT    PRIMARY KEY \
    \, timestamp           TEXT    NOT NULL    \
    \, prompt              TEXT    NOT NULL    \
    \, model               TEXT                \
    \, max_tokens          INTEGER             \
    \, temperature         REAL                \
    \, response            TEXT                \
    \, latency_ms          INTEGER             \
    \, filter_verdict      TEXT                \
    \, filter_rule_id      TEXT                \
    \, screening_result    TEXT                \
    \, pre_screen_verdict  TEXT                \
    \, code_guard_result   TEXT                \
    \, reasoning_trace     TEXT                \
    \, judge_result        TEXT                \
    \, message_count       INTEGER             \
    \)"
  execute_ conn
    "CREATE TABLE IF NOT EXISTS agent_runs \
    \( id              TEXT    PRIMARY KEY \
    \, timestamp       TEXT    NOT NULL    \
    \, prompt          TEXT    NOT NULL    \
    \, model           TEXT                \
    \, iterations      INTEGER NOT NULL    \
    \, termination     TEXT    NOT NULL    \
    \, final_text      TEXT                \
    \, latency_ms      INTEGER NOT NULL    \
    \, steps           TEXT    NOT NULL    \
    \, judge_verdicts  TEXT                \
    \)"
  addColumn conn "audit_log" "filter_verdict TEXT"
  addColumn conn "audit_log" "filter_rule_id TEXT"
  addColumn conn "audit_log" "screening_result TEXT"
  addColumn conn "audit_log" "pre_screen_verdict TEXT"
  addColumn conn "audit_log" "code_guard_result TEXT"
  addColumn conn "audit_log" "reasoning_trace TEXT"
  addColumn conn "audit_log" "judge_result TEXT"
  addColumn conn "audit_log" "message_count INTEGER"
  addColumn conn "agent_runs" "judge_verdicts TEXT"
  pure conn

addColumn :: Connection -> Query -> Query -> IO ()
addColumn conn table colDef =
  execute_ conn ("ALTER TABLE " <> table <> " ADD COLUMN " <> colDef)
  `catch` (\(_ :: SomeException) -> pure ())

-- ---------------------------------------------------------------------------
-- audit_log (single-turn completions)
-- ---------------------------------------------------------------------------

instance FromRow AuditRecord where
  fromRow =
    AuditRecord
      <$> field <*> field <*> field <*> field
      <*> field <*> field <*> field <*> field
      <*> field <*> field <*> field <*> field <*> field
      <*> field <*> field <*> field

insertAuditRecord :: Connection -> AuditRecord -> IO ()
insertAuditRecord conn r =
  execute conn
    "INSERT INTO audit_log \
    \(id, timestamp, prompt, model, max_tokens, temperature, response, latency_ms, \
    \filter_verdict, filter_rule_id, screening_result, pre_screen_verdict, \
    \code_guard_result, reasoning_trace, judge_result, message_count) \
    \VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
    ( ( recordId r, recordTimestamp r, recordPrompt r, recordModel r
      , recordMaxTokens r, recordTemperature r, recordResponse r
      , recordLatencyMs r, recordFilterVerdict r, recordFilterRuleId r
      ) :. ( recordScreeningResult r, recordPreScreenVerdict r
           , recordCodeGuardResult r, recordReasoningTrace r
           , recordJudgeResult r, recordMessageCount r )
    )

queryAuditRecords :: Connection -> Int -> IO [AuditRecord]
queryAuditRecords conn limit =
  query conn
    "SELECT id, timestamp, prompt, model, max_tokens, temperature, response, \
    \latency_ms, filter_verdict, filter_rule_id, screening_result, pre_screen_verdict, \
    \code_guard_result, reasoning_trace, judge_result, message_count \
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
