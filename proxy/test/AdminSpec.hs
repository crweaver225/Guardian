module AdminSpec (spec) where

import           Data.Aeson                        (decode, encode)
import           Network.HTTP.Client               (defaultManagerSettings, newManager)
import           Network.HTTP.Types                (hContentType, status200, status400)
import           Network.Wai.Test                  (simpleBody, simpleStatus)
import           System.Directory                  (getTemporaryDirectory)
import           System.IO                         (hClose, openTempFile)
import           System.IO.Temp                    (withSystemTempFile)
import           Test.Hspec
import           Test.Hspec.Wai

import           Proxy.Admin                       (AdminSaveResponse (..))
import           Proxy.Audit                       (initDb)
import           Proxy.Config                      (Config (..), readFilterRules, writeRules)
import           Proxy.Filter                      (FilterRule (..))
import           Proxy.Server                      (makeApp)
import           Proxy.Types                       (Verdict (..))

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

sampleRules :: [FilterRule]
sampleRules =
  [ FilterRule
      { ruleId            = "block-test"
      , rulePattern       = "dangerous"
      , ruleAction        = Block
      , ruleCaseSensitive = False
      , ruleExemption     = Nothing
      }
  , FilterRule
      { ruleId            = "warn-test"
      , rulePattern       = "caution"
      , ruleAction        = Warn
      , ruleCaseSensitive = True
      , ruleExemption     = Just "safe"
      }
  ]

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = do
  filterRuleJsonSpec
  writeRulesSpec
  adminApiSpec

-- ---------------------------------------------------------------------------
-- FilterRule JSON round-trip
-- ---------------------------------------------------------------------------

filterRuleJsonSpec :: Spec
filterRuleJsonSpec = describe "FilterRule JSON round-trip" $ do
  it "encodes and decodes a block rule without exemption" $
    let r = FilterRule "r1" "pattern" Block True Nothing
    in decode (encode r) `shouldBe` Just r

  it "encodes and decodes a warn rule with exemption" $
    let r = FilterRule "r2" "pat2" Warn False (Just "exempt")
    in decode (encode r) `shouldBe` Just r

  it "encodes and decodes a list of rules" $
    decode (encode sampleRules) `shouldBe` Just sampleRules

  it "serialises all four fields" $ do
    let r = FilterRule "id1" "pat" Block False (Just "ex")
    case decode (encode r) :: Maybe FilterRule of
      Nothing -> expectationFailure "decode failed"
      Just r' -> do
        ruleId r'            `shouldBe` "id1"
        rulePattern r'       `shouldBe` "pat"
        ruleAction r'        `shouldBe` Block
        ruleCaseSensitive r' `shouldBe` False
        ruleExemption r'     `shouldBe` Just "ex"

-- ---------------------------------------------------------------------------
-- writeRules / readFilterRules persistence
-- ---------------------------------------------------------------------------

writeRulesSpec :: Spec
writeRulesSpec = describe "writeRules / readFilterRules" $ do
  it "round-trips rules through a temp file" $
    withSystemTempFile "guardian-test.yaml" $ \path _h -> do
      writeRules path sampleRules
      result <- readFilterRules path
      result `shouldBe` sampleRules

  it "overwrites an existing rule list" $
    withSystemTempFile "guardian-test.yaml" $ \path _h -> do
      writeRules path [head sampleRules]
      writeRules path (tail sampleRules)
      result <- readFilterRules path
      result `shouldBe` tail sampleRules

  it "returns empty list for a non-existent file" $ do
    result <- readFilterRules "/tmp/guardian-nonexistent-spec.yaml"
    result `shouldBe` []

-- ---------------------------------------------------------------------------
-- Admin API integration tests (hspec-wai)
-- ---------------------------------------------------------------------------

adminApiSpec :: Spec
adminApiSpec = describe "Admin API" $ do
  -- Build the app once for the whole describe block using runIO + a temp path.
  (cfgPath, testApp) <- runIO $ do
    cfgPath <- do
      tmpDir <- getTemporaryDirectory
      (p, h) <- openTempFile tmpDir "guardian-admin.yaml"
      hClose h
      pure p
    conn <- initDb ":memory:"
    mgr  <- newManager defaultManagerSettings
    let cfg = Config
          { cfgPort             = 8000
          , cfgModelServer      = "http://127.0.0.1:19999"
          , cfgDbPath           = ":memory:"
          , cfgConfigPath       = cfgPath
          , cfgFilterRules      = sampleRules
          , cfgClassifier       = Nothing
          , cfgToolExecutorUrl  = Nothing
          , cfgMaxAgentIter     = 10
          , cfgHealthIntervalMs = 60000
          , cfgScreener              = Nothing
          , cfgPreScreener           = Nothing
          , cfgCodeGuard             = Nothing
          , cfgChatTemplate          = Nothing
          , cfgReasoningJudge        = Nothing
          , cfgAgentJudge            = Nothing
          , cfgDefaultSystemPrompt   = Nothing
          , cfgRequireAuth           = False
          , cfgMaxRequestsPerUser    = Nothing
          , cfgRateLimitWindowSeconds = 60
          , cfgAllowedOrigins        = ["http://localhost:5173", "http://localhost:8000"]
          }
    app <- makeApp cfg conn mgr Nothing Nothing
    writeRules cfgPath sampleRules
    pure (cfgPath, app)

  with (pure testApp) $ do
    it "GET /admin/rules returns current rules as JSON" $ do
      resp <- get "/admin/rules"
      liftIO $ simpleStatus resp `shouldBe` status200
      let body = simpleBody resp
      liftIO $ (decode body :: Maybe [FilterRule]) `shouldBe` Just sampleRules

    it "POST /admin/rules saves new rules and returns restart_required:true" $ do
      let newRules = [FilterRule "new-rule" "newpat" Block True Nothing]
      resp <- request "POST" "/admin/rules"
                [(hContentType, "application/json")]
                (encode newRules)
      liftIO $ simpleStatus resp `shouldBe` status200
      let mResp = decode (simpleBody resp) :: Maybe AdminSaveResponse
      liftIO $ fmap asrStatus          mResp `shouldBe` Just "saved"
      liftIO $ fmap asrRestartRequired mResp `shouldBe` Just True
      -- Confirm the file was updated
      saved <- liftIO $ readFilterRules cfgPath
      liftIO $ saved `shouldBe` newRules

    it "POST /admin/rules with invalid JSON returns 400" $
      request "POST" "/admin/rules" [(hContentType, "application/json")] "not-json"
        `shouldRespondWith` 400
