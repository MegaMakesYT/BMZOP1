local component = require("component")
local computer = require("computer")
local Filesystem = require("Filesystem")
local GUI = require("GUI")
local system = require("System")

--------------------------------------------------------------------------------
-- Paths & Constants
--------------------------------------------------------------------------------
local APP_DIR = "/Applications/BMZ-HOST.app"
local DATA_DIR = APP_DIR .. "/data"
local LOG_FILE = DATA_DIR .. "/bmz_events.log"
local STATE_FILE = DATA_DIR .. "/bmz_state.cfg"

local PIN_TIMEOUT = 120

local PINS = {
  [2] = "1337",
  [3] = "9999",
}

local LEVEL_NAMES = {
  [0] = "Stufe 0: Gast",
  [1] = "Stufe 1: Betreiber",
  [2] = "Stufe 2: Techniker",
  [3] = "Stufe 3: Feuerwehr/Master",
}

local ENTRY_TYPES = {
  "MELDER (M)",
  "HANDMELDER (H)",
  "RWA OUT",
  "FST OUT",
  "ZUKO OUT",
  "EMA OUT",
  "HORN OUT",
}

--------------------------------------------------------------------------------
-- File I/O (MineOS Filesystem API)
--------------------------------------------------------------------------------
local function ensureDirs()
  if Filesystem.exists(APP_DIR) and not Filesystem.isDirectory(APP_DIR) then
    pcall(Filesystem.remove, APP_DIR)
  end
  if not Filesystem.exists(APP_DIR) then
    pcall(Filesystem.makeDirectory, APP_DIR)
  end

  if Filesystem.exists(DATA_DIR) and not Filesystem.isDirectory(DATA_DIR) then
    pcall(Filesystem.remove, DATA_DIR)
  end
  if not Filesystem.exists(DATA_DIR) then
    pcall(Filesystem.makeDirectory, DATA_DIR)
  end
end

local function readAll(path)
  if type(path) ~= "string" then return nil end
  if not Filesystem.exists(path) or Filesystem.isDirectory(path) then return nil end
  local ok, content = pcall(Filesystem.read, path)
  if ok and type(content) == "string" then return content end
  return nil
end

local function writeAll(path, content, append)
  if type(path) ~= "string" then return false, "Ungueltiger Pfad" end
  ensureDirs()
  if Filesystem.exists(path) and Filesystem.isDirectory(path) then
    pcall(Filesystem.remove, path)
  end
  local text = tostring(content or "")
  if append then
    local existing = readAll(path) or ""
    text = existing .. text
  end
  local ok, err = pcall(Filesystem.write, path, text)
  if not ok then return false, err end
  return true
end

--------------------------------------------------------------------------------
-- Network Redstone Helpers
--------------------------------------------------------------------------------
local function scanRedstoneBlocks()
  local list = {}
  for addr, ctype in component.list("redstone") do
    list[#list + 1] = {
      address = tostring(addr),
      short = tostring(addr):sub(1, 8),
      ctype = tostring(ctype or "redstone"),
    }
  end
  table.sort(list, function(a, b) return a.address < b.address end)
  return list
end

local function getRedstoneProxy(address)
  if address and #tostring(address) > 0 then
    local ok, proxy = pcall(component.proxy, tostring(address))
    if ok and proxy then
      return proxy
    end
  end
  return nil
end

local function isOutputEntryType(entryType)
  return entryType == "RWA OUT"
    or entryType == "FST OUT"
    or entryType == "ZUKO OUT"
    or entryType == "EMA OUT"
    or entryType == "HORN OUT"
end

local function roleFromEntryType(entryType)
  if entryType == "RWA OUT" then return "RWA" end
  if entryType == "FST OUT" then return "FST" end
  if entryType == "ZUKO OUT" then return "ZUKO" end
  if entryType == "EMA OUT" then return "EMA" end
  if entryType == "HORN OUT" then return "HORN" end
  return "NONE"
end

--------------------------------------------------------------------------------
-- State & Wizard Data
--------------------------------------------------------------------------------
local function defaultDetectors()
  return {
    { id = "M-01", kind = "M", entryType = "MELDER (M)", name = "Flur Nord Decke", floor = "EG", group = "MG-01", address = "", side = 0, triggered = false, latched = false, disabled = false },
    { id = "M-02", kind = "M", entryType = "MELDER (M)", name = "Serverraum Rauch", floor = "UG", group = "MG-02", address = "", side = 0, triggered = false, latched = false, disabled = false },
    { id = "H-01", kind = "H", entryType = "HANDMELDER (H)", name = "Ausgang Ost Hand", floor = "EG", group = "MG-03", address = "", side = 0, triggered = false, latched = false, disabled = false },
  }
end

local function defaultOutputs()
  return {
    { id = "OUT-1", entryType = "RWA OUT",  role = "RWA",  name = "RWA Dachklappe",  floor = "DG", group = "AG-01", address = "", side = 5 },
    { id = "OUT-2", entryType = "FST OUT",  role = "FST",  name = "Feststellanlage", floor = "EG", group = "AG-01", address = "", side = 1 },
    { id = "OUT-3", entryType = "ZUKO OUT", role = "ZUKO", name = "Fluchttuer ZuKo", floor = "EG", group = "AG-02", address = "", side = 2 },
    { id = "OUT-4", entryType = "EMA OUT",  role = "EMA",  name = "EMA Abschaltung", floor = "ALL", group = "AG-02", address = "", side = 3 },
    { id = "OUT-5", entryType = "HORN OUT", role = "HORN", name = "Signalgeber/Blitz", floor = "ALL", group = "AG-03", address = "", side = 4 },
  }
end

local state = {
  activeTab = "betrieb",
  selectedDetector = 1,
  selectedOutput = 1,
  authLevel = 0,
  lastActivity = computer.uptime(),
  alarmActive = false,
  alarmAcked = false,
  testMode = false,
  overrideRWA = nil,
  overrideFST = nil,
  overrideZuko = nil,
  overrideEMA = nil,
  detectors = defaultDetectors(),
  outputs = defaultOutputs(),
  ioBlocks = {},
  lastInputHigh = {},
  logs = {},
  confirmAction = nil,
  confirmTitle = "",
  confirmDetail = "",
  -- Blink-Test fuer Ausgaenge im Netzwerk
  blinkTarget = nil, -- { address = "...", side = 0, untilTime = 0 }
  -- 6-Schritte-Wizard + Auto-Learn
  wizard = {
    active = false,
    step = 1,
    entryType = "MELDER (M)",
    name = "",
    floor = "EG",
    group = "MG-01",
    address = "",
    side = 0,
    id = "",
    learning = false,
    learnBaseline = {},
  },
}

local function formatUptime(sec)
  local s = math.max(0, math.floor(sec or 0))
  local h = math.floor(s / 3600)
  local m = math.floor((s % 3600) / 60)
  local r = s % 60
  return string.format("%02d:%02d:%02d", h, m, r)
end

local function appendLog(category, message)
  local line = string.format("[%s] [%s] (%s) %s",
    formatUptime(computer.uptime()),
    category,
    LEVEL_NAMES[state.authLevel] or "Stufe 0",
    message
  )
  state.logs[#state.logs + 1] = line
  if #state.logs > 200 then
    table.remove(state.logs, 1)
  end
  writeAll(LOG_FILE, line .. "\n", true)
end

local function shortAddr(addr)
  if not addr or #tostring(addr) == 0 then return "NICHT-GEMAPPT" end
  return tostring(addr):sub(1, 8)
end

local function saveState()
  local lines = {
    "alarmActive=" .. tostring(state.alarmActive),
    "alarmAcked=" .. tostring(state.alarmAcked),
    "testMode=" .. tostring(state.testMode),
    "overrideRWA=" .. tostring(state.overrideRWA),
    "overrideFST=" .. tostring(state.overrideFST),
    "overrideZuko=" .. tostring(state.overrideZuko),
    "overrideEMA=" .. tostring(state.overrideEMA),
  }

  for i, d in ipairs(state.detectors) do
    lines[#lines + 1] = string.format("det_%d=%s|%s|%s|%s|%s|%s|%s|%d|%s",
      i, d.id, d.kind, tostring(d.latched), tostring(d.disabled),
      d.floor or "EG", d.group or "MG-01", d.name or "", tonumber(d.side) or 0, d.address or "")
  end

  for i, o in ipairs(state.outputs) do
    lines[#lines + 1] = string.format("out_%d=%s|%s|%s|%s|%s|%d|%s|%s",
      i, o.id, o.entryType or (o.role .. " OUT"), o.role or "RWA",
      o.floor or "EG", o.group or "AG-01", tonumber(o.side) or 0, o.name or "", o.address or "")
  end

  writeAll(STATE_FILE, table.concat(lines, "\n") .. "\n", false)
end

local function loadState()
  ensureDirs()
  state.ioBlocks = scanRedstoneBlocks()

  local rawLog = readAll(LOG_FILE)
  if rawLog then
    for line in rawLog:gmatch("[^\r\n]+") do
      state.logs[#state.logs + 1] = line
    end
  end

  local rawCfg = readAll(STATE_FILE)
  if rawCfg then
    local detByIdx = {}
    local outByIdx = {}
    local hasDet = false
    local hasOut = false

    for line in rawCfg:gmatch("[^\r\n]+") do
      local k, v = line:match("^([^=]+)=(.*)$")
      if k and v then
        if k == "alarmActive" then state.alarmActive = (v == "true")
        elseif k == "alarmAcked" then state.alarmAcked = (v == "true")
        elseif k == "testMode" then state.testMode = (v == "true")
        elseif k == "overrideRWA" then state.overrideRWA = (v == "true") and true or ((v == "false") and false or nil)
        elseif k == "overrideFST" then state.overrideFST = (v == "true") and true or ((v == "false") and false or nil)
        elseif k == "overrideZuko" then state.overrideZuko = (v == "true") and true or ((v == "false") and false or nil)
        elseif k == "overrideEMA" then state.overrideEMA = (v == "true") and true or ((v == "false") and false or nil)
        else
          local dIdx = tonumber(k:match("^det_(%d+)$"))
          if dIdx then
            hasDet = true
            local id, kind, latched, disabled, floor, grp, name, side, addr =
              v:match("^([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|?(.*)$")
            if id and kind then
              detByIdx[dIdx] = {
                id = id,
                kind = kind,
                entryType = (kind == "H") and "HANDMELDER (H)" or "MELDER (M)",
                name = (name and #name > 0) and name or ("Melder " .. id),
                floor = (floor and #floor > 0) and floor or "EG",
                group = (grp and #grp > 0) and grp or "MG-01",
                side = tonumber(side) or 0,
                address = addr or "",
                triggered = (latched == "true"),
                latched = (latched == "true"),
                disabled = (disabled == "true"),
              }
            end
          end

          local oIdx = tonumber(k:match("^out_(%d+)$"))
          if oIdx then
            hasOut = true
            local id, etype, role, floor, grp, side, name, addr =
              v:match("^([^|]+)|([^|]+)|([^|]+)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|?(.*)$")
            if id and role then
              outByIdx[oIdx] = {
                id = id,
                entryType = etype or (role .. " OUT"),
                role = role,
                floor = (floor and #floor > 0) and floor or "EG",
                group = (grp and #grp > 0) and grp or "AG-01",
                side = tonumber(side) or 0,
                name = (name and #name > 0) and name or id,
                address = addr or "",
              }
            end
          end
        end
      end
    end

    if hasDet then
      local list = {}
      local maxI = 0
      for i in pairs(detByIdx) do if i > maxI then maxI = i end end
      for i = 1, maxI do if detByIdx[i] then list[#list + 1] = detByIdx[i] end end
      state.detectors = list
      state.selectedDetector = (#list > 0) and 1 or 0
    end

    if hasOut then
      local list = {}
      local maxI = 0
      for i in pairs(outByIdx) do if i > maxI then maxI = i end end
      for i = 1, maxI do if outByIdx[i] then list[#list + 1] = outByIdx[i] end end
      state.outputs = list
      state.selectedOutput = (#list > 0) and 1 or 0
    end
  end
end

local function clearLogFile()
  if Filesystem.exists(LOG_FILE) then
    pcall(Filesystem.remove, LOG_FILE)
  end
  state.logs = {}
  appendLog("PROTOKOLL", "Ereignisprotokoll geloescht")
end

--------------------------------------------------------------------------------
-- Redstone Control (Netzwerk-IO-Blocks)
--------------------------------------------------------------------------------
local lastRedstoneValues = {}

local function setOutputSignal(address, side, strength)
  local rs = getRedstoneProxy(address)
  if not rs then return false end
  strength = math.max(0, math.min(15, math.floor(strength or 0)))
  local key = tostring(address) .. ":" .. tostring(side)
  if lastRedstoneValues[key] ~= strength then
    local ok = pcall(rs.setOutput, side, strength)
    if ok then
      lastRedstoneValues[key] = strength
      return true
    end
  end
  return true
end

local function roleSignal(role, emergency, hornOn)
  if role == "RWA" then
    return ((state.overrideRWA ~= nil) and state.overrideRWA or emergency) and 15 or 0
  elseif role == "FST" then
    return ((state.overrideFST ~= nil) and state.overrideFST or emergency) and 15 or 0
  elseif role == "ZUKO" then
    return ((state.overrideZuko ~= nil) and state.overrideZuko or emergency) and 15 or 0
  elseif role == "EMA" then
    return ((state.overrideEMA ~= nil) and state.overrideEMA or emergency) and 15 or 0
  elseif role == "HORN" then
    return hornOn and 15 or 0
  end
  return 0
end

local function computeOutputs()
  local emergency = state.alarmActive and (not state.testMode)
  local hornOn = state.alarmActive and (not state.alarmAcked)

  local outByRole = { FST = 0, ZUKO = 0, EMA = 0, HORN = 0, RWA = 0 }
  local activeTargets = {}

  for _, o in ipairs(state.outputs) do
    local sig = roleSignal(o.role, emergency, hornOn)
    if outByRole[o.role] ~= nil then
      outByRole[o.role] = math.max(outByRole[o.role], sig)
    end
    local addrKey = tostring(o.address or "")
    local s = tonumber(o.side)
    if #addrKey > 0 and s and s >= 0 and s <= 5 then
      activeTargets[addrKey] = activeTargets[addrKey] or {}
      activeTargets[addrKey][s] = math.max(activeTargets[addrKey][s] or 0, sig)
    end
  end

  -- Falls im Wizard ein IO-Blink-Test aktiv ist, kurz Signal 15 ausgeben
  if state.blinkTarget then
    if computer.uptime() <= state.blinkTarget.untilTime then
      local bAddr = tostring(state.blinkTarget.address or "")
      local bSide = tonumber(state.blinkTarget.side) or 0
      if #bAddr > 0 then
        activeTargets[bAddr] = activeTargets[bAddr] or {}
        activeTargets[bAddr][bSide] = 15
      end
    else
      state.blinkTarget = nil
    end
  end

  for addrKey, sideMap in pairs(activeTargets) do
    for side = 0, 5 do
      setOutputSignal(addrKey, side, sideMap[side] or 0)
    end
  end

  return outByRole
end

--------------------------------------------------------------------------------
-- Auto-Learn (Signal im Netzwerk erkennen)
--------------------------------------------------------------------------------
local syncWizardInputForStep

local function beginSignalLearn()
  state.ioBlocks = scanRedstoneBlocks()
  local baseline = {}
  for _, blk in ipairs(state.ioBlocks) do
    local rs = getRedstoneProxy(blk.address)
    if rs then
      for side = 0, 5 do
        local ok, val = pcall(rs.getInput, side)
        baseline[blk.address .. ":" .. side] = (ok and type(val) == "number") and val or 0
      end
    end
  end
  state.wizard.active = true
  state.wizard.learning = true
  state.wizard.learnBaseline = baseline
  appendLog("WIZARD", "Auto-Learn aktiv: Warte auf Redstone-Signal im Netzwerk...")
end

local function pollSignalLearn()
  if not state.wizard.learning then return false end
  for _, blk in ipairs(state.ioBlocks) do
    local rs = getRedstoneProxy(blk.address)
    if rs then
      for side = 0, 5 do
        local ok, val = pcall(rs.getInput, side)
        local curVal = (ok and type(val) == "number") and val or 0
        local baseVal = state.wizard.learnBaseline[blk.address .. ":" .. side] or 0
        if curVal > 0 and curVal > baseVal then
          state.wizard.address = blk.address
          state.wizard.side = side
          state.wizard.learning = false
          state.wizard.step = 6
          if syncWizardInputForStep then
            syncWizardInputForStep()
          end
          appendLog("WIZARD", string.format("Signal erkannt -> IO:%s Seite %d", shortAddr(blk.address), side))
          return true
        end
      end
    end
  end
  return false
end

--------------------------------------------------------------------------------
-- Auth, Wizard & BMZ Logic
--------------------------------------------------------------------------------
local function touchActivity()
  state.lastActivity = computer.uptime()
end

local function setAuthLevel(level, reason)
  if state.authLevel ~= level then
    state.authLevel = level
    if level > 0 then touchActivity() end
    if state.authLevel < 2 then
      state.activeTab = "betrieb"
      state.wizard.active = false
      state.wizard.learning = false
      if state.confirmAction == "delete_detector" or state.confirmAction == "delete_output" then
        state.confirmAction = nil
      end
    end
    if state.authLevel < 3 and state.confirmAction == "clear_log" then
      state.confirmAction = nil
    end
    appendLog("AUTH", (reason or "Statuswechsel") .. " -> " .. LEVEL_NAMES[level])
  end
end

local function requireMinLevel(minLevel, actionLabel)
  if state.authLevel < minLevel then
    appendLog("ZUGRIFF", (actionLabel or "Aktion") .. " erfordert " .. (LEVEL_NAMES[minLevel] or ("Stufe " .. minLevel)))
    return false
  end
  return true
end

local function checkTimeout()
  if state.authLevel > 0 and (computer.uptime() - state.lastActivity) >= PIN_TIMEOUT then
    setAuthLevel(0, "Automatischer Rueckfall nach 120s Inaktivitaet")
    return true
  end
  return false
end

local function openConfirm(actionId, title, detail)
  state.confirmAction = actionId
  state.confirmTitle = title or "Loeschen bestaetigen?"
  state.confirmDetail = detail or ""
end

local function cancelConfirm()
  state.confirmAction = nil
  state.confirmTitle = ""
  state.confirmDetail = ""
end

local function recalculateAlarmFromDetectors()
  local anyActive = false
  for _, item in ipairs(state.detectors) do
    if (not item.disabled) and (item.triggered or item.latched) then
      anyActive = true
      break
    end
  end
  if not anyActive and not state.testMode then
    state.alarmActive = false
    state.alarmAcked = false
  end
end

local function triggerDetector(idx, sourceLabel)
  touchActivity()
  local d = state.detectors[idx]
  if not d then return end
  if d.disabled then
    appendLog("WARTUNG", "Melder " .. d.id .. " ist abgeschaltet (ignoriert)")
    return
  end
  d.triggered = true
  if d.kind == "H" then
    d.latched = true
  end
  state.alarmActive = true
  state.alarmAcked = false
  appendLog(
    state.testMode and "TESTALARM" or "ALARM",
    string.format("Melder %s [%s|%s|%s|%s] %s ausgeloest%s",
      d.id, d.kind, d.floor or "-", d.group or "-", shortAddr(d.address), d.name,
      sourceLabel and (" [" .. sourceLabel .. "]") or "")
  )
  computeOutputs()
  saveState()
end

local function pollRedstoneInputs()
  if state.wizard.learning then
    return pollSignalLearn()
  end
  local changed = false
  for idx, d in ipairs(state.detectors) do
    local addr = tostring(d.address or "")
    local s = tonumber(d.side)
    if #addr > 0 and s and s >= 0 and s <= 5 and not d.disabled then
      local rs = getRedstoneProxy(addr)
      if rs then
        local ok, val = pcall(rs.getInput, s)
        local isHigh = ok and type(val) == "number" and val > 0
        local inputKey = addr .. ":" .. tostring(s)
        local wasHigh = state.lastInputHigh[inputKey] == true
        state.lastInputHigh[inputKey] = isHigh
        if isHigh and not wasHigh then
          triggerDetector(idx, "IO:" .. shortAddr(addr) .. "/S" .. s)
          changed = true
        end
      end
    end
  end
  return changed
end

local function acknowledgeAlarm()
  touchActivity()
  if not requireMinLevel(1, "Quittieren") then return false end
  state.alarmAcked = true
  appendLog("QUITTIERUNG", "Akustik/Signal quittiert")
  computeOutputs()
  saveState()
  return true
end

local function resetSystem()
  touchActivity()
  if not requireMinLevel(1, "System-Reset") then return false end
  local remainingLatched = false
  for _, d in ipairs(state.detectors) do
    d.triggered = false
    if d.kind == "H" and d.latched and (not d.disabled) then
      remainingLatched = true
      d.triggered = true
    end
  end
  if remainingLatched then
    state.alarmActive = true
    state.alarmAcked = false
    appendLog("RESET", "Reset unvollstaendig: Handmelder (H) noch eingerastet")
  else
    state.alarmActive = false
    state.alarmAcked = false
    appendLog("RESET", "BMZ zurueckgesetzt (Normalbetrieb)")
  end
  computeOutputs()
  saveState()
  return true
end

local function unlatchHandDetector(idx)
  touchActivity()
  if not requireMinLevel(2, "Handmelder entriegeln") then return false end
  local d = state.detectors[idx]
  if not d or d.kind ~= "H" then return false end
  d.latched = false
  d.triggered = false
  appendLog("HANDMELDER", "Handmelder " .. d.id .. " entriegelt")
  recalculateAlarmFromDetectors()
  computeOutputs()
  saveState()
  return true
end

local function toggleDetectorDisabled(idx)
  touchActivity()
  if not requireMinLevel(2, "Melder abschalten/einschalten") then return false end
  local d = state.detectors[idx]
  if not d then return false end
  d.disabled = not d.disabled
  if d.disabled then d.triggered = false end
  appendLog("WARTUNG", string.format("Melder %s %s", d.id, d.disabled and "abgeschaltet" or "aktiviert"))
  recalculateAlarmFromDetectors()
  computeOutputs()
  saveState()
  return true
end

local function startWizard(defaultType)
  state.ioBlocks = scanRedstoneBlocks()
  local et = defaultType or "MELDER (M)"
  local isOut = isOutputEntryType(et)
  state.wizard.active = true
  state.wizard.learning = false
  state.wizard.step = 1
  state.wizard.entryType = et
  state.wizard.name = ""
  state.wizard.floor = "EG"
  state.wizard.group = isOut and "AG-01" or "MG-01"
  state.wizard.address = (state.ioBlocks[1] and state.ioBlocks[1].address) or ""
  state.wizard.side = (et == "RWA OUT" and 5)
    or (et == "FST OUT" and 1)
    or (et == "ZUKO OUT" and 2)
    or (et == "EMA OUT" and 3)
    or (et == "HORN OUT" and 4)
    or 0
  state.wizard.id = ""
end

local function finishWizard()
  local w = state.wizard
  w.learning = false
  local nameClean = tostring(w.name or ""):gsub("^%s+", ""):gsub("%s+$", "")
  local floorClean = tostring(w.floor or "EG"):gsub("^%s+", ""):gsub("%s+$", "")
  local groupClean = tostring(w.group or "MG-01"):gsub("^%s+", ""):gsub("%s+$", "")
  local addrClean = tostring(w.address or ""):gsub("^%s+", ""):gsub("%s+$", "")
  local sideNum = math.max(0, math.min(5, math.floor(tonumber(w.side) or 0)))

  if isOutputEntryType(w.entryType) then
    local role = roleFromEntryType(w.entryType)
    local nextNum = #state.outputs + 1
    local idClean = tostring(w.id or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if #idClean == 0 then
      idClean = string.format("%s-%02d", role, nextNum)
    end
    state.outputs[#state.outputs + 1] = {
      id = idClean,
      entryType = w.entryType,
      role = role,
      name = (#nameClean > 0) and nameClean or (w.entryType .. " " .. nextNum),
      floor = (#floorClean > 0) and floorClean or "EG",
      group = (#groupClean > 0) and groupClean or "AG-01",
      address = addrClean,
      side = sideNum,
    }
    state.selectedOutput = #state.outputs
    appendLog("WIZARD", string.format("Ausgang %s [%s | %s | %s | IO:%s/S%d] angelegt",
      idClean, w.entryType, floorClean, groupClean, shortAddr(addrClean), sideNum))
  else
    local kind = (w.entryType == "HANDMELDER (H)") and "H" or "M"
    local nextNum = #state.detectors + 1
    local idClean = tostring(w.id or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if #idClean == 0 then
      idClean = string.format("%s-%02d", kind, nextNum)
    end
    state.detectors[#state.detectors + 1] = {
      id = idClean,
      kind = kind,
      entryType = w.entryType,
      name = (#nameClean > 0) and nameClean or ((kind == "H" and "Handmelder " or "Melder ") .. nextNum),
      floor = (#floorClean > 0) and floorClean or "EG",
      group = (#groupClean > 0) and groupClean or "MG-01",
      address = addrClean,
      side = sideNum,
      triggered = false,
      latched = false,
      disabled = false,
    }
    state.selectedDetector = #state.detectors
    appendLog("WIZARD", string.format("Melder %s [%s | %s | %s | IO:%s/S%d] angelegt",
      idClean, w.entryType, floorClean, groupClean, shortAddr(addrClean), sideNum))
  end

  w.active = false
  computeOutputs()
  saveState()
end

--------------------------------------------------------------------------------
-- Full-Screen MineOS GUI Setup
--------------------------------------------------------------------------------
local workspace, window = system.addWindow(GUI.filledWindow(1, 1, 1, 1, 0x1E2229))
window.label = "BMZ-HOST - Brandmeldezentrale"

local C_BG_DARK = 0x1E2229
local C_PANEL   = 0x282D37
local C_TEXT    = 0xF0F2F5
local C_MUTED   = 0x9AA3B2
local C_ALARM   = 0xC92A2A
local C_WARN    = 0xE67700
local C_OK      = 0x2F9E44
local C_ACCENT  = 0x1971C2
local C_BTN     = 0x343B48

local bannerPanel   = window:addChild(GUI.panel(2, 2, 10, 3, C_OK))
local statusLabel   = window:addChild(GUI.text(4, 3, C_TEXT, "NORMALBETRIEB - KEIN ALARM"))
local authLabel     = window:addChild(GUI.text(56, 3, C_TEXT, LEVEL_NAMES[0] .. " | 120s"))
local btnTabBetrieb = window:addChild(GUI.roundedButton(82, 2, 11, 1, C_ACCENT, C_TEXT, 0x1C7ED6, C_TEXT, "Betrieb"))
local btnTabConfig  = window:addChild(GUI.roundedButton(94, 2, 11, 1, C_BTN, C_TEXT, 0x1C7ED6, C_TEXT, "Config"))

local refreshUI

btnTabBetrieb.onTouch = function()
  touchActivity()
  state.activeTab = "betrieb"
  refreshUI()
end

btnTabConfig.onTouch = function()
  touchActivity()
  if not requireMinLevel(2, "Config-Tab") then
    refreshUI()
    return
  end
  state.ioBlocks = scanRedstoneBlocks()
  state.activeTab = "config"
  refreshUI()
end

--------------------------------------------------------------------------------
-- Tab 1: Betrieb
--------------------------------------------------------------------------------
local betriebGroup = window:addChild(GUI.container(1, 6, 100, 30))

local detPanel = betriebGroup:addChild(GUI.panel(2, 1, 54, 15, C_PANEL))
local detTitle = betriebGroup:addChild(GUI.text(4, 2, C_TEXT, "MELDER (M = Automatisch | H = Handmelder / Latch)"))

local detectorRows = {}
for i = 1, 5 do
  local y = 3 + (i - 1) * 2
  local infoTxt = betriebGroup:addChild(GUI.text(4, y, C_TEXT, ""))
  local btnTrig = betriebGroup:addChild(GUI.roundedButton(34, y, 8, 1, C_BTN, C_TEXT, C_ALARM, C_TEXT, "Ausl."))
  local btnAct  = betriebGroup:addChild(GUI.roundedButton(43, y, 11, 1, C_BTN, C_TEXT, C_ACCENT, C_TEXT, "Absch."))
  detectorRows[i] = { info = infoTxt, btnTrig = btnTrig, btnAct = btnAct }

  btnTrig.onTouch = function()
    triggerDetector(i, "GUI")
    refreshUI()
  end
  btnAct.onTouch = function()
    local det = state.detectors[i]
    if det and det.kind == "H" and det.latched then
      unlatchHandDetector(i)
    else
      toggleDetectorDisabled(i)
    end
    refreshUI()
  end
end

local ctrlPanel = betriebGroup:addChild(GUI.panel(58, 1, 48, 15, C_PANEL))
local ctrlTitle = betriebGroup:addChild(GUI.text(60, 2, C_TEXT, "BEDIENUNG & BERECHTIGUNG"))

local pinInput  = betriebGroup:addChild(GUI.input(60, 4, 14, 1, C_BG_DARK, C_TEXT, C_MUTED, C_BG_DARK, C_TEXT, "", "PIN"))
local btnLogin  = betriebGroup:addChild(GUI.roundedButton(75, 4, 14, 1, C_ACCENT, C_TEXT, 0x1C7ED6, C_TEXT, "PIN Login"))
local btnLogout = betriebGroup:addChild(GUI.roundedButton(90, 4, 14, 1, C_BTN, C_TEXT, 0x495057, C_TEXT, "Abmelden"))

btnLogin.onTouch = function()
  local entered = tostring(pinInput.text or "")
  if entered == PINS[2] then
    setAuthLevel(2, "PIN-Anmeldung Techniker")
    pinInput.text = ""
  elseif entered == PINS[3] then
    setAuthLevel(3, "PIN-Anmeldung Feuerwehr/Master")
    pinInput.text = ""
  else
    setAuthLevel(1, "Betreiber-Freigabe")
    appendLog("AUTH", "Unbekannte PIN eingegeben -> Stufe 1 aktiv")
    pinInput.text = ""
  end
  refreshUI()
end

btnLogout.onTouch = function()
  setAuthLevel(0, "Manuelle Abmeldung")
  refreshUI()
end

local btnAck   = betriebGroup:addChild(GUI.roundedButton(60, 6, 21, 1, C_WARN, C_TEXT, 0xF08C00, C_TEXT, "Quittieren (Stufe 1+)"))
local btnReset = betriebGroup:addChild(GUI.roundedButton(83, 6, 21, 1, C_OK, C_TEXT, 0x37B24D, C_TEXT, "Reset (Stufe 1+)"))
btnAck.onTouch = function() acknowledgeAlarm() refreshUI() end
btnReset.onTouch = function() resetSystem() refreshUI() end

local btnTestAlarm = betriebGroup:addChild(GUI.roundedButton(60, 8, 21, 1, C_BTN, C_TEXT, C_ACCENT, C_TEXT, "Testalarm (Stufe 3)"))
local btnClearLog  = betriebGroup:addChild(GUI.roundedButton(83, 8, 21, 1, C_BTN, C_TEXT, C_ALARM, C_TEXT, "Log loeschen (Stufe 3)"))

btnTestAlarm.onTouch = function()
  touchActivity()
  if not requireMinLevel(3, "Testalarm") then refreshUI() return end
  state.testMode = not state.testMode
  state.alarmActive = state.testMode
  state.alarmAcked = state.testMode
  appendLog("TESTALARM", state.testMode and "Testmodus aktiviert" or "Testmodus beendet")
  computeOutputs()
  saveState()
  refreshUI()
end

btnClearLog.onTouch = function()
  touchActivity()
  if not requireMinLevel(3, "Protokoll loeschen") then refreshUI() return end
  openConfirm("clear_log", "Ereignisprotokoll loeschen?", "Alle gespeicherten Log-Eintraege werden entfernt.")
  refreshUI()
end

local pinHint = betriebGroup:addChild(GUI.text(60, 10, C_MUTED, "PINs: 1337 = Techniker | 9999 = Feuerwehr"))

local rsPanel       = betriebGroup:addChild(GUI.panel(2, 17, 54, 11, C_PANEL))
local rsTitle       = betriebGroup:addChild(GUI.text(4, 18, C_TEXT, "AUSGAENGE (RWA / FST / ZUKO / EMA / HORN) | OVERRIDE STUFE 2+"))
local rsStatusLabel = betriebGroup:addChild(GUI.text(4, 19, C_MUTED, ""))

local function toggleOverride(fieldName, label)
  touchActivity()
  if not requireMinLevel(2, label .. " Override") then return end
  local cur = state[fieldName]
  state[fieldName] = (cur == nil) and true or ((cur == true) and false or nil)
  appendLog("OVERRIDE", label .. " -> " .. tostring(state[fieldName]))
  computeOutputs()
  saveState()
end

local btnOvRWA  = betriebGroup:addChild(GUI.roundedButton(4, 21, 24, 1, C_BTN, C_TEXT, C_ACCENT, C_TEXT, "RWA OUT Override"))
local btnOvFST  = betriebGroup:addChild(GUI.roundedButton(30, 21, 24, 1, C_BTN, C_TEXT, C_ACCENT, C_TEXT, "FST OUT Override"))
local btnOvZUKO = betriebGroup:addChild(GUI.roundedButton(4, 23, 24, 1, C_BTN, C_TEXT, C_ACCENT, C_TEXT, "ZUKO OUT Override"))
local btnOvEMA  = betriebGroup:addChild(GUI.roundedButton(30, 23, 24, 1, C_BTN, C_TEXT, C_ACCENT, C_TEXT, "EMA OUT Override"))
local btnClrOv  = betriebGroup:addChild(GUI.roundedButton(4, 25, 50, 1, C_BTN, C_TEXT, C_OK, C_TEXT, "Alle Overrides auf Automatik (nil)"))

btnOvRWA.onTouch  = function() toggleOverride("overrideRWA", "RWA OUT") refreshUI() end
btnOvFST.onTouch  = function() toggleOverride("overrideFST", "FST OUT") refreshUI() end
btnOvZUKO.onTouch = function() toggleOverride("overrideZuko", "ZUKO OUT") refreshUI() end
btnOvEMA.onTouch  = function() toggleOverride("overrideEMA", "EMA OUT") refreshUI() end
btnClrOv.onTouch = function()
  touchActivity()
  if not requireMinLevel(2, "Overrides zuruecksetzen") then refreshUI() return end
  state.overrideRWA, state.overrideFST, state.overrideZuko, state.overrideEMA = nil, nil, nil, nil
  appendLog("OVERRIDE", "Alle manuellen Overrides aufgehoben")
  computeOutputs()
  saveState()
  refreshUI()
end

local logPanel = betriebGroup:addChild(GUI.panel(58, 17, 48, 11, C_PANEL))
local logTitle = betriebGroup:addChild(GUI.text(60, 18, C_TEXT, "EREIGNISPROTOKOLL (PERSISTENT)"))
local logLines = {}
for i = 1, 8 do
  logLines[i] = betriebGroup:addChild(GUI.text(60, 18 + i, C_MUTED, ""))
end

--------------------------------------------------------------------------------
-- Tab 2: Config mit 6-Schritte-Wizard, Auto-Learn & IO-Blink-Test
--------------------------------------------------------------------------------
local configGroup = window:addChild(GUI.container(1, 6, 100, 30))

local wizPanel       = configGroup:addChild(GUI.panel(2, 1, 54, 27, C_PANEL))
local wizTitle       = configGroup:addChild(GUI.text(4, 2, C_TEXT, "WIZARD: NETZWERK-IO IDENTIFIZIEREN & MAPPEN"))
local wizStepBadge   = configGroup:addChild(GUI.text(4, 4, C_ACCENT, "Schritt 1/6: Typ / Funktion waehlen"))
local wizSummaryTxt  = configGroup:addChild(GUI.text(4, 6, C_MUTED, ""))

local btnWizStart    = configGroup:addChild(GUI.roundedButton(4, 8, 22, 1, C_OK, C_TEXT, 0x37B24D, C_TEXT, "Neuer Wizard-Start"))
local btnWizCancel   = configGroup:addChild(GUI.roundedButton(28, 8, 22, 1, C_BTN, C_TEXT, C_ALARM, C_TEXT, "Wizard abbrechen"))

local btnWizTypePrev = configGroup:addChild(GUI.roundedButton(4, 10, 10, 1, C_BTN, C_TEXT, C_ACCENT, C_TEXT, "< Typ"))
local btnWizTypeNext = configGroup:addChild(GUI.roundedButton(15, 10, 10, 1, C_BTN, C_TEXT, C_ACCENT, C_TEXT, "Typ >"))
local wizTypeValue   = configGroup:addChild(GUI.text(27, 10, C_TEXT, "MELDER (M)"))

local btnWizIoPrev   = configGroup:addChild(GUI.roundedButton(4, 12, 12, 1, C_BTN, C_TEXT, C_ACCENT, C_TEXT, "< IO-Block"))
local btnWizIoNext   = configGroup:addChild(GUI.roundedButton(17, 12, 12, 1, C_BTN, C_TEXT, C_ACCENT, C_TEXT, "IO-Block >"))
local wizIoValue     = configGroup:addChild(GUI.text(30, 12, C_TEXT, "IO: NICHT-GEMAPPT"))

-- Direkte Hardware-Identifikation im Netzwerk:
local btnWizLearn    = configGroup:addChild(GUI.roundedButton(4, 14, 24, 1, C_WARN, C_TEXT, 0xF08C00, C_TEXT, "Auto-Learn (Signal)"))
local btnWizBlink    = configGroup:addChild(GUI.roundedButton(30, 14, 22, 1, C_BTN, C_TEXT, C_ACCENT, C_TEXT, "IO Blink-Test (2s)"))

local wizFieldLabel  = configGroup:addChild(GUI.text(4, 16, C_TEXT, "Eingabe fuer aktuellen Schritt:"))
local wizInput       = configGroup:addChild(GUI.input(4, 17, 46, 1, C_BG_DARK, C_TEXT, C_MUTED, C_BG_DARK, C_TEXT, "", "Wert eingeben..."))

local btnWizBack     = configGroup:addChild(GUI.roundedButton(4, 20, 14, 1, C_BTN, C_TEXT, 0x495057, C_TEXT, "< Zurueck"))
local btnWizNext     = configGroup:addChild(GUI.roundedButton(20, 20, 16, 1, C_ACCENT, C_TEXT, 0x1C7ED6, C_TEXT, "Weiter >"))
local btnWizFinish   = configGroup:addChild(GUI.roundedButton(38, 20, 14, 1, C_OK, C_TEXT, 0x37B24D, C_TEXT, "Fertigstellen"))

local wizHelp1 = configGroup:addChild(GUI.text(4, 23, C_MUTED, "Tipp Melder: 'Auto-Learn' druecken -> Melder ausloesen -> Block+Seite erkannt!"))
local wizHelp2 = configGroup:addChild(GUI.text(4, 24, C_MUTED, "Tipp Ausgang: IO-Block waehlen -> 'IO Blink-Test' -> RWA/Hupe blinkt kurz."))

local function saveCurrentStepInputToWizard()
  local w = state.wizard
  local val = tostring(wizInput.text or "")
  if w.step == 2 then
    w.name = val
  elseif w.step == 3 then
    if #val > 0 then w.floor = val end
  elseif w.step == 4 then
    if #val > 0 then w.group = val end
  elseif w.step == 5 then
    local trimmed = val:gsub("^%s+", ""):gsub("%s+$", "")
    if #trimmed > 0 then
      w.address = trimmed
    end
  elseif w.step == 6 then
    local sidePart, idPart = val:match("^%s*([0-5])%s*,%s*(.-)%s*$")
    if sidePart then
      w.side = tonumber(sidePart) or 0
      w.id = idPart or ""
    else
      local num = tonumber(val:match("^%s*([0-5])%s*$"))
      if num then
        w.side = num
      elseif #val > 0 then
        w.id = val
      end
    end
  end
end

syncWizardInputForStep = function()
  local w = state.wizard
  if w.step == 1 then
    wizFieldLabel.text = "Schritt 1: Typ waehlen (< Typ / Typ >):"
    wizInput.text = w.entryType
  elseif w.step == 2 then
    wizFieldLabel.text = "Schritt 2: Name (z.B. Rauchmelder Serverraum / RWA Dach):"
    wizInput.text = w.name
  elseif w.step == 3 then
    wizFieldLabel.text = "Schritt 3: Etage (z.B. EG, OG1, UG, DG):"
    wizInput.text = w.floor
  elseif w.step == 4 then
    wizFieldLabel.text = "Schritt 4: Meldegruppe (z.B. MG-01, AG-01):"
    wizInput.text = w.group
  elseif w.step == 5 then
    wizFieldLabel.text = "Schritt 5: Netzwerk-IO-Block (< IO-Block / Auto-Learn):"
    wizInput.text = w.address
  elseif w.step == 6 then
    wizFieldLabel.text = "Schritt 6: Seite 0..5 (optional 'Seite, ID', z.B. '2, M-05'):"
    wizInput.text = tostring(w.side) .. ((w.id and #w.id > 0) and (", " .. w.id) or "")
  end
end

btnWizStart.onTouch = function()
  touchActivity()
  if not requireMinLevel(2, "Wizard starten") then refreshUI() return end
  startWizard(state.wizard.entryType)
  syncWizardInputForStep()
  refreshUI()
end

btnWizCancel.onTouch = function()
  touchActivity()
  state.wizard.active = false
  state.wizard.learning = false
  appendLog("WIZARD", "Wizard abgebrochen")
  refreshUI()
end

btnWizLearn.onTouch = function()
  touchActivity()
  if not requireMinLevel(2, "Auto-Learn") then refreshUI() return end
  saveCurrentStepInputToWizard()
  if state.wizard.learning then
    state.wizard.learning = false
  else
    beginSignalLearn()
  end
  refreshUI()
end

btnWizBlink.onTouch = function()
  touchActivity()
  if not requireMinLevel(2, "IO Blink-Test") then refreshUI() return end
  saveCurrentStepInputToWizard()
  if not state.wizard.address or #state.wizard.address == 0 then
    state.ioBlocks = scanRedstoneBlocks()
    if state.ioBlocks[1] then
      state.wizard.address = state.ioBlocks[1].address
    end
  end
  if state.wizard.address and #state.wizard.address > 0 then
    state.blinkTarget = {
      address = state.wizard.address,
      side = tonumber(state.wizard.side) or 0,
      untilTime = computer.uptime() + 2.0,
    }
    appendLog("WIZARD", string.format("Blink-Test (2s) -> IO:%s Seite %d",
      shortAddr(state.wizard.address), tonumber(state.wizard.side) or 0))
    computeOutputs()
  end
  refreshUI()
end

local function cycleWizardType(dir)
  touchActivity()
  if not requireMinLevel(2, "Wizard-Typ") then refreshUI() return end
  state.wizard.active = true
  local idx = 1
  for i, t in ipairs(ENTRY_TYPES) do
    if t == state.wizard.entryType then idx = i break end
  end
  local nextIdx = ((idx - 1 + dir) % #ENTRY_TYPES) + 1
  state.wizard.entryType = ENTRY_TYPES[nextIdx]
  if state.wizard.step == 1 then
    wizInput.text = state.wizard.entryType
  end
  refreshUI()
end

local function cycleWizardIoBlock(dir)
  touchActivity()
  if not requireMinLevel(2, "Netzwerk-IO-Block") then refreshUI() return end
  state.ioBlocks = scanRedstoneBlocks()
  state.wizard.active = true
  if #state.ioBlocks == 0 then
    state.wizard.address = ""
    if state.wizard.step == 5 then wizInput.text = "" end
    refreshUI()
    return
  end

  local curIdx = 0
  for i, blk in ipairs(state.ioBlocks) do
    if blk.address == state.wizard.address then
      curIdx = i
      break
    end
  end
  local nextIdx = ((curIdx - 1 + dir) % #state.ioBlocks) + 1
  state.wizard.address = state.ioBlocks[nextIdx].address
  if state.wizard.step == 5 then
    wizInput.text = state.wizard.address
  end
  refreshUI()
end

btnWizTypePrev.onTouch = function() cycleWizardType(-1) end
btnWizTypeNext.onTouch = function() cycleWizardType(1) end
btnWizIoPrev.onTouch   = function() cycleWizardIoBlock(-1) end
btnWizIoNext.onTouch   = function() cycleWizardIoBlock(1) end

btnWizBack.onTouch = function()
  touchActivity()
  if not requireMinLevel(2, "Wizard zurueck") then refreshUI() return end
  saveCurrentStepInputToWizard()
  state.wizard.active = true
  state.wizard.step = math.max(1, state.wizard.step - 1)
  syncWizardInputForStep()
  refreshUI()
end

btnWizNext.onTouch = function()
  touchActivity()
  if not requireMinLevel(2, "Wizard weiter") then refreshUI() return end
  saveCurrentStepInputToWizard()
  state.wizard.active = true
  state.wizard.step = math.min(6, state.wizard.step + 1)
  syncWizardInputForStep()
  refreshUI()
end

btnWizFinish.onTouch = function()
  touchActivity()
  if not requireMinLevel(2, "Wizard abschliessen") then refreshUI() return end
  saveCurrentStepInputToWizard()
  finishWizard()
  refreshUI()
end

-- Rechte Seite: Angelegte Melder & Ausgaenge inkl. Netzwerk-IO-Mapping
local cfgRightPanel = configGroup:addChild(GUI.panel(58, 1, 48, 27, C_PANEL))
local cfgRightTitle = configGroup:addChild(GUI.text(60, 2, C_TEXT, "KONFIGURIERTE MELDER & AUSGAENGE (IO-MAP)"))

local cfgDetHeader  = configGroup:addChild(GUI.text(60, 4, C_ACCENT, "Melder (M / H):"))
local cfgDetLines   = {}
for i = 1, 4 do
  cfgDetLines[i] = configGroup:addChild(GUI.text(60, 4 + i, C_TEXT, ""))
end

local btnPrevDet = configGroup:addChild(GUI.roundedButton(60, 9, 14, 1, C_BTN, C_TEXT, C_ACCENT, C_TEXT, "< Melder"))
local btnNextDet = configGroup:addChild(GUI.roundedButton(75, 9, 14, 1, C_BTN, C_TEXT, C_ACCENT, C_TEXT, "Melder >"))
local btnDelDet  = configGroup:addChild(GUI.roundedButton(90, 9, 14, 1, C_BTN, C_TEXT, C_ALARM, C_TEXT, "Loeschen"))

local cfgOutHeader  = configGroup:addChild(GUI.text(60, 12, C_ACCENT, "Ausgaenge (RWA / FST / ZUKO / EMA / HORN OUT):"))
local cfgOutLines   = {}
for i = 1, 4 do
  cfgOutLines[i] = configGroup:addChild(GUI.text(60, 12 + i, C_TEXT, ""))
end

local btnPrevOut = configGroup:addChild(GUI.roundedButton(60, 17, 14, 1, C_BTN, C_TEXT, C_ACCENT, C_TEXT, "< Ausgang"))
local btnNextOut = configGroup:addChild(GUI.roundedButton(75, 17, 14, 1, C_BTN, C_TEXT, C_ACCENT, C_TEXT, "Ausgang >"))
local btnDelOut  = configGroup:addChild(GUI.roundedButton(90, 17, 14, 1, C_BTN, C_TEXT, C_ALARM, C_TEXT, "Loeschen"))

btnPrevDet.onTouch = function()
  touchActivity()
  if not requireMinLevel(2, "Melder waehlen") then refreshUI() return end
  if #state.detectors > 0 then
    state.selectedDetector = ((math.max(1, state.selectedDetector) - 2) % #state.detectors) + 1
  end
  refreshUI()
end

btnNextDet.onTouch = function()
  touchActivity()
  if not requireMinLevel(2, "Melder waehlen") then refreshUI() return end
  if #state.detectors > 0 then
    state.selectedDetector = (math.max(1, state.selectedDetector) % #state.detectors) + 1
  end
  refreshUI()
end

btnDelDet.onTouch = function()
  touchActivity()
  if not requireMinLevel(2, "Melder loeschen") then refreshUI() return end
  local d = state.detectors[state.selectedDetector]
  if not d then refreshUI() return end
  openConfirm("delete_detector", "Melder '" .. d.id .. "' loeschen?", d.name .. " (" .. (d.floor or "-") .. " / " .. (d.group or "-") .. ")")
  refreshUI()
end

btnPrevOut.onTouch = function()
  touchActivity()
  if not requireMinLevel(2, "Ausgang waehlen") then refreshUI() return end
  if #state.outputs > 0 then
    state.selectedOutput = ((math.max(1, state.selectedOutput) - 2) % #state.outputs) + 1
  end
  refreshUI()
end

btnNextOut.onTouch = function()
  touchActivity()
  if not requireMinLevel(2, "Ausgang waehlen") then refreshUI() return end
  if #state.outputs > 0 then
    state.selectedOutput = (math.max(1, state.selectedOutput) % #state.outputs) + 1
  end
  refreshUI()
end

btnDelOut.onTouch = function()
  touchActivity()
  if not requireMinLevel(2, "Ausgang loeschen") then refreshUI() return end
  local o = state.outputs[state.selectedOutput]
  if not o then refreshUI() return end
  openConfirm("delete_output", "Ausgang '" .. o.id .. "' loeschen?", o.name .. " (" .. (o.entryType or o.role) .. ")")
  refreshUI()
end

--------------------------------------------------------------------------------
-- Confirmation Modal
--------------------------------------------------------------------------------
local confirmGroup = window:addChild(GUI.container(1, 1, 100, 30))
confirmGroup.hidden = true

local confirmBackdrop = confirmGroup:addChild(GUI.panel(1, 1, 100, 30, 0x0B0D10))
local confirmBox      = confirmGroup:addChild(GUI.panel(20, 8, 60, 10, C_PANEL))
local confirmTitleTxt = confirmGroup:addChild(GUI.text(23, 10, C_ALARM, "Wirklich loeschen?"))
local confirmDescTxt  = confirmGroup:addChild(GUI.text(23, 12, C_TEXT, ""))
local btnConfirmYes   = confirmGroup:addChild(GUI.roundedButton(23, 15, 20, 1, C_ALARM, C_TEXT, 0xE03131, C_TEXT, "Ja, loeschen"))
local btnConfirmNo    = confirmGroup:addChild(GUI.roundedButton(46, 15, 20, 1, C_BTN, C_TEXT, 0x495057, C_TEXT, "Abbrechen"))

btnConfirmYes.onTouch = function()
  touchActivity()
  local act = state.confirmAction
  cancelConfirm()
  if act == "delete_detector" and requireMinLevel(2, "Melder loeschen") and state.detectors[state.selectedDetector] then
    local removed = table.remove(state.detectors, state.selectedDetector)
    state.selectedDetector = (#state.detectors > 0) and math.max(1, math.min(state.selectedDetector, #state.detectors)) or 0
    recalculateAlarmFromDetectors()
    appendLog("CONFIG", "Melder geloescht: " .. tostring(removed.id))
    computeOutputs()
    saveState()
  elseif act == "delete_output" and requireMinLevel(2, "Ausgang loeschen") and state.outputs[state.selectedOutput] then
    local removed = table.remove(state.outputs, state.selectedOutput)
    state.selectedOutput = (#state.outputs > 0) and math.max(1, math.min(state.selectedOutput, #state.outputs)) or 0
    appendLog("CONFIG", "Ausgang geloescht: " .. tostring(removed.id))
    computeOutputs()
    saveState()
  elseif act == "clear_log" and requireMinLevel(3, "Protokoll loeschen") then
    clearLogFile()
  end
  refreshUI()
end

btnConfirmNo.onTouch = function()
  touchActivity()
  cancelConfirm()
  refreshUI()
end

--------------------------------------------------------------------------------
-- Layout & Refresh
--------------------------------------------------------------------------------
local function layoutFullScreen()
  local w = workspace.width or 108
  local h = workspace.height or 34

  window.localX, window.localY, window.width, window.height = 1, 1, w, h

  local innerW = math.max(60, w - 2)
  bannerPanel.width = innerW
  authLabel.localX = math.max(32, w - 46)
  btnTabBetrieb.localX = math.max(48, w - 24)
  btnTabConfig.localX  = math.max(60, w - 12)

  betriebGroup.localX, betriebGroup.localY, betriebGroup.width, betriebGroup.height = 1, 6, w, math.max(18, h - 6)
  configGroup.localX, configGroup.localY, configGroup.width, configGroup.height   = 1, 6, w, math.max(18, h - 6)

  local leftW = math.max(42, math.floor((innerW - 2) * 0.52))
  local rightX = 2 + leftW + 2
  local rightW = math.max(38, w - rightX - 1)

  local availH = math.max(16, h - 7)
  local topH = math.max(11, math.floor((availH - 1) * 0.54))
  local botY = 1 + topH + 1
  local botH = math.max(7, availH - topH - 1)

  detPanel.localX, detPanel.localY, detPanel.width, detPanel.height = 2, 1, leftW, topH
  detTitle.localX, detTitle.localY = 4, 2
  for i = 1, 5 do
    local y = 3 + (i - 1) * 2
    detectorRows[i].info.localX, detectorRows[i].info.localY = 4, y
    detectorRows[i].btnTrig.localX, detectorRows[i].btnTrig.localY = 2 + leftW - 21, y
    detectorRows[i].btnAct.localX, detectorRows[i].btnAct.localY   = 2 + leftW - 12, y
  end

  ctrlPanel.localX, ctrlPanel.localY, ctrlPanel.width, ctrlPanel.height = rightX, 1, rightW, topH
  ctrlTitle.localX, ctrlTitle.localY = rightX + 2, 2
  pinInput.localX, pinInput.localY = rightX + 2, 4
  pinInput.width = math.max(8, math.floor((rightW - 6) * 0.34))
  btnLogin.localX, btnLogin.localY = pinInput.localX + pinInput.width + 1, 4
  btnLogin.width = math.max(10, math.floor((rightW - 6) * 0.32))
  btnLogout.localX, btnLogout.localY = btnLogin.localX + btnLogin.width + 1, 4
  btnLogout.width = math.max(8, (rightX + rightW - 2) - btnLogout.localX)

  local halfCtrlW = math.max(14, math.floor((rightW - 5) / 2))
  btnAck.localX, btnAck.localY, btnAck.width = rightX + 2, 6, halfCtrlW
  btnReset.localX, btnReset.localY, btnReset.width = rightX + 3 + halfCtrlW, 6, halfCtrlW
  btnTestAlarm.localX, btnTestAlarm.localY, btnTestAlarm.width = rightX + 2, 8, halfCtrlW
  btnClearLog.localX, btnClearLog.localY, btnClearLog.width = rightX + 3 + halfCtrlW, 8, halfCtrlW
  pinHint.localX, pinHint.localY = rightX + 2, 10

  rsPanel.localX, rsPanel.localY, rsPanel.width, rsPanel.height = 2, botY, leftW, botH
  rsTitle.localX, rsTitle.localY = 4, botY + 1
  rsStatusLabel.localX, rsStatusLabel.localY = 4, botY + 2
  local ovHalfW = math.max(16, math.floor((leftW - 6) / 2))
  btnOvRWA.localX, btnOvRWA.localY, btnOvRWA.width   = 4, botY + 4, ovHalfW
  btnOvFST.localX, btnOvFST.localY, btnOvFST.width   = 5 + ovHalfW, botY + 4, ovHalfW
  btnOvZUKO.localX, btnOvZUKO.localY, btnOvZUKO.width = 4, botY + 6, ovHalfW
  btnOvEMA.localX, btnOvEMA.localY, btnOvEMA.width   = 5 + ovHalfW, botY + 6, ovHalfW
  btnClrOv.localX, btnClrOv.localY, btnClrOv.width   = 4, botY + 8, leftW - 4

  logPanel.localX, logPanel.localY, logPanel.width, logPanel.height = rightX, botY, rightW, botH
  logTitle.localX, logTitle.localY = rightX + 2, botY + 1
  for i = 1, #logLines do
    logLines[i].localX = rightX + 2
    logLines[i].localY = botY + 1 + i
    logLines[i].hidden = (1 + i) >= botH
  end

  local cfgH = math.max(24, availH)
  wizPanel.localX, wizPanel.localY, wizPanel.width, wizPanel.height = 2, 1, leftW, cfgH
  wizTitle.localX, wizTitle.localY = 4, 2
  wizStepBadge.localX, wizStepBadge.localY = 4, 4
  wizSummaryTxt.localX, wizSummaryTxt.localY = 4, 6
  btnWizStart.localX, btnWizStart.localY = 4, 8
  btnWizCancel.localX, btnWizCancel.localY = 28, 8
  btnWizTypePrev.localX, btnWizTypePrev.localY = 4, 10
  btnWizTypeNext.localX, btnWizTypeNext.localY = 15, 10
  wizTypeValue.localX, wizTypeValue.localY = 27, 10
  btnWizIoPrev.localX, btnWizIoPrev.localY = 4, 12
  btnWizIoNext.localX, btnWizIoNext.localY = 17, 12
  wizIoValue.localX, wizIoValue.localY = 30, 12
  btnWizLearn.localX, btnWizLearn.localY = 4, 14
  btnWizBlink.localX, btnWizBlink.localY = 30, 14
  wizFieldLabel.localX, wizFieldLabel.localY = 4, 16
  wizInput.localX, wizInput.localY, wizInput.width = 4, 17, math.max(20, leftW - 6)
  btnWizBack.localX, btnWizBack.localY = 4, 20
  btnWizNext.localX, btnWizNext.localY = 20, 20
  btnWizFinish.localX, btnWizFinish.localY = 38, 20
  wizHelp1.localX, wizHelp1.localY = 4, 23
  wizHelp2.localX, wizHelp2.localY = 4, 24

  cfgRightPanel.localX, cfgRightPanel.localY, cfgRightPanel.width, cfgRightPanel.height = rightX, 1, rightW, cfgH
  cfgRightTitle.localX, cfgRightTitle.localY = rightX + 2, 2
  cfgDetHeader.localX, cfgDetHeader.localY = rightX + 2, 4
  for i = 1, 4 do
    cfgDetLines[i].localX, cfgDetLines[i].localY = rightX + 2, 4 + i
  end
  local rBtnW = math.max(10, math.floor((rightW - 6) / 3))
  btnPrevDet.localX, btnPrevDet.localY, btnPrevDet.width = rightX + 2, 9, rBtnW
  btnNextDet.localX, btnNextDet.localY, btnNextDet.width = rightX + 3 + rBtnW, 9, rBtnW
  btnDelDet.localX, btnDelDet.localY, btnDelDet.width   = rightX + 4 + 2 * rBtnW, 9, rBtnW

  cfgOutHeader.localX, cfgOutHeader.localY = rightX + 2, 12
  for i = 1, 4 do
    cfgOutLines[i].localX, cfgOutLines[i].localY = rightX + 2, 12 + i
  end
  btnPrevOut.localX, btnPrevOut.localY, btnPrevOut.width = rightX + 2, 17, rBtnW
  btnNextOut.localX, btnNextOut.localY, btnNextOut.width = rightX + 3 + rBtnW, 17, rBtnW
  btnDelOut.localX, btnDelOut.localY, btnDelOut.width   = rightX + 4 + 2 * rBtnW, 17, rBtnW

  confirmGroup.localX, confirmGroup.localY, confirmGroup.width, confirmGroup.height = 1, 1, w, h
  confirmBackdrop.localX, confirmBackdrop.localY, confirmBackdrop.width, confirmBackdrop.height = 1, 1, w, h
  local boxW = math.min(64, math.max(40, w - 12))
  local boxH = 10
  local boxX = math.floor((w - boxW) / 2) + 1
  local boxY = math.floor((h - boxH) / 2) + 1
  confirmBox.localX, confirmBox.localY, confirmBox.width, confirmBox.height = boxX, boxY, boxW, boxH
  confirmTitleTxt.localX, confirmTitleTxt.localY = boxX + 3, boxY + 2
  confirmDescTxt.localX, confirmDescTxt.localY   = boxX + 3, boxY + 4
  btnConfirmYes.localX, btnConfirmYes.localY = boxX + 3, boxY + 7
  btnConfirmNo.localX, btnConfirmNo.localY   = boxX + 26, boxY + 7
end

refreshUI = function()
  layoutFullScreen()
  if state.authLevel < 2 then
    state.activeTab = "betrieb"
  end

  local out = computeOutputs()
  local isBetrieb = (state.activeTab == "betrieb")
  betriebGroup.hidden = not isBetrieb
  configGroup.hidden = isBetrieb

  btnTabBetrieb.colors.background = isBetrieb and C_ACCENT or C_BTN
  btnTabConfig.colors.background  = (not isBetrieb) and C_ACCENT or C_BTN

  if state.alarmActive and not state.testMode then
    bannerPanel.colors.background = C_ALARM
    statusLabel.text = state.alarmAcked and "FEUERALARM (QUITTIERT)" or "FEUERALARM AKTIV - EVAKUIERUNG / RWA"
  elseif state.testMode then
    bannerPanel.colors.background = C_WARN
    statusLabel.text = "TESTALARM-MODUS AKTIV"
  else
    bannerPanel.colors.background = C_OK
    statusLabel.text = "NORMALBETRIEB - KEIN ALARM"
  end

  local remText = ""
  if state.authLevel > 0 then
    local rem = math.max(0, math.ceil(PIN_TIMEOUT - (computer.uptime() - state.lastActivity)))
    remText = string.format(" (%ds)", rem)
  end
  authLabel.text = string.format("%s%s", LEVEL_NAMES[state.authLevel] or "Stufe 0", remText)

  if isBetrieb then
    for i = 1, 5 do
      local det = state.detectors[i]
      local row = detectorRows[i]
      if det then
        row.info.hidden, row.btnTrig.hidden, row.btnAct.hidden = false, false, false
        local statusTag = det.disabled and "ABGESCHALTET"
          or ((det.kind == "H" and det.latched) and "EINGERRASTET (H)"
          or (det.triggered and "AUSGELOEST" or "OK"))
        row.info.text = string.format("%s [%s|%s|%s] %s -> %s",
          det.id, det.kind, det.floor or "-", shortAddr(det.address), det.name, statusTag)
        row.btnAct.text = (det.kind == "H" and det.latched) and "Entrieg." or (det.disabled and "Einsch." or "Absch.")
      else
        row.info.hidden, row.btnTrig.hidden, row.btnAct.hidden = true, true, true
      end
    end

    rsStatusLabel.text = string.format("FST:%d ZUKO:%d EMA:%d HORN:%d RWA:%d",
      out.FST, out.ZUKO, out.EMA, out.HORN, out.RWA)

    local maxLogWidth = math.max(20, (logPanel.width or 48) - 4)
    local total = #state.logs
    local startIdx = math.max(1, total - #logLines + 1)
    for idx = 1, #logLines do
      local entry = state.logs[startIdx + idx - 1] or ""
      if #entry > maxLogWidth then
        entry = entry:sub(#entry - maxLogWidth + 1)
      end
      logLines[idx].text = entry
    end
  else
    local w = state.wizard
    if w.learning then
      wizStepBadge.text = "AUTO-LEARN AKTIV: Bitte jetzt Melder/Taster ausloesen!"
      btnWizLearn.text = "Learn stoppen"
      btnWizLearn.colors.background = C_ALARM
    else
      wizStepBadge.text = string.format("Schritt %d/6 %s", w.step, w.active and "[AKTIV]" or "[BEREIT]")
      btnWizLearn.text = "Auto-Learn (Signal)"
      btnWizLearn.colors.background = C_WARN
    end

    wizTypeValue.text = "Typ: " .. tostring(w.entryType)
    wizIoValue.text = "IO: " .. shortAddr(w.address) .. " (" .. #state.ioBlocks .. " im Netz)"
    wizSummaryTxt.text = string.format("Name:%s | Etage:%s | Grp:%s | IO:%s/S%d",
      (w.name ~= "" and w.name or "-"), w.floor, w.group, shortAddr(w.address), w.side)

    for i = 1, 4 do
      local d = state.detectors[i]
      if d then
        local mark = (i == state.selectedDetector) and "> " or "  "
        cfgDetLines[i].text = string.format("%s%s [%s] %s | %s/%s | %s:S%d",
          mark, d.id, d.kind, d.name, d.floor or "-", d.group or "-", shortAddr(d.address), d.side or 0)
      else
        cfgDetLines[i].text = ""
      end

      local o = state.outputs[i]
      if o then
        local mark = (i == state.selectedOutput) and "> " or "  "
        cfgOutLines[i].text = string.format("%s%s [%s] %s | %s/%s | %s:S%d",
          mark, o.id, o.entryType or o.role, o.name, o.floor or "-", o.group or "-", shortAddr(o.address), o.side or 0)
      else
        cfgOutLines[i].text = ""
      end
    end
  end

  confirmGroup.hidden = (state.confirmAction == nil)
  if state.confirmAction ~= nil then
    confirmTitleTxt.text = state.confirmTitle
    confirmDescTxt.text = state.confirmDetail
  end

  workspace:draw()
end

loadState()
syncWizardInputForStep()
computeOutputs()
appendLog("SYSTEM", "BMZ-HOST gestartet")
refreshUI()

local originalEventHandler = window.eventHandler
window.eventHandler = function(workspaceRef, windowRef, e1, e2, e3, e4, e5)
  if originalEventHandler then
    originalEventHandler(workspaceRef, windowRef, e1, e2, e3, e4, e5)
  end
  if e1 == "touch" or e1 == "key_down" then
    touchActivity()
  end
  pollRedstoneInputs()
  checkTimeout()
  refreshUI()
end
