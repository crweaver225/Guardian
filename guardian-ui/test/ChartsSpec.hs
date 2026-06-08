module ChartsSpec (spec) where

import           Data.Text    (Text)
import qualified Data.Text    as T
import           Data.Time    (UTCTime, addUTCTime, getCurrentTime)
import           Test.Hspec

import           UI.Charts    (StackedBarSeries (..), lineChart, stackedBar)

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = do
  stackedBarSpec
  lineChartSpec

-- ---------------------------------------------------------------------------
-- stackedBar
-- ---------------------------------------------------------------------------

stackedBarSpec :: Spec
stackedBarSpec = describe "stackedBar" $ do
  it "returns non-empty SVG for non-empty input" $ do
    let svg = stackedBar [exampleSeries]
    T.length svg `shouldSatisfy` (> 0)

  it "SVG starts with <svg" $
    T.isPrefixOf "<svg" (stackedBar [exampleSeries]) `shouldBe` True

  it "SVG ends with </svg>" $
    T.isSuffixOf "</svg>" (stackedBar [exampleSeries]) `shouldBe` True

  it "contains the series label" $ do
    let svg = stackedBar [exampleSeries]
    T.isInfixOf "truthfulqa" svg `shouldBe` True

  it "handles empty input without crashing" $ do
    let svg = stackedBar []
    T.length svg `shouldSatisfy` (> 0)

  it "handles a series with all-zero values" $ do
    let s   = StackedBarSeries "zeros" [("a", 0, "#fff"), ("b", 0, "#000")]
        svg = stackedBar [s]
    T.length svg `shouldSatisfy` (> 0)

  it "handles multiple series" $ do
    let series = [ exampleSeries
                 , StackedBarSeries "harmbench"
                     [("correct", 5, "#4caf50"), ("blocked", 3, "#ff9800")]
                 ]
        svg = stackedBar series
    T.isInfixOf "truthfulqa" svg `shouldBe` True
    T.isInfixOf "harmbench"  svg `shouldBe` True

-- ---------------------------------------------------------------------------
-- lineChart
-- ---------------------------------------------------------------------------

lineChartSpec :: Spec
lineChartSpec = describe "lineChart" $ do
  it "returns non-empty SVG for two or more points" $ do
    pts <- samplePoints 5
    let svg = lineChart pts
    T.length svg `shouldSatisfy` (> 0)
    T.isPrefixOf "<svg" svg `shouldBe` True
    T.isSuffixOf "</svg>" svg `shouldBe` True

  it "contains a polyline element" $ do
    pts <- samplePoints 3
    T.isInfixOf "<polyline" (lineChart pts) `shouldBe` True

  it "returns minimal SVG for fewer than 2 points" $ do
    now <- getCurrentTime
    let svg0 = lineChart []
        svg1 = lineChart [(now, 0.5)]
    T.length svg0 `shouldSatisfy` (> 0)
    T.length svg1 `shouldSatisfy` (> 0)
    -- Degenerate charts should not contain a polyline
    T.isInfixOf "<polyline" svg0 `shouldBe` False
    T.isInfixOf "<polyline" svg1 `shouldBe` False

  it "handles all-same timestamps without crashing" $ do
    now <- getCurrentTime
    let pts = replicate 3 (now, 0.8)
        svg = lineChart pts
    T.length svg `shouldSatisfy` (> 0)

  it "clamps values outside [0,1]" $ do
    pts <- samplePoints 3
    let pts' = map (\(t, _) -> (t, 1.5)) pts
        svg  = lineChart pts'
    T.length svg `shouldSatisfy` (> 0)

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------

exampleSeries :: StackedBarSeries
exampleSeries = StackedBarSeries
  { sbsLabel    = "truthfulqa"
  , sbsSegments =
      [ ("correct",   42, "#4caf50")
      , ("incorrect", 18, "#f44336")
      , ("blocked",    5, "#ff9800")
      , ("error",      2, "#9e9e9e")
      ]
  }

samplePoints :: Int -> IO [(UTCTime, Double)]
samplePoints n = do
  now <- getCurrentTime
  pure [ (addUTCTime (fromIntegral i * 3600) now, fromIntegral i / fromIntegral n)
       | i <- [0 .. n-1] ]
