module Main where

import           Data.Maybe             (fromMaybe)
import           Network.Wai.Handler.Warp (run)
import           System.Environment     (lookupEnv)
import           Text.Read              (readMaybe)

import           ToolExecutor.Server    (makeApp)

main :: IO ()
main = do
  port      <- fromMaybe 8002 . (>>= readMaybe) <$> lookupEnv "TOOL_EXECUTOR_PORT"
  workspace <- fromMaybe "/workspace"            <$> lookupEnv "WORKSPACE_DIR"
  putStrLn $ "Guardian Tool Executor listening on :" <> show port
  putStrLn $ "  → workspace : " <> workspace
  run port (makeApp workspace)
