--[[
    GameDumper — Roblox Instance Dumper & Explorer (client-side / executor)
    ----------------------------------------------------------------------
    • Scans ReplicatedStorage, Players, LocalPlayer, Character and Workspace
      (only what is replicated to the client — server-only data is NOT accessible).
    • Safely requires ModuleScripts (timeout, circular-safe serializer).
    • Exports everything to <executor workspace>/GameDumper/<MainGameName>_<MainPlaceId>/:
        Dump/           shared game data (ReplicatedStorage, Modules; identical files stored once),
                        Dump/_Variants/<place>/ (same file, different content in that place),
                        Dump/_Places/<place>/ (Workspace, Players, remotes, summary... per place)
        SaveInstance/   one .rbxl per place (main + secondary places)
        _Places.txt / _Origins.txt / _Changes.txt  (registry, where each file comes from, what changed)
      The folder always belongs to the game's MAIN place (root place of the universe); secondary
      places (Game-0, Game-1...) are dumped into the same folder.
    • Toggle UI: RightControl
]]

------------------------------------------------------------------------
-- 0. Re-execution guard
------------------------------------------------------------------------
local ENV = (type(getgenv) == "function" and getgenv()) or _G
if ENV.__GameDumper and type(ENV.__GameDumper.Destroy) == "function" then
	pcall(ENV.__GameDumper.Destroy)
end

------------------------------------------------------------------------
-- 1. Services & capabilities
------------------------------------------------------------------------
local cloneref = (type(cloneref) == "function" and cloneref) or function(o) return o end
local function Svc(n) return cloneref(game:GetService(n)) end

local Players           = Svc("Players")
local ReplicatedStorage = Svc("ReplicatedStorage")
local Workspace         = Svc("Workspace")
local UserInputService  = Svc("UserInputService")
local HttpService       = Svc("HttpService")
local CoreGui           = Svc("CoreGui")
local CollectionService = Svc("CollectionService")
local LocalPlayer       = Players.LocalPlayer

local function F(v) return type(v) == "function" and v or nil end
local Caps = {
	writefile    = F(writefile),
	appendfile   = F(appendfile),
	delfile      = F(delfile),
	iscclosure   = F(iscclosure),
	makefolder   = F(makefolder),
	isfolder     = F(isfolder),
	isfile       = F(isfile),
	listfiles    = F(listfiles),
	readfile     = F(readfile),
	decompile    = F(decompile),
	saveinstance = F(saveinstance) or F(save_instance),
	gethui       = F(gethui),
	setclipboard = F(setclipboard) or F(toclipboard),
	identify     = F(identifyexecutor) or F(getexecutorname),
	dinfo        = (debug and F(debug.info)) or nil,
	getconnections    = F(getconnections) or (debug and F(debug.getconnections)) or nil,
	getconstants      = (debug and F(debug.getconstants)) or F(getconstants),
	getupvalues       = (debug and F(debug.getupvalues)) or F(getupvalues),
	getsenv           = F(getsenv),
	gethiddenproperty = F(gethiddenproperty),
	getcallbackvalue  = F(getcallbackvalue),
	hookmetamethod    = F(hookmetamethod),
	getnamecallmethod = F(getnamecallmethod),
	newcclosure       = F(newcclosure),
	checkcaller       = F(checkcaller),
	getcallingscript  = F(getcallingscript),
	getscriptclosure  = F(getscriptclosure) or F(getscriptfunction),
	getscripthash     = F(getscripthash),
	getscriptbytecode = F(getscriptbytecode) or F(dumpstring),
	hookfunction      = F(hookfunction) or F(replaceclosure),
	getrawmetatable   = F(getrawmetatable) or (debug and F(debug.getmetatable)) or nil,
	setreadonly       = F(setreadonly) or (F(make_writeable) and function(t, ro)
		if ro then if F(make_readonly) then make_readonly(t) end else make_writeable(t) end
	end) or nil,
}
Caps.canWrite = Caps.writefile ~= nil and Caps.makefolder ~= nil

local ROOT_DIR = "GameDumper"

------------------------------------------------------------------------
-- 2. State, settings, error log
------------------------------------------------------------------------
local Settings = {
	Recursive = true, MaxDepth = 64, FrameBudgetMs = 6,
	ScanReplicatedStorage = true, ScanPlayers = true, ScanCharacter = true, ScanWorkspace = true,
	RequireModules = true, ModuleTimeout = 3, SerializeDepth = 4, DecompileModules = false, DecompileFailedModules = true, IncrementalExport = true,
	ExportAttributes = true, ExportValues = true, AutoScan = false,
	DedupePlaces = true, SaveInstanceOnExport = false, SaveInstanceDecompile = true,
	FetchApiDump = true, HiddenProperties = false, FunctionDetails = true, ExportTags = true,
	ExportConnections = true, ExportScriptEnvs = true, FullPropertiesAll = false,
	LogRemotes = false, LogIncoming = false, IgnoreExecutorCalls = true, RemoteLogMax = 1000, InterceptMethod = "auto",
}
local ExportSel = { ReplicatedStorage = true, Players = true, Character = true, Workspace = true }

local State = {}
-- Task timing for the UI (scan / export / saveinstance): elapsed, ETA and "last finished" line.
-- Kept as fields of State so no new main-chunk locals are created (200-register limit).
State.last = nil -- { name, result, dur, at }
function State.fmtDur(sec)
	sec = math.max(0, math.floor(sec + 0.5))
	if sec < 60 then return sec .. "s" end
	if sec < 3600 then return string.format("%dm %02ds", sec // 60, sec % 60) end
	return string.format("%dh %02dm", sec // 3600, (sec % 3600) // 60)
end
-- "45%  ·  1m 12s  ·  ~1m 30s left" (ETA only once there is enough data to be meaningful)
function State.timing(t0, prog)
	if not t0 then return "" end
	local el = os.clock() - t0
	local out = "  ·  " .. State.fmtDur(el)
	if prog and prog >= 0 then
		out = "  " .. math.floor(prog * 100) .. "%" .. out
		if prog >= 0.05 and prog < 1 and el >= 3 then
			out ..= "  ·  ~" .. State.fmtDur(el * (1 - prog) / prog) .. " left"
		end
	end
	return out
end
function State.finish(name, t0, result)
	local dur = t0 and (os.clock() - t0) or 0
	State.last = { name = name, result = result, dur = dur, at = os.date("%H:%M") }
	return State.fmtDur(dur)
end
local function resetState()
	State.all, State.byInst, State.roots, State.rootOrder = {}, {}, {}, {}
	State.modules, State.remotes, State.npcs, State.interactables, State.scripts = {}, {}, {}, {}, {}
	State.classCount = {}
	State.errors = State.errors or {}
	State.stats = {
		instances = 0, modules = 0, remoteEvents = 0, remoteFunctions = 0, npcs = 0, bosses = 0,
		enemies = 0, models = 0, parts = 0, tools = 0, interactables = 0,
		modulesOk = 0, modulesFail = 0, total = 0, processed = 0,
	}
	State.requireFails = {}
	State.sidSeen = {}
	State.progress, State.status = 0, "Idle"
	State.scanning, State.cancel = false, false
end
resetState()

local notify -- forward (UI)
local function logError(where, msg)
	local e = { time = os.date("%H:%M:%S"), where = tostring(where), msg = tostring(msg) }
	table.insert(State.errors, e)
	if #State.errors > 5000 then table.remove(State.errors, 1) end
	warn("[GameDumper] " .. e.where .. ": " .. e.msg)
end

------------------------------------------------------------------------
-- 3. File system wrapper
------------------------------------------------------------------------
local FS, madeDirs = {}, {}
function FS.ensureDir(path)
	if not Caps.makefolder then return false, "makefolder not supported" end
	local acc = ""
	for seg in string.gmatch(path, "[^/]+") do
		acc = (acc == "") and seg or (acc .. "/" .. seg)
		if not madeDirs[acc] then
			local exists = false
			if Caps.isfolder then
				local ok, r = pcall(Caps.isfolder, acc)
				exists = ok and r == true
			end
			if not exists then
				local ok, err = pcall(Caps.makefolder, acc)
				if not ok then return false, tostring(err) end
			end
			madeDirs[acc] = true
		end
	end
	return true
end
function FS.write(path, content)
	if not Caps.writefile then return false, "writefile not supported" end
	if FS.fit then path = FS.fit(path) end
	local dir = path:match("^(.*)/[^/]+$")
	if dir then
		local ok, err = FS.ensureDir(dir)
		if not ok then return false, err end
	end
	local CHUNK = 512 * 1024
	if #content <= CHUNK or not Caps.appendfile then
		local ok, err = pcall(Caps.writefile, path, content)
		if not ok then return false, tostring(err) end
		return true
	end
	-- large file: write in chunks so the executor never gets one giant string
	local ok, err = pcall(Caps.writefile, path, content:sub(1, CHUNK))
	if not ok then return false, tostring(err) end
	for i = CHUNK + 1, #content, CHUNK do
		local okA, errA = pcall(Caps.appendfile, path, content:sub(i, i + CHUNK - 1))
		if not okA then return false, "appendfile: " .. tostring(errA) end
		task.wait()
	end
	return true
end
function FS.read(path)
	if not (Caps.readfile and Caps.isfile) then return nil end
	if FS.fit then path = FS.fit(path) end
	local ok, ex = pcall(Caps.isfile, path)
	if not (ok and ex) then return nil end
	local ok2, data = pcall(Caps.readfile, path)
	return ok2 and data or nil
end

local function sanitize(s, maxLen)
	-- ASCII only: emoji / non-ASCII (or a UTF-8 char cut in half) in file names crashes some executors
	s = tostring(s):gsub("[^%w%-_%.%(%)%[%] ]", "_"):gsub("_+", "_"):gsub("^[%s_]+", ""):gsub("[%s%._]+$", "")
	if s == "" then s = "_" end
	maxLen = maxLen or 80
	if #s > maxLen then s = s:sub(1, maxLen) end
	return s
end

-- Fast non-crypto string hash (two djb2 variants mod 2^32) -> 16 hex chars
local cryptHash = (type(crypt) == "table" and type(crypt.hash) == "function") and crypt.hash or nil
local function strHash(str)
	if cryptHash and #str > 4096 then
		local ok, h = pcall(cryptHash, str, "md5")
		if ok and type(h) == "string" and #h >= 16 then return h:sub(1, 16) end
	end
	local h1, h2 = 5381, 52711
	local n, i = #str, 1
	while i <= n do
		local j = math.min(i + 63, n)
		local bytes = { string.byte(str, i, j) }
		for k = 1, #bytes do
			local b = bytes[k]
			h1 = (h1 * 33 + b) % 4294967296
			h2 = (h2 * 131 + b) % 4294967296
		end
		i = j + 1
		if i % 262144 < 64 then task.wait() end
	end
	return string.format("%08x%08x", h1, h2)
end

-- Windows MAX_PATH: the executor prepends its workspace folder (Potassium: "C:\\Users\\<user>\\AppData\\Local\\
-- Potassium\\workspace\\" = ~49 chars) and the whole path must stay under 260, otherwise writefile fails with
-- "could not create or write to file". Long file names are shortened deterministically (same input -> same
-- output), so FS.write / FS.read / fileExists always agree on the name. Short paths are left untouched.
FS.MAX_REL = 205
function FS.fit(path)
	if #path <= FS.MAX_REL then return path end
	local dir, name = path:match("^(.*/)([^/]+)$")
	if not dir then dir, name = "", path end
	local ext = name:match("(%.[%w]+)$") or ""
	local stem = name:sub(1, #name - #ext)
	local tag = "~" .. strHash(name):sub(1, 8)
	local keep = math.max(8, FS.MAX_REL - #dir - #ext - #tag)
	return dir .. stem:sub(1, keep):gsub("[%s%._]+$", "") .. tag .. ext
end

local SETTINGS_PATH = ROOT_DIR .. "/settings.json"
local function saveSettings()
	if not Caps.canWrite then return end
	local ok, json = pcall(HttpService.JSONEncode, HttpService, Settings)
	if ok then
		local w, err = FS.write(SETTINGS_PATH, json)
		if not w then logError("saveSettings", err) end
	else
		logError("saveSettings", json)
	end
end
local function loadSettings()
	local raw = FS.read(SETTINGS_PATH)
	if not raw then return end
	local ok, data = pcall(HttpService.JSONDecode, HttpService, raw)
	if ok and type(data) == "table" then
		for k, v in pairs(data) do
			if Settings[k] ~= nil and type(v) == type(Settings[k]) then Settings[k] = v end
		end
	else
		logError("loadSettings", "invalid settings.json")
	end
end
loadSettings()

------------------------------------------------------------------------
-- 3b. Game / place identity (MAIN place vs SECONDARY places)
-- Every place of a game (universe) is dumped into the folder of its MAIN place
-- (the universe's root place = where the official game lives). Secondary places
-- (e.g. the "Game-0", "Game-1"... match places some tower defense games teleport
-- you to) land in that SAME folder, so nothing gets scattered per PlaceId.
------------------------------------------------------------------------
local Universe = {
	resolved = false, universeId = game.GameId, thisId = game.PlaceId, thisName = nil,
	rootId = nil, rootName = nil, isMain = nil, verified = false, source = "not resolved yet",
}
local SaveInst = { running = false, status = "Idle" } -- filled in section 7c
do
local UNIVERSE_CACHE = ROOT_DIR .. "/_universes.json"
local httpRequest = (type(syn) == "table" and F(syn.request)) or (type(http) == "table" and F(http.request))
	or F(request) or F(http_request)

function Universe.readJson(path)
	local raw = FS.read(path)
	if not raw then return nil end
	local ok, d = pcall(HttpService.JSONDecode, HttpService, raw)
	return (ok and type(d) == "table") and d or nil
end
function Universe.writeJson(path, data)
	local ok, json = pcall(HttpService.JSONEncode, HttpService, data)
	if not ok then return false, tostring(json) end
	return FS.write(path, json)
end

local function httpFetch(url)
	local ok, res = pcall(function() return game:HttpGet(url) end)
	if ok and type(res) == "string" and #res > 0 then return res end
	if httpRequest then
		local ok2, r = pcall(httpRequest, { Url = url, Method = "GET" })
		if ok2 and type(r) == "table" and (r.StatusCode == nil or r.StatusCode == 200)
			and type(r.Body) == "string" and #r.Body > 0 then
			return r.Body
		end
	end
	return nil
end

-- universe id -> root (main) place id, via the public games API (roproxy mirror as fallback)
local function rootFromApi(uid)
	for _, host in ipairs({ "games.roblox.com", "games.roproxy.com" }) do
		local body = httpFetch(string.format("https://%s/v1/games?universeIds=%d", host, uid))
		if body then
			local ok, d = pcall(HttpService.JSONDecode, HttpService, body)
			local g = ok and type(d) == "table" and type(d.data) == "table" and d.data[1]
			if type(g) == "table" and tonumber(g.rootPlaceId) then
				return tonumber(g.rootPlaceId), tostring(g.name or ""), host
			end
		end
	end
	return nil
end

-- offline fallback: a previous dump folder of this universe remembers its main place (_game.json)
local function rootFromFolders(uid)
	if not (Caps.listfiles and Caps.isfolder) then return nil end
	local okL, list = pcall(Caps.listfiles, ROOT_DIR)
	if not okL or type(list) ~= "table" then return nil end
	for _, p in ipairs(list) do
		local seg = type(p) == "string" and p:match("([^/\\]+)$")
		if seg then
			local g = Universe.readJson(ROOT_DIR .. "/" .. seg .. "/_game.json")
			if g and tonumber(g.universeId) == uid and tonumber(g.rootPlaceId) then
				return tonumber(g.rootPlaceId), tostring(g.name or "")
			end
		end
	end
	return nil
end

local function doResolve()
	local uid, pid = game.GameId, game.PlaceId
	Universe.universeId, Universe.thisId = uid, pid
	local MPS = Svc("MarketplaceService")
	local okI, info = pcall(function() return MPS:GetProductInfo(pid) end)
	Universe.thisName = (okI and type(info) == "table" and type(info.Name) == "string" and info.Name ~= "") and info.Name or "Place"
	if not okI then logError("Universe", "GetProductInfo(this place) failed: " .. tostring(info)) end

	local rootId, apiName, source
	if uid == 0 then
		rootId, source, Universe.verified = pid, "unpublished place (no universe) - it is its own main place", true
	else
		local cache = Universe.readJson(UNIVERSE_CACHE) or {}
		local host
		rootId, apiName, host = rootFromApi(uid)
		if rootId then
			source, Universe.verified = "Roblox API (" .. host .. ")", true
			cache[tostring(uid)] = { root = rootId, name = apiName, t = os.time() }
			if Caps.canWrite then Universe.writeJson(UNIVERSE_CACHE, cache) end
		else
			local c = cache[tostring(uid)]
			if type(c) == "table" and tonumber(c.root) then
				rootId, apiName, source, Universe.verified = tonumber(c.root), tostring(c.name or ""), "cache (Roblox API unreachable)", true
			else
				local r, n = rootFromFolders(uid)
				if r then
					rootId, apiName, source, Universe.verified = r, n, "previous dump folder (Roblox API unreachable)", true
				else
					rootId, source = pid, "UNVERIFIED: Roblox API unreachable and no earlier data - assuming this place is the main place"
					logError("Universe", source)
				end
			end
		end
	end
	Universe.rootId = rootId
	Universe.isMain = (rootId == pid)
	if Universe.isMain then
		Universe.rootName = Universe.thisName
	else
		local okR, ri = pcall(function() return MPS:GetProductInfo(rootId) end)
		if okR and type(ri) == "table" and type(ri.Name) == "string" and ri.Name ~= "" then
			Universe.rootName = ri.Name
		elseif apiName and apiName ~= "" then
			Universe.rootName = apiName
		else
			Universe.rootName = "Game"
		end
	end
	Universe.source = source
	Universe.resolved = true
end

-- Yields (HTTP). Call from a task / button callback, never from a hook.
-- Safe to call from several tasks at once: late callers wait for the first one to finish.
function Universe.resolve()
	if Universe.resolved then return Universe end
	if Universe.resolving then
		while Universe.resolving do task.wait() end
		return Universe
	end
	Universe.resolving = true
	local ok, err = pcall(doResolve)
	Universe.resolving = false
	if not ok then error(err, 0) end
	return Universe
end

function Universe.tag() -- folder-safe, unique per place: "<PlaceName>_<PlaceId>"
	return sanitize(Universe.thisName or "Place", 40) .. "_" .. tostring(game.PlaceId)
end
function Universe.role()
	if not Universe.resolved or Universe.isMain == nil then return "?" end
	if not Universe.verified then return "UNVERIFIED" end
	return Universe.isMain and "MAIN" or "SECONDARY"
end
function Universe.describe()
	if not Universe.resolved or not Universe.rootId then return "Place: resolving the main place..." end
	local s = string.format("Place: %s - %s (%d)", Universe.role(), tostring(Universe.thisName), game.PlaceId)
	if not Universe.isMain then
		s ..= string.format("   |   main: %s (%d)", tostring(Universe.rootName), Universe.rootId)
	elseif not Universe.verified then
		s ..= "   |   could not confirm it is the main place"
	end
	return s
end
end

------------------------------------------------------------------------
-- 4. Formatting / serialization helpers
------------------------------------------------------------------------
local function fullName(inst)
	local ok, n = pcall(function() return inst:GetFullName() end)
	return ok and n or "<inaccessible>"
end

local function fmtValue(v)
	local t = typeof(v)
	if t == "string" then
		if #v > 300 then v = v:sub(1, 300) .. "..." end
		return string.format("%q", v)
	elseif t == "Instance" then
		return "Instance<" .. fullName(v) .. ">"
	elseif t == "nil" or t == "number" or t == "boolean" then
		return tostring(v)
	end
	local ok, s = pcall(tostring, v)
	return t .. "(" .. (ok and s or "?") .. ")"
end

local function fmtFunction(f)
	if Caps.dinfo then
		local ok, src, line, name, nparams, vararg = pcall(Caps.dinfo, f, "slna")
		if ok then
			return string.format("function<%s%s:%s args=%s%s>",
				(name and name ~= "") and (name .. " @ ") or "", tostring(src), tostring(line),
				tostring(nparams), vararg and "+..." or "")
		end
	end
	return "function<" .. tostring(f) .. ">"
end

local function fmtFunctionDeep(f, indent)
	indent = indent or ""
	local L = { fmtFunction(f) }
	if Caps.iscclosure then
		local okC, isC = pcall(Caps.iscclosure, f)
		if not okC or isC then return L[1] .. " (C closure)" end
	elseif not Caps.dinfo then
		return L[1]
	else
		local okS, src = pcall(Caps.dinfo, f, "s")
		if not okS or src == "[C]" then return L[1] .. " (C closure)" end
	end
	if Caps.getconstants then
		local ok, consts = pcall(Caps.getconstants, f)
		if ok and type(consts) == "table" then
			local parts = {}
			for _, c in pairs(consts) do
				local t = type(c)
				if t == "string" or t == "number" then parts[#parts + 1] = fmtValue(c) end
				if #parts >= 60 then parts[#parts + 1] = "..."; break end
			end
			if #parts > 0 then L[#L + 1] = indent .. "  constants: " .. table.concat(parts, ", ") end
		end
	end
	if Caps.getupvalues then
		local ok, ups = pcall(Caps.getupvalues, f)
		if ok and type(ups) == "table" then
			local parts = {}
			for k, v in pairs(ups) do
				local tv = type(v)
				parts[#parts + 1] = tostring(k) .. "=" .. ((tv == "function" or tv == "table") and tv or fmtValue(v))
				if #parts >= 30 then parts[#parts + 1] = "..."; break end
			end
			if #parts > 0 then L[#L + 1] = indent .. "  upvalues: " .. table.concat(parts, ", ") end
		end
	end
	return table.concat(L, "\n")
end

local function Serialize(value, maxDepth)
	local out, n, chars, truncated = {}, 0, 0, false
	local LIMIT_ITEMS, LIMIT_CHARS = 500, 400000
	local seen = {}
	local function emit(s)
		if truncated then return end
		n += 1; out[n] = s; chars += #s
		if chars > LIMIT_CHARS then truncated = true; n += 1; out[n] = "\n-- [output truncated]" end
	end
	local function scalar(v)
		if type(v) == "function" then return fmtFunction(v) end
		return fmtValue(v)
	end
	local function key(k)
		if type(k) == "string" and k:match("^[%a_][%w_]*$") then return k end
		return "[" .. scalar(k) .. "]"
	end
	local function walk(v, depth, indent)
		if type(v) == "function" and Settings.FunctionDetails then emit(fmtFunctionDeep(v, indent)); return end
		if type(v) ~= "table" then emit(scalar(v)); return end
		if seen[v] then emit("<ref: already shown / circular>"); return end
		if depth >= maxDepth then emit("{...} --[[max depth]]"); return end
		seen[v] = true
		local okMt, mt = pcall(getmetatable, v)
		emit("{\n")
		local count = 0
		local okIter, iterErr = pcall(function()
			for k, val in next, v do
				count += 1
				if count > LIMIT_ITEMS then emit(indent .. "  -- ... more entries omitted\n"); break end
				emit(indent .. "  " .. key(k) .. " = ")
				walk(val, depth + 1, indent .. "  ")
				emit(",\n")
				if truncated then break end
			end
		end)
		if not okIter then emit(indent .. "  -- iteration error: " .. tostring(iterErr) .. "\n") end
		emit(indent .. "}")
		if okMt and mt ~= nil then emit(" --[[has metatable]]") end
	end
	walk(value, 0, "")
	return table.concat(out, "", 1, n)
end

-- Requires a module with a timeout. On failure it also captures the module's REAL error
-- (Roblox only throws "Requested module experienced an error while loading" to the caller).
local function safeRequire(mod, timeout)
	local captured, conns = {}, {}
	local okN, modName = pcall(function() return mod:GetFullName() end) -- full path: short names ("UI") would match other scripts
	modName = okN and modName or ""
	pcall(function()
		conns[#conns + 1] = Svc("ScriptContext").Error:Connect(function(msg, trace, scr)
			trace = tostring(trace or "")
			if scr == mod or (modName ~= "" and trace:find(modName, 1, true)) then
				local who = (typeof(scr) == "Instance" and scr ~= mod) and ("  [in dependency " .. fullName(scr) .. "]") or ""
				trace = trace:gsub("%s+$", "")
				captured[#captured + 1] = tostring(msg) .. who .. (trace ~= "" and ("\n    " .. (trace:gsub("\n", "\n    "))) or "")
			end
		end)
	end)
	pcall(function()
		conns[#conns + 1] = Svc("LogService").MessageOut:Connect(function(msg, mt)
			if mt == Enum.MessageType.MessageError and #captured == 0 and modName ~= ""
				and msg:find(modName, 1, true) and not msg:find("[GameDumper]", 1, true)
				and not msg:find("experienced an error while loading", 1, true) then
				captured[#captured + 1] = msg
			end
		end)
	end)
	local done, ok, res = false, false, nil
	task.spawn(function()
		ok, res = pcall(require, mod)
		done = true
	end)
	local t = os.clock()
	while not done and os.clock() - t < timeout do task.wait() end
	if done and not ok and #captured == 0 then
		for _ = 1, 3 do task.wait(); if #captured > 0 then break end end
	end
	for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
	if not done then return false, "timeout after " .. timeout .. "s (module yielded)", nil end
	return ok, res, (#captured > 0) and table.concat(captured, "\n") or nil
end

local function requireHint(path, err, detail)
	local d, p = (tostring(err) .. "\n" .. tostring(detail or "")):lower(), tostring(path):lower()
	if d:find("timeout", 1, true) then return "module yields forever (waits for something)" end
	if p:find("%.server$") or p:find("%.server%.") or p:find("servercode", 1, true)
		or d:find("serverstorage", 1, true) or d:find("serverscriptservice", 1, true)
		or d:find("only be called from the server", 1, true) or d:find("can only be called on the server", 1, true)
		or d:find("%f[%w]server%-only%f[%W]") then
		return "server-only code - cannot run on the client"
	end
	if d:find("infinite yield", 1, true) or d:find("is not a valid member", 1, true) or d:find("attempt to index nil", 1, true) then
		return "depends on an instance/value that is not replicated or loaded yet"
	end
	if detail and detail:lower():find("in dependency", 1, true) then return "a module it requires failed" end
	if not detail then return "no error output captured - Roblox caches failed modules, so if it already failed earlier this session the real error was printed back then" end
	return nil
end

-- Strings in the module's main chunk (works even when require fails)
local function moduleConstants(inst)
	if not (Caps.getscriptclosure and Caps.getconstants) then return nil end
	local ok, cl = pcall(Caps.getscriptclosure, inst)
	if not ok or type(cl) ~= "function" then return nil end
	local okC, consts = pcall(Caps.getconstants, cl)
	if not okC or type(consts) ~= "table" then return nil end
	local seen, out = {}, {}
	for _, c in pairs(consts) do
		if (type(c) == "string" or type(c) == "number") and not seen[c] then
			seen[c] = true
			out[#out + 1] = fmtValue(c)
			if #out >= 300 then out[#out + 1] = "..."; break end
		end
	end
	return #out > 0 and table.concat(out, ", ") or nil
end

local function attrsString(inst)
	local ok, attrs = pcall(function() return inst:GetAttributes() end)
	if not ok or not attrs or next(attrs) == nil then return nil end
	local parts = {}
	for k, v in pairs(attrs) do parts[#parts + 1] = tostring(k) .. "=" .. fmtValue(v) end
	table.sort(parts)
	return "{" .. table.concat(parts, ", ") .. "}"
end

local function valueOf(node)
	if node.class:sub(-5) ~= "Value" then return nil end
	local ok, v = pcall(function() return node.inst.Value end)
	if ok then return fmtValue(v) end
	return nil
end

local PROPS = {
	"Archivable", "Position", "Orientation", "Size", "Anchored", "CanCollide", "Transparency", "Material",
	"Color", "MeshId", "TextureID", "Health", "MaxHealth", "WalkSpeed", "JumpPower", "DisplayName",
	"RigType", "AnimationId", "Enabled", "Disabled", "RunContext", "ActionText", "ObjectText",
	"HoldDuration", "MaxActivationDistance", "KeyboardKeyCode", "RequiresLineOfSight", "Text",
	"Visible", "Value", "PrimaryPart", "Adornee", "ToolTip", "RequiresHandle",
}
-- Full property reader (Roblox API dump, cached) --------------------------
local API = { ready = false, status = "not loaded", byClass = {}, cache = {} }
local API_URL = "https://raw.githubusercontent.com/MaximumADHD/Roblox-Client-Tracker/roblox/Full-API-Dump.json"
local API_CACHE = ROOT_DIR .. "/api_dump.json"
function API.load()
	if not Settings.FetchApiDump then API.status = "disabled"; return end
	API.status = "loading..."
	local raw = FS.read(API_CACHE)
	local fromCache = raw ~= nil
	if not raw then
		local ok, res = pcall(function() return game:HttpGet(API_URL) end)
		if not ok or type(res) ~= "string" or #res < 1000 then
			API.status = "failed (HttpGet unavailable/blocked) - using basic list"
			logError("API dump", tostring(res))
			return
		end
		raw = res
	end
	local ok, data = pcall(HttpService.JSONDecode, HttpService, raw)
	if not ok or type(data) ~= "table" or type(data.Classes) ~= "table" then
		API.status = "failed (invalid JSON) - using basic list"
		logError("API dump", "invalid JSON")
		return
	end
	for _, cls in ipairs(data.Classes) do
		local props = {}
		for _, m in ipairs(cls.Members or {}) do
			if m.MemberType == "Property" then
				local deprecated = false
				for _, t in ipairs(m.Tags or {}) do if t == "Deprecated" then deprecated = true end end
				local sec = type(m.Security) == "table" and m.Security.Read or m.Security
				if not deprecated and (sec == nil or sec == "None") then props[#props + 1] = m.Name end
			end
		end
		API.byClass[cls.Name] = { super = cls.Superclass, props = props }
	end
	if not fromCache and Caps.canWrite then FS.write(API_CACHE, raw) end
	API.ready = true
	API.status = "loaded (" .. #data.Classes .. " classes" .. (fromCache and ", cached)" or ")")
end
local function apiProps(class)
	local c = API.cache[class]
	if c then return c end
	c = {}
	local seen, cur = {}, class
	while cur and API.byClass[cur] do
		for _, p in ipairs(API.byClass[cur].props) do
			if not seen[p] then seen[p] = true; c[#c + 1] = p end
		end
		cur = API.byClass[cur].super
	end
	table.sort(c)
	API.cache[class] = c
	return c
end
local SKIP_PROPS = { Parent = true, ClassName = true, Name = true }
local function propsOf(inst, class)
	local out = {}
	local list = (API.ready and API.byClass[class]) and apiProps(class) or PROPS
	for _, p in ipairs(list) do
		if not SKIP_PROPS[p] then
			local ok, v = pcall(function() return inst[p] end)
			if ok then
				if v ~= nil or API.ready then out[#out + 1] = p .. " = " .. fmtValue(v) end
			elseif Settings.HiddenProperties and Caps.gethiddenproperty then
				local okH, hv = pcall(Caps.gethiddenproperty, inst, p)
				if okH then out[#out + 1] = p .. " = " .. fmtValue(hv) .. "  (hidden)" end
			end
		end
	end
	return out
end

local function tagsOf(inst)
	local ok, tags = pcall(function() return CollectionService:GetTags(inst) end)
	if ok and tags and #tags > 0 then return table.concat(tags, ", ") end
	return nil
end

-- Remote call logger (args of FireServer / InvokeServer / OnClientEvent) ---
local instPath, toCode
do
local LUA_KW = {}
for _, k in ipairs({ "and", "break", "do", "else", "elseif", "end", "false", "for", "function", "if", "in",
	"local", "nil", "not", "or", "repeat", "return", "then", "true", "until", "while", "continue" }) do LUA_KW[k] = true end
local function luaKey(name)
	return type(name) == "string" and name:match("^[%a_][%w_]*$") ~= nil and not LUA_KW[name]
end

instPath = function(inst)
	local ok, res = pcall(function()
		if inst == game then return "game" end
		local char = LocalPlayer.Character
		local names, cur, base = {}, inst, nil
		while true do
			if cur == nil then return "nil --[[" .. inst.Name .. " (parented to nil)]]" end
			if cur == LocalPlayer then base = 'game:GetService("Players").LocalPlayer'; break end
			if char and cur == char then base = 'game:GetService("Players").LocalPlayer.Character'; break end
			local parent = cur.Parent
			if parent == game then
				base = (cur == Workspace) and "workspace" or string.format("game:GetService(%q)", cur.ClassName)
				break
			end
			table.insert(names, 1, cur.Name)
			cur = parent
		end
		for _, nm in ipairs(names) do
			base ..= luaKey(nm) and ("." .. nm) or ("[" .. string.format("%q", nm) .. "]")
		end
		return base
	end)
	return ok and res or ("nil --[[" .. tostring(inst) .. "]]")
end

local function numCode(x)
	if x ~= x then return "0/0" end
	if x == math.huge then return "math.huge" elseif x == -math.huge then return "-math.huge" end
	if x % 1 == 0 and math.abs(x) < 1e15 then return string.format("%d", x) end
	local s = string.format("%.15g", x)
	if tonumber(s) ~= x then s = string.format("%.17g", x) end
	return s
end

-- Non-table values -> Lua source. Strings always keep at least 256 chars even when the budget ran out,
-- so one huge earlier arg can't blank out the args that come after it.
local function leafCode(v, t, seen)
	if t == "nil" or t == "boolean" then return tostring(v)
	elseif t == "number" then return numCode(v)
	elseif t == "string" then
		local budget = math.max(seen.__b or math.huge, 256)
		if #v > budget then
			return string.format("%q", v:sub(1, budget)) .. " --[[truncated, " .. #v .. " chars]]"
		end
		return string.format("%q", v)
	elseif t == "Instance" then return instPath(v)
	elseif t == "Vector3" then return string.format("Vector3.new(%s, %s, %s)", numCode(v.X), numCode(v.Y), numCode(v.Z))
	elseif t == "Vector2" then return string.format("Vector2.new(%s, %s)", numCode(v.X), numCode(v.Y))
	elseif t == "CFrame" then
		local c = { v:GetComponents() }
		for i, x in ipairs(c) do c[i] = numCode(x) end
		return "CFrame.new(" .. table.concat(c, ", ") .. ")"
	elseif t == "Color3" then return string.format("Color3.new(%s, %s, %s)", numCode(v.R), numCode(v.G), numCode(v.B))
	elseif t == "UDim2" then
		return string.format("UDim2.new(%s, %s, %s, %s)", numCode(v.X.Scale), numCode(v.X.Offset), numCode(v.Y.Scale), numCode(v.Y.Offset))
	elseif t == "UDim" then return string.format("UDim.new(%s, %s)", numCode(v.Scale), numCode(v.Offset))
	elseif t == "EnumItem" then return tostring(v)
	elseif t == "Enum" then return "Enum." .. tostring(v)
	elseif t == "BrickColor" then return string.format("BrickColor.new(%q)", v.Name)
	elseif t == "NumberRange" then return string.format("NumberRange.new(%s, %s)", numCode(v.Min), numCode(v.Max))
	elseif t == "buffer" then return string.format("buffer.fromstring(%q)", buffer.tostring(v))
	elseif t == "function" then return "nil --[[" .. fmtFunction(v) .. "]]"
	end
	-- userdata / unknown types: never call tostring (a __tostring honeypot is a classic remote-spy check)
	if t == "userdata" then return "nil --[[userdata]]" end
	local ok, s = pcall(tostring, v)
	return "nil --[[" .. t .. ": " .. (ok and s or "?") .. "]]"
end

-- Converts a value to Lua source that recreates it (for copy/paste into scripts).
-- seen.__b = shared character budget for the whole call. Each leaf is charged once: charging every
-- nested table's full text again at each level used to burn the budget and drop args as "truncated".
toCode = function(v, ind, seen, depth)
	local t = typeof(v)
	if t ~= "table" then
		local s = leafCode(v, t, seen)
		if seen.__b then seen.__b -= #s end
		return s
	end
	if seen[v] then return "{} --[[circular]]" end
	if depth >= 10 then return "{} --[[max depth]]" end
	seen[v] = true
	local inner, parts, cnt = ind .. "    ", {}, 0
	local n = rawlen(v)
	local function add(str) -- children already charged their own text; only the layout is charged here
		parts[#parts + 1] = str
		if seen.__b then seen.__b -= #inner + 2 end
	end
	local function out() return seen.__b and seen.__b <= 0 end
	for i = 1, n do
		if out() then add(inner .. "-- [truncated: size limit]"); break end
		add(inner .. toCode(rawget(v, i), inner, seen, depth + 1))
	end
	if not out() then
		for k, val in next, v do
			if not (type(k) == "number" and k >= 1 and k <= n and k % 1 == 0) then
				cnt += 1
				if cnt > 300 then add(inner .. "-- ... more keys omitted"); break end
				if out() then add(inner .. "-- [truncated: size limit]"); break end
				local ks = luaKey(k) and k or ("[" .. toCode(k, inner, seen, depth + 1) .. "]")
				add(inner .. ks .. " = " .. toCode(val, inner, seen, depth + 1))
			end
		end
	end
	seen[v] = nil
	if #parts == 0 then return "{}" end
	return "{\n" .. table.concat(parts, ",\n") .. "\n" .. ind .. "}"
end

end
local RLog = {
	out = false, inc = false, entries = {}, byRemote = {}, order = {}, ignored = {}, queue = {},
	inConns = {}, ownFns = setmetatable({}, { __mode = "k" }),
	total = 0, dropped = 0, version = 0, hookStatus = "not installed",
}
local RLOG_QUEUE_MAX, RLOG_PER_REMOTE = 500, 30

-- Raw deep copy of the call args, done inside the hook. Anti-cheats bait remote spies with args whose
-- metatables fire on access (__index/__len/__iter/__tostring) or that they watch in weak tables to see if
-- something kept a reference. So: only rawget/next/rawlen, metatables are never copied or read, and no
-- table that came from the game is kept after the call returns (Instances/functions are kept as-is).
local function snapshotArgs(args)
	local budget, cut = 5000, false -- max table slots copied per call
	local function copy(t, depth, seen)
		if seen[t] then return seen[t] end
		local out = {}
		seen[t] = out
		if depth >= 10 then cut = true; return out end
		for k0, v0 in next, t do
			budget -= 1
			if budget <= 0 then cut = true; break end
			local k = type(k0) == "table" and copy(k0, depth + 1, seen) or k0
			local v = type(v0) == "table" and copy(v0, depth + 1, seen) or v0
			rawset(out, k, v)
		end
		return out
	end
	local n = args.n or rawlen(args)
	local snap, seen = { n = n }, {}
	for i = 1, n do
		local v = rawget(args, i)
		if type(v) == "table" then
			local ok, c = pcall(copy, v, 0, seen)
			if not ok then cut = true end
			v = ok and c or nil
		end
		snap[i] = v
	end
	snap.cut = cut
	return snap
end

local function remoteHandler(self, method, isCaller, caller, args)
	if not RLog.out then return end
	RLog.lastCaught = { inst = self, m = method, dir = "OUT", t = os.time() }
	if isCaller and Settings.IgnoreExecutorCalls then return end
	if RLog.ignored[self] then return end
	local q = RLog.queue
	if #q >= RLOG_QUEUE_MAX then RLog.dropped += 1; return end
	q[#q + 1] = { inst = self, method = method, dir = "OUT", args = snapshotArgs(args), caller = caller, t = os.date("%H:%M:%S") }
end

------------------------------------------------------------------------
-- 4b. Adaptive remote interceptor
-- Tries namecall hook -> hookfunction -> raw metatable, self-tests each one
-- with an unparented probe remote (never reaches the server) and keeps a
-- persistent state file. If a method crashes the game or gets you kicked, it
-- is banned for that PlaceId and the next execution uses the next method.
------------------------------------------------------------------------
local IState, Intercept, placeKey
local CRASH_WINDOW = 120 -- unclean exit within this many seconds of activation = crash strike
do
local INTERCEPT_PATH = ROOT_DIR .. "/remote_intercept.json"
local INTERCEPT_METHODS = { "namecall", "hookfunction", "metatable" }
local BAN_TTL = 3 * 86400      -- bans expire after 3 days (executor updates may fix things)
local BENIGN_KICK = { "idle", "20 minutes", "shut down", "shutting down", "restart", "teleport",
	"same account", "another device", "logged in from", "lost connection", "updat" }

IState = { data = nil }
Intercept = { FAST_KICK = 120 } -- kick within this many seconds of activation = the hook itself was detected

local function nowStr(t) return os.date("%Y-%m-%d %H:%M:%S", t or os.time()) end
placeKey = function() return tostring(game.PlaceId) end

function IState.fresh()
	return { version = 1, session = nil, places = {}, log = {} }
end
local lastStateSave = 0
function IState.save()
	if not Caps.canWrite then return end
	lastStateSave = os.clock()
	local ok, json = pcall(HttpService.JSONEncode, HttpService, IState.data)
	if ok then
		local w, err = FS.write(INTERCEPT_PATH, json)
		if not w then logError("Intercept save", err) end
	else
		logError("Intercept save", json)
	end
end
-- Non-critical saves (heartbeat / last remote): at most once per `minGap` seconds
function IState.saveThrottled(minGap)
	if os.clock() - lastStateSave >= (minGap or 1) then IState.save() end
end
function IState.lastRemoteText()
	local lc = RLog.lastCaught
	if not lc then return "none" end
	return string.format("%s %s %s @ %s", lc.dir, lc.m, fullName(lc.inst), os.date("%H:%M:%S", lc.t))
end
function IState.event(place, method, event, detail, lastRemote)
	local log = IState.data.log
	log[#log + 1] = { t = nowStr(), place = place or placeKey(), method = method or "-", event = event,
		detail = detail or "", last = lastRemote or IState.lastRemoteText() }
	while #log > 60 do table.remove(log, 1) end
end
function IState.placeData(place)
	local p = IState.data.places[place]
	if type(p) ~= "table" then p = { banned = {} }; IState.data.places[place] = p end
	if type(p.banned) ~= "table" then p.banned = {} end
	return p
end
-- A method is banned at 2 strikes within BAN_TTL. A definite failure (crash during install/self-test,
-- non-benign kick) counts 2 strikes; an unclean exit shortly after activation counts 1 (could be Alt+F4).
local BAN_STRIKES = 2
function IState.isBanned(place, method)
	local p = IState.data.places[place]
	local b = p and type(p.banned) == "table" and p.banned[method]
	if type(b) ~= "table" then return false, nil end
	local fresh = (os.time() - (tonumber(b.time) or 0)) < BAN_TTL
	return fresh and (tonumber(b.count) or 1) >= BAN_STRIKES, b
end
function IState.ban(place, method, reason, strikes)
	local p = IState.placeData(place)
	local old = p.banned[method]
	local fresh = type(old) == "table" and (os.time() - (tonumber(old.time) or 0)) < BAN_TTL
	p.banned[method] = { reason = reason, time = os.time(),
		count = (fresh and (tonumber(old.count) or 0) or 0) + (strikes or BAN_STRIKES) }
end
function IState.resetPlace(place)
	IState.placeData(place).banned = {}
	IState.event(place, "-", "bans reset by user")
	IState.save()
end
function IState.setSession(method, phase)
	local s = IState.data.session or {}
	IState.data.session = s
	s.place, s.method, s.phase, s.status = placeKey(), method, phase, "running"
	s.started, s.beat = os.time(), os.time()
	s.forced = Settings.InterceptMethod ~= "auto"
	s.lastRemote = s.lastRemote or "none"
	IState.save() -- written BEFORE the risky step, so a crash leaves this behind
end
function IState.endSession(status, detail)
	local s = IState.data.session
	if not s or s.status ~= "running" then return end
	s.status, s.beat, s.lastRemote = status, os.time(), IState.lastRemoteText()
	if detail then IState.event(s.place, s.method, status, detail, s.lastRemote) end
	IState.save()
end

-- Reads the state file and judges how the previous session ended
function IState.load()
	local raw = FS.read(INTERCEPT_PATH)
	local data
	if raw then
		local ok, d = pcall(HttpService.JSONDecode, HttpService, raw)
		if ok and type(d) == "table" and type(d.places) == "table" and type(d.log) == "table" then data = d
		else logError("Intercept", "invalid " .. INTERCEPT_PATH .. " - starting fresh") end
	end
	IState.data = data or IState.fresh()
	if type(IState.data.session) ~= "table" then IState.data.session = nil end
	for k, v in pairs(IState.data.places) do
		if type(v) ~= "table" then IState.data.places[k] = nil
		elseif type(v.banned) ~= "table" then v.banned = {} end
	end
	for i = #IState.data.log, 1, -1 do
		if type(IState.data.log[i]) ~= "table" then table.remove(IState.data.log, i) end
	end
	local s = IState.data.session
	if s and s.status == "running" then
		local dur = math.max(0, (s.beat or s.started or 0) - (s.started or 0))
		local reason, strikes
		if s.phase == "install" or s.phase == "selftest" then
			reason, strikes = "game crashed/closed during " .. tostring(s.phase), BAN_STRIKES
		elseif dur < CRASH_WINDOW then
			reason, strikes = "game crashed/closed " .. dur .. "s after activation", 1
		end
		if reason and not s.forced then
			IState.ban(s.place, s.method, reason, strikes)
			local banned = IState.isBanned(s.place, s.method)
			IState.event(s.place, s.method, banned and "CRASH -> method banned" or "CRASH -> strike 1/2 (banned if it happens again)",
				reason, s.lastRemote)
			s.status = "crashed"
		elseif reason then
			IState.event(s.place, s.method, "CRASH (forced method, not banned)", reason, s.lastRemote)
			s.status = "crashed"
		else
			IState.event(s.place, s.method, "unclean exit (no strike)", "ran " .. dur .. "s - probably closed the game", s.lastRemote)
			s.status = "unclean"
		end
		IState.save()
	end
end

function Intercept.onKick(msg)
	msg = tostring(msg or "")
	local s = IState.data and IState.data.session
	if msg == "" or not s or s.status ~= "running" then return end
	local low = msg:lower()
	for _, k in ipairs(BENIGN_KICK) do
		if low:find(k, 1, true) then
			IState.endSession("disconnected (benign)", msg)
			return
		end
	end
	if not s.forced then
		local ranFor = os.time() - (tonumber(s.started) or os.time())
		local vague = msg == "DisconnectClientInitiated" or not msg:find("%s")
		if vague and ranFor > 300 then
			IState.ban(s.place, s.method, "disconnected after " .. ranFor .. "s: " .. msg, 1)
			local banned = IState.isBanned(s.place, s.method)
			IState.endSession(banned and "DISCONNECTED again -> method banned" or "DISCONNECTED -> strike 1/2 (vague reason, long session)", msg)
			RLog.hookStatus = "disconnected while using " .. tostring(s.method) .. (banned and " - next run switches method" or " - strike 1/2")
			return
		end
		IState.ban(s.place, s.method, "kicked: " .. msg)
		-- namecall and metatable patch the same __namecall: if one was caught quickly, the other will be too
		if ranFor <= Intercept.FAST_KICK and (s.method == "namecall" or s.method == "metatable") then
			local other = s.method == "namecall" and "metatable" or "namecall"
			IState.ban(s.place, other, "kicked " .. ranFor .. "s after " .. s.method .. " (same __namecall hook): " .. msg)
		end
		IState.endSession("KICKED -> method banned", msg)
	else
		IState.endSession("KICKED (forced method, not banned)", msg)
	end
	RLog.hookStatus = "kicked while using " .. tostring(s.method) .. " - next run switches method"
end

function Intercept.heartbeat()
	local s = IState.data and IState.data.session
	if not s or s.status ~= "running" or s.phase ~= "active" then return end
	local okE, msg = pcall(function() return Svc("GuiService"):GetErrorMessage() end)
	if okE and type(msg) == "string" and msg ~= "" then Intercept.onKick(msg); return end
	local txt = IState.lastRemoteText()
	local changed = txt ~= s.lastRemote
	s.beat, s.lastRemote = os.time(), txt
	if changed then IState.saveThrottled(1) else IState.saveThrottled(5) end
end

-- Shared capture logic. Hooks live across re-executions, so they only talk to ENV.
local function makeCapture(method)
	local chk, gcs = Caps.checkcaller, Caps.getcallingscript
	return function(self, m, ...)
		if self == ENV.__GDProbe then ENV.__GDProbeHit = (ENV.__GDProbeHit or 0) + 1; return true end
		local h = ENV.__GDRemoteHandler2
		if h then
			local cc = chk and chk() or false
			local okS, scr = false, nil
			if gcs then okS, scr = pcall(gcs) end
			pcall(h, self, m, cc, okS and scr or nil, table.pack(...))
		end
		return false
	end
end
local function wrapC(f) return Caps.newcclosure and Caps.newcclosure(f) or f end

function Intercept.available(method)
	if method == "namecall" then
		if not (Caps.hookmetamethod and Caps.getnamecallmethod) then return false, "no hookmetamethod/getnamecallmethod" end
	elseif method == "hookfunction" then
		if not Caps.hookfunction then return false, "no hookfunction" end
	elseif method == "metatable" then
		if not (Caps.getrawmetatable and Caps.setreadonly and Caps.getnamecallmethod) then
			return false, "no getrawmetatable/setreadonly/getnamecallmethod"
		end
	else
		return false, "unknown method"
	end
	return true
end

function Intercept.install(method)
	ENV.__GDHooks = ENV.__GDHooks or {}
	if ENV.__GDHooks[method] then return true end -- already installed by a previous execution
	local cap = makeCapture(method)
	local gnm = Caps.getnamecallmethod
	local ok, err = pcall(function()
		if method == "namecall" then
			local old
			old = Caps.hookmetamethod(game, "__namecall", wrapC(function(self, ...)
				if ENV.__GDActiveMethod == "namecall" then
					local m = gnm()
					if (m == "FireServer" or m == "InvokeServer") and cap(self, m, ...) then return nil end
				end
				return old(self, ...)
			end))
			assert(type(old) == "function", "hookmetamethod returned no original")
		elseif method == "hookfunction" then
			local done, count = {}, 0
			for _, t in ipairs({ { "RemoteEvent", "FireServer" }, { "UnreliableRemoteEvent", "FireServer" }, { "RemoteFunction", "InvokeServer" } }) do
				local okI, obj = pcall(Instance.new, t[1])
				if okI and obj then
					local fn = obj[t[2]]
					if type(fn) == "function" and not done[fn] then
						done[fn] = true
						local name = t[2]
						local old
						old = Caps.hookfunction(fn, wrapC(function(self, ...)
							if ENV.__GDActiveMethod == "hookfunction" and cap(self, name, ...) then return nil end
							return old(self, ...)
						end))
						count += 1
					end
					obj:Destroy()
				end
			end
			assert(count > 0, "nothing hooked")
		elseif method == "metatable" then
			local mt = Caps.getrawmetatable(game)
			local old = rawget(mt, "__namecall")
			assert(type(old) == "function", "__namecall not found")
			Caps.setreadonly(mt, false)
			rawset(mt, "__namecall", wrapC(function(self, ...)
				if ENV.__GDActiveMethod == "metatable" then
					local m = gnm()
					if (m == "FireServer" or m == "InvokeServer") and cap(self, m, ...) then return nil end
				end
				return old(self, ...)
			end))
			Caps.setreadonly(mt, true)
		end
	end)
	if not ok then return false, tostring(err) end
	ENV.__GDHooks[method] = true
	return true
end

-- Returns: caughtNamecall, caughtDirect. The probe remote is unparented, so nothing is sent.
function Intercept.selfTest(method)
	local probe = Instance.new("RemoteEvent")
	probe.Name = "GD_Probe"
	ENV.__GDActiveMethod, ENV.__GDProbe, ENV.__GDProbeHit = method, probe, 0
	-- namecall/metatable only see probe:FireServer(), hookfunction only sees probe.FireServer(probe):
	-- testing the other style would run the REAL FireServer on an unparented remote (anomaly anti-cheats can see)
	local nc, direct = false, false
	if method == "hookfunction" then
		pcall(function() probe.FireServer(probe, "__gd_probe") end)
		direct = ENV.__GDProbeHit > 0
	else
		pcall(function() probe:FireServer("__gd_probe") end)
		nc = ENV.__GDProbeHit > 0
	end
	ENV.__GDProbe, ENV.__GDProbeHit, ENV.__GDActiveMethod = nil, nil, nil
	pcall(function() probe:Destroy() end)
	return nc, direct
end

function Intercept.activate(method, note)
	ENV.__GDActiveMethod = method
	IState.setSession(method, "active")
	IState.event(nil, method, "active", note)
	IState.save()
	RLog.hookStatus = method .. (Settings.InterceptMethod ~= "auto" and " (forced)" or " (auto)") ..
		(note ~= "ok" and (" - " .. note) or "")
	return true
end

function Intercept.start()
	local place = placeKey()
	local forced = Settings.InterceptMethod ~= "auto" and Settings.InterceptMethod or nil
	local order = {}
	if forced then
		order[1] = forced
	else
		for _, m in ipairs(INTERCEPT_METHODS) do
			local banned, b = IState.isBanned(place, m)
			if banned then IState.event(place, m, "skipped (banned)", b.reason) else order[#order + 1] = m end
		end
	end
	local partial
	for _, m in ipairs(order) do
		local av, why = Intercept.available(m)
		if not av then
			IState.event(place, m, "unavailable", why)
		else
			IState.setSession(m, "install")
			local okI, err = Intercept.install(m)
			if not okI then
				IState.event(place, m, "install failed", err)
				logError("Intercept " .. m, err)
			else
				IState.setSession(m, "selftest")
				local okT, nc, direct = pcall(Intercept.selfTest, m)
				if okT and nc then return Intercept.activate(m, "ok") end
				local d = not okT and ("self-test error: " .. tostring(nc)) or (direct and "only direct calls caught" or "probe not caught")
				IState.event(place, m, "self-test failed", d)
				if okT and direct and not partial then partial = m end
			end
		end
	end
	if partial then return Intercept.activate(partial, "partial: only remote.FireServer(remote, ...) style calls") end
	ENV.__GDActiveMethod = nil
	local s = IState.data.session
	if s then s.status, s.phase = "none", "none" end
	IState.event(place, "-", "no working method", "OUT logging disabled; IN (OnClientEvent) still works")
	IState.save()
	RLog.hookStatus = "no working method - see Intercept Log"
	return false
end

-- Hooks stay installed (removing them could break other scripts that hooked after us); they just go inert.
function Intercept.stop(reason)
	ENV.__GDActiveMethod = nil
	IState.endSession("stopped", reason)
end

function IState.describe()
	local place = placeKey()
	local L = { "==== Remote interceptor ====", "File: workspace/" .. INTERCEPT_PATH, "" }
	local s = IState.data.session
	if s then
		L[#L + 1] = string.format("Session: method=%s phase=%s status=%s place=%s%s", tostring(s.method), tostring(s.phase),
			tostring(s.status), tostring(s.place), s.forced and " (forced)" or "")
		L[#L + 1] = "  started " .. nowStr(s.started) .. "   last beat " .. nowStr(s.beat)
		L[#L + 1] = "  last remote: " .. (s.status == "running" and IState.lastRemoteText() or tostring(s.lastRemote))
	else
		L[#L + 1] = "Session: none"
	end
	L[#L + 1] = "Forced method: " .. Settings.InterceptMethod
	L[#L + 1] = ""
	L[#L + 1] = "Bans for this place (" .. place .. "):"
	local any = false
	for _, m in ipairs(INTERCEPT_METHODS) do
		local banned, b = IState.isBanned(place, m)
		if b then
			any = true
			local fresh = (os.time() - (tonumber(b.time) or 0)) < BAN_TTL
			L[#L + 1] = string.format("  %-13s %s  strikes %d/%d  %s  (%s)", m,
				banned and "BANNED" or (fresh and "warning" or "expired"), tonumber(b.count) or 1, BAN_STRIKES,
				tostring(b.reason), nowStr(b.time))
		end
	end
	if not any then L[#L + 1] = "  (none)" end
	L[#L + 1] = ""
	L[#L + 1] = "History (newest first):"
	local log = IState.data.log
	for i = #log, 1, -1 do
		local e = log[i]
		L[#L + 1] = string.format("[%s] place=%s %-12s %s%s", e.t, e.place, e.method, e.event,
			e.detail ~= "" and (" - " .. e.detail) or "")
		if e.last and e.last ~= "none" then L[#L + 1] = "      last remote: " .. e.last end
	end
	return table.concat(L, "\n")
end

IState.load()
end

local function genCode(rec, it)
	local args = it.args
	local n = args.n or #args
	local from = (typeof(it.caller) == "Instance") and ("  (from " .. fullName(it.caller) .. ")") or ""
	local L = { string.format("-- [%s] %s %s  %s%s", it.t, it.dir, it.method, rec.path, from) }
	local target = instPath(rec.inst)
	local unpackStr = "table.unpack(args, 1, " .. n .. ")"
	if n > 0 then
		L[#L + 1] = "local args = {"
		local seen = { __b = 16384 } -- max ~16 KB of generated code per call
		for i = 1, n do
			L[#L + 1] = "    " .. toCode(args[i], "    ", seen, 0) .. "," .. (args[i] == nil and " -- nil" or "")
		end
		L[#L + 1] = "}"
		if args.cut then L[#L + 1] = "-- note: a table arg was too big/deep and was only partially captured" end
	end
	if it.dir == "OUT" then
		L[#L + 1] = target .. ":" .. it.method .. "(" .. (n > 0 and unpackStr or "") .. ")"
	else
		L[#L + 1] = "-- firesignal(" .. target .. ".OnClientEvent" .. (n > 0 and (", " .. unpackStr) or "") .. ")"
	end
	return table.concat(L, "\n")
end

function RLog.record(it)
	local inst = it.inst
	if typeof(inst) ~= "Instance" then return end
	local rec = RLog.byRemote[inst]
	if not rec then
		local okN, nm = pcall(function() return inst.Name end)
		local okC, cls = pcall(function() return inst.ClassName end)
		rec = { inst = inst, name = okN and nm or "?", class = okC and cls or "?", path = fullName(inst),
			out = 0, inc = 0, calls = {}, lastT = 0 }
		RLog.byRemote[inst] = rec
		RLog.order[#RLog.order + 1] = rec
	end
	if it.dir == "OUT" then rec.out += 1 else rec.inc += 1 end
	local okG, code = pcall(genCode, rec, it)
	local e = { time = it.t, dir = it.dir, method = it.method, rec = rec,
		code = okG and code or ("-- codegen error: " .. tostring(code)) }
	rec.lastT = os.clock()
	rec.calls[#rec.calls + 1] = e
	if #rec.calls > RLOG_PER_REMOTE then table.remove(rec.calls, 1) end
	local ent = RLog.entries
	ent[#ent + 1] = e
	local len, max = #ent, Settings.RemoteLogMax
	if len > max + 256 then -- trim in batches (amortized O(1) instead of table.remove(…, 1) every call)
		local drop = len - max
		table.move(ent, drop + 1, len, 1)
		for i = len - drop + 1, len do ent[i] = nil end
	end
	RLog.total += 1
	RLog.version += 1
end

function RLog.process()
	local q = RLog.queue
	if #q == 0 then return end
	RLog.queue = {}
	for _, it in ipairs(q) do
		local ok, err = pcall(RLog.record, it)
		if not ok then logError("RemoteLog", err) end
	end
end

-- A RemoteEvent queues server events until its FIRST listener connects, and that listener gets the backlog.
-- Connecting before the game's own script would steal that backlog (missing init data -> broken client / kick),
-- so a remote is only hooked once the game already listens to it; the rest are retried later (RLog.pendingIn).
function RLog.gameListens(inst)
	if not Caps.getconnections then return true end -- can't check: old behavior
	local ok, list = pcall(Caps.getconnections, inst.OnClientEvent)
	if not ok or type(list) ~= "table" then return true end
	for _, c in ipairs(list) do
		local okF, f = pcall(function() return c.Function end)
		if not (okF and f and RLog.ownFns[f]) then return true end
	end
	return false
end
function RLog.connectIncoming()
	RLog.pendingIn = 0
	for _, node in ipairs(State.remotes) do
		local inst = node.inst
		local isEvent = node.class == "RemoteEvent" or node.class == "UnreliableRemoteEvent"
		if isEvent and not RLog.inConns[inst] and not RLog.gameListens(inst) then
			RLog.pendingIn += 1
		elseif isEvent and not RLog.inConns[inst] then
			local fn = function(...)
				if not RLog.inc then return end
				RLog.lastCaught = { inst = inst, m = "OnClientEvent", dir = "IN", t = os.time() }
				if RLog.ignored[inst] then return end
				local q = RLog.queue
				if #q >= RLOG_QUEUE_MAX then RLog.dropped += 1; return end
				q[#q + 1] = { inst = inst, method = "OnClientEvent", dir = "IN", args = snapshotArgs(table.pack(...)), t = os.date("%H:%M:%S") }
			end
			RLog.ownFns[fn] = true
			local ok, c = pcall(function() return inst.OnClientEvent:Connect(fn) end)
			if ok then RLog.inConns[inst] = c else logError(node.path, "OnClientEvent connect: " .. tostring(c)) end
		end
	end
end

function RLog.disconnectIncoming()
	for _, c in pairs(RLog.inConns) do pcall(function() c:Disconnect() end) end
	table.clear(RLog.inConns)
end

function RLog.apply()
	if Settings.LogRemotes then
		if not RLog.out then RLog.out = Intercept.start() end
	elseif RLog.out then
		Intercept.stop("disabled by user")
		RLog.out = false
		RLog.hookStatus = "off"
	end
	ENV.__GDRemoteHandler2 = RLog.out and remoteHandler or nil
	RLog.inc = Settings.LogIncoming
	if RLog.inc then RLog.connectIncoming() else RLog.disconnectIncoming() end
end

function RLog.clear()
	table.clear(RLog.entries); table.clear(RLog.byRemote); table.clear(RLog.order)
	RLog.queue, RLog.total, RLog.dropped = {}, 0, 0
	RLog.version += 1
end

-- Client-side Lua handlers connected to signals ---------------------------
local SIGNALS = {
	RemoteEvent = { "OnClientEvent" }, UnreliableRemoteEvent = { "OnClientEvent" }, BindableEvent = { "Event" },
	TextButton = { "MouseButton1Click", "Activated", "MouseButton1Down" },
	ImageButton = { "MouseButton1Click", "Activated", "MouseButton1Down" },
	TextBox = { "FocusLost" }, ProximityPrompt = { "Triggered", "TriggerEnded", "PromptShown" },
	ClickDetector = { "MouseClick" }, Tool = { "Activated", "Equipped", "Unequipped" },
}
-- Crash guard ------------------------------------------------------------
-- Before each export file (and before reading each instance's handlers) the
-- current step is saved to disk. If the game crashes, the next execution reads
-- it and skips exactly that file / that instance.
local GUARD_PATH = ROOT_DIR .. "/export_guard.json"
-- Export crash guard. Normal exports only record the current job (1 write per file).
-- If a job crashes, the next export retries it in "fine" mode (records each instance before
-- reading its handlers); if it crashes again, that instance (or the job) is skipped.
-- Skips expire after 7 days.
local GUARD_TTL = 7 * 86400
local Guard = { skipJobs = {}, skipNodes = {}, fineJobs = {}, current = nil, node = nil, crashed = nil }
do
	local raw = FS.read(GUARD_PATH)
	if raw then
		local ok, data = pcall(HttpService.JSONDecode, HttpService, raw)
		if ok and type(data) == "table" then
			local now = os.time()
			local function loadMap(src, dst)
				if type(src) ~= "table" then return end
				for k, v in pairs(src) do
					if type(k) == "number" and type(v) == "string" then dst[v] = now -- old array format
					elseif type(k) == "string" and type(v) == "number" and now - v < GUARD_TTL then dst[k] = v end
				end
			end
			loadMap(data.skip, Guard.skipJobs)
			loadMap(data.skipNodes, Guard.skipNodes)
			loadMap(data.fine, Guard.fineJobs)
			if type(data.node) == "string" and data.node ~= "" then
				Guard.skipNodes[data.node] = now
				Guard.crashed = "handlers of " .. data.node
			elseif type(data.current) == "string" and data.current ~= "" then
				if Guard.fineJobs[data.current] then
					Guard.skipJobs[data.current] = now -- crashed again even in fine mode, outside handler reads
					Guard.crashed = data.current
				else
					Guard.fineJobs[data.current] = now -- retry once with per-instance guard
					Guard.crashed = data.current .. " (will retry with per-instance crash guard)"
				end
			end
		end
	end
end
function Guard.save()
	if not Caps.canWrite then return end
	local ok, json = pcall(HttpService.JSONEncode, HttpService, {
		current = Guard.current or "", node = Guard.node or "",
		skip = Guard.skipJobs, skipNodes = Guard.skipNodes, fine = Guard.fineJobs,
	})
	if ok then FS.write(GUARD_PATH, json) end
end
function Guard.reset()
	table.clear(Guard.skipJobs); table.clear(Guard.skipNodes); table.clear(Guard.fineJobs)
	Guard.current, Guard.node, Guard.crashed = nil, nil, nil
	Guard.save()
end

local function connectionsOf(node)
	local L, inst = {}, node.inst
	if Guard.skipNodes[node.path] then
		return { "<skipped: reading these handlers crashed the game before (Export tab > Reset crash skips)>" }
	end
	-- per-instance guard only for a job that crashed before, and only when handlers will really be read
	local guarded = Guard.current ~= nil and Guard.fineJobs[Guard.current] ~= nil
		and ((SIGNALS[node.class] and Caps.getconnections)
			or ((node.class == "RemoteFunction" or node.class == "BindableFunction") and Caps.getcallbackvalue))
	if guarded then
		Guard.node = node.path
		Guard.save()
	end
	local sigs = SIGNALS[node.class]
	if sigs and Caps.getconnections then
		for _, s in ipairs(sigs) do
			local okS, sig = pcall(function() return inst[s] end)
			if okS and sig then
				local okC, list = pcall(Caps.getconnections, sig)
				if okC and type(list) == "table" then
					for i, c in ipairs(list) do
						-- Foreign (Actor / other VM) connections crash some executors when .Function is read
						local okFS, foreign = pcall(function() return c.ForeignState end)
						local okLC, isLua = pcall(function() return c.LuaConnection end)
						if (okFS and foreign == true) or (okLC and isLua == false) then
							L[#L + 1] = string.format("%s[%d]: <foreign/C connection - not read>", s, i)
							continue
						end
						local okF, fnc = pcall(function() return c.Function end)
						if okF and RLog.ownFns[fnc] then continue end -- GameDumper's own remote logger
						if okF and type(fnc) == "function" then
							L[#L + 1] = string.format("%s[%d]: %s", s, i, fmtFunctionDeep(fnc, "  "))
						else
							L[#L + 1] = string.format("%s[%d]: <no Lua function (C/foreign connection)>", s, i)
						end
					end
				elseif not okC then
					logError(node.path, "getconnections " .. s .. ": " .. tostring(list))
				end
			end
		end
	end
	if (node.class == "RemoteFunction" or node.class == "BindableFunction") and Caps.getcallbackvalue then
		local cbName = node.class == "RemoteFunction" and "OnClientInvoke" or "OnInvoke"
		local ok, cb = pcall(Caps.getcallbackvalue, inst, cbName)
		if ok and type(cb) == "function" then L[#L + 1] = cbName .. ": " .. fmtFunctionDeep(cb, "  ") end
	end
	if guarded then
		Guard.node = nil
		Guard.save() -- clear on disk too, so a later crash in this job isn't blamed on this instance
	end
	return #L > 0 and L or nil
end

local function describe(node)
	if not node then return "" end
	local inst, L = node.inst, {}
	L[#L + 1] = "Name: " .. node.name
	L[#L + 1] = "ClassName: " .. node.class
	L[#L + 1] = "FullName: " .. fullName(inst)
	L[#L + 1] = "Scanned path: " .. node.path
	L[#L + 1] = "Parent: " .. (node.parent and node.parent.path or "(root)")
	L[#L + 1] = "Children (scanned): " .. #node.children
	local okP = pcall(function() return inst.Parent end)
	if not okP then L[#L + 1] = "! Instance is no longer accessible" end
	if node.npcTag then L[#L + 1] = "Tag: " .. node.npcTag end
	L[#L + 1] = ""
	L[#L + 1] = "-- Properties" .. (API.ready and "" or "  (basic list; API dump: " .. API.status .. ")")
	for _, line in ipairs(propsOf(inst, node.class)) do L[#L + 1] = "  " .. line end
	local a = attrsString(inst)
	L[#L + 1] = ""
	L[#L + 1] = "-- Attributes"
	L[#L + 1] = "  " .. (a or "(none)")
	L[#L + 1] = ""
	L[#L + 1] = "-- Tags (CollectionService)"
	L[#L + 1] = "  " .. (tagsOf(inst) or "(none)")
	local cl = connectionsOf(node)
	if cl then
		L[#L + 1] = ""
		L[#L + 1] = "-- Connections / callbacks"
		for _, l in ipairs(cl) do L[#L + 1] = "  " .. l end
	end
	local rr = RLog.byRemote[inst]
	if rr then
		L[#L + 1] = ""
		L[#L + 1] = string.format("-- Logged remote calls (OUT=%d IN=%d), latest first (Remotes tab for all)", rr.out, rr.inc)
		for i = #rr.calls, math.max(1, #rr.calls - 2), -1 do L[#L + 1] = rr.calls[i].code end
	end
	if node.class == "ModuleScript" then
		L[#L + 1] = ""
		L[#L + 1] = "-- Module"
		if not node.required then L[#L + 1] = "  not required yet"
		elseif node.moduleOk then L[#L + 1] = "  require OK (see Modules tab)"
		else
			L[#L + 1] = "  require FAILED: " .. tostring(node.moduleError)
			if node.moduleHint then L[#L + 1] = "  likely cause: " .. node.moduleHint end
			if node.moduleErrorDetail then L[#L + 1] = "  real error: " .. node.moduleErrorDetail end
		end
	end
	return table.concat(L, "\n")
end

------------------------------------------------------------------------
-- 5. Scanner
------------------------------------------------------------------------
local Scanner = {}
local frameStart = os.clock()
local function budgetYield()
	if os.clock() - frameStart > Settings.FrameBudgetMs / 1000 then
		task.wait()
		frameStart = os.clock()
	end
end

local function checkNPC(node)
	local inst, s = node.inst, State.stats
	local ok, hum = pcall(function() return inst:FindFirstChildOfClass("Humanoid") end)
	if not ok or not hum then return end
	local okP, plr = pcall(function() return Players:GetPlayerFromCharacter(inst) end)
	if okP and plr then node.isPlayerChar = true; return end
	local lp = node.path:lower()
	local okA, attrs = pcall(function() return inst:GetAttributes() end)
	local tag = "NPC"
	if (okA and attrs and (attrs.Boss == true or attrs.IsBoss == true)) or lp:find("boss") then
		tag = "Boss"; s.bosses += 1
	elseif lp:find("enem") or lp:find("mob") or lp:find("monster") or lp:find("hostile") then
		tag = "Enemy"; s.enemies += 1
	end
	node.npcTag = tag
	s.npcs += 1
	table.insert(State.npcs, node)
end

local PART_CLASSES = { Part = true, MeshPart = true, UnionOperation = true, WedgePart = true,
	CornerWedgePart = true, TrussPart = true, SpawnLocation = true, Seat = true, VehicleSeat = true }

local function register(node)
	local all, s, c = State.all, State.stats, node.class
	all[#all + 1] = node
	node.uid = #all
	State.byInst[node.inst] = node
	s.instances += 1
	State.classCount[c] = (State.classCount[c] or 0) + 1
	if c == "ModuleScript" then
		s.modules += 1; table.insert(State.modules, node)
	elseif c == "RemoteEvent" or c == "UnreliableRemoteEvent" then
		s.remoteEvents += 1; table.insert(State.remotes, node)
	elseif c == "RemoteFunction" then
		s.remoteFunctions += 1; table.insert(State.remotes, node)
	elseif c == "ProximityPrompt" or c == "ClickDetector" then
		s.interactables += 1; table.insert(State.interactables, node)
	elseif c == "Tool" then
		s.tools += 1
	elseif c == "LocalScript" or c == "Script" then
		table.insert(State.scripts, node)
	elseif c == "Model" then
		s.models += 1; checkNPC(node)
	elseif PART_CLASSES[c] then
		s.parts += 1
	end
end

local function newNode(inst, parent, depth, rootKey)
	local okN, name = pcall(function() return inst.Name end)
	local okC, class = pcall(function() return inst.ClassName end)
	local node = {
		inst = inst, name = okN and tostring(name) or "<?>", class = okC and class or "<?>",
		depth = depth, parent = parent, children = {}, root = rootKey, expanded = false,
	}
	node.path = parent and (parent.path .. "." .. node.name) or fullName(inst)
	return node
end

local function scanRoot(rootInst, rootKey)
	if State.byInst[rootInst] then return end
	local root = newNode(rootInst, nil, 0, rootKey)
	root.expanded = true
	State.roots[rootKey] = root
	table.insert(State.rootOrder, root)
	register(root)
	local stack = { root }
	while #stack > 0 do
		if State.cancel then return end
		local node = table.remove(stack)
		if (Settings.Recursive or node.depth == 0) and node.depth < Settings.MaxDepth then
			local inst = node.inst
			local ok, kids = pcall(function() return inst:GetChildren() end)
			if ok then
				for _, ch in ipairs(kids) do
					if not State.byInst[ch] then
						local cn = newNode(ch, node, node.depth + 1, rootKey)
						node.children[#node.children + 1] = cn
						register(cn)
						stack[#stack + 1] = cn
					end
				end
			else
				logError(node.path, "GetChildren failed: " .. tostring(kids))
			end
		end
		State.stats.processed += 1
		if State.stats.total > 0 then
			State.progress = math.clamp(State.stats.processed / State.stats.total, 0, 1) * 0.9
		end
		budgetYield()
	end
end

function Scanner.RequireModule(node)
	local ok, res, detail = safeRequire(node.inst, Settings.ModuleTimeout)
	if node.required then
		if node.moduleOk then State.stats.modulesOk -= 1 else State.stats.modulesFail -= 1 end
	end
	node.required = true
	if ok then
		node.moduleOk = true
		node.moduleType = typeof(res)
		local sOk, dump = pcall(Serialize, res, Settings.SerializeDepth)
		node.moduleDump = sOk and dump or ("-- serialize error: " .. tostring(dump))
		node.moduleError, node.moduleErrorDetail, node.moduleHint = nil, nil, nil
		State.stats.modulesOk += 1
	else
		node.moduleOk = false
		node.moduleError = tostring(res)
		node.moduleErrorDetail = detail
		node.moduleHint = requireHint(node.path, res, detail)
		node.moduleDump = nil
		State.stats.modulesFail += 1
		-- not sent to the error log one by one (most are expected); summarized after the scan
		if not table.find(State.requireFails, node) then table.insert(State.requireFails, node) end
	end
end

local onScanDone = {}
function Scanner.Start()
	if State.exporting then notify("Wait for the export to finish before scanning"); return end
	if State.scanning then notify("Scan already running"); return end
	local errs = State.errors
	resetState()
	State.errors = errs
	State.scanning = true
	State.status = "Preparing..."
	State.scanT0 = os.clock()
	task.spawn(function()
		local ok, err = pcall(function()
			local list = {}
			if Settings.ScanReplicatedStorage then list[#list + 1] = { ReplicatedStorage, "ReplicatedStorage" } end
			if Settings.ScanPlayers then list[#list + 1] = { Players, "Players" } end
			if Settings.ScanCharacter then
				local ch = LocalPlayer.Character
				if ch then list[#list + 1] = { ch, "Character" }
				else logError("Scanner", "LocalPlayer.Character not available") end
			end
			if Settings.ScanWorkspace then list[#list + 1] = { Workspace, "Workspace" } end
			if #list == 0 then error("No categories enabled in Settings") end

			local total = 0
			for _, e in ipairs(list) do
				local okD, c = pcall(function() return #e[1]:GetDescendants() end)
				total += (okD and c or 0) + 1
			end
			State.stats.total = total
			frameStart = os.clock()

			for _, e in ipairs(list) do
				if State.cancel then break end
				State.status = "Scanning " .. e[2] .. "..."
				scanRoot(e[1], e[2])
			end

			if Settings.RequireModules and not State.cancel then
				local mods = State.modules
				for i, node in ipairs(mods) do
					if State.cancel then break end
					State.status = string.format("Requiring modules %d/%d", i, #mods)
					State.progress = 0.9 + 0.1 * (i / #mods)
					Scanner.RequireModule(node)
					task.wait()
				end
			end
		end)
		if not ok then logError("Scanner", err) end
		if #State.requireFails > 0 then
			logError("Modules", string.format("%d module(s) failed to require (usually server-only/cutscene/dependency modules, not a dumper bug) - reasons in the Modules tab and Modules/_RequireFailures.txt", #State.requireFails))
		end
		State.scanning = false
		State.progress = State.cancel and State.progress or 1
		State.status = State.cancel and "Cancelled" or (ok and "Done" or ("Failed: " .. tostring(err)))
		State.scanDur = State.finish("Scan", State.scanT0, State.status .. " - " .. State.stats.instances .. " instances")
		for _, f in ipairs(onScanDone) do pcall(f) end
	end)
end
function Scanner.Cancel()
	if State.scanning then State.cancel = true; State.status = "Cancelling..." end
end

------------------------------------------------------------------------
-- 6. Export builders
------------------------------------------------------------------------
local function nodeMeta(nd)
	local extra = ""
	if Settings.ExportValues then
		local v = valueOf(nd)
		if v then extra ..= " = " .. v end
	end
	if Settings.ExportAttributes then
		local a = attrsString(nd.inst)
		if a then extra ..= "  @" .. a end
	end
	if Settings.ExportTags then
		local tg = tagsOf(nd.inst)
		if tg then extra ..= "  #[" .. tg .. "]" end
	end
	if nd.npcTag then extra ..= "  <" .. nd.npcTag .. ">" end
	return extra
end

local function buildHierarchy(root)
	local buf, n = {}, 1
	buf[1] = "-- Hierarchy of " .. root.path .. "  (" .. os.date("%Y-%m-%d %H:%M:%S") .. ")\n"
	local base, stack, t0 = root.depth, { root }, os.clock()
	while #stack > 0 do
		local nd = table.remove(stack)
		n += 1
		buf[n] = string.rep("  ", nd.depth - base) .. nd.name .. " [" .. nd.class .. "]" .. nodeMeta(nd) .. "\n"
		for i = #nd.children, 1, -1 do stack[#stack + 1] = nd.children[i] end
		if os.clock() - t0 > 0.008 then task.wait(); t0 = os.clock() end
	end
	return table.concat(buf)
end

local decompileCached, decompileFingerprint
do
-- Identifies a script's code version (changes only when the game updates the script)
local function scriptFingerprint(inst)
	if Caps.getscripthash then
		local ok, h = pcall(Caps.getscripthash, inst)
		if ok and type(h) == "string" and h ~= "" then return (h:gsub("[^%w]", "")):sub(1, 64) end
	end
	if Caps.getscriptbytecode then
		local ok, bc = pcall(Caps.getscriptbytecode, inst)
		if ok and type(bc) == "string" and #bc > 0 then return strHash(bc) end
	end
	return nil
end

-- Decompiles once per script version; later exports read the cached source (huge speedup on re-exports)
decompileFingerprint = function(inst) return scriptFingerprint(inst) or "" end
decompileCached = function(inst)
	if not Caps.decompile then return false, "decompile() is not supported by this executor" end
	local fp = scriptFingerprint(inst)
	local cpath = fp and (ROOT_DIR .. "/_cache/decompiled/" .. fp .. ".lua") or nil
	if cpath then
		local cached = FS.read(cpath)
		if cached and cached ~= "" then return true, cached end
	end
	local ok, src = pcall(Caps.decompile, inst)
	if ok and cpath and type(src) == "string" then
		-- many executors return ok=true with a failure message: never cache those
		local head = src:sub(1, 300):lower()
		local failed = #src < 40 or head:find("failed", 1, true) or head:find("timeout", 1, true)
			or head:find("timed out", 1, true) or head:find("unable to decompile", 1, true)
			or head:find("^%s*%-%-%s*error") or head:find("not supported", 1, true)
		if not failed then FS.write(cpath, src) end
	end
	return ok, src
end
end

local function buildModuleText(node)
	local L = { "-- ModuleScript: " .. node.path, "-- Root: " .. tostring(node.root) }
	if not node.required then
		L[#L + 1] = "-- require: not attempted (enable RequireModules or use 'Require' in Modules tab)"
	elseif node.moduleOk then
		L[#L + 1] = "-- require: OK (returned " .. tostring(node.moduleType) .. ")"
		L[#L + 1] = "-- Returned value:"
		L[#L + 1] = node.moduleDump or "nil"
	else
		L[#L + 1] = "-- require: FAILED: " .. tostring(node.moduleError)
		if node.moduleHint then L[#L + 1] = "-- likely cause: " .. node.moduleHint end
		if node.moduleErrorDetail then
			L[#L + 1] = "-- real error:"
			for line in tostring(node.moduleErrorDetail):gmatch("[^\n]+") do L[#L + 1] = "--   " .. line end
		end
		local consts = moduleConstants(node.inst)
		if consts then
			L[#L + 1] = "\n-- Main chunk constants (strings/numbers, shows requires & keys even without require):"
			L[#L + 1] = consts
		end
	end
	if Settings.DecompileModules or (node.required and not node.moduleOk and Settings.DecompileFailedModules) then
		L[#L + 1] = "\n-- ================= Decompiled source ================="
		if Caps.decompile then
			local ok, src = decompileCached(node.inst)
			L[#L + 1] = ok and tostring(src) or ("-- decompile failed: " .. tostring(src))
			if not ok then logError(node.path, "decompile: " .. tostring(src)) end
		else
			L[#L + 1] = "-- decompile() is not supported by this executor"
		end
	end
	return table.concat(L, "\n")
end

-- File-name suffix that stays the same across sessions/game updates (based on the full path)
local function stableId(node)
	if node.sid then return node.sid end
	-- same-named siblings: order them by a stable key (code fingerprint, class, child count), not GetChildren order
	local key = node.path .. "|" .. tostring(node.class)
	pcall(function()
		local inst = node.inst
		local sibs = {}
		for _, c in ipairs(inst.Parent:GetChildren()) do
			if c.Name == inst.Name and c.ClassName == inst.ClassName then sibs[#sibs + 1] = c end
		end
		if #sibs > 1 then
			local skey = {}
			for i, c in ipairs(sibs) do
				local fp = c:IsA("LuaSourceContainer") and decompileFingerprint(c) or ""
				skey[c] = string.format("%s|%06d|%06d", fp, #c:GetChildren(), i)
			end
			table.sort(sibs, function(a, b) return skey[a] < skey[b] end)
			key ..= "#" .. tostring(table.find(sibs, inst) or 0)
		end
	end)
	local base = strHash(key):sub(1, 8)
	local n = (State.sidSeen[base] or 0) + 1
	State.sidSeen[base] = n
	node.sid = n == 1 and base or (base .. "_" .. n)
	return node.sid
end

local function moduleFile(node)
	local dir = node.root == "ReplicatedStorage" and "ReplicatedStorage/Modules/" or "Modules/"
	return dir .. sanitize(node.path, 110) .. "_" .. stableId(node) .. ".txt"
end

local function buildModuleIndex()
	local L = { "-- ModuleScripts (" .. #State.modules .. ")",
		"-- Files live in the shared tree Dump/; if this place's version differs from the main place's it is under Dump/_Variants/<place>/ (see _Origins.txt)", "" }
	for _, m in ipairs(State.modules) do
		local st = not m.required and "NOT REQUIRED" or (m.moduleOk and "OK" or "FAILED")
		L[#L + 1] = string.format("[%s] %s  ->  %s", st, m.path, "Dump/" .. moduleFile(m)) ..
			((m.required and not m.moduleOk and m.moduleHint) and ("   (" .. m.moduleHint .. ")") or "")
	end
	return table.concat(L, "\n")
end

local function buildRequireFailures()
	local L = { "-- Modules that failed to require: " .. #State.requireFails,
		"-- Roblox only says 'Requested module experienced an error while loading'; the real error below",
		"-- was captured from the output while requiring. Server-only / cutscene modules failing is normal.", "" }
	for _, m in ipairs(State.requireFails) do
		L[#L + 1] = "==== " .. m.path
		L[#L + 1] = "  error: " .. tostring(m.moduleError)
		if m.moduleHint then L[#L + 1] = "  likely cause: " .. m.moduleHint end
		if m.moduleErrorDetail then
			for line in tostring(m.moduleErrorDetail):gmatch("[^\n]+") do L[#L + 1] = "  | " .. line end
		end
		L[#L + 1] = ""
	end
	return table.concat(L, "\n")
end

local function buildRemotes()
	local L = { "-- Remotes (" .. #State.remotes .. ")", "" }
	for _, r in ipairs(State.remotes) do
		local rr = RLog.byRemote[r.inst]
		L[#L + 1] = string.format("%-22s %s", r.class, r.path) .. (rr and string.format("  [logged OUT=%d IN=%d]", rr.out, rr.inc) or "")
		local last = rr and rr.calls[#rr.calls]
		if last then -- args of the latest logged call (full history in Remotes/CallLog.txt)
			for line in (last.code .. "\n"):gmatch("(.-)\n") do L[#L + 1] = "    " .. line end
		end
	end
	return table.concat(L, "\n")
end

local function buildRemoteLog()
	local L = {
		"-- Remote call log  (" .. os.date("%Y-%m-%d %H:%M:%S") .. ")  total=" .. RLog.total .. "  dropped=" .. RLog.dropped,
		"-- Last " .. RLOG_PER_REMOTE .. " calls kept per remote. OUT = FireServer/InvokeServer, IN = OnClientEvent.", "",
	}
	local arr = table.clone(RLog.order)
	table.sort(arr, function(a, b) return (a.out + a.inc) > (b.out + b.inc) end)
	for _, r in ipairs(arr) do
		L[#L + 1] = string.format("==== [%s] %s  OUT=%d IN=%d%s", r.class, r.path, r.out, r.inc,
			RLog.ignored[r.inst] and "  (ignored)" or "")
		for _, e in ipairs(r.calls) do L[#L + 1] = e.code; L[#L + 1] = "" end
	end
	if #arr == 0 then L[#L + 1] = "(nothing logged - enable logging in the Remotes tab and play)" end
	return table.concat(L, "\n")
end

local function hpOf(inst)
	local ok, hum = pcall(function() return inst:FindFirstChildOfClass("Humanoid") end)
	if ok and hum then
		local okH, h, m = pcall(function() return hum.Health, hum.MaxHealth end)
		if okH then return string.format("%.1f/%.1f", h, m) end
	end
	return "?"
end
local function posOf(inst)
	local ok, p = pcall(function() return inst:GetPivot().Position end)
	return ok and string.format("(%.1f, %.1f, %.1f)", p.X, p.Y, p.Z) or "?"
end

local function buildNPCs()
	local L = { "-- NPCs / Enemies / Bosses (" .. #State.npcs .. ")", "" }
	for _, n in ipairs(State.npcs) do
		L[#L + 1] = string.format("[%s] %s  HP=%s  Pos=%s", n.npcTag, n.path, hpOf(n.inst), posOf(n.inst))
	end
	return table.concat(L, "\n")
end

local function buildInteractables()
	local L = { "-- ProximityPrompts & ClickDetectors (" .. #State.interactables .. ")", "" }
	for _, n in ipairs(State.interactables) do
		local i = n.inst
		if n.class == "ProximityPrompt" then
			local ok, s = pcall(function()
				return string.format("Action=%q Object=%q Hold=%.2f Dist=%.1f Enabled=%s Key=%s",
					i.ActionText, i.ObjectText, i.HoldDuration, i.MaxActivationDistance, tostring(i.Enabled),
					tostring(i.KeyboardKeyCode))
			end)
			L[#L + 1] = "[ProximityPrompt] " .. n.path .. "  " .. (ok and s or "<inaccessible>")
		else
			local ok, d = pcall(function() return i.MaxActivationDistance end)
			L[#L + 1] = "[ClickDetector] " .. n.path .. "  Dist=" .. (ok and tostring(d) or "?")
		end
	end
	return table.concat(L, "\n")
end

local function buildClassCounts()
	local arr = {}
	for c, n in pairs(State.classCount) do arr[#arr + 1] = { c, n } end
	table.sort(arr, function(a, b) return a[2] > b[2] end)
	local L = { "-- Class counts", "" }
	for _, e in ipairs(arr) do L[#L + 1] = string.format("%-30s %d", e[1], e[2]) end
	return table.concat(L, "\n"), arr
end

local function buildPlayerInfo(short)
	local L, p = {}, LocalPlayer
	local function add(k, v) L[#L + 1] = k .. ": " .. fmtValue(v) end
	local props = short and { "Name", "DisplayName", "UserId", "AccountAge", "Team" }
		or { "Name", "DisplayName", "UserId", "AccountAge", "MembershipType", "Team", "TeamColor", "Neutral",
			"CameraMode", "CameraMaxZoomDistance", "LocaleId" }
	for _, pr in ipairs(props) do
		local ok, v = pcall(function() return p[pr] end)
		if ok then add(pr, v) end
	end
	local char = p.Character
	if char then
		local ok, hum = pcall(function() return char:FindFirstChildOfClass("Humanoid") end)
		if ok and hum then
			for _, pr in ipairs(short and { "Health", "WalkSpeed" } or
				{ "Health", "MaxHealth", "WalkSpeed", "JumpPower", "JumpHeight", "HipHeight", "RigType" }) do
				local okv, v = pcall(function() return hum[pr] end)
				if okv then add("Humanoid." .. pr, v) end
			end
			if not short then
				local okD, desc = pcall(function() return hum:GetAppliedDescription() end)
				if okD and desc then
					L[#L + 1] = "-- CharacterAppearance (HumanoidDescription)"
					for _, pr in ipairs({ "Shirt", "Pants", "GraphicTShirt", "Face", "Head", "HatAccessory",
						"HairAccessory", "FaceAccessory", "BackAccessory", "WaistAccessory" }) do
						local okv, v = pcall(function() return desc[pr] end)
						if okv then add("  " .. pr, v) end
					end
				end
			end
		end
		add("Character.Position", posOf(char))
	else
		L[#L + 1] = "Character: (not spawned)"
	end
	if short then return table.concat(L, "\n") end

	local a = attrsString(p)
	L[#L + 1] = "Attributes: " .. (a or "(none)")
	L[#L + 1] = ""
	L[#L + 1] = "-- PlayerStats (values under LocalPlayer, excluding GUI/scripts)"
	local okC, kids = pcall(function() return p:GetChildren() end)
	if okC then
		for _, ch in ipairs(kids) do
			if ch.Name ~= "PlayerGui" and ch.Name ~= "PlayerScripts" and ch.Name ~= "Backpack" then
				local okD, desc = pcall(function() return ch:GetDescendants() end)
				if okD then
					for _, d in ipairs(desc) do
						local okI, isV = pcall(function() return d:IsA("ValueBase") end)
						if okI and isV then
							local okv, v = pcall(function() return d.Value end)
							L[#L + 1] = "  " .. fullName(d) .. " = " .. (okv and fmtValue(v) or "?")
						end
					end
				end
			end
		end
	end
	L[#L + 1] = ""
	L[#L + 1] = "-- Containers"
	for _, nm in ipairs({ "PlayerGui", "Backpack", "PlayerScripts" }) do
		local okF, c = pcall(function() return p:FindFirstChild(nm) end)
		local node = okF and c and State.byInst[c]
		local okD, cnt = pcall(function() return #c:GetDescendants() end)
		L[#L + 1] = string.format("  %s: %s (descendants: %s)", nm, c and "present" or "not accessible",
			okD and tostring(cnt) or "?") .. (node and "" or "  [not in scan]")
	end
	return table.concat(L, "\n")
end

local FEATURE_CLASSES = {
	RemoteEvent = true, UnreliableRemoteEvent = true, RemoteFunction = true, BindableEvent = true,
	BindableFunction = true, ProximityPrompt = true, ClickDetector = true, Tool = true, Humanoid = true,
	Configuration = true, Seat = true, VehicleSeat = true, SpawnLocation = true, Animation = true,
	TextButton = true, ImageButton = true, TextBox = true,
}
local function yieldEvery(t0)
	if os.clock() - t0 > 0.008 then task.wait(); return os.clock() end
	return t0
end
local function buildPropertiesFile(all)
	local buf, t0 = { "-- Properties (" .. (all and "ALL instances" or "feature-relevant instances") .. ")  API dump: " .. API.status .. "\n" }, os.clock()
	for _, nd in ipairs(State.all) do
		if all or FEATURE_CLASSES[nd.class] or nd.class:sub(-5) == "Value" or nd.npcTag then
			buf[#buf + 1] = "\n[" .. nd.class .. "] " .. nd.path .. "\n"
			for _, line in ipairs(propsOf(nd.inst, nd.class)) do buf[#buf + 1] = "  " .. line .. "\n" end
			local a = attrsString(nd.inst)
			if a then buf[#buf + 1] = "  @Attributes " .. a .. "\n" end
			local tg = tagsOf(nd.inst)
			if tg then buf[#buf + 1] = "  @Tags " .. tg .. "\n" end
		end
		t0 = yieldEvery(t0)
	end
	return table.concat(buf)
end

local function buildTags()
	local map, t0 = {}, os.clock()
	for _, nd in ipairs(State.all) do
		local ok, tags = pcall(function() return CollectionService:GetTags(nd.inst) end)
		if ok and tags then
			for _, tg in ipairs(tags) do map[tg] = map[tg] or {}; table.insert(map[tg], nd.path) end
		end
		t0 = yieldEvery(t0)
	end
	local keys = {}
	for k in pairs(map) do keys[#keys + 1] = k end
	table.sort(keys)
	local L = { "-- CollectionService tags (" .. #keys .. ")" }
	for _, k in ipairs(keys) do
		L[#L + 1] = "\n[" .. k .. "] (" .. #map[k] .. ")"
		for _, p in ipairs(map[k]) do L[#L + 1] = "  " .. p end
	end
	return table.concat(L, "\n")
end

local function buildConnections()
	if not Caps.getconnections and not Caps.getcallbackvalue then
		return "-- getconnections / getcallbackvalue not supported by this executor"
	end
	local L, t0 = { "-- Client-side Lua handlers on remotes, buttons, prompts, tools (constants/upvalues included)" }, os.clock()
	for _, nd in ipairs(State.all) do
		if SIGNALS[nd.class] or nd.class == "RemoteFunction" or nd.class == "BindableFunction" then
			local cl = connectionsOf(nd)
			if cl then
				L[#L + 1] = "\n[" .. nd.class .. "] " .. nd.path
				for _, l in ipairs(cl) do L[#L + 1] = "  " .. l end
			end
		end
		t0 = yieldEvery(t0)
	end
	return table.concat(L, "\n")
end

local GUI_CLASSES = { ScreenGui = true, TextButton = true, ImageButton = true, TextLabel = true, TextBox = true }
local function buildGui()
	local L, t0 = { "-- LocalPlayer GUI (ScreenGuis, buttons, labels, boxes)" }, os.clock()
	local key = "." .. LocalPlayer.Name .. ".PlayerGui"
	for _, nd in ipairs(State.all) do
		if GUI_CLASSES[nd.class] and nd.path:find(key, 1, true) then
			local i = nd.inst
			local okT, txt = pcall(function() return i.Text end)
			local okV, vis = pcall(function() return i.Visible end)
			if nd.class == "ScreenGui" then okV, vis = pcall(function() return i.Enabled end) end
			local cl = connectionsOf(nd)
			L[#L + 1] = string.format("[%s] %s%s  Visible=%s%s", nd.class, nd.path,
				okT and ("  Text=" .. fmtValue(txt)) or "", okV and tostring(vis) or "?",
				cl and ("  handlers=" .. #cl) or "")
		end
		t0 = yieldEvery(t0)
	end
	return table.concat(L, "\n")
end

local function scriptFile(n) return "Scripts/" .. sanitize(n.path, 110) .. "_" .. stableId(n) .. ".txt" end
local function isClientScript(n)
	if n.class == "LocalScript" then return true end
	local ok, rc = pcall(function() return n.inst.RunContext end)
	return ok and rc == Enum.RunContext.Client
end
local function buildScriptText(n)
	local L = { "-- " .. n.class .. ": " .. n.path }
	local okE, dis = pcall(function() return n.inst.Enabled end)
	if okE then L[#L + 1] = "-- Enabled: " .. tostring(dis) end
	if Caps.getsenv then
		local ok, env = pcall(Caps.getsenv, n.inst)
		if ok and type(env) == "table" then
			L[#L + 1] = "-- Script environment (getsenv): globals/functions defined by the script"
			local sOk, dump = pcall(Serialize, env, math.min(Settings.SerializeDepth, 3))
			L[#L + 1] = sOk and dump or ("-- serialize error: " .. tostring(dump))
		else
			L[#L + 1] = "-- getsenv failed (script not running?): " .. tostring(env)
		end
	else
		L[#L + 1] = "-- getsenv not supported by this executor"
	end
	if Settings.DecompileModules and Caps.decompile then
		local ok, src = decompileCached(n.inst)
		L[#L + 1] = "\n-- ================= Decompiled source ================="
		L[#L + 1] = ok and tostring(src) or ("-- decompile failed: " .. tostring(src))
	end
	return table.concat(L, "\n")
end

local function buildErrors()
	local L = { "-- Errors (" .. #State.errors .. ")", "" }
	for _, e in ipairs(State.errors) do L[#L + 1] = string.format("[%s] %s: %s", e.time, e.where, e.msg) end
	return table.concat(L, "\n")
end

local function buildSummary()
	local s = State.stats
	local okN, info = pcall(function() return Svc("MarketplaceService"):GetProductInfo(game.PlaceId) end)
	local exec = "unknown"
	if Caps.identify then local ok, a, b = pcall(Caps.identify); if ok then exec = tostring(a) .. (b and (" " .. tostring(b)) or "") end end
	local L = {
		"==== GameDumper Summary ====",
		"Date: " .. os.date("%Y-%m-%d %H:%M:%S"),
		"Game: " .. ((okN and info and info.Name) or "?"),
		"PlaceId: " .. game.PlaceId .. "   JobId: " .. game.JobId,
		"Universe (game) id: " .. tostring(Universe.universeId),
		"Place role: " .. Universe.role() .. "   (main place: " .. tostring(Universe.rootName) .. " / " .. tostring(Universe.rootId) .. ")",
		"Main place source: " .. tostring(Universe.source),
		"Executor: " .. exec,
		"",
		"Instances scanned: " .. s.instances,
		"ModuleScripts: " .. s.modules .. "  (required OK: " .. s.modulesOk .. ", failed: " .. s.modulesFail .. ")",
		"RemoteEvents: " .. s.remoteEvents .. "   RemoteFunctions: " .. s.remoteFunctions,
		"Models: " .. s.models .. "   Parts: " .. s.parts .. "   Tools: " .. s.tools,
		"NPCs: " .. s.npcs .. "  (Bosses: " .. s.bosses .. ", Enemies: " .. s.enemies .. ")",
		"Interactables: " .. s.interactables,
		"Errors logged: " .. #State.errors,
		"",
		"Roots scanned:",
	}
	for _, r in ipairs(State.rootOrder) do L[#L + 1] = "  - " .. r.path end
	L[#L + 1] = ""
	L[#L + 1] = "NOTE: Only client-replicated instances are visible. Server-only containers"
	L[#L + 1] = "(ServerScriptService, ServerStorage, server Script sources) are NOT accessible and were not collected."
	L[#L + 1] = ""
	local _, arr = buildClassCounts()
	L[#L + 1] = "Top classes:"
	for i = 1, math.min(25, #arr) do L[#L + 1] = string.format("  %-28s %d", arr[i][1], arr[i][2]) end
	return table.concat(L, "\n")
end

------------------------------------------------------------------------
-- 7. Exporter
------------------------------------------------------------------------
local Exporter = { running = false, progress = 0, ok = 0, fail = 0, status = "Idle", cancel = false }

local ROOT_FILES = {
	ReplicatedStorage = "ReplicatedStorage/Hierarchy.txt",
	Players = "Players/Hierarchy.txt",
	Character = "Character/Hierarchy.txt",
	Workspace = "Workspace/Hierarchy.txt",
}

local function buildJobs(mode)
	local jobs = {}
	local function J(path, fn) jobs[#jobs + 1] = { path = path, build = fn } end
	local function want(key)
		if mode == "selected" then return ExportSel[key] end
		return true
	end
	local function hierarchyJobs(filter)
		for _, r in ipairs(State.rootOrder) do
			if (not filter or filter[r.root]) and want(r.root) then
				J(ROOT_FILES[r.root], function() return buildHierarchy(r) end)
			end
		end
	end
	local function moduleJobs(rootFilter)
		for _, m in ipairs(State.modules) do
			if not rootFilter or rootFilter[m.root] then
				J(moduleFile(m), function() return buildModuleText(m) end)
			end
		end
		J("Modules/_Index.txt", buildModuleIndex)
		if #State.requireFails > 0 then J("Modules/_RequireFailures.txt", buildRequireFailures) end
	end
	local function playerJobs()
		J("Players/LocalPlayer/Info.txt", function() return buildPlayerInfo(false) end)
		local lp = State.byInst[LocalPlayer]
		if lp then J("Players/LocalPlayer/Hierarchy.txt", function() return buildHierarchy(lp) end) end
	end
	local function workspaceJobs()
		J("Workspace/NPCs/NPCs.txt", buildNPCs)
		J("Workspace/Objects/Interactables.txt", buildInteractables)
		J("Workspace/Objects/ClassCounts.txt", function() return (buildClassCounts()) end)
	end

	if mode == "all" or mode == "selected" then
		hierarchyJobs()
		local rf = {}
		for k in pairs(ROOT_FILES) do if want(k) then rf[k] = true end end
		moduleJobs(rf)
		if want("ReplicatedStorage") then J("ReplicatedStorage/Remotes/Remotes.txt", buildRemotes) end
		if RLog.total > 0 then J("Remotes/CallLog.txt", buildRemoteLog) end
		J("Remotes/InterceptLog.txt", IState.describe)
		if want("Players") then playerJobs() end
		if want("Workspace") then workspaceJobs() end
		J("Objects/Properties.txt", function() return buildPropertiesFile(false) end)
		if Settings.FullPropertiesAll then J("Objects/AllProperties.txt", function() return buildPropertiesFile(true) end) end
		if Settings.ExportTags then J("Objects/Tags.txt", buildTags) end
		if Settings.ExportConnections then J("Objects/Connections.txt", buildConnections) end
		if want("Players") then J("Players/LocalPlayer/GUI.txt", buildGui) end
		if Settings.ExportScriptEnvs then
			for _, sn in ipairs(State.scripts) do
				if isClientScript(sn) then J(scriptFile(sn), function() return buildScriptText(sn) end) end
			end
		end
	elseif mode == "modules" then
		moduleJobs(nil)
	elseif mode == "hierarchy" then
		hierarchyJobs()
		J("ReplicatedStorage/Remotes/Remotes.txt", buildRemotes)
	elseif mode == "player" then
		playerJobs()
		hierarchyJobs({ Players = true, Character = true })
	end
	J("Errors/Errors.txt", buildErrors)
	J("Summary.txt", buildSummary)
	return jobs
end

-- Per-game output folder: GameDumper/<GameName>_<PlaceId>/
-- The PlaceId is the identity: an existing folder ending in _<PlaceId> is reused even if the
-- game was renamed (e.g. "[UPD 21] X" -> "[UPD 21.5] X"). New folders drop [..]/(..) tags.
local gameDirCache
local function cleanGameName(raw)
	local s = raw:gsub("%b[]", " "):gsub("%b()", " "):gsub("%b{}", " ")
	s = s:gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", " ")
	return (s ~= "" and s) or raw
end
local function findExistingGameDir(suffix, preferred)
	if not (Caps.listfiles and Caps.isfolder) then return nil end
	local okR, isDir = pcall(Caps.isfolder, ROOT_DIR)
	if not (okR and isDir) then return nil end
	local okL, list = pcall(Caps.listfiles, ROOT_DIR)
	if not okL or type(list) ~= "table" then return nil end
	local matches = {}
	for _, p in ipairs(list) do
		local seg = type(p) == "string" and p:match("([^/\\]+)$")
		if seg and #seg > #suffix and seg:sub(-#suffix) == suffix then
			local okF, f = pcall(Caps.isfolder, ROOT_DIR .. "/" .. seg)
			if okF and f then matches[#matches + 1] = seg end
		end
	end
	if #matches == 0 then return nil end
	for _, seg in ipairs(matches) do
		if seg == preferred then return seg end
	end
	table.sort(matches)
	if Caps.isfile then
		for _, seg in ipairs(matches) do
			local okM, m = pcall(Caps.isfile, ROOT_DIR .. "/" .. seg .. "/_manifest.json")
			if okM and m then return seg end
		end
	end
	return matches[1]
end
local function gameDir()
	if gameDirCache then return gameDirCache end
	Universe.resolve() -- the folder always belongs to the game's MAIN place, whichever place we are in
	local name = cleanGameName(Universe.rootName or "Game")
	local suffix = "_" .. tostring(Universe.rootId)
	local preferred = sanitize(name, 60) .. suffix
	gameDirCache = ROOT_DIR .. "/" .. (findExistingGameDir(suffix, preferred) or preferred)
	return gameDirCache
end

function Exporter.ClearSkips() Guard.reset() end
Exporter.crashedJob = Guard.crashed

------------------------------------------------------------------------
-- 7b. Incremental export: only writes files that are new or meaningfully changed.
-- Manifest: <gameDir>/_manifest.json. Old versions of changed files go to _history/<date>/.
-- "Noise" = changes the game makes by itself at runtime (numbers, addresses, timers, positions,
-- other players joining/leaving). Noise-only changes keep the old file.
------------------------------------------------------------------------
local Manifest -- export history (used by the Export tab)
do
local Diff = {}
-- whole files that are logs/runtime reports: always rewritten, never diffed or archived
local VOLATILE_FILES = {
	["Summary.txt"] = true, ["Errors/Errors.txt"] = true, ["Modules/_Index.txt"] = true,
	["Modules/_RequireFailures.txt"] = true, ["Remotes/CallLog.txt"] = true, ["Remotes/InterceptLog.txt"] = true,
	["_Changes.txt"] = true,
}
-- Only applied to runtime files (Workspace/Players/Character/Objects), never to game-data files
local NOISE_WORDS = { "position", "cframe", "velocity", "orientation", "rotation", "health", "tick", "clock",
	"timestamp", "os.time", "jobid", "lastupdate", "elapsed", "cooldown", "ping", "fps", "exported", "generated" }
local PLAYER_NAME_TTL, PLAYER_NAME_MAX = 30 * 86400, 300
local INTEREST_WORDS = { "unit", "quest", "mission", "item", "reward", "code", "boss", "world", "map", "stage",
	"level", "event", "egg", "pet", "gear", "shop", "price", "cost", "banner", "summon", "raid", "trait", "skill",
	"ability", "upgrade", "remote", "chest", "rarity", "drop", "craft", "evolve", "gamepass", "product" }

function Diff.norm(line, keepNumbers)
	line = line:gsub("0x%x+", "0x?")
	if not keepNumbers then line = line:gsub("%d+%.?%d*[eE]?[%-+]?%d*", "#") end
	line = line:gsub("%s+$", "")
	return line
end

local function countLines(text)
	local counts, i = {}, 0
	for line in string.gmatch(text, "[^\n]+") do
		counts[line] = (counts[line] or 0) + 1
		i += 1
		if i % 20000 == 0 then task.wait() end
	end
	return counts
end

-- Returns { added = {lines}, removed = {lines}, interesting = n } with noise filtered out.
-- dataFile: game data (Modules/ReplicatedStorage): a changed number IS meaningful (price, stats) and
-- no word/player-name filtering is done. Runtime files: numbers, noise words and player names are noise.
function Diff.compare(old, new, playerNames, dataFile)
	local keepNumbers = dataFile
	local oc, nc = countLines(old), countLines(new)
	local onorm, nnorm, step = {}, {}, 0
	local function tick() step += 1; if step % 5000 == 0 then task.wait() end end
	for l, c in pairs(oc) do local k = Diff.norm(l, keepNumbers); onorm[k] = (onorm[k] or 0) + c; tick() end
	for l, c in pairs(nc) do local k = Diff.norm(l, keepNumbers); nnorm[k] = (nnorm[k] or 0) + c; tick() end
	local function isNoise(line)
		if dataFile then return false end
		local low = line:lower()
		for _, w in ipairs(NOISE_WORDS) do if low:find(w, 1, true) then return true end end
		for word in line:gmatch("[%w_]+") do -- whole-word player-name match (O(words), not O(names))
			if playerNames[word] then return true end
		end
		return false
	end
	local res = { added = {}, removed = {}, interesting = 0 }
	local function collect(fromRaw, otherNorm, myNorm, out)
		local used = {}
		for l, c in pairs(fromRaw) do
			tick()
			local k = Diff.norm(l, keepNumbers)
			local extra = (myNorm[k] or 0) - (otherNorm[k] or 0) - (used[k] or 0)
			if extra > 0 and not isNoise(l) then
				used[k] = (used[k] or 0) + math.min(c, extra)
				out[#out + 1] = l
				local low = l:lower()
				for _, w in ipairs(INTEREST_WORDS) do
					if low:find(w, 1, true) then res.interesting += 1; break end
				end
			end
		end
	end
	collect(nc, onorm, nnorm, res.added)
	collect(oc, nnorm, onorm, res.removed)
	table.sort(res.added); table.sort(res.removed)
	return res
end

Manifest = { data = nil, base = nil }
local MANIFEST_VERSION = 2

function Manifest.load(base)
	if Manifest.base == base and Manifest.data then return Manifest.data end
	local raw = FS.read(base .. "/_manifest.json")
	local d
	if raw then
		local ok, v = pcall(HttpService.JSONDecode, HttpService, raw)
		if ok and type(v) == "table" and type(v.files) == "table" then d = v end
	end
	d = d or { files = {}, knownPlayers = {}, exports = 0 }
	if d.version ~= MANIFEST_VERSION then
		-- older manifests tracked files at the game-folder root; the current layout lives in Dump/
		d.files, d.exports, d.version = {}, 0, MANIFEST_VERSION
	end
	if type(d.places) ~= "table" then d.places = {} end
	-- knownPlayers: name -> last seen (os.time). Expire old names and cap the list so it can't grow forever.
	local kp, now, list = {}, os.time(), {}
	if type(d.knownPlayers) == "table" then
		for name, t in pairs(d.knownPlayers) do
			if type(name) == "string" and type(t) == "number" and now - t < PLAYER_NAME_TTL then
				list[#list + 1] = { name, t }
			end
		end
	end
	table.sort(list, function(a, b) return a[2] > b[2] end)
	for i = 1, math.min(#list, PLAYER_NAME_MAX) do kp[list[i][1]] = list[i][2] end
	for _, pl in ipairs(Players:GetPlayers()) do kp[pl.Name] = now end
	d.knownPlayers = kp
	for rel, f in pairs(d.files) do if type(rel) ~= "string" or type(f) ~= "table" then d.files[rel] = nil end end
	for pid, p in pairs(d.places) do if type(pid) ~= "string" or type(p) ~= "table" then d.places[pid] = nil end end
	Manifest.data, Manifest.base = d, base
	return d
end
function Manifest.save()
	if not Manifest.data then return end
	local ok, json = pcall(HttpService.JSONEncode, HttpService, Manifest.data)
	if ok then FS.write(Manifest.base .. "/_manifest.json", json) end
end
function Manifest.forget(base)
	local d = Manifest.load(base)
	d.files, d.exports = {}, 0 -- the places registry is kept
	Manifest.save()
end

local function fileExists(path)
	if not Caps.isfile then return false end
	local ok, r = pcall(Caps.isfile, FS.fit(path))
	return ok and r == true
end

-- Which files describe the GAME (identical in every place of it) and which describe one specific RUN/PLACE?
-- Shared: ReplicatedStorage/* and Modules/* -> stored once under Dump/ (a place with a different version gets a variant).
-- Everything else (Workspace, Players, Character, Objects, Scripts, logs, Summary...) -> Dump/_Places/<place>/.
local PER_PLACE_FILES = { ["Modules/_Index.txt"] = true, ["Modules/_RequireFailures.txt"] = true }
local function isSharedPath(p)
	if PER_PLACE_FILES[p] then return false end
	return p:find("^Modules/") ~= nil or p:find("^ReplicatedStorage/") ~= nil
end
local function jobPathOf(rel)
	return (rel:gsub("^Dump/_Places/[^/]+/", ""):gsub("^Dump/_Variants/[^/]+/", ""):gsub("^Dump/", ""))
end
local function sameContent(a, b, kp)
	if a == b then return true end
	local ok, d = pcall(Diff.compare, a, b, kp, true)
	return ok and #d.added == 0 and #d.removed == 0
end
local function placeTagOf(man, pid)
	local p = man.places[pid]
	if type(p) == "table" and type(p.tag) == "string" and p.tag ~= "" then return p.tag end
	return "place_" .. tostring(pid)
end
local function ensureRec(man, rel, pid, variantOf)
	local r = man.files[rel]
	if not r then r = { first = os.time() }; man.files[rel] = r end
	r.owner = r.owner or pid
	if type(r.places) ~= "table" then r.places = {} end
	if variantOf then r.variantOf = variantOf end
	return r
end
local function placesOf(f) return type(f.places) == "table" and f.places or {} end
local function countKeys(t) local n = 0; for _ in pairs(t) do n += 1 end; return n end
local function fmtTime(t) return t and os.date("%Y-%m-%d %H:%M:%S", t) or "-" end

-- Registry of the places of this game (also kept in _manifest.json)
function Manifest.touchPlace(man)
	Universe.resolve()
	local pid = tostring(game.PlaceId)
	local p = man.places[pid]
	if type(p) ~= "table" then p = { first = os.time(), exports = 0 }; man.places[pid] = p end
	p.id, p.name, p.tag, p.role = game.PlaceId, Universe.thisName, Universe.tag(), Universe.role()
	p.last = os.time()
	man.universeId, man.rootPlaceId, man.mainName = Universe.universeId, Universe.rootId, Universe.rootName
	local s = p.save
	if type(s) == "table" and s.status == "running" and not SaveInst.running then
		s.status = "interrupted (the game closed or crashed while saving)"
	end
	return p
end
function Manifest.writeGameInfo(base)
	Universe.writeJson(base .. "/_game.json", {
		universeId = Universe.universeId, rootPlaceId = Universe.rootId, name = Universe.rootName, time = os.time(),
	})
end

-- Files of the shared tree that exist ONLY in `pid` (and the game has more than one dumped place)
function Manifest.uniqueCount(man, pid)
	if countKeys(man.places) < 2 then return 0 end
	local n, hasVariant = 0, {}
	for _, f in pairs(man.files) do if f.variantOf then hasVariant[f.variantOf] = true end end
	for rel, f in pairs(man.files) do
		if f.owner == pid and not rel:find("^Dump/_Places/") and not rel:find("^Dump/_Variants/") and not hasVariant[rel] then
			local only = true
			for p in pairs(placesOf(f)) do if p ~= pid then only = false; break end end
			if only then n += 1 end
		end
	end
	return n
end

function Manifest.buildPlaces(man)
	local L = {
		"==== Places of this game ====",
		string.format("Game: %s    Universe: %s    Main place: %s", tostring(man.mainName), tostring(man.universeId), tostring(man.rootPlaceId)),
		"MAIN = the official place of the game. SECONDARY = other places of the same game (match / instance places such as Game-0, Game-1...).",
		"All of them are dumped into this same folder.", "",
	}
	local arr = {}
	for pid, p in pairs(man.places) do arr[#arr + 1] = { pid = pid, p = p } end
	table.sort(arr, function(a, b)
		local am, bm = (a.pid == tostring(man.rootPlaceId)) and 0 or 1, (b.pid == tostring(man.rootPlaceId)) and 0 or 1
		if am ~= bm then return am < bm end
		return (tonumber(a.pid) or 0) < (tonumber(b.pid) or 0)
	end)
	local seenMain = false
	for _, e in ipairs(arr) do
		local p = e.p
		if e.pid == tostring(man.rootPlaceId) then seenMain = true end
		L[#L + 1] = string.format("[%s] %s   (PlaceId %s)", tostring(p.role), tostring(p.name), e.pid)
		L[#L + 1] = string.format("    Dump/_Places/%s/   exports: %s   first: %s   last: %s", tostring(p.tag),
			tostring(p.exports or 0), fmtTime(p.first), fmtTime(p.lastExport or p.last))
		local s = p.save
		L[#L + 1] = "    SaveInstance: " .. (type(s) == "table"
			and (tostring(s.status) .. (s.file and ("   " .. tostring(s.file)) or "") .. (s.t and ("   @ " .. fmtTime(s.t)) or ""))
			or "not done")
	end
	if man.rootPlaceId and not seenMain then
		L[#L + 1] = string.format("[MAIN] (PlaceId %s)  - not dumped yet: run the dumper inside the main place too", tostring(man.rootPlaceId))
	end
	return table.concat(L, "\n")
end

function Manifest.buildOrigins(man)
	local nPlaces = countKeys(man.places)
	local unique, groups, variants, total, hasVariant = {}, {}, {}, 0, {}
	for _, f in pairs(man.files) do if f.variantOf then hasVariant[f.variantOf] = true end end
	for rel, f in pairs(man.files) do
		if rel:find("^Dump/_Variants/") then
			variants[#variants + 1] = { rel = rel, f = f }
		elseif f.owner and not rel:find("^Dump/_Places/") and not hasVariant[rel] then
			total += 1
			local set, ids = { [f.owner] = true }, { f.owner }
			for p in pairs(placesOf(f)) do
				if not set[p] then set[p] = true; ids[#ids + 1] = p end
			end
			if #ids == 1 then
				local u = unique[ids[1]]
				if not u then u = {}; unique[ids[1]] = u end
				u[#u + 1] = rel
			else
				table.sort(ids)
				local key = table.concat(ids, "+")
				groups[key] = (groups[key] or 0) + 1
			end
		end
	end
	local function who(pid)
		local p = man.places[pid]
		return p and string.format("%s %s (%s)", tostring(p.role), tostring(p.name), pid) or ("place " .. pid)
	end
	local L = {
		"==== Where each file comes from ====",
		"Dump/ReplicatedStorage and Dump/Modules  = game data. A file that is identical in several places is stored ONCE.",
		"Dump/_Variants/<place>/                  = same file, but with different content in that place.",
		"Dump/_Places/<place>/                    = per-place data (Workspace, Players, Character, remotes, summary, errors...).",
		"SaveInstance/                            = one .rbxl per place.", "",
		string.format("Places dumped so far: %d     Shared-tree files tracked: %d", nPlaces, total), "",
	}
	if nPlaces < 2 then
		L[#L + 1] = "Only one place has been dumped so far. Run the dumper inside the other places of this game (Game-0, Game-1...):"
		L[#L + 1] = "files that exist in just one place will then be listed below together with the place they come from."
		L[#L + 1] = ""
	end
	local upids = {}
	for pid in pairs(unique) do upids[#upids + 1] = pid end
	table.sort(upids)
	for _, pid in ipairs(upids) do
		local list = unique[pid]
		table.sort(list)
		if nPlaces >= 2 then
			L[#L + 1] = string.format("---- ONLY in %s: %d file(s)", who(pid), #list)
			for i = 1, math.min(#list, 1500) do L[#L + 1] = "  " .. list[i] end
			if #list > 1500 then L[#L + 1] = "  ... " .. (#list - 1500) .. " more" end
			L[#L + 1] = ""
		end
	end
	local gk = {}
	for k in pairs(groups) do gk[#gk + 1] = k end
	table.sort(gk)
	for _, k in ipairs(gk) do
		local names = {}
		for pid in k:gmatch("[^+]+") do names[#names + 1] = who(pid) end
		L[#L + 1] = string.format("---- SHARED (identical, stored once) by %s: %d file(s)", table.concat(names, "  +  "), groups[k])
	end
	if #variants > 0 then
		table.sort(variants, function(a, b) return a.rel < b.rel end)
		L[#L + 1] = ""
		L[#L + 1] = string.format("---- DIFFERENT between places (variants): %d file(s)", #variants)
		for i = 1, math.min(#variants, 1500) do
			local v = variants[i]
			L[#L + 1] = string.format("  %s   (this place's version of %s; owner: %s)", v.rel, tostring(v.f.variantOf), who(tostring(v.f.owner)))
		end
	end
	return table.concat(L, "\n")
end

function Manifest.writeReports(base)
	local man = Manifest.data
	if not man or Manifest.base ~= base then return end
	local ok1, e1 = FS.write(base .. "/_Places.txt", Manifest.buildPlaces(man))
	local ok2, e2 = FS.write(base .. "/_Origins.txt", Manifest.buildOrigins(man))
	if not ok1 then logError("Export _Places.txt", e1) end
	if not ok2 then logError("Export _Origins.txt", e2) end
end

local function buildChangesReport(rep, label)
	local me = string.format("%s %s (%s)", Universe.role(), tostring(Universe.thisName), tostring(game.PlaceId))
	local L = {
		"-- Export changes  (" .. os.date("%Y-%m-%d %H:%M:%S") .. ")  mode: " .. tostring(label),
		"-- Place: " .. me .. "    main place: " .. tostring(Universe.rootName) .. " (" .. tostring(Universe.rootId) .. ")",
		string.format("-- NEW: %d   CHANGED: %d (★ interesting: %d)   NOISE-ONLY (kept old file): %d   UNCHANGED: %d",
			#rep.new, #rep.changed, rep.interestingFiles, #rep.noise, rep.unchanged),
		string.format("-- SHARED with another place (identical, not rewritten): %d   DIFFERENT from another place (kept as variant): %d   MAIN took over from a secondary: %d",
			rep.shared, rep.variantN, rep.takeover),
		"-- Old versions of changed files: _history/" .. rep.stamp .. "/", "",
	}
	if #rep.new > 0 then
		L[#L + 1] = "==== NEW FILES (never exported before)"
		for _, f in ipairs(rep.new) do
			L[#L + 1] = "  + " .. f .. (f:find("^Dump/_Places/") and "" or ("   [origin: " .. me .. "]"))
		end
		L[#L + 1] = ""
	end
	if #rep.changed > 0 then
		table.sort(rep.changed, function(a, b) return a.d.interesting > b.d.interesting end)
		L[#L + 1] = "==== CHANGED FILES (meaningful changes)"
		for _, c in ipairs(rep.changed) do
			L[#L + 1] = string.format("%s %s   (+%d / -%d lines%s)", c.d.interesting > 0 and "★" or "*", c.path,
				#c.d.added, #c.d.removed, c.d.interesting > 0 and (", " .. c.d.interesting .. " interesting") or "")
			for i = 1, math.min(25, #c.d.added) do L[#L + 1] = "    + " .. c.d.added[i]:sub(1, 220) end
			if #c.d.added > 25 then L[#L + 1] = "    + ... " .. (#c.d.added - 25) .. " more" end
			for i = 1, math.min(25, #c.d.removed) do L[#L + 1] = "    - " .. c.d.removed[i]:sub(1, 220) end
			if #c.d.removed > 25 then L[#L + 1] = "    - ... " .. (#c.d.removed - 25) .. " more" end
		end
		L[#L + 1] = ""
	end
	if #rep.noise > 0 then
		L[#L + 1] = "==== NOISE ONLY (runtime values/positions/players changed - old file kept)"
		for _, f in ipairs(rep.noise) do L[#L + 1] = "  ~ " .. f end
		L[#L + 1] = ""
	end
	if #rep.missing > 0 then
		L[#L + 1] = "==== NOT FOUND THIS TIME (removed from the game, renamed, or not loaded) - old files kept"
		for _, f in ipairs(rep.missing) do L[#L + 1] = "  ? " .. f end
	end
	return table.concat(L, "\n")
end

function Exporter.RunJobs(jobs, label, force)
	if not Caps.canWrite then notify("Executor has no writefile/makefolder — export unavailable"); return end
	if Exporter.running then notify("Export already running"); return end
	if State.scanning then notify("Wait for the scan to finish"); return end
	Exporter.running, Exporter.cancel, Exporter.ok, Exporter.fail, Exporter.progress = true, false, 0, 0, 0
	Exporter.skipped = 0
	Exporter.t0, Exporter.label = os.clock(), label
	State.exporting = true
	task.spawn(function()
		local rep = { new = {}, changed = {}, noise = {}, missing = {}, unchanged = 0, interestingFiles = 0,
			shared = 0, variantN = 0, takeover = 0, uniqueHere = 0, nPlaces = 1, stamp = os.date("%Y-%m-%d_%H%M%S") }
		local inc
		local okRun, runErr = pcall(function()
			Exporter.status = "Resolving main place..."
			local base = gameDir() -- folder of the game's MAIN place (resolves the universe's root place)
			inc = Settings.IncrementalExport and not force
			local pid, tag = tostring(game.PlaceId), Universe.tag()
			local man = Manifest.load(base)
			Manifest.touchPlace(man)
			Manifest.writeGameInfo(base)
			local touched, dirs = {}, {}
			for i, job in ipairs(jobs) do
				if Exporter.cancel then break end
				local guardKey = job.guard or job.path
				if Guard.skipJobs[guardKey] then
					Exporter.fail += 1
					logError("Export " .. job.path, "skipped: crashed the game on a previous export (Export tab > Reset crash skips)")
					Exporter.progress = i / #jobs
					continue
				end
				Exporter.status = "Building " .. job.path
				Guard.current, Guard.node = guardKey, nil
				Guard.save()
				task.wait()
				local okB, content = pcall(job.build)
				if okB then
					content = tostring(content)
					local jobRel = job.path
					local canon = "Dump/" .. jobRel
					local rel, variantOf, sharedHit
					if Settings.DedupePlaces and isSharedPath(jobRel) then
						rel = canon
						local rec0 = man.files[canon]
						if rec0 and rec0.owner and rec0.owner ~= pid then
							-- another place already stored this file: identical -> keep one copy; different -> variant
							local oldC = fileExists(base .. "/" .. canon) and FS.read(base .. "/" .. canon) or nil
							if not oldC then
								rec0.owner, rec0.places = pid, {} -- file vanished from disk: this place takes it over
							elseif sameContent(oldC, content, man.knownPlayers) then
								sharedHit = rec0
							elseif Universe.isMain then
								-- the MAIN place's version is the canonical one: move the secondary's version to a variant
								local vrel = "Dump/_Variants/" .. placeTagOf(man, rec0.owner) .. "/" .. jobRel
								local okV, errV = FS.write(base .. "/" .. vrel, oldC)
								if okV then
									man.files[vrel] = { first = rec0.first or os.time(), t = os.time(), owner = rec0.owner,
										places = {}, variantOf = canon }
									rec0.owner, rec0.places = pid, {}
									rep.takeover += 1
								else
									logError("Export " .. canon, "could not keep the other place's version (" .. tostring(errV) .. ") - saving this place's version as a variant")
									rel, variantOf = "Dump/_Variants/" .. tag .. "/" .. jobRel, canon
								end
							else
								rel, variantOf = "Dump/_Variants/" .. tag .. "/" .. jobRel, canon
							end
							if variantOf and type(rec0.places) == "table" then rec0.places[pid] = nil end
						end
					else
						rel = "Dump/_Places/" .. tag .. "/" .. jobRel
					end
					if variantOf then rep.variantN += 1 end

					if sharedHit then
						touched[canon] = true
						dirs[canon:match("^(.*)/") or ""] = true
						if type(sharedHit.places) ~= "table" then sharedHit.places = {} end
						sharedHit.places[pid] = true
						rep.shared += 1
						Exporter.skipped += 1
					else
						local full = base .. "/" .. rel
						touched[rel] = true
						dirs[rel:match("^(.*)/") or ""] = true
						local action = "write"
						local tracked = inc and not VOLATILE_FILES[jobRel]
						local rec = man.files[rel]
						local old = (tracked and rec and fileExists(full)) and FS.read(full) or nil
						if tracked then
							if not rec or not old then
								rep.new[#rep.new + 1] = rel
							elseif old == content then
								action = "skip"; rep.unchanged += 1
							else
								Exporter.status = "Comparing " .. rel
								local dataFile = (jobRel:find("^Modules/") or jobRel:find("^ReplicatedStorage/")) ~= nil
								local okD, d = pcall(Diff.compare, old, content, man.knownPlayers, dataFile)
								if okD and #d.added == 0 and #d.removed == 0 then
									action = "skip"; rep.noise[#rep.noise + 1] = rel
								else
									if not okD then d = { added = { "(diff failed: " .. tostring(d) .. ")" }, removed = {}, interesting = 0 } end
									-- keep the previous version; if that copy fails, don't overwrite (never lose the old file)
									local okH, errH = FS.write(base .. "/_history/" .. rep.stamp .. "/" .. rel, old)
									if okH then
										rep.changed[#rep.changed + 1] = { path = rel, d = d }
										if d.interesting > 0 then rep.interestingFiles += 1 end
									else
										action = "keep"
										Exporter.fail += 1
										logError("Export " .. rel, "changed, but backing up the old version failed (" .. tostring(errH) .. ") - old file kept")
									end
								end
							end
						end
						if action == "write" then
							Exporter.status = "Writing " .. rel
							local okW, err = FS.write(full, content)
							if okW then
								Exporter.ok += 1
								local r = ensureRec(man, rel, pid, variantOf)
								r.t = os.time()
							else
								Exporter.fail += 1; logError("Export " .. rel, err)
							end
						elseif action == "skip" then
							Exporter.skipped += 1
							ensureRec(man, rel, pid, variantOf)
						end
					end
					Guard.fineJobs[guardKey] = nil -- finished fine: no need for per-instance guarding next time
				else
					Exporter.fail += 1
					logError("Export build " .. job.path, content)
				end
				Exporter.progress = i / #jobs
				if i % 25 == 0 then Manifest.save() end
				task.wait()
			end
			if inc and not Exporter.cancel then
				for rel, f in pairs(man.files) do
					if not touched[rel] and dirs[rel:match("^(.*)/") or ""] and not VOLATILE_FILES[jobPathOf(rel)]
						and (f.owner == pid or placesOf(f)[pid]) then
						rep.missing[#rep.missing + 1] = rel
					end
				end
				table.sort(rep.new); table.sort(rep.noise); table.sort(rep.missing)
				local report = buildChangesReport(rep, label)
				FS.write(base .. "/_Changes.txt", report)
				if #rep.new + #rep.changed > 0 then FS.write(base .. "/_history/" .. rep.stamp .. "/_Changes.txt", report) end
			end
			man.exports = (tonumber(man.exports) or 0) + 1
			man.lastExport = os.time()
			local pr = man.places[pid]
			if pr then pr.exports, pr.lastExport = (tonumber(pr.exports) or 0) + 1, os.time() end
			rep.nPlaces = countKeys(man.places)
			rep.uniqueHere = Manifest.uniqueCount(man, pid)
			Manifest.save()
			Manifest.writeReports(base)
		end)
		-- always release the exporter and the crash guard, even after a Lua error
		if not okRun then logError("Exporter", runErr) end
		Guard.current, Guard.node = nil, nil
		pcall(Guard.save)
		Exporter.running = false
		State.exporting = false
		local summary = (inc and okRun) and string.format(" new %d, changed %d (★%d), noise %d, unchanged %d -> see _Changes.txt",
			#rep.new, #rep.changed, rep.interestingFiles, #rep.noise, rep.unchanged) or ""
		if okRun and rep.nPlaces > 1 then
			summary ..= string.format(" | multi-place: only in this place %d, shared %d, variants %d -> _Origins.txt",
				rep.uniqueHere, rep.shared, rep.variantN)
		end
		local result = (not okRun and "Failed" or (Exporter.cancel and "Cancelled" or "Done"))
		local dur = State.finish("Export (" .. (label or "") .. ")", Exporter.t0,
			string.format("%s - written %d, skipped %d, errors %d", result, Exporter.ok, Exporter.skipped or 0, Exporter.fail))
		Exporter.status = result .. " in " .. dur .. " (" .. (label or "") .. ")" .. summary
		notify(Exporter.status)
		if okRun and not Exporter.cancel and Settings.SaveInstanceOnExport and (label == "all" or label == "selected") then
			SaveInst.Run(false)
		end
	end)
end

end
function Exporter.Run(mode)
	if State.scanning then notify("Wait for the scan to finish"); return end
	if #State.all == 0 then notify("Run a scan first"); return end
	Exporter.RunJobs(buildJobs(mode), mode)
end

------------------------------------------------------------------------
-- 7c. SaveInstance: one .rbxl per place, all in <game folder>/SaveInstance/
-- Names: MAIN_<PlaceName>_<PlaceId>.rbxl / SECONDARY_<PlaceName>_<PlaceId>.rbxl
-- Run it inside each place of the game (main + Game-0, Game-1...) to collect all of them.
------------------------------------------------------------------------
do
local function isFile(p)
	if not Caps.isfile then return false end
	local ok, r = pcall(Caps.isfile, p)
	return ok and r == true
end

-- .rbxl/.rbxlx files sitting in the executor workspace root (to find where an executor really saved).
-- Value = file size for files of THIS place (name has the PlaceId), -1 for the rest: executors like
-- Potassium (USSI) ignore FileName and overwrite "place <PlaceId> <Name>.rbxl" in the root, so a
-- name that already existed only counts as the new save when its size changed.
local function rootRbxl()
	local set = {}
	if not Caps.listfiles then return set end
	local pid = tostring(game.PlaceId)
	for _, dir in ipairs({ "", "." }) do
		local ok, list = pcall(Caps.listfiles, dir)
		if ok and type(list) == "table" then
			for _, p in ipairs(list) do
				if type(p) == "string" and p:lower():find("%.rbxlx?$") then
					local size = -1
					if Caps.readfile and p:find(pid, 1, true) then
						local okR, data = pcall(Caps.readfile, p)
						size = (okR and type(data) == "string") and #data or -1
					end
					set[p] = size
				end
			end
			break
		end
	end
	return set
end

-- returns path, savedElsewhere, size
local function findSaved(target, before)
	for _, ext in ipairs({ ".rbxl", ".rbxlx" }) do
		if isFile(target .. ext) then
			local size = 0
			if Caps.readfile then
				local okR, data = pcall(Caps.readfile, target .. ext)
				size = (okR and type(data) == "string") and #data or 0
			end
			return target .. ext, false, size
		end
	end
	for p, size in pairs(rootRbxl()) do
		local old = before[p]
		if old == nil or (size ~= -1 and size ~= old) then return p, true, size end -- new or rewritten file
	end
	return nil
end

local function moveInto(src, dst)
	if not (Caps.readfile and Caps.writefile) then return false end
	local ok, data = pcall(Caps.readfile, src)
	if not ok or type(data) ~= "string" or #data == 0 then return false end
	if not FS.write(dst, data) then return false end
	if Caps.delfile then pcall(Caps.delfile, src) end
	return true
end

-- UniversalSynSaveInstance from GitHub (same as the reference loader). It honors FilePath (folders included),
-- saves synchronously and returns the written path. Loaded once and cached; the executor's native
-- saveinstance() is only a fallback when the download/loadstring fails.
SaveInst.USSI_URL = "https://raw.githubusercontent.com/itssebqq-dev/UniversalSynSaveInstance/refs/heads/main/saveinstance.luau"
function SaveInst.loadUSSI()
	if SaveInst.ussi then return SaveInst.ussi end
	if type(loadstring) ~= "function" then return nil, "loadstring not supported" end
	local okG, src = pcall(function() return game:HttpGet(SaveInst.USSI_URL, true) end)
	if not okG or type(src) ~= "string" or #src < 1000 then return nil, "download failed: " .. tostring(src):sub(1, 120) end
	local chunk, cErr = loadstring(src, "saveinstance")
	if not chunk then return nil, "loadstring failed: " .. tostring(cErr) end
	local okR, fn = pcall(chunk)
	if not okR or type(fn) ~= "function" then return nil, "USSI did not return a function: " .. tostring(fn) end
	SaveInst.ussi = fn
	return fn
end

function SaveInst.Run(force)
	if not Caps.saveinstance and type(loadstring) ~= "function" then notify("No saveinstance() and no loadstring - SaveInstance unavailable"); return end
	if not Caps.canWrite then notify("Executor has no writefile/makefolder - cannot SaveInstance here"); return end
	if SaveInst.running then notify("SaveInstance already running"); return end
	SaveInst.running, SaveInst.status = true, "Starting..."
	SaveInst.t0 = os.clock()
	task.spawn(function()
		local base, p
		local ok, err = pcall(function()
			base = gameDir()
			local man = Manifest.load(base)
			p = Manifest.touchPlace(man)
			Manifest.writeGameInfo(base)
			local stem = (Universe.isMain and "MAIN" or "SECONDARY") .. "_" .. sanitize(Universe.thisName, 60) .. "_" .. tostring(game.PlaceId)
			local target = base .. "/SaveInstance/" .. stem -- executors add the .rbxl/.rbxlx extension themselves
			local s = p.save
			if not force and type(s) == "table" and s.status == "ok" and s.file and isFile(s.file) then
				SaveInst.status = "Already saved"
				notify("SaveInstance of this place already exists (" .. tostring(s.file) .. ") - use the button to redo it")
				return
			end
			FS.ensureDir(base .. "/SaveInstance")
			p.save = { status = "running", file = target, t = os.time() }
			Manifest.save()
			Manifest.writeReports(base) -- if the game crashes now, _Places.txt shows it was interrupted
			SaveInst.status = "Saving the place (USSI shows its own counter at the top of the screen; the game may freeze)..."
			notify("SaveInstance started for " .. Universe.thisName .. " (" .. Universe.role() .. ")")

			local before = rootRbxl()
			local opts = {
				FileName = target, FilePath = target, Decompile = Settings.SaveInstanceDecompile,
				DecompileTimeout = 10, RemovePlayerCharacters = true, ShowStatus = true, ReadMe = false,
			}
			local attempts = {}
			local ussi, uErr = SaveInst.loadUSSI()
			if ussi then
				attempts[#attempts + 1] = { "USSI (GitHub)", function() return ussi(opts) end }
			else
				logError("SaveInstance (USSI load)", tostring(uErr))
			end
			if Caps.saveinstance then
				attempts[#attempts + 1] = { "native options", function() return Caps.saveinstance(opts) end }
				attempts[#attempts + 1] = { "native no options", function() return Caps.saveinstance() end }
			end
			local used, lastErr, ret
			for _, a in ipairs(attempts) do
				local okA, eA = pcall(a[2])
				if okA then used, ret = a[1], eA; break end
				lastErr = tostring(eA)
				logError("SaveInstance (" .. a[1] .. ")", lastErr)
			end
			if not used then error("saveinstance() failed: " .. tostring(lastErr)) end
			if type(ret) == "string" and ret ~= "" and isFile(ret) then
				before[ret] = nil -- USSI returns the exact path it wrote; let findSaved accept it
			end

			-- Some executors (Potassium) return from saveinstance() right away and keep saving in the
			-- background, writing the file in chunks: poll until the file shows up and its size stops changing.
			local found, elsewhere, size
			local lastSize, stable = -1, 0
			local deadline = os.clock() + 900
			repeat
				found, elsewhere, size = findSaved(target, before)
				if found and size and size > 0 then
					if size == lastSize then stable = stable + 1 else stable = 0 end
					lastSize = size
					SaveInst.status = "File found, waiting for it to finish (" .. math.floor(size / 1024) .. " KB)..."
				else
					SaveInst.status = "Waiting for saveinstance() to write the file... (" .. math.floor(deadline - os.clock()) .. "s left)"
				end
				if stable >= 2 or (found and not Caps.readfile) then break end
				task.wait(3)
			until os.clock() > deadline
			if not found then
				p.save = { status = "done, but the file was not found (check the executor workspace)", via = used, t = os.time() }
				notify("SaveInstance finished, but I could not find the file - check the executor workspace folder")
			else
				local final = found
				if elsewhere then
					local ext = found:lower():match("(%.rbxlx?)$") or ".rbxl"
					if moveInto(found, target .. ext) then final = target .. ext end
				end
				p.save = { status = "ok", file = final, via = used, t = os.time() }
				notify("SaveInstance saved in " .. State.fmtDur(os.clock() - SaveInst.t0) .. ": " .. final)
			end
			SaveInst.status = (p and type(p.save) == "table" and p.save.status == "ok") and "Done" or (SaveInst.status == "Already saved" and "Already saved" or "File not found")
		end)
		if not ok then
			logError("SaveInstance", err)
			SaveInst.status = "Failed"
			if p then p.save = { status = "failed: " .. tostring(err), t = os.time() } end
			notify("SaveInstance failed: " .. tostring(err))
		end
		pcall(function()
			Manifest.save()
			if base then Manifest.writeReports(base) end
		end)
		State.finish("SaveInstance", SaveInst.t0, SaveInst.status)
		SaveInst.running = false
	end)
end
end

------------------------------------------------------------------------
-- 8. UI
------------------------------------------------------------------------
local T = {
	Bg = Color3.fromRGB(17, 17, 23), Side = Color3.fromRGB(23, 23, 31), Panel = Color3.fromRGB(28, 28, 38),
	Item = Color3.fromRGB(37, 37, 50), Hover = Color3.fromRGB(48, 48, 64), Accent = Color3.fromRGB(112, 92, 255),
	Text = Color3.fromRGB(235, 235, 245), Sub = Color3.fromRGB(150, 150, 172), Stroke = Color3.fromRGB(55, 55, 74),
	Good = Color3.fromRGB(80, 200, 120), Bad = Color3.fromRGB(235, 85, 95), Warn = Color3.fromRGB(240, 180, 70),
}
local conns, alive = {}, true
local function track(c) conns[#conns + 1] = c; return c end

local function New(class, props, children)
	local o = Instance.new(class)
	local parent
	for k, v in pairs(props or {}) do
		if k == "Parent" then parent = v else o[k] = v end
	end
	for _, c in ipairs(children or {}) do c.Parent = o end
	if parent then o.Parent = parent end
	return o
end
local function Corner(r) return New("UICorner", { CornerRadius = UDim.new(0, r or 6) }) end
local function Stroke() return New("UIStroke", { Color = T.Stroke, Thickness = 1 }) end
local function esc(s) return (tostring(s):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")) end

local function Label(parent, text, size, pos, props)
	local l = New("TextLabel", {
		Size = size, Position = pos or UDim2.new(), BackgroundTransparency = 1, Text = text,
		TextColor3 = T.Text, Font = Enum.Font.Gotham, TextSize = 13, TextXAlignment = Enum.TextXAlignment.Left,
		TextTruncate = Enum.TextTruncate.AtEnd, Parent = parent,
	})
	for k, v in pairs(props or {}) do l[k] = v end
	return l
end

local function Button(parent, text, size, pos, cb, color)
	local b = New("TextButton", {
		Size = size, Position = pos or UDim2.new(), BackgroundColor3 = color or T.Item, Text = text,
		TextColor3 = T.Text, Font = Enum.Font.GothamMedium, TextSize = 13, AutoButtonColor = false, Parent = parent,
	}, { Corner(6) })
	b.MouseEnter:Connect(function() b.BackgroundColor3 = (color or T.Item):Lerp(Color3.new(1, 1, 1), 0.08) end)
	b.MouseLeave:Connect(function() b.BackgroundColor3 = color or T.Item end)
	b.MouseButton1Click:Connect(function()
		task.spawn(function()
			local ok, err = pcall(cb, b)
			if not ok then logError("UI:" .. text, err); notify("Error: " .. tostring(err)) end
		end)
	end)
	return b
end

local function Input(parent, placeholder, size, pos, onChange)
	local box = New("TextBox", {
		Size = size, Position = pos or UDim2.new(), BackgroundColor3 = T.Item, PlaceholderText = placeholder,
		PlaceholderColor3 = T.Sub, Text = "", TextColor3 = T.Text, Font = Enum.Font.Gotham, TextSize = 13,
		ClearTextOnFocus = false, TextXAlignment = Enum.TextXAlignment.Left, Parent = parent,
	}, { Corner(6), New("UIPadding", { PaddingLeft = UDim.new(0, 8), PaddingRight = UDim.new(0, 8) }) })
	if onChange then
		local token = 0
		box:GetPropertyChangedSignal("Text"):Connect(function()
			token += 1
			local my = token
			task.delay(0.3, function() if my == token and alive then onChange(box.Text) end end)
		end)
	end
	return box
end

local function ProgressBar(parent, size, pos)
	local bg = New("Frame", { Size = size, Position = pos, BackgroundColor3 = T.Item, ClipsDescendants = true, Parent = parent }, { Corner(4) })
	local fill = New("Frame", { Size = UDim2.new(0, 0, 1, 0), BackgroundColor3 = T.Accent, Parent = bg }, { Corner(4) })
	return function(p)
		if p < 0 then -- indeterminate: a segment sliding left to right
			fill.Size = UDim2.new(0.25, 0, 1, 0)
			fill.Position = UDim2.new((os.clock() * 0.5) % 1.25 - 0.25, 0, 0, 0)
		else
			fill.Position = UDim2.new()
			fill.Size = UDim2.new(math.clamp(p, 0, 1), 0, 1, 0)
		end
	end
end

local function TextPanel(parent, size, pos)
	local sf = New("ScrollingFrame", {
		Size = size, Position = pos, BackgroundColor3 = T.Panel, BorderSizePixel = 0, ScrollBarThickness = 5,
		CanvasSize = UDim2.new(), AutomaticCanvasSize = Enum.AutomaticSize.XY, Parent = parent,
	}, { Corner(6), New("UIPadding", { PaddingLeft = UDim.new(0, 8), PaddingTop = UDim.new(0, 6), PaddingRight = UDim.new(0, 8) }) })
	local lbl = New("TextLabel", {
		Size = UDim2.new(1, -10, 0, 0), AutomaticSize = Enum.AutomaticSize.XY, BackgroundTransparency = 1,
		Text = "", TextColor3 = T.Text, Font = Enum.Font.Code, TextSize = 13, TextWrapped = false,
		TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top, Parent = sf,
	})
	return function(text, keepScroll)
		text = tostring(text or "")
		if #text > 60000 then text = text:sub(1, 60000) .. "\n-- [display truncated; export for full content]" end
		lbl.Text = text
		if not keepScroll then sf.CanvasPosition = Vector2.zero end
	end
end

-- Virtualized list: only visible rows exist as instances
local function VirtualList(parent, size, pos, rowH, renderRow, onClick)
	local sf = New("ScrollingFrame", {
		Size = size, Position = pos, BackgroundColor3 = T.Panel, BorderSizePixel = 0, ScrollBarThickness = 5,
		CanvasSize = UDim2.new(), ScrollingDirection = Enum.ScrollingDirection.Y, Parent = parent,
	}, { Corner(6) })
	local pool, items, self = {}, {}, { frame = sf }
	local function ensure(n)
		while #pool < n do
			local e = {}
			e.btn = New("TextButton", {
				Size = UDim2.new(1, -8, 0, rowH), BackgroundColor3 = T.Hover, BackgroundTransparency = 1,
				AutoButtonColor = false, Text = "", Visible = false, Parent = sf,
			}, { Corner(4) })
			e.lbl = Label(e.btn, "", UDim2.new(1, -10, 1, 0), UDim2.new(0, 6, 0, 0), { RichText = true })
			e.btn.MouseButton1Click:Connect(function()
				local it = e.idx and items[e.idx]
				if it then
					local ok, err = pcall(onClick, it)
					if not ok then logError("List click", err) end
				end
			end)
			pool[#pool + 1] = e
		end
	end
	function self.render()
		local visible = math.ceil(sf.AbsoluteSize.Y / rowH) + 2
		ensure(visible)
		local first = math.floor(sf.CanvasPosition.Y / rowH) + 1
		for i, e in ipairs(pool) do
			local idx = first + i - 1
			local it = items[idx]
			if it and i <= visible then
				e.idx = idx
				e.btn.Position = UDim2.new(0, 2, 0, (idx - 1) * rowH)
				e.btn.Visible = true
				renderRow(e, it)
			else
				e.idx = nil
				e.btn.Visible = false
			end
		end
	end
	function self.set(list)
		items = list
		sf.CanvasSize = UDim2.new(0, 0, 0, #list * rowH)
		self.render()
	end
	function self.count() return #items end
	sf:GetPropertyChangedSignal("CanvasPosition"):Connect(self.render)
	sf:GetPropertyChangedSignal("AbsoluteSize"):Connect(self.render)
	return self
end

-- Tree view with search / class / custom filters (flat result mode when filtering)
local function TreeView(parent, size, pos, getRoots, onSelect)
	local tv = { search = "", class = "", filterFn = nil, selected = nil }
	local list
	local function renderRow(e, row)
		local n = row.node
		e.btn.BackgroundTransparency = (tv.selected == n) and 0 or 1
		if row.flat then
			e.lbl.Text = esc(n.name) .. "  <font color='#8a8aa8'>" .. esc(n.class) ..
				"</font>  <font color='#5f5f78'>" .. esc(n.path) .. "</font>"
		else
			local arrow = #n.children > 0 and (n.expanded and "▾ " or "▸ ") or "   "
			e.lbl.Text = string.rep("    ", n.depth - row.base) .. arrow .. esc(n.name) ..
				"  <font color='#8a8aa8'>" .. esc(n.class) .. "</font>" ..
				(n.npcTag and ("  <font color='#f0b446'>[" .. n.npcTag .. "]</font>") or "")
		end
	end
	local function click(row)
		local n = row.node
		if not row.flat and #n.children > 0 then n.expanded = not n.expanded end
		tv.selected = n
		tv.refresh()
		onSelect(n)
	end
	list = VirtualList(parent, size, pos, 20, renderRow, click)
	function tv.refresh()
		local rows, roots = {}, getRoots()
		local q, c = tv.search:lower(), tv.class:lower()
		if q ~= "" or c ~= "" or tv.filterFn then
			for _, root in ipairs(roots) do
				local stack = { root }
				while #stack > 0 and #rows < 20000 do
					local n = table.remove(stack)
					if (q == "" or n.name:lower():find(q, 1, true)) and (c == "" or n.class:lower():find(c, 1, true))
						and (not tv.filterFn or tv.filterFn(n)) then
						rows[#rows + 1] = { node = n, flat = true }
					end
					for i = #n.children, 1, -1 do stack[#stack + 1] = n.children[i] end
				end
			end
		else
			for _, root in ipairs(roots) do
				local stack = { root }
				while #stack > 0 do
					local n = table.remove(stack)
					rows[#rows + 1] = { node = n, base = root.depth }
					if n.expanded then
						for i = #n.children, 1, -1 do stack[#stack + 1] = n.children[i] end
					end
				end
			end
		end
		list.set(rows)
	end
	tv.list = list
	return tv
end

-- Window -------------------------------------------------------------
local gui = New("ScreenGui", {
	Name = HttpService:GenerateGUID(false), ResetOnSpawn = false, ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
	IgnoreGuiInset = true, DisplayOrder = 999,
})
do
	local placed = false
	if Caps.gethui then placed = pcall(function() gui.Parent = Caps.gethui() end) end
	if not placed then
		if syn and type(syn.protect_gui) == "function" then pcall(syn.protect_gui, gui) end
		placed = pcall(function() gui.Parent = CoreGui end)
	end
	if not placed then gui.Parent = LocalPlayer:WaitForChild("PlayerGui") end
end

local main = New("Frame", {
	Size = UDim2.new(0, 760, 0, 480), Position = UDim2.new(0.5, 0, 0.5, 0), AnchorPoint = Vector2.new(0.5, 0.5),
	BackgroundColor3 = T.Bg, Parent = gui,
}, { Corner(10), Stroke() })
local uiScale = New("UIScale", { Parent = main })
local function rescale()
	local cam = Workspace.CurrentCamera
	if not cam then return end
	local vp = cam.ViewportSize
	uiScale.Scale = math.clamp(math.min(vp.X / 800, vp.Y / 520), 0.55, 1)
end
rescale()
if Workspace.CurrentCamera then
	track(Workspace.CurrentCamera:GetPropertyChangedSignal("ViewportSize"):Connect(rescale))
end

local top = New("Frame", { Size = UDim2.new(1, 0, 0, 36), BackgroundColor3 = T.Side, Parent = main }, { Corner(10) })
New("Frame", { Size = UDim2.new(1, 0, 0, 10), Position = UDim2.new(0, 0, 1, -10), BackgroundColor3 = T.Side, BorderSizePixel = 0, Parent = top })
Label(top, "GameDumper  <font color='#8a8aa8'>Instance Dumper & Explorer</font>", UDim2.new(1, -120, 1, 0),
	UDim2.new(0, 14, 0, 0), { RichText = true, Font = Enum.Font.GothamBold, TextSize = 14 })

local destroy -- forward
local minimized = false
local body
Button(top, "–", UDim2.new(0, 28, 0, 24), UDim2.new(1, -66, 0.5, -12), function()
	minimized = not minimized
	body.Visible = not minimized
	main.Size = minimized and UDim2.new(0, 760, 0, 36) or UDim2.new(0, 760, 0, 480)
end)
Button(top, "✕", UDim2.new(0, 28, 0, 24), UDim2.new(1, -34, 0.5, -12), function() destroy() end, T.Bad)

do -- dragging
	local dragging, dragStart, startPos
	top.InputBegan:Connect(function(i)
		if i.UserInputType == Enum.UserInputType.MouseButton1 or i.UserInputType == Enum.UserInputType.Touch then
			dragging, dragStart, startPos = true, i.Position, main.Position
		end
	end)
	-- one shared connection instead of a new i.Changed connection per click (InputObjects are reused)
	track(UserInputService.InputEnded:Connect(function(i)
		if i.UserInputType == Enum.UserInputType.MouseButton1 or i.UserInputType == Enum.UserInputType.Touch then
			dragging = false
		end
	end))
	track(UserInputService.InputChanged:Connect(function(i)
		if dragging and (i.UserInputType == Enum.UserInputType.MouseMovement or i.UserInputType == Enum.UserInputType.Touch) then
			local d = (i.Position - dragStart) / uiScale.Scale
			main.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
		end
	end))
end

body = New("Frame", { Size = UDim2.new(1, 0, 1, -36), Position = UDim2.new(0, 0, 0, 36), BackgroundTransparency = 1, Parent = main })
local side = New("Frame", { Size = UDim2.new(0, 132, 1, -10), Position = UDim2.new(0, 6, 0, 4), BackgroundColor3 = T.Side, Parent = body },
	{ Corner(8), New("UIListLayout", { Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder }),
		New("UIPadding", { PaddingTop = UDim.new(0, 6), PaddingLeft = UDim.new(0, 6), PaddingRight = UDim.new(0, 6) }) })
local content = New("Frame", { Size = UDim2.new(1, -152, 1, -34), Position = UDim2.new(0, 144, 0, 4), BackgroundTransparency = 1, Parent = body })
local statusBar = Label(body, "Ready.  RightControl toggles the UI.", UDim2.new(1, -152, 0, 22), UDim2.new(0, 144, 1, -26),
	{ TextColor3 = T.Sub, TextSize = 12 })

local notifyToken = 0
notify = function(msg)
	notifyToken += 1
	local my = notifyToken
	statusBar.Text = tostring(msg)
	statusBar.TextColor3 = T.Text
	task.delay(5, function()
		if my == notifyToken and alive then statusBar.TextColor3 = T.Sub end
	end)
end

local tabs, pages, onShow = {}, {}, {}
local currentTab
local function selectTab(name)
	currentTab = name
	for n, p in pairs(pages) do p.Visible = (n == name) end
	for n, b in pairs(tabs) do
		b.BackgroundColor3 = (n == name) and T.Accent or T.Side
		b.TextColor3 = (n == name) and T.Text or T.Sub
	end
	if onShow[name] then pcall(onShow[name]) end
end
local function Tab(name, order)
	local b = New("TextButton", {
		Size = UDim2.new(1, 0, 0, 32), BackgroundColor3 = T.Side, Text = "  " .. name, TextColor3 = T.Sub,
		Font = Enum.Font.GothamMedium, TextSize = 13, TextXAlignment = Enum.TextXAlignment.Left,
		AutoButtonColor = false, LayoutOrder = order, Parent = side,
	}, { Corner(6) })
	b.MouseButton1Click:Connect(function() selectTab(name) end)
	tabs[name] = b
	local p = New("Frame", { Size = UDim2.new(1, 0, 1, 0), BackgroundTransparency = 1, Visible = false, Parent = content })
	pages[name] = p
	return p
end

-- Dashboard -------------------------------------------------------------
local dash = Tab("Dashboard", 1)
local statLabels = {}
do
	local grid = New("Frame", { Size = UDim2.new(1, 0, 0, 132), BackgroundTransparency = 1, Parent = dash },
		{ New("UIGridLayout", { CellSize = UDim2.new(0.25, -6, 0, 62), CellPadding = UDim2.new(0, 6, 0, 6) }) })
	for _, def in ipairs({
		{ "instances", "Instances" }, { "modules", "ModuleScripts" }, { "remoteEvents", "RemoteEvents" },
		{ "remoteFunctions", "RemoteFunctions" }, { "npcs", "NPCs (Boss/Enemy)" }, { "models", "Models" },
		{ "interactables", "Prompts / Clicks" }, { "errors", "Errors" },
	}) do
		local card = New("Frame", { BackgroundColor3 = T.Panel, Parent = grid }, { Corner(8) })
		Label(card, def[2], UDim2.new(1, -16, 0, 20), UDim2.new(0, 10, 0, 6), { TextColor3 = T.Sub, TextSize = 12 })
		statLabels[def[1]] = Label(card, "0", UDim2.new(1, -16, 0, 28), UDim2.new(0, 10, 0, 26),
			{ Font = Enum.Font.GothamBold, TextSize = 20 })
	end
end
local dashStatus = Label(dash, "Status: Idle", UDim2.new(1, 0, 0, 20), UDim2.new(0, 0, 0, 140))
local setDashProgress = ProgressBar(dash, UDim2.new(1, 0, 0, 8), UDim2.new(0, 0, 0, 164))
Button(dash, "▶  Start Scan", UDim2.new(0.25, -4, 0, 30), UDim2.new(0, 0, 0, 180), function() Scanner.Start() end, T.Accent)
Button(dash, "■  Cancel", UDim2.new(0.25, -4, 0, 30), UDim2.new(0.25, 0, 0, 180), function()
	Scanner.Cancel(); Exporter.cancel = true
end)
Button(dash, "Clear Errors", UDim2.new(0.25, -4, 0, 30), UDim2.new(0.5, 0, 0, 180), function()
	table.clear(State.errors); notify("Errors cleared")
end)
Button(dash, "Quick Export All", UDim2.new(0.25, -4, 0, 30), UDim2.new(0.75, 0, 0, 180), function() Exporter.Run("all") end)
do
	local capsTxt = {}
	for _, k in ipairs({ "writefile", "makefolder", "readfile", "decompile", "getconnections", "getconstants", "getupvalues", "getsenv", "gethiddenproperty", "hookmetamethod", "setclipboard" }) do
		capsTxt[#capsTxt + 1] = string.format("<font color='%s'>%s</font>", Caps[k] and "#50c878" or "#eb555f", k)
	end
	Label(dash, "Executor: " .. table.concat(capsTxt, "  "), UDim2.new(1, 0, 0, 18), UDim2.new(0, 0, 0, 216),
		{ RichText = true, TextSize = 12 })
end
local setErrorPanel = TextPanel(dash, UDim2.new(1, 0, 1, -242), UDim2.new(0, 0, 0, 240))

-- Generic tree page builder --------------------------------------------
local function buildTreePage(page, getRoots, yOff, extra)
	local tv, setProps
	Input(page, "Search name...", UDim2.new(0.38, -4, 0, 28), UDim2.new(0, 0, 0, yOff), function(t) tv.search = t; tv.refresh() end)
	Input(page, "ClassName filter", UDim2.new(0.26, -4, 0, 28), UDim2.new(0.38, 0, 0, yOff), function(t) tv.class = t; tv.refresh() end)
	Button(page, "Refresh", UDim2.new(0.14, -4, 0, 28), UDim2.new(0.64, 0, 0, yOff), function() tv.refresh() end)
	tv = TreeView(page, UDim2.new(0.58, -4, 1, -(yOff + 36)), UDim2.new(0, 0, 0, yOff + 36), getRoots,
		function(n) setProps(describe(n)) end)
	setProps = TextPanel(page, UDim2.new(0.42, -4, 1, -(yOff + 36)), UDim2.new(0.58, 4, 0, yOff + 36))
	setProps("Select an instance to inspect it.")
	if extra then extra(page, tv, UDim2.new(0.22, 0, 0, 28), UDim2.new(0.78, 0, 0, yOff)) end
	return tv
end

-- Explorer --------------------------------------------------------------
local explorerPage = Tab("Explorer", 2)
local explorerTV = buildTreePage(explorerPage, function() return State.rootOrder end, 0, function(p, tv, size, pos)
	Button(p, "Copy Path", size, pos, function()
		if not tv.selected then notify("Nothing selected"); return end
		if not Caps.setclipboard then notify("setclipboard not supported"); return end
		Caps.setclipboard(fullName(tv.selected.inst)); notify("Path copied")
	end)
end)

-- Modules ---------------------------------------------------------------
local refreshModules -- used by refreshAllViews / live loop
do
local modulesPage = Tab("Modules", 3)
local modList, modSelected, setModDetail
local modSearch = ""
refreshModules = function()
	local rows, q = {}, modSearch:lower()
	for _, m in ipairs(State.modules) do
		if q == "" or m.path:lower():find(q, 1, true) then rows[#rows + 1] = m end
	end
	modList.set(rows)
end
local function showModule(m)
	if not m then setModDetail(""); return end
	local head = "Path: " .. m.path .. "\nStatus: " ..
		(not m.required and "not required" or (m.moduleOk and ("OK (" .. tostring(m.moduleType) .. ")") or ("FAILED: " .. tostring(m.moduleError))))
	setModDetail(head .. "\n\n" .. (m.moduleDump or ""))
end
Input(modulesPage, "Search modules (name/path)...", UDim2.new(0.45, -4, 0, 28), UDim2.new(0, 0, 0, 0), function(t)
	modSearch = t; refreshModules()
end)
modList = VirtualList(modulesPage, UDim2.new(0.45, -4, 1, -36), UDim2.new(0, 0, 0, 36), 20, function(e, m)
	e.btn.BackgroundTransparency = (modSelected == m) and 0 or 1
	local col = not m.required and "#8a8aa8" or (m.moduleOk and "#50c878" or "#eb555f")
	e.lbl.Text = string.format("<font color='%s'>●</font> %s  <font color='#5f5f78'>%s</font>", col, esc(m.name), esc(m.path))
end, function(m)
	modSelected = m
	modList.render()
	showModule(m)
end)
Button(modulesPage, "Require", UDim2.new(0.18, -4, 0, 28), UDim2.new(0.45, 4, 0, 0), function()
	if not modSelected then notify("Select a module"); return end
	notify("Requiring " .. modSelected.name .. "...")
	Scanner.RequireModule(modSelected)
	showModule(modSelected); modList.render()
	notify(modSelected.moduleOk and "Require OK" or ("Require failed: " .. tostring(modSelected.moduleError)))
end, T.Accent)
Button(modulesPage, "Export Selected", UDim2.new(0.2, -4, 0, 28), UDim2.new(0.63, 4, 0, 0), function()
	if not modSelected then notify("Select a module"); return end
	local m = modSelected
	Exporter.RunJobs({ { path = moduleFile(m), build = function() return buildModuleText(m) end } }, "module", true)
end)
Button(modulesPage, "Copy Path", UDim2.new(0.17, -4, 0, 28), UDim2.new(0.83, 4, 0, 0), function()
	if not modSelected then notify("Select a module"); return end
	if not Caps.setclipboard then notify("setclipboard not supported"); return end
	Caps.setclipboard(fullName(modSelected.inst)); notify("Path copied")
end)
setModDetail = TextPanel(modulesPage, UDim2.new(0.55, -4, 1, -36), UDim2.new(0.45, 4, 0, 36))
onShow.Modules = refreshModules
end

-- Remotes (call logger) -------------------------------------------------
local refreshRl, paintRl -- used by the live update loop
do
local remotesPage = Tab("Remotes", 4)
local rlList, rlSelected, setRlDetail, rlInfo, bOut, bIn
local rlShowLog = false
local rlSearch = ""
local RL_ALL = { all = true }
local function rlRows()
	local recs, q = {}, rlSearch:lower()
	for _, r in ipairs(RLog.order) do
		if q == "" or r.path:lower():find(q, 1, true) then recs[#recs + 1] = r end
	end
	table.sort(recs, function(a, b) return a.lastT > b.lastT end)
	table.insert(recs, 1, RL_ALL)
	return recs
end
local function showRl(keep)
	if rlShowLog then setRlDetail(IState.describe(), keep); return end
	if not rlSelected then
		setRlDetail("Turn on 'Log OUT' (FireServer/InvokeServer) and/or 'Log IN' (OnClientEvent, needs a scan),\nthen play the game. Select a remote to see its calls as ready-to-use code.", keep)
		return
	end
	local L = {}
	if rlSelected.all then
		for i = #RLog.entries, math.max(1, #RLog.entries - 49), -1 do L[#L + 1] = RLog.entries[i].code; L[#L + 1] = "" end
		if #L == 0 then L[1] = "No calls logged yet." end
	else
		local r = rlSelected
		L[1] = string.format("[%s] %s\nOUT=%d  IN=%d%s\n", r.class, r.path, r.out, r.inc, RLog.ignored[r.inst] and "  (IGNORED)" or "")
		for i = #r.calls, 1, -1 do L[#L + 1] = r.calls[i].code; L[#L + 1] = "" end
	end
	setRlDetail(table.concat(L, "\n"), keep)
end
paintRl = function()
	bOut.Text = "Log OUT: " .. (RLog.out and "ON" or "OFF")
	bIn.Text = "Log IN: " .. (RLog.inc and "ON" or "OFF")
	rlInfo.Text = string.format("Hook: %s   |   logged: %d   remotes: %d   dropped: %d",
		RLog.hookStatus, RLog.total, #RLog.order, RLog.dropped)
end
refreshRl = function(keep)
	rlList.set(rlRows())
	showRl(keep)
	paintRl()
end
local W6 = UDim2.new(1 / 6, -4, 0, 28)
bOut = Button(remotesPage, "Log OUT", W6, UDim2.new(0, 0, 0, 0), function()
	Settings.LogRemotes = not Settings.LogRemotes
	RLog.apply(); saveSettings(); paintRl()
	if Settings.LogRemotes and not RLog.out then notify("Remote hook: " .. RLog.hookStatus) end
	if rlShowLog then showRl() end
end)
bIn = Button(remotesPage, "Log IN", W6, UDim2.new(1 / 6, 0, 0, 0), function()
	Settings.LogIncoming = not Settings.LogIncoming
	RLog.apply(); saveSettings(); paintRl()
	if RLog.inc and #State.remotes == 0 then notify("Run a scan first so the RemoteEvents can be found") end
end)
Button(remotesPage, "Clear", W6, UDim2.new(2 / 6, 0, 0, 0), function()
	RLog.clear(); rlSelected = nil; refreshRl(); notify("Remote log cleared")
end)
Button(remotesPage, "Ignore", W6, UDim2.new(3 / 6, 0, 0, 0), function()
	if not rlSelected or rlSelected.all then notify("Select a remote"); return end
	local inst = rlSelected.inst
	RLog.ignored[inst] = not RLog.ignored[inst] or nil
	notify((RLog.ignored[inst] and "Ignoring " or "Logging again ") .. rlSelected.name)
	refreshRl(true)
end)
Button(remotesPage, "Copy Code", W6, UDim2.new(4 / 6, 0, 0, 0), function()
	if not Caps.setclipboard then notify("setclipboard not supported"); return end
	local e
	if rlSelected and not rlSelected.all then e = rlSelected.calls[#rlSelected.calls] else e = RLog.entries[#RLog.entries] end
	if not e then notify("Nothing logged"); return end
	Caps.setclipboard(e.code); notify("Last call code copied")
end)
Button(remotesPage, "Export Log", W6, UDim2.new(5 / 6, 0, 0, 0), function()
	if RLog.total == 0 then notify("Nothing logged"); return end
	Exporter.RunJobs({ { path = "Remotes/CallLog.txt", build = buildRemoteLog } }, "remote log", true)
end, T.Accent)
Input(remotesPage, "Filter remotes (name/path)...", UDim2.new(0.4, -4, 0, 28), UDim2.new(0, 0, 0, 34), function(t)
	rlSearch = t; rlList.set(rlRows())
end)
local METHOD_CYCLE = { "auto", "namecall", "hookfunction", "metatable" }
local bMethod
bMethod = Button(remotesPage, "Method: " .. Settings.InterceptMethod, UDim2.new(0.2, -4, 0, 28), UDim2.new(0.4, 0, 0, 34), function()
	local idx = table.find(METHOD_CYCLE, Settings.InterceptMethod) or 1
	Settings.InterceptMethod = METHOD_CYCLE[idx % #METHOD_CYCLE + 1]
	bMethod.Text = "Method: " .. Settings.InterceptMethod
	saveSettings()
	if RLog.out then Intercept.stop("method changed to " .. Settings.InterceptMethod); RLog.out = false end
	if Settings.LogRemotes then RLog.apply() end
	paintRl()
	notify("Interception method: " .. Settings.InterceptMethod .. (RLog.out and (" -> " .. RLog.hookStatus) or ""))
end)
Button(remotesPage, "Intercept Log", UDim2.new(0.2, -4, 0, 28), UDim2.new(0.6, 0, 0, 34), function()
	rlSelected, rlShowLog = nil, true
	rlList.render()
	showRl()
end)
Button(remotesPage, "Reset Bans", UDim2.new(0.2, -4, 0, 28), UDim2.new(0.8, 0, 0, 34), function()
	IState.resetPlace(placeKey())
	if Settings.LogRemotes and not RLog.out then RLog.apply() end
	paintRl(); if rlShowLog then showRl() end
	notify("Interception bans for this place cleared")
end)
rlInfo = Label(remotesPage, "", UDim2.new(1, 0, 0, 20), UDim2.new(0, 0, 0, 66), { TextColor3 = T.Sub, TextSize = 12 })
rlList = VirtualList(remotesPage, UDim2.new(0.45, -4, 1, -90), UDim2.new(0, 0, 0, 90), 20, function(e, r)
	e.btn.BackgroundTransparency = (rlSelected == r) and 0 or 1
	if r.all then
		e.lbl.Text = "<font color='#705cff'>★</font> All calls (latest 50)  <font color='#5f5f78'>" .. RLog.total .. "</font>"
	else
		local col = RLog.ignored[r.inst] and "#5f5f78" or (r.class == "RemoteFunction" and "#f0b446" or "#50c878")
		e.lbl.Text = string.format("<font color='%s'>●</font> %s  <font color='#8a8aa8'>↑%d ↓%d</font>  <font color='#5f5f78'>%s</font>",
			col, esc(r.name), r.out, r.inc, esc(r.path))
	end
end, function(r)
	rlSelected, rlShowLog = r, false
	rlList.render()
	showRl()
end)
setRlDetail = TextPanel(remotesPage, UDim2.new(0.55, -4, 1, -90), UDim2.new(0.45, 4, 0, 90))
onShow.Remotes = function() refreshRl() end
end

-- Player ----------------------------------------------------------------
local playerTV
do
local playerPage = Tab("Player", 5)
local setPlayerInfo = TextPanel(playerPage, UDim2.new(1, 0, 0, 84), UDim2.new(0, 0, 0, 0))
playerTV = buildTreePage(playerPage, function()
	local r = {}
	local lp = State.byInst[LocalPlayer]
	if lp then lp.expanded = lp.expanded or false; r[#r + 1] = lp end
	if State.roots.Character then r[#r + 1] = State.roots.Character end
	return r
end, 90)
onShow.Player = function()
	local ok, txt = pcall(buildPlayerInfo, true)
	setPlayerInfo(ok and txt or ("Error: " .. tostring(txt)))
	playerTV.refresh()
end

end

-- Workspace -------------------------------------------------------------
local wsTV
do
local wsPage = Tab("Workspace", 6)
local WS_FILTERS = {
	{ "All", nil },
	{ "NPCs", function(n) return n.npcTag ~= nil end },
	{ "Bosses", function(n) return n.npcTag == "Boss" end },
	{ "Enemies", function(n) return n.npcTag == "Enemy" end },
	{ "Models", function(n) return n.class == "Model" end },
	{ "Parts", function(n) return PART_CLASSES[n.class] == true end },
	{ "Tools", function(n) return n.class == "Tool" end },
	{ "Prompts", function(n) return n.class == "ProximityPrompt" or n.class == "ClickDetector" end },
}
wsTV = buildTreePage(wsPage, function() return { State.roots.Workspace } end, 0, function(p, tv, size, pos)
	local idx = 1
	local b
	b = Button(p, "Filter: All", size, pos, function()
		idx = idx % #WS_FILTERS + 1
		b.Text = "Filter: " .. WS_FILTERS[idx][1]
		tv.filterFn = WS_FILTERS[idx][2]
		tv.refresh()
	end)
end)

end

-- Export ----------------------------------------------------------------
local exportPage = Tab("Export", 7)
local setExportProgress, exportStatus, exportCounts, exportPlaceLabel, exportFolderLabel
do
	local y = 0
	if not Caps.canWrite then
		Label(exportPage, "⚠ This executor lacks writefile/makefolder — exporting is disabled.", UDim2.new(1, 0, 0, 22),
			UDim2.new(0, 0, 0, 0), { TextColor3 = T.Bad })
		y = 26
	end
	local defs = {
		{ "Export Everything", "all" }, { "Export Selected Services", "selected" },
		{ "Export Only ModuleScripts", "modules" }, { "Export Only Hierarchy", "hierarchy" },
		{ "Export Player & Character", "player" },
	}
	for i, d in ipairs(defs) do
		Button(exportPage, d[1], UDim2.new(0.5, -6, 0, 32), UDim2.new(0, 0, 0, y + (i - 1) * 38), function() Exporter.Run(d[2]) end,
			i == 1 and T.Accent or nil)
	end
	Label(exportPage, "Selected services:", UDim2.new(0.5, -6, 0, 20), UDim2.new(0.5, 6, 0, y), { TextColor3 = T.Sub })
	local j = 0
	for _, k in ipairs({ "ReplicatedStorage", "Players", "Character", "Workspace" }) do
		j += 1
		local b
		b = Button(exportPage, "", UDim2.new(0.5, -6, 0, 28), UDim2.new(0.5, 6, 0, y + 22 + (j - 1) * 32), function()
			ExportSel[k] = not ExportSel[k]
			b.Text = (ExportSel[k] and "☑  " or "☐  ") .. k
		end)
		b.Text = (ExportSel[k] and "☑  " or "☐  ") .. k
	end
	local py = y + 5 * 38 + 6
	setExportProgress = ProgressBar(exportPage, UDim2.new(1, 0, 0, 8), UDim2.new(0, 0, 0, py))
	exportStatus = Label(exportPage, "Idle", UDim2.new(1, 0, 0, 20), UDim2.new(0, 0, 0, py + 14))
	exportCounts = Label(exportPage, "Success: 0   Errors: 0", UDim2.new(1, 0, 0, 20), UDim2.new(0, 0, 0, py + 36), { RichText = true })
	Button(exportPage, "Cancel Export", UDim2.new(0.3, 0, 0, 28), UDim2.new(0, 0, 0, py + 62), function() Exporter.cancel = true end)
	Button(exportPage, "Reset crash skips", UDim2.new(0.3, 0, 0, 28), UDim2.new(0.32, 0, 0, py + 62), function()
		Exporter.ClearSkips(); notify("Crash skips cleared")
	end)
	local bInc
	bInc = Button(exportPage, "", UDim2.new(0.36, -4, 0, 28), UDim2.new(0.64, 0, 0, py + 62), function()
		Settings.IncrementalExport = not Settings.IncrementalExport
		saveSettings()
		bInc.Text = "Only new/changed: " .. (Settings.IncrementalExport and "ON" or "OFF")
	end)
	bInc.Text = "Only new/changed: " .. (Settings.IncrementalExport and "ON" or "OFF")
	Button(exportPage, "Forget export history", UDim2.new(0.3, 0, 0, 28), UDim2.new(0, 0, 0, py + 96), function()
		if not Caps.canWrite then return end
		Manifest.forget(gameDir()); notify("Export history cleared - next export writes everything")
	end)
	Button(exportPage, "Open last changes", UDim2.new(0.3, 0, 0, 28), UDim2.new(0.32, 0, 0, py + 96), function()
		local txt = Caps.canWrite and FS.read(gameDir() .. "/_Changes.txt")
		if not txt then notify("No _Changes.txt yet"); return end
		if Caps.setclipboard then Caps.setclipboard(txt); notify("_Changes.txt copied to clipboard") else notify("setclipboard not supported") end
	end)
	Button(exportPage, "SaveInstance (this place)", UDim2.new(0.3, 0, 0, 28), UDim2.new(0, 0, 0, py + 130), function()
		SaveInst.Run(true)
	end, T.Accent)
	Button(exportPage, "Copy places + origins", UDim2.new(0.3, 0, 0, 28), UDim2.new(0.32, 0, 0, py + 130), function()
		if not Caps.setclipboard then notify("setclipboard not supported"); return end
		if not Caps.canWrite then notify("Export is unavailable on this executor"); return end
		local man = Manifest.load(gameDir())
		Caps.setclipboard(Manifest.buildPlaces(man) .. "\n\n" .. Manifest.buildOrigins(man))
		notify("Places + file origins copied to the clipboard")
	end)
	exportPlaceLabel = Label(exportPage, "", UDim2.new(1, 0, 0, 20), UDim2.new(0, 0, 0, py + 164), { TextColor3 = T.Text, TextSize = 12 })
	exportFolderLabel = Label(exportPage, "", UDim2.new(1, 0, 0, 20), UDim2.new(0, 0, 0, py + 184), { TextColor3 = T.Sub, TextSize = 12 })
end

-- Settings --------------------------------------------------------------
local settingsPage = Tab("Settings", 8)
do
	local sf = New("ScrollingFrame", {
		Size = UDim2.new(1, 0, 1, 0), BackgroundTransparency = 1, BorderSizePixel = 0, ScrollBarThickness = 5,
		CanvasSize = UDim2.new(), AutomaticCanvasSize = Enum.AutomaticSize.Y, Parent = settingsPage,
	}, { New("UIListLayout", { Padding = UDim.new(0, 6), SortOrder = Enum.SortOrder.LayoutOrder }) })
	local order = 0
	local function row()
		order += 1
		return New("Frame", { Size = UDim2.new(1, -10, 0, 34), BackgroundColor3 = T.Item, LayoutOrder = order, Parent = sf }, { Corner(6) })
	end
	local function toggle(label, key)
		local r = row()
		Label(r, label, UDim2.new(1, -70, 1, 0), UDim2.new(0, 10, 0, 0))
		local sw = New("TextButton", { Size = UDim2.new(0, 44, 0, 22), Position = UDim2.new(1, -54, 0.5, -11), Text = "",
			AutoButtonColor = false, Parent = r }, { Corner(11) })
		local knob = New("Frame", { Size = UDim2.new(0, 18, 0, 18), BackgroundColor3 = Color3.new(1, 1, 1), Parent = sw }, { Corner(9) })
		local function paint()
			sw.BackgroundColor3 = Settings[key] and T.Accent or T.Stroke
			knob.Position = Settings[key] and UDim2.new(1, -20, 0.5, -9) or UDim2.new(0, 2, 0.5, -9)
		end
		sw.MouseButton1Click:Connect(function() Settings[key] = not Settings[key]; paint(); saveSettings() end)
		paint()
	end
	local function number(label, key, min, max)
		local r = row()
		Label(r, label, UDim2.new(1, -110, 1, 0), UDim2.new(0, 10, 0, 0))
		local box = Input(r, tostring(Settings[key]), UDim2.new(0, 80, 0, 24), UDim2.new(1, -90, 0.5, -12))
		box.Text = tostring(Settings[key])
		box.FocusLost:Connect(function()
			local v = tonumber(box.Text)
			if v then
				Settings[key] = math.clamp(math.floor(v), min, max)
				saveSettings()
			else
				notify("Invalid number for " .. label)
			end
			box.Text = tostring(Settings[key])
		end)
	end
	local function header(text)
		order += 1
		Label(sf, text, UDim2.new(1, -10, 0, 22), nil, { LayoutOrder = order, Font = Enum.Font.GothamBold, TextColor3 = T.Sub })
	end
	header("Scanning")
	toggle("Recursive scanning", "Recursive")
	number("Maximum scan depth", "MaxDepth", 1, 500)
	number("Frame budget (ms per frame)", "FrameBudgetMs", 1, 30)
	toggle("Auto scan on execute", "AutoScan")
	header("Categories")
	toggle("ReplicatedStorage", "ScanReplicatedStorage")
	toggle("Players / LocalPlayer", "ScanPlayers")
	toggle("Character", "ScanCharacter")
	toggle("Workspace", "ScanWorkspace")
	header("Modules")
	toggle("Require ModuleScripts after scan (runs module code)", "RequireModules")
	number("Require timeout (seconds)", "ModuleTimeout", 1, 30)
	number("Serializer max depth", "SerializeDepth", 1, 12)
	toggle("Include decompiled source on export (slow)", "DecompileModules")
	toggle("Decompile modules that failed to require", "DecompileFailedModules")
	header("Feature data")
	toggle("Full properties via Roblox API dump (HttpGet, cached)", "FetchApiDump")
	toggle("Hidden properties (gethiddenproperty)", "HiddenProperties")
	toggle("Function constants/upvalues in dumps", "FunctionDetails")
	toggle("Export CollectionService tags", "ExportTags")
	toggle("Export signal handlers (getconnections)", "ExportConnections")
	toggle("Export LocalScript environments (getsenv)", "ExportScriptEnvs")
	toggle("Export full properties of EVERY instance (huge)", "FullPropertiesAll")
	header("Remote logger (toggle logging in the Remotes tab)")
	toggle("Ignore remote calls made by the executor (checkcaller)", "IgnoreExecutorCalls")
	number("Max logged calls (global feed)", "RemoteLogMax", 100, 10000)
	header("Places & SaveInstance")
	toggle("Share identical files between places of the same game", "DedupePlaces")
	toggle("SaveInstance: decompile scripts (slow)", "SaveInstanceDecompile")
	toggle("Run SaveInstance after Export Everything", "SaveInstanceOnExport")
	header("Export")
	toggle("Export attributes", "ExportAttributes")
	toggle("Export ValueBase values", "ExportValues")
end

------------------------------------------------------------------------
-- 9. Live updates, lifecycle
------------------------------------------------------------------------
local function refreshAllViews()
	explorerTV.refresh(); wsTV.refresh()
	if currentTab == "Player" then onShow.Player() else playerTV.refresh() end
	refreshModules()
end
table.insert(onScanDone, function()
	if RLog.inc then RLog.connectIncoming() end
	refreshAllViews()
	notify("Scan " .. State.status:lower() .. " in " .. tostring(State.scanDur) .. " — " .. State.stats.instances .. " instances")
end)

task.spawn(function() -- interceptor heartbeat (crash/kick forensics)
	local beats = 0
	while alive do
		local ok, err = pcall(Intercept.heartbeat)
		if not ok then logError("Intercept heartbeat", err) end
		beats += 1
		if beats % 5 == 0 and RLog.inc and (RLog.pendingIn or 0) > 0 and not State.scanning then
			local okI, errI = pcall(RLog.connectIncoming) -- remotes the game started listening to since last try
			if not okI then logError("RemoteLog IN", errI) end
		end
		task.wait(2)
	end
end)
pcall(function()
	local gs = Svc("GuiService")
	track(gs.ErrorMessageChanged:Connect(function()
		local ok, msg = pcall(function() return gs:GetErrorMessage() end)
		if ok then Intercept.onKick(msg) end
	end))
end)
pcall(function()
	track(LocalPlayer.OnTeleport:Connect(function(st)
		if st == Enum.TeleportState.Started then IState.endSession("teleported", "left via teleport") end
	end))
end)

local loopErrLogged = {}
local function loopStep(name, fn)
	local ok, err = pcall(fn)
	if not ok and not loopErrLogged[name .. tostring(err)] then
		loopErrLogged[name .. tostring(err)] = true -- log each distinct error once, keep the loop alive
		logError(name, err)
	end
end

task.spawn(function() -- remote log queue (serialized outside the hook)
	while alive do
		loopStep("RemoteLog loop", function()
			RLog.process()
			-- right after activation, persist the last caught remote quickly so a crash keeps the culprit
			local s = IState.data.session
			if RLog.lastCaught and s and s.status == "running" and s.phase == "active"
				and os.time() - (s.started or 0) < CRASH_WINDOW then
				local txt = IState.lastRemoteText()
				if txt ~= s.lastRemote then
					s.beat, s.lastRemote = os.time(), txt
					IState.saveThrottled(1)
				end
			end
		end)
		task.wait(0.1)
	end
end)

local lastErrCount, lastTreeRefresh, lastRlVersion = -1, 0, -1
local function uiStep()
		if currentTab == "Remotes" then
			if RLog.version ~= lastRlVersion then
				lastRlVersion = RLog.version
				refreshRl(true)
			else
				paintRl()
			end
		end
		local s = State.stats
		for k, lbl in pairs(statLabels) do
			if k == "errors" then lbl.Text = tostring(#State.errors)
			elseif k == "npcs" then lbl.Text = string.format("%d (%d/%d)", s.npcs, s.bosses, s.enemies)
			elseif k == "modules" then lbl.Text = string.format("%d (%d ok)", s.modules, s.modulesOk)
			else lbl.Text = tostring(s[k] or 0) end
		end
		local place = Universe.resolved and (Universe.role() .. " place") or "resolving place..."
		local act, actProg
		if SaveInst.running then
			act, actProg = "SaveInstance" .. State.timing(SaveInst.t0, nil) .. "  |  " .. SaveInst.status, -1
		elseif Exporter.running then
			act, actProg = "Exporting (" .. tostring(Exporter.label) .. ")" .. State.timing(Exporter.t0, Exporter.progress) .. "  |  " .. Exporter.status, Exporter.progress
		elseif State.scanning then
			act, actProg = "Scanning" .. State.timing(State.scanT0, State.progress) .. "  |  " .. State.status, State.progress
		elseif State.last then
			local l = State.last
			act = string.format("Ready  ·  last: %s %s in %s at %s", l.name, l.result, State.fmtDur(l.dur), l.at)
			actProg = State.progress
		else
			act, actProg = "Ready  ·  press Start Scan", 0
		end
		if not tostring(API.status):find("^loaded") then act ..= "   |   API dump: " .. tostring(API.status) end
		dashStatus.Text = place .. "   |   " .. act
		setDashProgress(actProg)
		if #State.errors ~= lastErrCount then
			lastErrCount = #State.errors
			local L, from = {}, math.max(1, #State.errors - 200)
			for i = #State.errors, from, -1 do
				local e = State.errors[i]
				L[#L + 1] = string.format("[%s] %s: %s", e.time, e.where, e.msg)
			end
			setErrorPanel(#L > 0 and table.concat(L, "\n") or "No errors.")
		end
		if SaveInst.running then setExportProgress(-1) else setExportProgress(Exporter.progress) end
		if exportPlaceLabel then
			exportPlaceLabel.Text = Universe.describe()
			exportFolderLabel.Text = gameDirCache and ("Folder: " .. gameDirCache .. "/  (Dump/ + SaveInstance/)")
				or ("Folder: <workspace>/" .. ROOT_DIR .. "/<MainGameName>_<MainPlaceId>/  (Dump/ + SaveInstance/)")
		end
		if SaveInst.running then
			exportStatus.Text = "SaveInstance" .. State.timing(SaveInst.t0, nil) .. "  |  " .. SaveInst.status
		elseif Exporter.running then
			exportStatus.Text = "Exporting" .. State.timing(Exporter.t0, Exporter.progress) .. "  |  " .. Exporter.status
		else
			exportStatus.Text = "Status: " .. Exporter.status
		end
		exportCounts.Text = string.format("<font color='#50c878'>Written: %d</font>   <font color='#8a8aa8'>Skipped (same/noise): %d</font>   <font color='#eb555f'>Errors: %d</font>", Exporter.ok, Exporter.skipped or 0, Exporter.fail)
		if State.scanning and os.clock() - lastTreeRefresh > 1.5 then
			lastTreeRefresh = os.clock()
			if currentTab == "Explorer" then explorerTV.refresh()
			elseif currentTab == "Workspace" then wsTV.refresh()
			elseif currentTab == "Modules" then refreshModules() end
		end
end
task.spawn(function()
	while alive do
		loopStep("UI loop", uiStep)
		task.wait(0.25)
	end
end)

track(UserInputService.InputBegan:Connect(function(i, gp)
	if not gp and i.KeyCode == Enum.KeyCode.RightControl then main.Visible = not main.Visible end
end))

destroy = function()
	alive = false
	State.cancel, Exporter.cancel = true, true
	if ENV.__GDRemoteHandler2 == remoteHandler then ENV.__GDRemoteHandler2 = nil end
	if RLog.out then Intercept.stop("dumper closed / re-executed") end
	RLog.out, RLog.inc = false, false
	RLog.disconnectIncoming()
	for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
	pcall(function() gui:Destroy() end)
	if ENV.__GameDumper and ENV.__GameDumper.gui == gui then ENV.__GameDumper = nil end
end

ENV.__GameDumper = {
	gui = gui, Destroy = destroy, State = State, Settings = Settings,
	Scan = Scanner.Start, Cancel = Scanner.Cancel, Export = Exporter.Run, SaveInstance = SaveInst.Run,
}

RLog.apply()
do
	local last = IState.data.log[#IState.data.log]
	if last and last.event:find("banned", 1, true) then
		notify("⚠ Interceptor: " .. last.method .. " " .. last.event .. " (Remotes > Intercept Log)")
	end
end
selectTab("Dashboard")
setErrorPanel("No errors.")
if not Caps.canWrite then notify("⚠ No writefile/makefolder: scanning works, exporting is disabled.") end
if Exporter.crashedJob then
	logError("Export", "previous export crashed while writing: " .. Exporter.crashedJob .. " (will be skipped)")
	notify("⚠ Last export crashed at " .. Exporter.crashedJob .. " — it will be skipped")
end
task.spawn(function() -- find out whether this is the MAIN place or a secondary one of the same game
	local ok, err = pcall(Universe.resolve)
	if not ok then logError("Universe", err); return end
	if not Universe.verified then
		notify("⚠ Could not confirm the main place (" .. tostring(Universe.source) .. ")")
	elseif not Universe.isMain then
		notify("Secondary place of " .. tostring(Universe.rootName) .. " (main " .. tostring(Universe.rootId) .. ") - dumps go to the main place's folder")
	end
end)
task.spawn(function()
	local ok, err = pcall(API.load)
	if not ok then API.status = "failed"; logError("API dump", err) end
end)
if Settings.AutoScan then Scanner.Start() end