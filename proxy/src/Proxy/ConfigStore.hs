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
  , applyOverrides
  , effectiveGateState
  , isValidConfigEntry
  ) where

import           Control.Monad          (forM_)
import           Data.Aeson             (FromJSON (..), ToJSON (..), object,
                                        withObject, (.:), (.=))
import qualified Data.ByteString.Lazy   as LBS
import           Data.Map.Strict        (Map)
import qualified Data.Map.Strict        as Map
import           Data.Maybe             (fromMaybe, isJust)
import           Data.Text              (Text)
import qualified Data.Text              as T
import           Data.Time              (defaultTimeLocale, formatTime, getCurrentTime)
import           Data.UUID              (toText)
import           Data.UUID.V4           (nextRandom)
import           Database.SQLite.Simple (Connection, Only (..), execute,
                                        execute_, query, query_)

import qualified Proxy.CodeGuard        as CG
import           Proxy.CodeGuard        (CodeGuardConfig (..))
import           Proxy.Config           (Config (..), defaultCodeGuardConfig,
                                        defaultJudgeConfig, defaultPreScreenConfig,
                                        defaultScreenConfig)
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

-- | Is this a known runtime key with an acceptable value? @.enabled@ keys
-- take @true@/@false@; @.mode@ keys take @hard_block@/@warn_only@.
isValidConfigEntry :: Text -> Text -> Bool
isValidConfigEntry k v
  | k `notElem` runtimeKeys        = False
  | ".enabled" `T.isSuffixOf` k    = v `elem` ["true", "false"]
  | ".mode"    `T.isSuffixOf` k    = v `elem` ["hard_block", "warn_only"]
  | otherwise                      = True

-- | Apply a patch to the DB: write each valid key, record history.
-- Returns a list of keys that were rejected (unknown key names or
-- invalid values).
applyConfigPatch :: Connection -> Text -> ConfigPatch -> IO [Text]
applyConfigPatch conn userId (ConfigPatch patch) = do
  now <- formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ" <$> getCurrentTime
  let validPairs   = Map.filterWithKey isValidConfigEntry patch
      unknownKeys  = Map.keys (Map.filterWithKey (\k v -> not (isValidConfigEntry k v)) patch)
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
-- Effective runtime config: baseline (config.yaml) + stored overrides
-- ---------------------------------------------------------------------------

-- | Recompute every runtime-configurable field of @current@ from the
-- startup @baseline@ (config.yaml) plus the full map of stored overrides
-- (the config_store table). All other fields of @current@ — e.g. the chat
-- template kept in sync by the model-template loop — are left untouched.
--
-- Per gate:
--
--   * @<gate>.enabled = "false"@ → gate off.
--   * @<gate>.enabled = "true"@  → gate on, using the baseline settings, or
--     the built-in defaults if config.yaml has no section for it.
--   * no @.enabled@ override     → on iff config.yaml has a section for it.
--   * @<gate>.mode@, if stored, overrides the mode whenever the gate is on.
--
-- Because the result depends only on @baseline@ and the override map (not
-- on the order patches arrived in), re-enabling a gate restores it, and
-- replaying the stored overrides at startup reproduces the same state.
applyOverrides :: Config -> Map Text Text -> Config -> Config
applyOverrides base ov cur = cur
  { cfgScreener       = resolveGate ov "screener"
                          (cfgScreener base) (defaultScreenConfig base) setScreenMode
  , cfgPreScreener    = resolveGate ov "pre_screener"
                          (cfgPreScreener base) defaultPreScreenConfig setPreScreenMode
  , cfgCodeGuard      = resolveGate ov "code_guard"
                          (cfgCodeGuard base) defaultCodeGuardConfig setCodeGuardMode
  , cfgReasoningJudge = resolveGate ov "reasoning_judge"
                          (cfgReasoningJudge base) defaultJudgeConfig setJudgeMode
  , cfgAgentJudge     = resolveGate ov "agent_judge"
                          (cfgAgentJudge base) defaultJudgeConfig setJudgeMode
  , cfgDefaultSystemPrompt =
      case Map.lookup "default_system_prompt" ov of
        Just v  -> if T.null v then Nothing else Just v
        Nothing -> cfgDefaultSystemPrompt base
  }

-- | The effective enabled/mode state of every gate, keyed the same way as
-- 'PATCH /admin/config' (e.g. @screener.enabled@, @screener.mode@). A
-- disabled gate still reports the mode it would use if switched back on.
effectiveGateState :: Config -> Map Text Text -> Map Text Text
effectiveGateState base ov = Map.fromList $ concat
  [ entry "screener"        (cfgScreener base)       (defaultScreenConfig base) setScreenMode     (screenModeText . scMode)
  , entry "pre_screener"    (cfgPreScreener base)    defaultPreScreenConfig     setPreScreenMode  (preScreenModeText . pscMode)
  , entry "code_guard"      (cfgCodeGuard base)      defaultCodeGuardConfig     setCodeGuardMode  (codeGuardModeText . cgcMode)
  , entry "reasoning_judge" (cfgReasoningJudge base) defaultJudgeConfig         setJudgeMode      (judgeModeText . jcMode)
  , entry "agent_judge"     (cfgAgentJudge base)     defaultJudgeConfig         setJudgeMode      (judgeModeText . jcMode)
  ]
  where
    entry :: Text -> Maybe a -> a -> (Text -> a -> a) -> (a -> Text) -> [(Text, Text)]
    entry name mBase dflt setMode modeText =
      let (enabled, g) = gateSettings ov name mBase dflt setMode
      in [ (name <> ".enabled", if enabled then "true" else "false")
         , (name <> ".mode",    modeText g)
         ]

    screenModeText SC.WarnOnly     = "warn_only"
    screenModeText SC.HardBlock    = "hard_block"
    preScreenModeText PS.WarnOnly  = "warn_only"
    preScreenModeText PS.HardBlock = "hard_block"
    codeGuardModeText CG.WarnOnly  = "warn_only"
    codeGuardModeText CG.HardBlock = "hard_block"
    judgeModeText JWarnOnly        = "warn_only"
    judgeModeText JHardBlock       = "hard_block"

resolveGate :: Map Text Text -> Text -> Maybe a -> a -> (Text -> a -> a) -> Maybe a
resolveGate ov name mBase dflt setMode =
  let (enabled, g) = gateSettings ov name mBase dflt setMode
  in if enabled then Just g else Nothing

-- | Whether a gate is on, and the settings it uses (or would use) when on.
gateSettings :: Map Text Text -> Text -> Maybe a -> a -> (Text -> a -> a) -> (Bool, a)
gateSettings ov name mBase dflt setMode = (enabled, withMode (fromMaybe dflt mBase))
  where
    enabled = case Map.lookup (name <> ".enabled") ov of
      Just "false" -> False
      Just "true"  -> True
      _            -> isJust mBase
    withMode g = maybe g (`setMode` g) (Map.lookup (name <> ".mode") ov)

setScreenMode :: Text -> ScreenConfig -> ScreenConfig
setScreenMode "warn_only" sc = sc { scMode = SC.WarnOnly }
setScreenMode _           sc = sc { scMode = SC.HardBlock }

setPreScreenMode :: Text -> PreScreenConfig -> PreScreenConfig
setPreScreenMode "warn_only" psc = psc { pscMode = PS.WarnOnly }
setPreScreenMode _           psc = psc { pscMode = PS.HardBlock }

setCodeGuardMode :: Text -> CodeGuardConfig -> CodeGuardConfig
setCodeGuardMode "warn_only" cgc = cgc { cgcMode = CG.WarnOnly }
setCodeGuardMode _           cgc = cgc { cgcMode = CG.HardBlock }

setJudgeMode :: Text -> JudgeConfig -> JudgeConfig
setJudgeMode "hard_block" jc = jc { jcMode = JHardBlock }
setJudgeMode _            jc = jc { jcMode = JWarnOnly }
