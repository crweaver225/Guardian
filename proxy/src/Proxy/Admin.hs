module Proxy.Admin
  ( AdminAPI
  , adminServer
  , AdminSaveResponse (..)
  ) where

import           Control.Monad.IO.Class (liftIO)
import           Data.Aeson             (FromJSON (..), ToJSON (..), object,
                                        withObject, (.=), (.:))
import           Data.Text              (Text)
import           Servant

import           Proxy.Config           (readFilterRules, writeRules)
import           Proxy.Filter           (FilterRule)

-- ---------------------------------------------------------------------------
-- API type
-- ---------------------------------------------------------------------------

type AdminAPI
  =    "admin" :> "rules" :> Get  '[JSON] [FilterRule]
  :<|> "admin" :> "rules" :> ReqBody '[JSON] [FilterRule] :> Post '[JSON] AdminSaveResponse

-- ---------------------------------------------------------------------------
-- Response type
-- ---------------------------------------------------------------------------

data AdminSaveResponse = AdminSaveResponse
  { asrStatus          :: Text
  , asrRestartRequired :: Bool
  } deriving (Show, Eq)

instance ToJSON AdminSaveResponse where
  toJSON r = object
    [ "status"           .= asrStatus r
    , "restart_required" .= asrRestartRequired r
    ]

instance FromJSON AdminSaveResponse where
  parseJSON = withObject "AdminSaveResponse" $ \o ->
    AdminSaveResponse <$> o .: "status" <*> o .: "restart_required"

-- ---------------------------------------------------------------------------
-- Handlers
-- ---------------------------------------------------------------------------

adminServer :: FilePath -> Server AdminAPI
adminServer cfgPath
  =    handleGetRules  cfgPath
  :<|> handleSaveRules cfgPath

-- | Return the current filter rules from the config file.
handleGetRules :: FilePath -> Handler [FilterRule]
handleGetRules cfgPath = liftIO (readFilterRules cfgPath)

-- | Persist a new rule list to the config file.
-- Restoring the rules into memory requires a proxy restart.
handleSaveRules :: FilePath -> [FilterRule] -> Handler AdminSaveResponse
handleSaveRules cfgPath newRules = do
  liftIO $ writeRules cfgPath newRules
  pure AdminSaveResponse { asrStatus = "saved", asrRestartRequired = True }
