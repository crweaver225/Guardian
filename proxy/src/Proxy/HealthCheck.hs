module Proxy.HealthCheck
  ( HealthStatus (..)
  , HealthCheckConfig (..)
  , checkHealth
  , startHealthCheck
  ) where

import           Control.Concurrent          (ThreadId, forkIO, threadDelay)
import           Control.Concurrent.STM      (TVar, atomically, writeTVar)
import           Control.Exception           (SomeException, try)
import           Control.Monad               (forever)
import           Network.HTTP.Client         (Manager, httpLbs, parseRequest,
                                              responseStatus)
import           Network.HTTP.Types.Status   (ok200)

data HealthStatus = Healthy | Degraded
  deriving (Show, Eq)

data HealthCheckConfig = HealthCheckConfig
  { hcUrl        :: String
  , hcIntervalMs :: Int
  } deriving (Show, Eq)

-- | Single health check against a URL, using an injectable HTTP getter for testability.
-- The getter receives the full health endpoint URL and returns True if the service is up.
checkHealth :: (String -> IO Bool) -> String -> IO HealthStatus
checkHealth httpGet url = do
  result <- try @SomeException (httpGet url)
  pure $ case result of
    Right True -> Healthy
    _          -> Degraded

-- | Start a background thread that polls the given URL and updates the TVar.
startHealthCheck :: HealthCheckConfig -> Manager -> TVar HealthStatus -> IO ThreadId
startHealthCheck cfg mgr statusVar = forkIO $ forever $ do
  status <- checkHealth (liveGet mgr) (hcUrl cfg <> "/health")
  atomically $ writeTVar statusVar status
  threadDelay (hcIntervalMs cfg * 1000)

-- | The real HTTP getter used in production.
liveGet :: Manager -> String -> IO Bool
liveGet mgr url = do
  req  <- parseRequest url
  resp <- httpLbs req mgr
  pure (responseStatus resp == ok200)
