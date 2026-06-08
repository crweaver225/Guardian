module Main (main) where

import           Graphics.UI.Threepenny.Core (defaultConfig, jsPort, jsStatic,
                                              startGUI)
import           Network.HTTP.Client        (defaultManagerSettings, newManager)
import           Options.Applicative

import           Paths_guardian_ui          (getDataDir)
import           UI.App                     (AppConfig (..), setup)

-- ---------------------------------------------------------------------------
-- CLI
-- ---------------------------------------------------------------------------

data Opts = Opts
  { optPort       :: Int
  , optProxyUrl   :: String
  , optBenchDb    :: FilePath
  , optBaselineDb :: FilePath
  } deriving (Show)

optsParser :: Parser Opts
optsParser = Opts
  <$> option auto
        ( long "port" <> short 'p'
          <> metavar "PORT"
          <> help "Port for the UI server"
          <> value 8080 <> showDefault )
  <*> strOption
        ( long "proxy-url"
          <> metavar "URL"
          <> help "Guardian proxy base URL"
          <> value "http://localhost:8000" <> showDefault )
  <*> strOption
        ( long "bench-db"
          <> metavar "PATH"
          <> help "Proxy benchmark results database"
          <> value "benchmark_results.db" <> showDefault )
  <*> strOption
        ( long "baseline-db"
          <> metavar "PATH"
          <> help "Baseline (no-proxy) benchmark results database"
          <> value "baseline_results.db" <> showDefault )

-- ---------------------------------------------------------------------------
-- main
-- ---------------------------------------------------------------------------

main :: IO ()
main = do
  opts    <- execParser (info (optsParser <**> helper)
               (fullDesc <> progDesc "Guardian local web UI"))
  mgr     <- newManager defaultManagerSettings
  dataDir <- getDataDir
  let cfg = AppConfig
        { acProxyUrl    = optProxyUrl   opts
        , acBenchDbPath = optBenchDb    opts
        , acBaselineDb  = optBaselineDb opts
        }
      tpCfg = defaultConfig
        { jsPort   = Just (optPort opts)
        , jsStatic = Just dataDir
        }
  putStrLn $ "Guardian UI running at http://localhost:" ++ show (optPort opts)
  startGUI tpCfg (setup cfg mgr)
