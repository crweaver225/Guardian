module Proxy.Config
  ( Config (..)
  , loadConfig
  ) where

import           Data.Maybe         (fromMaybe)
import           System.Environment (lookupEnv)
import           Text.Read          (readMaybe)

data Config = Config
  { cfgPort        :: Int
  , cfgModelServer :: String
  , cfgDbPath      :: FilePath
  } deriving (Show)

loadConfig :: IO Config
loadConfig = do
  port     <- fromMaybe 8000 . (>>= readMaybe) <$> lookupEnv "PROXY_PORT"
  modelSrv <- fromMaybe "http://localhost:8001" <$> lookupEnv "MODEL_SERVER_URL"
  dbPath   <- fromMaybe "audit.db"              <$> lookupEnv "AUDIT_DB_PATH"
  pure Config
    { cfgPort        = port
    , cfgModelServer = modelSrv
    , cfgDbPath      = dbPath
    }
