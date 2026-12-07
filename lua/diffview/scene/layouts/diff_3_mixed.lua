local async = require("diffview.async")
local Diff3 = require("diffview.scene.layouts.diff_3").Diff3
local oop = require("diffview.oop")

local await = async.await

local M = {}

---@class Diff3Mixed : Diff3
local Diff3Mixed = oop.create_class("Diff3Mixed", Diff3)

Diff3Mixed.name = "diff3_mixed"
Diff3Mixed.ribbon_pairs = { { "a", "c" } }

function Diff3Mixed:init(opt)
  self:super(opt)
end

---@override
---@param self Diff3Mixed
---@param pivot integer?
Diff3Mixed.create = async.void(function(self, pivot)
  await(self:create_wins(pivot, {
    { "b", "belowright sp" },
    { "a", "aboveleft vsp" },
    { "c", "aboveleft vsp" },
  }, { "a", "b", "c" }))
end)

M.Diff3Mixed = Diff3Mixed
return M
