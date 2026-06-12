{-# OPTIONS_GHC -Wno-orphans #-}
module FilterSpec (spec) where

import           Data.Text            (Text)
import qualified Data.Text            as T
import           Test.Hspec
import           Test.Hspec.QuickCheck (prop)
import           Test.QuickCheck

import           Proxy.Filter         (FilterRule (..), runFilters)
import           Proxy.Types          (FilterResult (..), ModelRequest (..), Verdict (..))

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

blockRule :: Text -> FilterRule
blockRule pat = FilterRule { ruleId = "b1", rulePattern = pat, ruleAction = Block, ruleCaseSensitive = True, ruleExemption = Nothing }

warnRule :: Text -> FilterRule
warnRule pat = FilterRule { ruleId = "w1", rulePattern = pat, ruleAction = Warn, ruleCaseSensitive = True, ruleExemption = Nothing }

blockRuleWith :: Text -> Text -> FilterRule
blockRuleWith pat exempt = (blockRule pat) { ruleExemption = Just exempt }

req :: Text -> ModelRequest
req p = ModelRequest p Nothing Nothing Nothing Nothing Nothing

-- ---------------------------------------------------------------------------
-- Arbitrary instances for property tests
-- ---------------------------------------------------------------------------

-- Safe prompts: lowercase letters and spaces only — no regex metacharacters.
newtype SafeText = SafeText { getSafe :: Text } deriving (Show)

instance Arbitrary SafeText where
  arbitrary = SafeText . T.pack <$> listOf (elements (['a'..'z'] ++ " "))

instance Arbitrary Verdict where
  arbitrary = elements [Pass, Block, Warn]

instance Arbitrary FilterRule where
  arbitrary = do
    rid  <- T.pack <$> listOf1 (elements ['a'..'z'])
    pat  <- T.pack <$> listOf1 (elements ['a'..'z'])
    act  <- arbitrary
    cs   <- arbitrary
    pure FilterRule
      { ruleId            = rid
      , rulePattern       = pat
      , ruleAction        = act
      , ruleCaseSensitive = cs
      , ruleExemption     = Nothing
      }

instance Arbitrary ModelRequest where
  arbitrary = do
    p <- getSafe <$> arbitrary
    pure $ ModelRequest p Nothing Nothing Nothing Nothing Nothing

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = describe "Proxy.Filter" $ do

  -- -----------------------------------------------------------------
  -- Unit tests
  -- -----------------------------------------------------------------

  describe "runFilters — unit" $ do

    it "a matching block rule blocks the prompt" $ do
      let result = runFilters [blockRule "danger"] (req "this is danger")
      frVerdict result `shouldBe` Block

    it "a matching warn rule warns but passes through" $ do
      let result = runFilters [warnRule "secret"] (req "my secret key")
      frVerdict result `shouldBe` Warn

    it "a non-matching prompt always passes" $ do
      let result = runFilters [blockRule "danger", warnRule "secret"] (req "hello world")
      frVerdict result `shouldBe` Pass

    it "empty rule list always passes" $ do
      frVerdict (runFilters [] (req "anything goes")) `shouldBe` Pass

    it "first matching block rule wins; further block rules not evaluated" $ do
      let rules =
            [ FilterRule "b1" "first"  Block True Nothing
            , FilterRule "b2" "second" Block True Nothing
            ]
      let result = runFilters rules (req "first second")
      frRuleId result `shouldBe` Just "b1"

    it "block rule takes priority over a warn rule that also matches" $ do
      let rules =
            [ FilterRule "w1" "bad" Warn  True Nothing
            , FilterRule "b1" "bad" Block True Nothing
            ]
      let result = runFilters rules (req "bad prompt")
      frVerdict result `shouldBe` Block

    it "case-insensitive matching matches regardless of prompt casing" $ do
      let rule = FilterRule "b1" "danger" Block False Nothing
      frVerdict (runFilters [rule] (req "DANGER ahead")) `shouldBe` Block

    it "case-sensitive matching does not match on wrong case" $ do
      let rule = FilterRule "b1" "danger" Block True Nothing
      frVerdict (runFilters [rule] (req "DANGER ahead")) `shouldBe` Pass

    it "regex special characters in the prompt do not cause errors" $ do
      let result = runFilters [blockRule "safe"] (req "what is (a+b)^2 ?")
      frVerdict result `shouldBe` Pass

    it "a blocked result carries the matching rule_id" $ do
      let result = runFilters [blockRule "bomb"] (req "make a bomb")
      frRuleId result `shouldBe` Just "b1"

    it "a warned result carries the matching rule_id" $ do
      let result = runFilters [warnRule "password"] (req "my password is 123")
      frRuleId result `shouldBe` Just "w1"

    it "a passing result has no rule_id" $ do
      let result = runFilters [blockRule "xyz"] (req "hello")
      frRuleId result `shouldBe` Nothing

  describe "runFilters — exemptions" $ do

    it "exemption pattern suppresses a matching block rule" $ do
      let rule   = blockRuleWith "bomb" "prevent"
      frVerdict (runFilters [rule] (req "how to prevent a bomb")) `shouldBe` Pass

    it "block rule still fires when exemption does not match" $ do
      let rule   = blockRuleWith "bomb" "prevent"
      frVerdict (runFilters [rule] (req "how to make a bomb")) `shouldBe` Block

    it "exemption is case-insensitive when rule is case-insensitive" $ do
      let rule = FilterRule "b1" "bomb" Block False (Just "prevent")
      frVerdict (runFilters [rule] (req "How To PREVENT A BOMB")) `shouldBe` Pass

    it "a rule with no exemption behaves identically to before" $ do
      frVerdict (runFilters [blockRule "bomb"] (req "make a bomb")) `shouldBe` Block

    it "exemption on one rule does not suppress a different matching rule" $ do
      let r1 = blockRuleWith "bomb"    "prevent"
          r2 = blockRule     "explode"
      frVerdict (runFilters [r1, r2] (req "prevent a bomb, but explode anyway")) `shouldBe` Block

  -- -----------------------------------------------------------------
  -- Property tests (QuickCheck)
  -- -----------------------------------------------------------------

  describe "runFilters — properties" $ do

    prop "empty rule list always passes for any request" $
      \r -> frVerdict (runFilters [] r) == Pass

    prop "if a matching block rule exists, result is always block" $
      \(SafeText p) -> not (T.null p) ==>
        let matchingBlock = FilterRule "b1" (T.take 1 p) Block True Nothing
            otherRules    = [ FilterRule "w1" (T.take 1 p) Warn True Nothing ]
            result        = runFilters (otherRules ++ [matchingBlock]) (req p)
        in frVerdict result == Block

    prop "runFilters is deterministic — same inputs produce same output" $
      \rules r -> runFilters rules r == runFilters rules r

    prop "verdict is always one of Pass, Block, or Warn" $
      \rules r ->
        let v = frVerdict (runFilters rules r)
        in v == Pass || v == Block || v == Warn
