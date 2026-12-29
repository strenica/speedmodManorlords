-- SpeedControl (256x version): raises Manor Lords game speed beyond the vanilla ladder.
-- Same as the 64x version, plus 128x and 256x. Install only one of the two.
--
-- From the 0.8.126 object dump:
--   /Script/ManorLords.RTSMultiEngineCPP (Actor) : gameSpeed : float, setGameSpeed(NewSpeed)
--   /Game/CPP_BP/MyPawnCPP_BP3_C         (Pawn)  : setGameSpeed(NewSpeed)
--   /Game/UI/HUD/W_HUD_Timer             has no speed text block, only SelectedSpeedButton.
--   The game's own buttons are 1x, 4x and 8x.
--
-- An on-screen label via KismetSystemLibrary:PrintString crashed the game twice
-- (EXCEPTION_ACCESS_VIOLATION in UE4SS.dll), and a self-test scheduled from a loop crashed
-- once. Neither is in this file. The speed is shown by our own TextBlock beside the date on the
-- HUD clock instead, and 16x to 256x buttons are added after the game's own speed buttons.
-- Both are put on the clock when a settlement loads, and both follow the game's own buttons.
--
-- Key callbacks run on UE4SS's own thread, so everything goes through ExecuteInGameThread.
--
-- Keys: F3 = next multiplier up (2, 4, 8, 16, 32, 64, 128, 256), F4 = reset to 1.0.
-- F5 is left alone on purpose: it is the game's quicksave key.
-- The game's own speed up and slow down keys, whatever they are bound to, also go on past 8x:
-- 1, 4, 8, 16 and so on up to 256, and back down the same way.

-- Villagers act once per frame. When a frame covers too much game time they lose work while the
-- calendar, food and fuel use go on, so above 8x the speed is held down to what they can follow.

local UEHelpers = require("UEHelpers")

local PRESETS = { 2.0, 4.0, 8.0, 16.0, 32.0, 64.0, 128.0, 256.0 }
local REPEAT_GUARD_MS = 300
local MAX_STEP = 1.6 -- most game seconds one frame may cover; 0 turns the automatic limit off
local LIMIT_FROM = 8.0 -- the game's own speeds, up to this one, are never held down
local LIMIT_EVERY = 10 -- frames between adjustments
local LABEL_EVERY = 60 -- frames between label updates while the limit is active
local LABEL_NAME = "SpeedControlLabel"
local EXTRA_BUTTONS = { 16.0, 32.0, 64.0, 128.0, 256.0 }
local KEY_STEPS = { 1.0, 4.0, 8.0, 16.0, 32.0, 64.0, 128.0, 256.0 } -- for the game's own speed keys
local BUTTON_CLASS = "/Game/UI/W_MaterialButton.W_MaterialButton_C"
local EMPTY_TEXTURE = "/Game/UWG/ui_textures/emptyAlpha.emptyAlpha"
local HALIGN_CENTER, VALIGN_CENTER = 2, 2
local GAME_SPEEDS = { [1.0] = true, [4.0] = true, [8.0] = true } -- the game's own buttons
local PAUSE_KEY_EVENT = "/Game/CPP_BP/MyPawnCPP_BP3.MyPawnCPP_BP3_C:InpActEvt_pause_K2Node_InputActionEvent_1"
local SPEED_UP_KEY_EVENT = "/Game/CPP_BP/MyPawnCPP_BP3.MyPawnCPP_BP3_C:InpActEvt_fastSpeed_K2Node_InputActionEvent_4"
local SLOW_DOWN_KEY_EVENT = "/Game/CPP_BP/MyPawnCPP_BP3.MyPawnCPP_BP3_C:InpActEvt_slowSpeed_K2Node_InputActionEvent_3"
local TICK_EVENT = "/Game/CPP_BP/MyPawnCPP_BP3.MyPawnCPP_BP3_C:ReceiveTick"
local SPEED_CHANGED_EVENT = "/Game/UI/HUD/W_HUD_Timer.W_HUD_Timer_C:OnGameSpeedChanged_Event"

local function log(fmt, ...)
    print("[SpeedControl] " .. string.format(fmt, ...) .. "\n")
end

-- The CDO shares the class name, so skip anything named Default__.
local function getEngineInstance()
    local objects = FindAllOf("RTSMultiEngineCPP")
    if not objects then return nil end
    for _, obj in ipairs(objects) do
        local fullName = obj:GetFullName()
        if fullName and not fullName:find("Default__") and obj:IsValid() then
            return obj
        end
    end
    return nil
end

local function getPawn()
    local pawn = UEHelpers.GetPlayer()
    if pawn and pawn:IsValid() then return pawn end
    return nil
end

local function nowMs()
    local ok, t = pcall(function() return os.clock() end)
    if ok and type(t) == "number" then return math.floor(t * 1000) end
    return nil
end

-- Live HUD clocks only: the CDO and the MainUICPP template share the class name.
local function liveClocks()
    local result = {}
    for _, obj in ipairs(FindAllOf("W_HUD_Timer_C") or {}) do
        if obj:IsValid() and obj:GetFullName():find("/Engine/Transient", 1, true) then
            table.insert(result, obj)
        end
    end
    return result
end

local function findLabel(row)
    for i = 0, row:GetChildrenCount() - 1 do
        local child = row:GetChildAt(i)
        if child:IsValid() and child:GetFName():ToString() == LABEL_NAME then return child end
    end
    return nil
end

local function createLabel(clock, row, month)
    local label = StaticConstructObject(StaticFindObject("/Script/UMG.TextBlock"), clock.WidgetTree, FName(LABEL_NAME))
    if not label:IsValid() then error("could not construct a TextBlock") end
    label:SetFont(month.Font)
    label:SetColorAndOpacity(month.ColorAndOpacity)
    local slot = row:AddChild(label)
    if slot:IsValid() then
        slot:SetPadding({ Left = 12.0, Top = 0.0, Right = 0.0, Bottom = 0.0 })
    end
    return label
end

-- Copied from the game's own 8x button. Only plain values: assigning whole structs (ButtonStyle,
-- BrushSettings) or soft references (NormalMaterial...) from Lua crashed the game.
local COPIED_PROPERTIES = {
    "Material", "TextureParamName", "HoveredParamName", "PressedParamName", "SelectedParamName",
    "InactiveParamName", "HoveredSound", "PressedSound", "SelectedSound",
    "bUseDynamicMaterials", "FillImageHAlign", "FillImageVAlign",
}

local lastSpeed = 1.0 -- speed picked, as last seen while time was running; engine.gameSpeed is 0 when paused
local heldSpeed = nil -- what the automatic limit made of it, if it is holding the speed down
local shownLabel = nil -- the label on the clock, kept so the limit can update it without a search
local lastPaused = false -- whether time was stopped at the last look
local buttonSpeeds = {} -- full name of each button we made -> its speed

local function findButton(row, speed)
    for i = 0, row:GetChildrenCount() - 1 do
        local child = row:GetChildAt(i)
        if child:IsValid() and buttonSpeeds[child:GetFullName()] == speed then return child end
    end
    return nil
end

-- Without an icon of its own a button shows the material's default one, an arrow, behind the number.
-- Each button has its own copy of the material, so this does not touch the game's buttons.
local function clearIcon(button)
    local texture = StaticFindObject(EMPTY_TEXTURE)
    local material = button.Image:GetDynamicMaterial()
    if texture:IsValid() and material:IsValid() then
        material:SetTextureParameterValue(button.TextureParamName, texture)
    end
end

local function createButton(clock, row, speed)
    local template = clock.Time3Button
    local widgets = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    local button = widgets:Create(UEHelpers.GetWorld(), template:GetClass(), UEHelpers.GetPlayerController())
    if not button:IsValid() then error("could not create a speed button") end

    for _, name in ipairs(COPIED_PROPERTIES) do button[name] = template[name] end
    button.bHideNamedSlot = false
    button.SlotHAlign = HALIGN_CENTER
    button.SlotVAlign = VALIGN_CENTER

    local number = StaticConstructObject(StaticFindObject("/Script/UMG.TextBlock"), button.WidgetTree)
    if not number:IsValid() then error("could not construct the button's number") end
    number:SetFont(clock.MonthText.Font)
    number:SetColorAndOpacity(clock.MonthText.ColorAndOpacity)
    number:SetText(UEHelpers.GetKismetTextLibrary():Conv_StringToText(string.format("%d", math.floor(speed))))
    button.NamedSlot:AddChild(number)

    local slot = row:AddChild(button)
    if slot:IsValid() then
        local from = template.Slot
        local pad, size = from.Padding, from.Size
        slot:SetPadding({ Left = pad.Left, Top = pad.Top, Right = pad.Right, Bottom = pad.Bottom })
        slot:SetSize({ Value = size.Value, SizeRule = size.SizeRule })
        slot:SetHorizontalAlignment(from.HorizontalAlignment)
        slot:SetVerticalAlignment(from.VerticalAlignment)
    end
    button:UpdateNamedSlot()
    buttonSpeeds[button:GetFullName()] = speed
    clearIcon(button)
end

-- The game highlights its own buttons. This covers the speeds it has no button for: ours for
-- 16x and up, and the play button for 2x. Going through SelectedSpeedButton lets the game switch
-- ours off by itself when one of its own buttons is used.
local function highlight(clock, row, speed)
    local button = findButton(row, speed)
    if not button and speed == 2.0 then button = clock.Time1Button end
    if not button or not button:IsValid() then return end
    local previous = clock.SelectedSpeedButton
    if previous:IsValid() and previous:GetFullName() ~= button:GetFullName() then
        previous:SetButtonSelected(false)
    end
    button:SetButtonSelected(true)
    clock.SelectedSpeedButton = button
end

-- The label shows the speed time really runs at; the lit button shows the one that was picked.
local function speedText()
    return string.format("%gx", heldSpeed and math.floor(heldSpeed + 0.5) or lastSpeed)
end

-- Puts the label and the buttons on every live clock and makes them match the current speed.
-- While paused the label keeps the speed the game will resume at. Returns true if a clock was
-- found. A problem here is logged and never blocks the speed change itself.
local function updateClocks()
    local found = false
    local ok, err = pcall(function()
        local engine = getEngineInstance()
        if not engine then return end
        local paused = engine.gameSpeed <= 0
        lastPaused = paused
        if not paused and not (heldSpeed and math.abs(engine.gameSpeed - heldSpeed) < 0.01) then
            lastSpeed, heldSpeed = engine.gameSpeed, nil
        end

        for _, clock in ipairs(liveClocks()) do
            local month, template = clock.MonthText, clock.Time3Button
            local dateRow = month:IsValid() and month:GetParent()
            local buttonRow = template:IsValid() and template:GetParent()
            if dateRow and dateRow:IsValid() and buttonRow and buttonRow:IsValid() then
                found = true
                local label = findLabel(dateRow) or createLabel(clock, dateRow, month)
                shownLabel = label
                label:SetText(UEHelpers.GetKismetTextLibrary():Conv_StringToText(speedText()))
                for _, extra in ipairs(EXTRA_BUTTONS) do
                    if not findButton(buttonRow, extra) then createButton(clock, buttonRow, extra) end
                end
                if not paused then highlight(clock, buttonRow, lastSpeed) end
            end
        end
    end)
    if not ok then log("clock: %s", tostring(err)) end
    return found
end

local lastPress = { F3 = 0, F4 = 0 }

-- Key callbacks fire on auto-repeat; ignore presses that arrive too close together.
local function isRepeat(which)
    local ms = nowMs()
    if not ms then return false end
    if lastPress[which] > 0 and ms - lastPress[which] < REPEAT_GUARD_MS then return true end
    lastPress[which] = ms
    return false
end

-- Sets Target through the pawn (the game's own path), then verifies the engine float took it.
local function applySpeed(target, label)
    local pawn = getPawn()
    if pawn then
        local ok, err = pcall(function()
            -- setGameSpeed leaves the "player paused" flag on, and then the next press of the
            -- pause key would resume at the old speed instead of pausing.
            if pawn.bIsPlayerPaused then pawn:unPauseGame() end
            pawn:setGameSpeed(target)
        end)
        if not ok then log("%s: pawn:setGameSpeed threw: %s", label, tostring(err)) end
    end

    local engine = getEngineInstance()
    if not engine then
        log("%s: wanted %gx but no live RTSMultiEngineCPP yet (still on a menu?)", label, target)
        return false
    end

    lastSpeed, heldSpeed = target, nil

    -- Clear any pending speed interpolation first, otherwise a scheduled value can be
    -- applied after a pause and make the pause appear to do nothing.
    if engine.isGameSpeedScheduled ~= nil then
        engine.isGameSpeedScheduled = false
        engine.gameSpeedScheduled = target
    end

    -- Keep the pause bookkeeping in step: unpausing restores gameSpeedBeforePause, so if this
    -- is left stale the game resumes at the old speed instead of the one you picked.
    if engine.gameSpeedBeforePause ~= nil and target > 0 then
        engine.gameSpeedBeforePause = target
    end

    local afterPawnCall = engine.gameSpeed
    if afterPawnCall == nil or math.abs(afterPawnCall - target) > 0.001 then
        local previous = afterPawnCall
        engine.gameSpeed = target
        log("%s: pawn path left %s, wrote engine float directly -> %gx", label, tostring(previous), engine.gameSpeed)
    else
        log("%s: gameSpeed is now %gx", label, afterPawnCall)
    end

    updateClocks()

    -- Short line for the UE4SS overlay as well.
    print(string.format("SPEED  %gx\n", engine.gameSpeed))
    return true
end

-- Next preset above the current speed, so F3 carries on from whatever the clock's buttons set.
local function speedUp()
    if isRepeat("F3") then return end
    local current = lastSpeed
    local target = PRESETS[1]
    for _, preset in ipairs(PRESETS) do
        if preset > current + 0.001 then
            target = preset
            break
        end
    end
    applySpeed(target, string.format("F3 (%gx)", target))
end

local function speedReset()
    if isRepeat("F4") then return end
    applySpeed(1.0, "F4 (reset)")
end

-- The game's own speed up and slow down keys only know the game's own speeds. This runs after the
-- game's handling of the key, but lastSpeed still holds the speed from before the press, because
-- updateClocks only runs on the next tick. Steps the game can do itself, and presses while
-- paused, are left to the game.
local function onGameSpeedKey(up)
    if lastPaused then return end
    local from, target = lastSpeed, nil
    if up then
        if from == 1.0 or from == 4.0 then return end
        for _, step in ipairs(KEY_STEPS) do
            if step > from + 0.001 then target = step break end
        end
        target = target or KEY_STEPS[#KEY_STEPS]
    else
        if GAME_SPEEDS[from] then return end
        for _, step in ipairs(KEY_STEPS) do
            if step < from - 0.001 then target = step end
        end
        target = target or KEY_STEPS[1]
    end
    applySpeed(target, string.format("%s key (%gx)", up and "speed up" or "slow down", target))
end

-- Runs every frame on the game thread. Lowers the speed when frames get long and raises it again,
-- up to the picked speed, when they get shorter.
local limitEngine, frames, frameTime = nil, 0, 0.0
local function limitSpeed()
    if MAX_STEP <= 0 or lastSpeed <= LIMIT_FROM or not limitEngine or not limitEngine:IsValid() then return end
    local delta = limitEngine.Delta
    if delta <= 0 then return end
    frameTime = frameTime > 0 and frameTime * 0.9 + delta * 0.1 or delta
    frames = frames + 1
    if frames % LIMIT_EVERY ~= 0 then return end

    local now = limitEngine.gameSpeed
    if now <= 0 then return end -- paused
    -- A speed that is neither the picked one nor ours was just set by the game; leave it.
    if math.abs(now - lastSpeed) > 0.01 and not (heldSpeed and math.abs(now - heldSpeed) < 0.01) then return end
    local target = math.max(LIMIT_FROM, math.min(lastSpeed, MAX_STEP / frameTime))
    heldSpeed = target < lastSpeed and target or nil
    limitEngine.gameSpeed = target
    limitEngine.gameSpeedBeforePause = target
    if frames % LABEL_EVERY == 0 and shownLabel and shownLabel:IsValid() then
        shownLabel:SetText(UEHelpers.GetKismetTextLibrary():Conv_StringToText(speedText()))
    end
end

local function bind(key, action)
    RegisterKeyBind(key, function() ExecuteInGameThread(action) end)
end

-- Blueprint functions can only be hooked once a settlement has loaded them.
local clockHooked = false
local pausedHere = false -- true while time is stopped by our own handling of the pause key
local speedJustChanged = false -- true until the next tick after the game reports a speed change
local function hookClock()
    if clockHooked then return end
    clockHooked = true
    local ok, err = pcall(function()
        RegisterHook(SPEED_CHANGED_EVENT, function()
            speedJustChanged = true
            ExecuteInGameThread(function()
                speedJustChanged = false
                local engine = getEngineInstance()
                if engine and engine.gameSpeed > 0 then pausedHere = false end
                updateClocks()
            end)
        end)
        -- The game's pause key only works at the game's own speeds. At any other speed, pause here
        -- and let the next press resume. This runs after the game's own handling of the key.
        RegisterHook(PAUSE_KEY_EVENT, function()
            local engine, pawn = getEngineInstance(), getPawn()
            if speedJustChanged or not engine or not pawn then return end
            if engine.gameSpeed > 0 and not GAME_SPEEDS[engine.gameSpeed] then
                pawn:setGameSpeed(0.0)
                pausedHere = true
            elseif engine.gameSpeed <= 0 and pausedHere then
                applySpeed(lastSpeed, string.format("resume (%gx)", lastSpeed))
            end
        end)
        RegisterHook(BUTTON_CLASS .. ":HandleClicked", function(context)
            local speed = buttonSpeeds[context:get():GetFullName()]
            if not speed then return end -- one of the game's other buttons
            ExecuteInGameThread(function() applySpeed(speed, string.format("button (%gx)", speed)) end)
        end)
        RegisterHook(TICK_EVENT, function()
            local ok, err = pcall(limitSpeed)
            if not ok then
                MAX_STEP = 0
                log("automatic limit switched off: %s", tostring(err))
            end
        end)
        RegisterHook(SPEED_UP_KEY_EVENT, function() onGameSpeedKey(true) end)
        RegisterHook(SLOW_DOWN_KEY_EVENT, function() onGameSpeedKey(false) end)
    end)
    if not ok then log("could not hook the clock: %s", tostring(err)) end
end

-- The clock appears some time after the player does, so look for it once a second for a while.
-- The delay runs on UE4SS's own thread; only the game-thread callback touches game objects.
local SETUP_TRIES, SETUP_DELAY_MS = 60, 1000
local setupRun = 0
local function setUpClock(run, triesLeft)
    ExecuteWithDelay(SETUP_DELAY_MS, function()
        ExecuteInGameThread(function()
            if run ~= setupRun then return end -- a newer load took over
            if updateClocks() then
                limitEngine, frames, frameTime = getEngineInstance(), 0, 0.0
                hookClock()
                log("clock ready")
            elseif triesLeft > 1 then
                setUpClock(run, triesLeft - 1)
            end
        end)
    end)
end

RegisterHook("/Script/Engine.PlayerController:ClientRestart", function()
    setupRun = setupRun + 1
    lastSpeed, heldSpeed, limitEngine, shownLabel = 1.0, nil, nil, nil
    lastPaused = false
    pausedHere = false
    setUpClock(setupRun, SETUP_TRIES)
end)

bind(Key.F3, speedUp)
bind(Key.F4, speedReset)

log("loaded: F3 = faster, F4 = reset")
