"""Exercise real factory startup across yielding inventory and jump probes."""
from pathlib import Path
import subprocess
import sys
import tempfile

source = (Path(__file__).resolve().parents[1] / "hub.luau").read_text(encoding="utf-8-sig")


def extract(start, end):
    offset = source.index(start)
    return source[offset:source.index(end, offset)]


program = r'''
local function setup(pauseAt)
    local workers, writes, pause = 0, 0, pauseAt
    local Factory={running=false,gen=0,harvest=false,plant=false,cycle=false,seedId=4585}
    local Farm,PNB={running=false},{running=false}
    local Hub={recovery={write=function() writes+=1;return true end,arm=function()end}}
    local Move={stop=function()end}
    local W={name="PEPR",fg={}}
    local inv={count=function(_,id)return id==4584 and 200 or 149 end}
    local Bind={W=W,inv=inv,CT={},resolve=function()end,hit=function()end,setTile=function()end,
        state=function()return {x=21.5,y=49,grounded=true}end}
    local function checkpoint(where)
        if pause==where then pause=nil;coroutine.yield(where) end
    end
    Factory.syncInventory=function()checkpoint("inventory")end
    Factory.checkMalady=function()return false end
    local Path={standable=function()return true end,probeJump=function()checkpoint("jump");return true end}
    local Dig={protectedIds={}}
    local function selectedItemDefinition()return {kind="seed",name="Pepper Tree Seed",grow=105233}end
    local function findItemDB()return {[4584]={name="Pepper Tree",solid=false}}end
    local function standingFloor()return 49 end
    local function syncDropMemory()end
    local function factoryCount(i,id)return i:count(id)end
    local function factoryBaseDrops()return {}end
    local function log()end
    local function setFactoryStatus(message)Factory.status=message end
    local task={spawn=function()workers+=1 end}
''' + extract("function Factory.stop(", "function Factory.maladyReason(") + extract(
    "local function startFactory(resume)", "--// ===== 7a. AUTO SURGERY"
) + r'''
    return {f=Factory,start=startFactory,pending=function()return workers,writes end}
end
local function resume(thread)
    local ok,value=coroutine.resume(thread);assert(ok,tostring(value));return value
end
for _,pause in ipairs({"inventory","jump"}) do
    local e=setup(pause)
    local old=coroutine.create(function()e.f.setMode("harvest",true)end)
    assert(resume(old)==pause)
    assert(e.f.starting and not e.f.running)
    e.f.setMode("cycle",true)
    assert(e.f.running and e.f.cycle and not e.f.harvest and e.f.baseId==4584)
    resume(old)
    local workers=e.pending()
    assert(workers==1 and e.f.running and e.f.cycle and e.f.baseId==4584,
        "cancelled manual start cannot overwrite the current factory worker or its PNB block")
end
print("PASS switching to Factory during both startup yields leaves one worker and valid PNB data")
for _,pause in ipairs({"inventory","jump"}) do
    local e=setup(pause)
    local old=coroutine.create(function()e.f.setMode("cycle",true)end)
    resume(old);e.f.setMode("cycle",false);resume(old)
    local workers=e.pending()
    assert(workers==0 and not e.f.running and not e.f.starting and not e.f.cycle,
        "turning off while startup waits must prevent a late worker")
    e.f.setMode("cycle",true)
    assert(e.f.running and e.f.baseId==4584)
end
print("PASS stop during startup cancels late execution and allows a clean restart")
local e=setup("inventory")
e.f.harvest=true
local old=coroutine.create(function()assert(e.start())end)
resume(old)
local started,reason=e.start()
assert(not started and reason=="pending")
-- A restored mode can change while the inventory RPC is outstanding.
e.f.harvest=false;e.f.cycle=true
resume(old)
local workers=e.pending()
assert(workers==1 and e.f.baseId==4584 and e.f.baseLayer=="fg" and e.f.baseAtSelf==true)
assert(e.f.pairId==4584 and not e.f.starting)
print("PASS a mode restored during an RPC recomputes PNB metadata; duplicate starts are rejected")
'''
with tempfile.TemporaryDirectory(prefix="humanhub-factory-start-") as directory:
    path = Path(directory) / "start.luau"
    path.write_text(program, encoding="utf-8")
    result = subprocess.run([sys.argv[1], str(path)], capture_output=True, text=True)
    print(result.stdout, end="")
    if result.returncode:
        print(result.stderr, file=sys.stderr)
        raise SystemExit(result.returncode)
