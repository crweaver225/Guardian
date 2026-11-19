{-# LANGUAGE LambdaCase #-}
-- | The prompting protocol every model family implements.
--
-- A chat model is driven by plain text, but each family was trained on its
-- own way of laying out a conversation: which special tokens open and close
-- a turn, where the system prompt goes, and how the model signals that its
-- reply is over. Getting any of these wrong makes the model continue the
-- conversation on its own, echo the markup back, or never stop.
--
-- A 'PromptFormat' captures one family's answer to four questions:
--
--   1. __Render__ — how to turn a list of 'Message's into the exact prompt
--      text, ending with an open assistant turn for the model to complete.
--      The rendered text includes every special token, BOS included, and is
--      tokenized with @add_special = false@ so nothing is added twice.
--
--   2. __Stop__ — which strings end the model's turn. llama.cpp stops on the
--      vocab's end-of-generation token(s); these strings catch the cases
--      where a model writes the next turn's marker as ordinary text.
--
--   3. __Reason__ — whether the model writes a chain-of-thought block before
--      its answer, how that block is delimited, and whether the prompt
--      already opens it ('rPrimed').
--
--   4. __Parse__ — how raw output splits into the answer and the reasoning
--      trace ('parseOutput', shared by all families via 'pfReasoning').
--
-- Each family lives in its own module under "InferenceServer.Prompt" and
-- documents the layout it reproduces. "InferenceServer.Prompt.Detect" picks
-- the family for a loaded model.
module InferenceServer.Prompt
  ( -- * Conversations
    Role (..)
  , Message (..)
  , roleText
    -- * Formats
  , PromptFormat (..)
  , RenderContext (..)
  , Reasoning (..)
  , thinkTags
  , renderPrompt
    -- * Output
  , Parsed (..)
  , parseOutput
  , stripReasoning
    -- * Streaming
  , Section (..)
  , sectionText
  , StreamSplitter
  , newSplitter
  , feedSplitter
  , flushSplitter
  ) where

import           Data.Aeson (FromJSON (..), ToJSON (..), object, withObject,
                             withText, (.:), (.=))
import           Data.Text  (Text)
import qualified Data.Text  as T

-- ---------------------------------------------------------------------------
-- Conversations
-- ---------------------------------------------------------------------------

data Role = System | User | Assistant
  deriving (Show, Eq)

roleText :: Role -> Text
roleText System    = "system"
roleText User      = "user"
roleText Assistant = "assistant"

instance FromJSON Role where
  parseJSON = withText "Role" $ \case
    "system"    -> pure System
    "user"      -> pure User
    "assistant" -> pure Assistant
    other       -> fail ("unknown role: " <> T.unpack other)

instance ToJSON Role where
  toJSON = toJSON . roleText

data Message = Message
  { msgRole    :: !Role
  , msgContent :: !Text
  } deriving (Show, Eq)

instance FromJSON Message where
  parseJSON = withObject "Message" $ \o ->
    Message <$> o .: "role" <*> o .: "content"

instance ToJSON Message where
  toJSON m = object ["role" .= msgRole m, "content" .= msgContent m]

-- ---------------------------------------------------------------------------
-- Formats
-- ---------------------------------------------------------------------------

-- | Facts about the loaded model that rendering needs but a family can't
-- know in advance.
newtype RenderContext = RenderContext
  { rcBos :: Text  -- ^ the model's BOS token text, or "" if it has none
  } deriving (Show, Eq)

-- | How a reasoning model delimits its chain of thought.
data Reasoning = Reasoning
  { rOpen   :: !Text  -- ^ e.g. @<think>@
  , rClose  :: !Text  -- ^ e.g. @</think>@
  , rPrimed :: !Bool  -- ^ the rendered prompt already ends with 'rOpen', so
                      --   the model's output starts inside the block
  } deriving (Show, Eq)

-- | The @<think>…</think>@ convention used by DeepSeek-R1, Qwen3 and others.
thinkTags :: Bool -> Reasoning
thinkTags primed = Reasoning "<think>" "</think>" primed

data PromptFormat = PromptFormat
  { pfId          :: !Text
    -- ^ stable identifier, used in @formats.conf@ and reported by @/models@
  , pfDescription :: !Text
  , pfRender      :: RenderContext -> [Message] -> Text
    -- ^ the full prompt, ending with an open assistant turn
  , pfStops       :: ![Text]
  , pfReasoning   :: !(Maybe Reasoning)
  }

instance Show PromptFormat where
  show f = "PromptFormat " <> show (pfId f)

-- | Render a conversation. History from reasoning models is stored with its
-- trace removed (see 'stripReasoning'); this is applied here too so a
-- caller that sends a trace back can't confuse the model.
renderPrompt :: PromptFormat -> RenderContext -> [Message] -> Text
renderPrompt fmt ctx msgs = pfRender fmt ctx (map clean msgs)
  where
    clean m
      | msgRole m == Assistant, Just r <- pfReasoning fmt =
          m { msgContent = stripReasoning r (msgContent m) }
      | otherwise = m

-- ---------------------------------------------------------------------------
-- Output
-- ---------------------------------------------------------------------------

data Parsed = Parsed
  { parsedAnswer    :: !Text
  , parsedReasoning :: !(Maybe Text)
  } deriving (Show, Eq)

-- | Split raw model output (stop strings already removed) into answer and
-- reasoning trace.
--
--   * Not a reasoning format: everything is the answer.
--   * @open … close answer@: trace and answer.
--   * @… close answer@ (primed prompt, or the model omitted the opener):
--     trace and answer.
--   * @open …@ with no close, or a primed prompt with no close: generation
--     ran out mid-thought, so it's all trace and the answer is empty.
parseOutput :: PromptFormat -> Text -> Parsed
parseOutput fmt raw = case pfReasoning fmt of
  Nothing -> Parsed (T.strip raw) Nothing
  Just r  ->
    let t       = T.stripStart raw
        opened  = rOpen r `T.isPrefixOf` t
        body    = if opened then T.drop (T.length (rOpen r)) t else t
        (trace, rest) = T.breakOn (rClose r) body
    in if not (T.null rest)
         then Parsed (T.strip (T.drop (T.length (rClose r)) rest)) (nonEmpty trace)
         else if opened || rPrimed r
           then Parsed "" (nonEmpty body)
           else Parsed (T.strip raw) Nothing
  where
    nonEmpty x = let s = T.strip x in if T.null s then Nothing else Just s

-- | Remove a reasoning block from a stored assistant message, keeping only
-- the answer.
stripReasoning :: Reasoning -> Text -> Text
stripReasoning r txt = case T.breakOn (rClose r) txt of
  (_, rest) | not (T.null rest) -> T.strip (T.drop (T.length (rClose r)) rest)
  _                             -> txt

-- ---------------------------------------------------------------------------
-- Streaming
-- ---------------------------------------------------------------------------

data Section = SectionReasoning | SectionAnswer
  deriving (Show, Eq)

sectionText :: Section -> Text
sectionText SectionReasoning = "reasoning"
sectionText SectionAnswer    = "answer"

-- | Incremental form of 'parseOutput' for streamed output: labels each piece
-- as reasoning or answer, removes the reasoning tags, and holds back text
-- that might be the start of a tag split across pieces.
data StreamSplitter = StreamSplitter
  { ssReasoning :: !(Maybe Reasoning)
  , ssState     :: !SplitState
  , ssBuf       :: !Text   -- ^ held back, not yet emitted
  , ssStarted   :: !Bool   -- ^ answer has emitted non-whitespace text
  }

data SplitState = Undecided | InReasoning | InAnswer
  deriving (Eq)

newSplitter :: PromptFormat -> StreamSplitter
newSplitter fmt = StreamSplitter
  { ssReasoning = pfReasoning fmt
  , ssState     = case pfReasoning fmt of
                    Nothing                -> InAnswer
                    Just r | rPrimed r     -> InReasoning
                           | otherwise     -> Undecided
  , ssBuf       = ""
  , ssStarted   = False
  }

-- | Feed one piece; returns the labelled text that can be released now.
feedSplitter :: Text -> StreamSplitter -> (StreamSplitter, [(Section, Text)])
feedSplitter piece s0 = step s0 { ssBuf = ssBuf s0 <> piece }
  where
    step s = case (ssState s, ssReasoning s) of
      (InAnswer, _) ->
        answer s { ssBuf = "" } (ssBuf s)

      (Undecided, Just r) ->
        let t = T.stripStart (ssBuf s)
        in if rOpen r `T.isPrefixOf` t
             then step s { ssState = InReasoning, ssBuf = T.drop (T.length (rOpen r)) t }
             else if t `T.isPrefixOf` rOpen r
               then (s, [])                                    -- could still be the tag
               else step s { ssState = InAnswer }

      (InReasoning, Just r) ->
        case T.breakOn (rClose r) (ssBuf s) of
          (before, rest)
            | not (T.null rest) ->
                let (s', out) = step s { ssState = InAnswer
                                       , ssBuf   = T.drop (T.length (rClose r)) rest }
                in (s', reasoning before <> out)
            | otherwise ->
                let keep        = T.length (rClose r) - 1
                    (emit, held) = T.splitAt (max 0 (T.length before - keep)) before
                in (s { ssBuf = held }, reasoning emit)

      (_, Nothing) -> step s { ssState = InAnswer }

    reasoning t = [(SectionReasoning, t) | not (T.null t)]

    -- Drop whitespace between the reasoning block and the first answer text.
    answer s t
      | ssStarted s = (s, [(SectionAnswer, t) | not (T.null t)])
      | otherwise   =
          let t' = T.stripStart t
          in if T.null t' then (s, [])
             else (s { ssStarted = True }, [(SectionAnswer, t')])

-- | Release whatever is still held back at the end of the stream.
flushSplitter :: StreamSplitter -> [(Section, Text)]
flushSplitter s = case ssState s of
  InReasoning -> [(SectionReasoning, ssBuf s) | not (T.null (ssBuf s))]
  _           ->
    let t = if ssStarted s then ssBuf s else T.stripStart (ssBuf s)
    in [(SectionAnswer, t) | not (T.null t)]
