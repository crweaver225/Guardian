module SessionSpec (spec) where

import           Control.Concurrent     (newMVar)
import           Control.Concurrent.STM (readTVarIO)
import           Data.Map.Strict        (Map)
import qualified Data.Map.Strict        as Map
import           Data.Maybe             (isJust, isNothing)
import           Foreign.Ptr            (nullPtr)
import           Test.Hspec

import           InferenceServer.Model   (Session (..))
import           InferenceServer.Session (SessionStore (..), evictExpired, getSession,
                                          newSessionStore, upsertSession)

-- | Build a Session with a null C pointer — no real llama_context.
-- Sufficient for testing store operations without real model inference.
nullSession :: IO Session
nullSession = Session nullPtr <$> newMVar ()

spec :: Spec
spec = describe "InferenceServer.Session" $ do

  describe "newSessionStore" $ do
    it "creates an empty store" $ do
      SessionStore tv <- newSessionStore
      m <- readTVarIO tv
      Map.size m `shouldBe` 0

  describe "getSession" $ do
    it "returns Nothing for a missing session" $ do
      store <- newSessionStore
      result <- getSession store "nonexistent"
      isNothing result `shouldBe` True

    it "returns the session after upsert" $ do
      store <- newSessionStore
      sess  <- nullSession
      upsertSession store "key1" sess
      result <- getSession store "key1"
      isJust result `shouldBe` True

  describe "upsertSession" $ do
    it "stores a session that can be retrieved" $ do
      store <- newSessionStore
      sess  <- nullSession
      upsertSession store "abc" sess
      mS <- getSession store "abc"
      isJust mS `shouldBe` True

    it "overwrites an existing entry without growing the map" $ do
      store  <- newSessionStore
      sess1  <- nullSession
      sess2  <- nullSession
      upsertSession store "k" sess1
      upsertSession store "k" sess2
      SessionStore tv <- pure store
      m <- readTVarIO tv
      Map.size m `shouldBe` 1

  describe "evictExpired" $ do
    it "returns 0 when TTL is very large (fresh sessions survive)" $ do
      store <- newSessionStore
      sess  <- nullSession
      upsertSession store "fresh" sess
      n <- evictExpired store 9999
      n `shouldBe` 0

    it "evicts all sessions when TTL is 0" $ do
      store <- newSessionStore
      sess1 <- nullSession
      sess2 <- nullSession
      upsertSession store "s1" sess1
      upsertSession store "s2" sess2
      n <- evictExpired store 0
      n `shouldBe` 2
      SessionStore tv <- pure store
      m <- readTVarIO tv
      Map.size m `shouldBe` 0
