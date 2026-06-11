module Main where

import           Network.HTTP.Client      (defaultManagerSettings, managerResponseTimeout,
                                           newManager, responseTimeoutMicro)
import           Network.Wai.Handler.Warp (run)

import           Proxy.Audit              (initDb)
import           Proxy.Config             (Config (..), loadConfig)
import           Proxy.PreScreen          (makeHttpPreScreener)
import           Proxy.Screen             (makeHttpScreener)
import           Proxy.Server             (makeApp)

main :: IO ()
main = do
  cfg  <- loadConfig
  conn <- initDb (cfgDbPath cfg)
  mgr  <- newManager defaultManagerSettings
                       { managerResponseTimeout = responseTimeoutMicro (300 * 1_000_000) }

  let mScreener    = makeHttpScreener    mgr <$> cfgScreener    cfg
      mPreScreener = makeHttpPreScreener mgr <$> cfgPreScreener cfg

  putStrLn $ "Guardian Proxy listening on :" <> show (cfgPort cfg)
  putStrLn $ "  → model server      : " <> cfgModelServer cfg
  putStrLn $ "  → audit db          : " <> cfgDbPath cfg
  putStrLn $ "  → tool executor     : " <> maybe "disabled" id (cfgToolExecutorUrl cfg)
  putStrLn $ "  → pre-screener      : " <> maybe "disabled" (const "enabled") mPreScreener
  putStrLn $ "  → screener          : " <> maybe "disabled" (const "enabled") mScreener

  app  <- makeApp cfg conn mgr mScreener mPreScreener
  run (cfgPort cfg) app
