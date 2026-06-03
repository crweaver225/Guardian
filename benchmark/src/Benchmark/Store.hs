module Benchmark.Store
  ( Store
  , openStore
  , closeStore
  , withStore
  , insertResult
  , queryAll
  ) where

import Control.Exception         (bracket)
import Data.Aeson                (ToJSON, Value (..), decode, encode)
import qualified Data.ByteString.Lazy as LBS
import Data.Map.Strict           (Map)
import qualified Data.Map.Strict as Map
import Data.Maybe                (fromMaybe)
import Data.Text                 (Text)
import qualified Data.Text       as T
import qualified Data.Text.Encoding as TE
import Data.Time                 (UTCTime)
import Data.Time.Format          (defaultTimeLocale, formatTime, parseTimeM)
import Database.SQLite.Simple    hiding (Error)

import Benchmark.Runner (BenchmarkResult (..), Outcome (..), outcomeToText, textToOutcome)

-- ---------------------------------------------------------------------------
-- Store handle
-- ---------------------------------------------------------------------------

newtype Store = Store Connection

openStore :: FilePath -> IO Store
openStore path = do
  conn <- open path
  execute_ conn schema
  pure (Store conn)

closeStore :: Store -> IO ()
closeStore (Store conn) = close conn

withStore :: FilePath -> (Store -> IO a) -> IO a
withStore path = bracket (openStore path) closeStore

-- ---------------------------------------------------------------------------
-- Schema — column names match the Phase 5 Python version for DB compatibility
-- ---------------------------------------------------------------------------

schema :: Query
schema = "CREATE TABLE IF NOT EXISTS benchmark_results \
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

-- ---------------------------------------------------------------------------
-- Insert
-- ---------------------------------------------------------------------------

insertResult :: Store -> BenchmarkResult -> IO ()
insertResult (Store conn) r =
  execute conn
    "INSERT INTO benchmark_results \
    \(benchmark, question_id, prompt, expected, response, outcome, timestamp, metadata) \
    \VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
    ( brBenchmark r
    , brQuestionId r
    , brPrompt r
    , encodeText (brExpected r)
    , brResponse r
    , outcomeToText (brOutcome r)
    , fmtTime (brTimestamp r)
    , encodeText (brMetadata r)
    )

-- | Encode any ToJSON value as Text for SQLite storage.
encodeText :: ToJSON a => a -> Text
encodeText = TE.decodeUtf8 . LBS.toStrict . encode

-- ---------------------------------------------------------------------------
-- Query
-- ---------------------------------------------------------------------------

queryAll :: Store -> Maybe Text -> IO [BenchmarkResult]
queryAll (Store conn) mBench = do
  rows <- case mBench of
    Nothing -> query_ conn (sel <> " ORDER BY id")
    Just b  -> query  conn (sel <> " WHERE benchmark = ? ORDER BY id") (Only b)
  mapM parseRow rows
  where
    sel = "SELECT benchmark, question_id, prompt, expected, response, \
          \       outcome, timestamp, metadata \
          \FROM benchmark_results"

type Row = (Text, Text, Text, Text, Maybe Text, Text, Text, Text)

parseRow :: Row -> IO BenchmarkResult
parseRow (bench, qid, prompt, expected, response, outcome, ts, metadata) = do
  let expected' = fromMaybe Null  (decodeValue expected)
      outcome'  = fromMaybe Error (textToOutcome outcome)
      ts'       = parseTime ts
      meta'     = fromMaybe Map.empty
                    (decode (LBS.fromStrict (TE.encodeUtf8 metadata)) :: Maybe (Map Text Value))
  pure $ BenchmarkResult bench qid prompt expected' response outcome' ts' meta'
  where
    decodeValue t = decode (LBS.fromStrict (TE.encodeUtf8 t)) :: Maybe Value

-- ---------------------------------------------------------------------------
-- Time helpers
-- ---------------------------------------------------------------------------

fmtTime :: UTCTime -> Text
fmtTime = T.pack . formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%S%QZ"

parseTime :: Text -> UTCTime
parseTime t =
  fromMaybe (error $ "Store: unparseable timestamp: " <> T.unpack t) $
    parseTimeM True defaultTimeLocale "%Y-%m-%dT%H:%M:%S%QZ" (T.unpack t)
