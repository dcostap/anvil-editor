-- mod-version:3
local syntax = require "core.syntax"

syntax.add {
  name = "Diff",
  files = { "%.diff$", "%.patch$" },
  headers = "^diff %-%-git ",
  patterns = {
    { pattern = "^diff .*",       type = "keyword"  },
    { pattern = "^index .*",      type = "comment"  },
    { pattern = "^%+%+%+ .*",     type = "keyword"  },
    { pattern = "^%-%-%- .*",     type = "keyword"  },
    { pattern = "^@@.*",          type = "function" },
    { pattern = "^%+.*",          type = "diff.insert" },
    { pattern = "^%-.*",          type = "diff.delete" },
    { pattern = "^.+",            type = "normal"   },
  },
  symbols = {},
}
