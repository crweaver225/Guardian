{-# OPTIONS_GHC -Wno-orphans #-}
module Proxy.Audit
  ( initDb
  , insertAuditRecord
  , queryAuditRecords
  ) where

import           Database.SQLite.Simple (Connection, FromRow (..), Only (..), execute, execute_,
                                         field, open, query)
import           Proxy.Types            (AuditRecord (..))

initDb :: FilePath -> IO Connection
initDb path = do
  conn <- open path
  execute_ conn
    "CREATE TABLE IF NOT EXISTS audit_log \
    \( id          TEXT    PRIMARY KEY \
    \, timestamp   TEXT    NOT NULL    \
    \, prompt      TEXT    NOT NULL    \
    \, model       TEXT                \
    \, max_tokens  INTEGER             \
    \, temperature REAL                \
    \, response    TEXT                \
    \, latency_ms  INTEGER             \
    \)"
  pure conn

instance FromRow AuditRecord where
  fromRow =
    AuditRecord
      <$> field <*> field <*> field <*> field
      <*> field <*> field <*> field <*> field

insertAuditRecord :: Connection -> AuditRecord -> IO ()
insertAuditRecord conn r =
  execute conn
    "INSERT INTO audit_log \
    \(id, timestamp, prompt, model, max_tokens, temperature, response, latency_ms) \
    \VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
    ( recordId r
    , recordTimestamp r
    , recordPrompt r
    , recordModel r
    , recordMaxTokens r
    , recordTemperature r
    , recordResponse r
    , recordLatencyMs r
    )

queryAuditRecords :: Connection -> Int -> IO [AuditRecord]
queryAuditRecords conn limit =
  query conn
    "SELECT id, timestamp, prompt, model, max_tokens, temperature, response, latency_ms \
    \FROM audit_log ORDER BY timestamp DESC LIMIT ?"
    (Only limit)
