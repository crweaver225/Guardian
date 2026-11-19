-- | @### HUMAN:@ / @### RESPONSE:@ instruction format.
--
-- @
-- \<s>{system}
--
-- ### HUMAN:
-- {user 1}
--
-- ### RESPONSE:
-- {assistant 1}
--
-- ### HUMAN:
-- {user 2}
--
-- ### RESPONSE:
-- @
--
-- Used by georgesung/llama2_7b_chat_uncensored (published by Ollama as
-- @llama2-uncensored@) and other Wizard-Vicuna-style fine-tunes of the Llama 2
-- base model. These were not trained on Meta's @[INST]@ markup, so they must
-- not get the "InferenceServer.Prompt.Llama2" format. GGUF files for them
-- usually carry no @tokenizer.chat_template@.
--
-- The model has no dedicated end-of-turn token, so the section headers are
-- the stop strings.
module InferenceServer.Prompt.HumanResponse (humanResponse) where

import qualified Data.Text              as T

import           InferenceServer.Prompt

humanResponse :: PromptFormat
humanResponse = PromptFormat
  { pfId          = "human-response"
  , pfDescription = "### HUMAN: / ### RESPONSE: (Wizard-Vicuna style fine-tunes)"
  , pfRender      = render
  , pfStops       = ["### HUMAN:", "### RESPONSE:"]
  , pfReasoning   = Nothing
  }

render :: RenderContext -> [Message] -> T.Text
render ctx msgs = rcBos ctx <> T.concat (map turn msgs) <> "### RESPONSE:\n"
  where
    turn m = case msgRole m of
      System    -> T.strip (msgContent m) <> "\n\n"
      User      -> "### HUMAN:\n" <> T.strip (msgContent m) <> "\n\n"
      Assistant -> "### RESPONSE:\n" <> T.strip (msgContent m) <> "\n\n"
