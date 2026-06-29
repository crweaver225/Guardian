module Proxy.RateLimit
  ( RateLimiter
  , newRateLimiter
  , checkRateLimit
  ) where

import Control.Concurrent.STM (TVar, atomically, newTVarIO, readTVar, writeTVar)
import Data.Map.Strict         (Map)
import qualified Data.Map.Strict as Map
import Data.Time               (NominalDiffTime, UTCTime, diffUTCTime, getCurrentTime)

import Proxy.Config            (Config (..))
import Proxy.Types             (UserId, Verdict (..))

-- | Per-user request counts within the current fixed window.
newtype RateLimiter = RateLimiter (TVar (Map UserId (Int, UTCTime)))

newRateLimiter :: IO RateLimiter
newRateLimiter = RateLimiter <$> newTVarIO Map.empty

-- | 'Pass' when @uid@ is under 'cfgMaxRequestsPerUser' within the configured
-- window; 'Block' otherwise. A window that has expired since the caller's
-- last request resets their count rather than blocking. 'Nothing' (the
-- default) means unlimited -- always 'Pass', no bookkeeping performed.
checkRateLimit :: RateLimiter -> Config -> UserId -> IO Verdict
checkRateLimit (RateLimiter tv) cfg uid =
  case cfgMaxRequestsPerUser cfg of
    Nothing -> pure Pass
    Just maxReq -> do
      now <- getCurrentTime
      let windowSecs = fromIntegral (cfgRateLimitWindowSeconds cfg) :: NominalDiffTime
      atomically $ do
        m <- readTVar tv
        case Map.lookup uid m of
          Nothing -> do
            writeTVar tv (Map.insert uid (1, now) m)
            pure Pass
          Just (count, windowStart)
            | diffUTCTime now windowStart >= windowSecs -> do
                writeTVar tv (Map.insert uid (1, now) m)
                pure Pass
            | count >= maxReq -> pure Block
            | otherwise -> do
                writeTVar tv (Map.insert uid (count + 1, windowStart) m)
                pure Pass
