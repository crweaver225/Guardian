-- | DeepSeek-R1 and its distills (Qwen- and Llama-based, including R1-0528).
--
-- @
-- \<｜begin▁of▁sentence｜>{system}\<｜User｜>{user 1}\<｜Assistant｜>{answer 1}\<｜end▁of▁sentence｜>\<｜User｜>{user 2}\<｜Assistant｜>
-- @
--
-- Note the asymmetry: a user turn is /not/ closed with
-- @\<｜end▁of▁sentence｜>@; the @\<｜Assistant｜>@ marker follows it directly.
-- Only completed assistant turns are closed. System prompts are placed bare
-- after BOS.
--
-- The model reasons inside @\<think>…\</think>@ before answering. The original
-- R1 distills' template opens the block itself ('deepSeekR1' @True@: the
-- prompt ends with @\<think>\\n@); R1-0528 leaves it to the model
-- (@False@). Previous answers are stored without their reasoning.
module InferenceServer.Prompt.DeepSeekR1 (deepSeekR1) where

import qualified Data.Text              as T

import           InferenceServer.Prompt

-- | @primed@: whether the prompt opens the @\<think>@ block for the model.
deepSeekR1 :: Bool -> PromptFormat
deepSeekR1 primed = PromptFormat
  { pfId          = if primed then "deepseek-r1-primed" else "deepseek-r1"
  , pfDescription = "DeepSeek-R1 (<｜User｜> … <｜Assistant｜>), reasoning in <think>"
                    <> (if primed then ", prompt opens <think>" else "")
  , pfRender      = render primed
  , pfStops       = ["<｜User｜>", "<｜end▁of▁sentence｜>"]
  , pfReasoning   = Just (thinkTags primed)
  }

render :: Bool -> RenderContext -> [Message] -> T.Text
render primed ctx msgs =
  rcBos ctx <> system <> T.concat (map turn convo) <> opener
  where
    system = T.intercalate "\n\n" [msgContent m | m <- msgs, msgRole m == System]
    convo  = filter ((/= System) . msgRole) msgs

    turn m = case msgRole m of
      User      -> "<｜User｜>" <> msgContent m <> "<｜Assistant｜>"
      Assistant -> msgContent m <> "<｜end▁of▁sentence｜>"
      System    -> ""

    -- A conversation normally ends on a user turn, which already emitted
    -- <｜Assistant｜>; otherwise open a fresh assistant turn.
    endsOnUser = case reverse convo of
      (m : _) -> msgRole m == User
      []      -> False
    opener = (if endsOnUser then "" else "<｜Assistant｜>")
          <> (if primed then "<think>\n" else "")
