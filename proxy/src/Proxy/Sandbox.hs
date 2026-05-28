module Proxy.Sandbox
  ( SandboxHandle (..)
  , SandboxError (..)
  , mkSandbox
  , mockSandbox
  ) where

import           Control.Exception           (SomeException, try)
import           Data.Aeson                  (eitherDecode, encode, object, (.=))
import           Data.Text                   (Text)
import qualified Data.Text                   as T
import           Network.HTTP.Client         (Manager, RequestBody (..),
                                              httpLbs, method, parseRequest,
                                              requestBody, requestHeaders,
                                              responseBody)
import           Network.HTTP.Types          (hContentType)

import           Proxy.Tools                 (ToolCall (..), ToolResult (..))
import           Proxy.Types                 (ModelRequest (..), ModelResponse (..))

data SandboxError
  = SandboxUnreachable Text
  | SandboxRejected Text
  deriving (Show, Eq)

-- | The interface the proxy uses to talk to anything sandboxed.
-- Production implementation forwards to inference-server and tool-executor.
-- Test implementation accepts injected pure functions.
data SandboxHandle = SandboxHandle
  { sandboxComplete    :: ModelRequest -> IO (Either SandboxError ModelResponse)
  , sandboxExecuteTool :: ToolCall     -> IO (Either SandboxError ToolResult)
  }

-- | Build a production SandboxHandle from service URLs.
mkSandbox :: Manager -> String -> String -> SandboxHandle
mkSandbox mgr inferenceUrl toolUrl = SandboxHandle
  { sandboxComplete    = callInference mgr inferenceUrl
  , sandboxExecuteTool = callToolExecutor mgr toolUrl
  }

-- | Build a mock SandboxHandle for tests.
mockSandbox
  :: (ModelRequest -> IO (Either SandboxError ModelResponse))
  -> (ToolCall     -> IO (Either SandboxError ToolResult))
  -> SandboxHandle
mockSandbox = SandboxHandle

-- ---------------------------------------------------------------------------
-- Internal HTTP helpers
-- ---------------------------------------------------------------------------

callInference :: Manager -> String -> ModelRequest -> IO (Either SandboxError ModelResponse)
callInference mgr baseUrl req = do
  result <- try @SomeException $ do
    initReq <- parseRequest (baseUrl <> "/complete")
    let httpReq = initReq
          { method         = "POST"
          , requestBody    = RequestBodyLBS (encode req)
          , requestHeaders = [(hContentType, "application/json")]
          }
    resp <- httpLbs httpReq mgr
    case eitherDecode (responseBody resp) of
      Left err -> pure $ Left (SandboxRejected (T.pack err))
      Right r  -> pure $ Right r
  case result of
    Left ex    -> pure $ Left (SandboxUnreachable (T.pack (show ex)))
    Right r    -> pure r

callToolExecutor :: Manager -> String -> ToolCall -> IO (Either SandboxError ToolResult)
callToolExecutor mgr baseUrl tc = do
  let body = encode $ object
        [ "tool"        .= tcName tc
        , "args"        .= tcArgs tc
        , "timeout_ms"  .= (5000 :: Int)
        ]
  result <- try @SomeException $ do
    initReq <- parseRequest (baseUrl <> "/execute")
    let httpReq = initReq
          { method         = "POST"
          , requestBody    = RequestBodyLBS body
          , requestHeaders = [(hContentType, "application/json")]
          }
    resp <- httpLbs httpReq mgr
    case eitherDecode (responseBody resp) of
      Left err -> pure $ Left (SandboxRejected (T.pack err))
      Right r  -> pure $ Right r
  case result of
    Left ex -> pure $ Left (SandboxUnreachable (T.pack (show ex)))
    Right r -> pure r
