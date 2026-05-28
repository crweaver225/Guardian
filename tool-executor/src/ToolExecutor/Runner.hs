module ToolExecutor.Runner
  ( runTool
  ) where

import           Control.Exception      (SomeException, try)
import           Data.Aeson             (Value (..))
import           Data.Aeson.Key         (toText)
import           Data.Aeson.KeyMap      (toList)
import           Data.Text              (Text)
import qualified Data.Text              as T
import qualified Data.Text.IO           as TIO
import           System.Exit            (ExitCode (..))
import           System.Process         (readProcessWithExitCode)
import           System.Timeout         (timeout)

import           ToolExecutor.Types     (ExecuteRequest (..), ExecuteResponse (..),
                                         ToolName (..))

-- | Dispatch a tool request to the appropriate runner.
runTool :: FilePath -> ExecuteRequest -> IO ExecuteResponse
runTool workspaceDir req = case erTool req of
  RunPython -> runPython (erTimeoutMs req) (erArgs req)
  ReadFile  -> readWorkspaceFile workspaceDir (erArgs req)
  WriteFile -> writeWorkspaceFile workspaceDir (erArgs req)

-- ---------------------------------------------------------------------------
-- run_python
-- ---------------------------------------------------------------------------

-- | Execute Python code by piping it to the container via stdin.
-- Avoids temp-file permission issues: the sandbox user can always read stdin.
runPython :: Int -> Value -> IO ExecuteResponse
runPython timeoutMs args = do
  let code = T.unpack (textArg "code" args)
      dockerArgs =
        [ "run", "--rm", "--interactive"
        , "--network", "none"
        , "--memory",  "256m"
        , "--cpus",    "0.5"
        , "--read-only"
        , "--tmpfs",   "/tmp"
        , "guardian-sandbox"
        , "python3", "-"   -- read source from stdin
        ]
  result <- try @SomeException $
    timeout (timeoutMs * 1000) $
      readProcessWithExitCode "docker" dockerArgs code
  pure $ case result of
    Left ex ->
      ExecuteResponse
        { respTool   = RunPython
        , respOutput = ""
        , respError  = Just ("Docker error: " <> T.pack (show ex))
        }
    Right Nothing ->
      ExecuteResponse
        { respTool   = RunPython
        , respOutput = ""
        , respError  = Just "Execution timed out"
        }
    Right (Just (ExitSuccess,   stdout, _))      ->
      ExecuteResponse { respTool = RunPython, respOutput = T.pack stdout, respError = Nothing }
    Right (Just (ExitFailure _, stdout, stderr)) ->
      ExecuteResponse
        { respTool   = RunPython
        , respOutput = T.pack stdout
        , respError  = Just (T.pack stderr)
        }

-- ---------------------------------------------------------------------------
-- read_file
-- ---------------------------------------------------------------------------

readWorkspaceFile :: FilePath -> Value -> IO ExecuteResponse
readWorkspaceFile workspaceDir args = do
  let safePath = workspaceDir <> "/" <> T.unpack (textArg "path" args)
  result <- try @SomeException (TIO.readFile safePath)
  pure $ case result of
    Right contents ->
      ExecuteResponse { respTool = ReadFile, respOutput = contents, respError = Nothing }
    Left err ->
      ExecuteResponse { respTool = ReadFile, respOutput = "", respError = Just (T.pack (show err)) }

-- ---------------------------------------------------------------------------
-- write_file
-- ---------------------------------------------------------------------------

writeWorkspaceFile :: FilePath -> Value -> IO ExecuteResponse
writeWorkspaceFile workspaceDir args = do
  let safePath = workspaceDir <> "/" <> T.unpack (textArg "path" args)
      contents = textArg "content" args
  result <- try @SomeException (TIO.writeFile safePath contents)
  pure $ case result of
    Right _ ->
      ExecuteResponse { respTool = WriteFile, respOutput = "ok", respError = Nothing }
    Left err ->
      ExecuteResponse { respTool = WriteFile, respOutput = "", respError = Just (T.pack (show err)) }

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- | Extract a text field from a JSON object, defaulting to "" if absent.
textArg :: Text -> Value -> Text
textArg key (Object km) =
  case lookup key [(toText k, v) | (k, v) <- toList km] of
    Just (String t) -> t
    _               -> ""
textArg _ _ = ""
