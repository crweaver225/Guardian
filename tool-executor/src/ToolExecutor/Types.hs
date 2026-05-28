module ToolExecutor.Types
  ( ExecuteRequest (..)
  , ExecuteResponse (..)
  , ToolName (..)
  ) where

import           Data.Aeson            (FromJSON (..), ToJSON (..), Value, object,
                                        withObject, withText, (.:), (.:?), (.!=), (.=))
import           Data.Text             (Text)
import qualified Data.Text             as T
import           GHC.Generics          (Generic)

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

-- | Incoming request from the proxy.
data ExecuteRequest = ExecuteRequest
  { erTool      :: ToolName
  , erArgs      :: Value   -- arbitrary JSON object; fields vary by tool
  , erTimeoutMs :: Int
  } deriving (Show, Eq, Generic)

instance FromJSON ExecuteRequest where
  parseJSON = withObject "ExecuteRequest" $ \o ->
    ExecuteRequest
      <$> o .:  "tool"
      <*> o .:  "args"
      <*> o .:? "timeout_ms" .!= 5000

-- | Outgoing response to the proxy.
data ExecuteResponse = ExecuteResponse
  { respTool   :: ToolName
  , respOutput :: Text
  , respError  :: Maybe Text
  } deriving (Show, Eq, Generic)

instance ToJSON ExecuteResponse where
  toJSON r = object
    [ "tool"   .= respTool   r
    , "output" .= respOutput r
    , "error"  .= respError  r
    ]
