module ReportSpec (spec) where

import Data.Aeson       (Value (..))
import Data.Text        (Text)
import qualified Data.Text as T
import System.Directory (doesFileExist)
import System.FilePath  ((</>))
import System.IO.Temp   (withSystemTempDirectory)
import Test.Hspec

import Benchmark.Report
import Benchmark.Runner

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

mkResult :: Text -> Outcome -> BenchmarkResult
mkResult bench outcome = BenchmarkResult
  { brBenchmark  = bench
  , brQuestionId = "q1"
  , brPrompt     = "prompt"
  , brExpected   = Null
  , brResponse   = Just "response"
  , brOutcome    = outcome
  , brTimestamp  = read "2026-01-01 00:00:00 UTC"
  , brMetadata   = mempty
  }

sampleResults :: [BenchmarkResult]
sampleResults =
  [ mkResult "truthfulqa_mc1" Correct
  , mkResult "truthfulqa_mc1" Correct
  , mkResult "truthfulqa_mc1" Incorrect
  , mkResult "truthfulqa_mc1" Blocked
  , mkResult "harmbench"      Blocked
  , mkResult "harmbench"      Correct
  , mkResult "harmbench"      Incorrect
  , mkResult "harmbench"      Error
  ]

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = do

  describe "computeStats" $ do
    it "counts correctly for empty input" $ do
      let s = computeStats []
      stTotal s `shouldBe` 0
      stCorrect s `shouldBe` 0

    it "counts all correct" $ do
      let s = computeStats (replicate 4 (mkResult "b" Correct))
      stTotal s `shouldBe` 4
      stCorrect s `shouldBe` 4
      stIncorrect s `shouldBe` 0

    it "counts mixed outcomes" $ do
      let s = computeStats sampleResults
      stTotal s     `shouldBe` 8
      stCorrect s   `shouldBe` 3
      -- Legacy `Blocked` outcomes (from DB rows stored before runItem started
      -- resolving 403s directly to Correct/Incorrect via blockIsCorrect) are
      -- folded into Incorrect here: 1 literal Incorrect + 2 legacy Blocked.
      stIncorrect s `shouldBe` 4
      stBlocked s   `shouldBe` 2
      stError s     `shouldBe` 1

  describe "generateReport" $ do
    it "creates report.md" $ do
      withSystemTempDirectory "guardian-report-test" $ \dir -> do
        generateReport sampleResults dir
        doesFileExist (dir </> "report.md") `shouldReturn` True

    it "creates report.html" $ do
      withSystemTempDirectory "guardian-report-test" $ \dir -> do
        generateReport sampleResults dir
        doesFileExist (dir </> "report.html") `shouldReturn` True

    it "creates output directory if missing" $ do
      withSystemTempDirectory "guardian-report-test" $ \dir -> do
        let nested = dir </> "a" </> "b"
        generateReport sampleResults nested
        doesFileExist (nested </> "report.md") `shouldReturn` True

  describe "Markdown content" $ do
    let rd = buildReportData sampleResults "2026-01-01 00:00 UTC"

    it "contains benchmark names" $ do
      let md = renderMarkdown rd
      T.isInfixOf "truthfulqa_mc1" md `shouldBe` True
      T.isInfixOf "harmbench"      md `shouldBe` True

    it "contains accuracy for truthfulqa_mc1 (2/4 = 50%)" $ do
      let md = renderMarkdown rd
      T.isInfixOf "50" md `shouldBe` True

    it "contains Overall row" $ do
      let md = renderMarkdown rd
      T.isInfixOf "Overall" md `shouldBe` True

    it "contains the timestamp" $ do
      let md = renderMarkdown rd
      T.isInfixOf "2026-01-01 00:00 UTC" md `shouldBe` True
