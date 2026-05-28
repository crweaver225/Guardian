module ToolExecutor.Server
  ( ToolExecutorAPI
  , makeApp
  ) where

import           Control.Monad.IO.Class (liftIO)
import           Data.Text              (Text)
import           Servant

import           ToolExecutor.Runner    (runTool)
import           ToolExecutor.Types     (ExecuteRequest (..), ExecuteResponse (..))

type ToolExecutorAPI
  =    "execute" :> ReqBody '[JSON] ExecuteRequest :> Post '[JSON] ExecuteResponse
  :<|> "health"  :> Get  '[JSON] Text

makeApp :: FilePath -> Application
makeApp workspaceDir = serve (Proxy @ToolExecutorAPI) (server workspaceDir)

server :: FilePath -> Server ToolExecutorAPI
server workspaceDir
  =    handleExecute workspaceDir
  :<|> handleHealth

handleHealth :: Handler Text
handleHealth = pure "ok"

handleExecute :: FilePath -> ExecuteRequest -> Handler ExecuteResponse
handleExecute workspaceDir req =
  liftIO $ runTool workspaceDir req
