module Main where

import           Control.Concurrent       (newMVar)
import           Control.Exception        (bracket)
import           Network.Wai.Handler.Warp (run)

import           InferenceServer.Config   (Config (..), loadConfig)
import           InferenceServer.FFI      (c_guardian_llama_cleanup, c_guardian_llama_init)
import           InferenceServer.Model    (Model, freeModel, loadModel, withModel)
import           InferenceServer.Server   (makeApp)

main :: IO ()
main = do
  cfg <- loadConfig
  if null (cfgModelPath cfg)
    then error "MODEL_PATH environment variable is required"
    else pure ()

  c_guardian_llama_init

  putStrLn $ "Guardian Inference Server listening on :" <> show (cfgPort cfg)
  putStrLn $ "  → model      : " <> cfgModelPath cfg
  putStrLn $ "  → models dir : " <> cfgModelsDir cfg
  putStrLn $ "  → n_ctx      : " <> show (cfgNCtx cfg)
  putStrLn $ "  → gpu layers : " <> show (cfgGpuLayers cfg)
  putStrLn $ "  → guard model: " <> maybe "disabled" id (cfgGuardPath cfg)
  putStrLn $ "  → guard gpu  : " <> show (cfgGuardGpuLayers cfg)
  putStrLn $ "  → judge model: " <> maybe "disabled (falls back to main model)" id (cfgJudgePath cfg)
  putStrLn $ "  → judge gpu  : " <> show (cfgJudgeGpuLayers cfg)

  -- The active model is wrapped in an MVar to allow hot-swap via POST /models/activate.
  withModel (cfgModelPath cfg) (cfgNCtx cfg) (cfgGpuLayers cfg) $ \model ->
    withOptionalGuard cfg $ \mGuard ->
      withOptionalJudge cfg $ \mJudge -> do
        putStrLn "Model(s) loaded — ready"
        modelMVar <- newMVar model
        app <- makeApp cfg modelMVar mGuard mJudge
        run (cfgPort cfg) app

  c_guardian_llama_cleanup

-- | Load the guard model if configured, otherwise pass Nothing.
withOptionalGuard :: Config -> (Maybe Model -> IO b) -> IO b
withOptionalGuard cfg k = case cfgGuardPath cfg of
  Nothing   -> k Nothing
  Just path -> bracket
    (loadModel path (cfgGuardNCtx cfg) (cfgGuardGpuLayers cfg))
    freeModel
    (k . Just)

-- | Load the judge model if configured, otherwise pass Nothing.
-- When Nothing, /judge falls back to the main model.
-- If judge path == main model path, skip loading a second copy to avoid
-- doubling VRAM usage; the fallback-to-main behaviour is identical.
withOptionalJudge :: Config -> (Maybe Model -> IO b) -> IO b
withOptionalJudge cfg k = case cfgJudgePath cfg of
  Nothing   -> k Nothing
  Just path
    | path == cfgModelPath cfg -> do
        putStrLn "  → judge: reusing main model (same path, skipping duplicate load)"
        k Nothing
    | otherwise -> bracket
        (loadModel path (cfgJudgeNCtx cfg) (cfgJudgeGpuLayers cfg))
        freeModel
        (k . Just)
