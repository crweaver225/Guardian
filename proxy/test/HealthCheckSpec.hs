module HealthCheckSpec (spec) where

import           Data.IORef             (newIORef, readIORef, writeIORef)
import           Test.Hspec

import           Proxy.HealthCheck

spec :: Spec
spec = do
  describe "checkHealth" $ do
    it "returns Healthy when the getter returns True" $ do
      status <- checkHealth (\_ -> pure True) "http://example"
      status `shouldBe` Healthy

    it "returns Degraded when the getter returns False" $ do
      status <- checkHealth (\_ -> pure False) "http://example"
      status `shouldBe` Degraded

    it "returns Degraded when the getter throws an exception" $ do
      let boom _ = ioError (userError "connection refused")
      status <- checkHealth boom "http://example"
      status `shouldBe` Degraded

    it "passes the URL unchanged to the getter" $ do
      captured <- newIORef ""
      _ <- checkHealth (\url -> writeIORef captured url >> pure True) "http://myservice/health"
      url <- readIORef captured
      url `shouldBe` "http://myservice/health"

    it "is deterministic: same input, same output" $ do
      s1 <- checkHealth (\_ -> pure True)  "http://a"
      s2 <- checkHealth (\_ -> pure True)  "http://a"
      s1 `shouldBe` s2

  describe "HealthStatus" $ do
    it "Healthy /= Degraded"  $ Healthy  `shouldNotBe` Degraded
    it "Healthy == Healthy"   $ Healthy  `shouldBe`    Healthy
    it "Degraded == Degraded" $ Degraded `shouldBe`    Degraded
