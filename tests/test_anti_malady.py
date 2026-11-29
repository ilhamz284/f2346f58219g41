"""Exercise the actual safe-malady worker without sending chat to real players."""
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / "hub.luau").read_text(encoding="utf-8-sig")
module = source.split("--// ===== 8a. MALADY AMAN =====", 1)[1].split("--// ===== 8b. TAB =====", 1)[0]
ui = source.split("-- ---- Tab Anti Malady ----", 1)[1].split("-- ---- Tab Surgery ----", 1)[0]
suite = r'''
local function setup()
    local env = {clock=100, attrs={}, queue={}, sends=0, status="Success", cancelled=0,
        picker=false, receivers={}, sendingReceivers={}}
    env.Hub={dead=false,unload={},conns={}}
    function env.Hub.onUnload(fn) table.insert(env.Hub.unload,fn) end
    function env.Hub.keep(connection) table.insert(env.Hub.conns,connection);return connection end
    env.Players={LocalPlayer={UserId=12,GetAttribute=function(_,key) return env.attrs[key] end}}
    env.Farm={running=false}; env.PNB={running=false}; env.Factory={running=false}; env.Surgery={running=false}
    env.Hub.ssp={running=false}
    env.os={clock=function() return env.clock end, time=function() return 1000+math.floor(env.clock) end}
    env.world={name="TEST",fg={}}
    env.state={active=true,dead=false}
    env.Bind={W=env.world,state=function() return env.state end,resolve=function() end}
    env.worldPickerVisible=function() return env.picker end
    env.Enum={TextChatMessageStatus={Success="Success",Floodchecked="Floodchecked",Sending="Sending"}}
    env.task={spawn=function(fn)
        local thread=coroutine.create(fn); table.insert(env.queue,thread); return thread
    end,wait=function() coroutine.yield() end,cancel=function(thread)
        env.cancelled+=1; coroutine.close(thread)
    end}
    env.channel={IsA=function(_,kind) return kind=="TextChannel" end}
    function env.receive(status,overrides)
        local message={Status=status,Metadata=env.lastMetadata,MessageId=tostring(env.sends),
            TextChannel=env.channel,TextSource={UserId=12}}
        for key,value in pairs(overrides or {}) do message[key]=value end
        for _,callback in pairs(table.clone(env.receivers)) do callback(message) end
    end
    function env.channel:SendAsync(text,metadata)
        env.manualSend()
        env.sends+=1; env.lastText=text
        env.lastMetadata=metadata
        if env.hang then coroutine.yield() end
        if env.error then error(env.error) end
        if env.nilResult then return nil end
        if env.early then env.receive(env.early) end
        env.result={Status=env.status,MessageId=tostring(env.sends)}
        return env.result
    end
    env.channels={FindFirstChild=function(_,name) return name=="TEST" and not env.noChannel and env.channel or nil end}
    local function signal(receivers)
        return {Connect=function(_,callback)
            local connection={}
            receivers[connection]=callback
            function connection:Disconnect() receivers[self]=nil end
            return connection
        end}
    end
    function env.manualSend()
        for _,callback in pairs(env.sendingReceivers) do callback() end
    end
    local service={MessageReceived=signal(env.receivers),SendingMessage=signal(env.sendingReceivers),
        FindFirstChild=function(_,name) assert(name=="WorldChannels");return env.channels end}
    env.game={GetService=function(_,name) assert(name=="TextChatService");return service end}
    local anti=make(env)
    env.anti=anti
    function env.start()
        local ok=anti.start()
        if anti.running then table.remove(env.queue,1) end -- Drive real steps explicitly in this suite.
        return ok
    end
    function env.step() anti.step(anti.gen) end
    function env.flush()
        local thread=table.remove(env.queue,1)
        assert(thread,"expected a queued send")
        local ok,err=coroutine.resume(thread); assert(ok,err)
    end
    return env
end
local passed=0
local function check(name,fn) fn();passed+=1;print("PASS "..name) end

check("inactive by default and no spontaneous messages",function()
    local e=setup();assert(not e.anti.running and e.sends==0 and #e.queue==0)
end)
check("existing Grumbleteeth and Broken Heart immediately permit farming",function()
    for _,key in ipairs({"chat","surgery"}) do
        local e=setup();e.attrs={Malady=key,MaladyUntil=2000};e.Farm.running=true
        assert(e.start() and not e.anti.running and e.sends==0 and #e.queue==0)
        assert(e.anti.status:find("Siap farming",1,true))
    end
end)
check("expired or malformed statuses provide no protection",function()
    local e=setup();e.attrs={Malady="chat",MaladyUntil=1100};assert(e.anti.current()==nil)
    e.attrs={Malady=false,MaladyUntil=2000};assert(e.anti.current()==nil)
    assert(not e.anti.safe("gem") and not e.anti.safe("punch") and not e.anti.safe("jump"))
end)
check("each competing worker blocks preparation",function()
    for _,name in ipairs({"Farm","PNB","Factory","Surgery","ssp"}) do
        local e=setup();(e[name] or e.Hub[name]).running=true
        assert(not e.start() and not e.anti.running and e.sends==0)
    end
end)
check("successful messages are serialized and respect the randomized interval",function()
    local e=setup();assert(e.start());e.step();e.step();assert(#e.queue==1)
    e.flush();e.step();assert(e.sends==1 and e.anti.sent==1 and not e.anti.pending)
    local ready=e.anti.readyAt()
    assert(ready>=101 and ready<=106)
    e.clock=ready-0.01;e.step();assert(#e.queue==0)
    e.clock=ready;e.step();e.flush();e.step();assert(e.sends==2 and e.anti.sent==2)
    assert(not e.lastText:find("Menyiapkan",1,true) and not e.lastText:find("%d"))
end)
check("random delay varies from one second to the selected maximum",function()
    local e=setup();local seen={}
    for i=1,200 do
        local delay=e.anti.randomDelay();assert(delay>=1 and delay<=6 and delay%1==0);seen[delay]=true
    end
    assert(seen[1] and seen[3] and seen[5] and seen[6])
    e.anti.interval=1;assert(e.anti.randomDelay()==1)
end)
check("four fast messages are followed by a rolling-window wait",function()
    local e=setup();e.anti.interval=1;assert(e.start())
    for i=1,4 do
        e.clock=99+i;e.step();e.flush();e.step()
    end
    assert(e.sends==4 and #e.anti.recentChats==4 and e.anti.readyAt()==112)
    e.clock=111.999;e.step();assert(#e.queue==0)
    e.clock=112;e.step();e.flush();e.step();assert(e.sends==5 and e.anti.running)
    assert(#e.anti.recentChats==4 and e.anti.readyAt()==113)
end)
check("manual chat shares the pacing budget before and during preparation",function()
    local e=setup();e.anti.interval=1
    for i=1,4 do e.clock=99+i;e.manualSend() end
    assert(e.start());e.step();assert(#e.queue==0 and e.anti.readyAt()==112)
    e.clock=105;e.manualSend();assert(e.anti.readyAt()==113)
    e.clock=112;e.step();assert(#e.queue==0)
    e.clock=113;e.step();e.flush();e.step();assert(e.sends==1)
end)
check("a slow acknowledgement does not add another full delay",function()
    local e=setup();e.status="Sending";assert(e.start());e.step();e.flush()
    e.clock=109;e.receive("Success");e.step()
    assert(e.anti.nextSend==109 and not e.anti.pending)
    e.step();e.flush();assert(e.sends==2)
end)
check("Sending waits for final confirmation without switching off or resending",function()
    local e=setup();e.status="Sending";assert(e.start());e.step();e.flush();e.step()
    assert(e.anti.running and e.anti.sent==0 and e.anti.pending)
    e.clock+=8;e.step();assert(e.sends==1 and #e.queue==0)
    e.receive("Success");e.step()
    assert(e.anti.running and e.anti.sent==1 and not e.anti.pending and next(e.receivers)==nil)
    e.clock+=6;e.step();e.flush();assert(e.sends==2 and e.anti.running)
end)
check("returned message updates and early final events both resolve Sending",function()
    local e=setup();e.status="Sending";assert(e.start());e.step();e.flush()
    e.result.Status="Success";e.step();assert(e.anti.sent==1 and e.anti.running)
    e=setup();e.status="Sending";e.early="Success";assert(e.start());e.step();e.flush();e.step()
    assert(e.anti.sent==1 and not e.anti.pending and e.anti.running)
end)
check("confirmation must match the pending message, player and channel",function()
    local e=setup();e.status="Sending";assert(e.start());e.step();e.flush()
    e.receive("Success",{Metadata="other",MessageId="other"})
    e.receive("Success",{TextSource={UserId=99}})
    e.receive("Success",{TextChannel={}})
    e.receive("Sending")
    e.step();assert(e.anti.sent==0 and e.anti.pending and e.anti.running)
    e.receive("Success",{Metadata=""});e.step();assert(e.anti.sent==1)
end)
check("late flood and privacy responses use the final event status",function()
    for _,status in ipairs({"Floodchecked","InvalidPrivacySettings"}) do
        local e=setup();e.status="Sending";assert(e.start());e.step();e.flush();e.step()
        e.receive(status);e.step();assert(e.anti.sent==0 and not e.anti.pending and next(e.receivers)==nil)
        if status=="Floodchecked" then assert(e.anti.running and e.anti.nextSend==130)
        else assert(not e.anti.running) end
    end
end)
check("missing final confirmation times out without sending a duplicate",function()
    local e=setup();e.status="Sending";assert(e.start());e.step();e.flush();e.step()
    e.clock=116;e.step()
    assert(not e.anti.running and e.sends==1 and not e.anti.pending and next(e.receivers)==nil)
end)
check("random text contains four to seven distinct words without a numbered suffix",function()
    local e=setup();local last
    for i=1,200 do
        local text=e.anti.randomMessage();local count,words=0,{}
        for word in text:gmatch("%S+") do
            assert(word:match("^[a-z]+$") and not words[word]);words[word]=true;count+=1
        end
        assert(count>=4 and count<=7 and text~=last and not text:find("farming",1,true))
        last=text
    end
end)
check("malady received while a send is queued cancels that send",function()
    local e=setup();assert(e.start());e.step()
    e.attrs={Malady="chat",MaladyUntil=2000};e.flush();e.step()
    assert(e.sends==0 and not e.anti.running and e.anti.status:find("Siap farming",1,true))
end)
check("active harmful and unknown maladies wait without wasting chat",function()
    for _,key in ipairs({"gem","punch","jump","future-malady"}) do
        local e=setup();e.attrs={Malady=key,MaladyUntil=2000};assert(e.start());e.step()
        assert(e.anti.running and #e.queue==0 and e.sends==0)
        e.attrs={};e.step();e.flush();assert(e.sends==1)
    end
end)
check("mute, tape and surgery recovery postpone attempts",function()
    for _,key in ipairs({"MutedUntil","TapedUntil","RecoveringUntil"}) do
        local e=setup();e.attrs[key]=1110;assert(e.start());e.step();assert(#e.queue==0)
        e.clock=110;e.step();e.flush();assert(e.sends==1)
    end
end)
check("flood response backs off and never counts as a successful message",function()
    local e=setup();e.status="Floodchecked";assert(e.start());e.step();e.flush();e.step()
    assert(e.anti.sent==0 and e.anti.nextSend==130)
    e.clock=129;e.step();assert(#e.queue==0)
    e.clock=130;e.status="Success";e.step();e.flush();e.step();assert(e.anti.sent==1)
end)
check("privacy errors, thrown errors and missing acknowledgements stop",function()
    for _,failure in ipairs({"InvalidPrivacySettings","error","nil"}) do
        local e=setup()
        if failure=="error" then e.error="send failed" elseif failure=="nil" then e.nilResult=true else e.status=failure end
        assert(e.start());e.step();e.flush();e.step()
        assert(not e.anti.running and e.anti.sent==0 and not e.anti.pending)
    end
end)
check("a stalled send is cancelled without duplicate attempts",function()
    local e=setup();e.hang=true;assert(e.start());e.step();e.flush();e.step()
    assert(e.sends==1 and e.anti.pending and e.anti.running)
    e.clock=116;e.step();assert(not e.anti.running and e.cancelled==1 and e.sends==1)
end)
check("manual stop and unload cancel pending work",function()
    for _,unload in ipairs({false,true}) do
        local e=setup();assert(e.start());e.step()
        if unload then e.Hub.dead=true;e.Hub.unload[1]() else e.anti.stop("manual") end
        assert(not e.anti.running and not e.anti.pending and e.cancelled==1 and e.sends==0 and next(e.receivers)==nil)
        e.anti.stop();assert(e.cancelled==1)
    end
end)
check("world changes, grid replacements and lobby cancel queued sends",function()
    for _,change in ipairs({"world","grid","lobby"}) do
        local e=setup();assert(e.start());e.step()
        if change=="world" then e.world.name="OTHER" elseif change=="grid" then e.world.fg={} else e.picker=true end
        e.flush();e.step();assert(e.sends==0 and not e.anti.running)
    end
end)
check("channel and player readiness are checked before sending",function()
    local e=setup();e.noChannel=true;assert(e.start());e.step();assert(#e.queue==0)
    e.noChannel=false;e.state.dead=true;e.step();assert(#e.queue==0)
    e.state.dead=false;e.step();e.noChannel=true;e.flush();e.step()
    assert(not e.anti.running and e.sends==0)
end)
check("starting another worker aborts preparation before a queued send",function()
    local e=setup();assert(e.start());e.step();e.Factory.running=true;e.flush();e.step()
    assert(not e.anti.running and e.sends==0)
end)
check("UI stays off on load and synchronizes after completion",function()
    local e=setup();local controls={};local section={}
    function section:Paragraph(config) return {SetDesc=function(_,text)controls.status=text end} end
    function section:Toggle(config)
        assert(config.Value==false);controls.toggle=config
        function config:Set(value,callback) self.Value=value;if callback~=false then self.Callback(value) end end
        return config
    end
    function section:Slider(config) controls.slider=config end
    function section:Button(config) controls.button=config end
    local tab={Section=function()return section end}
    makeUI(e.Hub,tab)
    assert(e.sends==0 and not e.anti.running)
    e.attrs={Malady="surgery",MaladyUntil=2000};controls.toggle.Value=true;controls.toggle.Callback(true)
    assert(controls.toggle.Value==false and e.sends==0)
    assert(controls.slider.Title=="Jeda acak 1 sampai (detik)" and controls.slider.Value.Min==1)
    controls.slider.Callback(1);assert(e.anti.interval==1)
    controls.slider.Callback(60);assert(e.anti.interval==30)
end)
print(string.format("PASS %d safe-malady scenarios",passed))
'''
program = '''local function make(env)
local HUB_TOKEN="test"
local Hub,Players,Farm,PNB,Factory,Surgery,Bind,task,os,game,Enum,worldPickerVisible =
    env.Hub,env.Players,env.Farm,env.PNB,env.Factory,env.Surgery,env.Bind,env.task,env.os,env.game,env.Enum,env.worldPickerVisible
local function questDuration(seconds) return tostring(seconds).." detik" end
''' + module + '\nreturn Hub.malady\nend\n'
program += '''local function makeUI(Hub,tab)
local Window={Tab=function(_,config)assert(config.Title=="Anti Malady");return tab end}
''' + ui + '\nend\n' + suite
with tempfile.TemporaryDirectory(prefix="humanhub-malady-") as directory:
    path = Path(directory) / "test.luau"
    path.write_text(program, encoding="utf-8")
    result = subprocess.run([sys.argv[1], str(path)], capture_output=True, text=True)
    print(result.stdout, end="")
    if result.returncode:
        print(result.stderr, file=sys.stderr)
        raise SystemExit(result.returncode)
