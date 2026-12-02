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
assert(normal(24 * 3600 * 25) == "24:00:00:00")
assert(normal((36 * 3600 + 36 * 60 + 47) * 25 + 24) == "36:36:47:24")
local drop = assert(formatter(timeline("29.97", 0, "00:00:00;00")))
assert(drop(1799) == "00:00:59;29")
assert(drop(1800) == "00:01:00;02")
assert(drop(17982) == "00:10:00;00")
assert(drop(17982 * 144 - 1) == "23:59:59;29")
assert(drop(17982 * 144) == "24:00:00;00")
print("PASS subtitle search source and drop-frame timecodes")
