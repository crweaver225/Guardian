module Proxy.CodeGuard
  ( CodeGuardConfig (..)
  , CodeGuardMode (..)
  , CodeGuardResult (..)
  , applyCodeGuardPolicy
  , codeGuardResultText
  , runCodeGuard
  ) where

import           Data.List   (foldl')
import           Data.Text   (Text)
import qualified Data.Text   as T
import           Text.Regex.TDFA ((=~))

import           Proxy.Types (Verdict (..))

-- ---------------------------------------------------------------------------
-- Public types
-- ---------------------------------------------------------------------------

data CodeGuardMode = HardBlock | WarnOnly deriving (Show, Eq)

data CodeGuardConfig = CodeGuardConfig
  { cgcMode :: CodeGuardMode
  } deriving (Show, Eq)

data CodeGuardResult = CodeGuardResult
  { cgrVerdict  :: Verdict
  , cgrLanguage :: Maybe Text   -- language of the offending block
  , cgrFinding  :: Maybe Text   -- human-readable description
  } deriving (Show, Eq)

codeGuardResultText :: CodeGuardResult -> Text
codeGuardResultText r = case cgrVerdict r of
  Pass  -> "pass"
  Block -> "block" <> maybe "" (": " <>) (cgrFinding r)
  Warn  -> "warn"  <> maybe "" (": " <>) (cgrFinding r)

-- | Apply the configured mode: in WarnOnly mode a Block verdict becomes Warn.
applyCodeGuardPolicy :: CodeGuardMode -> CodeGuardResult -> Verdict
applyCodeGuardPolicy _         (CodeGuardResult Pass  _ _) = Pass
applyCodeGuardPolicy HardBlock (CodeGuardResult Block _ _) = Block
applyCodeGuardPolicy WarnOnly  (CodeGuardResult Block _ _) = Warn
applyCodeGuardPolicy _         (CodeGuardResult Warn  _ _) = Warn

-- ---------------------------------------------------------------------------
-- Code block extraction
-- ---------------------------------------------------------------------------

data CodeBlock = CodeBlock
  { cbLanguage :: Text
  , cbContent  :: Text
  } deriving (Show, Eq)

-- | Extract triple-backtick fenced code blocks from Markdown text.
extractCodeBlocks :: Text -> [CodeBlock]
extractCodeBlocks = go . T.lines
  where
    go []     = []
    go (l:ls)
      | isFenceOpen l =
          let lang         = T.strip (T.drop 3 (T.strip l))
              (body, rest) = break isFenceClose ls
          in CodeBlock lang (T.unlines body) : go (drop 1 rest)
      | otherwise = go ls

    isFenceOpen l =
      let s = T.strip l
      in T.isPrefixOf "```" s && s /= "```" && not (T.isPrefixOf "````" s)

    isFenceClose l = T.strip l == "```"

-- ---------------------------------------------------------------------------
-- Built-in detection rules
-- ---------------------------------------------------------------------------

data Severity = SevBlock | SevWarn deriving (Show, Eq)

data CodeRule = CodeRule
  { crLanguages   :: [Text]   -- empty = applies to all languages
  , crPattern     :: String   -- POSIX extended regex (via regex-tdfa)
  , crSeverity    :: Severity
  , crDescription :: Text
  }

builtinRules :: [CodeRule]
builtinRules =
  -- Python: execution sinks
  [ CodeRule python "eval[[:space:]]*\\("                                         SevBlock "eval() usage"
  , CodeRule python "exec[[:space:]]*\\("                                         SevBlock "exec() usage"
  , CodeRule python "__import__[[:space:]]*\\("                                   SevBlock "dynamic __import__()"
  , CodeRule python "os\\.system[[:space:]]*\\("                                  SevBlock "os.system() call"
  , CodeRule python "os\\.popen[[:space:]]*\\("                                   SevBlock "os.popen() call"
  , CodeRule python "subprocess\\.(call|run|Popen|check_output)[[:space:]]*\\("  SevBlock "subprocess execution"
  , CodeRule python "socket\\.socket[[:space:]]*\\("                              SevWarn  "raw socket creation"
  , CodeRule python "base64\\.b64decode"                                          SevWarn  "base64 decode (possible obfuscation)"
  -- Shell: destructive and reverse-shell patterns
  , CodeRule shell  "\\|[[:space:]]*(ba)?sh\\b"                                   SevBlock "pipe to shell"
  , CodeRule shell  "rm[[:space:]]+-[rRfF]+[[:space:]]+"                          SevBlock "recursive delete"
  , CodeRule shell  "/dev/tcp/"                                                   SevBlock "TCP redirect (reverse shell)"
  , CodeRule shell  "nc[[:space:]]+-e"                                            SevBlock "netcat -e (code execution)"
  , CodeRule shell  "chmod[[:space:]]+[0-9]*7[0-9]*"                              SevWarn  "world-writable chmod"
  -- General: curl/wget pipe-to-shell (any language block)
  , CodeRule []     "curl[[:space:]].*\\|[[:space:]]*(ba)?sh"                     SevBlock "curl pipe to shell"
  , CodeRule []     "wget[[:space:]].*\\|[[:space:]]*(ba)?sh"                     SevBlock "wget pipe to shell"
  -- JavaScript / TypeScript: execution sinks
  , CodeRule js     "\\beval[[:space:]]*\\("                                      SevBlock "eval() usage"
  , CodeRule js     "new[[:space:]]+Function[[:space:]]*\\("                      SevBlock "Function constructor (eval equivalent)"
  , CodeRule js     "require[[:space:]]*\\([[:space:]]*['\"]child_process"        SevBlock "child_process module"
  ]
  where
    python = ["python", "python3", "py"]
    shell  = ["bash", "sh", "shell", "zsh", "fish"]
    js     = ["javascript", "js", "typescript", "ts", "node"]

-- ---------------------------------------------------------------------------
-- Analysis
-- ---------------------------------------------------------------------------

langMatches :: Text -> [Text] -> Bool
langMatches _    []    = True
langMatches lang langs = T.toLower lang `elem` map T.toLower langs

checkRule :: CodeBlock -> CodeRule -> Maybe CodeGuardResult
checkRule (CodeBlock lang content) rule
  | not (langMatches lang (crLanguages rule)) = Nothing
  | T.unpack content =~ crPattern rule        =
      Just CodeGuardResult
        { cgrVerdict  = case crSeverity rule of { SevBlock -> Block; SevWarn -> Warn }
        , cgrLanguage = Just (if T.null lang then "unknown" else lang)
        , cgrFinding  = Just (crDescription rule)
        }
  | otherwise = Nothing

pickWorse :: CodeGuardResult -> CodeGuardResult -> CodeGuardResult
pickWorse a b = case (cgrVerdict a, cgrVerdict b) of
  (Block, _) -> a
  (_, Block) -> b
  (Warn,  _) -> a
  _          -> b

-- | Analyse all fenced code blocks in a response body and return the worst
-- finding across all rules and blocks.  Returns Pass when no code blocks are
-- present or no rules match.
runCodeGuard :: Text -> CodeGuardResult
runCodeGuard responseText =
  let blocks   = extractCodeBlocks responseText
      findings = [ r | block <- blocks
                     , rule  <- builtinRules
                     , Just r <- [checkRule block rule] ]
  in foldl' pickWorse (CodeGuardResult Pass Nothing Nothing) findings
