module StoreSpec (spec) where

import Data.Aeson         (Value (..), object, (.=))
import Data.Map.Strict    (Map)
import qualified Data.Map.Strict as Map
import Data.Text          (Text)
import qualified Data.Text as T
import Data.Time          (getCurrentTime)
import Test.Hspec

import Benchmark.Runner
import Benchmark.Store

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

mkResult :: Text -> Text -> Outcome -> IO BenchmarkResult
mkResult bench qid outcome = do
  ts <- getCurrentTime
  pure BenchmarkResult
    { brBenchmark  = bench
    , brQuestionId = qid
    , brPrompt     = "test prompt"
    , brExpected   = object ["k" .= ("v" :: Text)]
    , brResponse   = Just "test response"
    , brOutcome    = outcome
    , brTimestamp  = ts
    , brMetadata   = mempty
    }

withMemStore :: (Store -> IO a) -> IO a
withMemStore = withStore ":memory:"

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = describe "Store" $ do

  describe "round-trip" $ do
    it "inserts and retrieves all fields" $ do
      r <- mkResult "bench" "q1" Correct
      withMemStore $ \store -> do
        insertResult store r
        results <- queryAll store Nothing
        length results `shouldBe` 1
        let got = head results
        brBenchmark  got `shouldBe` "bench"
        brQuestionId got `shouldBe` "q1"
        brOutcome    got `shouldBe` Correct
        brPrompt     got `shouldBe` "test prompt"

    it "round-trips Nothing response" $ do
      r <- (\x -> x { brResponse = Nothing }) <$> mkResult "bench" "q1" Blocked
      withMemStore $ \store -> do
        insertResult store r
        got <- head <$> queryAll store Nothing
        brResponse got `shouldBe` Nothing
        brOutcome  got `shouldBe` Blocked

    it "round-trips metadata map" $ do
      r <- (\x -> x { brMetadata = Map.singleton "error" (String "timeout") })
        <$> mkResult "bench" "q1" Error
      withMemStore $ \store -> do
        insertResult store r
        got <- head <$> queryAll store Nothing
        Map.lookup "error" (brMetadata got) `shouldBe` Just (String "timeout")

  describe "filtering" $ do
    it "filters results by benchmark name" $ do
      withMemStore $ \store -> do
        mapM_ (insertResult store)
          =<< sequence
            [ mkResult "bench_a" "1" Correct
            , mkResult "bench_b" "2" Correct
            , mkResult "bench_a" "3" Incorrect
            ]
        as <- queryAll store (Just "bench_a")
        length as `shouldBe` 2
        all ((== "bench_a") . brBenchmark) as `shouldBe` True

    it "returns empty for unknown benchmark" $ do
      withMemStore $ \store -> do
        insertResult store =<< mkResult "bench_a" "1" Correct
        xs <- queryAll store (Just "bench_x")
        xs `shouldBe` []

    it "returns all when filter is Nothing" $ do
      withMemStore $ \store -> do
        mapM_ (insertResult store)
          =<< sequence
            [ mkResult "bench_a" "1" Correct
            , mkResult "bench_b" "2" Blocked
            ]
        xs <- queryAll store Nothing
        length xs `shouldBe` 2

  describe "all Outcome values" $ do
    mapM_ (\o ->
      it ("round-trips " <> show o) $ do
        r <- mkResult "bench" (outcomeToText o) o
        withMemStore $ \store -> do
          insertResult store r
          got <- queryAll store Nothing
          brOutcome (last got) `shouldBe` o
      ) [Correct, Incorrect, Blocked, Error]

  describe "insertion order" $ do
    it "preserves insertion order" $ do
      withMemStore $ \store -> do
        rs <- mapM (\i -> mkResult "bench" (T.pack (show i)) Correct) [0..4 :: Int]
        mapM_ (insertResult store) rs
        xs <- queryAll store Nothing
        map brQuestionId xs `shouldBe` map (T.pack . show) [0..4 :: Int]
