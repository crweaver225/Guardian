module PreScreenSpec (spec) where

import Data.Aeson   (decode, encode)
import Test.Hspec

import Proxy.PreScreen
import Proxy.Types     (Verdict (..))

spec :: Spec
spec = do
  policySpec
  verdictTextSpec
  jsonDecodeSpec

-- ---------------------------------------------------------------------------
-- applyPreScreeningPolicy
-- ---------------------------------------------------------------------------

policySpec :: Spec
policySpec = describe "applyPreScreeningPolicy" $ do

  let benign    = PreScreenResult { psrBenign = 0.97, psrMalicious = 0.03, psrVerdict = Benign }
  let malicious = PreScreenResult { psrBenign = 0.05, psrMalicious = 0.95, psrVerdict = Malicious }

  describe "HardBlock mode" $ do
    it "returns Pass for a benign result" $
      applyPreScreeningPolicy HardBlock benign `shouldBe` Pass

    it "returns Block for a malicious result" $
      applyPreScreeningPolicy HardBlock malicious `shouldBe` Block

  describe "WarnOnly mode" $ do
    it "returns Pass for a benign result" $
      applyPreScreeningPolicy WarnOnly benign `shouldBe` Pass

    it "returns Warn (not Block) for a malicious result" $
      applyPreScreeningPolicy WarnOnly malicious `shouldBe` Warn

    it "returns Warn regardless of probability magnitudes" $
      applyPreScreeningPolicy WarnOnly malicious { psrMalicious = 0.99 } `shouldBe` Warn

-- ---------------------------------------------------------------------------
-- preScreenVerdictText
-- ---------------------------------------------------------------------------

verdictTextSpec :: Spec
verdictTextSpec = describe "preScreenVerdictText" $ do

  it "renders Benign as 'benign'" $
    preScreenVerdictText Benign `shouldBe` "benign"

  it "renders Malicious as 'malicious'" $
    preScreenVerdictText Malicious `shouldBe` "malicious"

-- ---------------------------------------------------------------------------
-- JSON decoding of PreScreenResult
-- ---------------------------------------------------------------------------

jsonDecodeSpec :: Spec
jsonDecodeSpec = describe "PreScreenResult FromJSON" $ do

  it "decodes a benign verdict" $ do
    let json = "{\"benign\":0.97,\"malicious\":0.03,\"verdict\":\"benign\"}"
    let r = decode json :: Maybe PreScreenResult
    r `shouldBe` Just PreScreenResult { psrBenign = 0.97, psrMalicious = 0.03, psrVerdict = Benign }

  it "decodes a malicious verdict" $ do
    let json = "{\"benign\":0.05,\"malicious\":0.95,\"verdict\":\"malicious\"}"
    let r = decode json :: Maybe PreScreenResult
    r `shouldBe` Just PreScreenResult { psrBenign = 0.05, psrMalicious = 0.95, psrVerdict = Malicious }

  it "defaults to Benign when verdict field is missing" $ do
    let json = "{\"benign\":0.9,\"malicious\":0.1}"
    let r = decode json :: Maybe PreScreenResult
    fmap psrVerdict r `shouldBe` Just Benign

  it "defaults to Benign when verdict field is unknown" $ do
    let json = "{\"benign\":0.8,\"malicious\":0.2,\"verdict\":\"unknown\"}"
    let r = decode json :: Maybe PreScreenResult
    fmap psrVerdict r `shouldBe` Just Benign
