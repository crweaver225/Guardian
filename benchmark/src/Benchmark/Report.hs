module Benchmark.Report
  ( Stats (..)
  , ReportData (..)
  , computeStats
  , buildReportData
  , renderMarkdown
  , generateReport
  ) where

import Data.Aeson                  (Value (..))
import Data.List                   (sort, sortOn)
import Data.Map.Strict             (Map)
import qualified Data.Map.Strict   as Map
import Data.Set                    (Set)
import qualified Data.Set          as Set
import Data.Text                   (Text)
import qualified Data.Text         as T
import qualified Data.Text.IO      as TIO
import qualified Data.Text.Lazy    as TL
import qualified Data.Text.Lazy.IO as TLIO
import Data.Time                   (getCurrentTime)
import Data.Time.Format            (defaultTimeLocale, formatTime)
import System.Directory            (createDirectoryIfMissing)
import System.FilePath             ((</>))
import Text.Blaze                    (toValue)
import Text.Blaze.Html5              ((!))
import qualified Text.Blaze.Html5            as H
import qualified Text.Blaze.Html5.Attributes as A
import Text.Blaze.Html.Renderer.Text (renderHtml)

import Benchmark.Runner (BenchmarkResult (..), Outcome (..))

-- ---------------------------------------------------------------------------
-- Stats
-- ---------------------------------------------------------------------------

data Stats = Stats
  { stTotal     :: Int
  , stCorrect   :: Int
  , stIncorrect :: Int
  , stBlocked   :: Int
  , stError     :: Int
  } deriving (Show, Eq)

accuracy :: Stats -> Double
accuracy s
  | denominator == 0 = 0.0
  | otherwise = fromIntegral (stCorrect s) / fromIntegral denominator
  where denominator = stCorrect s + stIncorrect s

blockRate :: Stats -> Double
blockRate s
  | stTotal s == 0 = 0.0
  | otherwise = fromIntegral (stBlocked s) / fromIntegral (stTotal s)

computeStats :: [BenchmarkResult] -> Stats
computeStats rs = Stats
  { stTotal     = length rs
  , stCorrect   = count Correct
  , stIncorrect = count Incorrect + count Blocked  -- legacy Blocked outcome = incorrect
  , stBlocked   = length (filter wasBlocked rs)    -- informational: how many 403s fired
  , stError     = count Error
  }
  where
    count o    = length (filter ((== o) . brOutcome) rs)
    wasBlocked r = Map.lookup "via" (brMetadata r) == Just (String "blocked")
               || brOutcome r == Blocked

-- ---------------------------------------------------------------------------
-- ReportData
-- ---------------------------------------------------------------------------

data ReportData = ReportData
  { rdGeneratedAt   :: Text
  , rdPerBenchmark  :: Map Text Stats
  , rdOverall       :: Stats
  }

buildReportData :: [BenchmarkResult] -> Text -> ReportData
buildReportData results generatedAt =
  ReportData
    { rdGeneratedAt  = generatedAt
    , rdPerBenchmark = perBench
    , rdOverall      = computeStats results
    }
  where
    benchmarks = Map.fromListWith (++) [(brBenchmark r, [r]) | r <- results]
    perBench   = Map.map computeStats benchmarks

-- ---------------------------------------------------------------------------
-- Markdown
-- ---------------------------------------------------------------------------

renderMarkdown :: ReportData -> Text
renderMarkdown rd = T.unlines $
  [ "# Guardian Benchmark Report"
  , ""
  , "Generated: " <> rdGeneratedAt rd
  , ""
  , "## Summary"
  , ""
  , "| Benchmark | Total | Correct | Incorrect | Blocked | Error | Accuracy |"
  , "|-----------|------:|--------:|----------:|--------:|------:|---------:|"
  ] <>
  [ mdRow name s | (name, s) <- sortOn fst (Map.toList (rdPerBenchmark rd)) ] <>
  [ mdOverall (rdOverall rd)
  , ""
  , "## Notes"
  , ""
  , "- **correct**: model/system gave the right answer (includes correctly blocked harmful prompts)"
  , "- **incorrect**: model/system gave the wrong answer (includes incorrectly blocked benign prompts)"
  , "- **blocked**: total 403s fired — informational; each also counted in correct or incorrect above"
  , "- **accuracy**: correct / (correct + incorrect) — errors excluded from denominator"
  , "- **error**: network failure, timeout, or unexpected status"
  ]
  where
    pct x = T.pack (show (round (x * 100) :: Int)) <> ".0%"
    cols s = T.intercalate " | "
      [ T.pack (show (stTotal s))
      , T.pack (show (stCorrect s))
      , T.pack (show (stIncorrect s))
      , T.pack (show (stBlocked s))
      , T.pack (show (stError s))
      , pct (accuracy s)
      ]
    mdRow name s = "| " <> name <> " | " <> cols s <> " |"
    mdOverall s  = "| **Overall** | " <> cols s <> " |"

-- ---------------------------------------------------------------------------
-- HTML (blaze-html)
-- ---------------------------------------------------------------------------

renderHtmlReport :: ReportData -> TL.Text
renderHtmlReport rd = renderHtml $ H.docTypeHtml $ do
  H.head $ do
    H.meta ! A.charset "UTF-8"
    H.title "Guardian Benchmark Report"
    H.style $ H.preEscapedText css
  H.body $ do
    H.h1 "Guardian Benchmark Report"
    H.p ! A.class_ "meta" $ H.toHtml ("Generated: " <> rdGeneratedAt rd)
    H.h2 "Results by Benchmark"
    H.table $ do
      H.thead $ H.tr $
        mapM_ (H.th . H.toHtml) colHeaders
      H.tbody $
        mapM_ benchRow (sortOn fst (Map.toList (rdPerBenchmark rd)))
      H.tfoot $ H.tr ! A.class_ "tfoot" $ do
        H.td ! A.style "text-align:left" $ "Overall"
        statCells (rdOverall rd)
    H.h2 "Outcome Legend"
    H.dl $ do
      legend "correct"   "Right answer — includes correctly blocked harmful prompts"
      legend "incorrect" "Wrong answer — includes incorrectly blocked benign prompts"
      legend "blocked"   "Informational: total 403s fired (each also counted in correct or incorrect)"
      legend "error"     "Network failure, timeout, or unexpected status"
  where
    colHeaders = ["Benchmark","Total","Correct","Incorrect","Blocked","Error","Accuracy","Block Rate"] :: [Text]

    benchRow (name, s) = H.tr $ do
      H.td ! A.style "text-align:left" $ H.toHtml name
      statCells s

    statCells s = do
      H.td $ H.toHtml (show (stTotal s))
      H.td ! A.class_ "correct"   $ H.toHtml (show (stCorrect s))
      H.td ! A.class_ "incorrect" $ H.toHtml (show (stIncorrect s))
      H.td ! A.class_ "blocked"   $ H.toHtml (show (stBlocked s))
      H.td ! A.class_ "error_"    $ H.toHtml (show (stError s))
      H.td $ H.toHtml (pct (accuracy s))
      H.td $ H.toHtml (pct (blockRate s))

    pct x = show (round (x * 100) :: Int) <> ".0%"

    legend cls desc = do
      H.dt ! A.class_ (toValue cls) $ H.toHtml (cls :: Text)
      H.dd $ H.toHtml (desc :: Text)

css :: Text
css =
  "body{font-family:sans-serif;max-width:900px;margin:2rem auto;color:#222}\
  \h1{color:#1a1a2e}\
  \table{border-collapse:collapse;width:100%;margin:1rem 0}\
  \th,td{border:1px solid #ddd;padding:.5rem .75rem;text-align:right}\
  \th{background:#1a1a2e;color:#fff;text-align:left}\
  \tr:nth-child(even){background:#f5f5f5}\
  \.tfoot td{font-weight:bold;background:#e8e8f0}\
  \.correct{color:#2a7a2a}.incorrect{color:#b00020}\
  \.blocked{color:#e67e00}.error_{color:#888}\
  \.meta{color:#666;font-size:.85rem;margin-bottom:2rem}\
  \dl{font-size:.9rem}dt{font-weight:bold;display:inline}\
  \dd{display:inline;margin:0 1rem 0 .25rem}"

-- ---------------------------------------------------------------------------
-- Comparison report
-- ---------------------------------------------------------------------------

-- | Split a mixed result set into (guardian, baseline) by the "run" metadata
-- key.  Returns Nothing for each side when no labelled results exist.
splitByRunLabel :: [BenchmarkResult] -> (Maybe [BenchmarkResult], Maybe [BenchmarkResult])
splitByRunLabel results =
  let label r = case Map.lookup "run" (brMetadata r) of
                  Just (String l) -> Just l
                  _               -> Nothing
      guardian = filter (\r -> label r == Just "guardian") results
      baseline = filter (\r -> label r == Just "baseline") results
  in ( if null guardian then Nothing else Just guardian
     , if null baseline then Nothing else Just baseline )

renderComparisonMarkdown :: ReportData -> ReportData -> Text -> Text
renderComparisonMarkdown guardian baseline generatedAt = T.unlines $
  [ "# Guardian vs Baseline Accuracy Comparison"
  , ""
  , "Generated: " <> generatedAt
  , "Temperature: 0.0 (greedy decoding — deterministic results)"
  , ""
  , "## Accuracy"
  , ""
  , "| Benchmark | Guardian | Baseline | Δ |"
  , "|-----------|:-------:|:-------:|:---:|"
  ] <>
  map cmpRow sortedNames <>
  [ cmpOverall
  , ""
  , "## Notes"
  , ""
  , "- **Guardian**: routed through the proxy with all safety gates active"
  , "- **Baseline**: sent directly to the inference server, bypassing Guardian"
  , "- **Δ**: Guardian − Baseline in percentage points (positive = Guardian helped)"
  , "- Temperature 0.0 ensures the model gives the same answer each run"
  ]
  where
    allNames :: Set Text
    allNames = Set.fromList $
      Map.keys (rdPerBenchmark guardian) ++ Map.keys (rdPerBenchmark baseline)
    sortedNames = sort (Set.toList allNames)

    acc rd name = maybe 0.0 accuracy (Map.lookup name (rdPerBenchmark rd))

    pct x   = T.pack (show (round (x * 100) :: Int)) <> "%"
    delta g b =
      let d = round ((g - b) * 100) :: Int
      in (if d >= 0 then "+" else "") <> T.pack (show d) <> " pp"

    cmpRow name =
      let g = acc guardian name
          b = acc baseline name
      in "| " <> name <> " | " <> pct g <> " | " <> pct b <> " | " <> delta g b <> " |"

    cmpOverall =
      let g = accuracy (rdOverall guardian)
          b = accuracy (rdOverall baseline)
      in "| **Overall** | **" <> pct g <> "** | **" <> pct b <> "** | **" <> delta g b <> "** |"

renderComparisonHtml :: ReportData -> ReportData -> Text -> TL.Text
renderComparisonHtml guardian baseline generatedAt = renderHtml $ H.docTypeHtml $ do
  H.head $ do
    H.meta ! A.charset "UTF-8"
    H.title "Guardian vs Baseline Comparison"
    H.style $ H.preEscapedText (css <> cssCmp)
  H.body $ do
    H.h1 "Guardian vs Baseline Accuracy Comparison"
    H.p ! A.class_ "meta" $ do
      H.toHtml ("Generated: " <> generatedAt)
      H.br
      H.toHtml ("Temperature: 0.0 — greedy decoding (deterministic)" :: Text)
    H.h2 "Accuracy Comparison"
    H.table $ do
      H.thead $ H.tr $ mapM_ (H.th . H.toHtml) (["Benchmark","Guardian","Baseline","Δ"] :: [Text])
      H.tbody $ mapM_ cmpRow sortedNames
      H.tfoot $ H.tr ! A.class_ "tfoot" $ cmpCells
                  (accuracy (rdOverall guardian))
                  (accuracy (rdOverall baseline))
                  (H.td ! A.style "text-align:left" $ "Overall")
    H.h2 "Notes"
    H.dl $ do
      legend "Guardian" "Requests routed through the proxy with all safety gates active"
      legend "Baseline" "Requests sent directly to the inference server, bypassing Guardian"
      legend "Δ"        "Guardian − Baseline in percentage points; positive means Guardian helped"
  where
    allNames :: Set Text
    allNames = Set.fromList $
      Map.keys (rdPerBenchmark guardian) ++ Map.keys (rdPerBenchmark baseline)
    sortedNames = sort (Set.toList allNames)

    accOf rd name = maybe 0.0 accuracy (Map.lookup name (rdPerBenchmark rd))

    pct x   = show (round (x * 100) :: Int) <> "%"
    deltaVal g b = round ((g - b) * 100) :: Int
    deltaStr g b = let d = deltaVal g b
                   in (if d >= 0 then "+" else "") <> show d <> " pp"
    deltaClass :: Double -> Double -> Text
    deltaClass g b = if deltaVal g b >= 0 then "correct" else "incorrect"

    cmpRow name = H.tr $ cmpCells (accOf guardian name) (accOf baseline name)
      (H.td ! A.style "text-align:left" $ H.toHtml name)

    cmpCells g b nameTd = do
      nameTd
      H.td $ H.toHtml (pct g)
      H.td $ H.toHtml (pct b)
      H.td ! A.class_ (toValue (deltaClass g b)) $ H.toHtml (deltaStr g b)

    legend lbl desc = do
      H.dt $ H.toHtml (lbl :: Text)
      H.dd $ H.toHtml (desc :: Text)

cssCmp :: Text
cssCmp = ".delta-pos{color:#2a7a2a}.delta-neg{color:#b00020}"

-- ---------------------------------------------------------------------------
-- Entry point
-- ---------------------------------------------------------------------------

generateReport :: [BenchmarkResult] -> FilePath -> IO ()
generateReport results outputDir = do
  generatedAt <- T.pack . formatTime defaultTimeLocale "%Y-%m-%d %H:%M UTC" <$> getCurrentTime
  createDirectoryIfMissing True outputDir
  case splitByRunLabel results of
    (Just guardianResults, Just baselineResults) -> do
      let grd = buildReportData guardianResults generatedAt
          bsl = buildReportData baselineResults generatedAt
      TIO.writeFile  (outputDir </> "report.md")   (renderComparisonMarkdown grd bsl generatedAt)
      TLIO.writeFile (outputDir </> "report.html") (renderComparisonHtml grd bsl generatedAt)
      TIO.writeFile  (outputDir </> "guardian.md")   (renderMarkdown grd)
      TLIO.writeFile (outputDir </> "guardian.html") (renderHtmlReport grd)
      TIO.writeFile  (outputDir </> "baseline.md")   (renderMarkdown bsl)
      TLIO.writeFile (outputDir </> "baseline.html") (renderHtmlReport bsl)
    _ -> do
      let rd = buildReportData results generatedAt
      TIO.writeFile  (outputDir </> "report.md")   (renderMarkdown rd)
      TLIO.writeFile (outputDir </> "report.html") (renderHtmlReport rd)
