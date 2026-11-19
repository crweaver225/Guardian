-- | Fallback for models whose format couldn't be identified.
--
-- @
-- \<BOS>{system}
--
-- User: {user}
-- Assistant:
-- @
--
-- A plain transcript most base and instruction models can follow, with the
-- speaker labels as stop strings. It is a last resort: add the model to
-- @models/formats.conf@ with its real format instead.
module InferenceServer.Prompt.Plain (plain) where

import qualified Data.Text              as T

import           InferenceServer.Prompt

plain :: PromptFormat
plain = PromptFormat
  { pfId          = "plain"
  , pfDescription = "Plain transcript (User: / Assistant:) — fallback"
  , pfRender      = render
  , pfStops       = ["\nUser:", "\nAssistant:"]
  , pfReasoning   = Nothing
  }

render :: RenderContext -> [Message] -> T.Text
render ctx msgs = rcBos ctx <> T.concat (map turn msgs) <> "Assistant:"
  where
    turn m = case msgRole m of
      System    -> T.strip (msgContent m) <> "\n\n"
      User      -> "User: " <> T.strip (msgContent m) <> "\n"
      Assistant -> "Assistant: " <> T.strip (msgContent m) <> "\n"
