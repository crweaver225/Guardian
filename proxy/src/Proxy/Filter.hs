module Proxy.Filter
  ( FilterRule (..)
  , runFilters
  ) where

import           Data.Aeson       (FromJSON (..), ToJSON (..), object, withObject,
                                   (.:), (.:?), (.!=), (.=))
import           Data.List        (find)
import           Data.Maybe       (maybeToList)
import           Data.Text        (Text)
import qualified Data.Text        as T
import           Text.Regex.TDFA  ((=~))

import           Proxy.Types      (FilterResult (..), ModelRequest (..), Verdict (..))

data FilterRule = FilterRule
  { ruleId            :: Text
  , rulePattern       :: Text
  , ruleAction        :: Verdict
  , ruleCaseSensitive :: Bool
  , ruleExemption     :: Maybe Text  -- if this pattern matches, skip the rule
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
    [ "id"             .= ruleId r
    , "pattern"        .= rulePattern r
    , "action"         .= ruleAction r
    , "case_sensitive" .= ruleCaseSensitive r
    ] <> maybeToList (("exemption" .=) <$> ruleExemption r)

-- | Run rules left-to-right. Block rules always take priority over Warn rules;
-- within each tier the first matching rule wins.
runFilters :: [FilterRule] -> ModelRequest -> FilterResult
runFilters rules req =
  case findFirst Block of
    Just r  -> FilterResult Block (Just (ruleId r)) (Just ("Blocked by rule: " <> ruleId r))
    Nothing -> case findFirst Warn of
      Just r  -> FilterResult Warn (Just (ruleId r)) (Just ("Warning from rule: " <> ruleId r))
      Nothing -> FilterResult Pass Nothing Nothing
  where
    findFirst action = find (\r -> ruleAction r == action && matches r) rules

    matches r =
      let target = T.unpack $ if ruleCaseSensitive r then prompt req else T.toLower (prompt req)
          pat    = T.unpack $ if ruleCaseSensitive r then rulePattern r else T.toLower (rulePattern r)
          exempt = maybe False (\ep ->
                     let epat = T.unpack $ if ruleCaseSensitive r then ep else T.toLower ep
                     in target =~ epat)
                   (ruleExemption r)
      in not exempt && target =~ pat
