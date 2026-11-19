-- | Microsoft Phi-3 / Phi-3.5 Instruct.
--
-- @
-- \<s>\<|system|>
-- {system}\<|end|>
-- \<|user|>
-- {user}\<|end|>
-- \<|assistant|>
-- @
--
-- The model ends its turn with @\<|end|>@. Some GGUF conversions don't mark
-- @\<|end|>@ as end-of-generation, so it and the next-turn markers are stop
-- strings.
--
-- Phi-4 uses a different, ChatML-style layout
-- (see "InferenceServer.Prompt.ChatML").
module InferenceServer.Prompt.Phi3 (phi3) where

import qualified Data.Text              as T

import           InferenceServer.Prompt

phi3 :: PromptFormat
phi3 = PromptFormat
  { pfId          = "phi3"
  , pfDescription = "Microsoft Phi-3 (<|user|> … <|end|>)"
  , pfRender      = render
  , pfStops       = ["<|end|>", "<|user|>", "<|assistant|>", "<|endoftext|>"]
  , pfReasoning   = Nothing
  }

render :: RenderContext -> [Message] -> T.Text
render ctx msgs = rcBos ctx <> T.concat (map turn msgs) <> "<|assistant|>\n"
  where
    turn m = "<|" <> roleText (msgRole m) <> "|>\n" <> msgContent m <> "<|end|>\n"
