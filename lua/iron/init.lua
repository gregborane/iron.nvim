-- luacheck: globals unpack vim

local core = require("iron.core")

local iron = {
  -- Will eventually be removed
  config = require("iron.config"),
  -- Most likely shouldn't be exposed here
  ll = require("iron.lowlevel"),
  core = core,
  setup = core.setup
}

return iron
