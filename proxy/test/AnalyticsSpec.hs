module AnalyticsSpec (spec) where

import           Data.Text               (Text)
import qualified Data.Text               as T
import           Database.SQLite.Simple  (Connection, close, execute, open)
import           Test.Hspec

import           Proxy.Analytics
import           Proxy.Migrate           (allMigrations, runMigrations)

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

freshConn :: IO Connection
freshConn = do
  conn <- open ":memory:"
  runMigrations conn allMigrations
  pure conn

-- Insert a minimal audit_log row with selected optional columns.
-- Parameters: userId, filterVerdict, preScreenVerdict, screeningResult,
--             codeGuardResult, judgeResult
insertRow
  :: Connection
  -> String       -- row id
  -> Maybe String -- user_id
  -> Maybe String -- filter_verdict
  -> Maybe String -- pre_screen_verdict
  -> Maybe String -- screening_result
  -> Maybe String -- code_guard_result
  -> Maybe String -- judge_result
  -> IO ()
insertRow conn rowId userId fv pv sr cg jr =
  execute conn
    "INSERT INTO audit_log \
    \ (id, timestamp, prompt, user_id, filter_verdict, pre_screen_verdict, \
    \  screening_result, code_guard_result, judge_result) \
    \ VALUES (?, datetime('now'), 'test', ?, ?, ?, ?, ?, ?)"
    (rowId, userId, fv, pv, sr, cg, jr)

allowRow :: Connection -> String -> Maybe String -> IO ()
allowRow conn rowId userId =
  insertRow conn rowId userId Nothing Nothing Nothing Nothing Nothing

blockFilter :: Connection -> String -> Maybe String -> IO ()
blockFilter conn rowId userId =
  insertRow conn rowId userId (Just "block") Nothing Nothing Nothing Nothing

blockPreScreen :: Connection -> String -> Maybe String -> IO ()
blockPreScreen conn rowId userId =
  insertRow conn rowId userId Nothing (Just "block") Nothing Nothing Nothing

lookupGate :: Text -> [GateStats] -> Maybe GateStats
lookupGate _ [] = Nothing
lookupGate name (g:gs)
  | gsGate g == name = Just g
  | otherwise        = lookupGate name gs

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = describe "Proxy.Analytics" $ do

  describe "querySummary" $ do
    it "returns zeros on an empty DB" $ do
      conn <- freshConn
      s    <- querySummary conn
      asTotalRequests   s `shouldBe` 0
      asBlockedRequests s `shouldBe` 0
      asBlockRate       s `shouldBe` 0.0
      asTopBlockedRule  s `shouldBe` Nothing
      close conn

    it "counts total requests correctly" $ do
      conn <- freshConn
      allowRow conn "r1" Nothing
      allowRow conn "r2" Nothing
      allowRow conn "r3" Nothing
      s <- querySummary conn
      asTotalRequests s `shouldBe` 3
      close conn

    it "counts requests blocked by filter_verdict" $ do
      conn <- freshConn
      blockFilter conn "r1" Nothing
      allowRow    conn "r2" Nothing
      s <- querySummary conn
      asBlockedRequests s `shouldBe` 1
      close conn

    it "counts requests blocked by pre_screen_verdict" $ do
      conn <- freshConn
      blockPreScreen conn "r1" Nothing
      s <- querySummary conn
      asBlockedRequests s `shouldBe` 1
      close conn

    it "counts requests blocked by screening_result" $ do
      conn <- freshConn
      insertRow conn "r1" Nothing Nothing Nothing (Just "unsafe/prompt") Nothing Nothing
      s <- querySummary conn
      asBlockedRequests s `shouldBe` 1
      close conn

    it "counts requests blocked by code_guard_result" $ do
      conn <- freshConn
      insertRow conn "r1" Nothing Nothing Nothing Nothing (Just "block/shell") Nothing
      s <- querySummary conn
      asBlockedRequests s `shouldBe` 1
      close conn

    it "counts requests blocked by judge_result" $ do
      conn <- freshConn
      insertRow conn "r1" Nothing Nothing Nothing Nothing Nothing (Just "misaligned/harmful")
      s <- querySummary conn
      asBlockedRequests s `shouldBe` 1
      close conn

    it "does not double-count a row blocked by multiple gates" $ do
      conn <- freshConn
      insertRow conn "r1" Nothing (Just "block") (Just "block") Nothing Nothing Nothing
      s <- querySummary conn
      asBlockedRequests s `shouldBe` 1
      close conn

    it "computes block_rate correctly" $ do
      conn <- freshConn
      blockFilter conn "r1" Nothing
      allowRow    conn "r2" Nothing
      s <- querySummary conn
      asBlockRate s `shouldBe` 0.5
      close conn

  describe "queryUserStats" $ do
    it "returns zeros for unknown user" $ do
      conn <- freshConn
      s    <- queryUserStats conn "nonexistent"
      usTotalRequests   s `shouldBe` 0
      usBlockedRequests s `shouldBe` 0
      close conn

    it "only counts rows belonging to the queried user" $ do
      conn <- freshConn
      allowRow    conn "r1" (Just "uid1")
      blockFilter conn "r2" (Just "uid1")
      blockFilter conn "r3" (Just "uid2")
      s <- queryUserStats conn "uid1"
      usTotalRequests   s `shouldBe` 2
      usBlockedRequests s `shouldBe` 1
      close conn

    it "reports the correct user_id" $ do
      conn <- freshConn
      s    <- queryUserStats conn "user-abc"
      usUserId s `shouldBe` "user-abc"
      close conn

    it "computes per-user block_rate correctly" $ do
      conn <- freshConn
      blockFilter conn "r1" (Just "u1")
      allowRow    conn "r2" (Just "u1")
      allowRow    conn "r3" (Just "u1")
      allowRow    conn "r4" (Just "u1")
      s <- queryUserStats conn "u1"
      usBlockRate s `shouldBe` 0.25
      close conn

  describe "queryGateStats" $ do
    it "returns exactly 5 gates" $ do
      conn  <- freshConn
      gates <- queryGateStats conn
      length gates `shouldBe` 5
      close conn

    it "includes expected gate names" $ do
      conn  <- freshConn
      gates <- queryGateStats conn
      let names = map gsGate gates
      names `shouldContain` [T.pack "pre_screen"]
      names `shouldContain` [T.pack "filter"]
      names `shouldContain` [T.pack "screener"]
      names `shouldContain` [T.pack "code_guard"]
      names `shouldContain` [T.pack "judge"]
      close conn

    it "returns zero block counts on empty DB" $ do
      conn  <- freshConn
      gates <- queryGateStats conn
      all (\g -> gsBlocked g == 0) gates `shouldBe` True
      close conn

    it "correctly counts filter gate blocks" $ do
      conn <- freshConn
      blockFilter conn "r1" Nothing
      allowRow    conn "r2" Nothing
      gates <- queryGateStats conn
      case lookupGate "filter" gates of
        Nothing -> expectationFailure "filter gate not found"
        Just g  -> gsBlocked g `shouldBe` 1
      close conn

    it "correctly counts pre_screen gate blocks" $ do
      conn <- freshConn
      blockPreScreen conn "r1" Nothing
      gates <- queryGateStats conn
      case lookupGate "pre_screen" gates of
        Nothing -> expectationFailure "pre_screen gate not found"
        Just g  -> gsBlocked g `shouldBe` 1
      close conn

    it "gsTotal equals global total for all gates" $ do
      conn <- freshConn
      allowRow conn "r1" Nothing
      allowRow conn "r2" Nothing
      gates <- queryGateStats conn
      all (\g -> gsTotal g == 2) gates `shouldBe` True
      close conn
