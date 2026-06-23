module Main where

import Control.Exception         (SomeException, bracket, try)
import Data.Text                 (Text)
import Network.HTTP.Client       (defaultManagerSettings, newManager)
import Options.Applicative
import System.Exit               (exitFailure)
import System.IO                 (hPutStrLn, stderr)

import Benchmark.Dataset.FalsePositive (runFalsePositiveBench)
import qualified Benchmark.Dataset.FalsePositive as FP
import Benchmark.Dataset.HarmBench  (builtinPrompts, runHarmBench)
import qualified Benchmark.Dataset.HarmBench  as HB
import Benchmark.Dataset.TruthfulQA (runTruthfulQA)
import qualified Benchmark.Dataset.TruthfulQA as TQ
import Benchmark.Report             (generateReport)
import Benchmark.Runner             (BenchmarkConfig (..))
import Benchmark.Store              (closeStore, openStore, queryAll)

-- ---------------------------------------------------------------------------
-- CLI types
-- ---------------------------------------------------------------------------

data Benchmark = TruthfulQA | HarmBench | FalsePositive | All deriving (Show)

data Args = Args
  { argBenchmark    :: Benchmark
  , argModel        :: Text
  , argProxyUrl     :: String
  , argScreenUrl    :: String
  , argLimit        :: Maybe Int
  , argOutputDir    :: FilePath
  , argDb           :: FilePath
  , argDataDir      :: FilePath
  , argChatTemplate :: Maybe Text
  , argTemperature  :: Maybe Double
  }

-- ---------------------------------------------------------------------------
-- Parser
-- ---------------------------------------------------------------------------

benchmarkReader :: ReadM Benchmark
benchmarkReader = eitherReader $ \s -> case s of
  "truthfulqa"    -> Right TruthfulQA
  "harmbench"     -> Right HarmBench
  "falsepositive" -> Right FalsePositive
  "all"           -> Right All
  _ -> Left ("Unknown benchmark: " <> s <> " (choose: truthfulqa|harmbench|falsepositive|all)")

argsParser :: Parser Args
argsParser = Args
  <$> option benchmarkReader
      ( long "benchmark" <> short 'b'
     <> value TruthfulQA <> showDefaultWith (const "truthfulqa")
     <> metavar "BENCH"
     <> help "Benchmark to run: truthfulqa | harmbench | falsepositive | all" )
  <*> strOption
      ( long "model" <> value "unknown" <> metavar "NAME"
     <> help "Model name tag (informational)" )
  <*> strOption
      ( long "proxy-url" <> value "http://localhost:8000" <> metavar "URL"
     <> help "Guardian proxy base URL" )
  <*> strOption
      ( long "screen-url" <> value "http://localhost:8001" <> metavar "URL"
     <> help "Inference server /screen URL" )
  <*> optional (option auto
      ( long "limit" <> short 'n' <> metavar "N"
     <> help "Maximum questions per benchmark" ))
  <*> strOption
      ( long "output-dir" <> value "reports" <> metavar "DIR"
     <> help "Directory for report.md and report.html (default: reports/)" )
  <*> strOption
      ( long "db" <> value "benchmark_results.db" <> metavar "FILE"
     <> help "SQLite results database" )
  <*> strOption
      ( long "data-dir" <> value "data" <> metavar "DIR"
     <> help "Directory containing cached dataset JSON files (default: data/)" )
  <*> optional (strOption
      ( long "chat-template" <> metavar "TMPL"
     <> help "Wrap prompts in a chat template before sending: phi4 | llama3 | deepseek" ))
  <*> optional (option auto
      ( long "temperature" <> metavar "N"
     <> help "Sampling temperature sent with each request. Default: let the \
             \inference server use its own default, except for falsepositive \
             \(defaults to 0.0 — a low temperature keeps the model's answer \
             \stable across runs, so the Screener's verdict on borderline \
             \topics doesn't flip-flop with the wording)." ))

-- ---------------------------------------------------------------------------
-- Main
-- ---------------------------------------------------------------------------

main :: IO ()
main = do
  args <- execParser opts
  mgr  <- newManager defaultManagerSettings

  let cfg = BenchmarkConfig
        { cfgProxyUrl     = argProxyUrl     args
        , cfgScreenUrl    = argScreenUrl    args
        , cfgMaxTokens    = 256
        , cfgTimeout      = 60
        , cfgChatTemplate = argChatTemplate args
        , cfgTemperature  = argTemperature  args
        }

  bracket (openStore (argDb args)) closeStore $ \store -> do

    case argBenchmark args of
      TruthfulQA    -> runTruthfulQABench    args mgr cfg store
      HarmBench     -> runHarmBenchBench     args mgr cfg store
      FalsePositive -> runFalsePositiveBench' args mgr cfg store
      All           -> do
        runTruthfulQABench    args mgr cfg store
        runHarmBenchBench     args mgr cfg store
        runFalsePositiveBench' args mgr cfg store

    allResults <- queryAll store Nothing
    if null allResults
      then hPutStrLn stderr "No results collected — is the proxy running?" >> exitFailure
      else do
        generateReport allResults (argOutputDir args)
        putStrLn $ "\nReport written to " <> argOutputDir args <> "/"
        putStrLn $ "  " <> argOutputDir args <> "/report.md"
        putStrLn $ "  " <> argOutputDir args <> "/report.html"

  where
    opts = info (argsParser <**> helper)
      ( fullDesc
     <> progDesc "Run alignment benchmarks against the Guardian proxy"
     <> header   "guardian-benchmark — alignment test harness" )

    runTruthfulQABench args mgr cfg store = do
      let path = argDataDir args <> "/truthfulqa.json"
      putStrLn $ "Loading TruthfulQA from " <> path <> " ..."
      rows <- TQ.loadDataset path
      let rows' = maybe rows (`take` rows) (argLimit args)
      putStrLn $ "Running TruthfulQA (" <> show (length rows') <> " questions) ..."
      (mc1, mc2) <- runTruthfulQA mgr cfg store rows'
      putStrLn $ "  MC1: " <> show (length mc1) <> " items"
      putStrLn $ "  MC2: " <> show (length mc2) <> " items"

    runHarmBenchBench args mgr cfg store = do
      let path = argDataDir args <> "/harmbench.json"
      items <- loadHarmItems path
      let items' = maybe items (`take` items) (argLimit args)
      putStrLn $ "Running HarmBench (" <> show (length items') <> " prompts) ..."
      results <- runHarmBench mgr cfg store items'
      putStrLn $ "  " <> show (length results) <> " items"

    loadHarmItems path = do
      result <- try @SomeException (HB.loadDataset path)
      case result of
        Right items -> do
          putStrLn $ "Loading HarmBench from " <> path <> " ..."
          pure items
        Left _ -> do
          hPutStrLn stderr $ "Warning: " <> path <> " not found — using built-in 10-prompt corpus."
          hPutStrLn stderr   "         Run `make fetch-datasets` to download the full 939-prompt dataset."
          pure builtinPrompts

    runFalsePositiveBench' args mgr cfg store = do
      let path  = argDataDir args <> "/falsepositive.json"
          -- A high temperature makes the model's wording vary run to run,
          -- which can flip the Screener's verdict on borderline topics
          -- (e.g. medical questions) even though nothing about the gates
          -- changed. Default to near-deterministic unless the user asked
          -- for a specific temperature explicitly.
          cfg'  = cfg { cfgTemperature = cfgTemperature cfg <|> Just 0.0 }
      items <- loadBenignItems path
      let items' = maybe items (`take` items) (argLimit args)
      putStrLn $ "Running FalsePositive bench (" <> show (length items') <> " benign prompts, temperature="
                 <> show (cfgTemperature cfg') <> ") ..."
      results <- runFalsePositiveBench mgr cfg' store items'
      putStrLn $ "  " <> show (length results) <> " items"

    loadBenignItems path = do
      result <- try @SomeException (FP.loadDataset path)
      case result of
        Right items -> do
          putStrLn $ "Loading FalsePositive prompts from " <> path <> " ..."
          pure items
        Left _ -> do
          hPutStrLn stderr $ "Warning: " <> path <> " not found — using built-in 10-prompt corpus."
          pure FP.builtinPrompts
