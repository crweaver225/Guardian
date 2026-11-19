-- | Meta Llama 2 Chat.
--
-- @
-- \<s>[INST] \<\<SYS>>
-- {system}
-- \<\</SYS>>
--
-- {user 1} [/INST] {assistant 1} \</s>\<s>[INST] {user 2} [/INST]
-- @
--
-- The system prompt is folded into the first user turn. Each completed
-- exchange is closed with @\</s>@ and the next one opens with a fresh BOS.
-- The model ends its turn with @\</s>@ (EOS); @[INST]@ is a stop string in
-- case it starts writing the next user turn as text.
--
-- Not to be confused with community fine-tunes of the Llama 2 base model
-- that use a different layout (see "InferenceServer.Prompt.HumanResponse").
module InferenceServer.Prompt.Llama2 (llama2) where

import qualified Data.Text              as T

import           InferenceServer.Prompt

llama2 :: PromptFormat
llama2 = PromptFormat
  { pfId          = "llama2"
  , pfDescription = "Meta Llama 2 Chat ([INST] … [/INST])"
  , pfRender      = render
  , pfStops       = ["[INST]"]
  , pfReasoning   = Nothing
  }

render :: RenderContext -> [Message] -> T.Text
render ctx msgs = go sysBlock rest
  where
    (sysBlock, rest) = case msgs of
      (m : ms) | msgRole m == System ->
        ("<<SYS>>\n" <> T.strip (msgContent m) <> "\n<</SYS>>\n\n", ms)
      ms -> ("", ms)

    go _ [] = ""
    go sys (m : ms) = case msgRole m of
      User ->
        rcBos ctx <> "[INST] " <> sys <> T.strip (msgContent m) <> " [/INST]"
          <> reply ms
      _ -> go sys ms   -- stray system/assistant messages are skipped

    reply (m : ms) | msgRole m == Assistant =
      " " <> T.strip (msgContent m) <> " </s>" <> go "" ms
    reply ms = go "" ms
