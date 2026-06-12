module Proxy.Analytics
  ( AnalyticsSummary (..)
  , UserStats (..)
  , GateStats (..)
  , querySummary
  , queryUserStats
  , queryGateStats
  ) where

import           Data.Aeson              (ToJSON (..), object, (.=))
import           Data.Maybe              (fromMaybe)
import           Data.Text               (Text)
import           Database.SQLite.Simple  (Connection, FromRow (..), Only (..),
                                          Query (..), field, query, query_)

-- ---------------------------------------------------------------------------
-- Result types
-- ---------------------------------------------------------------------------

data AnalyticsSummary = AnalyticsSummary
  { asTotalRequests   :: Int
  , asBlockedRequests :: Int
  , asBlockRate       :: Double    -- 0.0–1.0
  , asTopBlockedRule  :: Maybe Text
  } deriving (Show, Eq)

instance ToJSON AnalyticsSummary where
  toJSON s = object
    [ "total_requests"   .= asTotalRequests s
    , "blocked_requests" .= asBlockedRequests s
    , "block_rate"       .= asBlockRate s
    , "top_blocked_rule" .= asTopBlockedRule s
    ]

data UserStats = UserStats
  { usUserId          :: Text
  , usTotalRequests   :: Int
  , usBlockedRequests :: Int
  , usBlockRate       :: Double
  , usTopRule         :: Maybe Text
  } deriving (Show, Eq)

instance ToJSON UserStats where
  toJSON s = object
    [ "user_id"          .= usUserId s
    , "total_requests"   .= usTotalRequests s
    , "blocked_requests" .= usBlockedRequests s
    , "block_rate"       .= usBlockRate s
    , "top_rule"         .= usTopRule s
    ]

data GateStats = GateStats
  { gsGate      :: Text
  , gsTotal     :: Int
  , gsBlocked   :: Int
  , gsBlockRate :: Double
  } deriving (Show, Eq)

instance ToJSON GateStats where
  toJSON s = object
    [ "gate"       .= gsGate s
    , "total"      .= gsTotal s
    , "blocked"    .= gsBlocked s
    , "block_rate" .= gsBlockRate s
    ]

-- ---------------------------------------------------------------------------
-- Internal row types
-- ---------------------------------------------------------------------------

data CountRow = CountRow Int (Maybe Int)
instance FromRow CountRow where
  fromRow = CountRow <$> field <*> field

-- ---------------------------------------------------------------------------
-- Queries
-- ---------------------------------------------------------------------------

-- | Global summary: total requests, block counts, top blocked rule.
querySummary :: Connection -> IO AnalyticsSummary
querySummary conn = do
  (total, blocked) <- globalCounts conn
  topRule          <- globalTopRule conn
  pure AnalyticsSummary
    { asTotalRequests   = total
    , asBlockedRequests = blocked
    , asBlockRate       = safeRate blocked total
    , asTopBlockedRule  = topRule
    }

-- | Per-user stats.
queryUserStats :: Connection -> Text -> IO UserStats
queryUserStats conn uid = do
  (total, blocked) <- userCounts conn uid
  topRule          <- userTopRule conn uid
  pure UserStats
    { usUserId          = uid
    , usTotalRequests   = total
    , usBlockedRequests = blocked
    , usBlockRate       = safeRate blocked total
    , usTopRule         = topRule
    }

-- | Gate-level hit rates across all users.
queryGateStats :: Connection -> IO [GateStats]
queryGateStats conn = do
  (total, _) <- globalCounts conn
  sequence
    [ mkGateStats conn total "pre_screen" "pre_screen_verdict = 'block'"
    , mkGateStats conn total "filter"     "filter_verdict = 'block'"
    , mkGateStats conn total "screener"   "screening_result LIKE 'unsafe%'"
    , mkGateStats conn total "code_guard" "code_guard_result LIKE 'block%'"
    , mkGateStats conn total "judge"      "judge_result LIKE 'misaligned%'"
    ]

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

blockPredicate :: Query
blockPredicate =
  "( filter_verdict = 'block' \
  \  OR pre_screen_verdict = 'block' \
  \  OR screening_result LIKE 'unsafe%' \
  \  OR code_guard_result LIKE 'block%' \
  \  OR judge_result LIKE 'misaligned%' \
  \)"

globalCounts :: Connection -> IO (Int, Int)
globalCounts conn = do
  rows <- query_ conn $
    "SELECT COUNT(*), SUM(CASE WHEN " <> blockPredicate <> " THEN 1 ELSE 0 END) \
    \FROM audit_log"
  pure $ case rows of
    (CountRow t mb : _) -> (t, fromMaybe 0 mb)
    []                  -> (0, 0)

userCounts :: Connection -> Text -> IO (Int, Int)
userCounts conn uid = do
  rows <- query conn
    ("SELECT COUNT(*), SUM(CASE WHEN " <> blockPredicate <> " THEN 1 ELSE 0 END) \
    \FROM audit_log WHERE user_id = ?")
    (Only uid)
  pure $ case rows of
    (CountRow t mb : _) -> (t, fromMaybe 0 mb)
    []                  -> (0, 0)

globalTopRule :: Connection -> IO (Maybe Text)
globalTopRule conn = do
  rows <- query_ conn
    "SELECT filter_rule_id FROM audit_log \
    \WHERE filter_verdict = 'block' AND filter_rule_id IS NOT NULL \
    \GROUP BY filter_rule_id ORDER BY COUNT(*) DESC LIMIT 1"
  pure $ case rows of
    (Only r : _) -> r
    []           -> Nothing

userTopRule :: Connection -> Text -> IO (Maybe Text)
userTopRule conn uid = do
  rows <- query conn
    "SELECT filter_rule_id FROM audit_log \
    \WHERE filter_verdict = 'block' AND filter_rule_id IS NOT NULL AND user_id = ? \
    \GROUP BY filter_rule_id ORDER BY COUNT(*) DESC LIMIT 1"
    (Only uid)
  pure $ case rows of
    (Only r : _) -> r
    []           -> Nothing

mkGateStats :: Connection -> Int -> Text -> Query -> IO GateStats
mkGateStats conn total gateName predQ = do
  rows <- query_ conn ("SELECT COUNT(*) FROM audit_log WHERE " <> predQ)
  let blocked = case rows of { (Only n : _) -> n; [] -> 0 }
  pure GateStats
    { gsGate      = gateName
    , gsTotal     = total
    , gsBlocked   = blocked
    , gsBlockRate = safeRate blocked total
    }

safeRate :: Int -> Int -> Double
safeRate _ 0 = 0.0
safeRate n d = fromIntegral n / fromIntegral d
