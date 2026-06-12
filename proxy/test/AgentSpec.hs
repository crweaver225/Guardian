module AgentSpec (spec) where

import           Data.IORef    (modifyIORef', newIORef, readIORef)
import           Data.Text     (Text)
import qualified Data.Text     as T
import           Test.Hspec

import           Proxy.Agent
import           Proxy.Sandbox (SandboxError (..), SandboxHandle (..), mockSandbox)
import           Proxy.Tools   (ToolName (..), ToolResult (..))
import           Proxy.Types   (FilterResult (..), ModelRequest (..),
                                ModelResponse (..), Verdict (..))

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

passFilter :: ModelRequest -> FilterResult
passFilter _ = FilterResult Pass Nothing Nothing

blockFilter :: ModelRequest -> FilterResult
blockFilter _ = FilterResult Block (Just "test-rule") (Just "blocked in test")

staticSandbox :: Text -> SandboxHandle
staticSandbox txt = mockSandbox
  (\_ -> pure (Right (ModelResponse txt Nothing Nothing)))
  (\_ -> pure (Left  (SandboxRejected "no tools in static sandbox")))

-- First call returns a tool call, second returns a final response.
toolThenDoneSandbox :: IO SandboxHandle
toolThenDoneSandbox = do
  counter <- newIORef (0 :: Int)
  pure $ mockSandbox
    (\_ -> do
      n <- readIORef counter
      modifyIORef' counter (+1)
      if n == 0
        then pure $ Right $ ModelResponse
               "I'll calculate.\nTOOL: {\"name\": \"run_python\", \"args\": {\"code\": \"print(2+2)\"}}" Nothing Nothing
        else pure $ Right $ ModelResponse "The answer is 4." Nothing Nothing)
    (\_ -> pure $ Right $ ToolResult RunPython "4\n" Nothing)

-- Always returns a tool call — drives the iteration cap.
loopingSandbox :: SandboxHandle
loopingSandbox = mockSandbox
  (\_ -> pure $ Right $ ModelResponse
     "TOOL: {\"name\": \"run_python\", \"args\": {\"code\": \"print(1)\"}}" Nothing Nothing)
  (\_ -> pure $ Right $ ToolResult RunPython "1\n" Nothing)

baseRequest :: AgentRequest
baseRequest = AgentRequest
  { agentPrompt        = "What is 2+2?"
  , agentModel         = Nothing
  , agentMaxTokens     = Nothing
  , agentTemperature   = Nothing
  , agentMaxIterations = Nothing
  }

-- ---------------------------------------------------------------------------
-- Specs
-- ---------------------------------------------------------------------------

spec :: Spec
spec = do
  describe "runAgent — termination" $ do
    it "terminates with FinalResponse when LLM gives a plain-text reply" $ do
      let sb = staticSandbox "The answer is 4."
      resp <- runAgent passFilter Nothing sb baseRequest
      agentTermination resp `shouldBe` FinalResponse
      agentFinalText   resp `shouldBe` Just "The answer is 4."
      agentIterations  resp `shouldBe` 1

    it "enforces a custom iteration cap" $ do
      resp <- runAgent passFilter Nothing loopingSandbox
                baseRequest { agentMaxIterations = Just 3 }
      agentTermination resp `shouldBe` MaxIterationsReached
      agentFinalText   resp `shouldBe` Nothing
      agentIterations  resp `shouldBe` 3

    it "defaults to 10 iterations when agentMaxIterations is Nothing" $ do
      resp <- runAgent passFilter Nothing loopingSandbox baseRequest
      agentIterations  resp `shouldBe` 10
      agentTermination resp `shouldBe` MaxIterationsReached

    it "terminates with BlockedByFilter when filter blocks the initial context" $ do
      let sb = staticSandbox "should not be reached"
      resp <- runAgent blockFilter Nothing sb baseRequest
      case agentTermination resp of
        BlockedByFilter _ -> pure ()
        other -> expectationFailure $ "expected BlockedByFilter, got: " <> show other
      agentFinalText resp `shouldBe` Nothing

    it "terminates with InferenceError when sandbox is unreachable" $ do
      let sb = mockSandbox
            (\_ -> pure (Left (SandboxUnreachable "connection refused")))
            (\_ -> pure (Left (SandboxRejected "n/a")))
      resp <- runAgent passFilter Nothing sb baseRequest
      case agentTermination resp of
        InferenceError _ -> pure ()
        other -> expectationFailure $ "expected InferenceError, got: " <> show other

  describe "runAgent — steps" $ do
    it "records one StepGeneration for a single-turn plain response" $ do
      let sb = staticSandbox "Hello!"
      resp <- runAgent passFilter Nothing sb baseRequest
      length (agentSteps resp) `shouldBe` 1

    it "records generation + tool call + tool result + generation for one tool use" $ do
      sb <- toolThenDoneSandbox
      resp <- runAgent passFilter Nothing sb baseRequest
      agentTermination resp `shouldBe` FinalResponse
      length (agentSteps resp) `shouldBe` 4

  describe "runAgent — per-iteration safety hooks" $ do
    it "blocks execution when tool call arguments match a filter rule" $ do
      let blockOnPython req =
            if T.isInfixOf "run_python" (prompt req)
              then FilterResult Block (Just "tool-rule") (Just "blocked tool arg")
              else FilterResult Pass Nothing Nothing
      sb <- toolThenDoneSandbox
      resp <- runAgent blockOnPython Nothing sb baseRequest
      case agentTermination resp of
        BlockedByFilter _ -> pure ()
        other -> expectationFailure $ "expected BlockedByFilter, got: " <> show other
