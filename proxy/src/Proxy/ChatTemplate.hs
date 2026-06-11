{-# LANGUAGE LambdaCase #-}
module Proxy.ChatTemplate
  ( ChatTemplate (..)
  , applyChatTemplate
  ) where

import           Data.Aeson (FromJSON (..), withText)
import           Data.Text  (Text)

-- | Supported chat templates for reasoning-model prompts.
--
-- Each variant encodes the special tokens used by a model family to delimit
-- user and assistant turns, plus the @<think>@ primer that primes the model
-- to start its reasoning trace before emitting the final answer.
data ChatTemplate
  = DeepSeekR1   -- ^ DeepSeek-R1 and its distills (Qwen / Llama base)
  | Llama3       -- ^ Meta Llama 3.x instruction-tuned models
  | Phi4         -- ^ Microsoft Phi-4 Reasoning
  deriving (Show, Eq)

instance FromJSON ChatTemplate where
  parseJSON = withText "ChatTemplate" $ \case
    "deepseek-r1" -> pure DeepSeekR1
    "llama3"      -> pure Llama3
    "phi4"        -> pure Phi4
    other         -> fail $ "Unknown chat_template: " <> show other
                         <> " (supported: deepseek-r1, llama3, phi4)"

-- | Wrap a raw user prompt in the template format expected by the model,
-- ending with the @<think>@ primer so the model's response begins
-- mid-reasoning-trace and always emits @</think>@ before the final answer.
applyChatTemplate :: ChatTemplate -> Text -> Text
applyChatTemplate DeepSeekR1 p =
  "<｜User｜>" <> p <> "<｜end▁of▁sentence｜><｜Assistant｜>\n<think>\n"
applyChatTemplate Llama3 p =
     "<|begin_of_text|><|start_header_id|>user<|end_header_id|>\n\n"
  <> p
  <> "<|eot_id|><|start_header_id|>assistant<|end_header_id|>\n\n<think>\n"
applyChatTemplate Phi4 p =
  "<|user|>\n" <> p <> "<|end|>\n<|assistant|>\n<think>\n"
