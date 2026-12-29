-- SpeedLabelProbe: isolated test bed for an in-game speed readout.
--
-- Ruled out so far:
--   PrintString / DrawDebugString      -> execute, render nothing in this game
--   native /Script/ManorLords.MLSaveToast -> NotificationText null
--
-- W_HUD_Timer_C exposes its own text blocks (MonthText, DayText) as properties of the widget
-- itself, so the HUD clock can be reached without walking a tree.
--
--   F7 -> add our own TextBlock next to the date on the HUD clock (press again to change it)
--   F9 -> fallback: overwrite MonthText directly (the game restores it when it next updates)
--
-- Key callbacks run on UE4SS's own thread, so all UObject work goes through ExecuteInGameThread.

local UEHelpers = require("UEHelpers")

local LABEL_NAME = "SpeedControlLabel"
local TEST_VALUES = { "2x", "16x", "64x" }
local testIndex = 0

local function log(fmt, ...)
    print("[SpeedLabelProbe] " .. string.format(fmt, ...) .. "\n")
end

-- Live HUD clocks only. The class default object and the MainUICPP template also match the
-- class name, and changing those shows nothing.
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
    local class = StaticFindObject("/Script/UMG.TextBlock")
    local label = StaticConstructObject(class, clock.WidgetTree, FName(LABEL_NAME))
    if not label:IsValid() then return nil end
    log("F7: TextBlock constructed")

    label:SetFont(month.Font)
    label:SetColorAndOpacity(month.ColorAndOpacity)
    log("F7: font and colour copied from MonthText")

    local slot = row:AddChild(label)
    log("F7: added to %s", row:GetFullName())
    if slot:IsValid() then
        slot:SetPadding({ Left = 12.0, Top = 0.0, Right = 0.0, Bottom = 0.0 })
    end
    return label
end

local function onClocks(key, action)
    ExecuteInGameThread(function()
        local ok, err = pcall(function()
            local clocks = liveClocks()
            log("%s: %d live clock(s)", key, #clocks)
            testIndex = testIndex % #TEST_VALUES + 1
            local value = TEST_VALUES[testIndex]
            local text = UEHelpers.GetKismetTextLibrary():Conv_StringToText(value)
            for _, clock in ipairs(clocks) do
                local month = clock.MonthText
                if month:IsValid() then
                    action(clock, month, text)
                    log("%s: set to %s", key, value)
                else
                    log("%s: MonthText is null", key)
                end
            end
        end)
        log("%s: finished ok=%s err=%s", key, tostring(ok), tostring(err))
    end)
end

local function probeLabel()
    onClocks("F7", function(clock, month, text)
        local row = month:GetParent()
        if not row:IsValid() then error("MonthText has no parent") end
        local label = findLabel(row) or createLabel(clock, row, month)
        if not label then error("could not construct a TextBlock") end
        label:SetText(text)
    end)
end

local function probeMonth()
    onClocks("F9", function(_, month, text) month:SetText(text) end)
end

RegisterKeyBind(Key.F7, probeLabel)
RegisterKeyBind(Key.F9, probeMonth)

log("loaded: F7 = label beside the date, F9 = overwrite the month text")
