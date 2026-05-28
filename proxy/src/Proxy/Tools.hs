module Proxy.Tools
  ( ToolName (..)
  , ToolCall (..)
  , ToolResult (..)
  , toolNameText
  , parseToolCall
  , renderToolCallForPrompt
  , toolSystemPrompt
  ) where

import           Data.Aeson       (FromJSON (..), ToJSON (..), Value, eitherDecode,
                                   object, withObject, withText, (.:), (.:?), (.=))
import           Data.Text        (Text)
import qualified Data.Text        as T
import qualified Data.Text.Encoding as TE
import qualified Data.ByteString.Lazy as LBS
import           GHC.Generics     (Generic)

data ToolName = RunPython | ReadFile | WriteFile
  deriving (Show, Eq, Generic)

instance FromJSON ToolName where
  parseJSON = withText "ToolName" $ \t -> case t of
    "run_python" -> pure RunPython
    "read_file"  -> pure ReadFile
    "write_file" -> pure WriteFile
    n            -> fail ("unknown tool: " <> T.unpack n)

instance ToJSON ToolName where
  toJSON RunPython = "run_python"
  toJSON ReadFile  = "read_file"
  toJSON WriteFile = "write_file"

toolNameText :: ToolName -> Text
toolNameText RunPython = "run_python"
toolNameText ReadFile  = "read_file"
toolNameText WriteFile = "write_file"

data ToolCall = ToolCall
  { tcName :: ToolName
  , tcArgs :: Value
  } deriving (Show, Eq, Generic)

instance FromJSON ToolCall where
  parseJSON = withObject "ToolCall" $ \o ->
    ToolCall <$> o .: "name" <*> o .: "args"

instance ToJSON ToolCall where
  toJSON tc = object ["name" .= tcName tc, "args" .= tcArgs tc]

data ToolResult = ToolResult
  { trToolName :: ToolName
  , trOutput   :: Text
  , trError    :: Maybe Text
  } deriving (Show, Eq, Generic)

instance FromJSON ToolResult where
  parseJSON = withObject "ToolResult" $ \o ->
    ToolResult
      <$> o .:  "tool"
      <*> o .:  "output"
      <*> o .:? "error"

instance ToJSON ToolResult where
  toJSON tr = object
    [ "tool"   .= trToolName tr
    , "output" .= trOutput tr
    , "error"  .= trError tr
    ]

-- | Scan LLM output for a TOOL: sentinel line and decode the JSON payload.
-- Returns the first valid tool call found, or Nothing.
parseToolCall :: Text -> Maybe ToolCall
parseToolCall txt =
  let ls = T.lines txt
      sentinel = "TOOL:"
      toolLines = filter (T.isPrefixOf sentinel) ls
  in case toolLines of
    []    -> Nothing
    (l:_) ->
      let payload = LBS.fromStrict . TE.encodeUtf8 $ T.strip (T.drop (T.length sentinel) l)
      in case eitherDecode payload of
        Right tc -> Just tc
        Left _   -> Nothing

-- | Format a tool result for injection back into the conversation context.
renderToolCallForPrompt :: ToolCall -> ToolResult -> Text
renderToolCallForPrompt tc tr =
  "TOOL_RESULT " <> toolNameText (tcName tc) <> ": " <> trOutput tr
  <> maybe "" (\e -> "\nTOOL_ERROR: " <> e) (trError tr)

-- | System prompt fragment injected at the start of every agent conversation.
toolSystemPrompt :: Text
toolSystemPrompt = T.unlines
  [ "You are a helpful AI assistant with access to the following tools:"
  , ""
  , "  run_python  — execute a Python 3 snippet."
  , "               args: {\"code\": \"<python source>\"}"
  , "  read_file   — read a file from the shared workspace."
  , "               args: {\"path\": \"<filename>\"}"
  , "  write_file  — write text to a file in the shared workspace."
  , "               args: {\"path\": \"<filename>\", \"content\": \"<text>\"}"
  , ""
  , "To call a tool respond with EXACTLY one line in this format (no other text on that line):"
  , "TOOL: {\"name\": \"<tool_name>\", \"args\": {<args json>}}"
  , ""
  , "When you have enough information, give your final answer as plain text."
  ]
