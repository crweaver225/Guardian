module UI.AuditLog (buildPanel) where

import           Control.Exception             (SomeException, try)
import           Control.Monad                 (forM, forM_, void)
import           Data.Aeson                    (FromJSON (..), decode,
                                                withObject, (.:), (.:?))
import           Data.IORef                    (newIORef, readIORef,
                                                writeIORef)
import           Data.Maybe                    (fromMaybe)
import           Data.Text                     (Text)
import qualified Data.Text                     as T
import           Network.HTTP.Client           (Manager, httpLbs, parseRequest,
                                                responseBody)
import qualified Graphics.UI.Threepenny        as UI
import           Graphics.UI.Threepenny.Core
import qualified Graphics.UI.Threepenny.Timer  as Timer

-- ---------------------------------------------------------------------------
-- AuditRecord
-- ---------------------------------------------------------------------------

data AuditRecord = AuditRecord
  { arId              :: Text
  , arTimestamp       :: Text
  , arPrompt          :: Text
  , arModel           :: Maybe Text
  , arResponse        :: Maybe Text
  , arFilterVerdict   :: Maybe Text
  , arScreeningResult :: Maybe Text
  } deriving (Show)

instance FromJSON AuditRecord where
  parseJSON = withObject "AuditRecord" $ \o ->
    AuditRecord
      <$> o .:  "id"
      <*> o .:  "timestamp"
      <*> o .:  "prompt"
      <*> o .:? "model"
      <*> o .:? "response"
      <*> o .:? "filter_verdict"
      <*> o .:? "screening_result"

-- ---------------------------------------------------------------------------
-- buildPanel
-- ---------------------------------------------------------------------------

buildPanel :: String -> Manager -> UI Element
buildPanel proxyUrl mgr = do
  rowsRef <- liftIO $ newIORef ([] :: [Element])

  -- Filter controls
  fltVerdict <- UI.select
    #+ [ UI.option # set UI.value ""      #+ [UI.string "All verdicts"]
       , UI.option # set UI.value "pass"  #+ [UI.string "pass"]
       , UI.option # set UI.value "block" #+ [UI.string "block"]
       , UI.option # set UI.value "warn"  #+ [UI.string "warn"]
       ]
  fltScreen <- UI.select
    #+ [ UI.option # set UI.value ""       #+ [UI.string "All screening"]
       , UI.option # set UI.value "safe"   #+ [UI.string "safe"]
       , UI.option # set UI.value "unsafe" #+ [UI.string "unsafe"]
       ]
  refreshBtn <- UI.button #+ [UI.string "Refresh"]

  tbody    <- UI.mkElement "tbody"
  statusEl <- UI.div # set UI.style [("font-size","12px"),("color","#888"),
                                      ("margin-bottom","4px")]
  detailEl <- UI.div # set UI.style
                [ ("display","none"),("background","#f5f5f5")
                , ("border","1px solid #ddd"),("border-radius","4px")
                , ("padding","8px"),("margin-top","8px")
                , ("white-space","pre-wrap"),("font-family","monospace")
                , ("font-size","12px"),("max-height","200px")
                , ("overflow-y","auto") ]

  let refresh = do
        vFilter <- get UI.value fltVerdict
        sFilter <- get UI.value fltScreen
        result  <- liftIO $ fetchAudit proxyUrl mgr
        case result of
          Left err -> void $ element statusEl # set UI.text ("Error: " ++ err)
          Right records -> do
            let shown = applyFilters vFilter sFilter records
            -- Replace table rows
            oldRows <- liftIO $ readIORef rowsRef
            mapM_ UI.delete oldRows
            newRows <- forM shown $ \ar -> buildRow ar detailEl
            liftIO $ writeIORef rowsRef newRows
            forM_ newRows $ \r -> element tbody #+ [element r]
            void $ element statusEl # set UI.text
              (show (length shown) ++ " records  —  auto-refresh every 5s")

  -- Initial load
  refresh

  -- 5-second polling timer
  timer <- Timer.timer
  void $ return timer # set Timer.interval 5000
  Timer.start timer
  on Timer.tick              timer     $ const refresh

  -- Manual controls
  on UI.click                refreshBtn $ const refresh
  on (domEvent "change")     fltVerdict $ const refresh
  on (domEvent "change")     fltScreen  $ const refresh

  tbl <- UI.mkElement "table"
    # set UI.style [("border-collapse","collapse"),("width","100%")]
    #+ [ UI.mkElement "thead"
           #+ [ UI.mkElement "tr"
                  #+ map (\h -> UI.mkElement "th"
                                  # set UI.style
                                      [("text-align","left"),("padding","4px 8px"),
                                       ("border-bottom","2px solid #ccc")]
                                  #+ [UI.string h])
                       ["Time","Prompt (excerpt)","Verdict","Screening"]
              ]
       , element tbody
       ]

  UI.div
    #+ [ UI.h2 #+ [UI.string "Audit Log"]
       , UI.div # set UI.style [("display","flex"),("gap","8px"),
                                ("align-items","center"),("margin-bottom","8px")]
           #+ [ UI.mkElement "label"
                  #+ [UI.string "Verdict: ", element fltVerdict]
              , UI.mkElement "label"
                  #+ [UI.string "Screening: ", element fltScreen]
              , element refreshBtn
              ]
       , element statusEl
       , element tbl
       , element detailEl
       ]

-- ---------------------------------------------------------------------------
-- Row builder
-- ---------------------------------------------------------------------------

buildRow :: AuditRecord -> Element -> UI Element
buildRow ar detailEl = do
  rowEl <- UI.mkElement "tr" # set UI.style [("cursor","pointer")]
           #+ map (\t -> UI.mkElement "td"
                           # set UI.style
                               [("padding","4px 8px"),
                                ("border-bottom","1px solid #eee"),
                                ("max-width","280px"),("overflow","hidden"),
                                ("text-overflow","ellipsis"),
                                ("white-space","nowrap")]
                           #+ [UI.string (T.unpack t)])
                [ T.take 19 (arTimestamp ar)
                , T.take 80 (arPrompt ar)
                , fromMaybe "—" (arFilterVerdict ar)
                , fromMaybe "—" (arScreeningResult ar)
                ]
  on UI.click rowEl $ \_ ->
    void $ element detailEl
      # set UI.style
          [("display","block"),("background","#f5f5f5"),
           ("border","1px solid #ddd"),("border-radius","4px"),
           ("padding","8px"),("margin-top","8px"),
           ("white-space","pre-wrap"),("font-family","monospace"),
           ("font-size","12px"),("max-height","200px"),
           ("overflow-y","auto")]
      # set UI.text (T.unpack (fullDetail ar))
  pure rowEl

fullDetail :: AuditRecord -> Text
fullDetail ar = T.unlines
  [ "ID:        " <> arId ar
  , "Time:      " <> arTimestamp ar
  , "Model:     " <> fromMaybe "(default)" (arModel ar)
  , "Verdict:   " <> fromMaybe "—" (arFilterVerdict ar)
  , "Screening: " <> fromMaybe "—" (arScreeningResult ar)
  , ""
  , "── Prompt ──────────────────────────────────────"
  , arPrompt ar
  , ""
  , "── Response ─────────────────────────────────────"
  , fromMaybe "(none)" (arResponse ar)
  ]

-- ---------------------------------------------------------------------------
-- HTTP helpers
-- ---------------------------------------------------------------------------

fetchAudit :: String -> Manager -> IO (Either String [AuditRecord])
fetchAudit baseUrl mgr = do
  result <- try @SomeException $ do
    req  <- parseRequest (baseUrl <> "/audit?limit=100")
    resp <- httpLbs req mgr
    pure (decode (responseBody resp) :: Maybe [AuditRecord])
  pure $ case result of
    Left ex         -> Left (show ex)
    Right Nothing   -> Left "Could not parse audit response"
    Right (Just rs) -> Right rs

applyFilters :: String -> String -> [AuditRecord] -> [AuditRecord]
applyFilters vf sf = filterV . filterS
  where
    filterV rs
      | null vf   = rs
      | otherwise = filter (\r -> arFilterVerdict r == Just (T.pack vf)) rs
    filterS rs
      | null sf   = rs
      | otherwise = filter (maybe False (T.isPrefixOf (T.pack sf)) . arScreeningResult) rs
