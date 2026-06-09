module PromptGuard.Server
  ( PromptGuardAPI
  , makeApp
  ) where

import Control.Exception           (SomeException, try)
import Control.Monad.IO.Class      (liftIO)
import Data.Aeson                  (FromJSON (..), ToJSON (..), object, withObject,
                                    (.:), (.=))
import qualified Data.ByteString.Lazy.Char8 as LBS
import Data.Text                   (Text)
import Servant

import PromptGuard.Config (Config (..))
import PromptGuard.Model  (OnnxModel, classify)

-- ---------------------------------------------------------------------------
-- Request / response types
-- ---------------------------------------------------------------------------

newtype ClassifyRequest = ClassifyRequest { classifyText :: Text }

instance FromJSON ClassifyRequest where
  parseJSON = withObject "ClassifyRequest" $ \o ->
    ClassifyRequest <$> o .: "text"

data ClassifyResponse = ClassifyResponse
  { crBenign    :: Double
  , crMalicious :: Double
  , crVerdict   :: Text
  }

instance ToJSON ClassifyResponse where
  toJSON r = object
    [ "benign"    .= crBenign r
    , "malicious" .= crMalicious r
    , "verdict"   .= crVerdict r
    ]

-- ---------------------------------------------------------------------------
-- Servant API
-- ---------------------------------------------------------------------------

type PromptGuardAPI
  =    "classify" :> ReqBody '[JSON] ClassifyRequest :> Post '[JSON] ClassifyResponse
  :<|> "health"   :> Get '[JSON] Text

makeApp :: Config -> Maybe OnnxModel -> IO Application
makeApp cfg mModel =
  pure $ serve (Proxy @PromptGuardAPI) (server cfg mModel)

server :: Config -> Maybe OnnxModel -> Server PromptGuardAPI
server cfg mModel
  =    handleClassify cfg mModel
  :<|> handleHealth

handleHealth :: Handler Text
handleHealth = pure "ok"

handleClassify :: Config -> Maybe OnnxModel -> ClassifyRequest -> Handler ClassifyResponse
handleClassify _ Nothing _ =
  throwError err503 { errBody = "PromptGuard model not loaded" }
handleClassify cfg (Just m) req = do
  result <- liftIO $ try @SomeException $ classify m (classifyText req)
  case result of
    Left ex -> throwError err500 { errBody = LBS.pack ("Classify error: " <> show ex) }
    Right (benign, malicious) -> do
      let verdict
            | malicious > cfgThreshold cfg = "malicious"
            | otherwise                    = "benign"
      pure ClassifyResponse
        { crBenign    = benign
        , crMalicious = malicious
        , crVerdict   = verdict
        }
