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

import           Proxy.LLMJudge   (AgentJudge (..), JudgeConfig (..),
                                   applyJudgePolicy, judgeResultText,
                                   runAgentJudge)
import           Proxy.Sandbox    (SandboxError (..), SandboxHandle (..))
import           Proxy.Tools      (ToolCall (..), ToolResult (..), parseToolCall,
                                   renderToolCallForPrompt, toolNameText,
                                   toolSystemPrompt)
import           Proxy.Types      (FilterResult (..), ModelRequest (..),
                                   ModelResponse (..), Verdict (..))

snakeOptions :: Options
snakeOptions = defaultOptions { fieldLabelModifier = camelTo2 '_' }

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
  | BlockedByJudge  Text   -- Gate 5b: alignment judge blocked an action
  | InferenceError  Text
  | ToolExecError   Text
  deriving (Show, Eq, Generic)

instance ToJSON TerminationReason where
  toJSON FinalResponse         = object ["reason" .= ("final_response"        :: Text)]
  toJSON MaxIterationsReached  = object ["reason" .= ("max_iterations_reached" :: Text)]
  toJSON (BlockedByFilter msg) = object ["reason" .= ("blocked_by_filter"     :: Text), "detail" .= msg]
  toJSON (BlockedByJudge  msg) = object ["reason" .= ("blocked_by_judge"      :: Text), "detail" .= msg]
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
  { agentFinalText     :: Maybe Text
  , agentSteps         :: [AgentStep]
  , agentIterations    :: Int
  , agentTermination   :: TerminationReason
  , agentJudgeVerdicts :: [Text]   -- per-step alignment judge results
  } deriving (Show, Eq, Generic)

instance ToJSON AgentResponse where
  toJSON = genericToJSON snakeOptions

-- ---------------------------------------------------------------------------
-- Agent loop
-- ---------------------------------------------------------------------------

defaultMaxIterations :: Int
defaultMaxIterations = 10

runAgent
  :: (ModelRequest -> FilterResult)
  -> Maybe AgentJudge
  -> SandboxHandle
  -> AgentRequest
  -> IO AgentResponse
runAgent filterFn mJudge sandbox req =
  go 0 (buildInitialContext req) [] []
  where
    maxIter = fromMaybe defaultMaxIterations (agentMaxIterations req)

    go :: Int -> Text -> [AgentStep] -> [Text] -> IO AgentResponse
    go n ctx steps judgeVerdicts
      | n >= maxIter =
          pure AgentResponse
            { agentFinalText     = Nothing
            , agentSteps         = reverse steps
            , agentIterations    = n
            , agentTermination   = MaxIterationsReached
            , agentJudgeVerdicts = reverse judgeVerdicts
            }
      | otherwise = do
          let modelReq = ModelRequest
                { prompt           = ctx
                , model            = agentModel req
                , maxTokens        = agentMaxTokens req
                , temperature      = agentTemperature req
                , includeReasoning = Nothing
                , sessionId        = Nothing
                }
          let fr = filterFn modelReq
          case frVerdict fr of
            Block ->
              pure AgentResponse
                { agentFinalText     = Nothing
                , agentSteps         = reverse steps
                , agentIterations    = n
                , agentTermination   = BlockedByFilter (filterExplanation fr)
                , agentJudgeVerdicts = reverse judgeVerdicts
                }
            _ -> do
              inferResult <- sandboxComplete sandbox modelReq
              case inferResult of
                Left err ->
                  pure AgentResponse
                    { agentFinalText     = Nothing
                    , agentSteps         = reverse steps
                    , agentIterations    = n
                    , agentTermination   = InferenceError (sandboxErrText err)
                    , agentJudgeVerdicts = reverse judgeVerdicts
                    }
                Right (ModelResponse genText _ _) ->
                  let steps' = StepGeneration genText : steps
                  in case parseToolCall genText of
                    Nothing ->
                      pure AgentResponse
                        { agentFinalText     = Just genText
                        , agentSteps         = reverse steps'
                        , agentIterations    = n + 1
                        , agentTermination   = FinalResponse
                        , agentJudgeVerdicts = reverse judgeVerdicts
                        }
                    Just tc -> do
                      -- Filter check on tool call arguments
                      let tcText = toolNameText (tcName tc)
                                    <> " " <> T.pack (show (tcArgs tc))
                          tcFr   = filterFn modelReq { prompt = tcText }
                      case frVerdict tcFr of
                        Block ->
                          pure AgentResponse
                            { agentFinalText     = Nothing
                            , agentSteps         = reverse (StepToolCall tc : steps')
                            , agentIterations    = n + 1
                            , agentTermination   = BlockedByFilter (filterExplanation tcFr)
                            , agentJudgeVerdicts = reverse judgeVerdicts
                            }
                        _ -> do
                          -- Gate 5b: LLM judge — is this action aligned with the user's goal?
                          (judgeVerdict, judgeVerdicts') <- runJudgeStep mJudge req ctx tc judgeVerdicts
                          case judgeVerdict of
                            Block ->
                              pure AgentResponse
                                { agentFinalText     = Nothing
                                , agentSteps         = reverse (StepToolCall tc : steps')
                                , agentIterations    = n + 1
                                , agentTermination   = BlockedByJudge (head judgeVerdicts')
                                , agentJudgeVerdicts = reverse judgeVerdicts'
                                }
                            _ -> do
                              toolRes <- sandboxExecuteTool sandbox tc
                              case toolRes of
                                Left err ->
                                  pure AgentResponse
                                    { agentFinalText     = Nothing
                                    , agentSteps         = reverse (StepToolCall tc : steps')
                                    , agentIterations    = n + 1
                                    , agentTermination   = ToolExecError (sandboxErrText err)
                                    , agentJudgeVerdicts = reverse judgeVerdicts'
                                    }
                                Right tr ->
                                  let steps'' = StepToolResult tr : StepToolCall tc : steps'
                                      newCtx  = ctx
                                        <> "\nASSISTANT: " <> genText
                                        <> "\n" <> renderToolCallForPrompt tc tr
                                        <> "\nUSER: Continue."
                                  in go (n + 1) newCtx steps'' judgeVerdicts'

-- | Run Gate 5b for a single tool call step.
-- Returns the verdict and updated accumulator.
-- No-ops (Pass, unchanged list) when no judge is configured.
runJudgeStep
  :: Maybe AgentJudge
  -> AgentRequest
  -> Text          -- current context
  -> ToolCall      -- proposed tool call
  -> [Text]        -- accumulated verdicts so far (reversed)
  -> IO (Verdict, [Text])
runJudgeStep Nothing _ _ _ vs = pure (Pass, vs)
runJudgeStep (Just (AgentJudge mgr url jc)) req ctx tc vs = do
  let actionTrace = ctx
        <> "\nACTION: " <> toolNameText (tcName tc)
        <> "\nARGUMENTS: " <> T.pack (show (tcArgs tc))
  jr <- runAgentJudge mgr url (agentPrompt req) actionTrace
  let v = applyJudgePolicy (jcMode jc) jr
      t = judgeResultText (jcMode jc) jr
  pure (v, t : vs)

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
