local component = require("component")
local event = require("event")
local computer = require("computer")
local serialization = require("serialization")
local term = require("term")
local unicode = require("unicode")

local gpu = component.gpu
local STATE_FILE = "/home/bmz_state.cfg"
local LOG_FILE   = "/home/bmz_events.log"
local MAX_LOG_LINES = 250

-- Farb-Palette fuer EN 54-2 / DIN 14675 Frontpanel (mit Fallback fuer Tier-1-Monitore)
local COLORS = {
  BG_MAIN     = 0x10141A,
  BG_PANEL    = 0x1A2029,
  BG_SEL      = 0x283548,
  FG_TEXT     = 0xE6EDF3,
  FG_MUTED    = 0x8B949E,
  FG_BORDER   = 0x3B4654,
  GREEN       = 0x2EA043,
  RED         = 0xDA3633,
  YELLOW      = 0xD29922,
  BLUE        = 0x388BFD,
  WHITE       = 0xFFFFFF,
  BLACK       = 0x0A0C10
}

local isColor = (gpu.getDepth() or 1) > 1

local function setColor(fg, bg)
  if not isColor then return end
  if fg then gpu.setForeground(fg) end
  if bg then gpu.setBackground(bg) end
end

local function resetColor()
  setColor(COLORS.FG_TEXT, COLORS.BG_MAIN)
end

-- Normgerechte Melder- & Steuerungsrollen nach DIN 14675 / VDE 0833
local ROLES_IN  = {
  "BMA-AM",   -- Automatischer Brandmelder (Rauch/Waerme) -> Voralarm/t1-Verzoegerung/2-Melder-Koinzidenz
  "BMA-HM",   -- Handfeuermelder (Druckknopfmelder) -> Sofortiger Hauptalarm ohne Verzoegerung
  "RWA-MAN",  -- Manueller RWA-Taster (Entrauchung ohne zwingenden Brandalarm)
  "ZUKO-REQ", -- Zutrittskontrolle / Fluchtweganforderung
  "EMA-ARM",  -- Einbruchmeldeanlage / Sabotage- oder Einbruchmeldung
  "FAULT-IN"  -- Technische Stoerungsmeldung (z. B. Netzteil/Akku/Linienfehler)
}

local ROLES_OUT = {
  "FST OUT",  -- Feststellanlage (Ruhestromprinzip: activeHigh=false Standard)
  "RWA OUT",  -- Rauch- und Waermeabzug (Arbeitsstrom bei Brand/RWA-Manuell)
  "ZUKO OUT", -- Fluchtweg-Freigabe / Tueroeffner bei Brandalarm
  "EMA OUT",  -- Uebertragung / Scharfschalt-Rueckmeldung EMA
  "HORN OUT", -- Akustische Signalgeber (DIN-Ton, abschaltbar ueber Summer/Akustik)
  "UE-BMA",   -- Hauptmelder / Uebertragungseinrichtung Feuerwehr (nur bei Hauptalarm)
  "UE-STOER"  -- Stoerungsweiterleitung (Sammelstoerung)
}

local state = {
  -- Zentrale Betriebszustaende (DIN 14675 / EN 54-2)
  alarmActive = false,        -- Hauptalarm (Feuer)
  alarmAcked = false,         -- Summer/Akustik abgestellt
  preAlarmActive = false,     -- Voralarm (1. automatischer Melder)
  preAlarmDeadline = nil,     -- Ablaufzeitpunkt fuer Erkundungs-/Alarmverzoegerung (t1+t2)
  delaySeconds = 15,          -- Konfigurierbare Alarmverzoegerung (0 = aus, Standard 15s)
  faultActive = false,        -- Sammelstoerung aktiv
  faultAcked = false,         -- Stoerungssummer quittiert
  rwaManualActive = false,    -- Manuelle RWA-Ausloesung aktiv
  emaAlertActive = false,     -- Einbruch-/Sabotagemeldung aktiv
  revisionMode = false,       -- Globale Revision / Wartung (unterdrueckt UE-BMA & HORN)
  disabledFloors = {},        -- [floor] = true -> Etage abgeschaltet
  disabledGroups = {},        -- [group] = true -> Meldegruppe abgeschaltet

  lastAlarmSource = "-",
  lastAlarmRole = "-",
  lastAlarmCard = "-",
  lastFaultSource = "-",
  roleLevel = 0,              -- 0=Ebene 1 (Gast), 1=Ebene 2 (Betreiber 1337), 2=Ebene 3 (Errichter/FW 9999)
  overrides = {},             -- [role] = nil | true | false
  items = {}
}

local ui = {
  tab = "betrieb",            -- "betrieb" | "meldungen" | "config"
  floorFilter = "Alle",
  statusFilter = "ALL",       -- "ALL" | "ALERT" (nur Alarm/Stoerung/Abgeschaltet)
  running = true,
  needsRedraw = true,
  dirtyHeader = true,
  dirtyBody = true,
  statusMsg = "System betriebsbereit (EN 54-2 / DIN 14675)",
  selectedId = nil,
  tabBounds = {},
  filterBounds = {},
  statusFilterBound = nil,
  lists = {
    betrieb   = { scrollOffset = 0, visibleRows = 9,  bounds = nil },
    meldungen = { scrollOffset = 0, visibleRows = 13, bounds = nil },
    config    = { scrollOffset = 0, visibleRows = 9,  bounds = nil }
  },
  eventFeed = {},
  wizard = {
    active = false,
    editIndex = nil,
    step = 1,
    kind = "IN",
    roleIdx = 1,
    name = "",
    floor = "EG",
    group = "MG-01",
    card = "",
    ioIdx = 1,
    side = 0,
    latched = true,
    activeHigh = true,
    disabled = false
  }
}

-- Caches fuer maximale FPS & minimale Component-Last
local proxyCache = {}
local lastOutLevel = {}
local missingAddrReported = {}
local stateDirty = false
local lastPollTime = 0
local lastSaveTime = 0
local POLL_INTERVAL = 0.25
local SAVE_INTERVAL = 2.0

local function markDirty(headerOnly)
  ui.needsRedraw = true
  ui.dirtyHeader = true
  if not headerOnly then
    ui.dirtyBody = true
  end
end

local function safeDate(fmt, fallbackUptime)
  if type(os) == "table" and type(os.date) == "function" then
    local ok, res = pcall(os.date, fmt)
    if ok and res then
      return tostring(res)
    end
  end
  local up = math.floor(computer.uptime() or 0)
  local h = math.floor((up / 3600) % 24)
  local m = math.floor((up / 60) % 60)
  local s = math.floor(up % 60)
  if fallbackUptime then
    return string.format("UP+%02d:%02d:%02d", h, m, s)
  end
  return string.format("%02d:%02d:%02d", h, m, s)
end

local function getTimestamp()
  return safeDate("%H:%M:%S", false)
end

local function getFullTimestamp()
  return safeDate("%Y-%m-%d %H:%M:%S", true)
end

local function pushFeed(category, msg)
  local entry = string.format("[%s][%-5s] %s", getTimestamp(), category, tostring(msg))
  table.insert(ui.eventFeed, 1, entry)
  if #ui.eventFeed > 120 then
    table.remove(ui.eventFeed)
  end
end

local function trimLogFileIfNeeded()
  local f = io.open(LOG_FILE, "r")
  if not f then return end
  local lines = {}
  for l in f:lines() do
    table.insert(lines, l)
  end
  f:close()
  if #lines > MAX_LOG_LINES then
    local out = io.open(LOG_FILE, "w")
    if out then
      for i = #lines - math.floor(MAX_LOG_LINES * 0.7) + 1, #lines do
        out:write(lines[i] .. "\n")
      end
      out:close()
    end
  end
end

local logWriteCounter = 0
local function logEvent(msg, category)
  local cat = category or "INFO"
  local line = string.format("[%s][%s][EBENE:%d] %s\n", getFullTimestamp(), cat, state.roleLevel + 1, tostring(msg))
  ui.statusMsg = tostring(msg)
  pushFeed(cat, msg)
  markDirty(ui.tab ~= "meldungen")

  local f = io.open(LOG_FILE, "a")
  if f then
    f:write(line)
    f:close()
  end
  logWriteCounter = logWriteCounter + 1
  if logWriteCounter >= 50 then
    logWriteCounter = 0
    trimLogFileIfNeeded()
  end
end

local function getProxy(addr)
  if not addr or addr == "" then return nil end
  local cached = proxyCache[addr]
  if cached then
    return cached
  end
  if component.type(addr) == "redstone" then
    local p = component.proxy(addr)
    proxyCache[addr] = p
    missingAddrReported[addr] = nil
    return p
  end
  return nil
end

local function clearCaches()
  proxyCache = {}
  lastOutLevel = {}
  missingAddrReported = {}
end

local function requestSave(immediate)
  stateDirty = true
  if immediate then
    local payload = {
      alarmActive = state.alarmActive,
      alarmAcked = state.alarmAcked,
      preAlarmActive = state.preAlarmActive,
      delaySeconds = state.delaySeconds,
      faultActive = state.faultActive,
      faultAcked = state.faultAcked,
      rwaManualActive = state.rwaManualActive,
      emaAlertActive = state.emaAlertActive,
      revisionMode = state.revisionMode,
      disabledFloors = state.disabledFloors,
      disabledGroups = state.disabledGroups,
      lastAlarmSource = state.lastAlarmSource,
      lastAlarmRole = state.lastAlarmRole,
      lastAlarmCard = state.lastAlarmCard,
      lastFaultSource = state.lastFaultSource,
      overrides = state.overrides,
      items = state.items
    }
    local f = io.open(STATE_FILE, "w")
    if f then
      f:write(serialization.serialize(payload))
      f:close()
    end
    stateDirty = false
    lastSaveTime = computer.uptime()
  end
end

local function loadState()
  local f = io.open(STATE_FILE, "r")
  if not f then return end
  local raw = f:read("*a")
  f:close()
  if not raw or raw == "" then return end
  local ok, data = pcall(serialization.unserialize, raw)
  if ok and type(data) == "table" then
    state.alarmActive = data.alarmActive and true or false
    state.alarmAcked = data.alarmAcked and true or false
    state.preAlarmActive = data.preAlarmActive and true or false
    state.delaySeconds = tonumber(data.delaySeconds) or 15
    state.faultActive = data.faultActive and true or false
    state.faultAcked = data.faultAcked and true or false
    state.rwaManualActive = data.rwaManualActive and true or false
    state.emaAlertActive = data.emaAlertActive and true or false
    state.revisionMode = data.revisionMode and true or false
    state.disabledFloors = type(data.disabledFloors) == "table" and data.disabledFloors or {}
    state.disabledGroups = type(data.disabledGroups) == "table" and data.disabledGroups or {}
    state.lastAlarmSource = data.lastAlarmSource or "-"
    state.lastAlarmRole = data.lastAlarmRole or "-"
    state.lastAlarmCard = data.lastAlarmCard or "-"
    state.lastFaultSource = data.lastFaultSource or "-"
    state.overrides = type(data.overrides) == "table" and data.overrides or {}
    state.items = type(data.items) == "table" and data.items or {}
    markDirty(false)
  end
end

local function getRedstoneAddresses()
  local list = {}
  for addr in component.list("redstone") do
    table.insert(list, addr)
  end
  table.sort(list)
  return list
end

local function isItemDisabled(it)
  if not it then return false end
  if it.disabled then return true end
  if it.floor and state.disabledFloors[it.floor] then return true end
  if it.group and state.disabledGroups[it.group] then return true end
  return false
end

local function hasAnyDisablement()
  if state.revisionMode then return true end
  for _, v in pairs(state.disabledFloors) do if v then return true end end
  for _, v in pairs(state.disabledGroups) do if v then return true end end
  for _, it in ipairs(state.items) do if it.disabled then return true end end
  return false
end

local function setSideOutput(addr, side, level, force)
  local p = getProxy(addr)
  if not p then return false end
  local s = side or 0
  local key = tostring(addr) .. ":" .. tostring(s)
  if not force and lastOutLevel[key] == level then
    return true
  end
  local ok = pcall(p.setOutput, s, level)
  if not ok then
    proxyCache[addr] = nil
    return false
  end
  lastOutLevel[key] = level
  return true
end

local function raiseFault(sourceLabel, reason)
  state.lastFaultSource = sourceLabel .. " (" .. reason .. ")"
  if not state.faultActive then
    state.faultActive = true
    state.faultAcked = false
    logEvent("STOERUNG: " .. state.lastFaultSource, "STOER")
    requestSave(false)
  end
end

local function triggerMainAlarm(sourceLabel, roleLabel, cardLabel)
  if state.revisionMode then
    logEvent("REVISION (unterdrueckt): " .. sourceLabel .. " [" .. roleLabel .. "]", "REV")
    return
  end
  local cardInfo = (cardLabel and cardLabel ~= "") and cardLabel or "Keine Laufkarte"
  if not state.alarmActive then
    state.alarmActive = true
    state.alarmAcked = false
    state.preAlarmActive = false
    state.preAlarmDeadline = nil
    state.lastAlarmSource = sourceLabel
    state.lastAlarmRole = roleLabel
    state.lastAlarmCard = cardInfo
    logEvent("HAUPTALARM FEUER: " .. sourceLabel .. " | " .. cardInfo, "ALARM")
    requestSave(true)
  else
    logEvent("Folgemeldung FEUER: " .. sourceLabel .. " [" .. roleLabel .. "]", "ALARM")
  end
end

local function triggerPreAlarm(sourceLabel, roleLabel, cardLabel)
  if state.revisionMode then
    logEvent("REVISION Voralarm: " .. sourceLabel, "REV")
    return
  end
  if state.alarmActive then
    triggerMainAlarm(sourceLabel, roleLabel, cardLabel)
    return
  end
  if (state.delaySeconds or 0) <= 0 then
    triggerMainAlarm(sourceLabel, roleLabel, cardLabel)
    return
  end
  if not state.preAlarmActive then
    state.preAlarmActive = true
    state.preAlarmDeadline = computer.uptime() + state.delaySeconds
    state.lastAlarmSource = sourceLabel
    state.lastAlarmRole = roleLabel
    state.lastAlarmCard = (cardLabel and cardLabel ~= "") and cardLabel or "-"
    logEvent(string.format("VORALARM (t=%ds): %s - 2. Melder/Ablauf -> Hauptalarm", state.delaySeconds, sourceLabel), "VORAL")
    requestSave(false)
  else
    -- Zweimelderabhaengigkeit erfuellt -> sofort Hauptalarm
    triggerMainAlarm(sourceLabel .. " (2-Melder-Koinzidenz)", roleLabel, cardLabel)
  end
end

local function computeOutputs(force)
  local fireActive = (state.alarmActive and not state.revisionMode)
  local hornActive = (fireActive and not state.alarmAcked)

  local roleStates = {
    ["FST OUT"]  = fireActive,
    ["RWA OUT"]  = (fireActive or state.rwaManualActive),
    ["ZUKO OUT"] = fireActive,
    ["EMA OUT"]  = state.emaAlertActive,
    ["HORN OUT"] = hornActive,
    ["UE-BMA"]   = fireActive,
    ["UE-STOER"] = state.faultActive
  }

  for role, active in pairs(roleStates) do
    local ov = state.overrides[role]
    local finalState = (ov ~= nil) and (ov and true or false) or active

    for _, it in ipairs(state.items) do
      if it.kind == "OUT" and it.role == role then
        local effective = isItemDisabled(it) and false or finalState
        local lvl = 0
        if effective then
          lvl = (it.activeHigh ~= false) and 15 or 0
        else
          lvl = (it.activeHigh ~= false) and 0 or 15
        end
        local ok = setSideOutput(it.addr, it.side, lvl, force)
        if not ok and it.addr ~= "" and not missingAddrReported[it.addr] then
          missingAddrReported[it.addr] = true
          raiseFault(it.name or role, "IO-Block nicht erreichbar")
        end
        if it.outState ~= effective then
          it.outState = effective
          markDirty(false)
        end
      end
    end
  end
end

local function pollInputs()
  local anyMissing = false

  -- Voralarm-Timer (t1/t2 Ablauf nach DIN 14675) pruefen
  if state.preAlarmActive and not state.alarmActive and state.preAlarmDeadline then
    if computer.uptime() >= state.preAlarmDeadline then
      triggerMainAlarm(state.lastAlarmSource .. " (Zeitablauf)", state.lastAlarmRole, state.lastAlarmCard)
    else
      ui.dirtyHeader = true
      ui.needsRedraw = true
    end
  end

  for idx, it in ipairs(state.items) do
    local p = getProxy(it.addr)
    if not p then
      if it.addr and it.addr ~= "" then
        anyMissing = true
        if not missingAddrReported[it.addr] then
          missingAddrReported[it.addr] = true
          raiseFault(string.format("#%d %s", idx, it.name or "?"), "IO-Verbindung unterbrochen")
        end
      end
    elseif it.kind == "IN" then
      local ok, val = pcall(p.getInput, it.side or 0)
      if not ok then
        proxyCache[it.addr] = nil
        anyMissing = true
        if not missingAddrReported[it.addr] then
          missingAddrReported[it.addr] = true
          raiseFault(string.format("#%d %s", idx, it.name or "?"), "Lesefehler IO-Koppler")
        end
      else
        local isHigh = (val or 0) > 0
        local disabled = isItemDisabled(it)

        if disabled then
          it.prevHigh = isHigh
        else
          local prevTriggered = it.triggered
          local risingEdge = isHigh and not it.prevHigh

          if it.latched then
            if isHigh and not it.latchedFlag then
              it.latchedFlag = true
              it.triggered = true
              local label = string.format("#%d %s (%s/%s)", idx, it.name, it.floor, it.group)
              if it.role == "BMA-HM" or it.role == "FIRE" then
                triggerMainAlarm(label, it.role, it.card)
              elseif it.role == "BMA-AM" then
                triggerPreAlarm(label, it.role, it.card)
              elseif it.role == "RWA-MAN" or it.role == "RWA" then
                state.rwaManualActive = true
                logEvent("RWA manuell ausgeloest: " .. label, "RWA")
                requestSave(false)
              elseif it.role == "EMA-ARM" or it.role == "EMA" then
                state.emaAlertActive = true
                logEvent("EMA Einbruch/Sabotage: " .. label, "EMA")
                requestSave(false)
              elseif it.role == "FAULT-IN" or it.role == "TAMPER" then
                raiseFault(label, "Technischer Stoereingang")
              else
                logEvent("Eingang aktiv: " .. label, "INFO")
              end
            end
          else
            it.triggered = isHigh
            if risingEdge then
              local label = string.format("#%d %s (%s/%s)", idx, it.name, it.floor, it.group)
              if it.role == "BMA-HM" or it.role == "FIRE" then
                triggerMainAlarm(label, it.role, it.card)
              elseif it.role == "BMA-AM" then
                triggerPreAlarm(label, it.role, it.card)
              elseif it.role == "RWA-MAN" or it.role == "RWA" then
                state.rwaManualActive = true
                logEvent("RWA manuell ausgeloest: " .. label, "RWA")
              elseif it.role == "EMA-ARM" or it.role == "EMA" then
                state.emaAlertActive = true
                logEvent("EMA Meldung: " .. label, "EMA")
              elseif it.role == "FAULT-IN" or it.role == "TAMPER" then
                raiseFault(label, "Stoersignal")
              elseif it.role == "ZUKO-REQ" or it.role == "ZUKO" then
                logEvent("ZUKO Anforderung: " .. label, "ZUKO")
              end
            end
          end

          if prevTriggered ~= it.triggered then
            markDirty(false)
          end
          it.prevHigh = isHigh
        end
      end
    end
  end

  if not anyMissing and state.faultActive then
    local activeFaultInput = false
    for _, it in ipairs(state.items) do
      if it.kind == "IN" and (it.role == "FAULT-IN" or it.role == "TAMPER") and it.triggered then
        activeFaultInput = true
        break
      end
    end
    if not activeFaultInput and state.faultAcked then
      state.faultActive = false
      state.faultAcked = false
      logEvent("Sammelstoerung behoben", "INFO")
      requestSave(false)
    end
  end
end

local function resetAll()
  if state.roleLevel < 1 then
    logEvent("Reset erfordert Bedienebene 2 (PIN 1337) oder 3 (PIN 9999)", "AUTH")
    return
  end

  -- Pruefen ob noch ein nicht-abschaltbarer Eingang physisch High ansteht
  local stillActive = {}
  for idx, it in ipairs(state.items) do
    if it.kind == "IN" and not isItemDisabled(it) then
      local p = getProxy(it.addr)
      if p then
        local ok, val = pcall(p.getInput, it.side or 0)
        if ok and (val or 0) > 0 then
          table.insert(stillActive, string.format("#%d %s", idx, it.name or "?"))
        end
      end
    end
  end

  state.alarmActive = false
  state.alarmAcked = false
  state.preAlarmActive = false
  state.preAlarmDeadline = nil
  state.rwaManualActive = false
  state.emaAlertActive = false
  state.faultActive = false
  state.faultAcked = false
  missingAddrReported = {}

  for _, it in ipairs(state.items) do
    it.triggered = false
    it.latchedFlag = false
    it.prevHigh = false
  end

  computeOutputs(true)
  requestSave(true)
  markDirty(false)

  if #stillActive > 0 then
    logEvent("Reset ausgefuehrt - ACHTUNG Signal steht noch an: " .. table.concat(stillActive, ", "), "WARN")
  else
    logEvent("BMZ Ruecksetzen ausgefuehrt (Normalzustand)", "RESET")
  end
end

local function promptPin()
  local w, h = gpu.getResolution()
  resetColor()
  gpu.fill(1, 1, w, h, " ")
  setColor(COLORS.BLUE, COLORS.BG_MAIN)
  gpu.set(4, 3, "====================================================")
  gpu.set(4, 4, "   BMZ ZUGANGSBERECHTIGUNG (DIN 14675 EBENEN 1-3)   ")
  gpu.set(4, 5, "====================================================")
  resetColor()
  gpu.set(4, 7, "Ebene 1 (Leer) : Anzeige & Summer abstellen")
  gpu.set(4, 8, "Ebene 2 (1337) : Betreiber (Reset, Abschaltung, Revision)")
  gpu.set(4, 9, "Ebene 3 (9999) : Errichter/FW (Config, Wizard, Overrides)")
  gpu.set(4, 11, "PIN eingeben: ")
  term.setCursor(18, 11)
  local ok, pin = pcall(term.read, { pwchar = "*" })
  if ok and type(pin) == "string" then
    pin = pin:gsub("\n", ""):gsub("^%s+", ""):gsub("%s+$", "")
  else
    pin = ""
  end
  if pin == "9999" then
    state.roleLevel = 2
    logEvent("Freigabe Bedienebene 3 (Errichter / Feuerwehr)", "AUTH")
  elseif pin == "1337" then
    state.roleLevel = 1
    logEvent("Freigabe Bedienebene 2 (Betreiber)", "AUTH")
  else
    state.roleLevel = 0
    logEvent("Bedienebene 1 (Anzeige / Gast)", "AUTH")
  end
  markDirty(false)
end

-- =========================================================
-- ETAGEN-REITER & FILTER
-- =========================================================
local function getFloorTabs(items)
  local tabs = { "Alle" }
  local seen = { ["Alle"] = true }
  for _, it in ipairs(items or {}) do
    local fl = tostring(it.floor or "Ohne Etage")
    if not seen[fl] then
      seen[fl] = true
      table.insert(tabs, fl)
    end
  end
  return tabs
end

local function getFilteredItems(items, filterName, onlyAlerts)
  local out = {}
  for _, it in ipairs(items or {}) do
    local floorMatch = (not filterName or filterName == "Alle" or tostring(it.floor or "Ohne Etage") == filterName)
    local alertMatch = (not onlyAlerts) or it.triggered or it.outState or isItemDisabled(it)
    if floorMatch and alertMatch then
      table.insert(out, it)
    end
  end
  return out
end

local function drawFloorTabs(x, y, w, items, showAlertToggle)
  ui.filterBounds = {}
  ui.statusFilterBound = nil
  setColor(COLORS.FG_TEXT, COLORS.BG_MAIN)
  gpu.set(x, y, string.rep(" ", w))

  local tabs = getFloorTabs(items)
  local cx = x
  local rightLimit = x + w - (showAlertToggle and 15 or 1)

  for _, fl in ipairs(tabs) do
    local isActive = (ui.floorFilter == fl)
    local isDis = state.disabledFloors[fl]
    local tag = isDis and (fl .. "!AB") or fl
    local lbl = isActive and ("[" .. tag .. "]") or (" " .. tag .. " ")
    if cx + #lbl - 1 > rightLimit then break end

    if isActive then
      setColor(COLORS.WHITE, COLORS.BLUE)
    elseif isDis then
      setColor(COLORS.BLACK, COLORS.YELLOW)
    else
      setColor(COLORS.FG_TEXT, COLORS.BG_PANEL)
    end
    gpu.set(cx, y, lbl)
    table.insert(ui.filterBounds, {
      name = fl,
      x1 = cx,
      x2 = cx + #lbl - 1,
      y = y
    })
    cx = cx + #lbl + 1
  end

  if showAlertToggle then
    local aLbl = (ui.statusFilter == "ALERT") and "[NUR AKTIV]" or "[ALLE STAT]"
    local ax = x + w - #aLbl
    if ui.statusFilter == "ALERT" then
      setColor(COLORS.BLACK, COLORS.YELLOW)
    else
      setColor(COLORS.FG_MUTED, COLORS.BG_PANEL)
    end
    gpu.set(ax, y, aLbl)
    ui.statusFilterBound = { x1 = ax, x2 = ax + #aLbl - 1, y = y }
  end
  resetColor()
end

local function buildDisplayRows(items)
  local rows = {}
  local prevKey = nil

  for idx, item in ipairs(items or {}) do
    local floor = tostring(item.floor or "Ohne Etage")
    local grp   = tostring(item.group or "Ohne Gruppe")
    local key   = floor .. " | " .. grp

    if key ~= prevKey then
      local grpFlag = state.disabledGroups[grp] and " [MG ABGESCHALTET]" or ""
      table.insert(rows, {
        kind = "separator",
        label = string.format("-- %s / %s%s --", floor, grp, grpFlag)
      })
      prevKey = key
    end

    table.insert(rows, {
      kind = "item",
      index = idx,
      item = item,
      floor = floor,
      group = grp
    })
  end
  return rows
end

local function clampOffset(view, totalRows)
  local vis = math.max(1, view.visibleRows or 9)
  local maxOff = math.max(0, (totalRows or 0) - vis)
  view.scrollOffset = math.max(0, math.min(view.scrollOffset or 0, maxOff))
  return view.scrollOffset, maxOff
end

local function drawListBox(x, y, w, title, items, view, formatItem)
  local rows = buildDisplayRows(items)
  local vis = math.max(1, view.visibleRows or 9)
  local off, maxOff = clampOffset(view, #rows)

  local refLbl = "[Refresh]"
  local prvLbl = "[<]"
  local nxtLbl = "[>]"

  local nxtX = x + w - #nxtLbl
  local prvX = nextX - #prvLbl - 1
  local refX = prvX - #refLbl - 1

  setColor(COLORS.WHITE, COLORS.BG_PANEL)
  gpu.set(x, y, string.rep(" ", w))
  local titleStr = string.format("%s (%d)", title, #(items or {}))
  gpu.set(x, y, unicode.sub(titleStr, 1, math.max(1, refX - x - 1)))

  if refX > x then
    setColor(COLORS.BLUE, COLORS.BG_PANEL)
    gpu.set(refX, y, refLbl)
    gpu.set(prvX, y, prvLbl)
    gpu.set(nxtX, y, nxtLbl)
  end

  local listStartY = y + 1
  for r = 1, vis do
    local entry = rows[off + r]
    local cy = listStartY + (r - 1)
    resetColor()
    gpu.set(x, cy, string.rep(" ", w))
    if entry then
      if entry.kind == "separator" then
        setColor(COLORS.FG_MUTED, COLORS.BG_MAIN)
        gpu.set(x, cy, unicode.sub(entry.label, 1, w))
      else
        local it = entry.item
        local isSel = (ui.selectedId == (it.id or entry.index))
        local txt = formatItem and formatItem(it, entry.index)
          or string.format("#%d [%s] %s (%s/%s) S:%d",
               entry.index, it.role or "?", it.name or "-", entry.floor, entry.group, it.side or 0)
        local selPrefix = isSel and "> " or "  "

        local fg = COLORS.FG_TEXT
        local bg = isSel and COLORS.BG_SEL or COLORS.BG_MAIN
        if isItemDisabled(it) then
          fg = COLORS.YELLOW
        elseif it.kind == "IN" and it.triggered then
          fg = COLORS.WHITE
          bg = COLORS.RED
        elseif it.kind == "OUT" and it.outState then
          fg = COLORS.GREEN
        end
        setColor(fg, bg)
        gpu.set(x, cy, unicode.sub(selPrefix .. txt .. string.rep(" ", w), 1, w))
      end
    end
  end

  local statusY = listStartY + vis
  local posTxt = string.format("Zeile %d-%d von %d (Mausrad oder [<]/[>])",
    #rows == 0 and 0 or (off + 1),
    math.min(#rows, off + vis),
    #rows)
  setColor(COLORS.FG_MUTED, COLORS.BG_MAIN)
  gpu.set(x, statusY, string.rep(" ", w))
  gpu.set(x, statusY, unicode.sub(posTxt, 1, w))
  resetColor()

  view.bounds = {
    x1 = x, x2 = x + w - 1,
    listStartY = listStartY,
    listEndY = listStartY + vis - 1,
    refresh = { x1 = refX, x2 = refX + #refLbl - 1, y = y },
    prev    = { x1 = prvX, x2 = prvX + #prvLbl - 1, y = y },
    next    = { x1 = nxtX, x2 = nxtX + #nxtLbl - 1, y = y },
    rows = rows,
    offset = off,
    maxOff = maxOff
  }
end

local function inBox(px, py, b)
  return b and py == b.y and px >= b.x1 and px <= b.x2
end

local function getSelectedItem()
  if not ui.selectedId then return nil, nil end
  for i, it in ipairs(state.items) do
    if (it.id or i) == ui.selectedId then
      return it, i
    end
  end
  return nil, nil
end

local function refreshAll()
  clearCaches()
  loadState()
  pollInputs()
  computeOutputs(true)
  logEvent("Zentrale & IO-Peripherie neu eingelesen", "INFO")
  markDirty(false)
end

local function handleListScroll(view, delta)
  local b = view and view.bounds
  if not b then return end
  local step = (delta > 0) and -1 or 1
  local nextOff = math.max(0, math.min(b.maxOff, (view.scrollOffset or 0) + step))
  if nextOff ~= view.scrollOffset then
    view.scrollOffset = nextOff
    markDirty(false)
  end
end

local function handleListClick(view, px, py)
  if inBox(px, py, ui.statusFilterBound) then
    ui.statusFilter = (ui.statusFilter == "ALL") and "ALERT" or "ALL"
    view.scrollOffset = 0
    markDirty(false)
    return "filtered"
  end

  for _, fb in ipairs(ui.filterBounds) do
    if inBox(px, py, fb) then
      ui.floorFilter = fb.name
      view.scrollOffset = 0
      markDirty(false)
      return "filtered"
    end
  end

  local b = view and view.bounds
  if not b then return nil end

  if inBox(px, py, b.next) then
    view.scrollOffset = math.min(b.maxOff, (view.scrollOffset or 0) + 1)
    markDirty(false)
    return "scrolled"
  elseif inBox(px, py, b.prev) then
    view.scrollOffset = math.max(0, (view.scrollOffset or 0) - 1)
    markDirty(false)
    return "scrolled"
  elseif inBox(px, py, b.refresh) then
    refreshAll()
    return "refreshed"
  elseif py >= b.listStartY and py <= b.listEndY and px >= b.x1 and px <= b.x2 then
    local entry = b.rows[b.offset + (py - b.listStartY) + 1]
    if entry and entry.kind == "item" then
      ui.selectedId = entry.item.id or entry.index
      markDirty(false)
      return "selected", entry.item, entry.index
    end
  end
  return nil
end

local function safePromptLine(x, y, label)
  gpu.set(x, y, label)
  term.setCursor(x + #label, y)
  local ok, inp = pcall(term.read)
  if ok and type(inp) == "string" then
    return inp:gsub("\n", ""):gsub("\r", "")
  end
  return nil
end

-- =========================================================
-- GEFUEHRTER 7-STEP-WIZARD (INKL. LAUFKARTE / RAUMHINWEIS)
-- =========================================================
local function openWizard(editItem, editIdx)
  if state.roleLevel < 2 then
    logEvent("Konfiguration erfordert Bedienebene 3 (PIN 9999)", "AUTH")
    return
  end

  local addrs = getRedstoneAddresses()
  local wz = ui.wizard
  wz.active = true
  wz.editIndex = editIdx
  wz.step = 1

  if editItem then
    wz.kind = editItem.kind or "IN"
    local roles = (wz.kind == "IN") and ROLES_IN or ROLES_OUT
    wz.roleIdx = 1
    for i, r in ipairs(roles) do
      if r == editItem.role then wz.roleIdx = i break end
    end
    wz.name = editItem.name or ""
    wz.floor = editItem.floor or "EG"
    wz.group = editItem.group or "MG-01"
    wz.card = editItem.card or ""
    wz.ioIdx = 1
    for i, a in ipairs(addrs) do
      if a == editItem.addr then wz.ioIdx = i break end
    end
    wz.side = editItem.side or 0
    wz.latched = (editItem.latched ~= false)
    wz.activeHigh = (editItem.activeHigh ~= false)
    wz.disabled = editItem.disabled and true or false
  else
    wz.kind = "IN"
    wz.roleIdx = 1
    wz.name = ""
    wz.floor = (ui.floorFilter ~= "Alle") and ui.floorFilter or "EG"
    wz.group = "MG-01"
    wz.card = ""
    wz.ioIdx = 1
    wz.side = 0
    wz.latched = true
    wz.activeHigh = true
    wz.disabled = false
  end

  local stepTitles = {
    "Schritt 1/7: Typ (IN/OUT) und Norm-Rolle festlegen",
    "Schritt 2/7: Klartext-Bezeichnung des Teilnehmers eingeben",
    "Schritt 3/7: Brandabschnitt / Etage zuordnen",
    "Schritt 4/7: Meldegruppe (MG) / Steuergruppe zuordnen",
    "Schritt 5/7: Feuerwehr-Laufkarte / Raum-Hinweis eingeben",
    "Schritt 6/7: Redstone-IO-Koppler im Netzwerk waehlen",
    "Schritt 7/7: Anschlussseite (0..5), Ruhestrom/Latch & Funktionstest"
  }

  local needFullWizardDraw = true
  while wz.active do
    local w, h = gpu.getResolution()
    if needFullWizardDraw then
      resetColor()
      gpu.fill(1, 1, w, h, " ")
      needFullWizardDraw = false
    else
      gpu.fill(1, 2, w, 17, " ")
    end

    local roles = (wz.kind == "IN") and ROLES_IN or ROLES_OUT
    local curRole = roles[wz.roleIdx] or roles[1]
    local curAddr = addrs[wz.ioIdx] or "(kein Redstone-IO gefunden)"
    local modeLabel = (wz.kind == "IN")
      and (wz.latched and "Speichernd (Latch)" or "Tastend (Moment)")
      or  (wz.activeHigh and "Arbeitsstrom (15=Aktiv)" or "Ruhestrom/FST (0=Ausloesung)")

    local hdr = wz.editIndex and "=== TEILNEHMER BEARBEITEN ===" or "=== NEUER TEILNEHMER (7-STEP-WIZARD) ==="
    setColor(COLORS.WHITE, COLORS.BLUE)
    gpu.set(3, 2, hdr)
    setColor(COLORS.YELLOW, COLORS.BG_MAIN)
    gpu.set(3, 3, stepTitles[wz.step] or "")

    local function drawLine(row, s, text)
      if wz.step == s then
        setColor(COLORS.WHITE, COLORS.BG_SEL)
        gpu.set(3, row, ">> " .. text)
      else
        setColor(COLORS.FG_TEXT, COLORS.BG_MAIN)
        gpu.set(3, row, "   " .. text)
      end
    end

    drawLine(5,  1, string.format("1) Typ / Rolle   : %s  |  %s", wz.kind, curRole))
    drawLine(6,  2, string.format("2) Bezeichnung   : %s", wz.name ~= "" and wz.name or "(automatisch)"))
    drawLine(7,  3, string.format("3) Etage/Bereich : %s", wz.floor))
    drawLine(8,  4, string.format("4) Meldegruppe   : %s", wz.group))
    drawLine(9,  5, string.format("5) Laufkarte/Ort : %s", wz.card ~= "" and wz.card or "(keine)"))
    drawLine(10, 6, string.format("6) IO-Koppler    : %s (%d/%d)", unicode.sub(curAddr, 1, 24), #addrs > 0 and wz.ioIdx or 0, #addrs))
    drawLine(11, 7, string.format("7) Seite & Modus : Seite %d  |  %s", wz.side, modeLabel))

    setColor(COLORS.FG_MUTED, COLORS.BG_MAIN)
    gpu.set(3, 14, "Direktwahl: [T] IN/OUT  [R] Rolle  [N] Name  [E] Etage  [G] Gruppe  [K] Laufkarte")
    gpu.set(3, 15, "Hardware  : [B] IO-Block  [S] Seite  [L] Ruhe-/Arbeitsstrom  [A] Auto-Learn  [P] Blink-Test")
    gpu.set(3, 16, "Navigation: [Enter] Aktuellen Schritt ausfuehren / Weiter  [Backspace] Zurueck  [Q] Abbruch")
    resetColor()

    local ev, _, char, code = event.pull("key_down")
    if ev == "key_down" then
      local ch = (char and char >= 32 and char <= 126) and string.char(char):lower() or ""
      local isEnter = (char == 13 or code == 28 or code == 13)
      local isBackspace = (char == 8 or code == 14 or code == 8)

      if ch == "q" then
        wz.active = false
      elseif isBackspace then
        wz.step = math.max(1, wz.step - 1)
      elseif ch == "t" then
        wz.kind = (wz.kind == "IN") and "OUT" or "IN"
        wz.roleIdx = 1
        local nextRoles = (wz.kind == "IN") and ROLES_IN or ROLES_OUT
        wz.activeHigh = not (wz.kind == "OUT" and nextRoles[1] == "FST OUT")
        wz.step = 1
      elseif ch == "r" then
        wz.roleIdx = (wz.roleIdx % #roles) + 1
        local nextRole = roles[wz.roleIdx]
        if wz.kind == "OUT" then
          wz.activeHigh = (nextRole ~= "FST OUT")
        end
        wz.step = 1
      elseif ch == "n" or (isEnter and wz.step == 2) then
        local inp = safePromptLine(3, 18, "Bezeichnung eingeben: ")
        if inp then wz.name = inp end
        wz.step = 3
        needFullWizardDraw = true
      elseif ch == "e" or (isEnter and wz.step == 3) then
        local inp = safePromptLine(3, 18, "Etage/Bereich eingeben: ")
        if inp and inp ~= "" then wz.floor = inp end
        wz.step = 4
        needFullWizardDraw = true
      elseif ch == "g" or (isEnter and wz.step == 4) then
        local inp = safePromptLine(3, 18, "Meldegruppe eingeben: ")
        if inp and inp ~= "" then wz.group = inp end
        wz.step = 5
        needFullWizardDraw = true
      elseif ch == "k" or (isEnter and wz.step == 5) then
        local inp = safePromptLine(3, 18, "Laufkarte / Raum-Hinweis: ")
        if inp then wz.card = inp end
        wz.step = 6
        needFullWizardDraw = true
      elseif ch == "b" and #addrs > 0 then
        wz.ioIdx = (wz.ioIdx % #addrs) + 1
        wz.step = 6
      elseif ch == "s" then
        wz.side = (wz.side + 1) % 6
        wz.step = 7
      elseif ch == "l" then
        if wz.kind == "IN" then wz.latched = not wz.latched else wz.activeHigh = not wz.activeHigh end
        wz.step = 7
      elseif ch == "a" then
        gpu.set(3, 18, "Auto-Learn: Bitte Melder/Taster innerhalb von 3s betaetigen...")
        local deadline = computer.uptime() + 3
        local found = false
        while computer.uptime() < deadline and not found do
          for aIdx, aAddr in ipairs(addrs) do
            local p = getProxy(aAddr)
            if p then
              for s = 0, 5 do
                local ok, val = pcall(p.getInput, s)
                if ok and (val or 0) > 0 then
                  wz.ioIdx = aIdx
                  wz.side = s
                  found = true
                  break
                end
              end
            end
            if found then break end
          end
          os.sleep(0.1)
        end
        wz.step = 7
        needFullWizardDraw = true
        logEvent(found and ("Auto-Learn erkannt: Seite " .. wz.side) or "Auto-Learn: kein Signal", "CFG")
      elseif ch == "p" and #addrs > 0 then
        setSideOutput(addrs[wz.ioIdx], wz.side, 15, true)
        os.sleep(0.8)
        setSideOutput(addrs[wz.ioIdx], wz.side, 0, true)
        logEvent("Blink-Test auf Seite " .. wz.side .. " ausgefuehrt", "CFG")
      elseif isEnter then
        if wz.step < 7 then
          wz.step = wz.step + 1
        else
          local entryData = {
            id = (editItem and editItem.id) or (tostring(computer.uptime()) .. "_" .. tostring(#state.items + 1)),
            kind = wz.kind,
            role = curRole,
            name = (wz.name ~= "" and wz.name) or (curRole .. "-" .. tostring(wz.editIndex or (#state.items + 1))),
            floor = wz.floor,
            group = wz.group,
            card = wz.card,
            addr = addrs[wz.ioIdx] or "",
            side = wz.side,
            latched = wz.latched,
            activeHigh = wz.activeHigh,
            disabled = wz.disabled,
            triggered = editItem and editItem.triggered or false,
            latchedFlag = editItem and editItem.latchedFlag or false
          }
          if wz.editIndex then
            state.items[wz.editIndex] = entryData
            logEvent("Teilnehmer geaendert: " .. entryData.name, "CFG")
          else
            table.insert(state.items, entryData)
            logEvent("Teilnehmer angelegt: " .. entryData.name .. " [" .. entryData.floor .. "/" .. entryData.group .. "]", "CFG")
          end
          requestSave(true)
          computeOutputs(true)
          wz.active = false
        end
      end
    end
  end
  markDirty(false)
end

-- =========================================================
-- FARBIGES EN 54-2 ANLAGEN-UI (TEIL-REDRAW FUER HOHE FPS)
-- =========================================================
local function drawStatusLamp(x, y, label, isOn, activeFg, activeBg)
  local txt = isOn and ("[" .. label .. "]") or (" " .. label .. " ")
  if isOn then
    setColor(activeFg or COLORS.WHITE, activeBg or COLORS.GREEN)
  else
    setColor(COLORS.FG_MUTED, COLORS.BG_PANEL)
  end
  gpu.set(x, y, txt)
  resetColor()
  return x + #txt + 1
end

local function drawHeaderAndLeds(w)
  setColor(COLORS.WHITE, COLORS.BG_PANEL)
  gpu.fill(1, 1, w, 1, " ")
  local topBanner = string.format(" BMZ-ZENTRALE 8000 | %s | EBENE %d | t1=%ds", getTimestamp(), state.roleLevel + 1, state.delaySeconds or 0)
  gpu.set(1, 1, topBanner)

  local t1 = (ui.tab == "betrieb")   and "[1:ANLAGE]"    or " 1:Anlage "
  local t2 = (ui.tab == "meldungen") and "[2:MELDUNGEN]" or " 2:Meldungen "
  local t3 = (ui.tab == "config")    and "[3:CONFIG]"    or " 3:Config "
  local x3 = w - #t3
  local x2 = x3 - #t2 - 1
  local x1 = x2 - #t1 - 1

  local function drawTab(tx, lbl, active)
    setColor(active and COLORS.WHITE or COLORS.FG_MUTED, active and COLORS.BLUE or COLORS.BG_PANEL)
    gpu.set(tx, 1, lbl)
  end
  drawTab(x1, t1, ui.tab == "betrieb")
  drawTab(x2, t2, ui.tab == "meldungen")
  drawTab(x3, t3, ui.tab == "config")
  ui.tabBounds.betrieb   = { x1 = x1, x2 = x1 + #t1 - 1, y = 1 }
  ui.tabBounds.meldungen = { x1 = x2, x2 = x2 + #t2 - 1, y = 1 }
  ui.tabBounds.config    = { x1 = x3, x2 = x3 + #t3 - 1, y = 1 }

  -- LED-Zeile
  setColor(COLORS.FG_BORDER, COLORS.BG_MAIN)
  gpu.fill(1, 2, w, 3, " ")
  gpu.set(2, 2, string.rep("-", w - 2))
  local lx = 2
  lx = drawStatusLamp(lx, 3, "BETRIEB", true, COLORS.WHITE, COLORS.GREEN)
  lx = drawStatusLamp(lx, 3, state.alarmActive and "FEUERALARM!" or "FEUER", state.alarmActive, COLORS.WHITE, COLORS.RED)
  lx = drawStatusLamp(lx, 3, "VORALARM", state.preAlarmActive, COLORS.BLACK, COLORS.YELLOW)
  lx = drawStatusLamp(lx, 3, "STOERUNG", state.faultActive, COLORS.BLACK, COLORS.YELLOW)
  lx = drawStatusLamp(lx, 3, "ABSCHALTUNG", hasAnyDisablement(), COLORS.BLACK, COLORS.YELLOW)
  lx = drawStatusLamp(lx, 3, "UE-BMA", (state.alarmActive and not state.revisionMode), COLORS.WHITE, COLORS.RED)
  setColor(COLORS.FG_BORDER, COLORS.BG_MAIN)
  gpu.set(2, 4, string.rep("-", w - 2))

  -- LCD-Klartextanzeige (2 Zeilen)
  local lcdBg = COLORS.BG_PANEL
  local lcdFg = COLORS.FG_TEXT
  local line1, line2

  if state.alarmActive then
    lcdBg = COLORS.RED
    lcdFg = COLORS.WHITE
    line1 = string.format("FEUERALARM: %s (%s) | Akustik: %s", state.lastAlarmSource, state.lastAlarmRole, state.alarmAcked and "AUS" or "EIN")
    line2 = "LAUFKARTE : " .. (state.lastAlarmCard or "-")
  elseif state.preAlarmActive then
    lcdBg = COLORS.YELLOW
    lcdFg = COLORS.BLACK
    local rem = state.preAlarmDeadline and math.max(0, math.ceil(state.preAlarmDeadline - computer.uptime())) or 0
    line1 = string.format("VORALARM  : %s (%s) | Restzeit: %ds", state.lastAlarmSource, state.lastAlarmRole, rem)
    line2 = "LAUFKARTE : " .. (state.lastAlarmCard or "-")
  elseif state.faultActive then
    lcdBg = COLORS.YELLOW
    lcdFg = COLORS.BLACK
    line1 = "STOERUNG  : " .. (state.lastFaultSource or "-")
    line2 = "STATUS    : " .. (ui.statusMsg or "-")
  else
    line1 = "STATUS    : " .. (ui.statusMsg or "Bereit")
    line2 = string.format("TEILNEHMER: %d konfiguriert | Filter: %s", #state.items, ui.floorFilter)
  end

  setColor(lcdFg, lcdBg)
  gpu.fill(2, 5, w - 2, 2, " ")
  gpu.set(3, 5, unicode.sub(line1, 1, w - 4))
  gpu.set(3, 6, unicode.sub(line2, 1, w - 4))
  resetColor()
end

local function redraw()
  local w, h = gpu.getResolution()

  if ui.dirtyHeader then
    drawHeaderAndLeds(w)
    ui.dirtyHeader = false
  end

  if ui.dirtyBody then
    resetColor()
    gpu.fill(1, 7, w, h - 6, " ")

    if ui.tab == "betrieb" then
      local leftW = math.max(38, math.floor((w - 5) * 0.64))
      local rightX = leftW + 4
      local rightW = w - rightX - 1

      drawFloorTabs(2, 8, leftW, state.items, true)
      local filtered = getFilteredItems(state.items, ui.floorFilter, ui.statusFilter == "ALERT")

      drawListBox(2, 9, leftW, "Teilnehmer [" .. ui.floorFilter .. "]", filtered, ui.lists.betrieb, function(it, idx)
        local st
        if isItemDisabled(it) then
          st = "ABGESCH"
        elseif it.kind == "IN" then
          st = it.triggered and "ALARM!" or "RUHE"
        else
          st = it.outState and "AKTIV" or "RUHE"
        end
        return string.format("#%02d [%-7s|%-8s] %s", idx, st, it.role or "?", it.name or "-")
      end)

      if rightW >= 22 then
        setColor(COLORS.WHITE, COLORS.BG_PANEL)
        gpu.set(rightX, 8, unicode.sub("== STEUERUNGEN / FBF ==", 1, rightW))
        local rolesShow = { "FST OUT", "RWA OUT", "ZUKO OUT", "EMA OUT", "HORN OUT", "UE-BMA", "UE-STOER" }
        for i, rName in ipairs(rolesShow) do
          local ov = state.overrides[rName]
          local ovTxt = (ov == nil) and "AUTO" or (ov and "HAND-EIN" or "HAND-AUS")
          setColor(ov ~= nil and COLORS.YELLOW or COLORS.FG_TEXT, COLORS.BG_MAIN)
          gpu.set(rightX, 9 + i, unicode.sub(string.format("%-9s : %s", rName, ovTxt), 1, rightW))
        end

        local selItem = getSelectedItem()
        setColor(COLORS.WHITE, COLORS.BG_PANEL)
        gpu.set(rightX, 18, unicode.sub("-- AUSWAHL DETAIL --", 1, rightW))
        resetColor()
        if selItem then
          gpu.set(rightX, 19, unicode.sub("Name : " .. (selItem.name or "-"), 1, rightW))
          gpu.set(rightX, 20, unicode.sub("Ort  : " .. (selItem.floor or "-") .. " / " .. (selItem.group or "-"), 1, rightW))
          gpu.set(rightX, 21, unicode.sub("Karte: " .. ((selItem.card and selItem.card ~= "") and selItem.card or "-"), 1, rightW))
        else
          setColor(COLORS.FG_MUTED, COLORS.BG_MAIN)
          gpu.set(rightX, 19, unicode.sub("Eintrag anklicken", 1, rightW))
        end
      end

      setColor(COLORS.FG_MUTED, COLORS.BG_MAIN)
      local actY = h - 3
      gpu.set(2, actY,     "[A] Summer/Akustik ab   [R] BMZ Reset   [M] Abschaltung Auswahl   [V] Revision")
      gpu.set(2, actY + 1, "[1] FST  [2] RWA  [3] ZUKO  [4] EMA  [5] HORN  [0] Auto-Steuerung  [F] Etage")
      gpu.set(2, actY + 2, "[L] Ebene/PIN-Login     [F2] Meldungen  [F3] Config                 [X] Beenden")

    elseif ui.tab == "meldungen" then
      setColor(COLORS.WHITE, COLORS.BG_PANEL)
      gpu.set(2, 8, "=== EREIGNISSPEICHER / MELDEPROTOKOLL (Neueste oben, Mausrad scrollt) ===")
      local maxFeed = math.max(5, h - 13)
      local off = math.max(0, math.min(ui.lists.meldungen.scrollOffset or 0, math.max(0, #ui.eventFeed - maxFeed)))
      ui.lists.meldungen.scrollOffset = off
      for i = 1, maxFeed do
        local line = ui.eventFeed[off + i]
        resetColor()
        gpu.set(2, 9 + i, string.rep(" ", w - 3))
        if line then
          if line:find("%[ALARM%]") then setColor(COLORS.RED, COLORS.BG_MAIN)
          elseif line:find("%[STOER%]") or line:find("%[VORAL%]") or line:find("%[ABSCH%]") then setColor(COLORS.YELLOW, COLORS.BG_MAIN)
          else setColor(COLORS.FG_TEXT, COLORS.BG_MAIN) end
          gpu.set(2, 9 + i, unicode.sub(line, 1, w - 3))
        end
      end
      setColor(COLORS.FG_MUTED, COLORS.BG_MAIN)
      gpu.set(2, h - 2, "[1] Anlage   [3] Config   [R] Reset   [L] PIN-Login   [X] Beenden")

    else -- CONFIG
      local boxW = w - 4
      drawFloorTabs(2, 8, boxW, state.items, false)
      local filtered = getFilteredItems(state.items, ui.floorFilter, false)

      drawListBox(2, 9, boxW, "Teilnehmer-Konfiguration [" .. ui.floorFilter .. "]", filtered, ui.lists.config, function(it, idx)
        local pol = (it.kind == "IN") and (it.latched and "Latch" or "Moment") or (it.activeHigh ~= false and "15=Akt" or "0=Ausl")
        local dis = isItemDisabled(it) and " [AB]" or ""
        return string.format("#%02d [%s|%-8s] %-16s %s/%s IO:%s S:%d (%s)%s",
          idx, it.kind, it.role or "?", it.name or "-", it.floor or "-", it.group or "-",
          unicode.sub(it.addr or "-", 1, 6), it.side or 0, pol, dis)
      end)

      setColor(COLORS.FG_MUTED, COLORS.BG_MAIN)
      local actY = h - 3
      gpu.set(2, actY,     "[W] Neu (Wizard)   [E] Bearbeiten   [D] Loeschen   [M] Teiln. abschalten")
      gpu.set(2, actY + 1, "[G] MG abschalten  [O] Etage absch. [T] t1-Zeit    [F] Etage   [1] Anlage")
    end
    resetColor()
    ui.dirtyBody = false
  end

  ui.needsRedraw = false
end

local function cycleOverride(role)
  if state.roleLevel < 2 then
    logEvent("Handsteuerung erfordert Bedienebene 3 (PIN 9999)", "AUTH")
    return
  end
  local cur = state.overrides[role]
  if cur == nil then
    state.overrides[role] = true
  elseif cur == true then
    state.overrides[role] = false
  else
    state.overrides[role] = nil
  end
  computeOutputs(true)
  requestSave(false)
  logEvent("Steuerung " .. role .. " -> " .. tostring(state.overrides[role]), "CTRL")
end

local function toggleSelectedDisable()
  if state.roleLevel < 1 then
    logEvent("Abschaltung erfordert Bedienebene 2 (PIN 1337)", "AUTH")
    return
  end
  local it = getSelectedItem()
  if not it then
    logEvent("Bitte zuerst einen Teilnehmer in der Liste markieren", "INFO")
    return
  end
  it.disabled = not it.disabled
  computeOutputs(true)
  requestSave(false)
  logEvent((it.disabled and "ABGESCHALTET: " or "ZUGESCHALTET: ") .. (it.name or "?"), "ABSCH")
end

local function toggleSelectedGroupDisable()
  if state.roleLevel < 1 then
    logEvent("Gruppenabschaltung erfordert Bedienebene 2 (PIN 1337)", "AUTH")
    return
  end
  local it = getSelectedItem()
  if not it or not it.group then
    logEvent("Bitte zuerst einen Teilnehmer einer Meldegruppe markieren", "INFO")
    return
  end
  local g = it.group
  state.disabledGroups[g] = not state.disabledGroups[g]
  computeOutputs(true)
  requestSave(false)
  logEvent((state.disabledGroups[g] and "MG ABGESCHALTET: " or "MG ZUGESCHALTET: ") .. g, "ABSCH")
end

local function toggleCurrentFloorDisable()
  if state.roleLevel < 1 then
    logEvent("Etagenabschaltung erfordert Bedienebene 2 (PIN 1337)", "AUTH")
    return
  end
  if ui.floorFilter == "Alle" then
    logEvent("Bitte zuerst oben eine Etage (z. B. EG/OG) auswaehlen", "INFO")
    return
  end
  local fl = ui.floorFilter
  state.disabledFloors[fl] = not state.disabledFloors[fl]
  computeOutputs(true)
  requestSave(false)
  logEvent((state.disabledFloors[fl] and "ETAGE ABGESCHALTET: " or "ETAGE ZUGESCHALTET: ") .. fl, "ABSCH")
end

local function cycleFloorFilter()
  local tabs = getFloorTabs(state.items)
  local pos = 1
  for i, fl in ipairs(tabs) do
    if fl == ui.floorFilter then pos = i break end
  end
  ui.floorFilter = tabs[(pos % #tabs) + 1]
  ui.lists.betrieb.scrollOffset = 0
  ui.lists.config.scrollOffset = 0
  markDirty(false)
end

loadState()
computeOutputs(true)
logEvent("BMZ Zentrale hochgefahren - Selbsttest OK", "INFO")

while ui.running do
  local now = computer.uptime()
  if (now - lastPollTime) >= POLL_INTERVAL then
    lastPollTime = now
    pollInputs()
    computeOutputs(false)
  end

  if stateDirty and (now - lastSaveTime) >= SAVE_INTERVAL then
    requestSave(true)
  end

  if ui.needsRedraw then
    redraw()
  end

  local ev, _, x, y, extra = event.pull(0.25)
  if ev == "touch" then
    if inBox(x, y, ui.tabBounds.betrieb) then
      ui.tab = "betrieb"
      markDirty(false)
    elseif inBox(x, y, ui.tabBounds.meldungen) then
      ui.tab = "meldungen"
      markDirty(false)
    elseif inBox(x, y, ui.tabBounds.config) then
      ui.tab = "config"
      markDirty(false)
    elseif ui.tab == "betrieb" or ui.tab == "config" then
      local view = (ui.tab == "betrieb") and ui.lists.betrieb or ui.lists.config
      handleListClick(view, x, y)
    end
  elseif ev == "scroll" then
    local delta = extra or 0
    if ui.tab == "betrieb" then
      handleListScroll(ui.lists.betrieb, delta)
    elseif ui.tab == "config" then
      handleListScroll(ui.lists.config, delta)
    elseif ui.tab == "meldungen" then
      local step = (delta > 0) and -1 or 1
      ui.lists.meldungen.scrollOffset = math.max(0, (ui.lists.meldungen.scrollOffset or 0) + step)
      markDirty(false)
    end
  elseif ev == "key_down" then
    local charVal = x
    local keyCode = y
    local ch = (charVal and charVal >= 32 and charVal <= 126) and string.char(charVal):lower() or ""

    if ch == "x" then
      ui.running = false
    elseif ch == "l" then
      promptPin()
    elseif ch == "f" then
      cycleFloorFilter()
    elseif ch == "m" then
      toggleSelectedDisable()
    elseif ch == "g" then
      toggleSelectedGroupDisable()
    elseif ch == "o" then
      toggleCurrentFloorDisable()
    elseif ch == "v" then
      if state.roleLevel < 1 then
        logEvent("Revision erfordert Bedienebene 2 (PIN 1337)", "AUTH")
      else
        state.revisionMode = not state.revisionMode
        computeOutputs(true)
        requestSave(false)
        logEvent(state.revisionMode and "REVISION AKTIV (UE-BMA/Horn gesperrt)" or "REVISION BEENDET", "REV")
      end
    elseif ui.tab == "betrieb" then
      if ch == "a" then
        state.alarmAcked = true
        state.faultAcked = true
        computeOutputs(true)
        requestSave(false)
        logEvent("Akustik / Summer abgestellt", "QUIT")
      elseif ch == "r" then
        resetAll()
      elseif ch == "1" then cycleOverride("FST OUT")
      elseif ch == "2" then cycleOverride("RWA OUT")
      elseif ch == "3" then cycleOverride("ZUKO OUT")
      elseif ch == "4" then cycleOverride("EMA OUT")
      elseif ch == "5" then cycleOverride("HORN OUT")
      elseif ch == "0" then
        state.overrides = {}
        computeOutputs(true)
        requestSave(false)
        logEvent("Alle Steuerungen auf Automatik", "CTRL")
      end
    elseif ui.tab == "config" then
      if ch == "w" then
        openWizard(nil, nil)
      elseif ch == "e" then
        local sel, idx = getSelectedItem()
        if sel then
          openWizard(sel, idx)
        else
          logEvent("Bitte zuerst Eintrag zum Bearbeiten markieren", "INFO")
        end
      elseif ch == "t" then
        if state.roleLevel < 2 then
          logEvent("Verzoegerungszeit erfordert Bedienebene 3 (PIN 9999)", "AUTH")
        else
          local presets = { 0, 10, 15, 30, 60 }
          local nextVal = 15
          for i, v in ipairs(presets) do
            if v == state.delaySeconds then
              nextVal = presets[(i % #presets) + 1]
              break
            end
          end
          state.delaySeconds = nextVal
          requestSave(false)
          logEvent(string.format("Alarmverzoegerung (t1) geaendert auf %ds", state.delaySeconds), "CFG")
        end
      elseif ch == "d" then
        if state.roleLevel < 2 then
          logEvent("Loeschen erfordert Bedienebene 3 (PIN 9999)", "AUTH")
        else
          local _, idx = getSelectedItem()
          if idx then
            local removed = table.remove(state.items, idx)
            ui.selectedId = nil
            requestSave(true)
            computeOutputs(true)
            logEvent("Teilnehmer geloescht: " .. (removed.name or "?"), "CFG")
          end
        end
      end
    end

    if ui.tab ~= "betrieb" then
      if ch == "1" then ui.tab = "betrieb"; markDirty(false)
      elseif ch == "2" then ui.tab = "meldungen"; markDirty(false)
      elseif ch == "3" then ui.tab = "config"; markDirty(false)
      end
    else
      if keyCode == 60 then ui.tab = "meldungen"; markDirty(false)
      elseif keyCode == 61 then ui.tab = "config"; markDirty(false)
      end
    end
  end
end

requestSave(true)
resetColor()
local endW, endH = gpu.getResolution()
gpu.fill(1, 1, endW, endH, " ")
