module UI.App (AppConfig (..), setup) where

import           Control.Monad              (void)
import           Data.IORef                 (newIORef, writeIORef)
import qualified Graphics.UI.Threepenny     as UI
import           Graphics.UI.Threepenny.Core
import           Network.HTTP.Client        (Manager)

import qualified UI.AuditLog     as AuditLog
import qualified UI.Dashboard    as Dashboard
import qualified UI.FilterAdmin  as FilterAdmin

-- ---------------------------------------------------------------------------
-- Configuration
-- ---------------------------------------------------------------------------

data AppConfig = AppConfig
  { acProxyUrl    :: String    -- e.g. "http://localhost:8000"
  , acBenchDbPath :: FilePath  -- path to benchmark_results.db (proxy runs)
  , acBaselineDb  :: FilePath  -- path to baseline_results.db  (no proxy)
  } deriving (Show)

-- ---------------------------------------------------------------------------
-- setup: entry point called by threepenny-gui
-- ---------------------------------------------------------------------------

setup :: AppConfig -> Manager -> Window -> UI ()
setup cfg mgr win = do
  void $ return win # set UI.title "Guardian"

  -- Build each panel (lazy: only the active one is shown)
  filterPanel    <- FilterAdmin.buildPanel (acProxyUrl cfg) mgr
  dashboardPanel <- Dashboard.buildPanel Dashboard.DashboardConfig
    { Dashboard.dcProxyDb    = acBenchDbPath cfg
    , Dashboard.dcBaselineDb = acBaselineDb  cfg
    }
  auditPanel     <- AuditLog.buildPanel    (acProxyUrl cfg) mgr

  -- Tab buttons
  btnFilter    <- tabBtn "Filter Rules"
  btnDashboard <- tabBtn "Dashboard"
  btnAudit     <- tabBtn "Audit Log"

  -- Track which panel is active
  activeRef <- liftIO $ newIORef (0 :: Int)

  let panels   = [filterPanel, dashboardPanel, auditPanel]
      buttons  = [btnFilter, btnDashboard, btnAudit]

      showTab n = do
        -- Hide all panels
        mapM_ (\p -> void $ element p # set UI.style [("display","none")]) panels
        -- Deactivate all tabs
        mapM_ (\b -> void $ element b # set UI.style (tabStyle False)) buttons
        -- Show selected
        void $ element (panels  !! n) # set UI.style [("display","block")]
        void $ element (buttons !! n) # set UI.style (tabStyle True)
        liftIO $ writeIORef activeRef n

  -- Register click handlers
  mapM_ (\(b, n) -> on UI.click b $ \_ -> showTab n)
    (zip buttons [0..])

  -- Show Filter Rules tab by default
  showTab 0

  -- Assemble the page
  nav <- UI.div
    # set UI.style [("display","flex"),("gap","4px"),("padding","8px 12px"),
                    ("background","#1565c0"),("align-items","center")]
    #+ [ UI.span # set UI.style [("color","white"),("font-weight","bold"),
                                  ("margin-right","16px"),("font-size","18px")]
                 #+ [UI.string "Guardian"]
       , element btnFilter
       , element btnDashboard
       , element btnAudit
       ]

  content <- UI.div
    # set UI.style [("padding","16px"),("max-width","1100px")]
    #+ map element panels

  void $ UI.getBody win
    # set UI.style [("margin","0"),("font-family","sans-serif")]
    #+ [element nav, element content]

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

tabBtn :: String -> UI Element
tabBtn label =
  UI.button
    # set UI.style (tabStyle False)
    #+ [UI.string label]

tabStyle :: Bool -> [(String, String)]
tabStyle active =
  [ ("padding",        "6px 14px")
  , ("border",         "none")
  , ("border-radius",  "4px")
  , ("cursor",         "pointer")
  , ("font-size",      "14px")
  , ("background",     if active then "#ffffff" else "#1976d2")
  , ("color",          if active then "#1565c0" else "#ffffff")
  , ("font-weight",    if active then "bold"    else "normal")
  ]
