-- Rolling_Start_App_Online.lua (CSP Online Client Script - v3 Production Edition)
-- Khusus Server Online (AssettoServer / ASM):
--   - Hanya aktif pada sesi Race (Practice & Qualifying bebas tanpa hold/penalti)
--   - Active Grid: menghitung posisi grid HANYA dari pemain yang benar-benar terhubung (c.isConnected)
--     sehingga walau server 22 slot tapi cuma ada 4 pemain, posisi terkunci P1-P4 (bukan P20).
--   - Leader Tracking: mengikuti pemain aktif terdepan (bukan mengandalkan racePosition == 1 yang bisa kosong)
--   - Staggered Grid Hold: mobil ditahan sampai giliran posisinya (jeda 1.5s per posisi aktif)
--   - Phase 1 (Single-File, 0.0 - 0.67): maks 100 km/h
--   - Phase 2 (Double-File & Maintain Speed, 0.67 - 1.0): maks 60 km/h (standar FIA WEC)
--   - Jump Start (default >= 0.92, khusus layout Spa >= 0.98) -> Stop & Go 10s
--   - Overtake di Formation Lap (>= 5s warning) -> Drive-Through
--   - Anti-Teleport (pCar.isInPit), 3 lap pasca-Lap 1 -> DSQ
--   - Safe Sandbox: pcall untuk physics API, timer dt lokal (tanpa os.clock), guard windowWidth

local SPEED_LIMIT_P1    = 100.0 -- km/h saat single-file (0.0 - 0.67)
local SPEED_LIMIT_P2    = 60.0  -- km/h saat double-file & maintain speed (0.67 - 1.0)
local GRID_RELEASE_STEP = 1.5   -- jeda lepas per posisi aktif dari grid (detik)
local SG_HOLD_TIME      = 10.0  -- detik Stop & Go
local MAX_PEN_LAPS      = 3     -- maksimal lap sebelum DSQ

local rollingStartComplete      = false
local hasEnteredPhase2          = false
local lockedStartPos            = nil
local lockedStartCars           = 0
local sessionStartTimer         = 0.0
local playerLap1Anchored        = false
local playerPenaltyAnchorLap    = 1
local uiBlinkTimer              = 0.0

local penaltyWarning            = false
local penaltyWarningTimer       = 0.0
local penaltyTargetPos          = 0
local overtakePenaltyPending    = false

local jumpStartDetected         = false
local jumpStartHoldTimer        = 0.0

local dtActive                  = false
local dtInPitlaneLegit          = false
local dtTeleported              = false
local dtCompleted               = false
local dtNoticeTimer             = 0.0

local sgActive                  = false
local sgTimer                   = SG_HOLD_TIME
local sgInPitlaneLegit          = false
local sgTeleported              = false
local sgServing                 = false
local sgCompleted               = false
local sgNoticeTimer             = 0.0

local disqualified              = false
local disqualifiedReason        = ""

local lastSessionIndex          = -1

-- Helper aman agar tidak crash jika CSP online membatasi physics API
local function safeForceThrottle(dur, val)
  if physics and physics.forceUserThrottleFor then
    pcall(physics.forceUserThrottleFor, dur, val)
  end
end

local function safeForceBrakes(dur, val)
  if physics and physics.forceUserBrakesFor then
    pcall(physics.forceUserBrakesFor, dur, val)
  end
end

local function IsRaceSession(sim)
  if not sim then return false end
  if ac and ac.SessionType and sim.raceSessionType ~= nil then
    return sim.raceSessionType == ac.SessionType.Race
  end
  return true
end

local function IsSpaTrack()
  local trackID = ac.getTrackID()
  if not trackID then return false end
  return string.find(string.lower(trackID), "spa") ~= nil
end

local function resetAllStates()
  rollingStartComplete   = false
  hasEnteredPhase2       = false
  lockedStartPos         = nil
  lockedStartCars        = 0
  sessionStartTimer      = 0.0
  playerLap1Anchored     = false
  playerPenaltyAnchorLap = 1

  penaltyWarning         = false
  penaltyWarningTimer    = 0.0
  penaltyTargetPos       = 0
  overtakePenaltyPending = false

  jumpStartDetected      = false
  jumpStartHoldTimer     = 0.0

  dtActive               = false
  dtInPitlaneLegit       = false
  dtTeleported           = false
  dtCompleted            = false
  dtNoticeTimer          = 0.0

  sgActive               = false
  sgTimer                = SG_HOLD_TIME
  sgInPitlaneLegit       = false
  sgTeleported           = false
  sgServing              = false
  sgCompleted            = false
  sgNoticeTimer          = 0.0

  disqualified           = false
  disqualifiedReason     = ""
end

-- Menghitung peringkat aktif HANYA di antara pemain yang sedang terhubung (mengabaikan slot kosong)
local function getActiveGridPos(pCar)
  local sim = ac.getSim()
  local rank = 1
  local activeCount = 0
  for i = 0, sim.carsCount - 1 do
    local c = ac.getCar(i)
    if c and c.isConnected then
      activeCount = activeCount + 1
      if c.index ~= pCar.index then
        local cPos = c.racePosition or 0
        local pPos = pCar.racePosition or 0
        if cPos > 0 and pPos > 0 and cPos < pPos then
          rank = rank + 1
        end
      end
    end
  end
  return rank, math.max(1, activeCount)
end

-- Mencari mobil terdepan di antara pemain yang benar-benar terhubung
local function getLeaderCar()
  local sim = ac.getSim()
  local leader = nil
  local bestPos = 9999
  for i = 0, sim.carsCount - 1 do
    local c = ac.getCar(i)
    if c and c.isConnected then
      local pos = c.racePosition or 0
      if pos > 0 and pos < bestPos then
        bestPos = pos
        leader = c
      end
    end
  end
  return leader
end

function script.update(dt)
  uiBlinkTimer = uiBlinkTimer + dt
  local sim = ac.getSim()
  if not sim then return end

  -- Reset penuh saat ganti sesi atau restart sesi
  if sim.currentSessionIndex ~= lastSessionIndex then
    lastSessionIndex = sim.currentSessionIndex
    resetAllStates()
  end

  -- Hanya aktif di sesi Race (Practice & Qualifying bebas)
  if not IsRaceSession(sim) then return end

  local pCar = ac.getCar(0)
  if not pCar then return end

  if not sim.isSessionStarted then
    resetAllStates()
    local rank, count = getActiveGridPos(pCar)
    lockedStartPos = rank
    lockedStartCars = count
    return
  end

  if not lockedStartPos or lockedStartPos <= 0 then
    local rank, count = getActiveGridPos(pCar)
    lockedStartPos = rank
    lockedStartCars = count
  end

  sessionStartTimer = sessionStartTimer + dt

  -- Staggered Grid Release berdasarkan posisi aktif (P1 - P_aktif)
  local pos = lockedStartPos or 1
  local myReleaseTime = math.max(0, (pos - 1) * GRID_RELEASE_STEP)
  local isWaitingGridRelease = (not rollingStartComplete) and (sessionStartTimer < myReleaseTime)
  if isWaitingGridRelease then
    safeForceThrottle(0.1, 0.0)
    safeForceBrakes(0.1, 1.0)
  end

  local leaderCar = getLeaderCar()
  local leaderProg = (leaderCar and leaderCar.splinePosition) or pCar.splinePosition
  local playerProg = pCar.splinePosition

  -- Transisi Phase 2 (Double-File)
  if not hasEnteredPhase2 and (leaderProg >= 0.67 or playerProg >= 0.67) then
    hasEnteredPhase2 = true
  end

  -- Green Flag saat ada pemain aktif (terutama leader) menyelesaikan Formation Lap (lapCount >= 1)
  if not rollingStartComplete then
    for i = 0, sim.carsCount - 1 do
      local c = ac.getCar(i)
      if c and c.isConnected and (c.lapCount or 0) >= 1 then
        rollingStartComplete = true
        break
      end
    end
  end

  -- Anchor Lap 1 (formation lap tidak ikut memotong jatah penalti)
  if rollingStartComplete then
    local curP = pCar.lapCount or 0
    if not playerLap1Anchored and curP >= 1 then
      playerLap1Anchored = true
      playerPenaltyAnchorLap = curP
    end
    penaltyWarning = false
    penaltyWarningTimer = 0.0
    if overtakePenaltyPending and not dtActive and not dtCompleted then
      overtakePenaltyPending = false
      dtActive = true
    end
  end

  -- Deteksi Jump Start & Overtake selama Formation Lap
  if not rollingStartComplete and not disqualified then
    local isSpa = IsSpaTrack()
    local jsThreshold = isSpa and 0.98 or 0.92
    local inMaintainZone = (leaderProg >= jsThreshold) or (playerProg >= jsThreshold)

    if hasEnteredPhase2 and inMaintainZone and not jumpStartDetected and not sgCompleted then
      if pCar.speedKmh > (SPEED_LIMIT_P2 + 5.0) and pCar.gas > 0.35 then
        jumpStartHoldTimer = jumpStartHoldTimer + dt
        if jumpStartHoldTimer >= 0.5 then
          jumpStartDetected = true
          sgActive = true
          sgTimer = SG_HOLD_TIME
        end
      else
        jumpStartHoldTimer = math.max(0.0, jumpStartHoldTimer - dt * 2.0)
      end
    else
      jumpStartHoldTimer = 0.0
    end

    -- Deteksi Overtake pakai peringkat aktif (bukan slot kosong server)
    local currentRank = getActiveGridPos(pCar)
    if (not isWaitingGridRelease) and lockedStartPos and lockedStartPos > 0 and currentRank < lockedStartPos then
      penaltyWarning = true
      penaltyTargetPos = lockedStartPos
      penaltyWarningTimer = penaltyWarningTimer + dt
      if penaltyWarningTimer >= 5.0 then
        overtakePenaltyPending = true
      end
    else
      penaltyWarning = false
      penaltyWarningTimer = 0.0
    end
  end

  -- Update Stop & Go 10s (Anti-Teleport)
  if sgActive and not sgCompleted and not disqualified then
    local curLap = pCar.lapCount or 0
    if pCar.isInPitlane and not pCar.isInPit and not sgTeleported then
      sgInPitlaneLegit = true
    end
    if pCar.isInPit then
      if not sgInPitlaneLegit then
        sgTeleported = true
        sgServing = false
      elseif pCar.speedKmh < 2.0 then
        sgServing = true
        sgTimer = math.max(0.0, sgTimer - dt)
        safeForceThrottle(0.1, 0.0)
        if sgTimer <= 0.0 then
          sgActive = false
          sgCompleted = true
          sgServing = false
          sgNoticeTimer = 4.0
        end
      else
        sgServing = false
      end
    elseif not pCar.isInPitlane then
      sgTeleported = false
      sgInPitlaneLegit = false
      sgServing = false
    end

    if sgActive and rollingStartComplete and playerLap1Anchored and (curLap - playerPenaltyAnchorLap) >= MAX_PEN_LAPS then
      sgActive = false
      disqualified = true
      disqualifiedReason = "MISSED STOP & GO (10s)"
    end
  end

  -- Update Drive-Through (Wajib kunjungan pit terpisah dari S&G, Anti-Teleport)
  if dtActive and not dtCompleted and not disqualified then
    local curLap = pCar.lapCount or 0
    if pCar.isInPit or sgActive or sgServing then
      dtTeleported = true
      dtInPitlaneLegit = false
    elseif pCar.isInPitlane then
      if not dtTeleported then
        dtInPitlaneLegit = true
      end
    elseif dtInPitlaneLegit and not pCar.isInPitlane then
      if not dtTeleported then
        dtActive = false
        dtCompleted = true
        dtNoticeTimer = 4.0
      else
        dtInPitlaneLegit = false
        dtTeleported = false
      end
    else
      dtTeleported = false
    end

    if dtActive and rollingStartComplete and playerLap1Anchored and (curLap - playerPenaltyAnchorLap) >= MAX_PEN_LAPS then
      dtActive = false
      disqualified = true
      disqualifiedReason = "MISSED DRIVE-THROUGH"
    end
  end

  if sgNoticeTimer > 0 then sgNoticeTimer = math.max(0, sgNoticeTimer - dt) end
  if dtNoticeTimer > 0 then dtNoticeTimer = math.max(0, dtNoticeTimer - dt) end
  if disqualified then safeForceThrottle(0.1, 0.0) end
end

function script.drawUI()
  local sim = ac.getSim()
  if not sim or not IsRaceSession(sim) then return end
  local screenW = sim.windowWidth
  if not screenW or screenW <= 0 then return end

  local pCar = ac.getCar(0)
  if not pCar then return end

  local txt, bgCol, txtCol = nil, rgbm(0.1, 0.1, 0.1, 0.9), rgbm(1, 1, 1, 1)

  local pos = lockedStartPos or 1
  local myReleaseTime = math.max(0, (pos - 1) * GRID_RELEASE_STEP)
  local isWaitingGridRelease = (not rollingStartComplete) and sim.isSessionStarted and (sessionStartTimer < myReleaseTime)

  if disqualified then
    txt = string.format("DISQUALIFIED - %s", disqualifiedReason)
    bgCol = rgbm(0.82, 0.06, 0.06, 0.98)
    txtCol = (math.sin(uiBlinkTimer * 10) > 0) and rgbm(1, 1, 1, 1) or rgbm(0, 0, 0, 1)
  elseif sgNoticeTimer > 0 then
    txt = "STOP & GO SERVED - GO!"
    bgCol = rgbm(0.05, 0.68, 0.16, 0.98)
  elseif dtNoticeTimer > 0 then
    txt = "DRIVE-THROUGH PENALTY SERVED"
    bgCol = rgbm(0.05, 0.68, 0.16, 0.98)
  elseif sgActive then
    local lapsElapsed = (rollingStartComplete and playerLap1Anchored) and math.max(0, (pCar.lapCount or 0) - playerPenaltyAnchorLap) or 0
    local lapsLeft = math.max(1, MAX_PEN_LAPS - lapsElapsed)
    if sgServing then
      txt = string.format("STOP & GO: HOLD %.1fs", sgTimer)
      bgCol = rgbm(0.90, 0.12, 0.06, 0.98)
    elseif sgTeleported then
      txt = "STOP & GO INVALID: DO NOT TELEPORT!"
      bgCol = rgbm(0.85, 0.10, 0.10, 0.98)
    else
      txt = string.format("JUMP START! STOP & GO 10s (%d LAP LEFT)", lapsLeft)
      bgCol = (math.sin(uiBlinkTimer * 8) > 0) and rgbm(0.90, 0.08, 0.08, 0.98) or rgbm(0.55, 0.05, 0.05, 0.95)
    end
  elseif dtActive then
    local lapsElapsed = (rollingStartComplete and playerLap1Anchored) and math.max(0, (pCar.lapCount or 0) - playerPenaltyAnchorLap) or 0
    local lapsLeft = math.max(1, MAX_PEN_LAPS - lapsElapsed)
    txt = string.format("OVERTAKE! DRIVE-THROUGH (%d LAP LEFT)", lapsLeft)
    bgCol = (math.sin(uiBlinkTimer * 8) > 0) and rgbm(0.95, 0.42, 0.0, 0.98) or rgbm(0.65, 0.25, 0.0, 0.95)
  elseif isWaitingGridRelease then
    local rem = math.max(0.0, myReleaseTime - sessionStartTimer)
    txt = string.format("HOLD GRID (P%d/%d) - RELEASE IN %.1fs", pos, math.max(pos, lockedStartCars), rem)
    bgCol = rgbm(0.90, 0.15, 0.15, 0.95)
    txtCol = rgbm(1, 1, 1, 1)
  elseif (not rollingStartComplete) and overtakePenaltyPending then
    txt = "DRIVE-THROUGH PENALTY AT GREEN FLAG"
    bgCol = rgbm(0.95, 0.45, 0.0, 0.98)
    txtCol = rgbm(0, 0, 0, 1)
  elseif (not rollingStartComplete) and penaltyWarning then
    local rem = math.max(0, 5.0 - penaltyWarningTimer)
    txt = string.format("RETURN TO P%d (%.1fs) - NO OVERTAKING!", penaltyTargetPos, rem)
    bgCol = rgbm(0.98, 0.58, 0.0, 0.98)
    txtCol = rgbm(0, 0, 0, 1)
  elseif not rollingStartComplete then
    local targetSpd = hasEnteredPhase2 and SPEED_LIMIT_P2 or SPEED_LIMIT_P1
    txt = hasEnteredPhase2 and string.format("DOUBLE FILE - MAX %.0f KM/H", targetSpd) or string.format("FORMATION LAP - MAX %.0f KM/H", targetSpd)
    bgCol = rgbm(0.98, 0.78, 0.0, 0.95)
    txtCol = rgbm(0, 0, 0, 1)
  end

  if txt then
    local fontSize = 22
    local size = ui.measureDWriteText(txt, fontSize)
    local padX, padY = 24, 12
    local boxW, boxH = size.x + padX * 2, size.y + padY * 2
    local x = (screenW - boxW) / 2
    local y = 90
    ui.drawRectFilled(vec2(x, y), vec2(x + boxW, y + boxH), bgCol, 6)
    ui.dwriteDrawText(txt, fontSize, vec2(x + padX, y + padY), txtCol)
  end
end
