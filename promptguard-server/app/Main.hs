module Main where

import Control.Exception        (bracket)
import Network.Wai.Handler.Warp (run)

import PromptGuard.Config (Config (..), loadConfig)
import PromptGuard.Model  (freeOnnxModel, loadOnnxModel)
import PromptGuard.Server (makeApp)

main :: IO ()
main = do
  cfg <- loadConfig

  putStrLn $ "PromptGuard Server listening on :" <> show (cfgPort cfg)

  case (cfgModelPath cfg, cfgSpmModelPath cfg) of
    (Just mp, Just sp) -> do
      putStrLn $ "  → model     : " <> mp
      putStrLn $ "  → spm.model : " <> sp
      putStrLn $ "  → threshold : " <> show (cfgThreshold cfg)
      bracket (loadOnnxModel mp sp) freeOnnxModel $ \model -> do
        putStrLn "Model loaded — ready"
        app <- makeApp cfg (Just model)
        run (cfgPort cfg) app
    _ -> do
      putStrLn "  → model     : disabled (set PROMPTGUARD_MODEL_PATH + PROMPTGUARD_SPM_MODEL_PATH)"
      putStrLn "  → /classify will return 503"
      app <- makeApp cfg Nothing
      run (cfgPort cfg) app
