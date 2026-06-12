module MigrateSpec (spec) where

import           Database.SQLite.Simple  (close, execute_, open, query_,
                                          Only (..))
import           Test.Hspec

import           Proxy.Migrate           (Migration (..), allMigrations, runMigrations)

spec :: Spec
spec = describe "Proxy.Migrate" $ do

  describe "runMigrations" $ do

    it "creates schema_version table on a fresh DB" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      rows <- query_ conn "SELECT name FROM sqlite_master WHERE type='table' AND name='schema_version'"
      (rows :: [Only String]) `shouldSatisfy` (not . null)
      close conn

    it "creates audit_log table" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      rows <- query_ conn "SELECT name FROM sqlite_master WHERE type='table' AND name='audit_log'"
      (rows :: [Only String]) `shouldSatisfy` (not . null)
      close conn

    it "creates users table" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      rows <- query_ conn "SELECT name FROM sqlite_master WHERE type='table' AND name='users'"
      (rows :: [Only String]) `shouldSatisfy` (not . null)
      close conn

    it "records all migration versions" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      rows <- query_ conn "SELECT version FROM schema_version ORDER BY version"
      let versions = map (\(Only v) -> v :: Int) rows
      length versions `shouldBe` length allMigrations
      close conn

    it "is idempotent — running twice does not duplicate versions" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      runMigrations conn allMigrations
      rows <- query_ conn "SELECT version FROM schema_version"
      let versions = map (\(Only v) -> v :: Int) rows
      length versions `shouldBe` length allMigrations
      close conn

    it "skips already-applied migrations" $ do
      conn <- open ":memory:"
      let first3 = take 3 allMigrations
      runMigrations conn first3
      rows1 <- query_ conn "SELECT version FROM schema_version ORDER BY version"
      let v1 = map (\(Only v) -> v :: Int) rows1
      length v1 `shouldBe` 3
      -- Running all migrations should only add the remaining ones
      runMigrations conn allMigrations
      rows2 <- query_ conn "SELECT version FROM schema_version ORDER BY version"
      let v2 = map (\(Only v) -> v :: Int) rows2
      length v2 `shouldBe` length allMigrations
      close conn

    it "audit_log has user_id column after migration" $ do
      conn <- open ":memory:"
      runMigrations conn allMigrations
      -- If user_id column exists, this INSERT succeeds
      execute_ conn
        "INSERT INTO audit_log (id, timestamp, prompt) VALUES ('x', '2024-01-01', 'hi')"
      execute_ conn "UPDATE audit_log SET user_id = 'u1' WHERE id = 'x'"
      rows <- query_ conn "SELECT user_id FROM audit_log WHERE id = 'x'"
      (rows :: [Only (Maybe String)]) `shouldBe` [Only (Just "u1")]
      close conn

  describe "Migration versions" $ do

    it "versions are in strictly ascending order" $ do
      let vs = map migVersion allMigrations
      vs `shouldBe` [1 .. length allMigrations]

    it "no duplicate versions" $ do
      let vs = map migVersion allMigrations
      length vs `shouldBe` length (foldr (\v acc -> if v `elem` acc then acc else v : acc) [] vs)
