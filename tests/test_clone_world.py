"""Exercise the actual Clone World model and worker with native adapters mocked."""
from pathlib import Path
import subprocess
import sys
import tempfile

text = (Path(__file__).resolve().parents[1] / "hub.luau").read_text(encoding="utf-8-sig")
section = text.split("--// ===== CLONE WORLD =====", 1)[1].split("--// ===== END CLONE WORLD =====", 1)[0]
model = section.split("-- CLONE MODEL START", 1)[1].split("\n", 1)[1].split("-- CLONE MODEL END", 1)[0]
prelude = r'''
local tests=0
local function test(name,fn)fn();tests+=1;print("PASS "..name)end
local Clone={}
local Dig={protectedIds={[6]=true,[8]=true,[242]=true}}
local items={
    [2]={name="Dirt",solid=true},[4]={name="Lava",solid=true},[10]={name="Rock",solid=true},
    [14]={name="Cave",background=true},[15]={name="Cave Seed",kind="seed"},
    [6]={name="Main Door"},[8]={name="Bedrock",solid=true},[242]={name="World Lock"},
    [202]={name="Area",area=true},[206]={name="Huge Lock",area=true},[999]={name="Other Lock",lock=true},
    [100]={name="Blue Block",solid=true},[102]={name="Red Block",solid=true},
    [104]={name="Window",background=true},[106]={name="White Block",solid=true},
    [108]={name="Another Window",background=true},[110]={name="Seed",kind="seed"},
    [112]={name="Hat",kind="clothes"},[114]={name="Fist",kind="tool"},
    [20]={name="Sign",sign=true,solid=false},[22]={name="Street Sign",sign=true,solid=false},
    [12]={name="Door",door=true},[1684]={name="Path Marker",door=true,idOnly=true},
    [762]={name="Password Door",door=true,passDoor=true},[1682]={name="Gateway",door=true,gateway=true},
}
local function world(name)
    local w={name=name or "SOURCE",w=8,h=6,fg={},bg={},signs={},flips={fg={},bg={}}}
    for y=0,w.h-1 do w.fg[y]={};w.bg[y]={} end
    return w
end
'''
checks = r'''
local source=world()
source.fg[1]={[0]=2,[1]=4,[2]=10,[3]=15,[4]=110,[5]=6,[6]=8,[7]=242}
source.bg[1][0]=14
source.fg[2]={[0]=100,[1]=102,[2]=20,[3]=12,[4]=1684,[5]=1682,[6]=202,[7]=999}
source.bg[2][0]=104
source.signs[2*8+2]="hello `2world"
source.flips.fg[2*8]=true
local s=Clone.capture(source,items,true)
test("scan excludes natural blocks, every tree and protected world structures",function()
    assert(#s.tiles==7 and s.ignored==11 and s.source=="SOURCE")
    for _,t in ipairs(s.tiles)do assert(t.id~=2 and t.id~=110 and t.id~=242)end
    assert(Clone.validate(s,{},items))
end)
test("scan keeps fg and bg separately, flips and owner sign text",function()
    local layers={}
    for _,t in ipairs(s.tiles)do
        layers[t.id]=t.layer
        if t.id==100 then assert(t.flip)end
        if t.id==20 then assert(t.meta.text==source.signs[18])end
    end
    assert(layers[100]=="fg" and layers[104]=="bg")
    local visitor=Clone.capture(source,items,false)
    for _,t in ipairs(visitor.tiles)do assert(not t.meta)end
end)
test("snapshot is detached from later grid and sign changes",function()
    source.fg[2][0]=106;source.signs[18]="changed"
    assert(s.tiles[2].id==100)
    for _,t in ipairs(s.tiles)do if t.meta then assert(t.meta.text=="hello `2world")end end
end)
test("plan counts whole design outside target and subtracts matching target tiles",function()
    local p=Clone.plan(s,{},nil,{[100]=1},items)
    assert(p.total==7 and p.matched==0 and #p.tasks==7 and p.missing==6)
    local target=world("TARGET");target.fg[2][0]=100;target.bg[2][0]=104;target.flips.fg[16]=true
    p=Clone.plan(s,{},target,{},items)
    assert(p.matched==2 and #p.tasks==5 and p.missing==5)
end)
test("same item with a different orientation needs rebuilding instead of a false match",function()
    local target=world("TARGET");target.fg[2][0]=100
    local p=Clone.plan(s,{},target,{[100]=1},items)
    assert(p.matched==0 and p.conflicts==1)
    target.flips.fg[16]=true
    p=Clone.plan(s,{},target,{[100]=1},items)
    assert(p.matched==1 and p.conflicts==0)
end)
test("replacement demand aggregates without spending the same inventory twice",function()
    local p=Clone.plan(s,{["100"]=106,["102"]=106},nil,{[106]=1},items)
    for _,r in ipairs(p.rows)do if r.id==106 then assert(r.needed==2 and r.have==1 and r.missing==1)end end
    assert(Clone.validate(s,{["100"]=106},items))
end)
test("replacement rejects seeds, clothes, tools, locks and wrong layer",function()
    for _,id in ipairs({110,112,114,242,202,999,104})do assert(not Clone.validate(s,{["100"]=id},items))end
    assert(Clone.validate(s,{["104"]=108},items))
    assert(not Clone.validate(s,{["9999"]=100},items))
end)
test("import rejects duplicate coordinates, out of bounds and unowned metadata",function()
    local t=s.tiles[1];s.tiles[#s.tiles+1]=t;assert(not Clone.validate(s,{},items));table.remove(s.tiles)
    local x=t.x;t.x=8;assert(not Clone.validate(s,{},items));t.x=x
    s.ownerMetadata=false;assert(not Clone.validate(s,{},items));s.ownerMetadata=true
    assert(not Clone.validate(s,"bad",items));assert(Clone.validate(s,{},items))
end)
test("obstacle report distinguishes occupied and protected tiles",function()
    local target=world("TARGET");target.fg[2][0]=2;target.fg[2][1]=8
    local p=Clone.plan(s,{},target,{},items)
    assert(p.conflicts==2 and p.protected==1)
end)
test("door and gateway payloads retain text and reroute only internal source links",function()
    local t={id=12,meta={kind="door",data={label="test",dest="source:ROOM",id="ROOM",public=false}}}
    local remote,data=Clone.payload(t,12,items,"SOURCE","TARGET")
    assert(remote=="EditDoor" and data.dest=="TARGET:ROOM" and data.id=="ROOM" and not data.public)
    assert(t.meta.data.dest=="source:ROOM")
    assert(Clone.destination(":ROOM","SOURCE","TARGET")==":ROOM")
    assert(Clone.destination("OTHER:ROOM","SOURCE","TARGET")=="OTHER:ROOM")
    local g={id=1682,meta={kind="gateway",data={s1="story",b1="Go",t1="SOURCE:ROOM"}}}
    local r,d=Clone.payload(g,1682,items,"SOURCE","TARGET")
    assert(r=="EditDoor" and d.t1=="TARGET:ROOM" and d.b1=="Go" and d.s1=="story")
end)
test("incompatible replacement drops metadata; sign variants keep text",function()
    local t={id=20,meta={kind="sign",text="hello"}}
    local r,d=Clone.payload(t,22,items,"SOURCE","TARGET");assert(r=="EditSign" and d=="hello")
    assert(not Clone.payload(t,100,items,"SOURCE","TARGET"))
    local door={id=762,meta={kind="door",data={pass="abc"}}}
    assert(not Clone.payload(door,12,items,"SOURCE","TARGET"))
    assert(not Clone.payload(door,1682,items,"SOURCE","TARGET"))
end)
local function entranceSource()
    local w=world()
    w.fg[3][3]=6;w.fg[2][3]=206
    w.fg[3][2]=100;w.bg[3][2]=104;w.fg[3][4]=12
    w.fg[2][2]=106;w.fg[1][6]=102
    local area={x=3,y=2,tiles={19,26,28}}
    w.areas={holder=function(x,y)
        for _,cell in ipairs(area.tiles)do if x==cell%8 and y==math.floor(cell/8)then return area end end
    end}
    return w,area
end
test("Huge Lock touching a fixed Main Door records exact native coverage",function()
    local w=entranceSource();assert(w.areas.holder(3,3)==nil)
    local s=Clone.capture(w,items,true)
    assert(s.version==2 and s.mainDoorArea.doorX==3 and s.mainDoorArea.lockX==3 and #s.mainDoorArea.cells==3)
    assert(Clone.validate(s,{},items))
end)
test("only native HL cells move with destination door on both axes and layers",function()
    local w=entranceSource();local s=Clone.capture(w,items,true)
    local target=world("TARGET");target.fg[4][5]=6
    local l=assert(Clone.layout(s,target));assert(l.dx==2 and l.dy==1 and l.shifted==3)
    for _,t in ipairs(l.tiles)do
        if t.id==100 or t.id==104 then assert(t.x==4 and t.y==4)
        elseif t.id==12 then assert(t.x==6 and t.y==4)
        elseif t.id==106 then assert(t.x==2 and t.y==2,"holes in the native area must stay fixed")
        elseif t.id==102 then assert(t.x==6 and t.y==1)end
    end
    for _,t in ipairs(s.tiles)do assert(t.y~=4,"projection cannot mutate saved source coordinates")end
    target.fg[4][4]=100;target.bg[4][4]=104
    local p=Clone.plan(s,{},target,{},items);assert(p.matched==2 and p.layout.shifted==3)
end)
test("no HL, another lock type and a distant HL all keep original coordinates",function()
    for _,variant in ipairs({"none","small","distant"})do
        local w=entranceSource()
        if variant=="none" then w.areas.holder=function()return nil end
        elseif variant=="small" then w.fg[2][3]=202
        else w.fg[0][0]=206;w.areas.holder=function(x,y)return x==0 and y==0 and {x=0,y=0,tiles={0}} or nil end end
        local s=Clone.capture(w,items,true);assert(not s.mainDoorArea)
        local target=world("TARGET");target.fg[4][5]=6
        local l=Clone.layout(s,target);assert(l.dx==0 and l.dy==0 and l.shifted==0)
        for i,t in ipairs(l.tiles)do assert(t.x==s.tiles[i].x and t.y==s.tiles[i].y)end
    end
end)
test("two touching HLs are ambiguous rather than moving an arbitrary region",function()
    local w,area=entranceSource();w.fg[3][5]=206
    local holder=w.areas.holder
    w.areas.holder=function(x,y)if x==3 and y==4 then return {x=5,y=3,tiles={29,35}}end;return holder(x,y)end
    assert(not pcall(Clone.capture,w,items,true))
end)
test("out of bounds, overlap with fixed design and missing target door block the whole plan",function()
    local s=Clone.capture(entranceSource(),items,true)
    local target=world("TARGET");target.fg[5][7]=6
    local p=Clone.plan(s,{},target,{},items);assert(p.error and p.error:find("batas"))
    target=world("TARGET");p=Clone.plan(s,{},target,{},items);assert(p.error and p.error:find("Main Door"))
    target.fg[3][3]=6;target.fg[4][5]=6
    p=Clone.plan(s,{},target,{},items);assert(p.error and p.error:find("satu"))
    target=world("TARGET");target.fg[4][5]=6
    s.tiles[#s.tiles+1]={x=4,y=4,layer="fg",id=102}
    p=Clone.plan(s,{},target,{},items);assert(p.error and p.error:find("bertabrakan"))
end)
test("import rejects old snapshots and malformed Main Door areas",function()
    local s=Clone.capture(entranceSource(),items,true)
    s.version=1;local ok,reason=Clone.validate(s,{},items);assert(not ok and reason:find("Scan ulang"));s.version=2
    local a=s.mainDoorArea
    a.lockId=202;assert(not Clone.validate(s,{},items));a.lockId=206
    a.cells[#a.cells+1]=a.cells[1];assert(not Clone.validate(s,{},items));table.remove(a.cells)
    a.cells={19};a.doorX=7;a.doorY=5;assert(not Clone.validate(s,{},items))
end)
'''
# The same complete section is loaded for integration with deterministic adapters.
runtime = r'''
local function environment()
    local env={};setmetatable(env,{__index=getfenv()})
    local W=world("TARGET");W.lock={owner=1};W.areas={mayBuild=function()return true end,holder=function()return nil end}
    local queued,widgets={},{}
    local function widget(opts)
        local w={Value=opts.Value,Desc=opts.Desc,opts=opts}
        function w:SetDesc(s)self.Desc=s end
        function w:Refresh()self.refreshes=(self.refreshes or 0)+1 end
        function w:Select(value)self.Value=value;if opts.Callback then opts.Callback(value)end end
        function w:Set(value)self.Value=value;if opts.Callback then opts.Callback(value)end end
        widgets[opts.Title]=w;return w
    end
    local container={}
    for _,key in ipairs({"Paragraph","Button","Input","Dropdown","Toggle"})do container[key]=function(_,opts)return widget(opts)end end
    container.Section=function()return container end
    local h={ui={},onUnload=function()end}
    env.Hub=h;env.Window={Tab=function()return container end}
    env.Players={LocalPlayer={UserId=1}}
    env.game={GetService=function()return {JSONEncode=function()return "json"end,
        JSONDecode=function(_,value)
            if value:find("scaffolds-",1,true)then return env.records or {}end
            return {design=h.clone.snapshot,mapping={},target="TARGET"}
        end}end}
    env.readfile=function(path)return path end
    env.getgenv=function()return {}end
    env.writefile=function()end
    env.log=function()end
    local clock=0
    env.placeTimes={}
    env.os={time=os.time,clock=function()return clock end}
    env.task={spawn=function(fn)table.insert(queued,coroutine.create(fn))end,
        wait=function(t)clock+=t or .01;coroutine.yield()end}
    env.Dig={protectedIds=Dig.protectedIds,isProtected=function(id)return id==8 or id==6 or id==242 end}
    env.Farm={};env.PNB={};env.Factory={};env.Surgery={};env.Guard={}
    local state={active=true,grounded=true,x=1.5,y=3}
    local localN=10
    local inv={slots={{id=100,n=10}},select=function()end,remove=function(_,_,n)localN-=n end}
    env.Bind={W=W,inv=inv,solid=function()return false end,context={Items=items,inReach=function()return true end},resolve=function()end,state=function()return state end}
    env.findItemDB=function()return items end
    env.worldPickerVisible=function()return false end
    env.worldAuthority=function(w)return w.lock and w.lock.owner==1 end
    env.Move={stop=function()end,release=function()end}
    local serverN,places,edits,clears=10,0,0,0
    W.call=function(remote,x,y,payload)
        if remote=="GetInventory" then return {slots=serverN>0 and {{100,serverN}} or {}}end
        if remote=="EditSign" then W.signs[y*W.w+x]=payload;edits+=1 end
    end
    env.Bind.setTile=function(layer,x,y,id,localOnly,flip,sendOnly)
        if localOnly then W[layer][y][x]=id;return end
        assert(sendOnly==true,"builder must wait for server echo instead of updating tiles optimistically")
        table.insert(env.placeTimes,clock)
        places+=1
        if not env.reject then if not env.noEcho then W[layer][y][x]=id end;serverN-=1 end
    end
    env.keyOf=function(x,y)return y*1000+x end
    env.Path={clearEdges=function()end,explore=function()
        local d={};for y=0,4 do for x=0,7 do d[y*1000+x]=1 end end;return d
    end,standable=function()return true end,moveTo=function()return true end}
    env.Clear={work=function(_,t,alive,layerAt)
        clears+=1;W[layerAt(W,t.x,t.y)][t.y][t.x]=0;return true
    end}
    local chunk=assert(loadstring(SECTION));setfenv(chunk,env);chunk()
    local c=h.clone;c.target="TARGET";c.manualMovement=false
    c.snapshot=c.capture((function()local w=world();w.fg[2][2]=100;return w end)(),items,true)
    local function drain(limit)
        for _=1,limit or 1000 do
            local live=false
            for _,thread in ipairs(queued)do
                if coroutine.status(thread)~="dead" then local ok,err=coroutine.resume(thread);assert(ok,err);live=true end
            end
            if not live then return end
        end
        error("test queue did not finish")
    end
    return {c=c,W=W,env=env,hub=h,drain=drain,widgets=widgets,step=function()
        for _,thread in ipairs(queued)do if coroutine.status(thread)~="dead" then local ok,err=coroutine.resume(thread);assert(ok,err)end end
    end,counts=function()return places,edits,clears end,stock=function(n)serverN=n end}
end
test("native Ring of Range expands candidate positions beyond two tiles",function()
    for _,range in ipairs({2.5,5.5})do
        local e=environment();e.c.snapshot.tiles[1].x=5
        e.env.Bind.context.invUI={buildRange=function()return range end}
        e.env.Path.explore=function()return {[2000]=0}end
        e.c.start();e.drain()
        assert(e.counts()==(range==5.5 and 1 or 0))
    end
end)
test("manual auto place never calls movement or path search and waits outside reach",function()
    local e=environment();e.c.manualMovement=true
    e.env.Path.moveTo=function()error("manual mode moved")end
    e.env.Path.explore=function()error("manual mode searched paths")end
    e.env.Move.release=function()error("manual mode released user input")end
    e.env.Move.stop=function()error("manual mode stopped user input")end
    e.env.Bind.context.inReach=function()return false end
    e.c.start();e.step();e.step();e.step()
    assert(e.c.running and e.counts()==0)
    e.env.Bind.context.inReach=function()return true end
    e.drain()
    assert(not e.c.running and e.counts()==1 and e.c.status:find("Semua blok desain"))
end)
test("placement respects native action cooldown and Stop while waiting",function()
    local e=environment();e.c.manualMovement=true;e.W.actAt=1
    e.c.start();e.drain()
    assert(e.counts()==1 and e.env.placeTimes[1]>=1.015)
    e=environment();e.c.manualMovement=true;e.W.actAt=20
    e.c.start();for _=1,5 do e.step()end
    e.c.stop("manual");e.drain()
    assert(e.counts()==0)
end)
test("moving away during action cooldown postpones rather than placing out of reach",function()
    local e=environment();e.c.manualMovement=true;e.W.actAt=.3
    e.c.start();for _=1,4 do e.step()end
    e.env.Bind.context.inReach=function()return false end
    for _=1,40 do e.step()end
    assert(e.counts()==0 and e.c.running)
    e.env.Bind.context.inReach=function()return true end;e.drain()
    assert(e.counts()==1)
end)
test("unreachable design never adds new Dirt even when inventory has Dirt",function()
    local e=environment();e.c.snapshot.tiles[1].x=1;e.c.snapshot.tiles[1].y=0
    e.W.call=function()return {slots={{100,10},{2,48}}}end
    e.env.Path.explore=function()return {[4000]=0}end
    e.c.start();e.drain()
    assert(e.counts()==0 and not e.c.running and #e.c.scaffolds==0)
end)
test("cleanup removes only recorded Dirt, leaving natural Dirt and incomplete design intact",function()
    local e=environment();e.env.records={{x=0,y=2}}
    e.W.fg[2][0]=2;e.W.fg[2][6]=2
    e.env.Dig.punch=function(x,y)assert(x==0 and y==2);e.W.fg[y][x]=0 end
    e.c.cleanupOnly=true;e.c.start();e.drain()
    assert(e.W.fg[2][0]==0 and e.W.fg[2][6]==2 and e.counts()==0 and #e.c.scaffolds==0)
    assert(e.c.status:find("bersih") and not e.c.status:find("Clone selesai"))
end)
test("worker refuses source world and wrong destination without writes",function()
    for _,name in ipairs({"SOURCE","OTHER"})do local e=environment();e.W.name=name;e.c.start();e.drain();assert(e.counts()==0 and not e.c.running)end
end)
test("worker refuses non-owned destination and waits for stock before clearing",function()
    local e=environment();e.W.lock.owner=2;e.c.start();e.drain();assert(e.counts()==0)
    e=environment();e.stock(0);e.W.fg[2][2]=2;e.c.replaceOccupied=true;e.c.start()
    for _=1,60 do e.step()end
    local places,edits,clears=e.counts();assert(places==0 and clears==0)
    assert(e.c.running and e.c.status:find("menunggu barang"))
    e.c.stop("manual");e.drain();assert(not e.c.running)
end)

test("partial stock builds available tiles and resumes missing tiles after refill",function()
    for _,manual in ipairs({false,true})do
        local e=environment();e.c.manualMovement=manual;e.stock(1)
        table.insert(e.c.snapshot.tiles,{layer="fg",x=3,y=2,id=100})
        e.c.start();for _=1,100 do e.step()end
        assert(e.c.running and e.counts()==1 and e.c.status:find("menunggu barang"),e.c.status)
        e.stock(1);e.drain()
        assert(e.counts()==2 and e.W.fg[2][2]==100 and e.W.fg[2][3]==100)
        assert(not e.c.running and e.c.status:find("selesai"),e.c.status)
    end
end)

test("missing item type does not prevent building another available type",function()
    local e=environment();e.c.manualMovement=true
    table.insert(e.c.snapshot.tiles,1,{layer="fg",x=3,y=2,id=102})
    e.c.start();for _=1,100 do e.step()end
    assert(e.c.running and e.counts()==1 and e.W.fg[2][2]==100 and not e.W.fg[2][3])
    e.c.stop("manual");e.drain()
end)

test("idle stock polling never rebuilds dropdowns or recreates metadata payloads",function()
    local e=environment();e.c.manualMovement=true;e.stock(0)
    local payload=e.c.payload;local payloadCalls=0
    e.c.payload=function(...)payloadCalls+=1;return payload(...)end
    e.c.start();for _=1,20 do e.step()end
    local drop=e.widgets["Item dalam desain"];local refreshes=drop.refreshes;local calls=payloadCalls
    for _=1,120 do e.step()end
    assert(e.c.running and drop.refreshes==refreshes and payloadCalls==calls)
    e.stock(1);e.drain();assert(e.counts()==1 and not e.c.running)
end)

test("large skipped task lists yield before completing a scan",function()
    local e=environment();e.c.manualMovement=true;e.stock(0)
    e.c.snapshot.tiles={}
    for y=0,5 do for x=0,7 do
        table.insert(e.c.snapshot.tiles,{layer="fg",x=x,y=y,id=100})
        table.insert(e.c.snapshot.tiles,{layer="bg",x=x,y=y,id=104})
    end end
    local batchYields=0;local wait=e.env.task.wait
    e.env.task.wait=function(t)if t==nil then batchYields+=1 end;return wait(t)end
    e.c.start();for _=1,25 do e.step()end
    assert(e.c.running and e.counts()==0 and batchYields>0)
    e.c.stop("manual");e.drain()
end)
test("worker builds a confirmed tile and resume skips it",function()
    local e=environment();e.c.start();e.drain();assert(e.counts()==1 and e.W.fg[2][2]==100 and not e.c.running)
    assert(e.c.status:find("selesai"));e.c.start();e.drain();assert(e.counts()==1)
end)
test("worker stops on rejected optimistic placement instead of reporting success",function()
    local e=environment();e.env.reject=true;e.c.start();e.drain()
    assert(e.counts()==1 and e.c.status:find("belum terkonfirmasi") and not e.c.status:find("selesai"))
end)
test("manual rejection leaves a hole pending and retries it when the path opens",function()
    local e=environment();e.c.manualMovement=true;e.env.reject=true
    e.c.start()
    for _=1,150 do e.step();if e.c.status:find("belum terpasang",1,true)then break end end
    assert(e.c.running and e.counts()==1 and not e.W.fg[2][2])
    e.env.reject=false;e.drain()
    assert(e.counts()==2 and e.W.fg[2][2]==100 and e.c.status:find("Semua blok desain"))
end)
test("the final inventory item is confirmed when its server slot disappears",function()
    local e=environment();e.stock(1);e.c.start();e.drain()
    assert(e.counts()==1 and e.c.status:find("selesai"),e.c.status)
end)
test("accepted placement without a sender echo updates locally after inventory confirmation",function()
    local e=environment();e.env.noEcho=true;e.c.start();e.drain()
    assert(e.counts()==1 and e.W.fg[2][2]==100 and e.c.status:find("selesai"),e.c.status)
end)
test("clearing is opt-in and never removes unrelated foreground for background",function()
    local e=environment();e.W.fg[2][2]=2;e.c.start();e.drain();local _,_,n=e.counts();assert(n==0)
    e=environment();e.W.fg[2][2]=2;e.c.replaceOccupied=true;e.c.start();e.drain();local p,_,n=e.counts();assert(p==1 and n==1)
    e=environment();e.c.snapshot.tiles[1].id=104;e.c.snapshot.tiles[1].layer="bg";e.W.fg[2][2]=100;e.W.bg[2][2]=14
    e.W.call=function()return {slots={{104,10}}}end
    e.c.replaceOccupied=true;e.c.start();e.drain();local p,_,n=e.counts();assert(p==0 and n==0)
end)
test("empty background can be placed behind a sign without removing foreground",function()
    local e=environment();e.c.manualMovement=true
    e.c.snapshot.tiles[1].id=104;e.c.snapshot.tiles[1].layer="bg"
    e.W.fg[2][2]=20
    local n=10
    e.W.call=function()return {slots={{104,n}}}end
    e.env.Bind.setTile=function(layer,x,y,id,localOnly)
        e.W[layer][y][x]=id;if not localOnly then n-=1 end
    end
    e.c.start();e.drain()
    assert(not e.c.running and e.W.bg[2][2]==104 and e.W.fg[2][2]==20 and e.c.status:find("Semua blok"))
end)
test("stop and world change during inventory response prevent later writes",function()
    for _,action in ipairs({"stop","world"})do
        local e=environment();e.c.start();e.step()
        if action=="stop" then e.c.stop("manual")else e.W.name="OTHER"end
        e.drain();assert(e.counts()==0 and not e.c.running)
    end
end)
test("native area denial and protected obstacles prevent placement",function()
    local e=environment();e.W.areas.mayBuild=function()return false end;e.c.start();e.drain();assert(e.counts()==0)
    e=environment();e.W.fg[2][2]=8;e.c.replaceOccupied=true;e.c.start();e.drain();assert(e.counts()==0)
end)
test("unlocked destinations still use native area permissions",function()
    local e=environment();e.W.lock=nil;e.c.start();e.drain();assert(e.counts()==1)
    e=environment();e.W.lock=nil;e.W.areas.mayBuild=function()return false end;e.c.start();e.drain();assert(e.counts()==0)
end)
test("owner scan captures door info and signs, visitor scan omits private metadata",function()
    for _,owner in ipairs({1,2})do
        local e=environment();e.W.lock.owner=owner;e.W.fg[2][2]=12;e.W.fg[2][3]=20;e.W.signs[19]="source text"
        local call=e.W.call;local infoCalls=0
        e.W.call=function(remote,...)
            if remote=="DoorInfo" then infoCalls+=1;return {id="ROOM",dest=":ROOM",label="door",public=true}end
            return call(remote,...)
        end
        e.c.scan();e.drain()
        assert(e.c.snapshot and e.c.snapshot.source=="TARGET" and not e.c.scanning)
        local meta=0
        for _,t in ipairs(e.c.snapshot.tiles)do if t.meta then meta+=1 end end
        assert((owner==1 and meta==2 and infoCalls==1)or(owner==2 and meta==0 and infoCalls==0))
    end
end)
test("worker copies sign text only after placement and verifies it",function()
    local e=environment();e.W.fg[2][2]=20
    e.c.snapshot.tiles[1]={x=2,y=2,id=20,layer="fg",meta={kind="sign",text="hello"}}
    e.c.start();e.drain()
    local places,edits=e.counts();assert(places==0 and edits==1 and e.W.signs[18]=="hello")
    assert(e.c.status:find("selesai"))
end)
test("manual mode copies sign contents without movement and waits for the user",function()
    local e=environment();e.c.manualMovement=true;e.W.fg[2][2]=20
    e.c.snapshot.tiles[1]={x=2,y=2,id=20,layer="fg",meta={kind="sign",text="source text"}}
    e.env.Path.moveTo=function()error("metadata moved the player")end
    e.env.Path.explore=function()error("metadata searched paths")end
    local near=false;e.env.Bind.context.inReach=function()return near end
    e.c.start();for _=1,10 do e.step()end
    assert(e.c.running and not e.W.signs[18])
    near=true;e.drain()
    local _,edits=e.counts();assert(edits==1 and e.W.signs[18]=="source text" and not e.c.running)
end)
test("manual door metadata retains internal links and waits behind a blocked path",function()
    local e=environment();e.c.manualMovement=true;e.W.fg[2][2]=12
    e.c.snapshot.tiles[1]={x=2,y=2,id=12,layer="fg",meta={kind="door",data={id="ROOM",dest="SOURCE:ROOM",label="door"}}}
    local stored;local call=e.W.call;local blocked=true
    e.W.wayBlocked=function()return blocked end
    e.W.call=function(remote,x,y,data)
        if remote=="EditDoor"then stored=data;return true end
        if remote=="DoorInfo"then return stored end
        return call(remote,x,y,data)
    end
    e.c.start();for _=1,10 do e.step()end;assert(e.c.running and not stored)
    blocked=false;e.drain();assert(stored.dest=="TARGET:ROOM" and not e.c.running)
end)
test("worker verifies door metadata and source links are rewritten",function()
    local e=environment();e.W.fg[2][2]=12
    e.c.snapshot.tiles[1]={x=2,y=2,id=12,layer="fg",meta={kind="door",data={id="ROOM",dest="SOURCE:ROOM",label="door",public=false}}}
    local stored;local call=e.W.call
    e.W.call=function(remote,x,y,data)
        if remote=="EditDoor"then stored=data;return true end
        if remote=="DoorInfo"then return stored end
        return call(remote,x,y,data)
    end
    e.c.start();e.drain();assert(stored and stored.dest=="TARGET:ROOM" and e.c.status:find("selesai"))
end)
test("worker uses shifted coordinates for both construction and door metadata",function()
    local e=environment();e.W.fg[3][4]=6;e.W.fg[3][3]=12
    e.c.snapshot.tiles={{x=1,y=2,id=100,layer="fg"},{x=1,y=3,id=12,layer="fg",meta={kind="door",data={id="ROOM",dest=":ROOM"}}}}
    e.c.snapshot.mainDoorArea={doorX=2,doorY=2,lockX=2,lockY=1,lockId=206,cells={10,17,25}}
    local call=e.W.call;local dest
    e.W.call=function(remote,x,y,data)
        if remote=="EditDoor"then assert(x==3 and y==4);dest=data;return true end
        if remote=="DoorInfo"then assert(x==3 and y==4);return dest end
        return call(remote,x,y,data)
    end
    e.W.fg[3][3]=100;e.W.fg[4][3]=12
    e.c.start();e.drain();assert(e.c.status:find("selesai") and dest)
    assert(e.W.fg[2][1]==nil and e.W.fg[3][1]==nil and e.counts()==0)
    e=environment();e.W.fg[3][4]=6
    e.c.snapshot.mainDoorArea={doorX=3,doorY=3,lockX=3,lockY=2,lockId=206,cells={19,18,26}}
    e.c.start();e.drain()
    assert(e.counts()==1 and e.W.fg[2][3]==100 and e.W.fg[2][2]==nil)
end)
test("invalid projected layout prevents all native writes",function()
    local e=environment();e.W.fg[5][7]=6
    e.c.snapshot.tiles[1].x=4;e.c.snapshot.tiles[1].y=3
    e.c.snapshot.mainDoorArea={doorX=3,doorY=3,lockX=3,lockY=2,lockId=206,cells={19,28}}
    e.c.start();e.drain();assert(e.counts()==0 and not e.c.status:find("selesai"))
end)
test("teleport recovery restores the design in pause without building",function()
    local e=environment()
    local saved={mode="clone",world="TARGET",designFile="HumanHub/CloneWorld/latest.json"}
    e.hub.recovery={read=function()return saved end,write=function(v)saved=v.mode and v or nil end}
    e.c.resume(saved);e.drain()
    assert(e.c.snapshot.source=="SOURCE" and e.c.target=="TARGET" and not saved)
    assert(not e.c.running and e.counts()==0 and e.c.status:find("siap di TARGET"))
end)
test("teleport recovery rejects a changed destination or invalid file path",function()
    for _,bad in ipairs({"world","path"})do
        local e=environment()
        local saved={mode="clone",world=bad=="world" and "OTHER" or "TARGET",designFile=bad=="path" and "../secret.json" or "design.json"}
        e.hub.recovery={read=function()return saved end,write=function()saved=nil end}
        e.c.resume(saved);e.drain()
        assert(not saved and not e.c.running and e.counts()==0 and e.c.status:find("Pemulihan clone"))
    end
end)
print("PASS "..tests.." Clone World scenarios")
'''
program = prelude + model + checks + "\nlocal SECTION=" + "[====[\n" + section + "\n]====]\n" + runtime
with tempfile.TemporaryDirectory(prefix="humanhub-clone-") as directory:
    path = Path(directory) / "clone.luau"
    path.write_text(program, encoding="utf-8")
    result = subprocess.run([sys.argv[1], str(path)], capture_output=True, text=True, encoding="utf-8")
    print(result.stdout, end="")
    if result.returncode:
        print(result.stderr, file=sys.stderr)
        raise SystemExit(result.returncode)
