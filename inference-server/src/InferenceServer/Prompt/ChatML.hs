-- | ChatML: Qwen 2/2.5/3, Phi-4, and many other models.
--
-- @
-- \<|im_start|>system
-- {system}\<|im_end|>
-- \<|im_start|>user
-- {user}\<|im_end|>
-- \<|im_start|>assistant
-- @
--
-- No BOS token is written; ChatML models don't use one. The model ends its
-- turn with @\<|im_end|>@.
--
-- 'chatML' @True@ is for models that reason in @\<think>…\</think>@ before
-- answering (e.g. Qwen3 in thinking mode, QwQ); their previous answers are
-- stored without the reasoning.
module InferenceServer.Prompt.ChatML (chatML) where

import qualified Data.Text              as T

import           InferenceServer.Prompt

-- | @thinks@: whether the model writes a @\<think>@ block before answering.
chatML :: Bool -> PromptFormat
chatML thinks = PromptFormat
  { pfId          = if thinks then "chatml-think" else "chatml"
  , pfDescription = "ChatML (<|im_start|> … <|im_end|>)"
                    <> (if thinks then ", reasoning in <think>" else "")
  , pfRender      = render
  , pfStops       = ["<|im_end|>", "<|im_start|>", "<|endoftext|>"]
  , pfReasoning   = if thinks then Just (thinkTags False) else Nothing
  }

render :: RenderContext -> [Message] -> T.Text
render _ msgs = T.concat (map turn msgs) <> "<|im_start|>assistant\n"
  where
    turn m = "<|im_start|>" <> roleText (msgRole m) <> "\n" <> msgContent m <> "<|im_end|>\n"
