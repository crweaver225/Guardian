module ModelRegistrySpec (spec) where

import           System.Directory          (getTemporaryDirectory)
import           System.FilePath           ((</>))
import           System.IO.Temp            (withSystemTempDirectory)
import           Test.Hspec

import           InferenceServer.ModelRegistry (ModelInfo (..), listModels)

spec :: Spec
spec = describe "InferenceServer.ModelRegistry" $ do

  describe "listModels" $ do

    it "returns empty list when directory does not exist" $ do
      result <- listModels "/tmp/guardian-nonexistent-models-dir" ""
      result `shouldBe` []

    it "returns empty list for an empty directory" $
      withSystemTempDirectory "guardian-test-models" $ \dir -> do
        result <- listModels dir ""
        result `shouldBe` []

    it "lists only .gguf files, ignoring other extensions" $
      withSystemTempDirectory "guardian-test-models" $ \dir -> do
        writeFile (dir </> "model.gguf")  "fake"
        writeFile (dir </> "readme.txt")  "docs"
        writeFile (dir </> "weights.bin") "data"
        result <- listModels dir ""
        map miName result `shouldBe` ["model.gguf"]

    it "lists multiple .gguf files in sorted order" $
      withSystemTempDirectory "guardian-test-models" $ \dir -> do
        writeFile (dir </> "zeta.gguf")  "fake"
        writeFile (dir </> "alpha.gguf") "fake"
        writeFile (dir </> "beta.gguf")  "fake"
        result <- listModels dir ""
        map miName result `shouldBe` ["alpha.gguf", "beta.gguf", "zeta.gguf"]

    it "marks the active model path with miIsActive = True" $
      withSystemTempDirectory "guardian-test-models" $ \dir -> do
        let name     = "active-model.gguf"
            fullPath = dir </> name
        writeFile fullPath "fake"
        result <- listModels dir fullPath
        case result of
          [mi] -> miIsActive mi `shouldBe` True
          _    -> expectationFailure "expected exactly one model"

    it "marks non-active models with miIsActive = False" $
      withSystemTempDirectory "guardian-test-models" $ \dir -> do
        writeFile (dir </> "model-a.gguf") "fake"
        writeFile (dir </> "model-b.gguf") "fake"
        let activePath = dir </> "model-a.gguf"
        result <- listModels dir activePath
        let inactive = filter (not . miIsActive) result
        map miName inactive `shouldBe` ["model-b.gguf"]

    it "reports size as 0 MB for an empty .gguf file" $
      withSystemTempDirectory "guardian-test-models" $ \dir -> do
        writeFile (dir </> "tiny.gguf") ""
        result <- listModels dir ""
        case result of
          [mi] -> miSizeMb mi `shouldBe` 0
          _    -> expectationFailure "expected exactly one model"

    it "sets miPath to the full path (dir </> filename)" $
      withSystemTempDirectory "guardian-test-models" $ \dir -> do
        let name     = "model.gguf"
            expected = dir </> name
        writeFile expected "fake"
        result <- listModels dir ""
        case result of
          [mi] -> miPath mi `shouldBe` expected
          _    -> expectationFailure "expected exactly one model"

    it "no active path: all models have miIsActive = False" $
      withSystemTempDirectory "guardian-test-models" $ \dir -> do
        writeFile (dir </> "model.gguf") "fake"
        result <- listModels dir ""
        all (not . miIsActive) result `shouldBe` True
