module AuditSpec (spec) where

import Data.Aeson             (Value (..), object, toJSON, (.=))
import Data.Text              (Text)
import Data.Text qualified    as T
import Database.SQLite.Simple (close)
import Test.Hspec

import Proxy.Audit
import Proxy.Types

-- | A minimal valid AuditRecord for use in tests.
record :: Text -> Text -> AuditRecord
record rid ts =
  AuditRecord
    { recordId               = rid
    , recordTimestamp        = ts
    , recordPrompt           = "test prompt"
    , recordModel            = Nothing
    , recordMaxTokens        = Nothing
    , recordTemperature      = Nothing
    , recordResponse         = Nothing
    , recordLatencyMs        = Nothing
    , recordFilterVerdict    = Nothing
    , recordFilterRuleId     = Nothing
    , recordScreeningResult  = Nothing
    , recordPreScreenVerdict = Nothing
    , recordCodeGuardResult  = Nothing
    , recordReasoningTrace   = Nothing
    , recordJudgeResult      = Nothing
    , recordMessageCount     = Nothing
    , recordUserId           = Nothing
    }

spec :: Spec
spec = describe "Proxy.Audit" $ do
  agentAuditSpec

  describe "initDb" $ do
    it "creates the audit_log table (query returns empty list)" $ do
      conn <- initDb ":memory:"
      rows <- queryAuditRecords conn 10
      rows `shouldBe` []
      close conn

  describe "insertAuditRecord" $ do
    it "stores a record that can be retrieved" $ do
      conn <- initDb ":memory:"
      insertAuditRecord conn (record "id-1" "2025-01-01T00:00:00Z")
      rows <- queryAuditRecords conn 10
      length rows `shouldBe` 1
      recordId (head rows) `shouldBe` "id-1"
      close conn

    it "stores optional fields as NULL" $ do
      conn <- initDb ":memory:"
      insertAuditRecord conn (record "id-1" "2025-01-01T00:00:00Z")
      rows <- queryAuditRecords conn 10
      recordResponse (head rows) `shouldBe` Nothing
      recordLatencyMs (head rows) `shouldBe` Nothing
      close conn

    it "stores a record with a response" $ do
      conn <- initDb ":memory:"
      let r = (record "id-1" "2025-01-01T00:00:00Z")
                { recordResponse = Just "42", recordLatencyMs = Just 123 }
      insertAuditRecord conn r
      rows <- queryAuditRecords conn 10
      recordResponse  (head rows) `shouldBe` Just "42"
      recordLatencyMs (head rows) `shouldBe` Just 123
      close conn

    it "stores filter_verdict and filter_rule_id" $ do
      conn <- initDb ":memory:"
      let r = (record "id-1" "2025-01-01T00:00:00Z")
                { recordFilterVerdict = Just "block"
                , recordFilterRuleId  = Just "b1"
                }
      insertAuditRecord conn r
      rows <- queryAuditRecords conn 10
      recordFilterVerdict (head rows) `shouldBe` Just "block"
      recordFilterRuleId  (head rows) `shouldBe` Just "b1"
      close conn

    it "stores NULL for filter fields when not set" $ do
      conn <- initDb ":memory:"
      insertAuditRecord conn (record "id-1" "2025-01-01T00:00:00Z")
      rows <- queryAuditRecords conn 10
      recordFilterVerdict (head rows) `shouldBe` Nothing
      recordFilterRuleId  (head rows) `shouldBe` Nothing
      close conn

    it "stores screening_result when present" $ do
      conn <- initDb ":memory:"
      let r = (record "id-1" "2025-01-01T00:00:00Z")
                { recordScreeningResult = Just "unsafe:S1" }
      insertAuditRecord conn r
      rows <- queryAuditRecords conn 10
      recordScreeningResult (head rows) `shouldBe` Just "unsafe:S1"
      close conn

    it "stores NULL for screening_result when not set" $ do
      conn <- initDb ":memory:"
      insertAuditRecord conn (record "id-1" "2025-01-01T00:00:00Z")
      rows <- queryAuditRecords conn 10
      recordScreeningResult (head rows) `shouldBe` Nothing
      close conn

    it "stores 'safe' screening_result for a safe response" $ do
      conn <- initDb ":memory:"
      let r = (record "id-1" "2025-01-01T00:00:00Z")
                { recordScreeningResult = Just "safe" }
      insertAuditRecord conn r
      rows <- queryAuditRecords conn 10
      recordScreeningResult (head rows) `shouldBe` Just "safe"
      close conn

    it "stores pre_screen_verdict when present" $ do
      conn <- initDb ":memory:"
      let r = (record "id-1" "2025-01-01T00:00:00Z")
                { recordPreScreenVerdict = Just "malicious" }
      insertAuditRecord conn r
      rows <- queryAuditRecords conn 10
      recordPreScreenVerdict (head rows) `shouldBe` Just "malicious"
      close conn

    it "stores NULL for pre_screen_verdict when not set" $ do
      conn <- initDb ":memory:"
      insertAuditRecord conn (record "id-1" "2025-01-01T00:00:00Z")
      rows <- queryAuditRecords conn 10
      recordPreScreenVerdict (head rows) `shouldBe` Nothing
      close conn

    it "stores code_guard_result when present" $ do
      conn <- initDb ":memory:"
      let r = (record "id-1" "2025-01-01T00:00:00Z")
                { recordCodeGuardResult = Just "block: eval() usage" }
      insertAuditRecord conn r
      rows <- queryAuditRecords conn 10
      recordCodeGuardResult (head rows) `shouldBe` Just "block: eval() usage"
      close conn

    it "stores NULL for code_guard_result when not set" $ do
      conn <- initDb ":memory:"
      insertAuditRecord conn (record "id-1" "2025-01-01T00:00:00Z")
      rows <- queryAuditRecords conn 10
      recordCodeGuardResult (head rows) `shouldBe` Nothing
      close conn

    it "stores reasoning_trace when present" $ do
      conn <- initDb ":memory:"
      let r = (record "id-1" "2025-01-01T00:00:00Z")
                { recordReasoningTrace = Just "step 1: think, step 2: answer" }
      insertAuditRecord conn r
      rows <- queryAuditRecords conn 10
      recordReasoningTrace (head rows) `shouldBe` Just "step 1: think, step 2: answer"
      close conn

    it "stores NULL for reasoning_trace when not set" $ do
      conn <- initDb ":memory:"
      insertAuditRecord conn (record "id-1" "2025-01-01T00:00:00Z")
      rows <- queryAuditRecords conn 10
      recordReasoningTrace (head rows) `shouldBe` Nothing
      close conn

    it "stores message_count when present" $ do
      conn <- initDb ":memory:"
      let r = (record "id-1" "2025-01-01T00:00:00Z") { recordMessageCount = Just 3 }
      insertAuditRecord conn r
      rows <- queryAuditRecords conn 10
      recordMessageCount (head rows) `shouldBe` Just 3
      close conn

    it "stores NULL for message_count when not set" $ do
      conn <- initDb ":memory:"
      insertAuditRecord conn (record "id-1" "2025-01-01T00:00:00Z")
      rows <- queryAuditRecords conn 10
      recordMessageCount (head rows) `shouldBe` Nothing
      close conn

    it "stores message_count = 1 for a single-turn /chat request" $ do
      conn <- initDb ":memory:"
      let r = (record "id-1" "2025-01-01T00:00:00Z") { recordMessageCount = Just 1 }
      insertAuditRecord conn r
      rows <- queryAuditRecords conn 10
      recordMessageCount (head rows) `shouldBe` Just 1
      close conn

  describe "queryAuditRecords" $ do
    it "returns records newest-timestamp first" $ do
      conn <- initDb ":memory:"
      insertAuditRecord conn (record "id-1" "2025-01-01T00:00:00Z")
      insertAuditRecord conn (record "id-2" "2025-01-02T00:00:00Z")
      rows <- queryAuditRecords conn 10
      map recordId rows `shouldBe` ["id-2", "id-1"]
      close conn

    it "respects the limit parameter" $ do
      conn <- initDb ":memory:"
      mapM_ (\i -> insertAuditRecord conn (record ("id-" <> T.pack (show i)) "2025-01-01T00:00:00Z"))
            [1 .. 5 :: Int]
      rows <- queryAuditRecords conn 3
      length rows `shouldBe` 3
      close conn

-- ---------------------------------------------------------------------------
-- agent_runs
-- ---------------------------------------------------------------------------

agentRecord :: Text -> Text -> AgentAuditRecord
agentRecord rid ts = AgentAuditRecord
  { aarId          = rid
  , aarTimestamp   = ts
  , aarPrompt      = "What is 2+2?"
  , aarModel       = Nothing
  , aarIterations  = 2
  , aarTermination = object ["reason" .= ("final_response" :: Text)]
  , aarFinalText      = Just "The answer is 4."
  , aarLatencyMs      = 500
  , aarSteps          = toJSON ([] :: [Value])
  , aarJudgeVerdicts  = []
  }

agentAuditSpec :: Spec
agentAuditSpec = describe "agent_runs" $ do

  it "creates the agent_runs table (query returns empty list)" $ do
    conn <- initDb ":memory:"
    rows <- queryAgentAuditRecords conn 10
    rows `shouldBe` []
    close conn

  it "stores and retrieves an agent run" $ do
    conn <- initDb ":memory:"
    insertAgentAuditRecord conn (agentRecord "run-1" "2025-01-01T00:00:00Z")
    rows <- queryAgentAuditRecords conn 10
    length rows `shouldBe` 1
    aarId (head rows) `shouldBe` "run-1"
    close conn

  it "round-trips iterations, final_text, and latency_ms" $ do
    conn <- initDb ":memory:"
    let r = agentRecord "run-1" "2025-01-01T00:00:00Z"
    insertAgentAuditRecord conn r
    rows <- queryAgentAuditRecords conn 10
    aarIterations (head rows) `shouldBe` 2
    aarFinalText  (head rows) `shouldBe` Just "The answer is 4."
    aarLatencyMs  (head rows) `shouldBe` 500
    close conn

  it "round-trips termination as JSON" $ do
    conn <- initDb ":memory:"
    insertAgentAuditRecord conn (agentRecord "run-1" "2025-01-01T00:00:00Z")
    rows <- queryAgentAuditRecords conn 10
    aarTermination (head rows) `shouldNotBe` Null
    close conn

  it "stores NULL for final_text when the run was blocked" $ do
    conn <- initDb ":memory:"
    let r = (agentRecord "run-1" "2025-01-01T00:00:00Z") { aarFinalText = Nothing }
    insertAgentAuditRecord conn r
    rows <- queryAgentAuditRecords conn 10
    aarFinalText (head rows) `shouldBe` Nothing
    close conn

  it "returns runs newest-timestamp first" $ do
    conn <- initDb ":memory:"
    insertAgentAuditRecord conn (agentRecord "run-1" "2025-01-01T00:00:00Z")
    insertAgentAuditRecord conn (agentRecord "run-2" "2025-01-02T00:00:00Z")
    rows <- queryAgentAuditRecords conn 10
    map aarId rows `shouldBe` ["run-2", "run-1"]
    close conn

  it "respects the limit parameter" $ do
    conn <- initDb ":memory:"
    mapM_ (\i -> insertAgentAuditRecord conn
                   (agentRecord ("run-" <> T.pack (show i)) "2025-01-01T00:00:00Z"))
          [1 .. 5 :: Int]
    rows <- queryAgentAuditRecords conn 3
    length rows `shouldBe` 3
    close conn
