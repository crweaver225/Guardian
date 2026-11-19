module Main where

import           Network.HTTP.Client      (defaultManagerSettings, managerResponseTimeout,
                                           newManager, responseTimeoutMicro)
import           Network.Wai.Handler.Warp (run)

import           Proxy.Audit              (initDb)
import           Data.Maybe               (fromMaybe)

import           Proxy.Config             (Config (..), defaultPreScreenConfig,
                                           defaultScreenConfig, loadConfig)
import           Proxy.PreScreen          (makeHttpPreScreener)
import           Proxy.Screen             (makeHttpScreener)
import           Proxy.Server             (makeApp)

main :: IO ()
main = do
  cfg  <- loadConfig
  conn <- initDb (cfgDbPath cfg)
  mgr  <- newManager defaultManagerSettings
                       { managerResponseTimeout = responseTimeoutMicro (300 * 1_000_000) }

  -- Always build the screener clients (from config.yaml, or the defaults if
  -- a section is missing) so a gate switched on later from the UI has a
  -- client to call. Whether each one actually runs is decided per request
  -- from the live config.
  let mScreener    = Just $ makeHttpScreener mgr
                       (fromMaybe (defaultScreenConfig cfg) (cfgScreener cfg))
      mPreScreener = Just $ makeHttpPreScreener mgr
                       (fromMaybe defaultPreScreenConfig (cfgPreScreener cfg))

  putStrLn $ "Guardian Proxy listening on :" <> show (cfgPort cfg)
  putStrLn $ "  → model server      : " <> cfgModelServer cfg
  putStrLn $ "  → audit db          : " <> cfgDbPath cfg
  putStrLn $ "  → tool executor     : " <> maybe "disabled" id (cfgToolExecutorUrl cfg)
  putStrLn $ "  → pre-screener      : " <> maybe "off in config.yaml" (const "on in config.yaml") (cfgPreScreener cfg)
  putStrLn $ "  → screener          : " <> maybe "off in config.yaml" (const "on in config.yaml") (cfgScreener cfg)
  putStrLn   "    (saved overrides from the Config page are applied on top)"

  app  <- makeApp cfg conn mgr mScreener mPreScreener
  run (cfgPort cfg) app
