-- Healer.lua — Sleek Combat Text (module Healer) — CLEAN (no minimap code)
-- • Soins : palette dédiée Cible vs Hors cible, par tier (pilotées par l’UI)
-- • Absorptions : texte "(valeur)" en jaune pâle (pas d’animation)
-- • Test : toujours comme en “mode personnage”, simule une cible si besoin
-- • Anti-rouge Big/Ultra via Core (HotOverrideBegin/End)
-- • Dégâts : inchangés
-- ⚠️ Ce module NE crée/NE gère AUCUNE icône de minimap.

local ADDON, DFFT = ...
if not DFFT or not DFFT.DB then return end
local DB = DFFT.DB

DFFT.Healer = DFFT.Healer or {}
local M = DFFT.Healer

-- ===== Defaults (non intrusif) =====
DB.healer = DB.healer or {}
local HDB = DB.healer
HDB.mode      = HDB.mode      or "AUTO"      -- "AUTO" | "ON" | "OFF"
HDB.auto      = HDB.auto      or { window = 120, includeHOT = false, heuristic = false }
HDB.overheal  = HDB.overheal  or { show = false, threshold = 0.25, style = "SUFFIX" }
HDB.absorbs   = HDB.absorbs   or { show = true, minDelta = 1 } -- filtre bruit
DB.debugLog   = DB.debugLog   or false

-- NEW: par défaut, le + sur les soins est activé sauf si explicitement false
if DB.healPlusEnabled == nil then DB.healPlusEnabled = true end

local function dbg(...) if DB.debugLog then print("|cff33ff99SleekCT-Heal|r", ...) end end

-- ===== Utils =====
local function clamp(x,a,b) if x<a then return a elseif x>b then return b end return x end
local function hex(h)
  h = (h or ""):gsub("#","")
  local r = tonumber(h:sub(1,2),16) or 255
  local g = tonumber(h:sub(3,4),16) or 255
  local b = tonumber(h:sub(5,6),16) or 255
  return {r/255, g/255, b/255}
end
local function shade(c, mul)
  c = c or {1,1,1}
  return { clamp((c[1] or 1)*mul,0,1), clamp((c[2] or 1)*mul,0,1), clamp((c[3] or 1)*mul,0,1) }
end

-- ===== Palettes dynamiques (pilotées par DB.healer.colors) =====
-- Tables vivantes utilisées par l’affichage (remplies via RebuildColors)
local TARGET_PALETTE    = { small={.6,1,.7}, medium={.6,1,.7}, big={.6,1,.7}, vbig={.6,1,.7} }
local NONTARGET_PALETTE = { small={.5,.85,1}, medium={.5,.85,1}, big={.5,.85,1}, vbig={.5,.85,1} }
local ABS_COLOR         = {1,1,0.7}

-- Remplit/rafraîchit les palettes depuis DB.healer.colors ; fallback “Cleric”
local function rebuildFromDB()
  DB.healer = DB.healer or {}
  DB.healer.colors = DB.healer.colors or {}
  local HC = DB.healer.colors

  -- base cible
  local tgtBase = (HC.target and (HC.target.medium or HC.target.big))
               or DB.healer.healMediumColor
               or hex("#a7f3d0") -- Cleric (mint)
  local ntBase  = (HC.nontarget and (HC.nontarget.medium or HC.nontarget.big))
               or tgtBase

  -- target tiers
  TARGET_PALETTE.small  = shade(tgtBase, 1.10)
  TARGET_PALETTE.medium = shade(tgtBase, 1.00)
  TARGET_PALETTE.big    = shade(tgtBase, 0.90)
  TARGET_PALETTE.vbig   = shade(tgtBase, 0.80)

  -- non-target tiers
  NONTARGET_PALETTE.small  = shade(ntBase, 1.10)
  NONTARGET_PALETTE.medium = shade(ntBase, 1.00)
  NONTARGET_PALETTE.big    = shade(ntBase, 0.90)
  NONTARGET_PALETTE.vbig   = shade(ntBase, 0.80)

  -- absorb
  local ac = HC.absorb or DB.healer.absorbColor or hex("#fef08a")
  ABS_COLOR = { ac[1] or 1, ac[2] or 0.95, ac[3] or 0.55 }
end

-- Exposés pour l’UI Options
function M.RebuildColors() rebuildFromDB() end
M.RefreshPalette = M.RebuildColors -- alias backward-compat

-- Optionnel : activer/désactiver les absorbs (utilisé par l’UI si présent)
function M.SetAbsorbsEnabled(on)
  HDB.absorbs = HDB.absorbs or {}
  HDB.absorbs.show = not not on
end

-- NEW: API pour activer/désactiver le préfixe "+"
function M.SetPlusEnabled(on)
  DB.healPlusEnabled = not not on
end

-- Premier build au chargement
rebuildFromDB()

-- ===== Formatage (aligné avec la base) =====
local shortRounded = DFFT.shortNumberRounded or function(n)
  n = math.max(0, math.floor((tonumber(n) or 0) + 0.5))
  if n < 1000 then return tostring(n) end
  if n < 1000000 then return string.format("%dk", math.floor(n/1000 + 0.5)) end
  local m = n/1000000
  local t = math.floor(m*10 + 0.5)/10
  if math.abs(t - math.floor(t)) < 1e-6 then return string.format("%dm", math.floor(t + 0.5)) end
  return string.format("%.1fm", t)
end
local short = DFFT.shortNumber or shortRounded

-- ===== Rôle actif =====
local function isHealerActive()
  if HDB.mode == "ON"  then return true end
  if HDB.mode == "OFF" then return false end
  local spec = GetSpecialization()
  return spec and (GetSpecializationRole(spec) == "HEALER") or false
end

-- ===== Forçages uniquement pour le TEST =====
M._forcePlayerAnchor_test = false -- “mode personnage” temporaire
M._forcedTargetGUID       = nil   -- simuler une cible si aucune (pour voir le côté gauche)

-- ===== Est-ce la “cible” (indépendant de l’ancrage global) =====
local function ownerIsTarget(dstGUID)
  if M._forcedTargetGUID then return (dstGUID == M._forcedTargetGUID) end
  local t = UnitGUID("target")
  return (t and dstGUID and t == dstGUID) and true or false
end

-- ===== Auto-calibration =====
local samples, times, head, size = {}, {}, 0, 0
local function windowSec() return (HDB.auto and HDB.auto.window) or 120 end
local function pushSample(v)
  head = head + 1; samples[head]=v; times[head]=GetTime(); size = size + 1
  local cutoff = GetTime() - windowSec()
  for i = head - size + 1, head do
    local t = times[i]; if not t or t >= cutoff then break else samples[i]=nil; times[i]=nil end
  end
  local n=0; for i=head - size + 1, head do if samples[i]~=nil then n=n+1 end end
  size = n
end
local function percentile(sorted, p)
  local n = #sorted; if n == 0 then return 0 end
  local k = math.max(1, math.min(n, math.floor(n*p + 0.5)))
  return sorted[k]
end
local function chooseTier(eff, isHOT)
  if HDB.auto and HDB.auto.heuristic then
    local maxv = 0; for i=head - size + 1, head do local v=samples[i]; if v and v>maxv then maxv=v end end
    if maxv <= 0 then return (eff>0 and "medium" or "small") end
    local r = eff/maxv
    if     r < 0.15 then return "small"
    elseif r < 0.35 then return "medium"
    elseif r < 0.65 then return "big"
    else return "vbig" end
  end
  local includeHOT = HDB.auto and HDB.auto.includeHOT
  if eff>0 and ((not isHOT) or includeHOT) then pushSample(eff) end
  local arr = {}; for i=head - size + 1, head do local v=samples[i]; if v then arr[#arr+1]=v end end
  table.sort(arr)
  if #arr == 0 then return (eff>0 and "medium" or "small") end
  local p60, p85, p97 = percentile(arr,0.60), percentile(arr,0.85), percentile(arr,0.97)
  if     eff < p60 then return "small"
  elseif eff < p85 then return "medium"
  elseif eff < p97 then return "big"
  else return "vbig" end
end

-- ===== Palette par appel (Cible/Hors cible par tier) =====
-- Le core n'a qu'une clé nonTargetColor ; on la positionne à la teinte hors-cible du tier courant au moment de l'affichage.
local function withHealPaletteFor(tier, isTarget, fn)
  rebuildFromDB() -- parano : s’assure qu’on suit bien la conf la plus récente
  local b_small, b_med, b_big, b_vbig = DB.smallColor, DB.mediumColor, DB.bigColor, DB.veryBigColor
  local b_nonTarget = DB.nonTargetColor

  DB.smallColor   = {TARGET_PALETTE.small[1],  TARGET_PALETTE.small[2],  TARGET_PALETTE.small[3]}
  DB.mediumColor  = {TARGET_PALETTE.medium[1], TARGET_PALETTE.medium[2], TARGET_PALETTE.medium[3]}
  DB.bigColor     = {TARGET_PALETTE.big[1],    TARGET_PALETTE.big[2],    TARGET_PALETTE.big[3]}
  DB.veryBigColor = {TARGET_PALETTE.vbig[1],   TARGET_PALETTE.vbig[2],   TARGET_PALETTE.vbig[3]}

  if not isTarget then
    local nt = NONTARGET_PALETTE[tier] or NONTARGET_PALETTE.small
    DB.nonTargetColor = {nt[1], nt[2], nt[3]}
  end

  local ok, err = pcall(fn)

  DB.smallColor, DB.mediumColor, DB.bigColor, DB.veryBigColor = b_small, b_med, b_big, b_vbig
  DB.nonTargetColor = b_nonTarget

  if not ok then dbg("Show failed:", err) end
end

-- ===== Overheal suffix =====
local function applyOverhealSuffix(txt, raw, overheal)
  local opt = HDB.overheal
  if not (opt and opt.show) then return txt end
  local oh = math.max(0, tonumber(overheal) or 0)
  local total = math.max(1, tonumber(raw) or 1)
  local ratio = oh / total
  local thr = opt.threshold or 0.25
  if ratio <= thr then return txt end
  local pct = math.floor(ratio*100 + 0.5)
  return string.format("%s (~%d%% OH)", txt, pct)
end

-- ===== Ancrage “personnage” temporaire (test) =====
local function withForcedPlayerAnchor(fn)
  if not M._forcePlayerAnchor_test then return fn() end
  local prev = DB.globalAnchorToTarget
  DB.globalAnchorToTarget = false
  local ok, err = pcall(fn)
  DB.globalAnchorToTarget = prev
  if not ok then dbg("anchor-show err:", err) end
end

-- ===== Affichages =====
local function showHealText(eff, txt, tier, isTarget, isCrit)
  withHealPaletteFor(tier, isTarget, function()
    local function doShow()
      if DFFT.showNumber then DFFT.showNumber(eff, txt, tier, isTarget, isCrit) end
    end
    if tier == "big" or tier == "vbig" then
      local pulseRGB = (isTarget and TARGET_PALETTE[tier] or NONTARGET_PALETTE[tier]) or TARGET_PALETTE.big
      if DFFT.HotOverrideBegin then DFFT.HotOverrideBegin(pulseRGB) end
      withForcedPlayerAnchor(doShow)
      local dur = math.max(
        type(DB.critPulseDuration)=="number" and DB.critPulseDuration or 0,
        type(DB.fadeOutTime)=="number"       and DB.fadeOutTime       or 0,
        1.2
      ) + 0.4
      if DFFT.HotOverrideEnd then C_Timer.After(dur, DFFT.HotOverrideEnd) end
    else
      withForcedPlayerAnchor(doShow)
    end
  end)
end

-- Palette absorb uniforme en jaune pâle
local function withAbsorbPalette(fn)
  rebuildFromDB()
  local b_small, b_med, b_big, b_vbig = DB.smallColor, DB.mediumColor, DB.bigColor, DB.veryBigColor
  local b_nonTarget = DB.nonTargetColor
  DB.smallColor, DB.mediumColor, DB.bigColor, DB.veryBigColor = ABS_COLOR, ABS_COLOR, ABS_COLOR, ABS_COLOR
  DB.nonTargetColor = ABS_COLOR
  local ok, err = pcall(fn)
  DB.smallColor, DB.mediumColor, DB.bigColor, DB.veryBigColor = b_small, b_med, b_big, b_vbig
  DB.nonTargetColor = b_nonTarget
  if not ok then dbg("abs show err:", err) end
end

local function showAbsorbText(eff, txt, tier, isTarget)
  withAbsorbPalette(function()
    local function doShow()
      if DFFT.showNumber then DFFT.showNumber(eff, txt, tier, isTarget, false) end
    end
    if tier == "big" or tier == "vbig" then
      if DFFT.HotOverrideBegin then DFFT.HotOverrideBegin(ABS_COLOR) end
      withForcedPlayerAnchor(doShow)
      local dur = math.max(
        type(DB.critPulseDuration)=="number" and DB.critPulseDuration or 0,
        type(DB.fadeOutTime)=="number"       and DB.fadeOutTime       or 0,
        1.2
      ) + 0.4
      if DFFT.HotOverrideEnd then C_Timer.After(dur, DFFT.HotOverrideEnd) end
    else
      withForcedPlayerAnchor(doShow)
    end
  end)
end

-- ===== Emissions =====
local function emitHeal(dstGUID, amount, overheal, isCrit, isHOT)
  local amt = tonumber(amount) or 0
  local oh  = tonumber(overheal) or 0
  local eff = math.max(0, amt - oh)
  if eff <= 0 then return end
  local tier = chooseTier(eff, isHOT)
  local isTarget = ownerIsTarget(dstGUID)

  -- nombre formaté
  local nstr = (tier == "small" or tier == "medium") and shortRounded(eff) or short(eff)

  -- NEW: n’ajoute le + que si DB.healPlusEnabled n’est pas false
  local txt = (DB.healPlusEnabled ~= false) and ("+" .. nstr) or nstr

  -- suffixe overheal éventuel
  txt = applyOverhealSuffix(txt, amt, oh)

  showHealText(eff, txt, tier, isTarget, isCrit)
end

-- Absorption : delta positif de UnitGetTotalAbsorbs(unit)
local function emitAbsorb(dstGUID, amount)
  if not (HDB.absorbs and HDB.absorbs.show) then return end
  local eff = tonumber(amount) or 0
  if eff <= (HDB.absorbs.minDelta or 1) then return end
  local tier = chooseTier(eff, false)
  local isTarget = ownerIsTarget(dstGUID)
  local nstr = (tier=="small" or tier=="medium") and shortRounded(eff) or short(eff)
  local txt = "(" .. nstr .. ")"
  showAbsorbText(eff, txt, tier, isTarget)
end

-- ===== Source = joueur / pet (pour heals via CLEU) =====
local playerGUID, petGUID
local function isFromMe(srcGUID)
  if not srcGUID then return false end
  if srcGUID == playerGUID then return true end
  if DB.includePet and petGUID and srcGUID == petGUID then return true end
  return false
end

-- ===== Absorbs tracking (player/target) =====
local lastAbs = { player = 0, target = 0 }
local function scanAbs(unit)
  local guid = UnitGUID(unit)
  if not guid then return end
  local now = UnitGetTotalAbsorbs and UnitGetTotalAbsorbs(unit) or 0
  local prev = lastAbs[unit] or 0
  if now > prev then emitAbsorb(guid, now - prev) end
  lastAbs[unit] = now
end

-- ===== Events =====
local f = M._frame or CreateFrame("Frame")
M._frame = f
f:SetScript("OnEvent", function(_, event, ...)
  if event == "PLAYER_LOGIN" or event == "PLAYER_ENTERING_WORLD" then
    playerGUID = UnitGUID("player"); petGUID = UnitGUID("pet")
    lastAbs.player = (UnitGetTotalAbsorbs and UnitGetTotalAbsorbs("player")) or 0
    if UnitExists("target") then
      lastAbs.target = (UnitGetTotalAbsorbs and UnitGetTotalAbsorbs("target")) or 0
    end
    rebuildFromDB()
  elseif event == "UNIT_PET" then
    if ... == "player" then petGUID = UnitGUID("pet") end
  elseif event == "PLAYER_TARGET_CHANGED" then
    lastAbs.target = (UnitGetTotalAbsorbs and UnitGetTotalAbsorbs("target")) or 0
  elseif event == "UNIT_ABSORB_AMOUNT_CHANGED" then
    local unit = ...
    if unit == "player" or unit == "target" then scanAbs(unit) end
  elseif event == "COMBAT_LOG_EVENT_UNFILTERED" then
    if not isHealerActive() then return end
    local _, sub,
      _, srcGUID, _, _, _,
      dstGUID, _, _, _,
      p1, p2, p3, p4, p5, p6, p7 = CombatLogGetCurrentEventInfo()
    if sub == "SPELL_HEAL" or sub == "SPELL_PERIODIC_HEAL" then
      if isFromMe(srcGUID) then
        emitHeal(dstGUID, p4, p5, not not p7, sub == "SPELL_PERIODIC_HEAL")
      end
    end
  end
end)
f:RegisterEvent("PLAYER_LOGIN")
f:RegisterEvent("PLAYER_ENTERING_WORLD")
f:RegisterEvent("UNIT_PET")
f:RegisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
f:RegisterEvent("PLAYER_TARGET_CHANGED")
f:RegisterEvent("UNIT_ABSORB_AMOUNT_CHANGED")

-- ===== Test API =====
local function testBurstFor(dstGUID)
  C_Timer.After(0.05,  function() emitHeal(dstGUID,  1800,   0,    false, false) end)  -- Small
  C_Timer.After(0.15,  function() emitHeal(dstGUID, 22000,  1500,  false, false) end)  -- Medium
  C_Timer.After(0.25,  function() emitHeal(dstGUID, 12000,  2000,  false, true ) end)  -- HoT tick
  C_Timer.After(0.40,  function() emitHeal(dstGUID, 95000,  5000,  true,  false) end)  -- Big crit
  C_Timer.After(0.60,  function() emitHeal(dstGUID, 420000, 20000, true,  false) end)  -- Ultra crit
  C_Timer.After(0.80,  function() emitAbsorb(dstGUID, 38000) end)                       -- Absorb
end

function M.TestHeals()
  -- Le test se comporte TOUJOURS comme en mode “personnage”
  M._forcePlayerAnchor_test = true
  local p = UnitGUID("player")
  local t = UnitGUID("target")
  if t then
    testBurstFor(t)                                  -- côté cible (gauche), ancré “joueur”
    C_Timer.After(1.2, function() testBurstFor(p) end) -- puis hors-cible (droite)
    C_Timer.After(2.8, function() M._forcePlayerAnchor_test = false end)
  else
    -- Pas de cible : simule une cible pour voir aussi le côté "gauche"
    local fake = "SCT_FAKE_TARGET_GUID"
    M._forcedTargetGUID = fake
    testBurstFor(fake)
    C_Timer.After(1.2, function()
      testBurstFor(p)
      C_Timer.After(1.6, function()
        M._forcedTargetGUID = nil
        M._forcePlayerAnchor_test = false
      end)
    end)
  end
end
M.TestShowHeals = M.TestHeals
