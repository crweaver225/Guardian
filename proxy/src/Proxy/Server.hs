module Proxy.Server
  ( ProxyAPI
  , makeApp
  ) where

import           Control.Exception          (SomeException, try)
import           Control.Monad.IO.Class     (liftIO)
import           Data.Aeson                 (eitherDecode, encode)
import qualified Data.ByteString.Lazy.Char8 as LBS
import           Data.Proxy                 (Proxy (..))
import           Data.Text                  (Text)
import qualified Data.Text                  as T
import           Data.Time                  (defaultTimeLocale, diffUTCTime, formatTime,
                                             getCurrentTime)
import           Data.UUID                  (toText)
import           Data.UUID.V4               (nextRandom)
import           Database.SQLite.Simple     (Connection)
import           Network.HTTP.Client        (Manager, RequestBody (..), httpLbs, method,
                                             parseRequest, requestBody, requestHeaders,
                                             responseBody)
import           Network.HTTP.Types         (hContentType)
import           Network.Wai                (Application)
import           Servant

import           Proxy.Audit                (insertAuditRecord, queryAuditRecords)
import           Proxy.Config               (Config (..))
import           Proxy.Types                (AuditRecord (..), ModelRequest (..),
                                             ModelResponse (..))

type ProxyAPI
  =    "complete" :> ReqBody '[JSON] ModelRequest :> Post '[JSON] ModelResponse
  :<|> "health"   :> Get '[JSON] Text
  :<|> "audit"    :> QueryParam "limit" Int :> Get '[JSON] [AuditRecord]

makeApp :: Config -> Connection -> Manager -> Application
makeApp cfg conn mgr = serve (Proxy @ProxyAPI) (proxyServer cfg conn mgr)

proxyServer :: Config -> Connection -> Manager -> Server ProxyAPI
proxyServer cfg conn mgr
  =    handleComplete cfg conn mgr
  :<|> handleHealth
  :<|> handleAudit conn

handleHealth :: Handler Text
handleHealth = pure "ok"

handleAudit :: Connection -> Maybe Int -> Handler [AuditRecord]
handleAudit conn mlimit =
  liftIO $ queryAuditRecords conn (maybe 100 (min 1000) mlimit)

handleComplete :: Config -> Connection -> Manager -> ModelRequest -> Handler ModelResponse
handleComplete cfg conn mgr req = do
  entryId   <- liftIO nextRandom
  startTime <- liftIO getCurrentTime

  result <- liftIO $ forwardToModelServer mgr (cfgModelServer cfg) req

  endTime <- liftIO getCurrentTime
  let latencyMs = round (realToFrac (diffUTCTime endTime startTime) * 1000 :: Double)
      ts        = T.pack $ formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%S%QZ" startTime

  case result of
    Left err -> do
      liftIO $ insertAuditRecord conn AuditRecord
        { recordId          = toText entryId
        , recordTimestamp   = ts
        , recordPrompt      = prompt req
        , recordModel       = model req
        , recordMaxTokens   = maxTokens req
        , recordTemperature = temperature req
        , recordResponse    = Nothing
        , recordLatencyMs   = Just latencyMs
        }
      throwError err503 { errBody = LBS.pack err }

    Right resp -> do
      liftIO $ insertAuditRecord conn AuditRecord
        { recordId          = toText entryId
        , recordTimestamp   = ts
        , recordPrompt      = prompt req
        , recordModel       = model req
        , recordMaxTokens   = maxTokens req
        , recordTemperature = temperature req
        , recordResponse    = Just (responseText resp)
        , recordLatencyMs   = Just latencyMs
        }
      pure resp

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
