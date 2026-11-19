{-# LANGUAGE LambdaCase #-}
-- | Choosing the 'PromptFormat' for a loaded model.
--
-- Sources, in priority order:
--
--   1. __Override__: an entry for the model's file name in @formats.conf@
--      (by default @models/formats.conf@; see 'parseOverrides').
--   2. __Chat template__: the GGUF @tokenizer.chat_template@ metadata, matched
--      against the markers each family's Jinja template contains. This is the
--      model's own statement of its format, so it beats any naming guess.
--   3. __Known model__: GGUF @general.name@ values for models known to ship
--      without a chat template.
--   4. __File name__: substring guesses on the file name. Only used when the
--      file has no chat template; the result is reported so it can be
--      corrected with an override.
--   5. __Fallback__: the "InferenceServer.Prompt.Plain" transcript format.
--
-- 'detectFormat' is pure; the inference server reads the metadata and the
-- override file and reports the chosen format and its source on @/models@.
module InferenceServer.Prompt.Detect
  ( ModelFacts (..)
  , Detection (..)
  , DetectionSource (..)
  , sourceText
  , detectFormat
  , fromChatTemplate
  , allFormats
  , formatById
  , Overrides
  , parseOverrides
  , loadOverrides
  ) where

import           Control.Exception                  (SomeException, try)
import           Data.List                          (find)
import           Data.Map.Strict                    (Map)
import qualified Data.Map.Strict                    as Map
import           Data.Text                          (Text)
import qualified Data.Text                          as T
import qualified Data.Text.IO                       as TIO
import           System.Directory                   (doesFileExist)

import           InferenceServer.Prompt
import           InferenceServer.Prompt.ChatML        (chatML)
import           InferenceServer.Prompt.DeepSeekR1    (deepSeekR1)
import           InferenceServer.Prompt.HumanResponse (humanResponse)
import           InferenceServer.Prompt.Llama2        (llama2)
import           InferenceServer.Prompt.Llama3        (llama3)
import           InferenceServer.Prompt.Phi3          (phi3)
import           InferenceServer.Prompt.Plain         (plain)

-- | What we know about a model file when choosing its format.
data ModelFacts = ModelFacts
  { mfFileName     :: !Text         -- ^ e.g. @llama2-uncensored.gguf@
  , mfName         :: !(Maybe Text) -- ^ GGUF @general.name@
  , mfChatTemplate :: !(Maybe Text) -- ^ GGUF @tokenizer.chat_template@
  } deriving (Show, Eq)

data DetectionSource
  = FromOverride
  | FromChatTemplate
  | FromKnownModel
  | FromFileName
  | Fallback
  deriving (Show, Eq)

sourceText :: DetectionSource -> Text
sourceText = \case
  FromOverride     -> "override"
  FromChatTemplate -> "chat_template"
  FromKnownModel   -> "known_model"
  FromFileName     -> "file_name"
  Fallback         -> "fallback"

data Detection = Detection
  { detFormat :: !PromptFormat
  , detSource :: !DetectionSource
  } deriving (Show)

-- | Every format, for looking up override ids.
allFormats :: [PromptFormat]
allFormats =
  [ llama2, humanResponse, llama3, phi3
  , deepSeekR1 False, deepSeekR1 True
  , chatML False, chatML True
  , plain
  ]

formatById :: Text -> Maybe PromptFormat
formatById i = find ((== i) . pfId) allFormats

detectFormat :: Overrides -> ModelFacts -> Detection
detectFormat overrides facts
  | Just f <- Map.lookup (mfFileName facts) overrides = Detection f FromOverride
  | Just t <- mfChatTemplate facts, Just f <- fromChatTemplate t = Detection f FromChatTemplate
  | Just f <- mfName facts >>= fromKnownName                     = Detection f FromKnownModel
  | Nothing <- mfChatTemplate facts
  , Just f <- fromFileName (mfFileName facts)                    = Detection f FromFileName
  | otherwise                                                    = Detection plain Fallback

-- | Match a Jinja chat template by the markers its family writes. Order
-- matters where families share markers.
fromChatTemplate :: Text -> Maybe PromptFormat
fromChatTemplate t
  | has "<｜Assistant｜>"                    = Just (deepSeekR1 (has "<｜Assistant｜><think>"))
  | has "<|im_start|>"                      = Just (chatML (has "<think>"))
  | has "<|start_header_id|>"               = Just llama3
  -- Phi-3 builds role tags as '<|' + role + '|>', so match the fixed parts.
  | has "<|end|>" && has "<|assistant|>"    = Just phi3
  | has "[INST]" && has "<<SYS>>"           = Just llama2
  | has "### HUMAN:"                        = Just humanResponse
  | otherwise                               = Nothing
  where has m = m `T.isInfixOf` t

-- | Models known to ship without a chat template, by @general.name@.
fromKnownName :: Text -> Maybe PromptFormat
fromKnownName n
  | "georgesung" `T.isInfixOf` lower = Just humanResponse  -- llama2_7b_chat_uncensored
  | otherwise                        = Nothing
  where lower = T.toLower n

-- | Last-resort guesses from the file name.
fromFileName :: Text -> Maybe PromptFormat
fromFileName name
  | has "uncensored"                   = Just humanResponse
  | has "deepseek" && has "r1"         = Just (deepSeekR1 False)
  | has "qwen" || has "phi4"           = Just (chatML False)
  | has "phi"                          = Just phi3
  | has "llama3"                       = Just llama3
  | has "llama2"                       = Just llama2
  | otherwise                          = Nothing
  where
    lower = T.toLower name
    norm  = T.filter (`notElem` ("-_. " :: String)) lower
    has s = s `T.isInfixOf` norm

-- ---------------------------------------------------------------------------
-- formats.conf
-- ---------------------------------------------------------------------------

-- | Model file name → format.
type Overrides = Map Text PromptFormat

-- | Parse @formats.conf@:
--
-- @
-- # model file name = format id
-- llama2-uncensored.gguf = human-response
-- my-qwen3.gguf          = chatml-think
-- @
--
-- Blank lines and @#@ comments are ignored. Returns the overrides that
-- parsed, plus a message for each line that didn't.
parseOverrides :: Text -> (Overrides, [Text])
parseOverrides src = foldr step (Map.empty, []) (zip [1 :: Int ..] (T.lines src))
  where
    step (n, raw) (acc, errs) =
      let line = T.strip (fst (T.breakOn "#" raw))
      in if T.null line then (acc, errs) else
         case T.breakOn "=" line of
           (k, v) | not (T.null v) ->
             let file = T.strip k
                 fid  = T.strip (T.drop 1 v)
             in case formatById fid of
                  Just f | not (T.null file) -> (Map.insert file f acc, errs)
                  _ -> (acc, lineErr n ("unknown format \"" <> fid <> "\" (known: "
                                         <> T.intercalate ", " (map pfId allFormats) <> ")") : errs)
           _ -> (acc, lineErr n "expected \"<model file> = <format id>\"" : errs)
    lineErr n msg = "line " <> T.pack (show n) <> ": " <> msg

-- | Read @formats.conf@ if it exists, printing a warning for each bad line.
loadOverrides :: FilePath -> IO Overrides
loadOverrides path = do
  exists <- doesFileExist path
  if not exists then pure Map.empty else do
    r <- try @SomeException (TIO.readFile path)
    case r of
      Left e -> do
        putStrLn $ "Warning: could not read " <> path <> ": " <> show e
        pure Map.empty
      Right src -> do
        let (ov, errs) = parseOverrides src
        mapM_ (\e -> putStrLn ("Warning: " <> path <> " " <> T.unpack e)) errs
        pure ov
