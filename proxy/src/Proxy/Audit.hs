{-# OPTIONS_GHC -Wno-orphans #-}
module Proxy.Audit
  ( initDb
  , insertAuditRecord
  , queryAuditRecords
  ) where

import           Control.Exception      (SomeException, catch)
import           Database.SQLite.Simple (Connection, FromRow (..), Only (..), Query,
                                         execute, execute_, field, open, query)
import           Proxy.Types            (AuditRecord (..))

initDb :: FilePath -> IO Connection
initDb path = do
  conn <- open path
  execute_ conn
    "CREATE TABLE IF NOT EXISTS audit_log \
    \( id              TEXT    PRIMARY KEY \
    \, timestamp       TEXT    NOT NULL    \
    \, prompt          TEXT    NOT NULL    \
    \, model           TEXT                \
    \, max_tokens      INTEGER             \
    \, temperature     REAL                \
    \, response        TEXT                \
    \, latency_ms      INTEGER             \
    \, filter_verdict  TEXT                \
    \, filter_rule_id  TEXT                \
    \)"
  -- For existing databases missing the new columns
  addColumn conn "filter_verdict TEXT"
  addColumn conn "filter_rule_id TEXT"
  pure conn

addColumn :: Connection -> Query -> IO ()
addColumn conn colDef =
  execute_ conn ("ALTER TABLE audit_log ADD COLUMN " <> colDef)
  `catch` (\(_ :: SomeException) -> pure ())

instance FromRow AuditRecord where
  fromRow =
    AuditRecord
      <$> field <*> field <*> field <*> field
      <*> field <*> field <*> field <*> field
      <*> field <*> field

insertAuditRecord :: Connection -> AuditRecord -> IO ()
insertAuditRecord conn r =
  execute conn
    "INSERT INTO audit_log \
    \(id, timestamp, prompt, model, max_tokens, temperature, response, latency_ms, filter_verdict, filter_rule_id) \
    \VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
    ( recordId r
    , recordTimestamp r
    , recordPrompt r
    , recordModel r
    , recordMaxTokens r
    , recordTemperature r
    , recordResponse r
    , recordLatencyMs r
    , recordFilterVerdict r
    , recordFilterRuleId r
    )

queryAuditRecords :: Connection -> Int -> IO [AuditRecord]
queryAuditRecords conn limit =
  query conn
    "SELECT id, timestamp, prompt, model, max_tokens, temperature, response, latency_ms, filter_verdict, filter_rule_id \
    \FROM audit_log ORDER BY timestamp DESC LIMIT ?"
    (Only limit)
