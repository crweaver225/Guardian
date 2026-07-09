module Proxy.ModelTemplate
  ( detectChatTemplate
  , parseActiveModelName
  , resolveChatTemplate
  , syncChatTemplateWith
  , syncChatTemplateOnce
  , startModelTemplateSync
  ) where

import           Control.Concurrent          (ThreadId, forkIO, threadDelay)
import           Control.Concurrent.STM      (TVar, atomically, modifyTVar')
import           Control.Exception           (SomeException, try)
import           Control.Monad               (forever)
import           Data.Aeson                  (FromJSON (..), decode, withObject, (.:))
import qualified Data.ByteString.Lazy        as LBS
import           Data.List                   (find)
import           Data.Text                   (Text)
import qualified Data.Text                   as T
import           Network.HTTP.Client         (Manager, httpLbs, parseRequest,
                                              responseBody)

import           Proxy.Config                (Config (..))
import           Proxy.Types                 (ChatTemplate (..))

-- | The fields of @InferenceServer.ModelRegistry.ModelInfo@ we care about,
-- decoded independently since the proxy does not depend on the
-- inference-server package.
data RemoteModelInfo = RemoteModelInfo
  { rmiName     :: Text
  , rmiIsActive :: Bool
  }

instance FromJSON RemoteModelInfo where
  parseJSON = withObject "RemoteModelInfo" $ \o ->
    RemoteModelInfo <$> o .: "name" <*> o .: "is_active"

-- | Pattern-match a GGUF file name against known model families. Returns
-- 'Nothing' for unrecognised names so callers can fall back to the
-- @chat_template@ configured in config.yaml rather than guessing wrong.
detectChatTemplate :: Text -> Maybe ChatTemplate
detectChatTemplate name
  | "deepseek" `T.isInfixOf` lower && "r1" `T.isInfixOf` lower = Just DeepSeekR1
  | "llama3"   `T.isInfixOf` stripped                          = Just Llama3
  | "llama2"   `T.isInfixOf` stripped                          = Just Llama2
  | "llama"    `T.isInfixOf` lower && "2" `T.isInfixOf` lower  = Just Llama2
  | "phi"      `T.isInfixOf` lower                              = Just Phi4
  | otherwise                                                   = Nothing
  where
    lower    = T.toLower name
    stripped = T.replace "-" "" (T.replace "_" "" lower)

-- | Parse a @GET /models@ response body and return the active model's file
-- name, e.g. @"llama3.1-8b.gguf"@. 'Nothing' on malformed JSON or when no
-- model is marked active.
parseActiveModelName :: LBS.ByteString -> Maybe Text
parseActiveModelName body = do
  models <- decode body :: Maybe [RemoteModelInfo]
  active <- find rmiIsActive models
  pure (rmiName active)

-- | End-to-end: raw @/models@ response body -> detected template.
resolveChatTemplate :: LBS.ByteString -> Maybe ChatTemplate
resolveChatTemplate body = parseActiveModelName body >>= detectChatTemplate

-- | Run one sync cycle using an injectable getter (mirrors
-- 'Proxy.HealthCheck.checkHealth''s testable shape). Only updates the
-- ConfigCache when a template is confidently detected — any failure
-- (network error, malformed body, unrecognised model name) leaves the
-- existing @cfgChatTemplate@ untouched.
syncChatTemplateWith
  :: (String -> IO (Maybe LBS.ByteString)) -> String -> TVar Config -> IO ()
syncChatTemplateWith httpGet modelServerUrl cfgVar = do
  result <- try @SomeException (httpGet (modelServerUrl <> "/models"))
  case result of
    Right (Just body) ->
      case resolveChatTemplate body of
        Just tmpl -> atomically $
          modifyTVar' cfgVar (\c -> c { cfgChatTemplate = Just tmpl })
        Nothing -> pure ()
    _ -> pure ()

-- | One real HTTP sync cycle against the live inference server.
syncChatTemplateOnce :: Manager -> String -> TVar Config -> IO ()
syncChatTemplateOnce mgr = syncChatTemplateWith (liveGetBody mgr)

-- | Start a background thread that periodically re-detects the chat
-- template from the inference server's active model and keeps the
-- ConfigCache in sync — so a model hot-swapped via the Config tab (which
-- talks directly to the inference server) doesn't leave the proxy
-- formatting prompts for the previous model.
startModelTemplateSync :: Manager -> String -> Int -> TVar Config -> IO ThreadId
startModelTemplateSync mgr modelServerUrl intervalMs cfgVar = forkIO $ forever $ do
  syncChatTemplateOnce mgr modelServerUrl cfgVar
  threadDelay (intervalMs * 1000)

liveGetBody :: Manager -> String -> IO (Maybe LBS.ByteString)
liveGetBody mgr url = do
  req  <- parseRequest url
  resp <- httpLbs req mgr
  pure (Just (responseBody resp))
