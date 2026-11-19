module Proxy.Admin
  ( AdminAPI
  , adminServer
  , AdminSaveResponse (..)
  ) where

import           Control.Concurrent.STM (TVar, atomically, modifyTVar')
import           Control.Monad.IO.Class (liftIO)
import           Data.Aeson             (FromJSON (..), ToJSON (..), decode,
                                        encode, object, withObject, (.:), (.=))
import qualified Data.ByteString.Lazy   as LBS
import           Data.Map.Strict        (Map)
import qualified Data.Map.Strict        as Map
import           Data.Maybe             (fromMaybe)
import           Data.Text              (Text)
import qualified Data.Text.Encoding     as TE
import           Data.Time              (defaultTimeLocale, formatTime, getCurrentTime)
import           Data.UUID              (toText)
import           Data.UUID.V4           (nextRandom)
import           Database.SQLite.Simple (Connection, Only (..), execute, query, query_)
import           Servant

import           Proxy.Config           (Config, readFilterRules, writeRules)
import           Proxy.ConfigStore      (ConfigHistoryEntry (..), ConfigPatch (..),
                                        applyConfigPatch, applyOverrides,
                                        effectiveGateState, getAllConfig,
                                        getConfigHistory, unPatch)
import           Proxy.Filter           (FilterRule, runFilters)
import           Proxy.Types            (FilterResult (..), ModelRequest (..), verdictText)

-- ---------------------------------------------------------------------------
-- API type
-- ---------------------------------------------------------------------------

type AdminAPI
  -- Filter rule management (Phase 6 + Phase 14 enhancements)
  =    "admin" :> "rules"
          :> Get '[JSON] [FilterRule]
  :<|> "admin" :> "rules"
          :> ReqBody '[JSON] [FilterRule]
          :> Header "x-guardian-uid" Text
          :> Post '[JSON] AdminSaveResponse
  :<|> "admin" :> "rules" :> "test"
          :> ReqBody '[JSON] RuleTestRequest
          :> Post '[JSON] RuleTestResponse
  :<|> "admin" :> "rules" :> "history"
          :> QueryParam "limit" Int
          :> Get '[JSON] [RuleVersionEntry]
  :<|> "admin" :> "rules" :> "export"
          :> Get '[JSON] [FilterRule]
  :<|> "admin" :> "rules" :> "import"
          :> ReqBody '[JSON] [FilterRule]
          :> Header "x-guardian-uid" Text
          :> Post '[JSON] AdminSaveResponse
  -- Gate configuration (Phase 14)
  :<|> "admin" :> "config"
          :> Get '[JSON] (Map Text Text)
  :<|> "admin" :> "config"
          :> ReqBody '[JSON] ConfigPatch
          :> Header "x-guardian-uid" Text
          :> Patch '[JSON] ConfigPatchResponse
  :<|> "admin" :> "config" :> "history"
          :> QueryParam "limit" Int
          :> Get '[JSON] [ConfigHistoryEntry]

-- ---------------------------------------------------------------------------
-- Response types
-- ---------------------------------------------------------------------------

data AdminSaveResponse = AdminSaveResponse
  { asrStatus          :: Text
  , asrRestartRequired :: Bool
  } deriving (Show, Eq)

instance ToJSON AdminSaveResponse where
  toJSON r = object
    [ "status"           .= asrStatus r
    , "restart_required" .= asrRestartRequired r
    ]

instance FromJSON AdminSaveResponse where
  parseJSON = withObject "AdminSaveResponse" $ \o ->
    AdminSaveResponse <$> o .: "status" <*> o .: "restart_required"

data RuleTestRequest = RuleTestRequest
  { rtrPrompt :: Text
  , rtrRules  :: [FilterRule]
  } deriving (Show)

instance FromJSON RuleTestRequest where
  parseJSON = withObject "RuleTestRequest" $ \o ->
    RuleTestRequest <$> o .: "prompt" <*> o .: "rules"

data RuleTestResponse = RuleTestResponse
  { rtreVerdict     :: Text
  , rtreRuleId      :: Maybe Text
  , rtreExplanation :: Maybe Text
  } deriving (Show)

instance ToJSON RuleTestResponse where
  toJSON r = object
    [ "verdict"     .= rtreVerdict r
    , "rule_id"     .= rtreRuleId r
    , "explanation" .= rtreExplanation r
    ]

data RuleVersionEntry = RuleVersionEntry
  { rveId        :: Text
  , rveVersion   :: Int
  , rveRules     :: [FilterRule]
  , rveChangedBy :: Text
  , rveChangedAt :: Text
  } deriving (Show)

instance ToJSON RuleVersionEntry where
  toJSON e = object
    [ "id"         .= rveId e
    , "version"    .= rveVersion e
    , "rules"      .= rveRules e
    , "changed_by" .= rveChangedBy e
    , "changed_at" .= rveChangedAt e
    ]

data ConfigPatchResponse = ConfigPatchResponse
  { cprApplied :: [Text]
  , cprIgnored :: [Text]
  } deriving (Show)

instance ToJSON ConfigPatchResponse where
  toJSON r = object
    [ "applied" .= cprApplied r
    , "ignored" .= cprIgnored r
    ]

-- ---------------------------------------------------------------------------
-- Server
-- ---------------------------------------------------------------------------

adminServer
  :: Connection
  -> FilePath
  -> Config      -- ^ baseline: the config loaded from config.yaml at startup
  -> TVar Config
  -> Server AdminAPI
adminServer conn cfgPath baseCfg cfgVar
  =    handleGetRules      cfgPath
  :<|> handleSaveRules     conn cfgPath
  :<|> handleTestRules
  :<|> handleRulesHistory  conn
  :<|> handleExportRules   cfgPath
  :<|> handleImportRules   conn cfgPath
  :<|> handleGetConfig     conn baseCfg
  :<|> handlePatchConfig   conn baseCfg cfgVar
  :<|> handleConfigHistory conn

-- ---------------------------------------------------------------------------
-- Filter rule handlers
-- ---------------------------------------------------------------------------

handleGetRules :: FilePath -> Handler [FilterRule]
handleGetRules cfgPath = liftIO (readFilterRules cfgPath)

handleSaveRules
  :: Connection -> FilePath -> [FilterRule] -> Maybe Text -> Handler AdminSaveResponse
handleSaveRules conn cfgPath newRules mUid = do
  liftIO $ writeRules cfgPath newRules
  liftIO $ insertRuleVersion conn newRules (fromMaybe "anonymous" mUid)
  pure AdminSaveResponse { asrStatus = "saved", asrRestartRequired = True }

handleTestRules :: RuleTestRequest -> Handler RuleTestResponse
handleTestRules req = do
  let mockReq = ModelRequest
        { prompt           = rtrPrompt req
        , model            = Nothing
        , maxTokens        = Nothing
        , temperature      = Nothing
        , includeReasoning = Nothing
        , sessionId        = Nothing
        }
      result = runFilters (rtrRules req) mockReq
  pure RuleTestResponse
    { rtreVerdict     = verdictText (frVerdict result)
    , rtreRuleId      = frRuleId result
    , rtreExplanation = frExplanation result
    }

handleRulesHistory :: Connection -> Maybe Int -> Handler [RuleVersionEntry]
handleRulesHistory conn mLimit = liftIO $ do
  let lim = fromMaybe 20 mLimit
  rows <- query conn
    "SELECT id, version, rules, changed_by, changed_at \
    \FROM filter_rule_versions ORDER BY version DESC LIMIT ?"
    (Only lim)
  pure (map parseVersionEntry rows)
  where
    parseVersionEntry :: (Text, Int, Text, Text, Text) -> RuleVersionEntry
    parseVersionEntry (i, v, rulesJson, cb, ca) =
      let rules = fromMaybe [] $ decode (LBS.fromStrict (TE.encodeUtf8 rulesJson))
      in RuleVersionEntry { rveId = i, rveVersion = v, rveRules = rules
                          , rveChangedBy = cb, rveChangedAt = ca }

handleExportRules :: FilePath -> Handler [FilterRule]
handleExportRules = handleGetRules

handleImportRules
  :: Connection -> FilePath -> [FilterRule] -> Maybe Text -> Handler AdminSaveResponse
handleImportRules = handleSaveRules

-- ---------------------------------------------------------------------------
-- Config store handlers
-- ---------------------------------------------------------------------------

-- | Every stored override, plus the effective enabled/mode state of every
-- gate (the gate entries always reflect what the proxy is actually doing,
-- including gates configured only in config.yaml).
handleGetConfig :: Connection -> Config -> Handler (Map Text Text)
handleGetConfig conn baseCfg = liftIO $ do
  ov <- getAllConfig conn
  pure (Map.union (effectiveGateState baseCfg ov) ov)

handlePatchConfig
  :: Connection -> Config -> TVar Config -> ConfigPatch -> Maybe Text
  -> Handler ConfigPatchResponse
handlePatchConfig conn baseCfg cfgVar patch mUid = do
  let userId = fromMaybe "anonymous" mUid
  ignored <- liftIO $ applyConfigPatch conn userId patch
  let applied = filter (`notElem` ignored) (Map.keys (unPatch patch))
  -- Recompute the in-memory ConfigCache from baseline + all stored
  -- overrides, so the result is the same as after a restart.
  liftIO $ do
    ov <- getAllConfig conn
    atomically $ modifyTVar' cfgVar (applyOverrides baseCfg ov)
  pure ConfigPatchResponse { cprApplied = applied, cprIgnored = ignored }

handleConfigHistory :: Connection -> Maybe Int -> Handler [ConfigHistoryEntry]
handleConfigHistory conn mLimit = liftIO (getConfigHistory conn mLimit)

-- ---------------------------------------------------------------------------
-- Internal helpers
-- ---------------------------------------------------------------------------

insertRuleVersion :: Connection -> [FilterRule] -> Text -> IO ()
insertRuleVersion conn rules userId = do
  now     <- formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ" <$> getCurrentTime
  entryId <- toText <$> nextRandom
  rows    <- query_ conn
    "SELECT COALESCE(MAX(version),0) FROM filter_rule_versions"
  let nextVer :: Int
      nextVer = case rows of
        [Only n] -> n + 1
        _        -> 1
  let rulesJson = TE.decodeUtf8 (LBS.toStrict (encode rules))
  execute conn
    "INSERT INTO filter_rule_versions (id, version, rules, changed_by, changed_at) \
    \VALUES (?, ?, ?, ?, ?)"
    (entryId, nextVer, rulesJson, userId, now)
