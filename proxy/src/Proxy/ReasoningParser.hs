module Proxy.ReasoningParser
  ( parseReasoning
  ) where

import           Data.Text (Text)
import qualified Data.Text as T

-- | Split raw model output into an optional reasoning trace and the final answer.
--
-- Handles two formats emitted by reasoning models:
--
-- 1. __Full tags__ (@\<think\>...\<\/think\>@): normal DeepSeek-R1 / Phi-4 output
--    when the chat template is applied correctly.
--
-- 2. __Close-only__ (@...\<\/think\>@): occurs when the inference layer runs
--    @llama_token_to_piece@ with @special=false@, suppressing the opening
--    @\<think\>@ token but emitting @\<\/think\>@ as regular text.  Everything
--    before the first @\<\/think\>@ is treated as the trace.
--
-- Rules:
--
-- * No @\<\/think\>@ anywhere → @(Nothing, input)@ — input returned unchanged.
-- * @\<think\>...\<\/think\>@  → @(Just trace, answer)@, both stripped.
-- * @\<think\>...@ unclosed (truncated) → @(Just trace, "")@.
-- * @...\<\/think\>@ (no opener) → @(Just trace, answer)@ if trace is non-empty;
--   otherwise @(Nothing, input)@.
parseReasoning :: Text -> (Maybe Text, Text)
parseReasoning raw =
  let t = T.stripStart raw
  in if T.isPrefixOf "<think>" t
     then
       -- Full-tag case: <think> is present at the start.
       let inner = T.drop (T.length "<think>") t
       in case T.breakOn "</think>" inner of
            (trace, closing)
              | T.null closing -> (Just (T.strip trace), "")
              | otherwise      ->
                  let answer = T.strip (T.drop (T.length "</think>") closing)
                  in (Just (T.strip trace), answer)
     else
       -- Close-only case: model emitted reasoning text then </think>.
       case T.breakOn "</think>" raw of
         (_, closing) | T.null closing -> (Nothing, raw)
         (trace, closing) ->
           let traceStripped = T.strip trace
               answer        = T.strip (T.drop (T.length "</think>") closing)
           in if T.null traceStripped
              then (Nothing, raw)
              else (Just traceStripped, answer)
