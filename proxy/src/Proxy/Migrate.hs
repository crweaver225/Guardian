module Proxy.Migrate
  ( Migration (..)
  , allMigrations
  , runMigrations
  ) where

import           Control.Exception      (SomeException, catch)
import           Data.Text              (Text)
import           Database.SQLite.Simple (Connection, Only (..), Query (..),
                                         execute, execute_, query_)

-- ---------------------------------------------------------------------------
-- Migration type
-- ---------------------------------------------------------------------------

data Migration = Migration
  { migVersion :: Int
  , migSql     :: Text
  } deriving (Show, Eq)

-- ---------------------------------------------------------------------------
-- All schema migrations (Phases 1–13)
-- ---------------------------------------------------------------------------

allMigrations :: [Migration]
allMigrations =
  [ Migration 1
      "CREATE TABLE IF NOT EXISTS audit_log \
      \( id                  TEXT    PRIMARY KEY \
      \, timestamp           TEXT    NOT NULL    \
      \, prompt              TEXT    NOT NULL    \
      \, model               TEXT                \
      \, max_tokens          INTEGER             \
      \, temperature         REAL                \
      \, response            TEXT                \
      \, latency_ms          INTEGER             \
      \)"

  , Migration 2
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
      \)"

  -- Phase 2: filter verdict columns
  , Migration 3  "ALTER TABLE audit_log ADD COLUMN filter_verdict TEXT"
  , Migration 4  "ALTER TABLE audit_log ADD COLUMN filter_rule_id TEXT"

  -- Phase 4: LLaMA Guard screening
  , Migration 5  "ALTER TABLE audit_log ADD COLUMN screening_result TEXT"

  -- Phase 7: PromptGuard pre-screening
  , Migration 6  "ALTER TABLE audit_log ADD COLUMN pre_screen_verdict TEXT"

  -- Phase 8: CodeGuard
  , Migration 7  "ALTER TABLE audit_log ADD COLUMN code_guard_result TEXT"

  -- Phase 10: reasoning trace
  , Migration 8  "ALTER TABLE audit_log ADD COLUMN reasoning_trace TEXT"

  -- Phase 11: LLM judge
  , Migration 9  "ALTER TABLE audit_log ADD COLUMN judge_result TEXT"
  , Migration 10 "ALTER TABLE agent_runs ADD COLUMN judge_verdicts TEXT"

  -- Phase 12: chat message count
  , Migration 11 "ALTER TABLE audit_log ADD COLUMN message_count INTEGER"

  -- Phase 13: user identity
  , Migration 12
      "CREATE TABLE IF NOT EXISTS users \
      \( id              TEXT PRIMARY KEY \
      \, username        TEXT UNIQUE NOT NULL \
      \, email           TEXT UNIQUE NOT NULL \
      \, api_key_hash    TEXT NOT NULL        \
      \, tier            TEXT NOT NULL DEFAULT 'free' \
      \, created_at      TEXT NOT NULL        \
      \)"
  , Migration 13 "ALTER TABLE audit_log  ADD COLUMN user_id TEXT"
  , Migration 14 "ALTER TABLE agent_runs ADD COLUMN user_id TEXT"

  -- Phase 14: runtime config store + change history
  , Migration 15
      "CREATE TABLE IF NOT EXISTS config_store \
      \( key        TEXT PRIMARY KEY \
      \, value      TEXT NOT NULL    \
      \, updated_at TEXT NOT NULL    \
      \, updated_by TEXT NOT NULL    \
      \)"
  , Migration 16
      "CREATE TABLE IF NOT EXISTS config_history \
      \( id          TEXT PRIMARY KEY \
      \, key         TEXT NOT NULL    \
      \, old_value   TEXT             \
      \, new_value   TEXT NOT NULL    \
      \, changed_at  TEXT NOT NULL    \
      \, changed_by  TEXT NOT NULL    \
      \)"

  -- Phase 14: filter rule version history
  , Migration 17
      "CREATE TABLE IF NOT EXISTS filter_rule_versions \
      \( id         TEXT PRIMARY KEY \
      \, version    INTEGER NOT NULL  \
      \, rules      TEXT NOT NULL     \
      \, changed_by TEXT NOT NULL     \
      \, changed_at TEXT NOT NULL     \
      \)"
  ]

-- ---------------------------------------------------------------------------
-- Runner
-- ---------------------------------------------------------------------------

-- | Apply all pending migrations in version order.
-- Creates the schema_version table on first run. Idempotent.
runMigrations :: Connection -> [Migration] -> IO ()
runMigrations conn migrations = do
  execute_ conn
    "CREATE TABLE IF NOT EXISTS schema_version \
    \( version INTEGER PRIMARY KEY )"
  applied <- getAppliedVersions conn
  let pending = filter (\m -> migVersion m `notElem` applied) migrations
  mapM_ (applyMigration conn) pending

getAppliedVersions :: Connection -> IO [Int]
getAppliedVersions conn = do
  rows <- query_ conn "SELECT version FROM schema_version"
  pure (map (\(Only v) -> v) rows)

applyMigration :: Connection -> Migration -> IO ()
applyMigration conn m = do
  -- DDL may fail if the column/table already exists on a pre-migration DB;
  -- swallow the error and record the version so it is not retried.
  execute_ conn (Query (migSql m))
    `catch` (\(_ :: SomeException) -> pure ())
  execute conn "INSERT OR IGNORE INTO schema_version (version) VALUES (?)"
    (Only (migVersion m))
