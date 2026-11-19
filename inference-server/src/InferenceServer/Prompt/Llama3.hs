-- | Meta Llama 3 / 3.1 / 3.2 / 3.3 Instruct.
--
-- @
-- \<|begin_of_text|>\<|start_header_id|>system\<|end_header_id|>
--
-- {system}\<|eot_id|>\<|start_header_id|>user\<|end_header_id|>
--
-- {user}\<|eot_id|>\<|start_header_id|>assistant\<|end_header_id|>
--
-- @
--
-- Message content is trimmed, as the official template does. The model ends
-- its turn with @\<|eot_id|>@ (an end-of-generation token); the header marker
-- is a stop string in case it starts a new turn anyway.
--
-- The 3.1+ templates also insert a default system prompt with a knowledge
-- cutoff date and tool instructions; that is left out here because it only
-- matters for built-in tool calling.
module InferenceServer.Prompt.Llama3 (llama3) where

import qualified Data.Text              as T

import           InferenceServer.Prompt

llama3 :: PromptFormat
llama3 = PromptFormat
  { pfId          = "llama3"
  , pfDescription = "Meta Llama 3.x Instruct (<|start_header_id|> … <|eot_id|>)"
  , pfRender      = render
  , pfStops       = ["<|eot_id|>", "<|start_header_id|>"]
  , pfReasoning   = Nothing
  }

render :: RenderContext -> [Message] -> T.Text
render ctx msgs =
  rcBos ctx <> T.concat (map turn msgs) <> header "assistant"
  where
    header r = "<|start_header_id|>" <> r <> "<|end_header_id|>\n\n"
    turn m   = header (roleText (msgRole m)) <> T.strip (msgContent m) <> "<|eot_id|>"
