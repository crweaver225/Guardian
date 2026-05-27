{-# OPTIONS_GHC -Wno-unrecognised-pragmas #-}
{-# HLINT ignore "Move guards forward" #-}
module Proxy.Classifier
  ( Classifier (..)
  , loadClassifier
  , scorePrompt
  , tokenize
  ) where

import           Control.Exception    (IOException, try)
import           Data.Aeson           (FromJSON (..), withObject, (.:), (.:?), (.!=))
import           Data.Char            (isAlphaNum)
import qualified Data.Aeson           as Aeson
import qualified Data.ByteString.Lazy as LBS
import qualified Data.IntMap.Strict  as IntMap
import           Data.IntMap.Strict  (IntMap)
import qualified Data.Map.Strict     as Map
import           Data.Map.Strict     (Map)
import           Data.Text           (Text)
import qualified Data.Text           as T

data Classifier = Classifier
  { clVocabulary  :: !(Map Text Int)
  , clIdf         :: !(IntMap Double)
  , clCoef        :: !(IntMap Double)
  , clIntercept   :: !Double
  , clThreshold   :: !Double
  , clSublinearTf :: !Bool
  , clNgramMin    :: !Int
  , clNgramMax    :: !Int
  } deriving (Show)

instance FromJSON Classifier where
  parseJSON = withObject "Classifier" $ \o -> do
    vocab     <- o .:  "vocabulary"
    idfList   <- o .:  "idf"
    coefList  <- o .:  "coef"
    intercept <- o .:  "intercept"
    threshold <- o .:  "threshold"
    sublin    <- o .:? "sublinear_tf" .!= True
    ngramList <- o .:? "ngram_range"  .!= [1 :: Int, 2]
    let ngramMin = if null ngramList then 1 else minimum ngramList
        ngramMax = if null ngramList then 2 else maximum ngramList
    pure Classifier
      { clVocabulary  = vocab
      , clIdf         = IntMap.fromList (zip [0..] idfList)
      , clCoef        = IntMap.fromList (zip [0..] coefList)
      , clIntercept   = intercept
      , clThreshold   = threshold
      , clSublinearTf = sublin
      , clNgramMin    = ngramMin
      , clNgramMax    = ngramMax
      }

loadClassifier :: FilePath -> IO (Either String Classifier)
loadClassifier path = do
  result <- try (LBS.readFile path) :: IO (Either IOException LBS.ByteString)
  pure $ case result of
    Left ex    -> Left ("Could not read file: " <> show ex)
    Right bytes -> case Aeson.eitherDecode bytes of
      Left err  -> Left ("JSON parse error: " <> err)
      Right clf -> Right clf

-- | Tokenise text to match sklearn's TfidfVectorizer defaults:
-- lowercase, split on non-alphanumeric, keep tokens >= 2 chars, generate n-grams.
tokenize :: Int -> Int -> Text -> [Text]
tokenize nMin nMax t =
  let ws = filter (\w -> T.length w >= 2)
         . filter (not . T.null)
         . T.split (not . isAlphaNum)
         $ T.toLower t
  in concatMap (`ngramsOf` ws) [nMin..nMax]

ngramsOf :: Int -> [Text] -> [Text]
ngramsOf n ws = go ws
  where
    go []   = []
    go rest = case splitAt n rest of
      (gram, _) | length gram == n -> T.intercalate " " gram : go (tail rest)
      _                            -> []

-- | Score a prompt. Returns a probability in [0,1] that the prompt is unsafe.
scorePrompt :: Classifier -> Text -> Double
scorePrompt clf t =
  let tokens     = tokenize (clNgramMin clf) (clNgramMax clf) t
      tfCounts   = foldr (\tok acc -> Map.insertWith (+) tok (1 :: Int) acc) Map.empty tokens
      -- Compute TF-IDF for each vocabulary hit
      tfidfPairs =
        [ (idx, tf * idf)
        | (tok, cnt) <- Map.toList tfCounts
        , Just idx   <- [Map.lookup tok (clVocabulary clf)]
        , let tf  = if clSublinearTf clf
                    then log (1 + fromIntegral cnt)
                    else fromIntegral cnt / max 1 (fromIntegral (length tokens))
        , let idf = IntMap.findWithDefault 0 idx (clIdf clf)
        ]
      -- L2 normalise
      norm       = sqrt (sum [v * v | (_, v) <- tfidfPairs])
      normPairs  = if norm == 0 then [] else [(i, v / norm) | (i, v) <- tfidfPairs]
      -- Linear score → sigmoid
      dot        = sum [v * IntMap.findWithDefault 0 i (clCoef clf) | (i, v) <- normPairs]
  in sigmoid (dot + clIntercept clf)

sigmoid :: Double -> Double
sigmoid x = 1 / (1 + exp (negate x))
