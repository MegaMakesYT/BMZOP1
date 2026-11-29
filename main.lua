local component = require("component")
local computer = require("computer")
local Filesystem = require("Filesystem")
local GUI = require("GUI")
local system = require("System")

local dataDir = "/BMZ/data"
local cfgPath = dataDir .. "/bmz_state.cfg"
local logPath = dataDir .. "/bmz_events.log"

-- Hilfsfunktionen für MineOS Filesystem
local function readAll(path)
  if not Filesystem.exists(path) then
    return nil
  end
  local stream = Filesystem.open(path, "r")
  if not stream then
    return nil
  end
  local chunks = {}
  while true do
    local data = Filesystem.read(stream, math.huge)
    if not data or #data == 0 then
      break
    end
    table.insert(chunks, data)
  end
  Filesystem.close(stream)
  return table.concat(chunks)
end

local function writeAll(path, content)
  local stream = Filesystem.open(path, "w")
  if not stream then
    return false
  end
  Filesystem.write(stream, content)
  Filesystem.close(stream)
  return true
end

local function serialize(value, indent)
  indent = indent or ""
  local t = type(value)
  if t == "string" then
    return string.format("%q", value)
  elseif t == "number" or t == "boolean" then
    return tostring(value)
  elseif t == "table" then
    local parts = { "{\n" }
    local nextIndent = indent .. "  "
    for k, v in pairs(value) do
      local keyStr
      if type(k) == "string" and k:match("^[%a_][%w_]*$") then
        keyStr = k .. " = "
      else
        keyStr = "[" .. serialize(k, nextIndent) .. "] = "
      end
      table.insert(parts, nextIndent .. keyStr .. serialize(v, nextIndent) .. ",\n")
    end
    table.insert(parts, indent .. "}")
    return table.concat(parts)
  end
  return "nil"
end

local function deserialize(str)
  if not str or str == "" then
    return nil
  end
  local chunk, err = load("return " .. str, "bmz_state", "t", {})
  if not chunk then
    return nil, err
  end
  local ok, res = pcall(chunk)
  if not ok then
    return nil, res
  end
  return res
end

local function logEvent(category, message)
  if not Filesystem.exists(dataDir) then
    Filesystem.makeDirectory(dataDir)
  end
  local existing = readAll(logPath) or ""
  local ts = os.date and os.date("%Y-%m-%d %H:%M:%S") or string.format("%.1f", os.clock())
  local entry = string.format("[%s] [%s] %s\n", tostring(ts), tostring(category), tostring(message))
  writeAll(logPath, existing .. entry)
end

local function createDefaultState()
  return {
    auth = {
      level = 0, -- 0: Gast, 1: Bediener, 2: Techniker (1337), 3: Feuerwehr (9999)
      pins = { [2] = "1337", [3] = "9999" },
      lastActivity = os.clock(),
      timeoutSeconds = 120
    },
    alarm = {
      active = false,
      triggeredZoneId = nil,
      triggeredDetectorId = nil,
      acknowledged = false
    },
    ioBlocks = {},
    groups = {},
    zones = {},
    detectors = {},
    actuators = { rwa = {}, fst = {}, zuko = {}, ema = {} }
  }
end

local function saveState(state)
  if not Filesystem.exists(dataDir) then
    Filesystem.makeDirectory(dataDir)
  end
  local toSave = {
    alarm = state.alarm,
    ioBlocks = state.ioBlocks,
    groups = state.groups,
    zones = state.zones,
    detectors = state.detectors,
    actuators = state.actuators,
    auth = {
      pins = state.auth and state.auth.pins or { [2] = "1337", [3] = "9999" },
      timeoutSeconds = state.auth and state.auth.timeoutSeconds or 120
    }
  }
  return writeAll(cfgPath, serialize(toSave))
end

local function loadInitialState()
  if not Filesystem.exists(dataDir) then
    Filesystem.makeDirectory(dataDir)
  end
  if not Filesystem.exists(logPath) then
    writeAll(logPath, "")
  end
  local def = createDefaultState()
  local loaded = deserialize(readAll(cfgPath))
  if type(loaded) == "table" then
    for k, v in pairs(def) do
      if loaded[k] == nil then
        loaded[k] = v
      end
    end
    loaded.auth = loaded.auth or def.auth
    loaded.auth.level = 0
    loaded.auth.pins = loaded.auth.pins or def.auth.pins
    loaded.auth.lastActivity = os.clock()
    loaded.auth.timeoutSeconds = loaded.auth.timeoutSeconds or 120
    logEvent("SYSTEM", "Zustand geladen (Gast-Modus)")
    return loaded
  end
  saveState(def)
  logEvent("SYSTEM", "Standardkonfiguration erstellt")
  return def
end

-- Hardware-IO (Netzwerk-Redstone-Bloecke)
local function getProxy(address)
  if not address or address == "" then return nil end
  local ok, proxy = pcall(component.proxy, address)
  return (ok and proxy) and proxy or nil
end

local function listRedstoneBlocks()
  local blocks = {}
  for addr, compType in component.list("redstone") do
    table.insert(blocks, { address = addr, type = compType, label = addr:sub(1, 8) })
  end
  return blocks
end

local function readInput(address, channel)
  local proxy = getProxy(address)
  if not proxy then return 0, false end
  local ch = tonumber(channel) or 0
  if ch > 0 and proxy.getBundledInput then
    local val = proxy.getBundledInput(ch)
    if type(val) == "number" then return val, true end
  end
  if proxy.getInput then
    local ok, val = pcall(proxy.getInput, ch)
    if ok and type(val) == "number" then return val, true end
    local ok2, val2 = pcall(proxy.getInput)
    if ok2 and type(val2) == "number" then return val2, true end
  end
  return 0, false
end

local function writeOutput(address, channel, active)
  local proxy = getProxy(address)
  if not proxy then return false end
  local level = active and 15 or 0
  local ch = tonumber(channel) or 0
  if ch > 0 and proxy.setBundledOutput then
    local ok = pcall(proxy.setBundledOutput, ch, level)
    if ok then return true end
  end
  if proxy.setOutput then
    local ok = pcall(proxy.setOutput, ch, level)
    if ok then return true end
    return pcall(proxy.setOutput, level)
  end
  return false
end

local function applyActuators(state)
  if not state or not state.actuators then return end
  local alarmActive = state.alarm and state.alarm.active or false
  for category, list in pairs(state.actuators) do
    if type(list) == "table" then
      for _, act in ipairs(list) do
        local shouldActivate = alarmActive
        if act.manualOverride ~= nil then
          shouldActivate = act.manualOverride
        elseif category == "zuko" and act.releaseOnAlarm == false then
          shouldActivate = false
        end
        writeOutput(act.address, act.channel, shouldActivate)
        act.state = shouldActivate
      end
    end
  end
end

-- Logik-Engine
local function touchActivity(state)
  if state and state.auth then
    state.auth.lastActivity = os.clock()
  end
end

local function checkTimeout(state)
  if not state or not state.auth then return end
  local level = state.auth.level or 0
  if level > 0 then
    local timeout = state.auth.timeoutSeconds or 120
    local last = state.auth.lastActivity or os.clock()
    if (os.clock() - last) >= timeout then
      state.auth.level = 0
      logEvent("AUTH", "Automatischer Logout nach 120s Inaktivitaet (Stufe 0: Gast)")
    end
  end
end

local function loginWithPin(state, pin)
  if not state or not state.auth then return false, "Auth fehlt" end
  local pins = state.auth.pins or { [2] = "1337", [3] = "9999" }
  local targetLevel = nil
  if tostring(pin) == tostring(pins[3] or "9999") then
    targetLevel = 3
  elseif tostring(pin) == tostring(pins[2] or "1337") then
    targetLevel = 2
  end
  if targetLevel then
    state.auth.level = targetLevel
    state.auth.lastActivity = os.clock()
    logEvent("AUTH", "Login Stufe " .. targetLevel)
    return true, targetLevel
  end
  logEvent("AUTH", "Fehlgeschlagener PIN-Versuch")
  return false, "Ungueltige PIN"
end

local function setOperatorMode(state, enabled)
  if not state or not state.auth then return end
  state.auth.lastActivity = os.clock()
  if enabled then
    if (state.auth.level or 0) < 1 then
      state.auth.level = 1
      logEvent("AUTH", "Bedienermodus aktiviert (Stufe 1)")
    end
  else
    if (state.auth.level or 0) == 1 then
      state.auth.level = 0
      logEvent("AUTH", "Bedienermodus beendet (Stufe 0: Gast)")
    end
  end
end

local function acknowledgeAlarm(state)
  if state and state.alarm and state.alarm.active and not state.alarm.acknowledged then
    touchActivity(state)
    state.alarm.acknowledged = true
    logEvent("ALARM", "Alarm quittiert")
    return true
  end
  return false
end

local function resetAlarm(state)
  if not state or not state.alarm then return false, "Kein Alarm" end
  touchActivity(state)
  for _, det in ipairs(state.detectors or {}) do
    if det.type == "H" and det.latched then
      logEvent("ALARM", "Rueckstellung blockiert: Handmelder (H) rastend")
      return false, "Handmelder (H) steht noch an"
    end
  end
  state.alarm.active = false
  state.alarm.acknowledged = false
  state.alarm.triggeredZoneId = nil
  state.alarm.triggeredDetectorId = nil
  for _, det in ipairs(state.detectors or {}) do
    det.triggered = false
    det.latched = false
  end
  applyActuators(state)
  logEvent("ALARM", "BMZ zurueckgestellt")
  return true, "Zurueckgestellt"
end

local function stepEngine(state)
  if not state then return end
  checkTimeout(state)
  local alarmChanged = false
  for _, det in ipairs(state.detectors or {}) do
    local val = readInput(det.address, det.channel)
    local threshold = tonumber(det.threshold) or 1
    local isActive = (tonumber(val) or 0) >= threshold
    det.lastValue = val
    if isActive then
      if not det.triggered then
        det.triggered = true
        if det.type == "H" then det.latched = true end
        if not state.alarm.active then
          state.alarm.active = true
          state.alarm.acknowledged = false
          state.alarm.triggeredZoneId = det.zoneId
          state.alarm.triggeredDetectorId = det.id
          alarmChanged = true
          logEvent("ALARM", string.format("FEUERALARM Melder '%s' (%s, %s, Wert %s)",
            tostring(det.name or det.id), tostring(det.type or "M"), tostring(det.zoneId or "-"), tostring(val)))
        end
      end
    elseif det.type ~= "H" then
      det.triggered = false
    end
  end
  applyActuators(state)
  if alarmChanged then
    saveState(state)
  end
end

-- UI & App
local workspace, window = system.addWindow(GUI.filledWindow(1, 1, 120, 35, 0x1E2229))
window.label = "BMZ-HOST SingleFile"

local state = loadInitialState()
local activeScreen = "betrieb"
local refreshUI

local function addLabel(parent, x, y, w, h, text, color)
  local lbl = GUI.label(x, y, w, h, color or 0xE6EDF3, tostring(text))
  parent:addChild(lbl)
  return lbl
end

local function addButton(parent, x, y, w, h, text, bg, fg, onTouch)
  local btn = GUI.button(x, y, w, h, bg or 0x2D333B, fg or 0xFFFFFF, bg or 0x3B434E, 0xFFFFFF, tostring(text))
  btn.onTouch = onTouch
  parent:addChild(btn)
  return btn
end

local function getLevelName(level)
  if level == 3 then return "Stufe 3: Feuerwehr"
  elseif level == 2 then return "Stufe 2: Techniker"
  elseif level == 1 then return "Stufe 1: Bediener" end
  return "Stufe 0: Gast"
end

local function promptPinDialog()
  local container = GUI.container(1, 1, workspace.width, workspace.height)
  local panel = GUI.panel(math.floor((workspace.width - 46) / 2), math.floor((workspace.height - 11) / 2), 46, 11, 0x252A32)
  container:addChild(panel)
  addLabel(container, panel.x + 2, panel.y + 1, 42, 1, "PIN-LOGIN (Techniker: 1337 | Feuerwehr: 9999)", 0x58A6FF)
  local input = GUI.input(panel.x + 2, panel.y + 3, 42, 3, 0x161B22, 0xFFFFFF, 0x6E7681, 0x161B22, 0xFFFFFF, "", "PIN eingeben...")
  container:addChild(input)
  local statusLbl = addLabel(container, panel.x + 2, panel.y + 6, 42, 1, "", 0xFF7B72)

  addButton(container, panel.x + 2, panel.y + 7, 18, 3, "Bestaetigen", 0x238636, 0xFFFFFF, function()
    local ok, res = loginWithPin(state, input.text)
    if ok then
      container:remove()
      refreshUI()
    else
      statusLbl.text = tostring(res or "Falsche PIN")
      workspace:draw()
    end
  end)

  addButton(container, panel.x + 26, panel.y + 7, 18, 3, "Abbrechen", 0x30363D, 0xFFFFFF, function()
    container:remove()
    workspace:draw()
  end)

  workspace:addChild(container)
  workspace:draw()
end

local function promptCreateDialog(title, label1, ph1, label2, ph2, onSubmit)
  local hasSecond = (label2 ~= nil)
  local boxH = hasSecond and 15 or 12
  local container = GUI.container(1, 1, workspace.width, workspace.height)
  local panel = GUI.panel(math.floor((workspace.width - 54) / 2), math.floor((workspace.height - boxH) / 2), 54, boxH, 0x252A32)
  container:addChild(panel)
  addLabel(container, panel.x + 2, panel.y + 1, 50, 1, title, 0x58A6FF)
  addLabel(container, panel.x + 2, panel.y + 2, 50, 1, label1, 0x8B949E)
  local input1 = GUI.input(panel.x + 2, panel.y + 3, 50, 3, 0x161B22, 0xFFFFFF, 0x6E7681, 0x161B22, 0xFFFFFF, "", ph1 or "")
  container:addChild(input1)

  local input2 = nil
  local btnY = panel.y + 7
  if hasSecond then
    addLabel(container, panel.x + 2, panel.y + 6, 50, 1, label2, 0x8B949E)
    input2 = GUI.input(panel.x + 2, panel.y + 7, 50, 3, 0x161B22, 0xFFFFFF, 0x6E7681, 0x161B22, 0xFFFFFF, "", ph2 or "")
    container:addChild(input2)
    btnY = panel.y + 11
  end

  addButton(container, panel.x + 2, btnY, 22, 3, "Anlegen", 0x238636, 0xFFFFFF, function()
    local v1 = input1.text
    local v2 = input2 and input2.text or nil
    container:remove()
    if onSubmit then onSubmit(v1, v2) end
    refreshUI()
  end)

  addButton(container, panel.x + 30, btnY, 22, 3, "Abbrechen", 0x30363D, 0xFFFFFF, function()
    container:remove()
    workspace:draw()
  end)

  workspace:addChild(container)
  workspace:draw()
end

local function renderBetrieb()
  local w, h = window.width, window.height
  local alarmActive = state.alarm and state.alarm.active or false
  local acknowledged = state.alarm and state.alarm.acknowledged or false
  local level = state.auth and state.auth.level or 0

  local bannerColor = alarmActive and (acknowledged and 0x9E4700 or 0xB61827) or 0x1A472A
  local bannerText = alarmActive and (acknowledged and "FEUERALARM (QUITTIERT)" or "FEUERALARM AKTIV!") or "NORMALBETRIEB - KEIN ALARM"

  window:addChild(GUI.panel(1, 2, w, 3, bannerColor))
  addLabel(window, 3, 3, w - 30, 1, bannerText, 0xFFFFFF)
  addLabel(window, w - 28, 3, 26, 1, getLevelName(level), 0xFFFFFF)

  local y = 6
  addLabel(window, 3, y, w - 6, 1, string.format("Gruppen: %d | Meldergruppen: %d | Melder: %d",
    #(state.groups or {}), #(state.zones or {}), #(state.detectors or {})), 0x9BA3B0)

  if alarmActive then
    y = y + 2
    addLabel(window, 3, y, w - 6, 1, string.format("Ausloesung -> Melder: %s | Gruppe/Abschnitt: %s",
      tostring(state.alarm.triggeredDetectorId or "-"), tostring(state.alarm.triggeredZoneId or "-")), 0xFF7B72)
  end

  local actY = y + 2
  addLabel(window, 3, actY, w - 6, 1, "Aktoren-Status (RWA / FST / ZuKo / EMA):", 0xE6EDF3)
  actY = actY + 1
  for _, cat in ipairs({ "rwa", "fst", "zuko", "ema" }) do
    addLabel(window, 5, actY, w - 8, 1, string.format("%s: %d konfiguriert", string.upper(cat), #((state.actuators and state.actuators[cat]) or {})), 0x8B949E)
    actY = actY + 1
  end

  local btnY = h - 7
  addButton(window, 3, btnY, 20, 3, "Alarm quittieren", 0x9E4700, 0xFFFFFF, function()
    acknowledgeAlarm(state)
    refreshUI()
  end)
  addButton(window, 25, btnY, 22, 3, "BMZ zurueckstellen", 0x238636, 0xFFFFFF, function()
    resetAlarm(state)
    refreshUI()
  end)
  addButton(window, 49, btnY, 22, 3, (level >= 1) and "Gast (Stufe 0)" or "Bediener (Stufe 1)", 0x2D333B, 0xFFFFFF, function()
    setOperatorMode(state, level < 1)
    refreshUI()
  end)
  addButton(window, 73, btnY, 20, 3, "PIN (1337 / 9999)", 0x1F6FEB, 0xFFFFFF, promptPinDialog)
  addButton(window, 95, btnY, math.max(12, w - 98), 3, "Konfiguration", (level >= 2) and 0x6E40C9 or 0x30363D, 0xFFFFFF, function()
    activeScreen = "config"
    refreshUI()
  end)
end

local function renderConfig()
  local w, h = window.width, window.height
  local level = state.auth and state.auth.level or 0
  addLabel(window, 3, 2, w - 6, 1, "BMZ KONFIGURATION (" .. getLevelName(level) .. ")", 0x58A6FF)

  if level < 2 then
    addLabel(window, 3, 5, w - 6, 2, "Zugriff verweigert: Fuer die Konfiguration ist mindestens Techniker-Stufe 2 (PIN 1337) erforderlich.", 0xFF7B72)
    addButton(window, 3, 9, 20, 3, "Zurueck zum Betrieb", 0x2D333B, 0xFFFFFF, function()
      activeScreen = "betrieb"
      refreshUI()
    end)
    return
  end

  state._configTab = state._configTab or "io"
  local tabs = {
    { id = "io", label = "Redstone I/O" },
    { id = "groups", label = "Gruppen" },
    { id = "zones", label = "Meldergruppen" },
    { id = "detectors", label = "Melder (M/H)" },
    { id = "actuators", label = "Aktoren" }
  }
  local tx = 3
  for _, t in ipairs(tabs) do
    addButton(window, tx, 4, 18, 2, t.label, (state._configTab == t.id) and 0x1F6FEB or 0x2D333B, 0xFFFFFF, function()
      state._configTab = t.id
      refreshUI()
    end)
    tx = tx + 19
  end

  local bodyY = 7
  if state._configTab == "io" then
    state.ioBlocks = listRedstoneBlocks()
    addLabel(window, 3, bodyY, w - 6, 1, "Gefundene Netzwerk-Redstone-Bloecke: " .. #state.ioBlocks, 0xE6EDF3)
    for i, blk in ipairs(state.ioBlocks) do
      if bodyY + i + 1 < h - 5 then
        addLabel(window, 5, bodyY + i, w - 8, 1, string.format("%d. %s (%s)", i, tostring(blk.address), tostring(blk.type)), 0x8B949E)
      end
    end
  elseif state._configTab == "groups" then
    addLabel(window, 3, bodyY, 50, 1, "Geschoss- / Gebaeudegruppen: " .. #state.groups, 0xE6EDF3)
    addButton(window, w - 18, bodyY, 15, 1, "+ Neu", 0x238636, 0xFFFFFF, function()
      promptCreateDialog("Neue Gruppe", "Gruppenname", "z. B. EG / Halle A", nil, nil, function(name)
        table.insert(state.groups, { id = "G" .. (#state.groups + 1), name = (name ~= "" and name) or ("Gruppe " .. (#state.groups + 1)) })
        saveState(state)
      end)
    end)
    for i, g in ipairs(state.groups) do
      local rowY = bodyY + i + 1
      if rowY < h - 5 then
        addLabel(window, 5, rowY, w - 18, 1, string.format("[%s] %s", tostring(g.id), tostring(g.name)), 0x8B949E)
        addButton(window, w - 10, rowY, 7, 1, "Loesch", 0x9E2A2B, 0xFFFFFF, function()
          table.remove(state.groups, i)
          saveState(state)
          refreshUI()
        end)
      end
    end
  elseif state._configTab == "zones" then
    addLabel(window, 3, bodyY, 50, 1, "Meldergruppen / Abschnitte: " .. #state.zones, 0xE6EDF3)
    addButton(window, w - 18, bodyY, 15, 1, "+ Neu", 0x238636, 0xFFFFFF, function()
      promptCreateDialog("Neue Meldergruppe", "Bezeichnung", "z. B. Abschnitt 01", "Gruppen-ID", "G1", function(name, gid)
        table.insert(state.zones, {
          id = "MG" .. (#state.zones + 1),
          name = (name ~= "" and name) or ("Abschnitt " .. (#state.zones + 1)),
          groupId = (gid and gid ~= "" and gid) or (state.groups[1] and state.groups[1].id) or "G1"
        })
        saveState(state)
      end)
    end)
    for i, z in ipairs(state.zones) do
      local rowY = bodyY + i + 1
      if rowY < h - 5 then
        addLabel(window, 5, rowY, w - 18, 1, string.format("[%s] %s (Gruppe: %s)", tostring(z.id), tostring(z.name), tostring(z.groupId)), 0x8B949E)
        addButton(window, w - 10, rowY, 7, 1, "Loesch", 0x9E2A2B, 0xFFFFFF, function()
          table.remove(state.zones, i)
          saveState(state)
          refreshUI()
        end)
      end
    end
  elseif state._configTab == "detectors" then
    addLabel(window, 3, bodyY, 75, 1, "Melder (M = Automatisch, H = Handmelder rastend): " .. #state.detectors, 0xE6EDF3)
    addButton(window, w - 18, bodyY, 15, 1, "+ Neu", 0x238636, 0xFFFFFF, function()
      promptCreateDialog("Neuer Melder", "Name", "Rauchmelder 1", "Typ;Adresse;Kanal", "M;addr;0", function(name, spec)
        local p = {}
        for tok in tostring(spec or "M;;0"):gmatch("[^;]+") do table.insert(p, tok) end
        local dType = (string.upper(tostring(p[1] or "M")) == "H") and "H" or "M"
        table.insert(state.detectors, {
          id = "M" .. (#state.detectors + 1),
          name = (name ~= "" and name) or ("Melder " .. (#state.detectors + 1)),
          type = dType,
          zoneId = (state.zones[1] and state.zones[1].id) or "MG1",
          address = p[2] or "",
          channel = tonumber(p[3]) or 0,
          threshold = 1,
          triggered = false,
          latched = false
        })
        saveState(state)
      end)
    end)
    for i, d in ipairs(state.detectors) do
      local rowY = bodyY + i + 1
      if rowY < h - 5 then
        addLabel(window, 5, rowY, w - 18, 1, string.format("[%s] %s | Typ %s | %s / Ch %s",
          tostring(d.id), tostring(d.name), tostring(d.type), tostring(d.address), tostring(d.channel)), 0x8B949E)
        addButton(window, w - 10, rowY, 7, 1, "Loesch", 0x9E2A2B, 0xFFFFFF, function()
          table.remove(state.detectors, i)
          saveState(state)
          refreshUI()
        end)
      end
    end
  elseif state._configTab == "actuators" then
    addLabel(window, 3, bodyY, 60, 1, "Aktoren (RWA, FST, ZuKo, EMA)", 0xE6EDF3)
    addButton(window, w - 18, bodyY, 15, 1, "+ Neu", 0x238636, 0xFFFFFF, function()
      promptCreateDialog("Neuer Aktor", "Name", "RWA Klappe 1", "Art;Adresse;Kanal", "RWA;addr;0", function(name, spec)
        local p = {}
        for tok in tostring(spec or "RWA;;0"):gmatch("[^;]+") do table.insert(p, tok) end
        local cat = string.lower(tostring(p[1] or "rwa"))
        if not state.actuators[cat] then cat = "rwa" end
        table.insert(state.actuators[cat], {
          id = string.upper(cat) .. (#state.actuators[cat] + 1),
          name = (name ~= "" and name) or (string.upper(cat) .. " Aktor"),
          address = p[2] or "",
          channel = tonumber(p[3]) or 0,
          releaseOnAlarm = true,
          state = false
        })
        saveState(state)
      end)
    end)
    local row = 1
    for _, cat in ipairs({ "rwa", "fst", "zuko", "ema" }) do
      for idx, a in ipairs(state.actuators[cat] or {}) do
        local rowY = bodyY + row + 1
        if rowY < h - 5 then
          addLabel(window, 5, rowY, w - 18, 1, string.format("[%s] %s -> Addr %s / Ch %s",
            string.upper(cat), tostring(a.name), tostring(a.address), tostring(a.channel)), 0x8B949E)
          addButton(window, w - 10, rowY, 7, 1, "Loesch", 0x9E2A2B, 0xFFFFFF, function()
            table.remove(state.actuators[cat], idx)
            saveState(state)
            refreshUI()
          end)
          row = row + 1
        end
      end
    end
  end

  addButton(window, 3, h - 4, 22, 3, "Zurueck zum Betrieb", 0x2D333B, 0xFFFFFF, function()
    activeScreen = "betrieb"
    refreshUI()
  end)
end

refreshUI = function()
  window:removeChildren()
  if activeScreen == "betrieb" then
    renderBetrieb()
  else
    renderConfig()
  end
  workspace:draw()
end

refreshUI()

window.eventHandler = function(workspaceRef, windowRef, event, ...)
  if event == "touch" or event == "key_down" then
    touchActivity(state)
  end
  stepEngine(state)
  refreshUI()
end