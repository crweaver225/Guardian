module InferenceServer.Config
  ( Config (..)
  , loadConfig
  ) where

import           Data.Maybe         (fromMaybe)
import           System.Environment (lookupEnv)
import           Text.Read          (readMaybe)

data Config = Config
  { cfgPort           :: Int
  , cfgModelPath      :: FilePath
  , cfgModelsDir      :: FilePath    -- MODELS_DIR,         default "models"
  , cfgNCtx           :: Int
  , cfgGpuLayers      :: Int        -- N_GPU_LAYERS,       default 0 (CPU)
  , cfgGuardPath      :: Maybe FilePath
  , cfgGuardNCtx      :: Int
  , cfgGuardGpuLayers :: Int        -- GUARD_GPU_LAYERS,   default 0 (CPU)
  , cfgJudgePath      :: Maybe FilePath
  , cfgJudgeNCtx      :: Int
  , cfgJudgeGpuLayers :: Int        -- JUDGE_GPU_LAYERS,   default 0 (CPU)
  , cfgFormatsPath    :: FilePath   -- MODEL_FORMATS, default <models dir>/formats.conf
  } deriving (Show)

loadConfig :: IO Config
loadConfig = do
  port           <- fromMaybe 8001 . (>>= readMaybe) <$> lookupEnv "INFERENCE_PORT"
  path           <- fromMaybe ""   <$> lookupEnv "MODEL_PATH"
  modelsDir      <- fromMaybe "models"              <$> lookupEnv "MODELS_DIR"
  nCtx           <- fromMaybe 2048 . (>>= readMaybe) <$> lookupEnv "N_CTX"
  gpuLayers      <- fromMaybe 0    . (>>= readMaybe) <$> lookupEnv "N_GPU_LAYERS"
  guardPathRaw   <- lookupEnv "GUARD_MODEL_PATH"
  let guardPath  = guardPathRaw >>= \p -> if null p then Nothing else Just p
  guardNCtx      <- fromMaybe 2048 . (>>= readMaybe) <$> lookupEnv "GUARD_N_CTX"
  guardGpuLayers <- fromMaybe 0    . (>>= readMaybe) <$> lookupEnv "GUARD_GPU_LAYERS"
  judgePathRaw   <- lookupEnv "JUDGE_MODEL_PATH"
  let judgePath  = judgePathRaw >>= \p -> if null p then Nothing else Just p
  judgeNCtx      <- fromMaybe 2048 . (>>= readMaybe) <$> lookupEnv "JUDGE_N_CTX"
  judgeGpuLayers <- fromMaybe 0    . (>>= readMaybe) <$> lookupEnv "JUDGE_GPU_LAYERS"
  formatsPath    <- fromMaybe (modelsDir <> "/formats.conf") <$> lookupEnv "MODEL_FORMATS"
  pure Config
    { cfgPort           = port
    , cfgModelPath      = path
    , cfgModelsDir      = modelsDir
    , cfgNCtx           = nCtx
    , cfgGpuLayers      = gpuLayers
    , cfgGuardPath      = guardPath
    , cfgGuardNCtx      = guardNCtx
    , cfgGuardGpuLayers = guardGpuLayers
    , cfgJudgePath      = judgePath
    , cfgJudgeNCtx      = judgeNCtx
    , cfgJudgeGpuLayers = judgeGpuLayers
    , cfgFormatsPath    = formatsPath
    }
