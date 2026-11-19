module ConfigStoreSpec (spec) where

import           Control.Concurrent.STM  (atomically, modifyTVar', newTVarIO, readTVarIO)
import qualified Data.Map.Strict         as Map
import           Database.SQLite.Simple  (close, open)
import           Test.Hspec

import           Proxy.Config            (Config (..))
import           Proxy.ConfigStore
import           Proxy.Migrate           (allMigrations, runMigrations)
import           Data.Maybe              (isJust, isNothing)
import           Proxy.LLMJudge          (JudgeConfig (..), JudgeMode (..))
import qualified Proxy.PreScreen         as PS
import           Proxy.PreScreen         (PreScreenConfig (..))
import           Proxy.Screen            (ScreenConfig (..), ScreenMode (..))

-- | Minimal Config for TVar tests.
minimalConfig :: Config
minimalConfig = Config
  { cfgPort                = 8000
  , cfgModelServer         = "http://localhost:8001"
  , cfgDbPath              = ":memory:"
  , cfgConfigPath          = "/dev/null"
  , cfgFilterRules         = []
  , cfgClassifier          = Nothing
  , cfgToolExecutorUrl     = Nothing
  , cfgMaxAgentIter        = 10
  , cfgHealthIntervalMs    = 5000
  , cfgScreener            = Nothing
  , cfgPreScreener         = Nothing
  , cfgCodeGuard           = Nothing
  , cfgReasoningJudge      = Nothing
  , cfgAgentJudge          = Nothing
  , cfgDefaultSystemPrompt = Nothing
  , cfgRequireAuth         = False
  , cfgMaxRequestsPerUser  = Nothing
  , cfgRateLimitWindowSeconds = 60
  , cfgAllowedOrigins      = ["http://localhost:5173", "http://localhost:8000"]
  }

spec :: Spec
spec = describe "Proxy.ConfigStore" $ do

  describe "applyConfigPatch / getAllConfig" $ do

    it "stores a valid key-value pair and retrieves it" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      let patch = ConfigPatch (Map.fromList [("screener.mode", "warn_only")])
      rejected <- applyConfigPatch conn "user1" patch
      rejected `shouldBe` []
      cfg <- getAllConfig conn
      Map.lookup "screener.mode" cfg `shouldBe` Just "warn_only"
      close conn

    it "rejects unknown keys and returns them" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      let patch = ConfigPatch (Map.fromList [("not.a.real.key", "value")])
      rejected <- applyConfigPatch conn "user1" patch
      rejected `shouldBe` ["not.a.real.key"]
      cfg <- getAllConfig conn
      Map.lookup "not.a.real.key" cfg `shouldBe` Nothing
      close conn

    it "overwrites an existing key on second patch" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      _ <- applyConfigPatch conn "user1"
             (ConfigPatch (Map.fromList [("screener.mode", "hard_block")]))
      _ <- applyConfigPatch conn "user2"
             (ConfigPatch (Map.fromList [("screener.mode", "warn_only")]))
      cfg <- getAllConfig conn
      Map.lookup "screener.mode" cfg `shouldBe` Just "warn_only"
      close conn

  describe "getConfigHistory" $ do

    it "records an entry in config_history with correct fields" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      let patch = ConfigPatch (Map.fromList [("screener.enabled", "false")])
      _ <- applyConfigPatch conn "alice" patch
      history <- getConfigHistory conn Nothing
      length history `shouldSatisfy` (>= 1)
      let entry = head history
      cheKey       entry `shouldBe` "screener.enabled"
      cheNewValue  entry `shouldBe` "false"
      cheChangedBy entry `shouldBe` "alice"
      close conn

    it "records old_value as Nothing for a first-time key" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      let patch = ConfigPatch (Map.fromList [("temperature_default", "0.7")])
      _ <- applyConfigPatch conn "bob" patch
      history <- getConfigHistory conn Nothing
      cheOldValue (head history) `shouldBe` Nothing
      close conn

    it "records old_value correctly on subsequent updates" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      _ <- applyConfigPatch conn "bob"
             (ConfigPatch (Map.fromList [("temperature_default", "0.5")]))
      _ <- applyConfigPatch conn "carol"
             (ConfigPatch (Map.fromList [("temperature_default", "0.9")]))
      history <- getConfigHistory conn Nothing
      length history `shouldBe` 2
      -- Find the entry where new_value is "0.9" (the second write)
      let entry09 = filter (\e -> cheNewValue e == "0.9") history
      length entry09 `shouldBe` 1
      cheOldValue (head entry09) `shouldBe` Just "0.5"
      close conn

    it "respects the limit parameter" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      mapM_ (\v -> applyConfigPatch conn "user1"
                     (ConfigPatch (Map.fromList [("max_tokens_default", v)])))
            ["100", "200", "300", "400", "500"]
      history <- getConfigHistory conn (Just 3)
      length history `shouldBe` 3
      close conn

    it "rejects invalid values for .enabled and .mode keys" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      rejected <- applyConfigPatch conn "user1" $ ConfigPatch $ Map.fromList
        [ ("screener.enabled", "yes")
        , ("code_guard.mode",  "block")
        , ("agent_judge.mode", "warn_only")
        ]
      rejected `shouldMatchList` ["screener.enabled", "code_guard.mode"]
      stored <- getAllConfig conn
      Map.keys stored `shouldBe` ["agent_judge.mode"]
      close conn

  describe "applyOverrides" $ do
    let sc       = ScreenConfig { scUrl = "http://localhost:9000", scMode = HardBlock }
        withScr  = minimalConfig { cfgScreener = Just sc }
        apply base kvs = applyOverrides base (Map.fromList kvs) base

    it "with no overrides, the result matches config.yaml" $ do
      let cfg = apply withScr []
      fmap scMode (cfgScreener cfg) `shouldBe` Just HardBlock
      cfgPreScreener cfg `shouldSatisfy` isNothing

    it "screener.mode warn_only flips ScreenConfig mode when screener is present" $
      fmap scMode (cfgScreener (apply withScr [("screener.mode", "warn_only")]))
        `shouldBe` Just WarnOnly

    it "screener.enabled false removes the screener" $
      cfgScreener (apply withScr [("screener.enabled", "false")]) `shouldSatisfy` isNothing

    it "re-enabling a disabled gate restores its config.yaml settings" $ do
      let off = apply withScr [("screener.enabled", "false")]
          on  = applyOverrides withScr (Map.fromList [("screener.enabled", "true")]) off
      fmap scUrl (cfgScreener on) `shouldBe` Just "http://localhost:9000"

    it "a stored mode survives disable/enable" $ do
      let cfg = apply withScr [("screener.enabled", "true"), ("screener.mode", "warn_only")]
      fmap scMode (cfgScreener cfg) `shouldBe` Just WarnOnly

    it "enabling a gate absent from config.yaml uses the built-in defaults" $ do
      let cfg = apply minimalConfig
                  [ ("agent_judge.enabled",  "true")
                  , ("pre_screener.enabled", "true")
                  , ("screener.enabled",     "true")
                  ]
      cfgAgentJudge cfg `shouldBe` Just JudgeConfig { jcMode = JWarnOnly, jcModelUrl = Nothing }
      fmap pscUrl  (cfgPreScreener cfg) `shouldBe` Just "http://localhost:8003"
      fmap pscMode (cfgPreScreener cfg) `shouldBe` Just PS.HardBlock
      -- LLaMA Guard runs inside the inference server, so default to its URL
      fmap scUrl (cfgScreener cfg) `shouldBe` Just (cfgModelServer minimalConfig)

    it "a mode override alone does not switch on a gate absent from config.yaml" $
      cfgCodeGuard (apply minimalConfig [("code_guard.mode", "warn_only")])
        `shouldSatisfy` isNothing

    it "leaves non-runtime fields of the current config untouched" $ do
      let cur = withScr { cfgMaxAgentIter = 3 }
          cfg = applyOverrides withScr (Map.fromList [("screener.enabled", "false")]) cur
      cfgMaxAgentIter cfg `shouldBe` 3

    it "default_system_prompt updates cfgDefaultSystemPrompt" $
      cfgDefaultSystemPrompt (apply minimalConfig [("default_system_prompt", "You are a helpful AI.")])
        `shouldBe` Just "You are a helpful AI."

    it "default_system_prompt empty string sets to Nothing" $
      cfgDefaultSystemPrompt
        (apply minimalConfig { cfgDefaultSystemPrompt = Just "old" } [("default_system_prompt", "")])
        `shouldBe` Nothing

    it "unknown keys are ignored — known fields unchanged" $ do
      let cfg = apply minimalConfig [("totally.unknown", "value")]
      cfgScreener            cfg `shouldSatisfy` isNothing
      cfgDefaultSystemPrompt cfg `shouldBe` Nothing

    it "TVar updated immediately after atomically writing patched config" $ do
      cfgVar <- newTVarIO withScr
      atomically $ modifyTVar' cfgVar
        (applyOverrides withScr (Map.fromList [("screener.mode", "warn_only")]))
      updated <- readTVarIO cfgVar
      fmap scMode (cfgScreener updated) `shouldBe` Just WarnOnly

  describe "effectiveGateState" $ do

    it "reports config.yaml state for every gate when nothing is overridden" $ do
      let base = minimalConfig
                   { cfgReasoningJudge = Just JudgeConfig { jcMode = JWarnOnly, jcModelUrl = Nothing } }
          st   = effectiveGateState base Map.empty
      Map.lookup "reasoning_judge.enabled" st `shouldBe` Just "true"
      Map.lookup "reasoning_judge.mode"    st `shouldBe` Just "warn_only"
      Map.lookup "agent_judge.enabled"     st `shouldBe` Just "false"
      Map.lookup "screener.enabled"        st `shouldBe` Just "false"
      Map.size st `shouldBe` 10

    it "reflects overrides, including the mode of a disabled gate" $ do
      let st = effectiveGateState minimalConfig (Map.fromList
                 [ ("agent_judge.enabled", "true")
                 , ("code_guard.mode", "warn_only")
                 ])
      Map.lookup "agent_judge.enabled" st `shouldBe` Just "true"
      Map.lookup "code_guard.enabled"  st `shouldBe` Just "false"
      Map.lookup "code_guard.mode"     st `shouldBe` Just "warn_only"

    it "agrees with applyOverrides on which gates are on" $ do
      let ov  = Map.fromList [("pre_screener.enabled", "true"), ("screener.enabled", "false")]
          cfg = applyOverrides minimalConfig ov minimalConfig
          st  = effectiveGateState minimalConfig ov
      (Map.lookup "pre_screener.enabled" st == Just "true") `shouldBe` isJust (cfgPreScreener cfg)
      (Map.lookup "screener.enabled" st == Just "true")     `shouldBe` isJust (cfgScreener cfg)
