"""Check source selection, world transfer checkpoints and warehouse drops with a fake server."""
from pathlib import Path
import subprocess
import sys
import tempfile

source = (Path(__file__).resolve().parents[1] / "hub.luau").read_text(encoding="utf-8-sig")
module = source.split("-- ---- Auto Bahan Toko ----", 1)[1].split("--// ===== CLONE WORLD =====", 1)[0]
prelude = r'''
local function make(name, owner, initial, fg, bg)
    local clock, saved, requests = 100, nil, {}
    local os = {clock = function() return clock end, time = function() return math.floor(clock) end}
    local Hub = {dead = false, ssp = {running = false}, recovery = {}}
    function Hub.recovery.read() return saved end
    function Hub.recovery.write(job) saved = job.world and table.clone(job) or nil; return true end
    function Hub.recovery.arm() Hub.recovery.queued = true end
    local queue_on_teleport = function() end
    local function getgenv() return {} end
    local task = {spawn = function(fn) fn() end, wait = function(delay) clock += delay or 0.02 end}
    local Farm, PNB, Factory, Surgery = {}, {}, {}, {}
    local Move = {stop = function() end, release = function() end}
    local Players = {LocalPlayer = {UserId = 123}}
    local state = {x = 0.5, y = 2.999, active = true, grounded = true, facing = 1}
    local baseline = table.clone(initial)
    local inv = {}
    function inv:count(id) return initial[id] or 0 end
    function inv:room(id) return 200 - self:count(id) end
    local W = {name = name, lock = owner and {owner = owner} or nil, fg = {[2] = fg}, bg = {[2] = bg},
        areas = {mayBuild = function(_, x) return x ~= 5 end}, displayHere = function() return false end}
    function W.call(action)
        assert(action == "GetInventory")
        local slots = {}
        for id, count in pairs(initial) do if count > 0 then slots[#slots+1] = {id, count} end end
        return {slots = slots}
    end
    local context = {px = 0.5, py = 2.999, facing = 1, invUI = {}}
    local dropAllowed = true
    function context.invUI.canDrop() return dropAllowed end
    function context.invUI.onDrop(id, amount)
        assert(name == "GUDANG" and initial[id] >= amount)
        initial[id] -= amount
        requests[#requests+1] = {"drop", id, amount}
        W.lastDropAt = clock
    end
    function context.exitWorld() Hub.dead = true; requests[#requests+1] = {"exit"} end
    local Bind = {W = W, inv = inv, context = context, resolve = function() return true end,
        state = function() return state end}
    local function worldPickerVisible() return false end
    local function worldAuthority(world, userId) return world.lock and world.lock.owner == userId end
    local function standingFloor(s) return math.floor(s.y) + 1 end
    local function centerOnTile() return true end
    local function selectedItemDefinition() return {grow = 60} end
    local function factoryTreeRipe(_, x) return x ~= 6 end
    local function keyOf(x, y) return x .. "," .. y end
    local function factoryBaseDrops() return {} end
    local Path = {clearEdges = function() end, explore = function() return {} end}
    function Path.moveTo(x, y) state.x, state.y, context.px = x + 0.5, y + 0.999, x + 0.5; return true end
    local Clear = {}
    function Clear.layer(world, x, y)
        if world.fg[y][x] ~= 0 then return "fg" end
        if world.bg[y][x] ~= 0 then return "bg" end
    end
    function Clear.target(world, _, blocked, _, layerAt)
        for x = 0, 6 do
            if not blocked[keyOf(x, 2)] and layerAt(world, x, 2) then
                return {x = x, y = 2, standX = x, standY = 2}
            end
        end
    end
    function Clear.work(world, target, _, layerAt)
        local layer = layerAt(world, target.x, target.y)
        assert(layer)
        requests[#requests+1] = {"break", world[layer][target.y][target.x]}
        world[layer][target.y][target.x] = 0
        return true
    end
    local function collectDropsAtTile(_, _, _, _, _, _, expected, _, wanted)
        assert(wanted[expected] and not wanted[380] and not wanted[381])
        initial[expected] = inv:count(expected) + 1
    end
    local controls, status = {}, ""
    local farmTab = {Section = function()
        return {
            Paragraph = function() return {SetDesc = function(_, message) status = message end} end,
            Input = function(_, option) controls.input = option.Callback end,
            Button = function(_, option) controls.mark = option.Callback end,
            Toggle = function(_, option)
                controls.toggle = option.Callback
                return {Value = false, Set = function(self, on) self.Value = on end}
            end,
        }
    end}
'''
checks = r'''
    return {materials = Hub.materials, controls = controls, calls = requests, inv = initial, fg = fg, bg = bg,
        saved = function() return saved end, status = function() return status end,
        denyDrop = function() dropAllowed = false end}
end
local function grid() return {[0]=0,0,0,0,0,0,0} end
local inv = {[2]=12,[18]=1}
local shelf = make("GUDANG",123,inv,grid(),grid())
shelf.controls.mark()
shelf.controls.input(" sumber1, GUDANG, SUMBER2 sumber1 ")
shelf.controls.toggle(true)
local trip = shelf.saved()
assert(trip.mode=="materials" and trip.world=="SUMBER1" and #trip.sources==2 and trip.baseline["2"]==12)
local source = make("SUMBER1",123,inv,{[0]=2,10,4,6,0,2,5},{[0]=0,0,0,14,14,0,0})
source.materials.resume(trip)
trip = source.saved()
assert(trip.delivering and trip.world=="GUDANG" and trip.index==2)
assert(inv[2]==13 and inv[5]==1 and inv[10]==1 and inv[14]==1)
assert(source.fg[3]==6 and source.bg[3]==14 and source.fg[5]==2 and source.fg[6]==5)
local refused = make("GUDANG",123,inv,grid(),grid())
refused.denyDrop()
refused.materials.resume(table.clone(trip))
assert(#refused.calls==0 and inv[2]==13 and refused.status():find("drop",1,true))
local drop = make("GUDANG",123,inv,grid(),grid())
drop.materials.resume(trip)
trip = drop.saved()
assert(trip.world=="SUMBER2" and not trip.delivering and trip.delivered==4)
assert(inv[2]==12 and inv[18]==1 and inv[5]==0 and inv[10]==0 and inv[14]==0)
local denied = make("SUMBER2",321,inv,{[0]=2,0,0,0,0,0,0},grid())
denied.materials.resume(trip)
assert(denied.fg[0]==2 and #denied.calls==0 and denied.status():find("1 world dilewati",1,true))
print("PASS multi-world checkpoints, material IDs, protected tiles, denied drops and source access")

local nearlyFull = {[2]=199}
local first = make("GUDANG",123,nearlyFull,grid(),grid())
first.controls.mark(); first.controls.input("SUMBER1"); first.controls.toggle(true)
local second = make("SUMBER1",nil,nearlyFull,{[0]=2,2,0,0,0,2,0},grid())
second.materials.resume(first.saved())
trip = second.saved()
assert(trip.delivering and trip.index==1 and nearlyFull[2]==200 and second.fg[1]==2)
print("PASS an unlocked world is accepted, and a full stack keeps that source in the queue")

local unlocked = make("SUMBER1",nil,{[2]=0},{[0]=0,0,0,0,0,2,0},grid())
unlocked.materials.resume({mode="materials", world="SUMBER1", warehouse=trip.warehouse,
    sources={"SUMBER1"}, index=1, baseline={["2"]=0,["5"]=0,["10"]=0,["14"]=0}})
assert(unlocked.fg[5]==2 and #unlocked.calls==0, "unlocked worlds still honor native tile access")
local unlockedWarehouse = make("GUDANG",nil,nearlyFull,grid(),grid())
unlockedWarehouse.controls.mark()
assert(not unlockedWarehouse.materials.warehouse, "an unlocked world is not accepted as a warehouse")
print("PASS protected tiles in unlocked sources and unlocked warehouse refusal")
'''
with tempfile.TemporaryDirectory(prefix="humanhub-materials-") as directory:
    path = Path(directory) / "materials.luau"
    path.write_text(prelude + module + checks, encoding="utf-8")
    result = subprocess.run([sys.argv[1], str(path)], capture_output=True, text=True)
    print(result.stdout, end="")
    if result.returncode:
        print(result.stderr, file=sys.stderr)
        raise SystemExit(result.returncode)
