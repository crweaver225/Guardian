module Main where

import           Network.Wai.Handler.Warp (run)

import           InferenceServer.Config   (Config (..), loadConfig)
import           InferenceServer.FFI      (c_guardian_llama_cleanup, c_guardian_llama_init)
import           InferenceServer.Model    (withModel)
import           InferenceServer.Server   (makeApp)

main :: IO ()
main = do
  cfg <- loadConfig
  if null (cfgModelPath cfg)
    then error "MODEL_PATH environment variable is required"
    else pure ()

  c_guardian_llama_init

  putStrLn $ "Guardian Inference Server listening on :" <> show (cfgPort cfg)
  putStrLn $ "  → model : " <> cfgModelPath cfg
  putStrLn $ "  → n_ctx : " <> show (cfgNCtx cfg)

  withModel (cfgModelPath cfg) (cfgNCtx cfg) $ \model -> do
    putStrLn "Model loaded — ready"
    run (cfgPort cfg) (makeApp model)

  c_guardian_llama_cleanup
