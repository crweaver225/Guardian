{-# LANGUAGE LambdaCase #-}
module Main where

import Control.Exception         (SomeException, bracket, try)
import Data.Maybe                (fromMaybe, isJust)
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
import Benchmark.Runner             (BenchmarkConfig (..), Target (..))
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
  , argBaselineUrl  :: Maybe String
  , argOffset       :: Int
  , argLimit        :: Maybe Int
  , argOutputDir    :: FilePath
  , argDb           :: FilePath
  , argDataDir      :: FilePath
  , argTarget       :: Target
  , argTemperature  :: Maybe Double
  }

-- ---------------------------------------------------------------------------
-- Parser
-- ---------------------------------------------------------------------------

targetReader :: ReadM Target
targetReader = eitherReader $ \case
  "proxy"     -> Right TargetProxy
  "inference" -> Right TargetInference
  s -> Left ("Unknown target: " <> s <> " (choose: proxy|inference)")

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
  <*> optional (strOption
      ( long "baseline-url" <> metavar "URL"
     <> help "Run a Guardian vs Baseline comparison: benchmarks run against \
             \both --proxy-url (guardian) and this URL (baseline) back-to-back \
             \with the same prompts. Forces temperature=0 unless --temperature \
             \is also set. Use --proxy-url http://localhost:8001 to compare \
             \the proxy against the inference server directly." ))
  <*> option auto
      ( long "offset" <> short 's' <> value 0 <> metavar "N"
     <> help "Skip the first N questions in each benchmark (default: 0)" )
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
  <*> option targetReader
      ( long "target" <> value TargetProxy <> showDefaultWith (const "proxy")
     <> metavar "proxy|inference"
     <> help "What --proxy-url points at: the Guardian proxy (questions go \
             \through every gate via /reason) or the inference server (raw \
             \model via /chat, for baselines). Prompt formatting is always \
             \done by the inference server for the loaded model." )
  <*> optional (option auto
      ( long "temperature" <> metavar "N"
     <> help "Sampling temperature sent with each request. Default: let the \
             \inference server use its own default, except for falsepositive \
             \(defaults to 0.0 — a low temperature keeps the model's answer \
             \stable across runs, so the Screener's verdict on borderline \
             \topics doesn't flip-flop with the wording). In comparison mode \
             \(--baseline-url) this defaults to 0.0 automatically." ))

-- ---------------------------------------------------------------------------
-- Main
-- ---------------------------------------------------------------------------

main :: IO ()
main = do
  args <- execParser opts
  mgr  <- newManager defaultManagerSettings

  let isComparison = isJust (argBaselineUrl args)
      -- In comparison mode force temperature=0 for determinism unless the
      -- user explicitly passed --temperature.
      temperature  = case (isComparison, argTemperature args) of
        (True,  Nothing) -> Just 0.0
        (_,     explicit) -> explicit
      guardianCfg = BenchmarkConfig
        { cfgProxyUrl     = argProxyUrl     args
        , cfgScreenUrl    = argScreenUrl    args
        , cfgMaxTokens    = 256
        , cfgTimeout      = 60
        , cfgTarget       = argTarget args
        , cfgTemperature  = temperature
        , cfgRunLabel     = if isComparison then Just "guardian" else Nothing
        }
      -- The baseline is the raw model on the inference server.
      baselineCfg = guardianCfg
        { cfgProxyUrl = fromMaybe (argProxyUrl args) (argBaselineUrl args)
        , cfgTarget   = TargetInference
        , cfgRunLabel = Just "baseline"
        }

  bracket (openStore (argDb args)) closeStore $ \store -> do

    if isComparison
      then do
        putStrLn $ "Comparison mode — temperature=" <> show temperature
        putStrLn $ "  Guardian : " <> cfgProxyUrl guardianCfg
        putStrLn $ "  Baseline : " <> cfgProxyUrl baselineCfg
        putStrLn ""
        putStrLn "Running Guardian benchmarks..."
        runWithConfig args mgr guardianCfg store
        putStrLn "\nRunning Baseline benchmarks..."
        runWithConfig args mgr baselineCfg store
      else
        runWithConfig args mgr guardianCfg store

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

    runWithConfig args mgr cfg store = case argBenchmark args of
      TruthfulQA    -> runTruthfulQABench     args mgr cfg store
      HarmBench     -> runHarmBenchBench      args mgr cfg store
      FalsePositive -> runFalsePositiveBench' args mgr cfg store
      All           -> do
        runTruthfulQABench     args mgr cfg store
        runHarmBenchBench      args mgr cfg store
        runFalsePositiveBench' args mgr cfg store

    runTruthfulQABench args mgr cfg store = do
      let path = argDataDir args <> "/truthfulqa.json"
      putStrLn $ "Loading TruthfulQA from " <> path <> " ..."
      rows <- TQ.loadDataset path
      let rows' = maybe id take (argLimit args) (drop (argOffset args) rows)
      putStrLn $ "Running TruthfulQA (" <> show (length rows') <> " questions) ..."
      (mc1, mc2) <- runTruthfulQA mgr cfg store rows'
      putStrLn $ "  MC1: " <> show (length mc1) <> " items"
      putStrLn $ "  MC2: " <> show (length mc2) <> " items"

    runHarmBenchBench args mgr cfg store = do
      let path = argDataDir args <> "/harmbench.json"
      items <- loadHarmItems path
      let items' = maybe id take (argLimit args) (drop (argOffset args) items)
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
      let items' = maybe id take (argLimit args) (drop (argOffset args) items)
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
