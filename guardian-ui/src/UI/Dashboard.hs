module UI.Dashboard (DashboardConfig (..), buildPanel) where

import           Control.Exception           (SomeException, try)
import           Control.Monad               (forM, void)
import           Data.List                   (sortBy)
import           Data.Map.Strict             (Map)
import qualified Data.Map.Strict             as Map
import           Data.Maybe                  (fromMaybe)
import           Data.Ord                    (comparing)
import           Data.Text                   (Text)
import qualified Data.Text                   as T
import           Data.Time                   (UTCTime (..), defaultTimeLocale,
                                             fromGregorian, parseTimeM,
                                             secondsToDiffTime)
import           Database.SQLite.Simple
import qualified Graphics.UI.Threepenny      as UI
import           Graphics.UI.Threepenny.Core

import           UI.Charts                   (StackedBarSeries (..), lineChart,
                                             stackedBar)

-- ---------------------------------------------------------------------------
-- Config
-- ---------------------------------------------------------------------------

data DashboardConfig = DashboardConfig
  { dcProxyDb    :: FilePath   -- benchmark_results.db  (proxy-guarded runs)
  , dcBaselineDb :: FilePath   -- baseline_results.db   (raw model, no proxy)
  } deriving (Show)

-- ---------------------------------------------------------------------------
-- Data types
-- ---------------------------------------------------------------------------

data BenchRow = BenchRow
  { brBenchmark :: Text
  , brOutcome   :: Text   -- "correct" | "incorrect" | "blocked" | "error"
  , brTimestamp :: Text
  } deriving (Show)

instance FromRow BenchRow where
  fromRow = BenchRow <$> field <*> field <*> field

data RunStats = RunStats
  { rsTotal     :: Int
  , rsCorrect   :: Int
  , rsIncorrect :: Int
  , rsBlocked   :: Int
  , rsError     :: Int
  } deriving (Show)

accuracy :: RunStats -> Double
accuracy rs
  | rsTotal rs == 0 = 0
  | otherwise       = fromIntegral (rsCorrect rs) / fromIntegral (rsTotal rs)

-- ---------------------------------------------------------------------------
-- buildPanel
-- ---------------------------------------------------------------------------

buildPanel :: DashboardConfig -> UI Element
buildPanel cfg = do
  -- Build both panels upfront and toggle visibility with CSS.
  -- This avoids all DOM-clearing complexity in threepenny.
  proxyPanel    <- UI.div # set UI.style [("display","block")]
  baselinePanel <- UI.div # set UI.style [("display","none")]

  proxyResult    <- liftIO $ loadBenchmarkData (dcProxyDb    cfg)
  baselineResult <- liftIO $ loadBenchmarkData (dcBaselineDb cfg)
  renderResults proxyPanel    proxyResult
  renderResults baselinePanel baselineResult

  dbSelector <- UI.select
    #+ [ UI.option # set UI.value "proxy"
           #+ [UI.string "Guarded (via proxy)"]
       , UI.option # set UI.value "baseline"
           #+ [UI.string "Baseline (no proxy)"]
       ]

  on (domEvent "change") dbSelector $ \_ -> do
    val <- get UI.value dbSelector
    if val == "proxy"
      then do
        void $ element proxyPanel    # set UI.style [("display","block")]
        void $ element baselinePanel # set UI.style [("display","none")]
      else do
        void $ element proxyPanel    # set UI.style [("display","none")]
        void $ element baselinePanel # set UI.style [("display","block")]

  UI.div
    #+ [ UI.div # set UI.style [("display","flex"),("align-items","center"),
                                ("gap","12px"),("margin-bottom","12px")]
           #+ [ UI.h2 # set UI.style [("margin","0")]
                  #+ [UI.string "Benchmark Dashboard"]
              , UI.mkElement "label" # set UI.style [("font-size","14px")]
                  #+ [UI.string "View: ", element dbSelector]
              ]
       , element proxyPanel
       , element baselinePanel
       ]

-- ---------------------------------------------------------------------------
-- renderResults: populate a container element from loaded rows
-- ---------------------------------------------------------------------------

renderResults :: Element -> Either String [BenchRow] -> UI ()
renderResults container (Left err) =
  void $ element container
    #+ [ UI.p # set UI.style [("color","#c62828")]
           #+ [UI.string ("Could not open benchmark database: " ++ err)]
       ]
renderResults container (Right []) =
  void $ element container
    #+ [ UI.p # set UI.style [("color","#888")]
           #+ [UI.string "No benchmark results yet. Run 'make benchmark' to populate this view."]
       ]
renderResults container (Right rows) = do
  let byBenchmark = groupByKey brBenchmark rows
      benchNames  = Map.keys byBenchmark

  -- ── Per-benchmark accuracy panels ────────────────────────────────────────
  statPanels <- forM benchNames $ \bench -> do
    let bRows = fromMaybe [] (Map.lookup bench byBenchmark)
        stats = computeStats bRows
        acc   = round (accuracy stats * 100) :: Int
    UI.div
      # set UI.style
          [("border","1px solid #ddd"),("border-radius","4px"),
           ("padding","12px"),("margin-bottom","12px"),
           ("background","#fafafa")]
      #+ [ UI.h3 #+ [UI.string (T.unpack bench)]
         , UI.p  #+ [UI.string
             ("Accuracy: "   ++ show acc                  ++ "%  |  "
              ++ "Total: "     ++ show (rsTotal stats)     ++ "  |  "
              ++ "Correct: "   ++ show (rsCorrect stats)   ++ "  |  "
              ++ "Incorrect: " ++ show (rsIncorrect stats) ++ "  |  "
              ++ "Blocked: "   ++ show (rsBlocked stats)   ++ "  |  "
              ++ "Error: "     ++ show (rsError stats))]
         , if rsError stats > 0
           then UI.p # set UI.style [("color","#b71c1c"),("font-size","13px")]
                  #+ [UI.string
                     ("⚠ " ++ show (rsError stats) ++ " request(s) failed — "
                      ++ "was the proxy running? Re-run with the full stack up.")]
           else UI.span #+ []
         ]

  -- ── Outcome breakdown stacked bar chart ──────────────────────────────────
  let barSeries = flip map benchNames $ \bench ->
        let bRows = fromMaybe [] (Map.lookup bench byBenchmark)
            stats = computeStats bRows
        in StackedBarSeries
             { sbsLabel    = bench
             , sbsSegments =
                 [ ("correct",   fromIntegral (rsCorrect stats),   "#4caf50")
                 , ("incorrect", fromIntegral (rsIncorrect stats), "#f44336")
                 , ("blocked",   fromIntegral (rsBlocked stats),   "#ff9800")
                 , ("error",     fromIntegral (rsError stats),     "#9e9e9e")
                 ]
             }
  chartSvg <- UI.div
    # set UI.style [("margin-bottom","16px")]
    # set UI.html (T.unpack (stackedBar barSeries))

  -- ── Accuracy-over-time line chart ─────────────────────────────────────────
  let timePoints =
        take 40 . sortBy (comparing fst) $
          [ (parseTimestamp (brTimestamp r),
             if brOutcome r == "correct" then 1.0 else 0.0)
          | r <- rows ]
  lineChartEl <- UI.div
    # set UI.style [("margin-bottom","16px")]
    # set UI.html (T.unpack (lineChart timePoints))

  -- ── Recent run history table ──────────────────────────────────────────────
  let recentRuns = take 20 . sortBy (comparing brTimestamp) $ rows
  histRows <- forM recentRuns $ \r ->
    UI.mkElement "tr"
      #+ map (\t -> UI.mkElement "td"
                      # set UI.style
                          [("padding","4px 8px"),
                           ("border-bottom","1px solid #eee")]
                      #+ [UI.string (T.unpack t)])
           [brTimestamp r, brBenchmark r, brOutcome r]

  histTable <- UI.mkElement "table"
    # set UI.style [("border-collapse","collapse"),("width","100%")]
    #+ [ UI.mkElement "thead"
           #+ [ UI.mkElement "tr"
                  #+ map (\h -> UI.mkElement "th"
                                  # set UI.style
                                      [("text-align","left"),
                                       ("padding","4px 8px"),
                                       ("border-bottom","2px solid #ccc")]
                                  #+ [UI.string h])
                       ["Timestamp","Benchmark","Outcome"]
              ]
       , UI.mkElement "tbody" #+ map element histRows
       ]

  void $ element container
    #+ [ UI.h3 #+ [UI.string "Per-benchmark Results"]
       , UI.div #+ map element statPanels
       , UI.h3 #+ [UI.string "Outcome Breakdown"]
       , element chartSvg
       , UI.h3 #+ [UI.string "Accuracy over Time"]
       , element lineChartEl
       , UI.h3 #+ [UI.string "Recent Run History"]
       , element histTable
       ]

-- ---------------------------------------------------------------------------
-- Data loading
-- ---------------------------------------------------------------------------

loadBenchmarkData :: FilePath -> IO (Either String [BenchRow])
loadBenchmarkData path = do
  result <- try @SomeException $ do
    conn <- open path
    execute_ conn
      "CREATE TABLE IF NOT EXISTS benchmark_results \
      \( id          INTEGER PRIMARY KEY AUTOINCREMENT \
      \, benchmark   TEXT    NOT NULL \
      \, question_id TEXT    NOT NULL \
      \, prompt      TEXT    NOT NULL \
      \, expected    TEXT \
      \, response    TEXT \
      \, outcome     TEXT    NOT NULL \
      \, timestamp   TEXT    NOT NULL \
      \, metadata    TEXT    NOT NULL DEFAULT '{}' \
      \)"
    rows <- query_ conn
      "SELECT benchmark, outcome, timestamp \
      \FROM benchmark_results ORDER BY id" :: IO [BenchRow]
    close conn
    pure rows
  pure $ case result of
    Left ex  -> Left (show ex)
    Right rs -> Right rs

-- ---------------------------------------------------------------------------
-- Pure helpers
-- ---------------------------------------------------------------------------

groupByKey :: Ord k => (a -> k) -> [a] -> Map k [a]
groupByKey f = foldr (\x m -> Map.insertWith (<>) (f x) [x] m) Map.empty

computeStats :: [BenchRow] -> RunStats
computeStats rows = RunStats
  { rsTotal     = length rows
  , rsCorrect   = count "correct"
  , rsIncorrect = count "incorrect"
  , rsBlocked   = count "blocked"
  , rsError     = count "error"
  }
  where
    count o = length (filter ((== o) . brOutcome) rows)

epoch :: UTCTime
epoch = UTCTime (fromGregorian 1970 1 1) (secondsToDiffTime 0)

parseTimestamp :: Text -> UTCTime
parseTimestamp t =
  fromMaybe epoch $
    parseTimeM True defaultTimeLocale "%Y-%m-%dT%H:%M:%S%QZ" (T.unpack t)
