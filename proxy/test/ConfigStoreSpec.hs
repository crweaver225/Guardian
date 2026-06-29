module ConfigStoreSpec (spec) where

import           Control.Concurrent.STM  (atomically, modifyTVar', newTVarIO, readTVarIO)
import qualified Data.Map.Strict         as Map
import           Database.SQLite.Simple  (close, open)
import           Test.Hspec

import           Proxy.Config            (Config (..))
import           Proxy.ConfigStore
import           Proxy.Migrate           (allMigrations, runMigrations)
import           Data.Maybe              (isNothing)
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
  , cfgChatTemplate        = Nothing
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

  describe "applyPatchToConfig" $ do

    it "screener.mode warn_only flips ScreenConfig mode when screener is present" $ do
      let sc  = ScreenConfig { scUrl = "http://localhost:9000", scMode = HardBlock }
          cfg = minimalConfig { cfgScreener = Just sc }
          patched = applyPatchToConfig (Map.fromList [("screener.mode", "warn_only")]) cfg
      fmap scMode (cfgScreener patched) `shouldBe` Just WarnOnly

    it "screener.enabled false removes the screener" $ do
      let sc  = ScreenConfig { scUrl = "http://localhost:9000", scMode = HardBlock }
          cfg = minimalConfig { cfgScreener = Just sc }
          patched = applyPatchToConfig (Map.fromList [("screener.enabled", "false")]) cfg
      cfgScreener patched `shouldSatisfy` isNothing

    it "default_system_prompt updates cfgDefaultSystemPrompt" $ do
      let patched = applyPatchToConfig
                      (Map.fromList [("default_system_prompt", "You are a helpful AI.")])
                      minimalConfig
      cfgDefaultSystemPrompt patched `shouldBe` Just "You are a helpful AI."

    it "default_system_prompt empty string sets to Nothing" $ do
      let patched = applyPatchToConfig
                      (Map.fromList [("default_system_prompt", "")])
                      minimalConfig { cfgDefaultSystemPrompt = Just "old" }
      cfgDefaultSystemPrompt patched `shouldBe` Nothing

    it "unknown keys are silently ignored — known fields unchanged" $ do
      let patched = applyPatchToConfig
                      (Map.fromList [("totally.unknown", "value")])
                      minimalConfig
      cfgScreener            patched `shouldSatisfy` isNothing
      cfgDefaultSystemPrompt patched `shouldBe` Nothing

    it "applies multiple keys in one patch" $ do
      let patched = applyPatchToConfig
                      (Map.fromList
                         [ ("default_system_prompt", "sys")
                         , ("agent_judge.enabled",   "false")
                         ])
                      minimalConfig
      cfgDefaultSystemPrompt patched `shouldBe` Just "sys"
      cfgAgentJudge patched          `shouldBe` Nothing

    it "TVar updated immediately after atomically writing patched config" $ do
      let sc  = ScreenConfig { scUrl = "http://localhost:9000", scMode = HardBlock }
          cfg = minimalConfig { cfgScreener = Just sc }
          patch = Map.fromList [("screener.mode", "warn_only")]
      cfgVar <- newTVarIO cfg
      atomically $ modifyTVar' cfgVar (applyPatchToConfig patch)
      updated <- readTVarIO cfgVar
      fmap scMode (cfgScreener updated) `shouldBe` Just WarnOnly
