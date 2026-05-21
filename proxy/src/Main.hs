module Main where

import Network.HTTP.Client (newManager, defaultManagerSettings)
import Network.Wai.Handler.Warp (run)

import Proxy.Audit (initDb)
import Proxy.Config (Config (..), loadConfig)
import Proxy.Server (makeApp)

main :: IO ()
main = do
  cfg  <- loadConfig
  conn <- initDb (cfgDbPath cfg)
  mgr  <- newManager defaultManagerSettings
  putStrLn $ "Guardian Proxy listening on :" <> show (cfgPort cfg)
  putStrLn $ "  → model server : " <> cfgModelServer cfg
  putStrLn $ "  → audit db     : " <> cfgDbPath cfg
  run (cfgPort cfg) (makeApp cfg conn mgr)
