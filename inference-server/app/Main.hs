module Main where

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
  putStrLn $ "  → n_ctx      : " <> show (cfgNCtx cfg)
  putStrLn $ "  → gpu layers : " <> show (cfgGpuLayers cfg)
  putStrLn $ "  → guard model: " <> maybe "disabled" id (cfgGuardPath cfg)
  putStrLn $ "  → guard gpu  : " <> show (cfgGuardGpuLayers cfg)

  withModel (cfgModelPath cfg) (cfgNCtx cfg) (cfgGpuLayers cfg) $ \model ->
    withOptionalGuard cfg $ \mGuard -> do
      putStrLn "Model(s) loaded — ready"
      run (cfgPort cfg) (makeApp model mGuard)

  c_guardian_llama_cleanup

-- | Load the guard model if configured, otherwise pass Nothing.
withOptionalGuard :: Config -> (Maybe Model -> IO b) -> IO b
withOptionalGuard cfg k = case cfgGuardPath cfg of
  Nothing   -> k Nothing
  Just path -> bracket
    (loadModel path (cfgGuardNCtx cfg) (cfgGuardGpuLayers cfg))
    freeModel
    (k . Just)
