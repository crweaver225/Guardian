module UI.FilterAdmin (buildPanel) where

import           Control.Exception          (SomeException, try)
import           Control.Monad              (forM, forM_, void)
import           Data.Aeson                 (FromJSON (..), ToJSON (..),
                                             decode, encode, object,
                                             withObject, (.:), (.:?), (.!=), (.=))
import           Data.IORef                 (modifyIORef', newIORef,
                                             readIORef, writeIORef)
import           Data.Maybe                 (fromMaybe)
import           Data.Text                  (Text)
import qualified Data.Text                  as T
import           Network.HTTP.Client        (Manager, RequestBody (..),
                                             httpLbs, method, parseRequest,
                                             requestBody, requestHeaders,
                                             responseBody, responseStatus)
import           Network.HTTP.Types         (hContentType, statusCode)
import qualified Graphics.UI.Threepenny     as UI
import           Graphics.UI.Threepenny.Core

-- ---------------------------------------------------------------------------
-- FilterRule (mirrors the proxy type)
-- ---------------------------------------------------------------------------

data FilterRule = FilterRule
  { frId            :: Text
  , frPattern       :: Text
  , frAction        :: Text   -- "block" | "warn" | "pass"
  , frCaseSensitive :: Bool
  , frExemption     :: Maybe Text
  } deriving (Show, Eq)

instance FromJSON FilterRule where
  parseJSON = withObject "FilterRule" $ \o ->
    FilterRule
      <$> o .:  "id"
      <*> o .:  "pattern"
      <*> o .:  "action"
      <*> o .:? "case_sensitive" .!= True
      <*> o .:? "exemption"

instance ToJSON FilterRule where
  toJSON r = object $
    [ "id"             .= frId r
    , "pattern"        .= frPattern r
    , "action"         .= frAction r
    , "case_sensitive" .= frCaseSensitive r
    ] <> maybe [] (\ex -> ["exemption" .= ex]) (frExemption r)

-- ---------------------------------------------------------------------------
-- buildPanel
-- ---------------------------------------------------------------------------

buildPanel :: String -> Manager -> UI Element
buildPanel proxyUrl mgr = do
  rulesRef <- liftIO $ newIORef ([] :: [FilterRule])
  rowsRef  <- liftIO $ newIORef ([] :: [Element])

  -- Table body for current rules
  tbody <- UI.mkElement "tbody"

  -- Input fields for new rule
  inpId      <- UI.input # set (UI.attr "placeholder") "rule-id"
                         # set UI.style [("width","120px")]
  inpPattern <- UI.input # set (UI.attr "placeholder") "regex pattern"
                         # set UI.style [("width","200px")]
  inpAction  <- UI.select
    #+ [ UI.option # set UI.value "block" #+ [UI.string "block"]
       , UI.option # set UI.value "warn"  #+ [UI.string "warn"]
       , UI.option # set UI.value "pass"  #+ [UI.string "pass"]
       ]
  inpCase    <- UI.input  # set (UI.attr "type") "checkbox"
                          # set UI.checked True
  inpExempt  <- UI.input  # set (UI.attr "placeholder") "exemption (optional)"
                          # set UI.style [("width","160px")]
  addBtn     <- UI.button #+ [UI.string "Add Rule"]
  refreshBtn <- UI.button #+ [UI.string "Refresh from proxy"]
                          # set UI.style [("margin-right","8px")]
  saveBtn    <- UI.button #+ [UI.string "Save to config.yaml"]
                          # set UI.style [("padding","6px 14px")]
  banner     <- UI.div    # set UI.style [("display","none"),("background","#fff3cd"),
                             ("border","1px solid #ffc107"),("padding","8px 12px"),
                             ("margin-top","8px"),("border-radius","4px")]
                          #+ [UI.string "Rules saved. Restart the proxy to apply changes."]
  errDiv     <- UI.div    # set UI.style [("color","red"),("margin-top","4px")]

  -- -------------------------------------------------------------------------
  -- rebuildTable: clear current rows, add new ones.
  -- -------------------------------------------------------------------------
  let rebuildTable :: [FilterRule] -> UI ()
      rebuildTable rules = do
        oldRows <- liftIO $ readIORef rowsRef
        mapM_ UI.delete oldRows
        newRows <- forM (zip [0..] rules) $ \(i :: Int, rule) -> do
          delBtn <- UI.button #+ [UI.string "×"]
                              # set UI.style [("color","red"),("cursor","pointer")]
          on UI.click delBtn $ \_ -> do
            current <- liftIO $ readIORef rulesRef
            let updated = [r | (j, r) <- zip [0..] current, j /= i]
            liftIO $ writeIORef rulesRef updated
            rebuildTable updated
          UI.mkElement "tr"
            #+ [ td (frId rule)
               , td (frPattern rule)
               , td (frAction rule)
               , td (if frCaseSensitive rule then "yes" else "no")
               , td (fromMaybe "" (frExemption rule))
               , UI.mkElement "td"
                   # set UI.style [("padding","4px 8px")]
                   #+ [UI.element delBtn]
               ]
        liftIO $ writeIORef rowsRef newRows
        forM_ newRows $ \r -> element tbody #+ [element r]

  -- Initial load
  initResult <- liftIO $ fetchRules proxyUrl mgr
  case initResult of
    Left _      -> void $ element errDiv # set UI.text "Could not reach proxy."
    Right rules -> do
      liftIO $ writeIORef rulesRef rules
      rebuildTable rules

  -- Refresh
  on UI.click refreshBtn $ \_ -> do
    result <- liftIO $ fetchRules proxyUrl mgr
    case result of
      Left err -> void $ element errDiv # set UI.text ("Error: " ++ err)
      Right rules -> do
        liftIO $ writeIORef rulesRef rules
        void $ element errDiv # set UI.text ""
        rebuildTable rules

  -- Add rule
  on UI.click addBtn $ \_ -> do
    ruleId  <- get UI.value inpId
    rulePat <- get UI.value inpPattern
    action  <- get UI.value inpAction
    caseS   <- get UI.checked inpCase
    exempt  <- get UI.value inpExempt
    if null ruleId || null rulePat
      then void $ element errDiv # set UI.text "Rule ID and Pattern are required."
      else do
        let newRule = FilterRule
              { frId            = T.pack ruleId
              , frPattern       = T.pack rulePat
              , frAction        = T.pack action
              , frCaseSensitive = caseS
              , frExemption     = if null exempt then Nothing else Just (T.pack exempt)
              }
        liftIO $ modifyIORef' rulesRef (<> [newRule])
        void $ element inpId      # set UI.value ""
        void $ element inpPattern # set UI.value ""
        void $ element inpExempt  # set UI.value ""
        void $ element errDiv     # set UI.text ""
        current <- liftIO $ readIORef rulesRef
        rebuildTable current

  -- Save
  on UI.click saveBtn $ \_ -> do
    current <- liftIO $ readIORef rulesRef
    result  <- liftIO $ saveRules proxyUrl mgr current
    case result of
      Left err -> void $ element errDiv # set UI.text ("Save failed: " ++ err)
      Right _  -> do
        void $ element errDiv # set UI.text ""
        void $ element banner # set UI.style
          [("display","block"),("background","#fff3cd"),
           ("border","1px solid #ffc107"),("padding","8px 12px"),
           ("margin-top","8px"),("border-radius","4px")]

  -- Assemble
  tbl <- UI.mkElement "table"
           # set UI.style [("border-collapse","collapse"),("width","100%")]
           #+ [ UI.mkElement "thead"
                  #+ [ UI.mkElement "tr"
                         #+ map (\h -> UI.mkElement "th"
                                         # set UI.style
                                             [("text-align","left"),
                                              ("padding","4px 8px"),
                                              ("border-bottom","2px solid #ccc")]
                                         #+ [UI.string h])
                              ["ID","Pattern","Action","Case","Exemption",""]
                     ]
              , element tbody
              ]

  UI.div
    #+ [ UI.h2 #+ [UI.string "Filter Rules"]
       , UI.div # set UI.style [("margin-bottom","8px")]
           #+ [element refreshBtn]
       , element tbl
       , UI.div # set UI.style [("margin-top","12px"),("display","flex"),
                                ("gap","8px"),("flex-wrap","wrap"),
                                ("align-items","center")]
           #+ [ lbl "ID:"        (element inpId)
              , lbl "Pattern:"   (element inpPattern)
              , lbl "Action:"    (element inpAction)
              , lbl "Case-sens:" (element inpCase)
              , lbl "Exemption:" (element inpExempt)
              , element addBtn
              ]
       , UI.div # set UI.style [("margin-top","12px")]
           #+ [element saveBtn]
       , element banner
       , element errDiv
       ]

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

td :: Text -> UI Element
td t = UI.mkElement "td"
         # set UI.style [("padding","4px 8px"),("border-bottom","1px solid #eee")]
         #+ [UI.string (T.unpack t)]

lbl :: String -> UI Element -> UI Element
lbl caption child =
  UI.mkElement "label"
    # set UI.style [("display","flex"),("align-items","center"),("gap","4px")]
    #+ [UI.string caption, child]

-- ---------------------------------------------------------------------------
-- HTTP helpers
-- ---------------------------------------------------------------------------

fetchRules :: String -> Manager -> IO (Either String [FilterRule])
fetchRules baseUrl mgr = do
  result <- try @SomeException $ do
    req  <- parseRequest (baseUrl <> "/admin/rules")
    resp <- httpLbs req mgr
    pure (decode (responseBody resp))
  pure $ case result of
    Left ex          -> Left (show ex)
    Right Nothing    -> Left "Failed to parse rules JSON"
    Right (Just rs)  -> Right rs

saveRules :: String -> Manager -> [FilterRule] -> IO (Either String ())
saveRules baseUrl mgr rules = do
  result <- try @SomeException $ do
    initReq <- parseRequest (baseUrl <> "/admin/rules")
    let req = initReq
          { method         = "POST"
          , requestBody    = RequestBodyLBS (encode rules)
          , requestHeaders = [(hContentType, "application/json")]
          }
    resp <- httpLbs req mgr
    pure (statusCode (responseStatus resp))
  pure $ case result of
    Left ex   -> Left (show ex)
    Right 200 -> Right ()
    Right sc  -> Left ("Unexpected status: " <> show sc)
