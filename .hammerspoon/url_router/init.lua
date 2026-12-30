local ardia = require("lib.ardia")
local notion = require("lib.url_adapters.notion")
local router = require("lib.url_router")

local workspace = notion.workspace({ lookup = true })
local notionLinks = router.by(workspace, { ["sieve-data"] = ardia("Work") }, ardia("Personal"))

return router.install({
  { host = "notion.so", open = notionLinks },
  { host = "notion.com", open = notionLinks },
})
