module RateLimitSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Monad      (replicateM_)
import Test.Hspec

import Proxy.Config       (Config (..))
import Proxy.RateLimit     (newRateLimiter, checkRateLimit)
import Proxy.Types         (Verdict (..))

-- | Minimal Config for rate-limit tests — only the two rate-limit fields
-- are exercised by 'checkRateLimit'.
minimalConfig :: Config
minimalConfig = Config
  { cfgPort                   = 8000
  , cfgModelServer            = "http://localhost:8001"
  , cfgDbPath                 = ":memory:"
  , cfgConfigPath             = "/dev/null"
  , cfgFilterRules            = []
  , cfgClassifier             = Nothing
  , cfgToolExecutorUrl        = Nothing
  , cfgMaxAgentIter           = 10
  , cfgHealthIntervalMs       = 5000
  , cfgScreener               = Nothing
  , cfgPreScreener            = Nothing
  , cfgCodeGuard              = Nothing
  , cfgChatTemplate           = Nothing
  , cfgReasoningJudge         = Nothing
  , cfgAgentJudge             = Nothing
  , cfgDefaultSystemPrompt    = Nothing
  , cfgRequireAuth            = False
  , cfgMaxRequestsPerUser     = Just 3
  , cfgRateLimitWindowSeconds = 60
  , cfgAllowedOrigins         = []
  }

spec :: Spec
spec = describe "Proxy.RateLimit" $ do

  it "passes requests under the limit" $ do
    rl <- newRateLimiter
    v1 <- checkRateLimit rl minimalConfig "alice"
    v2 <- checkRateLimit rl minimalConfig "alice"
    v1 `shouldBe` Pass
    v2 `shouldBe` Pass

  it "blocks once the caller hits the limit within the window" $ do
    rl <- newRateLimiter
    replicateM_ 3 (checkRateLimit rl minimalConfig "bob") -- 3 requests, at the limit
    v <- checkRateLimit rl minimalConfig "bob"            -- 4th request, over the limit
    v `shouldBe` Block

  it "tracks each user's count independently" $ do
    rl <- newRateLimiter
    replicateM_ 3 (checkRateLimit rl minimalConfig "carol")
    vCarol <- checkRateLimit rl minimalConfig "carol"
    vDave  <- checkRateLimit rl minimalConfig "dave"
    vCarol `shouldBe` Block
    vDave  `shouldBe` Pass

  it "resets the count once the window expires" $ do
    rl <- newRateLimiter
    let shortWindowCfg = minimalConfig { cfgMaxRequestsPerUser = Just 1, cfgRateLimitWindowSeconds = 1 }
    v1 <- checkRateLimit rl shortWindowCfg "erin" -- 1st request, at the limit
    v2 <- checkRateLimit rl shortWindowCfg "erin" -- 2nd request, immediately over the limit
    threadDelay 1100000                            -- wait for the 1-second window to expire
    v3 <- checkRateLimit rl shortWindowCfg "erin" -- window reset, back under the limit
    v1 `shouldBe` Pass
    v2 `shouldBe` Block
    v3 `shouldBe` Pass

  it "always passes when cfgMaxRequestsPerUser is Nothing (today's default)" $ do
    rl <- newRateLimiter
    let unlimitedCfg = minimalConfig { cfgMaxRequestsPerUser = Nothing }
    replicateM_ 10 (checkRateLimit rl unlimitedCfg "frank")
    v <- checkRateLimit rl unlimitedCfg "frank"
    v `shouldBe` Pass
