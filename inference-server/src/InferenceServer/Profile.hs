-- | A loaded model together with the prompt format it needs.
module InferenceServer.Profile
  ( ModelProfile (..)
  , profileFor
  , renderFor
  , genOptionsFor
  ) where

import           Data.Maybe                    (fromMaybe)
import           Data.Text                     (Text)
import qualified Data.Text                     as T
import           System.FilePath               (takeFileName)

import           InferenceServer.Model         (GenOptions (..), Model, modelBosText,
                                                modelMeta)
import           InferenceServer.Prompt
import           InferenceServer.Prompt.Detect

data ModelProfile = ModelProfile
  { mpPath   :: !FilePath
  , mpFormat :: !PromptFormat
  , mpSource :: !DetectionSource
  , mpBos    :: !Text
  } deriving (Show)

-- | Read the model's metadata and choose its prompt format.
profileFor :: Overrides -> FilePath -> Model -> IO ModelProfile
profileFor overrides path model = do
  tmpl <- modelMeta model "tokenizer.chat_template"
  name <- modelMeta model "general.name"
  bos  <- modelBosText model
  let facts = ModelFacts
        { mfFileName     = T.pack (takeFileName path)
        , mfName         = name
        , mfChatTemplate = tmpl
        }
      det = detectFormat overrides facts
  pure ModelProfile
    { mpPath   = path
    , mpFormat = detFormat det
    , mpSource = detSource det
    , mpBos    = fromMaybe "" bos
    }

renderFor :: ModelProfile -> [Message] -> Text
renderFor p = renderPrompt (mpFormat p) (RenderContext (mpBos p))

-- | Rendered prompts carry their own special tokens, so the tokenizer must
-- not add any.
genOptionsFor :: ModelProfile -> Int -> Double -> GenOptions
genOptionsFor p maxTok temp = GenOptions
  { goMaxTokens   = maxTok
  , goTemperature = temp
  , goStops       = pfStops (mpFormat p)
  , goAddSpecial  = False
  }
