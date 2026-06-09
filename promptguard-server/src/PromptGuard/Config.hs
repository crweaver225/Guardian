module PromptGuard.Config
  ( Config (..)
  , loadConfig
  ) where

import Data.Maybe       (fromMaybe)
import System.Environment (lookupEnv)
import Text.Read        (readMaybe)

data Config = Config
  { cfgModelPath    :: Maybe FilePath  -- Nothing → start without model (tests)
  , cfgSpmModelPath :: Maybe FilePath  -- path to spm.model (SentencePiece tokenizer)
  , cfgPort         :: Int
  , cfgThreshold    :: Double          -- malicious > threshold → "malicious" verdict
  } deriving (Show)

loadConfig :: IO Config
loadConfig = do
  modelPath <- lookupEnv "PROMPTGUARD_MODEL_PATH"
  spmPath   <- lookupEnv "PROMPTGUARD_SPM_MODEL_PATH"
  port      <- fromMaybe 8003 . (>>= readMaybe) <$> lookupEnv "PROMPTGUARD_PORT"
  thresh    <- fromMaybe 0.5  . (>>= readMaybe) <$> lookupEnv "PROMPTGUARD_THRESHOLD"
  pure Config
    { cfgModelPath    = modelPath
    , cfgSpmModelPath = spmPath
    , cfgPort         = port
    , cfgThreshold    = thresh
    }
