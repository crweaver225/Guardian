{-# LANGUAGE LambdaCase #-}
module Proxy.ChatTemplate
  ( applyChatTemplate
  , formatMessages
  ) where

import           Data.Text   (Text)
import qualified Data.Text   as T

import           Proxy.Types (ChatMessage (..), ChatRole (..), ChatTemplate (..))

-- | Wrap a raw user prompt in the template format expected by the model,
-- ending with the @<think>@ primer so the model's response begins
-- mid-reasoning-trace and always emits @</think>@ before the final answer.
applyChatTemplate :: ChatTemplate -> Text -> Text
applyChatTemplate DeepSeekR1 p =
  "<｜User｜>" <> p <> "<｜end▁of▁sentence｜><｜Assistant｜>\n<think>\n"
applyChatTemplate Llama2 p =
  "<s>[INST] " <> p <> " [/INST]"
applyChatTemplate Llama3 p =
     "<|begin_of_text|><|start_header_id|>user<|end_header_id|>\n\n"
  <> p
  <> "<|eot_id|><|start_header_id|>assistant<|end_header_id|>\n\n<think>\n"
applyChatTemplate Phi4 p =
  "<|user|>\n" <> p <> "<|end|>\n<|assistant|>\n<think>\n"

-- | Format a multi-turn message list into the flat text prompt expected by
-- the model.
--
-- When @reasoning@ is 'True' the assistant primer includes @\<think\>@ so the
-- model begins a chain-of-thought trace (same behaviour as 'applyChatTemplate'
-- / the @\/reason@ endpoint).  When 'False' only the bare assistant turn
-- header is appended so the model answers directly — this is the default for
-- @\/chat@ requests where the caller has not set @include_reasoning: true@.
formatMessages :: ChatTemplate -> Bool -> [ChatMessage] -> Text
formatMessages Llama2 _reasoning msgs =
  go sysBlock chatMsgs
  where
    primer = ""  -- Llama 2 is not a reasoning model; <think> is meaningless to it
    (sysBlock, chatMsgs) = case msgs of
      (s:rest) | chatRole s == RoleSystem ->
        ("<<SYS>>\n" <> chatContent s <> "\n<</SYS>>\n\n", rest)
      rest -> ("", rest)

    go _ [] = ""
    go sys (m:rest)
      | chatRole m == RoleUser =
          "<s>[INST] " <> sys <> chatContent m <> " [/INST]"
          <> matchAssistant rest
      | otherwise = go sys rest
    matchAssistant [] = primer
    matchAssistant (m:rest)
      | chatRole m == RoleAssistant =
          " " <> chatContent m <> " </s>" <> go "" rest
      | otherwise = primer

formatMessages DeepSeekR1 reasoning msgs =
  T.concat (map fmtDR1 msgs) <> primer
  where
    primer = if reasoning
               then "<｜Assistant｜>\n<think>\n"
               else "<｜Assistant｜>\n"
    fmtDR1 msg = case chatRole msg of
      RoleSystem    -> "<｜User｜>" <> chatContent msg <> "<｜end▁of▁sentence｜>"
      RoleUser      -> "<｜User｜>" <> chatContent msg <> "<｜end▁of▁sentence｜>"
      RoleAssistant -> "<｜Assistant｜>" <> chatContent msg <> "<｜end▁of▁sentence｜>"

formatMessages Llama3 reasoning msgs =
  "<|begin_of_text|>" <> T.concat (map fmtL3 msgs) <> primer
  where
    primer = if reasoning
               then "<|start_header_id|>assistant<|end_header_id|>\n\n<think>\n"
               else "<|start_header_id|>assistant<|end_header_id|>\n\n"
    fmtL3 msg = case chatRole msg of
      RoleSystem    ->
        "<|start_header_id|>system<|end_header_id|>\n\n"
        <> chatContent msg <> "<|eot_id|>"
      RoleUser      ->
        "<|start_header_id|>user<|end_header_id|>\n\n"
        <> chatContent msg <> "<|eot_id|>"
      RoleAssistant ->
        "<|start_header_id|>assistant<|end_header_id|>\n\n"
        <> chatContent msg <> "<|eot_id|>"

formatMessages Phi4 reasoning msgs =
  T.concat (map fmtP4 msgs) <> primer
  where
    primer = if reasoning
               then "<|assistant|>\n<think>\n"
               else "<|assistant|>\n"
    fmtP4 msg = case chatRole msg of
      RoleSystem    -> "<|system|>\n"    <> chatContent msg <> "<|end|>\n"
      RoleUser      -> "<|user|>\n"      <> chatContent msg <> "<|end|>\n"
      RoleAssistant -> "<|assistant|>\n" <> chatContent msg <> "<|end|>\n"
