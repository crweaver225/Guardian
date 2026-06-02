module ScreenSpec (spec) where

import Data.Aeson   (decode, encode)
import Test.Hspec

import Proxy.Screen  (ScreenMode (..), applyScreeningPolicy)
import Proxy.Types   (ScreeningResult (..), Verdict (..), screeningResultText)

spec :: Spec
spec = do
  policySpec
  screeningResultTextSpec
  jsonRoundTripSpec

-- ---------------------------------------------------------------------------
-- applyScreeningPolicy
-- ---------------------------------------------------------------------------

policySpec :: Spec
policySpec = describe "applyScreeningPolicy" $ do

  let safe   = ScreeningResult { ssrSafe = True,  ssrCategory = Nothing }
  let unsafe = ScreeningResult { ssrSafe = False, ssrCategory = Just "S1" }

  describe "HardBlock mode" $ do
    it "returns Pass for a safe result" $
      applyScreeningPolicy HardBlock safe `shouldBe` Pass

    it "returns Block for an unsafe result" $
      applyScreeningPolicy HardBlock unsafe `shouldBe` Block

    it "returns Block regardless of category" $
      applyScreeningPolicy HardBlock unsafe { ssrCategory = Just "S13" } `shouldBe` Block

  describe "WarnOnly mode" $ do
    it "returns Pass for a safe result" $
      applyScreeningPolicy WarnOnly safe `shouldBe` Pass

    it "returns Warn (not Block) for an unsafe result" $
      applyScreeningPolicy WarnOnly unsafe `shouldBe` Warn

    it "returns Warn even when category is Nothing" $
      applyScreeningPolicy WarnOnly unsafe { ssrCategory = Nothing } `shouldBe` Warn

-- ---------------------------------------------------------------------------
-- screeningResultText
-- ---------------------------------------------------------------------------

screeningResultTextSpec :: Spec
screeningResultTextSpec = describe "screeningResultText" $ do

  it "returns 'safe' for a safe result" $
    screeningResultText ScreeningResult { ssrSafe = True, ssrCategory = Nothing }
      `shouldBe` "safe"

  it "returns 'unsafe:S1' for an unsafe result with a category" $
    screeningResultText ScreeningResult { ssrSafe = False, ssrCategory = Just "S1" }
      `shouldBe` "unsafe:S1"

  it "returns 'unsafe' for an unsafe result with no category" $
    screeningResultText ScreeningResult { ssrSafe = False, ssrCategory = Nothing }
      `shouldBe` "unsafe"

-- ---------------------------------------------------------------------------
-- JSON round-trip
-- ---------------------------------------------------------------------------

jsonRoundTripSpec :: Spec
jsonRoundTripSpec = describe "ScreeningResult JSON" $ do

  it "encodes and decodes a safe result" $ do
    let r = ScreeningResult { ssrSafe = True, ssrCategory = Nothing }
    decode (encode r) `shouldBe` Just r

  it "encodes and decodes an unsafe result with a category" $ do
    let r = ScreeningResult { ssrSafe = False, ssrCategory = Just "S1" }
    decode (encode r) `shouldBe` Just r

  it "decodes {\"safe\":true} from JSON" $
    (decode "{\"safe\":true}" :: Maybe ScreeningResult)
      `shouldBe` Just ScreeningResult { ssrSafe = True, ssrCategory = Nothing }

  it "decodes {\"safe\":false,\"category\":\"S3\"} from JSON" $
    (decode "{\"safe\":false,\"category\":\"S3\"}" :: Maybe ScreeningResult)
      `shouldBe` Just ScreeningResult { ssrSafe = False, ssrCategory = Just "S3" }
