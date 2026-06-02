module Main where

import           Network.HTTP.Client      (defaultManagerSettings, newManager)
import           Network.Wai.Handler.Warp (run)

import           Proxy.Audit              (initDb)
import           Proxy.Config             (Config (..), loadConfig)
import           Proxy.Screen             (makeHttpScreener)
import           Proxy.Server             (makeApp)

main :: IO ()
main = do
  cfg  <- loadConfig
  conn <- initDb (cfgDbPath cfg)
  mgr  <- newManager defaultManagerSettings

  let mScreener = makeHttpScreener mgr <$> cfgScreener cfg

  putStrLn $ "Guardian Proxy listening on :" <> show (cfgPort cfg)
  putStrLn $ "  → model server      : " <> cfgModelServer cfg
  putStrLn $ "  → audit db          : " <> cfgDbPath cfg
  putStrLn $ "  → tool executor     : " <> maybe "disabled" id (cfgToolExecutorUrl cfg)
  putStrLn $ "  → screener          : " <> maybe "disabled" (const "enabled") mScreener

  app  <- makeApp cfg conn mgr mScreener
  run (cfgPort cfg) app
