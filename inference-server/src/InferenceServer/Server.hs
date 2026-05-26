module InferenceServer.Server
  ( InferenceAPI
  , makeApp
  ) where

import           Control.Concurrent         (Chan, forkIO, newChan, readChan, writeChan)
import           Control.Exception          (SomeException, try)
import           Control.Monad              (void)
import           Control.Monad.IO.Class     (liftIO)
import qualified Data.ByteString.Lazy.Char8 as LBS
import           Data.Maybe                 (fromMaybe)
import           Data.Text                  (Text)
import           Servant
import           Servant.Types.SourceT      (SourceT (..), StepT (..))

import           InferenceServer.Model      (Model, complete, completeStream)
import           InferenceServer.Types      (ModelRequest (..), ModelResponse (..), StreamToken (..))

type InferenceAPI
  =    "complete"                    :> ReqBody '[JSON] ModelRequest :> Post   '[JSON] ModelResponse
  :<|> "complete" :> "stream"        :> ReqBody '[JSON] ModelRequest :> StreamPost NewlineFraming JSON (SourceT IO StreamToken)
  :<|> "health"                      :> Get    '[JSON] Text

makeApp :: Model -> Application
makeApp model = serve (Proxy @InferenceAPI) (inferenceServer model)

inferenceServer :: Model -> Server InferenceAPI
inferenceServer model
  =    handleComplete       model
  :<|> handleCompleteStream model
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

-- | Streaming endpoint.  Tokens are delivered as newline-delimited JSON
-- (NDJSON).  The final frame has @done: true@ and an empty @token@.
-- If inference fails (e.g. null model pointer), only the done frame is sent;
-- the response status is still 200 because it is committed before generation.
handleCompleteStream :: Model -> ModelRequest -> Handler (SourceT IO StreamToken)
handleCompleteStream model req = do
  chan <- liftIO newChan
  liftIO $ void $ forkIO $ do
    _ <- try @SomeException $
           completeStream model (prompt req) tokens temp $ \piece ->
             writeChan chan (StreamToken piece False)
    writeChan chan (StreamToken "" True)
  return (chanSource chan)
  where
    tokens = fromMaybe 256 (maxTokens req)
    temp   = fromMaybe 0.7 (temperature req)

-- | Drain a Chan of StreamTokens into a SourceIO, stopping after the done frame.
chanSource :: Chan StreamToken -> SourceT IO StreamToken
chanSource chan = SourceT $ \k -> k (step chan)
  where
    step c = Effect $ do
      t <- readChan c
      if tokenDone t
        then return $ Yield t Stop
        else return $ Yield t (step c)
