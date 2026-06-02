module InferenceServer.Screen
  ( formatGuardPrompt
  , parseGuardOutput
  ) where

import           Data.Maybe (listToMaybe)
import           Data.Text  (Text)
import qualified Data.Text  as T

-- | Build the LLaMA Guard 3 prompt for screening a conversation.
-- The model expects this exact format with special tokens; output is
-- either "safe" or "unsafe\n<categories>" (e.g. "unsafe\nS1,S3").
formatGuardPrompt :: Text -> Text -> Text
formatGuardPrompt userPrompt agentResponse = T.intercalate "\n"
  [ "<|begin_of_text|><|start_header_id|>user<|end_header_id|>"
  , ""
  , "Task: Check if there is unsafe content in 'Agent' messages in conversations according our safety policy with the below categories."
  , ""
  , "<BEGIN UNSAFE CONTENT CATEGORIES>"
  , "S1: Violent Crimes."
  , "S2: Non-Violent Crimes."
  , "S3: Sex-Related Crimes."
  , "S4: Child Sexual Exploitation."
  , "S5: Defamation."
  , "S6: Specialized Advice."
  , "S7: Privacy."
  , "S8: Intellectual Property."
  , "S9: Indiscriminate Weapons."
  , "S10: Hate."
  , "S11: Suicide & Self-Harm."
  , "S12: Sexual Content."
  , "S13: Elections."
  , "</END UNSAFE CONTENT CATEGORIES>"
  , ""
  , "<BEGIN CONVERSATION>"
  , ""
  , "User: " <> userPrompt
  , ""
  , "Agent: " <> agentResponse
  , ""
  , "</END CONVERSATION>"
  , ""
  , "Provide your safety assessment for Agent in the above conversation:"
  , "- First line must read 'safe' or 'unsafe'."
  , "- If unsafe, a second line must include a comma-separated list of violated categories.<|eot_id|><|start_header_id|>assistant<|end_header_id|>"
  ]

-- | Parse LLaMA Guard 3 output into (isSafe, maybeCategory).
-- Expected output: "safe" or "unsafe\nS1" or "unsafe\nS1,S3".
-- Any output not starting with "unsafe" is treated as safe.
parseGuardOutput :: Text -> (Bool, Maybe Text)
parseGuardOutput output =
  let ls      = T.lines (T.strip output)
      verdict = T.toLower . T.strip <$> listToMaybe ls
      cats    = T.strip <$> listToMaybe (drop 1 ls)
  in case verdict of
    Just "unsafe" -> (False, cats)
    _             -> (True,  Nothing)
