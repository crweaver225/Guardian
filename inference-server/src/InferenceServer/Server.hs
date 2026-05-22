module InferenceServer.Server
  ( InferenceAPI
  , makeApp
  ) where

import           Control.Exception          (SomeException, try)
import           Control.Monad.IO.Class     (liftIO)
import qualified Data.ByteString.Lazy.Char8 as LBS
import           Data.Maybe                 (fromMaybe)
import           Data.Text                  (Text)
import           Servant

import           InferenceServer.Model      (Model, complete)
import           InferenceServer.Types      (ModelRequest (..), ModelResponse (..))

type InferenceAPI
  =    "complete" :> ReqBody '[JSON] ModelRequest :> Post '[JSON] ModelResponse
  :<|> "health"   :> Get '[JSON] Text

makeApp :: Model -> Application
makeApp model = serve (Proxy @InferenceAPI) (inferenceServer model)

inferenceServer :: Model -> Server InferenceAPI
inferenceServer model
  =    handleComplete model
  :<|> handleHealth

handleHealth :: Handler Text
handleHealth = pure "ok"

handleComplete :: Model -> ModelRequest -> Handler ModelResponse
handleComplete model req = do
  result <- liftIO $ try @SomeException $
    complete
      model
      (prompt req)
      (fromMaybe 256 (maxTokens req))
      (fromMaybe 0.7 (temperature req))
  case result of
    Left ex   -> throwError err500 { errBody = LBS.pack (show ex) }
    Right txt -> pure (ModelResponse txt)
