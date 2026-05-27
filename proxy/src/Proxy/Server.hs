module Proxy.Server
  ( ProxyAPI
  , makeApp
  ) where

import           Control.Concurrent         (Chan, forkIO, newChan, readChan, writeChan)
import           Control.Exception          (SomeException, finally, try)
import           Control.Monad              (unless, void)
import           Control.Monad.IO.Class     (liftIO)
import           Data.Aeson                 (eitherDecode, encode, object, (.=))
import qualified Data.ByteString            as BS
import qualified Data.ByteString.Lazy.Char8 as LBS
import           Data.IORef                 (modifyIORef', newIORef, readIORef)
import           Data.Text                  (Text)
import qualified Data.Text                  as T
import           Data.Time                  (UTCTime, defaultTimeLocale, diffUTCTime,
                                             formatTime, getCurrentTime)
import           Data.UUID                  (UUID, toText)
import           Data.UUID.V4               (nextRandom)
import           Database.SQLite.Simple     (Connection)
import           Network.HTTP.Client        (Manager, RequestBody (..), httpLbs,
                                             method, parseRequest, requestBody,
                                             requestHeaders, responseBody, responseClose,
                                             responseOpen)
import           Network.HTTP.Types         (hContentType)
import           Servant
import           Servant.Types.SourceT      (SourceT (..), StepT (..))

import           Proxy.Audit                (insertAuditRecord, queryAuditRecords)
import           Proxy.Classifier           (scorePrompt)
import           Proxy.Config               (ClassifierConfig (..), Config (..))
import           Proxy.Filter               (runFilters)
import           Proxy.Types                (AuditRecord (..), FilterResult (..),
                                             ModelRequest (..), ModelResponse (..),
                                             StreamToken (..), Verdict (..), verdictText)

type ProxyAPI
  =    "complete"                 :> ReqBody '[JSON] ModelRequest :> Post '[JSON] ModelResponse
  :<|> "complete" :> "stream"     :> ReqBody '[JSON] ModelRequest :> StreamPost NewlineFraming JSON (SourceT IO StreamToken)
  :<|> "health"                   :> Get  '[JSON] Text
  :<|> "audit"                    :> QueryParam "limit" Int :> Get '[JSON] [AuditRecord]

makeApp :: Config -> Connection -> Manager -> Application
makeApp cfg conn mgr = serve (Proxy @ProxyAPI) (proxyServer cfg conn mgr)

proxyServer :: Config -> Connection -> Manager -> Server ProxyAPI
proxyServer cfg conn mgr
  =    handleComplete       cfg conn mgr
  :<|> handleCompleteStream cfg conn mgr
  :<|> handleHealth
  :<|> handleAudit conn

handleHealth :: Handler Text
handleHealth = pure "ok"

handleAudit :: Connection -> Maybe Int -> Handler [AuditRecord]
handleAudit conn mlimit =
  liftIO $ queryAuditRecords conn (maybe 100 (min 1000) mlimit)

-- | Merge two FilterResults: Block beats Warn beats Pass; left side wins ties.
mergeResults :: FilterResult -> FilterResult -> FilterResult
mergeResults r1 r2 = case (frVerdict r1, frVerdict r2) of
  (Block, _) -> r1
  (_, Block) -> r2
  (Warn,  _) -> r1
  (_,  Warn) -> r2
  _          -> FilterResult Pass Nothing Nothing

-- | Apply the ML classifier (if loaded) and return a FilterResult.
classifierResult :: Config -> ModelRequest -> FilterResult
classifierResult cfg req = case cfgClassifier cfg of
  Nothing -> FilterResult Pass Nothing Nothing
  Just cc ->
    let score = scorePrompt (ccClassifier cc) (prompt req)
        pct   = T.pack (show (round (score * 100) :: Int)) <> "% unsafe"
    in if score >= ccBlockAt cc
       then FilterResult Block (Just (ccRuleId cc)) (Just ("Classifier: " <> pct))
       else if score >= ccWarnAt cc
       then FilterResult Warn  (Just (ccRuleId cc)) (Just ("Classifier: " <> pct))
       else FilterResult Pass Nothing Nothing

-- | Combined filter: classifier first (semantic), then regex rules.
applyFilters :: Config -> ModelRequest -> FilterResult
applyFilters cfg req =
  mergeResults (classifierResult cfg req) (runFilters (cfgFilterRules cfg) req)

handleComplete :: Config -> Connection -> Manager -> ModelRequest -> Handler ModelResponse
handleComplete cfg conn mgr req = do
  let filterResult = applyFilters cfg req
  entryId   <- liftIO nextRandom
  startTime <- liftIO getCurrentTime
  case frVerdict filterResult of
    Block -> do
      liftIO $ writeAudit conn entryId startTime req Nothing (Just filterResult)
      throwError err403
        { errBody = encode $ object
            [ "rule_id"     .= frRuleId filterResult
            , "explanation" .= frExplanation filterResult
            ]
        }
    _ -> do
      result <- liftIO $ forwardToModelServer mgr (cfgModelServer cfg) req
      case result of
        Left err -> do
          liftIO $ writeAudit conn entryId startTime req Nothing (Just filterResult)
          throwError err503 { errBody = LBS.pack err }
        Right resp -> do
          liftIO $ writeAudit conn entryId startTime req (Just (responseText resp)) (Just filterResult)
          pure resp

handleCompleteStream :: Config -> Connection -> Manager -> ModelRequest -> Handler (SourceT IO StreamToken)
handleCompleteStream cfg conn mgr req = do
  let filterResult = applyFilters cfg req
  entryId   <- liftIO nextRandom
  startTime <- liftIO getCurrentTime
  case frVerdict filterResult of
    Block -> do
      liftIO $ writeAudit conn entryId startTime req Nothing (Just filterResult)
      throwError err403
        { errBody = encode $ object
            [ "rule_id"     .= frRuleId filterResult
            , "explanation" .= frExplanation filterResult
            ]
        }
    _ -> do
      initReq <- liftIO $ parseRequest (cfgModelServer cfg <> "/complete/stream")
      let httpReq = initReq
            { method         = "POST"
            , requestBody    = RequestBodyLBS (encode req)
            , requestHeaders = [(hContentType, "application/json")]
            }
      result <- liftIO $ try @SomeException (responseOpen httpReq mgr)
      case result of
        Left _ -> do
          liftIO $ writeAudit conn entryId startTime req Nothing (Just filterResult)
          throwError err503 { errBody = "Model server unreachable" }
        Right resp -> do
          chan   <- liftIO newChan
          accRef <- liftIO $ newIORef mempty
          liftIO $ void $ forkIO $
            drainNDJSONWith (responseBody resp) (\token -> do
              unless (tokenDone token) $
                modifyIORef' accRef (<> tokenContent token)
              writeChan chan (Just token))
            `finally` do
              writeChan chan Nothing
              responseClose resp
              fullText <- readIORef accRef
              writeAudit conn entryId startTime req (Just fullText) (Just filterResult)
          return (chanSource chan)

drainNDJSONWith :: IO BS.ByteString -> (StreamToken -> IO ()) -> IO ()
drainNDJSONWith reader onToken = go BS.empty
  where
    go buf = do
      chunk <- reader
      if BS.null chunk
        then return ()
        else processChunk (buf <> chunk)
    processChunk bs =
      case BS.break (== 10) bs of
        (line, rest)
          | BS.null rest -> go line
          | otherwise    -> do
              case eitherDecode (LBS.fromStrict line) of
                Right token -> onToken token
                Left _      -> return ()
              processChunk (BS.drop 1 rest)

chanSource :: Chan (Maybe StreamToken) -> SourceT IO StreamToken
chanSource chan = SourceT $ \k -> k (step chan)
  where
    step c = Effect $ do
      mt <- readChan c
      case mt of
        Nothing -> return Stop
        Just t  -> return $ Yield t (step c)

writeAudit :: Connection -> UUID -> UTCTime -> ModelRequest -> Maybe Text -> Maybe FilterResult -> IO ()
writeAudit conn entryId startTime req mResponse mFilter = do
  endTime <- getCurrentTime
  let latencyMs = round (realToFrac (diffUTCTime endTime startTime) * 1000 :: Double)
      ts        = T.pack $ formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%S%QZ" startTime
      fVerdict  = verdictText . frVerdict <$> mFilter
      fRuleId   = mFilter >>= frRuleId
  insertAuditRecord conn AuditRecord
    { recordId             = toText entryId
    , recordTimestamp      = ts
    , recordPrompt         = prompt req
    , recordModel          = model req
    , recordMaxTokens      = maxTokens req
    , recordTemperature    = temperature req
    , recordResponse       = mResponse
    , recordLatencyMs      = Just latencyMs
    , recordFilterVerdict  = fVerdict
    , recordFilterRuleId   = fRuleId
    }

forwardToModelServer :: Manager -> String -> ModelRequest -> IO (Either String ModelResponse)
forwardToModelServer mgr baseUrl req = do
  initReq <- parseRequest (baseUrl <> "/complete")
  let httpReq = initReq
        { method         = "POST"
        , requestBody    = RequestBodyLBS (encode req)
        , requestHeaders = [(hContentType, "application/json")]
        }
  result <- try @SomeException $ httpLbs httpReq mgr
  case result of
    Left ex    -> pure (Left ("Connection error: " <> show ex))
    Right resp ->
      case eitherDecode (responseBody resp) of
        Left err -> pure (Left ("JSON decode error: " <> err))
        Right r  -> pure (Right r)
