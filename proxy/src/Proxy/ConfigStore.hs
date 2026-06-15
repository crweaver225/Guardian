module Proxy.ConfigStore
  ( ConfigEntry (..)
  , ConfigHistoryEntry (..)
  , ConfigPatch (..)
  , unPatch
  , initConfigStore
  , getAllConfig
  , getConfigValue
  , applyConfigPatch
  , getConfigHistory
  , applyPatchToConfig
  ) where

import           Control.Monad          (forM_)
import           Data.Aeson             (FromJSON (..), ToJSON (..), object,
                                        withObject, (.:), (.=))
import qualified Data.ByteString.Lazy   as LBS
import           Data.Map.Strict        (Map)
import qualified Data.Map.Strict        as Map
import           Data.Maybe             (fromMaybe)
import           Data.Text              (Text)
import qualified Data.Text              as T
import           Data.Time              (defaultTimeLocale, formatTime, getCurrentTime)
import           Data.UUID              (toText)
import           Data.UUID.V4           (nextRandom)
import           Database.SQLite.Simple (Connection, Only (..), execute,
                                        execute_, query, query_)

import qualified Proxy.CodeGuard        as CG
import           Proxy.CodeGuard        (CodeGuardConfig (..))
import           Proxy.Config           (Config (..))
import           Proxy.LLMJudge         (JudgeConfig (..), JudgeMode (..))
import qualified Proxy.PreScreen        as PS
import           Proxy.PreScreen        (PreScreenConfig (..))
import qualified Proxy.Screen           as SC
import           Proxy.Screen           (ScreenConfig (..))

-- ---------------------------------------------------------------------------
-- Types
-- ---------------------------------------------------------------------------

data ConfigEntry = ConfigEntry
  { ceKey       :: !Text
  , ceValue     :: !Text
  , ceUpdatedAt :: !Text
  , ceUpdatedBy :: !Text
  } deriving (Show, Eq)

instance ToJSON ConfigEntry where
  toJSON e = object
    [ "key"        .= ceKey e
    , "value"      .= ceValue e
    , "updated_at" .= ceUpdatedAt e
    , "updated_by" .= ceUpdatedBy e
    ]

data ConfigHistoryEntry = ConfigHistoryEntry
  { cheId        :: !Text
  , cheKey       :: !Text
  , cheOldValue  :: !(Maybe Text)
  , cheNewValue  :: !Text
  , cheChangedAt :: !Text
  , cheChangedBy :: !Text
  } deriving (Show, Eq)

instance ToJSON ConfigHistoryEntry where
  toJSON e = object
    [ "id"         .= cheId e
    , "key"        .= cheKey e
    , "old_value"  .= cheOldValue e
    , "new_value"  .= cheNewValue e
    , "changed_at" .= cheChangedAt e
    , "changed_by" .= cheChangedBy e
    ]

-- | A patch request: JSON object mapping config key → new string value.
newtype ConfigPatch = ConfigPatch { unPatch :: Map Text Text }

instance FromJSON ConfigPatch where
  parseJSON v = ConfigPatch <$> parseJSON v

instance ToJSON ConfigPatch where
  toJSON (ConfigPatch m) = toJSON m

-- ---------------------------------------------------------------------------
-- Keys that are configurable at runtime without a restart
-- ---------------------------------------------------------------------------

runtimeKeys :: [Text]
runtimeKeys =
  [ "screener.mode"
  , "screener.enabled"
  , "pre_screener.mode"
  , "pre_screener.enabled"
  , "code_guard.mode"
  , "code_guard.enabled"
  , "reasoning_judge.mode"
  , "reasoning_judge.enabled"
  , "agent_judge.mode"
  , "agent_judge.enabled"
  , "default_system_prompt"
  , "max_tokens_default"
  , "temperature_default"
  ]

-- ---------------------------------------------------------------------------
-- Database API
-- ---------------------------------------------------------------------------

-- | Ensure the config_store and config_history tables exist (idempotent).
initConfigStore :: Connection -> IO ()
initConfigStore conn = do
  execute_ conn
    "CREATE TABLE IF NOT EXISTS config_store \
    \( key        TEXT PRIMARY KEY \
    \, value      TEXT NOT NULL    \
    \, updated_at TEXT NOT NULL    \
    \, updated_by TEXT NOT NULL    \
    \)"
  execute_ conn
    "CREATE TABLE IF NOT EXISTS config_history \
    \( id          TEXT PRIMARY KEY \
    \, key         TEXT NOT NULL    \
    \, old_value   TEXT             \
    \, new_value   TEXT NOT NULL    \
    \, changed_at  TEXT NOT NULL    \
    \, changed_by  TEXT NOT NULL    \
    \)"

-- | Return all config_store rows as a map.
getAllConfig :: Connection -> IO (Map Text Text)
getAllConfig conn = do
  rows <- query_ conn "SELECT key, value FROM config_store"
  pure $ Map.fromList rows

-- | Get a single config value by key.
getConfigValue :: Connection -> Text -> IO (Maybe Text)
getConfigValue conn key = do
  rows <- query conn "SELECT value FROM config_store WHERE key = ?" (Only key)
  pure $ case rows of
    [Only v] -> Just v
    _        -> Nothing

-- | Apply a patch to the DB: write each valid key, record history.
-- Returns a list of keys that were rejected (unknown key names).
applyConfigPatch :: Connection -> Text -> ConfigPatch -> IO [Text]
applyConfigPatch conn userId (ConfigPatch patch) = do
  now <- formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ" <$> getCurrentTime
  let validPairs   = Map.filterWithKey (\k _ -> k `elem` runtimeKeys) patch
      unknownKeys  = Map.keys (Map.filterWithKey (\k _ -> k `notElem` runtimeKeys) patch)
  forM_ (Map.toList validPairs) $ \(k, v) -> do
    mOld   <- getConfigValue conn k
    histId <- toText <$> nextRandom
    execute conn
      "INSERT INTO config_store (key, value, updated_at, updated_by) VALUES (?, ?, ?, ?) \
      \ON CONFLICT(key) DO UPDATE SET value=excluded.value, \
      \updated_at=excluded.updated_at, updated_by=excluded.updated_by"
      (k, v, now, userId)
    execute conn
      "INSERT INTO config_history (id, key, old_value, new_value, changed_at, changed_by) \
      \VALUES (?, ?, ?, ?, ?, ?)"
      (histId, k, mOld, v, now, userId)
  pure unknownKeys

-- | Return the full config change history, newest first.
getConfigHistory :: Connection -> Maybe Int -> IO [ConfigHistoryEntry]
getConfigHistory conn mLimit = do
  let lim = fromMaybe 100 mLimit
  rows <- query conn
    "SELECT id, key, old_value, new_value, changed_at, changed_by \
    \FROM config_history ORDER BY changed_at DESC LIMIT ?"
    (Only lim)
  pure [ ConfigHistoryEntry i k o n ca cb | (i, k, o, n, ca, cb) <- rows ]

-- ---------------------------------------------------------------------------
-- In-memory patch: translate key-value map to a Config update
-- ---------------------------------------------------------------------------

-- | Apply a runtime patch to an in-memory 'Config'.
-- Only keys in 'runtimeKeys' have any effect; others are ignored.
applyPatchToConfig :: Map Text Text -> Config -> Config
applyPatchToConfig m cfg = foldr applyOne cfg (Map.toList m)
  where
    applyOne (k, v) c = case k of
      "screener.mode" ->
        c { cfgScreener = updateScreenMode v <$> cfgScreener c }
      "screener.enabled" ->
        if v == "false"
          then c { cfgScreener = Nothing }
          else c
      "pre_screener.mode" ->
        c { cfgPreScreener = updatePreScreenMode v <$> cfgPreScreener c }
      "pre_screener.enabled" ->
        if v == "false"
          then c { cfgPreScreener = Nothing }
          else c
      "code_guard.mode" ->
        c { cfgCodeGuard = updateCodeGuardMode v <$> cfgCodeGuard c }
      "code_guard.enabled" ->
        if v == "false"
          then c { cfgCodeGuard = Nothing }
          else c
      "reasoning_judge.mode" ->
        c { cfgReasoningJudge = updateJudgeMode v <$> cfgReasoningJudge c }
      "reasoning_judge.enabled" ->
        if v == "false"
          then c { cfgReasoningJudge = Nothing }
          else c
      "agent_judge.mode" ->
        c { cfgAgentJudge = updateJudgeMode v <$> cfgAgentJudge c }
      "agent_judge.enabled" ->
        if v == "false"
          then c { cfgAgentJudge = Nothing }
          else c
      "default_system_prompt" ->
        c { cfgDefaultSystemPrompt = if T.null v then Nothing else Just v }
      _ -> c

    updateScreenMode "warn_only" sc = sc { scMode = SC.WarnOnly }
    updateScreenMode _           sc = sc { scMode = SC.HardBlock }

    updatePreScreenMode "warn_only" psc = psc { pscMode = PS.WarnOnly }
    updatePreScreenMode _           psc = psc { pscMode = PS.HardBlock }

    updateCodeGuardMode "warn_only" cgc = cgc { cgcMode = CG.WarnOnly }
    updateCodeGuardMode _           cgc = cgc { cgcMode = CG.HardBlock }

    updateJudgeMode "hard_block" jc = jc { jcMode = JHardBlock }
    updateJudgeMode _            jc = jc { jcMode = JWarnOnly }
