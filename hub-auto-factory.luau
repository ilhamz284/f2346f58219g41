--// ============================================================
--// Human Hub
--// Script hub dengan gerak tombol A/D dan Space untuk lintas lantai.
--// Fitur #1 : Auto Dirt Farm - menggali lorong 1 block di atas lantai
--//            (foreground + cave background), menyisir map bolak-balik
--//            lalu turun satu lantai lewat poros di tepi, sampai jadi
--//            lantai bertingkat.
--// Fitur #2 : PNB (Place and Break): blok solid di depan pemain,
--//            background dan blok non-solid pada tile pemain, dengan Auto Collect.
--// Fitur #3 : Auto Harvest / Auto Plant dengan seed pilihan dari inventory.
--// Fitur #4 : Auto Factory: panen sampai blok penuh / tree habis,
--//            PNB sampai blok habis, tanam sampai seed habis.
--// Fitur #5 : Auto Clear World: bersihkan foreground/background yang terjangkau.
--//
--// Prinsip gerak:
--//   - PC: keypress A/D + Space (VirtualInputManager)
--//   - Android: tombol MobileGui bawaan game (Left/Right/Jump) karena
--//     SendKeyEvent tidak selalu diteruskan executor mobile
--//   - karakter yang terjepit di tepi/pojok world dilepas otomatis lalu
--//     path dihitung ulang, tidak langsung menyerah
--//   - factory berjalan ke poros, jatuh, atau melompat dengan input game
--//   - jalan lurus tetap mulus; jeda hanya saat berganti aksi
--//   - berhenti dulu sebelum memukul tile, lalu lanjut jalan
--//
--// Catatan game (terverifikasi 2026):
--//   - fungsi hit/setTile dibuat obfuscate, jadi dicari lewat upvalue
--//     world (bukan lewat nama source).
--//   - Dirt (id 2) hancur dalam 2 pukulan.
--//   - kecepatan jalan game ~7 tile/detik; jangan dipaksa lebih.
--// ============================================================

--// ===== 0. STATE HUB & BERSIH-BERSIH =====
local Hub = {
	version = "0.4.182",
	conns = {},
	unload = {},
	ui = {},
	remote = false,
	bus = nil,
	dead = false,
}
local HUB_TOKEN = tostring(math.floor(os.clock() * 1000)) .. "_" .. tostring(math.random(100000, 999999))

--// ===== 0a. HENTIKAN INSTANCE LAMA =====
-- Di Android (Delta) setiap Execute bisa punya _G sendiri, jadi run lama
-- tidak ketemu lewat _G dan tetap hidup: window jadi dobel dan dua thread
-- berebut menggerakkan karakter. Instance didaftarkan di semua kanal global
-- yang biasa dipakai executor, ditambah sinyal BindableEvent yang bertahan
-- antar-execute karena berupa Instance.
local function uiContainer()
	local ok, hui = pcall(function()
		return gethui and gethui() or nil
	end)
	if ok and hui then
		return hui
	end
	local lp = game:GetService("Players").LocalPlayer
	return lp and lp:FindFirstChild("PlayerGui") or nil
end

local function hubGlobals()
	local list = {}
	list[#list + 1] = _G
	local okEnv, env = pcall(function()
		return getgenv and getgenv() or nil
	end)
	if okEnv and type(env) == "table" and env ~= _G then
		list[#list + 1] = env
	end
	local okShared, sh = pcall(function()
		return shared
	end)
	if okShared and type(sh) == "table" and sh ~= _G and sh ~= env then
		list[#list + 1] = sh
	end
	return list
end

local function findHubBus()
	local root = uiContainer()
	if not root then
		return nil
	end
	local bus = root:FindFirstChild("HumanHubBus")
	if bus and bus:IsA("BindableEvent") then
		return bus
	end
	return nil
end

local function killPrevious()
	local killed = false
	for _, env in ipairs(hubGlobals()) do
		local prevHub = env.__HumanHub
		if type(prevHub) == "table" and type(prevHub.shutdown) == "function" and prevHub ~= Hub then
			pcall(prevHub.shutdown)
			killed = true
		end
		pcall(function()
			env.__HumanHub = nil
		end)
		pcall(function()
			env.__HumanHubShutdown = nil
		end)
	end
	local bus = findHubBus()
	if bus then
		-- Handler BindableEvent dijalankan tertunda di thread sinyal. Panggilan
		-- langsung di atas hanya membersihkan state Lua (Hub.dead + loop
		-- berhenti); kerja engine dari chunk lama (Destroy GUI, input) bisa
		-- diabaikan executor, jadi handler bus yang benar-benar menutupnya.
		pcall(function()
			bus:Fire("shutdown")
		end)
		killed = true
		-- Beri satu frame supaya handler sempat jalan. Window run lama juga
		-- dihapus sendiri di bawah sebelum window baru dibuat, jadi ini hanya
		-- pengaman, bukan syarat.
		task.wait(0.1)
	end
	if killed then
		task.wait(0.05)
	end
	return killed
end

killPrevious()

function Hub.publish()
	if Hub.dead then
		return
	end
	for _, env in ipairs(hubGlobals()) do
		pcall(function()
			env.__HumanHub = Hub
		end)
	end
	pcall(function()
		_G.__HumanHubShutdown = Hub.shutdown
	end)
end

function Hub.keep(conn)
	if Hub.dead then
		pcall(function()
			conn:Disconnect()
		end)
		return conn
	end
	table.insert(Hub.conns, conn)
	return conn
end

function Hub.onUnload(fn)
	if Hub.dead then
		return
	end
	table.insert(Hub.unload, fn)
end

-- Window WindUI ditaruh di gethui()/PlayerGui dan tidak ikut mati saat
-- script dijalankan ulang. Semua penghapusan dibungkus pcall supaya
-- container aneh (gethui nil / instance terkunci) tidak menggagalkan reload.
-- Tiap window diberi tanda HumanHubOwner berisi token instance-nya. Saat
-- shutdown (often telat, lewat thread sinyal) hanya window bertanda token
-- sendiri yang dihapus, jadi window run baru tidak ikut kena.
local GUI_OWNER = "HumanHubOwner"

local function guiOwner(c)
	local ok, owner = pcall(function()
		return c:GetAttribute(GUI_OWNER)
	end)
	return ok and owner or nil
end

local function destroyHubGui(onlyMine)
	local function shouldKill(c)
		if not onlyMine then
			return true
		end
		local owner = guiOwner(c)
		return owner == nil or owner == HUB_TOKEN
	end
	local root = uiContainer()
	if root and root.GetChildren then
		pcall(function()
			for _, c in ipairs(root:GetChildren()) do
				if (c.Name == "WindUI" or c.Name:sub(1, 7) == "WindUI/") and shouldKill(c) then
					pcall(function()
						c:Destroy()
					end)
				end
			end
		end)
	end
	local lp = game:GetService("Players").LocalPlayer
	local playerGui = lp and lp:FindFirstChild("PlayerGui")
	for _, folder in ipairs({ game:GetService("CoreGui"), playerGui }) do
		if folder and folder.GetChildren then
			pcall(function()
				for _, c in ipairs(folder:GetChildren()) do
					if (c.Name == "WindUI" or c.Name == "Rayfield" or c.Name == "FluentUI") and shouldKill(c) then
						pcall(function()
							c:Destroy()
						end)
					end
				end
			end)
		end
	end
end

-- Dipanggil tepat setelah window dibuat: tandai ScreenGui WindUI sebagai milik
-- instance ini. Saat startup semua window lama sudah dihapus, jadi ScreenGui
-- tanpa tanda pasti milik kita.
function Hub.claimGui()
	local root = uiContainer()
	if not root or not root.GetChildren then
		return
	end
	pcall(function()
		for _, c in ipairs(root:GetChildren()) do
			if (c.Name == "WindUI" or c.Name:sub(1, 7) == "WindUI/") and guiOwner(c) == nil then
				pcall(function()
					c:SetAttribute(GUI_OWNER, HUB_TOKEN)
				end)
			end
		end
	end)
end

function Hub.shutdown()
	Hub.dead = true
	for _, fn in ipairs(Hub.unload) do
		pcall(fn)
	end
	table.clear(Hub.unload)
	for _, c in ipairs(Hub.conns) do
		pcall(function()
			c:Disconnect()
		end)
	end
	table.clear(Hub.conns)
	for _, env in ipairs(hubGlobals()) do
		if env.__HumanHub == Hub then
			pcall(function()
				env.__HumanHub = nil
			end)
		end
		if env.__HumanHubShutdown == Hub.shutdown then
			pcall(function()
				env.__HumanHubShutdown = nil
			end)
		end
	end
	destroyHubGui(true)
end

-- Bus dipakai run berikutnya untuk mematikan instance ini walau _G-nya
-- terpisah. Bus sengaja tidak dihapus saat shutdown agar instance lain yang
-- masih hidup tetap bisa menerima sinyal yang sama.
do
	local bus = findHubBus()
	if not bus then
		bus = Instance.new("BindableEvent")
		bus.Name = "HumanHubBus"
		local okParent = pcall(function()
			bus.Parent = uiContainer()
		end)
		if not okParent or not bus.Parent then
			bus = nil
		end
	end
	if bus then
		Hub.bus = bus
		-- Atribut token lama (versi yang sempat memakainya) dibersihkan supaya
		-- bus tidak menumpuk sampah; liveness tidak lagi bergantung padanya.
		pcall(function()
			for k in pairs(bus:GetAttributes()) do
				bus:SetAttribute(k, nil)
			end
		end)
		Hub.keep(bus.Event:Connect(function(msg)
			if msg == "shutdown" then
				-- Handler ini jalan di thread sinyal. filtergc di thread itu
				-- menggantung, jadi tandai dulu supaya panicRelease dilewati.
				Hub.remote = true
				Hub.shutdown()
			end
		end))
	end
end
Hub.publish()

destroyHubGui()

--// ===== 1. SERVICES & UTIL =====
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local VIM = game:GetService("VirtualInputManager")

local function rnd(a, b)
	return a + math.random() * (b - a)
end

local function log(msg)
	print("[HumanHub] " .. tostring(msg))
end

-- The lobby is a different Roblox place. Lua globals and the in-world
-- controller are gone after teleport, so the next run needs a checkpoint.
do
	local lobbyPlace = 113448687145837
	local player = Players.LocalPlayer
	local http = game:GetService("HttpService")
	local file = player and ("HumanHub_FactoryResume_" .. player.UserId .. ".json")
	-- The game can also run a world in the former lobby place. Its native
	-- GameGui is stronger evidence than the historical Place ID.
	local playerGui = player and player:FindFirstChild("PlayerGui")
	local worldGui = playerGui and playerGui:FindFirstChild("GameGui")
	local recovery = { queued = false, lobby = game.PlaceId == lobbyPlace and worldGui == nil }
	Hub.recovery = recovery
	local phases = { harvest = true, pnb = true, plant = true, store = true, collect = true, grow = true }
	-- PreloadAsync dapat menunggu render selamanya ketika kamera baru masih
	-- 1x1 saat teleport dalam keadaan minimized. Pasang sebelum bootstrap game.
	-- Aset tetap dimuat, tetapi penantian dipindah ke thread background.
	local preloadGuardSource = [=[
local env = getgenv and getgenv() or _G
if env.__HumanHubPreloadGuard then return env.__HumanHubPreloadGuard end
if type(hookfunction) ~= "function" or type(restorefunction) ~= "function"
 or type(hookmetamethod) ~= "function" or type(getnamecallmethod) ~= "function"
 or type(newcclosure) ~= "function" then return nil end
local provider = game:GetService("ContentProvider")
local target = provider.PreloadAsync
local guard = { active = true, deferred = 0 }
local original, originalNamecall
local function preload(self, assets, callback)
 local camera = workspace.CurrentCamera
 local viewport = camera and camera.ViewportSize
 if not guard.active or not viewport or viewport.X > 1 or viewport.Y > 1 then
  return original(self, assets, callback)
 end
 guard.deferred += 1
 task.defer(function() pcall(original, self, assets, callback) end)
 return
end
function guard.restore()
 if not guard.active then return end
 guard.active = false
 pcall(restorefunction, target)
 if originalNamecall then pcall(hookmetamethod, game, "__namecall", originalNamecall) end
 if env.__HumanHubPreloadGuard == guard then env.__HumanHubPreloadGuard = nil end
end
local ok, value = pcall(hookfunction, target, preload)
if not ok then return nil end
original = value
local installed, previous = pcall(hookmetamethod, game, "__namecall", newcclosure(function(self, ...)
 if self == provider and getnamecallmethod() == "PreloadAsync" then return preload(self, ...) end
 return originalNamecall(self, ...)
end))
if not installed then guard.restore(); return nil end
originalNamecall = previous
env.__HumanHubPreloadGuard = guard
task.delay(180, guard.restore)
return guard
]=]
	-- Guard bertahan jika beberapa loader mengganti instance hub saat boot.
	-- Pulihkan setelah world siap, atau otomatis setelah 180 detik.

	function recovery.read()
		if not file or type(readfile) ~= "function" then return nil end
		local ok, value = pcall(function() return http:JSONDecode(readfile(file)) end)
		if not ok or type(value) ~= "table" or type(value.world) ~= "string"
			or not value.world:match("^[A-Z0-9]+$") or #value.world > 24
			or (value.mode ~= nil and value.mode ~= "factory" and value.mode ~= "dirt" and value.mode ~= "materials" and value.mode ~= "clone")
			or (value.mode ~= "dirt" and value.mode ~= "materials" and value.mode ~= "clone" and (type(value.seedId) ~= "number" or value.seedId < 1
				or value.seedId % 1 ~= 0 or not phases[value.phase]))
			or (value.rejoinAt ~= nil and (type(value.rejoinAt) ~= "number" or value.rejoinAt ~= value.rejoinAt))
			or (value.guardRetryAt ~= nil and type(value.guardRetryAt) ~= "number")
			or type(value.expires) ~= "number" or value.expires <= os.time()
			or type(value.attempts) ~= "number" or value.attempts < 0 or value.attempts % 1 ~= 0 then return nil end
		return value
	end

	function recovery.write(value)
		if not file or type(writefile) ~= "function" then return false end
		return (pcall(function() writefile(file, http:JSONEncode(value)) end))
	end

	function recovery.arm()
		if recovery.queued or game.GameId ~= 10773501077 or not file then return end
		local queue = queue_on_teleport or queueonteleport or queue_on_tp
		if type(queue) ~= "function" then return end
		local source = string.format([[
local ok, state = pcall(function()
	return game:GetService("HttpService"):JSONDecode(readfile(%q))
end)
if not ok or type(state) ~= "table" or type(state.expires) ~= "number" or state.expires <= os.time() then return end
if game.GameId == 10773501077 then
	pcall(function()
%s
	end)
end
if not game:IsLoaded() then game.Loaded:Wait() end
if game.GameId ~= 10773501077 then return end
local url = "https://raw.githubusercontent.com/ilhamz284/f2346f58219g41/codex/auto-factory/hub.luau"
local run = loadstring(game:HttpGet(url .. "?refresh=" .. tostring(DateTime.now().UnixTimestampMillis)))
if run then run() end
]], file, preloadGuardSource)
		recovery.queued = pcall(queue, source)
	end

	if recovery.lobby then
		local saved = recovery.read()
		if not saved then return end
		local remotes = game:GetService("ReplicatedStorage"):WaitForChild("MenuRemotes", 15)
		local enter = remotes and remotes:WaitForChild("Enter", 10)
		if Hub.dead or not enter or not enter:IsA("RemoteFunction") then return end
		local refused = false
		local failed = remotes:FindFirstChild("Failed")
		local function logFailure(reason)
			local message = tostring(reason or "teleport gagal")
			local lower = message:lower()
			if lower:find("ban", 1, true) or lower:find("permission", 1, true)
				or lower:find("access", 1, true) or lower:find("private", 1, true) then
				refused = true
				recovery.write({})
			end
			log("Factory: " .. message)
		end
		if failed and failed:IsA("RemoteEvent") then
			Hub.keep(failed.OnClientEvent:Connect(logFailure))
		end
		recovery.arm()
		task.spawn(function()
			while not Hub.dead and not refused do
				local state = recovery.read()
				if not state or (not state.guardCheck and state.attempts >= 3) then break end
				local retryAt = math.max(state.rejoinAt or 0, state.guardRetryAt or 0)
				if state.guardCheck and retryAt > os.time() then
					task.wait(math.min(2, retryAt - os.time()))
					continue
				end
				state.attempts += 1
				if state.guardCheck then
					state.guardRetryAt = os.time() + 180
					state.expires = os.time() + 600
				end
				if not recovery.write(state) then break end
				log(string.format("Factory: masuk kembali ke %s (%d/3)", state.world, state.attempts))
				-- Same request as the lobby's Enter World button.
				local ok, accepted, reason = pcall(enter.InvokeServer, enter, state.world)
				if ok and not accepted then logFailure(reason) end
				task.wait(state.guardCheck and 2 or (ok and accepted and 25 or 8))
			end
			if not Hub.dead and not refused then log("Factory: percobaan kembali ke world selesai; cek lobby") end
		end)
		return
	end
end

--// ===== 1b. ANTI-AFK =====
-- Roblox memutus koneksi setelah ±20 menit tanpa input pengguna. Gerakan bot
-- (Humanoid, world.goTo, tombol MobileGui) tidak dihitung sebagai input, jadi
-- timer itu tetap berjalan walau karakter terus bergerak. Karena itu input
-- virtual dikirim berkala, dan sekali lagi saat sinyal Idled muncul. Kalau
-- VirtualUser tidak tersedia di executor, pakai input executor sebagai cadangan.
local AntiAFK = { enabled = true, pokes = 0, lastAt = 0, lastHow = nil, every = 240 }

local function idlePoke()
	local vuOK, vu = pcall(function()
		return game:GetService("VirtualUser")
	end)
	if vuOK and vu then
		if pcall(function()
			vu:CaptureController()
			vu:ClickButton2(Vector2.new(0, 0))
		end) then
			return "VirtualUser klik-kanan"
		end
		if pcall(function()
			vu:ClickButton1(Vector2.new(0, 0))
		end) then
			return "VirtualUser klik-kiri"
		end
	end
	local vimOK, vim = pcall(function()
		return game:GetService("VirtualInputManager")
	end)
	if vimOK and vim then
		if pcall(function()
			vim:SendMouseButtonEvent(0, 0, 0, true, game, 1)
			task.wait(0.05)
			vim:SendMouseButtonEvent(0, 0, 0, false, game, 1)
		end) then
			return "VirtualInputManager"
		end
	end
	if type(mousemoverel) == "function" then
		if pcall(mousemoverel, 0, 0) then
			return "mousemoverel"
		end
	end	if type(keypress) == "function" then
		if pcall(keypress, Enum.KeyCode.LeftShift) then
			return "keypress"
		end
	end
	return nil
end

local function idlePokeOnce()
	if not AntiAFK.enabled then
		return nil
	end
	local how = idlePoke()
	if how then
		AntiAFK.pokes += 1
		AntiAFK.lastHow = how
		AntiAFK.lastAt = os.clock()
	end
	return how
end

AntiAFK.poke = idlePokeOnce

local function startAntiAFK()
	local lp = Players.LocalPlayer
	if lp then
		Hub.keep(lp.Idled:Connect(function()
			local how = idlePokeOnce()
			log("anti-AFK: input dikirim (" .. tostring(how or "gagal") .. ")")
		end))
	end
	Hub.onUnload(function()
		AntiAFK.enabled = false
	end)
	task.spawn(function()
		while AntiAFK.enabled and not Hub.dead do
			task.wait(AntiAFK.every)
			if AntiAFK.enabled and not Hub.dead then
				idlePokeOnce()
			end
		end
	end)
	log("anti-AFK aktif: input virtual tiap " .. tostring(AntiAFK.every) .. " detik")
end

Hub.antiAFK = AntiAFK
startAntiAFK()

--// ===== 1c. AUTO CLAIM DAILY QUEST =====
-- Quest harian diklaim lewat jalur yang sama dengan tombol klaim di UI game:
-- modul ByteNet "World" menyediakan call("Quests", "list") dan
-- call("Quests", "claim", id). Modul itu tidak diparentkan ke DataModel, jadi
-- dicari lewat bentuk tabelnya (CALLS/EVENTS/call/on). Hanya quest dengan
-- have >= need dan belum claimed yang dikirim, supaya tidak ada spam ke server.
local Quest = {
	enabled = false,
	-- Quest harian tidak berubah cepat; klaim tiap 3 jam sudah cukup dan
	-- menghindari permintaan ke server tiap beberapa detik.
	every = 3 * 60 * 60,
	claims = 0,
	status = "idle",
	lastTick = 0,
	net = nil,
	thread = nil,
	busy = false,
	lastTry = {},
}

local function questNet()
	if Quest.net and type(Quest.net.call) == "function" then
		return Quest.net
	end
	if type(filtergc) ~= "function" then
		return nil
	end
	local ok, found = pcall(filtergc, "table", { Keys = { "CALLS", "EVENTS", "call", "on" } })
	if not ok or type(found) ~= "table" then
		return nil
	end
	local list = found
	if type(found[1]) ~= "table" then
		list = { found }
	end
	for _, t in ipairs(list) do
		if type(t) == "table" and type(t.call) == "function"
			and type(t.CALLS) == "table" and type(t.CALLS.Quests) == "table" then
			Quest.net = t
			return t
		end
	end
	return nil
end

-- call() menunggu jawaban server dengan coroutine.yield, jadi harus dijalankan
-- di thread sendiri lalu ditunggu dengan batas waktu. Kalau dipanggil langsung,
-- loop factory bisa ikut macet saat server diam.
local function questCall(action, ...)
	local net = questNet()
	if not net then
		return false, "modul jaringan quest tidak ditemukan"
	end
	local args = table.pack(...)
	local box = { done = false }
	task.spawn(function()
		local r = table.pack(pcall(net.call, "Quests", action, table.unpack(args, 1, args.n)))
		box.result = r
		box.done = true
	end)
	local started = os.clock()
	while not box.done and os.clock() - started < 9 do
		task.wait(0.1)
	end
	local r = box.result
	if not r then
		return false, "server tidak menjawab"
	end
	if not r[1] then
		return false, tostring(r[2])
	end
	-- r[2] = flag sukses dari server, r[3] = pesan/tabel quests, r[4] = gems
	return r[2] ~= false, r[3], r[4], r[5]
end

local function questDuration(seconds)
	seconds = math.max(0, math.floor(tonumber(seconds) or 0))
	local h = math.floor(seconds / 3600)
	local m = math.floor((seconds % 3600) / 60)
	if h > 0 then
		return string.format("%dj %dm", h, m)
	end
	return string.format("%dm", m)
end

local function questCheck()
	local okList, data = questCall("list")
	if not okList or type(data) ~= "table" or type(data.quests) ~= "table" then
		return nil, type(data) == "string" and data or "daftar quest tidak terbaca"
	end
	local total, already = 0, 0
	local ready = {}
	for _, q in ipairs(data.quests) do
		if type(q) == "table" and q.id ~= nil then
			total += 1
			local need = tonumber(q.need) or 0
			local have = tonumber(q.have) or 0
			if q.claimed then
				already += 1
			elseif need > 0 and have >= need then
				ready[#ready + 1] = q
			end
		end
	end
	local names, gems = {}, nil
	for _, q in ipairs(ready) do
		local id = tostring(q.id)
		-- Jangan ulangi klaim yang baru gagal; server bisa menolak sesaat.
		if os.clock() - (Quest.lastTry[id] or 0) >= 45 then
			Quest.lastTry[id] = os.clock()
			local okClaim, msg, _, g = questCall("claim", q.id)
			if okClaim then
				names[#names + 1] = tostring(q.text or id)
				gems = g or gems
				Quest.claims += 1
			elseif type(msg) == "string" and #msg > 0 then
				Quest.lastError = msg
			end
		end
	end
	return {
		total = total,
		done = already + #names,
		claimed = names,
		gems = gems,
		resetIn = data.resetIn,
	}
end

local function questStatusText(info)
	local parts = { string.format("%d/%d quest selesai", info.done, info.total) }
	if #info.claimed > 0 then
		parts[#parts + 1] = "diklaim: " .. table.concat(info.claimed, ", ")
	end
	if info.gems then
		parts[#parts + 1] = "gems " .. tostring(info.gems)
	end
	if tonumber(info.resetIn) then
		parts[#parts + 1] = "reset " .. questDuration(info.resetIn)
	end
	return table.concat(parts, " | ")
end

-- Satu putaran cek + klaim. Dipakai loop berkala dan tombol "Cek sekarang".
local function questRunCheck()
	if Quest.busy then
		return nil, "sedang memeriksa"
	end
	Quest.busy = true
	local ok, info, err = pcall(questCheck)
	Quest.busy = false
	-- Kalau Auto Factory sudah dimatikan saat cek ini selesai, biarkan status
	-- "menunggu Auto Factory" yang dipasang Factory.stop.
	local function setStatus(text)
		if Quest.enabled then
			Quest.status = text
		end
	end
	if not ok then
		setStatus("gagal cek: " .. tostring(info))
		return nil, tostring(info)
	end
	if not info then
		setStatus("gagal: " .. tostring(err))
		return nil, tostring(err)
	end
	setStatus(questStatusText(info))
	Quest.lastTick = os.clock()
	if #info.claimed > 0 then
		log("quest diklaim: " .. table.concat(info.claimed, ", "))
	end
	return info
end

function Quest.forceCheck()
	if Quest.busy then
		return false
	end
	task.spawn(function()
		questRunCheck()
	end)
	return true
end

function Quest.setEnabled(on)
	Quest.enabled = on and true or false
	if not Quest.enabled then
		-- Jangan timpa "idle" saat toggle dibuat dalam keadaan mati.
		Quest.status = (Quest.thread or Quest.claims > 0 or Quest.lastTick > 0) and "dimatikan" or "idle"
		return
	end
	if Quest.thread then
		-- Thread lama bisa sedang menunggu jeda 3 jam. Bangunkan supaya Auto
		-- Factory yang dinyalakan lagi langsung melakukan cek pertama.
		Quest.poke = true
		if not Quest.busy then
			Quest.status = "memeriksa daftar quest..."
		end
		return
	end
	Quest.status = "memeriksa daftar quest..."
	if not questNet() then
		Quest.status = "menunggu modul jaringan quest..."
	end
	local hub = Hub
	Quest.thread = task.spawn(function()
		-- Cek pertama langsung, lalu tiap Quest.every (3 jam) supaya server
		-- tidak dibebani permintaan terus-menerus.
		task.wait(1)
		while Quest.enabled and not Hub.dead and _G.__HumanHub == hub do
			questRunCheck()
			local waited = 0
			while Quest.enabled and waited < Quest.every and not Hub.dead do
				task.wait(2)
				if Quest.poke then
					Quest.poke = false
					break
				end
				waited += 2
			end
		end
		-- Jangan timpa pesan "menunggu Auto Factory" yang dipasang Factory.stop.
		if Quest.status ~= "menunggu Auto Factory" then
			Quest.status = "dimatikan"
		end
		Quest.thread = nil
	end)
end

Hub.onUnload(function()
	Quest.enabled = false
end)

Hub.quest = Quest

--// ===== 2. BINDING KE DALAM GAME =====
-- W = tabel world (fg/bg/name/w/h + goTo), CT = controller (state/solidAt),
-- hit = fungsi pukul tile milik game, setTile = fungsi pasang tile.
local Bind = { W = nil, CT = nil, hit = nil, setTile = nil, inv = nil, context = nil :: any, name = nil, retryAt = 0 }

local function pickTable(matches, need)
	if type(matches) ~= "table" then
		return nil
	end
	if type(matches[1]) ~= "table" then
		matches = { matches }
	end
	for _, t in ipairs(matches) do
		if type(t) == "table" then
			local ok = true
			for _, k in ipairs(need) do
				if type(t[k]) ~= "function" then
					ok = false
					break
				end
			end
			if ok then
				return t
			end
		end
	end
	return nil
end

local function findFnByWorld(fname, world)
	local ok, list = pcall(function() return filtergc("function", { Name = fname }) end)
	if not ok or type(list) ~= "table" then
		return nil
	end
	for _, f in ipairs(list) do
		local okInfo, info = pcall(debug.getinfo, f)
		if okInfo and info then
			for i = 1, (info.nups or 0) do
				local okUp, v = pcall(debug.getupvalue, f, i)
				if okUp and v == world then
					return f
				end
				-- Game v1945 memindahkan fungsi aksi ke modul context. Tetap
				-- cocokkan identitas world, bukan nama/path modul obfuscate.
				if okUp and type(v) == "table" and v.world == world then
					return f, v
				end
			end
		end
	end
	return nil
end

function Bind.invalidate()
	Bind.W, Bind.CT, Bind.hit, Bind.setTile, Bind.inv, Bind.name, Bind.context = nil, nil, nil, nil, nil, nil, nil
end

local function validInventory(t)
		return type(t) == "table" and type(t.slots) == "table"
			and type(t.count) == "function" and type(t.select) == "function"
			and type(t.remove) == "function" and type(t.room) == "function"
end

local function findInventory()
	for _, keys in ipairs({ { "slots", "capacity", "changed" }, { "slots", "capacity" }, { "slots" } }) do
		local ok, list = pcall(function() return filtergc("table", { Keys = keys }) end)
		if ok and type(list) == "table" then
			if validInventory(list) then return list end
			if type(list[1]) ~= "table" then list = { list } end
			for _, t in ipairs(list) do
				if validInventory(t) then return t end
			end
		end
	end
	return nil
end

function Bind.resolve(force)
	local now = os.clock()
	if not force and Bind.W and Bind.CT and Bind.hit and Bind.setTile then
		if not Bind.inv and now >= Bind.retryAt then
			Bind.retryAt = now + 3
			Bind.inv = findInventory()
		end
		return Bind.inv ~= nil
	end
	-- State hilang dapat dibaca Heartbeat dan loop factory bersamaan.
	-- Batasi percobaan gagal supaya tidak scan GC setiap frame saat respawn.
	if not force and now < (Bind.retryAt or 0) then return false end
	Bind.retryAt = now + 3

	local okW, worldList = pcall(function() return filtergc("table", { Keys = { "fg", "bg", "name", "w", "h" } }) end)
	if not okW then
		return false
	end
	local W = pickTable(worldList, { "goTo" })
	if not W then
		return false
	end

	local okC, ctList = pcall(function() return filtergc("table", { Keys = { "state", "onHurt", "onDie" } }) end)
	local CT = okC and pickTable(ctList, { "state", "solidAt" }) or nil

	local hit, hitContext = findFnByWorld("hit", W)
	local setTile, placeContext = findFnByWorld("setTile", W)
	local context = hitContext or placeContext
	local inv
	if context then
		-- Context adalah sumber inventory yang sedang digunakan game. Saat
		-- belum siap, jangan memilih tabel inventory lain yang tertinggal di GC.
		inv = validInventory(context.inv) and context.inv or nil
	else
		inv = findInventory() or Bind.inv
	end

	Bind.W, Bind.CT, Bind.hit, Bind.setTile, Bind.inv, Bind.name = W, CT, hit, setTile, inv, W.name
	Bind.context = context
	log(string.format("bind world=%s %sx%s hit=%s setTile=%s inv=%s", tostring(W.name), tostring(W.w), tostring(W.h),
		hit and "ok" or "NIL", setTile and "ok" or "NIL", inv and "ok" or "NIL"))
	return W ~= nil and CT ~= nil and hit ~= nil and setTile ~= nil and inv ~= nil
end

function Bind.getW()
	if not Bind.W then
		Bind.resolve()
	end
	return Bind.W
end

function Bind.state()
	if not Bind.CT then
		Bind.resolve()
	end
	if not Bind.CT or type(Bind.CT.state) ~= "function" then
		return nil
	end
	local ok, s = pcall(Bind.CT.state)
	if ok and type(s) == "table" then
		return s
	end
	return nil
end

local function worldPickerVisible()
	local menu = Players.LocalPlayer and Players.LocalPlayer:FindFirstChild("PlayerGui")
	menu = menu and menu:FindFirstChild("MenuGui")
	local picker = menu and menu:FindFirstChild("WorldPicker")
	return picker ~= nil and picker.Visible == true, picker
end

local function closeWorldPicker(picker)
	if not picker then return end
	picker.Visible = false
	-- Menu game memanggil closeDialogs() setelah enter berhasil untuk
	-- menampilkan HUD lagi. Panel saja ditutup akan menyembunyikan HUD.
	local ok, matches = pcall(function() return filtergc("table", { Keys = { "layers", "closeDialogs" } }) end)
	if not ok or type(matches) ~= "table" then return end
	if type(matches[1]) ~= "table" then matches = { matches } end
	for _, menu in ipairs(matches) do
		if type(menu) == "table" and type(menu.layers) == "table"
			and menu.layers.WorldPicker == picker and type(menu.closeDialogs) == "function" then
			pcall(menu.closeDialogs)
			break
		end
	end
end

function Bind.solid(x, y)
	local W = Bind.getW()
	if not W then
		return false
	end
	if Bind.CT and type(Bind.CT.solidAt) == "function" then
		local ok, v = pcall(Bind.CT.solidAt, x, y)
		if ok then
			return v == true
		end
	end
	local row = W.fg and W.fg[y]
	local id = row and row[x] or 0
	if id == 0 then
		return false
	end
	-- id solid yang umum di game ini
	return id == 2 or id == 6 or id == 8 or id == 4 or id == 10
end

--// ===== 3. GERAK MANUSIA =====
local Move = {
	held = nil,
	vimHeld = nil,
	backend = "vim",
	forceTouch = type(getgenv) == "function" and getgenv().HumanHubForceTouch == true or false,
	noTouch = false,
	gen = 0,
	lastJumpAt = 0,
	recovering = false,
	vimProbed = false,
	vimDead = false,
	probing = false,
	cfg = {
		reactMin = 0.07,
		reactMax = 0.18,
	},
}

local KeyLeft = Enum.KeyCode.A
local KeyRight = Enum.KeyCode.D

local function vkey(down, kc)
	if not VIM or not kc then
		return
	end
	pcall(function()
		VIM:SendKeyEvent(down, kc, false, game)
	end)
end

--// ===== 3a. INPUT SENTUH MOBILE =====
-- Di sebagian executor Android SendKeyEvent tidak sampai ke game. Tombol
-- MobileGui bawaan game tetap bekerja: tekan koneksi InputBegan-nya, lalu
-- lepas lewat current.edit(nil) milik modul controller mobile.
local Touch = {
	ready = false,
	triedAt = 0,
	gui = nil,
	ctrl = nil,
	conns = nil,
	enabledByHub = false,
	origEnabled = nil,
}

-- Move.stop() mematikan MobileGui. Selama GUI itu mati, semua InputBegan
-- yang kita kirim ke tombolnya diabaikan game (terukur dx=0 selama 0,6 s),
-- jadi karakter terlihat "tidak bisa gerak" padahal backend masih touch.
-- Setiap kali input sentuh dipakai, pastikan GUI-nya hidup lagi.
local function touchEnsureGui()
	if Touch.gui and not Touch.gui.Enabled then
		Touch.gui.Enabled = true
		Touch.enabledByHub = true
	end
end

local function touchFindCtrl()
	local ok, list = pcall(function()
		return filtergc("table", { Keys = { "current", "mount" } })
	end)
	if not ok or type(list) ~= "table" then
		return nil
	end
	local entries = list
	if type(list[1]) ~= "table" then
		entries = { list }
	end
	for _, entry in ipairs(entries) do
		local current = type(entry) == "table" and entry.current
		if type(current) == "table"
			and type(current.dir) == "function"
			and type(current.edit) == "function" then
			return current
		end
	end
	return nil
end

local function touchSetup()
	if Touch.ready then
		touchEnsureGui()
		return true
	end
	if os.clock() - Touch.triedAt < 3 then
		return false
	end
	Touch.triedAt = os.clock()
	if type(getconnections) ~= "function" then
		return false
	end
	local okAll, gui, conns, ctrl = pcall(function()
		local player = Players.LocalPlayer
		local playerGui = player and player:FindFirstChild("PlayerGui")
		local mobileGui = playerGui and playerGui:FindFirstChild("MobileGui")
		if not mobileGui then
			return nil
		end
		local list = {}
		for _, name in ipairs({ "Left", "Right", "Jump" }) do
			local button = mobileGui:FindFirstChild(name)
			if not button then
				return nil
			end
			local fn = nil
			for _, conn in ipairs(getconnections(button.InputBegan)) do
				if conn.Function then
					fn = conn.Function
					break
				end
			end
			if not fn then
				return nil
			end
			list[name] = fn
		end
		local current = touchFindCtrl()
		if not current then
			return nil
		end
		return mobileGui, list, current
	end)
	if not okAll or not gui or not conns or not ctrl then
		return false
	end
	Touch.gui, Touch.conns, Touch.ctrl = gui, conns, ctrl
	if Touch.origEnabled == nil then
		Touch.origEnabled = gui.Enabled
	end
	if not gui.Enabled then
		gui.Enabled = true
		Touch.enabledByHub = true
	end
	Touch.ready = true
	log("input sentuh MobileGui siap")
	return true
end

local function touchPress(name)
	if not touchSetup() then
		return false
	end
	local fake = {
		UserInputType = Enum.UserInputType.Touch,
		Position = Vector3.new(0, 0, 0),
	}
	return pcall(Touch.conns[name], fake)
end

local function touchRelease()
	if not Touch.ready then
		return false
	end
	pcall(Touch.ctrl.edit, nil)
	return true
end

-- Pindah ke input sentuh kalau tersedia. Di PC VIM sudah terbukti, jadi
-- hanya dipakai bila TouchEnabled aktif dan keyboard tidak terdeteksi,
-- atau bila pengguna menyalakan "Paksa input sentuh".
function Move.preferTouch()
	if Move.backend == "touch" then
		return true
	end
	if Move.noTouch then
		return false
	end
	if not Touch.ready then
		if not Move.forceTouch and not Move.vimDead then
			local uis = game:GetService("UserInputService")
			if not uis.TouchEnabled or uis.KeyboardEnabled then
				return false
			end
		end
		if not touchSetup() then
			return false
		end
	end
	if Move.vimHeld then
		vkey(false, Move.vimHeld)
		Move.vimHeld = nil
	end
	vkey(false, KeyLeft)
	vkey(false, KeyRight)
	Move.held = nil
	Move.heldAt = nil
	Move.backend = "touch"
	log("mode gerak: sentuh (MobileGui)")
	return true
end

-- VIM bisa terlihat aktif (KeyboardEnabled = true) tetapi SendKeyEvent tidak
-- sampai ke game, sehingga tombol arah ditekan tanpa karakter bergerak sama
-- sekali (terjadi di client Windows lewat executor). Uji sekali di awal
-- gerak: kalau 0,4 detik menekan arah tidak memindahkan karakter, pindah
-- permanen ke input sentuh MobileGui walau keyboard terdeteksi.
function Move.ensureBackend()
	if Move.backend == "touch" or Move.noTouch then
		return Move.backend == "touch"
	end
	if Move.vimProbed or Move.probing then
		return false
	end
	local s0 = Bind.state()
	if not s0 or not s0.grounded then
		return false -- coba lagi setelah karakter mendarat
	end
	local myGen = Move.gen
	Move.probing, Move.vimProbed = true, true
	local moved = false
	for _, key in ipairs({ KeyRight, KeyLeft }) do
		local before = Bind.state()
		if not before or Move.gen ~= myGen then
			break
		end
		Move.vimHeld = key
		vkey(true, key)
		local deadline = os.clock() + 0.4
		while os.clock() < deadline and Move.gen == myGen do
			local s = Bind.state()
			if s and math.abs(s.x - before.x) >= 0.08 then
				moved = true
				break
			end
			task.wait(0.03)
		end
		vkey(false, key)
		Move.vimHeld = nil
		if moved then
			break
		end
	end
	Move.probing = false
	if moved then
		return false
	end
	Move.vimDead = true
	if Move.preferTouch() then
		log("VIM tidak menggerakkan karakter; pindah ke input sentuh")
		return true
	end
	Move.vimDead = false
	log("VIM tidak menggerakkan karakter dan input sentuh tidak tersedia")
	return false
end

function Move.release()
	if Move.vimHeld then
		vkey(false, Move.vimHeld)
		Move.vimHeld = nil
	end
	-- Lepas KEDUA arah, bukan hanya yang tercatat. Satu key-up bisa hilang
	-- (fokus window berpindah, objek VIM diganti game) sehingga tombol arah
	-- lama tetap tertahan; gerakan berikutnya jadi melawan arah dan bot
	-- terlihat "nyandet-nyandet" atau jalan balik.
	vkey(false, KeyLeft)
	vkey(false, KeyRight)
	Move.heldAt = nil
	if Touch.ready then
		pcall(Touch.ctrl.edit, nil)
	end
	Move.held = nil
end

-- Reload membunuh thread lama saat tombol arah masih ditekan. Kalau objek
-- controller mobile sudah diganti game (respawn/rejoin), release milik run
-- lama mengenai objek basi dan karakter terus berjalan ke satu arah. Cari
-- ulang semua controller lalu lepas arahnya.
function Move.panicRelease()
	if Move.vimHeld then
		vkey(false, Move.vimHeld)
		Move.vimHeld = nil
	end
	vkey(false, KeyLeft)
	vkey(false, KeyRight)
	vkey(false, Enum.KeyCode.Space)
	Move.held = nil
	local ok, list = pcall(function()
		return filtergc("table", { Keys = { "current", "mount" } })
	end)
	if ok and type(list) == "table" then
		local entries = list
		if type(list[1]) ~= "table" then
			entries = { list }
		end
		for _, entry in ipairs(entries) do
			local current = type(entry) == "table" and entry.current
			if type(current) == "table" and type(current.edit) == "function" then
				pcall(current.edit, nil)
			end
		end
	end
	if Touch.ready and Touch.ctrl then
		pcall(Touch.ctrl.edit, nil)
	end
end

function Move.hold(kc)
	if Move.held == kc then
		-- Tekanan yang sama tidak dikirim ulang, padahal state game bisa
		-- lebih dulu hilang (fokus window, objek VIM diganti). Kirim ulang
		-- berkala dan bersihkan arah lain supaya tidak ada tombol tertinggal.
		if Move.backend == "vim" and os.clock() - (Move.heldAt or 0) > 0.6 then
			Move.heldAt = os.clock()
			vkey(false, kc == KeyRight and KeyLeft or KeyRight)
			vkey(true, kc)
		end
		return
	end
	Move.preferTouch()
	Move.release()
	if Move.backend == "touch" then
		if touchPress(kc == KeyRight and "Right" or "Left") then
			Move.held = kc
			Move.heldAt = os.clock()
			return
		end
		Move.backend = "vim"
		log("input sentuh gagal; kembali ke VIM")
	end
	Move.held = kc
	Move.heldAt = os.clock()
	Move.vimHeld = kc
	vkey(true, kc)
end

-- Kirim satu tekanan lompat sesuai backend aktif.
local function sendJump()
	if Move.backend == "touch" or Move.preferTouch() then
		local held = Move.held
		if touchPress("Jump") then
			task.wait(rnd(0.12, 0.16))
			touchRelease()
			-- edit(nil) ikut melepas arah; pasang lagi supaya lompatan
			-- tetap punya dorongan horizontal seperti di PC.
			if held then
				touchPress(held == KeyRight and "Right" or "Left")
			end
			return true
		end
		Move.backend = "vim"
	end
	vkey(true, Enum.KeyCode.Space)
	task.wait(rnd(0.14, 0.20))
	vkey(false, Enum.KeyCode.Space)
	return true
end

-- Lompat hanya dianggap berhasil kalau karakter benar-benar naik/lepas
-- tanah. Di Android tekanan tombol kadang hilang (frames drop / MobileGui
-- baru hidup), dan lompatan yang tidak terjadi membuat pathfinder menandai
-- jalur naik sebagai mustahil. Karena itu input diulang sekali sebelum
-- menyerah.
function Move.jump()
	local state = Bind.state()
	if not state or not state.grounded or os.clock() - (Move.lastJumpAt or 0) < 0.7 then
		return false
	end
	local startY = state.y
	for _ = 1, 2 do
		Move.lastJumpAt = os.clock()
		sendJump()
		local deadline = os.clock() + 0.3
		while os.clock() < deadline do
			local s = Bind.state()
			if s and (not s.grounded or s.y < startY - 0.12) then
				return true
			end
			task.wait(0.02)
		end
		local now = Bind.state()
		if not now or not now.grounded then
			return true
		end
		-- Masih menempel tanah: tombol tidak sampai, ulangi setelah jeda
		-- singkat (jangan menunggu cooldown 0,7 s penuh).
		task.wait(0.1)
	end
	return false
end

function Move.airJump()
	local c, s = Bind.context, Bind.state()
	if not c or not s or s.grounded or type(c.wornWings) ~= "function" then return false end
	local wings = c.wornWings()
	local def = wings and c.Items[wings]
	if not def or not def.doubleJump or type(c.airJumped) ~= "number"
		or c.airJumped >= c.invUI.airJumpLimit(def) then return false end
	return sendJump()
end

function Move.idle(a, b)
	task.wait(rnd(a, b))
end

-- Client yang frame-nya berat (pernah turun ke 3-13 fps) baru memperlihatkan
-- perpindahan beberapa frame kemudian. Batas waktu transisi gerak ikut
-- melar supaya lompatan/jatuhan yang sebenarnya normal tidak dinyatakan
-- gagal hanya karena lambat, lalu dilaporkan "tidak bisa menjangkau".
function Move.frameScale()
	local ok, fps = pcall(function()
		return workspace:GetRealPhysicsFPS()
	end)
	local f = ok and tonumber(fps) or 60
	if not f or f <= 0 then
		f = 60
	end
	return math.clamp(60 / math.max(8, f), 1, 5)
end

local function moveStandable(W, x, y)
	if not W then
		return false
	end
	local w = tonumber(W.w) or 100
	local h = tonumber(W.h) or 60
	if x < 0 or x >= w - 1 or y < 0 or y >= h - 1 then
		return false
	end
	local floor = W.fg and W.fg[y + 1] and W.fg[y + 1][x]
	return (not Bind.solid(x, y)) and (Bind.solid(x, y + 1) or Bind.isPlatformId(floor))
end

-- true kalau karakter menempel tepi world atau berdiri di tile yang tidak
-- dianggap bisa dipijak. Dari posisi begini pathfinder sering tidak punya
-- jalan keluar, jadi karakter harus digeser dulu.
function Move.edgeStuck()
	local W = Bind.getW()
	local s = Bind.state()
	if not W or not s then
		return false
	end
	local w = tonumber(W.w) or 100
	local cx, cy = math.floor(s.x), math.floor(s.y - 0.0001)
	if not moveStandable(W, cx, cy) then
		return true
	end
	return cx <= 1 or cx >= w - 3
end

-- Geser karakter menjauh dari tepi sambil melompat bila perlu, lalu biarkan
-- pemanggil menghitung ulang path dari posisi baru.
function Move.recover()
	if Move.recovering then
		return false
	end
	local W, s = Bind.getW(), Bind.state()
	if not W or not s then
		return false
	end
	Move.recovering = true
	local w = tonumber(W.w) or 100
	local dir = s.x < w / 2 and 1 or -1
	if s.x <= 2 then
		dir = 1
	elseif s.x >= w - 3 then
		dir = -1
	end
	local deadline = os.clock() + 2.2
	local nextJump = os.clock() + 0.3
	Move.hold(dir > 0 and KeyRight or KeyLeft)
	while os.clock() < deadline do
		local now = Bind.state()
		if not now then
			break
		end
		local cx, cy = math.floor(now.x), math.floor(now.y - 0.0001)
		if cx > 2 and cx < w - 3 and moveStandable(W, cx, cy) then
			break
		end
		if now.grounded and os.clock() >= nextJump then
			Move.jump()
			nextJump = os.clock() + 0.9
		end
		task.wait(0.04)
	end
	Move.release()
	task.wait(0.15)
	Move.recovering = false
	return true
end

function Move.stop()
	Move.gen += 1
	Move.release()
	if Touch.enabledByHub and Touch.gui then
		-- Kembalikan seperti semula, jangan selalu mati: di Android tombol
		-- sentuh itu kontrol bawaan pemain.
		pcall(function()
			Touch.gui.Enabled = Touch.origEnabled == true
		end)
		Touch.enabledByHub = false
	end
end

Hub.onUnload(function()
	Move.release()
	if not Hub.remote then
		-- filtergc hanya aman di thread executor. Saat shutdown lewat bus
		-- (thread sinyal) lewati; run baru sudah memanggil panicRelease
		-- sendiri saat startup.
		Move.panicRelease()
	end
	if Touch.enabledByHub and Touch.gui then
		pcall(function()
			Touch.gui.Enabled = Touch.origEnabled == true
		end)
		Touch.enabledByHub = false
	end
end)
Hub.move = Move
Hub.touch = Touch

-- Karakter yang masih jalan dari run lama harus berhenti sekarang, bukan
-- menunggu fitur gerak berikutnya dipakai.
Move.panicRelease()

-- Jalan ke target X. Return true kalau berhenti di dekat target.
-- quick melewati jeda reaksi/berhenti untuk koridor panen yang sudah dicek;
-- floorY dan alive membatalkan gerak jika jatuh, Stop, atau world berubah.
function Move.walkTo(targetX, opts)
	opts = opts or {}
	-- Pastikan backend benar-benar menggerakkan karakter sebelum menghabiskan
	-- timeout 25 detik menekan tombol yang tidak sampai ke game.
	if not Move.ensureBackend() then
		Move.preferTouch()
	end
	local tol = opts.tol or 0.14
	local deadline = os.clock() + (opts.timeout or 25)
	local myGen = Move.gen
	local lastX, lastT = nil, os.clock()
	local recovered = false
	local retried = false
	-- Deteksi arah berlawanan: karakter bergerak ke kiri padahal target di
	-- kanan (atau sebaliknya). Penyebabnya tombol arah lama yang tidak pernah
	-- dilepas, jadi semua tekanan baru kalah. Diperbaiki sekali per langkah.
	local oppSince, dirFixed = nil, false

	if not Move.held and not opts.quick then
		Move.idle(Move.cfg.reactMin, Move.cfg.reactMax)
	end

	while Move.gen == myGen and os.clock() < deadline do
		if opts.alive and not opts.alive() then break end
		local s = Bind.state()
		if not s then
			break
		end
		if opts.floorY and (not s.grounded or math.floor(s.y - 0.0001) + 1 ~= opts.floorY) then break end
		local dx = targetX - s.x
		if math.abs(dx) <= tol then
			Move.release()
			if not opts.quick then Move.idle(0.06, 0.16) end
			return true
		end

		local key = dx > 0 and KeyRight or KeyLeft
		Move.hold(key)

		-- poll pendek: berhenti sebelum overshoot (game tidak punya inertia,
		-- tapi event key punya latency ~1-2 frame)
		local tEnd = os.clock() + 0.07
		while os.clock() < tEnd and Move.gen == myGen do
			local s2 = Bind.state()
			if not s2 then
				break
			end
			if (dx > 0 and s2.x >= targetX - tol) or (dx < 0 and s2.x <= targetX + tol) then
				break
			end
			task.wait(0.02)
		end

		-- tidak maju sama sekali -> jangan diam sampai timeout
		local s3 = Bind.state()
		if s3 then
			if not lastX or math.abs(s3.x - lastX) >= 0.05 then
				local opp = lastX and ((dx > 0 and s3.x < lastX) or (dx < 0 and s3.x > lastX))
				if opp then
					oppSince = oppSince or os.clock()
					if not dirFixed and os.clock() - oppSince > 0.4 then
						dirFixed = true
						Move.panicRelease()
						Move.hold(key)
						log(string.format(
							"gerak: arah berlawanan (target %.1f, posisi %.2f); tombol dilepas paksa",
							targetX, s3.x))
					end
				else
					oppSince = nil
				end
				lastX = s3.x
				lastT = os.clock()
			elseif os.clock() - lastT > 1.2 then
				Move.release()
				if not recovered and opts.recover ~= false and Move.edgeStuck()
					and Move.recover() then
					recovered = true
					lastX, lastT = nil, os.clock()
					deadline = math.max(deadline, os.clock() + 2.0)
				elseif not retried then
					-- Tekanan tombol bisa hilang tanpa perpindahan (VIM, fokus
					-- jendela, atau MobileGui baru dinyalakan). Pastikan backend
					-- dan tekan ulang sekali sebelum langkah dinyatakan gagal.
					retried = true
					if not Move.ensureBackend() then
						Move.preferTouch()
					end
					lastX, lastT = s3.x, os.clock()
					Move.hold(key)
					deadline = math.max(deadline, os.clock() + 2.0)
				else
					if Move.backend == "vim" and not Move.vimDead then
						-- VIM bisa mati di tengah sesi; izinkan percobaan
						-- berikutnya menguji ulang lalu pindah ke sentuh.
						Move.vimProbed = false
					end
					return false
				end
			end
		end

	end

	Move.release()
	return false
end

--// ===== 4. PUKUL / GALI TILE =====
-- Tabel Farm dideklarasikan lebih dulu karena Dig memakai Farm.breakBg.
local Farm = {
	running = false,
	clearWorld = false,
	syncingUI = false,
	gen = 0,
	spacing = 2, -- 1 baris lantai + 1 baris lorong (1 block)
	digDelay = 0.14,
	breakBg = true, -- ikut menghancurkan cave background
	patchLava = true, -- lava di lantai dihancurkan lalu diganti dirt
	status = "idle",
	onStatus = nil,
}
local PNB = {
	running = false,
	gen = 0,
	itemId = nil,
	layer = nil,
	atSelf = false,
	targetX = nil,
	targetY = nil,
	autoCollect = true,
	collectRadius = 0.9,
	searchRadius = 2.5,
	cycles = 0,
	status = "idle",
	onStatus = nil,
}
local Factory = {
	running = false,
	gen = 0,
	harvest = false,
	plant = false,
	cycle = false,
	clearTree = false,
	seedId = nil,
	seedName = nil,
	seedGrow = nil,
	baseId = nil,
	baseName = nil,
	pairId = nil,
	pairName = nil,
	baseLayer = nil,
	baseAtSelf = nil,
	workX = nil,
	workY = nil,
	workStandX = nil,
	pnbPathFailures = 0,
	pnbSkipUntil = nil,
	pnbLowWater = nil,
	pnbDraining = false,
	pnbDrainCount = 0,
	pnbDrainTarget = nil,
	pnbOldDrops = nil,
	dropFilter = nil,
	harvestFailures = 0,
	harvestSkipUntil = nil,
	harvestFailCount = {},
	harvestPathRetryAt = {},
	ignoredDrops = {},
	dropTakeFailures = {},
	resumePNB = false,
	resumeCollect = false,
	storeFail = nil,
	storeRetryAt = nil,
	homeWorld = nil,
	lastRejoinAt = 0,
	pnb = 0,
	phase = "idle",
	treeMap = nil,
	treeMapWorld = nil,
	harvested = 0,
	planted = 0,
	status = "idle",
	onStatus = nil,
	onMode = nil,
	statusMode = nil :: string?,
	currentStatus = nil :: any,
	inventorySyncAt = 0,
	inventorySync = nil :: any,
	pickupGate = nil :: any,
	syncingUI = false,
}
local Dig = { protectedIds = { [6] = true, [8] = true, [202] = true, [204] = true, [206] = true, [240] = true, [242] = true, [1796] = true, [7188] = true, [9640] = true } }

function Dig.isProtected(id, x, y)
	if not id or id == 0 then
		return true
	end
	if Dig.protectedIds[id] then
		return true
	end
	local W = Bind.getW()
	if W and type(W.lock) == "table" and W.lock.x == x and W.lock.y == y then
		return true
	end
	return false
end

-- Pukul satu tile satu kali. Return true kalau panggilan game berhasil.
function Dig.punch(x, y, isTree, skipAim, allowLava, forceBg, canAct, pnbFast)
	local W = Bind.getW()
	if not W or not Bind.hit then
		return false
	end
	local maxX = (tonumber(W.w) or 100) - 1
	local maxY = (tonumber(W.h) or 60) - 1
	if x < 0 or y < 0 or x > maxX or y > maxY then
		return false
	end
	local row = W.fg and W.fg[y]
	local fg = row and row[x] or 0
	if fg ~= 0 then
		if Dig.isProtected(fg, x, y) then
			return false
		end
		-- lava: hanya boleh kalau memang diminta (poros / lorong)
		if fg == 4 and not allowLava then
			return false
		end
	else
		-- foreground sudah kosong: yang tersisa cave background
		local bg = W.bg and W.bg[y] and W.bg[y][x] or 0
		if bg == 0 or (not Farm.breakBg and not forceBg) then
			return true
		end
		if Dig.isProtected(bg, x, y) then
			return false
		end
	end

	-- arah hadap, biar animasi & hit valid
	local s = Bind.state()
	if s and s.x then
		pcall(function()
			s.facing = (x >= s.x) and 1 or -1
		end)
	end

	-- pegang Fist (18) saat memukul blok; Place.dirt memilih dirt (2)
	if not isTree and Bind.inv and Bind.inv.selected ~= 18 and Bind.inv.select then
		pcall(Bind.inv.select, Bind.inv, 18)
	end

	-- hormati cooldown pukul milik game
	while true do
		if canAct and not canAct() then return false end
		local now = os.clock()
		local ready = tonumber(W.punchReady) or now
		-- hit() game mengabaikan tile yang baru dipasang selama 300 ms.
		-- Timestamp dapat diperbarui oleh echo server ketika kita menunggu;
		-- baca ulang agar pukulan pertama benar-benar menghitung damage.
		local layer = fg ~= 0 and "fg" or "bg"
		local placements = W.placedAt and W.placedAt[layer]
		local placed = placements and placements[y * (tonumber(W.w) or 100) + x]
		if type(placed) == "number" then ready = math.max(ready, placed + 0.31) end
		if now >= ready then break end
		task.wait(math.min(0.05, ready - now))
	end

	-- "membidik" sebentar sebelum pukulan pertama
	if not skipAim then
		Move.idle(0.03, 0.08)
	end
	if canAct and not canAct() then return false end

	local ok = pcall(Bind.hit, x, y, isTree == true)
	-- PNB terpusat memakai interval tetap dengan margin di atas cooldown
	-- aksi game. Panen dan Dirt Farm mempertahankan pacing sebelumnya.
	W.punchReady = os.clock() + (pnbFast and 0.22 or rnd(0.23, 0.26))
	return ok
end

-- Gali tile sampai hancur (foreground + cave background).
-- opts.allowLava = true -> lava boleh dihancurkan (dipakai untuk poros & lorong).
function Dig.tile(x, y, maxHits, delay, opts)
	opts = opts or {}
	local W = Bind.getW()
	if not W then
		return false
	end
	maxHits = maxHits or 8
	delay = delay or 0.18
	for i = 1, maxHits do
		local fg = W.fg and W.fg[y] and W.fg[y][x] or 0
		local bg = W.bg and W.bg[y] and W.bg[y][x] or 0
		if fg ~= 0 then
			if Dig.isProtected(fg, x, y) then
				return false
			end
			if fg == 4 and not opts.allowLava then
				return false
			end
		elseif bg ~= 0 then
			if not Farm.breakBg or Dig.isProtected(bg, x, y) then
				return true
			end
		else
			return true
		end
		Dig.punch(x, y, false, i > 1, opts.allowLava)
		-- cooldown utama sudah ditangani punchReady di Dig.punch; ini
		-- cuma napas kecil supaya tidak 100% presisi mesin
		task.wait(delay * 0.35 + rnd(0, 0.02))
	end
	local fgEnd = W.fg and W.fg[y] and W.fg[y][x] or 0
	local bgEnd = W.bg and W.bg[y] and W.bg[y][x] or 0
	return fgEnd == 0 and (not Farm.breakBg or bgEnd == 0 or Dig.isProtected(bgEnd, x, y))
end

-- Pasang dirt (id 2) dari inventory. Dipakai untuk mengganti lava / menambal lantai.
local Place = {}

function Place.dirtCount()
	local inv = Bind.inv or findInventory()
	Bind.inv = inv
	if not (inv and inv.count) then
		return 0
	end
	local ok, n = pcall(inv.count, inv, 2)
	return ok and (tonumber(n) or 0) or 0
end

function Place.dirt(x, y)
	local W = Bind.getW()
	if not W or not Bind.setTile then
		return false
	end
	local cur = (W.fg[y] and W.fg[y][x]) or 0
	if cur == 2 then
		return true
	end
	if cur ~= 0 then
		return false
	end
	local maxX = (tonumber(W.w) or 100) - 1
	local maxY = (tonumber(W.h) or 60) - 1
	if x < 0 or y < 0 or x > maxX or y > maxY then
		return false
	end
	if not Bind.inv then
		Bind.inv = findInventory()
	end
	if Place.dirtCount() <= 0 then
		return false
	end
	if Bind.inv.select then
		pcall(Bind.inv.select, Bind.inv, 2)
	end
	local ok = pcall(Bind.setTile, "fg", x, y, 2, false, false)
	if not ok then
		return false
	end
	if Bind.inv.remove then
		pcall(Bind.inv.remove, Bind.inv, 2, 1)
	end
	W.punchReady = os.clock() + 0.15
	task.wait(rnd(0.1, 0.18))
	return ((W.fg[y] and W.fg[y][x]) or 0) == 2
end

--// ===== 5. AUTO DIRT FARM (LANTAI BERTINGKAT) =====
-- Tabel Farm ada di atas (sebelum Dig) karena Dig memakai Farm.breakBg.

local function setStatus(text)
	Farm.status = text
	if Farm.onStatus then
		pcall(Farm.onStatus, text)
	end
end

local function standingFloor(state)
	-- y pemain saat berdiri ~ tile+1 (mis. 36.999 = body 36, lantai 37)
	if not state then
		return nil
	end
	return math.floor(state.y - 0.0001) + 1
end

local function corridorRows(floorY, spacing)
	local rows = {}
	for dy = -(spacing - 1), -1 do
		table.insert(rows, floorY + dy)
	end
	return rows
end

local function tileId(x, y)
	local W = Bind.getW()
	return (W and W.fg and W.fg[y] and W.fg[y][x]) or 0
end

local function bgId(x, y)
	local W = Bind.getW()
	return (W and W.bg and W.bg[y] and W.bg[y][x]) or 0
end

local function needsDig(x, y)
	local id = tileId(x, y)
	if id ~= 0 then
		if Dig.isProtected(id, x, y) then
			return false
		end
		-- termasuk lava: lava di lorong juga harus dibersihkan
		return true
	end
	-- foreground kosong: cave background juga harus dibersihkan
	local bg = bgId(x, y)
	if bg ~= 0 and Farm.breakBg and not Dig.isProtected(bg, x, y) then
		return true
	end
	return false
end

local function rowNeedsDig(floorY, spacing)
	for x = 1, 98 do
		for _, y in ipairs(corridorRows(floorY, spacing)) do
			if needsDig(x, y) then
				return true
			end
		end
	end
	return false
end

local function alive(gen)
	return Farm.running and Farm.gen == gen
end

-- Menyisir satu lantai dari tepi ke tepi sambil menggali.
local function sweepFloor(floorY, dir, gen)
	local W = Bind.getW()
	if not W then
		return false
	end
	local rows = corridorRows(floorY, Farm.spacing)
	local endX = dir > 0 and 97.2 or 1.8
	local lastX, stuck = nil, 0
	local lastProgressAt = os.clock()
	local lastPatchT = 0

	Move.idle(0.18, 0.45) -- "menghela napas" sebelum mulai

	while alive(gen) do
		local s = Bind.state()
		if not s then
			break
		end
		if (dir > 0 and s.x >= endX) or (dir < 0 and s.x <= endX) then
			break
		end

		local bx = math.floor(s.x)
		local worked = false

		-- Lantai 1 langkah di depan: lava dihancurkan lalu diganti dirt,
		-- lubang ditambal supaya bot tidak jatuh.
		local aheadX = bx + dir
		if aheadX >= 1 and aheadX <= 98 then
			local floorId = tileId(aheadX, floorY)
			if floorId == 4 then
				Move.release()
				Move.idle(0.04, 0.10)
				Dig.tile(aheadX, floorY, 8, Farm.digDelay, { allowLava = true })
				if Farm.patchLava then
					if not Place.dirt(aheadX, floorY) then
						setStatus("berhenti: lava tidak bisa diganti dirt (stok habis / jangkauan)")
						Farm.running = false
						return false
					end
				end
				Move.idle(0.04, 0.10)
			elseif floorId == 0 and Farm.patchLava then
				if os.clock() - lastPatchT > 0.6 then
					lastPatchT = os.clock()
					Move.release()
					if not Place.dirt(aheadX, floorY) then
						setStatus("berhenti: lubang lantai tidak bisa ditambal (stok dirt habis)")
						Farm.running = false
						return false
					end
				end
			end
		end

		-- lihat 2 tile ke depan; kalau ada tanah, berhenti & gali dulu
		for step = 1, 2 do
			local tx = bx + step * dir
			if tx < 1 or tx > 98 then
				break
			end
			local need = false
			for _, ty in ipairs(rows) do
				if needsDig(tx, ty) then
					need = true
					break
				end
			end
			if need then
				worked = true
				Move.release()
				Move.idle(0.03, 0.07)
				for _, ty in ipairs(rows) do
					if not alive(gen) then
						break
					end
					if needsDig(tx, ty) then
						Dig.tile(tx, ty, 8, Farm.digDelay, { allowLava = true })
					end
				end
				Move.idle(0.02, 0.06)
				break
			end
		end

		if not worked then
			Move.hold(dir > 0 and KeyRight or KeyLeft)
		end

		-- deteksi macet: posisi tidak berubah cukup lama (bisa karena blok
		-- terkunci di depan, bukan karena sedang menggali)
		if not lastX then
			lastX = s.x
			lastProgressAt = os.clock()
		elseif math.abs(s.x - lastX) >= 0.05 then
			lastX = s.x
			lastProgressAt = os.clock()
			stuck = 0
		else
			stuck += 1
		end
		if stuck > 16 or os.clock() - lastProgressAt > 4.5 then
			setStatus("berhenti: jalan terhalang blok yang tidak bisa digali")
			break
		end

		task.wait(0.03)
	end

	Move.release()

	-- rapikan kolom tepi (poros) supaya jalur turun bersih
	local corner = dir > 0 and 99 or 0
	for _, ty in ipairs(rows) do
		if not alive(gen) then
			break
		end
		if needsDig(corner, ty) then
			Dig.tile(corner, ty, 8, Farm.digDelay, { allowLava = true })
		end
	end

	return alive(gen)
end

-- Turun satu lantai lewat poros di tepi.
local function descendTo(fromFloorY, toFloorY, corner, gen)
	local W = Bind.getW()
	if not W then
		return false
	end

	-- 0. pilih kolom poros. Prioritas: tepi yang diminta -> tepi seberang ->
	--    geser masuk (pilihan terakhir). Jadi bot tetap turun di ujung world
	--    kalau ujung itu masih memungkinkan.
	local inward = corner > 50 and -1 or 1
	local worldW = tonumber(W.w) or 100
	local function columnOk(cx)
		if cx < 0 or cx > worldW - 1 then
			return false
		end
		local landId = tileId(cx, toFloorY)
		if landId == 0 or landId == 4 then
			return false
		end
		for y = fromFloorY, toFloorY - 1 do
			local id = tileId(cx, y)
			if id ~= 0 and Dig.isProtected(id, cx, y) then
				return false
			end
		end
		return true
	end

	local candidates = { corner, (corner == 0) and (worldW - 1) or 0 }
	for d = 1, 6 do
		table.insert(candidates, corner + inward * d)
	end

	local col
	for _, cx in ipairs(candidates) do
		if columnOk(cx) then
			col = cx
			break
		end
	end
	if not col then
		return false, nil
	end

	-- 1. JALAN dulu ke kolom poros. Menggali dari jauh tidak akan kena
	--    (tile di luar jangkauan / tertutup tile lain).
	local targetX = col + 0.5
	Move.gen += 1
	Move.walkTo(targetX, { timeout = 22, tol = 0.5 })
	if not alive(gen) then
		return false
	end

	-- 2. gali poros dari atas ke bawah, satu tile demi satu. Tile di bawah
	--    baru bisa dipukul setelah tile di atasnya hancur.
	for y = fromFloorY, toFloorY - 1 do
		if not alive(gen) then
			return false
		end
		local id = tileId(col, y)
		if id ~= 0 then
			Dig.tile(col, y, 8, Farm.digDelay, { allowLava = true })
		end
		task.wait(rnd(0.08, 0.16))
	end

	-- 3. kalau belum jatuh (poros di sisi, bukan di bawah kaki),
	--    melangkah masuk ke lubang
	local sNow = Bind.state()
	local fyNow = sNow and standingFloor(sNow)
	if fyNow and fyNow < toFloorY then
		local key = col > 50 and KeyRight or KeyLeft
		Move.hold(key)
		local deadline = os.clock() + 12
		local lastX, lastT = nil, os.clock()
		while alive(gen) and os.clock() < deadline do
			local s = Bind.state()
			if not s then
				break
			end
			local fy = standingFloor(s)
			if fy and fy >= toFloorY and s.grounded then
				break
			end
			if not lastX or math.abs(s.x - lastX) >= 0.05 then
				lastX = s.x
				lastT = os.clock()
			elseif os.clock() - lastT > 2.5 then
				Move.release()
				return false
			end
			task.wait(0.04)
		end
		Move.release()
	end

	Move.idle(0.18, 0.40)
	local sEnd = Bind.state()
	local fyEnd = sEnd and standingFloor(sEnd)
	return fyEnd ~= nil and fyEnd >= toFloorY, col
end

local function startFarm()
	if Hub.clone and (Hub.clone.running or Hub.clone.scanning or Hub.clone.pending) then setStatus("matikan Clone World terlebih dahulu"); return end
	if Hub.materials and Hub.materials.running then setStatus("matikan Auto Bahan Toko terlebih dahulu"); return end
	if Hub.malady and Hub.malady.running then setStatus("tunggu pencarian malady aman selesai"); return end
	if Hub.ssp and Hub.ssp.running then setStatus("gagal: matikan Auto Open SSP terlebih dahulu"); return end
	if Hub.surgery and Hub.surgery.running then
		setStatus("gagal: matikan Auto Surgery terlebih dahulu")
		return
	end
	if Farm.running then
		return
	end
	if PNB.running then
		setStatus("gagal: matikan PNB terlebih dahulu")
		return
	end
	if Factory.running then
		setStatus("gagal: matikan Auto Harvest / Plant terlebih dahulu")
		return
	end
	Bind.resolve(true)
	if not Bind.W or not Bind.CT or not Bind.hit then
		setStatus("gagal: binding game tidak lengkap (coba rejoin lalu jalankan ulang)")
		return
	end

	local s = Bind.state()
	if not s then
		setStatus("gagal: state pemain tidak terbaca")
		return
	end

	local baseFloor = standingFloor(s)
	if not baseFloor or not Bind.solid(math.floor(s.x), baseFloor) then
		setStatus("gagal: karakter tidak berdiri di atas lantai")
		return
	end

	local spacing = math.clamp(math.floor(Farm.spacing), 2, 6)
	Farm.spacing = spacing

	local floors = {}
	local maxFloor = (tonumber(Bind.W.h) or 60) - 1
	for fy = baseFloor + spacing, maxFloor, spacing do
		table.insert(floors, fy)
		if #floors >= 40 then
			break
		end
	end

	if #floors == 0 then
		setStatus("tidak ada lantai yang bisa dibuat (sudah terlalu dalam)")
		return
	end

	Farm.running = true
	Farm.clearWorld = false
	Farm.gen += 1
	local gen = Farm.gen

	-- pilih tepi terdekat supaya jalur turun pertama pendek (dan tidak
	-- menyeberangi lubang yang jauh)
	local worldW = tonumber(Bind.W.w) or 100
	local startDir = (s.x < worldW / 2) and -1 or 1
	setStatus(string.format("mulai: seluruh world (%d lantai, jarak %d)", #floors, spacing))
	log(string.format("farm start floor=%d dir=%d floors=%s", baseFloor, startDir, table.concat(floors, ",")))

	task.spawn(function()
		local curFloor = baseFloor
		local corner = startDir > 0 and 99 or 0
		local dir = startDir

		local okDown, firstCol = descendTo(curFloor, floors[1], corner, gen)
		if not okDown or not alive(gen) then
			Farm.running = false
			setStatus("berhenti: tidak bisa turun ke lantai pertama (dasar/bedrock)")
			return
		end
		curFloor = floors[1]
		local midW = (tonumber(Bind.W.w) or 100) / 2
		dir = (firstCol and firstCol > midW) and -1 or 1

		for idx, floorY in ipairs(floors) do
			if not alive(gen) then
				return
			end

			local passes = 0
			repeat
				setStatus(string.format("lantai %d/%d (Y=%d) - menyisir %s", idx, #floors, floorY,
					dir > 0 and "ke kanan" or "ke kiri"))
				sweepFloor(floorY, dir, gen)
				if not alive(gen) then
					return
				end
				passes += 1
				if rowNeedsDig(floorY, Farm.spacing) then
					if passes >= 4 then
						setStatus(string.format("lantai Y=%d terhalang, lanjut lantai berikutnya", floorY))
						break
					end
					dir = -dir
				else
					break
				end
			until false

			if idx < #floors then
				-- setelah menyisir, posisi ada di ujung; poros di ujung itu
				local sNow = Bind.state()
				if sNow then
					corner = (sNow.x > 50) and 99 or 0
				end

				setStatus(string.format("turun ke lantai %d/%d (Y=%d)", idx + 1, #floors, floors[idx + 1]))
				local ok, newCol = descendTo(floorY, floors[idx + 1], corner, gen)
				if not ok or not alive(gen) then
					Farm.running = false
					setStatus("berhenti: tidak bisa turun lagi (dasar/bedrock)")
					return
				end
				curFloor = floors[idx + 1]
				local midW2 = (tonumber(Bind.W.w) or 100) / 2
				dir = (newCol and newCol > midW2) and -1 or 1
			end
		end

		Farm.running = false
		Move.release()
		setStatus("selesai - semua lantai selesai digali")
	end)
end

function Farm.stop(reason)
	local saved = Hub.recovery.read()
	if saved and saved.mode == "dirt" then Hub.recovery.write({}) end
	if not Farm.running then
		Move.release()
		return
	end
	Farm.running = false
	Farm.gen += 1
	Move.gen += 1
	Move.release()
	setStatus(reason or "dihentikan")
end

--// ===== 6. PNB (PLACE AND BREAK) + AUTO COLLECT =====
local function setPNBStatus(message)
	PNB.status = message
	if PNB.onStatus then
		pcall(PNB.onStatus, message)
	end
end

function PNB.stop(reason)
	if not PNB.running then
		return
	end
	PNB.running = false
	PNB.gen += 1
	Move.stop()
	setPNBStatus(reason or "dihentikan")
end

-- Ingat hasil per UID selama kunjungan world ini. Visual yang tetap muncul
-- tidak dicoba ulang tiap siklus PNB; UID baru tetap boleh diambil.
local DropMemory = { world = nil, name = nil, grid = nil, records = {}, pruneAt = 0, seenAt = 0,
	liveList = nil :: any, setter = nil :: any, setterList = nil :: any, setterRetryAt = 0,
	inFlight = nil :: any, retryAt = {} }
-- Sama dengan touchesDrop game: HW=.3, DROP_SIZE=.6, tinggi pemain=.95.
-- Lingkaran radius .9 sebelumnya menerima dx=.7 saat dy=.5, padahal
-- sprite belum menyentuh pemain. Penolakan itu bukan bukti drop visual.
local function dropInReach(drop, state)
	return state ~= nil and math.abs(drop.x - state.x) < 0.6
		and state.y - 0.95 < drop.y + 0.3 and drop.y - 0.3 < state.y
end

local function syncDropMemory(W, drops)
	if DropMemory.world ~= W or DropMemory.name ~= W.name or DropMemory.grid ~= W.fg then
		DropMemory.world, DropMemory.name, DropMemory.grid = W, W.name, W.fg
		DropMemory.records, DropMemory.pruneAt = {}, 0
		DropMemory.setter, DropMemory.setterList, DropMemory.setterRetryAt = nil, nil, 0
		DropMemory.retryAt = {}
		DropMemory.inventoryCheck = nil
		Factory.ignoredDrops, Factory.dropTakeFailures = {}, {}
	end
	-- Pakai snapshot yang sudah diminta kolektor, tanpa panggilan dropList
	-- tambahan. Bersihkan UID hilang tiap 5 detik; visual yang masih muncul
	-- tetap diingat meskipun satu batch PNB berlangsung lama.
	local now = os.clock()
	if drops then DropMemory.liveList = drops end
	DropMemory.seenAt = now
	if drops and now >= DropMemory.pruneAt then
		DropMemory.pruneAt = now + 5
		for _, drop in ipairs(drops) do
			local record = type(drop) == "table" and DropMemory.records[drop.uid]
			if record then record.seenAt = now end
		end
		for uid, record in pairs(DropMemory.records) do
			if record.seenAt ~= now then DropMemory.records[uid] = nil end
		end
	end
end

local function dropIgnored(W, drop)
	local record = DropMemory.records[drop.uid]
	if record and (record.id ~= drop.id or record.n ~= drop.n
		or math.abs(record.x - drop.x) > 0.25 or math.abs(record.y - drop.y) > 0.25) then
		DropMemory.records[drop.uid] = nil
		record = nil
	end
	if record then record.seenAt = DropMemory.seenAt end
	return (record and record.ignore == true)
		or (Factory.ignoredDrops and (Factory.ignoredDrops[drop.uid] or 0) > os.clock()) or false
end

local function recordDropTake(W, drop, taken, state, room)
	if taken > 0 then
		DropMemory.records[drop.uid] = taken >= drop.n and {
			id = drop.id, n = drop.n, x = drop.x, y = drop.y, ignore = true, seenAt = DropMemory.seenAt,
		} or nil
		return
	end
	-- Penuh / belum sampai tile drop / jaringan error bukan bukti drop visual.
	if room <= 0 or not state or not state.grounded
		or standingFloor(state) ~= math.floor(drop.y) + 1 then return end
	if not dropInReach(drop, state) then return end
	DropMemory.noteRefusal(drop, state, room)
	local record = DropMemory.records[drop.uid]
	if not record then
		record = { id = drop.id, n = drop.n, x = drop.x, y = drop.y, failures = 0,
			lastAt = -math.huge, seenAt = DropMemory.seenAt }
		DropMemory.records[drop.uid] = record
	end
	local now = os.clock()
	if now - (record.lastAt or -math.huge) < 0.1 then return end
	record.lastAt = now
	if room < drop.n then
		-- Balasan mobile bisa tiba sesudah caller berhenti menunggu (.3 s).
		-- Simpan penolakan kapasitas per UID/ruang agar tidak hilang saat ACK
		-- terlambat. Ini tidak menandai drop sebagai visual atau menghapusnya.
		if record.capacityRoom ~= room then record.capacityFailures = 0 end
		record.capacityRoom = room
		record.capacityFailures = (record.capacityFailures or 0) + 1
		return
	end
	record.capacityRoom, record.capacityFailures = nil, nil
	record.failures = (record.failures or 0) + 1
	if record.failures >= 3 then record.ignore = true end
end

function DropMemory.noteRefusal(drop, state, room)
	if Factory.running and room > 0 and dropInReach(drop, state)
		and (drop.id == Factory.baseId or drop.id == Factory.pairId or drop.id == Factory.seedId) then
		DropMemory.inventoryCheck = true
	end
end

local function dropNeedsRoom(drop, room)
	local record = DropMemory.records[drop.uid]
	return room > 0 and room < drop.n and record ~= nil
		and record.capacityRoom == room and (record.capacityFailures or 0) >= 3
end

-- takeDrop sudah mengirim paket take/took. Seperti collector bawaan, sesudah
-- ACK positif kita juga wajib mengurangi cache drop dan membersihkan sprite.
-- Cari setter hanya sekali per daftar drop, dengan identitas upvalue tepat.
local function finishDropVisual(drop, wanted, taken, list)
	if not drop.frame or type(list) ~= "table" or not table.find(list, drop) then return end
	if DropMemory.setterList ~= list then
		DropMemory.setter, DropMemory.setterList, DropMemory.setterRetryAt = nil, list, 0
	end
	if not DropMemory.setter and os.clock() >= DropMemory.setterRetryAt and type(filtergc) == "function" then
		DropMemory.setterRetryAt = os.clock() + 5
		local ok, functions = pcall(function() return filtergc("function", { Name = "setDropCount" }) end)
		if ok and type(functions) == "table" then
			for _, fn in ipairs(functions) do
				local got, upvalues = pcall(debug.getupvalues, fn)
				if got and type(upvalues) == "table" then
					for _, value in ipairs(upvalues) do
						if value == list then DropMemory.setter = fn; break end
					end
				end
				if DropMemory.setter then break end
			end
		end
	end
	local left = math.max(0, math.min(tonumber(drop.n) or wanted, wanted - taken))
	if DropMemory.setter and pcall(DropMemory.setter, drop, left) then return end
	-- Fallback untuk executor yang tidak dapat menemukan closure setter.
	drop.n = left
	if left <= 0 then
		local index = table.find(list, drop)
		if index then table.remove(list, index) end
		pcall(function() drop.frame:Destroy() end)
	elseif type(drop.setGem) == "function" then
		pcall(drop.setGem, left)
	elseif drop.count and type(drop.count.set) == "function" then
		pcall(drop.count.set, drop.count, left > 1 and tostring(left) or "")
	end
end

local function requestDropTake(W, inv, drop, state, room, alive)
	local now = os.clock()
	local recentlyRefused = now - (tonumber(drop.refused) or -math.huge) < 1
	if recentlyRefused then DropMemory.noteRefusal(drop, state, room) end
	if (tonumber(drop.n) or 0) <= 0 or dropIgnored(W, drop) then return false, 0, "gone" end
	if drop.display or drop.pending or drop.taking then return false, 0, "pending" end
	if now < (tonumber(drop.readyAt) or 0) or now < (DropMemory.retryAt[drop.uid] or 0)
		or recentlyRefused then return false, 0, "cooldown" end
	-- Satu request yang belum dibalas saja. ask() bawaan dapat menunggu 5 dtk;
	-- loop factory tidak ikut tertahan dan tidak mengirim request duplikat.
	if DropMemory.inFlight then return false, 0, "pending" end
	if alive and not alive() then return false, 0, "cancelled" end
	-- Posisi bisa berubah selama menunggu UID sebelumnya. Periksa ulang
	-- sebelum mengirim request, bukan hanya ketika memilih kandidat batch.
	state = Bind.state() or state
	if not dropInReach(drop, state) then return false, 0, "position" end
	local wanted = drop.n
	local snapshot = { uid = drop.uid, id = drop.id, n = wanted, x = drop.x, y = drop.y }
	local grid, list = W.fg, DropMemory.liveList
	local request = { done = false, ok = false, taken = 0, status = "pending" }
	DropMemory.inFlight = request
	drop.taking = true
	task.spawn(function()
		local ok, result = pcall(W.takeDrop, drop.uid, wanted)
		local taken = ok and tonumber(result) or nil
		local currentWorld = DropMemory.world == W and DropMemory.grid == grid
			and DropMemory.name == W.name and DropMemory.liveList == list
		if currentWorld and taken then
			taken = math.max(0, taken)
			recordDropTake(W, snapshot, taken, state, room)
			if taken > 0 then
				pcall(inv.add, inv, drop.id, taken)
				pcall(finishDropVisual, drop, wanted, taken, list)
			end
		elseif currentWorld then
			-- Timeout/error bukan bukti drop visual. Beri waktu jaringan pulih.
			DropMemory.retryAt[drop.uid] = os.clock() + 2
		end
		drop.taking = false
		request.ok, request.taken = currentWorld and ok and taken ~= nil, currentWorld and taken or 0
		request.status = not currentWorld and "cancelled" or (taken and "done" or (ok and "timeout" or "error"))
		request.done = true
		if DropMemory.inFlight == request then DropMemory.inFlight = nil end
	end)
	local deadline = os.clock() + 0.3
	while not request.done and os.clock() < deadline do
		if alive and not alive() then return false, 0, "pending" end
		task.wait(0.02)
	end
	return request.ok, request.taken, request.status
end

-- `only` (opsional) = tabel UID target. PNB tidak menahan pickup native atau
-- menolak UID hanya karena sudah ada sebelum batch dimulai.
local function collectDropsNearby(W, inv, state, radius, only)
	if not state or type(W.dropList) ~= "function" or type(W.takeDrop) ~= "function" then
		return 0
	end
	if type(inv.room) ~= "function" or type(inv.add) ~= "function" then
		return 0
	end
	local ok, drops = pcall(W.dropList)
	if not ok or type(drops) ~= "table" then
		return 0
	end
	syncDropMemory(W, drops)
	local collected, needsRoom, pending = 0, false, nil
	local moveGen = Move.gen
	-- Radius pencarian boleh lebar, tetapi request hanya sah dari dekat.
	local takeRadius = math.min(radius, 0.9)
	local candidates = {}
	for _, drop in ipairs(drops) do
		if type(drop) == "table" and type(drop.x) == "number" and type(drop.y) == "number"
			and (drop.x - state.x)^2 + (drop.y - state.y)^2 <= takeRadius * takeRadius then
			table.insert(candidates, drop)
		end
	end
	-- Snapshot kandidat kecil: ACK dapat menghapus entri pada list live.
	for _, drop in ipairs(candidates) do
		if Move.gen ~= moveGen then break end
		if type(drop) == "table" and type(drop.uid) == "number" and type(drop.id) == "number"
			-- Gems tetap di collector bawaan: jalurnya addGems, bukan inv.add.
			and drop.id ~= 112 and not drop.display and not drop.pending
			and type(drop.n) == "number" and type(drop.x) == "number" and type(drop.y) == "number"
			and not dropIgnored(W, drop)
			and (not only or only[drop.uid]) then
			local dx, dy = drop.x - state.x, drop.y - state.y
			if dx * dx + dy * dy <= takeRadius * takeRadius and dropInReach(drop, state) then
				local roomOK, room = pcall(inv.room, inv, drop.id)
				local available = roomOK and (tonumber(room) or 0) or 0
				if available > 0 then
					-- Minta satu tumpukan penuh. Game yang menentukan berapa
					-- bagian yang diterima ketika inventory hampir penuh.
					local takeOK, taken, status = requestDropTake(W, inv, drop, state, available,
						function() return Move.gen == moveGen end)
					if not takeOK then pending = status end
					if taken > 0 then
						collected += taken
					elseif takeOK and status == "done" and drop.id == Factory.baseId and drop.n > available then
						needsRoom = true
					end
					-- Pisahkan request antar-drop agar tumpukan di tile yang sama
					-- tidak semuanya dikirim dalam satu frame.
					task.wait(0.02)
				end
			end
		end
	end
	return collected, needsRoom, pending
end

-- Drop hasil pukulan duduk di tengah tile yang pecah (x+0.5, y+0.5). Pemain
-- yang berdiri di tile sebelah sudah berjarak ~1,12 tile, jadi radius 0,9
-- sering melewatkannya. Drop juga baru terlihat beberapa frame setelah tile
-- hancur, dan uid-nya masih ada di dropList walau sudah diambil server.
-- Karena itu patokannya bukan hasil takeDrop, tetapi apakah drop masih ada
-- di sekitar tile setelah ditunggu dan dijemput.
-- Return: jumlah yang diambil, id drop yang tertinggal karena inventory penuh.
-- quick untuk harvest: drop terlambat tetap ditunggu, tetapi UID yang sudah
-- diambil penuh tidak dicoba ulang hanya karena sprite/cache belum hilang.
-- expectedId saat harvest: blok pasangan seed yang ditunggu bila seed/gem
-- sudah muncul lebih dulu; jeda request collect 80 ms khusus kunjungan ini.
local function collectDropsAtTile(W, inv, x, y, alive, quick, expectedId, expectedBefore, allowedIds)
	if type(W.dropList) ~= "function" or type(W.takeDrop) ~= "function"
		or type(inv.room) ~= "function" or type(inv.add) ~= "function" then
		return 0, nil
	end
	local cx, cy = x + 0.5, y + 0.5
	local total = 0
	local attempts = {}
	local collectedUIDs = {}
	local start = os.clock()
	local roomOK, expectedRoom = false, 0
	if expectedId then roomOK, expectedRoom = pcall(inv.room, inv, expectedId) end
	local expectedPending = roomOK and (tonumber(expectedRoom) or 0) > 0
	local expectedDelivered = false
	local collectUntil = start + (quick and 0.6 or 1.6)

	local function nearby()
		local state = Bind.state()
		if not state then
			return nil
		end
		local ok, drops = pcall(W.dropList)
		if not ok or type(drops) ~= "table" then
			return nil
		end
		syncDropMemory(W, drops)
		local list, nearest, nearestDist = {}, nil, nil
		for _, drop in ipairs(drops) do
			if type(drop) == "table" and type(drop.uid) == "number"
				and drop.id ~= 112 and not drop.display and not drop.pending
				and (not allowedIds or allowedIds[drop.id])
				and not collectedUIDs[drop.uid]
				and (attempts[drop.uid] or 0) < 3
				and type(drop.id) == "number" and type(drop.n) == "number"
				and type(drop.x) == "number" and type(drop.y) == "number"
				and not dropIgnored(W, drop) then
				local ox, oy = drop.x - cx, drop.y - cy
				if ox * ox + oy * oy <= 2.25 then
					local dx, dy = drop.x - state.x, drop.y - state.y
					local dist = dx * dx + dy * dy
					table.insert(list, { drop = drop, dist = dist })
					if not nearestDist or dist < nearestDist then
						nearest, nearestDist = drop, dist
					end
				end
			end
		end
		return list, nearest, nearestDist, state
	end

	local sawAny = false
	while os.clock() < collectUntil do
		if alive and not alive() then
			break
		end
		local list, nearest, nearestDist, state = nearby()
		-- Collector bawaan dapat menyelesaikan pickup ketika bot berjalan ke
		-- tile panen. Jika jumlah blok sudah bertambah sejak SEBELUM pukulan,
		-- jangan tetap menunggu 0,55 dtk untuk drop yang sudah masuk inventory.
		-- Drop nyata yang masih terlihat di tile ini tetap dikerjakan.
		if expectedPending and type(expectedBefore) == "number" and type(inv.count) == "function" then
			local counted, count = pcall(inv.count, inv, expectedId)
			if counted and (tonumber(count) or 0) > expectedBefore then
				expectedPending, expectedDelivered = false, true
			end
		end
		if not list or #list == 0 then
			-- Drop bisa muncul beberapa frame setelah tile pecah.
			-- Seed/gem bisa muncul lebih dulu daripada blok. Saat harvest,
			-- jangan selesai hanya karena drop pertama sudah berhasil diambil.
			if expectedDelivered or (sawAny and not expectedPending)
				or os.clock() - start >= (expectedPending and 0.55 or 0.35) then
				break
			end
			task.wait(quick and 0.06 or 0.1)
		else
			sawAny = true
			-- Berdiri tepat di drop; jangan jalan kalau drop ada di lantai
			-- lain (bisa memicu jatuh).
			if nearest and not dropInReach(nearest, state) and math.abs(nearest.y - state.y) <= 1.05 then
				Move.walkTo(nearest.x, { timeout = 1.2, tol = 0.22,
					quick = quick, alive = alive, floorY = quick and (y + 1) or nil, recover = not quick })
				state = Bind.state() or state
			end
			local anyRoom, took, retry = false, false, false
			for _, item in ipairs(list) do
				if alive and not alive() then break end
				local drop = item.drop
				state = Bind.state() or state
				local dx, dy = drop.x - state.x, drop.y - state.y
				local inReach = dropInReach(drop, state)
				local roomOK, room = pcall(inv.room, inv, drop.id)
				local available = roomOK and (tonumber(room) or 0) or 0
				if available > 0 then
					anyRoom = true
					if drop.id == expectedId and type(drop.readyAt) == "number" then
						collectUntil = math.max(collectUntil, math.min(start + 1.5, drop.readyAt + 0.3))
					end
					if not inReach then retry = true end
					if inReach and (attempts[drop.uid] or 0) < 3 then
						local wanted = drop.n
						local _, taken, status = requestDropTake(W, inv, drop, state, available, alive)
						if status == "done" then attempts[drop.uid] = (attempts[drop.uid] or 0) + 1 end
						if taken > 0 then
							total += taken
							if quick and taken >= wanted then collectedUIDs[drop.uid] = true end
							took = true
							if drop.id == expectedId then expectedPending = false end
						else
							retry = true
						end
						-- Harvest menghasilkan beberapa drop berdekatan. Jarak
						-- 80 ms mencegah burst collect tanpa memperlambat gerak.
						task.wait(expectedId and 0.08 or 0.02)
					end
				elseif drop.id == expectedId then
					expectedPending = false
				end
			end
			-- Inventory penuh: tidak ada gunanya menunggu. Atau server
			-- menolak terus: jangan tahan panen berikutnya.
			if (not anyRoom and not expectedPending) or (anyRoom and not took and not retry) then
				break
			end
			task.wait(quick and 0.06 or 0.1)
		end
	end

	-- Masih ada drop di tile ini setelah ditunggu? Kalau ruangnya nol, itu
	-- sebabnya; pemanggil bisa menahan panen berikutnya.
	local blockedId = nil
	local list = nearby()
	if list then
		for _, item in ipairs(list) do
			local roomOK, room = pcall(inv.room, inv, item.drop.id)
			if not roomOK or (tonumber(room) or 0) <= 0 then
				blockedId = item.drop.id
				break
			end
		end
	end
	return total, blockedId
end

local function collectNearby(W, inv, state)
	if not PNB.autoCollect then
		return 0
	end
	return collectDropsNearby(W, inv, state, PNB.collectRadius)
end

local function nearestCollectibleDrop(W, inv, state)
	if not PNB.autoCollect or type(W.dropList) ~= "function" or type(inv.room) ~= "function" then
		return nil
	end
	local ok, drops = pcall(W.dropList)
	if not ok or type(drops) ~= "table" then
		return nil
	end
	syncDropMemory(W, drops)
	local floorY = standingFloor(state)
	local bestX, bestDistance
	for _, drop in ipairs(drops) do
		if type(drop) == "table" and type(drop.id) == "number" and type(drop.n) == "number"
			and type(drop.x) == "number" and type(drop.y) == "number" and drop.n > 0
			and math.abs(drop.y - state.y) <= 1.1 and not dropIgnored(W, drop) then
			local distance = math.abs(drop.x - state.x)
			if distance > PNB.collectRadius and distance <= PNB.searchRadius
				and (not bestDistance or distance < bestDistance) then
				local roomOK, room = pcall(inv.room, inv, drop.id)
				if roomOK and (tonumber(room) or 0) > 0 then
					local pathClear = true
					for tx = math.min(math.floor(state.x), math.floor(drop.x)), math.max(math.floor(state.x), math.floor(drop.x)) do
						if not Bind.solid(tx, floorY) or tileId(tx, floorY - 1) ~= 0 then
							pathClear = false
							break
						end
					end
					if pathClear then
						bestX, bestDistance = drop.x, distance
					end
				end
			end
		end
	end
	return bestX
end

local function pnbTileId(W, layer, x, y)
	local grid = W[layer]
	return (grid and grid[y] and grid[y][x]) or 0
end

local itemDBCache
local itemWorldDBCache, itemWorldDBHit, itemWorldDBTriedAt
local function itemDBCandidate(candidate)
	return type(candidate) == "table" and type(candidate[2]) == "table"
		and candidate[2].name == "Dirt" and type(candidate[3]) == "table"
		and candidate[3].kind == "seed" and type(candidate[14]) == "table"
		and candidate[14].background == true
end

-- ItemDB yang dipakai game saat ini (upvalue fungsi hit) berbeda dari tabel
-- katalog hasil filtergc: tabel world sudah menerapkan pengali pertumbuhan
-- milik world (mis. Pepper Tree baseGrow 105233 -> grow 63140). Memakai nilai
-- katalog membuat pohon yang sudah siap panen dianggap belum matang.
local function findWorldItemDB()
	local context = Bind.context
	if context and context.world == Bind.W and itemDBCandidate(context.Items) then
		itemWorldDBCache, itemWorldDBHit = context.Items, Bind.hit
		return itemWorldDBCache
	end
	if itemWorldDBCache and itemWorldDBHit == Bind.hit then
		return itemWorldDBCache
	end
	-- Tabel ItemDB world diisi game setelah script mulai berjalan. Kalau
	-- pencarian pertama terjadi terlalu cepat, tabelnya masih kosong; dulu
	-- hasil kosong itu di-cache selamanya sehingga hub memakai tabel katalog
	-- (grow 105233) padahal world sudah memakai grow 63140.
	local now = os.clock()
	if itemWorldDBHit == Bind.hit and itemWorldDBTriedAt and now - itemWorldDBTriedAt < 1 then
		return nil
	end
	itemWorldDBHit, itemWorldDBTriedAt, itemWorldDBCache = Bind.hit, now, nil
	if type(Bind.hit) == "function" then
		local ok, upvalues = pcall(debug.getupvalues, Bind.hit)
		if ok and type(upvalues) == "table" then
			for _, candidate in ipairs(upvalues) do
				if itemDBCandidate(candidate) then
					itemWorldDBCache = candidate
					break
				end
			end
		end
	end
	return itemWorldDBCache
end

local function findItemDB()
	local worldDB = findWorldItemDB()
	if worldDB then
		itemDBCache = worldDB
		return worldDB
	end
	if itemDBCandidate(itemDBCache) then
		return itemDBCache
	end
	-- Filter gabungan key numerik bisa melewatkan ItemDB di beberapa executor.
	-- Cari dengan satu key lalu validasi isi tabel sebelum dipakai.
	for _, key in ipairs({ 955, 14 }) do
		local ok, candidates = pcall(function() return filtergc("table", { Keys = { key } }) end)
		if ok and type(candidates) == "table" then
			if itemDBCandidate(candidates) then
				itemDBCache = candidates
				return candidates
			end
			for _, candidate in ipairs(candidates) do
				if itemDBCandidate(candidate) then
					itemDBCache = candidate
					return candidate
				end
			end
		end
	end
	return nil
end

local function selectedItemDefinition(itemId)
	local items = findItemDB()
	return items and items[itemId] or nil
end

-- PNB blok non-solid memasang blok di tile tempat pemain berdiri. Kalau
-- pemain berdiri di tepi tile, drop hasil pecahan (di tengah tile, x+0.5)
-- berjarak ~0,5 tile dan sering luput dijemput karena posisinya tidak pas.
-- Rapikan dulu ke tengah tile sebelum memasang/memecah.
local function centerOnTile(x, timeout, alive)
	local s = Bind.state()
	if not s or not s.grounded then
		return false
	end
	local cx = x + 0.5
	if math.abs(s.x - cx) <= 0.1 then
		return true
	end
	return Move.walkTo(cx, { timeout = timeout or 1.5, tol = 0.1, recover = false,
		quick = alive ~= nil, alive = alive, floorY = alive and standingFloor(s) or nil })
end

local function findPNBTarget(W, state, layer, atSelf)
	local floorY = standingFloor(state)
	if not floorY or not Bind.solid(math.floor(state.x), floorY) then
		return nil
	end
	local y = floorY - 1
	if atSelf then
		local x = math.floor(state.x)
		if x >= 0 and x < (tonumber(W.w) or 100) and y >= 0 and y < (tonumber(W.h) or 60)
			and pnbTileId(W, "fg", x, y) == 0 and pnbTileId(W, layer, x, y) == 0 then
			return x, y
		end
		return nil
	end
	local dir = state.facing == -1 and -1 or 1
	local baseX = math.floor(state.x)
	for step = 1, 2 do
		local x = baseX + dir * step
		local distance = math.abs(x + 0.5 - state.x)
		if x >= 0 and x < (tonumber(W.w) or 100) and y >= 0 and y < (tonumber(W.h) or 60)
			and distance >= 1.05 and distance <= 2.2
			and tileId(x, y) == 0 and Bind.solid(x, floorY) then
			return x, y
		end
	end
	return nil
end

-- Game mengambil drop saat pemain berdiri di tile drop (bukan berdasarkan
-- radius), jadi drop hasil PNB yang jatuh ke baris lain harus didatangi.
-- Diisi setelah Path.moveTo tersedia (fungsi ini dipakai juga oleh factory).
local dropSweepTile

local function startPNB()
	if Hub.clone and (Hub.clone.running or Hub.clone.scanning or Hub.clone.pending) then setPNBStatus("matikan Clone World terlebih dahulu"); return end
	if Hub.materials and Hub.materials.running then setPNBStatus("matikan Auto Bahan Toko terlebih dahulu"); return end
	if Hub.malady and Hub.malady.running then setPNBStatus("tunggu pencarian malady aman selesai"); return end
	if Hub.ssp and Hub.ssp.running then setPNBStatus("gagal: matikan Auto Open SSP terlebih dahulu"); return end
	if Hub.surgery and Hub.surgery.running then
		setPNBStatus("gagal: matikan Auto Surgery terlebih dahulu")
		return
	end
	if PNB.running then
		return
	end
	if Farm.running then
		setPNBStatus("gagal: matikan Auto Dirt Farm terlebih dahulu")
		return
	end
	if Factory.running then
		setPNBStatus("gagal: matikan Auto Harvest / Plant terlebih dahulu")
		return
	end
	Bind.resolve(true)
	local W = Bind.W
	local inv = Bind.inv
	if not (W and Bind.CT and Bind.hit and Bind.setTile and inv) then
		setPNBStatus("gagal: binding game belum lengkap")
		return
	end
	if type(inv.count) ~= "function" or type(inv.select) ~= "function" or type(inv.remove) ~= "function" then
		setPNBStatus("gagal: fungsi inventory tidak lengkap")
		return
	end
	local state = Bind.state()
	if not state or type(state.x) ~= "number" or type(state.y) ~= "number" then
		setPNBStatus("gagal: posisi pemain tidak terbaca")
		return
	end
	local itemId = tonumber(inv.selected)
	if not itemId or itemId <= 0 or itemId == 18 or itemId == 32 or Dig.protectedIds[itemId] then
		setPNBStatus("gagal: pilih blok yang dapat dipasang di hotbar")
		return
	end
	local itemDef = selectedItemDefinition(itemId)
	local remoteId, magplant
	local player = Players.LocalPlayer
	if type(itemDef) == "table" and itemDef.magRemote then
		remoteId = itemId
		magplant = W.magplantUI
		itemId = player and tonumber(player:GetAttribute("MagRemoteItem"))
		if not itemId or type(magplant) ~= "table" or type(magplant.build) ~= "function" then
			setPNBStatus("gagal: MAGPLANT Remote belum terhubung ke blok di world ini")
			return
		end
		itemDef = selectedItemDefinition(itemId)
	end
	if type(itemDef) == "table" and itemDef.kind == "seed" then
		setPNBStatus("gagal: yang dipilih adalah seed; pilih item bloknya (mis. Pepper Tree, bukan Pepper Tree Seed)")
		return
	end
	if type(itemDef) ~= "table" or itemDef.farmable ~= true then
		setPNBStatus("gagal: item yang dipilih bukan blok farmable")
		return
	end
	local layer = itemDef.background == true and "bg" or "fg"
	local atSelf = layer == "bg" or itemDef.solid == false
	local countOK, count = pcall(inv.count, inv, remoteId or itemId)
	if not countOK or (tonumber(count) or 0) < 1 then
		setPNBStatus(remoteId and "gagal: MAGPLANT Remote tidak tersedia" or "gagal: stok blok yang dipilih habis")
		return
	end
	local x, y = findPNBTarget(W, state, layer, atSelf)
	if not x then
		setPNBStatus(atSelf
			and "gagal: tile pada posisi pemain tidak kosong"
			or "gagal: tidak ada tile kosong dengan lantai di depan pemain")
		return
	end
	if Dig.isProtected(itemId, x, y) then
		setPNBStatus("gagal: blok ini tidak cocok untuk PNB")
		return
	end
	-- Blok non-solid dipasang tepat di tile pemain; posisikan dulu di tengah
	-- tile supaya drop-nya jatuh tepat di bawah karakter dan tidak luput.
	if atSelf then
		setPNBStatus(string.format("menyiapkan: posisikan di tengah tile (%d,%d)", x, y))
		centerOnTile(x, 3)
		local centered = Bind.state()
		if centered then
			state = centered
		end
	end

	PNB.running = true
	PNB.gen += 1
	PNB.itemId, PNB.layer, PNB.atSelf, PNB.targetX, PNB.targetY = itemId, layer, atSelf, x, y
	PNB.cycles = 0
	local gen = PNB.gen
	local startX = state.x
	local startY = state.y
	local worldName = W.name
	setPNBStatus(string.format("berjalan: %s (%s, %s) di (%d, %d)",
		tostring(itemDef.name or itemId), layer, atSelf and "posisi pemain" or "depan", x, y))

	task.spawn(function()
		local ok, err = pcall(function()
			while PNB.running and PNB.gen == gen do
				local s = Bind.state()
				if not s or Bind.W ~= W or W.name ~= worldName or math.abs(s.x - startX) > 0.8 or math.abs(s.y - startY) > 0.8 then
					PNB.stop("berhenti: posisi pemain atau world berubah")
					break
				end
				if pnbTileId(W, layer, x, y) ~= 0 then
					PNB.stop("berhenti: tile target sudah terisi")
					break
				end
				if atSelf and math.abs(s.x - (x + 0.5)) > 0.2 then
					-- Karakter bergeser dari tengah tile: rapikan lagi supaya
					-- drop tetap jatuh di bawah badan dan tidak luput.
					centerOnTile(x, 1.2)
					s = Bind.state() or s
				end
				collectNearby(W, inv, s)
				if not PNB.running or PNB.gen ~= gen then break end
				local hasOK, has = pcall(inv.count, inv, remoteId or itemId)
				if not hasOK or (tonumber(has) or 0) < 1 then
					PNB.stop(remoteId and "berhenti: MAGPLANT Remote tidak tersedia" or "berhenti: stok blok habis")
					break
				end
				local selectedOK = pcall(inv.select, inv, remoteId or itemId)
				if not selectedOK then
					PNB.stop("berhenti: tidak bisa memilih blok")
					break
				end
				local placeOK
				if remoteId then
					if player:GetAttribute("MagRemoteItem") ~= itemId or W.magplantUI ~= magplant then
						PNB.stop("berhenti: isi atau sambungan MAGPLANT Remote berubah")
						break
					end
					local grid = W[layer]
					local context = Bind.context
					if context and context.inReach and not context.inReach(x, y) then
						PNB.stop("berhenti: tile MAGPLANT di luar jangkauan")
						break
					end
					placeOK = pcall(magplant.build, x, y)
					local deadline = os.clock() + 3
					while placeOK and PNB.running and PNB.gen == gen and Bind.W == W and W.name == worldName
						and W[layer] == grid and pnbTileId(W, layer, x, y) == 0 and os.clock() < deadline do
						task.wait(0.05)
					end
					if not PNB.running or PNB.gen ~= gen then break end
					if Bind.W ~= W or W.name ~= worldName or W[layer] ~= grid then
						PNB.stop("berhenti: world berubah saat menunggu MAGPLANT")
						break
					end
					if not placeOK or pnbTileId(W, layer, x, y) ~= itemId then
						PNB.stop("berhenti: MAGPLANT tidak memasang blok; cek stok dan akses tile")
						break
					end
				else
					placeOK = pcall(Bind.setTile, layer, x, y, itemId, false, false)
				end
				if not placeOK or pnbTileId(W, layer, x, y) ~= itemId then
					PNB.stop("berhenti: blok tidak bisa dipasang di tile target")
					break
				end
				if not remoteId then pcall(inv.remove, inv, itemId, 1) end
				W.punchReady = os.clock() + 0.15
				task.wait(rnd(0.13, 0.21))

				local hits = 0
				while PNB.running and PNB.gen == gen and pnbTileId(W, layer, x, y) == itemId and hits < 30 do
					if not Dig.punch(x, y, false, hits > 0, false, layer == "bg") then
						break
					end
					hits += 1
					task.wait(rnd(0.06, 0.11))
				end
				if not PNB.running or PNB.gen ~= gen then
					break
				end
				if pnbTileId(W, layer, x, y) ~= 0 then
					PNB.stop("berhenti: blok tidak berhasil dihancurkan")
					break
				end
				task.wait(rnd(0.32, 0.48))
				local afterBreak = Bind.state() or s
				collectNearby(W, inv, afterBreak)
				if atSelf and dropSweepTile then
					-- Blok non-solid: pecahannya bisa jatuh ke baris lain.
					if dropSweepTile(W, x, y, itemId, function()
						return PNB.running and PNB.gen == gen
					end) then
						centerOnTile(x, 2)
					end
					collectNearby(W, inv, Bind.state() or afterBreak)
				end
				local dropX = not atSelf and nearestCollectibleDrop(W, inv, afterBreak) or nil
				if dropX and PNB.running and PNB.gen == gen then
					local reached = Move.walkTo(dropX, { timeout = 4, tol = 0.2 })
					if reached and PNB.running and PNB.gen == gen then
						collectNearby(W, inv, Bind.state() or afterBreak)
					end
					if PNB.running and PNB.gen == gen and not Move.walkTo(startX, { timeout = 4, tol = 0.2 }) then
						PNB.stop("berhenti: tidak bisa kembali setelah collect")
						break
					end
				end
				PNB.cycles += 1
				if PNB.cycles % 10 == 0 then
					setPNBStatus(string.format("berjalan: %d siklus, item %d", PNB.cycles, itemId))
				end
				task.wait(rnd(0.12, 0.25))
			end
		end)
		if not ok and PNB.running and PNB.gen == gen then
			log("PNB error: " .. tostring(err))
			PNB.stop("berhenti: terjadi error (lihat console)")
		end
	end)
end

--// ===== 7. AUTO HARVEST / AUTO PLANT =====
local function setFactoryStatus(message, mode)
	Factory.statusMode = mode
	if Factory.status == message then return end
	Factory.status = message
	if Factory.onStatus then
		pcall(Factory.onStatus, message)
	end
end

function Factory.stop(reason)
	if not Factory.running and not Factory.starting then
		return
	end
	Factory.starting = nil
	if Factory.cycle then Hub.recovery.write({}) end
	Factory.running = false
	Factory.gen += 1
	Factory.harvest = false
	Factory.plant = false
	Factory.cycle = false
	Factory.phase = "idle"
	Factory.pnbLowWater = nil
	Factory.pnbDraining = false
	Factory.pnbDrainCount = 0
	Factory.pnbDrainTarget = nil
	Factory.pnbOldDrops = nil
	Factory.dropFilter = nil
	Factory.homeWorld = nil
	Move.stop()
	-- Quest harian hanya berjalan selama factory aktif.
	if Quest and Quest.setEnabled then
		Quest.setEnabled(false)
		Quest.status = "menunggu Auto Factory"
	end
	setFactoryStatus(reason or "dihentikan")
	if Factory.onMode then
		pcall(Factory.onMode)
	end
end

function Factory.maladyReason()
	local player = Players.LocalPlayer
	if not player then return nil end
	local key = player:GetAttribute("Malady")
	local name = key == "gem" and "Gem Cuts" or key == "punch" and "Torn Punching Muscle" or nil
	if not name then return nil end
	local expires = tonumber(player:GetAttribute("MaladyUntil")) or 0
	if expires <= os.time() then return nil end
	return "Auto Factory berhenti karena " .. name
end

function Factory.checkMalady()
	local reason = Factory.maladyReason()
	if not reason then return false end
	-- Hapus juga checkpoint saat factory sedang menunggu di lobby supaya
	-- pemulihan world tidak menyalakannya lagi setelah penghentian ini.
	local saved = Hub.recovery.read()
	if saved and (saved.mode == nil or saved.mode == "factory") then Hub.recovery.write({}) end
	if Factory.running or Factory.starting then
		Factory.stop(reason)
	else
		setFactoryStatus(reason)
	end
	return true
end

do
	local player = Players.LocalPlayer
	if player then
		for _, attribute in ipairs({ "Malady", "MaladyUntil" }) do
			Hub.keep(player:GetAttributeChangedSignal(attribute):Connect(Factory.checkMalady))
		end
	end
end

function Factory.seedOptions(loading)
	Bind.resolve(true)
	local inv = Bind.inv
	local items = findItemDB()
	local rows, seen = {}, {}
	local inventoryReady = inv ~= nil and type(inv.slots) == "table"
	if inventoryReady and items then
		for _, slot in ipairs(inv.slots) do
			local def = type(slot) == "table" and items[slot.id] or nil
			if type(def) == "table" and def.kind == "seed" and (tonumber(slot.n) or 0) > 0 then
				table.insert(rows, { id = slot.id, name = def.name or ("Seed " .. slot.id), count = slot.n })
				seen[slot.id] = true
			end
		end
	end
	if Factory.seedId and not seen[Factory.seedId] and items then
		local def = items[Factory.seedId]
		if type(def) == "table" and def.kind == "seed" then
			table.insert(rows, { id = Factory.seedId, name = def.name or ("Seed " .. Factory.seedId), count = 0 })
		end
	end
	table.sort(rows, function(a, b)
		return a.name < b.name
	end)
	local values, byLabel = { "Pilih seed..." }, {}
	for _, row in ipairs(rows) do
		local label = string.format("%s [#%d] x%d", row.name, row.id, row.count)
		table.insert(values, label)
		byLabel[label] = row.id
	end
	local ready = inventoryReady and items ~= nil
	if #values == 1 then
		local message = "Tidak ada seed di inventory"
		if not ready then
			if loading then
				message = "Memuat daftar seed..."
			elseif not inventoryReady then
				message = "Inventory belum terbaca. Tekan Refresh daftar seed."
			else
				message = "Data jenis item belum terbaca. Tekan Refresh daftar seed."
			end
		end
		table.insert(values, message)
	end
	return values, byLabel, ready
end

local function factoryAlive(gen)
	-- Reload hub harus menghentikan loop run lama; tanpa cek ini dua instance
	-- bisa berebut menggerakkan karakter (run lama tetap jalan tanpa UI).
	if not Factory.running or Factory.gen ~= gen or _G.__HumanHub ~= Hub then return false end
	return not Factory.checkMalady()
end

--// ===== 5. PATHFINDER TILE (JALAN / LOMPAT / JATUH) =====
-- Dipakai factory untuk menjangkau seluruh world, bukan cuma 1 baris.
local Path = { canJump = nil :: boolean?, targetRetryAt = 0 }

local function keyOf(x, y)
	return y * 1000 + x
end

-- Transisi tile yang sudah terbukti gagal (lompat/jatuh/walk tidak sampai)
-- disimpan sebentar supaya pathfinder tidak memilih jalur yang mustahil
-- berulang-ulang dan factory tidak terjebak di pohon yang sama.
Path.blockedEdges = {}

local function edgeKeyOf(fx, fy, tx, ty)
	return tostring(keyOf(fx, fy)) .. ">" .. tostring(keyOf(tx, ty))
end

function Path.blockEdge(fx, fy, tx, ty, seconds)
	Path.blockedEdges[edgeKeyOf(fx, fy, tx, ty)] = os.clock() + (seconds or 60)
end

-- Kalau kegagalan terus beruntun padahal tile-nya bisa dipijak, blokir edge
-- lama hanya memperpanjang kebuntuan. Buang supaya pathfinder bisa mencoba
-- jalur yang tadi sempat gagal sesaat.
function Path.clearEdges()
	Path.blockedEdges = {}
end

-- Riwayat singkat langkah gerak untuk diagnosa: langkah apa yang gagal dan
-- dari tile mana. Dipakai lewat Hub.debug.Path.trace saat bot terlihat
-- "gerak-berhenti" tanpa sampai ke tujuan.
Path.trace = {}
function Path.record(entry)
	entry.at = os.clock()
	table.insert(Path.trace, entry)
	while #Path.trace > 80 do
		table.remove(Path.trace, 1)
	end
end

-- Diagnostik tanpa menggerakkan karakter: langkah apa yang direncanakan
-- pathfinder dari posisi sekarang ke tile (tx, ty). Dipakai untuk memastikan
-- bot memang harus menepi dulu untuk turun lantai, atau ternyata berbelok di
-- baris yang bukan tempat tujuan (bug rute).
function Path.plan(tx, ty, limit)
	local s = Bind.state()
	if not s then
		return {}, { reason = "nostate" }
	end
	local sx, sy = math.floor(s.x), math.floor(s.y - 0.0001)
	local dist, parent = Path.explore(sx, sy, 6000)
	local goal = keyOf(tx, ty)
	if not dist or dist[goal] == nil then
		return {}, { from = string.format("%d,%d", sx, sy), reason = "noroute" }
	end
	local steps = Path.reconstruct(parent, keyOf(sx, sy), goal)
	local out = {}
	for i = 1, math.min(#steps, limit or 40) do
		local st = steps[i]
		out[#out + 1] = string.format("%d,%d:%s", st.x, st.y, tostring(st.kind))
	end
	return out, {
		from = string.format("%d,%d", sx, sy),
		cost = dist[goal],
		total = #steps,
		reason = "ok",
	}
end

local function edgeBlocked(fx, fy, tx, ty)
	local k = edgeKeyOf(fx, fy, tx, ty)
	local untilAt = Path.blockedEdges[k]
	if not untilAt then
		return false
	end
	if untilAt > os.clock() then
		return true
	end
	Path.blockedEdges[k] = nil
	return false
end

-- Cek sekali apakah karakter benar-benar bisa lompat. Di beberapa client
-- tombol Space tidak diteruskan ke game, sehingga semua transisi "lompat
-- naik" di pathfinder mustahil dan factory hanya membuang waktu.
function Path.probeJump()
	if Path.canJump ~= nil then
		return Path.canJump
	end
	local s = Bind.state()
	if not s or not s.grounded then
		return nil
	end
	local y0, minY, leftGround = s.y, s.y, false
	if not Move.jump() then
		return nil
	end
	local deadline = os.clock() + 0.9
	while os.clock() < deadline do
		local now = Bind.state()
		if now then
			minY = math.min(minY, now.y)
			if not now.grounded then
				leftGround = true
			end
		end
		task.wait(0.02)
	end
	local rise = y0 - minY
	if rise < 0.6 then
		-- Langit-langit rendah membuat lompatan tidak naik walau client
		-- sebenarnya bisa lompat. Jangan simpulkan apa-apa di posisi itu.
		local cx, cy = math.floor(s.x), math.floor(s.y - 0.0001)
		local headroom = 0
		for dy = 1, 3 do
			if Bind.solid(cx, cy - dy) then break end
			headroom += 1
		end
		if headroom < 3 then
			return nil
		end
		-- Kalau karakter sama sekali tidak lepas dari tanah, inputnya yang
		-- belum sampai (mis. MobileGui baru dinyalakan), bukan berarti client
		-- tidak bisa lompat. Jangan simpan kesimpulan palsu.
		if not leftGround then
			return nil
		end
		-- Jangan cache "tidak bisa lompat": satu probe di posisi sempit bisa
		-- mematikan semua jalur naik untuk seluruh sesi. Cukup laporkan
		-- untuk sekarang, probe berikutnya mengukur ulang.
		return false
	end
	Path.canJump = rise >= 0.6
	return Path.canJump
end

function Bind.isPlatformId(id)
 local items = Bind.context and Bind.context.Items
 return id == 102 or (items and items[id] and items[id].platform == true) or false
end

function Path.standable(x, y)
	local W = Bind.getW()
	if not W then
		return false
	end
	local w = tonumber(W.w) or 100
	local h = tonumber(W.h) or 60
	if x < 0 or x >= w or y < 0 or y >= h - 1 then
		return false
	end
	local floor = W.fg and W.fg[y + 1] and W.fg[y + 1][x]
	return (not Bind.solid(x, y)) and (Bind.solid(x, y + 1) or Bind.isPlatformId(floor))
end

-- Dijkstra kecil dari tile pemain. Hasil: dist[key], parent[key].
-- Biaya: jalan 1, jatuh = jarak jatuh, lompat = 2 + |dx| + tinggi.
function Path.explore(sx, sy, maxNodes)
	local W = Bind.getW()
	if not W then
		return nil, nil
	end
	local w = tonumber(W.w) or 100
	local h = tonumber(W.h) or 60
	maxNodes = maxNodes or 2500

	local solidCache = {}
	local function isSolid(x, y)
		if x < 0 or x >= w or y < 0 or y >= h then
			return true
		end
		local k = keyOf(x, y)
		local v = solidCache[k]
		if v == nil then
			v = Bind.solid(x, y)
			solidCache[k] = v
		end
		return v
	end
	local function canStand(x, y)
		-- Kolom terakhir (x = w-1) tetap dipakai: di world ini tangga antar
		-- lantai ada di tepi world, di atas Wooden Platform (id 102).
		if x < 0 or x >= w or y < 0 or y >= h - 1 then
			return false
		end
		local floor = W.fg and W.fg[y + 1] and W.fg[y + 1][x]
		return (not isSolid(x, y)) and (isSolid(x, y + 1) or Bind.isPlatformId(floor))
	end
	-- Wooden Platform (id 102) adalah platform satu arah: bisa ditembus dari
	-- bawah, tapi tetap bisa dipijak. Jangan pernah menganggapnya langit-langit.
	local function isPlatform(x, y)
		if x < 0 or x >= w or y < 0 or y >= h then
			return false
		end
		local row = W.fg and W.fg[y]
		return Bind.isPlatformId(row and row[x] or 0)
	end
	local dist, parent = {}, {}
	local startKey = keyOf(sx, sy)
	dist[startKey] = 0
	local open = {}
	local visited = {}
	local count = 0
	local function enqueue(node)
		local i = #open + 1
		while i > 1 do
			local parentIndex = math.floor(i / 2)
			if open[parentIndex].c <= node.c then break end
			open[i] = open[parentIndex]
			i = parentIndex
		end
		open[i] = node
	end
	local function dequeue()
		local first = open[1]
		local last = table.remove(open)
		if #open > 0 then
			local i = 1
			while i * 2 <= #open do
				local child = i * 2
				if child < #open and open[child + 1].c < open[child].c then child += 1 end
				if last.c <= open[child].c then break end
				open[i] = open[child]
				i = child
			end
			open[i] = last
		end
		return first
	end
	enqueue({ x = sx, y = sy, c = 0, key = startKey })
	local sliceStarted = os.clock()

	local function push(cx, cy, cc, nx, ny, cost, kind, shaftX)
		if nx < 0 or nx >= w or ny < 0 or ny >= h - 1 then
			return
		end
		if not canStand(nx, ny) then
			return
		end
		if edgeBlocked(cx, cy, nx, ny) then
			return
		end
		local k = keyOf(nx, ny)
		local nc = cc + cost
		if dist[k] == nil or nc < dist[k] then
			dist[k] = nc
			parent[k] = { from = keyOf(cx, cy), kind = kind, shaftX = shaftX }
			enqueue({ x = nx, y = ny, c = nc, key = k })
		end
	end

	while #open > 0 and count < maxNodes do
		local cur = dequeue()
		if not visited[cur.key] then
			visited[cur.key] = true
			count += 1
			-- World besar dikerjakan bertahap; beri renderer giliran setelah
			-- sekitar 2 ms, tanpa memotong jangkauan pencarian lintas lantai.
			if count % 16 == 0 and os.clock() - sliceStarted >= 0.002 then
				task.wait()
				if Hub.dead or Bind.W ~= W then return nil, nil end
				sliceStarted = os.clock()
			end
			local cx, cy, cc = cur.x, cur.y, cur.c

			-- jalan kiri/kanan
			push(cx, cy, cc, cx - 1, cy, 1, "walk")
			push(cx, cy, cc, cx + 1, cy, 1, "walk")

			-- Melangkah ke poros samping, lalu mendarat di lantai berikutnya.
			-- Jalur turun tidak harus sekaligus menjadi jalur naik. Pada farm,
			-- tangga pulang bisa ada di ujung lantai yang lain. Tetap wajib ada
			-- poros kosong dan pijakan pertama yang nyata (maksimal 24 tile).
			for _, dir in ipairs({ -1, 1 }) do
				local shaftX = cx + dir
				-- Poros boleh sampai kolom terakhir (x = w-1): di world ini
				-- tangga antar lantai justru ada di tepi world.
				if shaftX >= 0 and shaftX < w
					and not isSolid(shaftX, cy) and not canStand(shaftX, cy) then
					for ny = cy + 1, h - 2 do
						local depth = ny - cy
						if depth > 24 then break end
						if isSolid(shaftX, ny) then break end
						local sameCol = canStand(cx, ny)
						local shaftCol = canStand(shaftX, ny)
						if sameCol or shaftCol then
							if sameCol then
								-- Turun lewat poros kosong di samping lalu balik
								-- ke kolom semula (seperti video: platform di
								-- tepi, sebelahnya kosong).
								push(cx, cy, cc, cx, ny, 2 + depth, "drop", shaftX)
							elseif shaftCol then
								push(cx, cy, cc, shaftX, ny, 2 + depth,
									depth <= 3 and "dropShaft" or "fall", shaftX)
							end
							break
						end
					end
				end
			end

			-- lompat naik 1..3 tile, geser 0..2 tile. Platform (id 102) boleh
			-- ditembus dari bawah, jadi jangan dihitung sebagai langit-langit.
			if Path.canJump ~= false and (not isSolid(cx, cy - 1) or isPlatform(cx, cy - 1)) then
				for up = 1, 3 do
					for dx = -2, 2 do
						local nx, ny = cx + dx, cy - up
						-- Badan pemain butuh ruang kosong di SETIAP baris yang
						-- dilewati lompatan, dari kolom awal sampai kolom tujuan.
						-- Tanpa cek ini pathfinder menawarkan lompat menembus
						-- lantai solid; bot mencoba, gagal berulang, lalu
						-- dilaporkan "tidak bisa menjangkau" padahal mustahil.
						local clear = true
						local x0, x1 = math.min(cx, nx), math.max(cx, nx)
						for k = 1, up do
							local ry = cy - k
							for mx = x0, x1 do
								if isSolid(mx, ry) and not isPlatform(mx, ry) then
									clear = false
									break
								end
							end
							if not clear then break end
						end
						if clear then
							push(cx, cy, cc, nx, ny, 2 + math.abs(dx) + up, "jump")
						end
					end
				end
			end

			-- Jump vertically in an open column, then enter above the ledge.
			-- A direct diagonal jump rejects the landing block as a ceiling.
			if Path.canJump ~= false then
				local context = Bind.context
				local wings = context and context.wornWings and context.wornWings()
				local maxRise = wings and context.Items[wings] and context.Items[wings].doubleJump and 3 or 2
				for up = 1, maxRise do
					local ny = cy - up
					local clear = true
					for ry = ny, cy - 1 do
						if isSolid(cx, ry) and not isPlatform(cx, ry) then clear = false; break end
					end
					if clear then
						for _, dx in ipairs({-1, 1}) do
							local nx = cx + dx
								if canStand(nx, ny) then
								push(cx, cy, cc, nx, ny, 4 + up, "ledgeJump")
							end
						end
					end
				end
			end

			-- Lantai penuh punya langit-langit tepat di atas pemain. Naik lewat
			-- celah tepi: keluar sedikit, lompat di poros, lalu masuk lagi.
			local takeoffId = W.fg[cy] and W.fg[cy][cx]
			local takeoffDef = Bind.context and Bind.context.Items and Bind.context.Items[takeoffId]
			if Path.canJump ~= false and cy >= 2 and not (takeoffDef and takeoffDef.entrance) then
				for _, dir in ipairs({ -1, 1 }) do
					local shaftX = cx + dir
					-- Poros kanan ada di data tile, tetapi batas fisik world
					-- menahan tubuh pemain sebelum titik lompatnya.
					if shaftX >= 0 and shaftX < w
						and (not isSolid(shaftX, cy - 1) or isPlatform(shaftX, cy - 1))
						and (not isSolid(shaftX, cy - 2) or isPlatform(shaftX, cy - 2))
						and canStand(cx, cy - 2) then
						push(cx, cy, cc, cx, cy - 2, 7, "edgeJump", shaftX)
					end
				end
			end
		end
	end
	return dist, parent
end

function Path.reconstruct(parent, startKey, goalKey)
	local path = {}
	local k = goalKey
	local guard = 0
	while k and k ~= startKey and guard < 500 do
		guard += 1
		local x = k % 1000
		local y = math.floor(k / 1000)
		local edge = parent[k]
		table.insert(path, 1, { x = x, y = y, kind = edge and edge.kind, shaftX = edge and edge.shaftX })
		k = edge and edge.from
	end
	return path
end

-- Gerak menyusuri satu langkah jalur.
local function pathStep(cx, cy, step, aliveFn)
	local function landed()
		local s = Bind.state()
		return s and s.grounded and math.floor(s.x) == step.x
			and math.floor(s.y - 0.0001) == step.y
	end
	if step.kind == "walk" then
		-- Langkah walk digabung sepanjang satu baris, jadi jaraknya bisa
		-- puluhan tile. Timeout tetap 5 dtk membuat langkah panjang gagal
		-- di tengah jalan dan dilaporkan sebagai "tidak bisa menjangkau".
		local tiles = math.abs((tonumber(step.x) or cx) - cx) + 1
		local timeout = math.min(30, 4 + tiles * 0.35)
		return Move.walkTo(step.x + 0.5, { timeout = timeout, tol = 0.35 }) and landed()
	end
	if step.kind == "fall" then
		-- Jatuh panjang di kolom kosong: cukup melangkah keluar tepi, lalu
		-- tunggu sampai mendarat. Tidak ada gerakan balik ke tengah karena
		-- jaraknya jauh dan kolom tujuannya memang kosong.
		local outward = step.shaftX < cx and KeyLeft or KeyRight
		if math.floor(step.shaftX) == cx then
			outward = nil
		end
		if outward then Move.hold(outward) end
		local scale = Move.frameScale()
		local deadline = os.clock() + math.min(4, 1.4 * scale)
		while aliveFn() and os.clock() < deadline do
			local s = Bind.state()
			if not s then break end
			if s.y >= cy + 0.9 or not s.grounded then break end
			task.wait(0.03)
		end
		Move.release()
		deadline = os.clock() + math.min(12, 5 * scale)
		while aliveFn() and os.clock() < deadline do
			local s = Bind.state()
			if not s then return false end
			if s.grounded then
				if landed() then return true end
				return Move.walkTo(step.x + 0.5, { timeout = 2, tol = 0.35 }) and landed()
			end
			task.wait(0.04)
		end
		return false
	end
	if step.kind == "drop" then
		-- Turun satu lantai lewat tepi platform. Melangkah keluar sampai
		-- tidak grounded lalu LANGSUNG balik arah: karakter jatuh menempel
		-- sisi platform dan mendarat di lantai berikutnya. Jatuh di sini
		-- sangat cepat, jadi jangan menunggu sampai turun jauh dulu (bisa
		-- melewati beberapa lantai sekaligus).
		local outward = step.shaftX < cx and KeyLeft or KeyRight
		local inward = step.shaftX < cx and KeyRight or KeyLeft
		local scale = Move.frameScale()
		for _ = 1, 2 do
			if not aliveFn() then
				Move.release()
				return false
			end
			Move.hold(outward)
			local deadline = os.clock() + math.min(6, 1.2 * scale)
			local airborne = false
			while aliveFn() and os.clock() < deadline do
				local s = Bind.state()
				if not s then
					break
				end
				if not s.grounded then
					airborne = true
					break
				end
				task.wait(0.005)
			end
			if airborne then
				Move.hold(inward)
				deadline = os.clock() + math.min(6, 1.1 * scale)
				while aliveFn() and os.clock() < deadline do
					local s = Bind.state()
					if not s then
						break
					end
					if s.grounded then
						Move.release()
						local ay = math.floor(s.y - 0.0001)
						if ay ~= cy then
							-- Mendarat di lantai lain = berhasil. Kadang
							-- mendarat tepat di tepi (x di kolom kiri), jadi
							-- rapikan posisi ke tengah tile tujuan.
							if ay == step.y then
								Move.walkTo(step.x + 0.5, { timeout = 2, tol = 0.35, recover = false })
							end
							return true
						end
						break
					end
					task.wait(0.01)
				end
			end
			Move.release()
			task.wait(0.12)
		end
		return false
	end
	if step.kind == "dropShaft" then
		local outward = step.shaftX < cx and KeyLeft or KeyRight
		Move.hold(outward)
		local deadline = os.clock() + math.min(8, 2.5 * Move.frameScale())
		while aliveFn() and os.clock() < deadline do
			local s = Bind.state()
			if not s then break end
			if landed() then
				Move.release()
				return true
			end
			task.wait(0.02)
		end
		Move.release()
		return landed()
	end
	if step.kind == "ledgeJump" then
		if not Move.walkTo(cx + 0.5, {timeout = 3, tol = 0.1, recover = false, alive = aliveFn}) then return false end
		Move.release()
		if not aliveFn() or not Move.jump() then return false end
		local deadline = os.clock() + 2
		local airborne, cleared, airUsed = false, false, false
		while aliveFn() and os.clock() < deadline do
			local s = Bind.state()
			if not s then break end
			if not s.grounded then airborne = true end
			if airborne and s.y <= step.y + 0.995 then cleared = true; break end
			if airborne and not s.grounded and not airUsed and (s.vy or -20)>=-4 then
				airUsed=true;Move.airJump()
			end
			if airborne and s.grounded then break end
			task.wait(0.01)
		end
		if not cleared then Move.release(); return false end
		local key = step.x > cx and KeyRight or KeyLeft
		Move.hold(key)
		deadline = os.clock() + 2
		while aliveFn() and os.clock() < deadline do
			local s = Bind.state()
			if not s then break end
			if math.abs(s.x - (step.x + 0.5)) < 0.15 then Move.release() end
			if s.grounded then
				Move.release()
				return landed()
			end
			task.wait(0.01)
		end
		Move.release()
		return false
	end
	if step.kind == "edgeJump" then
		local outward = step.shaftX < cx and KeyLeft or KeyRight
		local inward = step.shaftX < cx and KeyRight or KeyLeft
		-- Lompat sebelum pusat pemain melewati tepi pijakan. Pada poros
		-- bertingkat, menunggu sampai x=0.76 sering membuat grounded hilang
		-- sebelum Space terkirim (terutama pada lompatan kedua).
		local takeoffX = step.shaftX < cx and step.shaftX + 0.92 or step.shaftX + 0.08
		local brakeX = step.shaftX < cx and step.shaftX + 0.85 or step.shaftX + 0.15
		local readyAt = (Move.lastJumpAt or 0) + 0.7
		if os.clock() < readyAt then
			task.wait(readyAt - os.clock() + 0.05)
		end
		if not aliveFn() then return false end
		Move.hold(outward)
		local scale = Move.frameScale()
		local deadline = os.clock() + math.min(5, 1.5 * scale)
		local ready = false
		while aliveFn() and os.clock() < deadline do
			local s = Bind.state()
			if not s or not s.grounded then
				Move.release()
				return false
			end
			if (step.shaftX < cx and s.x <= takeoffX)
					or (step.shaftX > cx and s.x >= takeoffX) then
				ready = true
				break
			end
			task.wait(0.01)
		end
		if not ready or not aliveFn() then
			Move.release()
			return false
		end
		if not Move.jump() then
			Move.release()
			return false
		end
		Move.hold(inward)
		deadline = os.clock() + math.min(5, 1.2 * scale)
		local braking = false
		while aliveFn() and os.clock() < deadline do
			local s = Bind.state()
			if not s then break end
			if not braking and ((step.shaftX < cx and s.x >= brakeX)
				or (step.shaftX > cx and s.x <= brakeX)) then
				Move.release()
				braking = true
			end
			if s.grounded then
				Move.release()
				if math.floor(s.y - 0.0001) == step.y then
					return Move.walkTo(step.x + 0.5, { timeout = 2, tol = 0.35 }) and landed()
				end
				return false
			end
			task.wait(0.02)
		end
		Move.release()
		return false
	end
	if step.kind == "jump" then
		local W = Bind.getW()
		-- Platform satu arah (id 102) tepat di atas kepala = tangga antar
		-- lantai. Cukup berdiri di kolomnya lalu lompat lurus menembus
		-- platform; tidak perlu geser kiri/kanan dulu seperti lompat tepi.
		local platformAbove = false
		if W and W.fg and step.x == cx then
			for dy = 1, 3 do
				local row = W.fg[cy - dy]
				if not row then
					break
				end
				if Bind.isPlatformId(row[cx]) then
					platformAbove = true
					break
				end
				if Bind.solid(cx, cy - dy) then
					break
				end
			end
		end
		-- Platform tepi harus dilompati dekat sisi poros, karena dinding
		-- lantai atas tepat di sampingnya menahan tubuh bila terlalu tengah.
		local center = cx + 0.5
		if not platformAbove and W and W.fg and W.fg[cy + 1] and Bind.isPlatformId(W.fg[cy + 1][cx]) then
			if Bind.solid(cx + 1, cy - 1) then
				center = cx + 0.12
			elseif Bind.solid(cx - 1, cy - 1) then
				center = cx + 0.88
			end
		end
		-- Lompat tegak lewat platform hanya berhasil kalau SELURUH badan ada
		-- di kolom platform. Kalau badan masih menyentuh kolom sebelah, kepala
		-- membentur lantai/dirt di atas kolom itu dan lompatan tidak jadi.
		local tol = platformAbove and 0.10 or 0.12

		local function inColumn(s)
			if not s then
				return false
			end
			if platformAbove and math.floor(s.x) ~= step.x then
				return false
			end
			return math.abs(s.x - center) <= tol
		end

		-- Koreksi halus: pulsa arah sangat pendek sampai pusat badan tepat di
		-- tengah tile platform. Dipakai setelah walkTo maupun saat walkTo
		-- berhenti terlalu jauh dari tengah.
		local function fineAlign()
			local s = Bind.state()
			if not s or not s.grounded then
				return nil
			end
			for _ = 1, 16 do
				if inColumn(s) then
					Move.release()
					return s
				end
				local dx = center - s.x
				local key = dx > 0 and KeyRight or KeyLeft
				Move.hold(key)
				local untilT = os.clock() + math.clamp(math.abs(dx) / 6, 0.02, 0.10)
				while os.clock() < untilT do
					local n = Bind.state()
					if not n then
						break
					end
					if inColumn(n) then
						break
					end
					s = n
					task.wait(0.008)
				end
				Move.release()
				s = Bind.state()
				if not s or not s.grounded then
					return nil
				end
				task.wait(0.02)
			end
			return inColumn(s) and s or nil
		end

		local function align()
			local s = Bind.state()
			if not s or not s.grounded then
				return nil
			end
			if not inColumn(s) then
				-- walkTo menangani overshoot key-up jauh lebih baik daripada
				-- menekan kiri/kanan bergantian di sini.
				Move.walkTo(center, {
					timeout = platformAbove and 1.8 or 1.0,
					tol = tol * 0.5,
					recover = false,
				})
				s = Bind.state()
				if not inColumn(s) then
					s = fineAlign()
				end
			end
			Move.release()
			if not inColumn(s) then
				return nil
			end
			return s
		end

		for attempt = 1, 2 do
			if not aliveFn() then
				return false
			end
			local ready = align()
			if not ready then
				Move.release()
				return false
			end
			-- Cooldown lompat dipatuhi sebelum menekan tombol.
			local waitFor = (Move.lastJumpAt or 0) + 0.72 - os.clock()
			if waitFor > 0 then
				task.wait(waitFor)
			end
			if not aliveFn() then
				return false
			end
			if not platformAbove and step.x ~= cx then
				Move.hold(step.x > cx and KeyRight or KeyLeft)
				task.wait(rnd(0.03, 0.08))
			end
			local tookOff = Move.jump()
			Move.release()
			if not tookOff then
				local now = Bind.state()
				if not now or not now.grounded then
					-- Sudah di udara walau tombol terasa gagal.
					tookOff = true
				elseif attempt == 2 then
					return false
				else
					task.wait(0.12)
				end
			end
			if tookOff then
				local deadline = os.clock() + math.min(5.5, 1.6 * Move.frameScale())
				local settled = false
				local airUsed = false
				while aliveFn() and os.clock() < deadline do
					local s = Bind.state()
					if not s then
						break
					end
					if not airUsed and not s.grounded and s.y > step.y + 0.9 and (s.vy or -20) >= -4 then
						airUsed = true
						Move.airJump()
					end
					if not platformAbove and math.abs(s.x - (step.x + 0.5)) <= 0.30 then
						Move.release()
					end
					if landed() then
						Move.release()
						return true
					end
					if s.grounded and os.clock() - (Move.lastJumpAt or 0) > 0.4 then
						settled = true
						break
					end
					task.wait(0.03)
				end
				Move.release()
				if not settled then
					break
				end
				local after = Bind.state()
				if after and after.grounded then
					local ax = math.floor(after.x)
					local ay = math.floor(after.y - 0.0001)
					if ax ~= cx or ay ~= cy then
						-- Mendarat di tile lain tetap kemajuan (kadang berhenti
						-- satu lantai di bawah sasaran); moveTo menghitung
						-- ulang dari posisi nyata.
						if Path.standable(ax, ay) then
							return true
						end
					end
				end
				-- Mendarat kembali di titik awal: ulangi sekali dari posisi
				-- yang sudah disejajarkan lagi.
			end
		end
		Move.release()
		return false
	end
	return false
end

-- Jalan ke tile (tx, ty). Return true kalau sampai.
function Path.moveTo(tx, ty, aliveFn)
	aliveFn = aliveFn or function()
		return true
	end
	-- Cek backend sekali di awal: VIM yang mati membuat semua langkah
	-- horizontal gagal tanpa perpindahan.
	Move.ensureBackend()
	local goalKey = keyOf(tx, ty)
	local path, idx, expect = nil, 1, nil
	local failedTransitions = 0
	-- Sisa jarak terbaik sejauh ini. Selama bot makin dekat ke tile tujuan
	-- (mis. naik satu lantai), kegagalan langkah sebelumnya tidak dihitung
	-- sebagai jalan buntu. Tanpa ini, panjatan 4-5 lantai selalu dianggap
	-- "tidak bisa menjangkau" hanya karena satu lompatan meleset.
	local bestRemain = math.huge
	local recovered = false
	local clearedEdges = false
	local staleState = 0
	local startGen = Move.gen
	local deadline = os.clock() + 120
	-- Tile terakhir tempat karakter benar-benar berdiri. Kalau tile ini tidak
	-- berubah selama beberapa detik, langkah-langkah berikutnya hanya
	-- mengulang hal yang sama: dulu bot diam belasan detik (status tetap
	-- "jalan ke pohon") sampai deadline 120 dtk habis. Pemanggil lebih cepat
	-- tahu dan bisa memilih target lain.
	local stillX, stillY, stillSince = nil, nil, os.clock()
	local STILL_LIMIT = 6
	for _ = 1, 400 do
		-- Tombol Stop atau reload hub harus langsung menghentikan pencarian,
		-- bukan menyisakan loop pathfinding yang membuat client berat.
		if not aliveFn() or Move.gen ~= startGen or os.clock() > deadline then
			Move.release()
			return false, "alive"
		end
		local s = Bind.state()
		if not s then
			-- State sesaat hilang (respawn/streaming) bukan berarti tile tujuan
			-- mustahil. Tunggu sebentar, jangan langsung menyerah.
			staleState += 1
			Move.release()
			if staleState > 15 then
				return false, "nostate"
			end
			task.wait(0.2)
			continue
		end
		local cx, cy = math.floor(s.x), math.floor(s.y - 0.0001)
		if cx ~= stillX or cy ~= stillY then
			stillX, stillY, stillSince = cx, cy, os.clock()
		elseif os.clock() - stillSince > STILL_LIMIT then
			Move.release()
			Path.record({
				from = string.format("%d,%d", cx, cy),
				to = string.format("%d,%d", tx, ty),
				kind = "stuck",
				ok = false,
				why = "stuck",
			})
			log(string.format("path: macet %.0f dtk di %d,%d (tujuan %d,%d); pindah target",
				os.clock() - stillSince, cx, cy, tx, ty))
			return false, "stuck"
		end
		local remain = math.abs(tx - cx) + math.abs(ty - cy)
		if remain < bestRemain then
			bestRemain = remain
			failedTransitions = 0
		end
		if cx == tx and cy == ty and s.grounded then
			Move.release()
			return true
		end
		if path and expect and (cx ~= expect.x or cy ~= expect.y) then
			-- Jangan langsung buang jalur hanya karena posisi belum sama dengan
			-- tile yang diharapkan (state game sering terlambat 1-2 frame).
			-- Kalau tile sekarang masih ada di jalur yang sama, lanjutkan dari
			-- situ; hitung ulang penuh hanya kalau benar-benar melenceng.
			local resync
			for j = idx, math.min(#path, idx + 8) do
				if path[j].x == cx and path[j].y == cy then
					resync = j
					break
				end
			end
			if resync then
				idx = resync + 1
			else
				path = nil
			end
			expect = nil
		end
		if not path then
			local dist, parent = Path.explore(cx, cy, 6000)
			if not dist or dist[goalKey] == nil then
				Move.release()
				-- Edge yang sempat diblokir (mis. lompatan meleset sekali) bisa
				-- menyembunyikan satu-satunya jalur ke tujuan. Bersihkan sekali
				-- lalu hitung ulang sebelum menyatakan tujuan mustahil.
				if not clearedEdges and next(Path.blockedEdges) ~= nil then
					clearedEdges = true
					Path.clearEdges()
					task.wait(0.1)
					continue
				end
				-- Dari pojok/tepi world pathfinder sering tidak menemukan
				-- jalan sama sekali. Geser dulu, lalu hitung ulang sekali.
				if not recovered and Move.edgeStuck() and Move.recover() then
					recovered = true
					task.wait(0.2)
					continue
				end
				return false, "noroute"
			end
			path = Path.reconstruct(parent, keyOf(cx, cy), goalKey)
			idx = 1
		end
		local step = path[idx]
		if not step then
			Move.release()
			return true
		end
		local firstStep = step
		local stepCount = 1
		if step.kind == "walk" then
			local direction = step.x > cx and 1 or -1
			local endX = step.x
			while path[idx + stepCount] do
				local nextStep = path[idx + stepCount]
				if nextStep.kind ~= "walk" or nextStep.y ~= cy
					or nextStep.x ~= endX + direction then
					break
				end
				endX = nextStep.x
				stepCount += 1
			end
			if stepCount > 1 then
				step = path[idx + stepCount - 1]
			end
		end
		if not pathStep(cx, cy, step, aliveFn) then
			Move.release()
			local landed = Bind.state()
			local moved = landed and landed.grounded
				and not (math.floor(landed.x) == cx and math.floor(landed.y - 0.0001) == cy)
			local traceEntry = {
				from = string.format("%d,%d", cx, cy),
				to = string.format("%d,%d", step.x, step.y),
				kind = tostring(firstStep.kind),
				ok = false,
			}
			Path.record(traceEntry)
			-- Catat transisi pertama yang gagal. Tanpa ini pathfinder akan
			-- menawarkan jalur yang sama lagi pada percobaan berikutnya.
			-- Kalau karakter tetap pindah tile, jangan blokir: lompat yang
			-- menembus platform sering berhenti satu lantai lebih rendah dan
			-- jalur baru dari posisi itu masih valid.
			if not moved then
				if firstStep.kind == "walk" then
					-- Langkah walk juga bisa mentok: drop/blok di tengah lorong
					-- atau tekanan tombol yang tidak sampai. Dulu edge walk tidak
					-- pernah diblokir, jadi explore menawarkan rute jalan yang
					-- sama berulang-ulang dan bot terlihat diam belasan detik
					-- (trace: 20 percobaan "x,26 -> 98,26 walk" beruntun).
					-- Blokir hanya satu tile ke arah gerak, bukan seluruh jalur
					-- gabungan, dan sebentar saja supaya hambatan sementara
					-- (drop yang nanti dijemput) tidak menutup jalur permanen.
					local dir = step.x >= cx and 1 or -1
					Path.blockEdge(cx, cy, cx + dir, cy, 8)
				else
					Path.blockEdge(cx, cy, firstStep.x, firstStep.y, 10)
				end
			end
			-- Masih di udara / kehilangan pijakan: path dari posisi ini tidak
			-- berarti apa-apa, biar pemanggil yang ulang.
			if not landed or not landed.grounded then
				traceEntry.why = "airborne"
				return false, "airborne"
			end
			failedTransitions = moved and 0 or (failedTransitions + 1)
			-- Satu transisi gagal (mis. lompatan tidak jadi, kepentok drop)
			-- belum berarti jalurnya buntu. Beri kesempatan lebih banyak.
			if failedTransitions >= 5 then
				traceEntry.why = "transition"
				return false, "transition"
			end
			path, expect = nil, nil
			task.wait(moved and 0.3 or 0.2)
		else
			expect = { x = step.x, y = step.y }
			idx += stepCount
		end
	end
	Move.release()
	return false, "timeout"
end

-- Auto Clear memakai state Farm agar Stop, Penjaga World, dan reload saling mengikuti.
local Clear = { cleared = 0 }

function Clear.layer(W, x, y)
	local fg = W.fg and W.fg[y] and W.fg[y][x] or 0
	if fg ~= 0 then
		return not Dig.isProtected(fg, x, y) and "fg" or nil
	end
	local bg = W.bg and W.bg[y] and W.bg[y][x] or 0
	return bg ~= 0 and not Dig.isProtected(bg, x, y) and "bg" or nil
end

function Clear.target(W, state, blocked, canAct, layerAt)
	layerAt = layerAt or Clear.layer
	local distances = Path.explore(math.floor(state.x), math.floor(state.y - 0.0001), 6000)
	local best, remaining, retryAt = nil, 0, nil
	local now = os.clock()
	local width, height = tonumber(W.w) or 100, tonumber(W.h) or 60
	for y = 0, height - 1 do
		for x = 0, width - 1 do
			if layerAt(W, x, y) then
				remaining += 1
				if distances and (not best or y <= best.y) then
					for standY = math.max(0, y - 2), math.min(height - 2, y + 2) do
						for standX = math.max(0, x - 2), math.min(width - 1, x + 2) do
							local cost = distances[keyOf(standX, standY)]
							local dx, dy = x - standX, y - standY
							if cost ~= nil and dx * dx + dy * dy <= 2.5 * 2.5 and Path.standable(standX, standY) then
								local untilAt = blocked[keyOf(x, y)] or 0
								if untilAt > now then
									retryAt = math.min(retryAt or untilAt, untilAt)
								elseif not best or y < best.y or cost < best.cost then
									best = { x = x, y = y, standX = standX, standY = standY, cost = cost }
								end
							end
						end
					end
				end
			end
		end
		if y % 8 == 0 then
			task.wait()
			if not canAct() then return nil, remaining end
		end
	end
	return best, remaining, retryAt
end

function Clear.work(W, target, canAct, layerAt)
	layerAt = layerAt or Clear.layer
	for _ = 1, 24 do
		if not canAct() then return false, "stopped" end
		if not layerAt(W, target.x, target.y) then return true end
		local state = Bind.state()
		if not state or not state.grounded then return false, "position" end
		local dx = target.x + 0.5 - state.x
		local dy = target.y + 0.5 - (state.y - 0.5)
		if dx * dx + dy * dy > 2.5 * 2.5 then return false, "position" end
		local fg = W.fg[target.y] and W.fg[target.y][target.x] or 0
		local bg = W.bg and W.bg[target.y] and W.bg[target.y][target.x] or 0
		local def = fg ~= 0 and selectedItemDefinition(fg)
		local isTree = def and def.kind == "seed" or false
		if isTree and Bind.inv and Bind.inv.selected ~= 18 and Bind.inv.select then
			pcall(Bind.inv.select, Bind.inv, 18)
		end
		if not Dig.punch(target.x, target.y, isTree, true, true, true, canAct) then
			return false, "hit"
		end
		task.wait(math.max(0.03, Farm.digDelay * 0.35))
		if not canAct() then return false, "stopped" end
		local afterFg = W.fg[target.y] and W.fg[target.y][target.x] or 0
		local afterBg = W.bg and W.bg[target.y] and W.bg[target.y][target.x] or 0
		if fg ~= 0 and afterFg == 0 then Clear.cleared += 1 end
		if bg ~= 0 and afterBg == 0 then Clear.cleared += 1 end
	end
	return layerAt(W, target.x, target.y) == nil, "hit"
end

local function startClearWorld()
	if Hub.clone and (Hub.clone.running or Hub.clone.scanning or Hub.clone.pending) then return false, "Matikan Clone World terlebih dahulu." end
	if Hub.materials and Hub.materials.running then return false, "Matikan Auto Bahan Toko terlebih dahulu." end
	if Hub.malady and Hub.malady.running then return false, "Tunggu pencarian malady aman selesai." end
	if Hub.ssp and Hub.ssp.running then return false, "Matikan Auto Open SSP terlebih dahulu." end
	if Hub.surgery and Hub.surgery.running then return false, "Matikan Auto Surgery terlebih dahulu." end
	if Farm.running then return Farm.clearWorld, "Matikan Auto Dirt Farm terlebih dahulu." end
	if PNB.running or Factory.running then
		return false, "Matikan PNB atau Auto Harvest/Plant terlebih dahulu."
	end
	if not Bind.resolve(true) or not Bind.W or not Bind.CT or not Bind.hit then
		return false, "Binding game belum lengkap."
	end
	local state = Bind.state()
	if not state or not state.active or not state.grounded or state.dead or worldPickerVisible() then
		return false, "Karakter harus siap dan berdiri di dalam world."
	end
	local W, worldName, grid = Bind.W, Bind.W.name, Bind.W.fg
	Farm.running, Farm.clearWorld = true, true
	Farm.gen += 1
	local gen = Farm.gen
	Clear.cleared = 0
	Path.clearEdges()
	setStatus("Auto Clear: mulai membersihkan foreground dan background")
	task.spawn(function()
		local function canAct()
			return not Hub.dead and Farm.running and Farm.gen == gen and Bind.W == W
				and W.name == worldName and W.fg == grid and not worldPickerVisible()
		end
		local ok, err = pcall(function()
			local blocked, failures = {}, {}
			local lastGroundAt = os.clock()
			local retriedRoutes = false
			while canAct() do
				local current = Bind.state()
				if not current or current.dead or not current.grounded then
					Move.release()
					if os.clock() - lastGroundAt > 15 then
						Farm.stop("Auto Clear berhenti: karakter belum siap atau belum mendarat")
						return
					end
					task.wait(0.2)
					continue
				end
				lastGroundAt = os.clock()
				local target, remaining, retryAt = Clear.target(W, current, blocked, canAct)
				if not canAct() then return end
				if remaining == 0 then
					Farm.stop(string.format("Auto Clear selesai: %d layer dibersihkan; tile terlindungi dipertahankan", Clear.cleared))
					return
				end
				if not target then
					if retryAt then
						Move.release()
						setStatus(string.format("Auto Clear: mencoba ulang jalur | sisa %d tile", remaining))
						task.wait(math.min(1, math.max(0.05, retryAt - os.clock())))
					elseif not retriedRoutes then
						Path.clearEdges()
						retriedRoutes = true
						task.wait(0.2)
					else
						Farm.stop(string.format("Auto Clear berhenti: %d tile tersisa tidak terjangkau dari posisi ini", remaining))
						return
					end
					continue
				end
				setStatus(string.format("Auto Clear: %d layer bersih | sisa %d tile | X=%d Y=%d",
					Clear.cleared, remaining, target.x, target.y))
				local reached, why = Path.moveTo(target.standX, target.standY, canAct)
				if not canAct() then return end
				Move.release()
				local worked = false
				if reached then worked, why = Clear.work(W, target, canAct) end
				if not canAct() then return end
				local key = keyOf(target.x, target.y)
				if worked then
					failures[key], blocked[key] = nil, nil
					retriedRoutes = false
				elseif why ~= "position" and why ~= "airborne" then
					failures[key] = (failures[key] or 0) + 1
					if failures[key] >= 2 then
						Farm.stop(string.format("Auto Clear berhenti: tile X=%d Y=%d terhalang atau tidak bisa dihancurkan",
							target.x, target.y))
						return
					end
					blocked[key] = os.clock() + 3
				end
				task.wait(0.05)
			end
		end)
		if Farm.running and Farm.gen == gen then
			if not ok then log("Auto Clear error: " .. tostring(err)) end
			Farm.stop(ok and "Auto Clear berhenti: world berubah" or "Auto Clear berhenti: terjadi error (lihat console)")
		end
	end)
	return true
end

-- Jemput drop hasil PNB. Game mengambil drop saat pemain berdiri di tile drop,
-- bukan berdasarkan jarak, jadi kalau pecahan blok non-solid jatuh ke baris
-- lain (lantai bertingkat) pemain harus didatangkan ke tile drop itu lalu
-- kembali ke tile kerja. Hanya drop item yang sama di sekitar tile kerja yang
-- diambil supaya tidak mengganggu drop lain.
dropSweepTile = function(W, x, y, itemId, alive)
	if type(W.dropList) ~= "function" then
		return false
	end
	local ok, list = pcall(W.dropList)
	if not ok or type(list) ~= "table" then
		return false
	end
	syncDropMemory(W, list)
	local best
	for _, drop in ipairs(list) do
		if type(drop) == "table" and drop.id == itemId
			and type(drop.x) == "number" and type(drop.y) == "number" and not dropIgnored(W, drop) then
			local row = math.floor(drop.y)
			local dx = math.abs(drop.x - (x + 0.5))
			local dyRow = math.abs(row - y)
			if dx <= 1.7 and dyRow <= 3 and (not best or dyRow < best.dyRow) then
				best = { x = math.floor(drop.x), y = row, dyRow = dyRow }
			end
		end
	end
	if not best then
		return false
	end
	local now = Bind.state()
	if now and math.floor(now.x) == best.x and math.floor(now.y - 0.0001) == best.y then
		return true
	end
	if not Path.moveTo(best.x, best.y, alive) then
		return false
	end
	task.wait(0.2)
	if best.x ~= x or best.y ~= y then
		Path.moveTo(x, y, alive)
		task.wait(0.1)
	end
	return true
end

-- Data pohon (upvalue spliceAt) dipakai untuk cek matang dan sisa waktu.
local function factoryEnsureTreeMap(W)
	local context = Bind.context
	if context and context.world == W and type(context.trees) == "table" then
		Factory.treeMap, Factory.treeMapWorld = context.trees, W
		return Factory.treeMap
	end
	if Factory.treeMapWorld ~= W then
		Factory.treeMap = nil
		Factory.treeMapWorld = W
	end
	if Factory.treeMap then
		return Factory.treeMap
	end
	-- findFnByWorld itu getgc scan; jangan diulang tiap tile kalau gagal.
	if Factory.treeMapMissAt and os.clock() - Factory.treeMapMissAt < 5 then
		return nil
	end
	-- treeLook menyimpan sprite pohon yang dekat kamera saja. Data semua
	-- pohon ada di upvalue spliceAt; setiap entri punya waktu tanam p.
	local fn = findFnByWorld("spliceAt", W)
	local ok, upvalues = false, nil
	if fn then
		ok, upvalues = pcall(debug.getupvalues, fn)
	end
	if ok and type(upvalues) == "table" then
		for _, candidate in ipairs(upvalues) do
			if type(candidate) == "table" then
				local _, sample = next(candidate)
				if type(sample) == "table" and type(sample.p) == "number" then
					Factory.treeMap = candidate
					break
				end
			end
		end
	end
	if not Factory.treeMap then
		Factory.treeMapMissAt = os.clock()
	end
	return Factory.treeMap
end

local function factoryTreeRipe(W, x, y, seedId, grow)
	if tileId(x, y) ~= seedId then
		return false
	end
	local treeMap = factoryEnsureTreeMap(W)
	local tree = treeMap and treeMap[y * W.w + x]
	return type(tree) == "table" and type(tree.p) == "number"
		and tree.p + (grow or Factory.seedGrow or 0) <= workspace:GetServerTimeNow()
end

-- Jumlah pohon yang masih tumbuh dan sisa waktu pohon terdekat. Status "diam"
-- tanpa angka membuat pemain mengira bot hang, padahal cuma menunggu matang.
local function factoryGrowInfo(W, seedId)
	local treeMap = factoryEnsureTreeMap(W)
	local w = tonumber(W.w) or 100
	local rows = W.fg
	if not treeMap or not rows then
		return 0, nil
	end
	local now = workspace:GetServerTimeNow()
	local grow = Factory.seedGrow or 0
	local count, soonest = 0, nil
	for key, tree in pairs(treeMap) do
		if type(tree) == "table" and type(tree.p) == "number" then
			local y = math.floor(key / w)
			local x = key - y * w
			if rows[y] and rows[y][x] == seedId then
				local left = tree.p + grow - now
				if left > 0 then
					count += 1
					if not soonest or left < soonest then
						soonest = left
					end
				end
			end
		end
	end
	return count, soonest
end

local function factoryDuration(sec)
	sec = math.max(0, math.floor(tonumber(sec) or 0))
	if sec >= 3600 then
		return string.format("%dj %02dm", math.floor(sec / 3600), math.floor((sec % 3600) / 60))
	elseif sec >= 60 then
		return string.format("%dm %02ds", math.floor(sec / 60), sec % 60)
	end
	return string.format("%ds", sec)
end

-- Contoh: "866 pohon tumbuh, terdekat ~17j 33m".
local function factoryGrowDesc(W, seedId)
	local count, soonest = factoryGrowInfo(W, seedId)
	if count <= 0 then
		return "tidak ada pohon seed ini di world"
	end
	local eta = soonest and ("terdekat ~" .. factoryDuration(soonest)) or "waktu matang tidak terbaca"
	return string.format("%d pohon tumbuh, %s", count, eta)
end

local function factoryHasRipeTree(W, seedId)
	for y = 0, (tonumber(W.h) or 60) - 1 do
		local row = W.fg and W.fg[y]
		if row then
			for x = 0, (tonumber(W.w) or 100) - 1 do
				if row[x] == seedId and factoryTreeRipe(W, x, y, seedId) then
					return true
				end
			end
		end
	end
	return false
end

local function factoryTarget(W, state, seedId, blocked, onlyKind)
	local cy = math.floor(state.y - 0.0001)
	local sx = math.floor(state.x)
	-- Mayoritas target berikutnya hanya satu langkah di baris yang sama.
	-- Hitung koridor jalan kaki dulu; Dijkstra seluruh world hanya diperlukan
	-- saat koridor ini habis atau tujuan berada di lantai lain.
	local dist = {}
	-- Grounded membuktikan tile pemain sendiri bisa dipakai untuk memukul
	-- tree di sampingnya, meski solidAt sesaat berbeda dari posisi aktual.
	if state.grounded then dist[keyOf(sx, cy)] = 0 end
	if Path.standable(sx, cy) then
		dist[keyOf(sx, cy)] = 0
		for _, dir in ipairs({ -1, 1 }) do
			for step = 1, (tonumber(W.w) or 100) do
				local x = sx + dir * step
				if not Path.standable(x, cy) or edgeBlocked(x - dir, cy, x, cy) then break end
				dist[keyOf(x, cy)] = step
			end
		end
	end
	local explored = false
	local function closest(kind, floorMode, allowSelf)
		local best, bestDistance
		for y = 0, (tonumber(W.h) or 60) - 2 do
			local inFloor = floorMode == nil
				or (floorMode == "same" and y == cy)
				or (floorMode == "below" and y > cy)
				or (floorMode == "above" and y < cy)
			local rowBlocked = kind == "plant" and blocked[kind .. ":row:" .. y]
			if inFloor and not (rowBlocked and rowBlocked > os.clock()) then
				local row = W.fg and W.fg[y]
				if row then
					for x = 0, (tonumber(W.w) or 100) - 1 do
						local key = seedId .. ":" .. kind .. ":" .. y .. ":" .. x
						local retryAt = kind == "harvest" and Factory.harvestPathRetryAt
							and Factory.harvestPathRetryAt[key]
						-- Kegagalan rute ke lantai lain tidak boleh mengunci tree
						-- saat pemain sudah ada di barisnya. Coba melalui koridor
						-- yang terukur, maksimal tiap 3 dtk. Gagal pukul tetap tunduk
						-- pada cooldown biasa agar tree basi tidak dipukul terus.
						local retryHere = state.grounded and y == cy and retryAt and retryAt <= os.clock()
						if not blocked[key] or blocked[key] < os.clock() or retryHere then
							-- Kolom paling kanan terlihat kosong di peta, tetapi tubuh
							-- pemain tertahan batas world sebelum bisa menanam di sana.
							local edgeTile = kind == "plant" and x >= (tonumber(W.w) or 100) - 1
							local reserved = Factory.cycle and kind == "plant"
								and Factory.workX == x and Factory.workY == y
							local suitable = not edgeTile and not reserved and (kind == "harvest"
								and row[x] == seedId and factoryTreeRipe(W, x, y, seedId)
								or kind == "plant" and row[x] == 0 and Bind.solid(x, y + 1))
							if suitable then
								-- Panen: berdiri di samping pohon, bukan di tile pohonnya
								-- (Sugar Cane tidak solid, jadi tile pohon terlihat bisa
								-- diinjak dan bot bisa memukul dari dalam pohon).
								local stands = (kind == "harvest" and not allowSelf)
									and { x - 1, x + 1 } or { x, x - 1, x + 1 }
								for _, standX in ipairs(stands) do
									-- Kolom paling kanan tidak bisa dipakai berdiri:
									-- tubuh pemain tertahan batas world. Tepi kiri
									-- masih bisa (pemain berdiri di x=0.3).
									local edgeStand = standX < 0 or standX >= (tonumber(W.w) or 100) - 1
									local standKey = keyOf(standX, y)
									local distance = dist[standKey]
									if not edgeStand and distance and (not bestDistance or distance < bestDistance) then
										best = { kind = kind, x = x, y = y, standX = standX, standY = y }
										bestDistance = distance
									end
								end
							end
						end
					end
				end
			end
		end
		return best
	end
	-- Target di lantai pemain didahulukan. Transisi turun/jatuh lebih bisa
	-- diandalkan daripada lompat naik, jadi lantai bawah dicoba sebelum
	-- lantai atas; lompat naik yang mustahil tidak dipaksakan.
	local function pick(kind)
		local function pass(mode)
			if kind == "harvest" then
				-- Samping dulu; tile pohon sendiri hanya dipakai kalau tidak
				-- ada sisi yang bisa dipijak.
				return closest(kind, mode, false) or closest(kind, mode, true)
			end
			return closest(kind, mode, true)
		end
		local nearby = pass("same")
		if nearby then return nearby end
		if not explored then
			explored = true
			dist = Path.explore(sx, cy, 6000) or {}
		end
		local target = pass("same") or pass("below") or pass("above")
		-- Target dipilih sebelum moveTo dipanggil. Kalau semua rute tertutup
		-- oleh catatan input gagal, recovery di moveTo tidak pernah berjalan.
		-- Coba ulang rute sekali, maksimal tiap 8 detik; cooldown target panen
		-- dan tanam tetap berlaku. Tidak ada gerakan/lompatan spekulatif.
		if not target and Path.blockedEdges and next(Path.blockedEdges) ~= nil
			and os.clock() >= (Path.targetRetryAt or 0) then
			Path.targetRetryAt = os.clock() + 8
			Path.clearEdges()
			dist = Path.explore(sx, cy, 6000) or {}
			target = pass("same") or pass("below") or pass("above")
		end
		return target
	end
	if onlyKind == "harvest" or (not onlyKind and Factory.harvest) then
		local target = pick("harvest")
		if target then
			return target
		end
	end
	if onlyKind == "plant" or (not onlyKind and Factory.plant) then
		local inv = Bind.inv
		local ok, count = false, 0
		if inv then
			ok, count = pcall(inv.count, inv, seedId)
		end
		if ok and (tonumber(count) or 0) > 0 then
			return pick("plant")
		end
	end
	return nil
end

-- Baca kapasitas item hasil panen yang tepat. Nil/error bukan room=0 dan
-- flag gagal takeDrop bukan bukti penuh; data yang belum valid menahan pukul.
local function factoryHarvestCapacity(inv, seedId, blockId)
	local unknown = false
	for _, item in ipairs({ { id = seedId, kind = "seed" }, { id = blockId, kind = "block" } }) do
		if item.id then
			local counted, n = pcall(inv.count, inv, item.id)
			local checked, room = pcall(inv.room, inv, item.id)
			if (counted and type(n) == "number" and n >= 200)
				or (checked and type(room) == "number" and room <= 0) then return item.kind end
			if not counted or type(n) ~= "number" or not checked or type(room) ~= "number" then unknown = true end
		end
	end
	return unknown and "unknown" or nil
end

local function factoryWork(W, inv, target, seedId, gen)
	if target.kind == "harvest" and factoryHarvestCapacity(inv, seedId, Factory.baseId or Factory.pairId) then
		return false, "capacity"
	end
	local startState = Bind.state()
	local checkedFloor = startState and math.floor(startState.y - 0.0001)
	local retargeted = false
	local alive = function()
		if not factoryAlive(gen) or W.name ~= Bind.name then
			return false
		end
		if target.kind == "plant" and Factory.cycle and Factory.clearTree then return false end
		if target.kind == "harvest" then
			local current = Bind.state()
			local floor = current and math.floor(current.y - 0.0001)
			if floor and current.grounded and floor ~= checkedFloor then
				checkedFloor = floor
				-- Saat perjalanan pindah lantai, jangan terus mengejar
				-- target lama di atas jika sekarang ada pohon matang di
				-- lantai ini atau lantai bawah yang lebih dekat.
				local alternative = factoryTarget(W, current, seedId, {}, "harvest")
				if alternative and alternative.y >= floor and alternative.y ~= target.y then
					retargeted = true
					return false
				end
			end
		end
		return true
	end
	-- Jalan ke tile berdiri target. Kalau gagal di tengah jalan (bukan karena
	-- memang tidak ada jalur), pilih ulang target dari posisi sekarang lalu
	-- coba lagi: karakter harus benar-benar sampai tile yang bisa menjangkau
	-- pohon, bukan memukul/menyerah dari lantai atau tile yang salah.
	local function approach(t)
		-- Status yang jujur saat berjalan. Tanpa ini layar tetap menampilkan
		-- "harvest N" dari pohon sebelumnya selama bot menyusuri lantai, jadi
		-- bot terlihat diam tanpa alasan.
		local pre = Bind.state()
		if pre and pre.grounded and standingFloor(pre) == t.y + 1 then
			-- Target sebelah sudah dalam jangkauan aksi: tidak perlu berjalan
			-- ke pusat tile berdiri lain atau menghitung Dijkstra lagi.
			local reach = t.kind == "plant" and 2 or 1
			if math.abs(math.floor(pre.x) - t.x) <= reach then
				Move.release()
				return true
			end
			local fromX = math.floor(pre.x)
			local clear = true
			for px = math.min(fromX, t.standX), math.max(fromX, t.standX) do
				if not Path.standable(px, t.y) then clear = false; break end
				if px < math.max(fromX, t.standX) then
					local fx = t.standX > fromX and px or px + 1
					local tx = t.standX > fromX and px + 1 or px
					if edgeBlocked(fx, t.y, tx, t.y) then clear = false; break end
				end
			end
			if clear then
				local moved = Move.walkTo(t.standX + 0.5, {
					timeout = math.min(20, 2 + math.abs(t.standX - fromX) * 0.35),
					tol = 0.28, quick = true, recover = false, floorY = t.y + 1, alive = alive,
				})
				local pos = Bind.state()
				if moved and pos and pos.grounded and standingFloor(pos) == t.y + 1
					and math.abs(math.floor(pos.x) - t.x) <= reach then return true end
			end
		end
		if pre and (math.abs(pre.x - (t.standX + 0.5)) > 2.5
			or math.floor(pre.y - 0.0001) ~= t.y) then
			setFactoryStatus(string.format("Factory: jalan ke %s X=%d Y=%d",
				t.kind == "harvest" and "pohon" or "tile tanam", t.x, t.y))
		end
		local ok, why = Path.moveTo(t.standX, t.standY, alive)
		if ok then
			local arr = Bind.state()
			if arr and standingFloor(arr) == t.y + 1 then
				return true
			end
			why = "floor"
		end
		if why == "noroute" or why == "alive" or why == "timeout" then
			return false, why
		end
		for _ = 1, 2 do
			if not factoryAlive(gen) then
				return false, "alive"
			end
			local now = Bind.state()
			if not now then
				return false, "nostate"
			end
			local again = factoryTarget(W, now, seedId, {}, t.kind)
			if not again or (again.x == t.x and again.y == t.y) then
				return false, why
			end
			target = again
			task.wait(0.25)
			local ok2, why2 = Path.moveTo(again.standX, again.standY, alive)
			if ok2 then
				local arr = Bind.state()
				if arr and standingFloor(arr) == again.y + 1 then
					return true
				end
				why2 = "floor"
			end
			why = why2 or why
			if why == "noroute" or why == "alive" then
				return false, why
			end
		end
		return false, why
	end
	local reached, why = approach(target)
	if not reached then
		Factory.lastMoveFail = why
		return false, retargeted and "retarget" or "path"
	end
	Factory.lastMoveFail = nil
	local arrived = Bind.state()
	if not factoryAlive(gen) or Factory.seedId ~= seedId or not (Factory[target.kind] or Factory.cycle)
		or not arrived or standingFloor(arrived) ~= target.y + 1 then
		return false, "floor"
	end
	local x, y = target.x, target.y
	if target.kind == "harvest" then
		-- Pukulan hanya sah dari dekat pohon. Kalau posisi pemain tidak
		-- sesuai, jangan memukul dari jauh: laporkan sebagai gagal jalan.
		if math.abs(math.floor(arrived.x) - x) > 1 then
			return false, "far"
		end
		if not factoryTreeRipe(W, x, y, seedId) then
			-- Data pohon bisa basi (pohon sudah dipanen/ditanam ulang).
			-- Buang cache supaya ripe dibaca ulang dari game.
			Factory.treeMap = nil
			return false, "gone"
		end
		local blockId = Factory.baseId or Factory.pairId
		local blockBefore = nil
		if blockId and type(inv.count) == "function" and not DropMemory.inFlight then
			local counted, count = pcall(inv.count, inv, blockId)
			if counted then blockBefore = tonumber(count) end
		end
		local capacityBlocked = false
		local function canHarvest()
			if not alive() then return false end
			if factoryHarvestCapacity(inv, seedId, blockId) then capacityBlocked = true; return false end
			return true
		end
		for hit = 1, 12 do
			if not factoryAlive(gen) or tileId(x, y) ~= seedId then
				break
			end
			if not canHarvest() or not Dig.punch(x, y, true, true, false, nil, canHarvest) then break end
			task.wait(0.02)
		end
		if tileId(x, y) ~= 0 then
			if capacityBlocked then return false, "capacity" end
			return false, "break"
		end
		Factory.harvested += 1
		if Factory.cycle and not Factory.workX and tileId(x, y) == 0
			and Bind.solid(x, y + 1) and (Factory.baseLayer ~= "bg" or bgId(x, y) == 0) then
			local standX = Factory.baseAtSelf and x
				or (Path.standable(x - 1, y) and x - 1)
				or (Path.standable(x + 1, y) and x + 1)
			if standX then
				Factory.workX, Factory.workStandX, Factory.workY = x, standX, y
			end
		end
		if factoryAlive(gen) and Bind.solid(x, y + 1) then
			Move.walkTo(x + 0.5, { timeout = 1.2, tol = 0.28, quick = true,
				floorY = y + 1, recover = false, alive = alive })
		end
		local _, blockedId = collectDropsAtTile(W, inv, x, y, function()
			return factoryAlive(gen) and W.name == Bind.name
		end, true, blockId, blockBefore)
		if blockedId then
			Factory.collectNeedsRoom = true
			Factory.blockedDropId = blockedId
		end
		return true
	end
	if tileId(x, y) ~= 0 or not Bind.solid(x, y + 1) then
		return false, "gone"
	end
	local hasOK, count = pcall(inv.count, inv, seedId)
	if not hasOK or (tonumber(count) or 0) < 1 then
		return false, "seed"
	end
	local batchStart = Factory.planted
	setFactoryStatus(string.format("Factory: plant %d | sisa seed %d", Factory.planted, tonumber(count) or 0), "plant")
	local batchLimit = 24
	local function plantable(px)
		return px >= 0 and px < (tonumber(W.w) or 100) - 1
			and not (Factory.workX == px and Factory.workY == y)
			and tileId(px, y) == 0 and Bind.solid(px, y + 1)
	end
	local function plantTile(px)
		if not alive() or Factory.seedId ~= seedId or Factory.planted - batchStart >= batchLimit then return false end
		local pos = Bind.state()
		if not pos or not pos.grounded or standingFloor(pos) ~= y + 1
			or math.abs(math.floor(pos.x) - px) > 2 then return false end
		local left = select(2, pcall(inv.count, inv, seedId))
		if (tonumber(left) or 0) < 1 then
			return false
		end
		if not plantable(px) then
			return false
		end
		if inv.selected ~= seedId and not pcall(inv.select, inv, seedId) then return false end
		local ok = pcall(Bind.setTile, "fg", px, y, seedId, false, false)
		if not ok or tileId(px, y) ~= seedId then
			return false
		end
		pcall(inv.remove, inv, seedId, 1)
		Factory.planted += 1
		-- Jeda antar-penempatan: server menolak kalau beberapa tile dikirim
		-- dalam frame yang sama (terukur: 0,10 dtk -> 95% diterima/0,67 tile/dtk;
		-- 0,14 dtk -> 100% diterima/1,0 tile/dtk).
		-- Tambahan 20 ms untuk merenggangkan pengiriman aksi.
		task.wait(0.16)
		return true
	end
	if not plantTile(x) then
		return false, "place"
	end
	-- Isi jangkauan +/-2 dari posisi nyata, lalu geser maju di koridor
	-- yang aman. Batch dibatasi supaya loop utama tetap mengecek inventory,
	-- status factory, dan target lantai lain secara berkala.
	local delta = x - math.floor(startState and startState.x or arrived.x)
	local dir = delta < 0 and -1 or (delta > 0 and 1 or (arrived.facing == -1 and -1 or 1))
	for _ = 1, 6 do
		if not alive() or Factory.seedId ~= seedId or Factory.planted - batchStart >= batchLimit then break end
		local pos = Bind.state()
		if not pos or not pos.grounded or standingFloor(pos) ~= y + 1 then break end
		local cx = math.floor(pos.x)
		for offset = -2, 2 do plantTile(cx + dir * offset) end
		local counted, remaining = pcall(inv.count, inv, seedId)
		if not alive() or Factory.planted - batchStart >= batchLimit or not counted
			or (tonumber(remaining) or 0) <= 0 then break end
		local nextX
		for step = 1, 4 do
			local px = cx + dir * step
			if px < 0 or px >= (tonumber(W.w) or 100) - 1
				or not Path.standable(px, y) or edgeBlocked(px - dir, y, px, y) then break end
			if plantable(px) then nextX = px end
		end
		if not nextX then break end
		if not Move.walkTo(nextX + 0.5, { timeout = 3, tol = 0.2, quick = true,
			recover = false, floorY = y + 1, alive = alive }) then break end
	end
	return true
end

local function factoryCount(inv, itemId)
	if not itemId or type(inv.count) ~= "function" then
		return 0
	end
	local ok, count = pcall(inv.count, inv, itemId)
	return ok and (tonumber(count) or 0) or 0
end

-- Inventory client bisa tertinggal dari server (terukur 199 lokal / 200
-- server). Baca snapshot resmi saat mulai dan mendekati penuh, bukan menebak
-- jumlah dari drop yang ditolak. Tidak ada polling per-frame / remote take baru.
function Factory.syncInventory(W, inv, blockId, seedId)
	local now = os.clock()
	local nativeTakes = W.waits and W.waits.took
	if DropMemory.inFlight or (nativeTakes and next(nativeTakes)) then return false, "pending" end
	if now < (Factory.inventorySyncAt or 0) then return false, "cooldown" end
	Factory.inventorySyncAt = now + 10
	local context = Bind.context
	if not context or context.world ~= W or not context.Shared then return false, "unavailable" end
	local before, ids = {}, {}
	for _, item in ipairs({ { id = blockId }, { id = seedId } }) do
		local id = item.id
		if id and not before[id] and type(inv.count) == "function" then
			local ok, count = pcall(inv.count, inv, id)
			if ok and type(count) == "number" then before[id] = count; table.insert(ids, id) end
		end
	end
	local grid, name = W.fg, W.name
	Move.release()
	local ok, data = pcall(function() return require(context.Shared.Net).call("GetInventory") end)
	if not ok or type(data) ~= "table" or type(data.slots) ~= "table" then return false, "response" end
	if Hub.dead or Bind.W ~= W or W.fg ~= grid or W.name ~= name or Bind.inv ~= inv then
		return false, "world"
	end
	nativeTakes = W.waits and W.waits.took
	if DropMemory.inFlight or (nativeTakes and next(nativeTakes)) then return false, "pending" end
	local counts = {}
	for _, slot in pairs(data.slots) do
		if type(slot) ~= "table" or type(slot[1]) ~= "number" or type(slot[2]) ~= "number"
			or slot[2] < 0 or slot[2] % 1 ~= 0 then return false, "response" end
		counts[slot[1]] = (counts[slot[1]] or 0) + slot[2]
	end
	local applied, complete = {}, true
	for _, id in ipairs(ids) do
		local target = counts[id] or 0
		-- Jangan menimpa pickup yang masuk selama menunggu jawaban server.
		local counted, current = pcall(inv.count, inv, id)
		if counted and current == before[id] and target <= 200 then
			local delta = target - current
			if delta > 0 then pcall(inv.add, inv, id, delta)
			elseif delta < 0 then pcall(inv.remove, inv, id, -delta) end
			local verified, corrected = pcall(inv.count, inv, id)
			if verified and corrected == target then
				applied[id] = target
				if delta ~= 0 then
					-- UID yang ditolak karena jumlah lokal salah harus bisa dicoba lagi.
					for uid, record in pairs(DropMemory.records or {}) do
						if record.id == id and record.failures ~= nil then DropMemory.records[uid] = nil end
					end
				end
			else
				complete = false
			end
		else
			complete = false
		end
	end
	if complete and #ids > 0 then DropMemory.inventoryCheck = nil end
	Factory.inventorySync = { at = now, before = before, server = counts, applied = applied }
	Factory.collectNeedsRoom, Factory.blockedDropId = false, nil
	return true
end

-- Dipanggil worker UI yang sudah ada. Hanya membaca counter inventory lokal;
-- tidak meminta data server, scan GC, atau menyentuh layout setiap aksi.
function Factory.currentStatus()
	local mode, inv = Factory.statusMode, Bind.inv
	if not Factory.running or not mode or not inv then return Factory.status end
	local seeds = factoryCount(inv, Factory.seedId)
	if mode == "plant" then
		return string.format("Factory: plant %d | sisa seed %d", Factory.planted, seeds)
	end
	local blocks = factoryCount(inv, Factory.baseId or Factory.pairId)
	if mode == "drain" then
		return string.format("Factory: pecah %d blok | blok sekarang %d/200, seed %d/200; collect aktif",
			Factory.pnbDrainCount, blocks, seeds)
	elseif mode == "pnb" then
		return string.format("Factory: PNB %d | blok %d/200, seed %d/200", Factory.pnb, blocks, seeds)
	elseif mode == "harvest" then
		return string.format("Factory: harvest %d | blok %d/200, seed %d/200", Factory.harvested, blocks, seeds)
	end
	return Factory.status
end

-- Cari tile kosong untuk PNB. Lantai pemain dicoba dulu supaya jalurnya
-- cuma jalan kaki (transisi turun/jatuh tidak selalu mendarat tepat).
local function factoryWorkSpot(W, state, blocked)
	local w = tonumber(W.w) or 100
	local dist = Path.explore(math.floor(state.x), math.floor(state.y - 0.0001), 6000)
	if not dist then return nil end
	local cy = math.floor(state.y - 0.0001)
	local function scan(sameFloor)
		local bestX, bestStandX, bestY, bestDistance
		for y = 0, (tonumber(W.h) or 60) - 2 do
			if not sameFloor or y == cy then
				for x = 0, (tonumber(W.w) or 100) - 2 do
					local blockKey = "pnb:" .. y .. ":" .. x
					local blockedUntil = blocked and blocked[blockKey]
					if (not blockedUntil or blockedUntil < os.clock())
						and (tileId(x, y) == 0 or (Factory.baseLayer == "fg" and tileId(x, y) == Factory.baseId))
						and Bind.solid(x, y + 1)
						and (Factory.baseLayer ~= "bg" or bgId(x, y) == 0 or bgId(x, y) == Factory.baseId) then
						local candidates = Factory.baseAtSelf and { x } or { x - 1, x + 1 }
						for _, standX in ipairs(candidates) do
							local standKey = keyOf(standX, y)
							local distance = dist[standKey]
							-- Tengah kolom terakhir berada di luar batas gerak badan;
							-- platform tepi boleh jadi jalur, bukan station PNB.
							if standX >= 0 and standX < w - 1 and distance and (not bestDistance or distance < bestDistance) then
								bestX, bestStandX, bestY, bestDistance = x, standX, y, distance
							end
						end
					end
				end
			end
		end
		return bestX, bestStandX, bestY
	end
	local x, standX, y = scan(true)
	if x then
		return x, standX, y
	end
	return scan(false)
end

local function factoryPNBOne(W, inv, gen, blocked, skipCollect)
	local baseId = Factory.baseId
	if factoryCount(inv, baseId) < 1 then
		return false, "blocks"
	end
	local s = Bind.state()
	if not s then
		return false, "state"
	end
	-- Station dihitung saat dibutuhkan, bukan sekali di awal, supaya tidak
	-- menunjuk tile di lantai lain yang sudah tidak terjangkau.
	if not Factory.workX or not Factory.workY then
		Factory.workX, Factory.workStandX, Factory.workY = factoryWorkSpot(W, s, blocked)
	end
	local x, standX, y = Factory.workX, Factory.workStandX, Factory.workY
	if not x or not standX or not y then
		return false, "station"
	end
	local function releaseStation()
		Factory.workX, Factory.workStandX, Factory.workY = nil, nil, nil
	end
	local existing = pnbTileId(W, Factory.baseLayer, x, y) == baseId
	if (pnbTileId(W, Factory.baseLayer, x, y) ~= 0 and not existing)
		or (tileId(x, y) ~= 0 and not (existing and Factory.baseLayer == "fg"))
		or not Bind.solid(x, y + 1) then
		releaseStation()
		return false, "occupied"
	end
	local alive = function()
		return factoryAlive(gen) and W.name == Bind.name
	end
	local stationed = s.grounded and standingFloor(s) == y + 1 and math.floor(s.x) == standX
	if not stationed and s.grounded and standingFloor(s) == y + 1
		and math.abs(math.floor(s.x) - standX) <= 2 then
		-- Setelah collect blok solid, posisi hanya bergeser ke tile sebelah.
		-- Cek koridor pendek lalu kembali tanpa menghitung jalur seluruh world.
		local fromX = math.floor(s.x)
		local clear = true
		for px = math.min(fromX, standX), math.max(fromX, standX) do
			if not Path.standable(px, y) then clear = false; break end
			if px < math.max(fromX, standX) then
				local fx = standX > fromX and px or px + 1
				local tx = standX > fromX and px + 1 or px
				if edgeBlocked(fx, y, tx, y) then clear = false; break end
			end
		end
		if clear then
			stationed = Move.walkTo(standX + 0.5, { timeout = 2, tol = 0.2,
				quick = true, recover = false, floorY = y + 1, alive = alive })
		end
	end
	if stationed then Move.release() end
	if not stationed and not Path.moveTo(standX, y, alive) then
		if blocked then
			blocked["pnb:" .. y .. ":" .. x] = os.clock() + 25
		end
		releaseStation()
		return false, "path"
	end
	local arrived = Bind.state()
	if not alive() or not arrived or standingFloor(arrived) ~= y + 1
		or (pnbTileId(W, Factory.baseLayer, x, y) ~= 0 and pnbTileId(W, Factory.baseLayer, x, y) ~= baseId)
		or (tileId(x, y) ~= 0 and not (Factory.baseLayer == "fg" and tileId(x, y) == baseId)) then
		if blocked then
			blocked["pnb:" .. y .. ":" .. x] = os.clock() + 25
		end
		releaseStation()
		return false, "position"
	end
	if Factory.baseAtSelf then
		-- Blok non-solid dipasang di tile tempat berdiri; tengahkan karakter
		-- supaya drop hasil pecahan langsung berada di bawah badan.
		if not centerOnTile(x, 2, alive) then
			-- Karakter tidak bisa tepat di tile ini (tidak grounded / terhalang).
			-- Jangan pukul 30 kali ke tile yang salah; lepas station dan cari
			-- tile lain. Blok yang sudah terpasang dibiarkan supaya tidak
			-- memakan blok lagi di posisi yang sama.
			if blocked then
				blocked["pnb:" .. y .. ":" .. x] = os.clock() + 30
			end
			releaseStation()
			return false, "position"
		end
	end
	pcall(inv.select, inv, baseId)
	existing = pnbTileId(W, Factory.baseLayer, x, y) == baseId
	if not existing then
		local placed = pcall(Bind.setTile, Factory.baseLayer, x, y, baseId, false, false)
		if not placed or pnbTileId(W, Factory.baseLayer, x, y) ~= baseId then
			return false, "place"
		end
		pcall(inv.remove, inv, baseId, 1)
		-- Jangan memperpendek cooldown pukulan terakhir saat memasang blok baru.
		-- Dig.punch menunggu sisa cooldown ini; tidak perlu jeda pasang terpisah.
		W.punchReady = math.max(tonumber(W.punchReady) or 0, os.clock() + 0.15)
	end
	-- Kalau karakter tergeser dari tile blok setelah blok terpasang, pukulan
	-- akan mengenai tile lain dan blok tidak pernah hancur. Berhenti lebih awal
	-- daripada memukul 30 kali tanpa hasil.
	if Factory.baseAtSelf then
		local now = Bind.state()
		if not now or math.abs(now.x - (x + 0.5)) > 0.35 then
			if blocked then
				blocked["pnb:" .. y .. ":" .. x] = os.clock() + 30
			end
			releaseStation()
			return false, "position"
		end
	end
	for hit = 1, 30 do
		if not alive() or pnbTileId(W, Factory.baseLayer, x, y) ~= baseId then
			break
		end
		if not Dig.punch(x, y, false, true, Factory.baseId == 4, Factory.baseLayer == "bg", alive, true) then break end
		task.wait(0.02)
	end
	if pnbTileId(W, Factory.baseLayer, x, y) ~= 0 then
		log(string.format("PNB: blok %s tidak hancur di X=%d Y=%d", tostring(baseId), x, y))
		return false, "break"
	end
	Factory.pnb += 1
	if skipCollect and Factory.baseAtSelf then
		-- Pickup di kaki tetap dilayani tanpa menunggu/menyisir world setiap
		-- pukulan. Native tetap bebas mengambil drop lama dan spawn terlambat.
		collectDropsNearby(W, inv, Bind.state(), 0.9)
		return true
	end
	if factoryAlive(gen) and not Factory.baseAtSelf and Bind.solid(x, y + 1) then
		Move.walkTo(x + 0.5, { timeout = 3, tol = 0.28,
			quick = true, recover = false, floorY = y + 1, alive = alive })
	end
	local _, blockedId = collectDropsAtTile(W, inv, x, y, alive, true)
	if blockedId then
		Factory.collectNeedsRoom = true
		Factory.blockedDropId = blockedId
	end
	if not skipCollect and alive() and not blockedId and Factory.baseAtSelf and dropSweepTile then
		-- Cek lantai lain setelah kolektor memberi waktu drop untuk muncul.
		-- Tanpa urutan ini, drop terlambat bisa terlewat saat blok terakhir habis.
		if dropSweepTile(W, x, y, baseId, alive) and alive() then
			collectDropsNearby(W, inv, Bind.state(), 1.35)
		end
	end
	return true
end

local function factoryHasTrees(W, seedId)
	for y = 0, (tonumber(W.h) or 60) - 1 do
		local row = W.fg and W.fg[y]
		if row then
			for x = 0, (tonumber(W.w) or 100) - 1 do
				if row[x] == seedId then
					return true
				end
			end
		end
	end
	return false
end

local function factoryRoom(inv, itemId)
	local ok, room = pcall(inv.room, inv, itemId)
	return ok and (tonumber(room) or 0) or 0
end

local function factoryBaseDrops(W, baseId, ignoreFilter)
	if not baseId or type(W.dropList) ~= "function" then return {} end
	local ok, drops = pcall(W.dropList)
	if not ok or type(drops) ~= "table" then return {} end
	syncDropMemory(W, drops)
	local result = {}
	for _, drop in ipairs(drops) do
		if type(drop) == "table" and drop.id == baseId and type(drop.uid) == "number"
			and not drop.display and not drop.pending
			and type(drop.n) == "number" and drop.n > 0
			and type(drop.x) == "number" and type(drop.y) == "number"
			and not dropIgnored(W, drop)
			and (ignoreFilter or not Factory.dropFilter or Factory.dropFilter[drop.uid]) then
			table.insert(result, drop)
		end
	end
	return result
end

-- Sesudah target utama berhasil, ambil beberapa UID lain yang sudah dalam
-- jangkauan tanpa pilih rute/rapikan posisi ulang. Tetap serial, minimal
-- 80 ms antar-request dan dibatasi 12 UID / 1,25 dtk per kunjungan.
local function factoryCollectCluster(W, inv, candidates, firstUID, blocked, gen, pickupId)
	pickupId = pickupId or Factory.baseId
	local added, attempts = 0, 1
	local deadline = os.clock() + 1.25
	local alive = function() return factoryAlive(gen) and W.name == Bind.name end
	for _, drop in ipairs(candidates) do
		if not alive() or DropMemory.inFlight or attempts >= 12 or os.clock() >= deadline
			or factoryRoom(inv, pickupId) <= 0 or factoryCount(inv, Factory.seedId) >= 200 then break end
		local now = os.clock()
		if drop.uid ~= firstUID and drop.n > 0 and not drop.taking and not dropIgnored(W, drop)
			and now >= (tonumber(drop.readyAt) or 0) and now >= (DropMemory.retryAt[drop.uid] or 0)
			and now - (tonumber(drop.refused) or -math.huge) >= 1
			and now >= (blocked["drop:" .. drop.uid] or 0) then
			local pos = Bind.state()
			if pos and pos.grounded and standingFloor(pos) == math.floor(drop.y) + 1
				and dropInReach(drop, pos) then
				-- Collector target utama sudah menunggu 20 ms; 60 ms sisanya
				-- diberikan sebelum request berikutnya, bukan jeda 1 dtk/stack.
				task.wait(0.06)
				pos = Bind.state()
				if not alive() or not pos or not pos.grounded
					or standingFloor(pos) ~= math.floor(drop.y) + 1
					or not dropInReach(drop, pos)
					or factoryCount(inv, Factory.seedId) >= 200 then break end
				local room = factoryRoom(inv, pickupId)
				if room <= 0 then break end
				local ok, taken, status = requestDropTake(W, inv, drop, pos, room, alive)
				attempts += 1
				added += taken
				task.wait(0.02)
				if not ok then
					if status == "pending" then break end
				elseif taken <= 0 then
					blocked["drop:" .. drop.uid] = os.clock() + 0.5
				end
			end
		end
	end
	return added
end

local function factoryCollectDrop(W, inv, state, blocked, gen, itemId)
	local pickupId = itemId or Factory.baseId
	local drops = factoryBaseDrops(W, pickupId, itemId ~= nil)
	if #drops == 0 then
		-- Selesai (atau filter drop lama sudah habis): buka lagi semua drop.
		if not itemId then Factory.dropFilter = nil end
		return "done", 0
	end
	local room = factoryRoom(inv, pickupId)
	if room <= 0 then return "room", #drops end
	if DropMemory.inFlight then return "pending", #drops end
	local ready, now = {}, os.clock()
	for _, drop in ipairs(drops) do
		local recentlyRefused = now - (tonumber(drop.refused) or -math.huge) < 1
		if recentlyRefused then DropMemory.noteRefusal(drop, state, room) end
		if not drop.taking and now >= (tonumber(drop.readyAt) or 0)
			and now >= (DropMemory.retryAt[drop.uid] or 0)
			and not recentlyRefused then
			table.insert(ready, drop)
		end
	end
	if #ready == 0 then return "cooldown", #drops end
	drops = ready
	local best, bestCost, eligible = nil, nil, false
	local sx, sy = math.floor(state.x), math.floor(state.y - 0.0001)
	-- Tumpukan di kaki tidak perlu Dijkstra atau gerak ke tengah tile lagi.
	if state.grounded then
		for _, drop in ipairs(drops) do
			if standingFloor(state) == math.floor(drop.y) + 1
				and dropInReach(drop, state)
				and now >= (blocked["drop:" .. drop.uid] or 0) then
				best = { drop = drop, x = sx, y = sy, nearby = true }
				break
			end
		end
	end
	local function choose(dist, corridor)
		for _, drop in ipairs(drops) do
			eligible = true
			local y = math.floor(drop.y)
			local x = math.floor(drop.x)
			for _, standX in ipairs({ x, x - 1, x + 1 }) do
				local cost = dist and dist[keyOf(standX, y)]
				if cost and Path.standable(standX, y)
					and dropInReach(drop, { x = standX + 0.5, y = y + 0.999 })
					and (not blocked["drop:" .. drop.uid] or blocked["drop:" .. drop.uid] < os.clock())
					and (not bestCost or cost < bestCost) then
					best, bestCost = { drop = drop, x = standX, y = y, corridor = corridor }, cost
				end
			end
		end
	end
	if not best then
		-- Koridor di lantai yang sama diperiksa dulu. Perhitungan seluruh
		-- world hanya dipakai jika drop yang tersedia ada di lantai lain.
		local dist = {}
		if state.grounded and Path.standable(sx, sy) then
			dist[keyOf(sx, sy)] = 0
			for _, dir in ipairs({ -1, 1 }) do
				for x = sx + dir, dir < 0 and 0 or (tonumber(W.w) or 100) - 1, dir do
					if not Path.standable(x, sy) or edgeBlocked(x - dir, sy, x, sy) then break end
					dist[keyOf(x, sy)] = math.abs(x - sx)
				end
			end
		end
		choose(dist, true)
		if not best then choose(Path.explore(sx, sy, 6000), false) end
	end
	if not best then
		return eligible and "path" or "room", #drops
	end
	local alive = function() return factoryAlive(gen) and W.name == Bind.name end
	local moved = best.nearby
	if best.nearby then
		Move.release()
	elseif best.corridor then
		moved = Move.walkTo(best.x + 0.5, { timeout = math.min(20, 2 + math.abs(best.x - sx) * 0.35),
			tol = 0.25, quick = true, recover = false, floorY = best.y + 1, alive = alive })
	else
		moved = Path.moveTo(best.x, best.y, alive)
	end
	if not moved then
		-- Dulu drop dikunci 15 dtk setiap gagal. Selama terkunci tidak ada
		-- kandidat lain, jadi fase collect cuma berdiri diam (terukur 9-15
		-- dtk dengan status "mencoba ulang drop blok"). Jeda sekarang naik
		-- bertahap dan drop yang tetap mustahil dilepas setelah 5 percobaan
		-- supaya bot lanjut ke drop/pekerjaan lain.
		Factory.dropPathFails = Factory.dropPathFails or {}
		local uid = best.drop.uid
		local fails = (Factory.dropPathFails[uid] or 0) + 1
		Factory.dropPathFails[uid] = fails
		if fails >= 5 then
			Factory.dropPathFails[uid] = nil
			Factory.ignoredDrops = Factory.ignoredDrops or {}
			Factory.ignoredDrops[uid] = os.clock() + 90
			return "ignored", #drops
		end
		blocked["drop:" .. uid] = os.clock() + math.min(8, 2 + fails * 2)
		return "path", #drops
	end
	Factory.dropPathFails = nil
	local positioned = Bind.state()
	local inReach = positioned and positioned.grounded and standingFloor(positioned) == best.y + 1
		and dropInReach(best.drop, positioned)
	if not inReach then
		local aligned = Move.walkTo(best.drop.x, { timeout = 2, tol = 0.12, quick = true,
			recover = false, floorY = best.y + 1, alive = alive })
		positioned = Bind.state()
		if not aligned or not positioned or not positioned.grounded
			or standingFloor(positioned) ~= best.y + 1 or not dropInReach(best.drop, positioned) then
			blocked["drop:" .. best.drop.uid] = os.clock() + 2
			return "path", #drops
		end
	end
	-- Nilai hasil harus milik target ini; drop lain yang berhasil tidak boleh
	-- menyembunyikan kegagalan target visual yang tetap ada.
	local only = { [best.drop.uid] = true }
	if dropNeedsRoom(best.drop, factoryRoom(inv, pickupId)) then return "room", #drops end
	local capacityRejected = false
	-- Verifikasi dalam satu kunjungan, bukan bolak-balik menghitung rute untuk
	-- UID yang sama. Maksimal 3 panggilan dengan jeda pendek, tidak ada worker baru.
	for attempt = 1, 3 do
		if not alive() then return "take", #drops end
		local current = Bind.state()
		local collected, needsRoom, status = collectDropsNearby(W, inv, current, 0.9, only)
		capacityRejected = capacityRejected or needsRoom == true
		if collected > 0 then
			return "collected", collected + factoryCollectCluster(W, inv, drops, best.drop.uid, blocked, gen, pickupId)
		end
		if dropIgnored(W, best.drop) then return "ignored", #drops end
		if status then return status, #drops end
		if factoryRoom(inv, pickupId) <= 0 then return "room", #drops end
		if not current or not current.grounded or standingFloor(current) ~= best.y + 1
			or not dropInReach(best.drop, current) then break end
		if attempt < 3 then task.wait(0.12) end
	end
	-- ACK nol ketika hanya tersisa 1-2 slot tidak membuktikan drop visual.
	-- Setelah percobaan dekat yang terbatas, kosongkan inventory lewat PNB;
	-- jangan mengabaikan needsRoom lalu bolak-balik ke tumpukan yang sama.
	if capacityRejected then return "room", #drops end
	blocked["drop:" .. best.drop.uid] = os.clock() + 0.5
	return "take", #drops
end

local function factoryHasPlantTile(W)
	for y = 0, (tonumber(W.h) or 60) - 2 do
		local row = W.fg and W.fg[y]
		if row then
			for x = 0, (tonumber(W.w) or 100) - 2 do
				if row[x] == 0 and Bind.solid(x, y + 1)
					and not (Factory.workX == x and Factory.workY == y) then
					return true
				end
			end
		end
	end
	return false
end

local factoryStoreSeeds

-- Seed habis: pakai kolektor/rute yang sama dengan drop blok, tanpa worker
-- baru. Hanya seed pilihan, dan tidak mengambil isi Display Box.
local function factoryRefillSeeds(W, inv, state, blocked, gen)
	local clearingTrees = Factory.cycle and Factory.clearTree
	if factoryCount(inv, Factory.seedId) > 0 then Factory.seedRefilling = false; return false end
	local now = os.clock()
	if now < (Factory.seedRefillAt or 0) then
		return Factory.seedRefilling == true
			or (clearingTrees and #factoryBaseDrops(W, Factory.seedId, true) > 0)
	end
	Factory.seedRefillAt = now + 3
	Factory.seedRefilling = false
	-- Jangan jemput kembali seed yang baru disimpan ketika seluruh farm penuh.
	if not clearingTrees and not factoryHasPlantTile(W) then return false end
	local result, amount = factoryCollectDrop(W, inv, state, blocked, gen, Factory.seedId)
	if result == "done" or result == "room" then return false end
	Factory.seedRefilling = true
	Factory.seedRefillAt = os.clock() + (result == "path" and 2 or 0.2)
	local nextAction = clearingTrees and "simpan ke Display Box" or "tanam"
	setFactoryStatus(result == "collected"
		and string.format("Factory: mengambil seed pilihan +%d; lanjut %s", amount, nextAction)
		or (result == "path" and "Factory: mencari jalur ke seed pilihan di world"
		or ("Factory: menunggu pickup seed pilihan; lanjut " .. nextAction .. " setelah masuk")))
	return true
end

-- Kosongkan seluruh blok sebelum fase tanam.
local PNB_DRAIN_BATCH = 8

-- Habiskan inventory beserta semua blok yang berhasil dikumpulkan kembali.
-- Tetap di fase PNB sampai stok aktual habis; tidak berganti ke fase collect
-- setiap stok berkurang satu. Pickup bawaan game tidak diubah/diblokir.
local function beginPNB(W, blocks, drain)
	Factory.phase = "pnb"
	Factory.pnbLowWater = 0
	Factory.pnbDraining = drain ~= false
	Factory.pnbDrainCount = 0
	Factory.pnbOldDrops = nil
	Factory.dropFilter = nil
	Factory.collectNeedsRoom = false
	if Factory.pnbDraining then
		local old, need = {}, 0
		if Factory.baseId then
			for _, d in ipairs(factoryBaseDrops(W, Factory.baseId)) do
				old[d.uid] = true
				need += math.max(1, math.floor(tonumber(d.n) or 1))
			end
		end
		local total = math.max(1, math.floor(tonumber(blocks) or 1))
		-- Selalu habiskan semua blok dulu, baru jemput drop / lanjut panen.
		-- Batch kecil membuat siklus 200 -> 192 -> 200 berulang dan bot
		-- terlihat cuma "pecah 8 blok".
		local target = total
		Factory.pnbOldDrops = old
		Factory.pnbDrainTarget = target
		setFactoryStatus(need > 0
			and string.format("Factory: blok %s/200; PNB %d blok, collect tetap aktif (%d drop terdeteksi)",
				tostring(blocks or 0), target, need)
			or string.format("Factory: blok %s/200; pecah semua %d blok dulu untuk ruang",
				tostring(blocks or 0), target))
	end
end

-- Selesai memecah batch selalu masuk plant, meski seed belum 200.
-- Fase jemput sisa drop berjalan setelah seed habis; pickup di kaki tetap aktif.
local function finishPNBDrain(inv)
	local count = Factory.pnbDrainCount or 0
	local old = Factory.pnbOldDrops
	Factory.pnbDraining, Factory.pnbDrainCount, Factory.pnbDrainTarget, Factory.pnbOldDrops = false, 0, nil, nil
	local anyOld = false
	if old then
		for _ in pairs(old) do
			anyOld = true
			break
		end
	end
	local left = factoryCount(inv, Factory.baseId)
	local seeds = factoryCount(inv, Factory.seedId)
	-- Jemput semua sisa yang masih nyata setelah tanam, termasuk hasil break
	-- yang belum siap pickup saat PNB selesai. Jangan membatasi hanya UID lama.
	Factory.dropFilter = nil
	Factory.resumePNB = left > 0
	Factory.resumeCollect = anyOld
	Factory.pnbLowWater = nil
	Factory.phase = Factory.clearTree and "store" or "plant"
	setFactoryStatus(Factory.clearTree
		and string.format("Auto Clear Tree: PNB %d blok selesai (sisa %d); simpan %d seed ke Display Box", count, left, seeds)
		or string.format("Factory: PNB %d blok selesai (sisa %d); tanam %d seed dulu%s",
			count, left, seeds, anyOld and "; cek sisa drop setelah tanam" or ""))
end

local function factoryCycleStep(W, inv, state, seedId, blocked, gen)
	local blockId = Factory.baseId or Factory.pairId
	if type(Factory.syncInventory) == "function" and
		(factoryCount(inv, blockId) >= 199 or factoryCount(inv, seedId) >= 199 or Factory.collectNeedsRoom) then
		local _, reason = Factory.syncInventory(W, inv, blockId, seedId)
		if reason == "pending" then
			Move.release()
			setFactoryStatus("Factory: menunggu collect selesai sebelum cek inventory server")
			return 0.2
		end
	end
	-- ItemDB world bisa baru terisi setelah factory mulai; pakai nilai grow
	-- terbaru supaya pohon matang tidak dianggap belum siap.
	local seedDef = selectedItemDefinition(seedId)
	local seedGrow = type(seedDef) == "table" and tonumber(seedDef.grow) or nil
	if seedGrow and seedGrow ~= Factory.seedGrow then
		Factory.seedGrow = seedGrow
		Factory.seedName = seedDef.name or Factory.seedName
	end
	local blocks = factoryCount(inv, Factory.baseId)
	local seeds = factoryCount(inv, seedId)
	-- Batas stack berbeda dari kapasitas backpack; room per item diperiksa
	-- terpisah sebelum harvest, tanpa mengubah error pembacaan menjadi nol.
	local blockFull = blocks >= 200
	-- Mode panen saja tidak mempunyai PNB; saat penuh tahan pukulan sampai
	-- pengguna menyediakan ruang, tanpa memulai fase Factory lain.
	local harvestOnly = not Factory.cycle
	local clearingTrees = Factory.cycle and Factory.clearTree
	local seedPhase = clearingTrees and "store" or "plant"
	local seedAction = clearingTrees and "simpan seed ke Display Box" or "tanam"
	if clearingTrees and Factory.phase == "plant" then Factory.phase = "store" end
	if not clearingTrees and Factory.phase == "store" then Factory.phase = seedPhase end

	if Factory.phase == "harvest" then
		local cy = math.floor(state.y - 0.0001)
		local limit = factoryHarvestCapacity(inv, seedId, Factory.baseId or Factory.pairId)
		if limit then
			Move.release()
			if not harvestOnly and limit == "seed" and seeds > 0 then
				Factory.phase = seedPhase
				Factory.resumePNB = blockFull and blocks > 0
				setFactoryStatus(string.format("Factory: seed penuh (%d); %s sebelum lanjut panen", seeds, seedAction))
			elseif not harvestOnly and Factory.baseId and blocks > 0 and limit ~= "unknown" then
				Factory.collectNeedsRoom = false
				beginPNB(W, blocks, true)
			else
				setFactoryStatus(limit == "unknown" and "Factory: data kapasitas belum valid; panen ditahan"
					or "Factory: inventory penuh; panen ditahan sampai ada ruang")
			end
			return 0.5
		end
		-- Stack 200: kosongkan blok lewat PNB sebelum melanjutkan panen.
		if blockFull and Factory.baseId and not harvestOnly then
			Factory.collectNeedsRoom = false
			beginPNB(W, blocks, true)
			return 0.1
		end
		-- Mode panen saja tidak punya PNB/tanam untuk mengosongkan blok.
		-- Kalau drop panen tidak muat, berhenti memukul pohon: kalau terus
		-- jalan, hasil panen tertinggal di belakang lalu hilang.
		if Factory.collectNeedsRoom and (harvestOnly or not Factory.baseId) then
			local dropId = Factory.blockedDropId
			local dropRoom = dropId and factoryRoom(inv, dropId) or 0
			-- Id blok pasangan seed. Di mode cycle sama dengan Factory.baseId;
			-- di mode panen saja baseId memang nil, jadi pakai pairId.
			local blockItemId = Factory.baseId or Factory.pairId
			if harvestOnly and dropId and dropId == blockItemId then
				-- Yang penuh cuma item blok, bukan hasil panen. Biarkan panen
				-- jalan terus.
				Factory.collectNeedsRoom = false
				Factory.blockedDropId = nil
			elseif dropRoom > 0 then
				Factory.collectNeedsRoom = false
				Factory.blockedDropId = nil
				local collected = collectDropsNearby(W, inv, state, 1.6)
				if collected > 0 then
					setFactoryStatus(string.format("Factory: ambil drop tertinggal +%d", collected))
					return 0.2
				end
			else
				local def = dropId and selectedItemDefinition(dropId) or nil
				local name = type(def) == "table" and (def.name or tostring(dropId)) or "hasil panen"
				Move.release()
				setFactoryStatus(string.format("Factory: %s penuh; panen ditahan supaya drop tidak tertinggal", name))
				return 1
			end
		end
		local target = factoryTarget(W, state, seedId, blocked, "harvest")
		if target then
			local worked, reason = factoryWork(W, inv, target, seedId, gen)
			if worked then
				Factory.harvestFailures = 0
				if Factory.harvestFailCount then
					Factory.harvestFailCount[seedId .. ":harvest:" .. target.y .. ":" .. target.x] = nil
				end
				Factory.harvestPathRetryAt[seedId .. ":harvest:" .. target.y .. ":" .. target.x] = nil
				local _, needsRoom = collectDropsNearby(W, inv, Bind.state(), 1.35)
				if needsRoom then Factory.collectNeedsRoom = true end
				if factoryAlive(gen) then
					setFactoryStatus(string.format("Factory: harvest %d | blok %d/200",
						Factory.harvested, factoryCount(inv, Factory.baseId)), "harvest")
				end
			else
				if reason == "capacity" then
					setFactoryStatus("Factory: kapasitas berubah saat perjalanan; cek inventory sebelum lanjut")
					return 0.1
				end
				if reason == "retarget" then
					setFactoryStatus("Factory: pindah lantai; pilih pohon matang terdekat")
					return 0.1
				end
				local sameFloor = target.y == cy
				local key = seedId .. ":harvest:" .. target.y .. ":" .. target.x
				Factory.harvestFailCount = Factory.harvestFailCount or {}
				local fails = (Factory.harvestFailCount[key] or 0) + 1
				Factory.harvestFailCount[key] = fails
				Factory.harvestPathRetryAt[key] =
					(reason == "path" or reason == "floor" or reason == "far") and (os.clock() + 3) or nil
				local reasonText, blockFor
				if reason == "path" or reason == "floor" or reason == "far" then
					-- Karakter tidak sampai ke pohon. Ini bukan gagal panen:
					-- pohonnya tidak pernah dipukul.
					reasonText = "tidak bisa menjangkau pohon"
					-- Gagal berulang di pohon yang sama berarti jalurnya memang
					-- buntu; jangan coba lagi tiap 4 detik sementara pohon lain
					-- menunggu. Blokir makin lama setiap kegagalan.
					blockFor = math.min(60, (sameFloor and 8 or 12) * fails)
				elseif reason == "gone" then
					reasonText = "pohon sudah tidak matang"
					blockFor = 20
				elseif reason == "break" then
					reasonText = "pohon tidak hancur"
					blockFor = 60
				else
					reasonText = "gagal panen"
					blockFor = 20
				end
				blocked[key] = os.clock() + blockFor
				Factory.harvestFailures = (Factory.harvestFailures or 0) + 1
				-- Diagnostik: alasan sebenarnya (path/floor/far) tidak tampil di
				-- status. Simpan supaya bisa dibaca lewat Hub.debug.Factory.
				local failState = Bind.state()
				Factory.lastFail = {
					reason = reason,
					moveFail = Factory.lastMoveFail,
					x = target.x,
					y = target.y,
					cy = cy,
					sameFloor = sameFloor,
					fromX = failState and failState.x,
					fromY = failState and failState.y,
					at = os.clock(),
				}
				if factoryAlive(gen) then
					setFactoryStatus(string.format("Factory: %s X=%d Y=%d; coba tree lain",
						reasonText, target.x, target.y))
				end
			end
			return worked and 0.05 or 0.08
		end
		local ripeElsewhere = factoryHasRipeTree(W, seedId)
		-- Target nil bisa berarti rute/target sedang ditunda, bukan tree habis.
		-- Tetap di harvest selama world masih punya tree matang. Cooldown dan
		-- pemulihan rute di factoryTarget tetap bekerja tanpa memulai PNB dini.
		if ripeElsewhere then
			setFactoryStatus(string.format("Factory: lanjut cari target panen | blok %d/200; tree matang masih ada", blocks))
			return 1
		end
		-- Tree matang sudah habis: kerjakan blok/seed yang tersedia sebelum
		-- menunggu pohon berikutnya matang.
		if blocks <= 0 and seeds > 0 and factoryTarget(W, state, seedId, blocked, "plant") then
			Factory.phase = seedPhase
			setFactoryStatus(string.format("Factory: target panen tertunda; %s (%d seed)", seedAction, seeds))
			return 0.1
		end
		if blocks <= 0 then
			Factory.phase = "grow"
			local desc = factoryGrowDesc(W, seedId)
			setFactoryStatus("Factory: menunggu " .. tostring(Factory.seedName or "tree") .. " matang | " .. desc)
			return 1
		end
		beginPNB(W, blocks)
		setFactoryStatus(string.format("Factory: tidak ada tree matang di world, PNB %d blok", blocks))
		return 0.1
	end

	if Factory.phase == "pnb" then
		if not Factory.baseId then
			-- Seed ini tidak punya blok pasangan untuk PNB; lompati fase PNB.
			Factory.pnbDraining, Factory.pnbDrainCount, Factory.pnbDrainTarget, Factory.pnbOldDrops, Factory.dropFilter = false, 0, nil, nil, nil
			Factory.phase = seedPhase
			return 0.2
		end
		if seeds >= 200 then
			Factory.resumePNB = blocks > 0
			Factory.pnbDraining, Factory.pnbDrainCount, Factory.pnbDrainTarget, Factory.pnbOldDrops, Factory.dropFilter = false, 0, nil, nil, nil
			Factory.phase = seedPhase
			setFactoryStatus(string.format("Factory: seed penuh %d/200; %s dulu, sisa %d blok untuk PNB", seeds, seedAction, blocks))
			return 0.1
		end
		-- Inventory sudah habis: tanam seed sebelum fase collect berikutnya.
		if Factory.pnbDraining and blocks <= 0 then
			finishPNBDrain(inv)
			return 0.2
		end
		if blocks <= 0 then
			Factory.pnbDraining, Factory.pnbDrainCount, Factory.pnbDrainTarget, Factory.pnbOldDrops = false, 0, nil, nil
			local hasDrops = #factoryBaseDrops(W, Factory.baseId) > 0
			Factory.resumePNB = false
			Factory.resumeCollect = hasDrops and seeds > 0
			Factory.phase = seeds > 0 and seedPhase or (hasDrops and "collect" or "plant")
			Factory.pnbLowWater = nil
			setFactoryStatus(string.format("Factory: PNB selesai | blok %d, seed %d; %s", blocks, seeds,
				(seeds > 0 or not hasDrops) and seedAction or "ambil drop tertinggal"))
			return 0.1
		end
		if Factory.pnbSkipUntil and Factory.pnbSkipUntil > os.clock() then
			if Factory.pnbDraining then
				setFactoryStatus(string.format("Factory: menunggu jalur tile PNB; %d blok tersisa (coba %d dtk lagi)",
					blocks, math.ceil(Factory.pnbSkipUntil - os.clock())))
				return 1
			end
			-- Jangan diam selama jeda: pakai waktunya untuk panen atau tanam
			-- yang sudah tersedia, lalu kembali ke PNB.
			local ripeNow = factoryTarget(W, state, seedId, blocked, "harvest")
			if ripeNow and factoryWork(W, inv, ripeNow, seedId, gen) then
				setFactoryStatus("Factory: jeda PNB; panen pohon matang dulu")
				return 0.2
			end
			if seeds > 0 and not clearingTrees then
				local spot = factoryTarget(W, state, seedId, blocked, "plant")
				if spot and factoryWork(W, inv, spot, seedId, gen) then
					setFactoryStatus("Factory: jeda PNB; tanam seed dulu")
					return 0.2
				end
			end
			setFactoryStatus(string.format("Factory: menunggu jalur PNB; %d blok tersisa", blocks))
			return 1
		end
		setFactoryStatus(string.format("Factory: PNB %d | blok %d, seed %d", Factory.pnb, blocks, seeds),
			Factory.pnbDraining and "drain" or "pnb")
		local worked, reason = factoryPNBOne(W, inv, gen, blocked, Factory.pnbDraining)
		if worked then
			Factory.pnbPathFailures = 0
			Factory.pnbBreakFailures = 0
			if Factory.pnbDraining then
				Factory.pnbDrainCount += 1
				if factoryAlive(gen) then
					setFactoryStatus(string.format("Factory: pecah %d blok | blok sekarang %d/200; collect aktif",
						Factory.pnbDrainCount, factoryCount(inv, Factory.baseId)), "drain")
				end
			elseif factoryAlive(gen) then
				setFactoryStatus(string.format("Factory: PNB %d | blok %d, seed %d",
					Factory.pnb, factoryCount(inv, Factory.baseId), factoryCount(inv, seedId)), "pnb")
			end
		else
			if reason == "path" or reason == "position" or reason == "occupied" then
				Factory.pnbPathFailures += 1
				if Factory.pnbPathFailures >= 8 then
					Factory.pnbPathFailures = 0
					Factory.workX, Factory.workStandX, Factory.workY = nil, nil, nil
					Factory.pnbSkipUntil = os.clock() + 20
					setFactoryStatus("Factory: jalur PNB gagal; coba lagi dalam 20 detik")
					return 0.2
				end
				setFactoryStatus(string.format("Factory: tile PNB tidak terjangkau, cari tile lain (%d/8)",
					Factory.pnbPathFailures))
			elseif reason == "station" then
				Factory.pnbPathFailures = 0
				local ripe = factoryTarget(W, state, seedId, blocked, "harvest")
				if ripe and factoryWork(W, inv, ripe, seedId, gen) then
					setFactoryStatus("Factory: membuka tile kerja PNB dari tree matang")
				else
					setFactoryStatus(string.format("Factory: menunggu tile kerja PNB (%d blok tersisa)", blocks))
				end
				return 2
			elseif reason == "blocks" then
				if Factory.pnbDraining then
					-- Blok sudah habis di tengah drain: selesaikan fase PNB,
					-- tanam seed lalu cek sisa drop tanpa kembali harvest dulu.
					finishPNBDrain(inv)
					return 0.2
				end
				Factory.pnbDraining, Factory.pnbDrainCount, Factory.pnbDrainTarget, Factory.pnbOldDrops, Factory.dropFilter = false, 0, nil, nil, nil
				Factory.phase = seedPhase
				setFactoryStatus("Factory: blok PNB habis; lanjut " .. seedAction)
				return 0.2
			else
				-- Blok yang dipasang tidak hancur walau sudah dipukul berkali-kali.
				-- Jangan matikan seluruh Auto Factory: tandai tile itu supaya
				-- tidak dipilih lagi, lepas station, lalu lanjut ke tile lain.
				Factory.pnbBreakFailures = (Factory.pnbBreakFailures or 0) + 1
				local failX, failY = Factory.workX, Factory.workY
				if blocked and failX and failY then
					blocked["pnb:" .. failY .. ":" .. failX] = os.clock() + 60
				end
				log(string.format("PNB: gagal (%s) di X=%s Y=%s; lanjut tile lain", tostring(reason), tostring(failX), tostring(failY)))
				Factory.workX, Factory.workStandX, Factory.workY = nil, nil, nil
				Factory.pnbPathFailures = 0
				if Factory.pnbBreakFailures >= 3 then
					Factory.pnbBreakFailures = 0
					Factory.pnbSkipUntil = os.clock() + 20
					setFactoryStatus("Factory: 3 blok tidak hancur; jeda PNB 20 dtk, lanjut panen/tanam")
				else
					setFactoryStatus(string.format("Factory: blok tidak hancur (%s); pindah tile", tostring(reason)))
				end
				return 0.3
			end
		end
		return worked and 0.06 or 1
	end

	if Factory.phase == "collect" then
		if seeds >= 200 then
			Factory.resumeCollect = true
			Factory.phase = seedPhase
			setFactoryStatus("Factory: seed penuh 200/200; " .. seedAction .. " sebelum lanjut ambil drop")
			return 0.1
		end
		local result, amount = factoryCollectDrop(W, inv, state, blocked, gen)
		if result == "done" then
			Factory.phase = seedPhase
			setFactoryStatus("Factory: drop blok selesai diambil; " .. seedAction)
		elseif result == "room" then
			if blocks > 0 then
				beginPNB(W, blocks, true)
				setFactoryStatus(string.format(
					"Factory: drop masih ada, ruang tidak cukup; pecah %s blok dulu (dari %s)",
					tostring(Factory.pnbDrainTarget or PNB_DRAIN_BATCH), tostring(blocks)))
			else
				Factory.stop("Factory: inventory penuh; tidak ada blok untuk PNB")
			end
		elseif result == "collected" then
			setFactoryStatus(string.format("Factory: mengambil drop blok +%d", amount))
		elseif result == "ignored" then
			setFactoryStatus("Factory: lewati drop yang gagal; lanjut drop atau pekerjaan lain")
		elseif result == "pending" or result == "cooldown" or result == "timeout" or result == "error" then
			setFactoryStatus(result == "pending" and "Factory: menunggu balasan collect; tidak mengirim ulang"
				or "Factory: drop belum siap / jaringan tertunda; beri waktu sebelum coba lagi")
		else
			-- Saat menunggu jeda drop, jemput dulu apa pun yang sudah dalam
			-- jangkauan. Tanpa ini jeda blok benar-benar diam.
			collectDropsNearby(W, inv, Bind.state() or state, 0.9)
			setFactoryStatus(string.format("Factory: mencoba ulang drop blok (%d tersisa, %s)", amount, result))
		end
		return (result == "collected" or result == "ignored") and 0.15
			or ((result == "pending" or result == "cooldown") and 0.2 or 1)
	end

	if Factory.phase == "plant" or Factory.phase == "store" then
		if seeds <= 0 then
			if factoryRefillSeeds(W, inv, state, blocked, gen) then return 0.2 end
			if Factory.resumePNB and blocks > 0 then
				Factory.resumePNB = false
				beginPNB(W, blocks)
				setFactoryStatus(string.format("Factory: seed habis; lanjut PNB %d blok", blocks))
			elseif Factory.resumeCollect then
				Factory.resumeCollect = false
				Factory.phase = "collect"
				setFactoryStatus("Factory: seed habis; lanjut ambil drop blok")
			else
				Factory.resumePNB = false
				Factory.phase = #factoryBaseDrops(W, Factory.baseId) > 0 and "collect" or "grow"
				setFactoryStatus("Factory: seed habis; cek drop, tree, dan sisa blok")
			end
			return 0.1
		end
		if clearingTrees then
			Move.release()
			if os.clock() < (Factory.storeRetryAt or 0) then
				setFactoryStatus("Auto Clear Tree: menunggu penyimpanan Display Box; " .. tostring(Factory.storeFail or "mencoba lagi"))
				return 2
			end
			local stored, reason = factoryStoreSeeds(W, inv, state, seedId, gen, function()
				return Factory.clearTree == true
			end)
			if not factoryAlive(gen) or not Factory.clearTree then return 0.1 end
			if stored then
				Factory.storeFail, Factory.storeRetryAt = nil, nil
				setFactoryStatus("Auto Clear Tree: seed tersimpan di Display Box; lanjut cek blok dan pohon")
			else
				Factory.storeFail, Factory.storeRetryAt = reason, os.clock() + 20
				setFactoryStatus("Auto Clear Tree: seed belum tersimpan (" .. tostring(reason) .. "); coba lagi 20 detik")
			end
			return stored and 0.1 or 2
		end
		-- Sebelum memenuhi seluruh farm, cadangkan satu lokasi PNB, termasuk
		-- setelah reload atau setelah station sebelumnya dilepas akibat gagal.
		if (not Factory.workX or not Factory.workY) and os.clock() >= (Factory.reserveRetryAt or 0) then
			Factory.reserveRetryAt = os.clock() + 5
			Factory.workX, Factory.workStandX, Factory.workY = factoryWorkSpot(W, state, blocked)
		end
		local target = factoryTarget(W, state, seedId, blocked, "plant")
		if target then
			local worked, reason = factoryWork(W, inv, target, seedId, gen)
			if worked then
				if factoryAlive(gen) then
					setFactoryStatus(string.format("Factory: plant %d | sisa seed %d",
						Factory.planted, factoryCount(inv, seedId)), "plant")
				end
			else
				local now = Bind.state() or state
				local sameFloor = target.y == math.floor(now.y - 0.0001)
				local pathFail = reason == "path" or reason == "floor" or reason == "far"
				if sameFloor then
					blocked[seedId .. ":plant:" .. target.y .. ":" .. target.x] =
						os.clock() + (pathFail and 45 or 10)
				else
					-- Tahan baris sebentar agar jalur lain dicoba, kemudian coba
					-- lagi selama seed masih ada. Timeout lama membuat Plant diam.
					blocked["plant:row:" .. target.y] = os.clock() + (pathFail and 25 or 10)
				end
				if factoryAlive(gen) then
					setFactoryStatus(string.format("Factory: gagal ke tile tanam X=%d Y=%d (%s); coba tile lain",
						target.x, target.y, tostring(reason or "tile berubah")))
				end
			end
			return 0.06
		end
		if factoryHasPlantTile(W) then
			setFactoryStatus(string.format("Factory: menunggu jalur tile tanam terbuka (%d seed tersisa)", seeds))
			return 2
		end
		if Factory.storeRetryAt and Factory.storeRetryAt > os.clock() then
			setFactoryStatus(string.format(
				"Factory: seed belum tersimpan (%s); coba lagi %d dtk",
				tostring(Factory.storeFail or "gagal"), math.ceil(Factory.storeRetryAt - os.clock())))
			return 2
		end
		local stored, reason = factoryStoreSeeds(W, inv, state, seedId, gen)
		if stored then
			Factory.storeFail, Factory.storeRetryAt = nil, nil
			Factory.phase = "grow"
			setFactoryStatus("Factory: tile tanam penuh; seed tersimpan di Display Box")
		else
			-- Jangan hentikan factory saat penyimpanan gagal: panen masih bisa
			-- membuka tile tanam. Coba simpan lagi setelah jeda.
			Factory.storeFail = reason
			Factory.storeRetryAt = os.clock() + 20
			Factory.phase = factoryTarget(W, state, seedId, blocked, "harvest") and "harvest" or "grow"
			setFactoryStatus(string.format(
				"Factory: seed belum tersimpan (%s); lanjut panen, coba lagi 20 dtk", tostring(reason)))
		end
		return 0.3
	end

	-- Setelah seed habis, mulai lagi dari panen bila ada tree matang.
	-- Jika belum ada, lanjut PNB sisa blok atau tunggu pohon tumbuh.
	if Factory.resumePNB and blocks > 0 then
		Factory.resumePNB = false
		beginPNB(W, blocks)
		setFactoryStatus(string.format("Factory: lanjut PNB %d blok setelah seed diproses", blocks))
		return 0.1
	end
	if Factory.resumeCollect then
		Factory.resumeCollect = false
		Factory.phase = "collect"
		setFactoryStatus("Factory: lanjut ambil drop setelah seed diproses")
		return 0.1
	end
	if seeds <= 0 and factoryRefillSeeds(W, inv, state, blocked, gen) then
		Factory.phase = clearingTrees and "store" or "plant"
		return 0.2
	end
	local ripe = factoryTarget(W, state, seedId, blocked, "harvest")
	if not blockFull and (ripe or factoryHasRipeTree(W, seedId)) then
		Factory.phase = "harvest"
		setFactoryStatus(ripe and "Factory: tree matang; mulai harvest lagi"
			or "Factory: tree matang masih ada; coba ulang target panen")
	elseif blocks > 0 then
		beginPNB(W, blocks)
		setFactoryStatus(string.format("Factory: lanjut PNB %d blok sambil menunggu tree", blocks))
	elseif seeds > 0 then
		Factory.phase = seedPhase
		setFactoryStatus(string.format("Factory: %s (%d seed tersedia)", seedAction, seeds))
	elseif not factoryHasTrees(W, seedId) and blocks <= 0 then
		Factory.stop("berhenti: seed, blok, dan pohon pilihan sudah habis")
	else
		Factory.phase = "grow"
		if factoryHasRipeTree(W, seedId) then
			setFactoryStatus("Factory: tree matang terdeteksi, mencari jalur yang bisa dijangkau")
		else
			setFactoryStatus(string.format("Factory: menunggu %s matang â€” %s (panen %d, PNB %d, tanam %d)",
				Factory.seedName or "seed pilihan", factoryGrowDesc(W, seedId),
				Factory.harvested, Factory.pnb, Factory.planted))
		end
	end
	collectDropsNearby(W, inv, state, 0.9)
	return 1
end

local function startFactory(resume)
	if Hub.clone and (Hub.clone.running or Hub.clone.scanning or Hub.clone.pending) then setFactoryStatus("matikan Clone World terlebih dahulu"); return false end
	if Hub.materials and Hub.materials.running then setFactoryStatus("matikan Auto Bahan Toko terlebih dahulu"); return false end
	if Factory.checkMalady() then return false end
	if Hub.malady and Hub.malady.running then setFactoryStatus("tunggu pencarian malady aman selesai"); return false end
	if Hub.ssp and Hub.ssp.running then setFactoryStatus("gagal: matikan Auto Open SSP terlebih dahulu"); return false end
	if Hub.surgery and Hub.surgery.running then
		setFactoryStatus("gagal: matikan Auto Surgery terlebih dahulu")
		return false
	end
	if Factory.running then
		return true
	end
	if Factory.starting then return false, "pending" end
	local startup = {}
	Factory.starting = startup
	local startupGen = Factory.gen
	local function startupAlive()
		return not Hub.dead and Factory.starting == startup and Factory.gen == startupGen
	end
	local started, result, reason = pcall(function()
		if Farm.running or PNB.running then
			setFactoryStatus("gagal: matikan Dirt Farm atau PNB terlebih dahulu")
			return false
		end
		Bind.resolve(true)
		if not startupAlive() then return false, "cancelled" end
		if not Factory.seedId and type(Factory.resolveSeedName) == "function" then
			local ok, selected, reason = pcall(Factory.resolveSeedName)
			if not ok or not selected then
				setFactoryStatus(ok and reason or "gagal membaca nama seed")
				return false
			end
		end
		local W, inv = Bind.W, Bind.inv
		local seedId = Factory.seedId
		local def = seedId and selectedItemDefinition(seedId)
		local missing = {}
		if not W then table.insert(missing, "world") end
		if not inv then table.insert(missing, "inventory") end
		if not Bind.CT then table.insert(missing, "controller") end
		if type(Bind.hit) ~= "function" then table.insert(missing, "fungsi pukul") end
		if type(Bind.setTile) ~= "function" then table.insert(missing, "fungsi pasang") end
		if type(def) ~= "table" or def.kind ~= "seed" then table.insert(missing, "definisi seed") end
		if #missing > 0 then
			setFactoryStatus("gagal membaca: " .. table.concat(missing, ", "))
			return false
		end
		-- Blok pasangan dari seed (mis. Pepper Tree Seed 4585 -> blok 4584).
		-- PNB hanya memakainya di mode cycle, tapi id pasangannya tetap dicatat
		-- di Factory.pairId supaya mode panen saja bisa membedakan "item blok
		-- penuh" dari "hasil panen penuh".
		local pairId, pairDef
		do
			local items = findItemDB()
			pairId = seedId - 1
			pairDef = items and items[pairId]
			-- Blok pasangan tidak harus bertanda "farmable": Dirt, Rock, dan Cave
			-- Background juga bisa dipasang lalu dihancurkan. Di ItemDB hanya
			-- Sugar Cane yang farmable = true, jadi syarat lama membuat factory
			-- menolak jalan untuk semua seed lain.
			if type(pairDef) ~= "table" or pairDef.kind == "seed"
				or def.name ~= (tostring(pairDef.name) .. " Seed") or Dig.protectedIds[pairId] then
				pairId, pairDef = nil, nil
				if Factory.cycle then
					log("PNB dimatikan: seed " .. tostring(seedId) .. " tidak punya pasangan blok yang bisa dipasang")
				end
			end
		end
		local baseId, baseDef
		Factory.inventorySyncAt = 0
		Factory.syncInventory(W, inv, pairId, seedId)
		if not startupAlive() then return false, "cancelled" end
		local state = Bind.state()
		local floorY = state and standingFloor(state)
		if not floorY or not Path.standable(math.floor(state.x), floorY - 1) then
			setFactoryStatus("gagal: karakter harus berdiri di atas lantai")
			return false
		end
		-- Sekali saja: kalau client ini tidak bisa lompat, pathfinder hanya
		-- memakai jalan kaki dan turun supaya tidak mengejar tile di atas.
		local canJump = Path.probeJump()
		if not startupAlive() then return false, "cancelled" end
		if Factory.checkMalady() then return false, "cancelled" end
		-- Binding dan probe dapat yield. Mode dari callback UI bisa berubah
		-- selama itu; tentukan data PNB dari mode yang benar-benar akan berjalan.
		baseId, baseDef = nil, nil
		if Factory.cycle then
			baseId, baseDef = pairId, pairDef
			if not baseId then
				setFactoryStatus("gagal: seed pilihan tidak mempunyai blok pasangan untuk Auto Factory")
				return false
			end
		end
		if canJump == false then
			log("lompat tidak berfungsi di client ini; pathfinder dibatasi ke jalan/turun")
		end
		Factory.running = true
		Factory.gen += 1
		Factory.treeMap = nil
		Factory.treeMapWorld = nil
		syncDropMemory(W)
		Factory.dropTakeFailures = {}
		Factory.harvested, Factory.planted = 0, 0
		Factory.pnb = 0
		Factory.phase = Factory.cycle and (#factoryBaseDrops(W, baseId) > 0 and "collect" or "harvest") or "manual"
		Factory.seedName = def.name or ("Seed " .. seedId)
		Factory.seedGrow = tonumber(def.grow) or 0
		Factory.baseId, Factory.baseName = baseId, baseDef and baseDef.name or nil
		Factory.pairId, Factory.pairName = pairId, pairDef and pairDef.name or nil
		Factory.baseLayer = baseDef and (baseDef.background == true and "bg" or "fg") or nil
		Factory.baseAtSelf = baseDef and (baseDef.background == true or baseDef.solid == false) or nil
		Factory.workX, Factory.workStandX, Factory.workY = nil, nil, nil
		Factory.pnbPathFailures = 0
		Factory.pnbSkipUntil = nil
		Factory.pnbLowWater = nil
		Factory.pnbDraining = false
		Factory.pnbDrainCount = 0
		Factory.pnbDrainTarget = nil
		Factory.pnbOldDrops = nil
		Factory.dropFilter = nil
		Factory.collectNeedsRoom = false
		Factory.blockedDropId = nil
		Factory.resumePNB = false
		Factory.resumeCollect = false
		Factory.seedRefillAt = 0
		Factory.seedRefilling = false
		if resume and resume.world == W.name and resume.seedId == seedId then
			Factory.clearTree = resume.clearTree == true
			Factory.phase = resume.phase
			Factory.resumePNB = resume.resumePNB == true
			Factory.resumeCollect = resume.resumeCollect == true
			if resume.phase == "pnb" and baseId then
				beginPNB(W, factoryCount(inv, baseId), true)
			end
		end
		if Factory.cycle and factoryCount(inv, seedId) >= 200 then
			Factory.phase = Factory.clearTree and "store" or "plant"
			Factory.resumePNB = baseId ~= nil and factoryCount(inv, baseId) > 0
			Factory.resumeCollect = not Factory.resumePNB and #factoryBaseDrops(W, baseId) > 0
		end
		Factory.harvestFailures = 0
		Factory.harvestSkipUntil = nil
		Factory.harvestFailCount = {}
		Factory.harvestPathRetryAt = {}
		Factory.homeWorld = W.name
		Factory.lastRejoinAt = 0
		-- Station PNB sengaja tidak dipilih di sini: lantai pemain bisa berubah
		-- selama factory jalan, jadi station dicari saat fase PNB dimulai.
		local gen, worldName = Factory.gen, W.name
		local blocked = {}
		local missingSince = nil
		local nextCheckpoint, lastPhase, lastResumePNB, lastResumeCollect, lastClearTree = 0, nil, nil, nil, nil
		local function checkpoint()
			if not Factory.cycle then return end
			local now = os.clock()
			if now < nextCheckpoint and lastPhase == Factory.phase and lastResumePNB == Factory.resumePNB
				and lastResumeCollect == Factory.resumeCollect and lastClearTree == Factory.clearTree then return end
			nextCheckpoint = now + 30
			lastPhase, lastResumePNB, lastResumeCollect = Factory.phase, Factory.resumePNB, Factory.resumeCollect
			lastClearTree = Factory.clearTree
			if Hub.recovery.write({
				world = worldName, seedId = seedId, phase = Factory.phase,
				resumePNB = Factory.resumePNB, resumeCollect = Factory.resumeCollect,
				clearTree = Factory.clearTree,
				attempts = 0, expires = os.time() + 600,
			}) then Hub.recovery.arm() end
		end
		checkpoint()
		setFactoryStatus(string.format("berjalan: %s, lantai Y=%d", Factory.seedName, floorY))
		-- Klaim quest harian ikut hidup bersama Auto Factory, tanpa toggle sendiri.
		-- Mengecek tiap 3 jam (cek pertama langsung) supaya server tidak dibebani.
		if Quest and Quest.setEnabled then
			Quest.setEnabled(true)
		end
		task.spawn(function()
			-- xpcall supaya pesan error menyertakan lokasi (file:baris). Tanpa itu
			-- console cuma menampilkan ":2991: attempt to index nil with number"
			-- tanpa petunjuk fungsi mana yang gagal.
			local ok, err = xpcall(function()
				while factoryAlive(gen) do
					checkpoint()
					local s = Bind.state()
					local currentW = Bind.getW()
					local inLobby, picker = worldPickerVisible()
					if not inLobby and s and s.dead == true then
						-- Karakter mati: jangan terus memukul dari posisi terakhir.
						Move.release()
						if Factory.status ~= "Factory: karakter mati; menunggu respawn" then
							setFactoryStatus("Factory: karakter mati; menunggu respawn")
						end
						task.wait(0.5)
					elseif inLobby or not s or not standingFloor(s) or not currentW or currentW.name ~= worldName then
						Move.release()
						missingSince = missingSince or os.clock()
						if not Factory.cycle then
							Factory.stop("berhenti: posisi pemain atau world berubah")
							break
						end
						if os.clock() - missingSince >= 2.5
							and os.clock() - Factory.lastRejoinAt >= 5 then
							Factory.lastRejoinAt = os.clock()
							setFactoryStatus("Factory: kembali dari lobby ke " .. worldName)
							local enterWorld = currentW and currentW.enter or W.enter
							if type(enterWorld) == "function" then
								local called, joined, reason, teleporting = pcall(enterWorld, worldName)
								if called and joined == true and not teleporting then
									closeWorldPicker(picker)
									log("Factory rejoin: berhasil ke " .. worldName)
								else
									local why = called and reason or joined
									log("Factory rejoin: " .. tostring(why))
									setFactoryStatus("Factory: masuk ulang " .. worldName .. " gagal; mencoba lagi")
								end
							end
							Bind.resolve(true)
						end
						task.wait(0.5)
					else
						if missingSince then
							Bind.resolve(true)
							if Bind.W and Bind.W.name == worldName then
								W, inv = Bind.W, Bind.inv or inv
							end
							blocked = {}
							missingSince = nil
							setFactoryStatus("Factory: kembali ke " .. worldName .. "; lanjut " .. Factory.phase)
						end
						local currentSeed = Factory.seedId
						if DropMemory.inventoryCheck and DropMemory.world == W and DropMemory.grid == W.fg then
							Factory.syncInventory(W, inv, Factory.baseId or Factory.pairId, currentSeed)
							if not factoryAlive(gen) then break end
						end
						local currentFloor = standingFloor(s)
						if Factory.cycle then
							task.wait(factoryCycleStep(W, inv, s, currentSeed, blocked, gen))
						else
							local paused = false
							if Factory.harvest and not Factory.plant
								and factoryHarvestCapacity(inv, currentSeed, Factory.baseId or Factory.pairId) then
								Move.release()
								setFactoryStatus("Factory: inventory penuh atau kapasitas belum terbaca; panen ditahan")
								task.wait(0.5)
								paused = true
							end
							if not paused and Factory.collectNeedsRoom then
								local dropId = Factory.blockedDropId
								local dropRoom = dropId and factoryRoom(inv, dropId) or 0
								if dropId and dropId == (Factory.baseId or Factory.pairId) then
									-- Auto Harvest/Plant saja: item blok penuh bukan
									-- alasan menahan panen. Biarkan panen jalan terus.
									Factory.collectNeedsRoom = false
									Factory.blockedDropId = nil
								elseif dropRoom > 0 then
									Factory.collectNeedsRoom = false
									Factory.blockedDropId = nil
									local picked = collectDropsNearby(W, inv, s, 1.6)
									if picked > 0 then
										setFactoryStatus(string.format("Factory: ambil drop tertinggal +%d", picked))
										task.wait(0.2)
										paused = true
									end
								else
									local dropDef = dropId and selectedItemDefinition(dropId) or nil
									local dropName = type(dropDef) == "table" and (dropDef.name or tostring(dropId)) or "hasil panen"
									Move.release()
									local msg = string.format("Factory: %s penuh; panen ditahan supaya drop tidak tertinggal", dropName)
									if Factory.status ~= msg then
										setFactoryStatus(msg)
									end
									task.wait(1)
									paused = true
								end
							end
							if not paused and Factory.plant and factoryCount(inv, currentSeed) <= 0 then
								local refilling = factoryRefillSeeds(W, inv, s, blocked, gen)
								if refilling or not Factory.harvest then
									if not refilling then
										setFactoryStatus("Auto Plant: menunggu seed pilihan di world atau backpack")
									end
									task.wait(refilling and 0.2 or 1)
									paused = true
								end
							end
							if not paused then
								local target = factoryTarget(W, s, currentSeed, blocked)
								if target then
									local worked, reason = factoryWork(W, inv, target, currentSeed, gen)
									if factoryAlive(gen) then
										if worked then
											setFactoryStatus(string.format("%s: panen %d, tanam %d (Y=%d)",
													Factory.seedName, Factory.harvested, Factory.planted, currentFloor))
										else
											blocked[currentSeed .. ":" .. target.kind .. ":" .. target.y .. ":" .. target.x] = os.clock() + 4
										end
									end
									task.wait(target.kind == "harvest" and worked and 0.06 or 0.18)
								else
									collectDropsNearby(W, inv, s, 1.35)
									setFactoryStatus(string.format("%s: belum ada pohon matang â€” %s",
										Factory.seedName or "Auto Harvest/Plant", factoryGrowDesc(W, currentSeed)))
									task.wait(1)
								end
							end
						end
					end
				end
			end, function(e)
				local trace = debug.traceback(nil, 2)
				if type(trace) == "string" then
					trace = trace:gsub("%s*\n%s*", " <- ")
				end
				return tostring(e) .. " | " .. tostring(trace)
			end)
			if not ok and factoryAlive(gen) then
				log("Auto Harvest/Plant error: " .. tostring(err))
				Factory.stop("berhenti: terjadi error (lihat console)")
			end
		end)
		return true
	end)
	if Factory.starting == startup then Factory.starting = nil end
	if not started then error(result, 0) end
	return result, reason
end

function Factory.setMode(mode, on)
	if on and ((mode == "cycle" and (Factory.harvest or Factory.plant))
		or (mode ~= "cycle" and Factory.cycle)) then
		Factory.stop("beralih mode Auto Farming")
	end
	if Factory.starting and Factory[mode] ~= on then
		Factory.starting = nil
		Factory.gen += 1
	end
	if mode == "cycle" and not on then Hub.recovery.write({}) end
	Factory[mode] = on
	if on or (not Factory.running and (Factory.harvest or Factory.plant or Factory.cycle)) then
		local started, reason = startFactory()
		if started then
			if Factory.onMode then
				pcall(Factory.onMode)
			end
		elseif reason ~= "cancelled" and reason ~= "pending" then
			Factory[mode] = false
			if Factory.onMode then
				pcall(Factory.onMode)
			end
		end
	elseif Factory.running and not Factory.harvest and not Factory.plant and not Factory.cycle then
		Factory.stop("dimatikan dari toggle")
	end
end

--// ===== 7a. AUTO SURGERY =====
local Surgery = {
	running = false, gen = 0, status = "idle", won = 0, lost = 0, steps = 0,
	onStatus = nil :: any, binding = nil :: any, pending = nil :: any, state = nil :: any,
}
Hub.surgery = Surgery
do
	local actionInterval = 0.4
	local responsePoll = 0.05
	-- Nama aksi dan ID mengikuti SurgeryUI game; hanya gunakan opsi dari server.
	local tools = {
		{ "sponge", 1258, "Sponge" }, { "anesthetic", 1262, "Anesthetic" },
		{ "stitches", 1270, "Stitches" }, { "scalpel", 1260, "Scalpel" },
		{ "ultrasound", 4316, "Ultrasound" }, { "antiseptic", 1264, "Antiseptic" },
		{ "labkit", 4318, "Lab Kit" }, { "antibiotics", 1266, "Antibiotics" },
		{ "transfusion", 4310, "Transfusion" }, { "splint", 1268, "Splint" },
		{ "pins", 4308, "Pins" }, { "clamp", 4314, "Clamp" }, { "defib", 4312, "Defibrillator" },
	}
	local byKey = {}
	for _, tool in ipairs(tools) do byKey[tool[1]] = tool end
	-- Kasus malady Growblox memakai jumlah sayatan dan cedera tulang ini.
	-- Angka need dari pasien tetap dipakai jika tersedia.
	local tornMuscle = { cuts = 1, cleanBeforeCut = true }
	local maladyCases = {
		["torn punching muscle"] = tornMuscle,
		["torn muscle"] = tornMuscle,
		["gem cuts"] = { cuts = 2 },
		["broken heart"] = { cuts = 2, fractures = true },
		["grumbleteeth"] = { cuts = 1, fractures = true },
		["chicken feet"] = { cuts = 2, fractures = true },
	}
	function Surgery.say(message)
		Surgery.status = message
		if Surgery.onStatus then pcall(Surgery.onStatus, message) end
	end
	function Surgery.stop(reason)
		Surgery.running = false
		Surgery.gen += 1
		-- Tidak mengirim quit: operasi yang dijeda tetap bisa dilanjutkan manual.
		Surgery.say(reason or "Auto Surgery dimatikan")
	end
	function Surgery.choose(state, inv, lastAttempt)
		if type(state) ~= "table" or type(state.usable) ~= "table" then return nil, nil, "kondisi pasien belum terbaca" end
		local usable = state.usable
		local bones = type(state.bones) == "table" and state.bones or nil
		local broken = bones and (tonumber(bones[1]) or 0) or 0
		local shattered = bones and (tonumber(bones[2]) or 0) > 0
		-- Near coma masih membolehkan tombol anesthetic, tetapi dosis tambahan
		-- membunuh pasien. Hanya beri obat saat sadar atau mulai bangun.
		local needsAnesthetic = state.status == "Awake" or state.status == "Coming to"
		local function use(key)
			local tool = byKey[key]
			if inv:count(tool[2]) <= 0 then return nil, nil, "alat habis: " .. tool[3] end
			return "use", tool[2], tool[3]
		end
		local function number(key) return tonumber(state[key]) or 0 end
		local incisions, bleed, temp = number("incisions"), number("bleed"), number("temp")
		local feverTrend = number("fever")
		local fever = feverTrend > 0 or temp > 100
		local diagnosis = type(state.diagnosis) == "string" and state.diagnosis:lower():match("^%s*(.-)%s*$") or ""
		local diagnosed = diagnosis ~= ""
		local malady = maladyCases[diagnosis]
		local brokenHeart = diagnosed and diagnosis:find("broken heart", 1, true) ~= nil
		local boneScan = malady and malady.fractures and not bones and usable.ultrasound
		local canFix = state.canFix and not boneScan and not (usable.sponge and not usable.anesthetic)
		local cuts = tonumber(state.need) or (malady and malady.cuts) or 0
		local needsIncision = not state.fixed and incisions < cuts
		local canClose = usable.stitches and not shattered and not boneScan and (incisions > 0 or bleed > 0)
			and (state.fixed or (diagnosed and cuts == 0 and not state.canFix))
		local function treatFever()
			if usable.antibiotics then return use("antibiotics") end
			if usable.labkit then return use("labkit") end
			return nil, nil, "obat demam belum tersedia; periksa pasien secara manual"
		end
		if state.status == "Heart stopped" then
			-- Pada versi game ini darah sangat rendah dapat memicu henti jantung
			-- kembali. Coba satu transfusi, lalu jangan menunda Defibrillator lagi.
			-- Broken Heart bisa menghentikan jantung meski darah cukup, jadi
			-- sisakan kesempatan untuk mengulang Defibrillator jika gagal.
			if not brokenHeart and state.pulse == "Extremely weak" and usable.transfusion
				and (not usable.defib or inv:count(byKey.transfusion[2]) > 0)
				and not (lastAttempt and lastAttempt.transfusedDuringArrest) then return use("transfusion") end
			if usable.defib then return use("defib") end
			-- Darah/woozy dapat membatasi seluruh panel ke Sponge, termasuk
			-- ketika jantung berhenti. Buka akses dulu, lalu pilih Defibrillator.
			if usable.sponge then return use("sponge") end
			return nil, nil, "Defibrillator belum bisa dipakai; periksa pasien secara manual"
		end
		local pool = number("pool")
		if usable.sponge and (pool >= 4 or state.woozy or (not usable.anesthetic and (state.canFix or pool >= 2))) then
			return use("sponge")
		end
		if state.pulse == "Extremely weak" and usable.transfusion then return use("transfusion") end
		if temp > 107 and (usable.antibiotics or usable.labkit) then return treatFever() end
		-- Perdarahan luar tanpa sayatan bisa dijahit sebelum diagnosis/bius.
		-- Menghentikan sumber darah lebih awal mencegah rangkaian transfusi.
		if incisions == 0 and bleed > 0 and usable.stitches then return use("stitches") end
		-- Selesaikan penutupan satu sayatan jika pasien baru mulai bangun.
		if canClose and incisions == 1 and state.status == "Coming to" then return use("stitches") end
		if incisions > 0 and usable.anesthetic and needsAnesthetic then return use("anesthetic") end
		if canClose then return use("stitches") end
		-- Luka terbuka tetap menghasilkan perdarahan ringan setelah Clamp.
		-- Mengejar nol membuat bot mengulang Clamp dan tidak pernah Fix It / jahit.
		-- Perdarahan berat didahulukan dari kebersihan agar transfusi tidak
		-- dihabiskan untuk mengganti darah yang terus hilang setiap aksi.
		if incisions > 0 and bleed > math.max(1, incisions * 0.5) then
			-- Jika organ sudah beres, kurangi sayatan sambil menyisakan akses untuk Pins.
			if state.fixed and incisions > 1 and usable.pins and usable.stitches then return use("stitches") end
			if usable.clamp then return use("clamp") end
		end
		if state.pulse == "Weak" and usable.transfusion then return use("transfusion") end
		-- Clear visibility before an important Broken Heart action while the
		-- heart is still beating, so resuscitation won't lose a turn to Sponge.
		if brokenHeart and pool >= 2 and usable.sponge and (usable.pins or canFix) then
			return use("sponge")
		end
		if not diagnosed and not canFix then
			if not bones and usable.ultrasound then return use("ultrasound") end
			if fever and usable.antibiotics then return use("antibiotics") end
			if usable.labkit then return use("labkit") end
			return nil, nil, "diagnosis belum tersedia; periksa pasien secara manual"
		end
		-- Kebersihan membantu saat infeksi sudah aktif atau sebelum membuka sayatan.
		-- Jika perbaikan sudah bisa dilakukan, hindari menunda hanya untuk membersihkan.
		if canFix and not shattered and temp <= 102 and feverTrend <= 1 then return "fix", nil, "Fix It!" end
		local dirt = number("dirt")
		if malady and malady.cleanBeforeCut and not state.canFix and incisions == 0
			and needsIncision and dirt > 0 and usable.antiseptic then return use("antiseptic") end
		local preparingIncision = not canFix and (needsIncision or (shattered and not usable.pins))
		if usable.antiseptic and ((dirt >= 2 and fever)
			or (preparingIncision and dirt >= (incisions == 0 and 2 or 3))) then return use("antiseptic") end
		if fever and (usable.antibiotics or usable.labkit) then return treatFever() end
		if boneScan then return use("ultrasound") end
		if canFix and (not shattered or not usable.pins) then return "fix", nil, "Fix It!" end
		if (needsIncision or shattered) and usable.anesthetic and needsAnesthetic then return use("anesthetic") end
		if broken > 0 and usable.splint then return use("splint") end
		if shattered then
			if incisions > 0 and usable.pins then return use("pins") end
			-- fixed hanya menandai masalah organ; tulang hancur tetap perlu
			-- dibuka sampai server menyediakan Pins, walau need tidak ada.
			if usable.scalpel and not needsAnesthetic then return use("scalpel") end
			return nil, nil, "Pins belum tersedia; periksa akses ke tulang hancur"
		end
		if needsIncision and usable.scalpel and not needsAnesthetic then return use("scalpel") end
		-- Nama diagnosis dan hasil pemeriksaan tulang dikirim terpisah.
		-- Cari hasil tulang hanya jika belum ada tindakan yang dapat diteruskan.
		if diagnosed and not malady and not bones and usable.ultrasound then return use("ultrasound") end
		return nil, nil, "tidak ada langkah surgery yang sesuai; lanjutkan manual"
	end
	-- Ukur efek yang memang diharapkan dari alat, bukan perubahan log atau efek samping.
	local function madeProgress(action, id, before, after)
		if after.done then return true end
		local function value(s, key) return tonumber(s[key]) or 0 end
		local function less(key) return value(after, key) < value(before, key) end
		local function boneCount(s, i) return type(s.bones) == "table" and (tonumber(s.bones[i]) or 0) or 0 end
		local newDiagnosis = after.diagnosis and after.diagnosis ~= before.diagnosis
		if action == "fix" then return (after.fixed and not before.fixed) or not after.canFix or newDiagnosis end
		if id == byKey.ultrasound[2] then
			return newDiagnosis or (type(before.bones) ~= "table" and type(after.bones) == "table")
		end
		if id == byKey.labkit[2] then return newDiagnosis or ((after.usable or {}).antibiotics and not before.usable.antibiotics) end
		if id == byKey.antiseptic[2] then return less("dirt") end
		if id == byKey.antibiotics[2] then return less("temp") or less("fever") end
		if id == byKey.clamp[2] then return less("bleed") end
		if id == byKey.stitches[2] then return less("incisions") or less("bleed") end
		if id == byKey.scalpel[2] then return value(after, "incisions") > value(before, "incisions") end
		if id == byKey.splint[2] then return boneCount(after, 1) < boneCount(before, 1) end
		if id == byKey.pins[2] then return boneCount(after, 2) < boneCount(before, 2) end
		if id == byKey.sponge[2] then return less("pool") or (before.woozy and not after.woozy) end
		if id == byKey.transfusion[2] then
			return after.pulse ~= before.pulse and (after.pulse == "Strong" or after.pulse == "Steady" or after.pulse == "Weak")
		end
		return after.status ~= before.status
	end
	function Surgery.detach()
		local binding = Surgery.binding
		if binding and binding.original then pcall(hookfunction, binding.render, binding.original) end
		Surgery.binding, Surgery.state, Surgery.lastAttempt = nil, nil, nil
	end
	function Surgery.attach()
		local W, inv = Bind.W, Bind.inv
		local open = W and W.surgery and W.surgery.open
		if Surgery.binding and Surgery.binding.open == open and Surgery.binding.inv == inv
			and Surgery.binding.W == W and Surgery.binding.grid == W.fg
			and Surgery.binding.world == W.name then return Surgery.binding end
		Surgery.detach()
		if type(open) ~= "function" or type(hookfunction) ~= "function" or type(debug.setupvalue) ~= "function" then
			return nil, "executor atau modul Surgery belum siap"
		end
		local binding = { W = W, grid = W.fg, world = W.name, inv = inv, open = open, context = Bind.context }
		local ok, info = pcall(debug.getinfo, open)
		if not ok then return nil, "fungsi Surgery tidak terbaca" end
		for i = 1, info.nups or 0 do
			local read, value = pcall(debug.getupvalue, open, i)
			if read and type(value) == "function" then
				local inspected, data = pcall(debug.getinfo, value)
				if inspected and (data.name == "call" or data.name == "render" or data.name == "close") then binding[data.name] = value end
			elseif read and type(value) == "boolean" then binding.busyIndex = i end
		end
		if not binding.call or not binding.render or not binding.busyIndex then return nil, "binding Surgery tidak lengkap" end
		local original
		local hooked, err = pcall(function()
			original = hookfunction(binding.render, function(state, ...)
				if Surgery.binding == binding and not Hub.dead and Bind.W == W
					and W.fg == binding.grid and W.name == binding.world then
					Surgery.state = state
				end
				return original(state, ...)
			end)
		end)
		if not hooked then return nil, "gagal membaca pembaruan Surgery: " .. tostring(err) end
		binding.original = original
		Surgery.binding = binding
		return binding
	end
	function Surgery.alive(gen, binding)
		local s = Bind.state()
		return not Hub.dead and Surgery.running and Surgery.gen == gen and Bind.W == binding.W
			and Bind.inv == binding.inv and binding.W.fg == binding.grid
			and Bind.name == binding.world and binding.W.name == binding.world
			and s and s.active and not s.dead and not worldPickerVisible()
	end
	function Surgery.request(binding, gen, action, ...)
		if not Surgery.alive(gen, binding) then return nil, "karakter keluar atau operasi dihentikan" end
		if Surgery.pending or debug.getupvalue(binding.open, binding.busyIndex) then return nil, "request Surgery lain masih berjalan" end
		local args = table.pack(...)
		local pending = { done = false }
		Surgery.pending = pending
		debug.setupvalue(binding.open, binding.busyIndex, true)
		task.spawn(function()
			local result = if Surgery.alive(gen, binding)
				then table.pack(pcall(binding.call, "Surgery", action, table.unpack(args, 1, args.n)))
				else table.pack(false, "operasi dihentikan sebelum langkah dikirim")
			local payload = result[1] and result[2]
			-- Saat dijeda, ACK tetap diterapkan sekali. Snapshot world baru tidak
			-- boleh dikurangi lagi oleh jawaban operasi dari world sebelumnya.
			local sameWorld = Bind.W == binding.W and Bind.inv == binding.inv
				and binding.W.fg == binding.grid and binding.W.name == binding.world and Bind.name == binding.world
			if type(payload) == "table" and sameWorld then
				local applied, err = pcall(function()
					if payload.removed then binding.inv:remove(payload.removed, 1) end
					for _, item in ipairs(payload.add or {}) do binding.inv:add(item[1], item[2]) end
					if not Hub.dead and Surgery.binding == binding then
						if type(payload.state) == "table" then binding.render(payload.state) end
					end
				end)
				if not applied then pending.error = "gagal memperbarui operasi: " .. tostring(err) end
			end
			pcall(debug.setupvalue, binding.open, binding.busyIndex, false)
			pending.result, pending.done = result, true
			if Surgery.pending == pending then Surgery.pending = nil end
		end)
		local deadline = os.clock() + 12
		while not pending.done and Surgery.alive(gen, binding) and os.clock() < deadline do task.wait(responsePoll) end
		if not pending.done then return nil, "jawaban Surgery belum diterima; tunggu sebelum mencoba lagi" end
		if pending.error then return nil, pending.error end
		local result = pending.result
		if not result[1] then return nil, "koneksi Surgery gagal: " .. tostring(result[2]) end
		if type(result[2]) ~= "table" then return nil, tostring(result[3] or "server menolak langkah Surgery") end
		if type(result[2].state) ~= "table" then return nil, "server tidak mengirim kondisi pasien" end
		return result[2]
	end
	-- The native confirmation closes over the selected robot coordinates. Match
	-- that handler inside the visible Surgery dialog, including one opened before the toggle.
	local function robotConfirmation(binding, body)
		if type(getconnections) ~= "function" or type(debug.getupvalues) ~= "function" or not binding.close then return nil end
		for _, button in ipairs(body:GetDescendants()) do
			if not button:IsA("GuiButton") or not button.Visible then continue end
			for _, connection in ipairs(getconnections(button.Activated)) do
				if type(connection.Function) ~= "function" then continue end
				for _, callback in pairs(debug.getupvalues(connection.Function)) do
					if type(callback) ~= "function" then continue end
					local hasCall, hasRender, hasClose, first, second
					for _, value in ipairs(debug.getupvalues(callback)) do
						if value == binding.call then hasCall = true
						elseif value == binding.render then hasRender = true
						elseif value == binding.close then hasClose = true
						elseif type(value) == "number" and value >= 0 and value % 1 == 0 then
							if first == nil then first = value elseif second == nil then second = value end
						end
					end
					local row = second and binding.grid[second]
					local tile = row and row[first]
					if hasCall and hasRender and hasClose and (tile == 4296 or tile == 8558) then return callback end
				end
			end
		end
		return nil
	end
	function Surgery.waitForPatient(binding, gen)
		local player = Players.LocalPlayer
		local gui = player and player:FindFirstChild("PlayerGui")
		local menu = gui and gui:FindFirstChild("MenuGui")
		local layer = menu and menu:FindFirstChild("Surgery")
		local panel = layer and layer.Visible and layer:FindFirstChild("Panel", true)
		local body = panel and panel:FindFirstChild("Body")
		if not body then
			binding.checkedBody = nil
			if Surgery.status ~= "Buka dialog Train-E / Surg-E atau tekan Perform Surgery pada pemain" then
				Surgery.say("Buka dialog Train-E / Surg-E atau tekan Perform Surgery pada pemain")
			end
			return 0.25
		end
		if binding.checkedBody == body then return 0.25 end
		binding.checkedBody = body
		local ok, confirm = pcall(robotConfirmation, binding, body)
		if not ok or not confirm then
			Surgery.say("Menunggu kondisi pasien. Tekan Okay! jika dialog robot belum mulai.")
			return 0.25
		end
		for _, tool in ipairs(tools) do
			if binding.inv:count(tool[2]) <= 0 then
				binding.checkedBody = nil
				Surgery.say("Siapkan alat sebelum mulai: " .. tool[3])
				return 2
			end
		end
		if not Surgery.alive(gen, binding) or Surgery.state or not layer.Visible
			or body.Parent ~= panel or debug.getupvalue(binding.open, binding.busyIndex) then return 0.25 end
		Surgery.steps, Surgery.lastAttempt = 0, nil
		Surgery.say("Memulai operasi pada robot yang kamu buka")
		confirm()
		return 0.25
	end
	function Surgery.step(binding, gen)
		if not Surgery.alive(gen, binding) then return 0.2 end
		if Surgery.pending or debug.getupvalue(binding.open, binding.busyIndex) then return 0.2 end
		local state = Surgery.state
		if state and state.done then
			Surgery.state, Surgery.lastAttempt = nil, nil
			Surgery.steps = 0
			if state.done ~= "won" then
				Surgery.lost += 1
				Surgery.stop("operasi gagal: " .. tostring(state.why or "pasien tidak tertolong"))
				return 1
			end
			Surgery.won += 1
			Surgery.say(string.format("operasi selesai | berhasil %d | gagal %d | buka pasien berikutnya", Surgery.won, Surgery.lost))
			return 1
		end
		if not state then return Surgery.waitForPatient(binding, gen) end
		local last = Surgery.lastAttempt
		if last and last.state ~= state then last = nil end
		local action, id, detail = Surgery.choose(state, binding.inv, last)
		if not action then Surgery.stop(detail); return 1 end
		if Surgery.steps >= 200 then Surgery.stop("batas langkah tercapai; periksa kondisi pasien secara manual"); return 1 end
		local stalled = last and last.action == action and last.id == id and last.stalled or 0
		if stalled >= 5 then
			Surgery.stop("5 percobaan " .. detail .. " tanpa perbaikan; periksa pasien secara manual")
			return 1
		end
		Surgery.say(string.format("%s | %s | suhu %.1f | langkah %d | berhasil %d", detail,
			tostring(state.diagnosis or "diagnosis belum diketahui"), tonumber(state.temp) or 0, Surgery.steps + 1, Surgery.won))
		local sentAt = os.clock()
		local result, reason = Surgery.request(binding, gen, action, id)
		if not Surgery.alive(gen, binding) then return 1 end
		if not result then Surgery.stop(reason); return 1 end
		Surgery.steps += 1
		local nextState = result.state
		Surgery.lastAttempt = {
			action = action, id = id, state = nextState,
			stalled = madeProgress(action, id, state, nextState) and 0 or stalled + 1,
			transfusedDuringArrest = state.status == "Heart stopped" and nextState.status == "Heart stopped"
				and (id == byKey.transfusion[2] or (last and last.transfusedDuringArrest)),
		}
		-- Hitung waktu balasan sebagai bagian dari jeda antaraksi.
		return math.max(responsePoll, actionInterval - (os.clock() - sentAt))
	end
	function Surgery.start()
		if Hub.clone and (Hub.clone.running or Hub.clone.scanning or Hub.clone.pending) then Surgery.say("matikan Clone World terlebih dahulu"); return false end
		if Hub.materials and Hub.materials.running then Surgery.say("matikan Auto Bahan Toko terlebih dahulu"); return false end
		if Hub.ssp and Hub.ssp.running then Surgery.say("matikan Auto Open SSP terlebih dahulu"); return false end
		if Surgery.running then return true end
		if Surgery.pending then Surgery.say("request sebelumnya masih menunggu jawaban server"); return false end
		local saved = Hub.recovery.read()
		if Farm.running or PNB.running or Factory.running or (saved and saved.world) then
			Surgery.say("matikan auto farming dan pemulihan world sebelum memakai Auto Surgery")
			return false
		end
		Bind.resolve(true)
		local s = Bind.state()
		if not Bind.W or not Bind.inv or not s or not s.active or s.dead or worldPickerVisible() then
			Surgery.say("karakter harus siap di dalam world")
			return false
		end
		local binding, reason = Surgery.attach()
		if not binding then Surgery.say(reason); return false end
		Surgery.running = true
		Surgery.gen += 1
		local gen = Surgery.gen
		Move.release()
		Surgery.say("Auto Surgery aktif; menunggu kamu membuka pasien")
		task.spawn(function()
			local ok, err = pcall(function()
				while Surgery.alive(gen, binding) do
					if Farm.running or PNB.running or Factory.running then Surgery.stop("auto farming sedang aktif"); break end
					task.wait(Surgery.step(binding, gen))
				end
			end)
			if Surgery.running and Surgery.gen == gen then
				Surgery.stop(ok and "berhenti: karakter keluar atau berpindah world" or ("Surgery error: " .. tostring(err)))
			end
		end)
		return true
	end
	Hub.onUnload(function()
		Surgery.stop("hub ditutup")
		-- A request that is already in flight releases the native lock on its own.
		Surgery.detach()
	end)
end

--// ===== 7c. EKSPOR HARGA VEND =====
do
	local http = game:GetService("HttpService")
	-- Daftar Seed SSP pada dashboard (dist/seeds.js). Cocokkan nama, karena ID game berbeda.
	local sspSeedNames = {}
	for name in ([[
Cave Column Seed
Door Seed
Glass Pane Seed
Grass Seed
Lava Rock Seed
Martian Tree Seed
Sign Seed
Wood Block Seed
Amber Glass Seed
Bricks Seed
Crappy Sign Seed
Daisy Seed
Happy Joy Plaque Seed
Mushroom Seed
Rock Background Seed
Rose Seed
Super Crate Box Seed
Terracotta Pot Seed
Torch Seed
Wheat Seed
Black Block Seed
Brown Block Seed
Cliffside Seed
Grey Block Seed
Mini Blocks Seed
Mud Glob Seed
Pointy Sign Seed
Red Block Seed
Wooden Background Seed
Wooden Platform Seed
Aqua Block Seed
Danger Sign Seed
Evil Bricks Seed
Green Block Seed
Rock Platform Seed
Stone Wall Seed
Poppy Seed
White Block Seed
Window Seed
Wooden Table Seed
Yellow Block Seed
Barn Block Seed
Brick Background Seed
Cave Platform Seed
Flowery Wallpaper Seed
Glass Block Seed
Grimstone Seed
Red Bricks Seed
Toilet Seed
Death Spikes Seed
Dungeon Door Seed
Pencil Seed
Red Wood Wall Seed
Barn Door Seed
Bush Seed
Devil Horns Seed
Exclamation Sign Seed
Orange Block Seed
Rune Carved Stone Pillar Seed
Sheet Music: Blank Seed
Stalactite Seed
Stalagmite Seed
Texas Limestone Seed
Dwarven Column Seed
House Entrance Seed
Painting: Dink Duck Seed
Painting: Yerfdog Seed
Stripey Wallpaper Seed
Wooden Window Seed
Barrel Seed
Checker Wallpaper Seed
Dark Brown Block Seed
Dark Grey Block Seed
Dark Red Block Seed
Red Glass Block Seed
Sidewalk Seed
Tenement Building Seed
Tomato Seed
Window Curtains Seed
Wooden Chair Seed
Blueberry Seed
Dark Aqua Block Seed
Dark Green Block Seed
Romantic Bushes Seed
Staircase Seed
Water Bucket Seed
Western Building Seed
Bathtub Seed
Big Old Down Arrow Seed
Big Old Sideways Arrow Seed
Dark Yellow Block Seed
Sheet Music: Drums Seed
Tiger Block Seed
Twisted Spikes Seed
Bed Seed
Biohazard Sign Seed
Bubble Wrap Seed
Dresser Seed
Saloon Doors Seed
Sheet Music: Piano Note Seed
Viney Block Seed
Viney Wallpaper Seed
Western Banner Seed
Air Duct Seed
Blue Block Seed
Lattice Background Seed
Olde Timey Radio Seed
Orange Seed
Polka Dot Block Seed
Secret Passage Seed
Sheet Music: Flat Piano Seed
Sheet Music: Sax Note Seed
Street Sign Seed
Dark Orange Block Seed
Gargoyle Seed
Portcullis Seed
Sheet Music: Flat Sax Seed
Ancient Stone Gate Seed
Arrow Placard Seed
Cactus Seed
Picket Fence Seed
Screen Door Seed
Blue Star Wallpaper Seed
Cuzco Wall Mount Seed
Das Red Balloon Seed
Foliage Seed
Plumbing Seed
Salt Block Seed
Sandstone Seed
Apple Seed
For Sale Sign Seed
Ice Crust Block Seed
Purple Block Seed
Sheet Music: Flat Electric Guitar Seed
Sheet Music: Flat Flute Seed
Sheet Music: Flat Lyre Seed
Sheet Music: Flat Mexican Trumpet Seed
Sheet Music: Flat Spanish Guitar Seed
Sheet Music: Flat Violin Seed
Outie Block Seed
Rustic Fence Seed
School Desk Seed
Air Vent Seed
Ancient Block Seed
Gem Sign Seed
Seaweed Seed
Swiss Cheese Block Seed
	]]):gmatch("[^\r\n]+") do
		if name:find("%S") then sspSeedNames[name:lower()] = name end
	end
	Hub.sspSeedNames = sspSeedNames

	local function vendNumber(value, integer)
		if type(value) ~= "number" or value ~= value or value < 0 or value > 1e12 then
			return nil
		end
		if integer and value % 1 ~= 0 then return nil end
		return value
	end

	local function scanVendRows()
		local world = Bind.getW()
		if worldPickerVisible() or not world or type(world.name) ~= "string"
			or not world.name:find("%S") or type(world.fg) ~= "table" then
			return nil, "Masuk ke world dan tunggu sampai selesai dimuat."
		end
		local vends = world.vends
		if type(vends) ~= "table" or type(vends.get) ~= "function" then
			return nil, "Data vend world belum siap. Coba lagi setelah world selesai dimuat."
		end
		local items = findItemDB()
		if not items then return nil, "Katalog barang belum siap. Coba lagi sebentar." end

		-- Getter lokal berisi harga yang terpasang pada mesin vend world ini.
		local rows = {}
		for y, tiles in pairs(world.fg) do
			if not vendNumber(y, true) or type(tiles) ~= "table" then continue end
			for x, tile in pairs(tiles) do
				if not vendNumber(x, true) or type(tile) ~= "number" or tile <= 0 then continue end
				local vend = vends.get(x, y)
				if type(vend) ~= "table" then continue end
				local itemId = vendNumber(vend.id, true)
				local item = itemId and items[itemId]
				if type(item) ~= "table" or type(item.name) ~= "string" then continue end
				local name = item.name:lower():gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", " ")
				local seedName = sspSeedNames[name]
				if not seedName then continue end
				local cost, per = vendNumber(vend.cost), vendNumber(vend.per)
				if not cost or not per then cost, per = nil, nil end
				table.insert(rows, {
					name = seedName, itemId = itemId, x = x, y = y,
					stock = vendNumber(vend.stock, true), cost = cost, per = per,
				})
			end
		end
		if #rows == 0 then return nil, "Tidak ada vend berisi seed SSP di " .. world.name .. "." end
		table.sort(rows, function(a, b)
			if a.y == b.y then return a.x < b.x end
			return a.y < b.y
		end)
		return rows, world.name
	end

	function Hub.exportVendSnapshot()
		if type(writefile) ~= "function" then
			return false, "Executor ini tidak mendukung penyimpanan file."
		end
		local rows, world = scanVendRows()
		if not rows then return false, world end
		local captured = DateTime.now()
		local payload = http:JSONEncode({world = world, capturedUtc = captured:ToIsoDate(), rows = rows})
		local safeName = world:gsub("[^%w_-]", "_"):sub(1, 60)
		local path = string.format("ssp-vend-%s-%d.json", safeName, captured.UnixTimestampMillis)
		writefile(path, payload)
		return true, string.format("%s · %d vend seed SSP. File: %s. Pilih file ini dari Workspace executor saat mengimpor di dashboard.", world, #rows, path), path
	end

	local function priceText(cost, per)
		if not cost or not per or cost == 0 or per == 0 then return "belum ada harga" end
		if cost == 1 then return per .. " seed/WL" end
		if per == 1 then return cost .. " WL/seed" end
		return per .. " seed / " .. cost .. " WL"
	end

	function Hub.readVendPrices(filename)
		if type(readfile) ~= "function" then
			return nil, "Executor ini tidak mendukung baca file."
		end
		if type(filename) ~= "string" then return nil, "Isi nama file harga dashboard." end
		filename = filename:match("^%s*(.-)%s*$")
		if #filename > 120 or not filename:match("^ssp%-harga%-vend[%w _()%-]*%.json$") then
			return nil, "Isi nama file ssp-harga-vend.json dari dashboard."
		end
		local okRead, raw = pcall(readfile, filename)
		if not okRead then
			return nil, "File tidak ditemukan. Pindahkan " .. filename .. " dari Downloads ke Hasil Scan Vend (Real)."
		end
		if type(raw) ~= "string" or #raw > 256 * 1024 then return nil, "File harga terlalu besar atau tidak bisa dibaca." end
		local okDecode, data = pcall(function() return http:JSONDecode(raw) end)
		if not okDecode or type(data) ~= "table" or data.format ~= "ssp-vend-prices-v1"
			or type(data.prices) ~= "table" or #data.prices < 1 or #data.prices > 149 then
			return nil, "Format file harga tidak cocok. Unduh lagi dari Daftar Seed di dashboard."
		end
		local prices = {}
		for _, price in ipairs(data.prices) do
			local rawName = type(price) == "table" and type(price.name) == "string"
				and price.name:lower():match("^%s*(.-)%s*$"):gsub("%s+", " ")
			-- Older dashboard exports contained these two unverified SSP entries.
			if rawName == "tangram block seed" or rawName == "tangram seed" or rawName == "command - move seed" then continue end
			local name = rawName and sspSeedNames[rawName]
			if not name or prices[name] or not vendNumber(price.cost, true) or not vendNumber(price.per, true)
				or price.cost < 1 or price.per < 1 or (price.cost ~= 1 and price.per ~= 1) then
				return nil, "File harga berisi seed duplikat atau harga yang tidak valid."
			end
			if price.cost > 100000 or price.per > 200 then
				return nil, name .. ": batas game adalah 200 seed/WL atau 100.000 WL/seed."
			end
			prices[name] = {name = name, cost = price.cost, per = price.per}
		end
		if not next(prices) then return nil, "File tidak berisi harga seed SSP yang didukung." end
		return prices, nil, raw
	end

	function Hub.compareVendPrices(filename)
		if type(writefile) ~= "function" then return false, "Executor ini tidak mendukung tulis file." end
		local prices, reason = Hub.readVendPrices(filename)
		if not prices then return false, reason end

		local rows, world = scanVendRows()
		if not rows then return false, world end
		local changes, same, unmatched = {}, 0, 0
		for _, row in ipairs(rows) do
			local price = prices[row.name]
			if not price then
				unmatched += 1
			elseif row.cost == price.cost and row.per == price.per then
				same += 1
			else
				table.insert(changes, string.format("%s (%d,%d): %s -> %s", row.name, row.x, row.y,
					priceText(row.cost, row.per), priceText(price.cost, price.per)))
			end
		end
		local summary = string.format("%s: %d perlu disesuaikan, %d sesuai, %d tanpa harga di file.",
			world, #changes, same, unmatched)
		if #changes == 0 then return true, summary end
		local safeName = world:gsub("[^%w_-]", "_"):sub(1, 60)
		local path = string.format("ssp-rencana-vend-%s-%d.txt", safeName, DateTime.now().UnixTimestampMillis)
		writefile(path, summary .. "\nSumber: " .. filename .. "\n\n" .. table.concat(changes, "\n") .. "\n")
		return true, summary .. "\n" .. changes[1] .. "\nDaftar lengkap: " .. path, path
	end
end

--// ===== 7d. AUTO OPEN SSP =====
do
	local SSP = { running = false, gen = 0, opened = 0, dropped = 0, status = "nonaktif" }
	Hub.ssp = SSP

	function SSP.say(message)
		SSP.status = message
		if SSP.onStatus then pcall(SSP.onStatus, message) end
	end

	function SSP.stop(reason)
		SSP.running = false
		SSP.gen += 1
		SSP.say(reason or "Auto Open SSP dimatikan")
	end

	function SSP.guard(job)
		if Hub.dead or not SSP.running or SSP.gen ~= job.gen then error("Auto Open SSP dihentikan", 0) end
		local state = Bind.state()
		if Bind.W ~= job.world or job.context.world ~= job.world or job.world.name ~= job.name
			or job.world.entering ~= job.entering or job.context.inv ~= job.inv or worldPickerVisible()
			or not state or not state.active or state.dead then
			error("berhenti: karakter keluar atau berpindah world", 0)
		end
		if math.abs(state.x - job.x) > 0.8 or math.abs(state.y - job.y) > 0.8 then
			error("berhenti: posisi pemain berubah; nyalakan lagi di tempat drop", 0)
		end
		if Farm.running or PNB.running or Factory.running or Surgery.running then
			error("berhenti: fitur farm atau surgery sedang aktif", 0)
		end
	end

	function SSP.request(job, remote, ...)
		SSP.guard(job)
		if SSP.pending or job.world.__HumanHubSSPPending then error("jawaban request sebelumnya masih ditunggu", 0) end
		local pending = { done = false }
		local args = table.pack(...)
		SSP.pending = pending
		job.world.__HumanHubSSPPending = pending
		task.spawn(function()
			if remote == "TakeDrop" then
				pending.result = table.pack(pcall(job.world.takeDrop, table.unpack(args, 1, args.n)))
			else
				pending.result = table.pack(pcall(job.world.call, remote, table.unpack(args, 1, args.n)))
			end
			pending.done = true
			if SSP.pending == pending then SSP.pending = nil end
			if job.world.__HumanHubSSPPending == pending then job.world.__HumanHubSSPPending = nil end
		end)
		local deadline = os.clock() + 15
		while not pending.done and os.clock() < deadline do
			task.wait(0.05)
			SSP.guard(job)
		end
		if not pending.done then error("server belum membalas " .. remote .. "; proses dihentikan", 0) end
		SSP.guard(job)
		if not pending.result[1] then error("koneksi " .. remote .. " gagal", 0) end
		return table.unpack(pending.result, 2, pending.result.n)
	end

	function SSP.isSeed(job, id)
		local item = job.context.Items[id]
		return item and item.kind == "seed" and type(item.name) == "string"
			and Hub.sspSeedNames[item.name:lower()] ~= nil
	end

	function SSP.snapshot(job)
		local bag = SSP.request(job, "GetInventory")
		if type(bag) ~= "table" or type(bag.slots) ~= "table"
			or type(bag.capacity) ~= "number" or bag.capacity < 1 then
			error("inventory server belum siap", 0)
		end
		local counts, used = {}, 0
		for _, slot in pairs(bag.slots) do
			local id, count = slot[1], slot[2]
			if type(id) ~= "number" or type(count) ~= "number" or count < 1 or count > 200
				or id % 1 ~= 0 or count % 1 ~= 0 or counts[id] then error("isi inventory server tidak valid", 0) end
			counts[id] = count
			local item = job.context.Items[id]
			if not item or item.kind ~= "tool" then used += 1 end
		end
		-- Pulihkan perubahan lokal onDrop hanya setelah membaca jumlah server.
		local ids = {}
		for id in pairs(counts) do ids[id] = true end
		for _, slot in pairs(job.inv.slots) do ids[slot.id] = true end
		job.inv.capacity = bag.capacity
		for id in pairs(ids) do
			local delta = (counts[id] or 0) - job.inv:count(id)
			if delta < 0 then job.inv:remove(id, -delta) end
		end
		for id in pairs(ids) do
			local delta = (counts[id] or 0) - job.inv:count(id)
			if delta > 0 then job.inv:add(id, delta) end
		end
		for id in pairs(ids) do
			if job.inv:count(id) ~= (counts[id] or 0) then error("inventory lokal belum sinkron dengan server", 0) end
		end
		return { counts = counts, free = bag.capacity - used }
	end

	function SSP.plan(job, snapshot)
		local smallest, smallestCount
		local full
		for id, count in pairs(snapshot.counts) do
			if SSP.isSeed(job, id) then
				if count == 200 and (not full or id < full) then full = id end
				if not smallestCount or count < smallestCount or (count == smallestCount and id < smallest) then
					smallest, smallestCount = id, count
				end
			end
		end
		if full then return "drop", full, 200, "stack mencapai 200" end
		if (snapshot.counts[5706] or 0) == 0 then return "refill", smallest, smallestCount end
		-- Satu pack dapat menambah lima jenis seed. Bebaskan slot sedikit demi sedikit.
		if snapshot.free < 5 then
			if not smallest then error("slot backpack kurang dan tidak ada seed SSP yang bisa di-drop", 0) end
			return "drop", smallest, smallestCount, "membuka ruang untuk hasil SSP"
		end
		return "open"
	end

	function SSP.dropAllowed(job)
		SSP.guard(job)
		if not job.ctrl.canDrop() then error("lokasi saat ini tidak mengizinkan drop seed", 0) end
		local c = job.context
		-- onDrop mengacak X antara 0.7 dan 0.8 tile dari pemain.
		for _, offset in ipairs({0.7, 0.75, 0.8}) do
			if job.world.displayHere(c.px + c.facing * offset) then
				error("hadap ke tanah kosong di luar Display Box untuk drop seed", 0)
			end
		end
	end

	function SSP.drop(job, snapshot, id, count, reason)
		SSP.dropAllowed(job)
		SSP.say(string.format("drop %s ×%d: %s", job.context.Items[id].name, count, reason))
		local last = math.max(job.world.lastDropAt or 0, SSP.lastDropAt or 0)
		local delay = (tonumber(job.world.DROP_COOLDOWN) or 1) + 0.1 - (os.clock() - last)
		if delay > 0 then task.wait(delay) end
		SSP.dropAllowed(job)
		SSP.lastDropAt = os.clock()
		job.ctrl.onDrop(id, count)
		for _ = 1, 5 do
			task.wait(0.25)
			local after = SSP.snapshot(job)
			if (after.counts[id] or 0) == snapshot.counts[id] - count then
				SSP.dropped += count
				return
			end
		end
		error("drop belum terkonfirmasi server; periksa seed di backpack", 0)
	end

	function SSP.step(job)
		local before = SSP.snapshot(job)
		local action, id, count, reason = SSP.plan(job, before)
		if action == "refill" then SSP.refill(job, before, id, count); return true end
		if action == "drop" then SSP.drop(job, before, id, count, reason); return true end
		SSP.dropAllowed(job)
		local accepted, rewards = SSP.request(job, "OpenPack", 5706)
		if accepted ~= true then error("OpenPack ditolak: " .. tostring(rewards or "coba lagi nanti"), 0) end
		if type(rewards) ~= "table" then error("SSP terbuka tetapi hasilnya tidak terbaca; periksa backpack", 0) end
		local expected, total = {}, 0
		for _, reward in pairs(rewards) do
			local seedId, amount = reward[1], reward[2]
			if not SSP.isSeed(job, seedId) or type(amount) ~= "number" or amount < 1 or amount % 1 ~= 0 then
				error("hasil SSP tidak dikenal; periksa backpack sebelum lanjut", 0)
			end
			expected[seedId] = (expected[seedId] or 0) + amount
			total += amount
		end
		local after = SSP.snapshot(job)
		-- Pickup native boleh mengisi SSP kembali saat balasan OpenPack diproses.
		if total ~= 5 or (after.counts[5706] or 0) < before.counts[5706] - 1 then
			error("jumlah SSP atau hasil pack berubah; proses dihentikan", 0)
		end
		for seedId, amount in pairs(expected) do
			if (after.counts[seedId] or 0) ~= (before.counts[seedId] or 0) + amount then
				error("hasil seed belum cocok dengan inventory server; proses dihentikan", 0)
			end
		end
		SSP.opened += 1
		SSP.say(string.format("terbuka %d SSP | sisa %d | seed di-drop %d | slot kosong %d",
			SSP.opened, after.counts[5706] or 0, SSP.dropped, after.free))
		return true
	end

	function SSP.refill(job, before, smallest, smallestCount)
		SSP.guard(job)
		local target
		local state = Bind.state()
		for _, drop in ipairs(job.world.dropList()) do
			if drop.id == 5706 and type(drop.uid) == "number" and type(drop.n) == "number" and drop.n > 0
				and type(drop.x) == "number" and type(drop.y) == "number" and not drop.display
				and not drop.pending and not drop.taking and dropInReach(drop, state) then
				target = drop
				break
			end
		end
		if not target then
			SSP.say(string.format("menunggu refill SSP di dekat pemain | terbuka %d | seed di-drop %d", SSP.opened, SSP.dropped))
			return
		end
		if before.free < 1 then
			if not smallest then error("backpack penuh; tidak ada seed SSP untuk membuka slot refill", 0) end
			SSP.drop(job, before, smallest, smallestCount, "membuka satu slot refill SSP")
			return
		end
		if os.clock() < (job.refillRetryAt or 0) then return end
		job.refillRetryAt = os.clock() + 1
		SSP.say("mengambil refill SSP di dekat pemain")
		local wanted = target.n
		target.taking = true
		local ok, taken = pcall(SSP.request, job, "TakeDrop", target.uid, wanted)
		target.taking = false
		if not ok then error(taken, 0) end
		if type(taken) == "number" and taken > 0 then
			-- Setter native membersihkan atau mengurangi sprite tumpukan setelah ACK.
			job.context.setDropCount(target, math.max(0, wanted - taken))
			local after = SSP.snapshot(job)
			SSP.say(string.format("refill SSP berhasil | backpack %d | lanjut membuka pack", after.counts[5706] or 0))
		end
	end

	function SSP.attach()
		Bind.resolve()
		local world, state = Bind.W, Bind.state()
		if not world or not state or not state.active or state.dead or worldPickerVisible() then
			return nil, "masuk ke world dan berdiri di tempat drop terlebih dahulu"
		end
		local context = Bind.context
		local ctrl = context and context.invUI
		if context and context.world == world and context.inv == Bind.inv and type(context.Items) == "table"
			and type(ctrl) == "table" and type(ctrl.onDrop) == "function" and type(ctrl.canDrop) == "function"
			and type(world.displayHere) == "function" and type(world.call) == "function"
			and type(world.dropList) == "function" and type(world.takeDrop) == "function"
			and type(context.setDropCount) == "function" then
			return { world = world, name = world.name, entering = world.entering, inv = context.inv,
				context = context, ctrl = ctrl, gen = SSP.gen, x = state.x, y = state.y }
		end
		return nil, "kontrol backpack belum siap"
	end

	function SSP.start()
		if Hub.clone and (Hub.clone.running or Hub.clone.scanning or Hub.clone.pending) then SSP.say("matikan Clone World terlebih dahulu"); return false end
		if Hub.materials and Hub.materials.running then SSP.say("matikan Auto Bahan Toko terlebih dahulu"); return false end
		if Hub.malady and Hub.malady.running then SSP.say("tunggu pencarian malady aman selesai"); return false end
		if SSP.running then return true end
		if SSP.pending then SSP.say("tunggu request server sebelumnya selesai"); return false end
		local saved = Hub.recovery.read()
		if Farm.running or PNB.running or Factory.running or Surgery.running or (saved and saved.world) then
			SSP.say("matikan auto farming, surgery, dan pemulihan world terlebih dahulu"); return false
		end
		local job, reason = SSP.attach()
		if not job then SSP.say(reason); return false end
		if job.world.__HumanHubSSPPending then SSP.say("tunggu request Auto Open SSP sebelumnya selesai"); return false end
		SSP.gen += 1
		job.gen = SSP.gen
		SSP.running, SSP.opened, SSP.dropped = true, 0, 0
		Move.release()
		SSP.say("Auto Open SSP aktif")
		task.spawn(function()
			local ok, err = pcall(function()
				SSP.dropAllowed(job)
				while SSP.running and SSP.gen == job.gen do
					SSP.step(job)
					task.wait(job.inv:count(5706) > 0 and 0.35 or 1)
				end
			end)
			if not ok and SSP.running and SSP.gen == job.gen then SSP.stop(tostring(err)) end
		end)
		return true
	end
	Hub.onUnload(function() SSP.stop("hub ditutup") end)
end

--// ===== 7e. AUTO STOCK VEND =====
do
	local Stock = { running = false, gen = 0, stocked = 0, status = "nonaktif" }
	Hub.vendStock = Stock
	function Stock.say(message)
		if Stock.status == message then return end
		Stock.status = message
		if Stock.onStatus then pcall(Stock.onStatus, message) end
	end
	function Stock.stop(reason)
		Stock.running = false
		Stock.gen += 1
		Stock.say(reason or "Auto Stock dimatikan")
	end
	function Stock.current()
		Bind.resolve()
		local world, state, context = Bind.W, Bind.state(), Bind.context
		if not world or not state or not state.active or state.dead or worldPickerVisible()
			or not context or context.world ~= world or context.inv ~= Bind.inv
			or type(context.Items) ~= "table" or type(context.inv) ~= "table"
			or type(context.inv.count) ~= "function" or type(world.fg) ~= "table"
			or type(world.vends) ~= "table" or type(world.vends.get) ~= "function"
			or type(world.atTile) ~= "function" or type(world.vendOwner) ~= "function"
			or type(world.vendCall) ~= "function" or type(context.px) ~= "number"
			or type(context.py) ~= "number" then return nil end
		return { world = world, name = world.name, entering = world.entering,
			context = context, inv = context.inv, grid = world.fg, gen = Stock.gen }
	end
	function Stock.valid(job, owner)
		owner = owner or Stock
		local state = Bind.state()
		return not Hub.dead and owner.running and owner.gen == job.gen
			and Bind.W == job.world and Bind.context == job.context and Bind.inv == job.inv
			and job.context.world == job.world and job.context.inv == job.inv
			and job.world.name == job.name and job.world.entering == job.entering
			and job.world.fg == job.grid and state and state.active and not state.dead
			and not worldPickerVisible()
	end
	function Stock.busy()
		local saved = Hub.recovery.read()
		return Farm.running or PNB.running or Factory.running or Surgery.running
			or (Hub.materials and Hub.materials.running)
			or (Hub.clone and (Hub.clone.running or Hub.clone.scanning or Hub.clone.pending))
			or (Hub.ssp and Hub.ssp.running) or (saved and saved.world)
	end
	function Stock.target(job)
		local world, context = job.world, job.context
		if Stock.cooldownWorld ~= world or Stock.cooldownName ~= job.name or Stock.cooldownEntering ~= job.entering then
			Stock.cooldownWorld, Stock.cooldownName, Stock.cooldownEntering = world, job.name, job.entering
			Stock.retry = {}
		end
		local best, distance
		-- Only examine the few tiles at the player's feet, using the native reach check.
		for y = math.floor(context.py) - 2, math.floor(context.py) + 1 do
			for x = math.floor(context.px) - 2, math.floor(context.px) + 1 do
				local tile = job.grid[y] and job.grid[y][x]
				local machine = tile and context.Items[tile]
				if not machine or not machine.vend or machine.gemMachine then continue end
				local key = x .. "," .. y
				if os.clock() < (Stock.retry[key] or 0) or not world.atTile(x, y) or not world.vendOwner(x, y) then continue end
				local vend = world.vends.get(x, y)
				local item = vend and context.Items[vend.id]
				-- A configured item ID is required even when the machine has zero stock.
				if not item or item.kind == "tool" or type(vend.stock) ~= "number"
					or vend.stock ~= vend.stock or vend.stock < 0 or vend.stock % 1 ~= 0 then continue end
				local count = job.inv:count(vend.id)
				local amount = math.min(count, (tile == 9268 and 10398 or 5199) - vend.stock)
				if amount < 1 or amount % 1 ~= 0 then continue end
				local d = (context.px - x - 0.5)^2 + (context.py - y - 1)^2
				if not distance or d < distance then
					distance = d
					best = {x = x, y = y, id = vend.id, amount = amount, count = count,
						tile = tile, stock = vend.stock, key = key, name = item.name}
				end
			end
		end
		return best
	end
	function Stock.step()
		if Stock.pending then return end
		if Stock.busy() then Stock.say("jeda selama fitur farm, SSP, surgery, atau pemulihan aktif"); return end
		local job = Stock.current()
		if not job then Stock.say("menunggu karakter dan world siap"); return end
		if job.world.__HumanHubVendPending then Stock.say("menunggu stok dari proses sebelumnya selesai"); return end
		local target = Stock.target(job)
		if not target then
			if os.clock() >= (Stock.showResultUntil or 0) then
				Stock.say("aktif: lewati vend milikmu yang berisi barang sesuai backpack")
			end
			return
		end
		local pending = {done = false}
		Stock.pending, job.world.__HumanHubVendPending = pending, pending
		Stock.retry[target.key] = os.clock() + 5
		task.spawn(function()
			-- Recheck after scheduling: the player or the machine can change before this runs.
			local ok, err = pcall(function()
				if not Stock.valid(job) or Stock.busy() or not job.world.atTile(target.x, target.y)
					or not job.world.vendOwner(target.x, target.y) then return end
				local vend = job.world.vends.get(target.x, target.y)
				if not vend or vend.id ~= target.id or vend.stock ~= target.stock
					or not job.grid[target.y] or job.grid[target.y][target.x] ~= target.tile then return end
				target.count = job.inv:count(target.id)
				local amount = math.min(target.amount, target.count)
				if amount < 1 then return end
				pending.sent = true
				pending.amount = amount
				-- Native vendCall applies the server's remove/add inventory response once.
				pending.success = job.world.vendCall("stock", target.x, target.y, target.id, amount)
				pending.after = job.inv:count(target.id)
			end)
			pending.error = not ok and tostring(err) or nil
			pending.done = true
			if Stock.pending == pending then Stock.pending = nil end
			if job.world.__HumanHubVendPending == pending then job.world.__HumanHubVendPending = nil end
		end)
		local deadline = os.clock() + 15
		while not pending.done and os.clock() < deadline do
			task.wait(0.05)
			if not Stock.valid(job) then return end
		end
		if not Stock.valid(job) then return end
		if not pending.done then Stock.stop("server belum membalas; tunggu sebelum menyalakan kembali"); return end
		if pending.error then Stock.stop("gagal menambah stok: " .. pending.error); return end
		if pending.success then
			if pending.after ~= target.count - pending.amount then
				Stock.stop("stok terproses; perubahan backpack belum cocok, periksa sebelum lanjut"); return
			end
			Stock.stocked += pending.amount
			Stock.showResultUntil = os.clock() + 4
			Stock.say(string.format("+%d %s ke vend (%d,%d) | total %d", pending.amount, target.name, target.x, target.y, Stock.stocked))
		elseif pending.sent then Stock.say("vend menolak stok; mencoba lagi setelah jeda") end
	end
	function Stock.start()
		if Stock.running then return true end
		if Stock.pending then Stock.say("tunggu request stok sebelumnya selesai"); return false end
		Stock.gen += 1
		Stock.running, Stock.stocked = true, 0
		Stock.say("Auto Stock aktif")
		local gen = Stock.gen
		task.spawn(function()
			while not Hub.dead and Stock.running and Stock.gen == gen do
				local ok, err = pcall(Stock.step)
				if not ok and Stock.gen == gen then Stock.stop("Auto Stock berhenti: " .. tostring(err)) end
				task.wait(0.25)
			end
		end)
		return true
	end
	Hub.onUnload(function() Stock.stop("hub ditutup") end)
end

--// ===== 7f. AUTO PRICE VEND =====
do
	local Price = { running = false, gen = 0, changed = 0, filename = "ssp-harga-vend.json", status = "belum memuat harga dashboard" }
	Hub.vendPrice = Price
	local Stock = Hub.vendStock
	function Price.say(message)
		if Price.status == message then return end
		Price.status = message
		if Price.onStatus then pcall(Price.onStatus, message) end
	end
	function Price.stop(reason)
		Price.running = false
		Price.gen += 1
		Price.say(reason or "Auto Change Price dimatikan")
	end
	function Price.setFilename(filename)
		filename = tostring(filename or ""):match("^%s*(.-)%s*$")
		if filename == Price.filename then return end
		Price.stop("file harga berubah; muat ulang sebelum mengaktifkan")
		Price.filename, Price.prices, Price.raw = filename, nil, nil
	end
	function Price.load()
		local prices, reason, raw = Hub.readVendPrices(Price.filename)
		if not prices then
			Price.prices, Price.raw = nil, nil
			Price.stop(reason)
			return false
		end
		if raw ~= Price.raw then Price.prices, Price.raw = prices, raw end
		Price.checkAt = os.clock() + 5
		local count = 0
		for _ in pairs(Price.prices) do count += 1 end
		Price.say(string.format("%d harga dashboard dimuat dari %s", count, Price.filename))
		return true
	end
	function Price.valid(job)
		return Stock.valid(job, Price)
	end
	function Price.target(job)
		local world, context = job.world, job.context
		if Price.retryWorld ~= world or Price.retryName ~= job.name or Price.retryEntering ~= job.entering then
			Price.retryWorld, Price.retryName, Price.retryEntering = world, job.name, job.entering
			Price.retry = {}
		end
		local best, distance
		for y = math.floor(context.py) - 2, math.floor(context.py) + 1 do
			for x = math.floor(context.px) - 2, math.floor(context.px) + 1 do
				local tile = job.grid[y] and job.grid[y][x]
				local machine = tile and context.Items[tile]
				local key = x .. "," .. y
				if not machine or not machine.vend or machine.gemMachine
					or os.clock() < (Price.retry[key] or 0) or not world.atTile(x, y) or not world.vendOwner(x, y) then continue end
				local vend = world.vends.get(x, y)
				local item = vend and context.Items[vend.id]
				local price = item and item.kind == "seed" and Price.prices[item.name]
				if not price or (vend.cost == price.cost and vend.per == price.per) then continue end
				local d = (context.px - x - .5)^2 + (context.py - y - 1)^2
				if not distance or d < distance then
					distance = d
					best = {x=x, y=y, id=vend.id, tile=tile, key=key, price=price, prices=Price.prices}
				end
			end
		end
		return best
	end
	function Price.step()
		if Price.pending then return end
		if os.clock() >= (Price.checkAt or 0) and not Price.load() then return end
		if not Price.prices then Price.stop("muat file harga dashboard terlebih dahulu"); return end
		if Stock.busy() then Price.say("jeda selama fitur farm, SSP, surgery, atau pemulihan aktif"); return end
		local job = Stock.current()
		if not job then Price.say("menunggu karakter dan world siap"); return end
		job.gen = Price.gen
		if job.world.__HumanHubVendPending then return end
		local target = Price.target(job)
		if not target then
			if os.clock() >= (Price.showResultUntil or 0) then Price.say("aktif: harga vend mengikuti file dashboard; file diperiksa tiap 5 detik") end
			return
		end
		local pending = {done=false}
		Price.pending, job.world.__HumanHubVendPending = pending, pending
		Price.retry[target.key] = os.clock() + 5
		task.spawn(function()
			local ok, err = pcall(function()
				if not Price.valid(job) or Stock.busy() or Price.prices ~= target.prices
					or not job.world.atTile(target.x, target.y) or not job.world.vendOwner(target.x, target.y) then return end
				local vend = job.world.vends.get(target.x, target.y)
				if not vend or vend.id ~= target.id or not job.grid[target.y]
					or job.grid[target.y][target.x] ~= target.tile
					or (vend.cost == target.price.cost and vend.per == target.price.per) then return end
				pending.sent = true
				pending.success = job.world.vendCall("price", target.x, target.y, target.price.cost, target.price.per)
				if not pending.success then return end
				-- The price is replicated through VendChanged; wait briefly for confirmation.
				local untilUpdate = os.clock() + 3
				repeat
					local current = job.world.vends.get(target.x, target.y)
					if current and current.id == target.id and current.cost == target.price.cost and current.per == target.price.per then
						pending.verified = true; break
					end
					if not Price.valid(job) then break end
					task.wait(.05)
				until os.clock() >= untilUpdate
			end)
			pending.error = not ok and tostring(err) or nil
			pending.done = true
			if Price.pending == pending then Price.pending = nil end
			if job.world.__HumanHubVendPending == pending then job.world.__HumanHubVendPending = nil end
		end)
		local deadline = os.clock() + 15
		while not pending.done and os.clock() < deadline do
			task.wait(.05)
			if not Price.valid(job) then return end
		end
		if not Price.valid(job) then return end
		if not pending.done then Price.stop("server belum membalas harga; tunggu sebelum menyalakan kembali"); return end
		if pending.error then Price.stop("gagal mengubah harga: " .. pending.error); return end
		if pending.success then
			if not pending.verified then Price.stop("server menerima request; harga belum terkonfirmasi, periksa vend"); return end
			Price.changed += 1
			Price.showResultUntil = os.clock() + 4
			local text = target.price.cost == 1 and (target.price.per .. " seed/WL") or (target.price.cost .. " WL/seed")
			Price.say(string.format("%s -> %s (%d,%d) | %d vend diubah", target.price.name, text, target.x, target.y, Price.changed))
		elseif pending.sent then Price.say("vend menolak perubahan harga; mencoba lagi setelah jeda") end
	end
	function Price.start()
		if Price.running then return true end
		if Price.pending then Price.say("tunggu request harga sebelumnya selesai"); return false end
		if not Price.load() then return false end
		Price.gen += 1
		Price.running, Price.changed = true, 0
		local gen = Price.gen
		Price.say("Auto Change Price aktif")
		task.spawn(function()
			while not Hub.dead and Price.running and Price.gen == gen do
				local ok, err = pcall(Price.step)
				if not ok and Price.gen == gen then Price.stop("Auto Change Price berhenti: " .. tostring(err)) end
				task.wait(.25)
			end
		end)
		return true
	end
	Hub.onUnload(function() Price.stop("hub ditutup") end)
end

--// ===== 7g. AUTO BUY VEND =====
do
	local Buy = { running=false, gen=0, bought=0, spent=0, status="nonaktif" }
	Hub.vendBuy = Buy
	local Stock, Price = Hub.vendStock, Hub.vendPrice
	function Buy.say(message)
		if Buy.status == message then return end
		Buy.status = message
		if Buy.onStatus then pcall(Buy.onStatus, message) end
	end
	function Buy.stop(reason)
		Buy.running = false
		Buy.gen += 1
		Buy.say(reason or "Auto Buy dimatikan")
	end
	function Buy.balance(inv)
		-- The same currency denominations counted by the native vend purchase dialog.
		local total = 0
		for id, value in pairs({[242]=1, [1796]=100, [7188]=10000, [20049]=100000, [20050]=1000000}) do
			local n = inv:count(id)
			if type(n) ~= "number" or n ~= n or n < 0 or n % 1 ~= 0 or n > 200 then return nil end
			total += n * value
		end
		return total
	end
	function Buy.load()
		local filename = Price.filename
		local prices, reason, raw = Hub.readVendPrices(filename)
		if not prices then Buy.prices, Buy.raw = nil, nil; Buy.stop(reason); return false end
		if raw ~= Buy.raw or filename ~= Buy.filename then Buy.prices, Buy.raw = prices, raw end
		Buy.filename, Buy.checkAt = filename, os.clock() + 5
		return true
	end
	function Buy.valid(job)
		return Stock.valid(job, Buy)
	end
	function Buy.quote(job, x, y)
		local w, c = job.world, job.context
		local tile = job.grid[y] and job.grid[y][x]
		local machine = tile and c.Items[tile]
		if not machine or not machine.vend or machine.gemMachine or not w.atTile(x,y) or w.vendOwner(x,y) then return nil end
		local vend = w.vends.get(x,y)
		local item = vend and c.Items[vend.id]
		local ref = item and item.kind == "seed" and Buy.prices[item.name]
		if not ref or vend.shop or type(job.inv.room) ~= "function" then return nil end
		for _, n in ipairs({vend.cost, vend.per, vend.stock}) do
			if type(n) ~= "number" or n ~= n or n < 1 or n % 1 ~= 0 then return nil end
		end
		if type(vend.cost) ~= "number" or type(vend.per) ~= "number" or type(vend.stock) ~= "number"
			or vend.cost > 100000 or vend.per > 200 or vend.stock > 10398 then return nil end
		-- Require a discount of at least 25% of the reference WL per seed.
		-- Integer products include exactly 25% without boundary rounding in either unit.
		if 100 * vend.cost * ref.per > 75 * ref.cost * vend.per then return nil end
		local money, room, count = Buy.balance(job.inv), job.inv:room(vend.id), job.inv:count(vend.id)
		if not money or type(room) ~= "number" or room ~= room or room < 0 or room % 1 ~= 0
			or type(count) ~= "number" or count ~= count or count < 0 or count > 200 or count % 1 ~= 0 then return nil end
		local lots = math.min(math.floor(vend.stock / vend.per), math.floor(math.min(room, 200-count) / vend.per), math.floor(money / vend.cost))
		if lots < 1 then return nil end
		return {x=x, y=y, id=vend.id, tile=tile, name=item.name, cost=vend.cost, per=vend.per,
			amount=lots*vend.per, payment=lots*vend.cost, count=count, money=money,
			prices=Buy.prices, filename=Buy.filename, key=x..","..y}
	end
	function Buy.target(job)
		if Buy.retryWorld ~= job.world or Buy.retryName ~= job.name or Buy.retryEntering ~= job.entering then
			Buy.retryWorld, Buy.retryName, Buy.retryEntering = job.world, job.name, job.entering
			Buy.retry = {}
		end
		local best, distance
		for y=math.floor(job.context.py)-2,math.floor(job.context.py)+1 do
			for x=math.floor(job.context.px)-2,math.floor(job.context.px)+1 do
				if os.clock() < (Buy.retry[x..","..y] or 0) then continue end
				local quote = Buy.quote(job,x,y)
				if not quote then continue end
				local d=(job.context.px-x-.5)^2+(job.context.py-y-1)^2
				if not distance or d<distance then best,distance=quote,d end
			end
		end
		return best
	end
	function Buy.step()
		if Buy.pending then return end
		if (Buy.filename ~= Price.filename or os.clock() >= (Buy.checkAt or 0)) and not Buy.load() then return end
		if not Buy.prices then Buy.stop("muat file harga jualmu terlebih dahulu"); return end
		if Stock.busy() then Buy.say("jeda selama farm, SSP, surgery, atau pemulihan aktif"); return end
		local job = Stock.current()
		if not job then Buy.say("menunggu karakter dan world siap"); return end
		job.gen = Buy.gen
		if job.world.__HumanHubVendPending then return end
		local target=Buy.target(job)
		if not target then
			if os.clock() >= (Buy.showResultUntil or 0) then Buy.say("aktif: cari seed minimal 25% lebih murah; beli lot maksimal sesuai ruang, stok, dan saldo WL") end
			return
		end
		local pending={done=false}
		Buy.pending,job.world.__HumanHubVendPending=pending,pending
		Buy.retry[target.key]=os.clock()+5
		task.spawn(function()
			local ok,err=pcall(function()
				if not Buy.valid(job) or Stock.busy() or Buy.prices ~= target.prices or Price.filename ~= target.filename then return end
				local current=Buy.quote(job,target.x,target.y)
				if not current or current.id ~= target.id or current.tile ~= target.tile
					or current.cost ~= target.cost or current.per ~= target.per then return end
				-- Recalculate available lots immediately before sending, without increasing the original order.
				local amount=math.min(target.amount,current.amount)
				local payment=amount/current.per*current.cost
				pending.amount,pending.payment=amount,payment
				pending.sent=true
				-- Native quoted-price protection rejects an intervening server price change.
				pending.success=job.world.vendCall("buy",target.x,target.y,amount,{cost=current.cost,per=current.per})
				if pending.success then
					pending.verified=job.inv:count(target.id)==current.count+amount and Buy.balance(job.inv)==current.money-payment
				end
			end)
			pending.error=not ok and tostring(err) or nil
			pending.done=true
			if Buy.pending==pending then Buy.pending=nil end
			if job.world.__HumanHubVendPending==pending then job.world.__HumanHubVendPending=nil end
		end)
		local deadline=os.clock()+15
		while not pending.done and os.clock()<deadline do
			task.wait(.05)
			if not Buy.valid(job) then return end
		end
		if not Buy.valid(job) then return end
		if not pending.done then Buy.stop("server belum membalas pembelian; tunggu sebelum mengaktifkan lagi"); return end
		if pending.error then Buy.stop("Auto Buy gagal: "..pending.error); return end
		if pending.success then
			if not pending.verified then Buy.stop("pembelian diterima; perubahan backpack/saldo belum cocok, periksa sebelum lanjut"); return end
			Buy.bought+=pending.amount
			Buy.spent+=pending.payment
			Buy.showResultUntil=os.clock()+4
			Buy.say(string.format("beli %d %s seharga %d WL | total %d seed, %d WL",pending.amount,target.name,pending.payment,Buy.bought,Buy.spent))
		elseif pending.sent then Buy.say("pembelian ditolak atau harga berubah; mencoba lagi setelah jeda") end
	end
	function Buy.start()
		if Buy.running then return true end
		if Buy.pending then Buy.say("tunggu pembelian sebelumnya selesai"); return false end
		if not Buy.load() then return false end
		Buy.gen+=1
		Buy.running,Buy.bought,Buy.spent=true,0,0
		Buy.say("Auto Buy aktif: beli lot maksimal hanya jika minimal 25% lebih murah dari acuan")
		local gen=Buy.gen
		task.spawn(function()
			while not Hub.dead and Buy.running and Buy.gen==gen do
				local ok,err=pcall(Buy.step)
				if not ok and Buy.gen==gen then Buy.stop("Auto Buy berhenti: "..tostring(err)) end
				task.wait(.25)
			end
		end)
		return true
	end
	Hub.onUnload(function() Buy.stop("hub ditutup") end)
end

--// ===== 7h. AUTO COLLECT VEND WL =====
do
	local Collect={running=false,gen=0,collected=0,machines=0,status="nonaktif"}
	Hub.vendCollect=Collect
	local Stock=Hub.vendStock
	local currency={[242]=1,[1796]=100,[7188]=10000,[20049]=100000,[20050]=1000000}
	function Collect.say(message)
		if Collect.status==message then return end
		Collect.status=message
		if Collect.onStatus then pcall(Collect.onStatus,message) end
	end
	function Collect.stop(reason)
		Collect.running=false
		Collect.gen+=1
		Collect.say(reason or "Auto Collect WL dimatikan")
	end
	function Collect.valid(job)
		return Stock.valid(job,Collect)
	end
	function Collect.received(result)
		if type(result)~="table" then return nil end
		local total=0
		for _,entry in ipairs({{result.add or {},1},{result.remove or {},-1}}) do
			if type(entry[1])~="table" then return nil end
			for _,row in ipairs(entry[1]) do
				if type(row)~="table" or type(row[1])~="number" or type(row[2])~="number"
					or row[2]~=row[2] or row[2]<0 or row[2]%1~=0 or row[2]>1e12 then return nil end
				total+=(currency[row[1]] or 0)*row[2]*entry[2]
			end
		end
		return total
	end
	function Collect.quote(job,x,y)
		local w=job.world
		local tile=job.grid[y] and job.grid[y][x]
		local machine=tile and job.context.Items[tile]
		if not machine or not machine.vend or machine.gemMachine or not w.atTile(x,y) or not w.vendOwner(x,y) then return nil end
		local vend=w.vends.get(x,y)
		if not vend or vend.shop or type(vend.earned)~="number" or vend.earned~=vend.earned
			or vend.earned<1 or vend.earned%1~=0 or vend.earned>1e12 then return nil end
		return {x=x,y=y,tile=tile,earned=vend.earned,key=x..","..y}
	end
	function Collect.target(job)
		if Collect.retryWorld~=job.world or Collect.retryName~=job.name or Collect.retryEntering~=job.entering then
			Collect.retryWorld,Collect.retryName,Collect.retryEntering=job.world,job.name,job.entering
			Collect.retry={}
		end
		local best,distance
		for y=math.floor(job.context.py)-2,math.floor(job.context.py)+1 do
			for x=math.floor(job.context.px)-2,math.floor(job.context.px)+1 do
				if os.clock()<(Collect.retry[x..","..y] or 0) then continue end
				local quote=Collect.quote(job,x,y)
				if not quote then continue end
				local d=(job.context.px-x-.5)^2+(job.context.py-y-1)^2
				if not distance or d<distance then best,distance=quote,d end
			end
		end
		return best
	end
	function Collect.step()
		if Collect.pending then return end
		if Stock.busy() then Collect.say("jeda selama farm, SSP, surgery, atau pemulihan aktif");return end
		local job=Stock.current()
		if not job then Collect.say("menunggu karakter dan world siap");return end
		job.gen=Collect.gen
		if job.world.__HumanHubVendPending then return end
		local target=Collect.target(job)
		if not target then
			if os.clock()>=(Collect.showResultUntil or 0) then Collect.say("aktif: lewati vend milikmu yang memiliki hasil penjualan") end
			return
		end
		local pending={done=false}
		Collect.pending,job.world.__HumanHubVendPending=pending,pending
		Collect.retry[target.key]=os.clock()+5
		task.spawn(function()
			local ok,err=pcall(function()
				if not Collect.valid(job) or Stock.busy() then return end
				local current=Collect.quote(job,target.x,target.y)
				if not current or current.tile~=target.tile then return end
				local before=Hub.vendBuy.balance(job.inv)
				if not before then error("saldo backpack belum bisa dibaca",0) end
				pending.sent=true
				local success,result=job.world.vendCall("withdraw",target.x,target.y)
				pending.success=success
				if not success then return end
				-- Native vendCall applies the ACK once, including denomination conversions.
				local received=Collect.received(result)
				local after=Hub.vendBuy.balance(job.inv)
				pending.amount=received
				pending.verified=received and received>0 and after and after-before==received
				if not pending.verified then return end
				-- Wait for earned to refresh so the next tick cannot withdraw a stale balance.
				local untilUpdate=os.clock()+3
				repeat
					local vend=job.world.vends.get(target.x,target.y)
					if vend and type(vend.earned)=="number" and vend.earned~=current.earned then pending.synced=true;break end
					if not Collect.valid(job) then break end
					task.wait(.05)
				until os.clock()>=untilUpdate
			end)
			pending.error=not ok and tostring(err) or nil
			pending.done=true
			if Collect.pending==pending then Collect.pending=nil end
			if job.world.__HumanHubVendPending==pending then job.world.__HumanHubVendPending=nil end
		end)
		local deadline=os.clock()+15
		while not pending.done and os.clock()<deadline do
			task.wait(.05)
			if not Collect.valid(job) then return end
		end
		if not Collect.valid(job) then return end
		if not pending.done then Collect.stop("server belum membalas penarikan; tunggu sebelum mengaktifkan lagi");return end
		if pending.error then Collect.stop("Auto Collect WL gagal: "..pending.error);return end
		if pending.success then
			if not pending.verified then Collect.stop("penarikan diterima; saldo backpack belum cocok, periksa sebelum lanjut");return end
			Collect.collected+=pending.amount
			Collect.machines+=1
			if not pending.synced then Collect.stop("WL masuk; saldo vend belum diperbarui, periksa sebelum lanjut");return end
			Collect.showResultUntil=os.clock()+4
			Collect.say(string.format("+%d WL dari vend (%d,%d) | total %d WL dari %d vend",pending.amount,target.x,target.y,Collect.collected,Collect.machines))
		elseif pending.sent then Collect.say("penarikan ditolak; periksa ruang backpack, mencoba lagi setelah jeda") end
	end
	function Collect.start()
		if Collect.running then return true end
		if Collect.pending then Collect.say("tunggu penarikan sebelumnya selesai");return false end
		Collect.gen+=1
		Collect.running,Collect.collected,Collect.machines=true,0,0
		Collect.say("Auto Collect WL aktif")
		local gen=Collect.gen
		task.spawn(function()
			while not Hub.dead and Collect.running and Collect.gen==gen do
				local ok,err=pcall(Collect.step)
				if not ok and Collect.gen==gen then Collect.stop("Auto Collect WL berhenti: "..tostring(err)) end
				task.wait(.25)
			end
		end)
		return true
	end
	Hub.onUnload(function() Collect.stop("hub ditutup") end)
end

--// ===== 8. UI (WindUI) =====
local WINDUI_URL = "https://github.com/Footagesus/WindUI/releases/latest/download/main.lua"
local WINDUI_CACHE = "HumanHub_WindUI.lua"

-- Sumber WindUI diambil sekali lalu disimpan di workspace executor. Kalau
-- GitHub lambat / diblokir, cache dipakai supaya window tetap muncul dan
-- script tidak menggantung menunggu HttpGet.
local function windUISource()
	if type(readfile) == "function" then
		local ok, cached = pcall(readfile, WINDUI_CACHE)
		if ok and type(cached) == "string" and #cached > 5000 then
			return cached, "cache"
		end
	end
	local got, done = nil, false
	task.spawn(function()
		local ok, body = pcall(function()
			return game:HttpGet(WINDUI_URL)
		end)
		if ok and type(body) == "string" and #body > 5000 then
			got = body
		end
		done = true
	end)
	local deadline = os.clock() + 20
	while not done and os.clock() < deadline do
		if Hub.dead then
			return nil, "batal"
		end
		task.wait(0.1)
	end
	if got and type(writefile) == "function" then
		pcall(writefile, WINDUI_CACHE, got)
	end
	return got, got and "unduh" or nil
end

local okLoad, WindUI = pcall(function()
	local src, from = windUISource()
	if not src then
		error("sumber WindUI tidak tersedia (GitHub lambat/diblokir, cache belum ada)", 0)
	end
	log("WindUI dari " .. tostring(from) .. " (" .. tostring(#src) .. " byte)")
	local fn, err = loadstring(src)
	if not fn then
		error("compile WindUI gagal: " .. tostring(err), 0)
	end
	return fn()
end)
if not okLoad or not WindUI then
	warn("[HumanHub] WindUI gagal dimuat, coba sekali lagi: " .. tostring(WindUI))
	if Hub.dead then
		return
	end
	-- WindUI kadang gagal sekali tepat setelah sisa GUI run lama dihapus
	-- (cloneref nil). Percobaan kedua hampir selalu berhasil.
	task.wait(0.2)
	-- Percobaan pertama bisa meninggalkan ScreenGui setengah jadi; hapus dulu
	-- supaya percobaan kedua tidak menumpuk dua window.
	pcall(function()
		local root = (gethui and gethui()) or game:GetService("CoreGui")
		for _, c in ipairs(root:GetChildren()) do
			if c.Name == "WindUI" then
				c:Destroy()
			end
		end
	end)
	okLoad, WindUI = pcall(function()
		local src = windUISource()
		if not src then
			error("sumber WindUI tidak tersedia", 0)
		end
		local fn, err = loadstring(src)
		if not fn then
			error("compile WindUI gagal: " .. tostring(err), 0)
		end
		return fn()
	end)
end
if not okLoad or not WindUI then
	warn("[HumanHub] gagal memuat WindUI: " .. tostring(WindUI))
	return
end

-- Instance ini bisa dimatikan reload lain saat masih menunggu/ memuat WindUI.
-- Tanpa cek ini, startup zombie lanjut membuat window kedua.
if Hub.dead then
	return
end

--// ===== 7b. STATUS KE DISCORD =====
-- Modul ini hanya MEMBACA keadaan hub lalu mengirimnya ke webhook Discord.
-- Alur factory tidak diubah. Satu akun = satu pesan yang diedit ulang tiap
-- interval, supaya tidak kena rate limit ketika bot lebih dari satu.
local Discord = {
	enabled = false,
	url = "",
	interval = 60,
	messageId = nil,
	failures = 0,
	lastPush = 0,
	status = "belum aktif",
	file = nil,
	startedAt = os.clock(),
	pushing = false,
}

local function discordRequester()
	local g = type(getgenv) == "function" and getgenv() or _G
	if type(g) ~= "table" then
		g = _G
	end
	local syn = g.syn
	local fn = (type(syn) == "table" and syn.request)
		or g.http_request
		or (type(g.http) == "table" and g.http.request)
		or g.request
	if type(fn) == "function" then
		return fn
	end
	return nil
end

function Discord.available()
	return discordRequester() ~= nil
end

local function discordFileRead(name)
	if type(readfile) ~= "function" then
		return nil
	end
	local ok, data = pcall(readfile, name)
	if ok and type(data) == "string" then
		return data
	end
	return nil
end

local function discordFileWrite(name, data)
	if type(writefile) ~= "function" then
		return false
	end
	return (pcall(writefile, name, data))
end

local function discordAccountFile()
	-- Satu PC bisa menjalankan beberapa akun dengan executor yang sama, jadi
	-- berkas konfigurasi dipisah per UserId. Tanpa ini dua bot berbagi satu
	-- messageId dan saling menimpa pesan Discord satu sama lain.
	local player = Players.LocalPlayer
	local uid = player and tonumber(player.UserId)
	if uid and uid > 0 then
		return string.format("HumanHubDiscord_%d.txt", uid)
	end
	return "HumanHubDiscord.txt"
end

local function discordSaveConfig()
	Discord.file = Discord.file or discordAccountFile()
	discordFileWrite(Discord.file, table.concat({
		"url=" .. tostring(Discord.url or ""),
		"interval=" .. tostring(math.floor(tonumber(Discord.interval) or 60)),
		"on=" .. (Discord.enabled and "1" or "0"),
		"msgid=" .. tostring(Discord.messageId or ""),
	}, "\n"))
end

local function discordLoadConfig()
	Discord.file = Discord.file or discordAccountFile()
	local text = discordFileRead(Discord.file)
	local migrated = false
	if not text and Discord.file ~= "HumanHubDiscord.txt" then
		-- Pindahkan pengaturan dari berkas lama (satu berkas untuk semua akun).
		text = discordFileRead("HumanHubDiscord.txt")
		migrated = text ~= nil
	end
	if not text then
		return
	end
	for line in text:gmatch("[^\r\n]+") do
		local key, value = line:match("^(%w+)=(.*)$")
		if key == "url" then
			Discord.url = value
		elseif key == "interval" then
			Discord.interval = math.clamp(tonumber(value) or 60, 30, 900)
		elseif key == "on" then
			Discord.enabled = value == "1"
		elseif key == "msgid" then
			Discord.messageId = (value ~= "") and value or nil
		end
	end
	if migrated then
		discordSaveConfig()
	end
end

-- Encoder JSON kecil: cukup untuk payload webhook (string, angka, boolean,
-- array, objek). Tidak butuh library luar.
local function jsonEncode(value)
	local out = {}
	local function esc(s)
		s = tostring(s)
		return (s:gsub('[%z\1-\31\\"]', function(c)
			if c == '"' then return '\\"' end
			if c == "\\" then return "\\\\" end
			if c == "\n" then return "\\n" end
			if c == "\r" then return "\\r" end
			if c == "\t" then return "\\t" end
			return string.format("\\u%04x", c:byte())
		end))
	end
	local function enc(v)
		local t = type(v)
		if t == "nil" then
			out[#out + 1] = "null"
		elseif t == "boolean" then
			out[#out + 1] = v and "true" or "false"
		elseif t == "number" then
			if v ~= v or v == math.huge or v == -math.huge then
				out[#out + 1] = "0"
			else
				out[#out + 1] = string.format("%.14g", v)
			end
		elseif t == "string" then
			out[#out + 1] = '"' .. esc(v) .. '"'
		elseif t == "table" then
			local count, isArray = 0, true
			for k in pairs(v) do
				count += 1
				if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then
					isArray = false
					break
				end
			end
			if count == 0 then
				out[#out + 1] = "{}"
			elseif isArray then
				out[#out + 1] = "["
				for i = 1, count do
					if i > 1 then out[#out + 1] = "," end
					enc(v[i])
				end
				out[#out + 1] = "]"
			else
				out[#out + 1] = "{"
				local first = true
				for k, val in pairs(v) do
					if not first then out[#out + 1] = "," end
					first = false
					out[#out + 1] = '"' .. esc(tostring(k)) .. '":'
					enc(val)
				end
				out[#out + 1] = "}"
			end
		end
	end
	enc(value)
	return table.concat(out)
end

local function discordCall(method, url, body)
	local fn = discordRequester()
	if not fn then
		return nil, "executor tidak punya request/http_request (POST)"
	end
	local opts = { Url = url, Method = method, Headers = { ["Content-Type"] = "application/json" } }
	if body then
		opts.Body = body
	end
	local ok, res = pcall(fn, opts)
	if not ok then
		return nil, tostring(res)
	end
	if type(res) ~= "table" then
		return nil, "balasan executor tidak valid"
	end
	return {
		code = tonumber(res.StatusCode or res.status or res.Status) or 0,
		body = tostring(res.Body or res.body or ""),
	}
end

local function discordCount(itemId)
	local inv = Bind.inv
	if not inv or type(inv.count) ~= "function" or not itemId then
		return nil
	end
	local ok, value = pcall(inv.count, inv, itemId)
	return ok and tonumber(value) or nil
end

local function discordSnapshot()
	local state = Bind.state()
	local running = Factory.running == true
	local status = tostring(Factory.status or "-")
	local floorY = state and math.floor(state.y - 0.0001) or nil
	local player = Players.LocalPlayer
	local name = "bot"
	if player then
		name = string.format("%s (@%s)", tostring(player.DisplayName), tostring(player.Name))
	end
	local seedCount = discordCount(Factory.seedId)
	local cropCount = discordCount(Factory.baseId)
	local gems = discordCount(112)
	local lower = status:lower()
	local color = 3066993
	if not running then
		color = 15158332
	elseif lower:find("penuh", 1, true) or lower:find("menunggu", 1, true) then
		color = 15105570
	end
	local okFps, fps = pcall(function()
		return workspace:GetRealPhysicsFPS()
	end)
	local fields = {
		{ name = "Status", value = status:sub(1, 1000), inline = false },
		{ name = "Fase", value = tostring(Factory.phase or "-"), inline = true },
		{ name = "Lantai", value = floorY and tostring(floorY) or "-", inline = true },
		{ name = "World", value = Bind.W and tostring(Bind.W.name) or "-", inline = true },
		{ name = "Panen", value = tostring(Factory.harvested or 0), inline = true },
		{ name = "Tanam", value = tostring(Factory.planted or 0), inline = true },
		{ name = "PNB", value = tostring(Factory.pnb or 0), inline = true },
		{
			name = "Seed " .. tostring(Factory.seedName or Factory.seedId or "-"),
			value = seedCount and (seedCount .. "/200") or "-",
			inline = true,
		},
		{
			name = "Hasil panen",
			value = cropCount and (cropCount .. "/200") or "-",
			inline = true,
		},
		{
			name = "Gems",
			value = gems and tostring(gems) or "-",
			inline = true,
		},
		{
			name = "Quest",
			value = tostring((Quest and Quest.status) or "-"):sub(1, 300),
			inline = true,
		},
		{
			name = "Uptime",
			value = string.format("%d menit", math.floor((os.clock() - Discord.startedAt) / 60)),
			inline = true,
		},
		{
			name = "FPS",
			value = okFps and tostring(math.floor((tonumber(fps) or 0) + 0.5)) or "-",
			inline = true,
		},
	}
	return { name = name, status = status, running = running, color = color, fields = fields, floorY = floorY }
end

local function discordPayload()
	local snap = discordSnapshot()
	local payload = {
		username = "HumanHub • " .. tostring(Players.LocalPlayer and Players.LocalPlayer.Name or "bot"),
		embeds = {
			{
				title = string.format("%s • %s Y=%s", snap.name,
					tostring(Bind.W and Bind.W.name or "-"), tostring(snap.floorY or "-")),
				description = "Diperbarui " .. os.date("!%H:%M:%SZ") .. " UTC",
				color = snap.color,
				fields = snap.fields,
				footer = { text = "HumanHub v" .. tostring(Hub.version) },
			},
		},
	}
	return jsonEncode(payload), snap
end
-- Untuk uji/debug: hasilkan JSON yang akan dikirim tanpa mengirim.
Discord.payloadJson = discordPayload

function Discord.push()
	if Discord.pushing then
		return false, "masih mengirim"
	end
	if not Discord.enabled then
		return false, "nonaktif"
	end
	local url = (Discord.url or ""):gsub("%s+", "")
	if not (url:match("^https://discord%.com/api/webhooks/") or url:match("^https://discordapp%.com/api/webhooks/")) then
		Discord.status = "URL webhook belum benar"
		return false, Discord.status
	end
	Discord.pushing = true
	local body = discordPayload()
	local res, err
	if Discord.messageId then
		res, err = discordCall("PATCH", url .. "/messages/" .. Discord.messageId, body)
		if res and res.code == 404 then
			-- Pesan lama sudah dihapus: buat pesan baru.
			Discord.messageId = nil
			res, err = discordCall("POST", url .. "?wait=true", body)
		end
	else
		res, err = discordCall("POST", url .. "?wait=true", body)
	end
	Discord.pushing = false
	if not res then
		Discord.failures += 1
		Discord.status = "gagal kirim: " .. tostring(err)
		if Discord.failures >= 5 then
			Discord.enabled = false
			Discord.status = "dimatikan otomatis setelah 5x gagal: " .. tostring(err)
			discordSaveConfig()
		end
		return false, Discord.status
	end
	if res.code == 429 then
		local retry = tonumber(res.body:match('"retry_after"%s*:%s*([%d%.]+)')) or 5
		Discord.interval = math.clamp(math.ceil(retry) + 5, 30, 900)
		Discord.status = string.format("kena rate limit; interval jadi %d dtk", Discord.interval)
		discordSaveConfig()
		return false, Discord.status
	end
	if res.code >= 400 then
		Discord.failures += 1
		Discord.status = string.format("Discord menolak (%d)", res.code)
		if res.code == 400 or res.code == 401 or res.code == 403 then
			Discord.enabled = false
			Discord.status = string.format("webhook ditolak (%d); periksa URL", res.code)
			discordSaveConfig()
		end
		return false, Discord.status
	end
	if not Discord.messageId then
		local id = res.body:match('"id"%s*:%s*"(%d+)"')
		if id then
			Discord.messageId = id
			discordSaveConfig()
		end
	end
	Discord.failures = 0
	Discord.lastPush = os.clock()
	Discord.status = "terkirim " .. os.date("!%H:%M:%SZ")
	return true, Discord.status
end

function Discord.start()
	if not Discord.file then
		discordLoadConfig()
	end
	Discord.status = Discord.available()
		and (Discord.enabled and "aktif" or "nonaktif")
		or "executor tidak mendukung POST (request)"
	task.spawn(function()
		while not Hub.dead do
			if Discord.enabled then
				local ok, err = pcall(Discord.push)
				if not ok then
					Discord.status = "error: " .. tostring(err)
				end
			end
			task.wait(math.clamp(tonumber(Discord.interval) or 60, 30, 900))
		end
	end)
end

-- Sisa run lama sudah dibersihkan di bagian atas file, sebelum WindUI dimuat.
-- Jangan hapus ScreenGui "WindUI" setelah CreateWindow: WindUI memakai
-- container itu untuk tab, dan menghapusnya membuat Tab() error
-- ("Frame is not a valid member of ScrollingFrame").
local Window = WindUI:CreateWindow({
	Title = "Human Hub",
	Author = "Dirt Farm + PNB + Auto Factory",
	Icon = "person-standing",
	Size = UDim2.fromOffset(560, 460),
	AutoScale = false,
	Theme = "Dark",
	ToggleKey = Enum.KeyCode.RightShift,
})
Hub.Window = Window
Hub.claimGui()

-- The viewport can be temporarily tiny while the Roblox window is reopening.
do
	local viewportConnection
	local lastViewport
	local function fitWindow()
		local camera = workspace.CurrentCamera
		if not camera or Hub.dead or Window.IsFullscreen then return end
		local viewport = camera.ViewportSize
		if viewport.X < 320 or viewport.Y < 240 or viewport == lastViewport then return end
		lastViewport = viewport
		-- WindUI sections remember the scale that was active when their tabs were created.
		-- Resize the window itself so their header and content use the same units.
		local bounds = UDim2.fromOffset(math.min(560, viewport.X - 16), math.min(460, viewport.Y - 16))
		if Window.Size ~= bounds then
			Window:SetSize(bounds)
		end
	end
	local function watchCamera()
		if viewportConnection then viewportConnection:Disconnect() end
		local camera = workspace.CurrentCamera
		if camera then
			viewportConnection = camera:GetPropertyChangedSignal("ViewportSize"):Connect(fitWindow)
			fitWindow()
		end
	end
	Hub.keep(workspace:GetPropertyChangedSignal("CurrentCamera"):Connect(watchCamera))
	Hub.keep(game:GetService("UserInputService").WindowFocused:Connect(fitWindow))
	Hub.onUnload(function()
		if viewportConnection then viewportConnection:Disconnect() end
	end)
	watchCamera()
end

--// ===== 8a. MALADY AMAN =====
-- Malady.count hanya menghitung aktivitas ketika belum ada malady aktif.
-- Grumbleteeth mengubah chat; Broken Heart memengaruhi surgery. Keduanya
-- dapat dipertahankan selama farming tanpa mengurangi gem atau daya pukul.
do
	local Anti = { running = false, gen = 0, sent = 0, sequence = 0, interval = 6, nextSend = 0,
		lastDelay = nil, recentChats = {}, lastMessage = nil, status = "nonaktif", pending = nil, onStatus = nil }
	Hub.malady = Anti
	local names = { chat = "Grumbleteeth", surgery = "Broken Heart", punch = "Torn Punching Muscle",
		gem = "Gem Cuts", jump = "Chicken Feet" }
	local wordBank = { "awan", "bambu", "bantal", "bintang", "bola", "buku", "daun", "gelas",
		"hujan", "ikan", "jalan", "jendela", "kapal", "kertas", "kopi", "kursi", "langit", "lampu",
		"laut", "meja", "mobil", "pagi", "pohon", "pintu", "roda", "rumput", "sepatu", "senja",
		"sungai", "tas", "teh", "tikar", "topi", "kaca", "pasir", "payung", "roti", "kunci" }
	local chatService = game:GetService("TextChatService")
	-- Catat kiriman manual juga agar auto chat ikut menunggu setelah pemain
	-- mengetik cepat. Simpan empat waktu terakhir saja, tanpa menyimpan teks.
	Hub.keep(chatService.SendingMessage:Connect(function()
		if #Anti.recentChats == 4 then table.remove(Anti.recentChats, 1) end
		table.insert(Anti.recentChats, os.clock())
	end))

	function Anti.randomDelay()
		Anti.lastDelay = math.random(1, Anti.interval)
		return Anti.lastDelay
	end
	function Anti.readyAt()
		-- Batas ritme internal untuk meratakan burst; hasil server tetap
		-- diperiksa karena batas chat dapat berbeda antar-client/sesi.
		local ready = Anti.nextSend
		if #Anti.recentChats == 4 then ready = math.max(ready, Anti.recentChats[1] + 12) end
		return ready
	end

	function Anti.randomMessage()
		local pool = table.clone(wordBank)
		local words = {}
		local count = math.random(4, 7)
		for i = 1, count do
			local pick = math.random(i, #pool)
			pool[i], pool[pick] = pool[pick], pool[i]
			words[i] = pool[i]
		end
		local text = table.concat(words, " ")
		if text == Anti.lastMessage then
			words[count] = pool[count + 1]
			text = table.concat(words, " ")
		end
		Anti.lastMessage = text
		return text
	end

	function Anti.current()
		local player = Players.LocalPlayer
		if not player then return nil, 0 end
		local key = player:GetAttribute("Malady")
		local expires = tonumber(player:GetAttribute("MaladyUntil")) or 0
		if type(key) ~= "string" or key == "" or expires <= os.time() then return nil, 0 end
		return key, expires - os.time()
	end
	function Anti.safe(key)
		return key == "chat" or key == "surgery"
	end
	function Anti.say(message)
		if Anti.status == message then return end
		Anti.status = message
		if Anti.onStatus then pcall(Anti.onStatus, message) end
	end
	function Anti.busy()
		return Farm.running or PNB.running or Factory.running or Surgery.running
			or (Hub.ssp and Hub.ssp.running) == true
	end
	function Anti.clearPending()
		local pending = Anti.pending
		Anti.pending = nil
		if pending and pending.connection then pending.connection:Disconnect() end
		if pending and pending.thread and not pending.done then pcall(task.cancel, pending.thread) end
	end
	function Anti.stop(reason)
		Anti.running = false
		Anti.gen += 1
		Anti.clearPending()
		Anti.say(reason or "pencarian dihentikan")
		if Anti.onStatus then pcall(Anti.onStatus, Anti.status) end
	end
	function Anti.valid(gen)
		local W = Bind.W
		return not Hub.dead and Anti.running and Anti.gen == gen and W == Anti.world
			and W.name == Anti.worldName and W.fg == Anti.grid and not worldPickerVisible()
	end
	function Anti.channel()
		local channels = game:GetService("TextChatService"):FindFirstChild("WorldChannels")
		local channel = channels and channels:FindFirstChild(Anti.worldName)
		if channel and channel:IsA("TextChannel") then return channel end
		return nil
	end
	function Anti.step(gen)
		if not Anti.valid(gen) then
			Anti.stop("pencarian dihentikan karena world berubah")
			return
		end
		local key, remaining = Anti.current()
		if Anti.safe(key) then
			Anti.stop(string.format("Siap farming: %s aktif, sisa %s. Chat otomatis berhenti.", names[key], questDuration(remaining)))
			return
		end
		if Anti.busy() then
			Anti.stop("pencarian dihentikan; matikan farming, Auto Open SSP, dan Auto Surgery saat mencari")
			return
		end
		if key then
			Anti.say(string.format("Menunggu %s hilang atau disembuhkan (%s). Malady aktif belum bisa diganti.", names[key] or key, questDuration(remaining)))
			return
		end
		local player = Players.LocalPlayer
		for _, attr in ipairs({ "MutedUntil", "TapedUntil" }) do
			if (tonumber(player:GetAttribute(attr)) or 0) > os.time() then
				Anti.say("menunggu mute/tape berakhir agar chat dapat dikirim")
				return
			end
		end
		if (tonumber(player:GetAttribute("RecoveringUntil")) or 0) > os.time() then
			Anti.say("menunggu Recovering selesai agar aktivitas dihitung untuk malady")
			return
		end
		local pending = Anti.pending
		if pending then
			-- SendAsync dapat mengembalikan pesan lokal berstatus Sending.
			-- Hasil akhir datang melalui MessageReceived atau perubahan Status.
			if pending.done and pending.ok and pending.result and not pending.received then
				pending.status = pending.result.Status
			end
			if not pending.done then
				if os.clock() - pending.at > 15 then Anti.stop("pencarian dihentikan: chat tidak membalas") end
				return
			end
			if pending.ok and pending.status == Enum.TextChatMessageStatus.Sending then
				if os.clock() - pending.at > 15 then
					Anti.stop("pencarian dihentikan: konfirmasi chat belum diterima")
				else
					Anti.say("menunggu konfirmasi chat dari game")
				end
				return
			end
			Anti.clearPending()
			if not pending.ok then
				Anti.stop("chat gagal: " .. tostring(pending.error))
				return
			end
			if pending.status == Enum.TextChatMessageStatus.Floodchecked then
				Anti.nextSend = os.clock() + 30
				Anti.say("chat dibatasi game; menunggu 30 detik")
				return
			end
			if pending.status ~= Enum.TextChatMessageStatus.Success then
				Anti.stop("chat ditolak game: " .. tostring(pending.status))
				return
			end
			Anti.sent += 1
			Anti.nextSend = math.max(os.clock(), pending.at + Anti.randomDelay())
			Anti.say(string.format("Mencari Grumbleteeth: %d chat terkirim. Peluang acak setelah ambang chat game.", Anti.sent))
			return
		end
		if os.clock() < Anti.readyAt() then return end
		local state = Bind.state()
		local channel = Anti.channel()
		if not state or state.active ~= true or state.dead or not channel then
			Anti.say("menunggu pemain dan channel chat world siap")
			return
		end
		-- Pakai TextChannel world yang sama dengan ChatUI.send bawaan game.
		-- Satu kiriman menunggu hasil sebelum ada kiriman berikutnya.
		Anti.sequence += 1
		pending = { at = os.clock(), done = false, text = Anti.randomMessage(),
			tag = "HumanHubMalady_" .. HUB_TOKEN .. "_" .. tostring(Anti.gen) .. "_" .. tostring(Anti.sequence) }
		Anti.pending = pending
		pending.connection = game:GetService("TextChatService").MessageReceived:Connect(function(message)
			if Anti.pending ~= pending or not Anti.valid(gen) then return end
			if message.TextSource and message.TextSource.UserId ~= player.UserId then return end
			if message.TextChannel and message.TextChannel ~= channel then return end
			local matches = message.Metadata == pending.tag
				or (pending.id ~= nil and pending.id ~= "" and message.MessageId == pending.id)
			if not matches or message.Status == Enum.TextChatMessageStatus.Sending then return end
			pending.status, pending.received = message.Status, true
		end)
		pending.thread = task.spawn(function()
			local active = Anti.current()
			if not Anti.valid(gen) or Anti.busy() or active or Anti.channel() ~= channel then
				pending.ok, pending.error, pending.done = false, "kondisi pemain berubah", true
				return
			end
			local ok, result = pcall(channel.SendAsync, channel, pending.text, pending.tag)
			pending.ok = ok
			if ok then
				pending.result = result
				pending.id = result and result.MessageId
				if not pending.received then pending.status = result and result.Status end
			else
				pending.error = tostring(result)
			end
			pending.done = true
		end)
	end
	function Anti.start()
		if Anti.running then return true end
		if Hub.dead then return false end
		local key, remaining = Anti.current()
		if Anti.safe(key) then
			Anti.say(string.format("Siap farming: %s aktif, sisa %s.", names[key], questDuration(remaining)))
			return true
		end
		if Anti.busy() then
			Anti.say("matikan farming, Auto Open SSP, dan Auto Surgery sebelum mencari Grumbleteeth")
			return false
		end
		Bind.resolve()
		local W, state = Bind.W, Bind.state()
		if not W or type(W.name) ~= "string" or W.name == "" or not state or not state.active or state.dead or worldPickerVisible() then
			Anti.say("masuk world dan tunggu karakter siap terlebih dahulu")
			return false
		end
		Anti.world, Anti.worldName, Anti.grid = W, W.name, W.fg
		Anti.running = true
		Anti.gen += 1
		Anti.sent, Anti.nextSend = 0, 0
		Anti.say("mencari Grumbleteeth; chat dikirim ke world ini sampai malady aman aktif")
		local gen = Anti.gen
		task.spawn(function()
			while not Hub.dead and Anti.running and Anti.gen == gen do
				local ok, err = pcall(Anti.step, gen)
				if not ok and Anti.gen == gen then Anti.stop("pencarian gagal: " .. tostring(err)) end
				task.wait(0.25)
			end
		end)
		return true
	end
	Hub.onUnload(function() Anti.stop("hub ditutup") end)
end

--// ===== 8b. TAB =====
local pnbTab = Window:Tab({ Title = "Auto Farming", Icon = "blocks" })
local surgeryTab = Window:Tab({ Title = "Surgery", Icon = "heart-pulse" })
local guardTab = Window:Tab({ Title = "Penjaga World", Icon = "shield" })
local farmTab = Window:Tab({ Title = "Dirt Farm", Icon = "pickaxe" })
local moveTab = Window:Tab({ Title = "Gerak", Icon = "footprints" })
local infoTab = Window:Tab({ Title = "Info", Icon = "info" })

-- ---- Tab Anti Malady ----
do
	local Anti = Hub.malady
	local tab = Window:Tab({ Title = "Anti Malady", Icon = "shield-plus" })
	local section = tab:Section({ Title = "Malady Aman untuk Farming", Opened = true })
	section:Paragraph({
		Title = "Grumbleteeth / Broken Heart",
		Desc = "Satu malady aktif menghalangi malady lain. Grumbleteeth mengubah chat; Broken Heart memengaruhi surgery. Matikan farming selama mencari. Chat otomatis dikirim ke world ini sampai malady aman aktif. Setelah status Siap, aktifkan farming. Perlindungan berakhir saat malady habis atau disembuhkan.",
	})
	local status = section:Paragraph({ Title = "Status Malady Aman", Desc = Anti.status })
	local toggle
	local syncing = false
	Anti.onStatus = function(message)
		if status.SetDesc then pcall(status.SetDesc, status, message) end
		if toggle and toggle.Set and toggle.Value ~= Anti.running then
			syncing = true
			pcall(toggle.Set, toggle, Anti.running, false)
			syncing = false
		end
	end
	toggle = section:Toggle({
		Title = "Cari Malady Aman",
		Desc = "Kirim susunan kata acak secara berkala untuk mencari Grumbleteeth. Berhenti otomatis jika Grumbleteeth atau Broken Heart sudah aktif. Malady yang diperoleh tetap mengikuti peluang game.",
		Value = false,
		Callback = function(on)
			if syncing then return end
			if on then Anti.start() else Anti.stop("pencarian dihentikan manual") end
			Anti.onStatus(Anti.status)
		end,
	})
	section:Slider({
		Title = "Jeda acak 1 sampai (detik)",
		Desc = "Setiap kiriman memilih jeda baru. Ritme dibatasi 4 kiriman per 12 detik, termasuk chat manual. Jika game membatasi, tunggu lalu lanjut otomatis.",
		Value = { Min = 1, Max = 30, Default = Anti.interval },
		Step = 1,
		Callback = function(value) Anti.interval = math.clamp(math.floor(value), 1, 30) end,
	})
	section:Button({
		Title = "Cek malady sekarang",
		Callback = function()
			local key, remaining = Anti.current()
			local text = key and string.format("Malady %s, sisa %s. %s", key, questDuration(remaining),
				Anti.safe(key) and "Aman untuk farming gem dan blok." or "Tunggu hilang atau sembuhkan sebelum mencari Grumbleteeth.")
				or "Belum ada malady aktif."
			WindUI:Notify({ Title = "Malady", Content = text, Duration = 7 })
		end,
	})
end

-- ---- Tab Surgery ----
do
	local section = surgeryTab:Section({ Title = "Auto Surgery", Opened = true })
	section:Paragraph({
		Title = "Cara pakai",
		Desc = "Nyalakan Auto Surgery dan siapkan alat. Buka dialog Train-E atau Surg-E dengan wrench. Untuk pemain lain, tekan Perform Surgery sendiri. Auto Surgery kemudian menangani pasien yang kamu pilih.",
	})
	local toggle
	local status = section:Paragraph({ Title = "Status Surgery", Desc = Surgery.status })
	Surgery.onStatus = function(message)
		if status and status.SetDesc then pcall(status.SetDesc, status, message) end
		if toggle and toggle.Set and toggle.Value ~= Surgery.running then
			pcall(toggle.Set, toggle, Surgery.running, false)
		end
	end
	toggle = section:Toggle({
		Title = "Auto Surgery",
		Desc = "Utamakan kondisi darurat, lalu diagnosis dan tangani sesuai opsi pasien. Berhenti setelah 5 percobaan alat yang sama tanpa perbaikan. Matikan untuk jeda dan lanjut manual.",
		Value = false,
		Callback = function(on)
			if on then Surgery.start() else Surgery.stop("Auto Surgery dimatikan") end
			Surgery.onStatus(Surgery.status)
		end,
	})
end

-- ---- Tab SSP ----
do
	local SSP = Hub.ssp
	local sspTab = Window:Tab({ Title = "SSP", Icon = "package-open" })
	local section = sspTab:Section({ Title = "Auto Open SSP", Opened = true })
	section:Paragraph({
		Title = "Buka SSP dari backpack",
		Desc = "Berdiri di tumpukan SSP dan hadap ke tempat drop seed di tanah. Pack diambil ulang otomatis dan dibuka terus. Seed SSP yang mencapai 200 di-drop lebih dulu; saat slot jenis kurang, drop stack seed terkecil seperlunya. Jika SSP habis, tetap aktif menunggu refill.",
	})
	local status = section:Paragraph({ Title = "Status Open SSP", Desc = SSP.status })
	local toggle
	local statusLabel
	SSP.onStatus = function(message)
		if status.SetDesc then status:SetDesc(message) end
		if statusLabel and statusLabel.Parent then statusLabel.Text = message end
		if toggle and toggle.Set and toggle.Value ~= SSP.running then
			SSP.syncingUI = true
			pcall(toggle.Set, toggle, SSP.running, false)
			SSP.syncingUI = false
		end
	end
	toggle = section:Toggle({
		Title = "Auto Open SSP + Drop",
		Desc = "Pakai Small Seed Pack di backpack. Drop dilakukan mengikuti arah hadap pemain.",
		Value = false,
		Callback = function(on)
			if SSP.syncingUI then return end
			if on then SSP.start() else SSP.stop("Auto Open SSP dimatikan") end
			SSP.onStatus(SSP.status)
		end,
	})
	task.spawn(function()
		task.wait(0.5)
		local root = uiContainer()
		if root and not Hub.dead and Hub.findParagraphLabel then
			statusLabel = Hub.findParagraphLabel(root, "Status Open SSP")
			if statusLabel then statusLabel.Text = SSP.status end
		end
	end)
end

-- ---- Tab Auto Farming ----
local pnbSec = pnbTab:Section({ Title = "PNB (Place and Break)", Opened = true })
local pnbStatusPara
local pnbToggle

pnbSec:Paragraph({
	Title = "Cara pakai",
	Desc = "Pilih blok farmable atau MAGPLANT Remote yang terhubung ke blok farmable, lalu nyalakan PNB. Background dan blok non-solid dipasang di tile pemain. Blok solid dipasang di depan.",
})

pnbToggle = pnbSec:Toggle({
	Title = "PNB",
	Desc = "Otomatis memilih layer background atau foreground dari jenis item. Auto Collect aktif secara bawaan.",
	Value = false,
	Callback = function(on)
		if on then
			startPNB()
			if not PNB.running and pnbToggle and pnbToggle.Set then
				pcall(pnbToggle.Set, pnbToggle, false)
			end
		else
			PNB.stop("dimatikan dari toggle")
		end
	end,
})

pnbSec:Toggle({
	Title = "Auto Collect",
	Desc = "Item pada posisi pemain: ambil drop langsung. Blok solid di depan: dekati drop, ambil, lalu kembali jika inventory masih punya ruang.",
	Value = true,
	Callback = function(on)
		PNB.autoCollect = on
	end,
})

pnbStatusPara = pnbSec:Paragraph({ Title = "Status PNB", Desc = "idle" })

PNB.onStatus = function(message)
	if pnbStatusPara then
		if pnbStatusPara.SetDesc then
			pcall(pnbStatusPara.SetDesc, pnbStatusPara, message)
		elseif pnbStatusPara.SetTitle then
			pcall(pnbStatusPara.SetTitle, pnbStatusPara, "Status PNB: " .. message)
		end
	end
	if not PNB.running and pnbToggle and pnbToggle.Set then
		pcall(pnbToggle.Set, pnbToggle, false)
	end
end

-- ---- Auto Harvest / Auto Plant ----
local factorySec = pnbTab:Section({ Title = "Auto Harvest & Auto Plant", Opened = true })
factorySec:Paragraph({
	Title = "Cara kerja",
	Desc = "Pilih seed dari inventory. Factory panen, habiskan blok lewat PNB, lalu tanam. Jika tile tanam penuh, seed disimpan ke Display Box yang bisa dijangkau di world ini.",
})

local mobileSeedInput = game:GetService("UserInputService").TouchEnabled
local seedValues, seedByLabel = { "Pilih seed..." }, {}
if not mobileSeedInput then
	seedValues, seedByLabel = Factory.seedOptions(true)
end
local seedPlaceholder = "Pilih seed..."
Factory.seedId = nil
Factory.seedName = nil
local seedDropdown
if not mobileSeedInput then
	seedDropdown = factorySec:Dropdown({
		Title = "Pilih seed",
		Desc = "Pilih seed secara manual sebelum menyalakan fitur. Seed ini menentukan pohon yang dipanen dan ditanam.",
		Values = seedValues,
		Value = seedPlaceholder,
		Callback = function(label)
			local id = seedByLabel[label]
			if not id then return end
			if Factory.cycle and Factory.running and id ~= Factory.seedId then
				Factory.stop("seed berubah; nyalakan Auto Factory lagi")
			end
			Factory.seedId = id
			local def = id and selectedItemDefinition(id)
			Factory.seedName = def and def.name or nil
		end,
	})
end

local seedNameTyped = ""
local seedNameStatus = factorySec:Paragraph({
	Title = "Seed berdasarkan nama",
	Desc = "Ketik nama seed lalu tekan Pilih seed dari nama.",
})
local seedNameInput = factorySec:Input({
	Title = "Nama seed",
	Desc = "Contoh: Sugar Cane atau Sugar Cane Seed",
	Placeholder = "Nama seed di inventory...",
	Value = "",
	Type = "Input",
	Callback = function(value)
		seedNameTyped = tostring(value or "")
	end,
})

local function normalizedSeedName(value)
	local name = tostring(value or ""):lower():gsub("%s+", " ")
	name = name:gsub("^%s+", ""):gsub("%s+$", "")
	return name:gsub("%s+seed$", ""):gsub("%s+tree$", "")
end

local function currentSeedNameText()
	local typed = seedNameTyped
	if seedNameInput and type(seedNameInput.Value) == "string" and seedNameInput.Value ~= "" then
		typed = seedNameInput.Value
	end
	-- WindUI di mobile kadang belum memanggil Callback saat keyboard
	-- ditutup. Baca isi TextBox langsung ketika tombol/toggle ditekan.
	for _, root in ipairs({ uiRoot, Players.LocalPlayer and Players.LocalPlayer:FindFirstChild("PlayerGui") }) do
		if root then
			for _, child in ipairs(root:GetDescendants()) do
				if child:IsA("TextBox") and child.PlaceholderText == "Nama seed di inventory..." then
					return child.Text
				end
			end
		end
	end
	return typed
end

Factory.resolveSeedName = function()
	local query = normalizedSeedName(currentSeedNameText())
	if #query < 3 then
		return nil, "Ketik nama seed (minimal 3 huruf) sebelum menyalakan Factory."
	end
	if not Bind.inv then Bind.resolve(true) end
	local inv = Bind.inv
	if not inv then
		return nil, "Inventory game belum terbaca oleh executor. Bind inv=NIL; coba jalankan ulang script di world."
	end
	local items = findItemDB()
	if not items then
		return nil, "Data nama item belum terbaca oleh executor. Bind itemDB=NIL."
	end
	local exact, partial = {}, {}
	for id, def in pairs(items) do
		if type(id) == "number" and type(def) == "table" and def.kind == "seed" then
			local ok, count = pcall(inv.count, inv, id)
			if ok and (tonumber(count) or 0) > 0 then
				local key = normalizedSeedName(def.name)
				if key == query then
					table.insert(exact, { id = id, name = def.name, count = count })
				elseif key:find(query, 1, true) then
					table.insert(partial, { id = id, name = def.name, count = count })
				end
			end
		end
	end
	local matches = #exact > 0 and exact or partial
	if #matches ~= 1 then
		return nil, #matches == 0 and "Seed itu tidak ada di inventory."
			or "Nama cocok dengan beberapa seed; ketik nama lebih lengkap."
	end
	local selected = matches[1]
	if Factory.running and selected.id ~= Factory.seedId then
		Factory.stop("seed berubah; nyalakan Auto Factory lagi")
	end
	Factory.seedId, Factory.seedName = selected.id, selected.name
	if seedNameStatus and seedNameStatus.SetDesc then
		pcall(seedNameStatus.SetDesc, seedNameStatus,
			string.format("Dipilih: %s [#%d] x%d", selected.name, selected.id, selected.count))
	end
	return selected.id
end

factorySec:Button({
	Title = "Pilih seed dari nama",
	Desc = "Gunakan ini jika daftar seed terus memuat di Android.",
	Callback = function()
		local selected, reason = Factory.resolveSeedName()
		if selected then
			setFactoryStatus("Seed dipilih: " .. (Factory.seedName or tostring(selected)))
		else
			if seedNameStatus and seedNameStatus.SetDesc then
				pcall(seedNameStatus.SetDesc, seedNameStatus, reason)
			end
			setFactoryStatus(reason)
		end
	end,
})

local function refreshSeedDropdown(values, byLabel)
	if not seedDropdown then return end
	if not values then
		values, byLabel = Factory.seedOptions()
	end
	seedByLabel = byLabel
	local selected = seedPlaceholder
	for _, label in ipairs(values) do
		if Factory.seedId and byLabel[label] == Factory.seedId then
			selected = label
			break
		end
	end
	seedDropdown:Refresh(values)
	seedDropdown:Select(selected)
end

if seedDropdown then
	factorySec:Button({
		Title = "Refresh daftar seed",
		Desc = "Perbarui seed yang tersedia setelah inventory berubah.",
		Callback = function() refreshSeedDropdown() end,
	})
	task.spawn(function()
		for attempt = 1, 15 do
			task.wait(2)
			if _G.__HumanHub ~= Hub then return end
			local values, byLabel, ready = Factory.seedOptions()
			if ready or attempt == 15 then
				refreshSeedDropdown(values, byLabel)
				return
			end
		end
	end)
end

local harvestToggle, plantToggle, cycleToggle, clearTreeToggle
harvestToggle = factorySec:Toggle({
	Title = "Auto Harvest",
	Desc = "Panen pohon matang dari seed yang dipilih di seluruh world yang bisa dijangkau.",
	Value = false,
	Callback = function(on)
		if not Factory.syncingUI then
			Factory.setMode("harvest", on)
		end
	end,
})
plantToggle = factorySec:Toggle({
	Title = "Auto Plant",
	Desc = "Tanam seed pilihan di tile kosong berlantaikan solid. Jika seed habis, ambil seed yang sama dari drop di world lalu lanjut tanam.",
	Value = false,
	Callback = function(on)
		if not Factory.syncingUI then
			Factory.setMode("plant", on)
		end
	end,
})
cycleToggle = factorySec:Toggle({
	Title = "Auto Factory",
	Desc = "Urutan: harvest, PNB sampai blok habis, lalu plant. Jika tile tanam penuh, simpan seed ke Display Box di world ini. Berhenti otomatis saat Gem Cuts atau Torn Punching Muscle aktif.",
	Value = false,
	Callback = function(on)
		if not Factory.syncingUI then
			Factory.setMode("cycle", on)
		end
	end,
})
clearTreeToggle = factorySec:Toggle({
	Title = "Auto Clear Tree",
	Desc = "Opsi Auto Factory: panen, PNB, lalu simpan seed pilihan ke Display Box tanpa menanam ulang. Seed penuh disimpan lebih awal. Perlu Display Box yang bisa dijangkau.",
	Value = Factory.clearTree,
	Callback = function(on)
		if Factory.syncingUI then return end
		Factory.clearTree = on == true
		Factory.storeFail, Factory.storeRetryAt = nil, nil
		if Factory.running and Factory.cycle then
			if on and Factory.phase == "plant" then Factory.phase = "store" end
			if not on and Factory.phase == "store" then Factory.phase = "plant" end
		end
		local saved = Hub.recovery.read()
		if saved and saved.mode ~= "dirt" then
			saved.clearTree = Factory.clearTree
			if on and saved.phase == "plant" then saved.phase = "store" end
			if not on and saved.phase == "store" then saved.phase = "plant" end
			Hub.recovery.write(saved)
		end
	end,
})

-- Pecah scan UI panjang menjadi beberapa frame saat label belum terbentuk.
function Hub.findParagraphLabel(root, title)
	local queue, head = { root }, 1
	local sliceStarted = os.clock()
	while head <= #queue and not Hub.dead do
		local inst = queue[head]
		local children = inst:GetChildren()
		if inst.Name == "TitleFrame" then
			local foundTitle, body = false, nil
			for _, child in ipairs(children) do
				if child:IsA("TextLabel") then
					if tostring(child.Text) == title then foundTitle = true else body = body or child end
				end
			end
			if foundTitle and body then return body end
		end
		for _, child in ipairs(children) do queue[#queue + 1] = child end
		head += 1
		if head % 64 == 0 and os.clock() - sliceStarted >= 0.002 then
			task.wait()
			sliceStarted = os.clock()
		end
	end
	return nil
end

local factoryStatusPara = factorySec:Paragraph({ Title = "Status Harvest/Plant", Desc = "idle" })
local nextFactoryLayoutAt = 0
Factory.onStatus = function(message)
	-- Worker UI sudah menulis ke label; hindari layout/animation SetDesc
	-- berulang setiap blok saat paragrafnya sudah ditemukan.
	if Factory.statusLabel and Factory.statusLabel.Parent then return end
	local now = os.clock()
	if now < nextFactoryLayoutAt then return end
	nextFactoryLayoutAt = now + 1
	message = Factory.currentStatus and Factory.currentStatus() or message
	if factoryStatusPara then
		if factoryStatusPara.SetDesc then
			pcall(factoryStatusPara.SetDesc, factoryStatusPara, message)
		elseif factoryStatusPara.SetTitle then
			pcall(factoryStatusPara.SetTitle, factoryStatusPara, "Status Harvest/Plant: " .. message)
		end
	end
end

-- Status juga ditulis ke TextLabel paragraf oleh thread yang membuat UI.
-- Paragraph.SetDesc tidak selalu terlihat berubah saat dipanggil dari thread
-- factory, dan thread itu bisa punya capability berbeda.
do
	local root = (gethui and gethui()) or game:GetService("CoreGui")
	local function findStatusLabel(inst)
		return Hub.findParagraphLabel(inst, "Status Harvest/Plant")
	end
	Factory.statusLabel = findStatusLabel(root)
	task.spawn(function()
		local label = Factory.statusLabel
		local nextSearchAt = os.clock() + 5
		while _G.__HumanHub == Hub do
			task.wait(0.15)
			if (not label or not label.Parent) and os.clock() >= nextSearchAt then
				nextSearchAt = os.clock() + 5
				label = findStatusLabel(root)
				Factory.statusLabel = label
			end
			local message = Factory.currentStatus and Factory.currentStatus() or Factory.status
			if label and label.Parent and message and label.Text ~= message then
				local ok = pcall(function()
					label.Text = message
				end)
				if not ok then
					return
				end
			elseif (not label or not label.Parent) and Factory.running and Factory.statusMode and Factory.onStatus then
				-- Jika label belum ditemukan, fallback tetap maksimal 1 layout/dtk
				-- melalui pembatas Factory.onStatus, termasuk di tengah batch tanam.
				pcall(Factory.onStatus, message)
			end
		end
	end)
end
Factory.onMode = function()
	Factory.syncingUI = true
	if harvestToggle and harvestToggle.Set and harvestToggle.Value ~= Factory.harvest then
		pcall(harvestToggle.Set, harvestToggle, Factory.harvest, false)
	end
	if plantToggle and plantToggle.Set and plantToggle.Value ~= Factory.plant then
		pcall(plantToggle.Set, plantToggle, Factory.plant, false)
	end
	if cycleToggle and cycleToggle.Set and cycleToggle.Value ~= Factory.cycle then
		pcall(cycleToggle.Set, cycleToggle, Factory.cycle, false)
	end
	if clearTreeToggle and clearTreeToggle.Set and clearTreeToggle.Value ~= Factory.clearTree then
		pcall(clearTreeToggle.Set, clearTreeToggle, Factory.clearTree, false)
	end
	Factory.syncingUI = false
	if Factory.onCycleChanged then
		pcall(Factory.onCycleChanged, Factory.running and Factory.cycle)
	end
end

-- ---- Quest harian: ikut Auto Factory, tanpa toggle ----
-- Klaim berjalan otomatis selama Auto Factory menyala (dinyalakan/dihentikan
-- bersama factory di startFactory/Factory.stop). Di sini hanya statusnya.
local questStatusPara = factorySec:Paragraph({ Title = "Quest harian", Desc = "menunggu Auto Factory" })

-- Sama seperti status factory: tulis langsung ke TextLabel paragraf, karena
-- SetDesc dari thread lain tidak selalu memperbarui tampilan.
do
	local root = (gethui and gethui()) or game:GetService("CoreGui")
	local function findQuestLabel(inst)
		return Hub.findParagraphLabel(inst, "Quest harian")
	end
	Quest.statusLabel = findQuestLabel(root)
	task.spawn(function()
		local label = Quest.statusLabel
		local nextSearchAt = os.clock() + 5
		while _G.__HumanHub == Hub do
			task.wait(0.5)
			if (not label or not label.Parent) and os.clock() >= nextSearchAt then
				nextSearchAt = os.clock() + 5
				label = findQuestLabel(root)
				Quest.statusLabel = label
			end
			local message = Quest.status
			if label and label.Parent and message and label.Text ~= message then
				if not pcall(function()
					label.Text = message
				end) then
					return
				end
			end
		end
	end)
end

local function seedCountInDisplay(W, x, y, seedId)
	if not W.displays or type(W.displays.get) ~= "function" then return nil end
	local ok, contents = pcall(W.displays.get, x, y)
	if not ok then return nil end
	local count = 0
	if type(contents) == "table" then
		for _, entry in pairs(contents) do
			if type(entry) == "table" and entry[1] == seedId then
				count += tonumber(entry[2]) or 0
			end
		end
	end
	return count
end

-- Cari id item Display Box dari ItemDB (definisi item punya display = true),
-- bukan nomor id yang di-hardcode, supaya world dengan varian box lain tetap
-- terbaca. Id 1422 tetap dipakai sebagai cadangan bila ItemDB gagal dibaca.
local displayIdCache, displayIdDB
local function displayBoxIds()
	local db = findItemDB()
	if displayIdDB ~= db then
		displayIdDB, displayIdCache = db, { [1422] = true }
		if type(db) == "table" then
			for id, def in pairs(db) do
				if type(def) == "table" and def.display then
					displayIdCache[id] = true
				end
			end
		end
	end
	return displayIdCache
end

local function isDisplayBoxTile(id)
	return id ~= nil and id ~= 0 and displayBoxIds()[id] == true
end

-- Game menentukan box lewat displayHere(x): tile box harus di kolom titik
-- jatuh, dan barisnya sama dengan baris kaki pemain. Jadi bot harus berdiri
-- di tile SEBELAH box lalu menghadap box; berdiri di tile box sendiri tidak
-- akan pernah cocok. Fungsi ini mengembalikan x titik jatuh yang valid.
local function displayDropPoint(W, box)
	if type(W.displayHere) ~= "function" then return nil end
	local s = Bind.state()
	if not s then return nil end
	for _, delta in ipairs({ 0.75, -0.75 }) do
		local ok, hereX, hereY = pcall(W.displayHere, s.x + delta)
		if ok and hereX == box.x and hereY == box.y then
			return s.x + delta
		end
	end
	return nil
end

-- Daftar kandidat: satu Display Box bisa didekati dari kiri atau kanan.
-- Hanya tile yang bisa dipijak (bukan box lain) dan terjangkau yang dipakai.
local function factoryDisplaySpots(W, state)
	local ids = displayBoxIds()
	local dist = Path.explore(math.floor(state.x), math.floor(state.y - 0.0001), 6000)
	if not dist then return {} end
	local w = tonumber(W.w) or 100
	local list = {}
	for y = 0, (tonumber(W.h) or 60) - 1 do
		local row = W.fg and W.fg[y]
		if row then
			for x = 0, w - 1 do
				local id = row[x]
				if id and id ~= 0 and ids[id] then
					for _, side in ipairs({ -1, 1 }) do
						local sx = x + side
						local body = sx >= 0 and sx < w and row[sx] or nil
						local distance = dist[keyOf(sx, y)]
						if distance and Path.standable(sx, y) and not isDisplayBoxTile(body) then
							list[#list + 1] = {
								x = x,
								y = y,
								sx = sx,
								sy = y,
								face = -side,
								dist = distance,
							}
						end
					end
				end
			end
		end
	end
	table.sort(list, function(a, b)
		return a.dist < b.dist
	end)
	return list
end

factoryStoreSeeds = function(W, inv, state, seedId, gen, canStore)
	local alive = function()
		return factoryAlive(gen) and W.name == Bind.name and (not canStore or canStore())
	end
	if type(W.displayPut) ~= "function" then return false, "fungsi Display Box tidak tersedia" end
	local spots = factoryDisplaySpots(W, state)
	if #spots == 0 then
		return false, "tidak ada Display Box yang bisa didekati di world ini"
	end

	-- Kalau posisi sekarang sudah pas untuk menjatuhkan seed, jangan jalan dulu.
	local box, dropX
	for _, spot in ipairs(spots) do
		local point = displayDropPoint(W, spot)
		if point then
			box, dropX = spot, point
			break
		end
	end

	-- Coba beberapa sisi box yang berbeda sebelum menyerah. Path.moveTo bisa
	-- gagal total kalau tile box sendiri terhalang pintu/dinding.
	if not box then
		for attempt = 1, math.min(#spots, 6) do
			if not alive() then return false, "Factory dihentikan saat menyimpan seed" end
			local spot = spots[attempt]
			setFactoryStatus(string.format("Factory: menuju Display Box (%d,%d); berdiri di (%d,%d)",
				spot.x, spot.y, spot.sx, spot.sy))
			Path.moveTo(spot.sx, spot.sy, alive)
			local point = displayDropPoint(W, spot)
			if point then
				box, dropX = spot, point
				break
			end
		end
	end
	if not box then
		return false, "belum menemukan posisi drop di samping Display Box"
	end

	setFactoryStatus(string.format("Factory: menaruh seed di Display Box (%d,%d)", box.x, box.y))
	for _ = 1, 20 do
		if not alive() then return false, "Factory dihentikan saat menyimpan seed" end
		local remaining = factoryCount(inv, seedId)
		if remaining <= 0 then return true end
		-- Karakter bisa bergeser sedikit (terdorong drop lain); pakai titik
		-- jatuh terbaru dari aturan game bila masih valid.
		dropX = displayDropPoint(W, box) or dropX
		local beforeBox = seedCountInDisplay(W, box.x, box.y, seedId)
		if beforeBox == nil then return false, "isi Display Box tidak terbaca" end
		local called, err = pcall(W.displayPut, box.x, box.y, seedId, remaining, dropX)
		if not called then return false, "gagal mengirim seed: " .. tostring(err) end
		local deadline = os.clock() + 8
		local confirmed = false
		-- Selesaikan ACK request yang sudah dikirim sebelum berganti ke tanam.
		while factoryAlive(gen) and W.name == Bind.name and os.clock() < deadline do
			local afterBox = seedCountInDisplay(W, box.x, box.y, seedId)
			if afterBox and afterBox > beforeBox then
				confirmed = true
				break
			end
			task.wait(0.15)
		end
		if not confirmed then
			local nowInv = factoryCount(inv, seedId)
			local afterBox = seedCountInDisplay(W, box.x, box.y, seedId) or beforeBox
			if nowInv >= remaining and afterBox <= beforeBox then
				return false, "server menolak Display Box; akun perlu level 10 atau Discord terverifikasi"
			end
			return false, "server belum mengonfirmasi seed masuk Display Box"
		end
		setFactoryStatus(string.format("Factory: seed masuk Display Box; sisa %d", factoryCount(inv, seedId)))
		task.wait(0.35)
	end
	return false, "batas percobaan Display Box tercapai"
end

Factory.storeSeeds = factoryStoreSeeds

-- ---- Tab Dirt Farm ----
local clearSec = farmTab:Section({ Title = "Auto Clear World", Opened = true })
local clearToggle
local clearStatusPara = clearSec:Paragraph({ Title = "Status Clear World", Desc = "idle" })
clearToggle = clearSec:Toggle({
	Title = "Auto Clear World",
	Desc = "Bersihkan foreground dan background dari atas ke bawah dengan jalan/lompat. Bedrock, pintu, lock, dan tile terlindungi dipertahankan. Matikan untuk berhenti.",
	Value = false,
	Callback = function(on)
		if Farm.syncingUI then return end
		if on then
			local ok, reason = startClearWorld()
			if not ok then WindUI:Notify({ Title = "Auto Clear World", Content = reason, Duration = 4 }) end
		elseif Farm.clearWorld then
			Farm.stop("Auto Clear dihentikan manual")
		end
		if Farm.onStatus then Farm.onStatus(Farm.status) end
	end,
})
local farmSec = farmTab:Section({ Title = "Auto Dirt Farm", Opened = true })
local statusPara
local farmToggle

farmToggle = farmSec:Toggle({
	Title = "Auto Dirt Farm",
	Desc = "Menggali lorong 1 block di atas lantai (termasuk cave background), menyisir bolak-balik, lalu turun lewat poros tepi.",
	Value = false,
	Callback = function(on)
		if Farm.syncingUI then return end
		if on and Farm.running and Farm.clearWorld then
			WindUI:Notify({ Title = "Dirt Farm", Content = "Matikan Auto Clear World terlebih dahulu.", Duration = 4 })
			if Farm.onStatus then Farm.onStatus(Farm.status) end
			return
		end
		if on then
			startFarm()
			if not Farm.running then
				if farmToggle and farmToggle.Set then
					pcall(farmToggle.Set, farmToggle, false, false)
				end
			end
		elseif not Farm.clearWorld then
			Farm.stop("dimatikan dari toggle")
		end
	end,
})

farmSec:Toggle({
	Title = "Break cave background",
	Desc = "Bersihkan lapisan cave di belakang tanah. Matikan kalau mau lebih cepat (lorong tetap 1 block).",
	Value = true,
	Callback = function(on)
		Farm.breakBg = on
	end,
})

farmSec:Toggle({
	Title = "Ganti lava dengan dirt",
	Desc = "Lava di lantai yang dilewati dihancurkan lalu dipasangi dirt (butuh stok dirt).",
	Value = true,
	Callback = function(on)
		Farm.patchLava = on
	end,
})

farmSec:Slider({
	Title = "Jarak antar lantai (tile)",
	Desc = "2 = lorong 1 block + 1 baris lantai (paling rapat, sesuai permintaan).",
	Value = { Min = 2, Max = 6, Default = 2 },
	Step = 1,
	Callback = function(v)
		Farm.spacing = v
	end,
})

farmSec:Paragraph({
	Title = "Mode",
	Desc = "Otomatis menyisir SELURUH world sampai tidak bisa dibuat lantai lagi (dasar / bedrock). Tidak perlu mengatur jumlah lantai.",
})

farmSec:Slider({
	Title = "Jeda pukulan (detik)",
	Desc = "Jeda napas kecil setelah tiap pukulan. Cooldown utama tetap dari game.",
	Value = { Min = 0.08, Max = 0.35, Default = 0.14 },
	Step = 0.01,
	Callback = function(v)
		Farm.digDelay = v
	end,
})

statusPara = farmSec:Paragraph({
	Title = "Status",
	Desc = "idle",
})

farmSec:Button({
	Title = "Stop & lepas semua tombol",
	Desc = "Menghentikan bot dan memastikan A/D/Space tidak tertahan.",
	Callback = function()
		Farm.stop("dihentikan manual")
		PNB.stop("dihentikan manual")
		Factory.stop("dihentikan manual")
		Surgery.stop("dihentikan manual")
		Hub.ssp.stop("dihentikan manual")
		if Hub.malady then Hub.malady.stop("dihentikan manual") end
		if Hub.clone and (Hub.clone.running or Hub.clone.scanning) then Hub.clone.stop("dihentikan manual") end
		if Hub.materials and Hub.materials.running then Hub.materials.stop("dihentikan manual") end
		if farmToggle and farmToggle.Set then
			pcall(farmToggle.Set, farmToggle, false, false)
		end
		WindUI:Notify({ Title = "Human Hub", Content = "Bot dihentikan, tombol dilepas.", Duration = 3 })
	end,
})

Farm.onStatus = function(text)
	Farm.syncingUI = true
	local clearing = Farm.running and Farm.clearWorld
	local digging = Farm.running and not Farm.clearWorld
	if clearToggle and clearToggle.Set and clearToggle.Value ~= clearing then
		pcall(clearToggle.Set, clearToggle, clearing, false)
	end
	if farmToggle and farmToggle.Set and farmToggle.Value ~= digging then
		pcall(farmToggle.Set, farmToggle, digging, false)
	end
	Farm.syncingUI = false
	local paragraph = Farm.clearWorld and clearStatusPara or statusPara
	if paragraph then
		if paragraph.SetDesc then
			pcall(paragraph.SetDesc, paragraph, text)
		elseif paragraph.SetTitle then
			pcall(paragraph.SetTitle, paragraph, "Status: " .. text)
		end
	end
end

-- ---- Tab Gerak ----
local moveSec = moveTab:Section({ Title = "Pengaturan Gerak Manusia", Opened = true })

moveSec:Slider({
	Title = "Waktu reaksi (detik)",
	Desc = "Jeda sebelum mulai bergerak, meniru waktu reaksi tangan.",
	Value = { Min = 0.03, Max = 0.35, Default = 0.12 },
	Step = 0.01,
	Callback = function(v)
		Move.cfg.reactMin = math.max(0.02, v - 0.03)
		Move.cfg.reactMax = v + 0.04
	end,
})

local function moveModeName()
	if Move.backend == "touch" then
		return Move.vimDead and "sentuh (VIM mati otomatis)" or "sentuh"
	end
	return "VIM"
end

local moveStatus = moveSec:Paragraph({ Title = "Status gerak", Desc = "belum dicek" })

local function refreshMoveStatus()
	local s = Bind.state()
	local W = Bind.getW()
	if not s then
		return "state pemain tidak terbaca"
	end
	local cx, cy = math.floor(s.x), math.floor(s.y - 0.0001)
	local text = string.format(
		"mode=%s | touch=%s | x=%.2f y=%.2f | tile=%d,%d | bisa dipijak=%s | dunia=%s",
		moveModeName(),
		Touch.ready and "siap" or "belum",
		s.x, s.y, cx, cy,
		tostring(moveStandable(W, cx, cy)),
		tostring(W and W.name)
	)
	if moveStatus.SetDesc then
		pcall(moveStatus.SetDesc, moveStatus, text)
	end
	return text
end

local playerInput = game:GetService("UserInputService")
local autoTouch = playerInput.TouchEnabled and not playerInput.KeyboardEnabled

moveSec:Toggle({
	Title = "Input sentuh MobileGui (Android)",
	Desc = "Hub menekan tombol Left/Right/Jump bawaan game, bukan key VirtualInputManager. Kalau karakter tidak bergerak di HP, pastikan ini menyala.",
	Value = Move.forceTouch or autoTouch,
	Callback = function(on)
		Move.forceTouch = on
		Move.noTouch = not on
		Move.release()
		Move.backend = "vim"
		Move.vimProbed, Move.vimDead = false, false
		if on then
			if Move.preferTouch() then
				WindUI:Notify({ Title = "Gerak", Content = "Input sentuh MobileGui aktif.", Duration = 3 })
			else
				WindUI:Notify({ Title = "Gerak", Content = "MobileGui tidak ditemukan; tetap VIM.", Duration = 3 })
			end
		end
		refreshMoveStatus()
	end,
})

local function testWalk(dir)
	if Farm.running or PNB.running or Factory.running then
		WindUI:Notify({ Title = "Gerak", Content = "Matikan fitur auto farming dulu.", Duration = 3 })
		return
	end
	local s = Bind.state()
	if not s then
		WindUI:Notify({ Title = "Gerak", Content = "State pemain tidak terbaca.", Duration = 3 })
		return
	end
	local target = math.clamp(math.floor(s.x) + dir * 5, 1, 98)
	task.spawn(function()
		Move.gen += 1
		local ok = Move.walkTo(target, { timeout = 6 })
		local now = Bind.state()
		WindUI:Notify({
			Title = "Gerak",
			Content = ok
				and string.format("Sampai di x=%d (mode %s)", target, moveModeName())
				or string.format("Berhenti di x=%.1f (mode %s)", now and now.x or -1, moveModeName()),
			Duration = 4,
		})
	end)
end

moveSec:Button({
	Title = "Tes jalan ke kanan 5 tile",
	Callback = function()
		testWalk(1)
	end,
})

moveSec:Button({
	Title = "Tes jalan ke kiri 5 tile",
	Callback = function()
		testWalk(-1)
	end,
})

moveSec:Button({
	Title = "Cek status gerak",
	Callback = function()
		WindUI:Notify({ Title = "Status Gerak", Content = refreshMoveStatus(), Duration = 6 })
	end,
})

moveSec:Button({
	Title = "Tes lompat di tempat",
	Callback = function()
		if Farm.running or PNB.running or Factory.running then
			WindUI:Notify({ Title = "Gerak", Content = "Matikan fitur auto farming dulu.", Duration = 3 })
			return
		end
		local before = Bind.state()
		if not before then
			WindUI:Notify({ Title = "Gerak", Content = "State pemain tidak terbaca.", Duration = 3 })
			return
		end
		local y0 = before.y
		if not Move.jump() then
			WindUI:Notify({ Title = "Gerak", Content = "Tidak bisa lompat sekarang (sedang di udara / baru lompat).", Duration = 3 })
			return
		end
		task.spawn(function()
			local minY = y0
			local deadline = os.clock() + 1.0
			while os.clock() < deadline do
				local now = Bind.state()
				if now then
					minY = math.min(minY, now.y)
				end
				task.wait(0.02)
			end
			WindUI:Notify({
				Title = "Gerak",
				Content = string.format(
					"Lompat %s: naik %.2f tile (mode %s)",
					minY < y0 - 0.5 and "berhasil" or "TIDAK terbaca",
					y0 - minY,
					moveModeName()
				),
				Duration = 4,
			})
		end)
	end,
})

moveSec:Paragraph({
	Title = "Cara kerja",
	Desc = "Di PC hub memakai A/D + Space. Di Android hub menekan tombol MobileGui game. Karakter yang terjepit di tepi world digeser otomatis lalu path dihitung ulang.",
})

-- ---- Penjaga world ----
local guardSec = guardTab:Section({ Title = "Penjaga World", Opened = true })
local Guard = { enabled = false, saved = nil, retryExitAt = 0 }
local guardStatus = guardSec:Paragraph({ Title = "Status penjaga", Desc = "nonaktif" })

local function guardMessage(message)
	if guardStatus.SetDesc then
		pcall(guardStatus.SetDesc, guardStatus, message)
	end
end

local worldPlayerCache = { controller = nil, world = nil, name = nil, retryAt = 0 }
local function worldPlayers()
	local W = Bind.W
	if worldPlayerCache.world ~= W or worldPlayerCache.name ~= (W and W.name) then
		worldPlayerCache.controller = nil
		worldPlayerCache.world, worldPlayerCache.name = W, W and W.name
		worldPlayerCache.retryAt = 0
	end
	local function readPlayers(ctrl)
		if type(ctrl) ~= "table" or type(ctrl.reset) ~= "function" then return nil end
		local ok, ups = pcall(debug.getupvalues, ctrl.reset)
		return ok and type(ups) == "table" and type(ups[1]) == "table" and ups[1] or nil
	end
	-- Simpan controller, baca tabel pemain terbarunya tiap tick. reset world
	-- bisa mengganti tabel itu; jangan cache snapshot daftar pemain.
	local current = readPlayers(worldPlayerCache.controller)
	if current then return current end
	if os.clock() < worldPlayerCache.retryAt then return nil end
	worldPlayerCache.retryAt = os.clock() + 5
	local ok, matches = pcall(function() return filtergc("table", { Keys = { "reset", "showNames", "list" } }) end)
	if not ok or type(matches) ~= "table" then
		return nil
	end
	if type(matches[1]) ~= "table" then
		matches = { matches }
	end
	for _, ctrl in ipairs(matches) do
		if type(ctrl) == "table" and type(ctrl.reset) == "function" and type(ctrl.update) == "function" then
			local players = readPlayers(ctrl)
			if players then
				worldPlayerCache.controller = ctrl
				return players
			end
		end
	end
	return nil
end

local function worldAuthority(W, userId)
	local lock = W.lock
	if type(lock) ~= "table" then
		return false
	end
	if tonumber(lock.owner) == userId then
		return true
	end
	if type(lock.access) == "table" then
		for _, entry in pairs(lock.access) do
			if type(entry) == "table" and tonumber(entry[1]) == userId then
				return true
			end
		end
	end
	return false
end

guardSec:Paragraph({
	Title = "Mengikuti Auto Factory, Dirt Farm, dan Clear World",
	Desc = "Jika pemain selain owner/admin world hadir, farm dijeda dan keluar ke lobby. Masuk kembali setiap 3 menit dan lanjut hanya setelah world aman.",
})

local function syncGuardState()
	local on = Farm.running or (Factory.running and Factory.cycle) or Guard.saved ~= nil
	if Guard.enabled == on then return end
	Guard.enabled = on
	guardMessage(on and "memantau pemain selain owner/admin world" or "nonaktif")
end
Factory.onCycleChanged = syncGuardState

function Guard.leaveAndWait(W)
	local context = Bind.context
	if not context or context.world ~= W or type(context.exitWorld) ~= "function" then
		local ok, value = pcall(debug.getupvalue, W.enter, 1)
		context = ok and value or nil
	end
	if type(context) ~= "table" or context.world ~= W or type(context.exitWorld) ~= "function" then
		Move.stop()
		guardMessage("fungsi keluar world belum tersedia; mencoba lagi")
		return
	end
	local saved = Guard.saved or {
		mode = Farm.running and "dirt" or "factory", world = W.name,
		seedId = Factory.seedId, phase = Factory.phase,
		resumePNB = Factory.resumePNB, resumeCollect = Factory.resumeCollect,
		clearTree = Factory.clearTree,
		spacing = Farm.spacing, breakBg = Farm.breakBg, patchLava = Farm.patchLava,
		clearWorld = Farm.clearWorld,
	}
	Guard.saved = saved
	if Farm.running then Farm.stop("penjaga: menunggu world aman") end
	if Factory.running then Factory.stop("penjaga: menunggu world aman") end
	saved.guardCheck, saved.rejoinAt = true, os.time() + 180
	saved.guardRetryAt, saved.attempts, saved.expires = nil, 0, os.time() + 600
	if not Hub.recovery.write(saved) then
		guardMessage("gagal menyimpan penantian; farm dijeda")
		return
	end
	Hub.recovery.arm()
	if Hub.recovery.resume then Hub.recovery.resume() end
	Guard.retryExitAt = os.clock() + 5
	local ok, err = pcall(context.exitWorld)
	guardMessage(ok and "keluar world; masuk kembali dalam 3 menit"
		or ("gagal keluar world; mencoba lagi: " .. tostring(err)))
end

function Guard.tick()
	local saved = Hub.recovery.read()
	Guard.saved = saved and saved.guardCheck and saved or nil
	syncGuardState()
	if not Guard.enabled then return end
	local W = Bind.W
	local pickerVisible, picker = worldPickerVisible()
	if pickerVisible then
		local pending = Guard.saved
		if pending and W and type(W.enter) == "function"
			and os.time() >= math.max(pending.rejoinAt or 0, pending.guardRetryAt or 0) then
			pending.guardRetryAt, pending.expires = os.time() + 180, os.time() + 600
			if Hub.recovery.write(pending) then
				Hub.recovery.arm()
				local ok, joined, _, teleporting = pcall(W.enter, pending.world)
				if ok and joined == true and not teleporting then closeWorldPicker(picker) end
			end
		end
		return
	end
	local state = Bind.state()
	if not W or type(W.name) ~= "string" or W.name == ""
		or not state or not state.active or state.dead then return end
	if Guard.saved and Guard.saved.world ~= W.name then
		Hub.recovery.write({})
		Guard.saved = nil
		syncGuardState()
		return
	end
	if Guard.saved and os.time() < (Guard.saved.rejoinAt or 0) then return end
	local others = worldPlayers()
	if not others then
		guardMessage("menunggu daftar pemain world")
		return
	end
	for uid, data in pairs(others) do
		local id = tonumber(type(data) == "table" and data.userId or uid)
		if id and id ~= Players.LocalPlayer.UserId and not worldAuthority(W, id) then
			if os.clock() >= (Guard.retryExitAt or 0) then Guard.leaveAndWait(W) end
			return
		end
	end
	if Guard.saved then
		Guard.saved.guardCheck, Guard.saved.rejoinAt, Guard.saved.guardRetryAt = nil, nil, nil
		Hub.recovery.write(Guard.saved)
		Guard.saved = nil
		guardMessage("world aman; melanjutkan farm")
	end
end

syncGuardState()
task.spawn(function()
	while _G.__HumanHub == Hub do
		task.wait(1)
		Guard.tick()
	end
end)

-- ---- Auto Bahan Toko ----
do
	local Materials = {running = false, gen = 0, sourceText = ""}
	Hub.materials = Materials
	local ids = {5, 2, 14, 10}
	local wanted = {[5] = true, [2] = true, [14] = true, [10] = true}
	local sourceBlocks = {[4] = 5, [5] = 5, [2] = 2, [14] = 14, [10] = 10}
	local section = farmTab:Section({Title = "Auto Bahan Toko", Opened = false})
	local status = section:Paragraph({Title = "Status bahan toko", Desc = "Tandai titik drop di world gudang, lalu isi daftar world sumber."})
	local toggle
	local syncing = false

	function Materials.say(message)
		status:SetDesc(message)
	end

	function Materials.stop(message)
		Materials.running = false
		Materials.gen += 1
		Move.stop()
		local saved = Hub.recovery.read()
		if saved and saved.mode == "materials" then Hub.recovery.write({}) end
		if toggle and toggle.Value then
			syncing = true
			pcall(toggle.Set, toggle, false, false)
			syncing = false
		end
		Materials.say(message or "Auto Bahan Toko dihentikan")
	end

	local function validName(name)
		return type(name) == "string" and #name <= 24 and name:match("^[A-Z0-9]+$") ~= nil
	end

	local function busy()
		return (Hub.clone and (Hub.clone.running or Hub.clone.scanning or Hub.clone.pending))
			or Farm.running or PNB.running or Factory.running or Surgery.running
			or Hub.ssp.running or (Hub.malady and Hub.malady.running)
			or (Hub.vendStock and Hub.vendStock.pending)
			or (Hub.vendPrice and Hub.vendPrice.pending)
			or (Hub.vendBuy and Hub.vendBuy.pending)
			or (Hub.vendCollect and Hub.vendCollect.pending)
	end

	local function access(W)
		local player = Players.LocalPlayer
		return W and player and worldAuthority(W, player.UserId)
	end

	local function sourceAccess(W)
		-- World tanpa world lock tetap memakai izin build asli di tiap tile.
		return W.lock == nil or access(W)
	end

	local function sourceTileAllowed(W, x, y)
		return sourceAccess(W) and W.areas and type(W.areas.mayBuild) == "function"
			and W.areas.mayBuild(W.lock, x, y)
	end

	local function inventory(W, alive)
		local reply
		task.spawn(function()
			reply = table.pack(pcall(W.call, "GetInventory"))
		end)
		local deadline = os.clock() + 12
		while alive() and not reply and os.clock() < deadline do task.wait(0.1) end
		if not alive() or not reply or not reply[1] or type(reply[2]) ~= "table"
			or type(reply[2].slots) ~= "table" then error("inventory server tidak siap", 0) end
		local counts = {}
		for _, slot in pairs(reply[2].slots) do
			if type(slot) ~= "table" then error("data inventory server tidak valid", 0) end
			if wanted[slot[1]] then
				local amount = slot[2]
				if type(amount) ~= "number" or amount < 1 or amount > 200 or amount % 1 ~= 0 or counts[slot[1]] then
					error("jumlah bahan dalam inventory server tidak valid", 0)
				end
				counts[slot[1]] = amount
			end
		end
		return counts
	end

	local function checkpoint(job)
		job.expires, job.attempts = os.time() + 600, 0
		if not Hub.recovery.write(job) then error("checkpoint bahan toko gagal disimpan", 0) end
	end

	local function travel(job, world, alive)
		if not alive() then return end
		local context = Bind.context
		local ok, err
		if not context or type(context.exitWorld) ~= "function" then error("fungsi keluar world belum siap", 0) end
		job.world = world
		checkpoint(job)
		Hub.recovery.arm()
		if not Hub.recovery.queued then error("executor belum bisa melanjutkan setelah pindah world", 0) end
		Materials.say("Pindah ke " .. world)
		Move.release()
		ok, err = pcall(context.exitWorld)
		if not ok then error("gagal keluar world: " .. tostring(err), 0) end
		local deadline = os.clock() + 25
		while alive() and os.clock() < deadline do task.wait(0.25) end
		if alive() then error("world belum berpindah; hasil tetap di backpack", 0) end
	end

	local function carried(job, counts)
		for _, id in ipairs(ids) do
			if (counts[id] or 0) > job.baseline[tostring(id)] then return true end
		end
		return false
	end

	local function gather(job, W, inv, alive)
		local blocked = {}
		local attemptedDrops = {}
		local lastGrounded, nextSave = os.clock(), os.clock() + 30
		local lavaSeed = selectedItemDefinition(5)
		local grow = lavaSeed and tonumber(lavaSeed.grow)
		local function targetLayer(world, x, y)
			if not sourceTileAllowed(world, x, y) then return nil end
			local layer = Clear.layer(world, x, y)
			local row = layer and world[layer] and world[layer][y]
			local target = row and sourceBlocks[row[x]]
			if not target or inv:room(target) < 1 then return nil end
			if row[x] == 5 and (not grow or not factoryTreeRipe(world, x, y, 5, grow)) then return nil end
			return layer
		end
		local function groundDrop(state)
			local best, bestCost
			local distances = Path.explore(math.floor(state.x), math.floor(state.y - 0.0001), 6000)
			if not distances or not alive() then return nil end
			for _, id in ipairs(ids) do
				if inv:room(id) < 1 then continue end
				for _, drop in ipairs(factoryBaseDrops(W, id, true)) do
					local x, y = math.floor(drop.x), math.floor(drop.y)
					local cost = distances[keyOf(x, y)]
					if cost and not attemptedDrops[drop.uid] and sourceTileAllowed(W, x, y) and Path.standable(x, y)
						and (not bestCost or cost < bestCost) then
						best, bestCost = drop, cost
					end
				end
			end
			return best
		end
		Path.clearEdges()
		while alive() do
			local now = os.clock()
			if now >= nextSave then checkpoint(job); nextSave = now + 30 end
			local needsUnload = false
			for _, id in ipairs(ids) do
				if inv:count(id) > job.baseline[tostring(id)] and inv:room(id) <= 0 then needsUnload = true end
			end
			if needsUnload then return false end
			local state = Bind.state()
			if state and state.grounded then
				lastGrounded = now
				local target = Clear.target(W, state, blocked, alive, targetLayer)
				if not alive() then return false end
				if not target then
					local drop = groundDrop(state)
					if not drop then return true end
					attemptedDrops[drop.uid] = true
					local x, y = math.floor(drop.x), math.floor(drop.y)
					if Path.moveTo(x, y, alive) and alive() and sourceTileAllowed(W, x, y) then
						collectDropsAtTile(W, inv, x, y, alive, false, nil, nil, wanted)
					end
					continue
				end
				local layer = targetLayer(W, target.x, target.y)
				if layer and Path.moveTo(target.standX, target.standY, alive) and alive() then
					local item = W[layer][target.y][target.x]
					local expected = sourceBlocks[item]
					local before = expected and inv:count(expected)
					Move.release()
					local function originalLayer(world, x, y)
						local current = targetLayer(world, x, y)
						if current == layer and world[layer][y][x] == item then return layer end
						return nil
					end
					if expected and Clear.work(W, target, alive, originalLayer) and alive() then
						collectDropsAtTile(W, inv, target.x, target.y, alive, true, expected, before, wanted)
					else
						blocked[keyOf(target.x, target.y)] = math.huge
					end
				else
					blocked[keyOf(target.x, target.y)] = math.huge
				end
			elseif now - lastGrounded > 15 then
				error("karakter tidak bisa mendarat di world sumber", 0)
			end
			task.wait(0.1)
		end
		return false
	end

	local function unload(job, W, inv, alive)
		local point = job.warehouse
		local context = Bind.context
		local ctrl = context and context.invUI
		if not access(W) or not ctrl or type(ctrl.canDrop) ~= "function" or type(ctrl.onDrop) ~= "function"
			or type(W.displayHere) ~= "function" then error("akses atau kontrol drop gudang belum siap", 0) end
		if not Path.moveTo(point.x, point.y, alive) or not centerOnTile(point.x, 2, alive) then
			error("titik drop gudang tidak terjangkau", 0)
		end
		Move.release()
		local counts = inventory(W, alive)
		for _, id in ipairs(ids) do
			local before = counts[id] or 0
			local amount = before - job.baseline[tostring(id)]
			if amount <= 0 then continue end
			local delay = (tonumber(W.DROP_COOLDOWN) or 1) + 0.15 - (os.clock() - (W.lastDropAt or 0))
			if delay > 0 then task.wait(delay) end
			local state = Bind.state()
			if not alive() or not state or not state.grounded or standingFloor(state) ~= point.y + 1
				or math.abs(state.x - point.x - 0.5) > 0.25 or not ctrl.canDrop() then
				error("posisi drop berubah atau lokasi tidak mengizinkan drop", 0)
			end
			context.facing = point.facing
			for _, offset in ipairs({0.7, 0.75, 0.8}) do
				if W.displayHere(context.px + point.facing * offset) then
					error("titik drop menghadap Display Box; tandai lantai kosong", 0)
				end
			end
			if inv:count(id) ~= before then error("jumlah lokal berbeda dari server; hasil tetap di backpack", 0) end
			ctrl.onDrop(id, amount)
			local confirmed = false
			for _ = 1, 4 do
				task.wait(0.3)
				counts = inventory(W, alive)
				if (counts[id] or 0) == before - amount then confirmed = true; break end
			end
			if not confirmed then error("drop tidak terkonfirmasi server; periksa gudang dan backpack", 0) end
			job.delivered = (job.delivered or 0) + amount
			checkpoint(job)
		end
	end

	function Materials.resume(job, starting)
		if Materials.running then return end
		Materials.running = true
		Materials.gen += 1
		local gen = Materials.gen
		if toggle and not toggle.Value then
			syncing = true
			pcall(toggle.Set, toggle, true, false)
			syncing = false
		end
		local function running() return not Hub.dead and Materials.running and Materials.gen == gen end
		task.spawn(function()
			local ok, err = pcall(function()
				local point = job.warehouse
				if type(point) ~= "table" or not validName(point.name) or type(point.x) ~= "number"
					or type(point.y) ~= "number" or point.x % 1 ~= 0 or point.y % 1 ~= 0
					or (point.facing ~= -1 and point.facing ~= 1) or type(job.sources) ~= "table"
					or type(job.index) ~= "number" or job.index < 1 or job.index % 1 ~= 0
					or (not starting and type(job.baseline) ~= "table") then error("checkpoint bahan toko tidak valid", 0) end
				for _, name in ipairs(job.sources) do
					if not validName(name) or name == point.name then error("daftar world sumber tidak valid", 0) end
				end
				local deadline, W = os.clock() + 120, nil
				while running() and not W and os.clock() < deadline do
					if Bind.resolve(true) and not worldPickerVisible() then
						local current, state = Bind.W, Bind.state()
						if current and current.name == job.world and state and state.active and state.grounded and not state.dead then W = current end
					end
					if not W then task.wait(0.5) end
				end
				if not running() then return end
				if not W then error("world " .. job.world .. " tidak siap", 0) end
				local grid, inv = W.fg, Bind.inv
				local function alive()
					local state = Bind.state()
					return running() and Bind.W == W and W.name == job.world and W.fg == grid
						and Bind.inv == inv and not worldPickerVisible() and state and state.active and not state.dead
				end
				local boot = getgenv and getgenv().__HumanHubPreloadGuard
				if boot then pcall(boot.restore) end
				if busy() then error("fitur farm, vend atau surgery lain masih aktif", 0) end
				if starting then
					local before = inventory(W, alive)
					job.baseline = {}
					local room = false
					for _, id in ipairs(ids) do
						job.baseline[tostring(id)] = before[id] or 0
						room = room or inv:room(id) > 0
					end
					if not room then error("sediakan ruang backpack untuk bahan toko sebelum mulai", 0) end
				end
				for _, id in ipairs(ids) do
					local n = job.baseline[tostring(id)]
					if type(n) ~= "number" or n < 0 or n > 200 or n % 1 ~= 0 then error("stok awal tidak valid", 0) end
				end
				Materials.warehouse = point
				Materials.sourceText = table.concat(job.sources, ", ")
				if job.delivering then
					if W.name ~= point.name then error("world tujuan tidak cocok", 0) end
					Materials.say("Menurunkan bahan di " .. point.name)
					unload(job, W, inv, alive)
					if not alive() then return end
					job.delivering = false
				elseif W.name == job.sources[job.index] then
					if sourceAccess(W) then
						Materials.say("Mengambil bahan di " .. W.name)
						if gather(job, W, inv, alive) then job.index += 1 end
					else
						job.skipped = (job.skipped or 0) + 1
						job.index += 1
					end
					if not alive() then return end
					local counts = inventory(W, alive)
					if carried(job, counts) then
						job.delivering = true
						travel(job, point.name, running)
						return
					end
				end
				if job.sources[job.index] then travel(job, job.sources[job.index], running); return end
				Materials.stop(string.format("Selesai. %d barang terkirim, %d world dilewati karena akses.", job.delivered or 0, job.skipped or 0))
			end)
			if running() then Materials.stop(ok and "Auto Bahan Toko berhenti karena kondisi world berubah" or tostring(err)) end
		end)
	end

	function Materials.start()
		if Materials.running then return end
		if busy() or Hub.recovery.read() then return Materials.say("Matikan fitur lain yang sedang bekerja sebelum mulai.") end
		local point = Materials.warehouse
		if not point or not Bind.resolve(true) or Bind.W.name ~= point.name or not access(Bind.W) then
			return Materials.say("Mulai dari world gudang yang sudah ditandai dan bisa kamu kelola.")
		end
		local sources, seen = {}, {[point.name] = true}
		for world in Materials.sourceText:upper():gmatch("[^,%s]+") do
			if not validName(world) then return Materials.say("Nama world tidak valid: " .. world) end
			if not seen[world] then seen[world] = true; sources[#sources + 1] = world end
		end
		if #sources == 0 then return Materials.say("Isi minimal satu world sumber selain gudang.") end
		if type(queue_on_teleport or queueonteleport or queue_on_tp) ~= "function" then
			return Materials.say("Executor belum mendukung lanjut setelah pindah world.")
		end
		Materials.resume({mode = "materials", world = point.name, warehouse = point,
			sources = sources, index = 1}, true)
	end

	section:Input({Title = "World sumber", Value = "", Placeholder = "SUMBER1, SUMBER2", Callback = function(value)
		Materials.sourceText = tostring(value or "")
	end})
	section:Button({Title = "Tandai titik drop di sini", Callback = function()
		if Materials.running then return end
		Bind.resolve(true)
		local W, state = Bind.W, Bind.state()
		if not access(W) or not validName(W.name) or not state or not state.grounded or not state.active then
			return Materials.say("Berdiri di titik drop dalam world yang kamu kelola.")
		end
		Materials.warehouse = {name = W.name, x = math.floor(state.x), y = standingFloor(state) - 1, facing = state.facing == -1 and -1 or 1}
		Materials.say("Titik drop ditandai di " .. W.name)
	end})
	toggle = section:Toggle({Title = "Auto Bahan Toko", Value = false,
		Desc = "Cari Lava Seed, Dirt, Cave Background, dan Rock di daftar world sumber. Kirim hasil ke titik drop yang ditandai.",
		Callback = function(on)
			if syncing then return end
			if on then
				Materials.start()
				if not Materials.running then
					syncing = true
					pcall(toggle.Set, toggle, false, false)
					syncing = false
				end
			else
				Materials.stop()
			end
		end})
end

--// ===== CLONE WORLD =====
do
	local HttpService = game:GetService("HttpService")
	local Clone = { running = false, scanning = false, gen = 0, status = "Belum ada desain.",
		target = "", filename = "HumanHub/CloneWorld/latest.json", replaceOccupied = false,
		mapping = {}, snapshot = nil, pending = nil, completedMeta = {}, syncing = false, manualMovement = true }
	Hub.clone = Clone
	-- CLONE MODEL START: no remotes, movement, or inventory mutation.
	local natural = { [2] = true, [4] = true, [10] = true, [14] = true }
	local function at(W, layer, x, y)
		return W and W[layer] and W[layer][y] and W[layer][y][x] or 0
	end
	local function int(n, lo, hi)
		return type(n) == "number" and n == n and n % 1 == 0 and n >= lo and n <= hi
	end
	function Clone.placeable(id, layer, items)
		local d = items[id]
		return d ~= nil and (d.kind == nil or d.kind == "block") and type(d.name) == "string"
			and not Dig.protectedIds[id] and not d.lock and not d.area and not d.unbreakable
			and ((d.background == true and layer == "bg") or (d.background ~= true and layer == "fg"))
	end
	function Clone.mainDoor(W)
		local found
		for y = 0, W.h - 1 do
			for x = 0, W.w - 1 do
				if at(W, "fg", x, y) == 6 then
					if found then return nil, "Main Door lebih dari satu." end
					found = { x = x, y = y }
				end
			end
		end
		return found, "Main Door belum ditemukan."
	end
	function Clone.mainDoorArea(W)
		local door = Clone.mainDoor(W)
		if not door or not W.areas or type(W.areas.holder) ~= "function" then return nil end
		local area
		-- Main Door is fixed, so native AreaLock.tiles omits it. Inspect the
		-- actual holder of the four touching tiles, never a distance rectangle.
		for _, delta in ipairs({ {0,0}, {-1,0}, {1,0}, {0,-1}, {0,1} }) do
			local holder = W.areas.holder(door.x + delta[1], door.y + delta[2])
			if holder and at(W, "fg", holder.x, holder.y) == 206 then
				if area and (area.x ~= holder.x or area.y ~= holder.y) then
					error("Lebih dari satu Huge Lock menyentuh Main Door; rapikan area sumber sebelum scan.", 0)
				end
				area = holder
			end
		end
		if not area then return nil end
		if type(area.tiles) ~= "table" then error("Daftar tile Huge Lock belum siap.", 0) end
		local result = { doorX = door.x, doorY = door.y, lockX = area.x, lockY = area.y, lockId = 206, cells = {} }
		for _, cell in ipairs(area.tiles) do
			if not int(cell, 0, W.w * W.h - 1) then error("Koordinat area Huge Lock tidak valid.", 0) end
			local holder = W.areas.holder(cell % W.w, math.floor(cell / W.w))
			if holder and holder.x == area.x and holder.y == area.y then table.insert(result.cells, cell) end
		end
		return result
	end
	function Clone.capture(W, items, owner, yieldCheck)
		local s = { schema = "humanhub-world-design", version = 2, source = W.name,
			width = W.w, height = W.h, capturedAt = os.time(), ownerMetadata = owner == true,
			tiles = {}, ignored = 0, metadataUnavailable = 0, mainDoorArea = Clone.mainDoorArea(W) }
		for y = 0, W.h - 1 do
			for x = 0, W.w - 1 do
				for _, layer in ipairs({ "bg", "fg" }) do
					local id = at(W, layer, x, y)
					if id == 0 then continue end
					local d = items[id]
					if natural[id] or (d and d.fossilRock) or not Clone.placeable(id, layer, items) then s.ignored += 1; continue end
					local t = { x = x, y = y, layer = layer, id = id, name = d.name,
						flip = W.flips and W.flips[layer] and W.flips[layer][y * W.w + x] == true or false }
					if owner and layer == "fg" and d.sign then
						local text = W.signs and W.signs[y * W.w + x]
						t.meta = { kind = "sign", text = type(text) == "string" and text or "" }
					end
					table.insert(s.tiles, t)
				end
			end
			if yieldCheck and y % 6 == 0 then yieldCheck() end
		end
		return s
	end
	function Clone.validate(s, mapping, items)
		if type(items) ~= "table" or type(mapping) ~= "table" then return false, "Data item/pengganti belum valid." end
		if type(s) == "table" and s.schema == "humanhub-world-design" and s.version == 1 then
			return false, "Desain versi lama belum menyimpan area Main Door. Scan ulang di world sumber."
		end
		if type(s) ~= "table" or s.schema ~= "humanhub-world-design" or s.version ~= 2
			or type(s.source) ~= "string" or not s.source:match("^[A-Z0-9]+$") or #s.source > 24
			or not int(s.width, 1, 200) or not int(s.height, 1, 200) or type(s.tiles) ~= "table"
			or #s.tiles > s.width * s.height * 2 then return false, "Format desain tidak valid." end
		local anchor = s.mainDoorArea
		if anchor ~= nil then
			if type(anchor) ~= "table" or anchor.lockId ~= 206 or not int(anchor.doorX, 0, s.width - 1)
				or not int(anchor.doorY, 0, s.height - 1) or not int(anchor.lockX, 0, s.width - 1)
				or not int(anchor.lockY, 0, s.height - 1) or type(anchor.cells) ~= "table"
				or #anchor.cells < 1 or #anchor.cells > s.width * s.height then return false, "Area Huge Lock Main Door tidak valid." end
			local cells = {}
			for _, cell in ipairs(anchor.cells) do
				if not int(cell, 0, s.width * s.height - 1) or cells[cell] then return false, "Tile area Huge Lock tidak valid." end
				cells[cell] = true
			end
			local touches = false
			for _, delta in ipairs({ {0,0}, {-1,0}, {1,0}, {0,-1}, {0,1} }) do
				local x, y = anchor.doorX + delta[1], anchor.doorY + delta[2]
				if x >= 0 and x < s.width and y >= 0 and y < s.height and cells[y * s.width + x] then touches = true end
			end
			if not touches or not cells[anchor.lockY * s.width + anchor.lockX] then return false, "Huge Lock tidak menyentuh Main Door sumber." end
		end
		local seen, sourceIds = {}, {}
		for _, t in ipairs(s.tiles) do
			if type(t) ~= "table" or not int(t.x, 0, s.width - 1) or not int(t.y, 0, s.height - 1)
				or not int(t.id, 1, 1000000) or not Clone.placeable(t.id, t.layer, items)
				or natural[t.id] or items[t.id].fossilRock or (t.flip ~= nil and type(t.flip) ~= "boolean") then
				return false, "Tile desain tidak valid atau berisi item yang dikecualikan."
			end
			local key = t.layer .. ":" .. t.y .. ":" .. t.x
			if seen[key] then return false, "Koordinat desain berulang." end
			seen[key], sourceIds[t.id] = true, t.layer
			if t.meta ~= nil then
				local m, d = t.meta, items[t.id]
				if s.ownerMetadata ~= true or t.layer ~= "fg" or type(m) ~= "table" then return false, "Metadata tidak valid." end
				if m.kind == "sign" then
					if not d.sign or type(m.text) ~= "string" or #m.text > 8000 then return false, "Teks sign tidak valid." end
				elseif m.kind == "door" then
					if not d.door or type(m.data) ~= "table" then return false, "Data door tidak valid." end
					for k, v in pairs(m.data) do
						if not ({label=true,dest=true,id=true,pass=true,public=true})[k]
							or (k == "public" and type(v) ~= "boolean") or (k ~= "public" and (type(v) ~= "string" or #v > 2000)) then
							return false, "Isi door tidak valid."
						end
					end
				elseif m.kind == "gateway" then
					if not d.gateway or type(m.data) ~= "table" then return false, "Data gateway tidak valid." end
					for k, v in pairs(m.data) do
						if type(k) ~= "string" or not k:match("^[sbt]%d+$") or type(v) ~= "string" or #v > 8000 then
							return false, "Isi gateway tidak valid."
						end
					end
				else return false, "Jenis metadata belum didukung." end
			end
		end
		for key, id in pairs(mapping or {}) do
			local original = tonumber(key)
			if not sourceIds[original] or not Clone.placeable(id, sourceIds[original], items) then
				return false, "Blok pengganti harus dapat dipasang di layer yang sama."
			end
		end
		return true
	end
	function Clone.destination(value, source, target)
		local world, rest = value:match("^([^:]+)(:.*)$")
		if world and world:upper() == source then return target .. rest end
		return value:upper() == source and target or value
	end
	function Clone.matches(W, t, id)
		if not W or at(W, t.layer, t.x, t.y) ~= id then return false end
		local flip = W.flips and W.flips[t.layer] and W.flips[t.layer][t.y * W.w + t.x] == true or false
		return id ~= t.id or flip == (t.flip == true)
	end
	function Clone.payload(t, targetId, items, source, target)
		local m, d, old = t.meta, items[targetId], items[t.id]
		if not m or not d then return nil end
		if m.kind == "sign" then return d.sign and "EditSign" or nil, m.text end
		if (m.kind == "gateway" and not d.gateway) or (m.kind == "door" and (not d.door or d.gateway)) then return nil end
		if m.kind == "door" and (old.passDoor == true) ~= (d.passDoor == true) then return nil end
		local data = {}
		for k, v in pairs(m.data) do
			data[k] = (k == "dest" or k:match("^t%d+$")) and Clone.destination(v, source, target) or v
		end
		return "EditDoor", data
	end
	function Clone.layout(s, W)
		local layout = { tiles = {}, shifted = 0, dx = 0, dy = 0 }
		local cells = {}
		if s.mainDoorArea then
			for _, cell in ipairs(s.mainDoorArea.cells) do cells[cell] = true end
			if W then
				local door, reason = Clone.mainDoor(W)
				if not door then return nil, reason .. " Tidak bisa menyesuaikan area Huge Lock." end
				layout.dx, layout.dy = door.x - s.mainDoorArea.doorX, door.y - s.mainDoorArea.doorY
			end
		end
		local occupied = {}
		for _, original in ipairs(s.tiles) do
			local t = table.clone(original)
			if cells[original.y * s.width + original.x] then
				t.x, t.y = t.x + layout.dx, t.y + layout.dy
				layout.shifted += 1
			end
			if W and (t.x < 0 or t.x >= W.w or t.y < 0 or t.y >= W.h) then
				return nil, "Area Main Door bergeser keluar batas world tujuan. Desain perlu disesuaikan."
			end
			local key = t.layer .. ":" .. t.y .. ":" .. t.x
			if occupied[key] then return nil, "Area Main Door bertabrakan dengan desain tetap di " .. t.x .. "," .. t.y .. "." end
			occupied[key] = true
			table.insert(layout.tiles, t)
		end
		return layout
	end
	function Clone.plan(s, mapping, W, counts, items)
		local p = { rows = {}, tasks = {}, matched = 0, conflicts = 0, protected = 0, missing = 0,
			metadataSkipped = 0, total = #s.tiles }
		local layout, reason = Clone.layout(s, W)
		if not layout then p.error = reason; return p end
		p.layout = layout
		local rows = {}
		for _, t in ipairs(layout.tiles) do
			local id = mapping[tostring(t.id)] or t.id
			local r = rows[id]
			if not r then
				r = { id = id, name = items[id].name, total = 0, placed = 0, needed = 0, have = counts[id] or 0 }
				rows[id] = r; table.insert(p.rows, r)
			end
			r.total += 1
			local current = at(W, t.layer, t.x, t.y)
			if Clone.matches(W, t, id) then r.placed += 1; p.matched += 1
			else
				r.needed += 1
				local obstacle = current ~= 0
				local protected = obstacle and (Dig.protectedIds[current] or (items[current] and (items[current].lock or items[current].area)))
				if obstacle then p.conflicts += 1 end
				if protected then p.protected += 1 end
				table.insert(p.tasks, { tile = t, id = id, obstacle = obstacle, protected = protected })
			end
			if t.meta and not Clone.payload(t, id, items, s.source, "TARGET") then p.metadataSkipped += 1 end
		end
		for _, r in ipairs(p.rows) do r.missing = math.max(0, r.needed - r.have); p.missing += r.missing end
		table.sort(p.rows, function(a, b) return a.name < b.name end)
		return p
	end
	-- CLONE MODEL END
	local tab = Window:Tab({ Title = "Clone World", Icon = "copy" })
	Hub.ui.cloneTab = tab
	local scanSec = tab:Section({ Title = "1. Simpan world sumber", Opened = true })
	scanSec:Paragraph({ Title = "Desain dan isi door/sign", Desc = "Area Huge Lock yang menyentuh Main Door sumber mengikuti Main Door tujuan. Hanya tile dalam HL itu yang bergeser; desain lainnya tetap di koordinat asli. Tanpa HL di Main Door, seluruh desain memakai koordinat asli. Blok alami, pohon, Main Door, Bedrock, dan lock dilewatkan. Isi door/sign disalin jika kamu owner sumber." })
	local status = scanSec:Paragraph({ Title = "Status Clone World", Desc = Clone.status })
	local overview = scanSec:Paragraph({ Title = "Desain tersimpan", Desc = "Belum ada desain. Masuk ke world sumber lalu tekan Scan." })
	local runToggle, sourceDrop, replacementDrop, detail, report, selectedId, targetInput
	local sourceLabels, replacementLabels = {}, {}
	function Clone.nativeThread()
		if type(setthreadidentity) == "function" then pcall(setthreadidentity, 8) end
	end
	local function say(message)
		if Clone.status == message then return end
		Clone.status = message
		if not Hub.dead and os.clock() >= (Clone.nextStatusAt or 0) then
			Clone.nextStatusAt=os.clock()+.3
			Clone.nativeThread(); pcall(status.SetDesc, status, message)
		end
	end
	local function busy()
		return Farm.running or PNB.running or Factory.running or Factory.starting or Surgery.running
			or (Hub.ssp and Hub.ssp.running) or (Hub.malady and Hub.malady.running)
			or (Hub.materials and Hub.materials.running) or Guard.saved
			or (Hub.vendStock and Hub.vendStock.pending) or (Hub.vendPrice and Hub.vendPrice.pending)
			or (Hub.vendBuy and Hub.vendBuy.pending) or (Hub.vendCollect and Hub.vendCollect.pending)
	end
	local function worldReady()
		Bind.resolve(true)
		local W, s = Bind.W, Bind.state()
		if not W or not Bind.inv or not Bind.context or not s or not s.active or s.dead or worldPickerVisible() then error("Masuk dan tunggu world siap.", 0) end
		return W, Bind.inv, s, Bind.context and Bind.context.Items or findItemDB()
	end
	local function rpc(W, alive, remote, ...)
		if not alive() then error("Proses dibatalkan atau world berubah.", 0) end
		if Clone.pending then error("Tunggu request sebelumnya selesai.", 0) end
		local request = { done = false }
		local args = table.pack(...)
		Clone.pending = request
		task.spawn(function()
			Clone.nativeThread()
			if alive() then request.result = table.pack(pcall(W.call, remote, table.unpack(args, 1, args.n)))
			else request.result = { false, "dibatalkan" } end
			request.done = true
			if Clone.pending == request then Clone.pending = nil end
		end)
		local deadline = os.clock() + 12
		while not request.done and os.clock() < deadline and alive() do task.wait(0.05) end
		if not alive() then error("Proses dibatalkan atau world berubah.", 0) end
		if not request.done then error("Server belum membalas " .. remote .. ". Cek ulang sebelum melanjutkan.", 0) end
		if not request.result[1] then error("Request " .. remote .. " gagal.", 0) end
		return table.unpack(request.result, 2, request.result.n)
	end
	local function inventory(W, alive)
		local data = rpc(W, alive, "GetInventory")
		if type(data) ~= "table" or type(data.slots) ~= "table" then error("Inventory server belum terbaca.", 0) end
		local counts = {}
		for _, slot in pairs(data.slots) do
			if type(slot) ~= "table" or not int(slot[1], 1, 1000000) or not int(slot[2], 1, 200) then error("Inventory server tidak valid.", 0) end
			counts[slot[1]] = (counts[slot[1]] or 0) + slot[2]
		end
		return counts
	end
	local function localCounts(inv)
		local counts = {}
		for _, slot in pairs(inv and inv.slots or {}) do
			if type(slot) == "table" and type(slot.id) == "number" and type(slot.n) == "number" then
				counts[slot.id] = (counts[slot.id] or 0) + slot.n
			end
		end
		return counts
	end
	local function save()
		if type(writefile) ~= "function" then return false, "Executor tidak menyediakan simpan file." end
		local ok, err = pcall(function()
			writefile(Clone.filename, HttpService:JSONEncode({ design = Clone.snapshot, mapping = Clone.mapping, target = Clone.target }))
		end)
		return ok, ok and Clone.filename or tostring(err)
	end
	function Clone.refresh(counts)
		Clone.nativeThread()
		local s = Clone.snapshot
		if not s then return end
		local items = Bind.context and Bind.context.Items or findItemDB()
		local W = Bind.W
		local targetWorld = W and W.name == Clone.target and W.name ~= s.source and W or nil
		local p = Clone.plan(s, Clone.mapping, targetWorld, counts or localCounts(Bind.inv), items)
		Clone.lastPlan = p
		overview:SetDesc(string.format("%s | %dx%d | %d layer desain | %d layer dilewatkan | %d isi belum terbaca\n%s",
			s.source, s.width, s.height, #s.tiles, s.ignored or 0, s.metadataUnavailable or 0, Clone.filename))
		if p.error then
			if report then report:SetDesc("Layout belum bisa diterapkan: " .. p.error) end
			return
		end
		local lines = { targetWorld and ("World tujuan: " .. targetWorld.name .. " | sudah sesuai " .. p.matched .. "/" .. p.total)
			or "Perkiraan seluruh desain. Masuk ke world tujuan untuk menghitung tile yang sudah sesuai." }
		lines[#lines + 1] = s.mainDoorArea and string.format("Area HL Main Door: %d layer | geser X=%d Y=%d; tile lain tetap.",
			p.layout.shifted, p.layout.dx, p.layout.dy) or "Main Door sumber tanpa HL: semua tile tetap di koordinat asli."
		for _, r in ipairs(p.rows) do
			lines[#lines + 1] = string.format("%s [#%d]: perlu %d | punya %d | kurang %d%s", r.name, r.id, r.needed, r.have, r.missing,
				r.placed > 0 and (" | terpasang " .. r.placed) or "")
		end
		lines[#lines + 1] = string.format("Kurang total %d barang | %d tile berbeda terisi | %d terlindungi | %d isi dilewatkan karena jenis pengganti berbeda",
			p.missing, p.conflicts, p.protected, p.metadataSkipped)
		if report then report:SetDesc(table.concat(lines, "\n")) end
		Clone.syncing = true
		if sourceDrop then
			local values, unique = {}, {}
			sourceLabels = {}
			for _, t in ipairs(s.tiles) do
				if not unique[t.id] then
					unique[t.id] = true
					local label = items[t.id].name .. " [#" .. t.id .. "]"
					sourceLabels[label] = t.id; values[#values + 1] = label
				end
			end
			table.sort(values); sourceDrop:Refresh(values)
			local choice
			for label, id in pairs(sourceLabels) do if id == selectedId then choice = label end end
			choice = choice or values[1]
			if choice then selectedId = sourceLabels[choice]; sourceDrop:Select(choice) end
		end
		if replacementDrop and selectedId then
			local layer = items[selectedId].background and "bg" or "fg"
			local values = { "Gunakan item asli" }; replacementLabels = {}
			local choice = values[1]
			for id, count in pairs(counts or localCounts(Bind.inv)) do
				if count > 0 and Clone.placeable(id, layer, items) then
					local label = items[id].name .. " [#" .. id .. "] x" .. count
					replacementLabels[label] = id; table.insert(values, label)
					if Clone.mapping[tostring(selectedId)] == id then choice = label end
				end
			end
			replacementDrop:Refresh(values); replacementDrop:Select(choice)
		end
		Clone.syncing = false
		if detail and selectedId then
			local id = Clone.mapping[tostring(selectedId)] or selectedId
			local row
			for _, r in ipairs(p.rows) do if r.id == id then row = r end end
			detail:SetDesc(string.format("%s → %s\nKebutuhan gabungan %d | inventory %d | kurang %d",
				items[selectedId].name, items[id].name, row.needed, row.have, row.missing))
		end
	end
	function Clone.scan()
		if Clone.running or Clone.scanning or busy() then say("Matikan fitur otomatis lain sebelum scan."); return false end
		Clone.scanning = true; Clone.gen += 1
		local gen = Clone.gen
		task.spawn(function()
			Clone.nativeThread()
			local ok, err = pcall(function()
				local W, _, _, items = worldReady()
				local grid, name = W.fg, W.name
				if not W.areas or type(W.areas.holder) ~= "function" then error("Data area lock belum siap. Tunggu lalu scan ulang.", 0) end
				local function alive() return not Hub.dead and Clone.gen == gen and Clone.scanning and Bind.W == W and W.fg == grid and W.name == name end
				local function check() task.wait(); if not alive() then error("Scan dibatalkan: world berubah.", 0) end end
				local owner = W.lock and tonumber(W.lock.owner) == Players.LocalPlayer.UserId
				local s = Clone.capture(W, items, owner, check)
				for n, t in ipairs(s.tiles) do
					local d = items[t.id]
					if owner and t.layer == "fg" and d.door then
						say(string.format("Scan %s: membaca door/path (%d/%d)", name, n, #s.tiles))
						local info = rpc(W, alive, "DoorInfo", t.x, t.y)
						if type(info) == "table" then
							local data = {}
							if d.gateway then
								local gateway = require(Bind.context.Shared.Gateway)
								for i = 1, gateway.LINES do data["s" .. i] = (info.story or {})[i] or "" end
								for i = 1, gateway.BUTTONS do
									local button = (info.btns or {})[i] or {}
									data["b" .. i], data["t" .. i] = button.label or "", button.target or ""
								end
							else
								for _, key in ipairs({ "label", "dest", "id" }) do data[key] = type(info[key]) == "string" and info[key] or "" end
								data.public = info.public == true
								if d.passDoor and type(info.pass) == "string" then data.pass = info.pass end
							end
							t.meta = { kind = d.gateway and "gateway" or "door", data = data }
						else s.metadataUnavailable += 1 end
						task.wait(0.15)
					end
				end
				check()
				local valid, reason = Clone.validate(s, {}, items)
				if not valid then error(reason, 0) end
				Clone.snapshot, Clone.mapping, Clone.completedMeta = s, {}, {}
				local saved, path = save()
				Clone.refresh(inventory(W, alive))
				say(string.format("Scan %s selesai: %d layer. %s", name, #s.tiles, saved and ("JSON: " .. path) or ("Belum tersimpan: " .. path)))
			end)
			if Clone.gen == gen then Clone.scanning = false; if not ok then say("Scan berhenti: " .. tostring(err)) end end
		end)
		return true
	end
	function Clone.stop(message)
		Clone.running, Clone.scanning, Clone.cleanupOnly = false, false, false; Clone.gen += 1
		if not Clone.manualMovement then Move.stop() end
		Clone.syncing = true
		if runToggle and runToggle.Set then pcall(runToggle.Set, runToggle, false, false) end
		Clone.syncing = false
		if message then Clone.nextStatusAt=0;say(message) end
	end
	local function allowed(W, x, y)
		Clone.nativeThread()
		if W.lock ~= nil and not worldAuthority(W, Players.LocalPlayer.UserId) then return false end
		local ok, result = pcall(W.areas.mayBuild, W.lock, x, y)
		if not ok then Clone.lastPermissionError=tostring(result) end
		return ok and result == true
	end
	local function inReach(x, y)
		local c = Bind.context
		return c and type(c.inReach) == "function" and c.inReach(x, y) == true
	end
	local function standFor(W, t, distances, targetId, maxRange)
		local best
		local context = Bind.context
		local range = context and context.invUI and context.invUI.buildRange and context.invUI.buildRange() or 2.5
		if maxRange then range = math.min(range, maxRange) end
		local radius = math.ceil(range) + 1
		local height = context and context.H or 1
		for y = math.max(0, t.y - radius), math.min(W.h - 2, t.y + radius) do
			for x = math.max(0, t.x - radius), math.min(W.w - 1, t.x + radius) do
				local cost = distances and distances[keyOf(x, y)]
				if not cost or math.abs(x-t.x)>range or math.abs(t.y+0.5-(y+1-height/2))>range
					or not Path.standable(x,y) then continue end
				local visible = true
				if cost and W.needsWay and W.needsWay(context.Items[targetId or t.id]) then
					if context.Shared then
						visible = require(context.Shared.AreaLock).wayOpen(x,math.floor(y+1-height/2),t.x,t.y,function(px,py)
							return px>=0 and px<W.w and py>=0 and py<W.h and ((px==t.x and py==t.y) or not Bind.solid(px,py))
						end)
					else
					local steps = math.ceil(math.max(math.abs(x - t.x), math.abs(y - t.y)) * 8)
					for step = 1, steps - 1 do
						local k = step / steps
						local px = math.floor(x + 0.5 + (t.x - x) * k)
						local py = math.floor(y + 1 - height / 2 + (t.y + 0.5 - (y + 1 - height / 2)) * k)
						if (px ~= t.x or py ~= t.y) and Bind.solid(px, py) then visible = false; break end
					end
					end
				end
				if cost and visible and Path.standable(x, y) and math.abs(x - t.x) <= range
					and math.abs(t.y + 0.5 - (y + 1 - height / 2)) <= range
					and not (x == t.x and y == t.y and t.layer == "fg") then
					if not best or cost < best.cost then best = { x = x, y = y, cost = cost } end
				end
			end
		end
		return best
	end
	function Clone.start()
		if Clone.running then return true end
		if Clone.scanning or busy() or Clone.pending then say("Tunggu proses lain selesai sebelum membangun."); return false end
		local s = Clone.snapshot
		if not s or #s.tiles == 0 then say("Scan atau muat desain terlebih dahulu."); return false end
		if Clone.target == "" then say("Isi nama world tujuan terlebih dahulu."); return false end
		Clone.running = true; Clone.gen += 1
		Clone.completedMeta = {}
		local gen = Clone.gen
		task.spawn(function()
			Clone.nativeThread()
			local ok, err = xpcall(function()
				local W, inv, state, items = worldReady()
				if W.name == s.source then error("World sumber dipertahankan. Masuk ke world tujuan yang berbeda.", 0) end
				if W.name ~= Clone.target then error("Masuk ke world tujuan " .. Clone.target .. " terlebih dahulu.", 0) end
				if W.w ~= s.width or W.h ~= s.height then error("Ukuran world tujuan berbeda dari desain.", 0) end
				if W.lock ~= nil and not worldAuthority(W, Players.LocalPlayer.UserId) then error("World tujuan terkunci; perlu akses owner/admin.", 0) end
				local valid, reason = Clone.validate(s, Clone.mapping, items)
				if not valid then error(reason, 0) end
				local name, grid = W.name, W.fg
				local function alive()
					return not Hub.dead and Clone.running and Clone.gen == gen and Bind.W == W and W.fg == grid
						and W.name == name and not worldPickerVisible() and not busy()
				end
				local counts = inventory(W, alive)
				local p = Clone.plan(s, Clone.mapping, W, counts, items)
				Clone.refresh(counts)
				if p.error then error(p.error, 0) end
				if not Clone.cleanupOnly and p.protected > 0 then error("Ada " .. p.protected .. " tile desain bertabrakan dengan Main Door/Bedrock/lock. Siapkan lokasi tujuan dahulu.", 0) end
				if not Clone.cleanupOnly and p.conflicts > 0 and not Clone.replaceOccupied then error("Ada " .. p.conflicts .. " tile desain yang masih terisi. Aktifkan bersihkan tile desain atau kosongkan dahulu.", 0) end
				local pending, metadata = {}, {}
				for _, t in ipairs(Clone.cleanupOnly and {} or p.layout.tiles) do
					local id = Clone.mapping[tostring(t.id)] or t.id
					if not Clone.matches(W, t, id) then pending[#pending + 1] = { tile = t, id = id } end
					local remote, payload = Clone.payload(t, id, items, s.source, name)
					if remote then
						metadata[#metadata + 1] = {tile=t,id=id,remote=remote,payload=payload,key=name..":"..t.y..":"..t.x..":"..id}
					end
				end
				local placed, metaDone = 0, 0
				local nextInventoryAt = os.clock() + 3
				Clone.scaffolds = {}
				local scaffoldFile = "HumanHub/CloneWorld/scaffolds-" .. name .. ".json"
				pcall(function()
					for _, t in ipairs(HttpService:JSONDecode(readfile(scaffoldFile))) do
						if int(t.x,0,W.w-1) and int(t.y,0,W.h-1) and at(W,"fg",t.x,t.y)==2 then table.insert(Clone.scaffolds,t) end
					end
				end)
				local function saveScaffolds()
					writefile(scaffoldFile, HttpService:JSONEncode(Clone.scaffolds))
				end

				local function applyMetadata(t,id,remote,payload,metaKey)
				local result = rpc(W, alive, remote, t.x, t.y, payload)
				if result == false then error("Server menolak perubahan isi door/sign.", 0) end
				task.wait(0.2)
				if remote == "EditSign" then
						for _=1,5 do
							if W.signs and (W.signs[t.y * W.w + t.x] or "")==payload then break end
							task.wait(.15);if not alive() then error("Penyalinan isi dijeda.",0) end
						end
						if not W.signs or (W.signs[t.y * W.w + t.x] or "") ~= payload then error("Teks sign belum terkonfirmasi.", 0) end
				else
					local info = rpc(W, alive, "DoorInfo", t.x, t.y)
					if type(info) ~= "table" then error("Isi door belum terkonfirmasi.", 0) end
					for k, v in pairs(payload) do
						local actual = info[k]
						if k:match("^s%d+$") then actual = (info.story or {})[tonumber(k:sub(2))] or ""
						elseif k:match("^[bt]%d+$") then
							local b = (info.btns or {})[tonumber(k:sub(2))] or {}
							actual = k:sub(1,1) == "b" and (b.label or "") or (b.target or "")
						end
						if (actual == nil and type(v) == "string" and v ~= "") or (actual ~= nil and actual ~= v) then error("Isi door berbeda dari desain; periksa batas teks game.", 0) end
					end
				end
					Clone.completedMeta[metaKey]=true;metaDone+=1
				end

				Path.clearEdges()
				while (#pending > 0 or (Clone.manualMovement and not Clone.cleanupOnly)) and alive() do
					Clone.nativeThread()
					state = Bind.state()
					if not state or state.dead or not state.grounded then
						if Clone.manualMovement then task.wait(.15);continue end
						error("Karakter belum siap/berdiri. Lanjutkan setelah siap.", 0)
					end
					if Clone.manualMovement then
						local applied=false
						for n,m in ipairs(metadata) do
							if n%64==0 then task.wait();if not alive() then error("Penyalinan isi dijeda.",0) end end
							local t,id=m.tile,m.id
							if Clone.matches(W,t,id) and inReach(t.x,t.y) and allowed(W,t.x,t.y)
								and (not W.wayBlocked or not W.wayBlocked(t.x,t.y)) then
								say("Menyalin isi "..items[id].name.." "..t.x..","..t.y)
								applyMetadata(t,id,m.remote,m.payload,m.key)
								table.remove(metadata,n);applied=true;break
							end
						end
						if applied then continue end
						if #pending==0 then
							if #metadata==0 then break end
							say("Blok selesai. Dekati door/path/sign untuk menyalin isi | sisa "..#metadata)
							task.wait(.2);continue
						end
					end
					-- Keep missing materials pending and discover refills without a restart.
					if os.clock() >= nextInventoryAt then
						counts = inventory(W, alive)
						nextInventoryAt = os.clock() + 3
						-- Inventory polling must not rebuild dropdowns or rescan the layout.
					end
					local distances = Clone.manualMovement and {[keyOf(math.floor(state.x),math.floor(state.y-.0001))]=0}
						or Path.explore(math.floor(state.x), math.floor(state.y - 0.0001), 6000)
					local best, index, rank
					local waitingStock = 0
					for n, taskItem in ipairs(pending) do
						-- Yield before any continue, including missing/out-of-range tiles.
						if n%64==0 then task.wait();if not alive() then error("Pembangunan dijeda.",0) end end
						local t, id = taskItem.tile, taskItem.id
						if (counts[id] or 0) < 1 then waitingStock += 1; continue end
						-- Background replacement would hit foreground first. Keep
						-- that task pending while continuing other reachable tiles.
						if t.layer=="bg" and at(W,"fg",t.x,t.y)~=0 and at(W,"bg",t.x,t.y)~=0
							and not Clone.matches(W,t,id) then continue end
						if (taskItem.retryAt or 0)>os.clock() then continue end
						if Clone.manualMovement and (not inReach(t.x,t.y) or (W.needsWay and W.needsWay(items[id]) and W.wayBlocked(t.x,t.y))) then continue end
						if allowed(W, t.x, t.y) then
							local stand = Clone.manualMovement and {cost=0,x=math.floor(state.x),y=math.floor(state.y-.0001)}
								or standFor(W, t, distances, id)
							local priority = t.layer == "bg" and 0 or (items[id].solid == true and 2 or 1)
							if stand and (not best or priority < rank or (priority == rank and stand.cost < best.cost)) then
								best, index, rank = stand, n, priority
							end
						end
					end
					if not best then
						if waitingStock > 0 then
							say("Stok kurang dilewati: "..waitingStock.." tile menunggu barang. Dekati tile lain; isi ulang akan terdeteksi otomatis | sisa "..#pending)
							task.wait(.2);continue
						end
						if Clone.manualMovement then say("Gerak manual: arahkan karakter ke bagian desain yang belum terpasang | sisa "..#pending);task.wait(.2);continue end
						local nodes=0;for _ in pairs(distances or {})do nodes+=1 end
						Clone.noRoute={nodes=nodes,x=state.x,y=state.y,range=Bind.context.invUI.buildRange(),permission=Clone.lastPermissionError}
						Path.clearEdges()
						error(#pending .. " tile tersisa belum terjangkau. Jalur melalui blok/platform desain belum terbuka.", 0)
					end
					local taskItem = pending[index]
					local t, id = taskItem.tile, taskItem.id
					say(string.format("Membangun %s (%s %d,%d) | %d tersisa", items[id].name, t.layer, t.x, t.y, #pending))
					if not Clone.manualMovement then
						if not Path.moveTo(best.x, best.y, alive) then error("Jalur menuju tile " .. t.x .. "," .. t.y .. " gagal. Buka jalur dan lanjutkan.", 0) end
						Move.release()
					end
					if Clone.manualMovement and (not inReach(t.x,t.y) or not Bind.state().grounded) then task.wait(.1);continue end
					if not alive() or not allowed(W, t.x, t.y) or not inReach(t.x, t.y) then error("Posisi/izin berubah sebelum pemasangan.", 0) end
					if (counts[id] or 0) < 1 then continue end
					-- Native hit always hits foreground first. Never remove unrelated
					-- foreground while trying to replace a background layer.
					if t.layer == "bg" and at(W, "fg", t.x, t.y) ~= 0 and at(W,"bg",t.x,t.y)~=0
						and not Clone.matches(W,t,id) then task.wait(.1);continue end
					if at(W, t.layer, t.x, t.y) ~= 0 and not Clone.matches(W, t, id) then
						if not Clone.replaceOccupied then error("Tile target terisi barang lain.", 0) end
						local cleared = Clear.work(W, { x = t.x, y = t.y }, alive, function(world, x, y)
							if not allowed(world, x, y) then return nil end
							local current = at(world, t.layer, x, y)
							return current ~= 0 and not Clone.matches(world, t, id) and not Dig.isProtected(current, x, y) and t.layer or nil
						end)
						if not cleared or at(W, t.layer, t.x, t.y) ~= 0 then error("Penghalang tile belum bisa dibersihkan.", 0) end
					end
					if not alive() then error("Pembangunan dijeda.", 0) end
					if at(W, t.layer, t.x, t.y) ~= id then
						if W.needsWay and W.needsWay(items[id]) and W.wayBlocked(t.x, t.y) then error("Jalur pemasangan terhalang.", 0) end
						-- Respect the native action clock instead of adding a fixed
						-- 350 ms pause after every tile regardless of network speed.
						while alive() and os.clock() < (tonumber(W.actAt) or 0)+.015 do task.wait(.02) end
						if not alive() then error("Pemasangan dijeda.",0) end
						if Clone.manualMovement and (not inReach(t.x,t.y) or not Bind.state().grounded
							or (W.needsWay and W.needsWay(items[id]) and W.wayBlocked(t.x,t.y))) then task.wait(.05);continue end
						pcall(inv.select, inv, id)
						local before = counts[id] or 0
						local localBefore=type(inv.count)=="function" and inv:count(id) or nil
						-- Send without the game's optimistic local tile update. Only
						-- the server echo may make this tile count as installed.
						Bind.setTile(t.layer, t.x, t.y, id, false, t.flip == true, true)
						inv:remove(id, 1)
						task.wait(0.15)
						counts = inventory(W, alive)
						for _=1,3 do
							if (counts[id] or 0)==before-1 then break end
							task.wait(.2);counts=inventory(W,alive)
						end
						nextInventoryAt = os.clock() + 3
						-- The origin client does not always receive its own tile echo.
						-- Apply the native visual update only after the server consumed
						-- exactly one item, without sending a second placement packet.
						if (counts[id] or 0)==before-1 and not Clone.matches(W,t,id) then
							local current=at(W,t.layer,t.x,t.y)
							if current==0 or current==id then Bind.setTile(t.layer,t.x,t.y,id,true,t.flip==true) end
						end
						if localBefore and type(inv.add)=="function" and inv:count(id)==localBefore-1 then
							local delta=(counts[id] or 0)-inv:count(id)
							if delta>0 then inv:add(id,delta) elseif delta<0 then inv:remove(id,-delta) end
						end
						if not Clone.matches(W, t, id) or (counts[id] or 0) ~= before - 1 then
							if Clone.manualMovement and not Clone.matches(W,t,id) and (counts[id] or 0)==before then
								taskItem.retryAt=os.clock()+1.5
								say("Tile "..t.x..","..t.y.." belum terpasang. Dekati dari jalur terbuka; akan dicoba lagi.")
								continue
							end
							error("Pemasangan belum terkonfirmasi server di " .. t.x .. "," .. t.y .. ". Proses dihentikan untuk cek ulang.", 0)
						end
						placed += 1
					end
					table.remove(pending, index)
				end
				-- Door/sign configured after construction so final routes are available.
				for _, t in ipairs((Clone.cleanupOnly or Clone.manualMovement) and {} or p.layout.tiles) do
					if not alive() then error("Pembangunan dijeda.", 0) end
					local id = Clone.mapping[tostring(t.id)] or t.id
					local remote, payload = Clone.payload(t, id, items, s.source, name)
					local metaKey = name .. ":" .. t.y .. ":" .. t.x .. ":" .. id
					if remote and not Clone.completedMeta[metaKey] then
						state = Bind.state()
						local distances = state and Path.explore(math.floor(state.x), math.floor(state.y - 0.0001), 6000)
						local stand = standFor(W, t, distances)
						if not stand or not Path.moveTo(stand.x, stand.y, alive) or not alive() or not inReach(t.x, t.y)
							or not allowed(W, t.x, t.y) or at(W, "fg", t.x, t.y) ~= id then
							error("Isi door/sign belum terpasang di " .. t.x .. "," .. t.y .. ". Buka jalur lalu lanjutkan.", 0)
						end
						Move.release(); say("Menyalin isi door/sign " .. t.x .. "," .. t.y)
						applyMetadata(t,id,remote,payload,metaKey)
					end
				end
				-- Remove only confirmed temporary Dirt recorded by this builder.
				table.sort(Clone.scaffolds,function(a,b)return a.y<b.y end)
				while not Clone.manualMovement and #Clone.scaffolds>0 do
					state=Bind.state()
					local d=Path.explore(math.floor(state.x),math.floor(state.y-.0001),6000)
					local index,stand
					local punchRange=Bind.context.invUI and Bind.context.invUI.punchRange and Bind.context.invUI.punchRange() or 2.5
					for n,t in ipairs(Clone.scaffolds) do
						if at(W,"fg",t.x,t.y)~=2 then index=n;break end
						local candidate=standFor(W,{x=t.x,y=t.y,id=2,layer="fg"},d,2,punchRange)
						if candidate and (not stand or candidate.cost<stand.cost) then index,stand=n,candidate end
					end
					if not index then error("Masih ada Dirt sementara yang belum terjangkau dari desain.",0) end
					local t=Clone.scaffolds[index]
					if at(W,"fg",t.x,t.y)==2 then
						if not stand or not Path.moveTo(stand.x,stand.y,alive) or not allowed(W,t.x,t.y) then error("Desain terpasang; pijakan sementara belum terjangkau untuk dibersihkan.",0) end
						Move.release();say("Membersihkan Dirt sementara "..t.x..","..t.y.." | sisa "..#Clone.scaffolds)
						for _=1,20 do
							if not alive() then error("Pembersihan dijeda.",0) end
							if at(W,"fg",t.x,t.y)~=2 then break end
							if not Bind.context.inReach(t.x,t.y,punchRange) then error("Pijakan di luar jangkauan pukul gear.",0) end
							Dig.punch(t.x,t.y,false,true,false,false,alive);task.wait(.08)
						end
						if at(W,"fg",t.x,t.y)==2 then error("Pijakan sementara belum bersih.",0) end
					end
					table.remove(Clone.scaffolds,index);saveScaffolds()
				end
				Clone.refresh(counts)
				if not alive() then error("Pembangunan dijeda.", 0) end
				Clone.stop(Clone.manualMovement and "Semua blok desain dan isi door/sign selesai disalin. Sisa Dirt sementara diproses terpisah." or (Clone.cleanupOnly and "Dirt sementara sudah bersih; lanjutkan pembangunan desain." or string.format("Clone selesai di %s: %d blok dipasang, %d isi disalin. %d isi dilewatkan karena jenis pengganti berbeda.", name, placed, metaDone, p.metadataSkipped)))
			end, function(reason) return tostring(reason) .. "\n" .. debug.traceback() end)
			if not ok then Clone.lastError = err; log("Clone World: " .. tostring(err)) end
			if Clone.gen == gen then Clone.stop(ok and "Clone selesai." or ("Clone dijeda: " .. tostring(err):match("^[^\n]+"))) end
		end)
		return true
	end
	scanSec:Button({ Title = "Scan world ini dan simpan JSON", Callback = Clone.scan })
	scanSec:Input({ Title = "File desain", Value = Clone.filename, Callback = function(value)
		if Clone.running or Clone.scanning then return end
		if type(value) == "string" and value:match("%.json$") and not value:find("..", 1, true) and not value:find(":", 1, true) then Clone.filename = value end
	end })
	function Clone.load()
		if Clone.running or Clone.scanning then say("Jeda proses dahulu."); return end
		local ok, err = pcall(function()
			local data = HttpService:JSONDecode(readfile(Clone.filename))
			local items = findItemDB()
			local valid, reason = Clone.validate(data.design, data.mapping or {}, items)
			if not valid then error(reason, 0) end
			Clone.snapshot, Clone.mapping, Clone.completedMeta = data.design, data.mapping or {}, {}
			if type(data.target) == "string" and #data.target <= 24 and data.target:match("^[A-Z0-9]+$") then
				Clone.setTarget(data.target)
			end
			Clone.refresh(); say("Desain " .. data.design.source .. " dimuat. Isi world tujuan sebelum mulai.")
		end)
		if not ok then say("Gagal memuat: " .. tostring(err)) end
		return ok
	end
	scanSec:Button({ Title = "Muat desain dari file", Callback = Clone.load })
	local materialsSec = tab:Section({ Title = "2. Kebutuhan dan blok pengganti", Opened = true })
	report = materialsSec:Paragraph({ Title = "Barang cukup / kurang", Desc = "Scan desain dahulu." })
	sourceDrop = materialsSec:Dropdown({ Title = "Item dalam desain", Values = { "Scan dahulu" }, Value = "Scan dahulu", Callback = function(label)
		if Clone.syncing or Clone.running or Clone.scanning then return end
		selectedId = sourceLabels[label]; if selectedId then Clone.refresh() end
	end })
	replacementDrop = materialsSec:Dropdown({ Title = "Ganti dengan item di inventory", Values = { "Gunakan item asli" }, Value = "Gunakan item asli", Callback = function(label)
		if Clone.syncing or Clone.running or Clone.scanning or not selectedId then return end
		Clone.mapping[tostring(selectedId)] = replacementLabels[label]
		Clone.completedMeta = {}; save(); Clone.refresh()
	end })
	detail = materialsSec:Paragraph({ Title = "Item terpilih", Desc = "Pengganti berlaku ke semua tile item yang dipilih. Kebutuhan beberapa item dengan pengganti sama digabung." })
	materialsSec:Button({ Title = "Refresh kebutuhan dari server", Callback = function()
		if Clone.running or Clone.scanning then say("Jeda proses sebelum refresh."); return end
		task.spawn(function()
			local ok, err = pcall(function()
				local W = worldReady(); local grid = W.fg
				local counts = inventory(W, function() return not Hub.dead and Bind.W == W and W.fg == grid end)
				Clone.refresh(counts)
			end)
			if not ok then say(tostring(err)) end
		end)
	end })
	local buildSec = tab:Section({ Title = "3. Bangun di world tujuan", Opened = true })
	function Clone.setTarget(value)
		if Clone.running or Clone.scanning then return end
		local name = tostring(value):upper():gsub("%s+", "")
		if name == "" or (#name <= 24 and name:match("^[A-Z0-9]+$")) then
			Clone.target = name; Clone.completedMeta = {}
			if targetInput and targetInput.Value ~= name and targetInput.Set then
				Clone.syncing = true; pcall(targetInput.Set, targetInput, name); Clone.syncing = false
			end
			if Clone.snapshot then save(); Clone.refresh() end
		end
	end
	targetInput = buildSec:Input({ Title = "World tujuan", Placeholder = "Nama world lain", Value = "", Callback = function(value)
		if not Clone.syncing then Clone.setTarget(value) end
	end })
	function Clone.go()
		if Clone.running or Clone.scanning or busy() or Clone.pending then say("Jeda proses lain dahulu."); return end
		if not Clone.snapshot or Clone.target == "" or Clone.target == Clone.snapshot.source then say("Scan desain dan isi world tujuan yang berbeda dahulu."); return end
		if Bind.W and Bind.W.name == Clone.target then Clone.refresh(); say("Sudah di world tujuan. Periksa kebutuhan lalu aktifkan Mulai / lanjut."); return end
		if not Bind.context or type(Bind.context.exitWorld) ~= "function" then say("World belum siap untuk keluar."); return end
		local queue = queue_on_teleport or queueonteleport or queue_on_tp
		if type(queue) ~= "function" then say("Executor tidak mendukung lanjut hub setelah teleport. Masuk manual lalu muat JSON."); return end
		local saved, reason = save()
		if not saved then say("Desain belum tersimpan: " .. tostring(reason)); return end
		local current = Hub.recovery.read()
		if current then say("Masih ada pemulihan fitur lain. Matikan fitur tersebut dahulu."); return end
		if not Hub.recovery.write({ mode = "clone", world = Clone.target, designFile = Clone.filename,
			attempts = 0, expires = os.time() + 600 }) then say("Gagal menyimpan tujuan."); return end
		Hub.recovery.arm()
		if not Hub.recovery.queued then Hub.recovery.write({}); say("Antrean teleport gagal. Masuk manual lalu muat desain."); return end
		say("Menuju " .. Clone.target .. "; desain akan dimuat dalam keadaan jeda.")
		Bind.context.exitWorld()
	end
	buildSec:Button({ Title = "Masuk world tujuan (belum membangun)", Callback = Clone.go })
	buildSec:Toggle({ Title = "Bersihkan tile desain yang berbeda", Value = false,
		Desc = "Hanya membersihkan penghalang tepat di koordinat yang akan dipasang. Lock, Main Door, Bedrock, dan tile di luar desain dipertahankan.",
		Callback = function(on) if not Clone.running then Clone.replaceOccupied = on == true end end })
	buildSec:Toggle({ Title = "Gerak Manual + Auto Place", Value = true,
		Desc = "Kamu mengarahkan karakter. Script memasang blok sesuai desain dalam jangkauan gear, menunggu saat jauh, dan tidak menggerakkan karakter atau menambah Dirt.",
		Callback = function(on)
			if Clone.running then Clone.stop("Mode gerak berubah; aktifkan Mulai / lanjut lagi.") end
			Clone.manualMovement = on == true
		end })
	runToggle = buildSec:Toggle({ Title = "Mulai / lanjut Clone World", Value = false,
		Desc = "Jangkauan mengikuti gear yang dipakai, termasuk Ring of Range. Gunakan blok dan platform desain sebagai pijakan; tidak memasang Dirt tambahan. Tile yang sudah sesuai tidak dipasang ulang saat dilanjutkan.",
		Callback = function(on)
			if Clone.syncing then return end
			if on then if not Clone.start() then Clone.syncing = true; pcall(runToggle.Set, runToggle, false, false); Clone.syncing = false end
			else Clone.stop("Clone dijeda manual.") end
		end })
	buildSec:Button({ Title = "Hentikan scan / pembangunan", Callback = function() Clone.stop("Clone dihentikan manual.") end })
	function Clone.resume(saved)
		if Clone.resuming then return end
		Clone.resuming = true
		task.spawn(function()
			Clone.nativeThread()
			local deadline = os.clock() + 120
			local ok, err = pcall(function()
				if type(saved.designFile) ~= "string" or not saved.designFile:match("%.json$")
					or saved.designFile:find("..",1,true) or saved.designFile:find(":",1,true) then error("File desain pemulihan tidak valid.", 0) end
				while not Hub.dead and os.clock() < deadline do
					local current = Hub.recovery.read()
					if not current or current.mode ~= "clone" or current.world ~= saved.world then return end
					Bind.resolve(true)
					local W, state = Bind.W, Bind.state()
					if W and W.name ~= "" and state and state.active and not state.dead and not worldPickerVisible() then
						if W.name ~= saved.world then error("World aktif berbeda dari tujuan clone.", 0) end
						Clone.filename = saved.designFile
						if not Clone.load() then error("Desain belum bisa dimuat.", 0) end
						Clone.setTarget(saved.world)
						local env = getgenv and getgenv() or _G
						if env.__HumanHubPreloadGuard then pcall(env.__HumanHubPreloadGuard.restore) end
						Hub.recovery.write({})
						if tab.Select then pcall(tab.Select, tab) end
						say("Desain " .. Clone.snapshot.source .. " siap di " .. saved.world .. ". Periksa kebutuhan, lalu aktifkan Mulai / lanjut.")
						return
					end
					task.wait(1)
				end
				if not Hub.dead then error("World tujuan belum siap. Muat desain dari file setelah masuk.", 0) end
			end)
			Clone.resuming = false
			if not ok and not Hub.dead then Hub.recovery.write({}); say("Pemulihan clone: " .. tostring(err)) end
		end)
	end
	Hub.onUnload(function() Clone.running, Clone.scanning = false, false; Clone.gen += 1; pcall(Move.release) end)
end
--// ===== END CLONE WORLD =====


-- ---- Tab Vend ----
do
	local Stock = Hub.vendStock
	local vendTab = Window:Tab({ Title = "Vend", Icon = "store" })
	Hub.ui.vendTab = vendTab
	local section = vendTab:Section({ Title = "Auto Stock", Opened = true })
	section:Paragraph({ Title = "Lewati vend untuk mengisi stok",
		Desc = "Barang di backpack otomatis ditambahkan ke vend milikmu saat kamu lewat tepat di dekatnya, termasuk seed, blok, pakaian, pack, dan alat surgery. Jenis barang mengikuti isi vend, termasuk vend stok 0 yang masih menyimpan ID barang. Vend tanpa jenis barang dan tool yang tidak bisa dijual dilewati. Jumlah mengikuti isi backpack dan kapasitas mesin. Jeda otomatis selama farm, Open SSP, atau surgery berjalan." })
	local status = section:Paragraph({ Title = "Status Auto Stock", Desc = Stock.status })
	local toggle
	Stock.onStatus = function(message)
		if status and status.SetDesc then pcall(status.SetDesc, status, message) end
		if toggle and toggle.Set and toggle.Value ~= Stock.running then
			Stock.syncingUI = true
			pcall(toggle.Set, toggle, Stock.running, false)
			Stock.syncingUI = false
		end
	end
	toggle = section:Toggle({ Title = "Auto Stock Vend", Value = false,
		Desc = "Isi seluruh barang yang cocok tanpa membuka vend atau mengetik jumlah.",
		Callback = function(on)
			if Stock.syncingUI then return end
			if on then Stock.start() else Stock.stop("Auto Stock dimatikan") end
			Stock.onStatus(Stock.status)
		end })
end

-- ---- Vend Price UI ----
do
	local Price = Hub.vendPrice
	local section = Hub.ui.vendTab:Section({ Title = "Harga dari dashboard", Opened = true })
	section:Paragraph({ Title = "Samakan harga saat lewat",
		Desc = "Di web, terapkan median/rata-rata jika diinginkan, lalu klik Unduh harga untuk Human Hub. Pindahkan ssp-harga-vend.json ke Hasil Scan Vend (Real), muat di sini, lalu aktifkan. Vend milikmu mengikuti harga Daftar Seed dalam file; seed tanpa harga dilewati. Ganti file saat harga web diperbarui; file diperiksa otomatis tiap 5 detik." })
	local status = section:Paragraph({ Title = "Status Auto Change Price", Desc = Price.status })
	local toggle
	Price.onStatus = function(message)
		if status and status.SetDesc then pcall(status.SetDesc, status, message) end
		if toggle and toggle.Set and toggle.Value ~= Price.running then
			Price.syncingUI = true
			pcall(toggle.Set, toggle, Price.running, false)
			Price.syncingUI = false
		end
	end
	section:Input({ Title = "File harga web", Value = Price.filename, Placeholder = "ssp-harga-vend.json",
		Callback = function(value) Price.setFilename(value) end })
	section:Button({ Title = "Muat harga dashboard", Callback = function() Price.load() end })
	toggle = section:Toggle({ Title = "Auto Change Price", Value = false,
		Desc = "Saat melewati vend, ubah hanya harga yang berbeda. Bisa aktif bersama Auto Stock.",
		Callback = function(on)
			if Price.syncingUI then return end
			if on then Price.start() else Price.stop("Auto Change Price dimatikan") end
			Price.onStatus(Price.status)
		end })
end

-- ---- Vend Buy UI ----
do
	local Buy=Hub.vendBuy
	local section=Hub.ui.vendTab:Section({Title="Auto Buy seed murah",Opened=true})
	section:Paragraph({Title="Beli di vend orang saat lewat",
		Desc="Memakai File harga web di atas sebagai acuan harga jualmu. Hanya beli jika harga per seed minimal 25% lebih murah dari acuan, termasuk selisih tepat 25%. Selisih di bawah 25% dan vend milikmu dilewati. Lot maksimal mengikuti kelipatan paket vend, stok tersedia, saldo WL termasuk pecahannya, dan ruang backpack sampai 200 seed per jenis. File diperiksa ulang tiap 5 detik."})
	local status=section:Paragraph({Title="Status Auto Buy",Desc=Buy.status})
	local toggle
	Buy.onStatus=function(message)
		if status and status.SetDesc then pcall(status.SetDesc,status,message) end
		if toggle and toggle.Set and toggle.Value~=Buy.running then
			Buy.syncingUI=true;pcall(toggle.Set,toggle,Buy.running,false);Buy.syncingUI=false
		end
	end
	toggle=section:Toggle({Title="Auto Buy Vend Murah",Value=false,
		Desc="Gunakan saldo WL untuk lot maksimal jika harga minimal 25% lebih murah dari harga jualmu.",
		Callback=function(on)
			if Buy.syncingUI then return end
			if on then Buy.start() else Buy.stop("Auto Buy dimatikan") end
			Buy.onStatus(Buy.status)
		end})
end

-- ---- Vend Collect UI ----
do
	local Collect=Hub.vendCollect
	local section=Hub.ui.vendTab:Section({Title="Auto Collect World Lock",Opened=true})
	section:Paragraph({Title="Ambil hasil penjualan saat lewat",
		Desc="Lewati vend milikmu untuk menarik hasil penjualan langsung ke backpack. Berjalan untuk Vending Machine dan DigiVend, termasuk mesin stok kosong yang masih punya hasil penjualan. Total dihitung setara WL, termasuk DL/BGL. Bisa aktif bersama fitur vend lainnya."})
	local status=section:Paragraph({Title="Status Auto Collect WL",Desc=Collect.status})
	local toggle
	Collect.onStatus=function(message)
		if status and status.SetDesc then pcall(status.SetDesc,status,message) end
		if toggle and toggle.Set and toggle.Value~=Collect.running then
			Collect.syncingUI=true;pcall(toggle.Set,toggle,Collect.running,false);Collect.syncingUI=false
		end
	end
	toggle=section:Toggle({Title="Auto Collect WL Vend",Value=false,
		Desc="Tarik otomatis hasil penjualan vend milikmu saat berada dalam jangkauan.",
		Callback=function(on)
			if Collect.syncingUI then return end
			if on then Collect.start() else Collect.stop("Auto Collect WL dimatikan") end
			Collect.onStatus(Collect.status)
		end})
end

-- ---- Tab Info ----
do
	local section = infoTab:Section({ Title = "Ekspor harga vend", Opened = true })
	local status = section:Paragraph({ Title = "Status ekspor", Desc = "Masuk ke world yang mau dibandingkan, lalu ekspor. Ulangi di world lain untuk mendapatkan file terpisah." })
	section:Button({
		Title = "Ekspor vend world ini",
		Desc = "Simpan harga dan stok vend yang berisi seed dalam Daftar Seed SSP dashboard.",
		Callback = function()
			local ok, success, message = pcall(Hub.exportVendSnapshot)
			if not ok then
				log("Ekspor vend gagal: " .. tostring(success))
				message = "Gagal mengekspor vend. Coba lagi dan periksa penyimpanan executor."
			end
			status:SetDesc(message)
			WindUI:Notify({Title = ok and success and "File vend tersimpan" or "Ekspor vend", Content = message, Duration = 6})
		end,
	})
	local priceFilename = "ssp-harga-vend.json"
	section:Input({
		Title = "File harga dashboard",
		Desc = "Unduh dari Daftar Seed, lalu pindahkan file ke folder Hasil Scan Vend (Real).",
		Value = priceFilename,
		Placeholder = "ssp-harga-vend.json",
		Callback = function(value) priceFilename = tostring(value or "") end,
	})
	section:Button({
		Title = "Cocokkan harga vend",
		Desc = "Lihat harga lama, harga dari dashboard, dan koordinat vend untuk diedit.",
		Callback = function()
			local ok, success, message = pcall(Hub.compareVendPrices, priceFilename)
			if not ok then
				log("Gagal mencocokkan harga: " .. tostring(success))
				message = "Gagal mencocokkan harga. Pastikan world sudah dimuat dan file ada di Workspace Real."
			end
			status:SetDesc(message)
			WindUI:Notify({Title = "Pencocokan harga vend", Content = message, Duration = 6})
		end,
	})
end

infoTab:Section({ Title = "Fitur", Opened = true }):Paragraph({
	Title = "Sudah ada",
	Desc = "1) Auto Factory: harvest hingga blok penuh/tak ada tree, PNB hingga blok habis/seed penuh, plant hingga seed habis, lalu ulangi. 2) Auto Harvest/Plant terpisah. 3) PNB. 4) Dirt Farm. 5) Auto Clear World.",
})

infoTab:Section({ Title = "Keamanan", Opened = true }):Paragraph({
	Title = "Tanpa teleport",
	Desc = "Kecepatan gerak mengikuti jalan normal game (~7 tile/detik). Kalau tombol tertahan, tekan tombol Stop atau RightShift untuk menutup menu lalu jalankan ulang.",
})

infoTab:Section({ Title = "Catatan", Opened = true }):Paragraph({
	Title = "Lava & blok terkunci",
	Desc = "Tile lava (id 4), Bedrock, pintu, dan lock dilewati - tidak digali.",
})

-- ---- Status ke Discord ----
-- Muat pengaturan sebelum UI dibuat supaya kolom URL/interval langsung
-- terisi nilai yang tersimpan (Discord.start() dipanggil setelah ini).
if not Discord.file then
	discordLoadConfig()
end
local discordSec = infoTab:Section({ Title = "Status ke Discord", Opened = false })
local discordShown = nil
local discordStatusPara = discordSec:Paragraph({ Title = "Status Discord", Desc = Discord.status })
local function discordSay(text)
	text = tostring(text or "-")
	if text == discordShown then
		return
	end
	discordShown = text
	if discordStatusPara then
		if discordStatusPara.SetDesc then
			pcall(discordStatusPara.SetDesc, discordStatusPara, text)
		elseif discordStatusPara.SetTitle then
			pcall(discordStatusPara.SetTitle, discordStatusPara, "Status Discord: " .. text)
		end
	end
end

local function readBoxByPlaceholder(placeholder, fallback)
	-- WindUI menaruh window di gethui()/CoreGui, bukan PlayerGui.
	local roots = {}
	local okHui, hui = pcall(function()
		return gethui and gethui() or nil
	end)
	if okHui and hui then
		roots[#roots + 1] = hui
	end
	local okCore, core = pcall(function()
		return game:GetService("CoreGui")
	end)
	if okCore and core then
		roots[#roots + 1] = core
	end
	local pg = Players.LocalPlayer and Players.LocalPlayer:FindFirstChild("PlayerGui")
	if pg then
		roots[#roots + 1] = pg
	end
	for _, root in ipairs(roots) do
		local ok, found = pcall(function()
			for _, child in ipairs(root:GetDescendants()) do
				if child:IsA("TextBox") and child.PlaceholderText == placeholder then
					return child.Text
				end
			end
			return nil
		end)
		if ok and found then
			return found
		end
	end
	return fallback
end

local discordUrlTyped = Discord.url or ""

discordSec:Paragraph({
	Title = "Cara pakai",
	Desc = "Satu akun menulis satu pesan lalu pesan itu diedit ulang tiap interval (bawaan 60 detik). Tidak ada pesan tambahan, jadi panel tidak terdorong ke bawah. URL disimpan di file lokal executor, tidak ikut repo.",
})

local discordUrlInput = discordSec:Input({
	Title = "URL webhook",
	Desc = "Tempel URL webhook Discord kanal Anda.",
	Placeholder = "URL webhook Discord...",
	Value = Discord.url or "",
	Type = "Input",
	Callback = function(value)
		discordUrlTyped = tostring(value or "")
	end,
})

local discordIntervalInput = discordSec:Input({
	Title = "Interval (detik)",
	Desc = "Bawaan 60 detik. Minimal 30, maksimal 900.",
	Placeholder = "60",
	Value = tostring(Discord.interval or 60),
	Type = "Input",
	Callback = function(value)
		local n = tonumber(tostring(value or ""):match("%d+"))
		if n then
			Discord.interval = math.clamp(n, 30, 900)
		end
	end,
})

local function discordField(placeholder, element, typed)
	local box = readBoxByPlaceholder(placeholder, nil)
	if type(box) == "string" and box ~= "" then
		return box
	end
	if element and type(element.Value) == "string" and element.Value ~= "" then
		return element.Value
	end
	return typed or ""
end

local function discordApplyInputs()
	Discord.url = tostring(discordField("URL webhook Discord...", discordUrlInput, discordUrlTyped) or "")
		:gsub("^%s+", ""):gsub("%s+$", "")
	local raw = discordField("60", discordIntervalInput, tostring(Discord.interval or 60))
	local n = tonumber(tostring(raw or ""):match("%d+"))
	Discord.interval = math.clamp(n or 60, 30, 900)
	discordSaveConfig()
end
Discord.applyInputs = discordApplyInputs

discordSec:Toggle({
	Title = "Kirim status otomatis",
	Desc = "Saat aktif, pesan Discord diperbarui tiap interval.",
	Value = Discord.enabled == true,
	Callback = function(value)
		discordApplyInputs()
		Discord.enabled = value == true
		if Discord.enabled then
			Discord.failures = 0
			if not Discord.available() then
				Discord.enabled = false
				discordSay("executor ini tidak punya request/http_request (POST)")
			elseif Discord.url == "" then
				Discord.enabled = false
				discordSay("isi URL webhook dulu")
			else
				discordSay("aktif; kirim pertama...")
				task.spawn(function()
					local _, msg = pcall(Discord.push)
					discordSay(tostring(msg))
				end)
			end
		else
			discordSay("nonaktif")
		end
		discordSaveConfig()
	end,
})

discordSec:Button({
	Title = "Tes kirim sekarang",
	Desc = "Kirim/perbarui pesan sekali tanpa mengubah pengaturan.",
	Callback = function()
		discordApplyInputs()
		if not Discord.available() then
			discordSay("executor ini tidak punya request/http_request (POST)")
			return
		end
		if Discord.url == "" then
			discordSay("isi URL webhook dulu")
			return
		end
		discordSay("mengirim...")
		task.spawn(function()
			local wasEnabled = Discord.enabled
			Discord.enabled = true
			local _, msg = pcall(Discord.push)
			Discord.enabled = wasEnabled
			discordSay(tostring(msg))
		end)
	end,
})

task.spawn(function()
	while _G.__HumanHub == Hub do
		task.wait(2)
		discordSay(Discord.status)
	end
end)

log("loaded v" .. Hub.version)
Discord.start()
-- WindUI tidak auto-pilih tab: tanpa ini panel isi kelihatan kosong.
if pnbTab.Select then
	pcall(pnbTab.Select, pnbTab)
end
WindUI:Notify({ Title = "Human Hub", Content = "Siap. Pilih seed di tab Auto Farming.", Duration = 4 })

Hub.debug = {
	Bind = Bind,
	Move = Move,
	Farm = Farm,
	PNB = PNB,
	Factory = Factory,
	Surgery = Surgery,
	Malady = Hub.malady,
	SSP = Hub.ssp,
	Guard = Guard,
	Clear = Clear,
	Dig = Dig,
	Place = Place,
	Path = Path,
	startFarm = startFarm,
	startClearWorld = startClearWorld,
	startPNB = startPNB,
	startFactory = startFactory,
	sweepFloor = sweepFloor,
	descendTo = descendTo,
	rowNeedsDig = rowNeedsDig,
	collectDropsAtTile = collectDropsAtTile,
	beginPNB = beginPNB,
	finishPNBDrain = finishPNBDrain,
	factoryBaseDrops = factoryBaseDrops,
	factoryDisplaySpots = factoryDisplaySpots,
	displayDropPoint = displayDropPoint,
	storeSeeds = factoryStoreSeeds,
	centerOnTile = centerOnTile,
	Quest = Quest,
	questCheck = questCheck,
	Discord = Discord,
}

-- Load ulang harus benar-benar menghentikan loop run lama. Tanpa ini loop
-- basi tetap menggerakkan karakter dan status di window baru tidak pernah
-- berubah (dua instance berebut).
Hub.onUnload(function()
	Factory.running = false
	Factory.gen += 1
	Farm.running = false
	PNB.running = false
	pcall(Move.release)
	pcall(Move.stop)
end)

--// ===== 9. HEARTBEAT / PENJAGA =====
-- kalau karakter hilang (respawn / keluar world), hentikan bot supaya
-- tidak menekan tombol terus tanpa tujuan.
local nextStateCheck = 0
Hub.keep(RunService.Heartbeat:Connect(function()
	if not Farm.running and not PNB.running and not Factory.running then
		return
	end
	local now = os.clock()
	if now < nextStateCheck then return end
	nextStateCheck = now + 0.25
	if Factory.running and Factory.checkMalady() then return end
	local s = Bind.state()
	if not s then
		if Farm.running then
			Farm.stop("state hilang (respawn / pindah world)")
		end
		if PNB.running then
			PNB.stop("state hilang (respawn / pindah world)")
		end
		if Factory.running and not Factory.cycle then
			Factory.stop("state hilang (respawn / pindah world)")
		end
	end
end))

Hub.onUnload(function()
	Farm.running = false
	Farm.gen += 1
	PNB.running = false
	PNB.gen += 1
	Factory.running = false
	Factory.gen += 1
	Move.stop()
end)

function Hub.recovery.resume()
	if Hub.recovery.resumeRunning then return end
	local saved = Hub.recovery.read()
	if saved and saved.mode == "clone" and Hub.clone then
		Hub.clone.resume(saved)
		return
	end
	if saved and saved.mode == "materials" and Hub.materials then
		Hub.materials.resume(saved)
		return
	end
	if saved then
		Hub.recovery.resumeRunning = true
		task.spawn(function()
			local ok, err = pcall(function()
				local nextRefresh, nextNotice = 0, 0
				-- Teleport sambil minimized bisa memuat world jauh lebih lambat.
				-- Tunggu kesiapan world selama checkpoint ini masih dipilih.
				while not Hub.dead and not Factory.running do
					local current = Hub.recovery.read()
					if not current or current.world ~= saved.world or current.seedId ~= saved.seedId then return end
					if Farm.running or PNB.running or Factory.harvest or Factory.plant then return end
					local now = os.clock()
					if now >= nextRefresh then
						nextRefresh = now + 30
						current.expires = os.time() + 600
						Hub.recovery.write(current)
					end
					-- Binding awal bisa mengacu ke world kosong saat bootstrap.
					-- Perbarui juga ketika binding sebelumnya terlihat lengkap.
					if Bind.resolve(true) then
						local world = Bind.W
						local state = Bind.state()
						-- Bind can succeed before the teleport destination publishes its name.
						if world and type(world.name) == "string" and world.name ~= ""
							and state and state.active and state.grounded and not state.dead and not worldPickerVisible() then
							if world.name ~= saved.world then
								Hub.recovery.write({})
								log("Factory: world aktif berbeda dari checkpoint; pemulihan dibatalkan")
								return
							end
							if current.guardCheck then
								task.wait(2)
								continue
							end
							local env = getgenv and getgenv() or _G
							local guard = env.__HumanHubPreloadGuard
							if guard then pcall(guard.restore) end
							if current.mode == "dirt" then
								Farm.spacing = tonumber(current.spacing) or Farm.spacing
								Farm.breakBg = current.breakBg ~= false
								Farm.patchLava = current.patchLava ~= false
								if current.clearWorld then startClearWorld() else startFarm() end
								if Farm.running then
									Hub.recovery.write({})
										log((current.clearWorld and "Auto Clear" or "Dirt Farm") .. ": dilanjutkan setelah world aman")
									return
								end
								task.wait(2)
								continue
							end
							Factory.seedId = current.seedId
							Factory.clearTree = current.clearTree == true
							Factory.cycle = true
							local ok, started, reason = pcall(startFactory, current)
							if Hub.dead then return end
							if ok and started then
								log("Factory: dilanjutkan di " .. saved.world .. " (" .. Factory.phase .. ") setelah reload")
								if Factory.onMode then pcall(Factory.onMode) end
								return
							end
							if reason ~= "cancelled" and reason ~= "pending" then Factory.cycle = false end
							if not ok then log("Factory: pemulihan belum siap: " .. tostring(started)) end
						end
					end
					if now >= nextNotice then
						nextNotice = now + 30
						setFactoryStatus("Factory: menunggu world " .. saved.world .. " siap; lanjut " .. tostring(current.phase or "Dirt Farm"))
					end
					task.wait(2)
				end
			end)
			Hub.recovery.resumeRunning = false
			if not ok then log("Pemulihan farm gagal: " .. tostring(err)) end
		end)
	end
end
Hub.recovery.resume()
