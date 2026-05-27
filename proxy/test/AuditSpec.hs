module AuditSpec (spec) where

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
    { recordId             = rid
    , recordTimestamp      = ts
    , recordPrompt         = "test prompt"
    , recordModel          = Nothing
    , recordMaxTokens      = Nothing
    , recordTemperature    = Nothing
    , recordResponse       = Nothing
    , recordLatencyMs      = Nothing
    , recordFilterVerdict  = Nothing
    , recordFilterRuleId   = Nothing
    }

spec :: Spec
spec = describe "Proxy.Audit" $ do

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
