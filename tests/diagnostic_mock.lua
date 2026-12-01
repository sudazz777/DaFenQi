-- Run with Lua 5.4 from the repository root. No Resolve or disk writes needed.
local output, printed = nil, {}
local function clip(name)
    return {
        GetName = function() return name end,
        GetUniqueId = function() return "clip-" .. name end,
        GetMediaId = function() return "media-" .. name end,
        GetClipProperty = function()
            return { ["File Path"] = "/test/" .. name .. ".mov", ["Proxy Media Path"] = "", Type = "Video" }
        end,
    }
end
local child = {
    GetUniqueId = function() return "child" end,
    GetClipList = function() return {clip("nested")} end,
    GetSubFolderList = function() return {} end,
}
local root = {
    GetUniqueId = function() return "root" end,
    GetClipList = function() return {clip("root")} end,
    GetSubFolderList = function() return {child} end,
}
local settings = {cacheDir = "/test/cache with 'quote'", optimizedMediaCodec = "test"}
local project = {
    GetName = function() return "Test" end,
    GetUniqueId = function() return "project-id" end,
    GetSetting = function() return settings end,
    GetMediaPool = function() return {GetRootFolder = function() return root end} end,
}
resolve = {
    GetVersionString = function() return "mock version" end,
    GetProjectManager = function()
        return {GetCurrentProject = function() return project end}
    end,
}
io.open = function(path, mode)
    assert(path:find("/Desktop/Resolve-OptimizedMedia-Diagnostic-", 1, true))
    if mode == "rb" then return nil end
    assert(mode == "wb")
    return {
        write = function(self, data) output = data; return self end,
        close = function() return true end,
    }
end
local listingCalls = 0
io.popen = function(command, mode)
    listingCalls = listingCalls + 1
    assert(mode == "r")
    assert(command:find("/usr/bin/find -P ", 1, true) == 1)
    assert(command:find("cache with '\\''quote'\\''/", 1, true))
    assert(command:find(" -maxdepth 3 -print 2>&1", 1, true))
    local n = 0
    return {
        lines = function() return function() n = n + 1; if n <= 1002 then return "/test/item" end end end,
        close = function() return true end,
    }
end
os.execute = function() error("No shell execution allowed in test") end
os.remove = function() error("No deletion allowed") end
os.rename = function() error("No media modification allowed") end
print = function(message) printed[#printed + 1] = message end
assert(loadfile("plugins/optimized-media/OptimizedMediaDiagnostic.lua"))()
assert(output, table.concat(printed, "\n"))
assert(output:find("media-nested", 1, true))
assert(output:find("Clips inspected: 2", 1, true))
assert(output:find("[listing truncated at 1000 lines]", 1, true))
assert(listingCalls == 2)

-- Missing settings should still produce a useful report without guessing paths.
settings = nil
output = nil
assert(loadfile("plugins/optimized-media/OptimizedMediaDiagnostic.lua"))()
assert(output and output:find("<unavailable>", 1, true))
assert(listingCalls == 2)

-- No project should fail before writing a report.
project = nil
output = nil
assert(loadfile("plugins/optimized-media/OptimizedMediaDiagnostic.lua"))()
assert(output == nil)
assert(printed[#printed]:find("请先打开项目", 1, true))
