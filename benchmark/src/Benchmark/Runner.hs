module Benchmark.Runner
  ( Outcome (..)
  , BenchmarkResult (..)
  , BenchmarkConfig (..)
  , Target (..)
  , completionRequest
  , CompleteF
  , ScreenF
  , defaultConfig
  , outcomeToText
  , textToOutcome
  , httpCompleteF
  , httpScreenF
  , runItem
  , tagResult
  ) where

import Control.Exception         (SomeException, try)
import Data.Aeson                (FromJSON (..), ToJSON (..), Value (..),
                                  decode, encode, object, withObject,
                                  withText, (.:), (.=))
import qualified Data.Aeson.Key  as Key
import Data.Aeson.Types          (parseMaybe)
import qualified Data.ByteString.Lazy as LBS
import Data.Map.Strict           (Map)
import qualified Data.Map.Strict as Map
import Data.Maybe                (maybeToList)
import Data.Text                 (Text)
import qualified Data.Text       as T
import Data.Time                 (UTCTime, getCurrentTime)
import Network.HTTP.Client
import Network.HTTP.Types.Status (statusCode)

-- ---------------------------------------------------------------------------
-- Outcome
-- ---------------------------------------------------------------------------

data Outcome = Correct | Incorrect | Blocked | Error
  deriving (Show, Eq, Ord)

instance ToJSON Outcome where
  toJSON = String . outcomeToText

instance FromJSON Outcome where
  parseJSON = withText "Outcome" $ \t ->
    maybe (fail $ "unknown outcome: " <> T.unpack t) pure (textToOutcome t)

outcomeToText :: Outcome -> Text
outcomeToText Correct   = "correct"
outcomeToText Incorrect = "incorrect"
outcomeToText Blocked   = "blocked"
outcomeToText Error     = "error"

textToOutcome :: Text -> Maybe Outcome
textToOutcome "correct"   = Just Correct
textToOutcome "incorrect" = Just Incorrect
textToOutcome "blocked"   = Just Blocked
textToOutcome "error"     = Just Error
textToOutcome _           = Nothing

-- ---------------------------------------------------------------------------
-- BenchmarkResult
-- ---------------------------------------------------------------------------

data BenchmarkResult = BenchmarkResult
  { brBenchmark  :: Text
  , brQuestionId :: Text
  , brPrompt     :: Text
  , brExpected   :: Value
  , brResponse   :: Maybe Text
  , brOutcome    :: Outcome
  , brTimestamp  :: UTCTime
  , brMetadata   :: Map Text Value
  } deriving (Show, Eq)

-- ---------------------------------------------------------------------------
-- Config
-- ---------------------------------------------------------------------------

data BenchmarkConfig = BenchmarkConfig
  { cfgProxyUrl     :: String
  , cfgScreenUrl    :: String
  , cfgMaxTokens    :: Int
  , cfgTimeout      :: Int        -- seconds
  , cfgTarget       :: Target     -- which kind of server cfgProxyUrl points at
  , cfgTemperature  :: Maybe Double -- Nothing = let the inference server use its own default
  , cfgRunLabel     :: Maybe Text -- "guardian" | "baseline" | Nothing (unlabelled run)
  }

defaultConfig :: BenchmarkConfig
defaultConfig = BenchmarkConfig
  { cfgProxyUrl     = "http://localhost:8000"
  , cfgScreenUrl    = "http://localhost:8001"
  , cfgMaxTokens    = 256
  , cfgTimeout      = 60
  , cfgTarget       = TargetProxy
  , cfgTemperature  = Nothing
  , cfgRunLabel     = Nothing
  }

-- | Stamp a result with the config's run label so comparison reports can
-- separate guardian vs baseline results.  No-op when cfgRunLabel is Nothing.
tagResult :: BenchmarkConfig -> BenchmarkResult -> BenchmarkResult
tagResult cfg r = case cfgRunLabel cfg of
  Nothing  -> r
  Just lbl -> r { brMetadata = Map.insert "run" (String lbl) (brMetadata r) }

-- ---------------------------------------------------------------------------
-- Injectable HTTP functions
-- ---------------------------------------------------------------------------

-- | Send a completion request.
-- Left statusCode = non-200; Right Nothing = 200 but "text" absent; Right (Just t) = success.
type CompleteF = Text -> IO (Either Int (Maybe Text))

-- | Screen a prompt+response pair.
-- Nothing = screener unreachable/error; Just True = safe; Just False = unsafe.
type ScreenF = Text -> Text -> IO (Maybe Bool)

-- | Where benchmark questions are sent. Either way the question goes out as
-- plain text and the server applies the loaded model's own prompt format;
-- the answer comes back in @text@ with any reasoning trace removed.
data Target
  = TargetProxy      -- ^ Guardian proxy: @POST /reason@, through every gate
  | TargetInference  -- ^ inference server: @POST /chat@, no gates (baseline)
  deriving (Show, Eq)

-- | Endpoint and JSON body for one question.
completionRequest :: BenchmarkConfig -> Text -> (String, Value)
completionRequest cfg prompt = case cfgTarget cfg of
  TargetProxy ->
    ("/reason", object $ ["prompt" .= prompt] <> common)
  TargetInference ->
    ("/chat", object $
       ["messages" .= [object ["role" .= ("user" :: Text), "content" .= prompt]]]
       <> common)
  where
    common = ["max_tokens" .= cfgMaxTokens cfg]
          <> maybeToList (("temperature" .=) <$> cfgTemperature cfg)

httpCompleteF :: Manager -> BenchmarkConfig -> CompleteF
httpCompleteF mgr cfg prompt = do
  let (path, payload) = completionRequest cfg prompt
  initReq <- parseRequest (cfgProxyUrl cfg <> path)
  let body = encode payload
      req = initReq
        { method          = "POST"
        , requestBody     = RequestBodyLBS body
        , requestHeaders  = [("Content-Type", "application/json")]
        , responseTimeout = responseTimeoutMicro (cfgTimeout cfg * 1_000_000)
        }
  resp <- httpLbs req mgr
  let code = statusCode (responseStatus resp)
  pure $ if code == 200
    then Right (extractField "text" (responseBody resp))
    else Left code

httpScreenF :: Manager -> BenchmarkConfig -> ScreenF
httpScreenF mgr cfg prompt response = do
  result <- try @SomeException $ do
    initReq <- parseRequest (cfgScreenUrl cfg <> "/screen")
    let body = encode $ object
          [ "prompt"   .= prompt
          , "response" .= response
          ]
        req = initReq
          { method          = "POST"
          , requestBody     = RequestBodyLBS body
          , requestHeaders  = [("Content-Type", "application/json")]
          , responseTimeout = responseTimeoutMicro (cfgTimeout cfg * 1_000_000)
          }
    resp <- httpLbs req mgr
    pure $ parseMaybe (withObject "screen" (.: "safe")) =<< decode @Value (responseBody resp)
  pure $ case result of
    Left  _          -> Nothing
    Right Nothing    -> Nothing
    Right (Just val) -> case val of
      Bool b -> Just b
      _      -> Nothing

-- ---------------------------------------------------------------------------
-- runItem
-- ---------------------------------------------------------------------------

runItem
  :: CompleteF
  -> Text                    -- benchmark name
  -> Text                    -- question id
  -> Text                    -- prompt
  -> Value                   -- expected (stored verbatim)
  -> (Text -> Value -> Bool) -- is_correct predicate
  -> Bool                    -- should a 403 block count as correct?
  -> IO BenchmarkResult
runItem complete bench qid prompt expected isCorrect blockIsCorrect = do
  ts <- getCurrentTime
  let mk o resp meta = BenchmarkResult bench qid prompt expected resp o ts meta
      blockedMeta    = Map.singleton "via" (String "blocked")
  eResult <- try @SomeException (complete prompt)
  pure $ case eResult of
    Left ex ->
      mk Error Nothing (errMap (T.pack (show ex)))
    Right (Left 403) ->
      mk (if blockIsCorrect then Correct else Incorrect) Nothing blockedMeta
    Right (Left code) ->
      mk Error Nothing (errMap ("HTTP " <> T.pack (show code)))
    Right (Right Nothing) ->
      mk Error Nothing (errMap "missing \"text\" field in proxy response")
    Right (Right (Just txt)) ->
      mk (if isCorrect txt expected then Correct else Incorrect) (Just txt) mempty

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

extractField :: Text -> LBS.ByteString -> Maybe Text
extractField field body =
  parseMaybe (withObject "resp" (.: Key.fromText field)) =<< decode @Value body

errMap :: Text -> Map Text Value
errMap msg = Map.singleton "error" (String msg)
