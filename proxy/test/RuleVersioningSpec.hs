module RuleVersioningSpec (spec) where

import           Data.Aeson                        (FromJSON (..), decode,
                                                    encode, object, withObject, (.:), (.=))
import           Data.Text                         (Text)
import           Network.HTTP.Client               (defaultManagerSettings, newManager)
import           Network.HTTP.Types                (hContentType, status200)
import           Network.Wai                       (Application)
import           Network.Wai.Test                  (simpleBody, simpleStatus)
import           System.Directory                  (getTemporaryDirectory)
import           System.IO                         (hClose, openTempFile)
import           Test.Hspec
import           Test.Hspec.Wai

import           Proxy.Admin                       (AdminSaveResponse (..))
import           Proxy.Audit                       (initDb)
import           Proxy.Config                      (Config (..), writeRules)
import           Proxy.Filter                      (FilterRule (..))
import           Proxy.Server                      (makeApp)
import           Proxy.Types                       (Verdict (..))

-- ---------------------------------------------------------------------------
-- Local response decoders
-- ---------------------------------------------------------------------------

data RuleVersionEntry = RuleVersionEntry
  { rveVersion   :: Int
  , rveChangedBy :: Text
  } deriving (Show, Eq)

instance FromJSON RuleVersionEntry where
  parseJSON = withObject "RuleVersionEntry" $ \o ->
    RuleVersionEntry <$> o .: "version" <*> o .: "changed_by"

data TestResponse = TestResponse
  { trVerdict :: Text
  , trRuleId  :: Maybe Text
  } deriving (Show, Eq)

instance FromJSON TestResponse where
  parseJSON = withObject "TestResponse" $ \o ->
    TestResponse <$> o .: "verdict" <*> o .: "rule_id"

-- ---------------------------------------------------------------------------
-- Sample rules
-- ---------------------------------------------------------------------------

rule1, rule2 :: FilterRule
rule1 = FilterRule "r1" "badword" Block False Nothing
rule2 = FilterRule "r2" "caution" Warn  True  Nothing

-- ---------------------------------------------------------------------------
-- App builder — one fresh app per describe block (DB is shared within a block)
-- ---------------------------------------------------------------------------

buildApp :: IO (String, Application)
buildApp = do
  cfgPath <- do
    tmpDir <- getTemporaryDirectory
    (p, h) <- openTempFile tmpDir "guardian-rulever.yaml"
    hClose h
    pure p
  conn <- initDb ":memory:"
  mgr  <- newManager defaultManagerSettings
  let cfg = Config
        { cfgPort                = 8000
        , cfgModelServer         = "http://127.0.0.1:19999"
        , cfgDbPath              = ":memory:"
        , cfgConfigPath          = cfgPath
        , cfgFilterRules         = []
        , cfgClassifier          = Nothing
        , cfgToolExecutorUrl     = Nothing
        , cfgMaxAgentIter        = 10
        , cfgHealthIntervalMs    = 60000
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
  writeRules cfgPath []
  app <- makeApp cfg conn mgr Nothing Nothing
  pure (cfgPath, app)

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = describe "Rule Versioning" $ do

  -- Each `it` block inside a shared `with` block sees cumulative DB state.
  -- We test version numbering by performing all saves in one scenario.
  describe "POST /admin/rules version increments" $ do
    (_, testApp) <- runIO buildApp

    with (pure testApp) $ do
      it "three successive saves produce versions 1→2→3, returned newest-first" $ do
        _ <- request "POST" "/admin/rules" [(hContentType, "application/json")]
               (encode [rule1])
        _ <- request "POST" "/admin/rules" [(hContentType, "application/json")]
               (encode [rule2])
        _ <- request "POST" "/admin/rules" [(hContentType, "application/json")]
               (encode [rule1, rule2])
        hist <- get "/admin/rules/history"
        liftIO $ simpleStatus hist `shouldBe` status200
        let entries  = decode (simpleBody hist) :: Maybe [RuleVersionEntry]
            versions = fmap (map rveVersion) entries
        liftIO $ versions `shouldBe` Just [3, 2, 1]

      it "a fourth save increments to version 4 and response has status saved" $ do
        resp <- request "POST" "/admin/rules" [(hContentType, "application/json")]
                  (encode [rule2])
        liftIO $ simpleStatus resp `shouldBe` status200
        let mResp = decode (simpleBody resp) :: Maybe AdminSaveResponse
        liftIO $ fmap asrStatus mResp `shouldBe` Just "saved"
        hist <- get "/admin/rules/history?limit=1"
        let entries = decode (simpleBody hist) :: Maybe [RuleVersionEntry]
        liftIO $ fmap (rveVersion . head) entries `shouldBe` Just 4

  describe "GET /admin/rules/history limit" $ do
    (_, testApp) <- runIO buildApp

    with (pure testApp) $ do
      it "saves 5 versions then ?limit=3 returns exactly 3 newest entries" $ do
        mapM_ (\rules ->
                 request "POST" "/admin/rules"
                   [(hContentType, "application/json")]
                   (encode rules))
              [[rule1], [rule2], [rule1, rule2], [rule2], [rule1]]
        hist <- get "/admin/rules/history?limit=3"
        let entries  = decode (simpleBody hist) :: Maybe [RuleVersionEntry]
            versions = fmap (map rveVersion) entries
        liftIO $ versions `shouldBe` Just [5, 4, 3]

  describe "POST /admin/rules/test" $ do
    (_, testApp) <- runIO buildApp

    with (pure testApp) $ do
      it "returns block verdict for a prompt matching a block rule" $ do
        let body = encode $ object
              [ "prompt" .= ("this has badword in it" :: Text)
              , "rules"  .= [rule1]
              ]
        resp <- request "POST" "/admin/rules/test"
                  [(hContentType, "application/json")] body
        liftIO $ simpleStatus resp `shouldBe` status200
        let tr = decode (simpleBody resp) :: Maybe TestResponse
        liftIO $ fmap trVerdict tr `shouldBe` Just "block"
        liftIO $ fmap trRuleId  tr `shouldBe` Just (Just "r1")

      it "returns pass verdict for a safe prompt" $ do
        let body = encode $ object
              [ "prompt" .= ("perfectly safe text" :: Text)
              , "rules"  .= [rule1]
              ]
        resp <- request "POST" "/admin/rules/test"
                  [(hContentType, "application/json")] body
        liftIO $ simpleStatus resp `shouldBe` status200
        let tr = decode (simpleBody resp) :: Maybe TestResponse
        liftIO $ fmap trVerdict tr `shouldBe` Just "pass"
