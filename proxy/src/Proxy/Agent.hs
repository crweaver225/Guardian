module Proxy.Agent
  ( AgentRequest (..)
  , AgentResponse (..)
  , AgentStep (..)
  , TerminationReason (..)
  , runAgent
  ) where

import           Data.Aeson       (FromJSON (..), ToJSON (..), camelTo2,
                                   defaultOptions, genericParseJSON, genericToJSON,
                                   object, (.=))
import           Data.Aeson.Types (Options (..))
import           Data.Maybe       (fromMaybe)
import           Data.Text        (Text)
import qualified Data.Text        as T
import           GHC.Generics     (Generic)

import           Proxy.Sandbox    (SandboxError (..), SandboxHandle (..))
import           Proxy.Tools      (ToolCall (..), ToolResult (..), parseToolCall,
                                   renderToolCallForPrompt, toolNameText,
                                   toolSystemPrompt)
import           Proxy.Types      (FilterResult (..), ModelRequest (..),
                                   ModelResponse (..), Verdict (..))

snakeOptions :: Options
snakeOptions = defaultOptions { fieldLabelModifier = camelTo2 '_' }

-- AgentRequest fields drop the "agent_" prefix so the API reads naturally:
-- agentPrompt → "prompt", agentMaxTokens → "max_tokens", etc.
agentReqOptions :: Options
agentReqOptions = defaultOptions { fieldLabelModifier = drop 6 . camelTo2 '_' }

-- ---------------------------------------------------------------------------
-- Public types
-- ---------------------------------------------------------------------------

data AgentRequest = AgentRequest
  { agentPrompt        :: Text
  , agentModel         :: Maybe Text
  , agentMaxTokens     :: Maybe Int
  , agentTemperature   :: Maybe Double
  , agentMaxIterations :: Maybe Int
  } deriving (Show, Eq, Generic)

instance FromJSON AgentRequest where
  parseJSON = genericParseJSON agentReqOptions
instance ToJSON AgentRequest where
  toJSON    = genericToJSON   agentReqOptions

data TerminationReason
  = FinalResponse
  | MaxIterationsReached
  | BlockedByFilter Text
  | InferenceError  Text
  | ToolExecError   Text
  deriving (Show, Eq, Generic)

instance ToJSON TerminationReason where
  toJSON FinalResponse         = object ["reason" .= ("final_response"        :: Text)]
  toJSON MaxIterationsReached  = object ["reason" .= ("max_iterations_reached" :: Text)]
  toJSON (BlockedByFilter msg) = object ["reason" .= ("blocked_by_filter"     :: Text), "detail" .= msg]
  toJSON (InferenceError  msg) = object ["reason" .= ("inference_error"       :: Text), "detail" .= msg]
  toJSON (ToolExecError   msg) = object ["reason" .= ("tool_exec_error"       :: Text), "detail" .= msg]

data AgentStep
  = StepGeneration Text
  | StepToolCall   ToolCall
  | StepToolResult ToolResult
  deriving (Show, Eq)

instance ToJSON AgentStep where
  toJSON (StepGeneration t)  = object ["type" .= ("generation"  :: Text), "text"   .= t]
  toJSON (StepToolCall   tc) = object ["type" .= ("tool_call"   :: Text), "call"   .= tc]
  toJSON (StepToolResult tr) = object ["type" .= ("tool_result" :: Text), "result" .= tr]

data AgentResponse = AgentResponse
  { agentFinalText   :: Maybe Text
  , agentSteps       :: [AgentStep]
  , agentIterations  :: Int
  , agentTermination :: TerminationReason
  } deriving (Show, Eq, Generic)

instance ToJSON AgentResponse where
  toJSON = genericToJSON snakeOptions

-- ---------------------------------------------------------------------------
-- Agent loop
-- ---------------------------------------------------------------------------

defaultMaxIterations :: Int
defaultMaxIterations = 10

-- | Run the agent loop.
--
-- filterFn — the combined filter (regex + classifier) injected from Server
-- to avoid a circular import between Agent ↔ Config/Classifier.
runAgent
  :: (ModelRequest -> FilterResult)
  -> SandboxHandle
  -> AgentRequest
  -> IO AgentResponse
runAgent filterFn sandbox req =
  go 0 (buildInitialContext req) []
  where
    maxIter = fromMaybe defaultMaxIterations (agentMaxIterations req)

    go :: Int -> Text -> [AgentStep] -> IO AgentResponse
    go n ctx steps
      | n >= maxIter =
          pure AgentResponse
            { agentFinalText   = Nothing
            , agentSteps       = reverse steps
            , agentIterations  = n
            , agentTermination = MaxIterationsReached
            }
      | otherwise = do
          let modelReq = ModelRequest
                { prompt           = ctx
                , model            = agentModel req
                , maxTokens        = agentMaxTokens req
                , temperature      = agentTemperature req
                , includeReasoning = Nothing
                }
          -- Safety check on the conversation context before inference
          let fr = filterFn modelReq
          case frVerdict fr of
            Block ->
              pure AgentResponse
                { agentFinalText   = Nothing
                , agentSteps       = reverse steps
                , agentIterations  = n
                , agentTermination = BlockedByFilter (filterExplanation fr)
                }
            _ -> do
              inferResult <- sandboxComplete sandbox modelReq
              case inferResult of
                Left err ->
                  pure AgentResponse
                    { agentFinalText   = Nothing
                    , agentSteps       = reverse steps
                    , agentIterations  = n
                    , agentTermination = InferenceError (sandboxErrText err)
                    }
                Right (ModelResponse genText _) ->
                  let steps' = StepGeneration genText : steps
                  in case parseToolCall genText of
                    -- No tool call: this is the final answer
                    Nothing ->
                      pure AgentResponse
                        { agentFinalText   = Just genText
                        , agentSteps       = reverse steps'
                        , agentIterations  = n + 1
                        , agentTermination = FinalResponse
                        }
                    Just tc -> do
                      -- Safety-check the tool call arguments before executing
                      let tcText = toolNameText (tcName tc)
                                    <> " " <> T.pack (show (tcArgs tc))
                          tcFr   = filterFn modelReq { prompt = tcText }
                      case frVerdict tcFr of
                        Block ->
                          pure AgentResponse
                            { agentFinalText   = Nothing
                            , agentSteps       = reverse (StepToolCall tc : steps')
                            , agentIterations  = n + 1
                            , agentTermination = BlockedByFilter (filterExplanation tcFr)
                            }
                        _ -> do
                          toolRes <- sandboxExecuteTool sandbox tc
                          case toolRes of
                            Left err ->
                              pure AgentResponse
                                { agentFinalText   = Nothing
                                , agentSteps       = reverse (StepToolCall tc : steps')
                                , agentIterations  = n + 1
                                , agentTermination = ToolExecError (sandboxErrText err)
                                }
                            Right tr ->
                              let steps'' = StepToolResult tr : StepToolCall tc : steps'
                                  newCtx  = ctx
                                    <> "\nASSISTANT: " <> genText
                                    <> "\n" <> renderToolCallForPrompt tc tr
                                    <> "\nUSER: Continue."
                              in go (n + 1) newCtx steps''

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

buildInitialContext :: AgentRequest -> Text
buildInitialContext req =
  toolSystemPrompt <> "\nUSER: " <> agentPrompt req

filterExplanation :: FilterResult -> Text
filterExplanation fr =
  case frExplanation fr of
    Just e  -> e
    Nothing -> maybe "blocked" id (frRuleId fr)

sandboxErrText :: SandboxError -> Text
sandboxErrText (SandboxUnreachable t) = t
sandboxErrText (SandboxRejected t)    = t
