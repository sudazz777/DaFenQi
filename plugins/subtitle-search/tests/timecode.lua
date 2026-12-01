local reader = assert(io.open("shared/lua/subtitle_support.lua", "r"))
local code = reader:read("*a")
reader:close()
local formatter = assert(loadstring(code .. "\nreturn frame_formatter"))()
local function timeline(rate, start, code, drop)
    return {
        GetSetting = function(_, name)
            if name == "timelineFrameRate" then return rate end
            return drop or "0"
        end,
        GetStartFrame = function() return start end,
        GetStartTimecode = function() return code end,
    }
end
local normal = assert(formatter(timeline("25", 90000, "01:00:00:00")))
assert(normal(90000) == "01:00:00:00")
assert(normal(90025) == "01:00:01:00")
local drop = assert(formatter(timeline("29.97", 0, "00:00:00;00")))
assert(drop(1799) == "00:00:59;29")
assert(drop(1800) == "00:01:00;02")
assert(drop(17982) == "00:10:00;00")
print("PASS subtitle search source and drop-frame timecodes")
