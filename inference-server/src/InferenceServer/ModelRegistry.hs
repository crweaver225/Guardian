module InferenceServer.ModelRegistry
  ( ModelInfo (..)
  , ActivateRequest (..)
  , ActivateResponse (..)
  , listModels
  ) where

import           Control.Exception (SomeException, try)
import           Data.Aeson        (FromJSON (..), ToJSON (..), object,
                                   withObject, (.:), (.=))
import           Data.List         (isSuffixOf, sort)
import           Data.Text         (Text)
import qualified Data.Text         as T
import           System.Directory  (doesDirectoryExist, getFileSize,
                                   listDirectory)
import           System.FilePath   ((</>))

-- ---------------------------------------------------------------------------
-- Types
-- ---------------------------------------------------------------------------

data ModelInfo = ModelInfo
  { miName     :: !Text
  , miPath     :: !FilePath
  , miSizeMb   :: !Int
  , miIsActive :: !Bool
  } deriving (Show, Eq)

instance ToJSON ModelInfo where
  toJSON mi = object
    [ "name"      .= miName mi
    , "path"      .= miPath mi
    , "size_mb"   .= miSizeMb mi
    , "is_active" .= miIsActive mi
    ]

data ActivateRequest = ActivateRequest
  { arModelPath :: !FilePath
  } deriving (Show)

instance FromJSON ActivateRequest where
  parseJSON = withObject "ActivateRequest" $ \o ->
    ActivateRequest <$> o .: "model_path"

data ActivateResponse = ActivateResponse
  { arvSuccess :: !Bool
  , arvMessage :: !Text
  } deriving (Show)

instance ToJSON ActivateResponse where
  toJSON r = object
    [ "success" .= arvSuccess r
    , "message" .= arvMessage r
    ]

-- ---------------------------------------------------------------------------
-- Directory scanner
-- ---------------------------------------------------------------------------

-- | List all .gguf files in @modelsDir@, marking @activePath@ as active.
-- Returns an empty list if the directory does not exist.
listModels :: FilePath -> FilePath -> IO [ModelInfo]
listModels modelsDir activePath = do
  exists <- doesDirectoryExist modelsDir
  if not exists
    then pure []
    else do
      entries <- listDirectory modelsDir
      let ggufFiles = sort $ filter (".gguf" `isSuffixOf`) entries
      mapM (toModelInfo modelsDir activePath) ggufFiles

toModelInfo :: FilePath -> FilePath -> String -> IO ModelInfo
toModelInfo modelsDir activePath name = do
  let fullPath = modelsDir </> name
  eSz <- try @SomeException $ getFileSize fullPath
  let sizeMb = case eSz of
        Right sz -> fromIntegral sz `div` (1024 * 1024 :: Int)
        Left _   -> 0
  pure ModelInfo
    { miName     = T.pack name
    , miPath     = fullPath
    , miSizeMb   = sizeMb
    , miIsActive = fullPath == activePath
    }
