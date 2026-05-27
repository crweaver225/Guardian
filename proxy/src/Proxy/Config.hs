module Proxy.Config
  ( Config (..)
  , ClassifierConfig (..)
  , loadConfig
  ) where

import           Data.Aeson          (FromJSON (..), withObject, (.:), (.:?), (.!=))
import           Data.Maybe          (fromMaybe)
import           Data.Text           (Text)
import qualified Data.Yaml           as Yaml
import           System.Directory    (doesFileExist)
import           System.Environment  (lookupEnv)
import           Text.Read           (readMaybe)

import           Proxy.Classifier    (Classifier, loadClassifier)
import           Proxy.Filter        (FilterRule)

-- ---------------------------------------------------------------------------
-- Public config types
-- ---------------------------------------------------------------------------

data ClassifierConfig = ClassifierConfig
  { ccClassifier :: !Classifier
  , ccBlockAt    :: !Double
  , ccWarnAt     :: !Double
  , ccRuleId     :: !Text
  } deriving (Show)

data Config = Config
  { cfgPort        :: Int
  , cfgModelServer :: String
  , cfgDbPath      :: FilePath
  , cfgFilterRules :: [FilterRule]
  , cfgClassifier  :: Maybe ClassifierConfig
  } deriving (Show)

-- ---------------------------------------------------------------------------
-- Internal YAML types
-- ---------------------------------------------------------------------------

data FilterConfig = FilterConfig
  { filterConfigRules      :: [FilterRule]
  , filterConfigClassifier :: Maybe ClassifierYaml
  }

instance FromJSON FilterConfig where
  parseJSON = withObject "FilterConfig" $ \o ->
    FilterConfig
      <$> o .:  "filter_rules"
      <*> o .:? "classifier"

data ClassifierYaml = ClassifierYaml
  { cyPath           :: FilePath
  , cyBlockThreshold :: Double
  , cyWarnThreshold  :: Double
  , cyRuleId         :: Text
  }

instance FromJSON ClassifierYaml where
  parseJSON = withObject "ClassifierYaml" $ \o ->
    ClassifierYaml
      <$> o .:  "path"
      <*> o .:? "block_threshold" .!= 0.85
      <*> o .:? "warn_threshold"  .!= 0.60
      <*> o .:? "rule_id"         .!= "ml-classifier"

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
  pure Config
    { cfgPort        = port
    , cfgModelServer = modelSrv
    , cfgDbPath      = dbPath
    , cfgFilterRules = filterConfigRules fc
    , cfgClassifier  = mClf
    }

loadFilterConfig :: FilePath -> IO FilterConfig
loadFilterConfig path = do
  exists <- doesFileExist path
  if not exists
    then pure (FilterConfig [] Nothing)
    else do
      result <- Yaml.decodeFileEither path
      case result of
        Left err -> do
          putStrLn $ "Warning: filter config parse error: " <> Yaml.prettyPrintParseException err
          pure (FilterConfig [] Nothing)
        Right fc -> pure fc

loadClassifierConfig :: ClassifierYaml -> IO (Maybe ClassifierConfig)
loadClassifierConfig cy = do
  result <- loadClassifier (cyPath cy)
  case result of
    Left err -> do
      putStrLn $ "Warning: classifier load error (" <> cyPath cy <> "): " <> err
      pure Nothing
    Right clf -> pure $ Just ClassifierConfig
      { ccClassifier = clf
      , ccBlockAt    = cyBlockThreshold cy
      , ccWarnAt     = cyWarnThreshold cy
      , ccRuleId     = cyRuleId cy
      }
