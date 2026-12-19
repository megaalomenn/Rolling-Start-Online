-- Rolling_Start_App_Online.lua (CSP Online Script for AssettoServer)
-- Parity dengan versi Offline terbaru (v4_Spa098 / v5_NewIcon) + Staggered Grid Release
-- Skema Penalti Ketat LMU/WEC:
--   - Staggered Grid Hold: Mobil ditahan di grid sampai giliran posisinya (jeda 1.5s per posisi dari P1)
--   - Phase 1 (Single-File, 0.0 - 0.67): maks 100 km/h
--   - Phase 2 (Double-File & Maintain Speed, 0.67 - 1.0): maks 60 km/h (standar FIA WEC)
--   - Jump Start (default >= 0.92, khusus semua layout Spa >= 0.98) -> Stop & Go 10s
--   - Overtake di Formation Lap (>= 5s warning) -> Drive-Through
--   - Wajib kunjungan pit terpisah, Anti-Teleport (pCar.isInPit), 3 lap pasca-Lap 1 -> DSQ

local SPEED_LIMIT_P1 = 100.0 -- km/h saat single-file (0.0 - 0.67)
local SPEED_LIMIT_P2 = 60.0  -- km/h saat double-file & maintain speed (0.67 - 1.0, standar WEC)
local GRID_RELEASE_STEP = 1.5 -- jeda lepas per posisi dari grid (detik)
local SG_HOLD_TIME   = 10.0  -- detik Stop & Go
local MAX_PEN_LAPS   = 3     -- maksimal lap sebelum DSQ

local rollingStartComplete      = false
local hasEnteredPhase2          = false
local lockedStartPos            = nil
local sessionStartTimer         = 0.0
local playerLap1Anchored        = false
local playerPenaltyAnchorLap    = 1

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

local function IsSpaTrack()
  local trackID = ac.getTrackID()
  if not trackID then return false end
  return string.find(string.lower(trackID), "spa") ~= nil
end

local function resetAllStates()
  rollingStartComplete   = false
  hasEnteredPhase2       = false
  lockedStartPos         = nil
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

local function getP1Car()
  local sim = ac.getSim()
  for i = 0, sim.carsCount - 1 do
    local c = ac.getCar(i)
    if c and c.isConnected and c.racePosition == 1 then
      return c
    end
  end
  return nil
end

function script.update(dt)
  local sim = ac.getSim()
  if not sim.isOnlineRace then return end

  local pCar = ac.getCar(0)
  if not pCar then return end

  -- Reset penuh saat ganti sesi atau restart sesi
  if sim.currentSessionIndex ~= lastSessionIndex then
    lastSessionIndex = sim.currentSessionIndex
    resetAllStates()
  end

  if not sim.isSessionStarted then
    resetAllStates()
    lockedStartPos = pCar.racePosition
    return
  end

  if not lockedStartPos then
    lockedStartPos = pCar.racePosition
  end

  sessionStartTimer = sessionStartTimer + dt

  -- Staggered Grid Release: tahan mobil di grid sampai giliran posisinya maju
  local myReleaseTime = math.max(0, (lockedStartPos - 1) * GRID_RELEASE_STEP)
  local isWaitingGridRelease = (not rollingStartComplete) and (sessionStartTimer < myReleaseTime)
  if isWaitingGridRelease then
    physics.forceUserThrottleFor(0.1, 0.0)
    physics.forceUserBrakesFor(0.1, 1.0)
  end

  local p1Car = getP1Car()
  local p1Prog = (p1Car and p1Car.splinePosition) or pCar.splinePosition
  local playerProg = pCar.splinePosition

  -- Transisi Phase 2 (Double-File)
  if not hasEnteredPhase2 and (p1Prog >= 0.67 or playerProg >= 0.67) then
    hasEnteredPhase2 = true
  end

  -- Green Flag saat ada mobil (terutama P1) menyelesaikan Formation Lap (lapCount >= 1)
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
    local inMaintainZone = (p1Prog >= jsThreshold) or (playerProg >= jsThreshold)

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

    -- Deteksi Overtake di Formation Lap -> Drive-Through saat Green Flag (setelah lepas dari grid)
    if (not isWaitingGridRelease) and lockedStartPos and pCar.racePosition < lockedStartPos then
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
        physics.forceUserThrottleFor(0.1, 0.0)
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
  if disqualified then physics.forceUserThrottleFor(0.1, 0.0) end
end

function script.drawUI()
  local sim = ac.getSim()
  if not sim.isOnlineRace then return end
  local pCar = ac.getCar(0)
  if not pCar then return end

  local screenW = sim.windowWidth
  local txt, bgCol, txtCol = nil, rgbm(0.1, 0.1, 0.1, 0.9), rgbm(1, 1, 1, 1)

  local myReleaseTime = lockedStartPos and math.max(0, (lockedStartPos - 1) * GRID_RELEASE_STEP) or 0
  local isWaitingGridRelease = (not rollingStartComplete) and sim.isSessionStarted and (sessionStartTimer < myReleaseTime)

  if disqualified then
    txt = string.format("DISQUALIFIED - %s", disqualifiedReason)
    bgCol = rgbm(0.82, 0.06, 0.06, 0.98)
    txtCol = (math.sin(os.clock() * 10) > 0) and rgbm(1, 1, 1, 1) or rgbm(0, 0, 0, 1)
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
      bgCol = (math.sin(os.clock() * 8) > 0) and rgbm(0.90, 0.08, 0.08, 0.98) or rgbm(0.55, 0.05, 0.05, 0.95)
    end
  elseif dtActive then
    local lapsElapsed = (rollingStartComplete and playerLap1Anchored) and math.max(0, (pCar.lapCount or 0) - playerPenaltyAnchorLap) or 0
    local lapsLeft = math.max(1, MAX_PEN_LAPS - lapsElapsed)
    txt = string.format("OVERTAKE! DRIVE-THROUGH (%d LAP LEFT)", lapsLeft)
    bgCol = (math.sin(os.clock() * 8) > 0) and rgbm(0.95, 0.42, 0.0, 0.98) or rgbm(0.65, 0.25, 0.0, 0.95)
  elseif isWaitingGridRelease then
    local rem = math.max(0.0, myReleaseTime - sessionStartTimer)
    txt = string.format("HOLD GRID (P%d) - RELEASE IN %.1fs", lockedStartPos or 1, rem)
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
