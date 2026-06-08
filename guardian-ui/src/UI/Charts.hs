module UI.Charts
  ( StackedBarSeries (..)
  , stackedBar
  , lineChart
  ) where

import           Data.List  (foldl')
import           Data.Text  (Text)
import qualified Data.Text  as T
import           Data.Time  (UTCTime, diffUTCTime, formatTime, defaultTimeLocale)

-- ---------------------------------------------------------------------------
-- Types
-- ---------------------------------------------------------------------------

-- | One bar in a stacked bar chart: a label and a list of
-- (segment-label, value, CSS colour) triples.
data StackedBarSeries = StackedBarSeries
  { sbsLabel    :: Text
  , sbsSegments :: [(Text, Double, Text)]  -- (label, value, colour)
  } deriving (Show, Eq)

-- ---------------------------------------------------------------------------
-- stackedBar
-- ---------------------------------------------------------------------------

-- | Render a stacked bar chart as an SVG fragment.
-- Returns a minimal empty SVG on empty input.
stackedBar :: [StackedBarSeries] -> Text
stackedBar [] =
  "<svg viewBox=\"0 0 400 220\" xmlns=\"http://www.w3.org/2000/svg\"></svg>"
stackedBar series =
  let w      = 400 :: Int
      h      = 220 :: Int
      padL   = 44 :: Int
      padB   = 40 :: Int
      padT   = 10 :: Int
      chartH = h - padB - padT
      chartW = w - padL - 10
      n      = length series
      barW   = min 60 (chartW `div` n - 10)
      gap    = (chartW - barW * n) `div` (n + 1)
      maxVal = maximum
                 (map (sum . map (\(_, v, _) -> v) . sbsSegments) series)
      scaleY :: Double -> Int
      scaleY v = if maxVal == 0 then 0
                 else round (fromIntegral chartH * v / maxVal :: Double)

      renderBar :: Int -> StackedBarSeries -> [Text]
      renderBar i sbs =
        let x0            = padL + gap + i * (barW + gap)
            segs          = sbsSegments sbs
            (rects, _)    = foldl' (drawSeg x0) ([], padT + chartH) segs
            labelX        = x0 + barW `div` 2
            labelY        = padT + chartH + 20
        in rects ++
           [ svgText (ti labelX) (ti labelY) "middle" "11" (sbsLabel sbs) ]

      drawSeg :: Int -> ([Text], Int) -> (Text, Double, Text) -> ([Text], Int)
      drawSeg x0 (acc, yBottom) (lbl, v, col) =
        let segH = scaleY v
            y    = yBottom - segH
            rect = "<rect x=\"" <> ti x0
                <> "\" y=\"" <> ti y
                <> "\" width=\"" <> ti barW
                <> "\" height=\"" <> ti segH
                <> "\" fill=\"" <> col <> "\">"
                <> "<title>" <> lbl <> ": " <> tpct v maxVal <> "</title>"
                <> "</rect>"
        in (acc ++ [rect], y)

      yGridLines = concatMap (\pct ->
        let v = maxVal * fromIntegral (pct :: Int) / 100
            y = padT + chartH - scaleY v
        in [ "<line x1=\"" <> ti padL <> "\" y1=\"" <> ti y
               <> "\" x2=\"" <> ti (padL + chartW) <> "\" y2=\"" <> ti y
               <> "\" stroke=\"#e0e0e0\" stroke-width=\"1\"/>"
           , svgText (ti (padL - 4)) (ti (y + 4)) "end" "10"
               (T.pack (show (round v :: Int)))
           ]) [0, 25, 50, 75, 100 :: Int]

      axes =
        [ "<line x1=\"" <> ti padL <> "\" y1=\"" <> ti padT
            <> "\" x2=\"" <> ti padL <> "\" y2=\"" <> ti (padT + chartH)
            <> "\" stroke=\"#666\" stroke-width=\"1\"/>"
        , "<line x1=\"" <> ti padL <> "\" y1=\"" <> ti (padT + chartH)
            <> "\" x2=\"" <> ti (padL + chartW) <> "\" y2=\"" <> ti (padT + chartH)
            <> "\" stroke=\"#666\" stroke-width=\"1\"/>"
        ]

      bars = concatMap (uncurry renderBar) (zip [0..] series)
      body = T.concat (yGridLines ++ axes ++ bars)
  in "<svg viewBox=\"0 0 " <> ti w <> " " <> ti h
   <> "\" xmlns=\"http://www.w3.org/2000/svg\" style=\"font-family:sans-serif\">"
   <> body
   <> "</svg>"

-- ---------------------------------------------------------------------------
-- lineChart
-- ---------------------------------------------------------------------------

-- | Render accuracy-over-time as a line chart SVG (value in [0,1]).
-- Returns an empty SVG for fewer than 2 data points.
lineChart :: [(UTCTime, Double)] -> Text
lineChart pts | length pts < 2 =
  "<svg viewBox=\"0 0 400 200\" xmlns=\"http://www.w3.org/2000/svg\"></svg>"
lineChart pts =
  let w      = 400 :: Int
      h      = 200 :: Int
      padL   = 44 :: Int
      padB   = 30 :: Int
      padT   = 10 :: Int
      chartH = h - padB - padT
      chartW = w - padL - 10

      times  = map fst pts
      t0     = minimum times
      tLast  = maximum times
      tSpan  = realToFrac (diffUTCTime tLast t0) :: Double

      xPix :: UTCTime -> Int
      xPix t =
        if tSpan == 0 then padL + chartW `div` 2
        else padL + round (fromIntegral chartW
               * realToFrac (diffUTCTime t t0) / tSpan :: Double)

      yPix :: Double -> Int
      yPix v = padT + chartH
             - round (fromIntegral chartH * min 1 (max 0 v) :: Double)

      pointStr = T.intercalate " "
        [ ti (xPix t) <> "," <> ti (yPix v) | (t, v) <- pts ]

      dots = [ "<circle cx=\"" <> ti (xPix t)
               <> "\" cy=\"" <> ti (yPix v)
               <> "\" r=\"3\" fill=\"#2196f3\">"
               <> "<title>"
               <> T.pack (formatTime defaultTimeLocale "%Y-%m-%d" t)
               <> ": " <> tpct100 v
               <> "</title></circle>"
             | (t, v) <- pts ]

      xLabels =
        [ svgText (ti (xPix (fst (head pts)))) (ti (padT + chartH + 18))
            "middle" "10"
            (T.pack (formatTime defaultTimeLocale "%m/%d" (fst (head pts))))
        , svgText (ti (xPix (fst (last pts)))) (ti (padT + chartH + 18))
            "middle" "10"
            (T.pack (formatTime defaultTimeLocale "%m/%d" (fst (last pts))))
        ]

      yLabels =
        [ svgText (ti (padL - 4)) (ti (yPix (fromIntegral p / 100) + 4))
            "end" "10" (ti p <> "%")
        | p <- [0, 50, 100 :: Int] ]

      axes =
        [ "<line x1=\"" <> ti padL <> "\" y1=\"" <> ti padT
            <> "\" x2=\"" <> ti padL <> "\" y2=\"" <> ti (padT + chartH)
            <> "\" stroke=\"#666\"/>"
        , "<line x1=\"" <> ti padL <> "\" y1=\"" <> ti (padT + chartH)
            <> "\" x2=\"" <> ti (padL + chartW) <> "\" y2=\"" <> ti (padT + chartH)
            <> "\" stroke=\"#666\"/>"
        ]

      polyline = "<polyline points=\"" <> pointStr
                   <> "\" fill=\"none\" stroke=\"#2196f3\" stroke-width=\"2\"/>"

      body = T.concat (axes ++ yLabels ++ xLabels ++ [polyline] ++ dots)
  in "<svg viewBox=\"0 0 " <> ti w <> " " <> ti h
   <> "\" xmlns=\"http://www.w3.org/2000/svg\" style=\"font-family:sans-serif\">"
   <> body
   <> "</svg>"

-- ---------------------------------------------------------------------------
-- Internal helpers
-- ---------------------------------------------------------------------------

ti :: Show a => a -> Text
ti = T.pack . show

-- | "42%" style label from a value relative to a total.
tpct :: Double -> Double -> Text
tpct v total
  | total == 0 = "0%"
  | otherwise  = T.pack (show (round (v / total * 100) :: Int)) <> "%"

-- | "42%" style label from a [0,1] fraction.
tpct100 :: Double -> Text
tpct100 v = T.pack (show (round (v * 100) :: Int)) <> "%"

svgText :: Text -> Text -> Text -> Text -> Text -> Text
svgText x y anchor fontSize content =
  "<text x=\"" <> x <> "\" y=\"" <> y
    <> "\" text-anchor=\"" <> anchor
    <> "\" font-size=\"" <> fontSize <> "\">"
    <> content <> "</text>"
