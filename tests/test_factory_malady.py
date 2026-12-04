"""Exercise factory malady shutdown, cancellation and resume prevention."""
from pathlib import Path
import subprocess
import sys
import tempfile

source = (Path(__file__).resolve().parents[1] / "hub.luau").read_text(encoding="utf-8-sig")


def extract(start, end):
    offset = source.index(start)
    return source[offset:source.index(end, offset)]


program = r'''
local function setup()
    local attributes, listeners = {}, {}
    local player={GetAttribute=function(_,key)return attributes[key] end}
    function player:GetAttributeChangedSignal(key)
        return {Connect=function(_,fn)listeners[key]=fn;return {Disconnect=function()listeners[key]=nil end} end}
    end
    local Players={LocalPlayer=player}
    local os={time=function()return 1000 end}
    local saved, writes, releases, modes, questStops = nil, 0, 0, 0, 0
    local Hub={recovery={read=function()return saved end,write=function(value)saved=value;writes+=1 end},keep=function(c)return c end}
    local _G={__HumanHub=Hub}
    local Factory={running=false,gen=0,cycle=false,status="idle"}
    local Move={stop=function()releases+=1 end}
    local Quest={setEnabled=function(on)assert(not on);questStops+=1 end}
    Factory.onMode=function()modes+=1 end
''' + extract("local function setFactoryStatus(", "function Factory.seedOptions(") + extract(
    "local function factoryAlive(", "--// ===== 5. PATHFINDER"
) + extract("local function startFactory(resume)", "function Factory.setMode(") + r'''
    return {factory=Factory,attrs=attributes,listeners=listeners,alive=factoryAlive,start=startFactory,
        save=function(value)saved=value end,get=function()return saved,writes,releases,modes,questStops end}
end
local count=0
local function test(name,fn)fn();count+=1;print("PASS "..name)end
test("both harmful maladies stop all factory phases and release movement",function()
    for _,key in ipairs({"gem","punch"}) do
        for _,phase in ipairs({"harvest","pnb","plant","store","collect","grow"}) do
            local e=setup();local f=e.factory
            f.running=true;f.gen=4;f.cycle=true;f.harvest=true;f.plant=true;f.phase=phase
            e.save({mode="factory",world="TEST"});e.attrs.Malady=key;e.attrs.MaladyUntil=2000
            e.listeners.Malady()
            local saved,_,releases,modes,questStops=e.get()
            assert(not f.running and f.gen==5 and not f.cycle and not f.harvest and not f.plant)
            assert(f.phase=="idle" and releases==1 and modes==1 and questStops==1 and saved.world==nil)
            assert(f.status:find(key=="gem" and "Gem Cuts" or "Torn Punching Muscle",1,true))
        end
    end
end)
test("startup refuses an existing malady before any world or inventory actions",function()
    for _,key in ipairs({"gem","punch"}) do
        local e=setup();e.attrs.Malady=key;e.attrs.MaladyUntil=2000
        e.save({world="TEST"});assert(e.start()==false)
        local saved=e.get();assert(not e.factory.running and saved.world==nil)
    end
end)
test("a harmful malady cancels startup before the worker exists",function()
    local e=setup();local f=e.factory
    f.starting={};f.cycle=true;f.gen=2
    e.attrs.Malady="gem";e.attrs.MaladyUntil=2000;e.listeners.MaladyUntil()
    assert(not f.starting and not f.running and not f.cycle and f.gen==3)
    assert(f.status:find("Gem Cuts",1,true))
end)
test("either attribute replication order is detected",function()
    for _,first in ipairs({"Malady","MaladyUntil"}) do
        local e=setup();e.factory.running=true;e.factory.gen=1
        local second=first=="Malady" and "MaladyUntil" or "Malady"
        e.attrs[first]=first=="Malady" and "gem" or 2000;e.listeners[first]()
        assert(e.factory.running)
        e.attrs[second]=second=="Malady" and "gem" or 2000;e.listeners[second]()
        assert(not e.factory.running)
    end
end)
test("expired and unrelated maladies keep factory working",function()
    for _,key in ipairs({"chat","surgery","jump","unknown","gem","punch"}) do
        local e=setup();e.factory.running=true;e.factory.gen=1
        e.attrs.Malady=key;e.attrs.MaladyUntil=(key=="gem" or key=="punch") and 1000 or 2000
        e.listeners.Malady();assert(e.alive(1) and e.factory.running)
        local _,writes,releases=e.get();assert(writes==0 and releases==0)
    end
end)
test("action guard cancels before another step even before the event handler runs",function()
    local e=setup();e.factory.running=true;e.factory.gen=9
    e.attrs.Malady="punch";e.attrs.MaladyUntil=2000
    assert(not e.alive(9) and not e.factory.running and e.factory.gen==10)
    assert(not e.alive(9));local _,_,releases=e.get();assert(releases==1)
end)
test("pending factory recovery is cleared and curing cannot restart the stopped job",function()
    local e=setup();e.save({mode="factory",world="TEST",guardCheck=true})
    e.attrs.Malady="gem";e.attrs.MaladyUntil=2000;e.listeners.MaladyUntil()
    local saved=e.get();assert(saved.world==nil)
    e.attrs.Malady=nil;e.attrs.MaladyUntil=nil;e.listeners.Malady()
    assert(not e.factory.running)
    e.save({mode="dirt",world="TEST"});e.attrs.Malady="gem";e.attrs.MaladyUntil=2000
    e.listeners.Malady();saved=e.get();assert(saved.mode=="dirt" and saved.world=="TEST")
end)
print(string.format("PASS %d factory malady scenarios",count))
'''
with tempfile.TemporaryDirectory(prefix="humanhub-factory-malady-") as directory:
    path = Path(directory) / "test.luau"
    path.write_text(program, encoding="utf-8")
    result = subprocess.run([sys.argv[1], str(path)], capture_output=True, text=True)
    print(result.stdout, end="")
    if result.returncode:
        print(result.stderr, file=sys.stderr)
        raise SystemExit(result.returncode)
