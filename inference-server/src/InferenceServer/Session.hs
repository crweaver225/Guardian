module InferenceServer.Session
  ( SessionStore (..)  -- constructor exported for testing
  , newSessionStore
  , getSession
  , upsertSession
  , evictExpired
  ) where

import           Control.Concurrent.STM (TVar, atomically, modifyTVar', newTVarIO, readTVar,
                                         writeTVar)
import           Data.Map.Strict        (Map)
import qualified Data.Map.Strict        as Map
import           Data.Text              (Text)
import           Data.Time              (NominalDiffTime, UTCTime, diffUTCTime, getCurrentTime)

import           InferenceServer.Model  (Session, freeSession)

-- ---------------------------------------------------------------------------
-- Types
-- ---------------------------------------------------------------------------

data StoredSession = StoredSession
  { ssSession  :: !Session
  , ssLastUsed :: !UTCTime
  }

-- | Thread-safe store mapping session IDs to cached llama_context sessions.
newtype SessionStore = SessionStore (TVar (Map Text StoredSession))

-- ---------------------------------------------------------------------------
-- Operations
-- ---------------------------------------------------------------------------

newSessionStore :: IO SessionStore
newSessionStore = SessionStore <$> newTVarIO Map.empty

-- | Look up a session by ID, updating its last-used timestamp on hit.
-- Returns 'Nothing' on a miss (session expired or never created).
getSession :: SessionStore -> Text -> IO (Maybe Session)
getSession (SessionStore tv) sid = do
  now <- getCurrentTime
  atomically $ do
    m <- readTVar tv
    case Map.lookup sid m of
      Nothing -> pure Nothing
      Just ss -> do
        writeTVar tv $! Map.insert sid ss { ssLastUsed = now } m
        pure (Just (ssSession ss))

-- | Insert or overwrite a session entry.  If an entry already exists for
-- @sid@, the old session is freed before the new one is stored.
upsertSession :: SessionStore -> Text -> Session -> IO ()
upsertSession (SessionStore tv) sid session = do
  now <- getCurrentTime
  mOld <- atomically $ do
    m <- readTVar tv
    let old = ssSession <$> Map.lookup sid m
    modifyTVar' tv (Map.insert sid StoredSession { ssSession = session, ssLastUsed = now })
    pure old
  mapM_ freeSession mOld

-- | Remove all sessions that have been idle for longer than @ttl@ and free
-- their llama_contexts.  Returns the number of sessions evicted.
evictExpired :: SessionStore -> NominalDiffTime -> IO Int
evictExpired (SessionStore tv) ttl = do
  now <- getCurrentTime
  evicted <- atomically $ do
    m <- readTVar tv
    let (expired, live) =
          Map.partition (\ss -> diffUTCTime now (ssLastUsed ss) > ttl) m
    writeTVar tv live
    pure (map ssSession (Map.elems expired))
  mapM_ freeSession evicted
  pure (length evicted)
