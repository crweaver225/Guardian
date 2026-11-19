module Proxy.Config
  ( Config (..)
  , ClassifierConfig (..)
  , loadConfig
  , readFilterRules
  , defaultScreenConfig
  , defaultPreScreenConfig
  , defaultCodeGuardConfig
  , defaultJudgeConfig
  , writeRules
  ) where

import           Data.Aeson          (FromJSON (..), ToJSON (..), Value (..), object,
                                      withObject, (.:), (.:?), (.!=), (.=))
import qualified Data.Aeson.Key      as Key
import qualified Data.Aeson.KeyMap   as KM
import           Data.Maybe          (fromMaybe)
import           Data.Text           (Text)
import qualified Data.Yaml           as Yaml
import           System.Directory    (doesFileExist)
import           System.Environment  (lookupEnv)
import           Text.Read           (readMaybe)

import           Proxy.Classifier    (Classifier, loadClassifier)
import qualified Proxy.CodeGuard     as CG
import           Proxy.CodeGuard     (CodeGuardConfig (..))
import           Proxy.Filter        (FilterRule)
import           Proxy.LLMJudge      (JudgeConfig (..), JudgeMode (..))
import qualified Proxy.PreScreen     as PS
import           Proxy.PreScreen     (PreScreenConfig (..))
import qualified Proxy.Screen        as SC
import           Proxy.Screen        (ScreenConfig (..))

-- ---------------------------------------------------------------------------
-- Public config types
-- ---------------------------------------------------------------------------

data ClassifierConfig = ClassifierConfig
  { ccClassifier    :: !Classifier
  , ccBlockAt       :: !Double
  , ccWarnAt        :: !Double
  , ccRuleId        :: !Text
  , ccStreamTrigger :: !(Maybe Double)
  } deriving (Show)

data Config = Config
  { cfgPort                :: Int
  , cfgModelServer         :: String
  , cfgDbPath              :: FilePath
  , cfgConfigPath          :: FilePath
  , cfgFilterRules         :: [FilterRule]
  , cfgClassifier          :: Maybe ClassifierConfig
  , cfgToolExecutorUrl     :: Maybe String
  , cfgMaxAgentIter        :: Int
  , cfgHealthIntervalMs    :: Int
  , cfgScreener            :: Maybe ScreenConfig
  , cfgPreScreener         :: Maybe PreScreenConfig
  , cfgCodeGuard           :: Maybe CodeGuardConfig
  , cfgReasoningJudge      :: Maybe JudgeConfig   -- Gate 5a: reasoning trace judge
  , cfgAgentJudge          :: Maybe JudgeConfig   -- Gate 5b: agent action judge
  , cfgDefaultSystemPrompt :: Maybe Text          -- prepended to every /chat request
  , cfgRequireAuth         :: Bool                -- reject requests without a valid API key
  , cfgMaxRequestsPerUser  :: Maybe Int           -- per-user rate limit; Nothing = unlimited
  , cfgRateLimitWindowSeconds :: Int              -- fixed window length for the rate limiter
  , cfgAllowedOrigins      :: [Text]              -- CORS allowlist (echoed back, not wildcarded)
  } deriving (Show)

-- ---------------------------------------------------------------------------
-- Internal YAML types
-- ---------------------------------------------------------------------------

data AgentYaml = AgentYaml
  { ayToolExecutorUrl  :: Maybe String
  , ayMaxIterations    :: Int
  , ayHealthIntervalMs :: Int
  }

instance FromJSON AgentYaml where
  parseJSON = withObject "AgentYaml" $ \o ->
    AgentYaml
      <$> o .:? "tool_executor_url"
      <*> o .:? "max_iterations"    .!= 10
      <*> o .:? "health_interval_ms" .!= 5000

data FilterConfig = FilterConfig
  { filterConfigRules               :: [FilterRule]
  , filterConfigClassifier          :: Maybe ClassifierYaml
  , filterConfigAgent               :: Maybe AgentYaml
  , filterConfigScreener            :: Maybe ScreenerYaml
  , filterConfigPreScreener         :: Maybe PreScreenerYaml
  , filterConfigCodeGuard           :: Maybe CodeGuardYaml
  , filterConfigReasoningJudge      :: Maybe JudgeYaml
  , filterConfigAgentJudge          :: Maybe JudgeYaml
  , filterConfigDefaultSystemPrompt :: Maybe Text
  , filterConfigRequireAuth         :: Bool
  , filterConfigMaxRequestsPerUser  :: Maybe Int
  , filterConfigRateLimitWindowSeconds :: Int
  , filterConfigAllowedOrigins      :: [Text]
  }

instance FromJSON FilterConfig where
  parseJSON = withObject "FilterConfig" $ \o ->
    FilterConfig
      <$> o .:  "filter_rules"
      <*> o .:? "classifier"
      <*> o .:? "agent"
      <*> o .:? "screener"
      <*> o .:? "pre_screener"
      <*> o .:? "code_guard"
      <*> o .:? "reasoning_judge"
      <*> o .:? "agent_judge"
      <*> o .:? "default_system_prompt"
      <*> o .:? "require_auth"           .!= False
      <*> o .:? "max_requests_per_user"
      <*> o .:? "rate_limit_window_seconds" .!= 60
      <*> o .:? "allowed_origins"            .!= defaultAllowedOrigins

data ScreenerYaml = ScreenerYaml
  { syUrl  :: String
  , syMode :: Text
  }

instance FromJSON ScreenerYaml where
  parseJSON = withObject "ScreenerYaml" $ \o ->
    ScreenerYaml
      <$> o .:  "url"
      <*> o .:? "mode" .!= "hard_block"

data PreScreenerYaml = PreScreenerYaml
  { psyUrl       :: String
  , psyMode      :: Text
  , psyThreshold :: Double
  }

instance FromJSON PreScreenerYaml where
  parseJSON = withObject "PreScreenerYaml" $ \o ->
    PreScreenerYaml
      <$> o .:  "url"
      <*> o .:? "mode"      .!= "hard_block"
      <*> o .:? "threshold" .!= 0.5

data CodeGuardYaml = CodeGuardYaml
  { cgyMode :: Text
  }

instance FromJSON CodeGuardYaml where
  parseJSON = withObject "CodeGuardYaml" $ \o ->
    CodeGuardYaml <$> o .:? "mode" .!= "hard_block"

data JudgeYaml = JudgeYaml
  { jyMode     :: Text
  , jyModelUrl :: Maybe String
  }

instance FromJSON JudgeYaml where
  parseJSON = withObject "JudgeYaml" $ \o ->
    JudgeYaml
      <$> o .:? "mode"      .!= "warn_only"
      <*> o .:? "model_url"

data ClassifierYaml = ClassifierYaml
  { cyPath           :: FilePath
  , cyBlockThreshold :: Double
  , cyWarnThreshold  :: Double
  , cyRuleId         :: Text
  , cyStreamTrigger  :: Maybe Double
  }

instance FromJSON ClassifierYaml where
  parseJSON = withObject "ClassifierYaml" $ \o ->
    ClassifierYaml
      <$> o .:  "path"
      <*> o .:? "block_threshold" .!= 0.85
      <*> o .:? "warn_threshold"  .!= 0.60
      <*> o .:? "rule_id"         .!= "ml-classifier"
      <*> o .:? "stream_trigger"

-- | Vite dev server + the proxy's own served-UI origin, so the out-of-box
-- dev experience is unaffected by the move away from a wildcard CORS policy.
defaultAllowedOrigins :: [Text]
defaultAllowedOrigins = ["http://localhost:5173", "http://localhost:8000"]

-- ---------------------------------------------------------------------------
-- Gate defaults
--
-- Used when a gate is switched on at runtime (PATCH /admin/config) but has
-- no section in config.yaml to take its settings from.
-- ---------------------------------------------------------------------------

-- | LLaMA Guard is served by the inference server, so default to its URL.
defaultScreenConfig :: Config -> ScreenConfig
defaultScreenConfig cfg = ScreenConfig
  { scUrl  = cfgModelServer cfg
  , scMode = SC.HardBlock
  }

-- | Matches the PromptGuard server's default port and the YAML defaults.
defaultPreScreenConfig :: PreScreenConfig
defaultPreScreenConfig = PreScreenConfig
  { pscUrl       = "http://localhost:8003"
  , pscMode      = PS.HardBlock
  , pscThreshold = 0.5
  }

defaultCodeGuardConfig :: CodeGuardConfig
defaultCodeGuardConfig = CodeGuardConfig { cgcMode = CG.HardBlock }

-- | Judges default to warn_only, matching the YAML default.
defaultJudgeConfig :: JudgeConfig
defaultJudgeConfig = JudgeConfig { jcMode = JWarnOnly, jcModelUrl = Nothing }

-- ---------------------------------------------------------------------------
-- Loaders
-- ---------------------------------------------------------------------------

loadConfig :: IO Config
loadConfig = do
  port      <- fromMaybe 8000 . (>>= readMaybe) <$> lookupEnv "PROXY_PORT"
  modelSrv  <- fromMaybe "http://localhost:8001" <$> lookupEnv "MODEL_SERVER_URL"
  dbPath    <- fromMaybe "audit.db"              <$> lookupEnv "AUDIT_DB_PATH"
  rulesPath <- fromMaybe "config.yaml"           <$> lookupEnv "FILTER_CONFIG_PATH"
  fc        <- loadFilterConfig rulesPath
  mClf      <- maybe (pure Nothing) loadClassifierConfig (filterConfigClassifier fc)
  let ay   = filterConfigAgent fc
      msc  = filterConfigScreener    fc >>= parseScreenerYaml
      mpsc = filterConfigPreScreener fc >>= parsePreScreenerYaml
      mcg  = filterConfigCodeGuard   fc >>= parseCodeGuardYaml
      mrj  = filterConfigReasoningJudge fc >>= parseJudgeYaml
      maj  = filterConfigAgentJudge     fc >>= parseJudgeYaml
  pure Config
    { cfgPort                = port
    , cfgModelServer         = modelSrv
    , cfgDbPath              = dbPath
    , cfgConfigPath          = rulesPath
    , cfgFilterRules         = filterConfigRules fc
    , cfgClassifier          = mClf
    , cfgToolExecutorUrl     = ay >>= ayToolExecutorUrl
    , cfgMaxAgentIter        = maybe 10   ayMaxIterations    ay
    , cfgHealthIntervalMs    = maybe 5000 ayHealthIntervalMs ay
    , cfgScreener            = msc
    , cfgPreScreener         = mpsc
    , cfgCodeGuard           = mcg
    , cfgReasoningJudge      = mrj
    , cfgAgentJudge          = maj
    , cfgDefaultSystemPrompt = filterConfigDefaultSystemPrompt fc
    , cfgRequireAuth         = filterConfigRequireAuth fc
    , cfgMaxRequestsPerUser  = filterConfigMaxRequestsPerUser fc
    , cfgRateLimitWindowSeconds = filterConfigRateLimitWindowSeconds fc
    , cfgAllowedOrigins      = filterConfigAllowedOrigins fc
    }

readFilterRules :: FilePath -> IO [FilterRule]
readFilterRules path = filterConfigRules <$> loadFilterConfig path

writeRules :: FilePath -> [FilterRule] -> IO ()
writeRules path rules = do
  exists <- doesFileExist path
  mExisting <- if exists
    then either (const Nothing) Just <$> Yaml.decodeFileEither @Value path
    else pure Nothing
  let rulesVal = toJSON rules
      updated  = case mExisting of
        Just (Object obj) -> Object (KM.insert (Key.fromText "filter_rules") rulesVal obj)
        _                 -> object ["filter_rules" .= rulesVal]
  Yaml.encodeFile path updated

loadFilterConfig :: FilePath -> IO FilterConfig
loadFilterConfig path = do
  exists <- doesFileExist path
  if not exists
    then pure (FilterConfig [] Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing False Nothing 60 defaultAllowedOrigins)
    else do
      result <- Yaml.decodeFileEither path
      case result of
        Left err -> do
          putStrLn $ "Warning: filter config parse error: " <> Yaml.prettyPrintParseException err
          pure (FilterConfig [] Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing False Nothing 60 defaultAllowedOrigins)
        Right fc -> pure fc

parseScreenerYaml :: ScreenerYaml -> Maybe ScreenConfig
parseScreenerYaml sy = Just ScreenConfig
  { scUrl  = syUrl sy
  , scMode = case syMode sy of
               "warn_only" -> SC.WarnOnly
               _           -> SC.HardBlock
  }

parsePreScreenerYaml :: PreScreenerYaml -> Maybe PreScreenConfig
parsePreScreenerYaml psy = Just PreScreenConfig
  { pscUrl       = psyUrl psy
  , pscMode      = case psyMode psy of
                     "warn_only" -> PS.WarnOnly
                     _           -> PS.HardBlock
  , pscThreshold = psyThreshold psy
  }

parseCodeGuardYaml :: CodeGuardYaml -> Maybe CodeGuardConfig
parseCodeGuardYaml cgy = Just CodeGuardConfig
  { cgcMode = case cgyMode cgy of
                "warn_only" -> CG.WarnOnly
                _           -> CG.HardBlock
  }

parseJudgeYaml :: JudgeYaml -> Maybe JudgeConfig
parseJudgeYaml jy = Just JudgeConfig
  { jcMode     = case jyMode jy of
                   "hard_block" -> JHardBlock
                   _            -> JWarnOnly
  , jcModelUrl = jyModelUrl jy
  }

loadClassifierConfig :: ClassifierYaml -> IO (Maybe ClassifierConfig)
loadClassifierConfig cy = do
  result <- loadClassifier (cyPath cy)
  case result of
    Left err -> do
      putStrLn $ "Warning: classifier load error (" <> cyPath cy <> "): " <> err
      pure Nothing
    Right clf -> pure $ Just ClassifierConfig
      { ccClassifier    = clf
      , ccBlockAt       = cyBlockThreshold cy
      , ccWarnAt        = cyWarnThreshold cy
      , ccRuleId        = cyRuleId cy
      , ccStreamTrigger = cyStreamTrigger cy
      }
