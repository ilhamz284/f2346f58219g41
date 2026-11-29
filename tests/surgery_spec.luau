local clock, jobs, calls, queue, hooks, ups, rendered = 0, {}, {}, {}, {}, {}, 0
local os = {clock = function() return clock end}
local task = {}
function task.spawn(fn)
	jobs[#jobs + 1] = {co = coroutine.create(fn), at = clock}
end
function task.wait(delay) return coroutine.yield(delay or 0.01) end
local Hub = {dead = false, unload = {}, recovery = {read = function() return {} end}}
function Hub.onUnload(fn) Hub.unload[#Hub.unload + 1] = fn end
local Farm, PNB, Factory = {running = false}, {running = false}, {running = false}
local Move = {release = function() end}
local state = {x = 0.5, y = 1, active = true}
local inv = {stock = {}}
function inv:count(id) return self.stock[id] or 0 end
function inv:remove(id, amount) self.stock[id] = self:count(id) - amount end
function inv:add(id, amount) self.stock[id] = self:count(id) + amount end
local nativeOpen, nativeClose = function() end, function() end
local body
local panel = {FindFirstChild = function(_, name) if name == "Body" then return body end end}
local layer = {Visible = false, FindFirstChild = function(_, name) if name == "Panel" then return panel end end}
local menu = {FindFirstChild = function(_, name) if name == "Surgery" then return layer end end}
local gui = {FindFirstChild = function(_, name) if name == "MenuGui" then return menu end end}
local Players = {LocalPlayer = {FindFirstChild = function(_, name) if name == "PlayerGui" then return gui end end}}
local function getconnections(signal) return signal end
local nativeRender = function() rendered += 1 end
local render
render = function(value) return (hooks[render] or nativeRender)(value) end
local W = {name = "SURGERY", w = 100, fg = {}, surgOn = {}, surgery = {open = nativeOpen}}
local context = {Items = {[4296] = {surgE = true}, [8558] = {surgE = true}}}
function context.inReach(x) return x <= 4 end
local Bind = {W = W, inv = inv, name = W.name, context = context,
	state = function() return state end, resolve = function() return true end}
local picker = false
local function worldPickerVisible() return picker end
local function call(remote, action, arg, y)
	assert(remote == "Surgery")
	calls[#calls + 1] = {action, arg, y, time = clock}
	local reply = table.remove(queue, 1)
	assert(reply, "unexpected request: " .. action)
	assert(reply.action == action, "expected " .. reply.action .. ", got " .. action)
	if reply.arg then assert(reply.arg == arg, "wrong tool") end
	if reply.delay then task.wait(reply.delay) end
	if reply.effect then reply.effect() end
	if reply.error then error(reply.error) end
	if reply.reject then return false, reply.reject end
	return reply.payload
end
ups[nativeOpen] = {false, call, 4296, render, nativeClose}
local debug = {}
function debug.getinfo(fn)
	if fn == nativeOpen then return {nups = 5} end
	return {name = fn == call and "call" or (fn == render and "render" or (fn == nativeClose and "close" or "other"))}
end
function debug.getupvalue(fn, i) return ups[fn][i] end
function debug.getupvalues(fn) return ups[fn] or {} end
function debug.setupvalue(fn, i, value) ups[fn][i] = value end
local function hookfunction(target, replacement)
	local original = hooks[target] or nativeRender
	hooks[target] = replacement
	return original
end

-- INSERT SURGERY HERE

local toolIds = {1258,1262,1270,1260,4316,1264,4318,1266,4310,1268,4308,4314,4312}
local function patient(overrides)
	local p = {status = "Unconscious", pulse = "Strong", temp = 98.6, dirt = 0, bleed = 0,
		pool = 0, incisions = 0, fever = 0, need = 1, usable = {}, diagnosis = "Injury"}
	for k, v in pairs(overrides or {}) do p[k] = v end
	return p
end
local function reset()
	assert(not Surgery.pending)
	Surgery.stop(); Surgery.detach()
	Surgery.won, Surgery.lost, Surgery.steps = 0, 0, 0
	Surgery.onStatus = nil
	calls, queue, rendered = {}, {}, 0
	layer.Visible, body = false, nil
	state.active, state.dead, picker = true, false, false
	W.name, W.fg, W.surgOn = "SURGERY", {}, {}
	Bind.W, Bind.inv, Bind.name, Bind.context = W, inv, W.name, context
	Farm.running, PNB.running, Factory.running, Hub.dead = false, false, false, false
	Hub.recovery.read = function() return {} end
	inv.stock = {}
	for _, id in ipairs(toolIds) do inv.stock[id] = 10 end
	ups[nativeOpen][1], ups[nativeOpen][3] = false, 4296
	local binding = assert(Surgery.attach())
	Surgery.running = true; Surgery.gen += 1
	return binding, Surgery.gen
end
local function chosen(changes, expected)
	local action, id, reason = Surgery.choose(patient(changes), inv)
	assert(action == "use" and id == expected, tostring(expected) .. ": " .. tostring(reason))
end

task.spawn(function()
	reset()
	chosen({status = "Heart stopped", usable = {defib = true, sponge = true}, pool = 5}, 4312)
	chosen({status = "Heart stopped", usable = {sponge = true}, pool = 4.5}, 1258)
	chosen({status = "Heart stopped", pulse = "Extremely weak", pool = 1,
		usable = {transfusion = true, defib = true}}, 4310)
	chosen({pool = 4, usable = {sponge = true, transfusion = true}, pulse = "Weak"}, 1258)
	chosen({woozy = true, pool = 2, usable = {sponge = true}}, 1258)
	chosen({pulse = "Weak", usable = {transfusion = true, scalpel = true}}, 4310)
	chosen({pulse = "Extremely weak", usable = {transfusion = true, splint = true}}, 4310)
	chosen({incisions = 1, bleed = 2, usable = {clamp = true}}, 4314)
	chosen({woozy = true, pool = 0, usable = {sponge = true}}, 1258)
	chosen({status = "Coming to", incisions = 1, dirt = 3, bleed = 0.5,
		usable = {anesthetic = true, antiseptic = true, clamp = true}}, 1262)
	chosen({status = "Coming to", incisions = 1, pulse = "Weak",
		usable = {anesthetic = true, transfusion = true}}, 1262)
	chosen({status = "Coming to", incisions = 1, pulse = "Extremely weak",
		usable = {anesthetic = true, transfusion = true}}, 4310)
	chosen({diagnosis = "Broken Leg", bones = {0,1}, fixed = true, incisions = 1,
		bleed = 3.5, dirt = 3, fever = 1, usable = {antiseptic = true, clamp = true}}, 4314)
	chosen({diagnosis = "Broken Leg", bones = {1,0}, fixed = true, dirt = 3, fever = 1,
		temp = 103.6, usable = {antibiotics = true, antiseptic = true, splint = true}}, 1264)
	chosen({diagnosis = "Broken Leg", bones = {1,0}, fixed = true, dirt = 3, fever = 3,
		temp = 108, usable = {antibiotics = true, antiseptic = true, splint = true}}, 1266)
	local readyFix = Surgery.choose(patient({incisions = 1, dirt = 1, bleed = 0.5, canFix = true,
		usable = {anesthetic = true, antiseptic = true, clamp = true}}), inv)
	assert(readyFix == "fix", "slightly dirty site must not starve the repair with Antiseptic")
	chosen({diagnosis = false, status = "Awake", dirt = 1,
		usable = {ultrasound = true, labkit = true, anesthetic = true, antiseptic = true}}, 4316)
	chosen({diagnosis = "Nose Job", status = "Awake", dirt = 1,
		usable = {ultrasound = true, anesthetic = true, antiseptic = true}}, 1262)
	chosen({diagnosis = false, status = "Awake", dirt = 1, bones = {0,0},
		usable = {ultrasound = true, labkit = true, anesthetic = true, antiseptic = true}}, 4318)
	chosen({diagnosis = "Bird Flu", need = false, status = "Awake", dirt = 1, fever = 1,
		usable = {ultrasound = true, antibiotics = true, anesthetic = true, antiseptic = true}}, 1266)
	chosen({diagnosis = "Broken Leg", need = false, fixed = true, bones = false,
		usable = {ultrasound = true}}, 4316)
	chosen({incisions = 1, need = 2, bleed = 0.5,
		usable = {anesthetic = true, scalpel = true, clamp = true}}, 1260)
	chosen({diagnosis = "Lung Tumor", fever = 1, usable = {labkit = true, scalpel = true}}, 4318)
	chosen({diagnosis = "Broken Arm", bones = {0,0}, fixed = true, incisions = 0,
		bleed = 1, dirt = 3, fever = 2, temp = 100, status = "Awake",
		usable = {stitches = true, antiseptic = true, antibiotics = true, anesthetic = true}}, 1270)
	chosen({diagnosis = "Broken Arm", bones = {1,0}, fixed = true, bleed = 1,
		usable = {stitches = true, splint = true}}, 1270)
	chosen({diagnosis = false, fixed = true, bleed = 1, status = "Awake",
		usable = {stitches = true, antiseptic = true, ultrasound = true}}, 1270)
	chosen({diagnosis = "Broken Arm", bones = {0,0}, fixed = true, bleed = 1,
		temp = 109, fever = 3, usable = {stitches = true, antibiotics = true}}, 1266)
	local fix = Surgery.choose(patient({incisions = 1, bleed = 0.5, canFix = true,
		usable = {anesthetic = true, sponge = true, clamp = true}}), inv)
	assert(fix == "fix", "live Lung Tumor: stable open incision must advance instead of looping Clamp")
	chosen({fever = 1, usable = {antibiotics = true}}, 1266)
	chosen({dirt = 2, usable = {antiseptic = true}}, 1264)
	chosen({status = "Coming to", usable = {anesthetic = true}}, 1262)
	chosen({diagnosis = false, usable = {ultrasound = true}}, 4316)
	chosen({diagnosis = false, usable = {labkit = true}}, 4318)
	chosen({bones = {1,0}, usable = {splint = true}}, 1268)
	chosen({bones = {0,1}, incisions = 1, usable = {pins = true}}, 4308)
	chosen({diagnosis = "Broken Leg", bones = {0,1}, fixed = true, need = false,
		status = "Awake", usable = {anesthetic = true, scalpel = true, stitches = true}}, 1262)
	chosen({diagnosis = "Broken Leg", bones = {0,1}, fixed = true, need = false,
		usable = {anesthetic = true, scalpel = true, stitches = true}}, 1260)
	chosen({diagnosis = "Broken Leg", bones = {0,1}, fixed = true, need = false, incisions = 1,
		usable = {anesthetic = true, scalpel = true, stitches = true}}, 1260)
	chosen({diagnosis = "Broken Leg", bones = {0,1}, fixed = true, need = false,
		status = "Near coma", incisions = 1, usable = {anesthetic = true, pins = true, stitches = true}}, 4308)
	chosen({status = "Near coma", fixed = false, incisions = 0, need = 1,
		usable = {anesthetic = true, scalpel = true}}, 1260)
	local noStitch = Surgery.choose(patient({fixed = true, need = false, incisions = 0,
		bleed = 0, usable = {stitches = true}}), inv)
	assert(not noStitch, "do not stitch a patient without incisions or bleeding")
	chosen({need = 2, incisions = 1, usable = {scalpel = true}}, 1260)
	chosen({fixed = true, incisions = 1, usable = {stitches = true}}, 1270)
	chosen({fixed = true, incisions = 1, usable = {stitches = true, labkit = true, ultrasound = true}}, 1270)
	local action = Surgery.choose(patient({canFix = true}), inv)
	assert(action == "fix")
	action = Surgery.choose(patient({canFix = true, usable = {sponge = true}}), inv)
	assert(action ~= "fix", "respect native Fix It visibility condition")
	inv.stock[4312] = 0
	local _, _, reason = Surgery.choose(patient({status = "Heart stopped", usable = {defib = true, scalpel = true}}), inv)
	assert(reason:find("alat habis"), "do not skip a missing emergency tool")
	action = Surgery.choose(patient({status = "Heart stopped", usable = {scalpel = true}}), inv)
	assert(not action, "do not cut while the heart has stopped")
	action = Surgery.choose(patient({fixed = false, incisions = 1, usable = {stitches = true}}), inv)
	assert(not action, "do not close before repair")
	print("PASS condition priorities, diagnoses, bones, Fix It prerequisites and missing tools")

	chosen({status = "Awake", diagnosis = "Lung Tumor", incisions = 1, bones = false,
		usable = {ultrasound = true, anesthetic = true, scalpel = true}}, 1262)
	chosen({status = "Coming to", fixed = true, incisions = 1,
		usable = {anesthetic = true, stitches = true, antiseptic = true}}, 1270)
	chosen({diagnosis = "Massive Trauma", fixed = true, incisions = 3, bleed = 3, bones = {0,1},
		usable = {pins = true, stitches = true, clamp = true}}, 1270)
	chosen({status = "Awake", diagnosis = false, temp = 108, fever = 3,
		usable = {ultrasound = true, labkit = true}}, 4318)
	assert(Surgery.choose(patient({incisions = 2, dirt = 3, temp = 101, fever = 1, canFix = true,
		usable = {antiseptic = true, antibiotics = true, anesthetic = true}}), inv) == "fix")
	assert(not Surgery.choose(patient({status = "Awake", usable = {scalpel = true}}), inv),
		"do not cut an awake patient even when the option is offered")
	assert(not Surgery.choose(patient({bones = {0,0}, need = false, usable = {labkit = true, ultrasound = true}}), inv),
		"do not repeat diagnostic tools after their results are already available")
	print("PASS guide priorities: fever emergency, finish a ready repair, close safely, avoid repeated diagnosis")

	local function openRobot(x)
		local reply = call("Surgery", "peek", x, 0)
		ups[nativeOpen][3] = reply.train and 8558 or 4296
		local confirm = function()
			ups[nativeOpen][1] = true
			task.spawn(function()
				local payload = call("Surgery", "start", x, 0)
				ups[nativeOpen][1] = false
				body = {Parent = panel, GetDescendants = function() return {} end}
				render(payload.state)
			end)
		end
		local wrapper = function() confirm() end
		ups[confirm], ups[wrapper] = {call, x, 0, nativeClose, render}, {confirm}
		local cancel = function() layer.Visible = false end
		local button = {Visible = true, IsA = function() return true end,
			Activated = {{Function = cancel}, {Function = wrapper}}}
		body = {Parent = panel, GetDescendants = function() return {button} end}
		layer.Visible = true
	end
	local function queueRobot(x)
		local train = x == 3
		queue[#queue+1] = {action = "peek", arg = x, payload = {train = train, skill = 1}}
		queue[#queue+1] = {action = "start", arg = x, payload = {state = patient({diagnosis = false, usable = {ultrasound = true}})}}
		queue[#queue+1] = {action = "use", arg = 4316, payload = {removed = not train and 4316 or nil,
			state = patient({usable = {scalpel = true}})}}
		queue[#queue+1] = {action = "use", arg = 1260, payload = {removed = not train and 1260 or nil,
			state = patient({incisions = 1, canFix = true})}}
		queue[#queue+1] = {action = "fix", payload = {state = patient({incisions = 1, fixed = true, usable = {stitches = true}})}}
		queue[#queue+1] = {action = "use", arg = 1270, payload = {removed = not train and 1270 or nil,
			add = not train and {{99,2}} or nil, state = patient({done = "won"})}, effect = function() W.fg[0][x] = nil end}
	end

	local binding, gen = reset()
	W.fg[0] = {[1] = 4296, [3] = 8558}
	Surgery.running = false
	assert(Surgery.start())
	task.wait(1)
	assert(#calls == 0, "nearby robots alone must not start")
	queueRobot(3); openRobot(3)
	for _=1,100 do if Surgery.won == 1 then break end; task.wait(0.1) end
	task.wait(1.5)
	assert(Surgery.won == 1 and #calls == 6 and #queue == 0)
	assert(calls[2][2] == 3 and W.fg[0][1] == 4296, "only use the manually selected robot")
	assert(inv:count(4316) == 10 and inv:count(1260) == 10 and inv:count(1270) == 10)
	Surgery.stop()
	queueRobot(1); openRobot(1)
	assert(Surgery.start(), "operate when the robot dialog was already open")
	for _=1,100 do if Surgery.won == 2 then break end; task.wait(0.1) end
	assert(Surgery.won == 2 and #calls == 12 and #queue == 0)
	assert(inv:count(4316) == 9 and inv:count(1260) == 9 and inv:count(1270) == 9 and inv:count(99) == 2)
	assert(calls[8][2] == 1)
	local interval = calls[4].time - calls[3].time
	assert(interval >= 0.399 and interval <= 0.401, "fast replies keep the 0.4-second action interval")
	Surgery.stop()
	print("PASS only starts the wrench-selected robot, even if its dialog was already open")

	binding, gen = reset()
	Surgery.running = false
	Surgery.state = patient({diagnosis = "Nose Job", status = "Awake", usable = {anesthetic = true}})
	queue = {
		{action = "use", arg = 1262, delay = 0.6, payload = {state = patient({usable = {scalpel = true}})}},
		{action = "use", arg = 1260, payload = {state = patient({done = "won"})}},
	}
	assert(Surgery.start())
	for _ = 1, 30 do if Surgery.won == 1 then break end; task.wait(0.1) end
	assert(Surgery.won == 1 and #calls == 2 and #queue == 0)
	interval = calls[2].time - calls[1].time
	assert(interval >= 0.6 and interval < 0.72, "the next tool waits for the server without adding another full interval")
	Surgery.stop()
	print("PASS waits for a slow result and immediately uses the updated state without another full delay")

	binding, gen = reset()
	-- A player menu with Perform Surgery is not the native patient dialog.
	Surgery.step(binding, gen)
	assert(#calls == 0 and Surgery.state == nil)
	queue = {
		{action = "startPlayer", arg = 1234, payload = {state = patient({status = "Heart stopped", usable = {defib = true}})}},
		{action = "use", arg = 4312, payload = {state = patient({done = "won"})}},
	}
	render(call("Surgery", "startPlayer", 1234).state)
	Surgery.step(binding, gen)
	Surgery.step(binding, gen)
	assert(Surgery.won == 1 and #calls == 2 and calls[2][2] == 4312)
	Surgery.stop()
	print("PASS player surgery uses tools only after the manual Perform Surgery action")

	binding, gen = reset()
	Surgery.state = patient({status = "Awake", diagnosis = false, need = false, dirt = 1,
		usable = {ultrasound = true, labkit = true, anesthetic = true, antiseptic = true}})
	queue = {
		{action = "use", arg = 4316, payload = {state = patient({status = "Awake", diagnosis = false,
			need = false, dirt = 1, bones = {0,0}, usable = {labkit = true, anesthetic = true, antiseptic = true}})}},
		{action = "use", arg = 4318, payload = {state = patient({status = "Awake", diagnosis = "Bird Flu",
			need = false, dirt = 1, bones = {0,0}, fever = 2, temp = 103.5,
			usable = {antibiotics = true, anesthetic = true, antiseptic = true}})}},
		{action = "use", arg = 1266, payload = {state = patient({done = "won"})}},
	}
	for _=1,4 do Surgery.step(binding, gen) end
	assert(Surgery.won == 1 and #calls == 3 and #queue == 0)
	Surgery.stop()
	print("PASS realistic awake patient: Ultrasound then Lab Kit then treatment, no unnecessary Antiseptic or Anesthetic")

	binding, gen = reset()
	inv.stock[4316] = 0
	local knownDiagnosis = {diagnosis = "Nose Job", status = "Awake", bones = false,
		usable = {ultrasound = true, anesthetic = true, scalpel = true}}
	Surgery.state = patient(knownDiagnosis)
	local anesthetized = table.clone(knownDiagnosis)
	anesthetized.status = "Unconscious"
	queue = {
		{action = "use", arg = 1262, payload = {state = patient(anesthetized)}},
		{action = "use", arg = 1260, payload = {state = patient({diagnosis = "Nose Job", bones = false,
			incisions = 1, canFix = true, usable = {ultrasound = true, anesthetic = true}})}},
		{action = "fix", payload = {state = patient({diagnosis = "Nose Job", bones = false, fixed = true,
			incisions = 1, usable = {ultrasound = true, stitches = true}})}},
		{action = "use", arg = 1270, payload = {state = patient({done = "won"})}},
	}
	for _=1,5 do Surgery.step(binding, gen) end
	assert(Surgery.won == 1 and #calls == 4 and #queue == 0)
	Surgery.stop()
	print("PASS diagnosed surgery finishes without an Ultrasound when treatment can proceed")

	for _, case in ipairs({
		{name = "Torn Punching Muscle", cuts = 1, dirt = 2, bleed = 0},
		{name = "Gem Cuts", cuts = 2, dirt = 0, bleed = 1},
	}) do
		binding, gen = reset()
		inv.stock[4316] = 0
		local function maladyState(status, dirt, cuts, bleed, fixed, canFix)
			return patient({diagnosis = case.name, status = status, dirt = dirt, bones = false,
				need = false, incisions = cuts, bleed = bleed, fixed = fixed, canFix = canFix,
				usable = {ultrasound = true, antiseptic = true, anesthetic = true, scalpel = true, stitches = true}})
		end
		Surgery.state = maladyState("Awake", case.dirt, 0, case.bleed)
		queue = {}
		local function send(action, arg, state)
			table.insert(queue, {action = action, arg = arg, payload = {state = state}})
		end
		if case.bleed > 0 then send("use", 1270, maladyState("Awake", case.dirt, 0, 0)) end
		for dirt = case.dirt - 1, 0, -1 do send("use", 1264, maladyState("Awake", dirt, 0, 0)) end
		send("use", 1262, maladyState("Unconscious", 0, 0, 0))
		for cut = 1, case.cuts do
			send("use", 1260, maladyState("Unconscious", 0, cut, 0.5, false, cut == case.cuts))
		end
		send("fix", nil, maladyState("Unconscious", 0, case.cuts, 0.5, true))
		for cut = case.cuts - 1, 1, -1 do send("use", 1270, maladyState("Unconscious", 0, cut, 0.5, true)) end
		send("use", 1270, patient({done = "won"}))
		local expected = #queue
		for _ = 1, expected + 1 do Surgery.step(binding, gen) end
		assert(Surgery.won == 1 and #calls == expected and #queue == 0, case.name)
		Surgery.stop()
	end
	print("PASS Torn Muscle cleans through dirt 1; Torn Muscle and Gem Cuts finish without Ultrasound")

	binding, gen = reset()
	for _, name in ipairs({"Broken Heart", "Grumbleteeth", "Chicken Feet"}) do
		chosen({diagnosis = name, bones = false, usable = {ultrasound = true, scalpel = true}}, 4316)
		chosen({diagnosis = name, bones = {0,1}, incisions = 1, need = 2,
			usable = {ultrasound = true, pins = true, scalpel = true}}, 4308)
		local fix = Surgery.choose(patient({diagnosis = name, bones = false, incisions = 1, canFix = true,
			usable = {ultrasound = true, scalpel = true}}), inv)
		assert(fix == "use", "known fractures require the bone check before Fix It")
	end
	assert(not Surgery.choose(patient({diagnosis = "Torn Muscle", bones = false, usable = {ultrasound = true}}), inv),
		"a known non-fracture case never falls back to Ultrasound")
	Surgery.stop()
	print("PASS fracture maladies scan once and then use the reported bone treatment")

	-- Kondisi dari pengujian Train-E nyata: perdarahan 0.5 tetap ada setelah
	-- sayatan, dan Fix It dapat gagal karena Surgeon Skill. Jangan loop Clamp.
	binding, gen = reset()
	local open = patient({diagnosis = "Nose Job", incisions = 1, bleed = 0.5, pool = 0.5, canFix = true,
		usable = {anesthetic = true, clamp = true, labkit = true, ultrasound = true, sponge = true, stitches = true}})
	Surgery.state = open
	local retried = table.clone(open); retried.pool = 1
	local repaired = table.clone(open); repaired.fixed = true; repaired.canFix = false; repaired.pool = 1.5
	queue = {
		{action = "fix", payload = {state = retried}},
		{action = "fix", payload = {state = repaired}},
		{action = "use", arg = 1270, payload = {state = patient({done = "won"})}},
	}
	for _=1,4 do Surgery.step(binding, gen) end
	assert(Surgery.won == 1 and #calls == 3 and #queue == 0)
	Surgery.stop()
	print("PASS observed incision bleeding, failed Fix It retry and stitch completion without Clamp starvation")

	binding, gen = reset()
	local arrested = patient({status = "Heart stopped", pulse = "Extremely weak",
		usable = {transfusion = true, defib = true}})
	Surgery.state = arrested
	queue = {
		{action = "use", arg = 4310, payload = {removed = 4310, state = table.clone(arrested)}},
		{action = "use", arg = 4312, payload = {removed = 4312, state = patient({done = "won"})}},
	}
	for _=1,3 do Surgery.step(binding, gen) end
	assert(Surgery.won == 1 and #calls == 2 and inv:count(4310) == 9)
	Surgery.stop()
	print("PASS after one failed rescue transfusion, Defibrillator takes priority")

	binding, gen = reset()
	local brokenHeart = patient({diagnosis = "Broken Heart", status = "Heart stopped",
		pulse = "Extremely weak", pool = 2, usable = {defib = true, transfusion = true, sponge = true}})
	Surgery.state = brokenHeart
	queue = {
		{action = "use", arg = 4312, payload = {removed = 4312, state = table.clone(brokenHeart)}},
		{action = "use", arg = 4312, payload = {removed = 4312, state = patient({done = "won"})}},
	}
	for _=1,3 do Surgery.step(binding, gen) end
	assert(Surgery.won == 1 and #calls == 2 and inv:count(4310) == 10)
	Surgery.stop()
	chosen({diagnosis = "Broken Heart", status = "Heart stopped", pool = 4, pulse = "Extremely weak",
		usable = {sponge = true, transfusion = true}}, 1258)
	chosen({diagnosis = "Broken Heart", bones = {0,2}, incisions = 1, pool = 2,
		usable = {pins = true, sponge = true, anesthetic = true}}, 1258)
	chosen({diagnosis = "Broken Heart", bones = {0,2}, incisions = 1, pool = 1,
		usable = {pins = true, sponge = true, anesthetic = true}}, 4308)
	print("PASS Broken Heart uses both available shocks and clears low visibility before using Pins")

	binding, gen = reset()
	local dirty = patient({dirt = 3, usable = {antiseptic = true, scalpel = true}})
	Surgery.state = dirty
	for i=1,5 do
		local failed = table.clone(dirty); failed.log = {"attempt " .. i}
		queue[i] = {action = "use", arg = 1264, payload = {removed = 1264, state = failed}}
	end
	for _=1,6 do Surgery.step(binding, gen) end
	assert(#calls == 5 and inv:count(1264) == 5 and not Surgery.running and Surgery.status:find("tanpa perbaikan"))
	print("PASS repeated Antiseptic failures stop without spending a sixth tool")

	binding, gen = reset()
	local deepCut = patient({diagnosis = "Brain Tumor", bones = {0,0}, need = 5, usable = {scalpel = true}})
	Surgery.state = deepCut
	for i=1,5 do
		local advanced = table.clone(deepCut)
		advanced.incisions, advanced.bleed, advanced.canFix = i, i*.5, i==5
		queue[i] = {action = "use", arg = 1260, payload = {removed = 1260, state = advanced}}
	end
	queue[6] = {action = "fix", payload = {state = patient({done = "won"})}}
	for _=1,7 do Surgery.step(binding, gen) end
	assert(Surgery.won == 1 and #calls == 6 and inv:count(1260) == 5)
	Surgery.stop()
	print("PASS tool repetition progresses through all required incisions before Fix It")

	-- Train-E nyata mengubah tulang hancur -> patah setelah Pins. Near coma
	-- tetap menawarkan anesthetic, tetapi tidak boleh diberi dosis lagi.
	binding, gen = reset()
	local function fractured(status, incisions, bones, pins)
		return patient({diagnosis = "Broken Leg", fixed = true, need = false,
			status = status, incisions = incisions, bones = bones, bleed = incisions * 0.5,
			usable = {anesthetic = true, scalpel = true, pins = pins, splint = true,
				stitches = true, sponge = true, labkit = true}})
	end
	Surgery.state = fractured("Awake", 0, {0,1}, false)
	queue = {
		{action = "use", arg = 1262, payload = {state = fractured("Unconscious", 0, {0,1}, false)}},
		{action = "use", arg = 1260, payload = {state = fractured("Coming to", 1, {0,1}, true)}},
		{action = "use", arg = 1262, payload = {state = fractured("Near coma", 1, {0,1}, true)}},
		{action = "use", arg = 4308, payload = {state = fractured("Near coma", 1, {1,0}, true)}},
		{action = "use", arg = 1270, payload = {state = fractured("Near coma", 0, {1,0}, true)}},
		{action = "use", arg = 1268, payload = {state = patient({done = "won"})}},
	}
	for _=1,7 do Surgery.step(binding, gen) end
	assert(Surgery.won == 1 and #calls == 6 and #queue == 0)
	Surgery.stop()
	print("PASS shattered-bone incision, Pins, closure before external Splint and no extra anesthetic in Near coma")

	binding, gen = reset()
	Surgery.stop()
	binding.render(patient({status = "Heart stopped", usable = {defib = true}}))
	assert(Surgery.state.status == "Heart stopped", "observer captures native manual operation")
	queue = {{action = "use", arg = 4312, payload = {removed = 4312, state = patient({done = "won"})}}}
	assert(Surgery.start())
	for _=1,50 do if Surgery.won == 1 then break end; task.wait(0.1) end
	assert(Surgery.won == 1 and #calls == 1 and inv:count(4312) == 9)
	Surgery.stop()
	print("PASS observed manual operation resumes without starting a second session")

	binding, gen = reset()
	Surgery.state = patient({status = "Heart stopped", usable = {defib = true}})
	queue = {{action = "use", arg = 4312, delay = 1, payload = {removed = 4312, state = patient({done = "won"})}}}
	task.spawn(function() task.wait(0.2); Surgery.stop("pause") end)
	Surgery.step(binding, gen)
	assert(not Surgery.running and Surgery.pending and ups[nativeOpen][1])
	assert(not Surgery.start(), "keep late request serialized after toggling off")
	task.wait(1)
	assert(not Surgery.pending and not ups[nativeOpen][1] and inv:count(4312) == 9 and #calls == 1)
	print("PASS Stop cancels future actions while applying its pending server result once")

	binding, gen = reset()
	local spawn = task.spawn
	task.spawn = function(fn)
		task.spawn = spawn
		Surgery.stop("pause before send")
		spawn(fn)
	end
	assert(not Surgery.request(binding, gen, "use", 4316))
	task.wait(0.1)
	assert(#calls == 0 and not Surgery.pending and not ups[nativeOpen][1])
	print("PASS a canceled queued request sends no tool action")

	binding, gen = reset()
	queue = {{action = "use", delay = 13, payload = {removed = 1258, state = patient({pool = 0})}}}
	Surgery.state = patient({pool = 4, usable = {sponge = true}})
	Surgery.step(binding, gen)
	assert(not Surgery.running and Surgery.pending and #calls == 1)
	assert(not Surgery.start())
	task.wait(1.5)
	assert(not Surgery.pending and inv:count(1258) == 9 and #calls == 1)
	print("PASS timeout stops without replaying a possibly accepted tool request")

	binding, gen = reset()
	queue = {{action = "use", delay = 0.5, payload = {removed = 1258, state = patient({})}}}
	task.spawn(function() task.wait(0.1); W.fg = {} end)
	local before = rendered
	assert(not Surgery.request(binding, gen, "use", 1258))
	task.wait(0.6)
	assert(rendered == before and inv:count(1258) == 10, "old grid ACK must not alter a refreshed inventory or UI")
	assert(not Surgery.alive(gen, binding))
	local replacement = assert(Surgery.attach())
	assert(replacement ~= binding and Surgery.state == nil)
	print("PASS same-name world reload invalidates state and observer before resuming")

	binding, gen = reset()
	queue = {{action = "use", reject = "Tool unavailable"}}
	Surgery.state = patient({pool = 4, usable = {sponge = true}})
	Surgery.step(binding, gen)
	assert(not Surgery.running and Surgery.status == "Tool unavailable" and inv:count(1258) == 10)
	assert(not ups[nativeOpen][1] and not Surgery.pending)
	binding, gen = reset()
	Surgery.state = patient({done = "lost", why = "Too much blood loss", malpractice = false})
	Surgery.step(binding, gen)
	assert(not Surgery.running and Surgery.lost == 1 and #calls == 0)
	print("PASS server rejection and failed operations stop without repeated consumables")

	binding, gen = reset()
	Surgery.running = false; Factory.running = true
	assert(not Surgery.start() and #calls == 0)
	Factory.running = false
	Hub.recovery.read = function() return {world = "WAITING", guardCheck = true} end
	assert(not Surgery.start())
	Hub.recovery.read = function() return {} end
	picker = true; assert(not Surgery.start()); picker = false
	print("PASS active farming, guarded recovery and lobby block Auto Surgery startup")

	local control, paragraph
	local section = {}
	function section:Paragraph(config)
		paragraph = {text = config.Desc, SetDesc = function(self, value) self.text = value end}
		return paragraph
	end
	function section:Toggle(config)
		control = {Value = config.Value, Callback = config.Callback}
		function control:Set(value, fire)
			self.Value = value
			if fire ~= false then self.Callback(value) end
		end
		return control
	end
	local surgeryTab = {Section = function() return section end}
	-- INSERT SURGERY UI HERE
	Factory.running = true; control:Set(true)
	assert(not control.Value and paragraph.text:find("matikan auto farming"))
	Factory.running = false
	control:Set(true); assert(control.Value and Surgery.running)
	control:Set(false); assert(not control.Value and not Surgery.running)
	assert(#calls == 0)
	local captured = Surgery.state
	Surgery.detach(); render(patient({}))
	assert(Surgery.state == nil and captured == nil)
	for _, unload in ipairs(Hub.unload) do unload() end
	assert(not Surgery.running and not Surgery.binding and not ups[nativeOpen][1])
	print("PASS actual UI toggle, failed-start reset, silent sync and unload cleanup")
end)

local iterations = 0
while #jobs > 0 do
	iterations += 1; assert(iterations < 10000, "scheduler did not finish")
	table.sort(jobs, function(a,b) return a.at < b.at end)
	local job = table.remove(jobs, 1)
	clock = math.max(clock, job.at)
	local ok, delay = coroutine.resume(job.co)
	assert(ok, debug and tostring(delay))
	if coroutine.status(job.co) ~= "dead" then
		job.at = clock + (delay or 0.01)
		jobs[#jobs + 1] = job
	end
end
