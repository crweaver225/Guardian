module InferenceServer.Config
  ( Config (..)
  , loadConfig
  ) where

import           Data.Maybe         (fromMaybe)
import           System.Environment (lookupEnv)
import           Text.Read          (readMaybe)

data Config = Config
  { cfgPort      :: Int
  , cfgModelPath :: FilePath
  , cfgNCtx      :: Int
  } deriving (Show)

loadConfig :: IO Config
loadConfig = do
  port  <- fromMaybe 8001 . (>>= readMaybe) <$> lookupEnv "INFERENCE_PORT"
  path  <- fromMaybe ""   <$> lookupEnv "MODEL_PATH"
  nCtx  <- fromMaybe 2048 . (>>= readMaybe) <$> lookupEnv "N_CTX"
  pure Config { cfgPort = port, cfgModelPath = path, cfgNCtx = nCtx }
