-- | Client for the inference server's message-based endpoints.
--
-- The proxy sends conversations as role/content messages and never builds
-- model-specific prompt text itself: the inference server knows which model
-- is loaded and applies that model's prompt format, stop sequences and
-- reasoning parsing (see @InferenceServer.Prompt@ in the inference server).
--
--   * @POST /chat@        — main model, optional KV-cache session
--   * @POST /chat/stream@ — main model, NDJSON frames labelled
--                           @section: reasoning | answer@
--   * @POST /judge/chat@  — the judge model (or the main model if no
--                           separate judge is loaded)
module Proxy.Inference
  ( InferenceReply (..)
  , chatOnInference
  , judgeChatOnInference
  , chatStreamRequest
  ) where

import           Control.Exception    (SomeException, try)
import           Data.Aeson           (FromJSON (..), eitherDecode, encode, object,
                                       withObject, (.:), (.:?), (.=))
import qualified Data.ByteString.Lazy as LBS
import           Data.Text            (Text)
import           Network.HTTP.Client  (Manager, Request, RequestBody (..), httpLbs,
                                       method, parseRequest, requestBody,
                                       requestHeaders, responseBody, responseStatus)
import           Network.HTTP.Types   (hContentType, statusCode)

import           Proxy.Types          (ChatMessage (..), ChatRole (..))

-- | The model's reply with any reasoning trace already split off.
data InferenceReply = InferenceReply
  { irAnswer    :: Text
  , irReasoning :: Maybe Text
  , irSessionId :: Maybe Text
  } deriving (Show, Eq)

instance FromJSON InferenceReply where
  parseJSON = withObject "InferenceReply" $ \o ->
    InferenceReply <$> o .: "text" <*> o .:? "reasoning" <*> o .:? "session_id"

chatBody :: [ChatMessage] -> Maybe Int -> Maybe Double -> Maybe Text -> LBS.ByteString
chatBody msgs maxTok temp sid = encode $ object $
  [ "messages" .= msgs ]
  <> maybe [] (\v -> ["max_tokens"  .= v]) maxTok
  <> maybe [] (\v -> ["temperature" .= v]) temp
  <> maybe [] (\v -> ["session_id"  .= v]) sid

jsonPost :: String -> LBS.ByteString -> IO Request
jsonPost url body = do
  initReq <- parseRequest url
  pure initReq
    { method         = "POST"
    , requestBody    = RequestBodyLBS body
    , requestHeaders = [(hContentType, "application/json")]
    }

postReply :: Manager -> String -> LBS.ByteString -> IO (Either String InferenceReply)
postReply mgr url body = do
  result <- try @SomeException $ do
    req <- jsonPost url body
    httpLbs req mgr
  pure $ case result of
    Left ex -> Left ("Connection error: " <> show ex)
    Right resp
      | statusCode (responseStatus resp) >= 300 ->
          Left ("Inference server returned " <> show (statusCode (responseStatus resp))
                <> ": " <> show (LBS.take 500 (responseBody resp)))
      | otherwise ->
          either (Left . ("JSON decode error: " <>)) Right (eitherDecode (responseBody resp))

-- | Continue a conversation on the main model.
chatOnInference
  :: Manager -> String -> [ChatMessage] -> Maybe Int -> Maybe Double -> Maybe Text
  -> IO (Either String InferenceReply)
chatOnInference mgr baseUrl msgs maxTok temp sid =
  postReply mgr (baseUrl <> "/chat") (chatBody msgs maxTok temp sid)

-- | Ask the judge model a single question (sent as one user message).
judgeChatOnInference :: Manager -> String -> Text -> IO (Either String InferenceReply)
judgeChatOnInference mgr baseUrl question =
  postReply mgr (baseUrl <> "/judge/chat")
    (chatBody [ChatMessage RoleUser question] (Just 300) (Just 0.1) Nothing)

-- | The request that opens a /chat/stream response.
chatStreamRequest :: String -> [ChatMessage] -> Maybe Int -> Maybe Double -> IO Request
chatStreamRequest baseUrl msgs maxTok temp =
  jsonPost (baseUrl <> "/chat/stream") (chatBody msgs maxTok temp Nothing)
